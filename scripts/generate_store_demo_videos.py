#!/usr/bin/env python3
"""Records the App Store previews and the Google Play promo.

Records one walk through the real app per device, then adds the copy of each
scene in store/scenes.json, drawn by the renderer of the store screenshots.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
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
from store_media import ROOT, VIDEO_SCENES, display_path, scene_copy

ANDROID_RECORDING_BIT_RATE = 8_000_000
APP_PREVIEW_DIR = 'ios/fastlane/app-previews/en-US'
ADS_DIR = 'store/demo-videos/ads'
GOOGLE_PLAY_DIR = 'store/demo-videos/google-play'
FPS = 30
# App Store Connect takes previews of 15 to 30 seconds.
DURATION = (15.5, 29.5)
# The app prints READY_MARKER when a scene is worth watching, and this when the
# scene is over. What happens between two scenes is cut.
CUT_MARKER = 'STORE_SCREENSHOT_CUT '
FADE = 0.35
PIXEL_LAUNCHER_PACKAGE = 'com.google.android.apps.nexuslauncher'


@dataclass(frozen=True)
class VideoOutput:
    """One video made from a device's recording."""

    rel_path: str
    size: tuple[int, int]
    # The renderer's layout: `caption` lays notes over a full-screen recording,
    # as Apple's rules for app previews want; the others put it in a page.
    layout: str


@dataclass(frozen=True)
class DemoVideoTarget:
    name: str
    screenshot_target: store_screenshots.ScreenshotTarget
    outputs: tuple[VideoOutput, ...]


