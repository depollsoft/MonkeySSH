"""Failure-path checks for store video recording."""

import re
import sys
import tempfile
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
                    video.ROLL_MARKER + '\n',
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


def shown(start=0.0):
    """The scenes of a recording, with three seconds to spare around each."""
    found = {}
    for name, (beats, anchor) in video.VIDEO_SCENES.items():
        lands = start + 3 + anchor * video.BEAT
        found[name] = {
            'start': start, 'end': start + 6 + beats * video.BEAT, 'hits': [],
            'beats': [['note', lands]],
        }
        start = found[name]['end'] + 10
    return found


class SceneTimingTest(unittest.TestCase):
    def test_every_scene_has_to_show_once_and_in_order(self):
        events = {'sync': 2.0, 'scenes': shown()}
        aligned = video.align(events, 1.5)
        self.assertEqual(aligned['chat']['start'], -0.5)
        self.assertEqual(aligned['chat']['beats'][0][1], events['scenes']['chat']['beats'][0][1] - 0.5)
        scenes = events['scenes']
        for wrong in (
            {scene: times for scene, times in scenes.items() if scene != 'windows'},
            {**scenes, 'home': scenes['chat']},
            {**scenes, 'windows': {**scenes['windows'], 'beats': []}},
            {**scenes, 'windows': {'start': 1.0, 'hits': [], 'beats': [['note', 2.0]]}},
            dict(reversed(scenes.items())),
            {},
        ):
            with self.subTest(scenes=wrong), self.assertRaisesRegex(RuntimeError, 'expected'):
                video.align({'sync': 2.0, 'scenes': wrong}, 1.5)
        with self.assertRaisesRegex(RuntimeError, 'expected'):
            video.align({'sync': None, 'scenes': scenes}, 1.5)

    def test_flash_gives_the_clock_of_the_recording(self):
        app, flash = (bytes(color) * 256 for color in ([13, 23, 26], [250, 10, 245]))
        with patch.object(video.subprocess, 'run', return_value=Mock(stdout=app * 90 + flash * 30 + app)):
            self.assertEqual(video.find_flash(Path('/video.mov')), 1.5)
        with patch.object(video.subprocess, 'run', return_value=Mock(stdout=app * 90)), \
             self.assertRaisesRegex(RuntimeError, 'does not show the flash'):
            video.find_flash(Path('/video.mov'))

    def test_scenes_change_on_a_downbeat_and_taps_land_on_a_beat(self):
        times = shown()
        tap = times['approval']['beats'][0][1]
        times['approval']['hits'] = [tap]
        times['approval']['beats'] = [['asked', tap - 2.9], ['shipped', tap + 0.4]]
        cut = video.edit(times)
        start = 0
        for scene, (beats, anchor) in zip(cut, video.VIDEO_SCENES.values()):
            self.assertAlmostEqual(scene['start'], start * video.BEAT)
            self.assertAlmostEqual(scene['hit'], start + anchor)
            start += beats
        approval = cut[list(times).index('approval')]
        self.assertAlmostEqual(approval['source'], tap - video.VIDEO_SCENES['approval'][1] * video.BEAT)
        asked, shipped = approval['beats']
        # The first notes leave before the tap, and notes come in on half beats.
        self.assertAlmostEqual(asked['end'], approval['start'] + tap - video.TOUCH - approval['source'])
        for note in (asked, shipped):
            beats = note['start'] / video.BEAT * 2
            self.assertAlmostEqual(beats, round(beats))
        self.assertAlmostEqual(shipped['end'], approval['end'])

    def test_a_scene_the_app_left_too_soon_is_recorded_again(self):
        for edge, seconds in (('start', 3.5), ('end', -4)):
            times = shown()
            times['preview'][edge] += seconds
            with self.subTest(edge=edge), self.assertRaisesRegex(RuntimeError, 'the video needs'):
                video.edit(times)

    def test_a_recording_that_ends_early_gets_no_frames_of_an_older_one(self):
        with tempfile.TemporaryDirectory() as folder:
            shown, late = (Path(folder) / name for name in ('chat-asked.png', 'preview-fixed.png'))
            late.write_bytes(b'from the last recording')
            with patch.object(video.subprocess, 'run', side_effect=lambda *_, **__: shown.write_bytes(b'new')), \
                 self.assertRaisesRegex(RuntimeError, 'ipad.mov ends before preview-fixed'):
                video._write_frames(Path('ipad.mov'), {shown: 1.0, late: 9.0})

    def test_videos_have_the_lengths_the_stores_take(self):
        lengths = {beats for beats, _ in video.VIDEO_SCENES.values()}
        self.assertTrue(all(beats % 4 == 0 for beats in lengths), 'A scene ends in the middle of a bar')
        # The App Store shows the frame at second 5 before a preview plays.
        self.assertGreater(video.VIDEO_SCENES['chat'][0] * video.BEAT, 5.5)
        for target in video.TARGETS.values():
            for output in target.outputs:
                limit = next(t for t in validator.TARGETS if t.rel_path == output.rel_path).max_duration
                self.assertTrue(15 < output.beats * video.BEAT < limit, output.rel_path)

    def test_app_announces_the_scenes_and_the_moments_the_videos_are_about(self):
        source = (ROOT / 'tool/store_screenshot_app.dart').read_text()
        clips = re.split(r"_clip\(\s*'(\w+)'", source[:source.index('Future<void> _syncRecording')])[1:]
        self.assertEqual(clips[::2], list(video.VIDEO_SCENES))
        self.assertLessEqual(set(video.VIDEO_SCENES), set(store_media.SCENES))
        renderer = (ROOT / 'scripts/render_store_film.swift').read_text()
        self.assertEqual(
            re.findall(r'case "(\w+/\w+)":', renderer),
            [f'{scene}/{beat}' for scene, body in zip(clips[::2], clips[1::2])
             for beat in re.findall(r"_beat\('(\w+)'\)", body)],
        )

    def test_validator_checks_every_video(self):
        generated = {
            output.rel_path: output.size
            for target in video.TARGETS.values() for output in target.outputs
        }
        self.assertEqual(generated, {t.rel_path: t.size for t in validator.TARGETS})


if __name__ == '__main__':
    unittest.main()
