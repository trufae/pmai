#!/usr/bin/env python3
"""Check machine-readable one-shot outcomes without changing plain stdout."""
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

from smoke import JSONProvider, clean_environment


class Provider(JSONProvider):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        prompt = request['messages'][-1]['content']
        finish = 'stop'
        message = {'role': 'assistant', 'content': 'Done.'}
        if prompt == 'length':
            finish = 'length'
            message = {'role': 'assistant', 'reasoning_content': 'Still checking.'}
        elif prompt == 'patch':
            finish = 'tool_calls'
            message = {'role': 'assistant', 'tool_calls': [{
                'id': 'patch-1', 'type': 'function', 'function': {'name': 'files_patch',
                    'arguments': json.dumps({'path': 'fixture.txt', 'find': 'before', 'replace': 'after'})},
            }]}
        self.respond({'choices': [{'message': message, 'finish_reason': finish}]})


def main():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix='pmai-outcome-') as directory, \
         ThreadingHTTPServer(('127.0.0.1', 0), Provider) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            root = Path(directory)
            config = root / 'config.json'
            config.write_text(json.dumps({
                'defaultAgent': 'main',
                'providers': [{'id': 'fixture', 'kind': 'openAICompatible',
                               'baseURL': f'http://127.0.0.1:{server.server_port}/v1'}],
                'agents': [{'id': 'main', 'provider': 'fixture', 'model': 'fixture',
                            'toolNames': ['files_patch'], 'toolGroupNames': [], 'retry': {'attempts': 0}}],
                'memory': {'enabled': False}, 'use': {'plan': False},
            }))
            fixture = root / 'fixture.txt'
            fixture.write_bytes(b'before\n')
            command = [binary, '--config', str(config), '--home', str(root / 'home'),
                       '--no-markdown', '--no-stream', '--max-turns', '1', '--tool-approval', 'yolo']
            env = clean_environment() | {'NO_PROXY': '127.0.0.1,localhost'}
            for prompt, stop, provider_stop, answered in (
                ('text', 'answered', 'stop', True),
                ('length', 'model_turn_limit', 'length', False),
                ('patch', 'model_turn_limit', 'toolCall', False),
            ):
                report = root / f'{prompt}.json'
                run = subprocess.run(command + ['--outcome-json', str(report), prompt], cwd=root, env=env,
                                     text=True, capture_output=True, timeout=20, stdin=subprocess.DEVNULL)
                assert run.returncode == 0, run.stderr
                assert run.stdout.strip() == ('Done.' if answered else ''), run.stdout
                outcome = json.loads(report.read_bytes())
                assert outcome['client_stop'] == stop and outcome['last_provider_stop'] == provider_stop, outcome
                assert outcome['answer_delivered'] == answered, outcome
                if prompt == 'patch':
                    assert fixture.read_bytes() == b'after\n'
                    assert outcome['tool_results'] == [{'call_id': 'patch-1', 'name': 'files_patch',
                        'is_error': False, 'changed': True, 'changed_paths': ['fixture.txt']}], outcome
                else:
                    assert outcome['tool_results'] == [], outcome
        finally:
            server.shutdown()
            worker.join()
    print('one-shot outcome CLI smoke passed')


if __name__ == '__main__':
    main()