TARGETS = {
    target.name: target for target in (
        DemoVideoTarget('iphone', store_screenshots.TARGETS['ios_phone'], (
            VideoOutput(f'{APP_PREVIEW_DIR}/iphone_67_1.mov', (886, 1920), 'caption'),
            VideoOutput(f'{ADS_DIR}/monkeyssh-ios-ads.mp4', (1320, 2868), 'phone'),
        )),
        DemoVideoTarget('ipad', store_screenshots.TARGETS['ios_ipad'], (
            VideoOutput(
                f'{APP_PREVIEW_DIR}/ipad_pro_3gen_129_1.mov', (1200, 1600), 'caption',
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
    if args.compose_only:
        for target in targets:
            compose(target)
        return
    with StoreDemo() as demo:
        for target in targets:
            record(target, demo)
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
    """The recording of a device; a .json beside it says when each scene starts and ends."""
    suffix = '.mov' if target.screenshot_target.platform == 'ios' else '.mp4'
    return ROOT / f'build/store-videos/{target.name}{suffix}'


def record(target: DemoVideoTarget, demo: StoreDemo) -> None:
    print(f'Recording {target.name}...')
    screenshot_target = target.screenshot_target
    path = _recording(target)
    path.parent.mkdir(parents=True, exist_ok=True)
    for last_attempt in (False, True):
        demo.ensure_ready()
        device_id = store_screenshots.prepare_device(screenshot_target)
        try:
            with store_screenshots.display_override(screenshot_target, device_id), \
                 store_screenshots.clean_status_bar(screenshot_target, device_id):
                clips = _run_flutter_recording(
                    target=screenshot_target, device_id=device_id, demo=demo,
                    output_path=path,
                )
            break
        except RuntimeError as error:
            if last_attempt:
                raise
            print(f'Recording {target.name} again: {error}')
    path.with_suffix('.json').write_text(json.dumps(clips))


def _run_flutter_recording(
    *,
    target: store_screenshots.ScreenshotTarget,
    device_id: str,
    demo: StoreDemo,
    output_path: Path,
) -> list[list[float]]:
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
        clips: dict[str, list[float]] = {}
        for raw_line in process.stdout:
            print(raw_line, end='')
            line = raw_line.strip()
            if store_screenshots.READY_MARKER in line:
                if recorder is None:
                    if target.platform == 'android':
                        _dismiss_android_system_dialogs(device_id, force=True)
                    recorder = _recorder_for_target(
                        target, device_id, output_path,
                    )
                    # A failed start() cleans up after itself; registering
                    # stop() only afterwards keeps its error from being
                    # replaced by a "no recording produced" one.
                    recorder.start()
                    cleanup.callback(recorder.stop)
                    began = time.monotonic()
                ready = json.loads(line.split(store_screenshots.READY_MARKER, 1)[1])
                clips[ready['scene']] = [time.monotonic() - began]
            if CUT_MARKER in line:
                cut = json.loads(line.split(CUT_MARKER, 1)[1])
                clips[cut['scene']].append(time.monotonic() - began)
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
    return check_clips(clips)


def check_clips(clips: dict[str, list[float]]) -> list[list[float]]:
    """The start and end of each scene, if the app showed all of them in order.

    The copy would run beside the wrong scenes if it skipped one.
    """
    if list(clips) != list(VIDEO_SCENES) or any(len(clip) != 2 for clip in clips.values()):
        raise RuntimeError(f'The app showed {clips}, expected {list(VIDEO_SCENES)}.')
    return list(clips.values())


def copy_spans(clips: list[list[float]]) -> list[tuple[float, float]]:
    """From when to when each scene and its copy show in the video."""
    spans, now = [], 0.0
    for start, end in clips:
        if end - start < 2 * FADE:
            raise RuntimeError(f'A scene is too short for its copy: {clips}')
        spans.append((now, now + end - start))
        now += end - start
    if not DURATION[0] <= now <= DURATION[1]:
        raise RuntimeError(f'The scenes take {now:.1f} s together, not {DURATION[0]} to {DURATION[1]}.')
    return spans


def compose(target: DemoVideoTarget) -> None:
    """Makes the videos of [target] from its last recording."""
    path = _recording(target)
    if not path.is_file():
        raise RuntimeError(f'There is no {target.name} recording yet.')
    if shutil.which('ffmpeg') is None:
        raise RuntimeError('ffmpeg is required to compose store videos.')
    clips = json.loads(path.with_suffix('.json').read_text())
    spans = copy_spans(clips)
    for output in target.outputs:
        _compose_output(target, output, path, clips, spans)


def _compose_output(
    target: DemoVideoTarget, output: VideoOutput, recording: Path,
    clips: list[list[float]], spans: list[tuple[float, float]],
) -> None:
    width, height = output.size
    # Recorders write no frames while nothing changes, so the last one is held.
    cuts = ';'.join([
        f'[0:v]fps={FPS},tpad=stop_mode=clone:stop_duration=5,split={len(clips)}'
        + ''.join(f'[whole{index}]' for index in range(len(clips))),
        *(
            f'[whole{index}]trim={start:.2f}:{end:.2f},setpts=PTS-STARTPTS[clip{index}]'
            for index, (start, end) in enumerate(clips)
        ),
        ''.join(f'[clip{index}]' for index in range(len(clips)))
        + f'concat=n={len(clips)}[scenes]',
    ])
    with tempfile.TemporaryDirectory(prefix='store-video-') as folder:
        pages = [
            {
                **scene_copy(scene, target.screenshot_target.noun),
                'device': output.layout,
                'video': _video_size(recording),
                'size': output.size,
                'output': f'{folder}/{scene}.png',
            }
            for scene in VIDEO_SCENES
        ]
        screens = _screens(store_screenshots.run_renderer(pages))
        if output.layout == 'caption':
            app = (
                f'[scenes]scale={width}:{height}:force_original_aspect_ratio=increase,'
                f'crop={width}:{height},setsar=1[v0]'
            )
        else:
            # A pixel more on each side, so no gap shows at the see-through edge.
            x, y, screen_width, screen_height = screens[0]
            app = (
                f'[scenes]scale={_even(screen_width)}:{_even(screen_height)},setsar=1[app];'
                f'color=black:size={width}x{height}:rate={FPS}[ground];'
                f'[ground][app]overlay=x={x - 1:.0f}:y={y - 1:.0f}[v0]'
            )
        filters = [cuts, app]
        for index, (start, end) in enumerate(spans):
            fades = []
            if index > 0 or output.layout == 'caption':
                fades.append(f'fade=t=in:st={start:.2f}:d={FADE}:alpha=1')
            if output.layout == 'caption':
                fades.append(f'fade=t=out:st={end - FADE:.2f}:d={FADE}:alpha=1')
            filters += [
                ','.join([
                    f'[{index + 1}:v]loop=loop=-1:size=1:start=0',
                    f'setpts=N/{FPS}/TB', 'format=rgba', *fades,
                ]) + f'[page{index}]',
                f'[v{index}][page{index}]overlay=shortest=1:'
                f"enable='gte(t,{start:.2f})'[v{index + 1}]",
            ]
        filters.append(f'[v{len(spans)}]format=yuv420p[out]')
        path = ROOT / output.rel_path
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [
                'ffmpeg', '-y', '-loglevel', 'error', '-i', str(recording),
                *(part for page in pages for part in ('-i', page['output'])),
                # App Store Connect refuses previews without an audio track.
                '-f', 'lavfi', '-i', 'anullsrc=channel_layout=stereo:sample_rate=48000',
                '-filter_complex', ';'.join(filters),
                '-map', '[out]', '-map', f'{len(pages) + 1}:a',
                '-t', f'{spans[-1][1]:.2f}', '-r', str(FPS),
                '-c:v', 'libx264', '-profile:v', 'high', '-crf', '18',
                '-c:a', 'aac', '-b:a', '256k', '-movflags', '+faststart', str(path),
            ],
            check=True,
        )
    print(f'Wrote {display_path(path)}')


def _even(value: float) -> int:
    """The next even number that leaves a pixel on each side."""
    return (int(value) + 4) // 2 * 2


def _screens(output: str) -> list[list[float]]:
    """Where the renderer left room for the recording on each page."""
    return [
        [float(part) for part in line.split()[1:]]
        for line in output.splitlines() if line.startswith('SCREEN ')
    ]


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
