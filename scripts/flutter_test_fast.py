#!/usr/bin/env python3
"""Run ``flutter test`` with less startup time on a development machine.

    python3 scripts/flutter_test_fast.py test/widget/foo_test.dart --plain-name bar

Takes the arguments of ``flutter test`` and runs the same tests in the same way.
Outside a terminal the default reporter prints only failures and the final count.
It saves time in two places:

  * ``flutter test`` starts its compiler from the kernel that the previous run
    left in ``build/test_cache``, and replaces it after every run. A small test
    can leave a much smaller kernel, and then the next large one compiles most
    of the app again. This keeps the largest kernel and puts it back.
  * On Windows, ``flutter`` is a batch file that takes about two seconds to find
    out that nothing needs updating. This checks the same stamp and starts the
    tool directly. If anything looks out of date, it runs ``flutter`` itself.

The compiler recompiles each source file that is newer than the kernel it starts
from, so a kernel that is put back keeps its original modification time.

Two runs in one checkout share that kernel: one crashes while it copies the
file, and may then hang for good. So a second run waits for the first. To test
several files at once, name them all in one run.

In a new worktree it first builds the MonkeyMux assets, which Git ignores and
without which every test run fails with "Failed to build asset bundle".
"""

from __future__ import annotations

from collections.abc import Iterator
import contextlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
from typing import BinaryIO

# A kernel this much smaller than the kept one came from a smaller test. One
# nearly as large is worth more than the kept one because it is newer.
REPLACE_RATIO = 0.9


def find_repo_root(start: Path) -> Path:
    for candidate in (start, *start.parents):
        if (candidate / 'pubspec.yaml').is_file():
            return candidate
    return start


# Settings that Flutter's launcher acts on before it starts the tool.
LAUNCHER_SETTINGS = ('FLUTTER_TOOL_ARGS', 'FLUTTER_PREBUILT_ENGINE_VERSION', 'FLUTTER_REALM')


def is_newer(path: Path, other: Path) -> bool:
    return path.stat().st_mtime_ns > other.stat().st_mtime_ns


def direct_tool_command(flutter: Path) -> list[str] | None:
    """Return the command Flutter's launcher would end up running.

    Returns None unless the built tool, the engine version and the Dart SDK are
    current by the launcher's own rules.
    """
    if any(os.environ.get(name) for name in LAUNCHER_SETTINGS):
        return None
    root = flutter.resolve().parents[1]
    tools = root / 'packages' / 'flutter_tools'
    cache = root / 'bin' / 'cache'
    internal = root / 'bin' / 'internal'
    snapshot = cache / 'flutter_tools.snapshot'
    dart = cache / 'dart-sdk' / 'bin' / ('dart.exe' if os.name == 'nt' else 'dart')
    packages = tools / '.dart_tool' / 'package_config.json'
    try:
        # The batch launcher writes quotes around the stamp, the shell one doesn't.
        stamp = (cache / 'flutter_tools.stamp').read_text().strip().strip('"')
        # Without a pinned version, the launcher works one out from Git history.
        engine = (internal / 'engine.version').read_text().strip()
        realm = cache / 'engine.realm'
        revision = subprocess.run(
            ['git', '-C', str(root), 'rev-parse', 'HEAD'],
            capture_output=True, text=True, check=True,
        ).stdout.strip()
        if (
            stamp != f'{revision}:'
            or not engine
            or (cache / 'engine.stamp').read_text().strip() != engine
            or (cache / 'engine-dart-sdk.stamp').read_text().strip() != engine
            or (realm.exists() and realm.read_text().strip())
            or not (snapshot.is_file() and dart.is_file() and packages.is_file())
            or is_newer(tools / 'pubspec.yaml', tools / 'pubspec.lock')
            or any((internal / name).exists() for name in ('bootstrap.sh', 'bootstrap.bat'))
        ):
            return None
    except (OSError, subprocess.CalledProcessError):
        return None
    return [str(dart), f'--packages={packages}', str(snapshot)]


def copy_atomically(source: Path, target: Path) -> None:
    """Copy contents and modification time; never expose a partial file.

    Raises OSError if the source changed meanwhile. Old contents with a newer
    time would hide edits from the compiler.
    """
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(f'{target.name}.{os.getpid()}.tmp')
    try:
        before = source.stat()
        shutil.copyfile(source, tmp)
        after = source.stat()
        version = (before.st_ino, before.st_size, before.st_mtime_ns)
        if (
            version != (after.st_ino, after.st_size, after.st_mtime_ns)
            or tmp.stat().st_size != before.st_size
        ):
            raise OSError(f'another test run changed {source.name}')
        os.utime(tmp, ns=(before.st_atime_ns, before.st_mtime_ns))
        os.replace(tmp, target)
    finally:
        tmp.unlink(missing_ok=True)


