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
        self.repo = Path(folder.name).resolve() / 'repo'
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

    def on_main(self, *args: str, script: str = '') -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, 'scripts/on_main.py', *args], cwd=self.repo, capture_output=True, text=True, input=script,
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

    def test_refuses_paths_that_lead_out_of_the_copy(self):
        file = self.repo / 'file.txt'
        for args in (
            ['--dir', '..', 'git', 'status'],
            ['git', 'log', str(file)],
            ['git', 'log', f'{self.repo.parent.as_posix()}/./repo/file.txt'],
            ['git', 'log', f'{self.repo.parent.as_posix()}/other/../repo/file.txt'],
            ['git', 'log', file.as_posix()],
            ['git', '-C', str(self.repo), 'status'],
        ):
            done = self.on_main(*args)
            self.assertEqual(done.returncode, 2, args)
            self.assertNotIn('Checking out', done.stderr)
        path = self.repo.as_posix()
        for place in {path, f'/{path[0].lower()}{path[2:]}' if os.name == 'nt' else path}:
            self.assertEqual(self.on_main(script=f'(cd {place}) && git status').returncode, 2, place)
        for middle in ('.', 'other/..'):
            target = f'{self.repo.parent.as_posix()}/{middle}/repo'
            self.assertEqual(self.on_main(script=f'(cd "{target}") && git status').returncode, 2)
        beside = f'{self.repo}.worktrees/other'
        self.assertEqual(self.on_main(sys.executable, '-c', 'import sys; print(sys.argv[1])', beside).stdout.strip(), beside)

    def test_script_with_a_space_in_the_checkout_name(self):
        self.repo = self.repo.rename(self.repo.with_name('working tree'))
        path = self.repo.as_posix()
        for name in (path.replace(' ', r'\ '), f'"{path}"', f"'{path}'"):
            result = self.on_main(script=f'cat {name}/file.txt')
            self.assertEqual(result.returncode, 2, name)
            self.assertNotIn('Checking out', result.stderr)

    def test_rejects_a_symlink_to_the_edited_checkout(self):
        link = self.repo.parent / 'link'
        try:
            link.symlink_to(self.repo, target_is_directory=True)
        except OSError:
            self.skipTest('cannot create directory symlinks here')
        for result in (self.on_main('git', 'log', str(link / 'file.txt')),
                       self.on_main(script=f'cat "{link.as_posix()}/file.txt"')):
            self.assertEqual(result.returncode, 2)
            self.assertNotIn('Checking out', result.stderr)

    def test_an_absolute_folder_means_the_same_folder_of_the_copy(self):
        show = [sys.executable, '-c', 'print(open("../file.txt").read())']
        for folder in (self.repo / 'scripts', f'{self.repo}/../{self.repo.name}/scripts'):
            self.assertEqual(self.on_main('--dir', str(folder), *show).stdout.strip(), 'from main')

    def test_runs_a_script_from_standard_input(self):
        done = self.on_main('--dir', 'scripts', script="cat ../file.txt | grep -E '^(from|to) main$'\nexit 5\n")
        self.assertEqual((done.returncode, done.stdout.strip()), (5, 'from main'))
        self.assertEqual(self.on_main().returncode, 2)

    @unittest.skipUnless(os.name == 'nt', 'only a batch file damages arguments')
    def test_refuses_arguments_that_a_batch_file_damaged(self):
        for args in (['go', 'test', '-run', '$'], ['bash', '-c', 'echo a ||  goto :error']):
            done = self.on_main(*args)
            self.assertEqual(done.returncode, 2)
            self.assertIn('standard input', done.stderr)
            self.assertNotIn('Checking out', done.stderr)


if __name__ == '__main__':
    unittest.main()
