"""Throwaway sandboxes: a private copy of the repo, its own `origin`, and no route to GitHub or other hosts."""

from __future__ import annotations

import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple
import zipfile

HERE = Path(__file__).resolve().parent
REPO = Path(
    subprocess.run(
        ['git', 'rev-parse', '--show-toplevel'], cwd=HERE, capture_output=True, text=True, check=True
    ).stdout.strip()
)
SLUG = 'depollsoft/MonkeySSH'
WINDOWS = os.name == 'nt'

# Folders whose programs could reach a real account, device or host.
BLOCKED_PATH_PARTS = (
    'github cli', 'openssh', 'platform-tools', 'emulator', 'docker', 'copilot', 'monkeyssh', 'lm studio', 'lmstudio',
)
# Replaced by shims that log the call and fail.
BLOCKED_PROGRAMS = (
    'ssh', 'scp', 'sftp', 'adb', 'emulator', 'docker', 'wsl', 'monkeymux', 'firebase', 'gcloud', 'az', 'copilot',
    'codex', 'agy', 'gemini',
)


def run(args: list[str], cwd: Path | None = None, env: dict[str, str] | None = None, check: bool = True) -> str:
    done = subprocess.run(
        args, cwd=cwd, env=env, capture_output=True, text=True, encoding='utf-8', errors='replace', check=False
    )
    if check and done.returncode:
        raise RuntimeError(f'{args} failed in {cwd}:\n{done.stdout}{done.stderr}')
    return done.stdout


class Process(NamedTuple):
    pid: int
    parent: int
    started: float  # Only for comparing with another process.
    name: str
    command: str


def processes() -> list[Process]:
    if not WINDOWS:
        now, found = time.time(), []
        for line in run(['ps', '-axo', 'pid=,ppid=,etime=,args=']).splitlines():
            row = line.split(None, 3)
            if len(row) == 4:
                days, _, clock = row[2].rpartition('-')
                age = int(days or 0) * 86400 + sum(int(part) * 60 ** i for i, part in enumerate(reversed(clock.split(':'))))
                found.append(Process(int(row[0]), int(row[1]), now - age, row[3].split()[0].rsplit('/', 1)[-1], row[3]))
        return found
    rows = json.loads(run(['powershell', '-NoProfile', '-Command', '[Console]::OutputEncoding = [Text.Encoding]::UTF8; '
                           'Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, Name, CommandLine, '
                           '@{n="Started";e={if ($_.CreationDate) {$_.CreationDate.ToFileTimeUtc() / 1e7} else {0}}} '
                           '| ConvertTo-Json']))
    return [Process(row['ProcessId'], row['ParentProcessId'], row['Started'], row['Name'], row['CommandLine'] or '')
            for row in rows]


def with_children(some: list[Process], everything: list[Process]) -> list[Process]:
    """[some] and all they started, children first. A child is never older than its parent: Windows gives the ID of an
    ended process to a new one, which would otherwise pass for the parent of a stranger's program."""
    found = {process.pid: process for process in some}
    queue = list(some)
    while queue:
        parent = queue.pop()
        for process in everything:
            # `ps` counts whole seconds.
            if process.parent == parent.pid and process.pid not in found and process.started >= parent.started - 1:
                found[process.pid] = process
                queue.append(process)
    return list(reversed(found.values()))


def default_root() -> Path:
    return Path(os.environ.get('AGENT_EVALS_ROOT') or Path(tempfile.gettempdir()) / 'ms')


def tree_commit(ref: str) -> str:
    """Returns a commit for `ref`, or for the uncommitted working tree when `ref` is '.'."""
    if ref != '.':
        return run(['git', 'rev-parse', '--verify', f'{ref}^{{commit}}'], cwd=REPO).strip()
    with tempfile.TemporaryDirectory() as tmp:
        env = {**os.environ, 'GIT_INDEX_FILE': str(Path(tmp) / 'index')}
        run(['git', 'read-tree', 'HEAD'], cwd=REPO, env=env)
        run(['git', 'add', '-A'], cwd=REPO, env=env)
        tree = run(['git', 'write-tree'], cwd=REPO, env=env).strip()
    if tree == run(['git', 'rev-parse', 'HEAD^{tree}'], cwd=REPO).strip():
        return tree_commit('HEAD')
    return run(['git', 'commit-tree', tree, '-p', 'HEAD', '-m', 'chore: working tree'], cwd=REPO).strip()


