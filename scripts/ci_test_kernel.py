#!/usr/bin/env python3
"""Let the Flutter test shards of a pull request start from a compiled app.

    python3 scripts/ci_test_kernel.py build DIR    on main: compile lib/, keep the result
    python3 scripts/ci_test_kernel.py use DIR      in a shard: start from that result

`flutter test` compiles the whole app before its first test, in every shard. It
can start from an earlier kernel, and then compiles only the source files that
are newer than it. So `build` records a hash of each Dart file. `use` dates the
files that still have the same hash before the kernel and all others after it,
because `main` may have published the kernel after this checkout was made.

The caller's cache key must cover the Flutter version and pubspec.lock, because
the files of packages outside the repository are not recorded.
"""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
# Compiling from a kernel this outdated is no faster than compiling everything.
MINIMUM_UNCHANGED = 0.8
CACHE = Path('build/test_cache/build')
ENTRY = Path('test/ci_test_kernel_entry_test.dart')
HASHES = 'sources.json'


def hashes(root, *options):
    files = subprocess.run(
        ['git', 'ls-files', '-z', *options, '--', '*.dart'],
        cwd=root, check=True, stdout=subprocess.PIPE).stdout.decode().split('\0')
    return {
        name: hashlib.sha256((root / name).read_bytes()).hexdigest()
        for name in files if name and (root / name).is_file()
    }


def entry_source(root):
    """A test that imports every library of the app and the test packages."""
    package = next(line.split(':', 1)[1].strip()
                   for line in (root / 'pubspec.yaml').read_text().splitlines()
                   if line.startswith('name:'))
    libraries = sorted(
        path.relative_to(root / 'lib').as_posix() for path in (root / 'lib').rglob('*.dart')
        if not any(line.startswith('part of ')
                   for line in path.read_text(encoding='utf-8').splitlines()))
    imports = ['flutter_test/flutter_test.dart', 'mocktail/mocktail.dart',
               *(f'{package}/{library}' for library in libraries)]
    return ('// ignore_for_file: unused_import\n'
            + ''.join(f"import 'package:{name}' as i{index};\n"
                      for index, name in enumerate(imports))
            + "void main() => i0.test('compiles', () {});\n")


def build(root, directory):
    recorded = hashes(root)
    entry = root / ENTRY
    entry.parent.mkdir(exist_ok=True)
    entry.write_text(entry_source(root), encoding='utf-8')
    try:
        subprocess.run(
            ['flutter', 'test', '--no-pub', '--no-test-assets', str(ENTRY)], cwd=root, check=True)
    finally:
        entry.unlink()
    kernel, = (root / CACHE).glob('*.dill')
    directory.mkdir(parents=True, exist_ok=True)
    shutil.copy2(kernel, directory / kernel.name)
    (directory / HASHES).write_text(json.dumps(recorded))


def use(root, directory):
    kernels = list(directory.glob('*.dill'))
    if len(kernels) != 1 or not (directory / HASHES).is_file():
        print('No compiled app to start from; compiling everything.')
        return
    recorded = json.loads((directory / HASHES).read_text())
    current = hashes(root)
    before = kernels[0].stat().st_mtime - 60
    unchanged = [name for name, value in current.items() if recorded.get(name) == value]
    summary = f'{len(unchanged)} of {len(current)} Dart files are unchanged.'
    if len(unchanged) < len(current) * MINIMUM_UNCHANGED:
        print(f'The compiled app is too old ({summary[:-1]}); compiling everything.')
        return
    for name in unchanged:
        os.utime(root / name, (before, before))
    # Untracked and ignored files too: generated code is compiled as well.
    for name in hashes(root, '--cached', '--others').keys() - set(unchanged):
        os.utime(root / name)
    (root / CACHE).mkdir(parents=True, exist_ok=True)
    shutil.move(kernels[0], root / CACHE / kernels[0].name)
    print(f'Starting from a compiled app. {summary}')


if __name__ == '__main__':
    if len(sys.argv) != 3 or sys.argv[1] not in ('build', 'use'):
        sys.exit(__doc__)
    {'build': build, 'use': use}[sys.argv[1]](ROOT, Path(sys.argv[2]).resolve())
