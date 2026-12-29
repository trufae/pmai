#!/usr/bin/env python3
"""Check quiet/verbose chat logs and message editor aliases without a model server."""
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time

from smoke import project_storage, clean_environment, expect_pty, read_chat, read_pty, run_repl


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix='pmai-chat-') as directory:
        root = Path(directory).resolve()
        config = root / 'config.json'
        config.write_text(json.dumps({
            'defaultAgent': 'hello', 'providers': [{'id': 'hello', 'kind': 'hello'}],
            'agents': [{'id': 'hello', 'provider': 'hello', 'model': 'hello'}],
            'memory': {'enabled': False}, 'use': {'plan': False},
            'ui': {'title': 'Stale global title'},
        }))
        editor = root / 'editor.py'
        editor.write_text('''from pathlib import Path
import sys
path = Path(sys.argv[1])
Path('editor-input.txt').write_text(path.read_text())
path.write_text('Edited in editor: ' + path.read_text())
''')
        env = dict(clean_environment(), PWD=str(root),
                   EDITOR=shlex.join([sys.executable, str(editor)]))
        command = [binary, '--config', str(config), '--home', str(root / 'home'),
                   '--no-markdown', '--no-stream']
        run_repl(command, ['Seed'], cwd=root, env=env)
        saved = next((project_storage(root / 'home', root) / 'chats').glob('*.json'))
        chat = json.loads(saved.read_text())
        command += ['-r', chat['id']]

        def part(kind, value):
            return {kind: {'_0': value}}

        def message(identifier, role, *content):
            return {'id': identifier, 'role': role, 'content': list(content)}

        attachment = part('file', {'name': 'notes.txt', 'mimeType': 'text/plain',
                                   'text': 'Attached notes'})
        call = part('toolCall', {'id': 'call-1', 'name': 'fixture_tool',
                                 'arguments': {'secret': 'Tool arguments'}})
        result = part('toolResult', {
            'callID': 'call-1', 'isError': False, 'importance': 'normal',
            'content': [part('text', 'Tool output')],
            'structuredContent': {'secret': 'Structured output'},
        })
        fixture = [
            message('system', 'system', part('text', 'Saved instructions')),
            message('question', 'user', part('text', 'Question'), attachment),
            message('thinking', 'assistant', part('text', ''),
                    part('reasoning', 'Hidden thought')),
            message('calls', 'assistant', part('text', 'Working'),
                    part('reasoning', 'Mixed thought'), call),
            message('result', 'tool', result),
            message('legacy-tool', 'tool', part('text', 'Legacy tool output')),
            message('answer', 'assistant', part('text', '**Answer**: café'), result),
        ]

        def reset(messages=fixture):
            saved.write_text(json.dumps(chat | {'messages': messages}))

        def messages():
            return read_chat(saved)['messages']

        def run(commands, allow_errors=False):
            return run_repl(command, commands, cwd=root, env=env, split=True,
                            allow_errors=allow_errors)

        # A prompt/tab label must never leak into another chat or a later REPL.
        before = config.read_bytes()
        outputs = run([
            '/chat title', '/set ui.title obsolete', '/chat title Review parser',
            '/chat title', '/chat new Other title fixture', '/chat title',
            '/chat title Other label', '/chat use ' + chat['id'], '/chat title',
            '/chat title none', '/chat title', '/chat title Temporary exit label',
        ])
        assert 'Chat title = none' in outputs[0], outputs
        assert 'Use /chat title' in outputs[1], outputs
        assert "Chat title set to 'Review parser'." in outputs[2], outputs
        assert 'Chat title = Review parser' in outputs[3], outputs
        assert 'Chat title = none' in outputs[5], outputs
        assert 'Chat title = Review parser' in outputs[8], outputs
        assert 'Chat title cleared.' in outputs[9], outputs
        assert 'Chat title = none' in outputs[10], outputs
        assert config.read_bytes() == before, 'Temporary labels changed the configuration'
        assert json.loads(saved.read_text())['title'] == chat['title']
        assert 'Temporary exit label' not in saved.read_text()
        assert 'Chat title = none' in run(['/chat title'])[0], 'Label survived restart'
        run(['/set ui.scroll 2'])
        assert 'title' not in json.loads(config.read_text())['ui'], 'Legacy title was re-saved'
        assert 'ui.title' not in run(['/set ui.'])[0]

        # Threads keep selected context in a child without trimming the parent.
        source = [fixture[0], fixture[1] | {'isPinned': True}, fixture[2],
                  fixture[3], fixture[4] | {'isPinned': True},
                  message('latest', 'assistant', part('text', 'Latest reply'))]
        reset(source)
        run(['/thread', '/msg unpin result', '/thread Follow up'])
        parent = read_chat(saved)
        assert parent['messages'] == source, parent
        child, nested = sorted(parent['subagents'], key=lambda agent: agent['depth'])
        def active(agent):
            return [m for m in agent['messages'] if not m.get('context', {}).get('excluded')]

        assert active(child) == source[:2] + [fixture[3], fixture[4], source[-1]], child
        assert nested['parentRunID'] == child['runID'], nested
        assert active(nested)[:3] == source[:2] + [source[-1]], nested
        assert active(nested)[3]['content'] == [part('text', 'Follow up')], nested

        reset()
        output = run(['/clear'])[0]
        assert 'Conversation cleared.' not in output and '\x1b' not in output, output
        assert messages() == fixture, messages()

        reset()
        quiet, explicit, verbose, compact, invalid, extra = run([
            '/msg log', '/msg log quiet', '/msg log verbose', '/msg list',
            '/msg log invalid', '/msg log verbose extra',
        ])
        hidden = ['Hidden thought', 'Mixed thought', 'fixture_tool', 'Tool arguments',
                  'Tool output', 'Structured output', 'Legacy tool output']
        for output in (quiet, explicit):
            for text in ['Question', 'Attached notes', 'Working', '**Answer**: café',
                         '## [4] Assistant', '## [7] Assistant', 'Total messages: 7']:
                assert text in output, (text, output)
            for text in hidden + ['## [3]', '## [5]', '## [6]']:
                assert text not in output, (text, output)
        for text in hidden + ['[structured content]', '## [3]', '## [5]', '## [6]']:
            assert text in verbose, (text, verbose)
        assert '[3] Assistant (id: thinking):' in compact and '[reasoning] Hidden thought' in compact, compact
        for output in (quiet, explicit, verbose, compact):
            for identifier in ('question', 'calls', 'answer'):
                assert f'(id: {identifier})' in output, output
        for output in (invalid, extra):
            assert 'Usage: /msg log [quiet|verbose|short]' in output, output
        assert messages() == fixture, messages()

        good, bad, rated = run(['/good', '👎', '/msg log short'])
        assert '👍 Rated assistant message 7 good.' in good, good
        assert '👎 Rated assistant message 7 bad.' in bad, bad
        assert 'Assistant 👎 (id: answer)' in rated, rated
        assert messages() == fixture[:-1] + [fixture[-1] | {'rating': 'bad'}], messages()
        assert 'Assistant 👎 (id: answer)' in run(['/msg list'])[0]
        reset()

        run(['/msg log > quiet.txt', '/msg log verbose > verbose.txt'])
        for text in hidden:
            assert text not in (root / 'quiet.txt').read_text(), text
            assert text in (root / 'verbose.txt').read_text(), text

        # Each spelling uses the same editor, preserves IDs and attachments, and persists.
        for action in ['/msg edit 2', '/msg edit -6', '/edit chat 2',
                       '/edit chat -6', '/edit chat question', '/edit 2']:
            reset()
            output = run([action])[0]
            assert 'Edited message 2 (id: question).' in output, output
            assert (root / 'editor-input.txt').read_text() == 'Question\nAttached notes'
            expected = json.loads(json.dumps(fixture))
            expected[1]['content'][0] = part('text', 'Edited in editor: Question\nAttached notes')
            assert messages() == expected, (action, messages())

        reset()
        (root / 'editor-input.txt').unlink()
        output = run(['/msg edit 2 Inline text with spaces'])[0]
        assert 'Edited message 2.' in output, output
        expected = json.loads(json.dumps(fixture))
        expected[1]['content'][0] = part('text', 'Inline text with spaces')
        assert messages() == expected, messages()
        assert not (root / 'editor-input.txt').exists()

        reset()
        invalid = ['/msg edit', '/msg edit 0', '/msg edit 100', '/edit chat missing', '/edit chat 2 extra']
        for action, output in zip(invalid, run(invalid)):
            assert 'Usage:' in output, (action, output)
        assert messages() == fixture, messages()
        assert not (root / 'editor-input.txt').exists()

        # Pins belong to individual messages, including system, reasoning and tool rows.
        for last in (fixture[-1], fixture[1], fixture[4], fixture[2], fixture[0]):
            reset([message('earlier', 'user', part('text', 'Earlier message')), last])
            output, repeated = run(['/msg pin', '/msg pin'])
            for text in (output, repeated):
                assert f'📌 Pinned message 2 (id: {last["id"]}).' in text, text
            assert not messages()[0].get('isPinned', False), messages()
            assert messages()[1] == last | {'isPinned': True}, messages()

        # Core tests cover pinning by role. Exercise CLI compaction, reload
        # and a second compaction with an attachment, reasoning and tool result.
        reset()
        run(['/msg pin question', '/msg pin thinking', '/msg pin result'])
        expected = [fixture[i] | {'isPinned': True} for i in (1, 2, 4)]
        for _ in range(2):
            output = run(['/chat compact'])[0]
            assert 'Conversation compacted into a summary.' in output, output
            compacted = messages()
            for original in expected:
                assert [m for m in compacted if m['id'] == original['id']] == [original], compacted
            assert any(m['content'][0].get('text', {}).get('_0', '').startswith(
                'Summary of earlier parts of this conversation') for m in compacted), compacted
        listing = run(['/msg pins'])[0]
        for original in expected:
            assert f'(id: {original["id"]})' in listing, listing

        reset()
        pins = [f'/msg pin {index}' for index in range(1, len(fixture) + 1)]
        for index, output in enumerate(run(pins), 1):
            assert f'📌 Pinned message {index} ' in output, output
        pinned = messages()
        assert all(m['isPinned'] for m in pinned), pinned
        assert [{k: v for k, v in m.items() if k != 'isPinned'} for m in pinned] == fixture
        short, listing, repeated = run(['/msg log short', '/msg pins', '/msg pin 2'])
        for index, role in enumerate(('System', 'User', 'Assistant', 'Assistant', 'Tool', 'Tool', 'Assistant'), 1):
            assert f'[{index}] 📌 {role}' in short, (index, short)
            assert f'## [{index}] 📌 {role}' in listing, (index, listing)
        assert 'Total messages: 7' in short, short
        assert len(messages()) == len(fixture)
        full_pins, short_pins, pinlist = run(['/msg pins', '/msg pins short', '/msg pinlist'])
        assert pinlist == short_pins, (pinlist, short_pins)
        for index, role in enumerate(('System', 'User', 'Assistant', 'Assistant', 'Tool', 'Tool', 'Assistant'), 1):
            assert f'## [{index}] 📌 {role}' in full_pins, (index, full_pins)
            expected = f'[{index}] 📌 {role} (id: {fixture[index - 1]["id"]}):'
            assert expected in short_pins and expected in short, (index, short_pins, short)
        run(['/msg pinlist > all-pins.txt'])
        pin_rows = (root / 'all-pins.txt').read_text().splitlines()
        assert len(pin_rows) == len(fixture), pin_rows
        for row, original in zip(pin_rows, fixture):
            assert f'(id: {original["id"]}):' in row, row
        for text in hidden:
            assert text in full_pins, (text, full_pins)

        invalid = ['/msg pin 0', '/msg unpin 0', '/msg pin missing', '/msg pin 2 extra',
                   '/msg pins invalid', '/msg pins short extra', '/msg pinlist extra']
        for action, output in zip(invalid, run(invalid)):
            assert 'Usage:' in output, (action, output)
        assert messages() == pinned
        output = run(['/msg unpin question'])[0]
        assert 'Unpinned message 2 ' in output, output
        assert not messages()[1].get('isPinned', False)
        full_pins, short_pins, pinlist = run(['/msg pins', '/msg pins short', '/msg pinlist'])
        for output in (full_pins, short_pins, pinlist):
            assert '[2]' not in output and '[3]' in output, output
        output = run(['/msg pin -6'])[0]
        assert '📌 Pinned message 2 ' in output, output

        paragraphs = json.loads(json.dumps(fixture))
        paragraphs[1]['content'][0] = part('text', '\r\nFirst line\r\ncontinued\r\n \r\nSECOND PARAGRAPH')
        reset(paragraphs)
        output = run(['/msg pin 2', '/msg log short'])[1]
        assert '[2] 📌 User (id: question): First line continued' in output, output
        assert 'SECOND PARAGRAPH' not in output, output
        output = run(['/msg pins short'])[0]
        assert '[2] 📌 User (id: question): First line continued' in output, output
        assert 'SECOND PARAGRAPH' not in output and '[1]' not in output, output
        run(['/msg pins > pins.txt', '/msg pins short > pins-short.txt', '/msg pinlist > pinlist.txt'])
        assert 'SECOND PARAGRAPH' in (root / 'pins.txt').read_text()
        assert 'SECOND PARAGRAPH' not in (root / 'pins-short.txt').read_text()
        assert (root / 'pinlist.txt').read_text() == '[2] 📌 User (id: question): First line continued\n'
        run(['/msg log short > short.txt'])
        assert '[2] 📌 User (id: question): First line continued' in (root / 'short.txt').read_text()

        # A failed send leaves the original prompt, including attachments, unanswered.
        reset(fixture[:2])
        output = run_repl(command, ['/retry', '/msg retry'], cwd=root, env=env)
        assert 'Hello from MaiCore: Question' in output, output
        assert 'No unanswered user message' in output, output
        retried = messages()
        assert retried[:-1] == fixture[:2] and retried[-1]['role'] == 'assistant', retried

        # Rewinding keeps the newest pin and drops everything newer; no pin is an error.
        reset()
        output = run_repl(command, ['/msg rewind'], cwd=root, env=env, allow_errors=True)
        assert 'error: No pinned message to rewind to' in output, output
        usage = run(['/msg rewind extra'])[0]
        assert 'Usage: /msg rewind' in usage, usage
        assert messages() == fixture, messages()
        run(['/msg pin 2'])
        output, repeated = run(['/msg rewind', '/msg rewind'])
        assert 'Rewound to pinned message 2; removed 5 newer messages.' in output, output
        assert '📌 User: Question' in output, output
        assert [m['id'] for m in messages()] == ['system', 'question'], messages()
        assert messages()[1]['isPinned'], messages()
        assert 'Already at pinned message 2; nothing to rewind.' in repeated, repeated
        reset()
        run(['/msg pin 4'])
        output = run(['/msg rewind'])[0]
        assert 'Rewound to pinned message 4; removed 4 newer messages.' in output, output
        assert 'unfinished tool transaction' in output, output
        assert [m['id'] for m in messages()] == ['system', 'question', 'thinking'], messages()

        # Explicit rewind choices persist the expected boundary and retain instructions.
        instructions = [fixture[0], message('developer', 'developer', part('text', 'Developer instructions'))]
        rewind_fixture = instructions + fixture[1:3] + [message('latest', 'assistant', part('text', 'Latest answer'))]
        for choice, expected in [('lastmsg', rewind_fixture[:-1]), ('firstmsg', instructions + fixture[1:2]),
                                 ('cancel', rewind_fixture)]:
            reset(rewind_fixture)
            run(['/chat rewind ' + choice])
            assert messages() == expected, (choice, messages())
        reset()
        run(['/msg pin 2', '/chat rewind lastpin'])
        assert messages() == [fixture[0], fixture[1] | {'isPinned': True}], messages()
        reset(instructions)
        for action in ('/chat rewind', '/chat rewind firstmsg', '/chat rewind lastmsg'):
            assert 'No conversation messages to rewind.' in run([action])[0]
            assert messages() == instructions
        reset()
        assert 'Usage: /chat rewind' in run(['/chat rewind invalid'])[0]
        assert messages() == fixture

        output = run(['/chat clear'])[0]
        assert 'Conversation cleared.' in output, output
        assert all(m['role'] == 'system' for m in messages()), messages()
        assert not any(m.get('isPinned', False) for m in messages())
        for output in run(['/msg pins', '/msg pins short', '/msg pinlist']):
            assert 'No pinned messages.' in output, output

        reset([])
        output = run(['/msg pin'])[0]
        assert 'No messages to pin.' in output, output
        assert messages() == [], messages()
        for output in run(['/msg log', '/msg log verbose']):
            assert 'No conversation messages yet.' in output, output

        if os.name != 'nt':
            import fcntl
            import pty
            import struct
            import termios

            # Completion follows pin changes and chat switches on both surfaces,
            # including an older pin outside the 64-message history window.
            for mode in ('classic', 'buffer'):
                reset([message(f'row-{index:03}', 'user', part('text', f'Row {index}'))
                       | ({'isPinned': True} if index in (0, 70) else {})
                       for index in range(80)])
                settings = json.loads(config.read_text())
                config.write_text(json.dumps(settings | {'ui': {'quiet': False, 'mode': mode}}))
                master, slave = pty.openpty()
                fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 120, 0, 0))
                terminal_env = env | {'TERM': 'xterm-256color'}
                terminal_env.pop('NO_COLOR', None)
                process = subprocess.Popen(command, cwd=root, env=terminal_env,
                                           stdin=slave, stdout=slave, stderr=slave)
                os.close(slave)
                output = bytearray()

                def wait(text):
                    return expect_pty(master, process, output, text, 15)

                def send(text):
                    os.write(master, text.encode())

                try:
                    wait('> ')
                    send('/chat title Visual label\r')
                    wait(f'[Visual label] {root.name}> ')
                    send('/chat title none\r')
                    wait('Chat title cleared.')
                    wait('> ')
                    send('/msg unpin \t')
                    wait('\x1b[97;44mrow-000\x1b[0m')
                    send('\t')
                    wait('\x1b[97;44mrow-070\x1b[0m')
                    send('\t\r')
                    wait('Unpinned message 1 (id: row-000).')
                    wait('> ')
                    send('/msg unpin row-\t\r')
                    wait('Unpinned message 71 (id: row-070).')
                    wait('> ')
                    send('/msg pin row-050\r')
                    wait('Pinned message 51 (id: row-050).')
                    wait('> ')
                    send('/msg unpin \t\r')
                    wait('Unpinned message 51 (id: row-050).')
                    wait('> ')
                    send('/subagents fork Pin child\r')
                    wait('and switched to it.')
                    wait('> ')
                    send('/msg pin row-020\r')
                    wait('Pinned message 21 (id: row-020).')
                    wait('> ')
                    send('/msg pinlist\r')
                    wait('[21] 📌 User (id: row-020): Row 20')
                    wait('> ')
                    send('/msg unpin \t\r')
                    wait('Unpinned message 21 (id: row-020).')
                    wait('> ')
                    send('/subagents main\r')
                    wait('Messages go to this chat again.')
                    wait('> ')

                    # Rewind must accept a single key, keep cancellation harmless,
                    # and find pins outside the loaded history window.
                    def rewind_prompt(pinned=False):
                        send('/clear\r/chat rewind\r')
                        shown = wait('[f] firstmsg')
                        for option in ('[c] cancel', '[m] lastmsg', '[f] firstmsg'):
                            assert option in shown, (mode, shown)
                        assert ('[p] lastpin' in shown) == pinned, (mode, shown)
                        wait('rewind [c/m/p/f]> ' if pinned else 'rewind [c/m/f]> ')

                    unchanged = messages()
                    for cancel in ('c', '\x03', '/help rewind-cancel\r'):
                        rewind_prompt()
                        send(cancel)
                        wait('Rewind cancelled.')
                        if cancel.startswith('/'):
                            wait("Unknown help topic 'rewind-cancel'")
                        wait('> ')
                        assert messages() == unchanged, messages()

                    rewind_prompt()
                    send('m')
                    wait('Removed 1 message.')
                    wait('> ')
                    assert messages() == unchanged[:-1], messages()
                    send('/msg pin row-002\r/msg pin row-005\r')
                    wait('Pinned message 6 (id: row-005).')
                    wait('> ')
                    rewind_prompt(pinned=True)
                    send('p')
                    wait('Rewound to pinned message 6; removed 73 newer messages.')
                    wait('> ')
                    assert [m['id'] for m in messages()] == [m['id'] for m in unchanged[:6]], messages()
                    assert messages()[-1]['isPinned'], messages()
                    rewind_prompt(pinned=True)
                    send('\x1b[102u')  # Kitty's f key also acts without Enter.
                    wait('Trimmed 5 messages; kept through message 1.')
                    wait('> ')
                    assert messages() == unchanged[:1], messages()

                    send('/chat new Completion empty\r')
                    wait('> ')
                    send('/msg unpin \t\r')
                    wait('No choices available.' if mode == 'buffer' else 'Usage: /msg unpin INDEX|MESSAGE_ID')
                    wait('> ')
                    def fresh_screen(label):
                        # Buffer repaints include old prompts and completion
                        # notices. Clear that transcript, then wait for a new
                        # command result before interacting with the next editor.
                        send('/clear\r/help input-' + label + '\r')
                        wait("Unknown help topic 'input-" + label + "'")

                    fresh_screen('newlines')
                    # Newline keys must produce one message, and single-row
                    # editing must expose which logical line is active.
                    send('/set ui.line single\r')
                    wait('Set ui.line = single.')
                    assert json.loads(config.read_text())['ui']['line'] == 'single'
                    send('first\x1b[13;2usecond\x1b[27;2;13~third\x1b\rfourth\nlast café🙂')
                    wait('[5/5]> ')
                    send('\x1b[A\x01X')
                    wait('[4/5]> ')
                    send('\r')
                    wait('Hello from MaiCore: first')
                    wait('✓ took')
                    fresh_screen('draft')

                    # The editor sees the complete current draft. Cancel keeps
                    # it editable, while send preserves literal command text.
                    draft = 'draft café🙂\nsecond'
                    send('draft café🙂\nsecond\x18\x05')
                    wait('input [send/edit/back/cancel]> ')
                    assert (root / 'editor-input.txt').read_text() == draft
                    send('cancel\r')
                    wait('Input cancelled; original draft restored.')
                    send('-kept\r')
                    wait('Hello from MaiCore: draft café🙂')
                    wait('✓ took')
                    fresh_screen('compose')
                    send('/edit input\r')
                    wait('input [send/edit/back/cancel]> ')
                    send('edit\r')
                    wait('Edited in editor: Edited in editor:')
                    wait('input [send/edit/back/cancel]> ')
                    assert (root / 'editor-input.txt').read_text() == 'Edited in editor: '
                    send('back\r')
                    wait('Edited input restored to the prompt')
                    send('continued\r')
                    wait('Hello from MaiCore: Edited in editor: Edited in editor: continued')
                    wait('✓ took')
                    fresh_screen('override')

                    # A one-shot editor overrides ui.editor, then a failing
                    # configured editor leaves the keyboard draft intact.
                    override = root / 'override editor.py'
                    override.write_text("from pathlib import Path\nimport sys\n"
                                        "Path(sys.argv[1]).write_text('/literal\\n!no shell\\n$no expansion')\n")
                    send('/set ui.editor false\r')
                    wait('Set ui.editor = false.')
                    send('<<!' + shlex.join([sys.executable, str(override)]) + '\r')
                    wait('input [send/edit/back/cancel]> ')
                    send('send\r')
                    wait('Hello from MaiCore: /literal')
                    wait('✓ took')
                    fresh_screen('failure')
                    assert json.loads(config.read_text())['ui']['editor'] == 'false'
                    send('failed-edit-draft\x18\x05')
                    wait('Editor exited with status 1.')
                    send('-kept\r')
                    wait('Hello from MaiCore: failed-edit-draft-kept')
                    wait('✓ took')
                    fresh_screen('default-editor')
                    send('/set ui.editor none\r')
                    wait('Set ui.editor =')
                    send('<<!\r')
                    wait('input [send/edit/back/cancel]> ')
                    send('\r')
                    wait('Input cancelled; original draft restored.')

                    fresh_screen('file')
                    # Existing file input stays literal and retains newlines.
                    prompt_file = root / 'prompt file.txt'
                    prompt_file.write_text('/file literal\nsecond line\n')
                    send('. "prompt file.txt"\r')
                    wait('✓ took')
                    export = root / f'input-{mode}.json'
                    send(f'/export json {export}\r')
                    wait('Exported')
                    exported = json.loads(export.read_text())
                    texts = [''.join(c.get('text', {}).get('_0', '') for c in m['content'])
                             for m in exported['chat']['messages'] if m['role'] == 'user']
                    assert texts == [
                        'first\nsecond\nthird\nXfourth\nlast café🙂',
                        draft + '-kept',
                        'Edited in editor: Edited in editor: continued',
                        '/literal\n!no shell\n$no expansion',
                        'failed-edit-draft-kept',
                        '/file literal\nsecond line\n',
                    ], texts
                    send('/set ui.line multi\r')
                    wait('Set ui.line = multi.')
                    send('/exit\r')
                    deadline = time.monotonic() + 15
                    while process.poll() is None:
                        assert time.monotonic() < deadline, output.decode(errors='replace')
                        read_pty(master, output, .05)
                    assert process.wait(timeout=5) == 0
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait(timeout=5)
                    os.close(master)
        print('PASS temporary chat titles and chat logs: quiet/verbose/short, first paragraphs, pins on all roles across repeated compaction, stable indexes, redirection, '
              'pinlist, pinned ID completion, one-key chat rewind and first-message/pin boundaries; editor aliases, inline text, attachment preservation, persistence and validation; newline input, editor composition and literal files')


if __name__ == '__main__':
    main()
