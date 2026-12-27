#!/usr/bin/env python3
"""Build once and run explicit deterministic suites; never invoke live models."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent.parent
SMOKE = '''box cli-xdc openai-http project-approval project-debug projects-repl provider-routing remote-repl repl-defaults
repl-cd repl-chat repl-del repl-export repl-fork repl-goal repl-history repl-indexes repl-local-providers repl-outcome repl-progress repl-redact repl-resume repl-resume-routing
repl-resume-state repl-reset repl-skills repl-small-context repl-smart-context repl-tool-context repl-tool-policy run-shell task-agents
update vim web-fetch provider-http'''.split()
TERMINAL = '''repl-agents repl-buffer repl-buffer-commands repl-btw repl-then repl-chop repl-compaction repl-conversations repl-interactive-run repl-modal repl-models repl-path
repl-policy repl-queue repl-recap repl-redirection repl-startup repl-suspend repl-view repl-voice repl-voice-settings'''.split()
STRESS = ['repl-subagent-load']  # Explicit opt-in, including when running full.
EXTERNAL = ['repl-reflow', 'tailcat']  # Ghostty and a separately built tailcat binary.
WINDOWS = ['windows-console', 'windows-terminal']
PLATFORM = ['web-fetch', 'openai-http', 'provider-http', 'run-shell', *WINDOWS] if os.name == 'nt' else [
    'update', 'web-fetch', 'openai-http', 'project-approval', 'repl-defaults', 'repl-small-context']
if sys.platform.startswith('linux'):
    PLATFORM.append('linux-network')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('profile', choices=['core', 'chat', 'documents', 'mobile', 'acp', 'http', 'unit', 'smoke', 'terminal', 'platform', 'full', 'stress', 'external'])
    parser.add_argument('--binary', type=Path, default=ROOT / 'MaiCore/.build/debug/pmai')
    parser.add_argument('--skip-build', action='store_true', help='Reuse prepared tests and CLI binary')
    parser.add_argument('--jobs', type=int, default=1, help='Maximum concurrent smoke scripts (default: 1)')
    parser.add_argument('--only', nargs='+', metavar='SCRIPT',
                        help='Run named scripts from smoke, platform or terminal in the given order')
    parser.add_argument('--tailcat', type=Path, help='Tailcat binary for the external profile')
    parser.add_argument('--ghostty', type=Path, help='Ghostty web engine checkout for the external profile')
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error('--jobs must be positive')
    if args.profile == 'external' and (not args.tailcat or not args.ghostty):
        parser.error('The external profile requires --tailcat and --ghostty')
    if args.profile in ('terminal', 'full', 'stress', 'external') and os.name == 'nt':
        parser.error('PTY suites require a POSIX host; use the platform profile on Windows')
    # The Forwiroh relay integration is run directly because it needs network access.
    known = set(SMOKE + TERMINAL + STRESS + EXTERNAL + WINDOWS
                + ['acp-gateway', 'linux-network', 'forwiroh-remote'])
    found = {p.name.removesuffix('-smoke.py') for p in (ROOT / 'test').glob('*-smoke.py')}
    if found != known:
        parser.error(f'Update suite ownership: unlisted={found-known}, missing={known-found}')
    suites = dict(smoke=SMOKE, terminal=TERMINAL, platform=PLATFORM, stress=STRESS, external=EXTERNAL,
                  full=SMOKE + TERMINAL + ['linux-network', 'acp-gateway'])

    scripts = suites.get(args.profile)
    if args.only:
        if args.profile not in ('smoke', 'platform', 'terminal'):
            parser.error('--only requires smoke, platform or terminal')
        unknown = set(args.only).difference(scripts)
        if unknown:
            parser.error(f'Not in {args.profile}: {sorted(unknown)}')
        scripts = list(dict.fromkeys(args.only))
    env = os.environ.copy()
    env.pop('PMAI_TEST_PROFILE', None)
    build_args = ['--package-path', str(ROOT / 'MaiCore'),
                  '--disable-index-store', '--disable-prefetching']
    # CLI-only runs reuse make repl-build. Swift tests use the native test graph.
    if sys.platform == 'darwin' and (not scripts or args.profile == 'full'):
        build_args += ['--build-system', 'native', '--jobs', '2']
    swift = [env.get('SWIFT', 'swift'), 'test', *build_args]
    if args.profile in ('core', 'chat', 'documents', 'mobile', 'acp', 'http'):
        env['PMAI_TEST_PROFILE'] = args.profile
        swift += ['--scratch-path', str(ROOT / 'MaiCore/.build' / (args.profile + '-tests'))]
    if args.profile in ('core', 'chat', 'documents', 'mobile', 'acp', 'http', 'unit', 'full'):
        # SwiftPM removes the package lockfile when the focused graph has no
        # external dependencies. Keep the full graph's pins for the next build.
        lockfile = ROOT / 'MaiCore/Package.resolved'
        pins = lockfile.read_bytes() if lockfile.exists() else None
        try:
            subprocess.run(swift + (['--skip-build'] if args.skip_build else []), cwd=ROOT, env=env, check=True)
        finally:
            if args.profile in ('core', 'chat', 'documents', 'mobile', 'acp', 'http') and pins is not None:
                lockfile.write_bytes(pins)
        if args.profile != 'full':
            return
        env['PMAI_TESTS_BUILT'] = '1'
    if not args.skip_build:
        subprocess.run([env.get('SWIFT', 'swift'), 'build', *build_args, '--product', 'pmai'],
                       cwd=ROOT, env=env, check=True)
    binary = args.binary.resolve()
    if not binary.is_file():
        parser.error(f'CLI binary missing: {binary}')
    def run(name):
        command = [sys.executable, str(ROOT / 'test' / (name + '-smoke.py')), str(binary)]
        if name in EXTERNAL:
            command.append(str((args.tailcat if name == 'tailcat' else args.ghostty).resolve()))
        started = time.monotonic()
        result = subprocess.run(command, cwd=ROOT, env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        print(f'{"PASS" if result.returncode == 0 else "FAIL"} {name}: {time.monotonic()-started:.2f}s', flush=True)
        if result.returncode:
            print(result.stdout, flush=True)
        return result.returncode == 0

    started = time.monotonic()
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        passed = list(pool.map(run, scripts))
    print(f'{sum(passed)}/{len(scripts)} scripts passed in {time.monotonic()-started:.2f}s', flush=True)
    if args.profile == 'full':
        subprocess.run([sys.executable, '-m', 'unittest', 'discover', '-s', 'test/bench',
                        '-p', 'test_*.py'], cwd=ROOT, check=True)
        print('External prerequisites: run the external profile for Ghostty and tailcat.', flush=True)
    sys.exit(not all(passed))


if __name__ == '__main__':
    main()
