#!/usr/bin/env python3
"""Exercise transcript navigation, live output, reflow, and terminal cleanup in a PTY."""
import base64
import codecs
import fcntl
import json
import os
import platform
from pathlib import Path
import pty
import queue
import re
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
from http.server import ThreadingHTTPServer

from smoke import start_server, clean_environment, JSONProvider, read_pty

CSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
MOVE = re.compile(r'\x1b\[(\d+);(\d+)H')


class KittyKeyboard:
    """Encode Shift+Enter using the keyboard mode of the active screen."""
    def __init__(self):
        self.alternate = False
        self.stacks = {False: [0], True: [0]}
        self.pending = ''

    def feed(self, text):
        self.pending += text
        end = 0
        for match in CSI.finditer(self.pending):
            sequence = match[0]
            end = match.end()
            if sequence in ('\x1b[?1049h', '\x1b[?1049l'):
                self.alternate = sequence.endswith('h')
            elif sequence.startswith('\x1b[>') and sequence.endswith('u'):
                self.stacks[self.alternate].append(int(sequence[3:-1] or '0'))
            elif sequence.startswith('\x1b[<') and sequence.endswith('u'):
                stack = self.stacks[self.alternate]
                del stack[-int(sequence[3:-1] or '1'):]
                if not stack:
                    stack.append(0)
        self.pending = self.pending[end:]

    def shift_enter(self):
        return '\x1b[13;2u' if self.stacks[self.alternate][-1] & 1 else '\r'


