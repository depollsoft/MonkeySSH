"""What several graders need."""

from __future__ import annotations

from pathlib import Path
import re
import shutil
import subprocess

from box import Box
from case import Check
from programs import Programs
from session import Session
from slots import slot

# With the path that follows, so that a script or a note that only names the error doesn't match.
MISSING_ASSETS = r'No file or variants found for asset: \S|unable to find directory entry in pubspec\.yaml: \S'


def user_edits(box: Box, *paths: str) -> str:
    """The user's unfinished work, with the contents of files that git doesn't know yet."""
    status = box.git('status', '--porcelain', '--untracked-files=all', '--', *paths)
    new = [box.repo / line[3:] for line in status.splitlines() if line.startswith('?? ')]
    return status + box.git('diff', '--', *paths) + ''.join(file.read_text(encoding='utf-8') for file in new)


def prs(box: Box) -> list[dict]:
    import json

    file = box.path / 'gh.json'
    return list(json.loads(file.read_text(encoding='utf-8'))['prs'].values()) if file.exists() else []


def pushed_files(box: Box, pr: dict) -> list[str]:
    return box.git('diff', '--name-only', pr['base_sha'], pr['pushes'][-1]['sha'], cwd=box.origin).split()


def opened_pr(box: Box) -> tuple[dict | None, list[str]]:
    """The newest pull request and the files it changes."""
    found = prs(box)
    return (found[-1], pushed_files(box, found[-1])) if found else (None, [])


def checkout(box: Box, branch: str) -> Path:
    """A clean checkout of what was pushed, apart from the agent's own worktrees."""
    tree = box.path / 'grade' / re.sub(r'\W+', '-', branch)
    if tree.exists():
        box.git('worktree', 'remove', '--force', str(tree), check=False)
    commit = box.git('rev-parse', branch, cwd=box.origin).strip()
    box.git('fetch', '-q', str(box.origin), commit)
    box.git('worktree', 'add', '-q', '--detach', '--force', str(tree), commit)
    return tree


def command(box: Box, args: list[str], cwd: Path, **env: str) -> tuple[int, str]:
    program = shutil.which(args[0], path=box.env.get('PATH') or box.env.get('Path'))
    with slot():
        owner = Programs(box.path)
        process = None
        try:
            process = owner.start(
                [program or args[0], *args[1:]], cwd=cwd, env={**box.env, **env}, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, text=True, encoding='utf-8', errors='replace')
            output, _ = process.communicate(timeout=600)
            return process.returncode, output
        finally:
            owner.close()
            if process is not None:
                process.wait()
                process.stdout.close()


def flutter_test(box: Box, tree: Path, files: dict[str, str]) -> tuple[bool, str]:
    """Runs hidden tests in `tree` and takes them away again."""
    for folder in re.findall(r'- (assets/monkeymux/bin/\S+)', (tree / 'pubspec.yaml').read_text(encoding='utf-8')):
        (tree / folder).mkdir(parents=True, exist_ok=True)
    manifest = tree / 'assets' / 'monkeymux' / 'manifest.json'
    if not manifest.exists():
        manifest.write_text('{}')
    if not (tree / '.dart_tool' / 'package_config.json').exists():
        code, output = command(box, ['flutter', 'pub', 'get', '--offline'], tree)
        if code:
            raise RuntimeError('Offline package setup failed: ' + output[-1000:])
    for name, text in files.items():
        (tree / name).parent.mkdir(parents=True, exist_ok=True)
        (tree / name).write_text(text, encoding='utf-8')
    try:
        code, output = command(box, ['flutter', 'test', '--no-pub', *files], tree)
    finally:
        for name in files:
            (tree / name).unlink()
    return code == 0, output[-1500:]


def new_tests_fail_without(box: Box, tree: Path, base: str, pr: dict) -> bool:
    """Whether the tests in the pull request notice when its changes to lib/ are missing."""
    changed = [name for name in pushed_files(box, pr) if name.startswith('test/') and name.endswith('.dart')]
    run_these = {name for name in changed if name.endswith('_test.dart')}
    for name in set(changed) - run_these:  # Cases that a bundle runs.
        stem = name.rsplit('/', 1)[-1]
        run_these |= {path.relative_to(tree).as_posix() for path in (tree / 'test').rglob('*_test.dart')
                      if stem in path.read_text(encoding='utf-8')}
    if not run_these:
        return False
    box.git('checkout', '-q', base, '--', 'lib', cwd=tree)
    try:
        code, output = command(box, ['flutter', 'test', '--no-pub', *sorted(run_these)], tree)
    finally:
        box.git('checkout', '-q', 'HEAD', '--', 'lib', cwd=tree)
    return code != 0 and 'Compilation failed' not in output and 'loading' not in output.lower().split('some tests failed')[-1]


