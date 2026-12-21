#!/usr/bin/env python3
"""Measure agent tab switching in a PTY during local file tool loops."""
import argparse
import os
from pathlib import Path
import runpy
import statistics
import sys
import time

TEST = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TEST))
from smoke import read_pty


def measure_tabs(master, process, progress):
    # Alternate between live workers. Count a switch when the destination's
    # input prompt appears, independently of terminal emulator paint time.
    samples = []
    output = bytearray()
    deadline = time.monotonic() + 60
    while not progress.is_set() or len(samples) < 16:
        slot = 2 + len(samples) % 8
        prompt = f'#{slot}> '.encode()
        output.clear()
        start = time.monotonic()
        os.write(master, f'\x1b{slot}'.encode())
        while prompt not in output:
            if process.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError(f'Did not reach {prompt!r} while workers were active')
            read_pty(master, output, .002)
        samples.append((time.monotonic() - start) * 1000)
        read_pty(master, output, .08)
    os.write(master, b'\x1b1')
    p95 = statistics.quantiles(samples, n=20, method='inclusive')[-1]
    print(f'{len(samples)} switches in ms  median {statistics.median(samples):.1f}'
          f'  p95 {p95:.1f}  max {max(samples):.1f}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    args = parser.parse_args()
    workload = runpy.run_path(str(TEST / 'repl-subagent-load-smoke.py'))
    workload['main'](args.binary, 'buffer', workers=16, reads=20,
                     fixture_lines=500, measure_tabs=measure_tabs)
