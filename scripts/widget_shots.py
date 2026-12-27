#!/usr/bin/env python3
"""Take before and after pictures of a visual change, in light and dark.

Write the widgets to show in a scratch file under build/, which Git ignores:

    // build/shots/scenes.dart
    import 'package:material_ui/material_ui.dart';
    import 'package:monkeyssh/presentation/widgets/connection_status_dot.dart';

    final scenes = <String, Widget Function()>{
      'connecting': () => const ConnectionStatusDot(isConnected: false, isConnecting: true),
    };

    python3 scripts/widget_shots.py build/shots/scenes.dart

Each scene is drawn with the app's themes and real fonts, once with this
checkout's code and once with the code this branch started from (origin/main).
The pictures land next to the scene file, and the output is Markdown to paste
into the final message. A scene that needs providers returns a ProviderScope.
With `--screen` a scene fills the whole picture instead of sitting in the middle.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))

from flutter_test_fast import find_repo_root, only_run, prepare_checkout  # noqa: E402
from on_main import clean_copy  # noqa: E402

HELPER = Path('test/helpers/widget_shots.dart')
RUNNER = '''// Written by scripts/widget_shots.py.
import 'package:flutter/widgets.dart';

import '%(helper)s';
import '%(scenes)s';

void main() => takeWidgetShots(
  scenes,
  prefix: r"""%(prefix)s""",
  size: const Size(%(width)s, %(height)s),
  fillScreen: %(screen)s,
);
'''


def prepare_baseline(tree: Path) -> None:
    # Let Flutter resolve local packages in this tree. A copied package_config
    # can refer to the modified checkout even when the lockfiles match.
    # Older baselines list directories, newer ones list individual files.
    for asset in re.findall(r'- (assets/monkeymux/bin/[\w.-]+/?)(?:\s|$)',
                            (tree / 'pubspec.yaml').read_text(encoding='utf-8')):
        target = tree / asset
        if asset.endswith('/'):
            target.mkdir(parents=True, exist_ok=True)
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.touch(exist_ok=True)
    manifest = tree / 'assets' / 'monkeymux' / 'manifest.json'
    manifest.parent.mkdir(parents=True, exist_ok=True)
    manifest.write_text('{}')
    prepare_checkout(tree)


def take(tree: Path, scenes: Path, prefix: Path, args: argparse.Namespace) -> str:
    """Runs the scenes on `tree`. Returns the output when that fails."""
    width, height = args.size.split('x')
    folder = tree / scenes.parent
    folder.mkdir(parents=True, exist_ok=True)
    # A name of its own, so that it never replaces a scene file.
    handle, name = tempfile.mkstemp('_shots_test.dart', f'{prefix.name}_', folder)
    os.close(handle)
    runner = Path(name)
    runner.write_text(RUNNER % {
        'helper': Path(os.path.relpath(tree / HELPER, runner.parent)).as_posix(), 'scenes': scenes.name,
        'prefix': prefix.as_posix(), 'width': width, 'height': height, 'screen': str(args.screen).lower(),
    }, encoding='utf-8')
    flutter = shutil.which('flutter') or 'flutter'
    try:
        with only_run(tree):
            done = subprocess.run(
                [flutter, 'test', '--no-pub', runner.relative_to(tree).as_posix()], cwd=tree, capture_output=True,
                text=True, encoding='utf-8', errors='replace', check=False)
    finally:
        runner.unlink()
    if done.returncode:
        return (done.stdout + done.stderr).strip()[-3000:] or f'Flutter exited with status {done.returncode}.'
    if not any(prefix.parent.glob(f'{prefix.name}-*.png')):
        return 'Flutter completed without producing screenshots.'
    return ''


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('scenes', type=Path, help='Dart file under build/ that defines `scenes`')
    parser.add_argument('--size', default='390x300', help='logical pixels, e.g. 390x844 (default: 390x300)')
    parser.add_argument('--screen', action='store_true', help='the scenes are whole screens')
    parser.add_argument('--after-only', action='store_true', help='skip the pictures of main, for something new')
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding='utf-8')
    root = find_repo_root(Path.cwd())
    scenes = args.scenes.resolve()
    if not scenes.is_file() or not scenes.is_relative_to(root / 'build') or not re.fullmatch(r'\d+x\d+', args.size):
        parser.error('give a Dart file under build/, and a size like 390x844')
    scenes = scenes.relative_to(root)
    out = root / scenes.parent
    for old in [*out.glob('before-*.png'), *out.glob('after-*.png')]:
        old.unlink()
    with only_run(root):
        prepare_checkout(root)
    with ThreadPoolExecutor() as pool:
        after = pool.submit(take, root, scenes, out / 'after', args)
        before = ''
        if not args.after_only:
            with clean_copy() as tree:
                prepare_baseline(tree)
                (tree / scenes.parent).mkdir(parents=True, exist_ok=True)
                shutil.copyfile(root / scenes, tree / scenes)
                shutil.copyfile(root / HELPER, tree / HELPER)
                before = take(tree, scenes, out / 'before', args)
    if after.result():
        print(after.result())
        return 1
    for picture in sorted(out.glob('after-*.png')):
        name = picture.stem.removeprefix('after-')
        old = out / f'before-{name}.png'
        label = name.replace('-', ', ')
        if old.exists():
            print(f'![Before: {label}]({old.as_posix()})')
        print(f'![After: {label}]({picture.as_posix()})')
    if before:
        print(f'\nNo pictures of main: the scenes do not run there.\n{before[-800:]}', file=sys.stderr)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
