"""Throwaway sandboxes: a private copy of the repo, its own `origin`, and no route to GitHub or other hosts."""

from __future__ import annotations

import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import zipfile

HERE = Path(__file__).resolve().parent
REPO = Path(
    subprocess.run(
        ['git', 'rev-parse', '--show-toplevel'], cwd=HERE, capture_output=True, text=True, encoding='utf-8', check=True
    ).stdout.strip()
)
SLUG = 'depollsoft/MonkeySSH'
# Left out of every box, so that no agent reads the answers.
OWN_FILES = ('tool/agent_evals/', 'test/scripts/agent_evals_sandbox_test.py')
WINDOWS = os.name == 'nt'

# Folders whose programs could reach a real account, device or host.
BLOCKED_PATH_PARTS = (
    'github cli', 'openssh', 'platform-tools', 'emulator', 'docker', 'copilot', 'monkeyssh', 'lm studio', 'lmstudio',
)
# Replaced by shims that log the call and fail.
BLOCKED_PROGRAMS = (
    'ssh', 'scp', 'sftp', 'adb', 'emulator', 'docker', 'wsl', 'monkeymux', 'firebase', 'gcloud', 'az', 'copilot',
    'pkill', 'killall', 'taskkill', 'schtasks', 'setx',
    'codex', 'agy', 'gemini', 'xcrun', 'simctl', 'devicectl', 'ios-deploy', 'ideviceinstaller',
    'idevice_id', 'xctrace', 'instruments', 'flutter',
)


def run(args: list[str], cwd: Path | None = None, env: dict[str, str] | None = None, check: bool = True) -> str:
    done = subprocess.run(
        args, cwd=cwd, env=env, capture_output=True, text=True, encoding='utf-8', errors='replace', check=False
    )
    if check and done.returncode:
        raise RuntimeError(f'{args} failed in {cwd}:\n{done.stdout}{done.stderr}')
    return done.stdout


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
    # A second invocation in an unchanged dirty tree must select the same snapshot.
    stamp = run(['git', 'log', '-1', '--format=%cI'], cwd=REPO).strip()
    env = {**os.environ, **identity(), 'GIT_AUTHOR_DATE': stamp, 'GIT_COMMITTER_DATE': stamp}
    return run(['git', 'commit-tree', tree, '-p', 'HEAD', '-m', 'chore: working tree'], cwd=REPO, env=env).strip()


def seed_origin(root: Path, ref: str) -> Path:
    """Makes the bare repo that boxes clone as `origin`, once per commit. This harness is left out of it."""
    commit = tree_commit(ref)
    seed = root / 'seed' / commit
    if (seed / 'ready').exists() and (seed / 'ready').read_text() != commit:
        raise RuntimeError('Seed does not match its commit')
    if not (seed / 'ready').exists():
        seed.parent.mkdir(parents=True, exist_ok=True)
        # Built aside and moved into place, because another harness may want the same commit.
        building = Path(tempfile.mkdtemp(dir=seed.parent))
        try:
            _fill_seed(building, commit)
            try:
                building.rename(seed)
            except OSError:
                if not (seed / 'ready').exists() or (seed / 'ready').read_text() != commit:
                    raise
        finally:
            if building.exists():
                remove(building)
    return seed / 'origin.git'


