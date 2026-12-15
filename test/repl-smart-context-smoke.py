#!/usr/bin/env python3
"""Check smart context routing, prompt editing, and retained history over local HTTP."""
import json
from smoke import project_storage, JSONProvider, clean_environment, read_chat, run_repl
from pathlib import Path
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer


requests = []


class Provider(JSONProvider):
    def do_GET(self):
        self.respond({'data': [{'id': 'large'}, {'id': 'tiny'}]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(body)
        answer = ('WORKING BRIEF' if body['model'] == 'tiny'
                  else 'MAIN ANSWER: reviewed the parser and preserved its public API.')
        if any('start your response with <SUMMARY>' in m.get('content', '') for m in body['messages']):
            continuation = body['messages'][-1]['content'].endswith('Continue the inline task.')
            step = 'TWO' if continuation else 'ONE'
            answer = f'<SUMMARY>PRIVATE-NOTES-{step}</SUMMARY>\nINLINE-ANSWER-{step}'
        self.respond({'choices': [{'message': {'role': 'assistant', 'content': answer},
                                   'finish_reason': 'stop'}]})


def main():
    binary = str(Path(sys.argv[1]).resolve())
    environment = clean_environment()
    environment['NO_PROXY'] = '127.0.0.1,localhost'
    server = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory(prefix='pmai-smart-') as directory:
            root = Path(directory)
            config = root / 'config.json'
            config.write_text(json.dumps({
                'defaultAgent': 'main',
                'providers': [{'id': 'local', 'kind': 'openAICompatible',
                               'baseURL': f'http://127.0.0.1:{server.server_port}/v1'}],
                'agents': [{'id': 'main', 'provider': 'local', 'model': 'large',
                            'instructions': 'ORIGINAL RULES', 'toolNames': [],
                            'toolGroupNames': [], 'autocompact': {'tokens': 0}}],
                'memory': {'enabled': False}, 'use': {'plan': False},
            }))
            editor = root / 'editor.py'
            editor.write_text('from pathlib import Path\nimport sys\n'
                              'Path(sys.argv[1]).write_text("CUSTOM SMART\\n{{transcript}}")\n')
            environment['EDITOR'] = f'{sys.executable} {editor}'

            def run(commands, resume=False):
                return run_repl([binary, '--config', str(config), '--home', str(root / 'home'),
                     '--no-stream', '--no-markdown', *(['--resume'] if resume else [])], commands,
                    cwd=root, env=environment, timeout=30)

            output = run(['/model -compact local::tiny', '/set ctx.strategy=smart',
                          '/set ctx.strategy', '/set', '/longhelp set',
                          '/edit prompt smart', 'Fix the parser'])
            assert 'ctx.strategy = smart' in output, output
            assert 'ctx.strategy = smart\n' in output, output
            assert 'ctx.background = on\n' in output, output
            assert '/set ctx.strategy <cache|size|smart|tools|adaptive|rolling|inline|tool-loop|tool-loop-summary>' in output, output
            assert 'ctx.context' not in output and 'ctx.strategy alias' not in output, output
            assert 'Smart prompt saved' in output, output
            saved = json.loads(config.read_text())
            assert saved['agents'][0]['context'] == 'smart', saved
            assert saved['prompts']['smart'] == 'CUSTOM SMART\n{{transcript}}', saved
            assert [request['model'] for request in requests] == ['large'], requests
            conversation = [m for m in requests[0]['messages'] if m['role'] not in ('system', 'developer')]
            assert conversation == [{'role': 'user', 'content': 'Fix the parser'}], conversation
            assert any('ORIGINAL RULES' in m['content'] for m in requests[0]['messages']), requests[0]

            chat_file = next((project_storage(root / 'home', root) / 'chats').glob('*.json'))
            chat = json.loads(chat_file.read_text())
            assert 'Fix the parser' in json.dumps(chat['messages']), chat
            assert 'MAIN ANSWER' in json.dumps(chat['messages']), chat
            assert 'WORKING BRIEF' not in json.dumps(chat['messages']), chat
            run(['Now add tests'], resume=True)
            assert [r['model'] for r in requests] == ['large', 'large'], requests
            next_prompt = str(requests[1]['messages'])
            for text in ('Fix the parser', 'MAIN ANSWER', 'Now add tests'):
                assert text in next_prompt, next_prompt
            assert 'WORKING BRIEF' not in next_prompt, next_prompt
            # Large earlier tasks need a brief, but the next exact request
            # stays outside it. Small tool loops never pay this round trip.
            run(['Earlier constraints: ' + 'evidence ' * 9000], resume=True)
            run(['Now review the parser'], resume=True)
            assert [r['model'] for r in requests] == ['large', 'large', 'large', 'tiny', 'large']
            preparation = requests[-2]
            assert preparation['messages'][-1]['content'].startswith('CUSTOM SMART')
            assert 'Earlier constraints' in preparation['messages'][-1]['content']
            assert 'Now review the parser' in preparation['messages'][-1]['content']
            assert not preparation.get('tools')
            assert 'ORIGINAL RULES' not in str(preparation['messages'])
            assert 'WORKING BRIEF' in str(requests[-1]['messages'])
            assert 'Now review the parser' in str(requests[-1]['messages'])
            # Auxiliary calls are retained with debug logging off, including
            # after reopening the saved chat in another process.
            run(['/export debug trace.json'], resume=True)
            trace = json.loads((root / 'trace.json').read_text())['debug']['diagnostics']
            assert trace['counts']['model.request'] == len(requests), trace
            assert trace['counts']['compactionAttempts'] == 1, trace
            assert trace['counts']['compactionOperations'] == 1, trace
            summary = next(r for r in trace['records']
                           if r['kind'] == 'model.response' and r.get('purpose') == 'working-context')
            assert summary['value']['summary'] == 'WORKING BRIEF', summary
            assert summary['value']['usageEstimated'] is True, summary
            assert any(r['kind'] == 'context.reduction' and r['operationID'] == summary['operationID']
                       and r['value']['outcome'] == 'applied'
                       for r in trace['records']), trace
            assert 'earlier unrecorded calls' in trace['coverage'], trace
            output = run(['/set ctx.strategy tool-loop', '/set ctx.strategy',
                          '/set ctx.strategy tool-loop-summary', '/set ctx.background off'], resume=True)
            assert 'ctx.strategy = tool-loop\n' in output, output
            assert json.loads(config.read_text())['agents'][0]['context'] == 'tool-loop-summary'
            assert json.loads(config.read_text())['agents'][0]['autocompact']['background'] is False
            output = run(['/set ctx.strategy', '/set ctx.strategy=cache', '/set ctx.strategy',
                          '/set ctx.background', '/reset ctx.background'], resume=True)
            assert 'ctx.strategy = tool-loop-summary\n' in output, output
            assert 'ctx.background = off\n' in output, output
            assert json.loads(config.read_text())['agents'][0]['autocompact']['background'] is True
            assert 'ctx.strategy = cache' in output, output
            assert json.loads(config.read_text())['agents'][0]['context'] == 'cache'
            saved_config = config.read_bytes()
            output = run(['/set ctx.strategy invalid', '/set ctx.context smart',
                          '/set ctx.strategy'], resume=True)
            assert 'Usage: /set ctx.strategy <cache|size|smart|tools|adaptive|rolling|inline|tool-loop|tool-loop-summary>' in output, output
            assert "Unknown setting 'ctx.context'." in output, output
            assert 'ctx.context' not in output.split('Available settings:', 1)[1], output
            assert 'ctx.strategy = cache' in output, output
            assert config.read_bytes() == saved_config, 'invalid settings changed the configuration'

            old_history = json.loads(chat_file.read_text())['messages']
            requests.clear()
            commands = ['/set ctx.strategy rolling', '/set ctx.window 8192']
            output = run([*commands, 'Keep the compatibility tests.'], resume=True)
            assert 'error:' not in output, output
            output = run(['Also retest the parser.'], resume=True)
            assert 'error:' not in output, output
            # A dedicated compact model is configured. Rolling can continue
            # the saved chat twice without waiting for or paying for it.
            assert [r['model'] for r in requests] == ['large', 'large'], requests
            for body, latest in zip(requests, ('Keep the compatibility tests.', 'Also retest the parser.')):
                texts = [m['content'] for m in body['messages']]
                assert latest in texts and any('Earlier conversation evidence' in t for t in texts), texts
                assert 'WORKING BRIEF' not in '\n'.join(texts), texts
            retained = json.loads(chat_file.read_text())['messages']
            assert retained[:len(old_history)] == old_history

            requests.clear()
            output = run(['/set ctx.strategy inline', 'Start the inline task.'], resume=True)
            assert 'INLINE-ANSWER-ONE' in output and 'PRIVATE-NOTES-ONE' not in output, output
            output = run(['Continue the inline task.'], resume=True)
            assert 'INLINE-ANSWER-TWO' in output and 'PRIVATE-NOTES-TWO' not in output, output
            assert [r['model'] for r in requests] == ['large', 'large'], requests
            active = [m['content'] for m in requests[1]['messages'] if m['role'] != 'system']
            assert active == [
                'Conversation so far (assistant summary):\n\nPRIVATE-NOTES-ONE\n\n'
                'Continue the inline task.'
            ], active
            history = read_chat(chat_file)['messages']
            assert [m['content'] for m in history[-4:] if m['role'] == 'assistant'] == [
                [{'text': {'_0': 'INLINE-ANSWER-ONE'}}],
                [{'text': {'_0': 'INLINE-ANSWER-TWO'}}],
            ], history[-4:]
            run(['/chat context rebuild', '/export --context json rebuilt-inline.json'], resume=True)
            rebuilt = json.loads((root / 'rebuilt-inline.json').read_text())['chat']['messages']
            assert [m['content'] for m in rebuilt] == [m['content'] for m in history]
    finally:
        server.shutdown()
        server.server_close()
    print('smart context CLI smoke passed')


if __name__ == '__main__':
    main()
