#!/usr/bin/env python3
"""Keep command output visible after paging, refreshes and terminal redraws."""
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

from smoke import project_storage, clean_environment, read_chat, read_pty, run_repl

CSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
MOVE = re.compile(r'\x1b\[(\d+);(\d+)H')


def main(binary):
    with tempfile.TemporaryDirectory(prefix='pmai-buffer-commands-') as directory:
        root = Path(directory)
        config = root / 'config.json'
        config.write_text(json.dumps({
            'defaultAgent': 'hello', 'providers': [{'id': 'hello', 'kind': 'hello'},
                                                  {'id': 'reserve', 'kind': 'hello'}],
            'agents': [{'id': 'hello', 'provider': 'hello', 'model': 'hello',
                        'systemPrompt': 'shared', 'options': {'reasoningEffort': 'low'}},
                       {'id': 'other', 'provider': 'hello', 'model': 'hello',
                        'systemPrompt': 'shared'}],
            'prompts': {'user': {'Review notes': 'Original notes'},
                        'system': {'shared': 'Shared instructions', 'Review notes': 'Review instructions'}},
            'memory': {'enabled': False}, 'use': {'plan': False},
            'ui': {'mode': 'buffer', 'scrollbar': 0, 'markdown': False},
        }))
        editor = root / 'editor.py'
        editor.write_text('''from pathlib import Path
import json
import sys

path = Path(sys.argv[1])
text = path.read_text()
if path.suffix == '.json':
    value = json.loads(text)
    key = 'displayName' if 'kind' in value else 'description'
    value[key] = 'Edited ' + value['id']
    path.write_text(json.dumps(value))
else:
    path.write_text('Edited ' + text)
''')
        env = clean_environment() | {'TERM': 'xterm-256color', 'NO_COLOR': '1',
                                     'EDITOR': shlex.join([sys.executable, str(editor)])}
        command = [binary, '--config', str(config), '--home', str(root / 'home'),
                   '--no-stream', '--no-markdown']
        run_repl(command, ['Seed'], cwd=root, env=env)
        saved = next((project_storage(root / 'home', root) / 'chats').glob('*.json'))
        template = read_chat(saved)

        for count in (8, 64, 65, 130):
            fixture = [
                {'id': f'message-{i}', 'role': 'user' if i % 2 == 0 else 'assistant',
                 'content': [{'text': {'_0': f'HISTORY_{i:03}'}}]}
                for i in range(count)
            ]
            saved.write_text(json.dumps(template | {'messages': fixture, 'subagents': []}))
            master, slave = pty.openpty()
            rows, columns = 24, 160
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', rows, columns, 0, 0))
            process = subprocess.Popen(command + ['--resume', template['id']], cwd=root, env=env,
                                       stdin=slave, stdout=slave, stderr=slave)
            os.close(slave)
            captured = bytearray()
            screen = {}

            def read(seconds=.1):
                data = bytearray()
                read_pty(master, data, seconds)
                captured.extend(data)
                # Reparse complete cursor moves, including ones split across reads.
                text = captured.decode(errors='replace')
                moves = list(MOVE.finditer(text))
                for index, move in enumerate(moves):
                    row, column = map(int, move.groups())
                    end = moves[index + 1].start() if index + 1 < len(moves) else len(text)
                    content = text[move.end():end]
                    if column == 1 and '\x1b[2K' in content:
                        screen[row] = CSI.sub('', content).replace('\x1b7', '').replace('\x1b8', '')

            def wait(text, since=0):
                deadline = time.monotonic() + 15
                while captured.find(text.encode(), since) < 0:
                    assert process.poll() is None, captured.decode(errors='replace')
                    assert time.monotonic() < deadline, (text, captured.decode(errors='replace'))
                    read(.05)
                read()

            def send(text):
                os.write(master, text.encode())

            def output():
                return '\n'.join(screen.get(row, '') for row in range(1, rows - 1))

            def query_setting(key, value):
                start = len(captured)
                send(f'/set {key} | cat\r')
                wait(f'{key} = {value}', start)

            def barrier(label):
                send(f'/help buffer-barrier-{label}\r')
                wait(f"Unknown help topic 'buffer-barrier-{label}'")

            try:
                wait('> ')
                query_setting('effort', 'low')
                assert 'effort = low' in output(), (count, output())
                assert '/set effort' not in output(), (count, output())
                if count == 8:
                    # Inspecting a destructive command must leave history intact.
                    send('/chat clear?\r')
                    wait('Help › /chat clear')
                    send('q')
                    barrier('help-close')
                    assert read_chat(saved)['messages'] == fixture
                    assert 'Clear the conversation and restore' not in output(), output()
                    send('/help\r')
                    wait('All commands')
                    send('/scroll')
                    wait('Help / scroll')
                    send('\t\r')
                    wait('Set ui.scroll')
                    start = len(captured)
                    send('\x1b')
                    wait('> ', start)
                    send('/set effort\r')
                    wait('› low')
                    send('\x1b[B')
                    wait('› medium')
                    start = len(captured)
                    send('\x1b')
                    wait('> ', start)
                    send('/set ui.tools?\r')
                    wait('Hide result previews')
                    send('q')
                    barrier('help-settings')
                    # A confirmation is visible temporarily, but isn't part of
                    # the chat when the command's current value is queried.
                    start = len(captured)
                    send('/set ui.scroll\r')
                    wait('Set ui.scroll', start)
                    send('\x153\r')
                    wait('Set ui.scroll = 3.')
                    query_setting('ui.scroll', '3')
                    barrier('scroll-query')
                    assert 'ui.scroll = 3' in output(), output()
                    assert '/set ui.scroll' not in output() and 'Set ui.scroll' not in output(), output()
                    send('/set ui.scroll 1 > confirmation.txt\r')
                    barrier('redirect')
                    assert (root / 'confirmation.txt').read_text().strip() == 'Set ui.scroll = 1.'
                    # Terminal filters are retained, including slow ones; elapsed
                    # time alone must not switch to an interactive screen.
                    start = len(captured)
                    send('/set | grep "^effort =" | sed "s/^/PIPE_FILTER: /"\r')
                    wait('PIPE_FILTER: effort = low')
                    barrier('pipe-filter')
                    assert 'PIPE_FILTER: effort = low' in output(), output()
                    send('/version | sh -c \'sleep 0.3; printf "SLOW\\137FILTER\\137RESULT: "; cat\'\r')
                    wait('SLOW_FILTER_RESULT: ')
                    barrier('slow-pipe-filter')
                    assert 'SLOW_FILTER_RESULT: ' in output(), output()
                    send('/version | sh -c \'cat >/dev/null; printf "PIPE_STDERR\\n" >&2; exit 7\'\r')
                    wait('pipe exited with status 7')
                    barrier('failed-pipe-filter')
                    assert 'PIPE_STDERR' in output() and 'pipe exited with status 7' in output(), output()
                    assert b'\x1b[?1049l' not in captured[start:], captured[start:]
                    assert b'\x1b[?1049h' not in captured[start:], captured[start:]
                    send('\x0c')
                    read()
                    assert 'SLOW_FILTER_RESULT: ' in output() and 'PIPE_STDERR' in output(), output()
                if count > 64:
                    # Loading full context for a command must not move the
                    # displayed page or corrupt subsequent history navigation.
                    for _ in range(20):
                        send('\x1b[5~')
                        read(.1)
                        if 'HISTORY_000' in output():
                            break
                    assert 'HISTORY_000' in output(), (count, output())
                    query_setting('effort', 'low')
                    assert 'effort = low' in output(), (count, output())
                    for _ in range(20):
                        send('\x1b[5~')
                        read(.1)
                        if 'HISTORY_000' in output():
                            break
                    assert 'HISTORY_000' in output(), (count, output())
                    for _ in range(20):
                        send('\x1b[6~')
                        read(.1)
                        if f'HISTORY_{count - 1:03}' in output():
                            break
                    assert f'HISTORY_{count - 1:03}' in output(), (count, output())
                send('/msg log\r')
                barrier('log')
                assert f'Total messages: {count}' in output(), (count, output())
                assert f'(id: message-{count - 1})' in output(), (count, output())
                if count == 130:
                    send('/fork --empty Buffer child\r')
                    wait('and switched to it.')
                    query_setting('effort', 'low')
                    assert 'effort = low' in output(), output()
                    assert 'HISTORY_' not in output(), output()
                    send('/msg log\r')
                    barrier('child-log')
                    assert 'HISTORY_' not in output(), output()
                    send('/subagents main\r')
                    barrier('return-main')
                    assert f'Total messages: {count}' in output(), output()
                send('unfinished-draft')
                read()
                fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', 28, columns, 0, 0))
                rows = 28
                os.kill(process.pid, signal.SIGWINCH)
                read(.2)
                assert f'Total messages: {count}' in output(), (count, output())
                assert 'unfinished-draft' in screen.get(rows, ''), screen
                send('\x7f' * len('unfinished-draft'))
                if count == 8:
                    send('/edit\r')
                    wait('Select something to edit')
                    send('/Conversation message\r')
                    wait('Select a message to edit')
                    send('/HISTORY_002\r')
                    wait('Edited message 3 (id: message-2).')
                    barrier('picker-edit')
                    fixture[2]['content'][0]['text']['_0'] = 'Edited HISTORY_002'
                    assert read_chat(saved)['messages'] == fixture

                    send('/msg del\r')
                    wait('Select a message to delete')
                    start = len(captured)
                    send('\x1b')
                    wait('> ', start)
                    barrier('picker-cancel')
                    assert read_chat(saved)['messages'] == fixture

                    start = len(captured)
                    send('/msg del\r')
                    wait('Select a message to delete', start)
                    send('/HISTORY_004\r')
                    wait('Removed 1 message.')
                    barrier('picker-delete')
                    assert read_chat(saved)['messages'] == fixture[:4] + fixture[5:]

                    def git(*args):
                        return subprocess.run(['git', *args], cwd=root, env=env, check=True,
                                              text=True, capture_output=True, timeout=15).stdout

                    git('init', '-q', '-b', 'main')
                    git('-c', 'user.name=Smoke Test', '-c', 'user.email=smoke@example.test',
                        '-c', 'commit.gpgsign=false', 'commit', '--allow-empty', '-qm', 'base')
                    checkout = root / 'linked checkout'
                    git('worktree', 'add', '-q', '-b', 'delete-checkout', str(checkout))
                    send('/git worktree\r')
                    wait('Open Git worktree')
                    assert re.search(r'delete-checkout · [0-9.,]+\s*[KM]?B · '.encode(), captured), captured[-10000:]
                    send('d')  # The current checkout is protected.
                    send('j')
                    wait('d delete')
                    send('d')
                    confirmation = 'Delete worktree “delete-checkout”?'
                    wait(confirmation)
                    start = len(captured)
                    send('\r')  # Cancel is selected by default.
                    wait('Open Git worktree', start)
                    assert checkout.is_dir()

                    dirty = checkout / 'local edits.txt'
                    dirty.write_text('Keep my edits.\n')
                    start = len(captured)
                    send('d')
                    wait(confirmation, start)
                    send('j\r')
                    wait('contains modified or untracked files')
                    assert dirty.read_text() == 'Keep my edits.\n'
                    dirty.unlink()

                    start = len(captured)
                    send('/git worktree\r')
                    wait('Open Git worktree', start)
                    send('/delete-checkout')
                    wait('Ctrl+D delete', start)
                    send('\x04')
                    wait(confirmation, start)
                    send('j\r')
                    wait('Deleted worktree at')
                    assert not checkout.exists()
                    assert git('branch', '--list', 'delete-checkout').strip() == 'delete-checkout'

                    send('/prompt user\r')
                    wait('Select a user prompt to prepare')
                    send('/Review notes\x05')
                    wait("Saved user prompt 'Review notes'")
                    assert json.loads(config.read_text())['prompts']['user']['Review notes'] == 'Edited Original notes'

                    # The current edit updates the shared prompt. Assignment
                    # changes the active agent while preserving this chat.
                    send('/prompt\r')
                    wait('System prompt for hello')
                    send('/Edit current instructions\r')
                    wait("Saved system prompt 'shared'")
                    agents = {agent['id']: agent for agent in json.loads(config.read_text())['agents']}
                    assert agents['hello']['instructions'] == agents['other']['instructions'] == 'Edited Shared instructions'

                    start = len(captured)
                    send('/prompt\r')
                    wait('System prompt for hello', start)
                    send('/Assign a saved system prompt\r')
                    wait('Assign a system prompt to hello')
                    send('/Review notes\r')
                    wait("Agent 'hello' now uses system prompt 'Review notes'.")
                    barrier('prompt-assignment')
                    agents = {agent['id']: agent for agent in json.loads(config.read_text())['agents']}
                    assert agents['hello']['instructions'] == 'Review instructions', agents
                    assert agents['other']['systemPrompt'] == 'shared', agents
                    assert [message for message in read_chat(saved)['messages']
                            if message['role'] != 'system'] == fixture[:4] + fixture[5:]

                    # The same name in both libraries must still prepare and
                    # send the user message, without sending on picker Enter.
                    start = len(captured)
                    send('/prompt user\r')
                    wait('Select a user prompt to prepare', start)
                    send('/Review notes\r')
                    wait("/prompt user send 'Review notes'")
                    assert "/prompt user send 'Review notes'" in screen.get(rows, ''), screen
                    send('more detail\r')
                    wait('Hello from MaiCore')
                    barrier('prompt-message')
                    messages = read_chat(saved)['messages']
                    assert any(message['role'] == 'user'
                               and message['content'] == [{'text': {'_0': 'Edited Original notes\n\nmore detail'}}]
                               for message in messages), messages

                    send('/agent\r')
                    wait('Select a primary agent')
                    wait('e edit')
                    send('e')
                    wait("Agent 'hello' saved to")
                    settings = json.loads(config.read_text())
                    assert settings['agents'][0]['description'] == 'Edited hello', settings

                    send('/provider\r')
                    wait('Select a provider')
                    send('/reserve')
                    wait('› reserve')
                    send('\x05')
                    wait("Provider 'reserve' saved to")
                    settings = json.loads(config.read_text())
                    assert settings['providers'][1]['displayName'] == 'Edited reserve', settings
                    assert settings['agents'][0]['provider'] == 'hello', settings

                    # A selected path with spaces must fork into the chosen checkout.
                    git('worktree', 'add', '-q', str(checkout), 'delete-checkout')
                    send('/project name Original project\r')
                    wait("Project renamed to 'Original project'")
                    send('/fork --reuse\r')
                    wait('Fork chat into Git worktree')
                    send('/delete-checkout\r')
                    wait("Opened project 'linked checkout'")
                    wait('Forked chat into ')
                    send('/project open\r')
                    wait('Open project')
                    send('/Original project\r')
                    wait("Opened project 'Original project'")
                send('/exit\r')
                deadline = time.monotonic() + 15
                while process.poll() is None:
                    assert time.monotonic() < deadline, captured.decode(errors='replace')
                    read(.05)
                assert process.returncode == 0
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)
                os.close(master)
    print('PASS buffer command output across history paging, refresh, typing and resize')


if __name__ == '__main__':
    main(str(Path(sys.argv[1]).resolve()))
