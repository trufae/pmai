#!/usr/bin/env python3
"""Check persistent REPL defaults from a clean home without provider variables."""
import json
import re
from pathlib import Path
import subprocess
import sys
import tempfile
from smoke import clean_environment, run_repl


def main():
    binary = str(Path(sys.argv[1]).resolve())
    environment = clean_environment()
    with tempfile.TemporaryDirectory(prefix='pmai-defaults-') as directory:
        root = Path(directory)
        user_home = root / 'user'
        user_home.mkdir()
        project = root / 'project'
        project.mkdir()
        config = user_home / '.pmai/config/config.json'
        key_file = root / 'key'
        key_file.write_text('saved-key\n')

        def run(commands=(), args=(), env=None, cwd=project, home=user_home, split=False,
                allow_errors=False):
            return run_repl(
                [binary, '--no-stream', '--no-markdown', *args],
                commands, cwd=cwd, env=environment | {'HOME': str(home)} | (env or {}),
                split=split, allow_errors=allow_errors)

        # Empty installs remain empty across restarts.
        output = run(['/provider list', '/provider', '/model', '/set effort', '/set ctx.strategy', '/help'])
        assert 'Welcome to PocketMai!' in output, output
        assert '/provider add myai https://api.example.com/v1 --api-key YOUR_API_KEY' in output
        assert '/agent acp add claude' in output and '/agent acp add opencode' in output
        assert '/provider del ID' in output and 'npm install -g opencode-ai' in output
        assert '/provider add acp agv' in output, output
        assert 'No providers configured.' in output, output
        assert 'No provider selected.' in output, output
        assert 'Chat: no model selected' in output, output
        assert 'effort = low' in output, output
        assert 'ctx.strategy = adaptive' in output, output
        assert '/about' in output, output
        for result in run(['/models', '/mcps', '/agents', '/jobs', '/projects', '/prompts'], split=True):
            assert 'Unknown command.' in result, result
        unknown, add, short, long = run(['/providers', '/provider add', '/help provider', '/longhelp /provider'], split=True)
        assert 'Unknown command.' in unknown, unknown
        for help_output in (add, short, long):
            assert '/provider add acp agv' in help_output, help_output
            assert (r"printf '/provider add acp opencode\n/model opencode::opencode/big-pickle"
                    r"\n/exit\n' | pmai") in help_output, help_output
        assert 'agy acp --login' not in short and 'agy acp --login' in long, (short, long)
        assert '--token-env' not in short and '--token-env' in long, (short, long)
        saved = json.loads(config.read_text())
        assert saved['providers'] == [] and saved['agents'] == [], saved
        assert saved['fileAccess'] == {
            'hidden': 'ask', 'sensitive': 'ask', 'symlinks': 'ask', 'rules': [
                {'path': path, 'access': 'ask', 'descendants': True}
                for path in ['/etc', '/root', '~/.ssh', '~/.gnupg', '~/.config']]}, saved
        assert saved['approvals']['mode'] == 'ask', saved
        assert saved['ui']['tools'] == 0, saved
        assert saved['ui']['toolcalls'] == 'truncate', saved
        # The REPL command and native tool group must use the same installation home.
        output = run(['/set ui.', '/tools show reminders', '/reminders add Renew passport'])
        assert 'ui.toolcalls = truncate' in output, output
        assert 'reminders_add' in output and 'reminders_list' in output, output
        reminders = user_home / '.pmai/reminders.json'
        [reminder] = json.loads(reminders.read_text())['reminders']
        assert reminder['title'] == 'Renew passport' and reminder['alert'] == 'none', reminder
        output = run(['/reminders', '/reminders done ' + reminder['id']])
        assert 'Renew passport' in output, output
        pending, all_items = run(['/reminders', '/reminders all'], split=True)
        assert 'Renew passport' not in pending and 'Renew passport' in all_items

        # Querying awake must not toggle it or try to acquire a system inhibitor.
        initial, _, _, reset, invalid = run(
            ['/set awake', '/set awake off', '/reset awake', '/set awake', '/set awake invalid'], split=True)
        assert 'awake = off' in initial and 'awake = off' in reset
        assert json.loads(config.read_text())['awake'] is False
        assert 'Usage: /set awake [on|off]' in invalid
        # Appearance overrides survive restarts and custom-theme save/load; none
        # removes only the color. Invalid input must leave saved settings intact.
        output = run(['/set ui.fgbold #123456', '/set ui.fgitalic none',
                      '/theme color fgbubble #fedcba', '/theme color bgbubble #234567', '/set ui.'])
        assert 'ui.fgbold = #123456' in output and 'ui.fgitalic = none' in output, output
        saved_ui = json.loads(config.read_text())['ui']
        assert saved_ui['bgbubble'] == '#234567', saved_ui
        assert saved_ui['fgbubble'] == '#fedcba', saved_ui
        assert saved_ui['fgbold'] == '#123456' and saved_ui['fgitalic'] == '', saved_ui
        output = run(['/set ui.fgbold', '/set ui.fgitalic', '/theme save emphasis',
                      '/theme color bgbubble', '/theme use mono', '/theme use emphasis',
                      '/theme color fgbold', '/theme color fgbubble', '/theme color bgbubble'])
        assert 'ui.fgbold = #123456' in output and 'ui.fgitalic = none' in output, output
        assert 'fgbold = #123456' in output, output
        assert 'bgbubble = #234567' in output, output
        assert 'fgbubble = #fedcba' in output, output
        assert json.loads(config.read_text())['ui'] == saved_ui
        original = config.read_bytes()
        assert 'Unknown color' in run(['/set ui.fgitalic invalid-color'], allow_errors=True)
        assert config.read_bytes() == original

        # Theme choices and previews must never mix light and dark palettes,
        # including after a restart and when loading a saved custom theme.
        light = {'summer', 'sand', 'colit', 'tango'}
        dark = {'default', 'ansi', 'mono', 'plum', 'slime', 'ember', 'pink', 'blood', 'night',
                'codark', 'vscode', 'neovim', 'gruvbox'}
        for mode, included, excluded in [('dark', dark, light), ('light', light, dark)]:
            assert f'Set ui.color = {mode}.' in run([f'/set ui.color {mode}'])
            listing, preview = run(['/theme', '/theme show'], split=True)
            listed = {line.rsplit('> ', 1)[-1] for line in listing.splitlines()}
            assert included <= listed and not excluded & listed, listing
            for name in included:
                assert re.search(r'\| ' + name + r' +\|', preview), preview
            for name in excluded:
                assert not re.search(r'\| ' + name + r' +\|', preview), preview
            assert json.loads(config.read_text())['ui']['color'] == mode
        run(['/theme use colit', '/theme save daylight'])
        assert 'daylight' in run(['/theme list']).splitlines()
        run(['/set ui.color dark'])
        assert 'daylight' not in run(['/theme list']).splitlines()
        original = config.read_bytes()
        rejected = ['/theme use colit', '/theme show summer', '/theme show light', '/theme use daylight']
        output = run(rejected, allow_errors=True)
        assert output.count('Run /set ui.color light first.') == len(rejected), output
        assert config.read_bytes() == original
        assert 'Usage: /set ui.color <dark|light>' in run(['/set ui.color invalid'])
        assert config.read_bytes() == original
        run(['/set ui.color light', '/theme use daylight'])
        assert json.loads(config.read_text())['ui']['bgcolor'] == '#ffffff'
        run(['/reset ui.color'])
        assert 'ui.color = dark' in run(['/set ui.color'])
        # Color filtering and classic/buffer output remain independent.
        assert 'ui.mode = buffer' in run(['/set ui.mode'])
        run(['/set ui.mode classic', '/set ui.color light'])
        assert json.loads(config.read_text())['ui']['mode'] == 'classic'
        run(['/set ui.mode buffer'])
        assert json.loads(config.read_text())['ui']['color'] == 'light'
        run(['/set ui.color dark', '/theme use default'])

        for value, stored, displayed in [('first', 1, 'first'), ('5', 5, '5'),
                                         ('truncate', 'truncate', 'truncate')]:
            assert f'Set ui.toolcalls = {displayed}.' in run([f'/set ui.toolcalls {value}'])
            assert json.loads(config.read_text())['ui']['toolcalls'] == stored
            assert f'ui.toolcalls = {displayed}' in run(['/set ui.toolcalls'])
        original = config.read_bytes()
        output = run([f'/set ui.toolcalls {value}' for value in ('0', '-1', 'unknown')])
        assert output.count('Usage: /set ui.toolcalls') == 3, output
        assert config.read_bytes() == original, 'invalid tool-call setting changed configuration'
        assert 'effort = high' in run(['/set effort'], args=('--effort', 'high'))
        original = config.read_bytes()
        welcome, about = run(['/provider list', '/about'], split=True)
        assert 'Welcome to PocketMai!' in welcome and 'Welcome to PocketMai!' in about
        assert config.read_bytes() == original, 'welcome created providers or agents'
        output = run(['hello before setup'])
        assert 'No provider selected. Type /about' in output, output
        assert config.read_bytes() == original, 'an unconfigured prompt changed settings'
        result = subprocess.run(
            [binary, '--no-stream', '--no-markdown', 'hello before setup'],
            cwd=project, env=environment | {'HOME': str(user_home)},
            capture_output=True, text=True, timeout=30)
        assert result.returncode != 0 and 'type /about' in result.stderr, result.stderr
        assert config.read_bytes() == original, 'an unconfigured one-shot changed settings'

        # The welcome's API-key setup and a default model survive a restart.
        output = run(['/provider add myai https://api.example.com/v1 '
                      '--api-key setup-key --model setup-model', '/provider use myai'])
        assert 'setup-key' not in output, output
        provider = json.loads(config.read_text())['providers'][0]
        assert provider['id'] == 'myai' and provider['apiKey'] == 'setup-key', provider
        assert provider['defaultModel'] == 'setup-model', provider
        assert json.loads(config.read_text())['agents'][0]['options']['reasoningEffort'] == 'low'
        assert 'effort = auto' in run(['/set effort auto', '/set effort'])
        assert 'effort = auto' in run(['/set effort']), 'explicit auto must survive restart'
        assert 'effort = default' in run(['/set effort default', '/set effort'])
        assert 'reasoningEffort' not in json.loads(config.read_text())['agents'][0]['options']
        run(['/set effort low'])
        output = run(['/provider', '/model'])
        assert 'Current provider: myai' in output and 'Chat: myai::setup-model' in output, output
        assert 'Welcome to PocketMai!' not in output, output
        original = config.read_bytes()
        about, help_about = run(['/about', '/longhelp about'], split=True)
        assert 'Welcome to PocketMai!' in about and 'Welcome to PocketMai!' in help_about
        assert config.read_bytes() == original, '/about changed settings'
        output = run([f'/provider add conflict https://api.example.com/v1 '
                      f'--api-key setup-key --api-key-file {key_file}'])
        assert 'Usage: /provider add' in output, output
        assert config.read_bytes() == original, 'conflicting credential flags changed settings'

        run(['/provider add hello http://127.0.0.1:11434/v1 --kind hello',
             f'/provider add local http://127.0.0.1:11434/v1 --api-key-file {key_file}',
             '/provider use local', '/model org/saved:latest', '/set effort low',
             '/set tool.calling xml'])
        saved = json.loads(config.read_text())
        provider = next(p for p in saved['providers'] if p['id'] == 'local')
        assert provider['apiKeyFile'] == str(key_file), provider
        assert 'ctx.strategy = adaptive' in run(['/set ctx.strategy'])
        run(['/set ctx.strategy cache', '/set ctx.sources indexed'])
        output = run(['/set ctx.strategy', '/set ctx.sources'])
        assert 'ctx.strategy = cache' in output and 'ctx.sources = indexed' in output, output
        run(['/reset ctx.strategy', '/reset ctx.sources'])
        output = run(['/set ctx.strategy', '/set ctx.sources'])
        assert 'ctx.strategy = adaptive' in output and 'ctx.sources = off' in output, output
        run(['/model'])  # Normalize the newly created task agents' named prompts.
        original = config.read_bytes()
        for env in ({}, {'PMAI_PROVIDER': 'hello', 'PMAI_MODEL': 'stale'},
                    {'MAI_PROVIDER': 'hello', 'MAI_MODEL': 'hello::stale'},
                    {'OPENAI_MODEL': 'missing::stale'}):
            output = run(['/model', '/provider', '/baseurl', '/set'], env=env)
            assert 'Chat: local::org/saved:latest' in output, output
            assert 'Current provider: local' in output, output
            assert "Base URL for 'local': http://127.0.0.1:11434/v1" in output, output
            assert 'effort = low' in output, output
            assert 'tool.calling = xml' in output, output
            assert config.read_bytes() == original, 'reading defaults rewrote them'

        # The default user config applies when opening a different project too.
        other_project = root / 'other-project'
        other_project.mkdir()
        assert 'Chat: local::org/saved:latest' in run(['/model'], cwd=other_project)

        # Explicit launch flags remain temporary for an existing configuration.
        output = run(['/model'], args=['--model', 'hello::temporary'])
        assert 'Chat: hello::temporary' in output, output
        assert config.read_bytes() == original, 'temporary flags changed defaults'
        assert 'Chat: local::org/saved:latest' in run(['/model'])

        # Selecting a model on another agent makes that saved choice the next default.
        run(['/agent add secondary', '/agent use secondary', '/model hello::secondary-model'])
        assert json.loads(config.read_text())['defaultAgent'] == 'secondary'
        assert 'Chat: hello::secondary-model' in run(['/model'])
        run(['/agent default main', '/agent use secondary', '/model -chat hello::chat-model'])
        assert json.loads(config.read_text())['defaultAgent'] == 'secondary'
        assert 'Chat: hello::chat-model' in run(['/model -chat'])

        # Provider selection on another agent restores that provider's last model.
        run(['/agent default main', '/agent use secondary', '/provider use local'])
        assert json.loads(config.read_text())['defaultAgent'] == 'secondary'
        output = run(['/model', '/provider'])
        assert 'Chat: local::org/saved:latest' in output, output
        assert 'Current provider: local' in output, output
        output = run(['/provider use hello', '/model'])
        assert 'Chat: hello::chat-model' in output, output
        run(['/provider use local'])

        # Definition changes persist and stay separate from running jobs.
        run(['/agent effort secondary medium',
             '/agent describe secondary A smaller model for routine work.',
             '/agent disable main', '/agent enable main'])
        definitions = {a['id']: a for a in json.loads(config.read_text())['agents']}
        assert definitions['secondary']['options']['reasoningEffort'] == 'medium', definitions
        assert definitions['secondary']['description'] == 'A smaller model for routine work.'
        assert definitions['main'].get('enabled', True)
        for listing in run(('/agent', '/agent list'), split=True):
            assert 'secondary —' in listing and 'main —' in listing, listing
            assert 'Jobs:' not in listing and 'Total:' not in listing, listing
        for help_text in run(('/longhelp agent', '/longhelp /agent'), split=True):
            assert '/job manages the processes' in help_text, help_text
            assert '/help -t job explains process control' in help_text, help_text
        for help_text in run(('/longhelp job', '/longhelp /job'), split=True):
            assert 'Job commands' in help_text, help_text
            for command in ('/job pause PID', '/job resume PID', '/job cancel PID [REASON]'):
                assert command in help_text, help_text
            assert 'requests cancellation' in help_text, help_text
            assert '/job stop remains a compatibility alias for pause' in help_text, help_text
        usage = (
                ('/job unknown', 'Job commands'), ('/job log', 'Usage: /job log PID'),
                ('/job pause bad', 'Usage: /job pause PID'),
                ('/job stop bad', 'Usage: /job pause PID'),
                ('/job resume', 'Usage: /job continue PID'),
                ('/job continue', 'Usage: /job continue PID'),
                ('/job cancel', 'Usage: /job kill PID'),
                ('/job kill', 'Usage: /job kill PID'),
                ('/job tree extra', 'Usage: /job [tree]'),
                ('/job clear extra', 'Usage: /job clear'))
        for (command, expected), output in zip(usage, run([c for c, _ in usage], split=True)):
            assert expected in output, (command, expected, output)

        # The removed /skill alias must neither run a command nor invoke a prompt.
        for output in run(('/skill', '/skill prompt missing input.txt'), split=True):
            assert 'Unknown command. Type /help.' in output, output
        unknown, commands, short, help_text = run(
            ('/help skill', '/help', '/help skills', '/longhelp skills'), split=True)
        assert "Unknown help topic 'skill'" in unknown, unknown
        names = re.findall(r'(?m)^(/[a-z]+)\b', commands)
        assert '/stop' in names and '/retry' in names, names
        assert '/longhelp' not in names and '/help' in names, names
        assert '/help shell' in commands and '/help keys' in commands, commands
        assert '$NAME [TEXT]' in commands, commands
        assert '<<WORD' not in commands and 'agent#PID' not in commands, commands
        assert 'Ctrl+' not in commands and 'Shift+Enter' not in commands, commands
        shell = run(['/longhelp /shell'])
        assert '<<WORD' in shell and '!COMMAND' in shell, shell
        assert '/COMMAND > FILE' in shell and '/COMMAND >> FILE' in shell, shell
        assert '/msg last | grep banana' in shell, shell
        assert 'quoted, escaped, or pasted operators stay literal' in shell, shell
        assert '@2,3 TEXT' in shell and '@* TEXT' in shell, shell
        assert 'Messages are queued for the next model turn' in shell, shell
        for keys in run(('/keys', '/longhelp keys'), split=True):
            assert 'Keyboard shortcuts:' in keys, keys
            assert 'Shift+Enter adds a line' in keys, keys
            assert 'Shift+Tab selects the previous completion' in keys, keys
            assert 'Ctrl+R searches across chats' in keys and 'Ctrl+Z suspend' in keys, keys
            assert 'Unknown command.' not in keys and 'Unknown help topic' not in keys, keys
        assert '/skills prompt NAME [TEXT]' not in short and '/skills prompt NAME [TEXT]' in help_text

        new_chat, scroll, keys = run(('/chat new?', '/help ui.scroll', '/help -t keys'), split=True)
        assert '/chat new [TITLE]' in new_chat and 'Start a fresh chat' in new_chat, new_chat
        assert 'mouse-wheel' in scroll, scroll
        assert 'Keyboard shortcuts:' in keys, keys

        # Environment defaults can still bootstrap an installation once.
        bootstrap_home = root / 'bootstrap-user'
        bootstrap_home.mkdir()
        assert 'No providers configured.' in run(['/provider list'], home=bootstrap_home)
        run(['/model'], env={'PMAI_PROVIDER': 'bootstrap',
                            'PMAI_MODEL': 'bootstrap::initial',
                            'PMAI_BASE_URL': 'http://127.0.0.1:9000/v1'},
            home=bootstrap_home)
        output = run(['/model', '/baseurl'], home=bootstrap_home)
        assert 'Chat: bootstrap::initial' in output, output
        assert "Base URL for 'bootstrap': http://127.0.0.1:9000/v1" in output, output
        bootstrap_config = bootstrap_home / '.pmai/config/config.json'
        assert [p['id'] for p in json.loads(bootstrap_config.read_text())['providers']] == ['bootstrap']

        # Legacy installs keep saving the same file until explicitly migrated.
        legacy_home = root / 'legacy-user'
        legacy = legacy_home / '.config/pmai/config.json'
        legacy.parent.mkdir(parents=True)
        legacy.write_text(json.dumps({'providers': [{'id': 'legacy', 'kind': 'hello'}]}))
        preferred = legacy_home / '.pmai/config/config.json'
        output = run(['/provider list', '/set ui.fgbold #111111'], home=legacy_home)
        assert 'legacy' in output, output
        assert json.loads(legacy.read_text())['ui']['fgbold'] == '#111111'
        assert not preferred.exists(), 'opening a legacy config must not create a competing copy'
        preferred.parent.mkdir(parents=True)
        preferred.write_text(json.dumps({'providers': [{'id': 'preferred', 'kind': 'hello'}]}))
        output = run(['/provider list', '/set ui.fgbold #222222'], home=legacy_home)
        assert 'preferred' in output, output
        assert json.loads(preferred.read_text())['ui']['fgbold'] == '#222222'
        assert json.loads(legacy.read_text())['ui']['fgbold'] == '#111111'
        # Explicit paths and project config retain priority over the new default.
        for args, env in [(['--config', str(legacy)], {}), ([], {'PMAI_CONFIG': str(legacy)})]:
            assert 'legacy' in run(['/provider list'], args=args, env=env, home=legacy_home)
        local_project = root / 'config-project'
        local_project.mkdir()
        (local_project / 'pmai.json').write_text(legacy.read_text())
        assert 'legacy' in run(['/provider list'], cwd=local_project, home=legacy_home)
        # A broken preferred config must report an error, never silently use the fallback.
        preferred.write_text('{invalid')
        result = subprocess.run([binary], cwd=project, env=environment | {'HOME': str(legacy_home)},
                                input='/exit\n', text=True, capture_output=True, timeout=30)
        assert result.returncode != 0, result.stdout + result.stderr
        preferred.write_text(legacy.read_text())
        # --home and PMAI_HOME relocate configuration along with the other state.
        for args, env in [(['--home', str(legacy_home / '.pmai')], {}),
                          ([], {'PMAI_HOME': str(legacy_home / '.pmai')})]:
            assert 'legacy' in run(['/provider list'], args=args, env=env)
        if sys.platform != 'win32':
            legacy.unlink()
            legacy.parent.rmdir()
            legacy.parent.symlink_to(preferred.parent, target_is_directory=True)
            run(['/set ui.fgbold #333333'], args=['--config', str(legacy)], home=legacy_home)
            assert legacy.parent.is_symlink() and legacy.samefile(preferred)
            assert json.loads(preferred.read_text())['ui']['fgbold'] == '#333333'
            run(['/set ui.fgbold #444444'], home=legacy_home)
            assert json.loads(legacy.read_text())['ui']['fgbold'] == '#444444'

        # Opening the config editor on a fresh install also starts empty.
        editor_home = root / 'editor-user'
        editor_home.mkdir()
        result = subprocess.run(
            [binary, '-E'], cwd=project,
            env=environment | {'HOME': str(editor_home),
                               'EDITOR': 'cmd /c exit 0' if sys.platform == 'win32' else 'true'},
            capture_output=True, text=True, timeout=30)
        assert result.returncode == 0, result.stdout + result.stderr
        edited = json.loads((editor_home / '.pmai/config/config.json').read_text())
        assert edited['providers'] == [] and edited['agents'] == [], edited
        assert edited['fileAccess']['hidden'] == 'ask', edited
        # ACP quick setup needs no prompt, API key, or running external agent.
        provider_home = root / 'acp-provider-user'
        provider_home.mkdir()
        output = run(['/provider add acp agv', '/provider use agv', '/model',
                      '/provider add acp opencode', '/model opencode::opencode/big-pickle'],
                     home=provider_home, env={'PATH': str(root / 'no-executables')})
        assert 'Chat: agv::agv' in output, output
        saved = json.loads((provider_home / '.pmai/config/config.json').read_text())
        providers = {p['id']: p for p in saved['providers']}
        assert providers['agv']['options'] == {'command': 'agy', 'args': ['acp']}, providers
        assert providers['opencode']['options'] == {'command': 'opencode', 'args': ['acp']}, providers
        assert 'Chat: opencode::opencode/big-pickle' in run(['/model'], home=provider_home)

        for name, command, arguments in [('claude', 'claude-agent-acp', []),
                                          ('opencode', 'opencode', ['acp'])]:
            acp_home = root / (name + '-user')
            acp_home.mkdir()
            output = run([f'/agent acp add {name}', f'/agent default {name}', '/model'],
                         home=acp_home, env={'PATH': str(root / 'no-executables')})
            assert f"ACP agent '{name}' registered and selected" in output, output
            assert f'Chat: {name}::{name}' in output, output
            acp_config = json.loads((acp_home / '.pmai/config/config.json').read_text())
            assert acp_config['defaultAgent'] == name, acp_config
            provider = acp_config['providers'][0]
            assert provider['kind'] == 'acp' and provider['options']['command'] == command
            assert provider['options'].get('args', []) == arguments, provider
            assert f'Chat: {name}::{name}' in run(['/model'], home=acp_home,
                                                  env={'PATH': str(root / 'no-executables')})
            if name == 'claude':
                # ACP's separate per-turn limit survives restarts on the provider.
                acp_path = acp_home / '.pmai/config/config.json'
                output = run(['/set acp.timeout 30m', '/set acp.'], home=acp_home)
                assert 'acp.timeout = 30m' in output, output
                assert json.loads(acp_path.read_text())['providers'][0]['timeout'] == 1800
                assert 'acp.timeout = 30m' in run(['/set acp.timeout'], home=acp_home)
                original = acp_path.read_bytes()
                assert 'Usage: /set acp.timeout' in run(['/set acp.timeout -1'], home=acp_home)
                assert acp_path.read_bytes() == original, 'invalid ACP timeout changed configuration'
                for clear in ['/set acp.timeout off', '/reset acp.timeout']:
                    run(['/set acp.timeout 1h', clear], home=acp_home)
                    assert json.loads(acp_path.read_text())['providers'][0].get('timeout') is None
                    assert 'acp.timeout = off' in run(['/set acp.timeout'], home=acp_home)
                # Context and native prompt choices survive restarts and reset independently.
                output = run(['/set acp.context replace', '/set acp.prompt replace'], home=acp_home)
                for key in ['context', 'prompt']:
                    assert f'acp.{key} = replace' in output, output
                    assert json.loads(acp_path.read_text())['providers'][0]['options'][key] == 'replace'
                    assert f'acp.{key} = replace' in run([f'/set acp.{key}'], home=acp_home)
                    original = acp_path.read_bytes()
                    assert f'Usage: /set acp.{key}' in run([f'/set acp.{key} invalid'], home=acp_home)
                    assert acp_path.read_bytes() == original, f'invalid acp.{key} changed configuration'
                run(['/reset acp.context'], home=acp_home)
                options = json.loads(acp_path.read_text())['providers'][0]['options']
                assert options.get('context', 'agent') == 'agent' and options['prompt'] == 'replace', options
                run(['/reset acp.prompt'], home=acp_home)
                assert 'acp.prompt = agent' in run(['/set acp.prompt'], home=acp_home)
                run(['/set acp.context on', '/set acp.prompt true', '/reset', 'reset'], home=acp_home)
                options = json.loads(acp_path.read_text())['providers'][0]['options']
                assert options.get('context', 'agent') == options.get('prompt', 'agent') == 'agent', options
                assert options['command'] == command, options
            if name == 'opencode':
                run(['/provider add acp oc opencode acp', '/model oc::opencode/big-pickle'],
                    home=acp_home, env={'PATH': str(root / 'no-executables')})
                acp_config = json.loads((acp_home / '.pmai/config/config.json').read_text())
                provider = next(p for p in acp_config['providers'] if p['id'] == 'oc')
                assert provider['options']['command'] == 'opencode', provider
                assert provider['options']['args'] == ['acp'], provider
                agents = {a['id']: a for a in acp_config['agents']}
                for agent_id in [acp_config['defaultAgent'], *acp_config['taskAgents'].values()]:
                    assert agents[agent_id]['provider'] == 'oc', agents[agent_id]
                    assert agents[agent_id]['model'] == 'opencode/big-pickle', agents[agent_id]
        print('PASS persistent defaults: clean setup, model/provider/settings, environment '
              'precedence, new projects, temporary flags, active agent, bootstrap, and ACP setup')


if __name__ == '__main__':
    main()
