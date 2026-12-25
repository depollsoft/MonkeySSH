#!/usr/bin/env python3

from __future__ import annotations

import json
import pathlib
import sys


def load_mapping() -> dict[int, str | None]:
    mapping_path = pathlib.Path(__file__).resolve().parent.parent / 'assets' / 'version_codenames.json'
    payload = json.loads(mapping_path.read_text(encoding='utf-8'))
    return {entry['major']: entry['name'] for entry in payload['codenames']}


def main() -> int:
    if len(sys.argv) != 2:
        print('usage: version_codename.py <version>', file=sys.stderr)
        return 1

    codename = load_mapping().get(int(sys.argv[1].split('.')[0]))
    if codename:
        print(codename)

    return 0


if __name__ == '__main__':
    raise SystemExit(main())
