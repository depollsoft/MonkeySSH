"""Checks of the store screenshot scripts. They need Pillow."""

import base64
import contextlib
import fcntl
import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import Mock, patch

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import generate_store_screenshots as capture
import store_demo_workspace as workspace
import store_media
import validate_store_screenshots as validate

APP = (ROOT / 'tool/store_screenshot_app.dart').read_text()
RENDERER = (ROOT / 'scripts/render_store_screenshots.swift').read_text()


class SceneContractTest(unittest.TestCase):
    """The app, the renderer and the scripts share store/scenes.json."""

    def test_app_has_the_same_scenes_in_the_same_order(self):
        block = APP.split('const _sceneNames = <String>[', 1)[1].split('];', 1)[0]
        self.assertEqual(re.findall(r"'([^']+)'", block), list(store_media.SCENES))

    def test_app_holds_the_duo_as_the_scenes_say(self):
        block = APP.split('const _duoPoseByScene', 1)[1].split('};', 1)[0]
        poses = dict(re.findall(r"'([^']+)': _DuoPose\.(\w+)", block))
        self.assertEqual(
            poses, {name: scene['duoPose'] for name, scene in store_media.SCENES.items()},
        )
        self.assertLessEqual(set(poses.values()), set(capture.DUO_POSES))

    def test_duo_pose_windows_are_a_third_of_the_capture_size(self):
        windows = {
            pose: (int(width) * 3, int(height) * 3)
            for pose, width, height in re.findall(r'  (\w+)\(Size\((\d+), (\d+)\)', APP)
        }
        self.assertEqual(windows, {name: pose.size for name, pose in capture.DUO_POSES.items()})

    def test_app_and_workspace_name_the_same_windows(self):
        for name in (workspace.FIX_WINDOW, workspace.DEPLOY_WINDOW, workspace.VIM_WINDOW):
            self.assertIn(f"'{name}'", APP)

    def test_renderer_designs_every_scene_and_layout(self):
        for name, scene in store_media.SCENES.items():
            self.assertIn(f'case "{name}": return', RENDERER)
            self.assertIn(f'"{scene["ground"]}": Look(', RENDERER)
            self.assertEqual([len(eye) for eye in scene['eyes']], [1, 1], name)
        layouts = {target.layout for target in capture.TARGETS.values()}
        documented = RENDERER.split('let device: String', 1)[0].rsplit('let scene: String', 1)[1]
        for layout in layouts:
            self.assertIn(layout, documented)

    def test_copy_names_the_device_and_keeps_to_plain_punctuation(self):
        for name in store_media.SCENES:
            copy = store_media.scene_copy(name, 'iPad')
            text = copy['headline'] + copy['detail']
            self.assertNotIn('{', text)
            self.assertEqual(len(copy['headline'].splitlines()), 2, name)
            for character in '\u2014\u2013\u201c\u201d\u2019':
                self.assertNotIn(character, text)
        self.assertIn('your iPad forgot', store_media.scene_copy('terminal', 'iPad')['detail'])

    def test_scenes_can_say_something_else_on_one_device(self):
        for name, scene in store_media.SCENES.items():
            for device in store_media.STORE_PAGES:
                there = store_media.scene_on(name, device)
                self.assertEqual(there, {**scene, **scene.get(device, {})})
                self.assertLessEqual(set(scene.get(device, {})), {'headline', 'detail', 'shows'})
        copy = store_media.scene_copy('approval', 'Mac', 'mac')
        self.assertIn('click Yes', copy['detail'])
        self.assertEqual(copy['headline'], store_media.SCENES['approval']['headline'])
        # Nobody taps on a Mac, and it has all of its keys.
        for name in store_media.SCENES:
            copy = store_media.scene_copy(name, 'Mac', 'mac')
            self.assertEqual(len(copy['headline'].splitlines()), 2, name)
            self.assertNotRegex(copy['headline'] + copy['detail'], r'\b(tap|bed|forgot)\b')

    def test_every_capture_target_has_store_pages(self):
        self.assertEqual(set(capture.TARGETS), set(store_media.STORE_PAGES))
        paths = [
            page.format(index=index)
            for target in capture.TARGETS.values() for page in target.pages for index in (1, 8)
        ]
        self.assertEqual(len(paths), len(set(paths)))


