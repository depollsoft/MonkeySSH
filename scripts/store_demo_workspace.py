"""The host, project and agent chats that store media shows.

Everything on screen is real: a small shop with a planted bug, its dev server,
and coding agents that work on it over MonkeyMux, reached through a private
sshd. The agents start here, on the capture host, so every device shows the same
conversations.
"""

from __future__ import annotations

import base64
import fcntl
import getpass
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from store_media import ROOT
from verify_monkeymux_assets import read_helpers

PROJECT_TEMPLATE = ROOT / 'tool/store_demo_project'
# MonkeySSH shows the workspace name and the folder's, so both are the project's.
WORKSPACE = 'banana-stand'
# Outside the home directory: agents print paths, and this one has no user name.
PROJECT_PARENT = Path('/Users/Shared' if platform.system() == 'Darwin' else '/tmp')
# Says which run a project folder belongs to. Git ignores its own directory, so
# the marker never shows up in the changes sheet.
PROJECT_MARKER = '.git/store-capture'
# Each run keeps its keys, logs and MonkeyMux sockets in a directory with this
# prefix. It has to stay short: a socket path can have 103 characters.
RUN_PREFIX = 'msh-store-'
RUN_PARENT = Path('/tmp')
# Set by Claude Code for the processes it starts.
CLAUDE_CODE_SESSION_MARKERS = frozenset({
    'CLAUDECODE', 'CLAUDE_PID', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_EXECPATH',
    'CLAUDE_CODE_SESSION_ID', 'CLAUDE_CODE_CHILD_SESSION',
    'CLAUDE_CODE_SESSION_ATTENDED', 'CLAUDE_CODE_MESSAGING_SOCKET',
    'CLAUDE_CODE_MESSAGING_TOKEN',
})
# Window names the app looks for; see _requiredWindows in
# tool/store_screenshot_app.dart. MonkeySSH shows the title each agent gives its
# own chat instead of these.
FIX_WINDOW = 'Fix the bunch discount'
REVIEW_WINDOW = 'Ask Codex for a review'
DEPLOY_WINDOW = 'Ship the discount fix'
VIM_WINDOW = 'vim'
DEV_SERVER_WINDOW = 'dev server'


@dataclass(frozen=True)
class AgentChat:
    """A native chat window and the state the capture waits for."""

    name: str
    agent: str
    prompt: str
    # idle: the agent has answered. blocked: it is asking for permission.
    # working: it is still running a command.
    status: str
    mode: str | None = None
    model: str | None = None
    # A word in the title of the tool call that a blocked chat asks about, in
    # lower case.
    asks: str | None = None
    # Another agent that this one can hand work to, inside its own chat, as
    # MonkeyMux wants to hear about it: see handoffAgent in
    # remote/monkeymux/acp_handoff.go.
    helper: dict[str, str] | None = None


CODEX = {
    'id': 'codex', 'label': 'Codex', 'providerId': 'builtin:codex-acp',
    'command': 'CODEX_PATH="$(command -v codex)" NO_BROWSER=1 TERM_PROGRAM=MonkeySSH '
               'exec codex-acp',
}

# Its answer is the hero shot, and the other chats rely on its change.
FIX_CHAT = AgentChat(
    FIX_WINDOW, 'claude',
    'Six bananas should get the bunch discount, but checkout charges full '
    'price. Find out why, fix it, add a test for it and run the tests.',
    'idle', mode='auto', model='sonnet',
)
# Claude Code asks before deploying because the project's settings say so.
DEPLOY_CHAT = AgentChat(
    DEPLOY_WINDOW, 'claude',
    'The tests pass. Ship the bunch discount fix: run `npm run deploy`.',
    'blocked', mode='default', model='sonnet', asks='deploy',
)
# Claude Code gives Codex the review, and Codex works inside this chat.
REVIEW_CHAT = AgentChat(
    REVIEW_WINDOW, 'claude',
    'Get Codex to review the bunch discount fix. Is it safe to ship?',
    'idle', mode='auto', model='sonnet', helper=CODEX,
)
OTHER_CHATS = (
    AgentChat(
        'Load test checkout', 'claude',
        'Run `node scripts/soak.js` in the foreground with a 10 minute timeout '
        'and tell me if checkout throws any errors.',
        'working', mode='auto', model='haiku',
    ),
    AgentChat(
        'Review the cart tests', 'codex',
        'Read test/cart.test.js and src/cart.js. Which checkout cases have no '
        'test yet? Answer in two short bullets and change nothing.',
        'idle', mode='read-only',
    ),
    AgentChat(
        'Write the release notes', 'copilot',
        # Copilot titles a chat with its whole prompt, so keep this short.
        'Write a release note: six bananas now get 10% off',
        'idle',
    ),
    AgentChat(
        'Plan gift cards', 'opencode',
        'In three short steps, how would you add gift cards to src/cart.js? '
        'Answer in the chat and change nothing.',
        'idle',
    ),
    REVIEW_CHAT,
)

