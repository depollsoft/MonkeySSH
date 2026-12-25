"""Tests for scripts/ci_test_kernel.py, which must never hide a changed file."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import ci_test_kernel as kernel  # noqa: E402


class CiTestKernelTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / 'app'
        self.saved = Path(temp.name) / 'saved'
        self.write('pubspec.yaml', 'name: app\n')
        self.write('lib/same.dart', 'const a = 1;\n')
        self.write('lib/edited.dart', "part 'piece.dart';\n")
        self.write('lib/piece.dart', "part of 'edited.dart';\n")
        for number in range(20):
            self.write(f'lib/more{number}.dart', 'const n = 0;\n')
        subprocess.run(['git', 'init', '-q'], cwd=self.root, check=True)
        self.track()

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def track(self):
        subprocess.run(['git', 'add', '-A'], cwd=self.root, check=True)

    def build(self):
        def compile_(command, **kwargs):
            if command[0] != 'flutter':
                return original(command, **kwargs)
            self.entry = (self.root / command[-1]).read_text()
            cache = self.root / kernel.CACHE
            cache.mkdir(parents=True)
            (cache / 'abc.dill').write_text('kernel')
            return None

        original = subprocess.run
        with mock.patch.object(kernel.subprocess, 'run', compile_):
            kernel.build(self.root, self.saved)
        (self.root / kernel.CACHE / 'abc.dill').unlink()

    def newer_than_kernel(self):
        compiled = (self.root / kernel.CACHE / 'abc.dill').stat().st_mtime
        return {path.name for path in (self.root / 'lib').iterdir() if path.stat().st_mtime >= compiled}

    def test_only_files_with_the_same_content_count_as_compiled(self):
        self.build()
        self.write('lib/edited.dart', "part 'piece.dart'; // Edited.\n")
        self.write('lib/added.dart', 'const b = 2;\n')
        self.track()
        self.write('lib/untracked.dart', 'const c = 3;\n')
        # A checkout dates every file later than the restored kernel.
        for path in (self.root / 'lib').iterdir():
            os.utime(path)
        kernel.use(self.root, self.saved)
        self.assertEqual(self.newer_than_kernel(), {'edited.dart', 'added.dart', 'untracked.dart'})

    def test_compiles_every_library_and_leaves_no_test_behind(self):
        self.build()
        for name in ('same', 'edited'):
            self.assertIn(f"import 'package:app/{name}.dart'", self.entry)
        self.assertNotIn('piece.dart', self.entry)
        self.assertFalse((self.root / kernel.ENTRY).exists())

    def test_an_outdated_kernel_is_not_used(self):
        self.build()
        for number in range(10):
            self.write(f'lib/more{number}.dart', 'const n = 1;\n')
        kernel.use(self.root, self.saved)
        self.assertFalse((self.root / kernel.CACHE / 'abc.dill').exists())

    def test_without_a_kernel_nothing_is_touched(self):
        os.utime(self.root / 'lib/same.dart', (5, 5))
        kernel.use(self.root, self.saved)
        self.assertEqual((self.root / 'lib/same.dart').stat().st_mtime, 5)
        self.assertFalse((self.root / kernel.CACHE).exists())


if __name__ == '__main__':
    unittest.main()
