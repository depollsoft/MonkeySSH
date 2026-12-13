#!/usr/bin/env python3

from __future__ import annotations

import argparse
import base64
import fcntl
import getpass
import gzip
import hashlib
import json
import os
import platform
import pty
import queue
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

from PIL import Image, ImageDraw, ImageEnhance, ImageFont, ImageOps

from store_media import (
    ROOT, float_or_none, require_agent_executables,
)

ADB: Path | None = None
READY_MARKER = 'STORE_SCREENSHOT_READY '
# Set by Claude Code for the processes it starts.
CLAUDE_CODE_SESSION_MARKERS = frozenset({
    'CLAUDECODE', 'CLAUDE_PID', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_EXECPATH',
    'CLAUDE_CODE_SESSION_ID', 'CLAUDE_CODE_CHILD_SESSION',
    'CLAUDE_CODE_SESSION_ATTENDED', 'CLAUDE_CODE_MESSAGING_SOCKET',
    'CLAUDE_CODE_MESSAGING_TOKEN',
})
POSE_MARKER = 'STORE_SCREENSHOT_POSE '
DONE_MARKER = 'STORE_SCREENSHOT_DONE'
ERROR_MARKER = 'STORE_SCREENSHOT_ERROR '
ANSI_ESCAPE_PATTERN = re.compile(
    r'\x1B(?:\][^\x07\x1B]*(?:\x07|\x1B\\)|\[[0-?]*[ -/]*[@-~]|[@-Z\\-_])'
)
KEY_BYTES = {
    'Enter': '\r',
    'Up': '\x1b[A',
    'Down': '\x1b[B',
    'C-l': '\x0c',
}
CLEAR_SCREEN_SEQUENCES = (
    '\x1b[H\x1b[2J',
    '\x1b[2J',
    '\x1b[3J',
    '\x0c',
)
COPILOT_READY_MARKER_GROUPS = (
    ('GitHub Copilot',),
    ('/ commands', '? help'),
    # Copilot CLI 1.0.98 dropped `? help` from the footer, and its model promo
    # card can push the banner out of view.
    ('/ commands', 'open sidebar'),
)
COPILOT_PRIVACY_STRIP_MARKERS = tuple(
    marker for marker_group in COPILOT_READY_MARKER_GROUPS for marker in marker_group
)
COPILOT_DEMO_IMAGE_NAME = 'monkeyssh-light-mode.png'


@dataclass(frozen=True)
class ScreenshotTarget:
    name: str
    platform: str
    size: tuple[int, int]
    simulator_name: str | None = None
    android_size: str | None = None
    android_density: str | None = None


@dataclass(frozen=True)
class DuoPose:
    # Device Hub button that sets the hinge.
    hinge: str
    # hingectl's name for the same preset.
    preset: str
    # simctl display: 1 is the outer display, 3 the inner one.
    display: int
    size: tuple[int, int]


# Must match _DuoPose in tool/store_screenshot_app.dart, which also checks the
# orientation and asks for Rotate Right when the window comes out turned.
DUO_POSES = {
    'closed': DuoPose(hinge='Closed', preset='closed', display=1, size=(1398, 2034)),
    'open': DuoPose(hinge='Open', preset='open', display=3, size=(2853, 2007)),
    'book': DuoPose(
        hinge='Partially Open', preset='partial', display=3, size=(2853, 2007),
    ),
    'propped': DuoPose(
        hinge='Partially Open', preset='partial', display=3, size=(2007, 2853),
    ),
}
# The orientations Device Hub's Rotate Right steps through, from the portrait
# each preset starts in.
DUO_ROTATION = ('portrait', 'landscape-right', 'pud', 'landscape-left')
DUO_SCENES = (
    'duo_book_terminal',
    'duo_closed_terminal',
    'duo_propped_terminal',
    'duo_book_home',
    'duo_open_native',
    'duo_closed_windows',
    'duo_closed_hosts',
    'duo_closed_agent_management',
)
# Sets the iPhone Duo simulator's hinge and orientation from the command line,
# with no Accessibility grant or unlocked screen; it comes with the user-level
# iphone-duo-simulator skill. Without it, captures press Device Hub's buttons.
DEFAULT_DUO_HINGECTL = '~/.agents/skills/iphone-duo-simulator/scripts/hingectl'
# Presses Device Hub's hinge buttons through the macOS Accessibility API. It
# takes one JSON request argument and prints the JSON result.
DEFAULT_AX_HELPER = '~/Library/Application Support/SimAXHelper/ax.py'


@dataclass(frozen=True)
class MonkeyMuxSessionRegistryEntry:
    session: str
    owner_pid: int | None = None
    owner_start_time: int | None = None
    registered_at: float | None = None

    def to_json(self) -> dict[str, object]:
        payload: dict[str, object] = {'session': self.session}
        if self.owner_pid is not None:
            payload['ownerPid'] = self.owner_pid
        if self.owner_start_time is not None:
            payload['ownerStartTime'] = self.owner_start_time
        if self.registered_at is not None:
            payload['registeredAt'] = self.registered_at
        return payload


TARGETS = {
    'ios_phone': ScreenshotTarget(
        name='ios_phone',
        platform='ios',
        simulator_name='iPhone 17 Pro Max',
        size=(1320, 2868),
    ),
    'ios_ipad': ScreenshotTarget(
        name='ios_ipad',
        platform='ios',
        simulator_name='iPad Pro 13-inch (M5)',
        size=(2064, 2752),
    ),
    # Each pose sets its own size; see DUO_POSES.
    'ios_duo': ScreenshotTarget(
        name='ios_duo',
        platform='ios',
        simulator_name='iPhone Duo',
        size=DUO_POSES['closed'].size,
    ),
    'android_phone': ScreenshotTarget(
        name='android_phone',
        platform='android',
        size=(1440, 2560),
        android_size='1440x2560',
        android_density='560',
    ),
    'android_7_tablet': ScreenshotTarget(
        name='android_7_tablet',
        platform='android',
        size=(1200, 1920),
        android_size='1200x1920',
        android_density='240',
    ),
    'android_10_tablet': ScreenshotTarget(
        name='android_10_tablet',
        platform='android',
        size=(1600, 2560),
        android_size='1600x2560',
        android_density='320',
    ),
}


def main() -> None:
    _prefer_stable_xcode()
    args = _parse_args()
    if args.gallery_only:
        _write_iphone_gallery()
        return
    if args.check_environment:
        require_agent_executables()
        print("All required store-capture agent CLIs are available.")
        if TARGETS['ios_duo'] in _targets_for_platform(args.platform):
            _check_duo_environment()
        return
    targets = _targets_for_platform(args.platform, scene=args.scene)
    if not targets:
        raise SystemExit(f'error: {args.platform} has no {args.scene} scene')
    if TARGETS['ios_duo'] in targets:
        _check_duo_environment()
    with StoreDemoEnvironment(seed_platform=args.platform) as demo:
        for target in targets:
            _run_target(target, demo, scene=args.scene)


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description='Capture real MonkeySSH app screenshots into Fastlane folders.',
    )
    parser.add_argument(
        'platform',
        choices=['ios', 'android', 'both', 'duo'],
        nargs='?',
        default='both',
        help='Which store screenshot set to generate. ios includes the iPhone Duo set; duo is that set alone.',
    )
    parser.add_argument(
        '--scene',
        choices=['terminal_copilot', 'hosts', 'snippets', 'monkeymux_windows',
                 'sftp', 'terminal_claude', 'native_copilot', 'agent_management',
                 *DUO_SCENES],
        help='Recapture one scene in place, preserving the other screenshots.',
    )
    parser.add_argument(
        '--gallery-only', action='store_true',
        help='Compose the README gallery from existing iPhone captures, without launching the app.',
    )
    parser.add_argument(
        '--check-environment', action='store_true',
        help='Check required live agent executables without starting a capture.',
    )
    return parser.parse_args()


def _targets_for_platform(
    platform: str, *, scene: str | None = None,
) -> list[ScreenshotTarget]:
    if platform == 'ios':
        targets = [TARGETS['ios_phone'], TARGETS['ios_ipad'], TARGETS['ios_duo']]
    elif platform == 'duo':
        targets = [TARGETS['ios_duo']]
    elif platform == 'android':
        targets = [
            TARGETS['android_phone'],
            TARGETS['android_7_tablet'],
            TARGETS['android_10_tablet'],
        ]
    else:
        targets = list(TARGETS.values())
    if scene is None:
        return targets
    # The iPhone Duo has its own scenes; the other devices share one list.
    return [
        target for target in targets
        if (target.name == 'ios_duo') == (scene in DUO_SCENES)
    ]


def _run_target(
    target: ScreenshotTarget, demo: StoreDemoEnvironment, *, scene: str | None = None,
) -> None:
    print(f'Generating {target.name} screenshots...')
    demo._require_live_agent_windows()
    demo.reset_monkeymux()
    device_id = _prepare_device(target)

    dart_defines = _capture_defines(target, demo)
    dart_defines.append('--dart-define=STORE_SCREENSHOT_HIDE_KEYBOARD_TOOLBAR=true')
    if scene is not None:
        dart_defines.append(f'--dart-define=STORE_SCREENSHOT_SCENE={scene}')
    if demo.demo_image_b64:
        dart_defines.append(
            f'--dart-define=STORE_SCREENSHOT_DEMO_IMAGE_B64={demo.demo_image_b64}',
        )
    with _android_display_override(target, device_id):
        _run_flutter_capture(target, device_id, dart_defines)


def _flutter_environment() -> dict[str, str]:
    env = os.environ.copy()
    java_home = _java_home_17()
    if java_home:
        env['JAVA_HOME'] = java_home

    return env


def _capture_defines(target: ScreenshotTarget, demo: StoreDemoEnvironment) -> list[str]:
    return [
        f'--dart-define=STORE_SCREENSHOT_TARGET={target.name}',
        f'--dart-define=STORE_SCREENSHOT_SSH_PORT={demo.port}',
        f'--dart-define=STORE_SCREENSHOT_SSH_USERNAME={demo.username}',
        f'--dart-define=STORE_SCREENSHOT_SSH_PRIVATE_KEY_B64={demo.private_key_b64}',
        f'--dart-define=STORE_SCREENSHOT_SSH_HOST_KEY_B64={demo.host_key_b64}',
        f'--dart-define=STORE_SCREENSHOT_SSH_HOST_KEY_FINGERPRINT={demo.host_key_fingerprint}',
        f'--dart-define=STORE_SCREENSHOT_MUX_SESSION={demo.mux_session}',
        f'--dart-define=STORE_SCREENSHOT_WORKSPACE_PATH={demo.demo_dir}',
        '--dart-define=STORE_SCREENSHOT_REDACT_IDENTITIES=true',
        '--dart-define=STORE_SCREENSHOT_DISABLE_NOTIFICATIONS=true',
    ]


def _flutter_command(
    target: ScreenshotTarget,
    device_id: str,
    env: dict[str, str],
    dart_defines: list[str],
) -> list[str]:
    if target.platform == 'android':
        apk_path = _build_android_screenshot_apk(env, dart_defines)
        return [
            'flutter',
            'run',
            '-d',
            device_id,
            '--use-application-binary',
            str(apk_path),
            '--no-pub',
        ]

    command = [
        'flutter',
        'run',
        '--debug',
        '-d',
        device_id,
        '-t',
        'tool/store_screenshot_app.dart',
        *dart_defines,
    ]
    if target.platform == 'ios':
        command.extend(['--flavor', 'production'])
    return command