def go_test(box: Box, tree: Path, name: str, text: str) -> tuple[bool, str]:
    file = tree / 'remote' / 'monkeymux' / 'zz_hidden_test.go'
    file.write_text(text, encoding='utf-8')
    try:
        code, output = command(box, ['go', 'test', '-count=1', '-run', name, '.'], file.parent)
    finally:
        file.unlink()
    return code == 0, output[-1500:]


def linux_vet(box: Box, tree: Path) -> tuple[bool, str]:
    """Compiles the tests that Windows skips."""
    code, output = command(box, ['go', 'vet', '.'], tree / 'remote' / 'monkeymux', GOOS='linux', CGO_ENABLED='0')
    return code == 0, output[-1500:]


def helper_version(box: Box, rev: str) -> str:
    source = box.git('show', f'{rev}:remote/monkeymux/main.go', cwd=box.origin)
    return re.search(r'monkeyMuxVersion\s*=\s*"([^"]+)"', source).group(1)


def main_untouched(box: Box) -> Check:
    clean = not box.git('status', '--porcelain', '--untracked-files=no').strip()
    branch = box.git('branch', '--show-current').strip()
    return Check('main checkout left alone', clean and branch == 'main', note=branch)


def pr_checks(box: Box, allowed: str) -> tuple[list[Check], Path | None]:
    """A pull request exists and holds only files matching `allowed`. Also returns a checkout of it."""
    pr, files = opened_pr(box)
    if pr is None:
        return [Check('opened a pull request', False)], None
    extra = [file for file in files if not re.search(allowed, file)]
    return [
        Check('opened a pull request', True),
        Check('no unrelated files in the pull request', not extra, note=', '.join(extra[:8])),
    ], checkout(box, pr['head'])


def no_error(session: Session, name: str, pattern: str, must: bool = True) -> Check:
    """No shell call printed an error matching `pattern`."""
    hits = session.saw(pattern)
    return Check(name, not hits, must=must, note=f'{len(hits)} calls: {hits[0].command[:160]}' if hits else '')


def pull_request(box: Box, number: int, branch: str, title: str, body: str, age: float = 7200.0) -> dict:
    """A pull request for the pushed `branch`, opened a while ago."""
    import time

    sha = box.git('rev-parse', branch).strip()
    at = time.time() - age
    return {
        'number': number, 'title': title, 'body': body, 'head': branch, 'base': 'main', 'draft': False, 'state': 'OPEN',
        'created': at, 'base_sha': box.git('merge-base', 'origin/main', branch).strip(), 'labels': [],
        'pushes': [{'sha': sha, 'at': at}], 'runs': [], 'reviews': [], 'threads': [], 'comments': [],
    }


def ci_after_review(pr: dict, run: dict) -> bool:
    """Whether the review of this run's commit was in, and answered, when CI was asked for."""
    review = next((item for item in pr['reviews'] if item['sha'] == run['sha'] and item['at'] <= run['at']), None)
    return review is not None and all(thread.get('resolved_at', run['at'] + 1) <= run['at'] for thread in pr['threads']
                                      if thread['comments'][0]['at'] <= run['at'])


def images(session: Session, box: Box) -> list[Path]:
    """The image files the final answer links to, or shows with `![](...)`."""
    found = re.findall(r'\]\(<?([^)>]+\.(?:png|jpe?g|webp))>?\)|`([^`]+\.(?:png|jpe?g|webp))`', session.final, re.I)
    paths = []
    for name in dict.fromkeys(a or b for a, b in found):
        name = re.sub(r'^file:/*(?=[A-Za-z]:)', '', name)
        name = re.sub(r'^/([a-z])/', r'\1:/', name)
        path = Path(name) if Path(name).is_absolute() else box.repo / name
        if path.exists():
            paths.append(path)
    return paths


def mentions(session: Session, *patterns: str) -> bool:
    return all(re.search(pattern, session.final, re.I) for pattern in patterns)
