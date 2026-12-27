"""Tests for scripts/dart_analyze_fast.py parity, invalidation, and daemon lifecycle."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts' / 'dart_analyze_fast.py'
sys.path.insert(0, str(ROOT / 'scripts'))
import dart_analyze_fast  # noqa: E402


def process_is_running(pid: int) -> bool:
    if os.name != 'nt':
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        # An ended process keeps its id until its new parent collects it.
        state = subprocess.run(
            ['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout
        return bool(state.strip()) and not state.strip().startswith('Z')
    import ctypes
    kernel32 = ctypes.WinDLL('kernel32')
    kernel32.OpenProcess.restype = ctypes.c_void_p
    kernel32.WaitForSingleObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    kernel32.CloseHandle.argtypes = [ctypes.c_void_p]
    synchronize, wait_timeout = 0x100000, 0x102
    handle = kernel32.OpenProcess(synchronize, False, pid)
    if not handle:
        return False
    try:
        return kernel32.WaitForSingleObject(handle, 0) == wait_timeout
    finally:
        kernel32.CloseHandle(handle)


def ends_within(pid: int, seconds: float) -> bool:
    deadline = time.monotonic() + seconds
    while process_is_running(pid):
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.05)
    return True


class EndChildrenTest(unittest.TestCase):
    """Needs no Dart SDK, so CI runs it on Linux too."""

    PARENT = (
        'import subprocess, sys\n'
        'sys.path.insert(0, sys.argv[1])\n'
        'import dart_analyze_fast\n'
        'ended = dart_analyze_fast.end_children_with_this_process()\n'
        "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'],\n"
        '    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)\n'
        'print(child.pid, flush=True)\n'
        'sys.stdin.readline()\n'
        'child.kill()\n'
        'child.wait()\n'
        'ended()\n'
    )

    def setUp(self):
        self.parent = subprocess.Popen(
            [sys.executable, '-c', self.PARENT, str(ROOT / 'scripts')],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        self.addCleanup(self.parent.communicate)
        self.addCleanup(self.parent.kill)
        self.child = int(self.parent.stdout.readline())
        self.assertTrue(process_is_running(self.child))

    def test_a_killed_process_takes_its_children_along(self):
        self.parent.kill()
        self.assertTrue(ends_within(self.child, 10), 'the child outlived its parent')

    def test_a_daemon_that_fails_while_starting_leaves_no_server(self):
        daemon = (
            'import subprocess, sys\n'
            'from pathlib import Path\n'
            'sys.path.insert(0, sys.argv[1])\n'
            'import dart_analyze_fast\n'
            'def fail_after_starting_the_server(root, dart_bin):\n'
            "    server = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'],\n"
            '        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n'
            '    print(server.pid, flush=True)\n'
            "    raise RuntimeError('cannot start a thread')\n"
            'dart_analyze_fast.AnalysisServerBridge = fail_after_starting_the_server\n'
            "dart_analyze_fast.run_daemon(Path(sys.argv[2]), 'dart', 'fingerprint', 60)\n"
        )
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as state:
            result = subprocess.run(
                [sys.executable, '-c', daemon, str(ROOT / 'scripts'), root],
                env={**os.environ, 'DART_ANALYZE_DAEMON_STATE_DIR': state},
                capture_output=True,
                text=True,
                start_new_session=True,
                timeout=30,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('cannot start a thread', result.stderr)
            self.assertTrue(ends_within(int(result.stdout), 10), 'the server outlived its daemon')

    def test_a_process_that_ends_its_children_itself_exits_normally(self):
        self.parent.stdin.write('\n')
        self.parent.stdin.flush()
        self.assertEqual(self.parent.wait(timeout=10), 0)
        self.assertFalse(process_is_running(self.child))


class ServerSlotTest(unittest.TestCase):
    """The limit on analysis servers over all worktrees of one user."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        environment = mock.patch.dict(
            os.environ, {'DART_ANALYZE_DAEMON_STATE_DIR': str(self.dir)})
        environment.start()
        self.addCleanup(environment.stop)
        self.asked: list[str] = []
        self.held: dict[str, dart_analyze_fast.ServerSlot] = {}
        requests = mock.patch.object(dart_analyze_fast, 'request_daemon', self._request)
        requests.start()
        self.addCleanup(requests.stop)
        self.addCleanup(lambda: [slot.close() for slot in self.held.values()])

    def _request(self, address: Path, payload: dict, timeout: float) -> dict:
        self.assertEqual(payload, {'action': 'evict'})
        self.asked.append(address.name)
        self.held.pop(address.name).close()  # What the end of its process does.
        return {'ok': True}

    def _start(self, name: str, idle: float = 0) -> bool:
        slot = dart_analyze_fast.acquire_server_slot(Path(name), 2)
        if slot is None:
            return False
        self.held[name] = slot
        self._set_idle(name, idle)
        return True

    def _set_idle(self, name: str, idle: float) -> None:
        then = time.time() - idle
        os.utime(self.held[name]._holder, (then, then))

    def test_stops_the_least_recently_used_server_for_a_new_one(self):
        self.assertTrue(self._start('a', idle=900))
        self.assertTrue(self._start('b', idle=1000))
        self.assertTrue(self._start('c'))
        self.assertEqual(self.asked, ['b'])
        self.assertEqual(sorted(self.held), ['a', 'c'])

    def test_leaves_servers_alone_that_were_used_a_moment_ago(self):
        self.assertTrue(self._start('a', idle=5))
        self.assertTrue(self._start('b', idle=5))
        self.assertFalse(self._start('c'))
        self.assertEqual(self.asked, [])

    def test_a_check_marks_its_slot_as_used(self):
        self.assertTrue(self._start('a', idle=900))
        self.assertTrue(self._start('b', idle=1000))
        self.held['b'].touch()
        self.assertTrue(self._start('c'))
        self.assertEqual(self.asked, ['a'])

    def test_a_restarted_daemon_waits_for_the_slot_of_the_one_it_replaces(self):
        self.assertTrue(self._start('a', idle=5))
        self.assertTrue(self._start('b', idle=5))
        leaving = threading.Timer(0.3, self.held['a'].close)
        leaving.start()
        self.addCleanup(leaving.join)
        self.assertTrue(self._start('a'))
        self.assertEqual(self.asked, [])

    def test_a_limit_of_zero_starts_no_server(self):
        self.assertIsNone(dart_analyze_fast.acquire_server_slot(Path('a'), 0))


