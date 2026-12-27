#!/usr/bin/env python3
"""Exercise Files scope commands and mandatory path prompts in yolo mode."""
import fcntl
import json
import os
from pathlib import Path
import pty
import queue
import struct
import subprocess
import sys
import tempfile
import termios
import time
from http.server import ThreadingHTTPServer
from smoke import start_server, project_storage, JSONProvider, clean_environment, expect_pty, read_pty, run_repl


answers = queue.Queue()
requests = []


class Provider(JSONProvider):
    def do_GET(self):
        self.respond({'data': [{'id': 'main'}]})

    def do_POST(self):
        requests.append(json.loads(self.rfile.read(int(self.headers['Content-Length']))))
        message = answers.get(timeout=20)
        self.respond({'choices': [{'message': message,
            'finish_reason': 'tool_calls' if message.get('tool_calls') else 'stop'}]})


def call(name, **arguments):
    return {'role': 'assistant', 'content': '', 'tool_calls': [{
        'id': 'path-test', 'type': 'function',
        'function': {'name': name, 'arguments': json.dumps(arguments)}}]}


def enqueue(message, final='TURN FINISHED'):
    answers.put(message)
    answers.put({'role': 'assistant', 'content': final})


def canonical(text):
    # Foundation resolves macOS /private/var aliases to /var; Python uses /private/var.
    return str(text).replace('/private/var/', '/var/')


