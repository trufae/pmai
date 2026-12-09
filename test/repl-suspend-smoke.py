#!/usr/bin/env python3
"""Exercise Ctrl+Z/fg through a job-controlling shell, without a network provider."""
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shlex
import shutil
import signal
import struct
import sys
import tempfile
import termios
import time


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix='pmai-suspend-') as directory:
        root = Path(directory) / 'repo'
        root.mkdir()
        prompt = f'{root.name}> '
        config = root / 'config.json'
        config.write_text(json.dumps({
            'version': 1, 'defaultAgent': 'smoke',
            'providers': [{'id': name, 'kind': 'hello'} for name in ('offline', 'other')],
            'agents': [{'id': 'smoke', 'provider': 'offline', 'model': 'hello',
                        'toolGroupNames': [], 'enabled': True}],
            'memory': {'enabled': False, 'scope': 'project'},
            'ui': {'mode': 'classic'},
            'use': {'plan': False},
        }))
        editor = root / 'editor.py'
        editor.write_text('''import json, pathlib, signal, sys
root = pathlib.Path(__file__).parent
count = root / 'editor-count'
number = int(count.read_text()) + 1 if count.exists() else 1
count.write_text(str(number))
blocked = signal.pthread_sigmask(signal.SIG_BLOCK, [])
assert not blocked.intersection({signal.SIGINT, signal.SIGTSTP, signal.SIGTTIN, signal.SIGTTOU}), blocked
assert all(signal.getsignal(number) != signal.SIG_IGN
           for number in (signal.SIGINT, signal.SIGTSTP, signal.SIGTTIN, signal.SIGTTOU))
path = pathlib.Path(sys.argv[1])
(root / ('seen-' + str(number))).write_bytes(path.read_bytes())
print('EDITOR_READY_' + str(number), flush=True)
action = input()
if action == 'save':
    path.write_bytes((root / 'next-provider').read_bytes())
elif action == 'fail':
    sys.exit(7)
''')
        # A child in an isolated session alone has no shell to implement fg;
        # an orphaned process group can even discard SIGTSTP entirely.
        pid, master = pty.fork()
        if pid == 0:
            os.chdir(root)
            env = {k: v for k, v in os.environ.items()
                   if not k.startswith(('PMAI_', 'MAI_', 'OPENAI_'))}
            env.update(TERM='xterm-256color', PS1='SHELL_READY> ',
                       PROMPT_COMMAND='', LC_ALL='C', EDITOR=shlex.join([sys.executable, str(editor)]))
            env.pop('NO_COLOR', None)
            os.execvpe('bash', ['bash', '--noprofile', '--norc', '-i'], env)

        output = bytearray()
        job_pid = None

        def send(data):
            os.write(master, data)

        def wait_for(text):
            needle = text.encode()
            deadline = time.monotonic() + 15
            while (index := output.find(needle)) < 0:
                assert time.monotonic() < deadline, (text, output.decode(errors='replace'))
                if select.select([master], [], [], .1)[0]:
                    output.extend(os.read(master, 65536))
            end = index + len(needle)
            captured = bytes(output[:end])
            del output[:end]
            return captured

        def wait_for_foreground():
            deadline = time.monotonic() + 15
            while os.tcgetpgrp(master) != job_pid:
                assert time.monotonic() < deadline, output.decode(errors='replace')
                if select.select([master], [], [], .01)[0]:
                    output.extend(os.read(master, 65536))

        def vim_command(events):
            path = str(events).replace("'", "''")
            return shlex.join([
                'vim', '-Nu', 'NONE', '-n', '-i', 'NONE',
                '-c', f"autocmd VimEnter,VimResume * call writefile(['ready'], '{path}', 'a')",
            ])

        def wait_for_vim(events, count):
            deadline = time.monotonic() + 15
            while not events.exists() or len(events.read_text().splitlines()) < count:
                assert time.monotonic() < deadline, (events.name, count, output.decode(errors='replace'))
                if select.select([master], [], [], .1)[0]:
                    output.extend(os.read(master, 65536))

        def suspend_vim_twice(events):
            for count in (2, 3):
                send(b'\x1a')
                wait_for('Stopped')
                wait_for('SHELL_READY> ')
                assert termios.tcgetattr(master) == cooked
                send(b'fg\n')
                wait_for(command)
                # Bash can foreground pmai before Vim has restored its input mode.
                wait_for_vim(events, count)

        try:
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 100, 0, 0))
            wait_for('SHELL_READY> ')
            # Disable bash's line editor, so shell termios are directly testable.
            send(b'set +o emacs; set +o vi\n')
            wait_for('SHELL_READY> ')
            cooked = termios.tcgetattr(master)
            command = shlex.join([binary, '--config', str(config), '--home',
                                  str(root / 'home'), '--no-stream', '--no-markdown'])
            send(command.encode() + b'\n')
            wait_for(prompt)
            job_pid = os.tcgetpgrp(master)
            assert job_pid != pid, 'pmai must have its own foreground process group'

            # Finish the current word before offering its arguments. Commands
            # inferred from longer candidates must appear only once in the menu.
            # Clear drafts with Ctrl+W: Ctrl+C can cancel a preceding command
            # whose result was printed before its foreground task finished.
            for prefix, options in (
                ('/model', ('/model', '/models', '/model')),
                ('/edit memory', ('memory', 'memory-prompt', 'memory')),
            ):
                send(prefix.encode())
                for option in options:
                    send(b'\t')
                    wait_for(f'\x1b[97;44m{option}\x1b[0m')
                send(b'\x17' * len(prefix.split()))
            send(b'/model \t')
            wait_for('-approval\x1b[0m')
            send(b'\x17\x17')
            send(b'/mcp \t')
            wait_for('\x1b[97;44madd\x1b[0m')
            send(b'\x17\x17')
            print('PASS: command and argument completion respects word boundaries')

            # Every Tab applies the highlighted item, including items which
            # were offscreen. Enter must submit that item, and editing resets
            # the menu instead of retaining the old completion candidates.
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 32, 0, 0))
            send(b'/set tool.calling ')
            for option in ('automatic', 'json', 'native', 'off', 'text', 'xml', 'automatic', 'json'):
                send(b'\t')
                wait_for(f'\x1b[97;44m{option}\x1b[0m')
            send(b'\r')
            wait_for('Set tool.calling = json')
            send(b'/set tool.calling \t')
            wait_for('\x1b[97;44mautomatic\x1b[0m')
            send(b'\x7f\t\r')
            wait_for('Set tool.calling = automatic')
            send(b'/provider use o\t')
            wait_for('/provider use offline')
            send(b'\t')
            wait_for('/provider use other')
            send(b'\r')
            wait_for('Provider: other (saved for agent smoke)')
            send(b'/edit provider\t')
            wait_for('/edit provider \x1b[0m')
            send(b'o\t')
            wait_for('/edit provider offline')
            send(b'\t')
            wait_for('/edit provider other')
            send(b'\x17\x17\x17')
            send(b'/edit provider o\t')
            wait_for('/edit provider offline')
            send(b'\x17\x17\x17')
            print('PASS: completion selection, wraparound, narrow rows and editing')

            # Shift+Tab reverses the same menu, including its first selection
            # and wraparound. Exercise legacy, Kitty and modifyOtherKeys forms
            # on both terminal surfaces while the menu is narrower than its items.
            for mode in ('classic', 'buffer'):
                send(f'/set ui.mode {mode}\r'.encode())
                wait_for(f'Set ui.mode = {mode}')
                for backtab in (b'\x1b[Z', b'\x1b[9;2u', b'\x1b[27;2;9~'):
                    send(b'/set tool.calling ')
                    for key, option in (
                            (backtab, 'xml'), (backtab, 'text'), (b'\t', 'xml'),
                            (b'\t', 'automatic'), (backtab, 'xml'), (backtab, 'text'),
                            (backtab, 'off'), (backtab, 'native'), (backtab, 'json'), (backtab, 'automatic'),
                            (backtab, 'xml'), (b'\t', 'automatic')):
                        send(key)
                        wait_for(f'\x1b[97;44m{option}\x1b[0m')
                    send(b'\r')
                    wait_for('Set tool.calling = automatic')
                send(b'/model\x1b[Z')
                wait_for('\x1b[97;44m/models\x1b[0m')
                send(b'\x1b[Z')
                wait_for('\x1b[97;44m/model\x1b[0m')
                send(b's\x1b[Z')
                wait_for('/models \x1b[0m')
                send(b'\x17')
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 100, 0, 0))
            send(b'/provider add list http://127.0.0.1:1/v1 --kind hello\r')
            wait_for("Provider 'list' saved.")
            send(b'/provider use li\t\r')
            wait_for('Provider: list (saved for agent smoke)')
            send(b'/provider rename list add\r')
            wait_for("Provider 'list' renamed to 'add'")
            send(b'/provider use ad\t\r')
            wait_for('Provider: add (saved for agent smoke)')
            send(b'/provider use other\r')
            wait_for('Provider: other (saved for agent smoke)')
            send(b'/provider del add\r')
            wait_for("Provider 'add' removed")
            send(b'/provider use ad\t\r')
            wait_for("Unknown provider 'ad'")
            send(b'/set ui.mode classic\r')
            wait_for('Set ui.mode = classic')
            print('PASS: Shift+Tab selects previous completions in classic and buffer modes')

            for cycle in range(8):
                # Keep an unfinished line across suspension and a shell command.
                prefix = f'resume-{cycle}'
                send(prefix.encode())
                wait_for(prefix)
                send(b'\x1a')
                wait_for('Stopped')
                wait_for('SHELL_READY> ')
                assert termios.tcgetattr(master) == cooked, 'shell tty was not restored'
                send(b'echo SHELL_WORKS\n')
                wait_for('SHELL_READY> ')
                fcntl.ioctl(master, termios.TIOCSWINSZ,
                            struct.pack('HHHH', 32 + cycle, 90 + cycle, 0, 0))
                send(b'fg\n')
                wait_for(prompt)
                raw = termios.tcgetattr(master)
                assert not raw[3] & (termios.ICANON | termios.ECHO | termios.ISIG), raw
                assert not raw[0] & (termios.ICRNL | termios.IXON), raw
                # Editing and Enter must work, with the original draft retained.
                send(b'x\x7f-ok\r')
                wait_for(f'Hello from MaiCore: {prefix}-ok')
                # The persistent prompt is redrawn as soon as Enter is accepted,
                # before the response arrives. Waiting for it after the response
                # races with that redraw and times out even though the editor is
                # ready. Synchronize on the turn-completion note instead.
                wait_for('✓ took')

            print('PASS: 8 Ctrl+Z/fg cycles preserve input, editing, Enter and shell termios')

            # Blank chat input is ignored, but heredoc blank/space-only lines
            # belong to the message and must survive in both terminal modes.
            for mode in ('classic', 'buffer'):
                send(f'/set ui.mode {mode}\r'.encode())
                wait_for(f'Set ui.mode = {mode}')
                send(b'\r\r<<END\r')
                wait_for('...> ')
                for line in (b'first', b'', b'  ', b'last'):
                    send(line + b'\r')
                    wait_for('...> ')
                send(b'END\r')
                wait_for('Hello from MaiCore: first')
                wait_for('✓ took')
                exported = root / f'heredoc-{mode}.json'
                send(f'/export json {exported}\r'.encode())
                deadline = time.monotonic() + 15
                while not exported.exists() or exported.stat().st_size == 0:
                    assert time.monotonic() < deadline, output.decode(errors='replace')
                    if select.select([master], [], [], .1)[0]:
                        output.extend(os.read(master, 65536))
                assert json.dumps('first\n\n  \nlast') in exported.read_text(), exported.read_text()
            send(b'/set ui.mode classic\r')
            wait_for('Set ui.mode = classic')
            print('PASS: blank Enter keeps chat idle and heredoc lines intact')

            # An editor must inherit normal signals even when launched from a
            # Swift worker. Ctrl+Z must stop the whole job, including pmai.
            send(b'/edit provider other\r')
            wait_for('EDITOR_READY_1')
            for _ in range(2):
                send(b'\x1a')
                wait_for('Stopped')
                wait_for('SHELL_READY> ')
                assert termios.tcgetattr(master) == cooked
                send(b'echo EDITOR_SHELL_WORKS\n')
                wait_for('SHELL_READY> ')
                send(b'fg\n')
                # fg echoes the command before the resumed editor reads again.
                wait_for(command)
                wait_for_foreground()

            before = config.read_bytes()
            current = json.loads((root / 'seen-1').read_text())
            assert all(field in current for field in ('displayName', 'timeout', 'headers',
                                                      'headerEnvironment', 'options'))
            assert any('precedence' in line for line in current['_credentialHelp'])
            provider = {'id': 'other', 'kind': 'openAICompatible',
                        'baseURL': 'http://127.0.0.1:1/v1', 'defaultModel': 'draft-model'}
            invalid = [
                (json.dumps(provider | {'baseUrL': 'old'}), "Use 'baseURL' instead of 'baseUrL'"),
                (json.dumps(provider | {'timeout': 'old'}), 'positive number of seconds'),
                (json.dumps(provider | {'timeout': -1}), 'positive number of seconds'),
                (json.dumps(provider | {'headers': 3}), 'object of header names to string values'),
                (json.dumps(provider | {'headerEnvironment': {'X-Token': 'PMAI_UNSET_TEST_TOKEN'}}),
                 'Export PMAI_UNSET_TEST_TOKEN before starting pmai'),
                (json.dumps(provider | {'apiKeyFile': str(root / 'missing-key')}), 'read permissions'),
                (json.dumps(provider | {'kind': 'OpenAICompatible'}), "Check kind's spelling and case"),
                (json.dumps(provider | {'baseURL': 'old-url'}), 'Use the API endpoint'),
                (json.dumps({key: value for key, value in provider.items() if key != 'kind'}),
                 "Invalid value for 'kind'"),
                ('{"id": "other", bad', 'Check commas, matching braces'),
            ]
            for number, (draft, hint) in enumerate(invalid, 1):
                (root / 'next-provider').write_text(draft)
                send(b'save\n')
                wait_for(hint)
                wait_for('Press Enter to reopen the provider editor (Ctrl+C to cancel)> ')
                # No launch until Enter, and no invalid data persisted.
                time.sleep(.15)
                assert int((root / 'editor-count').read_text()) == number
                assert config.read_bytes() == before
                if number == 1:
                    # The retry prompt uses normal REPL job-control handling.
                    send(b'\x1a')
                    wait_for('Stopped')
                    wait_for('SHELL_READY> ')
                    assert termios.tcgetattr(master) == cooked
                    send(b'fg\n')
                    wait_for('Press Enter to reopen')
                send(b'\r')
                wait_for(f'EDITOR_READY_{number + 1}')
                assert (root / f'seen-{number + 1}').read_text() == draft

            (root / 'next-provider').write_text(json.dumps(provider))
            send(b'save\n')
            wait_for("Provider 'other' saved")
            wait_for('and reloaded.')
            saved = next(p for p in json.loads(config.read_text())['providers'] if p['id'] == 'other')
            # The legacy provider kind is accepted, then saved under its canonical name.
            assert saved == provider | {'kind': 'openai', 'headers': {}, 'headerEnvironment': {}, 'options': {}}, saved
            print('PASS: provider retry pauses, contextual hints, draft retention, save and Ctrl+Z/fg')

            # Ctrl+C and EOF at the error prompt cancel only the invalid edit.
            for number, cancel in ((12, b'\x03'), (13, b'\x04')):
                before = config.read_bytes()
                send(b'/edit provider other\r')
                wait_for(f'EDITOR_READY_{number}')
                (root / 'next-provider').write_text(json.dumps(provider | {'baseURL': 'bad'}))
                send(b'save\n')
                wait_for('Press Enter to reopen the provider editor (Ctrl+C to cancel)> ')
                send(cancel)
                wait_for('Provider edit canceled')
                assert config.read_bytes() == before
                assert int((root / 'editor-count').read_text()) == number

            # Closing a reopened invalid draft without changes cancels it.
            before = config.read_bytes()
            send(b'/edit provider other\r')
            wait_for('EDITOR_READY_14')
            send(b'save\n')
            wait_for('Press Enter to reopen the provider editor (Ctrl+C to cancel)> ')
            send(b'\r')
            wait_for('EDITOR_READY_15')
            send(b'quit\n')
            wait_for('Provider edit canceled')
            assert config.read_bytes() == before

            # Real Vim uses its own raw mode and suspend handler. Exercise that
            # path too, including modified buffer retention across fg.
            if shutil.which('vim'):
                ready = root / 'vim-ready'
                send(('/set ui.editor ' + vim_command(ready) + '\r').encode())
                wait_for('Set ui.editor =')
                send(b'/edit provider other\r')
                wait_for_vim(ready, 1)
                send(b'gg0i \x1b')
                suspend_vim_twice(ready)
                send(b':wq\r')
                wait_for("Provider 'other' saved")
                wait_for('and reloaded.')
                print('PASS: real Vim preserves its modified buffer through repeated Ctrl+Z/fg')

            # Shell escapes share the same launcher and must also recover
            # after a terminal interrupt or a nonzero editor exit.
            for mode in ('classic', 'buffer'):
                send(f'/set ui.mode {mode}\r'.encode())
                wait_for(f'Set ui.mode = {mode}')
                if mode == 'buffer':
                    wait_for(prompt)
                    send(b"!printf 'QUICK\\137TTY\\137OUTPUT\\n'\r")
                    quick = wait_for('QUICK_TTY_OUTPUT') + wait_for(prompt)
                    assert b'\x1b[?1049l' not in quick and b'\x1b[?1049h' not in quick, quick
                send(b'!kill -STOP $$; echo SHELL_RESUMED\r')
                wait_for('Stopped')
                wait_for('SHELL_READY> ')
                assert termios.tcgetattr(master) == cooked
                send(b'fg\n')
                wait_for('SHELL_RESUMED\r\n')
                wait_for_foreground()
                wait_for(prompt)
                send(b'!echo SLEEP_READY; exec sleep 30\r')
                wait_for('SLEEP_READY\r\n')
                send(b'\x03')
                wait_for('killed by signal 2')
                print(f'PASS: {mode} shell stop/resume and interrupt', flush=True)
            # A pipe may stop before requesting raw mode or a full-screen
            # display. Its buffered wait must still allow the shell to run fg.
            send(b'/version | kill -STOP 0; cat; echo PIPE_RESUMED\r')
            wait_for('Stopped')
            wait_for('SHELL_READY> ')
            assert termios.tcgetattr(master) == cooked
            send(b'fg\n')
            wait_for('PIPE_RESUMED\r\n')
            wait_for_foreground()
            wait_for(prompt)
            print('PASS: buffered slash-command pipe stop/resume', flush=True)
            if shutil.which('vim'):
                ready = root / 'shell-vim-ready'
                send((f'!{vim_command(ready)} shell-notes.txt\r').encode())
                wait_for('\x1b[?1049l')
                wait_for_vim(ready, 1)
                send(b'iSHELL_VIM_EDIT\x1b')
                suspend_vim_twice(ready)
                send(b':wq\r')
                wait_for('\x1b[?1049h')
                wait_for(prompt)
                assert (root / 'shell-notes.txt').read_text() == 'SHELL_VIM_EDIT\n'
                print('PASS: buffer shell handoff preserves real Vim editing')
            if shutil.which('less'):
                # less reads commands from /dev/tty, even with a pipe on stdin.
                # q must work as a single key, without waiting for a newline.
                (root / 'pager.txt').write_text(''.join(f'PAGER_ROW_{i}\n' for i in range(200)))
                send(b'!cat pager.txt | less\r')
                wait_for('PAGER_ROW_0')
                send(b'q')
                wait_for(prompt)
                send(b'/provider use\r')
                wait_for('Select a provider')
                send(b'\x1b')
                wait_for(prompt)
                print('PASS: buffer shell pipeline gives less a controlling tty and returns stdin to the REPL')
                send(b'/version | less\r')
                wait_for('(END)')
                send(b'q')
                wait_for(prompt)
                print('PASS: buffered slash-command pipe hands off to less', flush=True)
            send(b'/set ui.mode classic\r')
            wait_for('Set ui.mode = classic')
            send(b'/set ui.editor command-that-does-not-exist-pmai\r')
            wait_for('Set ui.editor =')
            send(b'/edit provider other\r')
            wait_for('Editor exited with status 127')
            send(b'/provider\r')
            wait_for('Current provider: other')
            print('PASS: error cancellation, Ctrl+C in shell command, missing editor and REPL recovery')

            send(b'/exit\r')
            wait_for('SHELL_READY> ')
            assert termios.tcgetattr(master) == cooked, 'exit left the tty in raw mode'
        finally:
            if job_pid is not None:
                try:
                    os.killpg(job_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
            os.close(master)


if __name__ == '__main__':
    main()