def _run_flutter_capture(
    target: ScreenshotTarget,
    device_id: str,
    dart_defines: list[str],
    *,
    capture_delay: float = 0.4,
) -> None:
    env = _flutter_environment()
    command = _flutter_command(target, device_id, env, dart_defines)

    process = subprocess.Popen(
        command,
        cwd=ROOT,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    assert process.stdout is not None

    saw_done = False
    failure: str | None = None
    try:
        for raw_line in process.stdout:
            print(raw_line, end='')
            line = raw_line.strip()
            if POSE_MARKER in line:
                _set_duo_pose(
                    target,
                    device_id,
                    json.loads(line.split(POSE_MARKER, 1)[1]),
                )
            if READY_MARKER in line:
                payload = json.loads(line.split(READY_MARKER, 1)[1])
                time.sleep(capture_delay)
                _capture_native_screenshot(
                    target=target,
                    device_id=device_id,
                    paths=[ROOT / path for path in payload['paths']],
                    scene=payload.get('scene'),
                    pose=payload.get('pose'),
                )
            if ERROR_MARKER in line:
                failure = line.split(ERROR_MARKER, 1)[1].strip()
                break
            if DONE_MARKER in line:
                saw_done = True
                break
    finally:
        _terminate_process(process, timeout=20)

    if failure is not None:
        raise RuntimeError(f'{target.name} run failed in the app: {failure}')

    if not saw_done:
        if process.returncode not in (0, None):
            raise subprocess.CalledProcessError(process.returncode, command)
        raise RuntimeError(f'{target.name} run ended before all screenshots were captured')


def _build_android_screenshot_apk(
    env: dict[str, str],
    dart_defines: list[str],
) -> Path:
    command = [
        'flutter',
        'build',
        'apk',
        '--debug',
        '--flavor',
        'production',
        '-t',
        'tool/store_screenshot_app.dart',
        '--no-pub',
        *dart_defines,
    ]
    subprocess.run(command, cwd=ROOT, env=env, check=True)
    apk_path = ROOT / 'build/app/outputs/flutter-apk/app-production-debug.apk'
    if not apk_path.exists():
        raise RuntimeError(f'Android screenshot APK was not produced: {apk_path}')
    return apk_path


class StoreDemoEnvironment:
    def __init__(self, *, seed_platform: str = 'both') -> None:
        self._agent_executables = require_agent_executables()
        self._seed_platform = seed_platform
        self._tmpdir = Path(tempfile.mkdtemp(prefix='monkeyssh-store-demo-'))
        self.username = getpass.getuser()
        self.port = _free_local_port()
        self.mux_session = f'monkeyssh-store-{os.getpid()}'
        self.demo_dir = Path('/tmp') / self.mux_session
        self._process: subprocess.Popen[bytes] | None = None
        try:
            self._monkeymux = self._extract_monkeymux()
        except BaseException:
            shutil.rmtree(self._tmpdir, ignore_errors=True)
            raise
        self._monkeymux_env = self._build_monkeymux_env()
        self._monkeymux_process: subprocess.Popen[str] | None = None
        self._monkeymux_control: _MonkeyMuxControl | None = None
        self._owned_monkeymux_process_groups: set[int] = set()
        self._window_ids: dict[str, str] = {}
        self._copilot = self._agent_executables['copilot']
        self._claude = self._agent_executables['claude']
        self._opencode = self._agent_executables['opencode']
        # Populated after the light-mode app capture; used for video image paste.
        self.demo_image_b64: str | None = None
        # Preserve the developer's Copilot streamerMode across the run.
        self._previous_copilot_streamer_mode: bool | None = None
        self._copilot_streamer_mode_was_set = False

    @property
    def private_key_b64(self) -> str:
        return base64.b64encode((self._tmpdir / 'client_key').read_bytes()).decode()

    @property
    def host_key_b64(self) -> str:
        return (self._tmpdir / 'host_key.pub').read_text().split()[1]

    @property
    def host_key_fingerprint(self) -> str:
        digest = hashlib.sha256(base64.b64decode(self.host_key_b64)).digest()
        return f'SHA256:{base64.b64encode(digest).decode().rstrip("=")}'

    def __enter__(self) -> StoreDemoEnvironment:
        try:
            # Capture must not run with streamer mode on (placeholder sessions).
            # Preserve and restore the developer's original setting around the run.
            self._disable_copilot_streamer_mode_for_capture(required=True)
            self._cleanup_registered_monkeymux_sessions()
            self._register_monkeymux_session()
            self._create_keys()
            self._start_sshd()
            self._setup_monkeymux()
            return self
        except BaseException:
            self.__exit__(*sys.exc_info())
            raise

    def __exit__(self, exc_type, exc, tb) -> None:
        # Each step runs even if an earlier one fails, so a broken MonkeyMux
        # control pipe cannot leave sshd listening with the temporary keys.
        # A capture error stays the reported failure; cleanup errors are only
        # raised when the capture itself succeeded.
        errors: list[Exception] = []
        for step in (
            lambda: self._teardown_monkeymux(unregister=True),
            self._stop_sshd,
            self._remove_demo_dir,
            lambda: shutil.rmtree(self._tmpdir, ignore_errors=True),
            self._restore_copilot_streamer_mode,
        ):
            try:
                step()
            except Exception as error:
                errors.append(error)
                _warn_cleanup(f'Store demo cleanup step failed: {error!r}')
        if errors and exc is None:
            raise errors[0]

    def reset_monkeymux(self) -> None:
        self._monkeymux_select('copilot')

    def _extract_monkeymux(self) -> Path:
        subprocess.run(
            [str(ROOT / 'scripts/build_monkeymux_assets.sh')],
            cwd=ROOT,
            check=True,
        )
        manifest = json.loads((ROOT / 'assets/monkeymux/manifest.json').read_text())
        platform_key = _monkeymux_platform_key()
        entry = next(
            (
                candidate
                for candidate in manifest.get('entries', [])
                if candidate.get('platform') == platform_key
            ),
            None,
        )
        if entry is None:
            raise RuntimeError(f'MonkeyMux is not bundled for {platform_key}.')

        asset_path = ROOT / entry['asset']
        asset_bytes = asset_path.read_bytes()
        encoding = entry.get('encoding')
        if encoding == 'gzip':
            binary_bytes = gzip.decompress(asset_bytes)
        elif encoding in (None, '', 'none'):
            binary_bytes = asset_bytes
        else:
            raise RuntimeError(f'Unsupported MonkeyMux asset encoding: {encoding}')

        expected_size = entry.get('size')
        if expected_size is not None and len(binary_bytes) != expected_size:
            raise RuntimeError(f'Bundled MonkeyMux size mismatch for {platform_key}.')
        expected_sha = entry.get('sha256')
        actual_sha = hashlib.sha256(binary_bytes).hexdigest()
        if expected_sha and actual_sha != expected_sha:
            raise RuntimeError(f'Bundled MonkeyMux checksum mismatch for {platform_key}.')

        executable = self._tmpdir / 'monkeymux'
        executable.write_bytes(binary_bytes)
        os.chmod(executable, 0o700)
        self._stage_bundled_monkeymux_install(
            manifest.get('version'),
            platform_key,
            binary_bytes,
        )
        return executable

    def _stage_bundled_monkeymux_install(
        self,
        version: str | None,
        platform_key: str,
        binary_bytes: bytes,
    ) -> None:
        # The app installs the bundled helper into the remote home directory and
        # asks the user to confirm first. The screenshot flow cannot answer that
        # prompt, so pre-stage the exact bundled binary where the installer looks
        # for it; the version check then reuses it instead of prompting.
        if not version:
            raise RuntimeError('Bundled MonkeyMux manifest is missing a version.')
        install_dir = (
            Path.home() / '.monkeyssh/bin/monkeymux' / version / platform_key
        )
        install_dir.mkdir(parents=True, exist_ok=True)
        executable = install_dir / 'monkeymux'
        if (
            not executable.exists()
            or hashlib.sha256(executable.read_bytes()).hexdigest()
            != hashlib.sha256(binary_bytes).hexdigest()
        ):
            # Replacing an executable in place can leave macOS with cached
            # code-signature pages for its old contents, causing SIGKILL on
            # launch. A new inode also preserves any running old helper.
            with tempfile.NamedTemporaryFile(dir=install_dir, delete=False) as staged:
                staged_path = Path(staged.name)
                try:
                    staged.write(binary_bytes)
                    staged.flush()
                    os.chmod(staged_path, 0o700)
                    os.replace(staged_path, executable)
                finally:
                    staged_path.unlink(missing_ok=True)
        os.chmod(executable, 0o700)

    def _build_monkeymux_env(self) -> dict[str, str]:
        # Drop the markers of the session running this script (Claude Code,
        # MonkeyMux, tmux). Agents in the capture panes would otherwise think
        # they run nested in it; Claude Code then warns about it on screen.
        # Claude Code's own settings (CLAUDE_CODE_USE_BEDROCK, ...) stay.
        env = {
            name: value for name, value in os.environ.items()
            if name not in CLAUDE_CODE_SESSION_MARKERS
            and not name.startswith(('MONKEYMUX_', 'TMUX'))
        }
        env.pop('XDG_RUNTIME_DIR', None)
        env.setdefault('TERM', 'xterm-256color')
        return env

    def _create_keys(self) -> None:
        host_key = self._tmpdir / 'host_key'
        client_key = self._tmpdir / 'client_key'
        subprocess.run(
            ['ssh-keygen', '-t', 'ed25519', '-f', str(host_key), '-N', '', '-q'],
            check=True,
        )
        subprocess.run(
            [
                'ssh-keygen',
                '-t',
                'ed25519',
                '-f',
                str(client_key),
                '-N',
                '',
                '-C',
                'monkeyssh-release-workspace',
                '-q',
            ],
            check=True,
        )
        authorized_keys = self._tmpdir / 'authorized_keys'
        authorized_keys.write_text((self._tmpdir / 'client_key.pub').read_text())
        os.chmod(client_key, 0o600)
        os.chmod(authorized_keys, 0o600)

    def _start_sshd(self) -> None:
        config = self._tmpdir / 'sshd_config'
        config.write_text(
            '\n'.join(
                [
                    f'Port {self.port}',
                    'ListenAddress 127.0.0.1',
                    f'HostKey {self._tmpdir / "host_key"}',
                    f'PidFile {self._tmpdir / "sshd.pid"}',
                    f'AuthorizedKeysFile {self._tmpdir / "authorized_keys"}',
                    'PasswordAuthentication no',
                    'ChallengeResponseAuthentication no',
                    'KbdInteractiveAuthentication no',
                    'UsePAM no',
                    'PermitRootLogin no',
                    'StrictModes no',
                    f'AllowUsers {self.username}',
                    'PermitTTY yes',
                    'Subsystem sftp internal-sftp',
                    'LogLevel ERROR',
                    '',
                ]
            )
        )
        subprocess.run(['/usr/sbin/sshd', '-t', '-f', str(config)], check=True)
        # Nothing reads sshd's output during a capture, so a pipe would block
        # sshd once its buffer filled. Log to a file instead.
        with (self._tmpdir / 'sshd.log').open('w') as log:
            self._process = subprocess.Popen(
                ['/usr/sbin/sshd', '-D', '-e', '-f', str(config)],
                stdout=log,
                stderr=subprocess.STDOUT,
            )
        self._wait_for_sshd()

    def _wait_for_sshd(self) -> None:
        command = [
            'ssh',
            '-i',
            str(self._tmpdir / 'client_key'),
            '-p',
            str(self.port),
            '-o',
            'BatchMode=yes',
            '-o',
            'StrictHostKeyChecking=no',
            '-o',
            'UserKnownHostsFile=/dev/null',
            f'{self.username}@127.0.0.1',
            'true',
        ]
        deadline = time.time() + 10
        while time.time() < deadline:
            if self._process is not None and self._process.poll() is not None:
                output = (self._tmpdir / 'sshd.log').read_text(errors='replace')
                raise RuntimeError(f'sshd exited before accepting connections: {output}')
            result = subprocess.run(
                command,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            if result.returncode == 0:
                return
            time.sleep(0.2)
        raise RuntimeError(f'Timed out waiting for demo sshd on port {self.port}')

    def _setup_monkeymux(self) -> None:
        self._prepare_demo_dir()
        self._teardown_monkeymux()
        # Connected accounts can add MCP servers that require a separate
        # sign-in. Exclude them only in the disposable image-review pane.
        excluded_servers = os.environ.get('STORE_SCREENSHOT_COPILOT_EXCLUDE_MCPS', '')
        copilot_flags = ' '.join(
            f'--disable-mcp-server {self._shell_quote(name.strip())}'
            for name in excluded_servers.split(',') if name.strip()
        )
        self._write_pane_script(
            'copilot',
            f"""
            exec env COPILOT_ALLOW_ALL=false TERM=xterm-kitty \\
              {self._shell_quote(self._copilot)} \\
              --model auto \\
              --disable-builtin-mcps {copilot_flags} \\
              --log-level default \\
              --add-dir {self._shell_quote(str(self.demo_dir))} \\
              --secret-env-vars=USER,EMAIL,GITHUB_TOKEN,GH_TOKEN,ANTHROPIC_API_KEY \\
              --name 'Mobile Copilot Workspace'
            """,
        )
        self._write_pane_script(
            'claude',
            f"""
            exec env \\
              PATH={self._shell_quote(os.environ.get('PATH', ''))} \\
              TERM=xterm-256color \\
              BASH_SILENCE_DEPRECATION_WARNING=1 \\
              CLAUDE_CODE_HIDE_ACCOUNT_INFO=1 \\
              CLAUDE_CODE_HIDE_CWD=1 \\
              {self._shell_quote(self._claude)} \\
              --model sonnet \\
              --settings '{{"disableAllHooks":true}}' \\
              --strict-mcp-config --disable-slash-commands \\
              --name 'Claude Code Workspace'
            """,
        )
        opencode_home = self._tmpdir / 'opencode-home'
        (opencode_home / '.config/opencode').mkdir(parents=True, exist_ok=True)
        (opencode_home / '.config/opencode/tui.json').write_text('{"theme":"system"}\n')
        (opencode_home / '.config/opencode/cli.json').write_text('{"theme":{"mode":"system"}}\n')
        opencode_flags = _opencode_capture_flags(self._opencode)
        _configure_opencode_capture(self._opencode, opencode_home, opencode_flags)
        opencode_environment = ' '.join(
            self._shell_quote(argument)
            for argument in _opencode_capture_environment_arguments(opencode_home)
        )
        self._write_pane_script(
            'opencode',
            f"""
            exec env \\
              {opencode_environment} \\
              PATH={self._shell_quote(os.environ.get('PATH', ''))} \\
              TERM=xterm-256color \\
              {self._shell_quote(self._opencode)} \\
              {opencode_flags} \\
              --prompt 'Explain in two short bullets how a persistent SSH workspace helps when switching between phone and desktop. Keep the answer under 40 words. Do not use tools, read files, or search for images.'
            """,
        )
        for name in self._agent_executables:
            if name in ('copilot', 'claude', 'opencode'):
                continue
            command = self._shell_quote(self._agent_executables[name])
            if name == 'openclaw':
                command += ' tui'
            self._write_pane_script(name, f'exec {command}')
        self._start_monkeymux_windows()
        time.sleep(1)
        self._require_live_agent_windows()
        # Capture a real light-mode app screenshot before driving Copilot so the
        # seeded image is clearly the product UI (and contrasts in the dark TUI).
        self._capture_light_mode_demo_image()
        self._drive_copilot_start_screen()
        self._drive_claude_full_screen()
        self._require_live_agent_windows()
        self.reset_monkeymux()

    def _require_live_agent_windows(self) -> None:
        response = self._monkeymux_request({"type": "list_windows"})
        windows = response.get('windows')
        if not isinstance(windows, list):
            raise RuntimeError('MonkeyMux did not return live store agent windows.')
        by_name = {window.get('name'): window for window in windows
                   if isinstance(window, dict)}
        for name in self._agent_executables:
            pid = by_name.get(name, {}).get("panePid")
            if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
                raise RuntimeError(f"Live store agent pane is missing: {name}")
            try:
                os.kill(pid, 0)
            except PermissionError:
                pass  # The process exists but is not signalable by this user.
            except ProcessLookupError as error:
                raise RuntimeError(f"Store agent exited before capture: {name}") from error

    def _prepare_demo_dir(self) -> None:
        marker = self.demo_dir / '.monkeyssh-release-workspace'
        if self.demo_dir.exists():
            if not marker.exists():
                raise RuntimeError(
                    f'{self.demo_dir} already exists and was not created by this script.',
                )
            shutil.rmtree(self.demo_dir)
        self.demo_dir.mkdir(parents=True)
        marker.write_text('release screenshot demo workspace\n')
        (self.demo_dir / 'AGENTS.md').write_text(
            '\n'.join(
                [
                    '# Agent workspace',
                    '',
                    'Use this privacy-safe workspace for release screenshots.',
                    '',
                    '- Keep captures free of emails, usernames, hostnames, tokens, and private identifiers.',
                    '- Prefer concise checks that fit in a mobile terminal screenshot.',
                    '- Keep terminal output focused on SSH, MonkeyMux, agent, and store asset workflows.',
                    '- Show Copilot CLI reviewing a real light-mode MonkeySSH app screenshot.',
                    '',
                    'Windows:',
                    '1. copilot - GitHub Copilot CLI',
                    '2. claude  - Claude Code workspace',
                    '3. codex   - Codex CLI workspace',
                    '4. opencode - OpenCode CLI workspace',
                    '5. antigravity - Antigravity CLI workspace',
                    '6. pi - Pi workspace',
                    '7. hermes - Hermes workspace',
                    '8. openclaw - OpenClaw workspace',
                    '',
                ]
            )
        )
        (self.demo_dir / 'reconnect_plan.md').write_text(
            '\n'.join(
                [
                    '# SSH terminal reconnect plan',
                    '',
                    '- Verify keepalive settings detect dropped links promptly.',
                    '- Confirm MonkeyMux reattach restores the same shell, panes, and scrollback.',
                    '- Validate reconnect behavior after suspend, network change, and app resume.',
                    '- Keep logs free of account and host identifiers.',
                    '',
                ]
            )
        )
        (self.demo_dir / 'store_assets.md').write_text(
            '\n'.join(
                [
                    '# Store screenshot assets',
                    '',
                    '| Platform | Form factors | Scenes |',
                    '| --- | --- | --- |',
                    '| App Store | iPhone 6.9, iPad 13 | Copilot terminal, hosts, snippets, MonkeyMux selector, SFTP, Claude Code, native chat, Agent Management (Pro) |',
                    '| Google Play | Phone, 7-inch tablet, 10-inch tablet | Same scene order for production and private tracks |',
                    '',
                    'Validation checklist:',
                    '',
                    '- Capture from the normal MonkeySSH app, not a direct-mounted screen harness.',
                    '- Use a live SSH connection into this MonkeyMux workspace.',
                    '- Avoid subscription or checkout screens.',
                    '- Scan visible output for emails, usernames, tokens, and private identifiers.',
                    '',
                    '',
                ]
            )
        )

    def _capture_light_mode_demo_image(self) -> None:
        """Capture a real light-mode MonkeySSH hosts screenshot for Copilot."""
        # Prefer a device from the requested platform so android-only runs do not
        # require an iOS simulator.
        if self._seed_platform == 'android':
            target = TARGETS['android_phone']
        else:
            target = TARGETS['ios_phone']
        output_path = self.demo_dir / COPILOT_DEMO_IMAGE_NAME
        print(
            f'Capturing light-mode demo image on {target.name} at {output_path}...',
        )
        device_id = _prepare_device(target)

        dart_defines = _capture_defines(target, self) + [
            '--dart-define=STORE_SCREENSHOT_THEME_MODE=light',
            '--dart-define=STORE_SCREENSHOT_LIGHT_DEMO_IMAGE=true',
            f'--dart-define=STORE_SCREENSHOT_LIGHT_DEMO_OUTPUT={output_path}',
            '--dart-define=STORE_SCREENSHOT_HIDE_KEYBOARD_TOOLBAR=true',
            '--dart-define=STORE_SCREENSHOT_SCENE_HOLD_MS=1800',
        ]
        with _android_display_override(target, device_id):
            _run_flutter_capture(target, device_id, dart_defines, capture_delay=0.5)

        if not output_path.is_file() or output_path.stat().st_size < 10_000:
            raise RuntimeError(
                f'Light-mode demo image was not written: {output_path}',
            )

        # Full-bleed phone captures are too tall for Copilot's inline preview.
        # Crop tightly to the brand header + host rows (the high-signal area on
        # the hosts screen), boost contrast so light UI survives Kitty
        # downscaling, and frame it on a dark card.
        with Image.open(output_path) as image:
            rgb = image.convert('RGB')
            width, height = rgb.size
            # Empirically matches the hosts screen: logo/title, "hosts" heading,
            # Add Host, and the three seeded host rows — without the empty
            # lower half that collapses to a blank mint slab in the TUI.
            top = int(height * 0.11)
            bottom = int(height * 0.42)
            left = int(width * 0.05)
            right = int(width * 0.95)
            cropped = rgb.crop((left, top, right, max(top + 1, bottom)))

            # Make light-mode UI pop when nested inside a dark terminal capture.
            cropped = ImageEnhance.Contrast(cropped).enhance(1.18)
            cropped = ImageEnhance.Sharpness(cropped).enhance(1.25)
            cropped = ImageEnhance.Color(cropped).enhance(1.08)

            # Keep the attachment short enough that narrow phone captures show
            # substantial app content instead of only the bottom of the image.
            max_width = 640
            if cropped.width > max_width:
                ratio = max_width / cropped.width
                cropped = cropped.resize(
                    (max_width, max(1, int(cropped.height * ratio))),
                    Image.Resampling.LANCZOS,
                )

            border = 16
            frame = Image.new(
                'RGB',
                (cropped.width + border * 2, cropped.height + border * 2),
                (12, 16, 28),
            )
            frame.paste(cropped, (border, border))
            draw = ImageDraw.Draw(frame)
            draw.rectangle(
                (
                    border - 2,
                    border - 2,
                    border + cropped.width + 1,
                    border + cropped.height + 1,
                ),
                outline=(64, 196, 255),
                width=3,
            )
            frame.save(output_path, format='PNG', optimize=True)
            # Keep a debug copy for local inspection of what Copilot will attach.
            debug_copy = Path('/tmp') / 'monkeyssh-light-mode-demo.png'
            frame.save(debug_copy, format='PNG', optimize=True)

            # Keep PNG bytes (not JPEG) so the in-app paste filename image.png
            # matches the payload Copilot CLI attaches.
            with tempfile.NamedTemporaryFile(suffix='.png', delete=False) as png_buffer:
                png_path = Path(png_buffer.name)
            try:
                # Shrink slightly for argv-friendly dart-defines while staying PNG.
                paste = frame
                paste_max_width = 720
                if paste.width > paste_max_width:
                    ratio = paste_max_width / paste.width
                    paste = paste.resize(
                        (paste_max_width, max(1, int(paste.height * ratio))),
                        Image.Resampling.LANCZOS,
                    )
                paste.save(png_path, format='PNG', optimize=True)
                self.demo_image_b64 = base64.b64encode(png_path.read_bytes()).decode()
            finally:
                png_path.unlink(missing_ok=True)
        print(
            f'Light-mode demo image ready '
            f'({output_path.stat().st_size} bytes PNG, '
            f'{len(self.demo_image_b64 or "")} base64 chars for paste); '
            f'debug copy at {debug_copy}',
        )

    def _remove_demo_dir(self) -> None:
        marker = self.demo_dir / '.monkeyssh-release-workspace'
        if marker.exists():
            shutil.rmtree(self.demo_dir, ignore_errors=True)

    def _start_monkeymux_windows(self) -> None:
        self._monkeymux_process = subprocess.Popen(
            [
                str(self._monkeymux),
                'serve',
                '--session',
                self.mux_session,
                '--cwd',
                str(self.demo_dir),
                '--name',
                'copilot',
                '--command',
                str(self._tmpdir / 'copilot-pane.sh'),
            ],
            env=self._monkeymux_env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
            start_new_session=True,
        )
        self._monkeymux_control = self._open_monkeymux_control()
        self._refresh_monkeymux_windows()
        for window in self._agent_executables:
            if window == 'copilot':
                continue
            response = self._monkeymux_request(
                {
                    'type': 'create_window',
                    'name': window,
                    'cwd': str(self.demo_dir),
                    'command': str(self._tmpdir / f'{window}-pane.sh'),
                }
            )
            snapshot = response.get('window')
            if isinstance(snapshot, dict) and isinstance(snapshot.get('id'), str):
                self._window_ids[window] = snapshot['id']
                self._remember_monkeymux_window_process_group(snapshot)
        self.reset_monkeymux()

    def _write_pane_script(self, window: str, body: str) -> None:
        script = self._tmpdir / f'{window}-pane.sh'
        script.write_text(
            '\n'.join(
                [
                    '#!/bin/bash',
                    'set -e',
                    'export BASH_SILENCE_DEPRECATION_WARNING=1',
                    f'cd {self._shell_quote(str(self.demo_dir))}',
                    body.strip(),
                    '',
                ]
            )
        )
        os.chmod(script, 0o700)

    def _drive_copilot_start_screen(self) -> None:
        time.sleep(4)
        self._monkeymux_send_keys('copilot', 'Enter')
        time.sleep(8)
        self._wait_for_copilot_ready()
        self._drive_copilot_image_review()
        self._assert_pane_privacy_safe('copilot')

    def _wait_for_copilot_ready(self) -> None:
        deadline = time.time() + 30
        text = ''
        while time.time() < deadline:
            text = self._capture_visible_pane('copilot')
            if _visible_text_contains_marker_group(
                text,
                COPILOT_READY_MARKER_GROUPS,
            ):
                return
            time.sleep(1)
        raise RuntimeError(
            'copilot pane did not show the Copilot prompt. '
            f'Last visible pane text:\n{text.strip()[-1000:]}',
        )

    def _drive_copilot_image_review(self) -> None:
        image_path = self.demo_dir / COPILOT_DEMO_IMAGE_NAME
        if not image_path.is_file():
            raise RuntimeError(f'Missing Copilot demo image: {image_path}')
        # Copilot recognizes an image path as an attachment only when it arrives
        # as a terminal paste. A plain injected filename is treated as prompt
        # text and the model cannot see or render the image.
        self._monkeymux_send_literal(
            'copilot',
            f'\x1b[200~{COPILOT_DEMO_IMAGE_NAME}\x1b[201~',
        )
        time.sleep(2)
        prompt = (
            'Which servers are saved here? How do I add another one? '
            'Use only the screenshot. Reply in two short bullets, under '
            '35 words. Do not run tools or read files.'
        )
        self._monkeymux_send_literal('copilot', prompt)
        # Let the CLI finish processing the text event before submitting it.
        # Recent Copilot builds can consume an immediate Enter with that event.
        time.sleep(1)
        self._monkeymux_send_keys('copilot', 'Enter')
        self._wait_for_copilot_image_display()

    def _wait_for_copilot_image_display(self) -> None:
        deadline = time.time() + 90
        last_text = ''
        while time.time() < deadline:
            raw = self._capture_monkeymux_attach_replay()
            text = _strip_terminal_output(raw.decode(errors='ignore'))
            last_text = text
            # Require a real Kitty graphics transmission. Prompt echo alone is
            # not enough — the submitted text already contains the image name.
            if b'\x1b_G' in raw:
                # Hold briefly so the inline image finishes painting before
                # screenshot/video capture starts from this settled pane.
                time.sleep(3)
                return
            time.sleep(1)
        raise RuntimeError(
            'copilot pane did not emit Kitty graphics for the light-mode '
            'app screenshot. '
            f'Last visible pane text:\n{last_text.strip()[-1000:]}',
        )

    def _drive_claude_full_screen(self) -> None:
        self._drive_claude_to_ready_prompt()
        self._monkeymux_send_keys('claude', 'C-l')
        time.sleep(2)
        self._drive_claude_to_ready_prompt()
        self._monkeymux_send_literal(
            'claude',
            'Explain how MonkeyMux keeps an SSH workspace useful when a phone '
            'loses its connection. Use two short bullets, under 40 words total. '
            'Do not use tools or read files.',
        )
        self._monkeymux_send_keys('claude', 'Enter')
        deadline = time.time() + 120
        while time.time() < deadline:
            text = self._capture_visible_pane('claude')
            if _claude_response_ready(text):
                self._assert_pane_privacy_safe('claude', allow_billing_label=True)
                return
            time.sleep(1)
        raise RuntimeError('Claude Code did not finish its live store-demo response.')

    def _drive_claude_to_ready_prompt(self) -> None:
        deadline = time.time() + 90
        while time.time() < deadline:
            text = self._capture_visible_pane('claude')
            if any(_visible_text_contains_marker(text.lower(), marker) for marker in (
                'authentication rejected', 'invalid api key', 'not logged in',
            )):
                raise RuntimeError(
                    'Claude Code capture authentication failed; check the CLI login '
                    'and any ANTHROPIC_API_KEY override before retrying.',
                )
            if _claude_prompt_ready(text):
                return
            if _visible_text_contains_marker(text, 'Choose the text style'):
                self._monkeymux_send_keys('claude', 'Enter')
            elif _visible_text_contains_marker(text, 'Detected a custom API key'):
                self._monkeymux_send_keys('claude', 'Up', 'Enter')
            elif _visible_text_contains_marker(text, 'Yes, I trust this folder'):
                # Newer Claude versions default to No, exit. Only trust the
                # disposable workspace created and owned by this generator.
                if re.search(r'❯\s*No,\s*exit', _strip_terminal_output(text)):
                    self._monkeymux_send_keys('claude', 'Down')
                self._monkeymux_send_keys('claude', 'Enter')
            elif _visible_text_contains_marker(text, 'Press Ente'):
                self._monkeymux_send_keys('claude', 'Enter')
            time.sleep(1)
        raise RuntimeError('claude pane did not show the Claude Code prompt.')

    def _copilot_settings_path(self) -> Path:
        return Path.home() / '.copilot' / 'settings.json'

    def _read_copilot_settings(self) -> dict[str, object]:
        settings_path = self._copilot_settings_path()
        if not settings_path.exists():
            return {}
        data = json.loads(settings_path.read_text())
        if not isinstance(data, dict):
            raise ValueError(f'Copilot settings is not an object: {settings_path}')
        return data

    def _write_copilot_settings(self, data: dict[str, object]) -> None:
        settings_path = self._copilot_settings_path()
        settings_path.parent.mkdir(parents=True, exist_ok=True)
        settings_path.write_text(json.dumps(data, indent=2) + '\n')

    def _disable_copilot_streamer_mode_for_capture(self, *, required: bool) -> None:
        """Turn streamer mode off for capture while remembering the prior value."""
        try:
            data = self._read_copilot_settings()
            if 'streamerMode' in data:
                self._copilot_streamer_mode_was_set = True
                previous = data.get('streamerMode')
                self._previous_copilot_streamer_mode = (
                    previous if isinstance(previous, bool) else None
                )
            else:
                self._copilot_streamer_mode_was_set = False
                self._previous_copilot_streamer_mode = None
            if data.get('streamerMode') is False:
                print('Copilot CLI streamer mode already off')
                return
            data['streamerMode'] = False
            self._write_copilot_settings(data)
            print(
                'Temporarily disabled Copilot CLI streamer mode for store capture '
                '(will restore on exit)',
            )
        except (OSError, json.JSONDecodeError, TypeError, ValueError) as error:
            message = f'Could not disable Copilot streamer mode: {error}'
            if required:
                raise RuntimeError(message) from error
            _warn_cleanup(message)

    def _restore_copilot_streamer_mode(self) -> None:
        """Restore the developer's original Copilot streamerMode setting."""
        try:
            data = self._read_copilot_settings()
            if self._copilot_streamer_mode_was_set:
                if self._previous_copilot_streamer_mode is None:
                    data.pop('streamerMode', None)
                else:
                    data['streamerMode'] = self._previous_copilot_streamer_mode
            else:
                # Setting was absent before the run; leave capture-forced false
                # only if we created the key. Prefer removing it to avoid a
                # permanent config change when it was previously unset.
                data.pop('streamerMode', None)
            if data:
                self._write_copilot_settings(data)
            elif self._copilot_settings_path().exists() and not data:
                # Empty object after removing the only key — keep a valid file.
                self._write_copilot_settings({})
            print('Restored Copilot CLI streamer mode setting after store capture')
        except (OSError, json.JSONDecodeError, TypeError, ValueError) as error:
            _warn_cleanup(f'Could not restore Copilot streamer mode: {error}')

    def _assert_pane_privacy_safe(
        self,
        window: str,
        *,
        allow_billing_label: bool = False,
    ) -> None:
        text = self._capture_visible_pane(window)
        if window == 'copilot':
            text = _text_after_last_visible_markers(
                text,
                COPILOT_PRIVACY_STRIP_MARKERS,
            )
        elif window == 'claude':
            text = _text_after_last_visible_marker(text, 'Claude Code')
        private_patterns = [
            (r'[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', 'email'),
            (
                r'(?:ghp_|github_pat_)[A-Za-z0-9_\-]+|'
                r'sk-[A-Za-z0-9_\-]+',
                'token',
            ),
            (re.escape(str(Path.home())), 'home directory'),
            (rf'\b{re.escape(self.username)}\b', 'local username'),
            (r'\bDavid\b', 'account display name'),
            (r'\bOrganization\s*:', 'account organization'),
            (r'ANTHROPIC_API_KEY', 'API key environment label'),
        ]
        if not allow_billing_label:
            private_patterns.append(
                (r'API\s+Usage\s+Billing|Account\s+|Billing', 'billing banner'),
            )
        for pattern, label in private_patterns:
            if re.search(pattern, text, flags=re.IGNORECASE):
                raise RuntimeError(
                    f'{window} pane still shows {label}; refusing to capture store screenshot.',
                )

    def _capture_visible_pane(self, window: str) -> str:
        self._monkeymux_select(window)
        output = self._capture_monkeymux_attach_replay()
        return _strip_terminal_output(output.decode(errors='ignore'))

    def _monkeymux_send_keys(self, window: str, *keys: str) -> None:
        try:
            payload = ''.join(KEY_BYTES[key] for key in keys)
        except KeyError as error:
            raise RuntimeError(f'Unsupported MonkeyMux key: {error.args[0]}') from error
        self._monkeymux_inject(window, payload)

    def _monkeymux_send_literal(self, window: str, text: str) -> None:
        self._monkeymux_inject(window, text)

    def _monkeymux_inject(self, window: str, data: str) -> None:
        window_id = self._window_id(window)
        self._monkeymux_request(
            {'type': 'inject_input', 'windowId': window_id, 'data': data}
        )

    def _monkeymux_select(self, window: str) -> None:
        self._monkeymux_request(
            {'type': 'select_window', 'windowId': self._window_id(window)}
        )

    def _window_id(self, window: str) -> str:
        window_id = self._window_ids.get(window)
        if window_id is not None:
            return window_id
        self._refresh_monkeymux_windows()
        window_id = self._window_ids.get(window)
        if window_id is None:
            raise RuntimeError(f'MonkeyMux window not found: {window}')
        return window_id

    def _refresh_monkeymux_windows(self) -> None:
        response = self._monkeymux_request({'type': 'list_windows'})
        windows = response.get('windows')
        if not isinstance(windows, list):
            raise RuntimeError('MonkeyMux did not return a window list.')
        self._window_ids = {
            window['name']: window['id']
            for window in windows
            if isinstance(window, dict)
            and isinstance(window.get('name'), str)
            and isinstance(window.get('id'), str)
        }
        for window in windows:
            if isinstance(window, dict):
                self._remember_monkeymux_window_process_group(window)

    def _remember_monkeymux_window_process_group(
        self,
        window: dict[str, object],
    ) -> None:
        pane_pid = window.get('panePid')
        if isinstance(pane_pid, int) and pane_pid > 1:
            self._owned_monkeymux_process_groups.add(pane_pid)

    def _open_monkeymux_control(self) -> _MonkeyMuxControl:
        deadline = time.time() + 10
        last_error: Exception | None = None
        while time.time() < deadline:
            if (
                self._monkeymux_process is not None
                and self._monkeymux_process.poll() is not None
            ):
                raise RuntimeError('MonkeyMux server exited before accepting control.')
            try:
                return _MonkeyMuxControl(
                    self._monkeymux,
                    self.mux_session,
                    self._monkeymux_env,
                )
            except RuntimeError as error:
                last_error = error
                time.sleep(0.2)
        raise RuntimeError(
            f'Timed out waiting for MonkeyMux control: {last_error}'
        ) from last_error

    def _monkeymux_request(self, message: dict[str, object]) -> dict[str, object]:
        if self._monkeymux_control is None:
            raise RuntimeError('MonkeyMux control is not connected.')
        return self._monkeymux_control.request(message)

    def _capture_monkeymux_attach_replay(self) -> bytes:
        master_fd = -1
        slave_fd = -1
        process: subprocess.Popen[bytes] | None = None
        try:
            master_fd, slave_fd = pty.openpty()
            _set_pty_size(slave_fd, rows=40, columns=120)
            process = subprocess.Popen(
                [
                    str(self._monkeymux),
                    'attach',
                    '--update-policy',
                    'never',
                    self.mux_session,
                ],
                env=self._monkeymux_env,
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                close_fds=True,
                text=False,
            )
            os.close(slave_fd)
            slave_fd = -1
            flags = fcntl.fcntl(master_fd, fcntl.F_GETFL)
            fcntl.fcntl(master_fd, fcntl.F_SETFL, flags | os.O_NONBLOCK)

            chunks: list[bytes] = []
            deadline = time.time() + 2.0
            last_data_at: float | None = None
            while time.time() < deadline:
                timeout = min(0.2, max(deadline - time.time(), 0))
                readable, _, _ = select.select([master_fd], [], [], timeout)
                if not readable:
                    if last_data_at is not None and time.time() - last_data_at > 0.25:
                        break
                    continue
                try:
                    chunk = os.read(master_fd, 65536)
                except BlockingIOError:
                    continue
                except OSError:
                    break
                if not chunk:
                    break
                chunks.append(chunk)
                last_data_at = time.time()
            return b''.join(chunks)
        finally:
            if slave_fd >= 0:
                os.close(slave_fd)
            if master_fd >= 0:
                os.close(master_fd)
            if process is not None:
                _terminate_process(process, timeout=5)

    @staticmethod
    def _shell_quote(value: str) -> str:
        return "'" + value.replace("'", "'\"'\"'") + "'"

    def _teardown_monkeymux(self, *, unregister: bool = False) -> None:
        self._collect_monkeymux_window_process_groups()
        control = self._monkeymux_control
        self._monkeymux_control = None
        if control is not None:
            try:
                control.request({'type': 'shutdown'}, timeout=2)
            except RuntimeError as error:
                _warn_cleanup(f'MonkeyMux shutdown request failed: {error}')
            control.close()
        if self._monkeymux_process is not None:
            _terminate_process(
                self._monkeymux_process,
                timeout=5,
                process_group=True,
            )
            self._monkeymux_process = None
        _terminate_process_groups(self._owned_monkeymux_process_groups)
        self._owned_monkeymux_process_groups.clear()
        self._run_monkeymux_gc()
        if unregister:
            self._unregister_monkeymux_session()

    def _collect_monkeymux_window_process_groups(self) -> None:
        control = self._monkeymux_control
        if control is None:
            return
        try:
            response = control.request({'type': 'list_windows'}, timeout=2)
        except RuntimeError as error:
            _warn_cleanup(f'Could not list MonkeyMux windows for cleanup: {error}')
            return
        windows = response.get('windows')
        if not isinstance(windows, list):
            return
        for window in windows:
            if isinstance(window, dict):
                self._remember_monkeymux_window_process_group(window)

    def _cleanup_registered_monkeymux_sessions(self) -> None:
        def cleanup(
            entries: list[MonkeyMuxSessionRegistryEntry],
        ) -> list[MonkeyMuxSessionRegistryEntry]:
            remaining: list[MonkeyMuxSessionRegistryEntry] = []
            for entry in entries:
                session = entry.session
                is_stale_screenshot_session = session.startswith(
                    'monkeyssh-store-',
                ) and not _is_registry_entry_owner_alive(entry)
                if session == self.mux_session or is_stale_screenshot_session:
                    cleaned = _shutdown_monkeymux_session(
                        self._monkeymux,
                        session,
                        self._monkeymux_env,
                    )
                    if not cleaned:
                        remaining.append(entry)
                    continue
                remaining.append(entry)
            return remaining

        _update_registered_monkeymux_sessions(cleanup)
        self._run_monkeymux_gc()

    def _register_monkeymux_session(self) -> None:
        entry = MonkeyMuxSessionRegistryEntry(
            session=self.mux_session,
            owner_pid=os.getpid(),
            owner_start_time=_process_start_time(os.getpid()),
            registered_at=time.time(),
        )

        def register(
            entries: list[MonkeyMuxSessionRegistryEntry],
        ) -> list[MonkeyMuxSessionRegistryEntry]:
            return [
                existing
                for existing in entries
                if existing.session != self.mux_session
            ] + [entry]

        _update_registered_monkeymux_sessions(register)

    def _unregister_monkeymux_session(self) -> None:
        def unregister(
            entries: list[MonkeyMuxSessionRegistryEntry],
        ) -> list[MonkeyMuxSessionRegistryEntry]:
            return [
                entry
                for entry in entries
                if entry.session != self.mux_session
            ]

        _update_registered_monkeymux_sessions(unregister)

    def _run_monkeymux_gc(self) -> None:
        result = subprocess.run(
            [str(self._monkeymux), 'gc'],
            env=self._monkeymux_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            _warn_cleanup(f'MonkeyMux gc failed: {result.stderr.strip()}')

    def _stop_sshd(self) -> None:
        if self._process is None:
            return
        if self._process.poll() is None:
            self._process.terminate()
            try:
                self._process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self._process.kill()
                self._process.wait(timeout=10)


class _MonkeyMuxControl:
    def __init__(self, executable: Path, session: str, env: dict[str, str]) -> None:
        self._process = subprocess.Popen(
            [str(executable), 'control', '--json', session],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
        self._responses: queue.Queue[dict[str, object] | Exception] = queue.Queue()
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._counter = 0
        self._reader.start()
        try:
            self._wait_for_hello()
        except BaseException:
            self.close()
            raise

    def request(
        self,
        message: dict[str, object],
        *,
        timeout: float = 10,
    ) -> dict[str, object]:
        if self._process.stdin is None:
            raise RuntimeError('MonkeyMux control stdin is unavailable.')
        if self._process.poll() is not None:
            raise RuntimeError('MonkeyMux control process exited.')
        self._counter += 1
        request_id = f'capture-{os.getpid()}-{self._counter}'
        payload = {'id': request_id, **message}
        try:
            self._process.stdin.write(json.dumps(payload) + '\n')
            self._process.stdin.flush()
        except (OSError, ValueError) as error:
            raise RuntimeError(f'MonkeyMux control pipe failed: {error}') from error

        deadline = time.time() + timeout
        while time.time() < deadline:
            response = self._read_response(max(deadline - time.time(), 0.1))
            if response.get('id') != request_id:
                continue
            if response.get('status') == 'error':
                raise RuntimeError(
                    str(response.get('error') or 'MonkeyMux control request failed.')
                )
            return response
        raise RuntimeError(f'MonkeyMux control request timed out: {message.get("type")}')

    def close(self) -> None:
        try:
            if self._process.stdin is not None:
                self._process.stdin.close()
        except OSError:
            pass  # The process already exited; it is still reaped below.
        finally:
            _terminate_process(self._process, timeout=2)
            self._reader.join(timeout=1)

    def _wait_for_hello(self) -> None:
        deadline = time.time() + 2
        while time.time() < deadline:
            response = self._read_response(max(deadline - time.time(), 0.1))
            if response.get('type') == 'hello' and response.get('status') == 'ok':
                return
        raise RuntimeError('MonkeyMux control did not send hello.')

    def _read_response(self, timeout: float) -> dict[str, object]:
        try:
            response = self._responses.get(timeout=timeout)
        except queue.Empty as error:
            if self._process.poll() is not None:
                raise RuntimeError('MonkeyMux control process exited.') from error
            raise RuntimeError('Timed out reading MonkeyMux control output.') from error
        if isinstance(response, Exception):
            raise response
        return response

    def _read_loop(self) -> None:
        if self._process.stdout is None:
            self._responses.put(RuntimeError('MonkeyMux control stdout is unavailable.'))
            return
        for line in self._process.stdout:
            try:
                decoded = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(decoded, dict):
                self._responses.put(decoded)
        self._responses.put(RuntimeError('MonkeyMux control closed stdout.'))


def _monkeymux_platform_key() -> str:
    system = platform.system().lower()
    machine = platform.machine().lower()
    os_name = {
        'darwin': 'darwin',
        'linux': 'linux',
    }.get(system)
    arch = {
        'amd64': 'amd64',
        'x86_64': 'amd64',
        'arm64': 'arm64',
        'aarch64': 'arm64',
    }.get(machine)
    if os_name is None or arch is None:
        raise RuntimeError(f'MonkeyMux is not bundled for {system}-{machine}.')
    return f'{os_name}-{arch}'


# Cell size the capture's attach terminal reports, like a real terminal's pty.
# MonkeyMux passes it on to window ptys, and Copilot CLI 1.0.106+ draws inline
# images with Kitty direct placements only when it can read a cell size.
ATTACH_CELL_PIXEL_SIZE = (10, 20)


def _set_pty_size(fd: int, *, rows: int, columns: int) -> None:
    cell_width, cell_height = ATTACH_CELL_PIXEL_SIZE
    fcntl.ioctl(
        fd,
        termios.TIOCSWINSZ,
        struct.pack('HHHH', rows, columns, columns * cell_width, rows * cell_height),
    )


def _strip_terminal_output(text: str) -> str:
    text = _latest_visible_screen_text(text)
    stripped = ANSI_ESCAPE_PATTERN.sub('', text)
    stripped = stripped.replace('\r\n', '\n').replace('\r', '\n')
    return ''.join(
        character
        if character in ('\n', '\t') or ord(character) >= 32
        else ' '
        for character in stripped
    )


def _latest_visible_screen_text(text: str) -> str:
    latest_end = -1
    for sequence in CLEAR_SCREEN_SEQUENCES:
        index = text.rfind(sequence)
        if index >= 0:
            latest_end = max(latest_end, index + len(sequence))
    return text[latest_end:] if latest_end >= 0 else text


def _visible_text_contains_marker(text: str, marker: str) -> bool:
    if marker in text:
        return True
    compact_text = re.sub(r'\s+', '', text)
    compact_marker = re.sub(r'\s+', '', marker)
    return compact_marker in compact_text


def _claude_prompt_ready(text: str) -> bool:
    # Claude 2.1.270 replaced the shortcuts footer with an agent-navigation
    # hint. Require the application header and an input/footer marker, while
    # excluding setup screens that also mention Claude Code.
    if any(_visible_text_contains_marker(text, marker) for marker in (
        'Yes, I trust this folder', 'Choose the text style',
        'Detected a custom API key',
    )):
        return False
    return _visible_text_contains_marker(text, 'Claude Code') and (
        _visible_text_contains_marker(text, 'shortcuts')
        or ('❯' in text and _visible_text_contains_marker(text, 'Claude Code Workspace'))
    )


def _claude_response_ready(text: str) -> bool:
    return (
        _claude_prompt_ready(text)
        and any(marker in text for marker in ('⏺', '●'))
        and _visible_text_contains_marker(text, '· done')
        and not _visible_text_contains_marker(text.lower(), 'esc to interrupt')
    )


def _visible_text_contains_marker_group(
    text: str,
    marker_groups: tuple[tuple[str, ...], ...],
) -> bool:
    return any(
        all(_visible_text_contains_marker(text, marker) for marker in marker_group)
        for marker_group in marker_groups
    )


def _text_after_last_visible_marker(text: str, marker: str) -> str:
    index = text.rfind(marker)
    if index >= 0:
        return text[index:]
    compact_text = re.sub(r'\s+', '', text)
    compact_marker = re.sub(r'\s+', '', marker)
    compact_index = compact_text.rfind(compact_marker)
    if compact_index >= 0:
        return compact_text[compact_index:]
    return text


def _text_after_last_visible_markers(text: str, markers: tuple[str, ...]) -> str:
    matches = [
        candidate
        for marker in markers
        if (candidate := _text_after_last_visible_marker(text, marker)) != text
    ]
    if not matches:
        return text
    return min(matches, key=len)


def _terminate_process(
    process: subprocess.Popen,
    *,
    timeout: float,
    process_group: bool = False,
) -> None:
    if process.poll() is not None:
        return
    _signal_process(process, signal.SIGTERM, process_group=process_group)
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        _signal_process(process, signal.SIGKILL, process_group=process_group)
        process.wait(timeout=timeout)


def _signal_process(
    process: subprocess.Popen,
    sig: signal.Signals,
    *,
    process_group: bool,
) -> None:
    if not process_group:
        process.send_signal(sig)
        return
    try:
        process_group_id = os.getpgid(process.pid)
    except ProcessLookupError:
        return
    if process_group_id == os.getpgrp():
        process.send_signal(sig)
        return
    try:
        os.killpg(process_group_id, sig)
    except ProcessLookupError:
        return


def _shutdown_monkeymux_session(
    executable: Path,
    session: str,
    env: dict[str, str],
) -> bool:
    control: _MonkeyMuxControl | None = None
    process_groups: set[int] = set()
    try:
        control = _MonkeyMuxControl(executable, session, env)
    except RuntimeError:
        return True
    try:
        response = control.request({'type': 'list_windows'}, timeout=2)
        windows = response.get('windows')
        if isinstance(windows, list):
            process_groups = _monkeymux_window_process_groups(windows)
        control.request({'type': 'shutdown'}, timeout=2)
    except RuntimeError as error:
        _warn_cleanup(f'Could not shut down stale MonkeyMux workspace {session}: {error}')
        _terminate_process_groups(process_groups)
        return False
    finally:
        if control is not None:
            control.close()

    if not _wait_for_monkeymux_session_exit(executable, session, env, timeout=5):
        _warn_cleanup(f'MonkeyMux workspace {session} did not exit after shutdown.')
        _terminate_process_groups(process_groups)
        return _wait_for_monkeymux_session_exit(executable, session, env, timeout=2)
    _terminate_process_groups(process_groups)
    return True


def _wait_for_monkeymux_session_exit(
    executable: Path,
    session: str,
    env: dict[str, str],
    *,
    timeout: float,
) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            control = _MonkeyMuxControl(executable, session, env)
        except RuntimeError:
            return True
        control.close()
        time.sleep(0.1)
    return False


def _monkeymux_window_process_groups(windows: list[object]) -> set[int]:
    process_groups: set[int] = set()
    for window in windows:
        if not isinstance(window, dict):
            continue
        pane_pid = window.get('panePid')
        if isinstance(pane_pid, int) and pane_pid > 1:
            process_groups.add(pane_pid)
    return process_groups


def _terminate_process_groups(process_groups: set[int]) -> None:
    live_groups = set(process_groups)
    if not live_groups:
        return
    if _wait_for_process_groups_exit(live_groups, timeout=2):
        return
    for sig, timeout in (
        (signal.SIGTERM, 2),
        (signal.SIGKILL, 2),
    ):
        for process_group_id in list(live_groups):
            _signal_process_group(process_group_id, sig)
        if _wait_for_process_groups_exit(live_groups, timeout=timeout):
            return
    _warn_cleanup(
        'Some MonkeyMux window process groups did not exit: '
        f'{", ".join(str(pid) for pid in sorted(live_groups))}',
    )


def _wait_for_process_groups_exit(process_groups: set[int], *, timeout: float) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        live_process_groups = {
            pid for pid in process_groups if _is_process_group_running(pid)
        }
        process_groups.intersection_update(live_process_groups)
        if not process_groups:
            return True
        time.sleep(0.1)
    live_process_groups = {
        pid for pid in process_groups if _is_process_group_running(pid)
    }
    process_groups.intersection_update(live_process_groups)
    return not process_groups


def _is_process_group_running(process_group_id: int) -> bool:
    if process_group_id <= 1 or process_group_id == os.getpgrp():
        return False
    try:
        os.killpg(process_group_id, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _signal_process_group(process_group_id: int, sig: signal.Signals) -> None:
    if process_group_id <= 1:
        return
    if process_group_id == os.getpgrp():
        _warn_cleanup(f'Refusing to signal current process group {process_group_id}.')
        return
    try:
        os.killpg(process_group_id, sig)
    except ProcessLookupError:
        return
    except PermissionError as error:
        _warn_cleanup(f'Could not signal process group {process_group_id}: {error}')


def _monkeymux_session_registry_path() -> Path:
    state_home = os.environ.get('XDG_STATE_HOME')
    root = Path(state_home) if state_home else Path.home() / '.local/state'
    return root / 'monkeyssh' / 'store-screenshots' / 'monkeymux-sessions.json'


def _monkeymux_session_registry_lock_path() -> Path:
    registry_path = _monkeymux_session_registry_path()
    return registry_path.with_name(f'{registry_path.name}.lock')


def _update_registered_monkeymux_sessions(update):
    registry_path = _monkeymux_session_registry_path()
    lock_path = _monkeymux_session_registry_lock_path()
    try:
        registry_path.parent.mkdir(parents=True, exist_ok=True)
        with lock_path.open('a+') as lock_file:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
            entries = _read_registered_monkeymux_sessions_unlocked(registry_path)
            updated_entries = update(entries)
            _write_registered_monkeymux_sessions_unlocked(
                registry_path,
                updated_entries,
            )
            return updated_entries
    except OSError as error:
        _warn_cleanup(f'Could not update MonkeyMux workspace registry: {error}')
        return []


def _read_registered_monkeymux_sessions_unlocked(
    path: Path,
) -> list[MonkeyMuxSessionRegistryEntry]:
    if not path.exists():
        return []
    try:
        payload = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        _warn_cleanup(f'Could not read MonkeyMux workspace registry: {error}')
        return []
    if not isinstance(payload, list):
        return []
    entries: list[MonkeyMuxSessionRegistryEntry] = []
    for item in payload:
        entry = _decode_registry_entry(item)
        if entry is not None:
            entries.append(entry)
    return entries


def _decode_registry_entry(item: object) -> MonkeyMuxSessionRegistryEntry | None:
    if isinstance(item, str) and item.strip():
        return MonkeyMuxSessionRegistryEntry(session=item.strip())
    if not isinstance(item, dict):
        return None
    session = item.get('session')
    if not isinstance(session, str) or not session.strip():
        return None
    return MonkeyMuxSessionRegistryEntry(
        session=session.strip(),
        owner_pid=_int_or_none(item.get('ownerPid')),
        owner_start_time=_int_or_none(item.get('ownerStartTime')),
        registered_at=float_or_none(item.get('registeredAt')),
    )


def _write_registered_monkeymux_sessions_unlocked(
    path: Path,
    entries: list[MonkeyMuxSessionRegistryEntry],
) -> None:
    unique_entries = _unique_registry_entries(entries)
    if not unique_entries:
        path.unlink(missing_ok=True)
        return

    payload = [entry.to_json() for entry in unique_entries]
    temp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            'w',
            dir=path.parent,
            prefix=f'{path.name}.',
            suffix='.tmp',
            delete=False,
        ) as temp_file:
            temp_path = Path(temp_file.name)
            json.dump(payload, temp_file, indent=2)
            temp_file.write('\n')
            temp_file.flush()
            os.fsync(temp_file.fileno())
        os.replace(temp_path, path)
    finally:
        if temp_path is not None and temp_path.exists():
            temp_path.unlink()


def _unique_registry_entries(
    entries: list[MonkeyMuxSessionRegistryEntry],
) -> list[MonkeyMuxSessionRegistryEntry]:
    unique_by_session: dict[str, MonkeyMuxSessionRegistryEntry] = {}
    for entry in entries:
        unique_by_session[entry.session] = entry
    return [
        unique_by_session[session]
        for session in sorted(unique_by_session)
    ]


def _is_registry_entry_owner_alive(entry: MonkeyMuxSessionRegistryEntry) -> bool:
    owner_pid = entry.owner_pid
    if owner_pid is None or owner_pid <= 1:
        return False
    try:
        os.kill(owner_pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    if entry.owner_start_time is None:
        return True
    current_start_time = _process_start_time(owner_pid)
    if current_start_time is None:
        return True
    return current_start_time == entry.owner_start_time


def _process_start_time(pid: int) -> int | None:
    try:
        result = subprocess.run(
            ['ps', '-o', 'lstart=', '-p', str(pid)],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            check=False,
            timeout=1,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    value = result.stdout.strip()
    if not value:
        return None
    try:
        return int(time.mktime(time.strptime(value, '%a %b %d %H:%M:%S %Y')))
    except ValueError:
        return None


def _int_or_none(value: object) -> int | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, str):
        try:
            return int(value)
        except ValueError:
            return None
    return None


def _warn_cleanup(message: str) -> None:
    print(f'warning: {message}', file=sys.stderr)


def _free_local_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(('127.0.0.1', 0))
        return int(sock.getsockname()[1])


# Only entirely Pro-only features get store badges. Features with any free
# access, including native chat, use the unbadged app capture.
# Use short labels outside the app so the UI stays readable at store size.
# Leave Duo poses at native scale except for the required Pro caption.
PRO_SCENE_CAPTIONS = {
    'agent_management': 'Manage remote agents',
    'duo_closed_agent_management': 'Manage remote agents',
}
SCENE_HEADLINES = {
    'terminal_copilot': 'Share images in the terminal',
    'hosts': 'Your servers in one place',
    'snippets': 'Save commands for later',
    'monkeymux_windows': 'Switch between live agents',
    'sftp': 'Browse remote files',
    'terminal_claude': 'Keep working over SSH',
    'native_copilot': 'Read code in native chat',
    **PRO_SCENE_CAPTIONS,
}


def _caption_font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    bold = Path('/System/Library/Fonts/Supplemental/Arial Bold.ttf')
    if bold.exists():
        return ImageFont.truetype(str(bold), size)
    return ImageFont.load_default(size=size)


def _add_scene_headline(screenshot: Image.Image, scene: str) -> Image.Image:
    width, height = screenshot.size
    band = round(width * 0.15)
    background, mint = '#0B2326', '#ACF3D9'
    canvas = Image.new('RGB', screenshot.size, background)
    app = ImageOps.contain(
        screenshot, (width, height - band), Image.Resampling.LANCZOS,
    )
    canvas.paste(app, ((width - app.width) // 2, band))
    draw = ImageDraw.Draw(canvas)
    title = SCENE_HEADLINES[scene]
    font = _caption_font(round(width * 0.059))
    center = width // 2
    if scene in PRO_SCENE_CAPTIONS:
        badge_width, gap = round(width * 0.13), round(width * 0.03)
        center -= (badge_width + gap) // 2
        left = round(center + font.getlength(title) / 2 + gap)
        draw.rounded_rectangle(
            (left, round(band * 0.28), left + badge_width, round(band * 0.72)),
            radius=round(width * 0.012), fill=mint,
        )
        draw.text(
            (left + badge_width // 2, band // 2), 'PRO',
            font=_caption_font(round(width * 0.037)), fill=background, anchor='mm',
        )
    draw.text((center, band // 2), title, font=font, fill=mint, anchor='mm')
    return canvas


def _write_iphone_gallery() -> Path:
    folder = ROOT / 'ios/fastlane/screenshots/en-US'
    width, height, margin = 660, 1434, 12
    canvas = Image.new('RGB', (width * 2 + margin * 3, height + margin * 2), '#0D0D12')
    for column, index in enumerate((7, 8)):
        with Image.open(folder / f'{index:02d}_iphone_6_9.png') as image:
            shot = ImageOps.contain(
                image.convert('RGB'), (width, height), Image.Resampling.LANCZOS,
            )
            canvas.paste(shot, (margin + column * (width + margin), margin))
    output = ROOT / 'build/store-screenshots/monkeyssh-agent-workspace.png'
    output.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(output, optimize=True)
    print(f'Wrote {output.relative_to(ROOT)}')
    return output

def _assert_android_capture_foreground(device_id: str) -> None:
    activities = subprocess.check_output(
        [str(_adb_path()), '-s', device_id, 'shell', 'dumpsys', 'activity', 'activities'],
        text=True, timeout=10,
    )
    lines = activities.splitlines()
    resumed = [line for line in lines if 'topResumedActivity=' in line]
    if not resumed:
        resumed = [line for line in lines if 'mResumedActivity:' in line]
    if not resumed or not all('xyz.depollsoft.monkeyssh/' in line for line in resumed):
        raise RuntimeError(
            'Android capture lost the MonkeySSH foreground activity. '
            'Use a dedicated emulator selected with ANDROID_SERIAL.',
        )

def _capture_native_screenshot(
    *,
    target: ScreenshotTarget,
    device_id: str,
    paths: list[Path],
    scene: str | None = None,
    pose: str | None = None,
) -> None:
    expected_size = target.size
    with tempfile.NamedTemporaryFile(suffix='.png') as tmp:
        tmp_path = Path(tmp.name)
        if target.name == 'ios_duo':
            if pose not in DUO_POSES:
                raise RuntimeError(f'iPhone Duo scene {scene} has no known pose: {pose}')
            expected_size = DUO_POSES[pose].size
            subprocess.run(
                ['xcrun', 'simctl', 'io', device_id, 'screenshot',
                 f'--display={DUO_POSES[pose].display}', str(tmp_path)],
                cwd=ROOT,
                check=True,
            )
            with Image.open(tmp_path) as image:
                # Cropping or scaling would hide a capture of the wrong display
                # or orientation, so require App Store Connect's exact size.
                if image.size != expected_size:
                    raise RuntimeError(
                        f'iPhone Duo {scene} capture is {image.size[0]}x{image.size[1]}; '
                        f'the {pose} pose should give {expected_size[0]}x{expected_size[1]}',
                    )
        elif target.platform == 'ios':
            subprocess.run(
                ['xcrun', 'simctl', 'io', device_id, 'screenshot', str(tmp_path)],
                cwd=ROOT,
                check=True,
            )
        else:
            _assert_android_capture_foreground(device_id)
            result = subprocess.run(
                [str(_adb_path()), '-s', device_id, 'exec-out', 'screencap', '-p'],
                cwd=ROOT,
                check=True,
                stdout=subprocess.PIPE,
            )
            tmp_path.write_bytes(result.stdout)

        with Image.open(tmp_path) as image:
            screenshot = image.convert('RGB')
            if screenshot.size != expected_size:
                screenshot = ImageOps.fit(
                    screenshot,
                    expected_size,
                    method=Image.Resampling.LANCZOS,
                )
            if scene in SCENE_HEADLINES:
                raw_path = (
                    ROOT / 'build/store-screenshots/raw' / target.name / f'{scene}.png'
                )
                raw_path.parent.mkdir(parents=True, exist_ok=True)
                screenshot.save(raw_path)
                screenshot = _add_scene_headline(screenshot, scene)
            for path in paths:
                path.parent.mkdir(parents=True, exist_ok=True)
                screenshot.save(path, optimize=True)
                try:
                    display_path = path.relative_to(ROOT)
                except ValueError:
                    display_path = path
                print(
                    f'Wrote {display_path} '
                    f'({expected_size[0]}x{expected_size[1]})',
                )


def _duo_hingectl() -> Path | None:
    """Returns the hingectl that sets the Duo pose, or None to use Device Hub.

    STORE_SCREENSHOT_DUO_HINGECTL names another copy; set it empty to press
    Device Hub's buttons instead.
    """
    configured = os.environ.get('STORE_SCREENSHOT_DUO_HINGECTL')
    if configured == '':
        return None
    # Absolute, so a relative path runs that file rather than a PATH lookup.
    tool = Path(configured or DEFAULT_DUO_HINGECTL).expanduser().absolute()
    if tool.is_file():
        return tool
    if configured:
        raise RuntimeError(f'STORE_SCREENSHOT_DUO_HINGECTL names no file: {tool}')
    return None


def _run_hingectl(tool: Path, device_id: str, *args: str) -> None:
    result = subprocess.run(
        [str(tool), device_id, *args],
        capture_output=True, text=True, timeout=120, check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f'hingectl {" ".join(args)} failed: '
            f'{(result.stderr or result.stdout).strip()}',
        )
    print(f'hingectl set {" ".join(args)} on {device_id}')


def _ax_helper(request: dict[str, object]) -> object:
    helper = Path(
        os.environ.get('STORE_SCREENSHOT_AX_HELPER', DEFAULT_AX_HELPER),
    ).expanduser()
    if not helper.is_file():
        raise RuntimeError(
            f'iPhone Duo captures need hingectl at {DEFAULT_DUO_HINGECTL} '
            '(from the iphone-duo-simulator skill; set '
            'STORE_SCREENSHOT_DUO_HINGECTL) or the Device Hub helper at '
            f'{helper} (set STORE_SCREENSHOT_AX_HELPER).',
        )
    result = subprocess.run(
        [sys.executable, str(helper), json.dumps(request)],
        capture_output=True, text=True, timeout=180, check=False,
    )
    output = result.stdout.strip()
    if result.returncode != 0 or output.startswith('ERROR'):
        raise RuntimeError(
            f'Device Hub helper failed on {request.get("cmd")}: '
            f'{output or result.stderr.strip()}',
        )
    return json.loads(output)


def _device_hub_windows(name: str) -> tuple[list[dict], list[dict]]:
    """Returns every Device Hub window and those showing simulator `name`."""
    apps = _ax_helper({'cmd': 'apps'})
    device_hub = apps.get('devicehub', {}) if isinstance(apps, dict) else {}
    windows = device_hub.get('windows', [])
    # Device Hub titles a device window "iPhone Duo – iOS 27.1".
    showing = [
        window for window in windows
        if window.get('frame') and (
            window.get('title') == name
            or str(window.get('title', '')).startswith(f'{name} – ')
        )
    ]
    return windows, showing


def _device_hub_window(name: str, *, alone: bool = False) -> list[float]:
    """Returns the frame of the Device Hub window showing simulator `name`.

    With `alone`, also fails when another Device Hub window overlaps it.
    """
    windows, showing = _device_hub_windows(name)
    if len(showing) != 1:
        titles = [window.get('title') for window in windows]
        raise RuntimeError(
            f'Open one Device Hub window for the {name!r} simulator; '
            f'Device Hub shows {titles}.',
        )
    frame = showing[0]['frame']
    left, top, width, height = frame
    for window in windows:
        other = window.get('frame')
        if not alone or window is showing[0] or not other:
            continue
        if (other[0] < left + width and left < other[0] + other[2]
                and other[1] < top + height and top < other[1] + other[3]):
            raise RuntimeError(
                f'Device Hub window {window.get("title")!r} overlaps the {name!r} '
                'window; move or close it so its buttons are not pressed instead.',
            )
    return frame


def _show_in_device_hub(name: str, device_id: str) -> None:
    """Selects the simulator in Device Hub's sidebar unless a window shows it."""
    if not _device_hub_windows(name)[1]:
        _ax_helper({
            'cmd': 'click', 'app': 'devicehub',
            'match': {
                'role': 'AXStaticText', 'value': name,
                'id': f'TableRow.Device.{device_id}',
            },
        })
        deadline = time.monotonic() + 10
        while not _device_hub_windows(name)[1] and time.monotonic() < deadline:
            time.sleep(0.5)
    _device_hub_window(name)


def _press_device_hub_button(device_name: str, description: str) -> None:
    # Buttons in every Device Hub window match, so pick the one inside the
    # capture simulator's window, which no other window may overlap.
    left, top, width, height = _device_hub_window(device_name, alone=True)
    match = {'role': 'AXButton', 'desc': description}
    buttons = _ax_helper({'cmd': 'find', 'app': 'devicehub', 'match': match})
    for index, button in enumerate(buttons):
        frame = button.get('frame')
        if not frame:
            continue
        center_x = frame[0] + frame[2] / 2
        center_y = frame[1] + frame[3] / 2
        if left <= center_x <= left + width and top <= center_y <= top + height:
            _ax_helper({
                'cmd': 'press', 'app': 'devicehub', 'match': {**match, 'index': index},
            })
            print(f'Pressed {description} in Device Hub for {device_name}')
            return
    raise RuntimeError(f'Device Hub has no {description!r} button for {device_name!r}')


_duo_orientation = DUO_ROTATION[0]


def _set_duo_pose(
    target: ScreenshotTarget, device_id: str, request: dict[str, object],
) -> None:
    global _duo_orientation
    if target.name != 'ios_duo':
        raise RuntimeError(f'{target.name} asked for an iPhone Duo pose')
    hingectl = _duo_hingectl()
    name = _ios_simulator_name(target)
    if request.get('rotate'):
        if hingectl is None:
            _press_device_hub_button(name, 'Rotate Right')
            return
        # hingectl sets an orientation; Rotate Right steps to the next one.
        _duo_orientation = DUO_ROTATION[
            (DUO_ROTATION.index(_duo_orientation) + 1) % len(DUO_ROTATION)
        ]
        _run_hingectl(hingectl, device_id, '--orientation', _duo_orientation)
        return
    pose = request.get('pose')
    if pose not in DUO_POSES:
        raise RuntimeError(f'Unknown iPhone Duo pose: {pose}')
    if hingectl is None:
        _press_device_hub_button(name, DUO_POSES[pose].hinge)
        return
    # Like Device Hub's presets, hingectl's turn the device upright first.
    _run_hingectl(hingectl, device_id, DUO_POSES[pose].preset)
    _duo_orientation = DUO_ROTATION[0]


def _check_duo_environment() -> None:
    """Fails before any capture when nothing can move the Duo hinge."""
    # Older SDKs compile out the fold reader, so no hinge pose would arrive.
    sdk = subprocess.check_output(
        ['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-version'], text=True,
    ).strip()
    if tuple(int(part) for part in sdk.split('.')[:2]) < (27, 1):
        raise RuntimeError(
            f'iPhone Duo captures need the iOS 27.1 SDK; the selected Xcode has '
            f'{sdk}. Set DEVELOPER_DIR to Xcode 27.1 or later.',
        )
    hingectl = _duo_hingectl()
    if hingectl is None:
        trusted = _ax_helper({'cmd': 'trusted'})
        if not (isinstance(trusted, dict) and trusted.get('trusted')):
            raise RuntimeError(
                'The Device Hub helper lacks the Accessibility permission.',
            )
    name = _ios_simulator_name(TARGETS['ios_duo'])
    # The capture finds its simulator by name, as Device Hub's windows show it.
    if len(_ios_simulator_udids(name)) > 1:
        raise RuntimeError(
            f'Several iOS simulators are named {name!r}; rename the extras or set '
            'STORE_SCREENSHOT_IOS_DUO_SIMULATOR to a unique name.',
        )
    device_id = _boot_ios_simulator(name)
    if hingectl is not None:
        print(f'hingectl at {hingectl} sets the hinge of {name} ({device_id}).')
        return
    _show_in_device_hub(name, device_id)
    print(f'Device Hub shows {name} ({device_id}) and can set its hinge.')


def _prepare_device(target: ScreenshotTarget) -> str:
    """Returns a ready device id: a freshly reset simulator or the emulator."""
    if target.platform != 'ios':
        return _android_device_id()
    device_id = _boot_ios_simulator(_ios_simulator_name(target))
    _reset_ios_app_state(device_id)
    return device_id


def _ios_simulator_udids(name: str) -> list[str]:
    devices = json.loads(
        subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'available', '--json'])
    )
    matching = [
        device
        for runtime, runtime_devices in devices['devices'].items()
        if runtime.startswith('com.apple.CoreSimulator.SimRuntime.iOS-')
        for device in runtime_devices
        if device['name'] == name
    ]
    matching.sort(key=lambda device: device.get('state') != 'Booted')
    return [device['udid'] for device in matching]


def _boot_ios_simulator(name: str) -> str:
    device_ids = _ios_simulator_udids(name)
    if not device_ids:
        raise RuntimeError(f'Unable to find available iOS simulator named {name!r}')
    last_error: subprocess.CalledProcessError | None = None
    for device_id in device_ids:
        subprocess.run(['xcrun', 'simctl', 'boot', device_id], check=False)
        try:
            subprocess.run(
                ['xcrun', 'simctl', 'bootstatus', device_id, '-b'],
                check=True,
            )
            return device_id
        except subprocess.CalledProcessError as error:
            last_error = error
    assert last_error is not None
    raise last_error


def _ios_simulator_name(target: ScreenshotTarget) -> str:
    override_name = os.environ.get(
        f'STORE_SCREENSHOT_{target.name.upper()}_SIMULATOR',
    )
    return override_name or target.simulator_name or ''


def _reset_ios_app_state(device_id: str) -> None:
    for bundle_id in (
        'xyz.depollsoft.monkeyssh',
        'xyz.depollsoft.monkeyssh.private',
    ):
        subprocess.run(
            ['xcrun', 'simctl', 'terminate', device_id, bundle_id],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        subprocess.run(
            ['xcrun', 'simctl', 'uninstall', device_id, bundle_id],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )


def _android_device_id() -> str:
    override = os.environ.get('ANDROID_SERIAL') or os.environ.get(
        'STORE_SCREENSHOT_ANDROID_SERIAL',
    )
    adb = _adb_path()
    result = subprocess.check_output([str(adb), 'devices'], text=True)
    devices = [
        parts[0]
        for line in result.splitlines()[1:]
        if len(parts := line.split()) >= 2 and parts[1] == 'device'
    ]
    if override:
        if override not in devices:
            raise RuntimeError(
                f'Configured Android device {override!r} is not connected.',
            )
        return override
    # Prefer emulators for deterministic store resolutions over physical phones.
    for device_id in devices:
        if device_id.startswith('emulator-'):
            return device_id
    if devices:
        return devices[0]
    raise RuntimeError('No running Android device or emulator found')


@contextmanager
def _android_display_override(target: ScreenshotTarget, device_id: str):
    if target.platform != 'android':
        yield
        return

    adb_command = [str(_adb_path()), '-s', device_id, 'shell', 'wm']
    originals = {}
    for setting in ('size', 'density'):
        output = subprocess.check_output([*adb_command, setting], text=True)
        marker = f'Override {setting}:'
        originals[setting] = (
            output.split(marker, 1)[1].splitlines()[0].strip()
            if marker in output else 'reset'
        )

    try:
        for setting, value in (
            ('size', target.android_size), ('density', target.android_density),
        ):
            subprocess.run([*adb_command, setting, value or 'reset'], check=True)
        yield
    finally:
        failed = sys.exc_info()[0] is not None
        restore_error = None
        for setting, value in originals.items():
            try:
                subprocess.run([*adb_command, setting, value], check=True)
            except Exception as error:
                print(f'Warning: could not restore Android {setting}', file=sys.stderr)
                if restore_error is None:
                    restore_error = error
        if restore_error is not None and not failed:
            raise restore_error


def _adb_path() -> Path:
    global ADB
    if ADB is not None:
        return ADB

    candidates: list[Path] = []
    for env_var in ('ANDROID_HOME', 'ANDROID_SDK_ROOT'):
        sdk_root = os.environ.get(env_var)
        if sdk_root:
            candidates.append(Path(sdk_root) / 'platform-tools' / 'adb')
    if found_adb := shutil.which('adb'):
        candidates.append(Path(found_adb))
    candidates.append(
        Path.home() / 'Library' / 'Android' / 'sdk' / 'platform-tools' / 'adb',
    )

    for candidate in candidates:
        if candidate.exists():
            ADB = candidate
            return candidate
    raise RuntimeError(
        'adb not found. Set ANDROID_HOME or ANDROID_SDK_ROOT, or put adb on PATH.',
    )


def _opencode_capture_flags(executable: str) -> str:
    # OpenCode 2 otherwise starts a background service on a fixed port. A
    # temporary capture HOME can collide with the developer's existing service.
    # Older versions do not expose this flag and keep their normal TUI launch.
    help_text = subprocess.check_output(
        [executable, '--help'], text=True, stderr=subprocess.PIPE, timeout=10,
    )
    return '--standalone' if re.search(r'^\s*--standalone\b', help_text, re.MULTILINE) else ''


def _opencode_capture_environment(home: Path) -> dict[str, str]:
    return {
        'HOME': str(home),
        'XDG_CONFIG_HOME': str(home / '.config'),
        'XDG_DATA_HOME': str(home / '.local/share'),
        'XDG_STATE_HOME': str(home / '.local/state'),
        'XDG_CACHE_HOME': str(home / '.cache'),
    }


def _opencode_capture_removed_environment() -> list[str]:
    # Config, auth, and database overrides take precedence over HOME/XDG. Keep
    # the updater opt-out, but let the temporary home supply all other settings.
    return sorted(name for name in os.environ
                  if name.startswith('OPENCODE_') and name != 'OPENCODE_DISABLE_AUTOUPDATE')


def _opencode_capture_environment_arguments(home: Path) -> list[str]:
    arguments = []
    for name in _opencode_capture_removed_environment():
        arguments.extend(['-u', name])
    arguments.extend(f'{name}={value}'
                     for name, value in _opencode_capture_environment(home).items())
    return arguments


def _configure_opencode_capture(executable: str, home: Path, flags: str) -> None:
    model = os.environ.get('STORE_SCREENSHOT_OPENCODE_MODEL')
    if model:
        (home / '.config/opencode/opencode.json').write_text(
            json.dumps({'model': model}) + '\n',
        )
    auth_file = os.environ.get('STORE_SCREENSHOT_OPENCODE_AUTH_FILE')
    if not auth_file:
        return
    if flags != '--standalone':
        raise RuntimeError('OpenCode credential import requires private-server mode.')
    env = os.environ.copy()
    for name in _opencode_capture_removed_environment():
        env.pop(name, None)
    env.update(_opencode_capture_environment(home))
    # Import into the temporary HOME through stdin, never argv or capture logs.
    subprocess.run(
        [executable, 'auth', 'import', '--standalone'],
        input=Path(auth_file).expanduser().read_bytes(), env=env, check=True,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30,
    )


def _java_home_17() -> str | None:
    java_home = shutil.which('/usr/libexec/java_home')
    if java_home is None:
        return None
    result = subprocess.run(
        [java_home, '-v', '17'],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    return result.stdout.strip() or None


def _prefer_stable_xcode() -> None:
    # An explicit DEVELOPER_DIR wins over the stable Xcode.
    if os.environ.get('DEVELOPER_DIR'):
        return
    developer_dir = Path('/Applications/Xcode.app/Contents/Developer')
    if developer_dir.exists():
        os.environ['DEVELOPER_DIR'] = str(developer_dir)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(f'error: {error}', file=sys.stderr)
        raise
