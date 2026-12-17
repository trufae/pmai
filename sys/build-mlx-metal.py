#!/usr/bin/env python3
"""Prepare the Metal toolchain or build the MLX shader library."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import platform
import subprocess
import sys


def ensure_metal_toolchain():
    # xcrun can find the Metal wrapper even when the toolchain behind it is missing.
    command = ['xcrun', '--sdk', 'macosx', 'metal', '--version']
    probe = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if probe.returncode == 0:
        return
    error = probe.stderr.strip()
    if 'missing metal toolchain' not in error.lower() and '-downloadcomponent metaltoolchain' not in error.lower():
        raise SystemExit(error or 'Could not run the Metal compiler.')

    print('Downloading the Xcode Metal Toolchain for MLX...', flush=True)
    result = subprocess.run(['xcodebuild', '-downloadComponent', 'MetalToolchain'])
    if result.returncode == 0:
        result = subprocess.run(command, stdout=subprocess.DEVNULL)
    if result.returncode != 0:
        raise SystemExit(result.returncode)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--package-path', default='MaiCore')
    parser.add_argument('--scratch-path', type=Path, help='Use the same scratch directory as swift build.')
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--bin-dir', help='Write mlx.metallib beside the CLI binary.')
    action.add_argument('--ensure-toolchain', action='store_true', help='Install the Metal Toolchain if missing.')
    args = parser.parse_args()
    if sys.platform != 'darwin' or platform.machine() != 'arm64' or 'PMAI_NO_MLX' in os.environ:
        return
    if args.ensure_toolchain:
        ensure_metal_toolchain()
        return
    scratch = (args.scratch_path or Path(args.package_path) / '.build').resolve()
    sources = scratch / 'checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal'
    shaders = sorted(sources.rglob('*.metal'))
    if not shaders:
        raise SystemExit(f'MLX shaders are missing from {sources}. Run swift build with the same scratch path.')
    destination = Path(args.bin_dir).resolve()
    destination.mkdir(parents=True, exist_ok=True)
    # MLX resolves mlx.metallib relative to the executable, independently of cwd.
    library = destination / 'mlx.metallib'
    stamp = destination / '.pmai-mlx-metal.sha256'
    flags = ['-std=metal3.1', '-fno-fast-math', '-Wno-c++17-extensions',
             '-Wno-c++20-extensions', '-mmacosx-version-min=15.0', '-I', str(sources)]
    sdk_version = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-version'])
    digest = hashlib.sha256(sdk_version + repr(flags).encode())
    for path in sorted(sources.rglob('*')):
        if path.is_file():
            digest.update(str(path.relative_to(sources)).encode())
            digest.update(path.read_bytes())
    fingerprint = digest.hexdigest()
    if library.exists() and stamp.exists() and stamp.read_text() == fingerprint:
        return
    build = scratch / 'pmai-mlx-metal'
    build.mkdir(parents=True, exist_ok=True)

    def compile_shader(source):
        target = build / (str(source.relative_to(sources)).replace('/', '_') + '.air')
        subprocess.run(['xcrun', '--sdk', 'macosx', 'metal', *flags,
                        '-c', str(source), '-o', str(target)], check=True)
        return target

    with ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 1)) as pool:
        objects = list(pool.map(compile_shader, shaders))
    temporary = library.with_suffix('.metallib.tmp')
    subprocess.run(['xcrun', '--sdk', 'macosx', 'metallib',
                    *map(str, objects), '-o', str(temporary)], check=True)
    temporary.replace(library)
    stamp.write_text(fingerprint)
    print(f'Built MLX Metal shaders: {library}')


if __name__ == '__main__':
    main()
