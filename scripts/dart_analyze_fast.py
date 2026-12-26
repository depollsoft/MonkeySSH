#!/usr/bin/env python3
"""Fast local Dart analyzer backed by a per-worktree Dart Analysis Server.

Uses Dart's own `dart language-server --protocol=analyzer` (the same analysis
engine invoked by `flutter analyze` and `dart analyze`) and keeps it warm in
the background per worktree so repeated inner-loop checks (`pre-commit`,
`pre-push`, `dev_check.sh`) complete in milliseconds instead of 10-23 seconds.

Guarantees parity with `dart analyze --fatal-warnings --fatal-infos`:
  * Restarts automatically when analysis_options.yaml, pubspec.yaml,
    pubspec.lock, .dart_tool/package_config.json, the Dart binary, or this
    script changes.
  * Synchronizes modified/added/deleted Dart files on disk before querying
    errors so filesystem-watcher lag can never serve stale results.
  * Listens on a Unix domain socket, or on Windows (where Python has none) on a
    loopback port that only answers requests carrying the daemon's token.
  * Ends the analysis server with the daemon, however the daemon ends, and runs
    only a few servers at a time over all worktrees: each takes about 2 GB.
  * Filters out TODO diagnostics (matching `dart analyze` defaults) and
    enforces --fatal-warnings and --fatal-infos identically.
  * Falls back transparently to `dart analyze` on CI, when
    DART_ANALYZE_DAEMON=0, or if the daemon encounters any unexpected error.
"""

from __future__ import annotations

import argparse
import ctypes
try:
    import fcntl
except ImportError:  # Windows
    fcntl = None
import hashlib
import json
try:
    import msvcrt
except ImportError:  # POSIX
    msvcrt = None
import os
from pathlib import Path
import secrets
import selectors
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))

from flutter_test_fast import get_packages  # noqa: E402

SCRIPT_PATH = Path(__file__).resolve()
DEFAULT_IDLE_TIMEOUT = 1200  # 20 minutes
CONNECT_TIMEOUT = 1.5
STARTUP_TIMEOUT = 45.0 if os.name != 'nt' else 300.0
# The first whole-repo analysis can take a minute on Windows. A check of a few
# files does not wait for that: it runs `dart analyze` while the daemon warms up.
COLD_TARGETED_WAIT = STARTUP_TIMEOUT if os.name != 'nt' else 3.0
REQUEST_TIMEOUT = 120.0
# A client sends its whole request at once. The daemon serves one at a time, so
# a connection that stays silent or never ends its line must not hold it up.
RECEIVE_DEADLINE = 2.0
MAX_REQUEST_BYTES = 8 * 1024 * 1024
HAS_UNIX_SOCKETS = hasattr(socket, 'AF_UNIX')
# Every warm server keeps about 2 GB, so all worktrees together run this many.
# A check that gets none runs `dart analyze`, which returns its memory after.
DEFAULT_MAX_SERVERS = 2
# Never stop a server for another worktree this soon after its last check, or
# worktrees in use at the same time would keep restarting each other's.
RECENTLY_USED = 120.0
NO_SERVER_SLOT = 3
IGNORED_TOP_DIRS = frozenset({
    '.dart_tool',
    '.git',
    'android',
    'assets',
    'build',
    'docs',
    'functions',
    'ios',
    'linux',
    'macos',
    'remote',
    'scripts',
    'store',
    'third_party',
    'windows',
})


def find_repo_root(start: Path) -> Path:
    cur = start.resolve()
    for candidate in (cur, *cur.parents):
        if (candidate / 'pubspec.yaml').is_file():
            return candidate
    return cur


def resolve_dart_bin() -> str:
    dart = shutil.which('dart')
    if dart:
        dart = os.path.realpath(dart)
        # On Windows Flutter's `dart` is a batch file, which takes over a second
        # to start and would leave the real process behind when terminated.
        sdk_dart = Path(dart).parent / 'cache' / 'dart-sdk' / 'bin' / 'dart.exe'
        if os.name == 'nt' and sdk_dart.is_file():
            return str(sdk_dart)
        return dart
    flutter = shutil.which('flutter')
    if flutter:
        candidate = Path(os.path.realpath(flutter)).parent / 'dart'
        if candidate.is_file():
            return str(candidate)
    raise FileNotFoundError('Could not locate `dart` on PATH')


def compute_config_fingerprint(root: Path, dart_bin: str) -> str:
    h = hashlib.sha256()
    h.update(f'dart={dart_bin}\n'.encode())
    h.update(f'root={root}\n'.encode())
    for rel in (
        'analysis_options.yaml',
        'pubspec.yaml',
        'pubspec.lock',
        '.dart_tool/package_config.json',
    ):
        p = root / rel
        h.update(f'file={rel}\n'.encode())
        if p.is_file():
            h.update(p.read_bytes())
        else:
            h.update(b'<missing>')
    h.update(b'script=')
    h.update(SCRIPT_PATH.read_bytes())
    return h.hexdigest()


def socket_path_for(root: Path) -> Path:
    # Keep Unix domain socket paths well below macOS's 104-byte sun_path limit
    # even when worktree paths are deeply nested.
    digest = hashlib.sha256(str(root.resolve()).encode()).hexdigest()[:16]
    uid = os.getuid() if hasattr(os, 'getuid') else 0
    return Path(tempfile.gettempdir()) / f'monkeyssh-dart-an-{uid}-{digest}.sock'


def lock_path_for(root: Path) -> Path:
    return Path(f'{socket_path_for(root)}.lock')


