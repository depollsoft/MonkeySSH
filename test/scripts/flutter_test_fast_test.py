"""Tests for the kernel cache, the lock and the launcher checks of scripts/flutter_test_fast.py."""

import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import flutter_test_fast as fast  # noqa: E402


def write(path: Path, content: str | bytes, mtime: int) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content if isinstance(content, bytes) else content.encode())
    os.utime(path, (mtime, mtime))
    return path


class KeepLargestKernelsTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.cache = self.root / 'build' / 'test_cache' / 'build' / 'k.dill'
        self.kept = self.root / 'build' / 'test_cache' / 'largest' / 'k.dill'
        self.packages = self.root / '.dart_tool' / 'package_config.json'
        self.flutter = self.root / 'flutter'
        self.tool_stamp = self.flutter / 'bin' / 'cache' / 'flutter_tools.stamp'
        write(self.packages, '{}', 10)
        write(self.tool_stamp, 'x', 10)

    def run_leaves(self, size: int, mtime: int) -> tuple[int, int]:
        """Simulate a test run that leaves a kernel; return what is there after."""
        write(self.cache, b'x' * size, mtime)
        fast.keep_largest_kernels(self.root, self.flutter)
        stat = self.cache.stat()
        return stat.st_size, int(stat.st_mtime)

    def test_puts_a_larger_kernel_back_with_its_original_time(self):
        self.assertEqual(self.run_leaves(1000, 100), (1000, 100))
        # The compiler compares source times with this one. A newer time would
        # hide edits made since the large kernel was compiled.
        self.assertEqual(self.run_leaves(500, 200), (1000, 100))

    def test_prefers_a_newer_kernel_of_about_the_same_size(self):
        self.run_leaves(1000, 100)
        self.assertEqual(self.run_leaves(950, 200), (950, 200))
        self.assertEqual(self.run_leaves(500, 300), (950, 200))

    def test_drops_a_kernel_older_than_the_packages_or_flutter(self):
        for version in (self.packages, self.tool_stamp):
            with self.subTest(version.name):
                self.kept.unlink(missing_ok=True)
                self.assertEqual(self.run_leaves(1000, 100), (1000, 100))
                write(version, 'x', 150)
                self.assertEqual(self.run_leaves(500, 200), (500, 200))
                self.assertEqual(self.run_leaves(480, 300), (480, 300))
                write(version, 'x', 10)

    def test_never_gives_old_contents_the_time_of_an_overlapping_run(self):
        copy = shutil.copyfile

        def copy_then_replace(source, target):
            copy(source, target)
            write(self.cache, b'n' * 1000, 200)  # Another run finishes now.

        with mock.patch.object(fast.shutil, 'copyfile', copy_then_replace):
            self.assertEqual(self.run_leaves(1000, 100), (1000, 200))
        self.assertFalse(self.kept.exists())
        self.assertEqual([p.name for p in self.kept.parent.iterdir()], [])


