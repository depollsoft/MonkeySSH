"""Failure-path checks for store video recording."""

import re
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import generate_store_demo_videos as video
import store_media
import validate_store_demo_videos as validator


class RecordingCleanupTest(unittest.TestCase):
    def test_recording_failures_release_acquired_resources(self):
        for failure in ('build', 'popen', 'start', 'stop'):
            with self.subTest(failure=failure):
                restore = Mock()
                process = Mock(stdout=iter([
                    video.store_screenshots.READY_MARKER + '{"scene":"chat"}\n',
                    video.store_screenshots.DONE_MARKER + '\n',
                ]))
                watchdog, recorder = Mock(), Mock()
                if failure in ('start', 'stop'):
                    getattr(recorder, failure).side_effect = RuntimeError(failure)
                with patch.object(video.store_screenshots, 'flutter_environment', return_value={}), \
                     patch.object(video.store_screenshots, 'capture_defines', return_value=[]), \
                     patch.object(video.store_screenshots, 'flutter_command', side_effect=RuntimeError('build') if failure == 'build' else None, return_value=['flutter']), \
                     patch.object(video, '_suppress_android_error_dialogs', return_value=restore), \
                     patch.object(video, '_dismiss_android_system_dialogs'), \
                     patch.object(video, '_AndroidSystemDialogWatchdog', return_value=watchdog), \
                     patch.object(video.subprocess, 'Popen', side_effect=RuntimeError('popen') if failure == 'popen' else None, return_value=process), \
                     patch.object(video, '_recorder_for_target', return_value=recorder), \
                     patch.object(video.store_screenshots, 'terminate_process') as terminate:
                    with self.assertRaisesRegex(RuntimeError, failure):
                        video._run_flutter_recording(
                            target=video.store_screenshots.TARGETS['android_phone'],
                            device_id='device', demo=Mock(),
                            output_path=Path('/unused.mp4'),
                        )
                restore.assert_called_once_with()
                if failure != 'build':
                    watchdog.stop.assert_called_once_with()
                if failure in ('start', 'stop'):
                    terminate.assert_called_once_with(process, timeout=20)
                else:
                    terminate.assert_not_called()
                # stop() collects the recording, so it must not run after a
                # failed start() and replace that error with its own.
                if failure == 'stop':
                    recorder.stop.assert_called_once_with()
                else:
                    recorder.stop.assert_not_called()

    def test_android_recorder_start_failure_reaps_and_stop_is_a_no_op(self):
        with patch.object(video.store_screenshots, '_adb_path', return_value=Path('/adb')):
            recorder = video._AndroidScreenRecorder(
                device_id='device', output_path=Path('/unused.mp4'), size='720x1280')
        process = Mock()
        with patch.object(video.subprocess, 'Popen', return_value=process), \
             patch.object(recorder, '_wait_for_remote_pid', side_effect=RuntimeError('timed out')), \
             patch.object(video.store_screenshots, 'terminate_process') as terminate, \
             patch.object(video.subprocess, 'run') as run:
            with self.assertRaisesRegex(RuntimeError, 'timed out'):
                recorder.start()
            terminate.assert_called_once_with(process, timeout=5)
            recorder.stop()
            run.assert_not_called()


class SceneTimingTest(unittest.TestCase):
    def test_every_scene_has_to_show_once_and_in_order(self):
        clips = {scene: [10.0 * index, 10.0 * index + 4] for index, scene in enumerate(video.VIDEO_SCENES)}
        self.assertEqual(video.check_clips(clips), list(clips.values()))
        for wrong in (
            {scene: clip for scene, clip in clips.items() if scene != 'windows'},
            {**clips, 'home': [60.0, 64.0]},
            {**clips, 'windows': [20.0]},
            dict(reversed(clips.items())),
            {},
        ):
            with self.subTest(scenes=wrong), self.assertRaisesRegex(RuntimeError, 'expected'):
                video.check_clips(wrong)

    def test_time_between_scenes_is_cut(self):
        self.assertEqual(
            video.copy_spans([[0.0, 6.0], [30.0, 35.0], [50.0, 57.0]]),
            [(0.0, 6.0), (6.0, 11.0), (11.0, 18.0)],
        )
        for clips, problem in (
            ([[0.0, 20.0], [21.0, 21.5]], 'too short'),
            ([[0.0, 5.0], [6.0, 11.0]], 'take 10.0 s'),
            ([[0.0, 20.0], [30.0, 50.0]], 'take 40.0 s'),
        ):
            with self.subTest(clips=clips), self.assertRaisesRegex(RuntimeError, problem):
                video.copy_spans(clips)

    def test_app_announces_the_scenes_the_videos_caption(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        self.assertEqual(re.findall(r"_clip\(\s*'(\w+)'", source), list(video.VIDEO_SCENES))
        self.assertLessEqual(set(video.VIDEO_SCENES), set(store_media.SCENES))

    def test_validator_checks_every_video(self):
        generated = {
            output.rel_path: output.size
            for target in video.TARGETS.values() for output in target.outputs
        }
        self.assertEqual(generated, {t.rel_path: t.size for t in validator.TARGETS})

    def test_validator_wants_every_headline_in_order(self):
        frames = [store_media.SCENES[scene]['headline'] for scene in video.VIDEO_SCENES]
        validator._require_headlines(Path('/video.mov'), ['', *frames])
        for wrong, scene in ((frames[:-1], 'terminal'), (frames[::-1], 'approval')):
            with self.subTest(scene=scene), self.assertRaisesRegex(ValueError, f'the {scene} headline'):
                validator._require_headlines(Path('/video.mov'), wrong)


if __name__ == '__main__':
    unittest.main()
