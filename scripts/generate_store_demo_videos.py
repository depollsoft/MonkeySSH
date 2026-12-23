#!/usr/bin/env python3
"""Records the App Store previews, the Google Play promo and the ads.

Records one walk through the real app per device, then cuts it to the beat of a
track made by render_store_music.swift and adds the copy of store/scenes.json
and notes about what happens, drawn like the store screenshots.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path

import generate_store_screenshots as store_screenshots
from store_demo_workspace import StoreDemo
from store_media import BEAT, ROOT, SIGN_OFF, VIDEO_SCENES, display_path, scene_copy

ANDROID_RECORDING_BIT_RATE = 8_000_000
APP_PREVIEW_DIR = 'ios/fastlane/app-previews/en-US'
ADS_DIR = 'store/demo-videos/ads'
GOOGLE_PLAY_DIR = 'store/demo-videos/google-play'
FPS = 30
MUSIC = ROOT / 'scripts/render_store_music.swift'
# What the app prints while it is recorded, besides the markers of the
# screenshots: it is ready to be recorded, it shows FLASH, the scene is over,
# there is something to write a note about, and something was pressed.
ROLL_MARKER = 'STORE_SCREENSHOT_ROLL'
SYNC_MARKER = 'STORE_SCREENSHOT_SYNC'
CUT_MARKER = 'STORE_SCREENSHOT_CUT '
BEAT_MARKER = 'STORE_SCREENSHOT_BEAT '
HIT_MARKER = 'STORE_SCREENSHOT_HIT '
# Beats after the last scene, for the pages that end on the app's name.
SIGN_OFF_BEATS = 5
# Seconds a scene plays before its first note, and a note stays before a tap.
FIRST_NOTE = 0.8
TOUCH = 0.3
PIXEL_LAUNCHER_PACKAGE = 'com.google.android.apps.nexuslauncher'


@dataclass(frozen=True)
class VideoOutput:
    """One video made from a device's recording."""

    rel_path: str
    size: tuple[int, int]
    # `full_screen` lays the words over the recording, because App Review rejects
    # previews with anything around it, a device or a margin. The others put the
    # recording in the page of a store screenshot, and end on the app's name.
    layout: str

    @property
    def beats(self) -> int:
        length = sum(beats for beats, _ in VIDEO_SCENES.values())
        return length if self.layout == 'full_screen' else length + SIGN_OFF_BEATS


@dataclass(frozen=True)
class DemoVideoTarget:
    name: str
    screenshot_target: store_screenshots.ScreenshotTarget
    outputs: tuple[VideoOutput, ...]


TARGETS = {
    target.name: target for target in (
        DemoVideoTarget('iphone', store_screenshots.TARGETS['ios_phone'], (
            VideoOutput(f'{APP_PREVIEW_DIR}/iphone_67_1.mov', (886, 1920), 'full_screen'),
            VideoOutput(f'{ADS_DIR}/monkeyssh-ios-ads.mp4', (1320, 2868), 'phone'),
        )),
        DemoVideoTarget('ipad', store_screenshots.TARGETS['ios_ipad'], (
            VideoOutput(
                f'{APP_PREVIEW_DIR}/ipad_pro_3gen_129_1.mov', (1200, 1600), 'full_screen',
            ),
        )),
        # A shorter screen than the screenshots use, so text stays readable in the
        # wide promo.
        DemoVideoTarget(
            'android',
            dataclasses.replace(
                store_screenshots.TARGETS['android_phone'], android_size='1440x2560',
            ),
            (
                VideoOutput(
                    f'{GOOGLE_PLAY_DIR}/monkeyssh-google-play-promo.mp4', (1920, 1080), 'promo',
                ),
                VideoOutput(
                    f'{ADS_DIR}/monkeyssh-android-ads.mp4', (1440, 2560), 'android_phone',
                ),
            ),
        ),
    )
}