class OnlyRunTest(unittest.TestCase):
    def test_a_second_run_waits_until_the_first_has_ended(self):
        with tempfile.TemporaryDirectory() as folder:
            script = (
                f'import sys; sys.path.insert(0, {str(ROOT / "scripts")!r}); import flutter_test_fast as fast\n'
                'from pathlib import Path\n'
                f'with fast.only_run(Path({folder!r})): print("in", flush=True); sys.stdin.read()'
            )
            first, second = (
                subprocess.Popen(
                    [sys.executable, '-c', script], text=True,
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                for _ in range(2)
            )
            try:
                # Either may be the first to get the lock; the other says that it waits.
                waiting, running = queue.Queue(), queue.Queue()
                for run in (first, second):
                    threading.Thread(target=lambda run=run: run.stderr.readline() and waiting.put(run), daemon=True).start()
                    threading.Thread(target=lambda run=run: run.stdout.readline() and running.put(run), daemon=True).start()
                holder, waiter = running.get(timeout=20), waiting.get(timeout=20)
                self.assertIsNot(holder, waiter)
                self.assertTrue(running.empty())
                holder.kill()  # Not a clean end: the lock must not outlive its holder.
                self.assertIs(running.get(timeout=20), waiter)
            finally:
                for run in (first, second):
                    run.kill()
                    run.communicate()


class DirectToolCommandTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        git = ['git', '-C', str(self.root), '-c', 'user.name=t', '-c', 'user.email=t@example.com']
        subprocess.run([*git, 'init', '-q'], check=True)
        subprocess.run([*git, 'commit', '-q', '--allow-empty', '-m', 'x'], check=True)
        self.revision = subprocess.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip()
        self.cache = self.root / 'bin' / 'cache'
        self.tools = self.root / 'packages' / 'flutter_tools'
        self.flutter = write(self.root / 'bin' / 'flutter', '', 1)
        write(self.cache / 'flutter_tools.snapshot', '', 1)
        for name in ('dart', 'dart.exe'):
            write(self.cache / 'dart-sdk' / 'bin' / name, '', 1)
        write(self.tools / '.dart_tool' / 'package_config.json', '{}', 1)
        write(self.tools / 'pubspec.yaml', '', 1)
        write(self.tools / 'pubspec.lock', '', 2)
        self.stamp(f'{self.revision}:\n')
        self.internal = self.root / 'bin' / 'internal'
        write(self.internal / 'engine.version', 'e1\n', 1)
        write(self.cache / 'engine.stamp', 'e1\r\n', 1)
        write(self.cache / 'engine-dart-sdk.stamp', 'e1\r\n', 1)
        write(self.cache / 'engine.realm', '\r\n', 1)
        environment = mock.patch.dict(os.environ)
        environment.start()
        self.addCleanup(environment.stop)
        for name in fast.LAUNCHER_SETTINGS:
            os.environ.pop(name, None)

    def stamp(self, content: str):
        write(self.cache / 'flutter_tools.stamp', content, 1)

    def test_starts_a_current_tool_directly(self):
        for content in (f'{self.revision}:\n', f'"{self.revision}:"\r\n'):
            self.stamp(content)
            command = fast.direct_tool_command(self.flutter)
            self.assertIsNotNone(command)
            self.assertEqual(command[-1], str(self.cache / 'flutter_tools.snapshot'))

    def test_leaves_an_outdated_or_customized_tool_to_the_launcher(self):
        self.stamp('0' * 40 + ':\n')
        self.assertIsNone(fast.direct_tool_command(self.flutter))
        self.stamp(f'{self.revision}:\n')
        for name in fast.LAUNCHER_SETTINGS:
            with self.subTest(name), mock.patch.dict(os.environ, {name: 'x'}):
                self.assertIsNone(fast.direct_tool_command(self.flutter))
        write(self.tools / 'pubspec.yaml', '', 3)
        self.assertIsNone(fast.direct_tool_command(self.flutter))

    def test_leaves_an_outdated_engine_or_dart_sdk_to_the_launcher(self):
        for path in (
            self.internal / 'engine.version',
            self.cache / 'engine.stamp',
            self.cache / 'engine-dart-sdk.stamp',
        ):
            current = path.read_bytes()
            for content in ('', 'e2\n', None):
                with self.subTest(path.name, content=content):
                    if content is None:
                        path.unlink()
                    else:
                        write(path, content, 1)
                    self.assertIsNone(fast.direct_tool_command(self.flutter))
            write(path, current, 1)
        self.assertIsNotNone(fast.direct_tool_command(self.flutter))
        write(self.cache / 'engine.realm', 'staging\n', 1)
        self.assertIsNone(fast.direct_tool_command(self.flutter))

    def test_leaves_a_bootstrap_script_to_the_launcher(self):
        for name in ('bootstrap.sh', 'bootstrap.bat'):
            with self.subTest(name):
                script = write(self.internal / name, '', 1)
                self.assertIsNone(fast.direct_tool_command(self.flutter))
                script.unlink()



class PrepareCheckoutTest(unittest.TestCase):
    """A new worktree has neither the MonkeyMux assets nor resolved packages."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        write(self.root / 'scripts' / 'build_monkeymux_assets.sh', '', 10)
        write(self.root / 'pubspec.yaml', '', 10)

    def commands(self) -> list[list[str]]:
        done = subprocess.CompletedProcess([], 0, '', '')
        with mock.patch.object(fast.subprocess, 'run', return_value=done) as run:
            fast.prepare_checkout(self.root)
        return [call.args[0] for call in run.call_args_list if call.args[0][1] != '--exec-path']

    def test_builds_what_is_missing(self):
        commands = self.commands()
        self.assertEqual(commands[0][1:], ['scripts/build_monkeymux_assets.sh'])
        self.assertEqual(commands[1][1:], ['pub', 'get'])

    def test_prints_only_failures_unless_asked_or_in_a_terminal(self):
        quiet = ['--reporter=failures-only']
        with mock.patch.object(fast.sys, 'stdout') as stdout:
            stdout.isatty.return_value = False
            self.assertEqual(fast.reporter_arguments(['test/a_test.dart']), quiet)
            for chosen in ('--reporter=json', '-r', '-rexpanded', '--machine'):
                self.assertEqual(fast.reporter_arguments([chosen]), [])
            stdout.isatty.return_value = True
            self.assertEqual(fast.reporter_arguments(['test/a_test.dart']), [])

    def test_failed_asset_build_stops_before_package_resolution(self):
        with (mock.patch.object(fast, 'bash', return_value='bash'),
              mock.patch.object(fast.subprocess, 'run', return_value=subprocess.CompletedProcess([], 2)) as run):
            with self.assertRaises(SystemExit) as error:
                fast.prepare_checkout(self.root)
            self.assertEqual(error.exception.code, 2)
            run.assert_called_once()

    def test_failed_package_resolution_stops_the_check(self):
        with mock.patch.object(fast.subprocess, 'run', return_value=subprocess.CompletedProcess([], 4, '', 'failed')):
            with self.assertRaises(SystemExit) as error:
                fast.get_packages(self.root)
        self.assertEqual(error.exception.code, 4)

    def test_prepares_only_what_the_arguments_need(self):
        for args, scripts, packages in (['a_test.dart'], 1, 1), (['--no-test-assets'], 0, 1), (['--help'], 0, 0):
            with (
                self.subTest(args),
                mock.patch.object(fast.shutil, 'which', return_value=str(self.root / 'flutter' / 'bin' / 'flutter')),
                mock.patch.object(fast, 'find_repo_root', return_value=self.root),
                mock.patch.object(fast.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, '', '')) as run,
            ):
                self.assertEqual(fast.main(args), 0)
                commands = [call.args[0][1:] for call in run.call_args_list]
                self.assertEqual(commands.count(['scripts/build_monkeymux_assets.sh']), scripts)
                self.assertEqual(commands.count(['pub', 'get']), packages)
                self.assertEqual(commands[-1], ['test', *fast.reporter_arguments(args), *args])

    def test_does_nothing_once_both_are_there(self):
        write(self.root / 'assets' / 'monkeymux' / 'manifest.json', '{}', 10)
        write(self.root / '.dart_tool' / 'package_config.json', '{}', 10)
        self.assertEqual(self.commands(), [])


if __name__ == '__main__':
    unittest.main()
