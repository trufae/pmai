#!/usr/bin/env python3
"""Exercise chat tabs and agent conversations in the buffer-mode REPL."""
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import ThreadingHTTPServer

from smoke import project_storage, clean_environment, JSONProvider, read_chat, read_pty

CSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
MOVE = re.compile(r'\x1b\[(\d+);(\d+)H')
WORKING = r'[/\\|-]'
requests = []
background_started = threading.Event()
release_background = threading.Event()
held_tabs = {name: threading.Event() for name in ('TAB_FIRST', 'TAB_SECOND', 'MENU_INTERRUPT', 'CLOSE_AGENT')}


class Provider(JSONProvider):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(request)
        users = [m['content'] for m in request['messages'] if m['role'] == 'user']
        latest = users[-1]
        if not request.get('stream', False):
            self.respond({'choices': [{'index': 0, 'message': {'role': 'assistant', 'content': 'MENU_SUMMARY'},
                                      'finish_reason': 'stop'}]})
            return
        if latest.endswith('MENU_INTERRUPT'):
            latest = 'MENU_INTERRUPT'
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        if latest == 'BACKGROUND_REQUEST':
            background_started.set()
            release_background.wait(20)
        answer = f'ANSWER_{latest}\n'
        if latest == 'ROOT_REQUEST':
            answer = ''.join(f'ROOT_ROW_{i}\n' for i in range(45)) + answer
        if latest in held_tabs:
            parts = (f'PARTIAL_{latest} ', answer)
        else:
            parts = (answer[:len(answer)//2], answer[len(answer)//2:])
        for index, chunk in enumerate(parts):
            if index == 1 and latest in held_tabs:
                assert held_tabs[latest].wait(60), latest
            event = {'choices': [{'index': 0, 'delta': {'content': chunk}, 'finish_reason': None}]}
            self.wfile.write(('data: ' + json.dumps(event) + '\n\n').encode())
            self.wfile.flush()
        self.wfile.write(b'data: [DONE]\n\n')
        self.wfile.flush()


def main(binary):
    server = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory(prefix='pmai-conversations-') as directory:
            root = Path(directory)
            prompt = f'{root.name}> '
            config = root / 'config.json'
            config.write_text(json.dumps({
                'defaultAgent': 'main',
                'providers': [{'id': 'mock', 'kind': 'openAICompatible',
                               'baseURL': f'http://127.0.0.1:{server.server_port}/v1'}],
                'agents': [{'id': 'main', 'provider': 'mock', 'model': 'fixture',
                            'instructions': 'SYSTEM_FOR_FORKS', 'toolNames': [],
                            'toolGroupNames': [], 'retry': {'attempts': 0}}],
                'approvals': {'mode': 'yolo'}, 'memory': {'enabled': False},
                'use': {'plan': False}, 'ui': {'mode': 'buffer'},
            }))
            env = clean_environment() | {'TERM': 'xterm-256color', 'NO_PROXY': '127.0.0.1,localhost'}

            def launch(extra=(), home=root / 'home', columns=140):
                master, slave = pty.openpty()
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 26, columns, 0, 0))
                process = subprocess.Popen([binary, '--config', str(config), '--home', str(home),
                    '--no-markdown', *extra], cwd=root, env=env, stdin=slave, stdout=slave, stderr=slave,
                    start_new_session=True)
                os.close(slave)
                return master, process

            master, process = launch()
            captured = bytearray()
            screen = {}

            def read_for(seconds=.15):
                data = bytearray()
                read_pty(master, data, seconds)
                captured.extend(data)
                text = data.decode(errors='replace')
                moves = list(MOVE.finditer(text))
                for index, move in enumerate(moves):
                    row, column = map(int, move.groups())
                    end = moves[index + 1].start() if index + 1 < len(moves) else len(text)
                    content = text[move.end():end]
                    if column == 1 and ('\x1b[2K' in content or re.search(r'\x1b\[\d+X', content)):
                        screen[row] = CSI.sub('', content).replace('\x1b7', '').replace('\x1b8', '')

            def wait_for(text):
                deadline = time.monotonic() + 15
                while text.encode() not in captured:
                    assert process.poll() is None, captured.decode(errors='replace')
                    assert time.monotonic() < deadline, (text, captured.decode(errors='replace'))
                    read_for(.05)
                read_for()

            def send(text):
                captured.clear()
                os.write(master, text.encode())

            def output():
                return '\n'.join(screen.get(row, '') for row in range(1, 25))

            def users(request):
                return [m['content'] for m in request['messages'] if m['role'] == 'user']

            def wait_until(predicate):
                deadline = time.monotonic() + 15
                while not predicate():
                    assert process.poll() is None, captured.decode(errors='replace')
                    assert time.monotonic() < deadline, screen
                    read_for(.05)

            def click_tab(label, offset=0, row=1, button=0):
                column = screen[row].index(label) + offset + 1
                send(f'\x1b[<{button};{column};{row}M\x1b[<{button};{column};{row}m')

            def tab_menu(tab, action):
                click_tab(tab, button=2)
                wait_for(action)
                rendered = captured.decode(errors='replace')
                moves = list(MOVE.finditer(rendered))
                row, column = next(
                    tuple(map(int, move.groups())) for move, following in zip(moves, moves[1:])
                    if action in rendered[move.end():following.start()]
                )
                assert 3 <= row <= 7, (row, rendered)
                send(f'\x1b[<0;{column + 2};{row}M\x1b[<0;{column + 2};{row}m')

            try:
                wait_until(lambda: prompt in screen.get(26, '') and 'mock::fixture' in screen.get(25, ''))
                assert root.name not in screen[25], screen
                send('/chat rename Tab parent\r')
                wait_for('Chat renamed')
                send('ROOT_REQUEST\r')
                wait_for('✓ took')
                send('\x1b[5~')
                read_for()
                scroll_position = output()
                assert 'ROOT_ROW_0' not in scroll_position and 'ROOT_ROW_' in scroll_position
                send('/subagents fork First child\r')
                wait_for('and switched to it.')
                send('CHILD_ONE_REQUEST\r')
                wait_for('✓ took')
                assert users(requests[-1]) == ['ROOT_REQUEST', 'CHILD_ONE_REQUEST'], requests[-1]
                assert 'ANSWER_CHILD_ONE_REQUEST' in output(), screen
                send('\x1b[A\x1b[A')
                wait_until(lambda: screen[26].rstrip().endswith('CHILD_ONE_REQUEST'))
                send('\x1b[1;2A')
                wait_until(lambda: screen[26].rstrip().endswith('/subagents fork First child'))
                send('\x1b[1;2B\x1b[1;2B')
                wait_until(lambda: screen[26].strip() == '#2>')
                # Return using a single Alt+number chord, keeping the parent's anchor.
                send('\x1b1')
                read_for()
                assert 'ANSWER_CHILD_ONE_REQUEST' not in output(), screen
                assert 'ROOT_ROW_' in output(), screen
                send('\x1b[5~')
                read_for()
                anchor = output()
                send('\x1b2')
                read_for()
                send('\x1b1')
                read_for()
                assert output() == anchor, screen
                assert re.search(r'↑ \d+%', screen[25]), screen
                send('\x1b[6~')
                read_for()
                send('/fork --empty Second child\r')
                wait_for('and switched to it.')
                assert 'ROOT_ROW_' not in output(), screen
                send('CHILD_TWO_REQUEST\r')
                wait_for('✓ took')
                assert users(requests[-1]) == ['CHILD_TWO_REQUEST'], requests[-1]
                system = requests[-1]['messages'][0]
                assert system['role'] == 'system', system
                assert system['content'].split('\n\n', 1)[0] == 'SYSTEM_FOR_FORKS', system
                # Drafts (including paste boundaries and cursor position) belong to a tab.
                send('\x1b[200~two draft\x1b[201~\x1b[D')
                read_for()
                send('\x1b[50;3u')  # Alt+2, kitty protocol
                read_for()
                assert 'two draft' not in screen[26], screen
                send('one draft')
                read_for()
                send('\x1b[1;5C')  # Ctrl+Right -> third slot
                read_for()
                assert 'two draft' in screen[26], screen
                send('X\r')
                wait_for('✓ took')
                assert users(requests[-1]) == ['CHILD_TWO_REQUEST', 'two drafXt'], requests[-1]
                send('\x1b2')
                read_for()
                assert 'one draft' in screen[26], screen
                send('\r')
                wait_for('✓ took')
                assert users(requests[-1]) == ['ROOT_REQUEST', 'CHILD_ONE_REQUEST', 'one draft'], requests[-1]
                # Hidden streaming output stays in its destination buffer.
                send('BACKGROUND_REQUEST\r')
                deadline = time.monotonic() + 10
                while not background_started.is_set():
                    assert time.monotonic() < deadline
                    read_for(.05)
                send('\x1b1')
                wait_until(lambda: prompt in screen.get(26, ''))
                send('/sessions\r')
                wait_for('[running] #2 First child')
                pane = captured.decode(errors='replace')
                moves = list(MOVE.finditer(pane))
                child_row, child_column = next(
                    tuple(map(int, move.groups())) for move, following in zip(moves, moves[1:])
                    if int(move[2]) > 1 and '[running] #2 First child' in pane[move.end():following.start()]
                )
                release_background.set()
                wait_for('[done] #2 First child')
                assert 'ANSWER_BACKGROUND_REQUEST' not in output(), screen
                send(f'\x1b[<0;{child_column};{child_row}M\x1b[<0;{child_column};{child_row}m')
                wait_until(lambda: '#2>' in screen.get(26, '') and 'ANSWER_BACKGROUND_REQUEST' in output())
                send('/sessions off\r/subagents fork Nested child\r')
                wait_until(lambda: '#4>' in screen[26] and screen[2].startswith('↳')
                           and 'Main (2)' in screen[2] and '#2 First child (1)' in screen[2]
                           and '#2→#4 Nested child (0)' in screen[2])
                send('nested draft')
                wait_until(lambda: 'nested draft' in screen[26])
                click_tab('Main', row=2)
                wait_until(lambda: prompt in screen[26] and 'nested draft' not in screen[26])
                click_tab('Nested child', row=2)
                wait_until(lambda: '#4> nested draft' in screen[26])
                send('\x7f' * len('nested draft'))
                send('/subagents parent\r')
                wait_until(lambda: '#2>' in screen[26] and 'ANSWER_BACKGROUND_REQUEST' in output())
                send('/jobs focus main\r')
                wait_for('Messages go to this chat again.')
                send('/subagents list\r')
                wait_for('Agent conversations:')
                assert 'First child' in output() and 'Second child' in output(), screen
                send('/sessions pick\r')
                wait_for('Select an agent conversation')
                send('j\r')
                wait_until(lambda: '#2>' in screen.get(26, ''))
                send('/exit\r')
                deadline = time.monotonic() + 10
                while process.poll() is None:
                    assert time.monotonic() < deadline, captured.decode(errors='replace')
                    read_for(.05)
                assert process.returncode == 0
                saved = next((project_storage(root / 'home', root) / 'chats').glob('*.json'))
                chat = json.loads(saved.read_text())
                assert len(chat['subagents']) == 3, chat
                assert all(r['conversationRequest']['messages'] == [] for r in chat['subagents'])
                master_old = master
                master, process = launch(('-r', 'Tab parent'))
                os.close(master_old)
                captured.clear()
                screen.clear()
                wait_for(prompt)
                wait_until(lambda: 'Nested child' in screen.get(2, ''))
                send('\x14')  # The new chat has no subagents.
                wait_until(lambda: '^2 New chat' in screen[1] and not screen.get(2, '').startswith('↳'))
                click_tab('Tab parent')
                wait_until(lambda: 'Nested child' in screen[2])
                send('/tab close 2\r')
                wait_for('Close tab 2')
                send('\x1b[B\r')
                wait_for('Closed tab 2.')
                send('/subagents 2\r')
                wait_for('Messages go to agent#2')
                send('\x1b[A')
                wait_until(lambda: screen[26].rstrip().endswith('/exit'))
                send('\x1b[B')
                wait_until(lambda: screen[26].strip() == '#2>')
                send('RESUMED_CHILD\r')
                wait_for('✓ took')
                assert users(requests[-1])[-1] == 'RESUMED_CHILD', requests[-1]
                assert 'BACKGROUND_REQUEST' in users(requests[-1]), requests[-1]
                assert 'CHILD_TWO_REQUEST' not in users(requests[-1]), requests[-1]
                send('/copy 1 branch-reply.txt\r')
                wait_for('Copied ')
                assert (root / 'branch-reply.txt').read_text().strip() == 'ANSWER_RESUMED_CHILD'
                send('/last\r')
                wait_for('ANSWER_RESUMED_CHILD')
                send('/continue\r')
                wait_for('Nothing to continue: the last reply was complete.')
                send('/msg edit 2 Edited shared history\r')
                wait_for('Edited message 2.')
                send('EDITED_CHILD_FOLLOWUP\r')
                wait_for('✓ took')
                original_child_users = users(requests[-1])
                assert original_child_users[0] == 'Edited shared history', requests[-1]
                current = json.loads(saved.read_text())
                assert current['messages'][1]['content'][0]['text']['_0'] == 'ROOT_REQUEST', current

                # The message goes to the fork immediately alongside the copied chat history.
                send('/fork FORKED_TAB_REQUEST detail\r')
                wait_for('✓ took')
                wait_until(lambda: '^1 Tab parent [^x]' in screen.get(1, '')
                           and re.search(r'\^2 FORKED_TAB_REQUEST.*\[\^x\]', screen[1]))
                assert users(requests[-1]) == ['ROOT_REQUEST', 'FORKED_TAB_REQUEST detail'], requests[-1]
                assert any(m['role'] == 'assistant' and 'ANSWER_ROOT_REQUEST' in m['content']
                           for m in requests[-1]['messages']), requests[-1]
                wait_until(lambda: not screen.get(2, '').startswith('↳'))
                send('/tab prev\r')
                wait_until(lambda: prompt in screen.get(26, '') and 'First child' in screen.get(2, ''))
                send('/subagents next\r')
                wait_until(lambda: re.match(r'#\d+> ', screen.get(26, '')))
                send('ORIGINAL_TAB_CHILD\r')
                wait_for('✓ took')
                assert users(requests[-1]) == original_child_users + ['ORIGINAL_TAB_CHILD'], requests[-1]

                def close_agent(name):
                    start = screen[2].index(name)
                    close = screen[2].index('[^x]', start)
                    click_tab(name, offset=close - start + 2, row=2)

                close_agent('Second child')
                wait_until(lambda: 'Second child' not in screen[2] and '#2> ' in screen[26])
                click_tab('Main', row=2)
                send('/subagents fork Close test\r')
                wait_for('and switched to it.')
                send('CLOSE_AGENT\r')
                wait_for('PARTIAL_CLOSE_AGENT')
                agent_prompt = screen[26].rstrip()
                close_agent('Close test')
                wait_for('Interrupt and close agent')
                send('\r')  # Cancel is selected by default.
                wait_for(agent_prompt)
                send('\x1b[120;5u')  # Ctrl+X on the focused subagent, via the kitty protocol.
                wait_for('Interrupt and close agent')
                send('\x1b[B\r')
                wait_until(lambda: prompt in screen[26] and 'Close test' not in screen[2])
                held_tabs['CLOSE_AGENT'].set()
                send('/exit\r')
                deadline = time.monotonic() + 10
                while process.poll() is None:
                    assert time.monotonic() < deadline, captured.decode(errors='replace')
                    read_for(.05)
                saved_agents = read_chat(saved)['subagents']
                assert any(agent['displayName'] == 'Second child' and agent.get('isArchived')
                           for agent in saved_agents), saved_agents
                assert any(agent['displayName'] == 'Close test' and agent.get('isArchived')
                           and agent['state'] == 'cancelled' for agent in saved_agents), saved_agents
                fork = next(chat for path in saved.parent.glob('*.json')
                            if (chat := read_chat(path))['title'] == 'FORKED_TAB_REQUEST detail')
                assert not fork.get('subagents'), fork
                print('PASS conversations: isolated forks, empty history, tab keys, per-agent drafts and scroll, '
                      'background streaming, continued children, nested parents, job focus, and durable resume')

                tab_home = root / 'tab-home'
                master_old = master
                master, process = launch(home=tab_home, columns=69)
                os.close(master_old)
                captured.clear()
                screen.clear()
                wait_until(lambda: '^1 New chat [^x]' in screen.get(1, '') and prompt in screen.get(26, ''))
                send('unsent first tab\x14')  # Ctrl+T opens a fresh tab without submitting the draft.
                wait_until(lambda: '^2 New chat' in screen.get(1, '') and 'unsent first tab' not in screen[26])
                send('/chat rename Beta\r')
                wait_until(lambda: '^2 Beta' in screen.get(1, ''))
                send('/tab\r')
                wait_for('Select a tab')
                send('k\r')
                wait_until(lambda: 'unsent first tab' in screen[26])
                send('\x7f' * len('unsent first tab') + '/chat rename Alpha\r')
                wait_until(lambda: '^1 Alpha' in screen.get(1, ''))
                send('/tab title Parser review\r')
                wait_until(lambda: '^1 Parser review' in screen.get(1, ''))
                send('TAB_FIRST\x10\x10\x10')
                wait_until(lambda: screen[26].rstrip().endswith('/chat rename Alpha'))
                send('\x1b[112;6u')  # Ctrl+Shift+P through kitty's keyboard protocol.
                wait_until(lambda: screen[26].rstrip().endswith('/tab'))
                send('\x1b[1;2A')  # Shift+Up can reach an input from Beta.
                wait_until(lambda: screen[26].rstrip().endswith('/chat rename Beta'))
                send('\x1b[110;6u')
                wait_until(lambda: screen[26].rstrip().endswith('/tab'))
                send('\x1b[1;2B')
                wait_until(lambda: screen[26].rstrip().endswith('/chat rename Alpha'))
                send('\x0e')  # Ctrl+N advances through history in the current tab.
                wait_until(lambda: screen[26].rstrip().endswith('/tab title Parser review'))
                send('\x1b[110;5u')  # Ctrl+N using kitty's keyboard protocol.
                wait_until(lambda: screen[26].rstrip().endswith('TAB_FIRST'))
                send('\r')
                wait_for('PARTIAL_TAB_FIRST')
                send('/tab next\rTAB_SECOND\r')
                wait_for('PARTIAL_TAB_SECOND')
                assert users(requests[-2]) == ['TAB_FIRST'], requests[-2]
                assert users(requests[-1]) == ['TAB_SECOND'], requests[-1]
                wait_until(lambda: re.search(
                    rf'\^1 {WORKING} Parser review .*\^2 {WORKING} Beta', screen.get(1, '')))

                def saved_reply(title, answer):
                    chats = project_storage(tab_home, root) / 'chats'
                    return any(chat['title'] == title and answer in json.dumps(chat['messages'])
                               for chat in map(read_chat, chats.glob('*.json')))

                # Both requests reached the provider before either was released.
                held_tabs['TAB_FIRST'].set()
                wait_until(lambda: saved_reply('Alpha', 'ANSWER_TAB_FIRST'))
                wait_until(lambda: '^1 🏁 Parser review' in screen.get(1, ''))
                assert 'ANSWER_TAB_FIRST' not in output(), screen
                send('\x1b[49;5u')  # Ctrl+1 using kitty's keyboard protocol.
                wait_until(lambda: 'ANSWER_TAB_FIRST' in output() and '^1 Parser review' in screen.get(1, ''))
                send('\x03')
                wait_for('Nothing to cancel.')
                send('unsent alpha')
                wait_until(lambda: 'unsent alpha' in screen.get(26, ''))
                assert '[Parser review]' not in screen[26], screen
                click_tab('Beta')
                wait_until(lambda: prompt in screen.get(26, '') and 'unsent alpha' not in screen[26])
                send('/tab list\r')
                wait_until(lambda: re.search(rf'2\. \* {WORKING} Beta', captured.decode(errors='replace')))
                send('\x1b[27;5;49~')  # Ctrl+1 using xterm's modifyOtherKeys.
                wait_until(lambda: 'unsent alpha' in screen.get(26, ''))
                send('\x7f' * len('unsent alpha') + '/tab list\r')
                wait_for('1. * Parser review')
                send('/tab title none\r')
                wait_until(lambda: '^1 Alpha' in screen.get(1, ''))
                send('draft before close')
                wait_until(lambda: screen[26].rstrip().endswith('draft before close'))
                click_tab('Beta [^x]', offset=len('Beta '))
                wait_for('Close tab 2 “Beta”?')
                send('\r preserved')
                wait_until(lambda: screen[26].rstrip().endswith('draft before close preserved'))
                assert '^1 Alpha' in screen[1] and 'Beta [^x]' in screen[1], screen
                send('\x18')  # Ctrl+X targets the focused chat, even with a draft.
                wait_for('Close tab 1 “Alpha”?')
                send('\r')
                wait_for('draft before close preserved')
                send('\x7f' * len('draft before close preserved'))
                wait_until(lambda: screen[26].rstrip().endswith(prompt.rstrip()))
                click_tab('Beta [^x]', offset=len('Beta '))
                wait_for('Close tab 2 “Beta”?')
                send('\x1b[B\r')
                wait_for('Closed tab 2.')
                held_tabs['TAB_SECOND'].set()
                wait_until(lambda: saved_reply('Beta', 'ANSWER_TAB_SECOND'))
                assert 'ANSWER_TAB_SECOND' not in output(), screen
                assert 'Beta' not in screen[1], screen

                click_tab('+')
                wait_until(lambda: '^2 New chat' in screen.get(1, ''))
                send('/chat rename A longer second tab\r/tab new A longer third tab\r')
                wait_until(lambda: '^3 A longer third tab' in screen.get(1, ''))
                assert '‹' in screen[1], screen
                send('\x1b[<64;10;1M')
                wait_until(lambda: '^1 Alpha' in screen.get(1, '') and '›' in screen[1])
                click_tab('›')
                wait_until(lambda: '^3 A longer third tab' in screen.get(1, ''))
                click_tab('‹')
                wait_until(lambda: '^1 Alpha' in screen.get(1, ''))
                click_tab('Alpha')
                send('\x1b[51;5u/tab list\r')
                wait_for('3. * A longer third tab')
                send('/tab next\r/tab list\r')
                wait_for('1. * Alpha')
                send('/tab prev\r/tab list\r')
                wait_for('3. * A longer third tab')
                send('/tab use 1\r/tab list\r')
                wait_for('1. * Alpha')
                send('unsent in closed tab\x04')  # Ctrl+D closes the selected tab even with a draft.
                wait_for('Closed tab 1.')
                wait_until(lambda: '^1 A longer second tab' in screen.get(1, ''))
                send('/tab close 2\r')
                wait_for('Close tab 2 “A longer third tab”?')
                send('\x1b[B\r')
                wait_for('Closed tab 2.')
                send('\x18\x1b[B\r')  # Confirm immediately, even when the keys arrive together.
                wait_until(lambda: '^1 New chat [^x]' in screen.get(1, ''))
                send('\x1b[116;5u')  # Ctrl+T using kitty's keyboard protocol.
                wait_until(lambda: '^2 New chat' in screen.get(1, ''))
                send('\x04')
                wait_for('Closed tab 2.')
                send('/chat rename Source\rMENU_SOURCE\r')
                wait_for('✓ took')
                tab_menu('Source', 'Compact chat')
                wait_for('Conversation compacted into a summary.')
                tab_menu('Source', 'Fork into new tab')
                wait_until(lambda: '^2 ' in screen[1])
                send('/chat rename Copy\rMENU_INTERRUPT\r')
                wait_for('PARTIAL_MENU_INTERRUPT')
                click_tab('Source')
                wait_until(lambda: 'PARTIAL_MENU_INTERRUPT' not in output())
                tab_menu('Copy', 'Interrupt agents')
                wait_until(lambda: re.search(r'\^2 🏁 Copy', screen.get(1, '')))
                held_tabs['MENU_INTERRUPT'].set()
                tab_menu('Source', 'Clear buffer')
                wait_until(lambda: not any(screen.get(row, '').strip() for row in range(2, 25)))
                send('/last\r')
                wait_for('ANSWER_MENU_SOURCE')
                send('/tab close 2\r')
                wait_for('Close tab 2')
                send('\x1b[B\r')
                wait_for('Closed tab 2.')
                send('\x04')  # Ctrl+D on the last tab exits the REPL.
                deadline = time.monotonic() + 15
                while process.poll() is None:
                    assert time.monotonic() < deadline, screen
                    read_for(.05)
                assert process.returncode == 0
                print('PASS chat tabs: concurrent isolated streams, saved closed chats, drafts, commands, mouse and keys')
            finally:
                release_background.set()
                for release in held_tabs.values():
                    release.set()
                if process.poll() is None:
                    process.kill()
                    process.wait()
                os.close(master)
    finally:
        server.shutdown()


if __name__ == '__main__':
    main(str(Path(sys.argv[1]).resolve()))
