#!/usr/bin/env python3
"""Run the MonkeyMux Go suite quickly, on a development machine or in CI.

Most of the suite's time is in tests that cannot call ``t.Parallel()`` because
they replace package-level state. Separate processes do not share that state, so
this compiles the test binary once and runs its tests in several processes at a
time, each with a batch of them. Every test that ``go test`` would run still runs, exactly once.

    python3 scripts/go_test_parallel.py             # the whole suite
    python3 scripts/go_test_parallel.py --race      # with the race detector
    python3 scripts/go_test_parallel.py --run Acp   # only matching tests
    python3 scripts/go_test_parallel.py --part 2/4  # the second of four parts

CI gives each Linux runner one part. Every part lists the same tests from the
same commit, so each test runs in exactly one of them.

Prints the output of failed tests and the slowest tests.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

PACKAGE_DIR = Path(__file__).resolve().parents[1] / 'remote' / 'monkeymux'
MAX_SHARDS = 4
# More batches than processes, so that one slow test does not hold up the rest.
BATCHES_PER_SHARD = 4

_NAME = re.compile(r'(?:Test|Example|Fuzz)\w*')
_RESULT = re.compile(r'^--- (PASS|FAIL|SKIP): (\S+) \(([\d.]+)s\)', re.MULTILINE)
_MARKER = re.compile(r'^=== (?:RUN|CONT|NAME|PAUSE)\s+(\S+)')
# Windows limits a command line to 32,767 characters; leave room for the rest.
_MAX_PATTERN = 30_000


def parse_names(listing: str) -> list[str]:
    """Return the listed top-level test names, in order and without repeats."""
    return list(dict.fromkeys(
        line for line in listing.splitlines() if _NAME.fullmatch(line.strip())
    ))


def batches(names: list[str], count: int) -> list[list[str]]:
    """Cut names into consecutive batches of about equal size.

    Adds batches when a list would not fit on a command line.
    """
    while True:
        size = -(-len(names) // count)
        cut = [names[i:i + size] for i in range(0, len(names), size)]
        if all(len('|'.join(batch)) < _MAX_PATTERN for batch in cut):
            return cut
        count += 1


def select_part(names: list[str], part: str) -> list[str]:
    """Return part ``i/n`` of the names; the ``n`` parts hold each name once."""
    index, total = (int(value) for value in part.split('/'))
    if not 1 <= index <= total:
        raise ValueError(f'invalid part {part!r}')
    return names[index - 1::total]


def failure_output(output: str) -> str:
    """Return the ``-test.v`` lines of tests that failed or never finished.

    Parallel tests interleave their output, so this follows the markers Go
    prints whenever the output of another test begins.
    """
    done = {name for state, name, _ in _RESULT.findall(output) if state != 'FAIL'}
    kept: list[str] = []
    current = ''
    for line in output.splitlines(keepends=True):
        if marker := _MARKER.match(line):
            current = marker[1].split('/')[0]
        elif result := _RESULT.match(line):
            current = result[2]
        if current not in done:
            kept.append(line)
        if line.startswith(('panic: ', 'fatal error: ', 'WARNING: DATA RACE')):
            current = ''  # What follows matters whichever test was printing.
            kept += [] if kept and kept[-1] is line else [line]
    return ''.join(kept)


def run_shard(binary: Path, pattern: str, workers: int, timeout: str) -> tuple[int, str]:
    proc = subprocess.run(
        # Like `go test`, fail when a test ends the process with os.Exit(0).
        [str(binary), '-test.paniconexit0', '-test.v', f'-test.parallel={workers}',
         f'-test.timeout={timeout}', '-test.run', pattern],
        cwd=PACKAGE_DIR, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, encoding='utf-8', errors='replace',
    )
    return proc.returncode, proc.stdout


def main(argv: list[str] | None = None) -> int:
    cpus = os.cpu_count() or 4
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--race', action='store_true', help='build with the race detector')
    parser.add_argument('--run', default='.', help='only tests matching this Go regexp')
    parser.add_argument('--shards', type=int, default=max(1, min(MAX_SHARDS, cpus // 2)))
    parser.add_argument('--part', default='1/1', help='run only part I/N of the tests, such as 2/4')
    parser.add_argument('--timeout', default='8m', help='limit for each process (default 8m)')
    args = parser.parse_args(argv)
    if args.shards < 1:
        parser.error('--shards must be at least 1')
    if '/' in args.run and args.part != '1/1':
        parser.error('--part cannot split a filter for subtests')
    try:
        select_part([], args.part)
    except ValueError:
        parser.error('--part must look like 2/4')
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, 'reconfigure'):
            stream.reconfigure(encoding='utf-8', errors='replace')

    start = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='monkeymux-test-') as tmp:
        binary = Path(tmp) / ('monkeymux.test.exe' if os.name == 'nt' else 'monkeymux.test')
        build = ['go', 'test', '-c', '-o', str(binary)] + (['-race'] if args.race else []) + ['.']
        if (code := subprocess.run(build, cwd=PACKAGE_DIR).returncode) != 0:
            return code
        built = time.monotonic()
        listing = subprocess.run(
            # -test.list knows only top-level tests, so a filter with a subtest
            # part goes unchanged to a single process below.
            [str(binary), '-test.list', '.' if '/' in args.run else args.run], cwd=PACKAGE_DIR,
            stdout=subprocess.PIPE, text=True, encoding='utf-8',
        )
        names = parse_names(listing.stdout)
        if listing.returncode or not names:
            print(listing.stdout, end='')
            print(f'No tests match {args.run!r}.', file=sys.stderr)
            return listing.returncode or 1
        listed = len(names)
        names = select_part(names, args.part)
        if not names:
            # An empty part would hide a broken listing.
            print(f'Part {args.part} of {listed} tests is empty.', file=sys.stderr)
            return 1

        if '/' in args.run:
            names, patterns = [], [args.run]
        else:
            patterns = [f"^({'|'.join(batch)})$"
                        for batch in batches(names, args.shards * BATCHES_PER_SHARD)]
        processes = min(args.shards, len(patterns))
        workers = max(1, cpus // processes)
        with ThreadPoolExecutor(processes) as pool:
            results = list(pool.map(
                lambda pattern: run_shard(binary, pattern, workers, args.timeout), patterns))

    finished: list[tuple[float, str, str]] = []
    failed = False
    for code, output in results:
        finished += [(float(s), name, state) for state, name, s in _RESULT.findall(output)]
        if code:
            failed = True
            print(failure_output(output), end='')
    if not finished and not failed:
        print(f'No tests match {args.run!r}.', file=sys.stderr)
        return 1
    # A test binary that stops early must not look like a pass.
    missing = sorted(set(names) - {name for _, name, _ in finished})
    if missing:
        failed = True
        print(f"No result from {len(missing)} test(s): {', '.join(missing[:20])}")

    count = {state: sum(s == state for *_, s in finished) for state in ('PASS', 'FAIL', 'SKIP')}
    slowest = ', '.join(f'{name} {secs:.1f}s' for secs, name, _ in sorted(finished, reverse=True)[:3])
    print(f"{'FAIL' if failed else 'ok'}: {count['PASS']} passed, {count['FAIL']} failed, "
          f"{count['SKIP']} skipped in {time.monotonic() - start:.0f}s "
          f'(build {built - start:.0f}s, {processes} processes)')
    print(f'Slowest: {slowest}')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