def main() -> None:
    store_screenshots._prefer_stable_xcode()
    args = _parse_args()
    targets = _targets_for_platform(args.platform)
    if not args.compose_only:
        with StoreDemo() as demo:
            for target in targets:
                record(target, demo)
    for target in targets:
        compose(target)


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description='Record the app and compose the store videos.',
    )
    parser.add_argument(
        'platform', choices=['ios', 'android', 'both', *TARGETS],
        nargs='?', default='both', help='Which videos to make.',
    )
    parser.add_argument(
        '--compose-only', action='store_true',
        help='Add the copy again to the last recordings, without the app.',
    )
    return parser.parse_args()


def _targets_for_platform(platform: str) -> list[DemoVideoTarget]:
    return [
        target for target in TARGETS.values()
        if platform in ('both', target.name, target.screenshot_target.platform)
    ]


def _recording(target: DemoVideoTarget) -> Path:
    """The recording of a device. A .json beside it says what happens when, and a
    folder has what the app showed at each beat."""
    suffix = '.mov' if target.screenshot_target.platform == 'ios' else '.mp4'
    return ROOT / f'build/store-videos/{target.name}{suffix}'


def record(target: DemoVideoTarget, demo: StoreDemo) -> None:
    print(f'Recording {target.name}...')
    screenshot_target = target.screenshot_target
    path = _recording(target)
    path.parent.mkdir(parents=True, exist_ok=True)
    for last_attempt in (False, False, True):
        demo.ensure_ready()
        device_id = store_screenshots.prepare_device(screenshot_target)
        try:
            with store_screenshots.display_override(screenshot_target, device_id), \
                 store_screenshots.clean_status_bar(screenshot_target, device_id):
                events = _run_flutter_recording(
                    target=screenshot_target, device_id=device_id, demo=demo,
                    output_path=path,
                )
            times = align(events, find_flash(path))
            path.with_suffix('.json').write_text(json.dumps(times))
            scenes(target)  # Raises if one is too short.
            break
        except RuntimeError as error:
            if last_attempt:
                raise
            print(f'Recording {target.name} again: {error}')


def _run_flutter_recording(
    *,
    target: store_screenshots.ScreenshotTarget,
    device_id: str,
    demo: StoreDemo,
    output_path: Path,
) -> dict:
    """Records the app. Returns when it flashed, and the times of each scene."""
    env = store_screenshots.flutter_environment()
    defines = [
        *store_screenshots.capture_defines(target, demo),
        '--dart-define=STORE_SCREENSHOT_VIDEO_DEMO=true',
    ]
    with ExitStack() as cleanup:
        if target.platform == 'android':
            cleanup.callback(_suppress_android_error_dialogs(device_id))
            _dismiss_android_system_dialogs(device_id, force=True)
        command = store_screenshots.flutter_command(target, device_id, env, defines)
        watchdog = (
            _AndroidSystemDialogWatchdog(device_id)
            if target.platform == 'android'
            else None
        )
        if watchdog is not None:
            watchdog.start()
            cleanup.callback(watchdog.stop)
        process = subprocess.Popen(
            command,
            cwd=ROOT,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )
        cleanup.callback(store_screenshots.terminate_process, process, timeout=20)
        assert process.stdout is not None

        recorder: _NativeScreenRecorder | None = None
        saw_done = False
        failure: str | None = None
        began = 0.0
        events: dict = {'sync': None, 'scenes': {}}
        marks: dict[int, str] = {}
        for raw_line in process.stdout:
            now = time.monotonic() - began
            line = raw_line.strip()

            def read(marker: str) -> dict | None:
                return json.loads(line.split(marker, 1)[1]) if marker in line else None

            if part := read(store_screenshots.MARKS_MARKER):
                marks[part['part']] = part['data']
                continue
            print(raw_line, end='')
            if ROLL_MARKER in line:
                if target.platform == 'android':
                    _dismiss_android_system_dialogs(device_id, force=True)
                recorder = _recorder_for_target(target, device_id, output_path)
                # A failed start() cleans up after itself; registering stop()
                # only afterwards keeps its error from being replaced by a "no
                # recording produced" one.
                recorder.start()
                cleanup.callback(recorder.stop)
                began = time.monotonic()
            elif SYNC_MARKER in line:
                events['sync'] = now
            elif ready := read(store_screenshots.READY_MARKER):
                events['scenes'][ready['scene']] = {'start': now, 'hits': [], 'beats': []}
            elif cut := read(CUT_MARKER):
                events['scenes'][cut['scene']]['end'] = now
            elif hit := read(HIT_MARKER):
                events['scenes'][hit['scene']]['hits'].append(now)
            elif beat := read(BEAT_MARKER):
                events['scenes'][beat['scene']]['beats'].append([beat['beat'], now])
                path = _moment(output_path, beat['scene'], beat['beat']).with_suffix('.json')
                path.parent.mkdir(exist_ok=True)
                path.write_bytes(store_screenshots.take_marks(marks))
            if store_screenshots.ERROR_MARKER in line:
                failure = line.split(store_screenshots.ERROR_MARKER, 1)[1].strip()
                break
            if store_screenshots.DONE_MARKER in line:
                saw_done = True
                break
    if failure is not None:
        raise RuntimeError(f'{target.name} run failed in the app: {failure}')

    if not saw_done:
        if process.returncode not in (0, None):
            raise subprocess.CalledProcessError(process.returncode, command)
        raise RuntimeError(f'{target.name} run ended before the video was complete')
    if recorder is None:
        raise RuntimeError(f'{target.name} run ended before recording started')
    if not output_path.exists():
        raise RuntimeError(f'{target.name} screen recording was not produced: {output_path}')
    if output_path.stat().st_size < 500_000:
        raise RuntimeError(f'{output_path} is too small to be a real screen recording')

    print(f'Wrote {display_path(output_path)}')
    return events