def try_lock(lock_file) -> bool:
    try:
        if fcntl is not None:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        else:
            lock_file.seek(0)
            msvcrt.locking(lock_file.fileno(), msvcrt.LK_NBLCK, 1)
    except OSError:
        return False
    return True


def lock_exclusive(lock_file) -> None:
    """Block until this process holds the startup lock."""
    if fcntl is not None:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        return
    while not try_lock(lock_file):
        time.sleep(0.05)


def unlock(lock_file) -> None:
    try:
        if fcntl is not None:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
        else:
            lock_file.seek(0)
            msvcrt.locking(lock_file.fileno(), msvcrt.LK_UNLCK, 1)
    except OSError:
        pass


def retry_while_open(action, timeout: float = 1.0) -> None:
    """Run ``action`` again while Windows refuses it because of an open file.

    Windows neither deletes nor replaces a file that another process has open,
    and clients that wait for the daemon keep opening its address file.
    """
    deadline = time.monotonic() + timeout
    while True:
        try:
            action()
            return
        except PermissionError:
            if os.name != 'nt' or time.monotonic() >= deadline:
                raise
            time.sleep(0.01)


def end_children_with_this_process():
    """Make the system end this process's children when it ends, even if killed.

    The analysis server keeps running when its input closes, so without this a
    killed daemon would leave it behind for good. Call it before starting the
    server. Returns a function to call once the children have ended normally.
    """
    if os.name == 'nt':
        _join_kill_on_close_job()
        return lambda: None

    # The daemon leads its own process group. This shell sleeps until the pipe,
    # which only the daemon holds, brings a line or closes.
    if os.getpgrp() != os.getpid():
        os.setpgid(0, 0)
    guard = subprocess.Popen(
        ['/bin/sh', '-c', 'read -r _ || kill -s KILL -- "-$1"', 'sh', str(os.getpid())],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )

    def dismiss() -> None:
        try:
            guard.communicate(b'\n', timeout=2.0)
        except (OSError, subprocess.TimeoutExpired):
            guard.kill()
            guard.wait()

    return dismiss


