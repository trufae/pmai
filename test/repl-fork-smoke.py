#!/usr/bin/env python3
"""Check chat forks, switching, and independent continuation without a model server."""
import json
from pathlib import Path
import shlex
import sys
import tempfile
from smoke import project_storage, clean_environment, read_chat, run_repl


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix='pmai-fork-') as directory:
        root = Path(directory).resolve()
        config = root / "fork's config.json"
        config.write_text(json.dumps({
            'defaultAgent': 'main',
            'providers': [{'id': 'hello', 'kind': 'hello',
                           'baseURL': 'http://saved.example/v1'}],
            'agents': [{'id': 'main', 'provider': 'hello', 'model': 'saved-model',
                        'instructions': 'Saved instructions.'}],
            'use': {'plan': False},
        }))
        environment = dict(clean_environment(), PWD=str(root))

        def run(commands=(), args=(), split=False):
            return run_repl(
                [binary, '--config', str(config), '--home', str(root / 'home'),
                 '--no-markdown', '--no-stream', *args], commands,
                cwd=root, env=environment, split=split)

        def chat_file(title):
            return next(path for path in (project_storage(root / 'home', root) / 'chats').glob('*.json')
                        if read_chat(path)['title'] == title)

        def chat(title):
            snapshot = read_chat(chat_file(title))
            # Swift encodes these sets as arrays in arbitrary order.
            for agent in [snapshot['primaryAgent'], *snapshot['runtimeConfiguration']['agents']]:
                for key in ('toolNames', 'toolGroupNames', 'subagentNames'):
                    agent[key].sort()
                if 'proxyExposedTools' in agent:
                    agent['proxyExposedTools'].sort()
            return snapshot

        run(['/chat rename Original', 'Shared history.'])
        notes = root / 'notes.txt'
        notes.write_text('Pending notes for either branch.')
        run([f'/attach {notes}'], ['-r', 'Original'])
        original = chat('Original')
        assert original['pendingContent'], original

        def assert_original_unchanged():
            # Check the saved conversation independently of diagnostic timestamps.
            current = chat('Original')
            for key in ('id', 'sessionID', 'primaryAgent', 'messages', 'pendingContent', 'runtimeConfiguration'):
                assert current[key] == original[key], key

        output = run(['/chat fork', '/chat info'], ['-r', 'Original'])
        assert "Forked 'Original' into 'Original (fork)' and switched to it." in output, output
        fork = chat('Original (fork)')
        assert fork['id'] != original['id'] and fork['sessionID'] != original['sessionID']
        assert fork['createdAt'] == fork['updatedAt']
        for key in ('primaryAgent', 'messages', 'pendingContent', 'runtimeConfiguration'):
            assert fork[key] == original[key], (key, fork, original)
        assert_original_unchanged()

        # The command switches immediately: edits and messages belong to the copy.
        output = run(['/chat fork Alternative branch', '/msg edit 2 Changed only here.',
                      'Continue the fork.', '/chat use Original', '/chat resume', '/msg log'],
                     ['-r', 'Original'], split=True)
        assert 'Changed only here.' not in output[-1], output[-1]
        assert 'Continue the fork.' not in output[-1], output[-1]
        branch = chat('Alternative branch')
        assert 'Continue the fork.' in json.dumps(branch['messages'])
        assert not branch['pendingContent'], branch
        assert_original_unchanged()
        branch_bytes = chat_file('Alternative branch').read_bytes()
        # A pasted command must reopen the selected chat from outside the project.
        command = shlex.split(next(line[line.index('pmai -C '):] for line in output[-2].splitlines()
                                   if 'pmai -C ' in line))
        reopened = run_repl([binary, *command[1:]], ['/chat info', 'Continue the original.'],
                            cwd=root.parent, env=dict(environment, PWD=str(root.parent)))
        assert original['id'] in reopened, reopened
        assert chat_file('Alternative branch').read_bytes() == branch_bytes
        assert 'Continue the original.' not in json.dumps(branch['messages'])

        # Archived originals stay archived; their forks can continue as active chats.
        run(['/chat archive'], ['-r', 'Original'])
        archived = chat('Original')
        run(['/chat fork From archive'], ['-r', 'Original'])
        assert chat('Original')['isArchived']
        assert not chat('From archive')['isArchived']
        assert chat('From archive')['messages'] == archived['messages']

        # A tab can show a page of a saved chat. Forking must copy the whole history.
        paged = chat('From archive')
        pair = paged['messages'][1:3]
        paged['messages'] = paged['messages'][:1] + [
            message | {'id': f'fork-fixture-{index}-{message["role"]}'}
            for index in range(32) for message in pair
        ]
        chat_file('From archive').write_text(json.dumps(paged))
        output = run(['/tab fork', '/tab list', '/view forks', '/longhelp tab'], ['-r', 'From archive'])
        assert '1. From archive\n2. * From archive (fork)' in output, output
        assert '└─ From archive\n   └─ › From archive (fork)' in output, output
        assert '/tab fork [TITLE]' in output, output
        tab_fork = chat('From archive (fork)')
        assert tab_fork['id'] != paged['id'] and tab_fork['sessionID'] != paged['sessionID']
        assert tab_fork['messages'] == chat('From archive')['messages'] == paged['messages']

        # An empty fork is explicitly kept and can be resumed.
        run(['/chat fork'])
        empty = chat('New chat (fork)')
        run(['/chat info'], ['-r', empty['id']])
        assert chat('New chat (fork)')['id'] == empty['id']
        assert '/chat fork [TITLE]' in run(['/longhelp chat'])
        print('PASS forks: full snapshots, fresh identities, immediate switching, '
              'independent edits and continuation, archived and empty chats, and resume')


if __name__ == '__main__':
    main()