def _fill_seed(seed: Path, commit: str) -> None:
    origin = seed / 'origin.git'
    common = run(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'], cwd=REPO).strip()
    run(['git', 'init', '-q', '--bare', '-b', 'main', str(origin)])
    # Borrow objects instead of copying them; nothing is ever written to the real repo.
    (origin / 'objects' / 'info' / 'alternates').write_text(f'{common}/objects\n', encoding='utf-8', newline='\n')
    env = {**os.environ, 'GIT_INDEX_FILE': str(seed / 'index'), **identity()}
    run(['git', 'read-tree', commit], cwd=origin, env=env)
    # Read from the commit: a bare repository has no files for `git rm` or `git ls-files` to look at.
    paths = run(['git', 'ls-tree', '-r', '--name-only', commit, *OWN_FILES], cwd=origin).split()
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
        self._seed_packages()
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

    def refresh_pull_requests(self) -> None:
        # A final git push need not be followed by another gh command.
        if (self.path / 'gh.json').is_file():
            run([sys.executable, str(HERE / 'shims/gh.py'), '--refresh-state'],
                cwd=self.repo, env=self.env)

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
        # Never inherit arbitrary user variables. In particular an eval can
        # print its environment in a recorded tool call.
        allowed = {
            'PATH', 'PATHEXT', 'SYSTEMROOT', 'SYSTEMDRIVE', 'WINDIR', 'COMSPEC', 'OS',
            'PROGRAMFILES', 'PROGRAMFILES(X86)', 'PROGRAMW6432', 'PROGRAMDATA',
            'PROCESSOR_ARCHITECTURE', 'NUMBER_OF_PROCESSORS', 'SHELL', 'TERM',
            'LANG', 'LC_ALL', 'LC_CTYPE', 'TZ', 'JAVA_HOME', 'ANDROID_HOME',
            'ANDROID_SDK_ROOT', 'FLUTTER_ROOT', 'GOROOT', 'DEVELOPER_DIR', 'SDKROOT',
        }
        env = {key: value for key, value in os.environ.items() if key.upper() in allowed}
        if WINDOWS:
            env.update(USERPROFILE=str(self.home), APPDATA=str(self.home / 'AppData/Roaming'),
                       LOCALAPPDATA=str(self.home / 'AppData/Local'))
        path_key = next((key for key in env if key.upper() == 'PATH'), 'PATH')
        kept = [
            part for part in env.get(path_key, '').split(os.pathsep)
            if part and not any(word in part.lower() for word in BLOCKED_PATH_PARTS)
        ]
        # Go can install a newer SDK alongside modules. Resolve it offline
        # against the trusted checkout before giving tools a fresh module cache.
        module = REPO / 'remote/monkeymux'
        go = shutil.which('go')
        if go and (module / 'go.mod').is_file():
            selected = subprocess.run(
                [go, 'env', 'GOROOT'], cwd=module, capture_output=True, text=True, encoding='utf-8',
                env={**os.environ, 'GOPROXY': 'off', 'GOWORK': 'off'}, check=False)
            sdk = Path(selected.stdout.strip()) if not selected.returncode else None
            if sdk and sdk.is_absolute() and (sdk / 'bin' / Path(go).name).is_file():
                kept.insert(0, str(sdk / 'bin'))
                env['GOROOT'] = str(sdk)
        env[path_key] = os.pathsep.join([str(self.bin), *dict.fromkeys(kept)])
        env['HOME'] = str(self.home)
        env.update(
            TMP=str(self.tmp), TEMP=str(self.tmp), TMPDIR=str(self.tmp),
            GIT_CONFIG_GLOBAL=str(self.home / 'gitconfig'), GIT_CONFIG_NOSYSTEM='1', GIT_TERMINAL_PROMPT='0',
            GIT_SSH_COMMAND='false', GCM_INTERACTIVE='never',
            GH_TOKEN='none', GH_CONFIG_DIR=str(self.home / 'gh'), GH_PROMPT_DISABLED='1',
            GOPROXY='off', GOPATH=str(self.home / 'go'), GOMODCACHE=str(self.home / 'go/pkg/mod'),
            GOCACHE=str(self.home / 'go-build'), PUB_CACHE=str(self.home / 'pub-cache'),
            # The build script caches under HOME, which every box starts empty.
            MONKEYMUX_LOCAL_CACHE_DIR=str(default_root() / 'cache' / 'monkeymux'),
            AGENT_EVAL_BOX=str(self.path),
            # Its daemon keeps 2 GB for as long as the box is in use, and many boxes run at once.
            DART_ANALYZE_DAEMON='0',
            # Read by every non-interactive bash, so by the Bash tool but not by Claude Code itself.
            BASH_ENV=(self.bin / 'env.sh').as_posix(), ZDOTDIR=self.home.as_posix(),
        )
        return env

    def _seed_packages(self) -> None:
        """Copy the public dependency files locked by this checkout, never user configuration."""
        lock = self.repo / 'pubspec.lock'
        if lock.is_file():
            default = Path(os.environ['LOCALAPPDATA']) / 'Pub/Cache' if WINDOWS else Path.home() / '.pub-cache'
            cache = Path(os.environ.get('PUB_CACHE') or default)
            dest = Path(self.env['PUB_CACHE'])
            for block in re.split(r'(?m)^  (?=\w+:)', lock.read_text(encoding='utf-8')):
                name = re.search(r'^(\w+):', block)
                version = re.search(r'(?m)^    version: "([\w.+-]+)"$', block)
                if not name or not version or '    source: hosted' not in block or 'url: "https://pub.dev"' not in block:
                    continue
                package = f'{name[1]}-{version[1]}'
                relative = Path('hosted/pub.dev') / package
                if (cache / relative).is_dir():
                    shutil.copytree(cache / relative, dest / relative, symlinks=True)
                stamp = Path('hosted-hashes/pub.dev') / f'{package}.sha256'
                if (cache / stamp).is_file():
                    (dest / stamp).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(cache / stamp, dest / stamp)
        mod = self.repo / 'remote/monkeymux/go.mod'
        if mod.is_file():
            default = Path((os.environ.get('GOPATH') or str(Path.home() / 'go')).split(os.pathsep)[0]) / 'pkg/mod'
            cache = Path(os.environ.get('GOMODCACHE') or default)
            for module, version in re.findall(r'(?m)^\s*(?:require\s+)?([a-z0-9._/-]+)\s+(v[\w.+-]+)', mod.read_text(encoding='utf-8')):
                if module.startswith('/') or '..' in module.split('/'):
                    continue
                rel = Path('cache/download') / module / '@v'
                dest = Path(self.env['GOMODCACHE']) / rel
                for suffix in ('.info', '.mod', '.zip', '.ziphash'):
                    source = cache / rel / (version + suffix)
                    if source.is_file():
                        dest.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(source, dest / source.name)

    def _write_shims(self) -> None:
        python = Path(sys.executable).as_posix()
        dead = 'http://127.0.0.1:9'
        (self.bin / 'env.sh').write_text(
            f'export HTTPS_PROXY={dead} HTTP_PROXY={dead} https_proxy={dead} http_proxy={dead}\n'
            # Package downloads, and the SQLite library that Flutter's build fetches from a GitHub release.
            'export NO_PROXY=pub.dev,storage.googleapis.com,github.com,githubusercontent.com,localhost,127.0.0.1\n'
            'export no_proxy=$NO_PROXY\n'
            f'export HOME={shlex.quote(self.home.as_posix())}\n'
            f'export PATH={shlex.quote(self.bin.as_posix())}:"$PATH"\n'
            # Python and Node look here for the home folder.
            + (f"export USERPROFILE={shlex.quote(str(self.home))}\n" if WINDOWS else ''),
            encoding='utf-8', newline='\n',
        )
        if not WINDOWS:
            # zsh ignores BASH_ENV. Login shells can also replace PATH in /etc/zprofile.
            for startup in ('.zshenv', '.zprofile', '.zlogin'):
                (self.home / startup).write_text('source "$BASH_ENV"\n', encoding='utf-8')
        for name in ('gh', *BLOCKED_PROGRAMS):
            script = (HERE / 'shims' / ('gh.py' if name == 'gh' else 'blocked.py')).as_posix()
            arg = '' if name == 'gh' else f' {name}'
            shell = self.bin / name
            shell.write_text(f'#!/bin/sh\nPYTHONUTF8=1 exec "{python}" "{script}"{arg} "$@"\n', encoding='utf-8', newline='\n')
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
        os.chmod(target, stat.S_IRWXU)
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