def _join_kill_on_close_job() -> None:
    """Put this process and its future children in a job that ends with it.

    Windows closes this process's only handle to the job when the process ends,
    and that ends everything still in the job.
    """
    class BasicLimits(ctypes.Structure):
        _fields_ = [
            ('PerProcessUserTimeLimit', ctypes.c_int64),
            ('PerJobUserTimeLimit', ctypes.c_int64),
            ('LimitFlags', ctypes.c_uint32),
            ('MinimumWorkingSetSize', ctypes.c_size_t),
            ('MaximumWorkingSetSize', ctypes.c_size_t),
            ('ActiveProcessLimit', ctypes.c_uint32),
            ('Affinity', ctypes.c_size_t),
            ('PriorityClass', ctypes.c_uint32),
            ('SchedulingClass', ctypes.c_uint32),
        ]

    class ExtendedLimits(ctypes.Structure):
        _fields_ = [
            ('BasicLimitInformation', BasicLimits),
            ('IoInfo', ctypes.c_uint64 * 6),
            ('ProcessMemoryLimit', ctypes.c_size_t),
            ('JobMemoryLimit', ctypes.c_size_t),
            ('PeakProcessMemoryUsed', ctypes.c_size_t),
            ('PeakJobMemoryUsed', ctypes.c_size_t),
        ]

    extended_limit_information = 9
    kill_on_job_close = 0x2000
    kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
    kernel32.CreateJobObjectW.restype = ctypes.c_void_p
    kernel32.CreateJobObjectW.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p]
    kernel32.SetInformationJobObject.argtypes = [
        ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    kernel32.GetCurrentProcess.restype = ctypes.c_void_p
    kernel32.AssignProcessToJobObject.argtypes = [ctypes.c_void_p, ctypes.c_void_p]

    limits = ExtendedLimits()
    limits.BasicLimitInformation.LimitFlags = kill_on_job_close
    # Never closed here: that would end this process too.
    job = kernel32.CreateJobObjectW(None, None)
    if (
        not job
        or not kernel32.SetInformationJobObject(
            job, extended_limit_information, ctypes.byref(limits), ctypes.sizeof(limits))
        or not kernel32.AssignProcessToJobObject(job, kernel32.GetCurrentProcess())
    ):
        raise ctypes.WinError(ctypes.get_last_error())


def state_dir() -> Path:
    """Return the directory that all of the user's daemons share.

    It does not follow TEMP, which can differ between the sessions of one user.
    """
    override = os.environ.get('DART_ANALYZE_DAEMON_STATE_DIR')
    if override:
        path = Path(override)
    elif os.name == 'nt':
        base = os.environ.get('LOCALAPPDATA') or tempfile.gettempdir()
        path = Path(base) / 'monkeyssh-dart-analyze'
    else:
        path = Path('/tmp') / f'monkeyssh-dart-analyze-{os.getuid()}'
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.name != 'nt' and os.lstat(path).st_uid != os.getuid():
        raise PermissionError(f'{path} belongs to another user')
    return path


class ServerSlot:
    """One of the few permits to run an analysis server.

    A daemon holds its slot through a file lock until it exits, so the system
    frees the slot however the daemon ends.
    """

    def __init__(self, directory: Path, index: int) -> None:
        self._holder = directory / f'slot-{index}.json'
        self._lock_file = open(directory / f'slot-{index}.lock', 'a+', encoding='utf-8')

    def take(self, sock_path: Path) -> bool:
        if not try_lock(self._lock_file):
            return False
        # The time of this file is the time the slot was last used.
        tmp = self._holder.with_suffix(f'.{os.getpid()}.tmp')
        tmp.write_text(json.dumps({'socket': str(sock_path)}), encoding='utf-8')
        retry_while_open(lambda: tmp.replace(self._holder))
        return True

    def touch(self) -> None:
        try:
            os.utime(self._holder)
        except OSError:
            pass

    def idle_seconds(self) -> float:
        try:
            return time.time() - self._holder.stat().st_mtime
        except OSError:
            return 0.0  # Its holder is just starting.

    def holder_address(self) -> str | None:
        try:
            return str(json.loads(self._holder.read_text(encoding='utf-8'))['socket'])
        except (OSError, ValueError, KeyError, TypeError):
            return None

    def ask_holder_to_stop(self) -> bool:
        address = self.holder_address()
        if address is None:
            return False
        reply = request_daemon(Path(address), {'action': 'evict'}, timeout=3.0)
        return bool(reply and reply.get('ok'))

    def close(self) -> None:
        self._lock_file.close()


def acquire_server_slot(sock_path: Path, limit: int) -> ServerSlot | None:
    """Take a free slot, or the least recently used one if it has been idle."""
    slots = [ServerSlot(state_dir(), index) for index in range(1, limit + 1)]
    taken: ServerSlot | None = None
    try:
        taken = next((slot for slot in slots if slot.take(sock_path)), None)
        if taken is None:
            # This worktree's previous daemon, on its way out, comes first.
            own = [slot for slot in slots if slot.holder_address() == str(sock_path)]
            by_idle_time = sorted(slots, key=ServerSlot.idle_seconds, reverse=True)
            for slot in own or by_idle_time:
                if not own and slot.idle_seconds() < RECENTLY_USED:
                    break
                if not own and not slot.ask_holder_to_stop():
                    continue
                # The holder lets go once its server has ended.
                deadline = time.monotonic() + 10.0
                while taken is None and time.monotonic() < deadline:
                    if slot.take(sock_path):
                        taken = slot
                    else:
                        time.sleep(0.05)
                break
        return taken
    finally:
        for slot in slots:
            if slot is not taken:
                slot.close()


def bind_server(sock_path: Path) -> tuple[socket.socket, str | None]:
    """Listen at ``sock_path`` and return the socket and the token it requires.

    Without Unix sockets, ``sock_path`` is a file in the user's own temporary
    directory that holds the loopback port and the token.
    """
    if HAS_UNIX_SOCKETS:
        server_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        old_umask = os.umask(0o177)
        try:
            server_sock.bind(str(sock_path))
            server_sock.listen(16)
        except BaseException:
            server_sock.close()
            raise
        finally:
            os.umask(old_umask)
        return server_sock, None

    token = secrets.token_hex(32)
    server_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        server_sock.bind(('127.0.0.1', 0))
        server_sock.listen(16)
        address = {'port': server_sock.getsockname()[1], 'token': token}
        # Publish complete contents at once: clients poll for this file.
        tmp = sock_path.with_suffix(f'.{os.getpid()}.tmp')
        tmp.write_text(json.dumps(address), encoding='utf-8')
        retry_while_open(lambda: tmp.replace(sock_path))
    except BaseException:
        server_sock.close()
        raise
    return server_sock, token


def connect_client(sock_path: Path) -> tuple[socket.socket, str | None]:
    """Connect to the daemon at ``sock_path``; raises OSError if it is gone."""
    if HAS_UNIX_SOCKETS:
        family, address, token = socket.AF_UNIX, str(sock_path), None
    else:
        try:
            published = json.loads(sock_path.read_text(encoding='utf-8'))
            address = ('127.0.0.1', int(published['port']))
            token = str(published['token'])
        except (ValueError, KeyError, TypeError) as exc:
            raise OSError(f'unreadable daemon address: {exc}') from exc
        family = socket.AF_INET
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        sock.settimeout(CONNECT_TIMEOUT)
        sock.connect(address)
    except BaseException:
        sock.close()
        raise
    return sock, token


def meta_path_for(root: Path) -> Path:
    return root / '.dart_tool' / 'dart_analyze_daemon.json'


def log_path_for(root: Path) -> Path:
    # Windows cannot delete a file or directory that a process has open, so there
    # nothing the daemon holds may live in the worktree: `git worktree remove`
    # would fail until the daemon went idle.
    if os.name == 'nt':
        return Path(f'{socket_path_for(root)}.log')
    return root / '.dart_tool' / 'dart_analyze_daemon.log'


def scan_dart_files(root: Path) -> dict[str, tuple[int, int]]:
    """Return {abs_path: (mtime_ns, size)} for non-excluded Dart files."""
    snapshot: dict[str, tuple[int, int]] = {}
    root_str = str(root)
    for dirpath, dirnames, filenames in os.walk(root_str):
        if dirpath == root_str:
            dirnames[:] = [
                d for d in dirnames
                if d not in IGNORED_TOP_DIRS and not d.startswith('.')
            ]
        else:
            dirnames[:] = [d for d in dirnames if not d.startswith('.')]
        for name in filenames:
            if not name.endswith('.dart'):
                continue
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root_str).replace(os.sep, '/')
            if is_excluded_by_default(rel):
                continue
            try:
                st = os.stat(full)
            except OSError:
                continue
            snapshot[full] = (st.st_mtime_ns, st.st_size)
    return snapshot


def is_excluded_by_default(rel_posix: str) -> bool:
    if rel_posix.endswith(('.g.dart', '.freezed.dart', '.mocks.dart')):
        return True
    first = rel_posix.split('/', 1)[0]
    return first in IGNORED_TOP_DIRS