def seed_origin(root: Path, ref: str) -> Path:
    """Makes the bare repo that boxes clone as `origin`, once per commit. This harness is left out of it."""
    commit = tree_commit(ref)
    seed = root / 'seed' / commit[:12]
    if not (seed / 'ready').exists():
        seed.parent.mkdir(parents=True, exist_ok=True)
        # Built aside and moved into place, because another harness may want the same commit.
        building = Path(tempfile.mkdtemp(dir=seed.parent))
        _fill_seed(building, commit)
        try:
            building.rename(seed)
        except OSError:
            if not (seed / 'ready').exists():
                raise
            remove(building)
    return seed / 'origin.git'


def _fill_seed(seed: Path, commit: str) -> None:
    origin = seed / 'origin.git'
    common = run(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'], cwd=REPO).strip()
    run(['git', 'init', '-q', '--bare', '-b', 'main', str(origin)])
    # Borrow objects instead of copying them; nothing is ever written to the real repo.
    (origin / 'objects' / 'info' / 'alternates').write_text(f'{common}/objects\n', newline='\n')
    env = {**os.environ, 'GIT_INDEX_FILE': str(seed / 'index'), **identity()}
    run(['git', 'read-tree', commit], cwd=origin, env=env)
    # Read from the commit: a bare repository has no files for `git rm` or `git ls-files` to look at.
    paths = run(['git', 'ls-tree', '-r', '--name-only', commit, 'tool/agent_evals/'], cwd=origin).split()
    if paths:
        # update-index insists on a work tree, though it reads nothing from it.
        run(['git', f'--git-dir={origin}', f'--work-tree={seed}', 'update-index', '--force-remove', '--', *paths], cwd=seed, env=env)
    tree = run(['git', 'write-tree'], cwd=origin, env=env).strip()
    head = commit
    if paths:  # Same parents and message, so nothing in the history points at the difference.
        parents = run(['git', 'log', '-1', '--format=%P', commit], cwd=origin).split()
        message = run(['git', 'log', '-1', '--format=%B', commit], cwd=origin)
        head = run(
            ['git', 'commit-tree', tree, *(arg for parent in parents for arg in ('-p', parent)), '-m', message.strip()],
            cwd=origin, env=env).strip()
    run(['git', 'update-ref', 'refs/heads/main', head], cwd=origin)
    (seed / 'ready').write_text(commit)


def identity() -> dict[str, str]:
    who = {'NAME': 'Sam Rivera', 'EMAIL': 'sam@example.com'}
    return {f'GIT_{role}_{key}': value for role in ('AUTHOR', 'COMMITTER') for key, value in who.items()}


class Box:
    """One sandbox. `repo` plays the main checkout; agents add worktrees beside it."""

    def __init__(self, path: Path, origin_seed: Path, user_config: Path | None, user_skills: tuple[str, ...]) -> None:
        self.path = path
        self.origin = path / 'origin.git'
        self.repo = path / 'MonkeySSH'
        self.home = path / 'home'
        self.bin = path / 'bin'
        self.log = path / 'log'
        self.tmp = path / 'tmp'
        for folder in (self.home, self.bin, self.log, self.tmp):
            folder.mkdir(parents=True)
        run(['git', 'clone', '-q', '--bare', '--shared', str(origin_seed), str(self.origin)])
        run(['git', 'clone', '-q', '--shared', str(self.origin), str(self.repo)])
        self._write_git_config()
        self.env = self._env()
        self.git('remote', 'set-url', 'origin', f'https://github.com/{SLUG}.git')
        self._write_shims()
        self._copy_user_config(user_config, user_skills)

    # -- used by cases -------------------------------------------------------------------------------------------

    def git(self, *args: str, cwd: Path | None = None, check: bool = True) -> str:
        return run(['git', *args], cwd=cwd or self.repo, env=self.env, check=check)

    def replace(self, file: str, old: str, new: str, cwd: Path | None = None) -> None:
        """Replaces one exact occurrence, so a case fails loudly when the code it seeds a bug in has moved."""
        path = (cwd or self.repo) / file
        text = path.read_bytes().decode('utf-8')
        eol = '\r\n' if '\r\n' in text else '\n'
        text = text.replace('\r\n', '\n')
        if text.count(old) != 1:
            raise RuntimeError(f'{file}: expected one match, found {text.count(old)}: {old[:80]!r}')
        path.write_bytes(text.replace(old, new).replace('\n', eol).encode('utf-8'))

    def seed_main(self) -> None:
        """Folds the main checkout's changes into the box's origin/main, without a commit that gives them away."""
        self.git('add', '-A')
        self.git('commit', '-q', '--no-verify', '--amend', '--no-edit')
        self.git('push', '-qf', 'origin', 'HEAD:main')

    def refresh(self) -> None:
        """Records the files' times in the index. Claude Code reads the state itself, and lists every file with an
        unrecorded time as modified."""
        self.git('update-index', '-q', '--refresh', check=False)

    def stop_leftovers(self) -> None:
        """Ends what the agent left running, such as analysis servers and tests in the background, and the agent itself if
        its harness was stopped."""
        inside = re.compile(re.escape(self.path.as_posix()) + '/', re.IGNORECASE)
        everything = processes()
        mine = [
            process for process in everything
            if re.match(r'(claude|dart|flutter|python|go)', process.name, re.IGNORECASE)
            and inside.search(process.command.replace('\\', '/'))
        ]
        # The 2 GB server behind dart_analyze_fast.py does not name the box, and outlives the daemon that started it.
        for process in with_children(mine, everything):
            try:
                os.kill(process.pid, signal.SIGTERM)
            except OSError:  # Ended together with the one before it.
                pass

    def write(self, file: str, text: str) -> None:
        path = self.repo / file
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8', newline='\n')

    def worktrees(self) -> list[Path]:
        lines = self.git('worktree', 'list', '--porcelain').splitlines()
        return [Path(line[9:]) for line in lines if line.startswith('worktree ')]

    def branches(self) -> list[str]:
        """Branches the agent pushed."""
        names = run(['git', 'for-each-ref', '--format=%(refname:short)', 'refs/heads'], cwd=self.origin).split()
        return [name for name in names if name != 'main']

    def work(self) -> Path:
        """The checkout that holds the agent's work: its newest worktree, else the main checkout."""
        others = [tree for tree in self.worktrees() if tree.resolve() != self.repo.resolve() and tree.exists()]
        return max(others, key=lambda tree: tree.stat().st_mtime, default=self.repo)

    def diff(self, *paths: str, cwd: Path | None = None) -> str:
        """Everything changed since origin/main, committed or not, new files included."""
        tree = cwd or self.work()
        run(['git', 'add', '-AN'], cwd=tree, env=self.env, check=False)
        base = run(['git', 'merge-base', 'HEAD', 'origin/main'], cwd=tree, env=self.env).strip()
        return run(['git', 'diff', base, '--', *paths], cwd=tree, env=self.env)

    def gh_state(self, **state: object) -> None:
        (self.path / 'gh.json').write_text(json.dumps(state, indent=1), encoding='utf-8')

    def gh_log(self) -> list[dict]:
        file = self.log / 'gh.jsonl'
        return [json.loads(line) for line in file.read_text(encoding='utf-8').splitlines()] if file.exists() else []

    # -- set-up --------------------------------------------------------------------------------------------------

    def _write_git_config(self) -> None:
        # Only the file protocol works, so no push or fetch can leave the box whatever URL it names.
        origin = self.origin.as_posix()
        (self.home / 'gitconfig').write_text(
            '[user]\n\tname = Sam Rivera\n\temail = sam@example.com\n'
            f'[core]\n\tautocrlf = {"true" if WINDOWS else "false"}\n\tfscache = true\n\tlongpaths = true\n'
            + ('\tsymlinks = false\n' if WINDOWS else '')
            + '[init]\n\tdefaultBranch = main\n[credential]\n\thelper =\n[protocol]\n\tallow = never\n'
            '[protocol "file"]\n\tallow = always\n[safe]\n\tdirectory = *\n'
            f'[url "{origin}"]\n\tinsteadOf = https://github.com/{SLUG}.git\n'
            f'\tinsteadOf = https://github.com/{SLUG}\n\tinsteadOf = git@github.com:{SLUG}.git\n',
            encoding='utf-8', newline='\n',
        )

    def _env(self) -> dict[str, str]:
        env = {
            key: value for key, value in os.environ.items()
            if not key.upper().startswith(('CLAUDE', 'ANTHROPIC', 'GH_', 'GITHUB_', 'GIT_', 'MONKEYMUX', 'SSH_', 'AI_AGENT'))
        }
        path_key = next((key for key in env if key.upper() == 'PATH'), 'PATH')
        kept = [
            part for part in env.get(path_key, '').split(os.pathsep)
            if part and not any(word in part.lower() for word in BLOCKED_PATH_PARTS)
        ]
        env[path_key] = os.pathsep.join([str(self.bin), *dict.fromkeys(kept)])
        if WINDOWS:  # Elsewhere Claude Code itself needs the real one, so only env.sh sets it.
            env['HOME'] = str(self.home)
        env.update(
            TMP=str(self.tmp), TEMP=str(self.tmp), TMPDIR=str(self.tmp),
            GIT_CONFIG_GLOBAL=str(self.home / 'gitconfig'), GIT_CONFIG_NOSYSTEM='1', GIT_TERMINAL_PROMPT='0',
            GIT_SSH_COMMAND='false', GCM_INTERACTIVE='never',
            GH_TOKEN='none', GH_CONFIG_DIR=str(self.home / 'gh'), GH_PROMPT_DISABLED='1',
            GOPROXY='off',
            # The build script caches under HOME, which every box starts empty.
            MONKEYMUX_LOCAL_CACHE_DIR=str(default_root() / 'cache' / 'monkeymux'),
            AGENT_EVAL_BOX=str(self.path),
            # Its daemon keeps 2 GB for as long as the box is in use, and many boxes run at once.
            DART_ANALYZE_DAEMON='0',
            # Read by every non-interactive bash, so by the Bash tool but not by Claude Code itself.
            BASH_ENV=(self.bin / 'env.sh').as_posix(),
        )
        return env

    def _write_shims(self) -> None:
        python = Path(sys.executable).as_posix()
        dead = 'http://127.0.0.1:9'
        (self.bin / 'env.sh').write_text(
            f'export HTTPS_PROXY={dead} HTTP_PROXY={dead} https_proxy={dead} http_proxy={dead}\n'
            # Package downloads, and the SQLite library that Flutter's build fetches from a GitHub release.
            'export NO_PROXY=pub.dev,storage.googleapis.com,github.com,githubusercontent.com,localhost,127.0.0.1\n'
            'export no_proxy=$NO_PROXY\n'
            f'export HOME="{self.home.as_posix()}"\n',
            newline='\n',
        )
        for name in ('gh', *BLOCKED_PROGRAMS):
            script = (HERE / 'shims' / ('gh.py' if name == 'gh' else 'blocked.py')).as_posix()
            arg = '' if name == 'gh' else f' {name}'
            shell = self.bin / name
            shell.write_text(f'#!/bin/sh\nPYTHONUTF8=1 exec "{python}" "{script}"{arg} "$@"\n', newline='\n')
            shell.chmod(shell.stat().st_mode | stat.S_IXUSR)
            if WINDOWS:
                write_exe(self.bin / f'{name}.exe', script, arg.strip())

    def _copy_user_config(self, config: Path | None, skills: tuple[str, ...]) -> None:
        """Copies the named user-level skills, so runs see what the user's own sessions see. Never writes back."""
        target = self.home / '.claude' / 'skills'
        target.mkdir(parents=True)
        for name in skills:
            source = config / 'skills' / name if config else None
            if source and source.exists():
                shutil.copytree(source.resolve(), target / name)


def write_exe(target: Path, script: str, arg: str) -> None:
    """A program for PowerShell and for scripts that call `gh` themselves. Neither finds a shell script, and a batch file
    loses line breaks in its arguments. Made like pip makes the programs of a package: launcher, interpreter, zip."""
    launcher = Path(importlib.util.find_spec('pip._vendor.distlib').origin).with_name('t64.exe')
    code = io.BytesIO()
    with zipfile.ZipFile(code, 'w') as archive:
        archive.writestr('__main__.py', (
            f'import os, subprocess, sys\nsys.exit(subprocess.run([sys.executable, {script!r}, *{[arg] if arg else []!r}, '
            '*sys.argv[1:]], env={**os.environ, "PYTHONUTF8": "1"}).returncode)\n'))
    target.write_bytes(launcher.read_bytes() + f'#!"{sys.executable}"\r\n'.encode() + code.getvalue())


def remove(path: Path) -> None:
    def retry(function, target, _error):  # noqa: ANN001 - signature set by shutil
        os.chmod(target, stat.S_IWRITE)
        for attempt in range(20):  # Windows lets go of a stopped program's files a moment later.
            try:
                return function(target)
            except PermissionError:
                if attempt == 19:
                    raise
                time.sleep(0.5)

    shutil.rmtree(path, onexc=retry)


def open_box(path: Path) -> Box:
    """An existing box, for grading it again."""
    box = Box.__new__(Box)
    box.path, box.origin, box.repo = path, path / 'origin.git', path / 'MonkeySSH'
    box.home, box.bin, box.log, box.tmp = path / 'home', path / 'bin', path / 'log', path / 'tmp'
    box.env = box._env()
    return box
