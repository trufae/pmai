#!/usr/bin/env python3
"""Check chat editing/chopping, linked tool messages, persistence, and real modal input."""
import fcntl
import json
import os
from pathlib import Path
import pty
import shlex
import struct
import subprocess
import sys
import tempfile
import termios
import time

from smoke import project_storage, clean_environment, expect_pty, read_input_history, read_pty, run_repl


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix='pmai-chop-') as directory:
        root = Path(directory)
        config = root / 'config.json'
        config.write_text(json.dumps({
            'defaultAgent': 'main', 'providers': [{'id': 'hello', 'kind': 'hello'}],
            'agents': [{'id': 'main', 'provider': 'hello', 'model': 'hello'}],
            'memory': {'enabled': False}, 'use': {'plan': False},
        }))
        history = root / 'history.json'
        env = clean_environment()
        editor = root / 'editor.py'
        editor.write_text('''from pathlib import Path
import sys
path = Path(sys.argv[1])
path.write_text(path.read_text() + ' edited')
''')
        env.update(TERM='xterm-256color', PWD=str(root),
                   EDITOR=shlex.join([sys.executable, str(editor)]))
        command = [binary, '--config', str(config), '--home', str(root / 'home'),
                   '--history', str(history), '--no-stream']
        run_repl(command, ['/chat rename Chop fixture', 'Seed'], cwd=root, env=env)
        saved = next((project_storage(root / 'home', root) / 'chats').glob('*.json'))
        chat = json.loads(saved.read_text())
        command += ['-r', chat['id']]

        def message(identifier, role, content):
            return {'id': identifier, 'role': role, 'content': content}

        def text(identifier, role, value):
            return message(identifier, role, [{'text': {'_0': value}}])

        fixture = [
            text('system', 'system', 'Saved instructions.'),
            text('first', 'user', 'First question'),
            message('calls', 'assistant', [{'toolCall': {'_0': {
                'id': identifier, 'name': 'example', 'arguments': {}}}}
                for identifier in ('a', 'b')]),
            *[message('result-' + identifier, 'tool', [{'toolResult': {'_0': {
                'callID': identifier, 'isError': False, 'importance': 'normal',
                'content': [{'text': {'_0': '**Result ' + identifier + '**'}}]}}}])
              for identifier in ('a', 'b')],
            text('answer', 'assistant', 'First answer'),
            text('second', 'user', 'Second question'),
            text('last', 'assistant', '**Last answer**'),
        ]

        attachment = {'file': {'_0': {'name': 'notes.txt', 'mimeType': 'text/plain',
                                      'source': {'url': {'_0': 'file:///notes.txt'}}}}}
        fixture[-1]['content'].append(attachment)

        def reset(messages=fixture):
            saved.write_text(json.dumps(chat | {'messages': messages}))

        def messages():
            return json.loads(saved.read_text())['messages']

        def ids():
            return [m['id'] for m in messages()]

        def run(commands):
            return run_repl(command, commands, cwd=root, env=env)

        # Pinning keeps the selection and content, persists, and can be toggled off.
        reset()
        output = run(['/msg chop', 'p', 'q'])
        assert '📌 Pinned message 8 (id: last).' in output, output
        assert '## [8/8] 📌 Assistant (id: last)' in output, output
        expected = json.loads(json.dumps(fixture))
        expected[-1]['isPinned'] = True
        assert messages() == expected, messages()
        output = run(['/msg chop', 'p', 'b', 'p', 'q'])
        assert 'Unpinned message 8 (id: last).' in output, output
        assert '📌 Pinned message 7 (id: second).' in output, output
        expected[-1].pop('isPinned')
        expected[-2]['isPinned'] = True
        assert messages() == expected, messages()
        assert 'Hello from MaiCore:' not in output, output

        # Editing stays on the selected message, preserves attachments, and is durable.
        reset()
        output = run(['/msg chop', 'e', 'b', 'edit', 'n', 'q'])
        assert 'e edit' in output, output
        assert 'Edited message 8 (id: last).' in output, output
        assert 'Edited message 7 (id: second).' in output, output
        assert output.count('## [8/8] Assistant (id: last)') == 3, output
        expected = json.loads(json.dumps(fixture))
        for index in (6, 7):
            expected[index]['content'][0]['text']['_0'] += ' edited'
        assert messages() == expected, messages()
        assert 'Hello from MaiCore:' not in output, output

        reset()
        output = run(['/msg chop', 'n', 'b', 'd', 'b', 'b', 'd', 'x', 'b', 'x', 'b', 'b', 'q'])
        assert '## [8/8] Assistant' in output and 'Already at the last message.' in output, output
        assert 'Removed 3 messages (including linked tool messages).' in output, output
        assert '## [3/4] Assistant (id: answer)' in output, output
        assert 'Already at the first message.' in output, output
        assert ids() == ['system', 'first'], messages()
        assert 'Hello from MaiCore:' not in output, output

        # A cut inside a tool transaction removes the incomplete transaction,
        # and selects the last retained message instead of an invalid index.
        reset()
        output = run(['/msg chop', 'b', 'b', 'b', 'b', 'x', 'q'])
        assert 'Trimmed 6 messages; kept through message 2.' in output, output
        assert '## [2/2] User (id: first)' in output, output
        assert ids() == ['system', 'first'], messages()

        reset([fixture[1], fixture[-1]])
        output = run(['/msg chop', 'd', 'd', '/msg chop'])
        assert 'No conversation messages left.' in output and 'No conversation messages to chop.' in output, output
        assert messages() == [], messages()
        reset(fixture[:1])
        assert 'No conversation messages to chop.' in run(['/msg chop'])
        reset()
        output = run(['/msg chop invalid', '/msg chop', '/chat new Another chat', '/msg chop'])
        assert 'Usage: /msg chop' in output and 'Chat chop closed.' in output, output
        assert 'No conversation messages to chop.' in output and messages() == fixture, output

        # Real terminal input exercises the modal prompt, Tab, Markdown,
        # immediate disk writes, Ctrl+C, /stop, and EOF without a model call.
        reset()
        master, slave = pty.openpty()
        cooked = termios.tcgetattr(slave)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 32, 120, 0, 0))
        process = subprocess.Popen(command, cwd=root, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        os.close(slave)
        output = bytearray()

        def wait(value):
            return expect_pty(master, process, output, value, 15)

        def send(value):
            output.clear()
            os.write(master, value.encode())

        def open_chop():
            send('/msg chop\r')
            return wait('chop [n/b/p/e/d/x/q]> ')

        try:
            wait(root.name + '> ')
            shown = open_chop()
            assert '## [8/8] Assistant (id: last)' in shown, repr(shown)
            assert 'Last answer' in shown and '**Last answer**' not in shown, repr(shown)
            for invalid in ('not a choice', '$invalid', '@main invalid', '!invalid'):
                send(invalid + '\r')
                wait('Choose n (next)')
                wait('chop [n/b/p/e/d/x/q]> ')
                assert messages() == fixture, messages()
            send('p\t\r')
            wait('## [8/8] 📌 Assistant (id: last)')
            wait('chop [n/b/p/e/d/x/q]> ')
            assert messages()[-1]['isPinned'], messages()
            send('p\r')
            wait('Unpinned message 8 (id: last).')
            wait('chop [n/b/p/e/d/x/q]> ')
            assert not messages()[-1].get('isPinned', False), messages()
            send('b\t\r')
            wait('## [7/8] User (id: second)')
            wait('chop [n/b/p/e/d/x/q]> ')
            send('e\t\r')
            wait('Edited message 7 (id: second).')
            wait('chop [n/b/p/e/d/x/q]> ')
            assert messages()[6]['content'][0]['text']['_0'] == 'Second question edited', messages()
            assert ids() == [m['id'] for m in fixture], messages()
            send('d\r')
            wait('## [7/7] Assistant (id: last)')
            wait('chop [n/b/p/e/d/x/q]> ')
            assert ids() == [m['id'] for m in fixture if m['id'] != 'second'], messages()
            send('\x03')
            wait('Chat chop closed.')
            wait(root.name + '> ')
            open_chop()
            send('/stop\r')
            wait('Chat chop closed.')
            wait(root.name + '> ')
            open_chop()
            send('q\r')
            wait('Chat chop closed.')
            wait(root.name + '> ')
            open_chop()
            send('\x04')
            deadline = time.monotonic() + 10
            while process.poll() is None:
                assert time.monotonic() < deadline, output.decode(errors='replace')
                read_pty(master, output, .05)
            assert process.wait(timeout=5) == 0
            assert termios.tcgetattr(master) == cooked
            saved_history = read_input_history(history)
            for answer in ('n', 'b', 'p', 'e', 'edit', 'd', 'x', 'q', 'not a choice', '$invalid', '@main invalid', '!invalid'):
                assert answer not in saved_history, saved_history
            assert ids() == [m['id'] for m in fixture if m['id'] != 'second'], messages()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            os.close(master)
    print('PASS chat chop: pinning, editing, attachments, navigation, linked deletion and trimming, immediate persistence, modal input and exits')


if __name__ == '__main__':
    main()