def normalize_targets(root: Path, raw_targets: list[str]) -> tuple[bool, list[str]]:
    """Return (whole_repo, abs_dart_files)."""
    if not raw_targets:
        return True, []
    root_resolved = root.resolve()
    files: list[str] = []
    seen: set[str] = set()
    for raw in raw_targets:
        p = Path(raw)
        if not p.is_absolute():
            p = (Path.cwd() / p).resolve()
        else:
            p = p.resolve()
        if p == root_resolved:
            return True, []
        if p.is_dir():
            for child in sorted(p.rglob('*.dart')):
                child_res = child.resolve()
                try:
                    rel = child_res.relative_to(root_resolved).as_posix()
                except ValueError:
                    continue
                if is_excluded_by_default(rel):
                    continue
                s = str(child_res)
                if s not in seen:
                    seen.add(s)
                    files.append(s)
        elif p.is_file():
            s = str(p)
            if s not in seen:
                seen.add(s)
                files.append(s)
        else:
            raise FileNotFoundError(f'Target path does not exist: {raw}')
    return False, files


class AnalysisServerBridge:
    """Manages a single `dart language-server --protocol=analyzer` child."""

    def __init__(self, root: Path, dart_bin: str) -> None:
        self.root = root.resolve()
        self.dart_bin = dart_bin
        self._req_id = 0
        self._lock = threading.Lock()
        self._pending: dict[str, tuple[threading.Event, dict]] = {}
        self._errors_by_file: dict[str, list[dict]] = {}
        self._is_analyzing = False
        self._seen_analyzing = False
        self._idle_cond = threading.Condition()
        self._closed = False
        self._stderr_lines: list[str] = []
        self._file_snapshot: dict[str, tuple[int, int]] = {}
        self._content_hashes: dict[str, bytes] = {}
        self.proc = subprocess.Popen(
            [dart_bin, 'language-server', '--protocol=analyzer'],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding='utf-8',
            errors='replace',
            bufsize=1,
            cwd=tempfile.gettempdir() if os.name == 'nt' else str(self.root),
            creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0),
        )
        self._stdout_thread = threading.Thread(target=self._read_stdout, daemon=True)
        self._stderr_thread = threading.Thread(target=self._read_stderr, daemon=True)
        self._stdout_thread.start()
        self._stderr_thread.start()

    def _read_stderr(self) -> None:
        assert self.proc.stderr is not None
        for line in self.proc.stderr:
            if len(self._stderr_lines) < 50:
                self._stderr_lines.append(line.rstrip())

    def _read_stdout(self) -> None:
        assert self.proc.stdout is not None
        try:
            for line in self.proc.stdout:
                line = line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if 'id' in msg:
                    rid = str(msg['id'])
                    with self._lock:
                        entry = self._pending.pop(rid, None)
                    if entry is not None:
                        ev, box = entry
                        box['msg'] = msg
                        ev.set()
                    continue
                event = msg.get('event')
                if event == 'analysis.errors':
                    params = msg.get('params', {})
                    file_path = params.get('file')
                    if file_path:
                        with self._lock:
                            self._errors_by_file[file_path] = params.get('errors', [])
                elif event == 'server.status':
                    analysis = msg.get('params', {}).get('analysis')
                    if analysis is not None:
                        is_an = bool(analysis.get('isAnalyzing', False))
                        with self._idle_cond:
                            self._is_analyzing = is_an
                            if is_an:
                                self._seen_analyzing = True
                            if not is_an:
                                self._idle_cond.notify_all()
        finally:
            with self._idle_cond:
                self._closed = True
                self._idle_cond.notify_all()
            with self._lock:
                for ev, box in self._pending.values():
                    box['error'] = 'analysis server exited unexpectedly'
                    ev.set()
                self._pending.clear()

    def _request(self, method: str, params: dict | None = None, timeout: float = 60.0) -> dict:
        if self._closed:
            raise RuntimeError('analysis server is closed')
        ev = threading.Event()
        box: dict = {}
        with self._lock:
            self._req_id += 1
            rid = str(self._req_id)
            self._pending[rid] = (ev, box)
            payload: dict = {'id': rid, 'method': method}
            if params is not None:
                payload['params'] = params
            assert self.proc.stdin is not None
            self.proc.stdin.write(json.dumps(payload) + '\n')
            self.proc.stdin.flush()
        if not ev.wait(timeout=timeout):
            with self._lock:
                self._pending.pop(rid, None)
            raise TimeoutError(f'analysis server timed out on {method}')
        if 'error' in box:
            raise RuntimeError(box['error'])
        return box['msg']

    def _wait_for_idle(self, require_analyzing_edge: bool = False, timeout: float = 90.0) -> None:
        deadline = time.monotonic() + timeout
        with self._idle_cond:
            while not self._closed:
                if not self._is_analyzing and (not require_analyzing_edge or self._seen_analyzing):
                    return
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError('analysis server timed out waiting for idle')
                self._idle_cond.wait(timeout=remaining)
        if self._closed:
            raise RuntimeError('analysis server exited while analyzing')

    def initialize(self) -> None:
        self._file_snapshot = scan_dart_files(self.root)
        self._request('server.setSubscriptions', {'subscriptions': ['STATUS']})
        self._request(
            'analysis.setAnalysisRoots',
            {'included': [str(self.root)], 'excluded': []},
            timeout=max(60.0, STARTUP_TIMEOUT),
        )
        self._wait_for_idle(require_analyzing_edge=True, timeout=STARTUP_TIMEOUT)

    def _wait_for_analysis_settlement(
        self,
        *,
        edge_wait: float = 0.5,
        timeout: float = REQUEST_TIMEOUT,
    ) -> None:
        """Wait for a triggered analysis pass to start (bounded) and finish."""
        edge_deadline = time.monotonic() + edge_wait
        with self._idle_cond:
            while not self._closed and not self._seen_analyzing:
                remaining = edge_deadline - time.monotonic()
                if remaining <= 0:
                    break
                self._idle_cond.wait(timeout=remaining)
            idle_deadline = time.monotonic() + timeout
            while not self._closed and self._is_analyzing:
                remaining = idle_deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError('analysis server timed out waiting for idle')
                self._idle_cond.wait(timeout=remaining)
        if self._closed:
            raise RuntimeError('analysis server exited while analyzing')

    def sync_filesystem(self, requested_files: list[str] | None = None) -> None:
        """Synchronize disk edits/additions/deletions with the analysis server."""
        current = scan_dart_files(self.root)
        prev = self._file_snapshot

        added = set(current) - set(prev)
        removed = set(prev) - set(current)
        modified = {
            path for path, sig in current.items()
            if path in prev and prev[path] != sig
        }
        # Also check content hashes of explicitly requested files so edits
        # within the same filesystem mtime tick are never missed, without
        # triggering redundant re-analysis when bytes are unchanged.
        if requested_files:
            for path in requested_files:
                if path not in current or path in added or path in modified:
                    continue
                try:
                    digest = hashlib.sha256(Path(path).read_bytes()).digest()
                except OSError:
                    continue
                prev_digest = self._content_hashes.get(path)
                self._content_hashes[path] = digest
                if prev_digest is not None and prev_digest != digest:
                    modified.add(path)

        changed = sorted(added | modified)
        if added or removed:
            with self._lock:
                for path in removed:
                    self._errors_by_file.pop(path, None)
            for path in removed:
                self._content_hashes.pop(path, None)
            with self._idle_cond:
                self._seen_analyzing = False
            self._request(
                'analysis.setAnalysisRoots',
                {'included': [str(self.root)], 'excluded': []},
            )
            if changed:
                self._refresh_files(changed)
                self._request('analysis.getErrors', {'file': changed[0]}, timeout=REQUEST_TIMEOUT)
            self._wait_for_analysis_settlement(timeout=REQUEST_TIMEOUT)
            self._request('server.getVersion', timeout=10.0)
        elif modified:
            with self._idle_cond:
                self._seen_analyzing = False
            self._refresh_files(changed)
            self._request('analysis.getErrors', {'file': changed[0]}, timeout=REQUEST_TIMEOUT)
            self._wait_for_analysis_settlement(timeout=REQUEST_TIMEOUT)
            self._request('server.getVersion', timeout=10.0)

        self._file_snapshot = current

    def _refresh_files(self, paths: list[str]) -> None:
        adds: dict[str, dict] = {}
        removes: dict[str, dict] = {}
        for path in paths:
            try:
                raw = Path(path).read_bytes()
            except OSError:
                continue
            self._content_hashes[path] = hashlib.sha256(raw).digest()
            content = raw.decode('utf-8', errors='replace')
            adds[path] = {'type': 'add', 'content': content}
            removes[path] = {'type': 'remove'}
        if not adds:
            return
        self._request('analysis.updateContent', {'files': adds})
        self._request('analysis.updateContent', {'files': removes})

    def get_errors(self, whole_repo: bool, files: list[str]) -> list[dict]:
        self.sync_filesystem(None if whole_repo else files)
        results: list[dict] = []
        if whole_repo:
            # Ensure all pending analysis notifications have been flushed.
            self._wait_for_idle(require_analyzing_edge=False, timeout=REQUEST_TIMEOUT)
            root_prefix = str(self.root) + os.sep
            with self._lock:
                snapshot_errors = list(self._errors_by_file.items())
            for file_path, file_errors in sorted(snapshot_errors, key=lambda item: item[0]):
                if not file_path.startswith(root_prefix):
                    continue
                if not os.path.isfile(file_path):
                    continue
                results.extend(file_errors)
            return results

        for file_path in files:
            resp = self._request('analysis.getErrors', {'file': file_path}, timeout=REQUEST_TIMEOUT)
            if 'error' in resp:
                code = resp['error'].get('code', '')
                # Excluded or non-analyzed files (e.g. third_party/, *.g.dart).
                if code == 'GET_ERRORS_INVALID_FILE':
                    continue
                raise RuntimeError(f"analysis.getErrors failed: {resp['error']}")
            results.extend(resp.get('result', {}).get('errors', []))
        return results

    def shutdown(self) -> None:
        try:
            if not self._closed:
                self._request('server.shutdown', timeout=2.0)
        except Exception:
            pass
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except OSError:
            pass
        try:
            self.proc.wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()