def keep_largest_kernels(root: Path, flutter_root: Path) -> None:
    """Put back each kernel that a smaller test replaced; remember larger ones."""
    cache = root / 'build' / 'test_cache' / 'build'
    kept_dir = root / 'build' / 'test_cache' / 'largest'
    # Files of another package or Flutter version can be older than the kernel.
    versions = (
        root / '.dart_tool' / 'package_config.json',
        flutter_root / 'bin' / 'cache' / 'flutter_tools.stamp',
    )
    for current in cache.glob('*.dill'):
        kept = kept_dir / current.name
        try:
            if kept.is_file() and any(v.is_file() and is_newer(v, kept) for v in versions):
                kept.unlink()
            if kept.is_file() and current.stat().st_size < kept.stat().st_size * REPLACE_RATIO:
                copy_atomically(kept, current)
            elif not kept.is_file() or is_newer(current, kept):
                copy_atomically(current, kept)
        except OSError as error:
            # Another `flutter test` may have the file open. Only speed is lost.
            print(f'Could not keep the test kernel: {error}', file=sys.stderr)


@contextlib.contextmanager
def only_run(root: Path) -> Iterator[None]:
    """Wait until no other run of this script tests this checkout.

    The system gives the lock back when its holder ends, however that happens.
    """
    path = root / 'build' / 'test_cache' / 'running.lock'
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open('a+b') as file:
        waiting = False
        while not try_lock(file):
            if not waiting:
                waiting = True
                print(
                    'Waiting for another test run in this checkout to end. '
                    'One run can test several files: name them all.',
                    file=sys.stderr, flush=True,
                )
            time.sleep(0.2)
        yield


def try_lock(file: BinaryIO) -> bool:
    try:
        if os.name == 'nt':
            import msvcrt

            file.seek(0)
            msvcrt.locking(file.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl

            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return False
    return True


def bash() -> str:
    """Git's own bash on Windows, where `bash` alone can mean WSL."""
    if os.name == 'nt':
        core = subprocess.run(['git', '--exec-path'], capture_output=True, text=True, check=False).stdout.strip()
        for parent in Path(core).parents:
            if (parent / 'bin' / 'bash.exe').is_file():
                return str(parent / 'bin' / 'bash.exe')
    return 'bash'


def prepare_checkout(root: Path) -> None:
    """Add what a new worktree lacks before Flutter can build it."""
    script = root / 'scripts' / 'build_monkeymux_assets.sh'
    if script.is_file() and not (root / 'assets' / 'monkeymux' / 'manifest.json').is_file():
        print('New worktree: building the MonkeyMux assets.', file=sys.stderr, flush=True)
        built = subprocess.run([bash(), 'scripts/build_monkeymux_assets.sh'], cwd=root, stdout=sys.stderr, check=False)
        if built.returncode:
            raise SystemExit(built.returncode)
    get_packages(root)


def get_packages(root: Path) -> None:
    """Run `flutter pub get` if this checkout never has."""
    if (root / 'pubspec.yaml').is_file() and not (root / '.dart_tool' / 'package_config.json').is_file():
        print('New checkout: running `flutter pub get`.', file=sys.stderr, flush=True)
        done = subprocess.run(
            [shutil.which('flutter') or 'flutter', 'pub', 'get'], cwd=root, capture_output=True, text=True,
            encoding='utf-8', errors='replace', check=False,
        )
        if done.returncode:
            print(done.stdout + done.stderr, file=sys.stderr)
            raise SystemExit(done.returncode)


def reporter_arguments(argv: list[str]) -> list[str]:
    """Print only failures, so that nobody has to cut the output with a pipe."""
    chosen = any(a in ('--reporter', '--machine', '-h', '--help') or a.startswith(('--reporter=', '-r')) for a in argv)
    return [] if chosen or sys.stdout.isatty() else ['--reporter=failures-only']


def main(argv: list[str]) -> int:
    flutter = shutil.which('flutter')
    if flutter is None:
        print('Could not locate `flutter` on PATH', file=sys.stderr)
        return 127
    root = find_repo_root(Path.cwd())
    flutter_root = Path(flutter).resolve().parents[1]
    command = direct_tool_command(Path(flutter)) or [flutter]
    command += ['test', *reporter_arguments(argv)]
    env = {**os.environ, 'FLUTTER_ROOT': str(flutter_root)}
    if '-h' in argv or '--help' in argv:
        return subprocess.run([*command, *argv], env=env).returncode
    with only_run(root):
        if '--no-test-assets' in argv:
            get_packages(root)
        else:
            prepare_checkout(root)
        sys.stdout.flush()
        try:
            return subprocess.run([*command, *argv], env=env).returncode
        finally:
            keep_largest_kernels(root, flutter_root)


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
