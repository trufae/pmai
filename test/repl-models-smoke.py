#!/usr/bin/env python3
"""Check model completion and cancellable compaction over real HTTP."""
import fcntl
import json
from smoke import start_server, project_storage, JSONProvider, read_pty, expect_pty, read_chat
import os
from pathlib import Path
import pty
import queue
import shlex
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import ThreadingHTTPServer


requests = queue.Queue()
catalog_release = threading.Event()
foreground_release = threading.Event()
compact_release = threading.Event()
shutdown = threading.Event()
catalog = {
    'models': [{'name': 'test.gguf', 'model': 'test.gguf'}],
    'object': 'list', 'data': [{'id': 'test.gguf', 'owned_by': 'llamacpp'}],
}


class Provider(JSONProvider):
    protocol_version = 'HTTP/1.1'

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        requests.put((self.path, self.headers.get('Accept'), self.headers.get('Authorization')))
        if self.path.startswith('/foreground/'):
            foreground_release.wait(60)
            self.respond(catalog)
        elif self.path.startswith('/stalled/'):
            shutdown.wait(30)
        elif self.path.startswith('/drip/'):
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', '10000')
            self.end_headers()
            while not shutdown.wait(.1):
                self.wfile.write(b' ')
                self.wfile.flush()
        elif self.path.startswith('/unavailable/'):
            self.respond({'error': {'message': 'Loading model'}}, 503)
        elif self.path.startswith('/native/'):
            self.respond({'data': None, 'models': [
                {'model': 'native.gguf', 'name': 'Native model'}, {'name': 'name-only.gguf'},
            ]})
        elif self.path == '/v1/models':
            # Force more than one curl pipe read without depending on timing.
            self.respond({'data': [{'id': 'split.gguf'}], 'padding': 'x' * 131072})
        else:
            if self.path == '/models':
                catalog_release.wait(30)
            self.respond(catalog)

    def do_POST(self):
        length = int(self.headers['Content-Length'])
        body = json.loads(self.rfile.read(length))
        if self.path == '/blocked-mcp':
            requests.put(('mcp', body['method'], None))
            shutdown.wait(60)
            return
        if body['messages'][-1]['content'].startswith('Compact the transcript below'):
            requests.put(('compact', length, body['model']))
            compact_release.wait(30)
        self.respond({'choices': [{'message': {'role': 'assistant', 'content': 'answer'},
                                   'finish_reason': 'stop'}]})


