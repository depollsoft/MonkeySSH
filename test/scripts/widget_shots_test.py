"""Tests for what scripts/widget_shots.py hands to Flutter. They draw nothing."""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import widget_shots as shots  # noqa: E402


class WidgetShotsTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tree = Path(folder.name)
        self.scenes = Path('build/shots/scenes.dart')

    def test_the_runner_finds_the_helper_and_is_removed(self):
        seen = {}
        # Named like a runner: the user's own file must survive.
        scene = self.tree / 'build/shots/after_shots_test.dart'
        scene.parent.mkdir(parents=True)
        scene.write_text('mine')

        def run(command, cwd, **_):
            runner = cwd / command[-1]
            seen['text'], seen['folder'] = runner.read_text(encoding='utf-8'), runner.parent
            return subprocess.CompletedProcess(command, 1, 'boom', '')

        args = argparse.Namespace(size='390x844', screen=True)
        with mock.patch.object(shots.subprocess, 'run', side_effect=run):
            self.assertEqual(shots.take(self.tree, self.scenes, self.tree / 'build/shots/after', args), 'boom')
        self.assertIn("import '../../test/helpers/widget_shots.dart';", seen['text'])
        self.assertIn("import 'scenes.dart';", seen['text'])
        self.assertIn('const Size(390, 844)', seen['text'])
        self.assertIn('fillScreen: true', seen['text'])
        self.assertEqual([file.read_text() for file in seen['folder'].iterdir()], ['mine'])
        self.assertTrue((ROOT / shots.HELPER).is_file())

    def test_a_silent_run_without_screenshots_is_not_success(self):
        args = argparse.Namespace(size='390x844', screen=True)
        for code in (1, 0):
            with mock.patch.object(shots.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, '', '')):
                self.assertTrue(shots.take(self.tree, self.scenes, self.tree / 'build/shots/after', args))

    def test_baseline_resolves_its_own_packages_without_building_helpers(self):
        (self.tree / 'pubspec.yaml').write_text(
            '    - assets/monkeymux/bin/linux-amd64/\n'
            '    - assets/monkeymux/bin/helpers-arm64.xz\n')
        with mock.patch.object(shots, 'prepare_checkout') as prepare:
            shots.prepare_baseline(self.tree)
        prepare.assert_called_once_with(self.tree)
        self.assertTrue((self.tree / 'assets/monkeymux/bin/linux-amd64').is_dir())
        self.assertTrue((self.tree / 'assets/monkeymux/bin/helpers-arm64.xz').is_file())
        self.assertTrue((self.tree / 'assets/monkeymux/manifest.json').is_file())


if __name__ == '__main__':
    unittest.main()