def filter_errors(
    errors: list[dict],
    *,
    fatal_warnings: bool,
    fatal_infos: bool,
) -> tuple[list[dict], bool]:
    """Filter raw analysis_server errors to match `dart analyze`."""
    visible: list[dict] = []
    has_fatal = False
    for err in errors:
        # `dart analyze` omits TODO comments unless explicitly enabled in
        # analysis_options.yaml; analysis_server emits them with type == 'TODO'.
        if err.get('type') == 'TODO':
            continue
        severity = str(err.get('severity', 'INFO')).upper()
        visible.append(err)
        if severity == 'ERROR':
            has_fatal = True
        elif severity == 'WARNING' and fatal_warnings:
            has_fatal = True
        elif severity == 'INFO' and fatal_infos:
            has_fatal = True
    visible.sort(
        key=lambda e: (
            e.get('location', {}).get('file', ''),
            int(e.get('location', {}).get('startLine', 0)),
            int(e.get('location', {}).get('startColumn', 0)),
            str(e.get('code', '')),
        )
    )
    return visible, has_fatal


def format_errors(root: Path, errors: list[dict]) -> str:
    lines: list[str] = []
    root_resolved = root.resolve()
    for err in errors:
        severity = str(err.get('severity', 'INFO')).lower()
        message = str(err.get('message', '')).rstrip('.')
        code = str(err.get('code', '')).lower()
        loc = err.get('location', {})
        raw_file = loc.get('file', '')
        try:
            rel_file = Path(raw_file).resolve().relative_to(root_resolved).as_posix()
        except Exception:
            rel_file = raw_file
        line = loc.get('startLine', 1)
        col = loc.get('startColumn', 1)
        lines.append(f'  {severity} • {message} • {rel_file}:{line}:{col} • {code}')
    return '\n'.join(lines)