# Top to bottom in the window list, so a phone shows the agents, and the one
# that needs an answer, without scrolling.
WINDOW_ORDER = (
    FIX_WINDOW, DEPLOY_WINDOW, *(chat.name for chat in OTHER_CHATS),
    DEV_SERVER_WINDOW, VIM_WINDOW,
)

VIMRC = '''set nocompatible number laststatus=2 noswapfile nomodeline autoread
set termguicolors background=dark noshowmode shortmess+=I nowrap cursorline
syntax on
colorscheme habamax
highlight Normal guibg=NONE
'''
# In src/cart.js.
VIM_TEXT = 'BUNCH_DISCOUNT'
SHELL_PROMPT = f'%F{{green}}{WORKSPACE}%f %% '


def require_agents() -> None:
    """Fails before a capture starts when one of its agents is not installed."""
    agents = sorted({chat.agent for chat in (FIX_CHAT, DEPLOY_CHAT, *OTHER_CHATS)})
    if missing := [agent for agent in agents if shutil.which(agent) is None]:
        raise RuntimeError(
            'Store captures show real agents. Install and sign in to: '
            + ', '.join(missing),
        )


def create_project(directory: Path, *, owner: Path) -> None:
    """Copies the demo project and commits it, so agents have a history to
    compare with."""
    if directory.exists():
        raise RuntimeError(
            f'{directory} already exists. Another capture may be using it; '
            'otherwise move it away.',
        )
    shutil.copytree(PROJECT_TEMPLATE, directory)
    for arguments in (
        ('init', '--quiet', '--initial-branch=main'),
        ('add', '--all'),
        ('commit', '--quiet', '--no-verify', '--message', 'Open the banana stand'),
    ):
        subprocess.run(
            ['git', '-c', 'user.name=Dev', '-c', 'user.email=dev@example.com',
             '-c', 'commit.gpgsign=false', *arguments],
            cwd=directory, check=True, stdout=subprocess.DEVNULL,
        )
        # Straight after `git init`, so a run that stops here can be cleaned up.
        (directory / PROJECT_MARKER).write_text(f'{owner}\n')


def remove_project(directory: Path, *, owner: Path) -> None:
    """Deletes the project folder if the run in [owner] created it."""
    marker = directory / PROJECT_MARKER
    if marker.is_file() and marker.read_text().strip() == str(owner):
        shutil.rmtree(directory)


