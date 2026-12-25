"""Tests for scripts/on_main.py in a small repository."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class OnMainTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Path(folder.name) / 'repo'
        (self.repo / 'scripts').mkdir(parents=True)
        for name in ('on_main.py', 'flutter_test_fast.py'):
            shutil.copy(ROOT / 'scripts' / name, self.repo / 'scripts' / name)
        self.git('init', '-q', '-b', 'main')
        self.write('main', 'from main')
        self.git('add', '-A')
        self.git('commit', '-qm', 'first')
        self.git('update-ref', 'refs/remotes/origin/main', 'HEAD')
        self.write('branch', 'from the branch')
        self.git('commit', '-qam', 'second')
        self.write('edit', 'an unfinished edit')

    def write(self, _what: str, text: str) -> None:
        (self.repo / 'file.txt').write_text(text)

    def git(self, *args: str) -> str:
        return subprocess.run(
            ['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', *args], cwd=self.repo, check=True,
            capture_output=True, text=True).stdout

    def on_main(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, 'scripts/on_main.py', *args], cwd=self.repo, capture_output=True, text=True,
                              env={**os.environ, 'PYTHONDONTWRITEBYTECODE': '1'})

    def test_runs_on_the_code_the_branch_started_from_and_leaves_no_trace(self):
        before = self.git('status', '--porcelain')
        show = [sys.executable, '-c', 'print(open("file.txt").read())']
        self.assertEqual(self.on_main(*show).stdout.strip(), 'from main')
        self.assertEqual(self.on_main('--ref', 'HEAD', *show).stdout.strip(), 'from the branch')
        self.assertEqual((self.repo / 'file.txt').read_text(), 'an unfinished edit')
        self.assertEqual(self.git('status', '--porcelain'), before)
        self.assertEqual(self.git('stash', 'list'), '')
        self.assertEqual(len(self.git('worktree', 'list').splitlines()), 1)

    def test_passes_on_the_folder_and_the_exit_status(self):
        done = self.on_main('--dir', 'scripts', sys.executable, '-c', 'import os, sys; print(os.listdir()); sys.exit(4)')
        self.assertEqual(done.returncode, 4)
        self.assertIn('on_main.py', done.stdout)
        self.assertIn('Running ', done.stderr)

    @unittest.skipUnless(os.name == 'nt', 'only a batch file drops characters')
    def test_refuses_a_pattern_that_lost_its_caret(self):
        done = self.on_main('go', 'test', '-run', '$')
        self.assertEqual(done.returncode, 2)
        self.assertIn('-run NONE', done.stderr)
        self.assertNotIn('Checking out', done.stderr)


if __name__ == '__main__':
    unittest.main()