def main():
    binary = str(Path(sys.argv[1]).resolve())
    env = clean_environment()
    env.update(NO_PROXY='127.0.0.1,localhost', NO_COLOR='1', TERM='xterm-256color')
    server = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
    start_server(server)
    try:
        with tempfile.TemporaryDirectory(prefix='pmai-path-') as directory:
            base = Path(directory).resolve()
            user_home = base / 'user'
            user_home.mkdir()
            env['HOME'] = str(user_home)
            root = base / 'workspace'
            external = base / 'external dir'
            for folder in (root, external, root / 'private'):
                folder.mkdir()
            (root / 'private/secret.txt').write_text('LOCAL SECRET')
            (root / '.env').write_text('HIDDEN SECRET')
            (root / 'server.pem').write_text('PRIVATE KEY FIXTURE')
            (external / 'outside.txt').write_text('EXTERNAL SECRET')
            (root / 'linked').symlink_to(external, target_is_directory=True)
            (base / 'outside.txt').write_text('PROMPT GRANT')
            (root / 'new-cwd').mkdir()
            config = base / 'config.json'
            config.write_text(json.dumps({
                'defaultAgent': 'main',
                'providers': [{'id': 'local', 'kind': 'openAICompatible',
                               'baseURL': f'http://127.0.0.1:{server.server_port}/v1'}],
                'toolSources': [{'id': 'standard', 'kind': 'standard-tools'}],
                'agents': [{'id': 'main', 'provider': 'local', 'model': 'main',
                            'instructions': 'Rules', 'toolGroupNames': ['files', 'pmai'],
                            'retry': {'attempts': 0}, 'autocompact': {'tokens': 0}}],
                'memory': {'enabled': False}, 'use': {'plan': False, 'agentsmd': 'off'},
                # Permission handshakes need fresh prompts, not transcript redraws.
                'approvals': {'mode': 'yolo'}, 'ui': {'mode': 'classic', 'tools': 0}}))
            original_config = config.read_text()
            command = [binary, '--config', str(config), '--home', str(base / 'home'),
                       '--no-stream', '--no-markdown']

            # Launch grants are active on the first turn, retain saved rules,
            # and can be revoked without being saved as configuration rules.
            notes = user_home / 'notes'
            notes.mkdir()
            (notes / 'private.txt').write_text('DENIED LAUNCH FIXTURE')
            launch_config = json.loads(original_config)
            launch_config['fileAccess'] = {'outside': 'deny', 'rules': [
                {'path': str(notes / 'private.txt'), 'access': 'deny', 'descendants': False}]}
            config.write_text(json.dumps(launch_config))
            launch = [binary, '--cd', 'workspace', '--config', '../config.json',
                      '--home', str(base / 'home'), '--no-stream', '--no-markdown',
                      '--add-dir', '../external dir', '--add-dir', '~/notes']
            enqueue(call('files_read', path=str(external / 'outside.txt')))
            enqueue(call('files_read', path=str(notes / 'private.txt')))
            granted, _, _, _, revoked = run_repl(launch, ['/path', 'Read shared file', 'Read denied file',
                '/path del "../external dir"', '/path'], cwd=base, env=env, split=True)
            assert canonical(f'Files workspace:   {root}') in canonical(granted), granted
            assert canonical(f'allow {external} [session grant]') in canonical(granted), granted
            assert canonical(f'allow {notes} [session grant]') in canonical(granted), granted
            assert canonical(f'{external} [session grant]') not in canonical(revoked), revoked
            assert 'EXTERNAL SECRET' in json.dumps(requests[1]), requests[1]
            assert 'Files access denied' in json.dumps(requests[-1]), requests[-1]
            saved = json.loads(config.read_text())['fileAccess']['rules']
            assert canonical(json.dumps(saved, sort_keys=True)) == canonical(
                json.dumps(launch_config['fileAccess']['rules'], sort_keys=True)), saved
            config.write_text(original_config)
            requests.clear()

            # A filesystem-root grant must not hang while recording symlink
            # provenance for an ordinary file outside the workspace.
            enqueue(call('files_read', path=str(external / 'outside.txt')))
            enqueue(call('files_write', path=str(external / 'new.txt'), content='ROOT GRANT'))
            enqueue(call('files_read', path='private/secret.txt'))
            output = run_repl(command, ['/path allow /', '/path deny private',
                'Read outside', 'Write outside', 'Read denied file'], cwd=root, env=env, timeout=15)
            assert 'EXTERNAL SECRET' in json.dumps(requests[1]), requests[1]
            assert (external / 'new.txt').read_text() == 'ROOT GRANT', output
            assert 'Files access denied' in json.dumps(requests[-1]), requests[-1]
            config.write_text(original_config)
            requests.clear()

            # Built-in /tmp access also works with old saved policies and outside deny.
            with tempfile.TemporaryDirectory(prefix='pmai-scratch-', dir='/tmp') as scratch:
                scratch_file = Path(scratch) / 'gen.py'
                legacy = json.loads(original_config)
                legacy['fileAccess'] = {'outside': 'deny', 'hidden': 'ask', 'rules': []}
                legacy_config = base / 'legacy-path.json'
                legacy_config.write_text(json.dumps(legacy))
                enqueue(call('files_write', path=str(scratch_file), content="print('scratch')"))
                enqueue(call('files_read', path=str(scratch_file.resolve())))
                output = run_repl([binary, '--config', str(legacy_config), '--home', str(base / 'home'),
                    '--no-stream', '--no-markdown'], ['Create a script', 'Read the script', '/path'],
                    cwd=root, env=env)
                assert scratch_file.read_text() == "print('scratch')", output
                assert '[temporary; default]' in output, output
                assert "print('scratch')" in json.dumps(requests[-1]), requests[-1]
                requests.clear()

            output = run_repl(command, ['/pwd', '/path', '/longhelp path',
                '/path allow "../external dir"', '/path deny private', '/path ask .',
                '/path outside deny', '/path', '/path del .', '/path del "../external dir"',
                '/cd new-cwd', '/path'], cwd=root, env=env)
            assert canonical(f'Current directory: {root}') in canonical(output), output
            assert canonical(f'allow {external}') in canonical(output) and canonical(f'deny {root / "private"}') in canonical(output), output
            assert canonical(f'ask {root}') in canonical(output) and 'Outside allowed paths: deny' in output, output
            assert canonical(f'Current directory: {root / "new-cwd"}') in canonical(output), output
            assert 'Hidden paths:          ask' in output, output
            settings = json.loads(config.read_text())['fileAccess']
            assert settings['hidden'] == 'ask' and settings['outside'] == 'deny', settings
            assert any(rule['path'].endswith('/etc') and rule['access'] == 'ask'
                       for rule in settings['rules']), settings
            assert any(rule['path'].endswith('/.ssh') and rule['access'] == 'ask'
                       for rule in settings['rules']), settings
            assert any(rule['path'].endswith('/.config') and rule['access'] == 'ask'
                       for rule in settings['rules']), settings

            # Saved edits survive restarts; removing all defaults does not reseed them.
            output = run_repl(command, ['/path', '/path hidden deny', '/path del /etc',
                '/path del ~/.ssh', '/path del ~/.gnupg', '/path del /root', '/path del ~/.config', '/path del private'], cwd=root, env=env)
            assert canonical(f'deny {root / "private"}') in canonical(output), output
            assert 'Outside allowed paths: deny' in output, output
            output = run_repl(command, ['/path'], cwd=root, env=env)
            assert 'Hidden paths:          deny' in output, output
            assert all(title in output for title in ('Workspace', 'Defaults', 'Additional paths', 'Saved rules')), output
            assert 'Deny rules override' not in output and 'Shell commands and other tools' not in output, output
            assert '/longhelp path — commands and policy details' in output, output
            assert '\x1b[' not in output, output
            assert json.loads(config.read_text())['fileAccess']['rules'] == [], config.read_text()

            # Link policy persists and only permits access through workspace paths.
            config.write_text(original_config)
            enqueue(call('files_list', path='linked'))
            enqueue(call('files_read', path=str(external / 'outside.txt')))
            output = run_repl(command, ['/path symlinks allow', 'List the link',
                'Read direct outside', '/path'], cwd=root, env=env)
            assert 'linked/outside.txt' in json.dumps(requests[-2]), requests[-2]
            assert 'Files access denied' in json.dumps(requests[-1]), requests[-1]
            assert 'Workspace symlinks:    allow' in output, output
            assert json.loads(config.read_text())['fileAccess']['symlinks'] == 'allow'
            output = run_repl(command, ['/path'], cwd=root, env=env)
            assert 'Workspace symlinks:    allow' in output, output
            requests.clear()
            enqueue(call('files_read', path='linked/outside.txt'))
            output = run_repl(command, ['/path symlinks ask', 'Inspect ./linked/outside.txt', '/path'],
                              cwd=root, env=env)
            assert 'was not approved' in json.dumps(requests[-1]), requests[-1]
            assert '[session grant]' not in output, output
            requests.clear()

            # Startup defaults require a person even for hidden prompt-named paths in yolo.
            config.write_text(original_config)
            for path in ['.env', str(root / '.env'), 'server.pem', '/etc/pmai-policy-smoke']:
                enqueue(call('files_read', path=path))
            output = run_repl(command, ['Read hidden', 'Inspect ' + str(root / '.env'),
                'Read key', 'Read system settings'], cwd=root, env=env)
            tool_messages = [json.dumps(m) for req in requests for m in req['messages'] if m['role'] == 'tool']
            assert sum('was not approved' in m for m in tool_messages) >= 3, tool_messages
            assert not any('HIDDEN SECRET' in m or 'PRIVATE KEY FIXTURE' in m for m in tool_messages), tool_messages
            assert '[session grant]' not in run_repl(command, ['/path'], cwd=root, env=env)
            requests.clear()

            # Noninteractive policy prompts fail closed even with normal tool approval in yolo.
            config.write_text(original_config)
            enqueue(call('files_read', path='private/secret.txt'))
            enqueue(call('files_read', path=str(external / 'outside.txt')))
            enqueue(call('files_read', path=str(external / 'outside.txt')))
            enqueue(call('files_read', path=str(external / 'outside.txt')))
            enqueue(call('pmai_run', command='/path allow /'))
            enqueue(call('pmai_run', command='/cd /'))
            output = run_repl(command, ['/path deny private',
                '/tools set files filesDisplayName sandbox', 'Read private',
                '/path outside ask', 'Read outside', '/path allow "../external dir"', 'Read granted',
                '/path ask "../external dir"', 'Read asked', 'Change policy', 'Change cwd'],
                cwd=root, env=env)
            tool_messages = [json.dumps(m) for req in requests for m in req['messages'] if m['role'] == 'tool']
            assert any('Files access denied' in m for m in tool_messages), tool_messages
            assert any('EXTERNAL SECRET' in m for m in tool_messages), tool_messages
            assert sum('was not approved' in m for m in tool_messages) >= 2, tool_messages
            assert any('Only the person at the REPL' in m for m in tool_messages), tool_messages
            assert 'TURN FINISHED' in output, output
            requests.clear()

            # Existing explicit-prompt grants in yolo remain automatic, with a teaching hint.
            config.write_text(original_config)
            enqueue(call('files_read', path=str(base / 'outside.txt')))
            output = run_repl(command, ['Inspect ' + str(base / 'outside.txt'), '/path'], cwd=root, env=env)
            assert 'Use /path to review, deny, or require prompts' in output, output
            assert '[session grant]' in output, output
            assert 'PROMPT GRANT' in json.dumps(requests[-1]), requests[-1]
            requests.clear()

            config.write_text(original_config)
            enqueue(call('files_read', path='private/secret.txt'))
            output = run_repl(command, ['/chat rename File audit', 'Read a normal file', '/chat files'], cwd=root, env=env)
            chats = [json.loads(p.read_text()) for p in (project_storage(base / 'home', root) / 'chats').glob('*.json')]
            audit = next(chat for chat in chats if chat['title'] == 'File audit')
            assert list(map(canonical, audit['accessedFiles'])) == [canonical(root / 'private/secret.txt')], audit
            assert canonical(root / 'private/secret.txt') in canonical(output), output
            output = run_repl(command + ['-r', 'File audit'], ['/chat files', '/chat clear', '/chat files'], cwd=root, env=env)
            assert canonical(root / 'private/secret.txt') in canonical(output), output
            assert 'No recorded file accesses' in output, output
            requests.clear()

            # A fixed Files root is listed separately from the process cwd.
            fixed = json.loads(config.read_text())
            fixed['toolSources'][0]['options']['filesRoot'] = str(external)
            fixed_config = base / 'fixed.json'
            fixed_config.write_text(json.dumps(fixed))
            output = run_repl([binary, '--config', str(fixed_config), '--home', str(base / 'fixed-home')],
                              ['/path'], cwd=root, env=env)
            assert canonical(f'Files workspace:   {external}') in canonical(output) and '[fixed root]' in output, output

            # Real terminal: yolo cannot auto-approve asks or release pending path prompts.
            config.write_text(original_config)
            master, slave = pty.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 36, 180, 0, 0))
            process = subprocess.Popen(command, cwd=root, env=env, stdin=slave,
                                       stdout=slave, stderr=slave, start_new_session=True)
            os.close(slave)
            pending = bytearray()
            def send(text):
                os.write(master, (text + '\r').encode())
            def expect(text):
                return expect_pty(master, process, pending, canonical(text), 20)
            def finished(text):
                expect(text)
                expect('✓ took')

            try:
                expect('> ')
                # /vdb must keep the REPL reader parked while asking for access.
                send('/vdb index linked')
                expect('follow symlink from')
                expect('approve [y/a/s/n/c]> ')
                send('n')
                expect('was not approved')
                expect('> ')
                # External workspace links prompt by default, including with outside deny.
                for answer, final in [('y', 'LINK APPROVED'), ('n', 'LINK REJECTED')]:
                    enqueue(call('files_read', path='linked/outside.txt'), final)
                    send('Read ./linked/outside.txt')
                    expect('follow symlink from')
                    expect('approve [y/a/s/n/c]> ')
                    send(answer)
                    finished(final)
                    if answer == 'y':
                        assert 'EXTERNAL SECRET' in json.dumps(requests[-1]), requests[-1]
                    else:
                        assert 'was not approved' in json.dumps(requests[-1]), requests[-1]
                requests.clear()
                send('/path ask private')
                expect(f'Files policy: ask {root / "private"}')
                enqueue(call('files_read', path='private/secret.txt'), 'FIRST FINISHED')
                send('Read private')
                shown = expect('answer y (yes, this access)')
                if 'approve [y/a/s/n/c]> ' not in shown:
                    expect('approve [y/a/s/n/c]> ')
                send('invalid')
                expect('Answer y/a/s/n/c for files_path_access')
                assert len(requests) == 1, requests
                send('/set tool.approval yolo')
                expect('yolo')
                assert len(requests) == 1, requests
                send('y')
                finished('FIRST FINISHED')
                enqueue(call('files_read', path='private/secret.txt'), 'SECOND FINISHED')
                send('Read again')
                expect('approve [y/a/s/n/c]> ')
                send('n')
                finished('SECOND FINISHED')
                assert 'was not approved' in json.dumps(requests[-1]), requests[-1]

                # The default hidden rule also asks on every access.
                for answer, final in [('y', 'HIDDEN FIRST'), ('n', 'HIDDEN SECOND')]:
                    enqueue(call('files_read', path='.env'), final)
                    send('Read hidden')
                    expect('approve [y/a/s/n/c]> ')
                    send(answer)
                    finished(final)
                assert 'was not approved' in json.dumps(requests[-1]), requests[-1]

                # Prompt-named external paths get a grant and teach /path.
                send('/path outside ask')
                expect('Files access outside allowed paths: ask')
                answers.put({'role': 'assistant', 'content': 'GRANT FINISHED'})
                send('Inspect ' + str(base / 'outside.txt'))
                expect("tool 'files_path_access'")
                expect('approve [y/a/s/n/c]> ')
                send('y')
                expect('Use /path to review, deny, or require prompts')
                finished('GRANT FINISHED')
                send('/path')
                expect(f'allow {base / "outside.txt"} [session grant]')
                send('/path del ' + str(base / 'outside.txt'))
                expect('Removed explicit Files rule/grant')

                # s at a path prompt approves future asks without saving yolo.
                saved_config = config.read_bytes()
                settings = project_storage(base / 'home', root) / 'settings.json'
                saved_settings = settings.read_bytes()
                enqueue(call('files_read', path='private/secret.txt'), 'SESSION PATH YOLO')
                send('Read private')
                expect('approve [y/a/s/n/c]> ')
                send('s')
                finished('SESSION PATH YOLO')
                enqueue(call('files_read', path='.env'), 'SESSION HIDDEN YOLO')
                send('Read hidden')
                finished('SESSION HIDDEN YOLO')
                assert 'HIDDEN SECRET' in json.dumps(requests[-1]), requests[-1]
                assert settings.read_bytes() == saved_settings
                assert config.read_bytes() == saved_config

                # Session ask restores prompts; s also works at a normal tool prompt.
                send('/set tool.approval ask session')
                expect('ask for this session')
                enqueue(call('files_read', path='private/secret.txt'), 'SESSION TOOL YOLO')
                send('Read private')
                expect('approve [y/a/s/t/n/e/c]> ')
                send('s')
                finished('SESSION TOOL YOLO')
                assert settings.read_bytes() == saved_settings
                assert config.read_bytes() == saved_config

                # Explicit denies remain effective while session yolo is active.
                send('/path deny private')
                expect(f'Files policy: deny {root / "private"}')
                enqueue(call('files_read', path='private/secret.txt'), 'SESSION DENIED')
                send('Read private')
                finished('SESSION DENIED')
                assert 'Files access denied' in json.dumps(requests[-1]), requests[-1]
                send('/path ask private')
                expect(f'Files policy: ask {root / "private"}')
                send('/exit')
                deadline = time.monotonic() + 10
                while process.poll() is None and time.monotonic() < deadline:
                    read_pty(master, pending, .1)
                assert process.poll() == 0, pending.decode(errors='replace')
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
                os.close(master)

            # Session yolo disappears after restarting, even though tool yolo is saved.
            requests.clear()
            enqueue(call('files_read', path='private/secret.txt'))
            run_repl(command, ['Read private'], cwd=root, env=env)
            assert 'was not approved' in json.dumps(requests[-1]), requests[-1]

            # a at a path prompt persists yolo for this project, including paths.
            requests.clear()
            master, slave = pty.openpty()
            process = subprocess.Popen(command, cwd=root, env=env, stdin=slave,
                                       stdout=slave, stderr=slave, start_new_session=True)
            os.close(slave)
            pending = bytearray()
            saved_config = config.read_bytes()
            try:
                expect('> ')
                enqueue(call('files_read', path='private/secret.txt'), 'ALWAYS PATH YOLO')
                send('Read private')
                expect('approve [y/a/s/n/c]> ')
                send('a')
                expect('ALWAYS PATH YOLO')
                assert json.loads(settings.read_text())['pathYolo'] is True
                assert config.read_bytes() == saved_config
                send('/exit')
                deadline = time.monotonic() + 10
                while process.poll() is None and time.monotonic() < deadline:
                    read_pty(master, pending, .1)
                assert process.returncode == 0
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
                os.close(master)
            requests.clear()
            enqueue(call('files_read', path='private/secret.txt'))
            run_repl(command, ['Read private'], cwd=root, env=env)
            assert 'LOCAL SECRET' in json.dumps(requests[-1]), requests[-1]
    finally:
        server.shutdown()
        server.server_close()
    print('path policy CLI smoke passed')


if __name__ == '__main__':
    main()
