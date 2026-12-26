#!/usr/bin/env python3
"""Compile every Flutter test suite once, for test shards to start from.

``flutter test`` needs about half a minute on a CI runner to compile the app
before its first test. With a kernel file in ``build/test_cache`` it compiles
only the libraries whose source differs from the copy inside that file, and
those that import them. It compares contents, not dates, so a kernel from an
older commit never hides a change. The packages must be the same, which is why
the cache key in ci.yml covers the pubspec files.
"""

from __future__ import annotations

from pathlib import Path
import shutil
import subprocess

from ci_test_shard import discover_test_files

SEED = Path('test/ci_kernel_seed_test.dart')


def seed_source(suites: list[str]) -> str:
    """Return a suite that imports all ``suites``, relative to ``test/``."""
    imports = ''.join(f"import '{suite}' as s{i};\n" for i, suite in enumerate(suites))
    mains = ', '.join(f's{i}.main' for i in range(len(suites)))
    return (
        "import 'package:flutter_test/flutter_test.dart';\n"
        f'{imports}\n'
        f"void main() => test('compiles', () => expect([{mains}], hasLength({len(suites)})));\n"
    )


def main() -> int:
    suites = [path.relative_to('test').as_posix() for path in discover_test_files(Path('test'))]
    seed = SEED.open('x', encoding='utf-8')
    try:
        with seed:
            seed.write(seed_source(suites))
        return subprocess.run(
            [shutil.which('flutter') or 'flutter', 'test', '--no-pub', '--no-test-assets', SEED.as_posix()], check=False
        ).returncode
    finally:
        SEED.unlink()


if __name__ == '__main__':
    raise SystemExit(main())
