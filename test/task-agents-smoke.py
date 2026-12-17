#!/usr/bin/env python3
"""Exercise saved task assignments and CLI-only overrides without a model server."""
import json
import re
from smoke import clean_environment, run_repl
from pathlib import Path
import sys
import tempfile


def main():
    binary = str(Path(sys.argv[1]).resolve())
    environment = clean_environment()
    with tempfile.TemporaryDirectory(prefix='pmai-task-agents-') as directory:
        root = Path(directory)
        config = root / 'pmai.json'
        config.write_text(json.dumps({
            'defaultAgent': 'main',
            'providers': [{'id': 'hello', 'kind': 'hello'}],
            'agents': [{'id': 'main', 'provider': 'hello', 'model': 'original'}],
        }))

        def run(commands=(), args=()):
            return run_repl([binary, '--config', str(config), '--home', str(root / 'home'),
                 '--no-stream', '--no-markdown', *args], commands,
                cwd=root, env=environment, timeout=30)

        run(['/provider add local http://127.0.0.1:11434/v1',
             '/agent add cheap', '/agent model cheap local::org/small:latest',
             '/agent effort cheap low', '/agent tools cheap -',
             '/model -compact cheap', '/model -tool cheap', '/agent default main'])
        saved = json.loads(config.read_text())
        assert saved['taskAgents'] == {'compact': 'cheap', 'tool': 'cheap'}, saved
        cheap = next(agent for agent in saved['agents'] if agent['id'] == 'cheap')
        assert cheap['model'] == 'org/small:latest' and cheap['provider'] == 'local'
        assert cheap['options']['reasoningEffort'] == 'low'
        assert 'compact: cheap' in run(['/model'])
        assert 'tool: cheap' in run(['/model'])
        listing = run(['/model'])
        assert '/model -chat' in listing and '/model -compact [NAME]' in listing, listing
        assert all(len(line) < 80 for line in listing.split('Change models:', 1)[1].splitlines()), listing
        assert '/model-' not in listing, listing
        rendered = run(['/model'], ['--markdown'])
        rendered = re.sub(r'\x1b\[[0-9;]*m', '', rendered)
        assert 'Current models' in rendered and 'Effort' in rendered, rendered
        assert 'cheap' in rendered and 'org/small:latest' in rendered, rendered
        assert '| ---' not in rendered and '`/model' not in rendered, rendered
        run(['/model > models.txt'], ['--markdown'])
        redirected = (root / 'models.txt').read_text()
        assert '\x1b' not in redirected and 'Chat: hello::original' in redirected, redirected
        assert '/model -chat' in redirected, redirected
        assert '/model-' not in run(['/help']), 'removed commands still appear in help'
        original = config.read_bytes()
        # An unset tool effort follows /set effort; explicit choices,
        # including auto, stay independent and visible in the UI.
        output = run(['/model -tool hello::inherit', '/set effort high', '/model', '/set effort'])
        selected = json.loads(config.read_text())
        selector = selected['taskAgents']['tool']
        selector_agent = next(a for a in selected['agents'] if a['id'] == selector)
        assert selector_agent['options'].get('reasoningEffort') is None, selector_agent
        assert f"Tool agent '{selector}': effort = high (inherited from chat)" in output, output
        assert 'effort high (inherited)' in output, output
        output = run([f'/agent effort {selector} low', '/set effort high'])
        assert f"Tool agent '{selector}': effort = low (independent)" in output, output
        output = run([f'/agent effort {selector} auto', '/set effort high'])
        assert f"Tool agent '{selector}': effort = automatic (independent)" in output, output
        output = run([f'/agent effort {selector} default', '/set effort auto'])
        assert f"Tool agent '{selector}': effort = automatic (inherited from chat)" in output, output
        config.write_bytes(original)
        # Startup selection must use the requested agent without changing the default.
        for flag in ('-a', '--agent'):
            for agent, model in [('bare', 'hello::original'), ('cheap', 'local::org/small:latest')]:
                output = run(['/agents', '/model'], [flag, agent])
                assert f'* {agent} —' in output, output
                assert f'Chat: {model}' in output, output
                assert config.read_bytes() == original, 'agent override changed defaults'
        assert '* main —' in run(['/agents'])
        special = json.loads(original)
        next(agent for agent in special['agents'] if agent['id'] == 'main')['model'] = 'a|*b*'
        config.write_text(json.dumps(special))
        rendered = re.sub(r'\x1b\[[0-9;]*m', '', run(['/model'], ['--markdown']))
        assert 'hello::a|*b*' in rendered, rendered
        config.write_bytes(original)
        for command in ['/model -chat extra words', '/model -tool extra words',
                        '/model -unknown', '/model -chat -compact cheap']:
            run([command])
            assert config.read_bytes() == original, (command, 'invalid flags changed settings')
        original = config.read_bytes()
        run(['/model'], ['--compact-agent', '-', '--tool-agent', '-', '--effort', 'off'])
        assert config.read_bytes() == original, 'temporary overrides persisted'
        run(['/model'], ['--model', 'hello::saved', '--effort', 'medium',
                         '--compact-agent', '-', '--save-defaults'])
        saved = json.loads(config.read_text())
        assert saved['taskAgents'] == {'tool': 'cheap'}, saved['taskAgents']
        main_agent = next(agent for agent in saved['agents'] if agent['id'] == 'main')
        assert main_agent['model'] == 'saved'
        assert main_agent['options']['reasoningEffort'] == 'medium'
        run(['/model -tool', '/model -compact local::new:4b'])
        saved = json.loads(config.read_text())
        assert 'tool' not in saved['taskAgents']
        compact_id = saved['taskAgents']['compact']
        run([f'/agent del {compact_id}'])
        assert json.loads(config.read_text())['taskAgents'] == {}
        run(['/model'], ['--provider', 'another', '--base-url', 'http://localhost:9000/v1',
                         '--model', 'other', '--save-defaults'])
        saved = json.loads(config.read_text())
        assert any(p['id'] == 'another' and p['baseURL'] == 'http://localhost:9000/v1'
                   for p in saved['providers'])
        assert 'Chat: another::other' in run(['/model'])
        print('PASS task agents: creation, model/effort, restart, reset, deletion, temporary and saved overrides')

        run(['/model -compact cheap', '/model -tool cheap', '/model -approval cheap', '/model -btw cheap', '/model -voice cheap'])
        assert 'approval: cheap (saved)' in run(['/model -aproval cheap'])
        cheap = next(agent for agent in json.loads(config.read_text())['agents']
                     if agent['id'] == 'cheap')
        output = run(['/model hello::org/unified:latest', '/model'])
        # Reload once so newly created task agents have their named prompts normalized.
        output += run(['/model'])
        saved = json.loads(config.read_text())
        agents = {agent['id']: agent for agent in saved['agents']}
        assert agents['main']['provider'] == 'hello'
        assert agents['main']['model'] == 'org/unified:latest'
        assert set(saved['taskAgents']) == {'compact', 'tool', 'approval', 'btw', 'voiceover', 'voice'}
        for task, agent_id in saved['taskAgents'].items():
            agent = agents[agent_id]
            assert agent['provider'] == 'hello' and agent['model'] == 'org/unified:latest'
            assert f'{task}: {agent_id} — hello::org/unified:latest' in output, output
        assert agents['cheap'] == cheap, 'changing all models rewrote an unrelated saved agent'
        tasks = saved['taskAgents']
        task_agents = {agent_id: agents[agent_id] for agent_id in tasks.values()}

        output = run(['/model -chat local::chat-only', '/model'])
        saved = json.loads(config.read_text())
        agents = {agent['id']: agent for agent in saved['agents']}
        assert agents['main']['provider'] == 'local' and agents['main']['model'] == 'chat-only'
        assert saved['taskAgents'] == tasks
        assert {agent_id: agents[agent_id] for agent_id in tasks.values()} == task_agents
        assert 'Chat: local::chat-only' in output, output
        assert 'Chat: local::chat-only' in run(['/model -chat'])

        # Bare names use the current provider and remain model IDs even when an agent matches.
        run(['/model cheap', '/model -chat final-chat'])
        saved = json.loads(config.read_text())
        agents = {agent['id']: agent for agent in saved['agents']}
        assert agents['main']['model'] == 'final-chat'
        for agent_id in saved['taskAgents'].values():
            assert agents[agent_id]['provider'] == 'local' and agents[agent_id]['model'] == 'cheap'
        original = config.read_bytes()
        run(['/model', '/model -chat'])
        assert config.read_bytes() == original, 'showing models changed the configuration'
        print('PASS /model updates all tasks; /model -chat preserves their assignments across restarts')

        # A mixed catalog must explain each setup and group by provider kind or
        # actual task assignments, rather than guessing from agent/provider IDs.
        config.write_text(json.dumps({
            'defaultAgent': 'main', 'use': {'plan': False},
            'providers': [
                {'id': 'hello', 'kind': 'hello'},
                {'id': 'bridge', 'kind': 'acp', 'options': {'command': 'unused-acp-fixture'}},
            ],
            'agents': [
                {'id': name, 'provider': provider, 'model': 'fixture', **extra}
                for name, provider, extra in [
                    ('z-task', 'hello', {}),
                    ('Zulu', 'hello', {'enabled': False}),
                    ('Zed', 'bridge', {'description': 'Edits code through ACP.'}),
                    ('main', 'hello', {'instructions': 'Private operating instructions.'}),
                    ('alpha', 'bridge', {}),
                    ('A-task', 'bridge', {}),
                ]
            ],
            'taskAgents': {'compact': 'z-task', 'approval': 'A-task', 'tool': 'A-task'},
        }))
        output = run(['/agents describe main Helps with everyday questions.',
                      '/set effort high', '/agents'])
        assert '* main — Helps with everyday questions.' in output, output
        assert 'Private operating instructions.' not in output, output
        saved_main = next(a for a in json.loads(config.read_text())['agents'] if a['id'] == 'main')
        assert saved_main['description'] == 'Helps with everyday questions.', saved_main
        assert saved_main['instructions'] == 'Private operating instructions.', saved_main
        for command in ('/agents', '/agent', '/agents list', '/agent list'):
            output = run([command])
            acp, local = output.split('ACP agents:', 1)[1].split('Local agents (pmai):', 1)
            local, tasks = local.split('Task agents:', 1)
            assert re.findall(r'(?m)^[ *-] (\S+) —', acp) == ['alpha', 'Zed'], acp
            assert re.findall(r'(?m)^[ *-] (\S+) —', local) == ['bare', 'main', 'plan', 'Zulu'], local
            assert re.findall(r'(?m)^[ *-] (\S+) —', tasks) == ['A-task', 'z-task'], tasks
            assert 'tasks: approval, tool · ACP' in tasks, tasks
            assert 'Summarizes conversation history.' in tasks, tasks
            assert 'Edits code through ACP.' in acp, acp
            assert '· current' in local and '· disabled' in local, local
            assert '/agents describe ID TEXT' in output, output
            assert '\x1b' not in output, output
        print('PASS /agents groups and sorts definitions, explains tasks, and preserves descriptions')


if __name__ == '__main__':
    main()
