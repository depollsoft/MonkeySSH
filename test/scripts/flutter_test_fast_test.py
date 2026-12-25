"""Tests for the kernel cache and launcher checks of scripts/flutter_test_fast.py."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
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
        write(self.root / '.dart_tool' / 'package_config.json', '{}', 10)

    def run_leaves(self, size: int, mtime: int) -> tuple[int, int]:
        """Simulate a test run that leaves a kernel; return what is there after."""
        write(self.cache, b'x' * size, mtime)
        fast.keep_largest_kernels(self.root)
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

    def test_drops_a_kernel_older_than_the_package_configuration(self):
        self.run_leaves(1000, 100)
        write(self.root / '.dart_tool' / 'package_config.json', '{}', 150)
        self.assertEqual(self.run_leaves(500, 200), (500, 200))
        self.assertEqual(self.run_leaves(480, 300), (480, 300))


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
        environment = mock.patch.dict(os.environ)
        environment.start()
        self.addCleanup(environment.stop)
        os.environ.pop('FLUTTER_TOOL_ARGS', None)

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
        os.environ['FLUTTER_TOOL_ARGS'] = '--observe'
        self.assertIsNone(fast.direct_tool_command(self.flutter))
        del os.environ['FLUTTER_TOOL_ARGS']
        write(self.tools / 'pubspec.yaml', '', 3)
        self.assertIsNone(fast.direct_tool_command(self.flutter))


if __name__ == '__main__':
    unittest.main()
