#!/usr/bin/env python3
"""Run one shard of the MonkeyMux Go suite with the race detector.

Run from remote/monkeymux. Lists the tests that ``go test`` would run and
deals them out in source order, so the slow tests of one file are spread over
the shards. Every shard derives the same list from the same commit, so each
test runs in exactly one shard. A package without tests is still compiled.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys

# ``go test -list`` prints one name per line, then an "ok" line per package.
_NAME = re.compile(r'(?:Test|Example|Fuzz)\w*')


def parse_names(listing: str) -> list[str]:
    """Return the listed top-level test names, in order and without repeats."""
    return list(dict.fromkeys(
        line for line in listing.splitlines() if _NAME.fullmatch(line)
    ))


def select_shard(names: list[str], total: int, index: int) -> list[str]:
    """Return every ``total``-th name, starting at ``index``."""
    return names[index::total]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--total-shards', type=int, required=True)
    parser.add_argument('--shard-index', type=int, required=True)
    args = parser.parse_args(argv)
    if not 0 <= args.shard_index < args.total_shards:
        parser.error('--shard-index must be between 0 and --total-shards - 1')

    listing = subprocess.run(
        ['go', 'test', '-race', '-list', '.', './...'],
        stdout=subprocess.PIPE, text=True,
    )
    if listing.returncode:
        print(listing.stdout, end='')
        return listing.returncode
    names = parse_names(listing.stdout)
    # An empty -run pattern would match every test, and an empty shard would
    # hide a broken listing.
    if len(names) < args.total_shards:
        print(f'::error::go test listed only {len(names)} tests.')
        return 1
    selected = select_shard(names, args.total_shards, args.shard_index)
    print(f'Shard {args.shard_index + 1}/{args.total_shards}: {len(selected)}/{len(names)} tests', flush=True)
    pattern = f"^({'|'.join(selected)})$"
    return subprocess.run(['go', 'test', '-race', '-run', pattern, './...']).returncode


if __name__ == '__main__':
    sys.exit(main())
