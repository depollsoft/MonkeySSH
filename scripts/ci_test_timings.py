#!/usr/bin/env python3
"""Refresh the checked-in Flutter suite timings from successful Linux CI runs.

Run from the repo root with at least three recent full CI run IDs, for example
    python3 scripts/ci_test_timings.py 48992873974 48989215419 48960680333

Only the maintainer refreshing the snapshot needs gh. The matrix must use the
same inputs on every runner, even if new runs finish while it is starting.
"""

import argparse
from collections import defaultdict
from datetime import datetime
import json
from pathlib import Path
import re
from statistics import median
import subprocess

from ci_test_shard import discover_test_files

# gh run view --log prefixes each line with tab-separated job and step names.
# Flutter's GitHub reporter prints one timestamped line per passing test.
_PASS = re.compile(
    r'^Test \(Shard \d+/\d+\)\t[^\t]*\t(\S+Z) ✅ /home/runner/work/[^/]+/[^/]+/'
    r'(test/[^:]+_test\.dart): '
)


def suite_spans(lines):
    """Estimate seconds from the first to the last pass in each suite.

    Suites run concurrently, so adjacent lines can belong to different files.
    Single-test suites and skipped suites have no observable duration.
    """
    first = {}
    spans = {}
    for line in lines:
        match = _PASS.match(line)
        if not match:
            continue
        stamp, path = match.groups()
        when = datetime.fromisoformat(stamp.lstrip('\ufeff').replace('Z', '+00:00'))
        if path in first:
            spans[path] = (when - first[path]).total_seconds()
        else:
            first[path] = when
    return spans


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runs', type=int, nargs='+')
    args = parser.parse_args()
    if len(set(args.runs)) < 3:
        parser.error('provide at least three distinct run IDs')

    files = {path.as_posix() for path in discover_test_files(Path('test'))}
    samples = defaultdict(list)
    for run in dict.fromkeys(args.runs):
        with subprocess.Popen(
            ['gh', 'run', 'view', str(run), '--log'],
            stdout=subprocess.PIPE, encoding='utf-8', errors='replace',
        ) as proc:
            spans = suite_spans(proc.stdout)
            if proc.wait() or not spans:
                parser.error(f'could not read Flutter test timings for run {run}')
        for path, seconds in spans.items():
            if path in files:
                samples[path].append(seconds)

    timings = {path: round(median(times), 1) for path, times in samples.items() if len(times) >= 3}
    if not timings:
        parser.error('no current suites with three samples')
    output = Path('scripts/ci_test_timings.json')
    output.write_text(json.dumps(timings, indent=2, sort_keys=True) + '\n', encoding='utf-8')
    print(f'Updated {output} for {len(timings)}/{len(files)} suites.')


if __name__ == '__main__':
    main()