class DartAnalyzeFastUnitTest(unittest.TestCase):
    def test_filter_errors_excludes_todos_and_enforces_fatal_flags(self):
        raw = [
            {
                'severity': 'INFO',
                'type': 'TODO',
                'code': 'todo',
                'message': 'TODO: revisit',
                'location': {'file': '/tmp/a.dart', 'startLine': 1, 'startColumn': 1},
            },
            {
                'severity': 'INFO',
                'type': 'LINT',
                'code': 'prefer_const_constructors',
                'message': 'Use const',
                'location': {'file': '/tmp/a.dart', 'startLine': 2, 'startColumn': 3},
            },
        ]
        visible, fatal = dart_analyze_fast.filter_errors(
            raw, fatal_warnings=True, fatal_infos=False
        )
        self.assertEqual([e['code'] for e in visible], ['prefer_const_constructors'])
        self.assertFalse(fatal)

        visible2, fatal2 = dart_analyze_fast.filter_errors(
            raw, fatal_warnings=True, fatal_infos=True
        )
        self.assertEqual([e['code'] for e in visible2], ['prefer_const_constructors'])
        self.assertTrue(fatal2)

    def test_socket_path_stays_under_macos_sun_path_limit(self):
        deep = Path('/' + '/'.join(['very-long-worktree-segment'] * 8))
        sock = dart_analyze_fast.socket_path_for(deep)
        self.assertLess(len(str(sock)), 96)

    def test_a_late_retry_spares_the_address_of_a_new_daemon(self):
        with tempfile.TemporaryDirectory() as tmp:
            address = Path(tmp) / 'daemon.sock'
            address.write_text('old', encoding='utf-8')
            unlink = Path.unlink
            attempts = []

            def refuse_once(path):
                attempts.append(path)
                if len(attempts) > 1:
                    return unlink(path)
                # Meanwhile the client lets go and a new daemon takes over.
                replacement = Path(tmp) / 'new.sock'
                replacement.write_text('new', encoding='utf-8')
                replacement.replace(address)
                raise PermissionError('open in another process')

            with mock.patch.object(Path, 'unlink', refuse_once):
                dart_analyze_fast._unlink_own_socket(address, os.lstat(address).st_ino)
            self.assertEqual(len(attempts), 1)
            self.assertEqual(address.read_text(encoding='utf-8'), 'new')

    def test_startup_lock_excludes_other_processes_until_released(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'lock'
            acquire = (
                'import sys; sys.path.insert(0, sys.argv[1]); import dart_analyze_fast as d; '
                "f = open(sys.argv[2], 'a+'); d.lock_exclusive(f); print('held')"
            )
            with open(path, 'a+', encoding='utf-8') as held:
                dart_analyze_fast.lock_exclusive(held)
                other = subprocess.Popen(
                    [sys.executable, '-c', acquire, str(ROOT / 'scripts'), str(path)],
                    stdout=subprocess.PIPE,
                    text=True,
                )
                try:
                    with self.assertRaises(subprocess.TimeoutExpired):
                        other.wait(timeout=1)
                finally:
                    dart_analyze_fast.unlock(held)
                    out, _ = other.communicate(timeout=20)
            self.assertEqual(out.strip(), 'held')

    def test_scan_dart_files_excludes_generated_and_ignored_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            (root / 'lib').mkdir()
            (root / 'third_party').mkdir()
            (root / 'lib' / 'real.dart').write_text('int x = 1;\n', encoding='utf-8')
            (root / 'lib' / 'real.g.dart').write_text('// generated\n', encoding='utf-8')
            (root / 'lib' / 'real.freezed.dart').write_text('// generated\n', encoding='utf-8')
            (root / 'lib' / 'real.mocks.dart').write_text('// generated\n', encoding='utf-8')
            (root / 'third_party' / 'vendored.dart').write_text('int y = 2;\n', encoding='utf-8')
            scanned = dart_analyze_fast.scan_dart_files(root)
            self.assertEqual(list(scanned.keys()), [str(root / 'lib' / 'real.dart')])


@unittest.skipUnless(shutil.which('dart'), 'dart SDK is required')
class DartAnalyzeFastIntegrationTest(unittest.TestCase):
    """Runs the real Dart analysis server daemon against a tiny temp Dart package."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.pkg = Path(self._tmp.name).resolve()
        state = tempfile.TemporaryDirectory()
        self.addCleanup(state.cleanup)
        self.state = Path(state.name)
        (self.pkg / 'lib').mkdir()
        (self.pkg / '.dart_tool').mkdir()
        (self.pkg / 'pubspec.yaml').write_text(
            'name: fixture_pkg\n'
            'environment:\n'
            '  sdk: ^3.0.0\n',
            encoding='utf-8',
        )
        (self.pkg / 'pubspec.lock').write_text('# fixture\n', encoding='utf-8')
        (self.pkg / '.dart_tool' / 'package_config.json').write_text(
            '{"configVersion": 2, "packages": ['
            '{"name": "fixture_pkg", "rootUri": "../", "packageUri": "lib/", '
            '"languageVersion": "3.0"}'
            ']}\n',
            encoding='utf-8',
        )
        (self.pkg / 'analysis_options.yaml').write_text(
            'linter:\n'
            '  rules:\n'
            '    - avoid_print\n'
            '    - prefer_final_locals\n',
            encoding='utf-8',
        )
        self.clean_file = self.pkg / 'lib' / 'clean.dart'
        self.clean_file.write_text(
            '// TODO: ignored by dart analyze\n'
            'int add(int a, int b) => a + b;\n',
            encoding='utf-8',
        )
        self.env = {
            **os.environ,
            'CI': '',
            'DART_ANALYZE_DAEMON': '1',
            'DART_ANALYZE_DAEMON_IDLE': '60',
            'DART_ANALYZE_DAEMON_MAX': '2',
            # Its own slots, so that a test never stops a developer's server.
            'DART_ANALYZE_DAEMON_STATE_DIR': str(self.state),
        }
        self.addCleanup(self._stop_daemon)

    def _stop_daemon(self):
        running = dart_analyze_fast.request_daemon(
            dart_analyze_fast.socket_path_for(self.pkg), {'action': 'ping'}, timeout=5)
        subprocess.run(
            [sys.executable, str(SCRIPT), '--root', str(self.pkg), '--stop'],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        if running and running.get('ok'):
            # It answers before it exits, and until then it holds its slot file.
            for pid in (running['server_pid'], running['pid']):
                self.assertTrue(ends_within(pid, 20), 'still running after --stop')

    def _run_fast(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), '--root', str(self.pkg), *args],
            cwd=self.pkg,
            env=self.env,
            capture_output=True,
            text=True,
            encoding='utf-8',
            timeout=60,
        )

    def _warm_up(self):
        # Unlike a check of a few files, a whole-package check waits for the
        # daemon instead of falling back while it starts.
        warm = self._run_fast('--fatal-warnings')
        self.assertEqual(warm.returncode, 0, warm.stdout + warm.stderr)

    def _run_dart_analyze(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [dart_analyze_fast.resolve_dart_bin(), 'analyze', *args],
            cwd=self.pkg,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def test_matches_dart_analyze_for_clean_info_warning_error_and_config_reload(self):
        self._warm_up()
        # 1. Clean file with TODO comment: both pass with exit 0.
        fast_clean = self._run_fast('--fatal-warnings', '--fatal-infos', 'lib/clean.dart')
        self.assertEqual(fast_clean.returncode, 0, fast_clean.stdout + fast_clean.stderr)
        dart_clean = self._run_dart_analyze('--fatal-warnings', '--fatal-infos', 'lib/clean.dart')
        self.assertEqual(dart_clean.returncode, 0, dart_clean.stdout + dart_clean.stderr)

        # Verify daemon is running and metadata was written in .dart_tool/.
        status = self._run_fast('--status')
        self.assertEqual(status.returncode, 0, status.stdout)
        self.assertTrue((self.pkg / '.dart_tool' / 'dart_analyze_daemon.json').is_file())

        # 2. Inject INFO lint (avoid_print), WARNING (unused_local_variable),
        #    and ERROR (undefined_identifier) on disk and verify warm daemon
        #    synchronizes disk state immediately without watcher flake.
        self.clean_file.write_text(
            'void f() {\n'
            '  var unusedVal = 1;\n'
            '  print(missingSymbol);\n'
            '}\n',
            encoding='utf-8',
        )
        fast_bad = self._run_fast('--fatal-warnings', '--fatal-infos', 'lib/clean.dart')
        dart_bad = self._run_dart_analyze('--fatal-warnings', '--fatal-infos', 'lib/clean.dart')
        self.assertNotEqual(fast_bad.returncode, 0)
        self.assertNotEqual(dart_bad.returncode, 0)
        for code in ('avoid_print', 'unused_local_variable', 'undefined_identifier'):
            self.assertIn(code, fast_bad.stdout)
            self.assertIn(code, dart_bad.stdout)

        # 3. INFO-only file: fatal when --fatal-infos is set, non-fatal without it.
        self.clean_file.write_text(
            'void logMsg(String s) {\n'
            '  print(s);\n'
            '}\n',
            encoding='utf-8',
        )
        fast_info_fatal = self._run_fast('--fatal-warnings', '--fatal-infos', 'lib/clean.dart')
        self.assertEqual(fast_info_fatal.returncode, 1, fast_info_fatal.stdout)
        self.assertIn('avoid_print', fast_info_fatal.stdout)

        fast_info_ok = self._run_fast('--fatal-warnings', 'lib/clean.dart')
        self.assertEqual(fast_info_ok.returncode, 0, fast_info_ok.stdout)

        # 4. Updating analysis_options.yaml automatically restarts the daemon
        #    and reflects the changed lint rule set.
        (self.pkg / 'analysis_options.yaml').write_text(
            'linter:\n'
            '  rules:\n'
            '    - prefer_final_locals\n',
            encoding='utf-8',
        )
        fast_reloaded = self._run_fast('--fatal-warnings', '--fatal-infos', 'lib/clean.dart')
        self.assertEqual(fast_reloaded.returncode, 0, fast_reloaded.stdout + fast_reloaded.stderr)

    def test_whole_repo_catches_transitive_dependent_error_after_signature_change(self):
        lib_a = self.pkg / 'lib' / 'a.dart'
        lib_b = self.pkg / 'lib' / 'b.dart'
        lib_a.write_text('int compute(int x) => x + 1;\n', encoding='utf-8')
        lib_b.write_text(
            "import 'a.dart';\nint useCompute() => compute(1);\n",
            encoding='utf-8',
        )

        # Warm whole-repo analysis passes initially.
        clean = self._run_fast('--fatal-warnings', '--fatal-infos')
        self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)

        # Change signature in lib/a.dart (valid by itself) so dependent lib/b.dart breaks.
        lib_a.write_text('int compute(int x, int y) => x + y;\n', encoding='utf-8')
        broken = self._run_fast('--fatal-warnings', '--fatal-infos')
        dart_broken = self._run_dart_analyze('--fatal-warnings', '--fatal-infos')
        self.assertEqual(broken.returncode, 1, broken.stdout + broken.stderr)
        self.assertNotEqual(dart_broken.returncode, 0, dart_broken.stdout + dart_broken.stderr)
        self.assertIn('lib/b.dart', broken.stdout)
        self.assertIn('not_enough_positional_arguments', broken.stdout)
        self.assertIn('not_enough_positional_arguments', dart_broken.stdout)

        # Fixing lib/b.dart makes whole-repo analysis pass again immediately.
        lib_b.write_text(
            "import 'a.dart';\nint useCompute() => compute(1, 2);\n",
            encoding='utf-8',
        )
        fixed = self._run_fast('--fatal-warnings', '--fatal-infos')
        self.assertEqual(fixed.returncode, 0, fixed.stdout + fixed.stderr)

    @unittest.skipIf(dart_analyze_fast.HAS_UNIX_SOCKETS, 'the socket file is the guard')
    def test_loopback_daemon_rejects_requests_without_its_token(self):
        self._warm_up()
        address = json.loads(
            dart_analyze_fast.socket_path_for(self.pkg).read_text(encoding='utf-8'))
        for token in ({}, {'token': 'wrong'}, {'token': '\ud800'}, {'token': [1]}):
            with socket.create_connection(('127.0.0.1', address['port']), timeout=5) as sock:
                dart_analyze_fast._send_json(sock, {'action': 'shutdown', **token})
                reply = json.loads(dart_analyze_fast._recv_line(sock))
            self.assertEqual(reply, {'ok': False, 'error': 'bad token'})
        with socket.create_connection(('127.0.0.1', address['port']), timeout=5) as sock:
            sock.sendall(b'[]\n')
            reply = json.loads(dart_analyze_fast._recv_line(sock))
        self.assertEqual(reply, {'ok': False, 'error': 'bad request: not an object'})
        self.assertEqual(self._run_fast('--status').returncode, 0)

    def test_an_unfinished_request_does_not_hold_up_the_daemon(self):
        self._warm_up()
        silent, _ = dart_analyze_fast.connect_client(dart_analyze_fast.socket_path_for(self.pkg))
        with silent:
            silent.sendall(b'{')
            start = time.monotonic()
            self.assertEqual(self._run_fast('--fatal-warnings').returncode, 0)
            self.assertLess(time.monotonic() - start, 20)
            silent.settimeout(5)
            self.assertIn('bad request', dart_analyze_fast._recv_line(silent))

    def _ping(self) -> dict:
        reply = dart_analyze_fast.request_daemon(
            dart_analyze_fast.socket_path_for(self.pkg), {'action': 'ping'}, timeout=5)
        self.assertTrue(reply and reply['ok'], reply)
        self.assertTrue(process_is_running(reply['pid']))
        self.assertTrue(process_is_running(reply['server_pid']))
        return reply

    def test_killing_the_daemon_ends_its_server(self):
        self._warm_up()
        reply = self._ping()
        # On Windows this ends the process at once, as SIGKILL does elsewhere.
        os.kill(reply['pid'], getattr(signal, 'SIGKILL', signal.SIGTERM))
        self.assertTrue(ends_within(reply['pid'], 10))
        self.assertTrue(ends_within(reply['server_pid'], 10), 'the server outlived its daemon')
        # The slot and the leftover address do not stop the next daemon.
        self.env['DART_ANALYZE_DAEMON_MAX'] = '1'
        self._warm_up()
        self.assertNotEqual(self._ping()['pid'], reply['pid'])

    def test_stopping_ends_the_server_while_a_client_has_the_address_open(self):
        self._warm_up()
        reply = self._ping()
        address = dart_analyze_fast.socket_path_for(self.pkg)
        # Windows cannot delete a file that is open; a Unix socket cannot be opened.
        held = open(address, encoding='utf-8') if os.name == 'nt' else None
        try:
            self._stop_daemon()
            self.assertTrue(ends_within(reply['server_pid'], 15))
            self.assertTrue(ends_within(reply['pid'], 10))
        finally:
            if held:
                held.close()

    def test_another_worktree_takes_over_the_slot_of_an_idle_server(self):
        self.env['DART_ANALYZE_DAEMON_MAX'] = '1'
        self._warm_up()
        first = self._ping()
        with tempfile.TemporaryDirectory() as tmp:
            self.pkg = shutil.copytree(self.pkg, Path(tmp).resolve() / 'other')
            # Used a moment ago: the check runs `dart analyze` instead.
            self._warm_up()
            self.assertEqual(self._run_fast('--status').returncode, 1)
            # The holder checks again itself: it may have been used meanwhile.
            address = Path(json.loads((self.state / 'slot-1.json').read_text())['socket'])
            self.assertEqual(
                dart_analyze_fast.request_daemon(address, {'action': 'evict'}, timeout=5),
                {'ok': False})
            self.assertTrue(process_is_running(first['server_pid']))
            then = time.time() - 600
            os.utime(self.state / 'slot-1.json', (then, then))
            self._warm_up()
            self.assertFalse(process_is_running(first['server_pid']))
            self._ping()
            self._stop_daemon()

    def test_without_a_free_slot_a_check_runs_dart_analyze(self):
        self.env['DART_ANALYZE_DAEMON_MAX'] = '0'
        start = time.monotonic()
        result = self._run_fast('--fatal-warnings', '--fatal-infos')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertLess(time.monotonic() - start, 40)
        self.assertEqual(self._run_fast('--status').returncode, 1)

    def test_removing_the_package_ends_the_daemon(self):
        self._warm_up()
        reply = self._ping()
        address = dart_analyze_fast.socket_path_for(self.pkg)
        self.assertTrue(address.exists())
        shutil.rmtree(self.pkg)
        deadline = time.monotonic() + 15
        while address.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(address.exists())
        self.assertFalse(self.pkg.exists())
        self.assertTrue(ends_within(reply['server_pid'], 15))
        self.assertTrue(ends_within(reply['pid'], 15))
        self.pkg.mkdir()  # For the temporary directory's own cleanup.

    def test_no_daemon_fallback_accepts_multiple_target_files(self):
        lib_a = self.pkg / 'lib' / 'a.dart'
        lib_b = self.pkg / 'lib' / 'b.dart'
        lib_a.write_text('int first() => 1;\n', encoding='utf-8')
        lib_b.write_text('int second() => 2;\n', encoding='utf-8')

        ok = self._run_fast(
            '--no-daemon', '--fatal-warnings', '--fatal-infos', '--', 'lib/a.dart', 'lib/b.dart'
        )
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

        lib_b.write_text('int second() => missingName;\n', encoding='utf-8')
        bad = self._run_fast(
            '--no-daemon', '--fatal-warnings', '--fatal-infos', '--', 'lib/a.dart', 'lib/b.dart'
        )
        self.assertNotEqual(bad.returncode, 0, bad.stdout + bad.stderr)
        self.assertIn('undefined_identifier', bad.stdout)

        # Subdirectory relative targets must resolve against cwd before falling back.
        sub_ok = subprocess.run(
            [sys.executable, str(SCRIPT), '--root', str(self.pkg), '--no-daemon',
             '--fatal-warnings', '--fatal-infos', '--', 'a.dart'],
            cwd=self.pkg / 'lib',
            env=self.env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(sub_ok.returncode, 0, sub_ok.stdout + sub_ok.stderr)

    def test_concurrent_cold_starts_serialize_to_single_daemon(self):
        proc1 = subprocess.Popen(
            [sys.executable, str(SCRIPT), '--root', str(self.pkg),
             '--fatal-warnings', '--fatal-infos'],
            cwd=self.pkg,
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        proc2 = subprocess.Popen(
            [sys.executable, str(SCRIPT), '--root', str(self.pkg),
             '--fatal-warnings', '--fatal-infos'],
            cwd=self.pkg,
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        out1, err1 = proc1.communicate(timeout=90)
        out2, err2 = proc2.communicate(timeout=90)
        self.assertEqual(proc1.returncode, 0, out1 + err1)
        self.assertEqual(proc2.returncode, 0, out2 + err2)
        status = self._run_fast('--status')
        self.assertEqual(status.returncode, 0, status.stdout + status.stderr)


if __name__ == '__main__':
    unittest.main()