def main():
    binary = str(Path(sys.argv[1]).resolve())
    server = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
    start_server(server)
    environment = {k: v for k, v in os.environ.items()
                   if not k.startswith(('PMAI_', 'MAI_', 'OPENAI_'))
                   and k.lower() not in ('http_proxy', 'https_proxy', 'all_proxy')}
    environment.update(TERM='xterm-256color', NO_PROXY='127.0.0.1,localhost')
    try:
        with tempfile.TemporaryDirectory(prefix='pmai-models-') as directory:
            root = Path(directory)
            providers = [
                {'id': name, 'kind': 'openAICompatible',
                 'baseURL': f'http://127.0.0.1:{server.server_port}{path}'}
                for name, path in [('openai', ''), ('v1', '/v1/'),
                                   ('completion', '/v1/chat/completions'),
                                   ('native', '/native'), ('unavailable', '/unavailable'),
                                   ('stalled', '/stalled'), ('lazy', '/lazy'), ('drip', '/drip'),
                                   ('foreground', '/foreground')]
            ]
            # The provider unit test pins the default 15-second catalog cap.
            # Exercise stalled and drip deadlines here without waiting for that cap.
            for provider in providers:
                if provider['id'] in ('drip', 'stalled'):
                    provider['timeout'] = 1
            config = root / 'config.json'
            config.write_text(json.dumps({
                'ui': {'quiet': False},
                'version': 1, 'defaultAgent': 'test', 'providers': providers,
                'agents': [{'id': 'test', 'provider': 'openai', 'model': 'test.gguf',
                            'toolNames': [], 'toolGroupNames': [], 'retry': {'attempts': 0},
                            'autocompact': {'tokens': 0}}],
                'memory': {'enabled': False}, 'use': {'plan': False},
                'mcpServers': [{'id': 'blocked', 'kind': 'streamable-http', 'enabled': False,
                                'url': f'http://127.0.0.1:{server.server_port}/blocked-mcp'}],
            }))
            editor = root / 'editor.py'
            editor.write_text('from pathlib import Path\nPath("editor-ran").write_text("done")\n')
            environment['EDITOR'] = shlex.join([sys.executable, str(editor)])
            command = [binary, '--config', str(config), '--home', str(root / 'home'),
                       '--no-stream', '--no-markdown']
            seed = subprocess.run(command + ['seed'], cwd=root, env=environment,
                                  capture_output=True, timeout=20)
            assert seed.returncode == 0, seed.stderr
            chat_file = next((project_storage(root / 'home', root) / 'chats').glob('*.json'))
            chat = read_chat(chat_file)
            seed_messages = chat['messages'][:]
            # Compaction excludes old structured tool evidence from context,
            # while keeping the original result in saved history.
            chat['messages'].append({'id': 'tool', 'role': 'tool', 'content': [{
                'toolResult': {'_0': {'callID': 'fixture', 'isError': False, 'content': [], 'importance': 'normal',
                                     'structuredContent': {'text': 'old tool evidence'}}},
            }]})
            chat_file.write_text(json.dumps(chat))
            master, slave = pty.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 200, 0, 0))
            process = subprocess.Popen(command + ['--resume'], cwd=root, env=environment,
                                       stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
            os.close(slave)
            output = bytearray()

            def read_for(seconds):
                return read_pty(master, output, seconds)

            def wait_for(text, timeout=8):
                return expect_pty(master, process, output, text, timeout)

            def send(text):
                output.clear()
                os.write(master, text.replace('\n', '\r').encode())

            def next_request(timeout=5):
                end = time.monotonic() + timeout
                while requests.empty():
                    assert time.monotonic() < end, ('HTTP request timed out', output.decode(errors='replace'))
                    assert process.poll() is None, (process.returncode, output)
                    read_for(.05)
                return requests.get_nowait()

            try:
                wait_for('> ')
                send('/set effort high\n')
                wait_for('openai::test.gguf [high]')
                read_for(.2)
                assert requests.empty(), 'Startup fetched a model catalog before it was requested'
                # Cold-cache discovery must leave both typing and commands live.
                send('/model te\t')
                assert next_request()[0] == '/models'
                wait_for('/model te')
                send('\x03')
                wait_for('Nothing to cancel.')
                send('/cwd\n')
                wait_for(str(root))
                send('/model \t')
                wait_for('openai::')
                catalog_release.set()
                read_for(.3)
                send('\t')
                wait_for('test.gguf')
                send('\x03')
                wait_for('Nothing to cancel.')
                send('/model te\t\n')
                wait_for('Model: openai::test.gguf')
                assert requests.empty(), 'Completion started duplicate discovery requests'
                print('PASS cold model cache: background discovery and live completion', flush=True)
                # Switching starts discovery before either the picker or Tab needs it.
                send('/provider use v1\n')
                wait_for('Provider: v1')
                assert next_request()[0] == '/v1/models'
                send('/model\n')
                wait_for('Select a model')
                wait_for('split.gguf')
                send('\x1b')
                wait_for('> ')
                send('/model spl\t\n')
                wait_for('Model: v1::split.gguf')
                send('/provider use openai\n')
                wait_for('Provider: openai')
                print('PASS provider switch warms picker and Tab', flush=True)
                for provider, path in [('openai', '/models'), ('v1', '/v1/models'),
                                       ('completion', '/v1/models'), ('native', '/native/models')]:
                    send(f'/model list {provider}\n')
                    assert next_request() == (path, 'application/json', None)
                    if provider == 'native':
                        wait_for('name-only.gguf')
                        wait_for('native.gguf (Native model)')
                    elif path == '/v1/models':
                        wait_for('split.gguf')
                    else:
                        wait_for('Model')
                        wait_for('test.gguf')
                    print(f'PASS model catalog {provider}', flush=True)
                catalog['data'][0].update(capabilities=['tools', 'vision', 'thinking'], context_length=131072)
                send('/model list --tools --vision --context 128K test\n')
                assert next_request()[0] == '/models'
                wait_for('1 of 1 models')
                wait_for('Tools, Vision')
                wait_for('128K')
                send('/model list --voice\n')
                assert next_request()[0] == '/models'
                wait_for('No matching models.')
                print('PASS model feature, text and context filters', flush=True)
                # /model list refreshes the live cache, including a prompt already open.
                catalog['data'] = [{'id': 'fresh.gguf', 'owned_by': 'llamacpp'}]
                catalog['models'] = [{'model': 'fresh.gguf'}]
                send('/model list\n')
                assert next_request()[0] == '/models'
                wait_for('Model')
                wait_for('fresh.gguf')
                send('/model fre\t\n')
                wait_for('Model: openai::fresh.gguf')
                for task in ('compact', 'tool', 'approval', 'btw'):
                    send(f'/model -{task} fre\t\n')
                    wait_for(f'{task}: task-{task} (saved)')
                send('/model -compact tes\t\n')
                wait_for('compact: test (saved)')
                send('/model -chat native::nat\t\n')
                wait_for('Model: native::native.gguf (saved for agent test)')
                wait_for('· native::native.gguf ')
                send('/model -chat name-\t\n')
                wait_for('Model: native::name-only.gguf (saved for agent test)')
                send('/model native::nat\t\n')
                wait_for('Model: native::native.gguf')
                wait_for('· native::native.gguf ')
                send('/model name-\t\n')
                wait_for('Model: native::name-only.gguf')
                assert requests.empty(), 'Cached completion refetched a catalog'
                send('/model -tool lazy::fre\t')
                assert next_request()[0] == '/lazy/models'
                read_for(.3)
                send('\t\n')
                wait_for('tool: task-tool (saved)')
                send('/model lazy::fre\t\n')
                wait_for('Model: lazy::fresh.gguf')
                send('/model openai::fre\t\n')
                wait_for('Model: openai::fresh.gguf')
                wait_for('· openai::fresh.gguf ')
                print('PASS refreshed, task, and provider-qualified model completion', flush=True)
                send('/model list unavailable\n')
                wait_for('Loading model')
                assert next_request()[0] == '/unavailable/models'
                # Submitting another command must leave cancellation usable,
                # and apply the queued change after the cancelled task settles.
                blocked_commands = [
                    ('/model list foreground', '/model list', '\x03', '/foreground/models'),
                    (f'/mcp add --name cancelled -- http://127.0.0.1:{server.server_port}/blocked-mcp',
                     '/mcp', '/stop\n', 'mcp'),
                    ('/mcp enable blocked', '/mcp', '\x03', 'mcp'),
                ]
                for index, (command_text, name, cancellation, request_path) in enumerate(blocked_commands):
                    send(command_text + '\n')
                    assert next_request()[0] == request_path
                    if index == 0:
                        send('\x1b[1;5C')
                        wait_for('Agent switch queued until /model list finishes.')
                    value = 1001 + index
                    send(f'/set ctx.recent {value}\n')
                    wait_for(f'Queued until {name} finishes.')
                    send(cancellation)
                    wait_for(f'cancelled {name}')
                    wait_for(f'Set ctx.recent = {value}')
                    send('/set ctx.recent\n')
                    wait_for(f'ctx.recent = {value}')
                saved_servers = json.loads(config.read_text())['mcpServers']
                assert len(saved_servers) == 1 and not saved_servers[0]['enabled'], saved_servers
                print('PASS foreground /model list and MCP: queued settings, Ctrl+C, /stop, cancelled configuration', flush=True)
                send('/model list foreground\n')
                assert next_request()[0] == '/foreground/models'
                send('/edit input\n')
                wait_for('Queued until /model list finishes.')
                for value in (2001, 2002):
                    send(f'/set ctx.recent {value}\n')
                    wait_for('Queued until /model list finishes.')
                send('catalog-draft')
                wait_for('catalog-draft')
                foreground_release.set()
                wait_for('Model')
                wait_for('fresh.gguf')
                wait_for('Nothing to send: the editor left the file empty.')
                wait_for('Set ctx.recent = 2002')
                assert (root / 'editor-ran').read_text() == 'done'
                send('-preserved')
                wait_for('catalog-draft-preserved')
                send('\x03')
                send('/set ctx.recent\n')
                wait_for('ctx.recent = 2002')
                print('PASS foreground completion: ordered commands and preserved draft', flush=True)
                for provider, timeout in [('drip', 1), ('stalled', 1)]:
                    send(f'/model list {provider}\n')
                    assert next_request()[0] == f'/{provider}/models'
                    wait_for(f'timed out after {timeout}s', timeout=timeout + 5)
                    print(f'PASS {provider} deadline', flush=True)
                send('/model list stalled\n')
                assert next_request()[0] == '/stalled/models'
                send('\x03')
                wait_for('cancelled /model list')
                send('/model changed.gguf\n')
                wait_for('· openai::changed.gguf ')
                send('/model -chat chat-only.gguf\n')
                wait_for('Model: openai::chat-only.gguf (saved for agent test)')
                # Wait until the provider is holding the summary before cancelling.
                send('/chat compact\n')
                request = next_request()
                assert request[0] == 'compact' and request[2] == 'changed.gguf', request
                send('\x03')
                wait_for('cancelled /chat')
                # Cancellation kept the original history, so a second compact can run.
                send('/chat compact\n')
                request = next_request()
                assert request[0] == 'compact' and request[2] == 'changed.gguf', request
                compact_release.set()
                wait_for('Conversation compacted into a summary.')
                send('after-compaction\n')
                wait_for('✓ took')
                send('/export --context json context.json\n')
                wait_for('Exported JSON')
                foreground_release.clear()
                send('/model list foreground\n')
                assert next_request()[0] == '/foreground/models'
                send('/set ctx.recent 3000\n')
                wait_for('Queued until /model list finishes.')
                send('\x04')
                # macOS terminal restoration waits for pending PTY output to drain.
                deadline = time.monotonic() + 10
                while process.poll() is None:
                    assert time.monotonic() < deadline, ('EOF shutdown timed out', output.decode(errors='replace'))
                    read_for(.05)
                assert process.returncode == 0, (process.returncode, output.decode(errors='replace'))
                saved = read_chat(chat_file)
                assert saved['primaryAgent']['autocompact']['preserveRecentTokens'] == 3000, saved
                messages = json.loads((root / 'context.json').read_text())['chat']['messages']
                user_texts = [m['content'][0]['text']['_0'] for m in messages if m['role'] == 'user']
                # Compaction keeps the latest request and stores its summary as conversation evidence.
                assert user_texts == [
                    'Summary of earlier parts of this conversation, written by the assistant to save context:\n\nanswer',
                    'seed', 'after-compaction'], user_texts
                for message in seed_messages:
                    if message['role'] in ('system', 'developer', 'user'):
                        assert message in messages, message
                assert not any(m['id'] == 'tool' for m in messages), 'Compaction kept the old tool result in context'
                retained = {m['id']: m for m in saved['messages']}
                for original in chat['messages']:
                    assert {key: value for key, value in retained[original['id']].items()
                            if key != 'context'} == original, original['id']
                print('PASS manual compaction: cancellation, model routing, summary and retained history', flush=True)
            finally:
                catalog_release.set()
                compact_release.set()
                if process.poll() is None:
                    process.kill()
                    process.wait()
                os.close(master)
    finally:
        catalog_release.set()
        foreground_release.set()
        compact_release.set()
        shutdown.set()
        server.shutdown()
        server.server_close()


if __name__ == '__main__':
    main()