class DuoCaptureTest(unittest.TestCase):
    @staticmethod
    def _device_hub():
        """Presses Device Hub's buttons even where hingectl is installed."""
        return patch.object(capture, '_duo_hingectl', return_value=None)

    def test_press_targets_the_capture_simulator_window(self):
        replies = {
            'apps': {'devicehub': {'windows': [
                {'title': 'Duo Lead \u2013 iOS 27.1', 'frame': [0, 0, 500, 800]},
                {'title': 'iPhone Duo \u2013 iOS 27.1', 'frame': [600, 0, 500, 800]},
            ]}},
            'find': [
                {'desc': 'Partially Open', 'frame': [100, 700, 40, 20]},
                {'desc': 'Partially Open', 'frame': [700, 700, 40, 20]},
            ],
            'press': {},
        }
        requests = []

        def helper(request):
            requests.append(request)
            return replies[request['cmd']]

        with self._device_hub(), patch.object(capture, '_ax_helper', side_effect=helper):
            capture._set_duo_pose(capture.TARGETS['ios_duo'], 'DUO-UDID', {'pose': 'book'})
        self.assertEqual(requests[-1], {
            'cmd': 'press', 'app': 'devicehub',
            'match': {'role': 'AXButton', 'desc': 'Partially Open', 'index': 1},
        })

    def test_press_refuses_an_overlapping_window(self):
        with self._device_hub(), \
             patch.object(capture, '_ax_helper', return_value={'devicehub': {'windows': [
            {'title': 'Duo Lead \u2013 iOS 27.1', 'frame': [400, 0, 500, 800]},
            {'title': 'iPhone Duo \u2013 iOS 27.1', 'frame': [600, 0, 500, 800]},
        ]}}) as helper:
            with self.assertRaisesRegex(RuntimeError, "'Duo Lead – iOS 27.1' overlaps"):
                capture._set_duo_pose(capture.TARGETS['ios_duo'], 'DUO-UDID', {'pose': 'book'})
        self.assertEqual([call.args[0]['cmd'] for call in helper.call_args_list], ['apps'])

    def test_press_requires_one_capture_window(self):
        with self._device_hub(), \
             patch.object(capture, '_ax_helper', return_value={'devicehub': {'windows': [
            {'title': 'Duo Lead \u2013 iOS 27.1', 'frame': [0, 0, 500, 800]},
            {'title': 'iPhone Duo Pro \u2013 iOS 27.1', 'frame': [600, 0, 500, 800]},
        ]}}):
            with self.assertRaisesRegex(RuntimeError, "Open one Device Hub window for the 'iPhone Duo'"):
                capture._set_duo_pose(capture.TARGETS['ios_duo'], 'DUO-UDID', {'rotate': True})

    def test_environment_selects_the_capture_simulator_by_udid(self):
        windows = [{'title': 'iPhone 17 Pro \u2013 iOS 26.5', 'frame': [0, 0, 1100, 800]}]
        requests = []

        def helper(request):
            requests.append(request)
            if request['cmd'] == 'trusted':
                return {'trusted': True}
            if request['cmd'] == 'click':
                windows[0] = {**windows[0], 'title': 'iPhone Duo \u2013 iOS 27.1'}
                return {'at': [500, 300]}
            return {'devicehub': {'windows': list(windows)}}

        with self._device_hub(), patch.object(capture, '_ax_helper', side_effect=helper), \
             patch.object(capture.subprocess, 'check_output', return_value='27.1\n'), \
             patch.object(capture, '_ios_simulator_udids', return_value=['DUO-UDID']), \
             patch.object(capture, '_boot_ios_simulator', return_value='DUO-UDID'):
            capture._check_duo_environment()
        self.assertEqual([request for request in requests if request['cmd'] == 'click'], [{
            'cmd': 'click', 'app': 'devicehub',
            'match': {
                'role': 'AXStaticText', 'value': 'iPhone Duo',
                'id': 'TableRow.Device.DUO-UDID',
            },
        }])

    def test_environment_rejects_an_old_sdk_and_duplicate_names(self):
        with patch.object(capture.subprocess, 'check_output', return_value='27.0\n'), \
             patch.object(capture, '_ax_helper') as helper:
            with self.assertRaisesRegex(RuntimeError, 'need the iOS 27.1 SDK'):
                capture._check_duo_environment()
        helper.assert_not_called()
        with self._device_hub(), \
             patch.object(capture.subprocess, 'check_output', return_value='27.1\n'), \
             patch.object(capture, '_ax_helper', return_value={'trusted': True}), \
             patch.object(capture, '_ios_simulator_udids', return_value=['A', 'B']), \
             patch.object(capture, '_boot_ios_simulator') as boot:
            with self.assertRaisesRegex(RuntimeError, "Several iOS simulators are named 'iPhone Duo'"):
                capture._check_duo_environment()
        boot.assert_not_called()

    def test_pose_markers_drive_the_hinge_then_rotation(self):
        process = Mock(stdout=iter([
            capture.POSE_MARKER + '{"pose":"propped"}\n',
            capture.POSE_MARKER + '{"rotate":true}\n',
            capture.DONE_MARKER + '\n',
        ]))
        with patch.object(capture, 'flutter_environment', return_value={}), \
             patch.object(capture, 'flutter_command', return_value=['flutter']), \
             patch.object(capture.subprocess, 'Popen', return_value=process), \
             self._device_hub(), \
             patch.object(capture, '_press_device_hub_button') as press, \
             patch.object(capture, 'terminate_process'):
            capture._run_capture_app(capture.TARGETS['ios_duo'], 'device', [], [])
        self.assertEqual(
            [call.args for call in press.call_args_list],
            [('iPhone Duo', 'Partially Open'), ('iPhone Duo', 'Rotate Right')],
        )

    def test_hingectl_sets_presets_and_steps_orientation_like_rotate_right(self):
        tool = Path('/skills/hingectl')
        process = Mock(stdout=iter([
            capture.POSE_MARKER + '{"pose":"propped"}\n',
            capture.POSE_MARKER + '{"rotate":true}\n',
            capture.POSE_MARKER + '{"rotate":true}\n',
            capture.POSE_MARKER + '{"pose":"closed"}\n',
            capture.POSE_MARKER + '{"rotate":true}\n',
            capture.DONE_MARKER + '\n',
        ]))
        with patch.object(capture, 'flutter_environment', return_value={}), \
             patch.object(capture, 'flutter_command', return_value=['flutter']), \
             patch.object(capture.subprocess, 'Popen', return_value=process), \
             patch.object(capture, '_duo_hingectl', return_value=tool), \
             patch.object(capture.subprocess, 'run', return_value=Mock(returncode=0)) as run, \
             patch.object(capture, '_press_device_hub_button') as press, \
             patch.object(capture, 'terminate_process'):
            capture._run_capture_app(capture.TARGETS['ios_duo'], 'DUO-UDID', [], [])
        press.assert_not_called()
        self.assertEqual([call.args[0] for call in run.call_args_list], [
            [str(tool), 'DUO-UDID', 'partial'],
            [str(tool), 'DUO-UDID', '--orientation', 'landscape-right'],
            [str(tool), 'DUO-UDID', '--orientation', 'pud'],
            # A preset turns the device upright again.
            [str(tool), 'DUO-UDID', 'closed'],
            [str(tool), 'DUO-UDID', '--orientation', 'landscape-right'],
        ])

    def test_hingectl_failure_stops_the_capture(self):
        with patch.object(capture, '_duo_hingectl', return_value=Path('/skills/hingectl')), \
             patch.object(capture.subprocess, 'run', return_value=Mock(
                 returncode=1, stdout='', stderr='not an iPhone Duo simulator',
             )):
            with self.assertRaisesRegex(RuntimeError, 'hingectl partial failed: not an iPhone Duo'):
                capture._set_duo_pose(capture.TARGETS['ios_duo'], 'DUO-UDID', {'pose': 'book'})

    def test_environment_with_hingectl_needs_no_device_hub(self):
        with patch.object(capture, '_duo_hingectl', return_value=Path('/skills/hingectl')), \
             patch.object(capture, '_ax_helper') as helper, \
             patch.object(capture.subprocess, 'check_output', return_value='27.1\n'), \
             patch.object(capture, '_ios_simulator_udids', return_value=['DUO-UDID']), \
             patch.object(capture, '_boot_ios_simulator', return_value='DUO-UDID') as boot:
            capture._check_duo_environment()
        helper.assert_not_called()
        boot.assert_called_once_with('iPhone Duo')

    def test_hingectl_location(self):
        with tempfile.TemporaryDirectory() as directory:
            tool = Path(directory) / 'hingectl'
            tool.write_text('#!/bin/sh\n')
            missing = str(Path(directory) / 'missing')
            with patch.dict(capture.os.environ, {'STORE_SCREENSHOT_DUO_HINGECTL': str(tool)}):
                self.assertEqual(capture._duo_hingectl(), tool)
            # A relative path names that file, not a command on PATH.
            previous = Path.cwd()
            capture.os.chdir(directory)
            try:
                with patch.dict(capture.os.environ, {'STORE_SCREENSHOT_DUO_HINGECTL': './hingectl'}):
                    self.assertEqual(capture._duo_hingectl(), Path.cwd() / 'hingectl')
            finally:
                capture.os.chdir(previous)
            # Empty picks Device Hub.
            with patch.dict(capture.os.environ, {'STORE_SCREENSHOT_DUO_HINGECTL': ''}):
                self.assertIsNone(capture._duo_hingectl())
            with patch.dict(capture.os.environ, {'STORE_SCREENSHOT_DUO_HINGECTL': missing}):
                with self.assertRaisesRegex(RuntimeError, 'names no file'):
                    capture._duo_hingectl()
            # Without the skill installed, Device Hub it is.
            environment = {
                key: value for key, value in capture.os.environ.items()
                if key != 'STORE_SCREENSHOT_DUO_HINGECTL'
            }
            with patch.dict(capture.os.environ, environment, clear=True), \
                 patch.object(capture, 'DEFAULT_DUO_HINGECTL', missing):
                self.assertIsNone(capture._duo_hingectl())

    def test_duo_capture_uses_pose_display_and_exact_size(self):
        def fake_screenshot(size):
            def run(command, **_):
                Image.new('RGB', size, '#202030').save(command[-1])
                return subprocess.CompletedProcess(command, 0)
            return run

        target = capture.TARGETS['ios_duo']
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'home.png'
            with patch.object(capture.subprocess, 'run', side_effect=fake_screenshot((2853, 2007))) as run:
                capture._capture_screen(target, 'device', output, pose='book')
            self.assertIn('--display=3', run.call_args.args[0])
            with patch.object(capture.subprocess, 'run', side_effect=fake_screenshot((2007, 2853))):
                with self.assertRaisesRegex(RuntimeError, 'book should give'):
                    capture._capture_screen(target, 'device', output, pose='book')
            with self.assertRaisesRegex(RuntimeError, 'no known iPhone Duo pose'):
                capture._capture_screen(target, 'device', output, pose=None)