class MonkeyMuxTools:
    """A client for `monkeymux mcp`, which can open native chats."""

    def __init__(self, executable: Path, env: dict[str, str]) -> None:
        self._process = subprocess.Popen(
            [str(executable), 'mcp'], env=env, text=True, bufsize=1,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        self._count = 0
        self._request('initialize', {
            'protocolVersion': '2025-06-18', 'capabilities': {},
            'clientInfo': {'name': 'store-capture', 'version': '1'},
        })
        self._send({'method': 'notifications/initialized'})

    def __enter__(self) -> MonkeyMuxTools:
        return self

    def __exit__(self, *_: object) -> None:
        assert self._process.stdin is not None
        self._process.stdin.close()
        try:
            self._process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self._process.kill()
            self._process.wait(timeout=5)

    def call(self, tool: str, **arguments: object) -> dict:
        result = self._request('tools/call', {
            'name': tool,
            'arguments': {
                name: value for name, value in arguments.items() if value is not None
            },
        })
        text = result['content'][0]['text']
        if result.get('isError'):
            raise RuntimeError(f'MonkeyMux {tool} failed: {text}')
        return json.loads(text)

    def _send(self, message: dict) -> None:
        assert self._process.stdin is not None
        self._process.stdin.write(json.dumps({'jsonrpc': '2.0', **message}) + '\n')

    def _request(self, method: str, params: dict) -> dict:
        self._count += 1
        self._send({'id': self._count, 'method': method, 'params': params})
        assert self._process.stdout is not None
        for line in self._process.stdout:
            response = json.loads(line)
            if response.get('id') != self._count:
                continue
            if 'error' in response:
                raise RuntimeError(f'MonkeyMux {method} failed: {response["error"]}')
            return response['result']
        raise RuntimeError(f'MonkeyMux closed its connection during {method}.')


class DemoChats:
    """The workspace's agent chats, and the sessions this run has to remove."""

    def __init__(
        self, executable: Path, env: dict[str, str], directory: Path,
        *, workspace: str = WORKSPACE,
    ) -> None:
        self._executable = executable
        self._env = env
        self._directory = directory
        self._workspace = workspace
        self._sessions: set[tuple[str, str]] = set()
        self._started: float | None = None

    def start(self) -> None:
        """Opens every chat and waits until each shows what it should."""
        self._started = time.time()
        self._open(FIX_CHAT)
        with ThreadPoolExecutor() as pool:
            # list() raises the first failure.
            list(pool.map(self._open, (DEPLOY_CHAT, *OTHER_CHATS)))

    def ensure_ready(self) -> None:
        """Makes the workspace fit for another device.

        Recording a video approves the deploy, and the load test ends after ten
        minutes, so those chats may have to be opened again.
        """
        with MonkeyMuxTools(self._executable, self._env) as tools:
            windows = self.windows(tools)
            stale = [
                chat for chat in (FIX_CHAT, DEPLOY_CHAT, *OTHER_CHATS)
                if chat.status == 'working'
                or windows.get(chat.name, {}).get('status') != chat.status
            ]
            for chat in stale:
                if chat.name in windows:
                    tools.call(
                        'close_window', workspace=self._workspace,
                        window=windows[chat.name]['id'],
                    )
        for chat in stale:
            self._open(chat)

    def windows(self, tools: MonkeyMuxTools) -> dict[str, dict]:
        # Reading is safe to repeat, and a busy host can miss the deadline.
        deadline = time.monotonic() + 180
        while True:
            try:
                listed = tools.call('list_windows', workspace=self._workspace)
                return {window['name']: window for window in listed['windows']}
            except RuntimeError as error:
                if time.monotonic() > deadline or 'timeout' not in str(error):
                    raise

    def _open(self, chat: AgentChat) -> None:
        # New windows inherit the launcher's default permission mode. Set
        # auto on the live session before asking it to edit the demo project.
        defer_prompt = chat.mode == 'auto' or chat.helper is not None
        with MonkeyMuxTools(self._executable, self._env) as tools:
            for attempt in range(4):
                created = tools.call(
                    'create_window', workspace=self._workspace, kind='acp',
                    agent=chat.agent, name=chat.name, cwd=str(self._directory),
                    mode=None if defer_prompt else chat.mode, model=chat.model,
                    orchestrator_mcp=False, prompt=None if defer_prompt else chat.prompt,
                )
                if defer_prompt:
                    target = created['window']
                    if chat.helper:
                        self._configure_helper(chat, target)
                    tools.call(
                        'configure_window', workspace=self._workspace, window=target['id'],
                        mode=chat.mode, model=chat.model,
                    )
                    tools.call(
                        'send_prompt', workspace=self._workspace, window=target['id'], text=chat.prompt,
                    )
                window = self._wait_for(tools, chat)
                problem = self._problem(tools, chat, window)
                if problem is None:
                    print(f'{chat.agent} chat "{chat.name}" is {chat.status}.')
                    return
                if attempt == 3:
                    raise RuntimeError(f'"{chat.name}" {problem}.')
                # Now and then the agent wants to run the tests again first.
                tools.call('close_window', workspace=self._workspace, window=window['id'])

    def _configure_helper(self, chat: AgentChat, window: dict) -> None:
        """Starts a session that can hand work to the chat's helper.

        MonkeySSH gives chats those tools on a host with Agent handoff on. An
        agent gets its tools with a session, so this starts another one in place
        of the one `create_window` made.
        """
        with AcpBridge(self._executable, window['acp']['bridgeId'], self._env) as bridge:
            bridge.request('monkeyssh/handoff/configure', {
                'enabled': True, 'autoApprove': False, 'agents': [chat.helper],
                # What the helper hears about its client.
                'initialize': {
                    'protocolVersion': 1, 'clientCapabilities': {'terminal': False},
                    'clientInfo': {'name': 'store-capture', 'version': '1'},
                },
            })
            bridge.request('session/new', {
                'cwd': str(self._directory),
                # MonkeyMux puts its own server in the place of this entry.
                'mcpServers': [{
                    'name': 'monkeyssh', 'command': 'monkeymux:agent-handoff',
                    'args': ['store-capture'], 'env': [],
                }],
            })

    def _problem(self, tools: MonkeyMuxTools, chat: AgentChat, window: dict) -> str | None:
        """Why a chat that stopped is not what the capture needs."""
        read = tools.call('read_window', workspace=self._workspace, window=window['id'])
        if window['status'] == 'blocked':
            # The title of the last tool call. The pending request may not have one.
            titles = [item.get('title') for item in read['transcript'] if item['role'] == 'tool']
            asked = next(filter(None, reversed(titles)), 'something without a title')
            if chat.asks is None or chat.asks not in asked.lower():
                return f'asked for permission: {asked}'
        if chat.helper and not any(
            agent['title'].startswith(chat.helper['label']) for agent in read.get('subagents') or ()
        ):
            return f'did not hand the work to {chat.helper["label"]}'
        return None

    def _wait_for(self, tools: MonkeyMuxTools, chat: AgentChat) -> dict:
        """The window of a chat that got where it should, or that asks for permission."""
        deadline = time.monotonic() + 240
        status = None
        while time.monotonic() < deadline:
            window = self.windows(tools).get(chat.name, {})
            if session := window.get('agentSessionId'):
                self._sessions.add((chat.agent, session))
            status = window.get('status')
            answered = window.get('acp', {}).get('completedTurns')
            if status == 'blocked' or status == chat.status and (status != 'idle' or answered):
                return window
            time.sleep(1)
        raise RuntimeError(
            f'"{chat.name}" is {status}, not {chat.status}, after four minutes.',
        )

    def remove_transcripts(self) -> None:
        """Deletes this run's chats from the capture host's agent histories.

        The project folder is this run's alone, so every chat about it is too.
        That covers the ones nobody asked for, like those of a helper.
        """
        if self._started is None:
            # Without a chat of this run, the folder may be somebody else's.
            return
        home = Path.home()
        # OpenCode keeps its sessions in a database, so those stay.
        found = [
            home / '.copilot/session-state' / session
            for agent, session in self._sessions if agent == 'copilot'
        ]
        projects = home / '.claude/projects' / re.sub('[^A-Za-z0-9]', '-', str(self._directory))
        found += projects.glob('*')
        found += (
            path for path in (home / '.codex/sessions').glob('*/*/*/rollout-*.jsonl')
            if path.stat().st_mtime >= self._started and _codex_directory(path) == self._directory
        )
        for path in found:
            if not path.exists() or path.stat().st_mtime < self._started:
                continue
            if path.is_dir():
                shutil.rmtree(path, ignore_errors=True)
            else:
                path.unlink()
        # Claude Code also leaves an empty folder per project.
        if projects.is_dir() and not any(projects.iterdir()):
            projects.rmdir()
        self._sessions.clear()


class StoreDemo:
    """The host the capture app connects to.

    An sshd on a private port leads to a MonkeyMux workspace with a runtime
    directory of its own, so a capture never sees or changes the workspaces and
    settings of the person running it.
    """

    def __init__(self) -> None:
        require_agents()
        remove_stale_runs()
        require_no_saved_workspace()
        self.username = getpass.getuser()
        self.port = _free_local_port()
        self.preview_port = _free_local_port()
        self.workspace = WORKSPACE
        self.directory = PROJECT_PARENT / WORKSPACE
        self._run = Path(tempfile.mkdtemp(prefix=RUN_PREFIX, dir=RUN_PARENT))
        # Held until this process ends, however it ends; see remove_stale_runs.
        self._lock = (self._run / 'lock').open('w')
        fcntl.flock(self._lock, fcntl.LOCK_EX)
        self._runtime = _runtime_directory(self._run)
        self._runtime.mkdir(mode=0o700)
        self._env = monkeymux_environment(self._runtime)
        self._monkeymux = self._run / 'monkeymux'
        self._sshd: subprocess.Popen | None = None
        self._chats = DemoChats(self._monkeymux, self._env, self.directory)

    @property
    def private_key_b64(self) -> str:
        return base64.b64encode((self._run / 'client_key').read_bytes()).decode()

    @property
    def host_key_b64(self) -> str:
        return (self._run / 'host_key.pub').read_text().split()[1]

    @property
    def host_key_fingerprint(self) -> str:
        digest = hashlib.sha256(base64.b64decode(self.host_key_b64)).digest()
        return f'SHA256:{base64.b64encode(digest).decode().rstrip("=")}'

    def __enter__(self) -> StoreDemo:
        # A plain `kill` cleans up as well, also for a run in the background,
        # where the shell makes Python ignore Ctrl-C.
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(128 + signal.SIGTERM))
        try:
            extract_monkeymux(self._monkeymux)
            create_project(self.directory, owner=self._run)
            self._start_sshd()
            self._start_workspace()
            self._chats.start()
            self._ensure_vim()
            self._arrange_windows()
        except BaseException:
            self.__exit__(*sys.exc_info())
            raise
        return self

    def __exit__(self, exc_type: object, exc: object, _: object) -> None:
        # Every step runs even if an earlier one fails, so nothing keeps sshd
        # listening. A capture error stays the reported failure.
        errors: list[Exception] = []
        for step in (
            lambda: _kill_workspace(self._monkeymux, self._runtime),
            self._chats.remove_transcripts,
            self._stop_sshd,
            lambda: remove_project(self.directory, owner=self._run),
            lambda: _remove_run(self._run),
            self._lock.close,
        ):
            try:
                step()
            except Exception as error:  # noqa: BLE001
                errors.append(error)
                print(f'warning: store demo cleanup failed: {error!r}', file=sys.stderr)
        if errors and exc is None:
            raise errors[0]

    def ensure_ready(self) -> None:
        """Puts the workspace back to how every capture starts."""
        self._chats.ensure_ready()
        self._ensure_vim()
        self._arrange_windows()

    def _start_sshd(self) -> None:
        for key, comment in (('host_key', ''), ('client_key', 'store-capture')):
            subprocess.run(
                ['ssh-keygen', '-t', 'ed25519', '-f', str(self._run / key),
                 '-N', '', '-C', comment, '-q'],
                check=True,
            )
        authorized_keys = self._run / 'authorized_keys'
        authorized_keys.write_text((self._run / 'client_key.pub').read_text())
        authorized_keys.chmod(0o600)
        config = self._run / 'sshd_config'
        config.write_text('\n'.join([
            f'Port {self.port}',
            'ListenAddress 127.0.0.1',
            f'HostKey {self._run / "host_key"}',
            f'PidFile {self._run / "sshd.pid"}',
            f'AuthorizedKeysFile {authorized_keys}',
            'PasswordAuthentication no',
            'KbdInteractiveAuthentication no',
            'UsePAM no',
            'PermitRootLogin no',
            'StrictModes no',
            f'AllowUsers {self.username}',
            'PermitTTY yes',
            'Subsystem sftp internal-sftp',
            'LogLevel ERROR',
            # The app finds the same workspace as this process, and only that one.
            f'SetEnv XDG_RUNTIME_DIR={self._runtime}',
            '',
        ]))
        subprocess.run(['/usr/sbin/sshd', '-t', '-f', str(config)], check=True)
        # Nothing reads sshd's output during a capture, so a pipe would block
        # sshd once its buffer filled. Log to a file instead.
        with (self._run / 'sshd.log').open('w') as log:
            self._sshd = subprocess.Popen(
                ['/usr/sbin/sshd', '-D', '-e', '-f', str(config)],
                stdout=log, stderr=subprocess.STDOUT,
            )
        self._wait_for_sshd()

    def _wait_for_sshd(self) -> None:
        assert self._sshd is not None
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if self._sshd.poll() is not None:
                log = (self._run / 'sshd.log').read_text(errors='replace')
                raise RuntimeError(f'sshd exited before accepting connections: {log}')
            result = subprocess.run(
                ['ssh', '-F', '/dev/null', '-i', str(self._run / 'client_key'),
                 '-p', str(self.port), '-o', 'BatchMode=yes',
                 '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=no',
                 '-o', 'UserKnownHostsFile=/dev/null',
                 f'{self.username}@127.0.0.1', 'true'],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
            )
            if result.returncode == 0:
                return
            time.sleep(0.2)
        raise RuntimeError(f'Timed out waiting for the demo sshd on port {self.port}')

    def _stop_sshd(self) -> None:
        if self._sshd is None or self._sshd.poll() is not None:
            return
        self._sshd.terminate()
        try:
            self._sshd.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self._sshd.kill()
            self._sshd.wait(timeout=10)

    def _start_workspace(self) -> None:
        subprocess.Popen(
            [str(self._monkeymux), 'serve', '--session', self.workspace,
             '--cwd', str(self.directory), '--name', DEV_SERVER_WINDOW,
             '--command', f'env PORT={self.preview_port} npm run dev'],
            env=self._env, start_new_session=True, stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        deadline = time.monotonic() + 30
        while True:
            try:
                with MonkeyMuxTools(self._monkeymux, self._env) as tools:
                    tools.call('list_windows', workspace=self.workspace)
                return
            except RuntimeError:
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.5)

    def _ensure_vim(self) -> None:
        """Opens the fixed file in Vim, in a shell for the video to come back to.

        This runs after the agents are done with the file, so vim shows the fix
        and has no reason to complain about a change on disk.
        """
        vimrc = self._run / 'vimrc'
        vimrc.write_text(VIMRC)
        with MonkeyMuxTools(self._monkeymux, self._env) as tools:
            windows = self._chats.windows(tools)
            if VIM_WINDOW in windows:
                if self._vim_shows(tools, VIM_TEXT):
                    return
                tools.call('close_window', workspace=self.workspace, window=windows[VIM_WINDOW]['id'])
            tools.call(
                'create_window', workspace=self.workspace, name=VIM_WINDOW,
                cwd=str(self.directory),
                # The prompt is not the one of the person who runs the capture.
                command=f"env VIMINIT='source {vimrc}' PS1='{SHELL_PROMPT}' /bin/zsh -f",
            )
            self._wait_for_vim(tools, WORKSPACE)
            tools.call(
                'send_keys', workspace=self.workspace, window=VIM_WINDOW,
                keys=['vim src/cart.js', 'Enter'],
            )
            self._wait_for_vim(tools, VIM_TEXT)

    def _vim_shows(self, tools: MonkeyMuxTools, text: str) -> bool:
        return text in tools.call(
            'read_window', workspace=self.workspace, window=VIM_WINDOW, screen_only=True,
        )['screen']

    def _wait_for_vim(self, tools: MonkeyMuxTools, text: str) -> None:
        deadline = time.monotonic() + 30
        while not self._vim_shows(tools, text):
            if time.monotonic() > deadline:
                raise RuntimeError(f'The {VIM_WINDOW} window never showed "{text}".')
            time.sleep(0.3)

    def _arrange_windows(self) -> None:
        """Puts the windows in [WINDOW_ORDER], with the fixed bug selected."""
        with MonkeyMuxControl(self._monkeymux, self.workspace, self._env) as control:
            windows = control.request(type='list_windows')['windows']
            ids = {window['name']: window['id'] for window in windows}
            for name in WINDOW_ORDER:
                control.request(
                    type='move_window', windowId=ids[name], pinned=False,
                    beforeWindowId=None,
                )
            control.request(type='select_window', windowId=ids[FIX_WINDOW])


