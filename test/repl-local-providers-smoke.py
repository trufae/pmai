#!/usr/bin/env python3
"""Check local-provider discovery, URL-free setup, selection, and persistence."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from queue import SimpleQueue

from smoke import JSONProvider, clean_environment, run_repl


def check_provider_repair(binary, root):
    requests = SimpleQueue()

    class Provider(JSONProvider):
        def do_GET(self):
            requests.put((self.path, self.headers.get('Authorization')))
            if self.path == '/proxy/v1/models':
                self.respond({'data': [{'id': 'fixture-model'}]})
            else:
                self.respond({'error': 'Unknown route'}, 404)

    with ThreadingHTTPServer(('127.0.0.1', 0), Provider) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            port = server.server_port
            old_url = f'http://127.0.0.2:{port}/proxy/v1/'
            new_url = f'http://127.0.0.1:{port}/proxy/v1/'
            provider = {'id': 'moved', 'kind': 'openai', 'baseURL': old_url,
                        'defaultModel': 'fixture-model', 'apiKey': 'local-fixture', 'timeout': 10}
            config = root / 'repair.json'
            config.write_text(json.dumps({'defaultAgent': 'main', 'providers': [provider],
                                          'agents': [{'id': 'main', 'provider': 'moved', 'model': 'fixture-model'}],
                                          'memory': {'enabled': False}}))
            command = [binary, '--config', str(config), '--home', str(root / 'repair-home'),
                       '--no-markdown', '--no-stream']
            env = clean_environment()
            output = run_repl(command, ['/provider scan moved 127.0.0.1/32'], cwd=root, env=env)
            assert 'fixture-model' in output and '/provider scan moved --use IP' in output, output
            assert json.loads(config.read_text())['providers'][0]['baseURL'] == old_url
            assert requests.get_nowait() == ('/proxy/v1/models', None)

            repair, models = run_repl(command, ['/provider scan moved --use 127.0.0.1', '/models moved'],
                                      cwd=root, env=env, split=True)
            assert 'saved and reloaded' in repair and '1 of 1 models' in models, (repair, models)
            assert requests.get_nowait() == ('/proxy/v1/models', None)
            assert requests.get_nowait() == ('/proxy/v1/models', 'Bearer local-fixture')
            saved = json.loads(config.read_text())['providers'][0]
            assert all(saved.get(key) == value for key, value in (provider | {'baseURL': new_url}).items()), saved
        finally:
            server.shutdown()
            thread.join()


def check_incognito(binary, root):
    requests = SimpleQueue()
    temp = root / 'incognito-tmp'
    temp.mkdir()

    class Provider(JSONProvider):
        def do_GET(self):
            self.respond({'data': [{'id': 'fixture-model'}]})

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            requests.put((body, list(temp.glob('pmai-http-*'))))
            self.respond({'choices': [{'message': {'role': 'assistant', 'content': 'Fixture reply'},
                                       'finish_reason': 'stop'}]})

    project = root / 'incognito-project'
    project.mkdir()
    (project / 'pmai.json').write_text('Ignored project configuration')
    (project / 'AGENTS.md').write_text('Project instruction sentinel')
    home = root / 'incognito-home'
    config = home / 'config' / 'config.json'
    config.parent.mkdir(parents=True)
    with ThreadingHTTPServer(('127.0.0.1', 0), Provider) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            config.write_text(json.dumps({
                'providers': [{'id': 'agent-connection', 'kind': 'acp'},
                              {'id': 'fixture', 'kind': 'openai',
                               'defaultModel': 'fixture-model',
                               'options': {'httpTransport': 'curl'},
                               'baseURL': f'http://127.0.0.1:{server.server_port}/v1'}],
                'agents': [{'id': 'main', 'provider': 'agent-connection', 'model': 'agent-model',
                            'instructions': 'Saved instruction sentinel', 'toolNames': ['run'],
                            'options': {'additional': {'store': True}}}],
            }))
            original_config = config.read_bytes()
            command = [binary, '--home', str(home), '--no-markdown', '--no-stream']
            env = clean_environment() | {'PMAI_HISTORY': str(home / 'input-history'),
                                         'TMPDIR': str(temp), 'TEMP': str(temp), 'TMP': str(temp)}
            output = run_repl([*command, '-i'], ['Private first', 'Private follow-up', '/new', 'Private reset'],
                              cwd=project, env=env)
            assert output.count('Fixture reply') == 3, output
            source = 'int main(void) {\n  return 0;\n}\n'
            for flags, stdin in [([], ''), ([], source), (['-s'], source)]:
                result = subprocess.run([*command, '--incognito', '-q', *flags, 'Private one-shot'],
                                        cwd=project, env=env, input=stdin, text=True,
                                        capture_output=True, timeout=30)
                assert result.returncode == 0 and result.stdout.strip() == 'Fixture reply', result
            captured = [requests.get_nowait() for _ in range(6)]
            assert all(not paths for _, paths in captured), captured
            bodies = [body for body, _ in captured]
            assert all(body['store'] is False and 'tools' not in body for body in bodies), bodies
            assert 'sentinel' not in json.dumps(bodies) and str(project) not in json.dumps(bodies), bodies
            turns = [[m['content'] for m in body['messages'] if m['role'] != 'system'] for body in bodies]
            assert turns[:4] == [['Private first'], ['Private first', 'Fixture reply', 'Private follow-up'],
                                 ['Private reset'], ['Private one-shot']], turns
            for [parts] in turns[4:]:
                prompt, attachment = parts
                assert prompt['text'] == 'Private one-shot' and source in attachment['text'], parts
            refused = subprocess.run([*command, '--incognito', '--resume'], cwd=project, env=env,
                                     text=True, capture_output=True, timeout=30)
            assert refused.returncode != 0 and 'requires a fresh session' in refused.stderr, refused
            refused = subprocess.run([*command, '--incognito', '--provider', 'agent-connection'],
                                     cwd=project, env=env, text=True, capture_output=True, timeout=30)
            assert refused.returncode != 0 and 'cannot be used in incognito chat' in refused.stderr, refused
            assert set(project.iterdir()) == {project / 'pmai.json', project / 'AGENTS.md'}
            assert set(home.rglob('*')) == {config.parent, config}
            assert config.read_bytes() == original_config
        finally:
            server.shutdown()
            thread.join()


def main():
    binary = str(Path(sys.argv[1]).resolve())
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith(('PMAI_', 'MAI_', 'OPENAI_', 'HF_'))}
    with tempfile.TemporaryDirectory(prefix='pmai-local-providers-') as directory:
        root = Path(directory)
        check_incognito(binary, root)
        check_provider_repair(binary, root)
        config = root / 'config.json'
        config.write_text(json.dumps({
            'defaultAgent': 'main',
            'providers': [{'id': 'hello', 'kind': 'hello'}],
            'agents': [{'id': 'main', 'provider': 'hello', 'model': 'hello'}],
            'memory': {'enabled': False},
        }))

        def run(commands, args=(), env=None, allow_errors=False, config_path=config, home_path=root / 'home'):
            config_args = ['--config', str(config_path)] if config_path is not None else []
            result = subprocess.run(
                [binary, *config_args, '--home', str(home_path),
                 '--no-markdown', '--no-stream', *args],
                cwd=root, env=environment | {'HF_HOME': str(root / 'hf')} | (env or {}),
                input='\n'.join([*commands, '/exit', '']), text=True,
                capture_output=True, timeout=30)
            output = result.stdout + result.stderr
            assert result.returncode == 0, output
            if not allow_errors:
                assert 'error:' not in output, output
            return output

        output = run(['/provider list', '/longhelp provider'])
        assert '--kind apple' in output and '--kind mlx' in output, output
        assert [p['id'] for p in json.loads(config.read_text())['providers']] == ['hello']
        assert not re.search(r'^\s*\*?\s*apple\s+Apple Intelligence\b', output, re.M), output
        assert not re.search(r'^\s*\*?\s*mlx\s+MLX Local\b', output, re.M), output
        if sys.platform == 'darwin':
            output = run(['/provider add apple --kind apple', '/provider add mlx --kind mlx',
                          '/provider list'])
            assert re.search(r'^\s*\*?\s*apple\s+Apple Intelligence\b', output, re.M), output
            assert re.search(r'^\s*\*?\s*mlx\s+MLX Local\b', output, re.M), output
            output = run(['/provider use apple', '/model -chat'])
            assert 'Chat: apple::on-device' in output, output
            output = run(['/provider', '/model -chat'], env={'OPENAI_BASE_URL': 'not-a-url'})
            assert 'Current provider: apple' in output, output
            assert 'Chat: apple::on-device' in output, output
            output = run(['/provider use mlx', '/model -chat', '/models mlx'], allow_errors=True)
            assert 'Chat: mlx::LiquidAI/LFM2.5-1.2B-Instruct-MLX-4bit' in output, output
            assert 'Unknown provider' not in output, output
            for provider, model in (('apple', 'on-device'),
                                    ('mlx', 'LiquidAI/LFM2.5-1.2B-Instruct-MLX-4bit')):
                output = run(
                    ['/provider', '/model -chat'], args=['--provider', provider],
                    config_path=None, home_path=root / f'fresh-{provider}/.pmai',
                    env={'HOME': str(root / f'fresh-{provider}'),
                         'OPENAI_BASE_URL': 'not-a-url',
                         'PMAI_API_KEY_FILE': str(root / 'missing-remote-key')})
                assert f'Chat: {provider}::{model}' in output, output
                fresh_config = root / f'fresh-{provider}/.pmai/config/config.json'
                assert [p['id'] for p in json.loads(fresh_config.read_text())['providers']] == [provider]

        run(['/provider add personal-apple --kind apple',
             '/provider add personal-mlx --kind mlx --model mlx-community/LFM2-350M-MLX',
             '/provider use personal-mlx'])
        saved = json.loads(config.read_text())
        providers = {provider['id']: provider for provider in saved['providers']}
        assert providers['personal-apple']['kind'] == 'apple', providers
        assert providers['personal-apple']['defaultModel'] == 'on-device', providers
        assert providers['personal-mlx']['kind'] == 'mlx', providers
        assert providers['personal-mlx']['defaultModel'] == 'mlx-community/LFM2-350M-MLX', providers
        assert all(not providers[name].get('baseURL') for name in ('personal-apple', 'personal-mlx'))
        output = run(['/provider', '/model -chat'], env={'OPENAI_BASE_URL': 'not-a-url'})
        assert 'Current provider: personal-mlx' in output, output
        assert 'Chat: personal-mlx::mlx-community/LFM2-350M-MLX' in output, output

        before = json.loads(config.read_text())['providers']
        output = run(['/provider add broken --kind mlx http://127.0.0.1:1/v1',
                      '/provider add missing', '/provider add malformed --kind'])
        assert 'Usage: /provider add' in output, output
        assert json.loads(config.read_text())['providers'] == before
        output = run(['/provider rename personal-mlx renamed-mlx', '/provider', '/model -chat'])
        assert 'Current provider: renamed-mlx' in output, output
        assert 'Chat: renamed-mlx::mlx-community/LFM2-350M-MLX' in output, output
        assert 'Current provider: renamed-mlx' in run(['/provider'], args=['--resume'])
        assert not (root / 'hf').exists(), 'discovery or setup downloaded model data'

        output = run(['/provider add chatgpt --kind chatgpt --model account-model',
                      '/provider add work --kind chatgpt', '/provider status chatgpt',
                      '/provider use chatgpt', '/model -chat'],
                     env={'OPENAI_API_KEY': 'unused-api-key', 'OPENAI_BASE_URL': 'not-a-url'})
        assert 'ChatGPT is signed out' in output, output
        assert 'Chat: chatgpt::account-model' in output, output
        providers = {p['id']: p for p in json.loads(config.read_text())['providers']}
        assert providers['chatgpt']['kind'] == 'chatgpt', providers
        assert not providers['chatgpt'].get('baseURL'), providers
        assert not providers['chatgpt'].get('apiKey'), providers
        assert providers['chatgpt']['options']['account'] != providers['work']['options']['account']
        account = providers['chatgpt']['options']['account']
        run(['/provider rename chatgpt renamed-chatgpt', '/provider status renamed-chatgpt'])
        providers = {p['id']: p for p in json.loads(config.read_text())['providers']}
        assert providers['renamed-chatgpt']['options']['account'] == account
        output = run(['/provider', '/model -chat'],
                     env={'OPENAI_BASE_URL': 'not-a-url', 'PMAI_API_KEY_FILE': str(root / 'missing-key')})
        assert 'Current provider: renamed-chatgpt' in output, output
        assert 'Chat: renamed-chatgpt::account-model' in output, output
        run(['/provider add canonical http://127.0.0.1:1/v1 --kind openai',
             '/provider add legacy http://127.0.0.1:1/v1 --kind openAICompatible'])
        providers = {p['id']: p for p in json.loads(config.read_text())['providers']}
        assert providers['canonical']['kind'] == providers['legacy']['kind'] == 'openai'
        print('PASS local providers: address repair, discovery, URL-free setup, defaults, credentials isolation, rename, and resume')


if __name__ == '__main__':
    main()
