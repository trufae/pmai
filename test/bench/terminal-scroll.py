#!/usr/bin/env python3
"""Opt-in PTY scrolling and divider dragging benchmark. Drains output without terminal rendering costs."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import resource
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from smoke import project_storage, clean_environment, read_chat, run_repl


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--lines', type=int, default=200)
    parser.add_argument('--events', type=int, default=100)
    parser.add_argument('--rows', type=int, default=48)
    parser.add_argument('--columns', type=int, default=160)
    parser.add_argument('--scrollbar', type=int, default=0, help='Scrollbar width (default: hidden)')
    parser.add_argument('--mode', choices=['buffer', 'classic'], default='buffer')
    parser.add_argument('--markdown', action='store_true', help='Enable Markdown rendering')
    parser.add_argument('--split', choices=['horizontal', 'vertical'], help='Open a /view current split')
    parser.add_argument('--pane', choices=['main', 'view'], default='main', help='Pane receiving wheel events')
    parser.add_argument('--drag', action='store_true', help='Drag the split divider instead of scrolling')
    parser.add_argument('--sample', type=Path, help='Save a macOS sample during scrolling')
    args = parser.parse_args()
    if min(args.lines, args.events, args.rows, args.columns) < 1:
        parser.error('fixture sizes and event count must be positive')
    if args.split:
        # Leave room for the unwrapped command response used as a barrier.
        pane_width = args.columns // 2 if args.split == 'vertical' else args.columns
        if args.mode != 'buffer' or args.rows < 10 or pane_width - abs(args.scrollbar) < 40:
            parser.error('a split needs buffer mode, 10 rows and 40 usable columns per pane')
    if args.pane == 'view' and not args.split:
        parser.error('--pane view requires --split')
    if args.drag and not args.split:
        parser.error('--drag requires --split')
    binary = args.binary.resolve()
    with tempfile.TemporaryDirectory(prefix='pmai-scroll-bench-') as directory:
        root = Path(directory)
        config = root / 'config.json'
        config.write_text(json.dumps({
            'defaultAgent': 'hello', 'providers': [{'id': 'hello', 'kind': 'hello'}],
            'agents': [{'id': 'hello', 'provider': 'hello', 'model': 'hello'}],
            'memory': {'enabled': False}, 'use': {'plan': False},
            'ui': {'mode': args.mode, 'scrollbar': args.scrollbar, 'markdown': args.markdown},
        }))
        env = clean_environment() | {'TERM': 'xterm-256color'}
        env.pop('NO_COLOR', None)
        command = [str(binary), '--config', str(config), '--home', str(root / 'home'), '--no-stream']
        if not args.markdown:
            command.append('--no-markdown')
        run_repl(command, ['Seed'], cwd=root, env=env)
        saved = next((project_storage(root / 'home', root) / 'chats').glob('*.json'))
        chat = read_chat(saved)
        text = '\n'.join(f'ROW_{i:06d} ' + 'abcdefghij ' * 8 for i in range(args.lines))
        chat['messages'] = [{'id': 'scroll-fixture', 'role': 'assistant',
                             'content': [{'text': {'_0': text}}]}]
        saved.write_text(json.dumps(chat))
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ,
                    struct.pack('HHHH', args.rows, args.columns, 0, 0))
        process = subprocess.Popen(command + ['--resume', chat['id']], cwd=root, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        os.close(slave)
        os.set_blocking(master, False)
        received = 0
        tail = b''

        def receive():
            nonlocal received, tail
            data = os.read(master, 65536)
            received += len(data)
            tail = (tail + data)[-65536:]

        def send(data):
            # A PTY has small queues in both directions. Drain output while
            # sending a burst, otherwise writer and reader can block each other.
            deadline = time.monotonic() + 120
            while data:
                assert time.monotonic() < deadline, 'input queue stalled'
                readable, writable, _ = select.select([master], [master], [], .05)
                if readable:
                    receive()
                if writable:
                    try:
                        data = data[os.write(master, data):]
                    except BlockingIOError:
                        pass

        def drain_until(marker, timeout=120):
            nonlocal received, tail
            deadline = time.monotonic() + timeout
            while marker not in tail:
                assert process.poll() is None, tail.decode(errors='replace')
                assert time.monotonic() < deadline, tail.decode(errors='replace')
                if select.select([master], [], [], .05)[0]:
                    receive()

        def barrier(label):
            send(f'/help bench-{label}\r'.encode())
            drain_until(f"Unknown help topic 'bench-{label}'".encode())

        def divider():
            if args.split == 'vertical':
                # The footer title can be truncated in a narrow pane.
                matches = re.findall(rb'\x1b\[\d+;(\d+)H(?:\x1b\[[\d;]*m)+'
                                     + '│'.encode(), tail)
                return int(matches[-1]), 4
            footer = tail.rindex(b'view: current conversation')
            row = int(re.findall(rb'\x1b\[(\d+);\d+H', tail[:footer])[-1])
            return args.columns // 2, row

        def mouse(button, column, row, final='M'):
            return f'\x1b[<{button};{column};{row}{final}'.encode()

        def finish_input(label):
            marker = f'bench{label}'.encode()
            # Mouse hit-testing flushes the pending scroll frame. The draft
            # acknowledges input without appending and reflowing a reply.
            send(mouse(0, 1, args.rows, final='m')
                 + b'\x17\x1b[200~' + marker + b'\x1b[201~')
            drain_until(marker)

        sampler = None
        try:
            drain_until(b'> ')
            barrier('ready')
            if args.split:
                send(b'/view current\r')
                drain_until(b'view: current conversation')
                if args.split == 'vertical':
                    send(b'\t \t')
                barrier('split')
            # RSS is physical memory; VSZ also includes reserved address space.
            # Keep these measurements opt-in, outside correctness assertions.
            if sys.platform.startswith('linux'):
                # BusyBox ps does not provide every procps output field.
                status = dict(line.split(':', 1) for line in
                              Path(f'/proc/{process.pid}/status').read_text().splitlines())
                rss_kib = int(status['VmRSS'].split()[0])
                virtual_kib = int(status['VmSize'].split()[0])
            else:
                rss_kib, virtual_kib = map(int, subprocess.check_output(
                    ['ps', '-o', 'rss=,vsz=', '-p', str(process.pid)], text=True).split())
            # Start at the tail. Each burst reverses direction.
            column = args.columns - 3 if args.split == 'vertical' and args.pane == 'view' else 3
            row = args.rows - 4 if args.split == 'horizontal' and args.pane == 'main' else 4
            if args.drag:
                column, row = divider()
            if args.sample:
                sampler = subprocess.Popen(['sample', str(process.pid), '3', '-file',
                                            str(args.sample.resolve())],
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            received = 0
            started = time.perf_counter()
            if args.drag:
                vertical = args.split == 'vertical'
                send(mouse(0, column, row))
                for event in range(args.events):
                    # Traverse adjacent cells, reversing periodically within the terminal.
                    offset = 1 + min(event % 6, 6 - event % 6)
                    target = (column + offset, row) if vertical else (column, row + offset)
                    send(mouse(32, *target))
                send(mouse(0, *target, final='m'))
                finish_input('dragged')
            else:
                # Short bursts model queued wheel reports, with direction changes.
                for start in range(0, args.events, 100):
                    count = min(100, args.events - start)
                    send(mouse(64 + (start // 100) % 2, column, row) * count)
                    finish_input(f'burst{start}')
            elapsed = time.perf_counter() - started
            output_bytes = received
            send(b'\x17/exit\r')
            while process.poll() is None:
                if select.select([master], [], [], .05)[0]:
                    try:
                        os.read(master, 65536)
                    except OSError:
                        break
            process.wait(timeout=10)
            assert process.returncode == 0
            after = resource.getrusage(resource.RUSAGE_CHILDREN)
            print(json.dumps({
                'binary': str(binary), 'lines': args.lines, 'events': args.events,
                'mode': args.mode, 'split': args.split, 'pane': args.pane, 'drag': args.drag,
                'markdown': args.markdown,
                'text_bytes': len(text.encode()),
                'resident_mib': round(rss_kib / 1024, 2),
                'virtual_mib': round(virtual_kib / 1024, 2),
                'size': [args.rows, args.columns], 'scrollbar': args.scrollbar,
                'wall_seconds': round(elapsed, 4),
                'ms_per_event': round(elapsed * 1000 / args.events, 4),
                'output_bytes': output_bytes,
                'process_cpu_seconds_including_startup': round(
                    after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime, 4),
            }), flush=True)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            os.close(master)
            if sampler:
                sampler.wait(timeout=10)


if __name__ == '__main__':
    main()