class AcpBridge:
    """A client for one native chat, as MonkeySSH is one."""

    def __init__(self, executable: Path, bridge: str, env: dict[str, str]) -> None:
        self._process = subprocess.Popen(
            [str(executable), 'acp', 'attach', bridge], env=env, text=True, bufsize=1,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        # Ends the reads below if the agent stops answering.
        self._deadline = threading.Timer(60, self._process.kill)
        self._deadline.start()
        self._send(type='hello')

    def __enter__(self) -> AcpBridge:
        return self

    def __exit__(self, *_: object) -> None:
        self._deadline.cancel()
        self._process.kill()
        self._process.wait(timeout=5)

    def _send(self, **frame: object) -> None:
        assert self._process.stdin is not None
        self._process.stdin.write(json.dumps({'version': 1, **frame}) + '\n')

    def request(self, method: str, params: dict) -> dict:
        self._send(type='input', data={
            'jsonrpc': '2.0', 'id': method, 'method': method, 'params': params,
        })
        assert self._process.stdout is not None
        for line in self._process.stdout:
            frame = json.loads(line)
            answer = frame.get('data') or {}
            if frame['type'] == 'error' or answer.get('id') == method and 'error' in answer:
                raise RuntimeError(f'{method} failed: {line.strip()}')
            if answer.get('id') == method:
                return answer['result']
        raise RuntimeError(f'The chat closed its connection during {method}.')


class MonkeyMuxControl:
    """A client for `monkeymux control`, which can move and select windows."""

    def __init__(self, executable: Path, workspace: str, env: dict[str, str]) -> None:
        self._process = subprocess.Popen(
            [str(executable), 'control', '--json', workspace], env=env, text=True,
            bufsize=1, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        # Ends the reads below if the workspace stops answering.
        self._deadline = threading.Timer(60, self._process.kill)
        self._deadline.start()

    def __enter__(self) -> MonkeyMuxControl:
        return self

    def __exit__(self, *_: object) -> None:
        self._deadline.cancel()
        self._process.kill()
        self._process.wait(timeout=5)

    def request(self, **message: object) -> dict:
        assert self._process.stdin is not None and self._process.stdout is not None
        try:
            self._process.stdin.write(json.dumps({'id': 'capture', **message}) + '\n')
        except OSError as error:
            raise RuntimeError(f'MonkeyMux closed its control pipe: {error}') from error
        for line in self._process.stdout:
            response = json.loads(line)
            if response.get('id') != 'capture':
                continue
            if response.get('status') == 'error':
                raise RuntimeError(f'MonkeyMux {message["type"]} failed: {response["error"]}')
            return response
        raise RuntimeError(f'MonkeyMux did not answer {message["type"]}.')


def _codex_directory(session: Path) -> Path | None:
    """The folder a Codex session worked in, which its first line has."""
    with session.open() as lines:
        try:
            return Path(json.loads(lines.readline())['payload']['cwd'])
        except (ValueError, KeyError, TypeError):
            return None


def monkeymux_environment(runtime: Path) -> dict[str, str]:
    """The environment of the demo workspace and everything that runs in it."""
    # Agents that inherit these think they run inside the session that started
    # this script. Claude Code's settings (CLAUDE_CODE_USE_BEDROCK, ...) stay.
    env = {
        name: value for name, value in os.environ.items()
        if name not in CLAUDE_CODE_SESSION_MARKERS
        and not name.startswith(('MONKEYMUX_', 'TMUX'))
    }
    env.setdefault('TERM', 'xterm-256color')
    return {**env, 'XDG_RUNTIME_DIR': str(runtime)}


def require_no_saved_workspace() -> None:
    """Fails when a capture would replace somebody's own workspace.

    MonkeyMux saves the windows of a workspace for after a restart, by its name
    alone, whatever its runtime directory is.
    """
    name = hashlib.sha256(WORKSPACE.encode()).hexdigest()[:24]
    saved = Path.home() / '.monkeyssh/state/workspaces' / f'{name}.json'
    if saved.exists():
        raise RuntimeError(
            f'There is a MonkeyMux workspace called {WORKSPACE} already, and a capture '
            f'would replace its saved windows. Close it, or delete {saved} if an '
            'interrupted capture left it behind.',
        )


def remove_stale_runs() -> None:
    """Cleans up after captures that were killed before they could."""
    for run in RUN_PARENT.glob(f'{RUN_PREFIX}*'):
        # Everybody can write to RUN_PARENT, and this runs a program in the folder.
        info = run.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
            continue
        try:
            lock = (run / 'lock').open('r+')
        except OSError:
            continue
        with lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                continue  # That capture is still running.
            print(f'Cleaning up an interrupted capture in {run}')
            _kill_workspace(run / 'monkeymux', _runtime_directory(run))
            _kill_sshd(run)
            remove_project(PROJECT_PARENT / WORKSPACE, owner=run)
            _remove_run(run)


def _runtime_directory(run: Path) -> Path:
    return run / 'run'


def _kill_workspace(executable: Path, runtime: Path) -> None:
    if not executable.exists():
        return
    # Fails when the workspace never started, which is as good.
    subprocess.run(
        [str(executable), 'kill-workspace', '-t', WORKSPACE],
        env=monkeymux_environment(runtime), check=False, timeout=60,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )


def _remove_run(run: Path, *, patience: float = 10) -> None:
    """Deletes a run's folder once its helpers, which would write to it again,
    have quit."""
    deadline = time.monotonic() + patience
    while time.monotonic() < deadline and subprocess.run(
        ['pgrep', '-f', f'{run}/'], check=False, stdout=subprocess.DEVNULL,
    ).returncode == 0:
        time.sleep(0.25)
    # Tools an agent started know the folder only from their environment, so they
    # do not show up above. They create it once more when they quit, seconds later.
    for _ in range(10):
        if run.exists():
            shutil.rmtree(run)
        time.sleep(1)


def _kill_sshd(run: Path) -> None:
    try:
        pid = int((run / 'sshd.pid').read_text())
    except (OSError, ValueError):
        return
    command = subprocess.run(
        ['ps', '-o', 'command=', '-p', str(pid)],
        stdout=subprocess.PIPE, text=True, check=False,
    ).stdout
    if str(run / 'sshd_config') in command:
        os.kill(pid, signal.SIGTERM)


def _free_local_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(('127.0.0.1', 0))
        return int(probe.getsockname()[1])


def _monkeymux_platform() -> str:
    system = platform.system().lower()
    machine = platform.machine().lower()
    architecture = {'x86_64': 'amd64', 'aarch64': 'arm64'}.get(machine, machine)
    return f'{system}-{architecture}'


def extract_monkeymux(executable: Path) -> None:
    """Writes the MonkeyMux the app bundles to [executable]."""
    subprocess.run(
        [str(ROOT / 'scripts/build_monkeymux_assets.sh')], cwd=ROOT, check=True,
    )
    manifest = json.loads((ROOT / 'assets/monkeymux/manifest.json').read_text())
    platform_key = _monkeymux_platform()
    binary = read_helpers(ROOT / 'assets/monkeymux', manifest).get(platform_key)
    if binary is None:
        raise RuntimeError(f'MonkeyMux is not bundled for {platform_key}.')
    executable.write_bytes(binary)
    executable.chmod(0o700)
    # The app installs its helper in the home directory of the host and asks
    # first. Nobody is there to say yes, so put the same file where it looks.
    _install_helper(
        Path.home() / '.monkeyssh/bin/monkeymux' / manifest['version'] / platform_key,
        binary,
    )


def _install_helper(directory: Path, binary: bytes) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    executable = directory / 'monkeymux'
    if executable.exists() and executable.read_bytes() == binary:
        executable.chmod(0o700)
        return
    # Writing into an executable in place can leave macOS with cached signature
    # pages of its old contents, and then it kills the helper on launch. A new
    # file also leaves a running old helper alone.
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as staged:
        path = Path(staged.name)
        try:
            staged.write(binary)
            staged.flush()
            path.chmod(0o700)
            path.replace(executable)
        finally:
            path.unlink(missing_ok=True)