class CaptureTest(unittest.TestCase):
    def test_options_pick_targets(self):
        def names(platform):
            return [target.name for target in capture._targets_for_platform(platform)]

        self.assertEqual(names('ios'), ['ios_phone', 'ios_ipad', 'ios_duo'])
        self.assertEqual(names('duo'), ['ios_duo'])
        self.assertEqual(
            names('android'), ['android_phone', 'android_7_tablet', 'android_10_tablet'],
        )
        self.assertEqual(names('both'), list(capture.TARGETS))
        self.assertEqual(names('mac'), ['mac'])
        self.assertEqual(names('ios_ipad'), ['ios_ipad'])

    def test_rendering_and_the_gallery_never_start_a_workspace(self):
        with patch.object(capture, 'StoreDemo') as demo, \
             patch.object(capture, '_prefer_stable_xcode'), \
             patch.object(capture, 'render_pages') as render, \
             patch.object(capture, '_write_gallery') as gallery:
            with patch.object(sys, 'argv', ['capture', 'ios_ipad', '--render-only', '--scene', 'home']):
                capture.main()
            with patch.object(sys, 'argv', ['capture', '--gallery-only']):
                capture.main()
        demo.assert_not_called()
        render.assert_called_once_with(capture.TARGETS['ios_ipad'], ['home'])
        gallery.assert_called_once_with()

    def _run_app(self, lines, missing, returncode=0, target='ios_phone'):
        process = Mock(stdout=iter(line + '\n' for line in lines), returncode=returncode)
        with patch.object(capture, 'flutter_environment', return_value={}), \
             patch.object(capture, 'flutter_command', return_value=['flutter']), \
             patch.object(capture.subprocess, 'Popen', return_value=process), \
             patch.object(capture, '_capture_screen') as screen, \
             patch.object(capture, 'terminate_process') as terminate:
            try:
                capture._run_capture_app(capture.TARGETS[target], 'device', [], missing)
            finally:
                terminate.assert_called_once_with(process, timeout=20)
        return screen

    @staticmethod
    def _marks(text):
        data = base64.b64encode(gzip.compress(text.encode())).decode()
        half = len(data) // 2
        return [
            capture.MARKS_MARKER + json.dumps({'part': part, 'of': 2, 'data': data[slice(*ends)]})
            for part, ends in enumerate(((0, half), (half, None)))
        ]

    def test_scenes_are_saved_with_their_marks(self):
        missing = ['chat', 'home']
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(capture, 'CAPTURES', Path(directory)):
            screen = self._run_app([
                *self._marks('{"scene": 1}'), capture.READY_MARKER + '{"scene":"chat"}',
                *self._marks('{"scene": 2}'), capture.READY_MARKER + '{"scene":"home"}',
                capture.DONE_MARKER,
            ], missing)
            folder = Path(directory) / 'ios_phone'
            self.assertEqual((folder / 'chat.json').read_text(), '{"scene": 1}')
            self.assertEqual((folder / 'home.json').read_text(), '{"scene": 2}')
        self.assertEqual(missing, [])
        self.assertEqual(
            [call.args[2].name for call in screen.call_args_list], ['chat.png', 'home.png'],
        )

    def test_the_mac_app_draws_its_own_captures(self):
        missing = ['chat']
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(capture, 'CAPTURES', Path(directory) / 'raw'):
            picture = Path(directory) / 'drawn.png'
            picture.write_text('the window')
            screen = self._run_app([
                *self._marks('{}'),
                capture.READY_MARKER + json.dumps({'scene': 'chat', 'picture': str(picture)}),
                capture.DONE_MARKER,
            ], missing, target='mac')
            self.assertEqual((Path(directory) / 'raw/mac/chat.png').read_text(), 'the window')
            self.assertFalse(picture.exists())
        self.assertEqual(missing, [])
        screen.assert_not_called()

    def test_app_failures_stop_flutter(self):
        for lines, message in (
            ([capture.ERROR_MARKER + 'no window'], 'no window'),
            ([], 'ended before its last scene'),
        ):
            with self.subTest(lines=lines), self.assertRaisesRegex(RuntimeError, message):
                self._run_app(lines, ['chat'])

    def test_a_failed_capture_goes_on_at_the_missing_scene_once(self):
        target = capture.TARGETS['android_phone']
        for failures in (1, 2):
            attempts = []

            def run(_, __, defines, missing):
                attempts.append(list(missing))
                self.assertIn(
                    f'--dart-define=STORE_SCREENSHOT_SCENES={",".join(missing)}', defines,
                )
                if len(attempts) <= failures:
                    if 'chat' in missing:
                        missing.remove('chat')
                    raise RuntimeError('timed out')
                missing.clear()

            demo = Mock()
            with self.subTest(failures=failures), \
                 patch.object(capture, 'prepare_device', return_value='device'), \
                 patch.object(capture, 'capture_defines', return_value=[]), \
                 patch.object(capture, 'display_override') as display, \
                 patch.object(capture, 'clean_status_bar') as status_bar, \
                 patch.object(capture, '_run_capture_app', side_effect=run):
                for context in (display, status_bar):
                    context.return_value.__enter__ = Mock()
                    context.return_value.__exit__ = Mock(return_value=False)
                if failures == 1:
                    capture.capture_target(target, demo, ['chat', 'home'])
                else:
                    with self.assertRaisesRegex(RuntimeError, 'timed out'):
                        capture.capture_target(target, demo, ['chat', 'home'])
            self.assertEqual(attempts, [['chat', 'home'], ['home']])
            self.assertEqual(demo.ensure_ready.call_count, 2)

    def test_the_status_bar_shows_a_friday(self):
        shown = datetime.fromisoformat(capture._status_bar_time())
        self.assertEqual((shown.year, shown.strftime('%a %H:%M')), (2000, 'Fri 09:41'))

    def test_status_bar_is_restored_after_a_failure(self):
        for name, last in (
            ('ios_phone', ['xcrun', 'simctl', 'status_bar', 'device', 'clear']),
            ('android_phone', ['cmd', 'uimode', 'night', 'auto']),
        ):
            with self.subTest(target=name), \
                 patch.object(capture, '_adb_path', return_value=Path('/adb')), \
                 patch.object(capture.subprocess, 'check_output', return_value='Night mode: auto\n'), \
                 patch.object(capture.subprocess, 'run') as run, \
                 self.assertRaisesRegex(RuntimeError, 'capture failed'):
                with capture.clean_status_bar(capture.TARGETS[name], 'device'):
                    raise RuntimeError('capture failed')
            self.assertEqual(run.call_args.args[0][-len(last):], last)

    def test_flutter_launch(self):
        demo = Mock(
            port=2223, username='demo', private_key_b64='key', host_key_b64='host',
            host_key_fingerprint='print', workspace='shop', directory=Path('/shop'),
            preview_port=8080,
        )
        for target in capture.TARGETS.values():
            defines = capture.capture_defines(target, demo)
            self.assertIn(f'--dart-define=STORE_SCREENSHOT_TARGET={target.name}', defines)
            self.assertIn('--dart-define=STORE_SCREENSHOT_WORKSPACE_PATH=/shop', defines)
            for define in defines:
                name = define.split('=')[1]
                self.assertTrue(
                    name in APP or f"'{name}'" in (ROOT / 'lib/app/store_capture.dart').read_text()
                    or subprocess.run(
                        ['git', 'grep', '-q', name, '--', 'lib'], cwd=ROOT, check=False,
                    ).returncode == 0,
                    f'nothing reads {name}',
                )
            env = {}
            with patch.object(capture.subprocess, 'run') as run:
                command = capture.flutter_command(target, 'device', env, defines)
            self.assertEqual(command[:2], ['flutter', 'run'])
            # Without its own ID, the Mac app would open its owner's data.
            self.assertEqual(
                env.get('FLUTTER_XCODE_PRODUCT_BUNDLE_IDENTIFIER'),
                capture.MAC_BUNDLE_ID if target.name == 'mac' else None,
            )
            self.assertEqual('--flavor' in command, target.platform == 'ios')
            build = run.call_args.args[0] if target.platform == 'android' else command
            self.assertEqual(run.called, target.platform == 'android')
            self.assertEqual(build[-len(defines):], defines)
            self.assertIn('tool/store_screenshot_app.dart', build)

    def test_android_capture_rejects_another_foreground_app(self):
        states = [
            ('topResumedActivity=ActivityRecord{ xyz.depollsoft.monkeyssh/.MainActivity }', True),
            ('mResumedActivity: ActivityRecord{ xyz.depollsoft.monkeyssh/.MainActivity }', True),
            ('topResumedActivity=ActivityRecord{ another.app/.MainActivity }', False),
            ('mResumedActivity: ActivityRecord{ xyz.depollsoft.monkeyssh/.MainActivity }\n'
             'topResumedActivity=ActivityRecord{ another.app/.MainActivity }', False),
            ('', False),
        ]
        for activity, valid in states:
            with self.subTest(activity=activity):
                with patch.object(capture, '_adb_path', return_value=Path('/test/adb')):
                    with patch.object(capture.subprocess, 'check_output', return_value=activity):
                        if valid:
                            capture._assert_android_capture_foreground('emulator-5580')
                        else:
                            with self.assertRaisesRegex(RuntimeError, 'dedicated emulator'):
                                capture._assert_android_capture_foreground('emulator-5580')

    def test_android_display_restores_existing_overrides_and_reports_cleanup_failure(self):
        failure = RuntimeError('size restore failed')
        for restore_failure in (None, failure):
            with self.subTest(restore_failure=restore_failure), \
                 patch.object(capture, '_adb_path', return_value=Path('/adb')), \
                 patch.object(capture.subprocess, 'check_output', side_effect=[
                     'Physical size: 100x200\nOverride size: 80x160\n',
                     'Physical density: 100\nOverride density: 90\n',
                 ]), \
                 patch.object(capture.subprocess, 'run', side_effect=[
                     None, None, restore_failure, None,
                 ]) as adb:
                def configure():
                    with capture.display_override(capture.TARGETS['android_phone'], 'device'):
                        self.assertEqual(adb.call_count, 2)

                if restore_failure:
                    with self.assertRaises(RuntimeError) as raised:
                        configure()
                    self.assertIs(raised.exception, failure)
                else:
                    configure()
                self.assertEqual(
                    [call.args[0][-2:] for call in adb.call_args_list[2:]],
                    [['size', '80x160'], ['density', '90']],
                )

    def test_ios_text_size_is_restored_and_left_alone_elsewhere(self):
        with patch.object(capture.subprocess, 'check_output', return_value='large\n'), \
             patch.object(capture.subprocess, 'run') as run:
            with capture.display_override(capture.TARGETS['ios_ipad'], 'device'):
                self.assertEqual(run.call_args.args[0][-1], 'extra-extra-large')
            self.assertEqual(run.call_args.args[0][-1], 'large')
            run.reset_mock()
            with capture.display_override(capture.TARGETS['ios_phone'], 'device'):
                pass
            run.assert_not_called()

    def test_ios_simulator_lookup_prefers_booted_and_falls_back_on_boot_error(self):
        payload = json.dumps({
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {'name': 'iPad Pro 13-inch (M5)', 'udid': 'BROKEN-27', 'state': 'Shutdown'},
                ],
                'com.apple.CoreSimulator.SimRuntime.iOS-26-5': [
                    {'name': 'iPad Pro 13-inch (M5)', 'udid': 'GOOD-26', 'state': 'Booted'},
                ],
            },
        }).encode()
        with patch.object(capture.subprocess, 'check_output', return_value=payload):
            self.assertEqual(
                capture._ios_simulator_udids('iPad Pro 13-inch (M5)'),
                ['GOOD-26', 'BROKEN-27'],
            )

        def fake_run(command, **kwargs):
            if command[:3] == ['xcrun', 'simctl', 'bootstatus'] and command[3] == 'BROKEN-27':
                raise subprocess.CalledProcessError(145, command)
            return subprocess.CompletedProcess(command, 0)

        with patch.object(capture, '_ios_simulator_udids', return_value=['BROKEN-27', 'GOOD-26']), \
             patch.object(capture.subprocess, 'run', side_effect=fake_run):
            self.assertEqual(
                capture._boot_ios_simulator('iPad Pro 13-inch (M5)'),
                'GOOD-26',
            )