def _moment(recording: Path, scene: str, beat: str) -> Path:
    """What the app showed at a beat, without its extension."""
    return recording.with_suffix('') / f'{scene}-{beat}'


def find_flash(recording: Path) -> float:
    """When the recording shows the color the app flashes to sync it."""
    rate = 60
    pixels = subprocess.run(
        ['ffmpeg', '-loglevel', 'error', '-t', '30', '-i', str(recording),
         '-vf', f'fps={rate},crop=16:16,format=rgb24', '-f', 'rawvideo', '-'],
        stdout=subprocess.PIPE, check=True,
    ).stdout
    frame = 16 * 16 * 3
    for index in range(len(pixels) // frame):
        red, green, blue = pixels[index * frame:index * frame + 3]
        if red > 180 and green < 90 and blue > 180:
            return index / rate
    raise RuntimeError(f'{display_path(recording)} does not show the flash that syncs it.')


def align(events: dict, flash: float) -> dict[str, dict]:
    """The times of each scene in the recording, if the app showed all of them in
    order. The copy would run beside the wrong scenes if it skipped one."""
    found = events['scenes']
    if events['sync'] is None or list(found) != list(VIDEO_SCENES) or not all(
        'end' in scene and scene['beats'] for scene in found.values()
    ):
        raise RuntimeError(f'The app showed {events}, expected {list(VIDEO_SCENES)}.')
    late = flash - events['sync']
    return {
        name: {
            'start': scene['start'] + late,
            'end': scene['end'] + late,
            'hits': [time + late for time in scene['hits']],
            'beats': [[beat, time + late] for beat, time in scene['beats']],
        }
        for name, scene in found.items()
    }


def edit(times: dict[str, dict]) -> list[dict]:
    """Cuts the scenes to the beat: where each starts in the recording and in the
    video, and when its notes show, in seconds of the video."""
    cut, start = [], 0.0
    for name, (beats, anchor) in VIDEO_SCENES.items():
        scene = times[name]
        hits, moments = scene['hits'], scene['beats']
        lands = hits[-1] if hits else moments[0][1]
        source, length = lands - anchor * BEAT, beats * BEAT
        # Markers and frames do not arrive at exactly the same time.
        if source < scene['start'] - 0.1 or source + length > scene['end'] + 0.3:
            raise RuntimeError(
                f'The app showed {name} from {scene["start"]:.1f} to {scene["end"]:.1f} s, '
                f'but the video needs {source:.1f} to {source + length:.1f} s.',
            )
        notes = []
        for index, (beat, time) in enumerate(moments):
            ends = [hit - TOUCH for hit in hits if hit > time] + [
                later for _, later in moments[index + 1:]] + [source + length]
            # Notes land on the music as well, on the next half of a beat, or on
            # one that is just over: the app needs a moment to say it is ready.
            at = math.ceil(max(FIRST_NOTE, time - source) / BEAT * 2 - 0.3) / 2 * BEAT
            notes.append({'name': beat, 'start': start + at, 'end': start + min(ends) - source})
        cut.append({
            'scene': name, 'source': source, 'start': start, 'end': start + length,
            'hit': start / BEAT + anchor, 'beats': notes,
        })
        start += length
    return cut


def scenes(target: DemoVideoTarget) -> list[dict]:
    return edit(json.loads(_recording(target).with_suffix('.json').read_text()))


def compose(target: DemoVideoTarget) -> None:
    """Makes the videos of [target] from its last recording."""
    path = _recording(target)
    if not path.is_file():
        raise RuntimeError(f'There is no {target.name} recording yet.')
    if shutil.which('ffmpeg') is None:
        raise RuntimeError('ffmpeg is required to compose store videos.')
    cut = scenes(target)
    times: dict[Path, float] = {}
    for scene in cut:
        for beat in scene['beats']:
            moment = _moment(path, scene['scene'], beat['name'])
            beat['raw'] = str(moment)
            times[moment.with_suffix('.png')] = scene['source'] + beat['start'] - scene['start']
    _write_frames(path, times)
    if len({frame.read_bytes() for frame in times}) < len(times):
        raise RuntimeError(f'The {target.name} recording stopped moving. Record it again.')
    for output in target.outputs:
        _compose_output(target, output, path, cut)


def _write_frames(recording: Path, times: dict[Path, float]) -> None:
    """Saves the frames that the recording shows at [times]."""
    for path in times:
        path.unlink(missing_ok=True)
    names = range(len(times))
    subprocess.run(
        [
            'ffmpeg', '-y', '-loglevel', 'error', '-i', str(recording), '-filter_complex',
            ';'.join([
                f'[0:v]fps={FPS},split={len(times)}' + ''.join(f'[all{name}]' for name in names),
                *(f'[all{name}]trim=start={time:.3f}[one{name}]' for name, time in zip(names, times.values())),
            ]),
            *(part for name, path in zip(names, times)
              for part in ('-map', f'[one{name}]', '-frames:v', '1', str(path))),
        ],
        check=True,
    )
    missing = [path.stem for path in times if not path.is_file()]
    if missing:
        raise RuntimeError(f'{recording.name} ends before {", ".join(missing)}. Record it again.')


def _compose_output(
    target: DemoVideoTarget, output: VideoOutput, recording: Path, cut: list[dict],
) -> None:
    width, height = output.size
    length = output.beats * BEAT
    signs_off = output.layout != 'full_screen'
    film = {
        'layout': output.layout,
        'size': output.size,
        'video': _video_size(recording),
        'fps': FPS,
        'frames': round(length * FPS),
        'beat': BEAT,
        'scenes': [
            {**scene_copy(scene['scene'], target.screenshot_target.noun), **scene} for scene in cut
        ],
        'signOff': {**SIGN_OFF, 'start': cut[-1]['end']} if signs_off else None,
    }
    path = ROOT / output.rel_path
    path.parent.mkdir(parents=True, exist_ok=True)
    renderer = store_screenshots.compile_swift(*store_screenshots.RENDERER)
    composer = store_screenshots.compile_swift(MUSIC)
    with tempfile.TemporaryDirectory(prefix='store-video-') as folder, ExitStack() as cleanup:
        jobs, score, music = (Path(folder) / name for name in ('film.json', 'score.json', 'music.wav'))
        jobs.write_text(json.dumps({'fonts': str(store_screenshots.FONTS), 'film': film}))
        frames = subprocess.Popen([str(renderer), str(jobs)], stdout=subprocess.PIPE, bufsize=0)
        cleanup.callback(store_screenshots.terminate_process, frames, timeout=5)
        x, y, screen_width, screen_height = _header(frames, 'SCREEN')
        score.write_text(json.dumps({
            'beat': BEAT,
            'length': length,
            'scenes': [
                {'name': scene['scene'], 'start': scene['start'] / BEAT, 'hit': scene['hit']}
                for scene in cut
            ],
            # The last chord is for the app's name, or rings out under the last scene.
            'end': cut[-1]['end'] / BEAT - (0 if signs_off else 2),
            'pops': _header(frames, 'POPS'),
            'output': str(music),
        }))
        subprocess.run([str(composer), str(score)], check=True)
        filters = [
            f'[0:v]fps={FPS},split={len(cut)}'
            + ''.join(f'[whole{index}]' for index in range(len(cut))),
            *(
                f'[whole{index}]trim=start={scene["source"]:.3f}:duration={scene["end"] - scene["start"]:.3f},'
                f'setpts=PTS-STARTPTS[clip{index}]'
                for index, scene in enumerate(cut)
            ),
            ''.join(f'[clip{index}]' for index in range(len(cut)))
            # The sign-off covers the last frame.
            + f'concat=n={len(cut)},fps={FPS},tpad=stop_mode=clone:stop_duration={length:.1f}[app]',
            # A pixel more on each side, so no gap shows at the see-through edge.
            f'[app]scale={_even(screen_width)}:{_even(screen_height)}:in_color_matrix=bt709:in_range=tv,'
            'format=gbrp,setsar=1[screen]',
            f'color=black:size={width}x{height}:rate={FPS},format=gbrp[ground]',
            f'[ground][screen]overlay=x={x - 1:.0f}:y={y - 1:.0f}:format=gbrp[under]',
            '[under][1:v]overlay=format=gbrp:shortest=1,'
            'scale=out_color_matrix=bt709:out_range=tv,format=yuv420p,'
            'setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709[out]',
        ]
        subprocess.run(
            [
                'ffmpeg', '-y', '-loglevel', 'error', '-i', str(recording),
                '-f', 'rawvideo', '-pixel_format', 'bgra', '-video_size', f'{width}x{height}',
                '-framerate', str(FPS), '-i', 'pipe:0', '-i', str(music),
                '-filter_complex', ';'.join(filters), '-map', '[out]', '-map', '2:a',
                '-t', f'{length:.3f}', '-r', str(FPS),
                '-c:v', 'libx264', '-profile:v', 'high', '-crf', '18',
                '-c:a', 'aac', '-b:a', '256k', '-movflags', '+faststart', str(path),
            ],
            stdin=frames.stdout, check=True,
        )
        if frames.wait() != 0:
            raise RuntimeError(f'The renderer stopped before the end of {output.rel_path}.')
    print(f'Wrote {display_path(path)}')


def _header(frames: subprocess.Popen, name: str) -> list[float]:
    """One line of numbers that the renderer writes before its frames."""
    assert frames.stdout is not None
    line = b''
    # Byte by byte: ffmpeg reads the rest of the pipe.
    while not line.endswith(b'\n'):
        byte = frames.stdout.read(1)
        if not byte:
            raise RuntimeError('The renderer drew nothing.')
        line += byte
    found, *numbers = line.decode().split()
    if found != name:
        raise RuntimeError(f'The renderer said {found} instead of {name}.')
    return [float(number) for number in numbers]


def _even(value: float) -> int:
    """The next even number that leaves a pixel on each side."""
    return (int(value) + 4) // 2 * 2


def _video_size(path: Path) -> list[int]:
    result = subprocess.run(
        ['ffprobe', '-v', 'error', '-select_streams', 'v:0',
         '-show_entries', 'stream=width,height', '-of', 'csv=p=0', str(path)],
        stdout=subprocess.PIPE, text=True, check=True,
    )
    return [int(part) for part in result.stdout.strip().strip(',').split(',')]


def _recorder_for_target(
    target: store_screenshots.ScreenshotTarget,
    device_id: str,
    output_path: Path,
) -> _NativeScreenRecorder:
    if target.platform == 'ios':
        return _IosSimulatorRecorder(device_id=device_id, output_path=output_path)
    return _AndroidScreenRecorder(
        device_id=device_id,
        output_path=output_path,
        size=target.android_size or '',
    )


class _NativeScreenRecorder:
    def start(self) -> None:
        raise NotImplementedError

    def stop(self) -> None:
        raise NotImplementedError


class _IosSimulatorRecorder(_NativeScreenRecorder):
    def __init__(self, *, device_id: str, output_path: Path) -> None:
        self._device_id = device_id
        self._output_path = output_path
        self._process: subprocess.Popen[str] | None = None
        self._stderr = ''

    def start(self) -> None:
        if self._output_path.exists():
            self._output_path.unlink()
        self._process = subprocess.Popen(
            [
                'xcrun',
                'simctl',
                'io',
                self._device_id,
                'recordVideo',
                '--codec=h264',
                '--force',
                str(self._output_path),
            ],
            cwd=ROOT,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        time.sleep(0.5)
        if self._process.poll() is not None:
            process, self._process = self._process, None
            stderr = process.stderr.read() if process.stderr else ''
            raise RuntimeError(f'iOS screen recording failed to start: {stderr}')

    def stop(self) -> None:
        process = self._process
        self._process = None
        if process is None:
            return
        if process.poll() is None:
            process.send_signal(signal.SIGINT)
            _wait_for_recorder_exit(process)
        if process.stderr is not None:
            self._stderr = process.stderr.read()
            process.stderr.close()
        if not self._output_path.exists():
            raise RuntimeError(
                'iOS screen recording did not produce a file. '
                f'simctl output: {self._stderr.strip()}'
            )


class _AndroidScreenRecorder(_NativeScreenRecorder):
    def __init__(
        self,
        *,
        device_id: str,
        output_path: Path,
        size: str,
    ) -> None:
        self._adb = store_screenshots._adb_path()
        self._device_id = device_id
        self._output_path = output_path
        self._size = size
        self._process: subprocess.Popen[str] | None = None
        suffix = f'{os.getpid()}-{int(time.time())}'
        self._remote_path = f'/sdcard/monkeyssh-store-demo-{suffix}.mp4'
        self._pid_path = f'/data/local/tmp/monkeyssh-store-demo-{suffix}.pid'
        self._remote_pid: int | None = None

    def start(self) -> None:
        if self._output_path.exists():
            self._output_path.unlink()
        remote_command = (
            f'echo $$ > {self._pid_path}; '
            'exec screenrecord '
            f'--bit-rate {ANDROID_RECORDING_BIT_RATE} '
            f'--size {self._size} '
            f'{self._remote_path}'
        )
        self._process = subprocess.Popen(
            [
                str(self._adb),
                '-s',
                self._device_id,
                'shell',
                remote_command,
            ],
            cwd=ROOT,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        try:
            self._remote_pid = self._wait_for_remote_pid()
        except BaseException:
            process, self._process = self._process, None
            store_screenshots.terminate_process(process, timeout=5)
            raise

    def stop(self) -> None:
        process = self._process
        self._process = None
        if process is None:
            return
        if process.poll() is None:
            if self._remote_pid is not None:
                subprocess.run(
                    [
                        str(self._adb),
                        '-s',
                        self._device_id,
                        'shell',
                        'kill',
                        '-2',
                        str(self._remote_pid),
                    ],
                    cwd=ROOT,
                    check=False,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            _wait_for_recorder_exit(process)

        subprocess.run(
            [
                str(self._adb),
                '-s',
                self._device_id,
                'pull',
                self._remote_path,
                str(self._output_path),
            ],
            cwd=ROOT,
            check=True,
            stdout=subprocess.DEVNULL,
        )
        subprocess.run(
            [
                str(self._adb),
                '-s',
                self._device_id,
                'shell',
                'rm',
                '-f',
                self._remote_path,
                self._pid_path,
            ],
            cwd=ROOT,
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    def _wait_for_remote_pid(self) -> int:
        deadline = time.time() + 10
        while time.time() < deadline:
            process = self._process
            if process is not None and process.poll() is not None:
                raise RuntimeError('Android screenrecord exited before recording started')
            result = subprocess.run(
                [
                    str(self._adb),
                    '-s',
                    self._device_id,
                    'shell',
                    'cat',
                    self._pid_path,
                ],
                cwd=ROOT,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                check=False,
            )
            if result.returncode == 0:
                value = result.stdout.strip()
                if value.isdigit():
                    return int(value)
            time.sleep(0.2)
        raise RuntimeError('Timed out waiting for Android screenrecord to start')


def _wait_for_recorder_exit(process: subprocess.Popen) -> None:
    """Waits for an interrupted recorder to finalize, escalating if it hangs."""
    try:
        process.wait(timeout=20)
    except subprocess.TimeoutExpired:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)


class _AndroidSystemDialogWatchdog:
    def __init__(self, device_id: str) -> None:
        self._device_id = device_id
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._thread.join(timeout=3)

    def _run(self) -> None:
        while not self._stop.wait(0.75):
            _dismiss_android_system_dialogs(self._device_id)


def _suppress_android_error_dialogs(device_id: str):
    """Disable system ANR/crash dialogs for the duration of a recording.

    Returns a callable that restores the previous values. Pixel Launcher ANR
    popups are the main offender on a busy headless emulator; hiding error
    dialogs system-wide is far more reliable than racing to dismiss them.
    """
    adb = store_screenshots._adb_path()
    previous = _android_global_setting(adb, device_id, 'hide_error_dialogs')
    _put_android_global_setting(adb, device_id, 'hide_error_dialogs', '1')

    def restore() -> None:
        target = previous if previous in ('0', '1') else '0'
        _put_android_global_setting(adb, device_id, 'hide_error_dialogs', target)

    return restore


def _android_global_setting(adb: Path, device_id: str, key: str) -> str | None:
    try:
        result = subprocess.run(
            [str(adb), '-s', device_id, 'shell', 'settings', 'get', 'global', key],
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    value = result.stdout.strip()
    return value if value and value != 'null' else None


def _put_android_global_setting(
    adb: Path,
    device_id: str,
    key: str,
    value: str,
) -> None:
    subprocess.run(
        [str(adb), '-s', device_id, 'shell', 'settings', 'put', 'global', key, value],
        cwd=ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )


def _dismiss_android_system_dialogs(device_id: str, *, force: bool = False) -> None:
    adb = store_screenshots._adb_path()
    if force:
        _force_stop_android_launcher(adb, device_id)
    if not _android_has_system_error_dialog(adb, device_id):
        return
    _force_stop_android_launcher(adb, device_id)
    _press_android_back(adb, device_id)


def _android_has_system_error_dialog(adb: Path, device_id: str) -> bool:
    try:
        result = subprocess.run(
            [str(adb), '-s', device_id, 'shell', 'dumpsys', 'window', 'windows'],
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=2,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    text = result.stdout.casefold()
    return (
        'application error' in text
        or 'apperrordialog' in text
        or "isn't responding" in text
        or 'not responding' in text
    )


def _force_stop_android_launcher(adb: Path, device_id: str) -> None:
    subprocess.run(
        [
            str(adb),
            '-s',
            device_id,
            'shell',
            'am',
            'force-stop',
            PIXEL_LAUNCHER_PACKAGE,
        ],
        cwd=ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )


def _press_android_back(adb: Path, device_id: str) -> None:
    subprocess.run(
        [str(adb), '-s', device_id, 'shell', 'input', 'keyevent', 'BACK'],
        cwd=ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(f'error: {error}', file=sys.stderr)
        raise