def _wait_for_socket_release(sock_path: Path, timeout: float = 3.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not sock_path.exists():
            return
        if request_daemon(sock_path, {'action': 'ping'}, timeout=0.3) is None:
            return
        time.sleep(0.05)


def _unlink_own_socket(sock_path: Path, inode: int | None) -> None:
    """Remove the daemon's address unless another daemon has replaced it."""
    def remove_if_own() -> None:
        # Check on every attempt: a new daemon may take over in between.
        if os.lstat(sock_path).st_ino == inode:
            sock_path.unlink()

    try:
        retry_while_open(remove_if_own)
    except OSError:
        pass  # Clients treat an address that nobody answers as no daemon.


def run_daemon(root: Path, dart_bin: str, fingerprint: str, idle_timeout: int) -> int:
    sock_path = socket_path_for(root)
    lock_path = lock_path_for(root)
    meta_path = meta_path_for(root)
    meta_path.parent.mkdir(parents=True, exist_ok=True)

    lock_file = open(lock_path, 'a+', encoding='utf-8')
    lock_held = False
    bridge: AnalysisServerBridge | None = None
    server_sock: socket.socket | None = None
    bound_inode: int | None = None
    token: str | None = None
    children_ended = None

    def _release_startup_lock() -> None:
        nonlocal lock_held
        if lock_held:
            unlock(lock_file)
            lock_held = False
        try:
            lock_file.close()
        except OSError:
            pass

    try:
        lock_exclusive(lock_file)
        lock_held = True

        # If a live daemon with the same config already started while we waited
        # on the startup lock, reuse it instead of spawning a second server.
        existing_resp = request_daemon(sock_path, {'action': 'ping'}, timeout=1.0)
        if existing_resp and existing_resp.get('ok'):
            if existing_resp.get('fingerprint') == fingerprint:
                return 0
            request_daemon(sock_path, {'action': 'shutdown'}, timeout=1.0)
            _wait_for_socket_release(sock_path, timeout=3.0)

        # Remove stale socket if present.
        try:
            retry_while_open(sock_path.unlink)
        except FileNotFoundError:
            pass

        limit = int(os.environ.get('DART_ANALYZE_DAEMON_MAX', DEFAULT_MAX_SERVERS))
        slot = acquire_server_slot(sock_path, limit)
        if slot is None:
            print(f'All {limit} analysis server slots are in use.', file=sys.stderr)
            return NO_SERVER_SLOT

        children_ended = end_children_with_this_process()
        bridge = AnalysisServerBridge(root, dart_bin)
        bridge.initialize()

        server_sock, token = bind_server(sock_path)
        bound_inode = os.lstat(sock_path).st_ino
        server_sock.setblocking(False)

        meta = {
            'pid': os.getpid(),
            'root': str(root.resolve()),
            'socket': str(sock_path),
            'fingerprint': fingerprint,
            'started_at': time.time(),
        }
        meta_tmp = meta_path.with_suffix('.tmp')
        meta_tmp.write_text(json.dumps(meta, indent=2) + '\n', encoding='utf-8')
        meta_tmp.replace(meta_path)
        slot.touch()  # The check that started this daemon comes next.
    except BaseException:
        if server_sock is not None:
            server_sock.close()
        _unlink_own_socket(sock_path, bound_inode)
        # Without a bridge a server may still have started. Then the exit of this
        # process ends it.
        if bridge is not None:
            bridge.shutdown()
            children_ended()
        raise
    finally:
        _release_startup_lock()

    stop_requested = False

    def _handle_sig(_signum: int, _frame: object) -> None:
        nonlocal stop_requested
        stop_requested = True

    signal.signal(signal.SIGTERM, _handle_sig)
    signal.signal(signal.SIGINT, _handle_sig)

    sel = selectors.DefaultSelector()
    sel.register(server_sock, selectors.EVENT_READ)
    last_activity = time.monotonic()

    try:
        while not stop_requested and not bridge._closed:
            remaining = idle_timeout - (time.monotonic() - last_activity)
            if remaining <= 0:
                break
            events = sel.select(timeout=min(remaining, 1.0))
            if not (root / 'pubspec.yaml').is_file():
                break  # The worktree was removed.
            if not events:
                continue
            try:
                conn, _ = server_sock.accept()
            except OSError:
                continue
            last_activity = time.monotonic()
            with conn:
                try:
                    req_raw = _recv_request(conn)
                    conn.settimeout(REQUEST_TIMEOUT)
                    if not req_raw:
                        continue
                    req = json.loads(req_raw)
                    if not isinstance(req, dict):
                        raise ValueError('not an object')
                except Exception as exc:
                    _reply(conn, {'ok': False, 'error': f'bad request: {exc}'})
                    continue

                if token is not None and not secrets.compare_digest(
                    # JSON can carry lone surrogates, which strict UTF-8 rejects.
                    str(req.get('token', '')).encode(errors='replace'), token.encode()
                ):
                    _reply(conn, {'ok': False, 'error': 'bad token'})
                    continue

                action = req.get('action')
                if action == 'ping':
                    _reply(conn, {
                        'ok': True,
                        'pid': os.getpid(),
                        'server_pid': bridge.proc.pid,
                        'fingerprint': fingerprint,
                    })
                elif action == 'shutdown':
                    _reply(conn, {'ok': True})
                    stop_requested = True
                elif action == 'evict':
                    # A check may have come in since the other daemon looked.
                    idle = slot.idle_seconds() >= RECENTLY_USED
                    _reply(conn, {'ok': idle})
                    if idle:
                        stop_requested = True
                elif action == 'analyze':
                    if req.get('fingerprint') != fingerprint:
                        _reply(conn, {'ok': False, 'stale': True})
                        stop_requested = True
                        continue
                    slot.touch()
                    try:
                        raw_errors = bridge.get_errors(
                            bool(req.get('whole_repo', False)),
                            list(req.get('files', [])),
                        )
                        _reply(conn, {'ok': True, 'errors': raw_errors})
                    except Exception as exc:
                        _reply(conn, {'ok': False, 'error': str(exc)})
                        stop_requested = True
                    slot.touch()
                else:
                    _reply(conn, {'ok': False, 'error': f'unknown action: {action}'})
    finally:
        sel.close()
        server_sock.close()
        # Unlink only the socket inode owned by this process and do it before
        # bridge.shutdown() so a replacement daemon can bind cleanly without
        # having its new socket removed seconds later.
        _unlink_own_socket(sock_path, bound_inode)
        try:
            if meta_path.is_file():
                existing = json.loads(meta_path.read_text(encoding='utf-8'))
                if existing.get('pid') == os.getpid():
                    meta_path.unlink()
        except Exception:
            pass
        bridge.shutdown()
        children_ended()
    return 0


def _recv_line(sock: socket.socket) -> str:
    chunks: list[bytes] = []
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        nl = chunk.find(b'\n')
        if nl != -1:
            chunks.append(chunk[:nl])
            break
        chunks.append(chunk)
    return b''.join(chunks).decode('utf-8', errors='replace')


def _recv_request(sock: socket.socket) -> str:
    """Read one request line within RECEIVE_DEADLINE and MAX_REQUEST_BYTES."""
    deadline = time.monotonic() + RECEIVE_DEADLINE
    data = bytearray()
    while b'\n' not in data:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError('no complete request in time')
        sock.settimeout(remaining)
        chunk = sock.recv(65536)
        if not chunk:
            break
        data += chunk
        if len(data) > MAX_REQUEST_BYTES:
            raise ValueError('request too large')
    return bytes(data).partition(b'\n')[0].decode('utf-8', errors='replace')


def _send_json(sock: socket.socket, obj: dict) -> None:
    data = (json.dumps(obj) + '\n').encode('utf-8')
    sock.sendall(data)


def _reply(conn: socket.socket, obj: dict) -> None:
    """Answer a client, which may have given up waiting and disconnected."""
    try:
        _send_json(conn, obj)
    except OSError:
        pass


def request_daemon(sock_path: Path, payload: dict, timeout: float = REQUEST_TIMEOUT) -> dict | None:
    if not sock_path.exists():
        return None
    try:
        sock, token = connect_client(sock_path)
    except OSError:
        return None
    try:
        sock.settimeout(timeout)
        _send_json(sock, payload if token is None else {**payload, 'token': token})
        raw = _recv_line(sock)
        if not raw:
            return None
        return json.loads(raw)
    except OSError:
        return None
    finally:
        sock.close()


def spawn_daemon(
    root: Path,
    idle_timeout: int,
    expected_fingerprint: str | None = None,
    wait: float = STARTUP_TIMEOUT,
) -> bool:
    """Start a daemon and return whether it answered within ``wait`` seconds."""
    sock_path = socket_path_for(root)
    log_path = log_path_for(root)
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with open(log_path, 'ab') as log_file:
        daemon = subprocess.Popen(
            [
                sys.executable,
                str(SCRIPT_PATH),
                '--_daemon',
                '--root',
                str(root),
                '--idle-timeout',
                str(idle_timeout),
            ],
            stdin=subprocess.DEVNULL,
            stdout=log_file,
            stderr=log_file,
            cwd=tempfile.gettempdir() if os.name == 'nt' else None,
            start_new_session=True,
            close_fds=True,
            # Windows ignores start_new_session. Without a console of its own,
            # the daemon would end with the terminal that first started it.
            creationflags=(
                getattr(subprocess, 'CREATE_NO_WINDOW', 0)
                | getattr(subprocess, 'CREATE_NEW_PROCESS_GROUP', 0)
            ),
        )
    deadline = time.monotonic() + wait
    while time.monotonic() < deadline:
        # It ends early when another daemon is up already, or without a slot.
        ended = daemon.poll() is not None
        resp = request_daemon(sock_path, {'action': 'ping'}, timeout=2.0)
        if resp and resp.get('ok'):
            if expected_fingerprint is None or resp.get('fingerprint') == expected_fingerprint:
                return True
        if ended:
            return False
        time.sleep(0.05)
    return False


def run_fallback_dart_analyze(
    root: Path,
    dart_bin: str,
    raw_targets: list[str],
    *,
    fatal_warnings: bool,
    fatal_infos: bool,
) -> int:
    root_resolved = root.resolve()
    resolved_targets: list[str] = []
    for raw in raw_targets:
        p = Path(raw)
        if not p.is_absolute():
            p = (Path.cwd() / p).resolve()
        else:
            p = p.resolve()
        try:
            resolved_targets.append(str(p.relative_to(root_resolved)))
        except ValueError:
            resolved_targets.append(str(p))

    cmd = [dart_bin, 'analyze']
    cmd.append('--fatal-warnings' if fatal_warnings else '--no-fatal-warnings')
    if fatal_infos:
        cmd.append('--fatal-infos')
    if resolved_targets:
        cmd.append('--')
        cmd.extend(resolved_targets)
    proc = subprocess.run(cmd, cwd=str(root_resolved))
    return proc.returncode


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description='Fast Dart analyzer using a per-worktree Analysis Server daemon.'
    )
    parser.add_argument(
        '--fatal-warnings',
        dest='fatal_warnings',
        action='store_true',
        default=True,
        help='Treat warning-level issues as fatal (default: on).',
    )
    parser.add_argument(
        '--no-fatal-warnings',
        dest='fatal_warnings',
        action='store_false',
        help='Do not treat warning-level issues as fatal.',
    )
    parser.add_argument(
        '--fatal-infos',
        dest='fatal_infos',
        action='store_true',
        default=False,
        help='Treat info-level issues as fatal.',
    )
    parser.add_argument(
        '--no-daemon',
        action='store_true',
        help='Bypass the daemon and invoke `dart analyze` directly.',
    )
    parser.add_argument(
        '--stop',
        action='store_true',
        help='Stop the running daemon for this worktree and exit.',
    )
    parser.add_argument(
        '--status',
        action='store_true',
        help='Print daemon status for this worktree and exit.',
    )
    parser.add_argument(
        '--root',
        type=Path,
        default=None,
        help='Explicit package root directory.',
    )
    parser.add_argument(
        '--idle-timeout',
        type=int,
        default=int(os.environ.get('DART_ANALYZE_DAEMON_IDLE', DEFAULT_IDLE_TIMEOUT)),
        help='Daemon idle shutdown timeout in seconds.',
    )
    parser.add_argument('--_daemon', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('targets', nargs='*')
    args = parser.parse_args(argv)
    # Diagnostics quote source text, which a Windows code page cannot always print.
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, 'reconfigure'):
            stream.reconfigure(encoding='utf-8', errors='replace')

    root = (args.root or find_repo_root(Path.cwd())).resolve()
    dart_bin = resolve_dart_bin()
    if not (args._daemon or args.stop or args.status):
        get_packages(root)  # Without packages every import is an error.
    fingerprint = compute_config_fingerprint(root, dart_bin)
    sock_path = socket_path_for(root)

    if args._daemon:
        return run_daemon(root, dart_bin, fingerprint, args.idle_timeout)

    if args.stop:
        resp = request_daemon(sock_path, {'action': 'shutdown'}, timeout=3.0)
        if resp and resp.get('ok'):
            print('Stopped Dart analysis daemon.')
        else:
            print('Dart analysis daemon is not running.')
        return 0

    if args.status:
        resp = request_daemon(sock_path, {'action': 'ping'}, timeout=2.0)
        if resp and resp.get('ok'):
            stale = resp.get('fingerprint') != fingerprint
            state = 'running (stale config)' if stale else 'running'
            print(f"Dart analysis daemon {state} (pid={resp.get('pid')}, socket={sock_path})")
            return 0
        print('Dart analysis daemon is not running.')
        return 1

    ci_active = os.environ.get('CI', '').lower() in {'1', 'true', 'yes'}
    daemon_disabled = os.environ.get('DART_ANALYZE_DAEMON', '1') == '0'
    if args.no_daemon or ci_active or daemon_disabled:
        return run_fallback_dart_analyze(
            root,
            dart_bin,
            args.targets,
            fatal_warnings=args.fatal_warnings,
            fatal_infos=args.fatal_infos,
        )

    try:
        whole_repo, files = normalize_targets(root, args.targets)
    except FileNotFoundError as exc:
        print(str(exc), file=sys.stderr)
        return 1

    if not whole_repo and not files:
        print('No issues found!')
        return 0

    t0 = time.perf_counter()
    payload = {
        'action': 'analyze',
        'fingerprint': fingerprint,
        'whole_repo': whole_repo,
        'files': files,
    }
    resp = request_daemon(sock_path, payload)
    if resp is None or resp.get('stale'):
        # Start (or restart after stale config) the daemon, then retry once.
        if resp and resp.get('stale'):
            _wait_for_socket_release(sock_path, timeout=3.0)
        if spawn_daemon(
            root,
            args.idle_timeout,
            expected_fingerprint=fingerprint,
            wait=STARTUP_TIMEOUT if whole_repo else COLD_TARGETED_WAIT,
        ):
            resp = request_daemon(sock_path, payload)

    if not resp or not resp.get('ok'):
        return run_fallback_dart_analyze(
            root,
            dart_bin,
            args.targets,
            fatal_warnings=args.fatal_warnings,
            fatal_infos=args.fatal_infos,
        )

    visible, has_fatal = filter_errors(
        resp.get('errors', []),
        fatal_warnings=args.fatal_warnings,
        fatal_infos=args.fatal_infos,
    )
    elapsed = time.perf_counter() - t0
    if visible:
        print(format_errors(root, visible))
        count = len(visible)
        noun = 'issue' if count == 1 else 'issues'
        print(f'\n{count} {noun} found. (ran in {elapsed:.2f}s)')
        return 1 if has_fatal else 0

    print(f'No issues found! (ran in {elapsed:.2f}s)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