class PageTest(unittest.TestCase):
    def test_pages_go_to_every_listing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            captures = root / 'raw'
            (captures / 'android_phone').mkdir(parents=True)
            (captures / 'android_phone/home.png').touch()

            def render(pages):
                [page] = pages
                self.assertEqual(page['device'], 'android_phone')
                self.assertEqual(page['raw'], str(captures / 'android_phone/home'))
                Path(page['output']).parent.mkdir(parents=True)
                Path(page['output']).write_text('page')

            with patch.object(capture, 'ROOT', root), patch.object(capture, 'CAPTURES', captures), \
                 patch.object(capture, 'run_renderer', side_effect=render):
                capture.render_pages(capture.TARGETS['android_phone'], ['home'])
                with self.assertRaisesRegex(RuntimeError, 'no android_phone capture of chat'):
                    capture.render_pages(capture.TARGETS['android_phone'], ['chat'])
            number = list(store_media.SCENES).index('home') + 1
            for variant in ('production', 'private'):
                page = root / f'android/fastlane/metadata-{variant}/android/en-US/images/phoneScreenshots/{number}.png'
                self.assertEqual(page.read_text(), 'page')

    def test_gallery_shows_the_first_three_phone_pages(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(capture, 'ROOT', Path(directory)):
            for index, color in ((1, '#123456'), (2, '#654321'), (3, '#abcdef')):
                page = Path(directory) / capture.TARGETS['ios_phone'].pages[0].format(index=index)
                page.parent.mkdir(parents=True, exist_ok=True)
                Image.new('RGB', (1320, 2868), color).save(page)
            with Image.open(capture._write_gallery()) as image:
                self.assertEqual(image.size, (2028, 1434))
                colors = [image.getpixel((x, 700))[:3] for x in (300, 1000, 1700)]
        self.assertEqual(colors, [(0x12, 0x34, 0x56), (0x65, 0x43, 0x21), (0xAB, 0xCD, 0xEF)])

    def test_validator_wants_the_headline_and_the_app(self):
        scene = store_media.SCENES['approval']
        path = ROOT / 'ios/fastlane/screenshots/en-US/02_iphone_6_9.png'
        validate.require_scene(path, 'It wants to deploy. On a Friday. Yes npm run deploy', scene)
        for text, missing in (
            ('It wants to deploy. Yes npm run deploy', 'On a Friday'),
            ('It wants to deploy. On a Friday. Yes', 'npm run deploy'),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, missing):
                validate.require_scene(path, text, scene)
        # Longer texts may have a misread letter, but not a short one like "Yes".
        validate.require_scene(path, 'It wants to deplay. On a Friday. Yes npm run deploy', scene)
        with self.assertRaisesRegex(ValueError, "show 'Yes'"):
            validate.require_scene(path, 'It wants to deploy. On a Friday. Yos npm run deploy', scene)
        with self.assertRaisesRegex(ValueError, 'Pro badge'):
            validate.require_scene(
                path, 'It wants to deploy. On a Friday. Yes npm run deploy', {**scene, 'pro': True},
            )

    def test_private_content_is_refused(self):
        store_media.reject_private_content('page', '/Users/Shared/banana-stand dev@mac-studio.local')
        for text in ('/Users/someone/project', '/Users/SharedAlice/project', 'depoll@127.0.0.1',
                     'sk-ant-abc', "MonkeySSH isn't responding", 'Would Like to Send You Notifications'):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, 'page appears to show'):
                store_media.reject_private_content('page', text)

    def test_validator_refuses_alpha_and_wrong_sizes(self):
        with tempfile.TemporaryDirectory() as directory:
            page = Path(directory) / 'page.png'
            Image.new('RGB', (30, 20)).save(page)
            validate.validate_file(page, (30, 20))
            with self.assertRaisesRegex(ValueError, 'expected 20x30'):
                validate.validate_file(page, (20, 30))
            Image.new('RGBA', (30, 20)).save(page)
            with self.assertRaisesRegex(ValueError, 'alpha'):
                validate.validate_file(page, (30, 20))

    def test_copies_of_a_page_are_read_once_unless_they_stand_for_another_scene(self):
        with tempfile.TemporaryDirectory() as directory:
            pages = {
                Path(directory) / page: store_media.SCENES[scene] for page, scene in (
                    ('production-1.png', 'chat'), ('private-1.png', 'chat'), ('production-2.png', 'approval'),
                )
            }
            for path in pages:
                path.write_text('the chat page')
            self.assertEqual(
                [scene['name'] for scene in validate.unique_pages(pages).values()], ['chat', 'approval'],
            )


class DemoWorkspaceTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        # Deleting a run watches for late writes for ten seconds.
        sleep = time.sleep
        shorter = patch.object(workspace.time, 'sleep', side_effect=lambda seconds: sleep(min(seconds, 0.05)))
        shorter.start()
        self.addCleanup(shorter.stop)

    def test_missing_agents_stop_before_anything_starts(self):
        with patch.object(workspace.shutil, 'which', side_effect=lambda name: None if name == 'codex' else name), \
             patch.object(workspace, 'remove_stale_runs') as remove:
            with self.assertRaisesRegex(RuntimeError, 'sign in to: codex$'):
                workspace.StoreDemo()
        remove.assert_not_called()

    def test_workspace_is_apart_from_the_session_that_runs_it(self):
        with patch.dict(os.environ, {
            'CLAUDECODE': '1', 'MONKEYMUX_WORKSPACE': 'mine', 'TMUX': 'mine',
            'XDG_RUNTIME_DIR': '/mine', 'CLAUDE_CODE_USE_BEDROCK': '1',
        }):
            env = workspace.monkeymux_environment(self.folder)
        self.assertEqual(env['XDG_RUNTIME_DIR'], str(self.folder))
        self.assertEqual(env['CLAUDE_CODE_USE_BEDROCK'], '1')
        for name in ('CLAUDECODE', 'MONKEYMUX_WORKSPACE', 'TMUX'):
            self.assertNotIn(name, env)

    def test_the_app_reaches_only_the_demo_workspace(self):
        demo = object.__new__(workspace.StoreDemo)
        demo._run, demo.port, demo.username = self.folder, 2223, 'dev'
        demo._runtime = self.folder / 'run'
        (self.folder / 'client_key.pub').write_text('key')
        with patch.object(workspace.subprocess, 'run'), \
             patch.object(workspace.subprocess, 'Popen') as popen, \
             patch.object(demo, '_wait_for_sshd'):
            demo._start_sshd()
        self.assertIn(
            f'SetEnv XDG_RUNTIME_DIR={self.folder}/run',
            (self.folder / 'sshd_config').read_text(),
        )
        # A pipe that nobody reads would block sshd.
        self.assertEqual(Path(popen.call_args.kwargs['stdout'].name), self.folder / 'sshd.log')

    def test_socket_paths_stay_within_the_limit(self):
        longest = f'monkeyssh/monkeymux/monkeymux-acp-{"0" * 32}.sock'
        runtime = workspace._runtime_directory(
            workspace.RUN_PARENT / f'{workspace.RUN_PREFIX}{"0" * 8}',
        )
        self.assertLess(len(str(runtime / longest)), 104)

    def test_project_starts_committed_with_the_bug_and_belongs_to_its_run(self):
        project, run = self.folder / 'banana-stand', self.folder / 'run'
        workspace.create_project(project, owner=run)
        status = subprocess.run(
            ['git', 'status', '--porcelain'], cwd=project, check=True,
            stdout=subprocess.PIPE, text=True,
        ).stdout
        self.assertEqual(status, '')
        self.assertIn('qty > BUNCH_SIZE', (project / 'src/cart.js').read_text())
        with self.assertRaisesRegex(RuntimeError, 'already exists'):
            workspace.create_project(project, owner=run)
        workspace.remove_project(project, owner=self.folder / 'another')
        self.assertTrue(project.exists())
        workspace.remove_project(project, owner=run)
        self.assertFalse(project.exists())

    @unittest.skipIf(shutil.which('node') is None, 'needs Node.js')
    def test_a_deploy_stays_in_the_project(self):
        project = self.folder / 'banana-stand'
        workspace.create_project(project, owner=self.folder / 'run')
        for _ in range(2):
            subprocess.run(
                ['node', 'scripts/deploy.js'], cwd=project, check=True, stdout=subprocess.DEVNULL,
                env={**os.environ, 'LIVE_DIR': str(self.folder / 'elsewhere')},
            )
        self.assertTrue((project / 'live/src/cart.js').is_file())
        self.assertEqual([path.name for path in self.folder.iterdir()], ['banana-stand'])
        status = subprocess.run(
            ['git', 'status', '--porcelain'], cwd=project, check=True,
            stdout=subprocess.PIPE, text=True,
        ).stdout
        self.assertEqual(status, '')

    def test_a_capture_leaves_a_workspace_of_the_same_name_alone(self):
        with patch.object(workspace.Path, 'home', return_value=self.folder):
            workspace.require_no_saved_workspace()
            saved = self.folder / '.monkeyssh/state/workspaces/NAME.json'
            saved = saved.with_stem(hashlib.sha256(b'banana-stand').hexdigest()[:24])
            saved.parent.mkdir(parents=True)
            saved.touch()
            with self.assertRaisesRegex(RuntimeError, 'called banana-stand already'):
                workspace.require_no_saved_workspace()

    def test_only_interrupted_runs_are_cleaned_up(self):
        for name in ('ended', 'running', 'other', 'planted'):
            run = self.folder / f'{workspace.RUN_PREFIX}{name}'
            run.mkdir()
            if name != 'other':
                (run / 'lock').touch()
        # Anybody could have put a program in this one.
        (self.folder / f'{workspace.RUN_PREFIX}planted').chmod(0o777)
        (self.folder / f'{workspace.RUN_PREFIX}linked').symlink_to(self.folder / 'elsewhere')
        with (self.folder / f'{workspace.RUN_PREFIX}running/lock').open('w') as lock, \
             patch.object(workspace, 'RUN_PARENT', self.folder), \
             patch.object(workspace, 'PROJECT_PARENT', self.folder), \
             patch.object(workspace, '_kill_workspace') as kill:
            fcntl.flock(lock, fcntl.LOCK_EX)
            workspace.remove_stale_runs()
        self.assertEqual(kill.call_count, 1)
        self.assertEqual(
            sorted(path.name for path in self.folder.iterdir()),
            [f'{workspace.RUN_PREFIX}{name}' for name in ('linked', 'other', 'planted', 'running')],
        )

    def test_a_run_is_deleted_after_its_helpers_quit(self):
        run = self.folder / 'run'
        run.mkdir()
        helper = subprocess.Popen(
            ['sh', '-c', 'sleep 0.6; mkdir -p "$0late"', f'{run}/'],
        )
        try:
            workspace._remove_run(run)
            self.assertIsNotNone(helper.poll())
        finally:
            helper.wait(timeout=5)
        self.assertFalse(run.exists())

    def test_cleanup_goes_on_after_a_failed_step(self):
        demo = object.__new__(workspace.StoreDemo)
        demo._run, demo.directory = self.folder / 'run', self.folder / 'project'
        demo._run.mkdir()
        demo._monkeymux = demo._run / 'monkeymux'
        demo._runtime = demo._run / 'run'
        demo._chats, demo._lock = Mock(), Mock()
        with patch.object(workspace, '_kill_workspace', side_effect=BrokenPipeError()), \
             patch.object(demo, '_stop_sshd') as stop, patch('sys.stderr'):
            # A failure of the capture stays the reported one.
            demo.__exit__(RuntimeError, RuntimeError('capture'), None)
            stop.assert_called_once_with()
            self.assertFalse(demo._run.exists())
            demo._run.mkdir()
            with self.assertRaises(BrokenPipeError):
                demo.__exit__(None, None, None)
        self.assertEqual(demo._chats.remove_transcripts.call_count, 2)

    def test_only_chats_in_the_wrong_state_are_opened_again(self):
        chats = workspace.DemoChats(Path('/monkeymux'), {}, self.folder)
        every = (workspace.FIX_CHAT, workspace.DEPLOY_CHAT, *workspace.OTHER_CHATS)
        windows = {
            chat.name: {'id': chat.name, 'status': chat.status} for chat in every
        }
        # A recorded video tapped Yes.
        windows[workspace.DEPLOY_WINDOW]['status'] = 'idle'
        with patch.object(workspace, 'MonkeyMuxTools') as tools, \
             patch.object(chats, 'windows', return_value=windows), \
             patch.object(chats, '_open') as reopen:
            chats.ensure_ready()
        # The load test ends by itself, so it always starts again.
        expected = [workspace.DEPLOY_WINDOW, 'Load test checkout']
        closed = tools.return_value.__enter__.return_value.call.call_args_list
        self.assertEqual([call.kwargs['window'] for call in closed], expected)
        self.assertEqual([call.args[0].name for call in reopen.call_args_list], expected)

    def test_auto_mode_is_set_after_the_window_inherits_default_permissions(self):
        chats = workspace.DemoChats(Path('/monkeymux'), {}, self.folder)
        window = {'id': '@1', 'status': 'idle', 'acp': {'mode': 'default', 'completedTurns': 1}}
        with patch.object(workspace, 'MonkeyMuxTools') as tools, \
             patch.object(chats, 'windows', return_value={workspace.FIX_WINDOW: window}):
            call = tools.return_value.__enter__.return_value.call
            call.side_effect = lambda tool, **_: {'window': window} if tool == 'create_window' else {}
            chats._open(workspace.FIX_CHAT)
        self.assertEqual([entry.args[0] for entry in call.call_args_list],
                         ['create_window', 'configure_window', 'send_prompt', 'read_window'])
        create, configure, send, _ = call.call_args_list
        self.assertIsNone(create.kwargs.get('prompt'))
        self.assertEqual(configure.kwargs['mode'], 'auto')
        self.assertEqual(configure.kwargs['window'], window['id'])
        self.assertEqual(send.kwargs['text'], workspace.FIX_CHAT.prompt)
        self.assertEqual(send.kwargs['window'], window['id'])

    def test_the_deploy_chat_has_to_ask_for_the_deploy(self):
        # The request itself has no title, so the check reads the transcript.
        blocked = {workspace.DEPLOY_WINDOW: {'id': '@1', 'status': 'blocked'}}
        chats = workspace.DemoChats(Path('/monkeymux'), {}, self.folder)
        for commands, outcome in (
            (['npm test', 'npm run deploy'], contextlib.nullcontext()),
            (['npm test'] * 4, self.assertRaisesRegex(RuntimeError, 'asked for permission: npm test')),
        ):
            shown = iter(commands)
            with self.subTest(commands=commands), patch.object(workspace, 'MonkeyMuxTools') as tools, \
                 patch.object(chats, 'windows', return_value=blocked):
                call = tools.return_value.__enter__.return_value.call
                call.side_effect = lambda tool, **_: {'transcript': [
                    # What the prompt says must not count.
                    {'role': 'user', 'text': workspace.DEPLOY_CHAT.prompt},
                    {'role': 'tool', 'title': 'Terminal'},
                    {'role': 'tool', 'title': next(shown)},
                    {'role': 'tool', 'status': 'pending'},
                ]} if tool == 'read_window' else {}
                with outcome:
                    chats._open(workspace.DEPLOY_CHAT)
                used = [entry.args[0] for entry in call.call_args_list]
                self.assertEqual(used.count('create_window'), len(commands))
                self.assertEqual(used.count('close_window'), len(commands) - 1)

    def test_vim_opens_again_only_after_a_video_left_it(self):
        demo = object.__new__(workspace.StoreDemo)
        demo.workspace, demo.directory, demo._run = 'shop', self.folder, self.folder
        demo._monkeymux, demo._env, demo._chats = Path('/monkeymux'), {}, Mock()
        demo._chats.windows.return_value = {workspace.VIM_WINDOW: {'id': '@9'}}
        for screens, expected in (
            ([workspace.VIM_TEXT], ['read_window']),
            # The shell, the new shell, and Vim in it.
            (['banana-stand %', 'banana-stand %', workspace.VIM_TEXT],
             ['read_window', 'close_window', 'create_window', 'read_window', 'send_keys', 'read_window']),
        ):
            shown = iter(screens)
            with self.subTest(screens=screens), patch.object(workspace, 'MonkeyMuxTools') as tools:
                call = tools.return_value.__enter__.return_value.call
                call.side_effect = lambda tool, **_: {'screen': next(shown)} if tool == 'read_window' else {}
                demo._ensure_vim()
                self.assertEqual([entry.args[0] for entry in call.call_args_list], expected)

    def test_slow_hosts_get_more_time_to_list_windows(self):
        chats = workspace.DemoChats(Path('/monkeymux'), {}, self.folder)
        tools = Mock()
        tools.call.side_effect = [RuntimeError('i/o timeout'), {'windows': [{'name': 'vim'}]}]
        self.assertEqual(chats.windows(tools), {'vim': {'name': 'vim'}})
        tools.call.side_effect = RuntimeError('no such workspace')
        with self.assertRaisesRegex(RuntimeError, 'no such workspace'):
            chats.windows(tools)

    def test_another_agent_gets_the_work_or_the_chat_starts_again(self):
        window = {'id': '@1', 'status': 'idle', 'acp': {'bridgeId': 'b1', 'completedTurns': 1}}
        chats = workspace.DemoChats(Path('/monkeymux'), {}, self.folder)
        # Claude Code can also have a plugin of its own that runs Codex.
        helpers = iter([[{'title': 'codex-rescue'}], None, [{'title': 'Codex · Review the fix'}]])
        with patch.object(workspace, 'MonkeyMuxTools') as tools, \
             patch.object(workspace, 'AcpBridge') as bridge, \
             patch.object(chats, 'windows', return_value={workspace.REVIEW_WINDOW: window}):
            call = tools.return_value.__enter__.return_value.call
            call.side_effect = lambda tool, **_: {
                'create_window': {'window': window},
                'read_window': {'transcript': []},
            }.get(tool, {}) | ({'subagents': next(helpers)} if tool == 'read_window' else {})
            chats._open(workspace.REVIEW_CHAT)
        used = [entry.args[0] for entry in call.call_args_list]
        self.assertEqual(used.count('create_window'), 3)
        self.assertEqual(used.count('close_window'), 2)
        created = next(entry for entry in call.call_args_list if entry.args[0] == 'create_window')
        self.assertIsNone(created.kwargs['prompt'])
        # The tools only reach a session that starts after MonkeyMux knows the helper.
        (configure, config), (start, session) = (
            entry.args for entry in bridge.return_value.__enter__.return_value.request.call_args_list[:2])
        self.assertEqual((configure, start), ('monkeyssh/handoff/configure', 'session/new'))
        self.assertEqual([agent['id'] for agent in config['agents']], ['codex'])
        self.assertFalse(config['autoApprove'])
        self.assertEqual(session['mcpServers'][0]['command'], 'monkeymux:agent-handoff')

    def test_transcripts_of_this_run_are_removed_and_others_stay(self):
        shop = Path('/Users/Shared/shop')
        project = self.folder / '.claude/projects/-Users-Shared-shop'
        codex = self.folder / '.codex/sessions/2026/12/23'
        copilot = self.folder / '.copilot/session-state/mine'
        for folder in (project / 'memory', project / 'session', copilot, codex):
            folder.mkdir(parents=True)
        chats = workspace.DemoChats(Path('/monkeymux'), {}, shop)
        # The clock of a file system can be a little behind.
        started = time.time() - 30
        chats._sessions = {('claude', 'mine'), ('copilot', 'mine'), ('opencode', 'mine')}

        def rollout(name, cwd):
            path = codex / f'rollout-{name}.jsonl'
            path.write_text(json.dumps({'type': 'session_meta', 'payload': {'cwd': cwd}}) + '\n{}\n')
            return path

        # Nobody told the capture about the chat of a helper.
        removed = [project / 'mine.jsonl', project / 'session/helper.jsonl', copilot / 'events.jsonl']
        kept = [project / 'before.jsonl', self.folder / '.claude/projects/-work/other.jsonl']
        kept[1].parent.mkdir()
        for path in (*removed, *kept):
            path.touch()
        removed.append(rollout('helper', str(shop)))
        kept += [rollout('other', '/work'), rollout('before', str(shop)), codex / 'rollout-odd.jsonl']
        kept[-1].write_text('not JSON')
        for path in (kept[0], kept[3]):
            os.utime(path, (started - 60, started - 60))
        with patch.object(workspace.Path, 'home', return_value=self.folder):
            # A capture that refuses to start has no chats, but the folder may.
            chats.remove_transcripts()
            self.assertTrue(all(path.exists() for path in (*removed, *kept)))
            chats._started = started
            chats.remove_transcripts()
            self.assertEqual([path for path in (*removed, *kept) if path.exists()], kept)
            kept[0].unlink()
            chats.remove_transcripts()
        self.assertFalse(project.exists())
        self.assertFalse(copilot.exists())

    def test_helper_is_replaced_without_touching_the_running_one(self):
        executable = self.folder / 'monkeymux'
        executable.write_bytes(b'old')
        with executable.open('rb') as running:
            workspace._install_helper(self.folder, b'new')
            self.assertEqual(running.read(), b'old')
        self.assertEqual(executable.read_bytes(), b'new')
        self.assertEqual(executable.stat().st_mode & 0o777, 0o700)
        inode = executable.stat().st_ino
        workspace._install_helper(self.folder, b'new')
        self.assertEqual(executable.stat().st_ino, inode)
        self.assertEqual([path.name for path in self.folder.iterdir()], ['monkeymux'])


if __name__ == '__main__':
    unittest.main()
