#!/usr/bin/env python3
"""Run a command on a clean copy of main, to compare it with this checkout.

    python3 scripts/on_main.py flutter test test/foo_test.dart
    python3 scripts/on_main.py --dir remote/monkeymux go test -run Foo .
    python3 scripts/on_main.py --dir remote/monkeymux <<'EOF'
    go test -run '^(TestFoo|TestBar)$' .
    EOF

It answers "does this fail on main too?" and "how was it before my change?"
without touching your edits, this worktree's index or the stash list, which all
worktrees of a clone share. The copy is a temporary worktree of the commit this
branch started from (`--ref` picks another) and is removed afterwards. Give
the command paths relative to the repository: an absolute one would lead back
to this checkout. This catches literal paths, but cannot predict paths built
by a script at runtime.

Without a command it runs the Bash script on standard input. Use that for
patterns and for several lines: with pyenv on Windows, `python3` is a batch file
that damages `^`, `|`, `&`, `<`, `>` and line breaks in its arguments.
"""

from __future__ import annotations

import argparse
from collections.abc import Iterator
from contextlib import contextmanager
import os
from pathlib import Path
import posixpath
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))

from flutter_test_fast import bash, get_packages, prepare_checkout  # noqa: E402


def git(*args: str, cwd: Path | None = None) -> str:
    done = subprocess.run(['git', *args], cwd=cwd, capture_output=True, text=True, encoding='utf-8')
    if done.returncode:
        raise SystemExit(f'git {" ".join(args)}: {done.stderr.strip()}')
    return done.stdout.strip()


@contextmanager
def clean_copy(ref: str | None = None) -> Iterator[Path]:
    """Yields a temporary worktree of `ref`, by default the point where HEAD left origin/main."""
    commit = git('rev-parse', '--verify', f'{ref}^{{commit}}') if ref else git('merge-base', 'HEAD', 'origin/main')
    folder = Path(tempfile.mkdtemp(prefix='monkeyssh-main-'))
    tree = folder / 'MonkeySSH'
    try:
        print(f'Checking out {commit[:12]} in {tree}', file=sys.stderr, flush=True)
        git('worktree', 'add', '--detach', str(tree), commit)
        yield tree
    finally:
        # --force: test runs leave build output behind. Only this copy is removed.
        subprocess.run(['git', 'worktree', 'remove', '--force', str(tree)], capture_output=True, check=False)
        shutil.rmtree(folder, ignore_errors=True)


def names_checkout(word: str, root: Path) -> bool:
    """Whether an argument holds an absolute path into this checkout."""
    path = root.as_posix()
    # Git Bash writes C:/x as /c/x.
    places = [path, f'/{path[0]}{path[2:]}'] if root.drive else [path]
    text = word.replace('\\', '/')
    # Look inside shell scripts and --option=/path arguments as well. Normalize
    # one path at a time so that ".." cannot consume part of another argument.
    candidates = [text]
    try:
        # Shell quoting must be decoded before normalizing Windows separators.
        candidates.extend(part.replace('\\', '/') for part in shlex.split(word))
    except ValueError:
        pass  # An incomplete quote should not suppress the literal check.
    for candidate in candidates:
        for place in places:
            if re.search(re.escape(place) + r'(?![\w.-])', candidate, re.IGNORECASE):
                return True
        for match in re.finditer(r'''(?:[a-zA-Z]:)?/[^'"|;&<>()\r\n]*''', candidate):
            path = match[0]
            if root.drive and re.match(r'^/[A-Za-z]/', path):
                path = path[1] + ':' + path[2:]
            try:
                if Path(path).is_absolute() and Path(path).resolve().is_relative_to(root):
                    return True
            except (OSError, RuntimeError, ValueError):
                pass  # Still check the spelling if the target cannot be read.
            normalized = posixpath.normpath(path)
            if any(re.match(re.escape(place) + r'(?![\w.-])', normalized, re.IGNORECASE) for place in places):
                return True
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--ref', help='commit to use instead of the one this branch started from')
    parser.add_argument('--dir', default='.', help='folder of the repository to run in')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if os.name == 'nt' and any(word == '$' or word.endswith('goto :error') for word in args.command):
        parser.error('the python3 of pyenv damaged an argument. Give the command on standard input: on_main.py <<\'EOF\'')
    words = args.command or [sys.stdin.buffer.read().decode('utf-8').strip()]
    if not words[0]:
        parser.error('name the command to run, or give a Bash script on standard input')
    root = Path(git('rev-parse', '--show-toplevel')).resolve()
    folder = (root / args.dir).resolve()
    if not folder.is_relative_to(root):
        parser.error(f'--dir {args.dir} is outside the repository')
    for word in words:
        if names_checkout(word, root):
            parser.error(f'`{word}` names a path in this checkout, not in the copy of main. Give paths relative to the repository')
    with clean_copy(args.ref) as tree:
        target = (tree / folder.relative_to(root)).resolve()
        if not target.is_relative_to(tree.resolve()):
            parser.error('the requested folder resolves outside the baseline checkout')
        if any('flutter' in word for word in words):
            prepare_checkout(tree)
        elif re.search(r'(?:^|[\s/\\])dart(?:\.exe)?\s+(?:analyze|test)\b|dart_analyze_fast\.py',
                           ' '.join(words)):
            get_packages(tree)
        print(f'Running {shlex.join(args.command) or words[0]}', file=sys.stderr, flush=True)
        if args.command:
            command = [shutil.which(words[0]) or words[0], *words[1:]]
        else:
            script = tree.parent / 'command.sh'
            script.write_bytes(f'{words[0]}\n'.replace('\r\n', '\n').encode('utf-8'))
            command = [bash(), script.as_posix()]
        return subprocess.run(command, cwd=target).returncode


if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