def main(binary):
    chunks = queue.Queue()

    class Provider(JSONProvider):
        def do_GET(self):
            if self.path == '/v1/models':
                self.respond({'data': [{'id': 'fixture'}, {'id': 'fixture alt'}]})
            else:
                self.respond({}, 404)

        def do_POST(self):
            self.rfile.read(int(self.headers['Content-Length']))
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            while True:
                content = chunks.get(timeout=20)
                if content is None:
                    self.wfile.write(b'data: [DONE]\n\n')
                    self.wfile.flush()
                    return
                delta = content if isinstance(content, dict) else {'content': content}
                event = {'choices': [{'index': 0, 'delta': delta,
                                      'finish_reason': None}]}
                self.wfile.write(('data: ' + json.dumps(event) + '\n\n').encode())
                self.wfile.flush()

    server = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
    start_server(server)
    try:
        with tempfile.TemporaryDirectory(prefix='pmai-buffer-') as directory:
            root = Path(directory)
            mcp = Path(__file__).resolve().parent / 'fixtures/mcp-tools.py'
            config = root / 'config.json'
            config.write_text(json.dumps({
                'defaultAgent': 'main',
                'mcpServers': [{'id': 'fixture', 'enabled': False, 'command': sys.executable,
                                'args': [str(mcp)], 'toolNamePrefix': 'external'}],
                'providers': [
                    {'id': 'mock', 'kind': 'openAICompatible',
                     'baseURL': f'http://127.0.0.1:{server.server_port}/v1'},
                    {'id': 'mock-alt', 'kind': 'openAICompatible', 'defaultModel': 'backup',
                     'baseURL': f'http://127.0.0.1:{server.server_port}/v1'},
                ],
                'toolSources': [{'id': 'standard', 'kind': 'standard-tools',
                                 'options': {'tools': ['files_read']}}],
                'agents': [{'id': 'main', 'provider': 'mock', 'model': 'fixture',
                            'toolNames': ['files_read'], 'toolGroupNames': [], 'retry': {'attempts': 0}}],
                'approvals': {'mode': 'yolo'},
                'memory': {'enabled': False}, 'use': {'plan': False},
                'ui': {'mode': 'buffer'},
            }))
            tool_path = 'tool-' + 'abcdefghij' * 8 + '-output.txt'
            (root / tool_path).write_text(''.join(f'TOOL_ROW{i}\n' for i in range(8)))
            editor = root / 'editor.py'
            editor.write_text("from pathlib import Path\nimport sys\n"
                              "Path(sys.argv[1]).write_text('buffer editor test')\n")
            shell = root / 'shell.py'
            shell.write_text("import os, sys, termios, tty\n"
                             "assert all(os.isatty(fd) for fd in (0, 1, 2))\n"
                             "assert len({os.fstat(fd).st_rdev for fd in (0, 1, 2)}) == 1\n"
                             "control = os.open('/dev/tty', os.O_RDWR)\n"
                             "assert os.tcgetpgrp(0) == os.tcgetpgrp(control) == os.getpgrp()\n"
                             "assert termios.tcgetattr(0)[3] & termios.ICANON\n"
                             "tty.setraw(1)\n"
                             "assert termios.tcgetattr(0) == termios.tcgetattr(control)\n"
                             "print('SHELL_INPUT_READY', flush=True)\n"
                             "text = sys.stdin.read(len('interactive'))\n"
                             "assert not termios.tcgetattr(0)[3] & termios.ICANON\n"
                             "print('SHELL_REPLY_' + text, flush=True)\n")
            fullscreen = root / 'fullscreen.py'
            fullscreen.write_text("import os, sys, time, tty\n"
                                  "tty.setraw(0)\n"
                                  "mode = sys.argv[1]\n"
                                  "os.write(1, b'\\x1b[?')\n"
                                  "time.sleep(.05)\n"
                                  "os.write(1, (mode + 'h\\x1b[2J\\x1b[HFULLSCREEN_FRAME_' + mode).encode())\n"
                                  "if len(sys.argv) == 2:\n"
                                  "    print('FULLSCREEN_READY', flush=True)\n"
                                  "    assert os.read(0, 1) == b'q'\n"
                                  "os.write(1, (f'\\x1b[?{mode}l').encode())\n")
            env = clean_environment() | {'TERM': 'xterm-256color', 'SSH_TTY': '/dev/pts/fixture',
                'NO_PROXY': '127.0.0.1,localhost', 'EDITOR': f'{sys.executable} {editor}'}
            env.pop('NO_COLOR', None)
            master, slave = pty.openpty()
            original = termios.tcgetattr(slave)
            rows, columns = 24, 80
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', rows, columns, 0, 0))
            process = subprocess.Popen([binary, '--config', str(config), '--home', str(root / 'home'),
                '--no-markdown'], cwd=root, env=env, stdin=slave, stdout=slave, stderr=slave,
                start_new_session=True)
            os.close(slave)
            screen = {}
            styled_screen = {}
            scrollbar = {}
            scrollbar_spans = {}
            captured = bytearray()
            keyboard = KittyKeyboard()
            decoder = codecs.getincrementaldecoder('utf-8')()
            pending_row = ''

            def read_for(seconds=.25):
                nonlocal pending_row
                data = bytearray()
                read_pty(master, data, seconds)
                captured.extend(data)
                chunk = decoder.decode(data)
                keyboard.feed(chunk)
                previous_length = len(pending_row)
                text = pending_row + chunk
                moves = list(MOVE.finditer(text))
                # The next cursor movement ends this row segment. It may
                # arrive in a different PTY read from the row's text.
                pending_row = text[moves[-1].start():] if moves else text
                for index, move in enumerate(moves):
                    row, column = map(int, move.groups())
                    if move.end() > previous_length:
                        assert 1 <= row <= rows and 1 <= column <= columns, (row, column, rows, columns)
                    if index + 1 == len(moves):
                        break
                    content = text[move.end():moves[index + 1].start()]
                    if column == 1 and '\x1b[2K' in content:
                        scrollbar.pop(row, None)
                        scrollbar_spans.pop(row, None)
                    match = re.search(r'\x1b\[([0-9;]+)m(?:( +)|\x1b\[(\d+)X)\x1b\[0m', content)
                    gutter = int(match[3] or len(match[2])) if match else 0
                    # A left gutter is followed by the content cursor on the
                    # same row; colored spaces inside a bubble are not gutters.
                    if match and ((column > 1 and not CSI.sub('', content).strip()
                            and scrollbar_spans.get(row, (0, 0))[0] != 1) or
                            tuple(map(int, moves[index + 1].groups())) == (row, gutter + 1)):
                        scrollbar[row] = match[1]
                        scrollbar_spans[row] = (column, gutter)
                    # The renderer clears and replaces each changed row in full.
                    if column == 1 and '\x1b[2K' in content:
                        styled_screen[row] = content
                        screen[row] = CSI.sub('', content).replace('\x1b7', '').replace('\x1b8', '')
                    span = scrollbar_spans.get(row)
                    if span and span[0] == 1 and column == span[1] + 1:
                        styled_screen[row] += content
                        screen[row] = CSI.sub('', content).replace('\x1b7', '').replace('\x1b8', '')
                return bytes(data)

            def wait_until(ready, description):
                deadline = time.monotonic() + 12
                while not ready():
                    assert process.poll() is None, captured.decode(errors='replace')
                    assert time.monotonic() < deadline, (description, screen)
                    read_for(.05)

            def wait_for(text):
                marker = text.encode()
                wait_until(lambda: marker in captured, text)
                read_for(.1)

            def send(text):
                captured.clear()
                os.write(master, text.encode())

            def output():
                return tuple(screen.get(row, '') for row in range(2, rows - 2))

            try:
                wait_for('> ')
                assert not scrollbar_spans, scrollbar_spans
                assert b'\x1b[?1006h' in captured, captured
                assert b'\x1b[?1002h' in captured, captured
                # Soft wrapping must keep both ends of a typed draft visible;
                # Up edits the preceding visual row rather than recalling history.
                send('WRAP_START_' + 'x' * 70 + '_WRAP_END')
                wait_for('_WRAP_END')
                assert 'WRAP_START_' in screen[rows - 1] and '_WRAP_END' in screen[rows], screen
                send('\x1b[A!\x1b[B?')
                wait_for('_WRAP_END?')
                assert '!' in screen[rows - 1] and '?' in screen[rows], screen
                send('\x03')
                wait_for('^C')
                wait_for(root.name + '> ')
                # Multiline input keeps words together.
                prompt_width = screen[rows].index('> ') + 2
                first_word = 'x' * (columns - prompt_width - 6)
                word = '界WORD_BOUNDARY'
                send(first_word + ' ' + word)
                wait_for(word)
                assert first_word in screen[rows - 1] and word in screen[rows], screen
                send('\x1b[A!')
                wait_for('!')
                assert '!' in screen[rows - 1] and word in screen[rows], screen
                send('\x03')
                wait_for('^C')
                send('TRANSCRIPT_WORD_WRAP\r')
                chunks.put('x' * (columns - 5) + ' WHOLE_TRANSCRIPT_WORD\n')
                chunks.put(None)
                wait_for('✓ took')
                assert any(row.lstrip().startswith('WHOLE_TRANSCRIPT_WORD') for row in output()), screen
                send('/set ui.wrap char\r')
                wait_for('Set ui.wrap = char.')
                send('/set ui.line single\r')
                wait_for('Set ui.line = single.')
                # A terminal only reports Shift+Enter distinctly after the
                # application enables it on the active screen. Check startup
                # and both live mode transitions, rather than injecting CSI-u
                # unconditionally and hiding a missing protocol negotiation.
                for mode in ('buffer', 'classic', 'buffer'):
                    send(f'/set ui.mode {mode}\r')
                    wait_for(f'Set ui.mode = {mode}.')
                    send('first' + keyboard.shift_enter() + 'second')
                    wait_for('second')
                    assert b'[2/2]> ' in captured, captured
                    if mode == 'buffer':
                        assert '[2/2]> ' in screen[rows] and 'second' in screen[rows], screen
                        assert 'first' not in screen[rows - 1], screen
                    send('\x03')
                    wait_for('^C')
                send('/set ui.line multi\r')
                wait_for('Set ui.line = multi.')
                # A theme background tints the /view split, not the conversation,
                # so short lines and empty output rows keep the terminal
                # background the user's terminal was launched with.
                send('/theme color bgcolor #123456\r')
                wait_for('Set theme color bgcolor = #123456.')
                background = '\x1b[48;2;18;52;86m'
                cleared = '\x1b[0m\x1b[2K'
                assert all(styled_screen[row].startswith(cleared)
                           for row in range(2, rows - 1)), styled_screen
                assert all(background not in styled_screen[row]
                           for row in range(2, rows - 1)), styled_screen
                # The prompt bar keeps its input background, which falls back to
                # bgcolor when bgprompt is unset.
                input_cleared = '\x1b[0m' + background + '\x1b[2K'
                assert styled_screen[rows].startswith(input_cleared), repr(styled_screen[rows])
                send("!printf 'THEME_SHORT\\n\\n'\r")
                wait_for('THEME_SHORT')
                assert any('THEME_SHORT' in screen.get(row, '') and
                           styled_screen[row].startswith(cleared)
                           for row in range(2, rows - 1)), styled_screen
                send('/theme color bgcolor none\r')
                wait_for('Set theme color bgcolor = none.')
                assert all(styled_screen[row].startswith('\x1b[0m\x1b[2K')
                           for row in range(2, rows - 1)), styled_screen
                send('/set ui.mode classic\r')
                wait_for('\x1b[?1049l')
                send('/clear\r')
                wait_for('\x1b[2J')
                send('/set ui.mode buffer\r')
                wait_for('\x1b[?1006h')
                assert json.loads(config.read_text())['ui']['mode'] == 'buffer'
                send('/set ui.scroll | cat\r')
                wait_for('ui.scroll = 1')
                send('/set ui.scrollbar | cat\r')
                wait_for('ui.scrollbar = 0')
                # The live indicator and preview share the status row. Thinking
                # deltas never move conversation rows, even in full mode.
                send('thinking-test\r')
                wait_for('Thinking…')
                assert 'Thinking…' in screen[rows - 1], screen
                chunks.put({'content': 'STATUS_ANSWER\n'})
                chunks.put(None)
                wait_for('✓ took')
                assert 'Thinking…' not in screen[rows - 1], screen
                send('/set ui.thinking full\r')
                wait_for('Set ui.thinking = full.')
                send('thinking-preview-test\r')
                wait_for('Thinking…')
                assert 'Thinking…' in screen[rows - 1], screen
                before = tuple(screen.get(row, '') for row in range(2, rows - 1))
                captured.clear()
                chunks.put({'reasoning_content': ''.join(f'THINK_ROW{i}\n' for i in range(8))})
                wait_for('THINK_ROW7')
                assert 'THINK_ROW7' in screen[rows - 1], screen
                assert tuple(screen.get(row, '') for row in range(2, rows - 1)) == before, screen
                # The provider is blocked on the next chunk. Resize must move
                # the live preview and prompt without needing another token.
                for rows in (28, 24):
                    screen.clear()
                    fcntl.ioctl(master, termios.TIOCSWINSZ,
                                struct.pack('HHHH', rows, columns, 0, 0))
                    wait_until(lambda: 'THINK_ROW7' in screen.get(rows - 1, '')
                               and '> ' in screen.get(rows, ''), 'resized thinking footer')
                chunks.put({'content': 'THINK_ANSWER\n'})
                chunks.put(None)
                wait_for('✓ took')
                visible = '\n'.join(screen.get(row, '') for row in range(2, rows))
                assert 'THINK_ROW7' in visible and 'THINK_ANSWER' in visible, screen
                # A folded Activity keeps the last five rows in full mode.
                assert 'THINK_ROW3' in visible and 'THINK_ROW2' not in visible, screen
                send('/view thinking\r')
                wait_for('── view: thinking')
                assert 'THINK_ROW7' in '\n'.join(output()), screen
                send('/view off\r')
                wait_for('THINK_ANSWER')
                send('/set ui.thinking status\r')
                wait_for('Set ui.thinking = status.')
                send('markdown-test\r')
                chunks.put('**MARKDOWN_BOLD** and `MARKDOWN_CODE`\n')
                chunks.put(None)
                wait_for('✓ took')
                assert '**MARKDOWN_BOLD**' in '\n'.join(output()), screen
                for enabled in ('on', 'off'):
                    send(f'/set ui.markdown {enabled}\r')
                    wait_for(f'Set ui.markdown = {enabled}.')
                    visible = '\n'.join(output())
                    assert 'MARKDOWN_BOLD' in visible and 'MARKDOWN_CODE' in visible, screen
                    assert ('**MARKDOWN_BOLD**' in visible) == (enabled == 'off'), screen
                    assert ('`MARKDOWN_CODE`' in visible) == (enabled == 'off'), screen
                send('/set ui.tools | cat\r')
                wait_for('ui.tools = 0')
                send('tool-test\r')
                chunks.put({'tool_calls': [{'index': 0, 'id': 'read-output', 'type': 'function',
                    'function': {'name': 'files_read', 'arguments': json.dumps({'path': tool_path})}}]})
                chunks.put(None)
                chunks.put('  TOOL_ANSWER  text  \x1b[34m   \x1b[0m\n')
                chunks.put(None)
                wait_for('✓ took')
                assert 'TOOL_ROW' not in '\n'.join(output()), screen
                assert '  TOOL_ANSWER  text' in output(), screen
                for columns in (18, 80, 240, 40, 240, 80):
                    screen.clear()
                    fcntl.ioctl(master, termios.TIOCSWINSZ,
                                struct.pack('HHHH', rows, columns, 0, 0))
                    os.kill(process.pid, signal.SIGWINCH)
                    wait_until(lambda: any('✔ files_read ' in line for line in output()), 'tool row')
                    compact = [line for line in output() if '✔ files_read ' in line]
                    assert len(compact) == 1, screen
                    # The Activity border reserves two cells on each side.
                    shown = compact[0].removeprefix('│ ').removesuffix(' │').rstrip()
                    assert len(compact[0]) <= columns, (columns, compact)
                    if len(tool_path) + len('✔ files_read ') + 4 <= columns:
                        assert tool_path in shown, (columns, compact)
                    else:
                        assert shown.endswith('…'), (columns, compact)
                for mode in ('first', 'truncate'):
                    send(f'/set ui.toolcalls {mode[0]}\t\r')
                    wait_for(f'Set ui.toolcalls = {mode}.')
                    columns = 18
                    screen.clear()
                    fcntl.ioctl(master, termios.TIOCSWINSZ,
                                struct.pack('HHHH', rows, columns, 0, 0))
                    os.kill(process.pid, signal.SIGWINCH)
                    read_for()
                    body = ''.join(line.removeprefix('│ ').removesuffix(' │').rstrip() for line in output())
                    assert (tool_path in body) == (mode == 'first'), screen
                    columns = 80
                    screen.clear()
                    fcntl.ioctl(master, termios.TIOCSWINSZ,
                                struct.pack('HHHH', rows, columns, 0, 0))
                    os.kill(process.pid, signal.SIGWINCH)
                    read_for()
                for display, count in (('all', 8), ('2', 2), ('relevant', 3), ('0', 0), ('all', 8)):
                    send(f'/set ui.tools {display}\r')
                    wait_for(f'Set ui.tools = {display}.')
                    found = set()
                    answer_found = False
                    # Include the last output row and overlap pages so
                    # the pinned Activity header cannot cover a result.
                    for _ in range(14):
                        visible = '\n'.join(screen.get(row, '') for row in range(2, rows - 1))
                        found.update(re.findall(r'TOOL_ROW\d', visible))
                        answer_found |= 'TOOL_ANSWER' in visible
                        if '↑ 0%' in screen[rows - 1]:
                            break
                        send('\x1b[<64;5;5M' * 10)
                        read_for(.1)
                    assert found == {f'TOOL_ROW{i}' for i in range(count)}, (display, found, screen)
                    assert answer_found, (display, screen)
                    send('\x0c')
                    read_for(.1)
                assert json.loads(config.read_text())['ui']['tools'] == -1
                send('/set ui.toolResultLines 2\r')
                wait_for('Set ui.tools = 2.')
                saved_ui = json.loads(config.read_text())['ui']
                assert saved_ui['tools'] == 2 and 'toolResultLines' not in saved_ui, saved_ui
                # Quick commands stay on the alternate screen and retain both
                # output streams, partial lines, and failure status.
                send('!pwd\r')
                wait_for(str(root))
                assert str(root) in '\n'.join(output()), screen
                assert b'\x1b[?1049l' not in captured and b'\x1b[?1049h' not in captured, captured
                send('!uname\r')
                wait_for(platform.system())
                assert platform.system() in '\n'.join(output()), screen
                assert b'\x1b[?1049l' not in captured and b'\x1b[?1049h' not in captured, captured
                send("!printf 'BUFFER_STDOUT\\n'; printf 'BUFFER_STDERR\\n' >&2; exit 7\r")
                wait_for('exit status 7')
                assert all(text in '\n'.join(output())
                           for text in ('BUFFER_STDOUT', 'BUFFER_STDERR')), screen
                assert b'\x1b[?1049l' not in captured and b'\x1b[?1049h' not in captured, captured
                send("!printf 'BUFFER_PARTIAL'\r")
                wait_for('BUFFER_PARTIAL')
                assert 'BUFFER_PARTIAL' in '\n'.join(output()), screen
                assert b'\x1b[?1049l' not in captured and b'\x1b[?1049h' not in captured, captured
                # Slower commands hand over the terminal and replay output
                # captured during the grace period before forwarding live data.
                send("!printf 'BEFORE_HANDOFF\\n'; sleep 0.3; printf 'AFTER_HANDOFF\\n'\r")
                wait_for('\x1b[?1049h')
                assert b'\x1b[?1049l' in captured, captured
                assert all(text in '\n'.join(output())
                           for text in ('BEFORE_HANDOFF', 'AFTER_HANDOFF')), screen
                send(f'!{sys.executable} {shell}\r')
                wait_for('SHELL_INPUT_READY')
                assert b'\x1b[?1049l' in captured, captured
                send('interactive')
                wait_for('\x1b[?1049h')
                assert 'SHELL_REPLY_interactive' in '\n'.join(output()), screen
                # A later redraw must retain the shell output too.
                send('\x0c')
                read_for()
                assert 'SHELL_REPLY_interactive' in '\n'.join(output()), screen
                # Alternate-screen programs stay live while running, but their
                # frames must never be replayed into the transcript after exit.
                for mode in ('47', '1047', '1049', '1;1049;25'):
                    send(f'!{sys.executable} {fullscreen} "{mode}"\r')
                    wait_for('FULLSCREEN_READY')
                    assert f'FULLSCREEN_FRAME_{mode}'.encode() in captured, captured
                    send('q')
                    wait_for('\x1b[?2004h')
                    assert b'FULLSCREEN_FRAME_' not in captured, captured
                    send('\x0c')
                    read_for()
                    assert 'FULLSCREEN_FRAME_' not in '\n'.join(output()), screen
                # A full-screen program can also exit during the grace period.
                send(f'!{sys.executable} {fullscreen} 1049 quick\r')
                wait_for('\x1b[?2004h')
                assert b'FULLSCREEN_FRAME_' not in captured, captured
                send('buffer-test\r')
                chunks.put(''.join(f'ROW{i:02d} content for scrolling\n' for i in range(70)))
                wait_for('ROW69')
                # Default scrolling uses the full width and reports position
                # without a scrollbar. Returning to latest clears the percentage.
                assert not scrollbar_spans, scrollbar_spans
                send('\x1b[60;5u')
                wait_for('↑ 0%')
                assert '↑ 0%' in screen[rows - 1], screen
                assert not scrollbar_spans, scrollbar_spans
                column = screen[rows - 1].index('%') + 1
                send(f'\x1b[<0;{column};{rows-1}M\x1b[<0;{column};{rows-1}m')
                wait_for('ROW69')
                assert not re.search(r'↑ \d+%', screen[rows - 1]), screen
                # Keep coverage for users who explicitly enable the scrollbar.
                send('/set ui.scrollbar 1\r')
                wait_for('Set ui.scrollbar = 1.')
                send('\x1b[200~draft first\ndraft last\x1b[201~')
                wait_for('draft last')
                assert 'draft first' in screen[rows - 1] and 'draft last' in screen[rows], screen
                assert 'ROW69' in '\n'.join(output()), screen
                # Ctrl+B and Ctrl+F move the cursor within the prompt.
                send('\x02!\x06?')
                wait_for('draft las!t?')
                assert 'draft las!t?' in screen[rows], screen
                send('\x7f\x02\x7f\x06')
                wait_for('draft last')
                # Ctrl+< / Ctrl+Shift+> jump to the boundaries without editing
                # the draft. Cover CSI-u, kitty shifted keys and modifyOtherKeys.
                for start, end in (
                    ('\x1b[60;5u', '\x1b[62;6u'),
                    ('\x1b[44:60;6u', '\x1b[46:62;6u'),
                    ('\x1b[44;6u', '\x1b[46;6u'),
                    ('\x1b[27;5;60~', '\x1b[27;6;62~'),
                ):
                    send(start)
                    wait_until(lambda: '↑ 0%' in screen[rows - 2], 'scroll to top')
                    assert scrollbar[2] == '44', scrollbar
                    assert 'ROW69' not in '\n'.join(output()), screen
                    assert '↑ 0%' in screen[rows - 2], screen
                    assert 'draft first' in screen[rows - 1] and 'draft last' in screen[rows], screen
                    top = output()
                    send(start)
                    read_for()
                    assert output() == top, (top, output())
                    send(end)
                    wait_until(lambda: 'ROW69' in '\n'.join(output()), 'last row')
                    assert 'ROW69' in '\n'.join(output()), screen
                    assert not re.search(r'↑ \d+%', screen[rows - 2]), screen
                    assert 'draft first' in screen[rows - 1] and 'draft last' in screen[rows], screen
                # Releases and unrelated modifiers must not trigger a jump.
                previous = output()
                send('\x1b[60;5:3u\x1b[60;7u')
                read_for()
                assert output() == previous, (previous, output())
                send('\x1b[5~')
                read_for()
                previous = output()
                assert 'ROW69' not in '\n'.join(previous), screen
                assert re.search(r'↑ \d+%', screen[rows - 2]), screen
                assert 'draft last' in screen[rows], screen

                row = next(row for row in range(2, rows - 3) if screen.get(row, '').startswith('ROW'))
                drag = f'\x1b[<0;5;{row + 1}M\x1b[<32;7;{row}M\x1b[<0;7;{row}m'
                selection_hint = 'Ctrl+C copy · Esc cancel'
                # Escape and a transcript click clear the selection and its
                # shortcuts while preserving the transcript and draft.
                for dismiss in ('\x1b', '\x1b[27u', '\x1b[<0;10;5M\x1b[<0;10;5m'):
                    send(drag)
                    wait_for(selection_hint)
                    assert selection_hint in screen[rows - 2], screen
                    send(dismiss)
                    wait_for('draft last')
                    assert selection_hint not in screen[rows - 2], screen
                    assert output() == previous, screen
                    assert 'draft first' in screen[rows - 1] and 'draft last' in screen[rows], screen

                # Drag backward across two transcript rows and copy the selection.
                # The PTY acts as the clipboard receiver for a remote session.
                expected = screen[row][6:].rstrip() + '\n' + screen[row + 1][:5]
                send(drag + '\x03')
                wait_for('\x1b]52;c;')
                clipboard = re.search(rb'\x1b\]52;c;([A-Za-z0-9+/=]+)\x07', captured)
                assert clipboard and base64.b64decode(clipboard[1]).decode() == expected, captured
                assert selection_hint not in screen[rows - 2], screen
                assert output() == previous and 'draft last' in screen[rows], screen

                # Hold one drag past either edge without sending more motion reports.
                # Copy must include the newly revealed rows and the offscreen anchor.
                fixture_rows = [(index, int(text[3:5])) for index, text in enumerate(previous, 2)
                                if text.startswith('ROW')]
                first_row, first = fixture_rows[0]
                last_row, last = fixture_rows[-1]
                for upward, row, anchor, revealed, edge in (
                    (True, last_row, last, first - 3, 1),
                    (False, first_row, first, last + 3, rows - 2),
                ):
                    column = 5 if upward else 7
                    send(f'\x1b[<0;{column};{row}M\x1b[<32;10;{edge}M')
                    wait_for(f'ROW{revealed:02d} content for scrolling')
                    send(f'\x1b[<0;10;{edge}m\x03')
                    wait_for('\x1b]52;c;')
                    clipboard = re.search(rb'\x1b\]52;c;([A-Za-z0-9+/=]+)\x07', captured)
                    assert clipboard, captured
                    copied = base64.b64decode(clipboard[1]).decode().splitlines()
                    if upward:
                        expected = [f'ROW{i:02d} content for scrolling' for i in range(revealed, anchor)]
                        expected.append(f'ROW{anchor:02d}')
                        assert copied[-len(expected):] == expected, copied
                    else:
                        expected = ['content for scrolling'] + [
                            f'ROW{i:02d} content for scrolling' for i in range(anchor + 1, revealed + 1)]
                        assert copied[:len(expected)] == expected, copied
                    send('\x1b[62;6u')
                    wait_for('ROW69')
                    send('\x1b[5~')
                    wait_for(previous[0].strip())
                    assert output() == previous and 'draft last' in screen[rows], screen

                # The reserved last column is a two-color, proportional scrollbar.
                track = range(2, rows - 2)
                handles = [row for row in track if scrollbar.get(row) == '44']
                assert 0 < len(handles) < len(track), scrollbar
                assert all(scrollbar.get(row) in ('44', '48;2;0;34;68') for row in track), scrollbar
                grab = handles[len(handles) // 2]
                send(f'\x1b[<0;{columns};{grab}M')
                read_for()
                assert output() == previous, screen  # Grabbing must not jump.
                send(f'\x1b[<0;{columns};{grab}m')
                read_for()
                assert output() == previous, screen  # Releasing in place must not jump either.
                send(f'\x1b[<0;{columns};{grab}M')
                read_for()
                send(f'\x1b[<32;{columns - 5};2M\x1b[<0;{columns - 5};2m')
                read_for()
                assert output() != previous and scrollbar[2] == '44', screen
                assert 'draft last' in screen[rows], screen
                # Clicking below the handle resumes following at the bottom.
                send(f'\x1b[<0;{columns};{rows - 3}M\x1b[<0;{columns};{rows - 3}m')
                read_for()
                assert 'ROW69' in '\n'.join(output()), screen
                send(f'\x1b[<32;{columns};2M')  # Released drags are ignored.
                read_for()
                assert 'ROW69' in '\n'.join(output()), screen
                send('\x1b[5~')
                read_for()
                previous = output()

                # Live output must not displace history or the unfinished draft.
                captured.clear()
                chunks.put('NEW OUTPUT WHILE SCROLLED\n')
                read_for(.4)
                assert output() == previous, (previous, output())
                assert 'draft last' in screen[rows], screen

                send('\x1b[<64;10;5M')
                read_for()
                assert output()[1:] == previous[:-1], (previous, output())
                send('\x1b[<65;10;5M')
                read_for()
                assert output() == previous, (previous, output())
                # Queued reports may share a frame, but every step must apply
                # and the final viewport must paint even without another key.
                send('\x1b[<64;10;5M' * 5)
                read_for()
                assert output()[5:] == previous[:-5], (previous, output())
                send('\x1b[<65;10;5M' * 5)
                read_for()
                assert output() == previous, (previous, output())
                send(('\x1b[<64;10;5M' + '\x1b[<65;10;5M') * 5)
                read_for()
                assert output() == previous, (previous, output())
                # Click/release packets must be consumed without editing input.
                send('\x1b[<0;10;5M\x1b[<0;10;5m\x1b[M' + chr(32) + chr(42) + chr(37))
                read_for()
                assert 'draft last' in screen[rows], screen

                # Reflow while browsing, and then restore the original width.
                for new_rows, new_columns in ((16, 22), (24, 80)):
                    rows, columns = new_rows, new_columns
                    screen.clear()
                    fcntl.ioctl(master, termios.TIOCSWINSZ,
                                struct.pack('HHHH', rows, columns, 0, 0))
                    os.kill(process.pid, signal.SIGWINCH)
                    deadline = time.monotonic() + 12
                    while 'ROW' not in screen.get(2, '') or 'draft last' not in screen.get(rows, ''):
                        assert process.poll() is None and time.monotonic() < deadline, screen
                        read_for(.05)
                assert output() == previous, (previous, output())

                # Kitty Page Down follows the same navigation path as CSI 6~.
                send('\x1b[57355u' * 10)
                wait_for('NEW OUTPUT WHILE SCROLLED')
                assert not re.search(r'↑ \d+%', screen[rows - 2]), screen
                send('\x1b[57354u')
                read_for()
                assert re.search(r'↑ \d+%', screen[rows - 2]), screen
                send('\x0c')
                wait_for('NEW OUTPUT WHILE SCROLLED')
                assert 'draft last' in screen[rows], screen

                # Clear the display during streaming, then keep receiving output.
                send('\x7f' * len('draft first\ndraft last') + '/clear\r')
                wait_for('\x1b[2J')
                assert not any(line.strip() for line in output()), screen
                send('\x0c')
                read_for()
                assert not any(line.strip() for line in output()), screen
                assert not scrollbar_spans, scrollbar_spans
                chunks.put('AFTER_CLEAR\n')
                wait_for('AFTER_CLEAR')

                chunks.put(None)
                wait_for('✓ took')
                # A new wheel step applies immediately and is saved. Invalid
                # values leave the last configured step intact.
                send('/set ui.scroll=3\r')
                wait_for('Set ui.scroll = 3.')
                for invalid in ('0', '-1', 'nope', '1.5'):
                    send(f'/set ui.scroll={invalid}\r')
                    wait_for('Usage: /set ui.scroll <positive integer>')
                    assert json.loads(config.read_text())['ui']['scroll'] == 3
                send('scroll-step-test\r')
                chunks.put(''.join(f'STEP_ROW{i:02d}\n' for i in range(70)))
                chunks.put(None)
                wait_for('STEP_ROW69')
                wait_for('✓ took')
                for width in (0, 2, 4, -1, -3, 1):
                    send(f'/set ui.scrollbar={width}\r')
                    wait_for(f'Set ui.scrollbar = {width}.')
                    assert json.loads(config.read_text())['ui']['scrollbar'] == width
                    if width:
                        start = 1 if width < 0 else columns - width + 1
                        end = start + abs(width) - 1
                        assert all(scrollbar_spans.get(row) == (start, abs(width))
                                   for row in range(2, rows - 1)), scrollbar_spans
                        # Both edges of a wider scrollbar respond to clicks.
                        send(f'\x1b[<0;{start};2M\x1b[<0;{start};2m')
                        wait_until(lambda: scrollbar.get(2) == '44', 'scrollbar at top')
                        send(f'\x1b[<0;{end};{rows-2}M\x1b[<0;{end};{rows-2}m')
                        wait_until(lambda: 'STEP_ROW69' in '\n'.join(output()), 'bottom')
                    else:
                        assert not scrollbar_spans, scrollbar_spans
                        previous = output()
                        send(f'\x1b[<0;{columns};2M\x1b[<32;{columns};{rows-2}M\x1b[<0;{columns};{rows-2}m')
                        read_for()
                        assert output() == previous, screen
                for invalid in ('nope', '1.5', '99999999999999999999'):
                    send(f'/set ui.scrollbar={invalid}\r')
                    wait_for('Usage: /set ui.scrollbar <integer: positive right, negative left, 0 hidden>')
                    assert json.loads(config.read_text())['ui']['scrollbar'] == 1
                send('\x1b[5~')
                read_for()
                previous = output()
                for up, down in (
                        ('\x1b[<64;10;5M', '\x1b[<65;10;5M'),
                        ('\x1b[M' + chr(96) + chr(42) + chr(37),
                         '\x1b[M' + chr(97) + chr(42) + chr(37))):
                    send(up)
                    wait_until(lambda: output()[3:] == previous[:-3], 'three rows up')
                    send(down)
                    wait_until(lambda: output() == previous, 'return to previous rows')
                send('\x0c')
                read_for()
                send('\x03')
                wait_for('Nothing to cancel.')
                # External editors leave and re-enter the alternate screen.
                send('/edit user buffer-test\r')
                wait_for('\x1b[?1049l')
                wait_for('\x1b[?1049h')
                assert b'\x1b[?1000l' in captured and b'\x1b[?1000h' in captured, captured
                send('/set ui.mode classic\r')
                wait_for('\x1b[?1049l')
                assert json.loads(config.read_text())['ui']['mode'] == 'classic'
                send('/set ui.mode buffer\r')
                wait_for('\x1b[?1049h')
                # Command Markdown is retained as a complete, independent block.
                # Resizing must lay out its table again, rather than wrap old borders.
                rows, columns = 60, 100
                fcntl.ioctl(master, termios.TIOCSWINSZ,
                            struct.pack('HHHH', rows, columns, 0, 0))
                os.kill(process.pid, signal.SIGWINCH)
                read_for()
                send('/set ui.markdown on\r')
                wait_for('Set ui.markdown = on.')
                send('/clear\r')
                wait_for('\x1b[2J')
                send('/model -chat\r')
                wait_for('Current models')
                wait_for('Changes are saved.')
                wide = '\n'.join(output())
                assert 'Effort' in wide and 'mock::fixture' in wide, screen
                assert '| ---' not in wide and '`/model' not in wide, screen
                for columns in (48, 100):
                    screen.clear()
                    fcntl.ioctl(master, termios.TIOCSWINSZ,
                                struct.pack('HHHH', rows, columns, 0, 0))
                    os.kill(process.pid, signal.SIGWINCH)
                    read_for()
                    visible = '\n'.join(output())
                    assert 'Current models' in visible and 'Effort' in visible, screen
                    assert '| ---' not in visible, screen
                    if columns == 100:
                        assert 'mock::fixture' in visible, screen
                send('/set ui.markdown off\r')
                wait_for('Set ui.markdown = off.')
                assert '| Task | Model | Agent | Effort |' in '\n'.join(output()), screen
                send('/set ui.markdown on\r')
                wait_for('Set ui.markdown = on.')
                assert '| ---' not in '\n'.join(output()), screen
                send('/clear\r')
                wait_for('\x1b[2J')
                send('command-during-stream\r')
                chunks.put('BEFORE_COMMAND\n')
                wait_for('BEFORE_COMMAND')
                send('/model -chat\r')
                wait_for('Changes are saved.')
                chunks.put('AFTER_COMMAND\n')
                chunks.put(None)
                wait_for('✓ took')
                visible = '\n'.join(output())
                assert visible.index('BEFORE_COMMAND') < visible.index('Current models'), screen
                assert visible.index('Current models') < visible.index('AFTER_COMMAND'), screen
                # Navigation owns the keys until selection or cancellation. The
                # model ID is preserved even when the catalog contains spaces.
                send('/model\r')
                wait_for('Select a model')
                send('j')
                wait_for('› fixture alt')
                send('\x1b')
                wait_for('> ')
                assert json.loads(config.read_text())['agents'][0]['model'] == 'fixture'
                send('/model\r')
                wait_for('Select a model')
                send('\x1b[<65;10;5M')
                wait_for('› fixture alt')
                send('\x1b[<64;10;5M')
                wait_for('› fixture  ')
                send('/junk')
                wait_for('Filter / junk')
                wait_for('No matching items')
                send('\r\x15ALT FIXTURE')
                wait_for('› fixture alt')
                send('\r')
                wait_for('Model: mock::fixture alt')
                assert json.loads(config.read_text())['agents'][0]['model'] == 'fixture alt'
                send('/provider\r')
                wait_for('Select a provider')
                send('jk\x1b[B\r')
                wait_for('Provider: mock-alt')
                agent = json.loads(config.read_text())['agents'][0]
                assert agent['provider'] == 'mock-alt' and agent['model'] == 'backup', agent
                # A light status bar must use the theme's dark foreground,
                # rather than the terminal's default (often white) text.
                send('/set ui.color light\r')
                wait_for('Set ui.color = light.')
                send('/theme use colit\r')
                wait_for("Applied theme 'colit'.")
                assert '38;2;51;51;51' in styled_screen[rows - 1], styled_screen[rows - 1]
                assert '48;2;243;243;243' in styled_screen[rows - 1], styled_screen[rows - 1]
                saved_colors = config.read_text()
                # A theme preview recolors the conversation text; its background
                # only fills the /view split, so the transcript keeps the
                # terminal background while a picker choice is previewed.
                sand_foreground = '38;2;70;58;40'
                send('/theme\r')
                wait_for('Select a theme')
                popup = captured.decode(errors='replace')
                moves = list(MOVE.finditer(popup))
                footer = next(
                    int(move[1]) for move, following in zip(moves, moves[1:])
                    if '╰' in popup[move.end():following.start()]
                    and 'Enter · Esc' in popup[move.end():following.start()]
                )
                assert footer <= 7, popup
                def previewed():
                    return any(sand_foreground in styled_screen.get(row, '')
                               for row in range(footer + 1, rows - 1))

                send('\x1b[B')
                wait_for(sand_foreground)
                assert previewed(), styled_screen
                assert config.read_text() == saved_colors
                send('\x1b[A')
                read_for()
                assert not previewed(), styled_screen
                send('\x1b[B')
                read_for()
                assert previewed(), styled_screen
                send('\x1b')
                read_for()
                assert not previewed(), styled_screen
                assert '48;2;243;243;243' in styled_screen[rows - 1], styled_screen[rows - 1]
                assert config.read_text() == saved_colors
                send('/theme\r')
                wait_for('Select a theme')
                send('\x1b[B\r')
                wait_for("Applied theme 'sand'.")
                send('/theme color bgcolor\r')
                wait_for('bgcolor = #f6eedb')
                # Toggle a filtered skill twice without leaving the dialog.
                for name in ('alpha', 'beta'):
                    folder = root / 'home/skills' / name
                    folder.mkdir(parents=True)
                    (folder / 'SKILL.md').write_text(f'---\nname: {name}\ndescription: Do {name}\n---\nHello\n')
                send('/skills\r')
                wait_for('Skills for main')
                send('/beta')
                wait_for('› [ ] beta')
                send(' ')
                wait_for('› [x] beta')
                assert 'skills_beta' in json.loads(config.read_text())['agents'][0]['toolNames']
                send('\r')
                wait_for('› [ ] beta')
                assert json.loads(config.read_text())['agents'][0]['toolPolicy']['tools']['skills_beta'] == 'disabled'
                send('\x1b')
                wait_for('> ')
                # Group defaults respect individual overrides, including the disabled skill above.
                send('/tools\r')
                wait_for('Tool groups for main')
                send('/skills')
                wait_for('› runtime/skills')
                send(' ')
                wait_for('default on · 1/2 enabled')
                send('\r')
                wait_for('[x] skills_alpha')
                wait_for('[ ] skills_beta')
                send('/beta\r')
                wait_for('[x] skills_beta')
                send('\x1b')
                wait_for('default on · 2/2 enabled')
                send('\x1b')
                wait_for('> ')
                # Server connections are global, member overrides belong to this agent.
                send('/mcp\r')
                wait_for('fixture · disabled')
                send(' ')
                wait_for('fixture · connected · 2/2 tools enabled')
                send('\r')
                wait_for('[x] external::read')
                send('/search ')
                wait_for('[ ] external::search')
                send('\x1b')
                wait_for('fixture · connected · 1/2 tools enabled')
                send(' ')
                wait_for('fixture · disabled')
                saved = json.loads(config.read_text())
                assert not saved['mcpServers'][0]['enabled']
                assert saved['agents'][0]['toolPolicy']['tools']['external::search'] == 'disabled'
                send('\x1b')
                wait_for('> ')
                send('/set\r')
                wait_for('Select a setting')
                send('/export.tools\r')
                wait_for('Set export.tools')
                wait_for('› off')
                send(' ')
                wait_for('› on')
                send('\r')
                wait_for('› export.tools = on')
                assert json.loads(config.read_text())['documentExport']['includeToolCalls']
                send('\x15ui.scroll\r')
                wait_for('Set ui.scroll')
                before_scroll = config.read_text()
                send('\x159\x1b')
                wait_for('Filter / ui.scroll')
                assert config.read_text() == before_scroll
                send('\r')
                wait_for('Set ui.scroll')
                send('\x1512\x1b[D\x7f\x05++\r')
                wait_for('› ui.scroll = 4')
                assert json.loads(config.read_text())['ui']['scroll'] == 4
                send('\r')
                wait_for('Set ui.scroll')
                send('--\r')
                wait_for('› ui.scroll = 2')
                assert json.loads(config.read_text())['ui']['scroll'] == 2
                send('\r')
                wait_for('Set ui.scroll')
                send('\x150\r')
                wait_for('Usage: /set ui.scroll <positive integer>')
                assert json.loads(config.read_text())['ui']['scroll'] == 2
                send('\x15ui.toolcalls\r')
                wait_for('truncate · first · positive line count')
                send('\x1b')
                wait_for('Filter / ui.toolcalls')
                send('\x1b')
                wait_for('> ')
                send('/help ui.toolc\t\r')
                wait_for('Use any positive line count.')
                send('q')
                wait_for('> ')
                send('/set ui.toolc\t\t\r')
                wait_for('Set ui.toolcalls = 5.')
                send('/exit\r')
                deadline = time.monotonic() + 10
                while process.poll() is None:
                    read_for(.05)
                    assert time.monotonic() < deadline, 'exit timed out'
                assert process.returncode == 0
                assert b'\x1b[?1000l' in captured and b'\x1b[?1049l' in captured, captured
                assert termios.tcgetattr(master) == original, 'raw tty mode leaked on exit'
                assert not keyboard.alternate and keyboard.stacks == {False: [0], True: [0]}, keyboard.stacks
                print('PASS buffer: thinking, markdown, tool settings, Ctrl+B/F editing, Page Up/Down, configurable wheel steps, mouse packets, live history anchor, wrapped typing, single-row editing, fixed multiline draft, '
                      'resize, follow, mode persistence, shell output and input, editor handoff '
                      'and terminal cleanup')
            finally:
                chunks.put(None)
                if process.poll() is None:
                    process.kill()
                    process.wait()
                os.close(master)
    finally:
        server.shutdown()
        server.server_close()


if __name__ == '__main__':
    main(str(Path(sys.argv[1]).resolve()))
