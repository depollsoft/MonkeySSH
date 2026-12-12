"""Store caption and scene-contract checks. Run on macOS with Pillow."""

import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from PIL import Image, ImageChops, ImageDraw, ImageOps

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import generate_store_screenshots as capture
import validate_store_screenshots as validate
import store_media


class DuoCaptureTest(unittest.TestCase):
    @staticmethod
    def _device_hub():
        """Presses Device Hub's buttons even where hingectl is installed."""
        return patch.object(capture, '_duo_hingectl', return_value=None)

    def _dart_duo_scenes(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        block = source.split('const _duoScenes = <_DuoScene>[', 1)[1].split('];', 1)[0]
        return re.findall(r"_DuoScene\('([^']+)', _DuoPose\.(\w+)\)", block)

    def test_duo_scenes_match_capture_app_and_validator(self):
        scenes = self._dart_duo_scenes()
        self.assertEqual([name for name, _ in scenes], list(capture.DUO_SCENES))
        self.assertEqual(
            [name for name, _, _ in validate.DUO_SCREENSHOTS], list(capture.DUO_SCENES),
        )
        sizes = {name: size for name, size, _ in validate.DUO_SCREENSHOTS}
        for name, pose in scenes:
            self.assertEqual(sizes[name], capture.DUO_POSES[pose].size, name)
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        for name, _ in scenes:
            self.assertIn(f"await _announceDuoScene('{name}')", source)

    def test_duo_pose_windows_are_a_third_of_the_capture_size(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        windows = dict(
            (pose, (int(width) * 3, int(height) * 3))
            for pose, width, height in re.findall(r'  (\w+)\(Size\((\d+), (\d+)\)', source)
        )
        self.assertEqual(windows, {name: pose.size for name, pose in capture.DUO_POSES.items()})

    def test_platform_and_scene_select_duo_target(self):
        names = lambda targets: [target.name for target in targets]
        self.assertIn('ios_duo', names(capture._targets_for_platform('ios')))
        self.assertIn('ios_duo', names(capture._targets_for_platform('both')))
        self.assertNotIn('ios_duo', names(capture._targets_for_platform('android')))
        self.assertEqual(names(capture._targets_for_platform('duo')), ['ios_duo'])
        self.assertEqual(
            names(capture._targets_for_platform('ios', scene='duo_book_home')), ['ios_duo'],
        )
        self.assertEqual(
            names(capture._targets_for_platform('ios', scene='hosts')), ['ios_phone', 'ios_ipad'],
        )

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

    def test_scene_outside_the_platform_stops_before_the_workspace(self):
        with patch.object(sys, 'argv', ['generate', 'duo', '--scene', 'hosts']), \
             patch.object(capture, '_prefer_stable_xcode'), \
             patch.object(capture, 'StoreDemoEnvironment') as demo:
            with self.assertRaisesRegex(SystemExit, 'duo has no hosts scene'):
                capture.main()
        demo.assert_not_called()

    def test_pose_markers_drive_the_hinge_then_rotation(self):
        process = Mock(stdout=iter([
            capture.POSE_MARKER + '{"pose":"propped"}\n',
            capture.POSE_MARKER + '{"rotate":true}\n',
            capture.DONE_MARKER + '\n',
        ]))
        with patch.object(capture, '_flutter_environment', return_value={}), \
             patch.object(capture, '_flutter_command', return_value=['flutter']), \
             patch.object(capture.subprocess, 'Popen', return_value=process), \
             self._device_hub(), \
             patch.object(capture, '_press_device_hub_button') as press, \
             patch.object(capture, '_terminate_process'):
            capture._run_flutter_capture(capture.TARGETS['ios_duo'], 'device', [])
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
        with patch.object(capture, '_flutter_environment', return_value={}), \
             patch.object(capture, '_flutter_command', return_value=['flutter']), \
             patch.object(capture.subprocess, 'Popen', return_value=process), \
             patch.object(capture, '_duo_hingectl', return_value=tool), \
             patch.object(capture.subprocess, 'run', return_value=Mock(returncode=0)) as run, \
             patch.object(capture, '_press_device_hub_button') as press, \
             patch.object(capture, '_terminate_process'):
            capture._run_flutter_capture(capture.TARGETS['ios_duo'], 'DUO-UDID', [])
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
            output = Path(directory) / '01_iphone_duo.png'
            with patch.object(capture.subprocess, 'run', side_effect=fake_screenshot((2853, 2007))) as run:
                capture._capture_native_screenshot(
                    target=target, device_id='device', paths=[output],
                    scene='duo_book_home', pose='book',
                )
            self.assertIn('--display=3', run.call_args.args[0])
            with Image.open(output) as image:
                self.assertEqual(image.size, (2853, 2007))
            with patch.object(capture.subprocess, 'run', side_effect=fake_screenshot((2007, 2853))):
                with self.assertRaisesRegex(RuntimeError, 'book pose should give 2853x2007'):
                    capture._capture_native_screenshot(
                        target=target, device_id='device', paths=[output],
                        scene='duo_book_home', pose='book',
                    )

    def test_duo_validation_requires_scene_markers_and_agent_family(self):
        paths = {
            scene: ROOT / f'ios/fastlane/screenshots/en-US/{index:02d}_iphone_duo.png'
            for index, (scene, _, _) in enumerate(validate.DUO_SCREENSHOTS, start=1)
        }
        family = ' '.join(store_media.AGENT_LABELS)
        texts = {
            paths[scene]: ' '.join(markers) + ' Add Host ' + family
            for scene, _, markers in validate.DUO_SCREENSHOTS
        }
        texts[paths['duo_open_native']] = (
            'Review this reconnect plan. Do not run tools, read files, or load skills. '
            '32.1k / 200k context 16% '
            '1. Drop SSH mid-task and reconnect while the agent keeps running. '
            '2. Cap exponential backoff at 30s and resume by conversation id. '
            'Message the agent'
        )
        with patch.object(validate, '_ocr_texts', return_value=texts), \
             patch.object(validate, '_validate_copilot_image_frame'):
            validate._validate_duo_ocr_content(paths)
        texts[paths['duo_book_home']] = 'Hosts Build runner'
        with patch.object(validate, '_ocr_texts', return_value=texts), \
             patch.object(validate, '_validate_copilot_image_frame'):
            with self.assertRaisesRegex(ValueError, 'missing expected store screenshot content: Connections'):
                validate._validate_duo_ocr_content(paths)


class LiveAgentCaptureTest(unittest.TestCase):
    def test_opencode_capture_uses_private_server_when_supported(self):
        for help_text, expected in (
            ('FLAGS\n  --standalone  Run with a private server\n', '--standalone'),
            ('Options:\n  --prompt  Prompt to use\n', ''),
            ('See --standalone in the documentation.\n', ''),
        ):
            with self.subTest(help_text=help_text), \
                 patch.object(capture.subprocess, 'check_output', return_value=help_text):
                self.assertEqual(capture._opencode_capture_flags('/tools/opencode'), expected)

    def test_opencode_help_failure_stops_capture(self):
        with patch.object(capture.subprocess, 'check_output',
                          side_effect=subprocess.CalledProcessError(1, ['opencode', '--help'])):
            with self.assertRaises(subprocess.CalledProcessError):
                capture._opencode_capture_flags('/tools/opencode')

    def test_opencode_credentials_stay_in_temporary_home_and_out_of_logs(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / 'home'
            (home / '.config/opencode').mkdir(parents=True)
            auth = root / 'auth.json'
            secret = b'{"test-provider":{"token":"test-secret"}}'
            auth.write_bytes(secret)
            with patch.dict(capture.os.environ, {
                'STORE_SCREENSHOT_OPENCODE_AUTH_FILE': str(auth),
                'STORE_SCREENSHOT_OPENCODE_MODEL': 'test-provider/test-model',
                'XDG_CONFIG_HOME': '/developer/config',
                'XDG_DATA_HOME': '/developer/data',
                'XDG_STATE_HOME': '/developer/state',
                'XDG_CACHE_HOME': '/developer/cache',
                'OPENCODE_CONFIG_DIR': '/developer/config/opencode',
                'OPENCODE_DB': '/developer/session.db',
                'OPENCODE_AUTH_CONTENT': 'test-secret',
                'OPENCODE_FUTURE_CONFIG_PATH': '/developer/future',
                'OPENCODE_DISABLE_AUTOUPDATE': '1',
            }), patch.object(capture.subprocess, 'run') as run:
                capture._configure_opencode_capture('/tools/opencode', home, '--standalone')
            self.assertEqual(run.call_args.args[0],
                             ['/tools/opencode', 'auth', 'import', '--standalone'])
            options = run.call_args.kwargs
            self.assertEqual(options['input'], secret)
            self.assertEqual(options['env']['HOME'], str(home))
            for key, relative in (
                ('XDG_CONFIG_HOME', '.config'),
                ('XDG_DATA_HOME', '.local/share'),
                ('XDG_STATE_HOME', '.local/state'),
                ('XDG_CACHE_HOME', '.cache'),
            ):
                self.assertEqual(options['env'][key], str(home / relative))
            for key in ('OPENCODE_CONFIG_DIR', 'OPENCODE_DB', 'OPENCODE_AUTH_CONTENT',
                        'OPENCODE_FUTURE_CONFIG_PATH'):
                self.assertNotIn(key, options['env'])
            self.assertEqual(options['env']['OPENCODE_DISABLE_AUTOUPDATE'], '1')
            self.assertEqual(options['stdout'], subprocess.DEVNULL)
            self.assertEqual(options['stderr'], subprocess.DEVNULL)
            self.assertTrue(options['check'])
            self.assertEqual(json.loads((home / '.config/opencode/opencode.json').read_text()),
                             {'model': 'test-provider/test-model'})

    def test_opencode_pane_environment_is_isolated_from_inherited_directories(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            env = capture._opencode_capture_environment(home)
            demo = object.__new__(capture.StoreDemoEnvironment)
            demo._tmpdir = demo.demo_dir = home
            overrides = {'OPENCODE_CONFIG_DIR': '/developer/config/opencode',
                         'OPENCODE_DB': '/developer/session.db',
                         'OPENCODE_AUTH_CONTENT': 'test-secret',
                         'OPENCODE_DISABLE_AUTOUPDATE': '1'}
            with patch.dict(capture.os.environ, overrides):
                arguments = ' '.join(demo._shell_quote(argument) for argument in
                                     capture._opencode_capture_environment_arguments(home))
                demo._write_pane_script('opencode', f'exec env {arguments} /usr/bin/env')
                inherited = {**capture.os.environ, **{key: '/developer/private' for key in env}}
                result = subprocess.run([str(home / 'opencode-pane.sh')],
                                        env=inherited, capture_output=True, text=True, check=True)
            actual = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
            for key, value in env.items():
                self.assertEqual(actual[key], value)
            for key in ('OPENCODE_CONFIG_DIR', 'OPENCODE_DB', 'OPENCODE_AUTH_CONTENT'):
                self.assertNotIn(key, actual)
            self.assertEqual(actual['OPENCODE_DISABLE_AUTOUPDATE'], '1')

    def test_opencode_auth_requires_supported_import_and_stops_on_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            auth = root / 'auth.json'
            auth.write_text('{}')
            with patch.dict(capture.os.environ, {
                'STORE_SCREENSHOT_OPENCODE_AUTH_FILE': str(auth),
                'STORE_SCREENSHOT_OPENCODE_MODEL': '',
            }), patch.object(capture.subprocess, 'run') as run:
                with self.assertRaisesRegex(RuntimeError, 'private-server mode'):
                    capture._configure_opencode_capture('/tools/opencode', root, '')
                run.assert_not_called()
                run.side_effect = subprocess.CalledProcessError(1, ['opencode', 'auth', 'import'])
                with self.assertRaises(subprocess.CalledProcessError):
                    capture._configure_opencode_capture('/tools/opencode', root, '--standalone')

    def test_staging_helper_preserves_open_old_binary_and_reuses_matching_build(self):
        demo = object.__new__(capture.StoreDemoEnvironment)
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(capture.Path, 'home', return_value=Path(directory)):
            demo._stage_bundled_monkeymux_install('test', 'darwin-arm64', b'old')
            executable = Path(directory) / '.monkeyssh/bin/monkeymux/test/darwin-arm64/monkeymux'
            with executable.open('rb') as running_binary:
                demo._stage_bundled_monkeymux_install('test', 'darwin-arm64', b'new')
                self.assertEqual(running_binary.read(), b'old')
                self.assertEqual(executable.read_bytes(), b'new')
            self.assertEqual(executable.stat().st_mode & 0o777, 0o700)
            inode = executable.stat().st_ino
            demo._stage_bundled_monkeymux_install('test', 'darwin-arm64', b'new')
            self.assertEqual(executable.stat().st_ino, inode)
            self.assertEqual(list(executable.parent.iterdir()), [executable])

    def test_preflight_reports_all_missing_tools_before_creating_resources(self):
        def which(name):
            return None if name in {'codex', 'codex-cli', 'pi'} else '/bin/' + name
        with patch.object(store_media.shutil, 'which', side_effect=which), \
             patch.object(capture.tempfile, 'mkdtemp') as temporary_directory:
            with self.assertRaisesRegex(RuntimeError, 'codex/codex-cli, pi'):
                capture.StoreDemoEnvironment()
            temporary_directory.assert_not_called()

    def test_missing_optional_agents_are_omitted_without_placeholder_panes(self):
        def which(name):
            return None if name in {'hermes', 'hermes-agent', 'openclaw', 'muse'} else '/bin/' + name
        with patch.object(store_media.shutil, 'which', side_effect=which):
            found = store_media.require_agent_executables()
        self.assertEqual(set(found), store_media.REQUIRED_AGENT_NAMES)
        demo = object.__new__(capture.StoreDemoEnvironment)
        demo._agent_executables = found
        windows = [{'name': name, 'panePid': index + 100}
                   for index, name in enumerate(found)]
        with patch.object(demo, '_monkeymux_request', return_value={'windows': windows}), \
             patch.object(capture.os, 'kill'):
            demo._require_live_agent_windows()

    def test_preflight_resolves_executable_aliases(self):
        def which(name):
            return None if name in {'agy', 'antigravity', 'hermes'} else '/tools/' + name
        with patch.object(store_media.shutil, 'which', side_effect=which):
            found = store_media.require_agent_executables()
        self.assertEqual(found['antigravity'], '/tools/antigravity-cli')
        self.assertEqual(found['hermes'], '/tools/hermes-agent')
        self.assertEqual(len(found), 9)

    def test_capture_panes_do_not_inherit_the_running_agent_session(self):
        inherited = {
            'PATH': '/usr/bin', 'HOME': '/Users/store', 'XDG_RUNTIME_DIR': '/run/user',
            'CLAUDECODE': '1', 'CLAUDE_PID': '42', 'CLAUDE_CODE_CHILD_SESSION': '1',
            'CLAUDE_CODE_MESSAGING_TOKEN': 'secret', 'MONKEYMUX_PANE_TTY': '/dev/ttys001',
            'TMUX': '/tmp/tmux-501/default,1,0', 'TMUX_PANE': '%1',
            'CLAUDE_CODE_USE_BEDROCK': '1', 'CLAUDE_CODE_OAUTH_TOKEN': 'token',
        }
        demo = object.__new__(capture.StoreDemoEnvironment)
        with patch.dict(capture.os.environ, inherited, clear=True):
            env = demo._build_monkeymux_env()
        self.assertEqual(env, {
            'PATH': '/usr/bin', 'HOME': '/Users/store', 'TERM': 'xterm-256color',
            'CLAUDE_CODE_USE_BEDROCK': '1', 'CLAUDE_CODE_OAUTH_TOKEN': 'token',
        })

    def test_failed_agent_does_not_fall_back_to_an_interactive_shell(self):
        with tempfile.TemporaryDirectory() as directory:
            demo = object.__new__(capture.StoreDemoEnvironment)
            demo._tmpdir = demo.demo_dir = Path(directory)
            demo._write_pane_script('codex', 'exec /usr/bin/false')
            result = subprocess.run(
                [str(Path(directory) / 'codex-pane.sh')],
                stdin=subprocess.DEVNULL, capture_output=True, timeout=2,
            )
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stdout, b'')

    def test_live_windows_reject_missing_and_exited_agents(self):
        demo = object.__new__(capture.StoreDemoEnvironment)
        demo._agent_executables = dict(store_media.AGENT_EXECUTABLES)
        windows = [{'name': name, 'panePid': index + 100}
                   for index, name in enumerate(store_media.AGENT_EXECUTABLES)]
        with patch.object(demo, '_monkeymux_request', return_value={'windows': windows[:-1]}), \
             patch.object(capture.os, 'kill'):
            with self.assertRaisesRegex(RuntimeError, 'missing: muse'):
                demo._require_live_agent_windows()
        with patch.object(demo, '_monkeymux_request', return_value={'windows': windows}), \
             patch.object(capture.os, 'kill', side_effect=ProcessLookupError):
            with self.assertRaisesRegex(RuntimeError, 'exited before capture: copilot'):
                demo._require_live_agent_windows()

    def test_family_requires_every_agent_and_does_not_count_copilot_as_pi(self):
        all_labels = ' '.join(store_media.AGENT_LABELS)
        store_media.require_agent_family(all_labels, 'test')
        for label in store_media.AGENT_LABELS:
            with self.subTest(label=label):
                with self.assertRaisesRegex(ValueError, re.escape(label)):
                    store_media.require_agent_family(all_labels.replace(label, ''), 'test')

    def test_family_can_span_phone_and_tablet_scroll_positions(self):
        phone = ROOT / 'ios/fastlane/screenshots/en-US/04_iphone_6_9.png'
        tablet = ROOT / 'ios/fastlane/screenshots/en-US/04_ipad_13.png'
        texts = {phone: 'Workspace ' + ' '.join(store_media.AGENT_LABELS[:5]),
                 tablet: 'Workspace New window ' + ' '.join(store_media.AGENT_LABELS[4:])}
        with patch.object(validate, '_ocr_texts', return_value=texts):
            validate._validate_ocr_content([phone, tablet])
        texts[tablet] = texts[tablet].replace('Pi', '')
        with patch.object(validate, '_ocr_texts', return_value=texts):
            with self.assertRaisesRegex(ValueError, 'Pi'):
                validate._validate_ocr_content([phone, tablet])

    def test_app_readiness_contract_matches_capture_agents(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        block = source.split('const _requiredStoreAgentWindows = <String>{', 1)[1].split('};', 1)[0]
        self.assertEqual(set(re.findall(r"'([^']+)'", block)), set(store_media.REQUIRED_AGENT_NAMES))


class SceneCaptionTest(unittest.TestCase):
    def test_every_target_preserves_complete_app_and_dimensions(self):
        for target in capture.TARGETS.values():
            for scene in ('native_copilot', 'agent_management', 'duo_closed_agent_management'):
                with self.subTest(target=target.name, scene=scene):
                    source = Image.new('RGB', target.size, '#123456')
                    before = source.copy()
                    result = capture._add_scene_headline(source, scene)
                    self.assertEqual(result.size, target.size)
                    self.assertIsNone(ImageChops.difference(source, before).getbbox())
                    width, height = source.size
                    band_height = round(width * 0.15)
                    app = ImageOps.contain(
                        source, (width, height - band_height),
                        Image.Resampling.LANCZOS,
                    )
                    x = (width - app.width) // 2
                    actual = result.crop((x, band_height, x + app.width, band_height + app.height))
                    self.assertIsNone(ImageChops.difference(actual, app).getbbox())
                    # Sample the top edge inside the badge, above the letters.
                    mint = (172, 243, 217)
                    y = round(band_height * 0.3)
                    row = result.crop((0, y, width, y + 1))
                    colors = {color: n for n, color in row.getcolors(width)}
                    has_badge = colors.get(mint, 0) > width * 0.1
                    self.assertEqual(has_badge, scene in capture.PRO_SCENE_CAPTIONS)

    def test_copilot_startup_errors_disqualify_a_capture(self):
        path = ROOT / 'ios/fastlane/screenshots/en-US/01_iphone_6_9.png'
        validate._reject_bad_ocr_content({path: 'MCP servers reloaded: 3 servers connected'})
        for notice in ('MCP servers: 1 failed', 'MCP servers reloaded: 3 connected, 1 failed',
                       'Connected Connectors could not be loaded'):
            with self.subTest(notice=notice):
                with self.assertRaisesRegex(ValueError, 'Copilot connector failure'):
                    validate._reject_bad_ocr_content({path: notice})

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

    def test_gallery_uses_current_capture_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            folder = root / 'ios/fastlane/screenshots/en-US'
            folder.mkdir(parents=True)
            for index, color in ((7, '#123456'), (8, '#654321')):
                Image.new('RGB', (1320, 2868), color).save(folder / f'{index:02d}_iphone_6_9.png')
            with patch.object(capture, 'ROOT', root):
                output = capture._write_iphone_gallery()
                with Image.open(output) as image:
                    self.assertEqual(image.size, (1356, 1458))
                    self.assertEqual(image.getpixel((100, 100)), (18, 52, 86))
                    self.assertEqual(image.getpixel((800, 100)), (101, 67, 33))
                (folder / '08_iphone_6_9.png').unlink()
                with self.assertRaises(FileNotFoundError):
                    capture._write_iphone_gallery()

    def test_scene_option_matches_registered_app_scenes(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        block = source.split('const _sceneNames = <String>[', 1)[1].split('];', 1)[0]
        scenes = re.findall(r"'([^']+)'", block)
        for scene in scenes:
            with patch.object(sys, 'argv', ['capture', 'ios', '--scene', scene]):
                self.assertEqual(capture._parse_args().scene, scene)
        self.assertIn('_sceneNames[index] != _selectedScene', source)
        script = (ROOT / 'scripts/generate_store_screenshots.py').read_text()
        self.assertIn('STORE_SCREENSHOT_SCENE={scene}', script)

    def test_gallery_only_never_launches_a_demo_workspace(self):
        with patch.object(sys, 'argv', ['capture', '--gallery-only']):
            with patch.object(capture, '_write_iphone_gallery') as gallery:
                with patch.object(capture, 'StoreDemoEnvironment') as environment:
                    capture.main()
                    gallery.assert_called_once_with()
                    environment.assert_not_called()

    def test_caption_text_fits_every_target(self):
        for target in capture.TARGETS.values():
            width = target.size[0]
            font = capture._caption_font(round(width * 0.059))
            for scene, title in capture.SCENE_HEADLINES.items():
                extra = width * 0.16 if scene in capture.PRO_SCENE_CAPTIONS else 0
                self.assertLess(font.getlength(title) + extra, width * 0.94)

    def test_eight_scenes_registered_in_capture_and_validator(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        scene_block = source.split('const _sceneNames = <String>[', 1)[1].split('];', 1)[0]
        scenes = re.findall(r"'([^']+)'", scene_block)
        self.assertEqual(len(scenes), validate.SCREENSHOT_COUNT)
        self.assertEqual(scenes[-2:], ['native_copilot', 'agent_management'])
        self.assertEqual(set(capture.SCENE_HEADLINES), {*scenes, 'duo_closed_agent_management'})
        announced = re.findall(r'await _announceScene\((\d+)\)', source)
        self.assertEqual([int(index) for index in announced], list(range(8)))

    def test_validator_sizes_match_capture_targets(self):
        expected = {size for devices in validate.IOS_SCREENSHOTS.values() for size in devices.values()}
        expected |= set(validate.ANDROID_SCREENSHOTS.values())
        sizes = {target.size for name, target in capture.TARGETS.items() if name != 'ios_duo'}
        self.assertEqual(sizes, expected)
        self.assertEqual(
            {pose.size for pose in capture.DUO_POSES.values()},
            {size for _, size, _ in validate.DUO_SCREENSHOTS},
        )

    def test_agent_scenes_resolve_live_names_not_stale_numeric_indices(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        self.assertNotRegex(source, r'_selectMonkeyMuxWindow\(\d+')
        for agent in ('copilot', 'claude', 'opencode'):
            self.assertIn(f"_selectMonkeyMuxWindow('{agent}')", source)
        self.assertIn('window.name == windowName', source)
        self.assertIn('selectWindow(session, _muxSessionName, window.index)', source)
        self.assertNotIn('onTimeout: () {}', source)

    def test_claude_trust_prompt_handles_old_and_new_defaults(self):
        for prompt, keys in (
            ('❯ No, exit\n  Yes, I trust this folder', ['Down', 'Enter']),
            ('❯ Yes, I trust this folder\n  No, exit', ['Enter']),
        ):
            with self.subTest(prompt=prompt):
                demo = object.__new__(capture.StoreDemoEnvironment)
                with patch.object(demo, '_capture_visible_pane', side_effect=[prompt, 'Claude Code shortcuts']):
                    with patch.object(demo, '_monkeymux_send_keys') as send:
                        with patch.object(capture.time, 'sleep'):
                            demo._drive_claude_to_ready_prompt()
                        self.assertEqual(
                            [call.args for call in send.call_args_list],
                            [('claude', key) for key in keys],
                        )

    def test_claude_ready_with_legacy_and_current_footers(self):
        for text in (
            'Claude Code v2.1.0\n❯\n? for shortcuts',
            'ClaudeCodev2.1.270\nSonnet5\nClaudeCodeWorkspace─\n❯ Try"fixlint"\n←foragents',
        ):
            with self.subTest(text=text):
                self.assertTrue(capture._claude_prompt_ready(text))
                demo = object.__new__(capture.StoreDemoEnvironment)
                with patch.object(demo, '_capture_visible_pane', return_value=text):
                    demo._drive_claude_to_ready_prompt()

    def test_claude_setup_is_not_a_ready_prompt(self):
        self.assertFalse(capture._claude_prompt_ready(
            "Claude Code'll be able to read files\n❯ No, exit\nYes, I trust this folder",
        ))
        self.assertFalse(capture._claude_prompt_ready('Claude Code v2.1.270'))

    def test_claude_capture_requires_a_finished_response(self):
        prompt = 'ClaudeCodeWorkspace\n❯\n←foragents'
        self.assertFalse(capture._claude_response_ready(prompt))
        response = '⏺ Sessions keep running.\n✻Bakedfor2s·done1:34PM\n' + prompt
        self.assertTrue(capture._claude_response_ready(response))
        self.assertFalse(capture._claude_response_ready(response + '\nesctointerrupt'))

    def test_claude_auth_failure_is_actionable_without_exposing_pane(self):
        demo = object.__new__(capture.StoreDemoEnvironment)
        text = 'ClaudeCodeWorkspace\n❯\nauthenticationrejected(401)\nprivate content'
        with patch.object(demo, '_capture_visible_pane', return_value=text):
            with self.assertRaisesRegex(RuntimeError, 'capture authentication failed') as error:
                demo._drive_claude_to_ready_prompt()
        self.assertNotIn('private content', str(error.exception))

    def test_native_scene_has_no_badge_when_available_free(self):
        self.assertNotIn('native_copilot', capture.PRO_SCENE_CAPTIONS)
        self.assertNotIn('duo_open_native', capture.PRO_SCENE_CAPTIONS)
        self.assertEqual(
            set(capture.PRO_SCENE_CAPTIONS),
            {'agent_management', 'duo_closed_agent_management'},
        )
        path = ROOT / 'ios/fastlane/screenshots/en-US/07_iphone_6_9.png'
        valid = (
            'Review this reconnect plan. Do not run tools, read files, or load skills. '
            '32.1k / 200k context 16% '
            '1. Drop SSH mid-task and reconnect while the agent keeps running. '
            '2. Cap exponential backoff at 30s and resume by conversation id. '
            'Message the agent'
        )
        with patch.object(validate, '_ocr_texts', return_value={path: valid}):
            validate._validate_ocr_content([path])
        for missing in ('Message the agent', 'reconnect'):
            with self.subTest(missing=missing):
                with patch.object(validate, '_ocr_texts', return_value={path: valid.replace(missing, '')}):
                    with self.assertRaisesRegex(ValueError, 'missing expected'):
                        validate._validate_ocr_content([path])

    def test_identical_listing_captures_are_ocr_checked_once(self):
        with tempfile.TemporaryDirectory() as directory:
            production, private, other = (Path(directory) / name for name in ('a.png', 'b.png', 'c.png'))
            production.write_bytes(b'same capture')
            private.write_bytes(b'same capture')
            other.write_bytes(b'different capture')
            self.assertEqual(validate._unique_by_content([production, private, other]),
                             [production, other])

    def test_screenshot_ocr_uses_shared_completeness_check(self):
        path = ROOT / 'ios/fastlane/screenshots/en-US/08_iphone_6_9.png'
        with patch.object(validate.platform, 'system', return_value='Darwin'), \
             patch.object(validate.shutil, 'which', return_value='swift'), \
             patch.object(validate.store_media.subprocess, 'run', return_value=Mock(stdout='')):
            with self.assertRaisesRegex(ValueError, 'OCR did not return text for .*08_iphone_6_9.png'):
                validate._validate_ocr_content([path])

    def test_manager_usage_percentages_are_not_unavailable_models(self):
        path = ROOT / 'android/fastlane/metadata-production/android/en-US/images/phoneScreenshots/8.png'
        labels = 'Agent Management PRO Copilot CLI Claude Code '
        for usage in ('Weekly Fable 100% remaining', 'Fable 94 % remaining', 'Fable 0% remaining'):
            with self.subTest(usage=usage), patch.object(validate, '_ocr_texts', return_value={path: labels + usage}):
                validate._validate_ocr_content([path])
        for notice in ('Fable 5', 'Fable 5.5', 'currently unavailable', 'fable-mythos-access',
                       'Fable 100% remaining currently unavailable'):
            with self.subTest(notice=notice), patch.object(validate, '_ocr_texts', return_value={path: labels + notice}):
                with self.assertRaisesRegex(ValueError, 'Claude unavailable model notice'):
                    validate._validate_ocr_content([path])

    def test_manager_scene_requires_real_app_labels_and_badge(self):
        path = ROOT / 'ios/fastlane/screenshots/en-US/08_iphone_6_9.png'
        valid = 'Agent Management PRO Copilot CLI Claude Code'
        with patch.object(validate, '_ocr_texts', return_value={path: valid}):
            validate._validate_ocr_content([path])
        for missing in ('PRO', 'Copilot CLI', 'Claude Code'):
            with self.subTest(missing=missing):
                with patch.object(validate, '_ocr_texts', return_value={path: valid.replace(missing, '') + ' prompt progress provider'}):
                    with self.assertRaisesRegex(ValueError, 'missing expected'):
                        validate._validate_ocr_content([path])


class CopilotFrameTest(unittest.TestCase):
    def check_frame(self, *, color=(64, 196, 255), mode='RGB',
                    edges=('left', 'right', 'bottom'), width=20, height=10,
                    thickness=1, valid=True):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / 'frame.png'
            image = Image.new('RGB', (100, 100))
            draw = ImageDraw.Draw(image)
            x, y = 10 + width - 1, 10 + height - 1
            lines = {
                'left': (10, 10, 10, y), 'right': (x, 10, x, y),
                'top': (10, 10, x, 10), 'bottom': (10, y, x, y),
            }
            for edge in edges:
                draw.line(lines[edge], fill=color, width=thickness)
            image.convert(mode, palette=Image.Palette.ADAPTIVE).save(path)
            with patch.object(validate, 'ROOT', root):
                if valid:
                    validate._validate_copilot_image_frame(path)
                else:
                    with self.assertRaisesRegex(ValueError, 'only a sliver'):
                        validate._validate_copilot_image_frame(path)

    def test_three_edges_and_grouped_thick_edges(self):
        self.check_frame()
        self.check_frame(edges=('left', 'top', 'bottom'))
        self.check_frame(thickness=3)

    def test_slivers_and_pixel_count_boundaries(self):
        for edges in (('left', 'bottom'), ('left', 'right'), ('top', 'bottom'), ()):
            with self.subTest(edges=edges):
                self.check_frame(edges=edges, valid=False)
        self.check_frame(width=19, valid=False)
        self.check_frame(height=9, valid=False)

    def test_color_tolerance_boundaries(self):
        # The exact border, and the blends the app's scaling leaves on the
        # iPhone Duo outer display and the 7-inch tablet.
        for color in ((64, 196, 255), (96, 192, 232), (64, 168, 216),
                      (88, 184, 224), (46, 178, 243)):
            with self.subTest(color=color):
                self.check_frame(color=color)
        # iOS link blue, ANSI cyan, the app's teal, the pale screenshot
        # background and a dim blend stay out.
        for color in ((0, 122, 255), (0, 205, 205), (127, 224, 200),
                      (200, 220, 235), (40, 100, 130)):
            with self.subTest(color=color):
                self.check_frame(color=color, valid=False)

    def test_frame_converts_image_to_rgb(self):
        for mode in ('RGBA', 'P', 'L'):
            with self.subTest(mode=mode):
                self.check_frame(mode=mode, valid=mode != 'L')


class CaptureLaunchTest(unittest.TestCase):
    def test_android_capture_failures_restore_both_settings_once(self):
        target = capture.TARGETS['android_phone']
        for seed in (False, True):
            for stage in ('density', 'build', 'launch', 'capture'):
                for restore_failure in (None, 'size', 'density'):
                    with self.subTest(seed=seed, stage=stage, restore_failure=restore_failure):
                        failure = RuntimeError(f'{stage} failed')
                        cleanup_error = RuntimeError('restore failed')
                        demo = object.__new__(capture.StoreDemoEnvironment)
                        demo._seed_platform = 'android'
                        demo.demo_dir = Path('/demo')
                        demo.demo_image_b64 = 'image'
                        process = Mock(stdout=iter([
                            capture.READY_MARKER + '{"paths":["capture.png"]}\n',
                            capture.DONE_MARKER + '\n',
                        ]))

                        def run(command, **kwargs):
                            if command[-2:] == ['density', target.android_density] and stage == 'density':
                                raise failure
                            if command[-2:] == [restore_failure, 'reset']:
                                raise cleanup_error

                        with patch.object(demo, 'reset_monkeymux'), \
                             patch.object(demo, '_require_live_agent_windows'), \
                             patch.object(capture, '_android_device_id', return_value='device'), \
                             patch.object(capture, '_adb_path', return_value=Path('/adb')), \
                             patch.object(capture.subprocess, 'check_output', return_value='Physical: 100'), \
                             patch.object(capture.subprocess, 'run', side_effect=run) as adb, \
                             patch.object(capture, '_capture_defines', return_value=[]), \
                             patch.object(capture, '_flutter_environment', return_value={}), \
                             patch.object(capture, '_build_android_screenshot_apk',
                                          side_effect=failure if stage == 'build' else None,
                                          return_value=Path('/app.apk')) as build, \
                             patch.object(capture.subprocess, 'Popen',
                                          side_effect=failure if stage == 'launch' else None,
                                          return_value=process) as launch, \
                             patch.object(capture, '_capture_native_screenshot', side_effect=failure), \
                             patch.object(capture, '_terminate_process') as terminate, \
                             patch.object(capture.time, 'sleep') as sleep:
                            with self.assertRaises(RuntimeError) as raised:
                                if seed:
                                    demo._capture_light_mode_demo_image()
                                else:
                                    capture._run_target(target, demo)
                        self.assertIs(raised.exception, failure)
                        self.assertEqual(
                            [call.args[0][-2:] for call in adb.call_args_list],
                            [['size', target.android_size], ['density', target.android_density],
                             ['size', 'reset'], ['density', 'reset']],
                        )
                        self.assertEqual(build.call_count, int(stage != 'density'))
                        self.assertEqual(launch.call_count, int(stage in ('launch', 'capture')))
                        if stage == 'capture':
                            terminate.assert_called_once_with(process, timeout=20)
                            sleep.assert_called_once_with(0.5 if seed else 0.4)
                            defines = build.call_args.args[1]
                            if seed:
                                self.assertIn('--dart-define=STORE_SCREENSHOT_THEME_MODE=light', defines)
                                self.assertIn('--dart-define=STORE_SCREENSHOT_SCENE_HOLD_MS=1800', defines)
                            else:
                                self.assertIn('--dart-define=STORE_SCREENSHOT_DEMO_IMAGE_B64=image', defines)
                        else:
                            terminate.assert_not_called()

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
                    with capture._android_display_override(capture.TARGETS['android_phone'], 'device'):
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

    def test_capture_marker_failures_terminate_flutter(self):
        for lines, returncode, error in (
            ([capture.ERROR_MARKER + 'scene failed'], 0, RuntimeError),
            ([], 0, RuntimeError),
            ([], 3, capture.subprocess.CalledProcessError),
            ([capture.READY_MARKER + 'invalid json'], 0, ValueError),
        ):
            with self.subTest(lines=lines, returncode=returncode):
                process = Mock(stdout=iter(lines), returncode=returncode)
                with patch.object(capture, '_flutter_environment', return_value={}), \
                     patch.object(capture, '_flutter_command', return_value=['flutter']), \
                     patch.object(capture.subprocess, 'Popen', return_value=process), \
                     patch.object(capture, '_terminate_process') as terminate:
                    with self.assertRaises(error):
                        capture._run_flutter_capture(capture.TARGETS['ios_phone'], 'device', [])
                terminate.assert_called_once_with(process, timeout=20)

    def test_ansi_strips_complete_osc_sequences(self):
        for sequence in ('\x1b]0;hidden title\x07', '\x1b]7;file:///hidden/path\x1b\\'):
            with self.subTest(sequence=sequence):
                self.assertEqual(capture._strip_terminal_output(sequence + '\x1b[32mvisible\x1b[0m'), 'visible')

    def test_control_hello_timeout_closes_process_and_reader(self):
        from unittest.mock import Mock
        process = Mock()
        process.poll.return_value = None
        with patch.object(capture.subprocess, 'Popen', return_value=process), \
             patch.object(capture.threading, 'Thread') as thread, \
             patch.object(capture._MonkeyMuxControl, '_wait_for_hello', side_effect=RuntimeError('hello timeout')):
            with self.assertRaisesRegex(RuntimeError, 'hello timeout'):
                capture._MonkeyMuxControl(Path('/test/monkeymux'), 'demo', {})
        process.stdin.close.assert_called_once()
        process.send_signal.assert_called_once_with(capture.signal.SIGTERM)
        process.wait.assert_called_once_with(timeout=2)
        thread.return_value.join.assert_called_once_with(timeout=1)

    def test_failed_helper_extraction_removes_the_temporary_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            scratch = Path(directory) / 'demo'
            scratch.mkdir()
            with patch.object(capture, 'require_agent_executables', return_value={}), \
                 patch.object(capture.tempfile, 'mkdtemp', return_value=str(scratch)), \
                 patch.object(capture.StoreDemoEnvironment, '_extract_monkeymux',
                              side_effect=RuntimeError('checksum mismatch')):
                with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
                    capture.StoreDemoEnvironment()
            self.assertFalse(scratch.exists())

    def test_environment_teardown_continues_after_a_failed_step(self):
        demo = object.__new__(capture.StoreDemoEnvironment)
        demo._tmpdir = Path('/nonexistent/monkeyssh-store-test')
        calls = []
        def step(name, error=None):
            def run(*args, **kwargs):
                calls.append(name)
                if error is not None:
                    raise error
            return run
        with patch.object(demo, '_teardown_monkeymux', step('teardown', BrokenPipeError())), \
             patch.object(demo, '_stop_sshd', step('sshd')), \
             patch.object(demo, '_remove_demo_dir', step('demo_dir')), \
             patch.object(demo, '_restore_copilot_streamer_mode', step('settings')), \
             patch.object(capture, '_warn_cleanup'):
            with self.assertRaises(BrokenPipeError):
                demo.__exit__(None, None, None)
            self.assertEqual(calls, ['teardown', 'sshd', 'demo_dir', 'settings'])
            # A capture failure stays the reported error.
            demo.__exit__(RuntimeError, RuntimeError('capture'), None)

    def test_control_pipe_failures_raise_runtime_error_and_still_reap(self):
        control = object.__new__(capture._MonkeyMuxControl)
        control._process = Mock()
        control._process.poll.return_value = None
        control._process.stdin.write.side_effect = BrokenPipeError()
        control._counter = 0
        control._reader = Mock()
        with self.assertRaisesRegex(RuntimeError, 'control pipe failed'):
            control.request({'type': 'shutdown'})
        control._process.stdin.close.side_effect = BrokenPipeError()
        with patch.object(capture, '_terminate_process') as terminate:
            control.close()
        terminate.assert_called_once_with(control._process, timeout=2)
        control._reader.join.assert_called_once_with(timeout=1)

    def test_sshd_output_goes_to_a_log_file_not_an_undrained_pipe(self):
        with tempfile.TemporaryDirectory() as directory:
            demo = object.__new__(capture.StoreDemoEnvironment)
            demo._tmpdir = Path(directory)
            demo.port, demo.username = 2223, 'demo'
            with patch.object(capture.subprocess, 'run'), \
                 patch.object(capture.subprocess, 'Popen') as popen, \
                 patch.object(demo, '_wait_for_sshd'):
                demo._start_sshd()
            stdout = popen.call_args.kwargs['stdout']
            self.assertNotEqual(stdout, capture.subprocess.PIPE)
            self.assertEqual(Path(stdout.name), Path(directory) / 'sshd.log')

    def test_shared_flutter_launch_configuration(self):
        from types import SimpleNamespace
        demo = SimpleNamespace(port=2223, username='demo', private_key_b64='key',
                               host_key_b64='host', host_key_fingerprint='fingerprint',
                               mux_session='demo', demo_dir=Path('/demo'))
        with patch.object(capture, '_java_home_17', return_value='/jdk17'):
            env = capture._flutter_environment()
        self.assertEqual(env['JAVA_HOME'], '/jdk17')
        for target in capture.TARGETS.values():
            with self.subTest(target=target.name), \
                 patch.object(capture, '_build_android_screenshot_apk', return_value=Path('/app.apk')) as build:
                defines = capture._capture_defines(target, demo)
                self.assertEqual(len(defines), 10)
                self.assertIn(f'--dart-define=STORE_SCREENSHOT_TARGET={target.name}', defines)
                self.assertIn('--dart-define=STORE_SCREENSHOT_SSH_PORT=2223', defines)
                self.assertIn('--dart-define=STORE_SCREENSHOT_WORKSPACE_PATH=/demo', defines)
                command = capture._flutter_command(target, 'device', env, defines)
                if target.platform == 'android':
                    self.assertEqual(command, ['flutter', 'run', '-d', 'device', '--use-application-binary', '/app.apk', '--no-pub'])
                    build.assert_called_once_with(env, defines)
                else:
                    self.assertEqual(command, ['flutter', 'run', '--debug', '-d', 'device', '-t', 'tool/store_screenshot_app.dart', *defines, '--flavor', 'production'])
                    build.assert_not_called()

    def test_capture_consumes_markers_and_terminates_flutter(self):
        from unittest.mock import Mock
        demo = Mock(demo_image_b64='image')
        process = Mock(stdout=iter([
            capture.READY_MARKER + '{"paths":["capture.png"],"scene":"hosts"}\n',
            capture.DONE_MARKER + '\n',
        ]))
        with patch.object(capture, '_boot_ios_simulator', return_value='device'), \
             patch.object(capture, '_reset_ios_app_state'), \
             patch.object(capture, '_flutter_environment', return_value={}), \
             patch.object(capture, '_capture_defines', return_value=[]), \
             patch.object(capture, '_flutter_command', return_value=['flutter']) as command, \
             patch.object(capture.subprocess, 'Popen', return_value=process), \
             patch.object(capture, '_capture_native_screenshot') as screenshot, \
             patch.object(capture, '_terminate_process') as terminate, \
             patch.object(capture.time, 'sleep'):
            target = capture.TARGETS['ios_phone']
            capture._run_target(target, demo, scene='hosts')
        screenshot.assert_called_once_with(target=target, device_id='device', paths=[ROOT / 'capture.png'], scene='hosts', pose=None)
        self.assertIn('--dart-define=STORE_SCREENSHOT_SCENE=hosts', command.call_args.args[3])
        terminate.assert_called_once_with(process, timeout=20)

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

    def test_validate_rejects_blank_native_copilot_reply_and_local_username(self):
        blank_chat = (
            'Review this reconnect plan: keep the remote agent running. '
            'Do not run tools, read files, or load skills. '
            '32.7k / 200k context 16% Message the agent'
        )
        with self.assertRaisesRegex(ValueError, 'without a visible assistant reply'):
            validate._validate_native_copilot_scene(
                ROOT / 'ios/fastlane/screenshots/en-US/07_iphone_6_9.png',
                blank_chat,
            )

        replied_chat = (
            'Review this reconnect plan: keep the remote agent running. '
            'Do not run tools, read files, or load skills. '
            '1. Drop SSH mid-task and verify reconnect keeps the session alive. '
            '2. Backoff caps at 30 seconds before resuming by session id. '
            'delay = 1s retry ssh connect resume by id '
            '32.7k / 200k context 16% '
            'Message the agent'
        )
        validate._validate_native_copilot_scene(
            ROOT / 'ios/fastlane/screenshots/en-US/07_iphone_6_9.png',
            replied_chat,
        )

        scrolled_chat = (
            'Agent MonkeyMux store@local-demo session #1 '
            'you • Review this reconnect plan: keep the remote agent ru... '
            '1. Drop SSH mid-task and verify reconnect keeps the session alive. '
            '2. Backoff caps at 30 seconds before resuming by session id. '
            '32.4k / 200k context 16% '
            'Message the agent'
        )
        validate._validate_native_copilot_scene(
            ROOT / 'android/fastlane/metadata-production/android/en-US/images/phoneScreenshots/7.png',
            scrolled_chat,
        )

        with self.assertRaisesRegex(ValueError, 'private local username'):
            validate._reject_bad_ocr_content({
                ROOT / 'ios/fastlane/screenshots/en-US/04_iphone_duo.png': (
                    'Agent MonkeyMux depoll@127.0.0.1:55828 Connection #1'
                ),
            })

        with self.assertRaisesRegex(ValueError, 'admin model override notice'):
            validate._reject_bad_ocr_content({
                ROOT / 'ios/fastlane/screenshots/en-US/01_iphone_6_9.png': (
                    'An administrator-managed setting replaced model '
                    '"cliproxyapi/agy-acp/gemini-4-neon" with "auto"'
                ),
            })


if __name__ == '__main__':
    unittest.main()
