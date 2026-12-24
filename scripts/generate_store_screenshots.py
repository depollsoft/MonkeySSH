#!/usr/bin/env python3
"""Makes the framed App Store and Google Play screenshots.

Captures every scene in store/scenes.json from the real app on each device, then
sets each capture on a page with its headline, notes and device frame
(scripts/render_store_screenshots.swift). `--render-only` repeats the second step
with the last captures, so copy and layout changes take seconds.
"""

from __future__ import annotations

import argparse
import base64
import gzip
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from PIL import Image, ImageOps

from store_demo_workspace import StoreDemo, require_agents
from store_media import ROOT, SCENES, STORE_PAGES, scene_copy

ADB: Path | None = None
READY_MARKER = 'STORE_SCREENSHOT_READY '
# Where the app draws each text and widget; notes point at them.
MARKS_MARKER = 'STORE_SCREENSHOT_MARKS '
POSE_MARKER = 'STORE_SCREENSHOT_POSE '
DONE_MARKER = 'STORE_SCREENSHOT_DONE'
ERROR_MARKER = 'STORE_SCREENSHOT_ERROR '
CAPTURES = ROOT / 'build/store-screenshots/raw'
RENDERER = (
    ROOT / 'scripts/render_store_screenshots.swift', ROOT / 'scripts/render_store_film.swift',
)
FONTS = ROOT / 'assets/fonts'
IOS_BUNDLE_IDS = ('xyz.depollsoft.monkeyssh', 'xyz.depollsoft.monkeyssh.private')
# Keeps the app that a Mac captures apart from the one its owner uses: the
# sandbox gives every bundle ID its own data.
MAC_BUNDLE_ID = 'xyz.depollsoft.monkeyssh.storecapture'


@dataclass(frozen=True)
class ScreenshotTarget:
    name: str
    platform: str
    # The renderer's layout.
    layout: str
    # What the copy calls the device.
    noun: str
    simulator_name: str | None = None
    # The emulator's screen, which can be taller than the store's page.
    android_size: str | None = None
    android_density: str | None = None
    # The system text size on iOS, for screens whose app would look tiny on a
    # store page.
    ios_text_size: str | None = None

    @property
    def size(self) -> tuple[int, int]:
        return STORE_PAGES[self.name][0]

    @property
    def pages(self) -> tuple[str, ...]:
        return STORE_PAGES[self.name][1]


@dataclass(frozen=True)
class DuoPose:
    # Device Hub button that sets the hinge.
    hinge: str
    # hingectl's name for the same preset.
    preset: str
    # simctl display: 1 is the outer display, 3 the inner one.
    display: int
    size: tuple[int, int]


# Must match _DuoPose in tool/store_screenshot_app.dart, which also checks the
# orientation and asks for Rotate Right when the window comes out turned.
DUO_POSES = {
    'closed': DuoPose(hinge='Closed', preset='closed', display=1, size=(1398, 2034)),
    'open': DuoPose(hinge='Open', preset='open', display=3, size=(2853, 2007)),
    'book': DuoPose(
        hinge='Partially Open', preset='partial', display=3, size=(2853, 2007),
    ),
    'propped': DuoPose(
        hinge='Partially Open', preset='partial', display=3, size=(2007, 2853),
    ),
}
# The orientations Device Hub's Rotate Right steps through, from the portrait
# each preset starts in.
DUO_ROTATION = ('portrait', 'landscape-right', 'pud', 'landscape-left')
# Sets the iPhone Duo simulator's hinge and orientation from the command line,
# with no Accessibility grant or unlocked screen; it comes with the user-level
# iphone-duo-simulator skill. Without it, captures press Device Hub's buttons.
DEFAULT_DUO_HINGECTL = '~/.agents/skills/iphone-duo-simulator/scripts/hingectl'
# Presses Device Hub's hinge buttons through the macOS Accessibility API. It
# takes one JSON request argument and prints the JSON result.
DEFAULT_AX_HELPER = '~/Library/Application Support/SimAXHelper/ax.py'


TARGETS = {
    target.name: target for target in (
        ScreenshotTarget(
            name='ios_phone', platform='ios', layout='phone', noun='phone',
            simulator_name='iPhone 18 Pro Max',
        ),
        ScreenshotTarget(
            name='ios_ipad', platform='ios', layout='ipad', noun='iPad',
            simulator_name='iPad Pro 13-inch (M5)', ios_text_size='extra-extra-large',
        ),
        # Each scene sets a pose; see DUO_POSES. The pages all share one size.
        ScreenshotTarget(
            name='ios_duo', platform='ios', layout='duo', noun='phone',
            simulator_name='iPhone Duo',
        ),
        ScreenshotTarget(
            name='android_phone', platform='android', layout='android_phone',
            noun='phone', android_size='1440x2800', android_density='480',
        ),
        ScreenshotTarget(
            name='android_7_tablet', platform='android', layout='android_tablet',
            noun='tablet', android_size='1200x1920', android_density='300',
        ),
        ScreenshotTarget(
            name='android_10_tablet', platform='android', layout='android_tablet',
            noun='tablet', android_size='1600x2560', android_density='380',
        ),
        # Runs on this Mac, in a window that draws its own captures.
        ScreenshotTarget(name='mac', platform='macos', layout='mac', noun='Mac'),
    )
}


def main() -> None:
    _prefer_stable_xcode()
    args = _parse_args()
    if args.gallery_only:
        _write_gallery()
        return
    if args.feature_graphic:
        write_feature_graphic()
        return
    targets = _targets_for_platform(args.platform)
    if args.check_environment:
        require_agents()
        print('Every agent the captures show is installed.')
        if TARGETS['ios_duo'] in targets:
            _check_duo_environment()
        return
    scenes = args.scene or list(SCENES)
    if not args.render_only:
        if TARGETS['ios_duo'] in targets:
            _check_duo_environment()
        with StoreDemo() as demo:
            for target in targets:
                capture_target(target, demo, scenes)
                render_pages(target, scenes)
        return
    for target in targets:
        render_pages(target, scenes)


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description='Capture the real app and compose the store screenshots.',
    )
    parser.add_argument(
        'platform', choices=['ios', 'android', 'both', 'duo', *TARGETS],
        nargs='?', default='both',
        help='Which screenshots to make. ios includes the iPhone Duo and both '
             'includes the Mac; the rest are single devices.',
    )
    parser.add_argument(
        '--scene', action='append', choices=list(SCENES),
        help='Make only this scene and keep the others. Can be repeated.',
    )
    parser.add_argument(
        '--render-only', action='store_true',
        help='Compose the pages again from the last captures, without the app.',
    )
    parser.add_argument(
        '--gallery-only', action='store_true',
        help='Compose the README gallery from the iPhone pages.',
    )
    parser.add_argument(
        '--feature-graphic', action='store_true',
        help='Compose the Google Play banner, which is in git, from the last captures.',
    )
    parser.add_argument(
        '--check-environment', action='store_true',
        help='Check that the agents and simulators are there, and capture nothing.',
    )
    return parser.parse_args()


def _targets_for_platform(platform: str) -> list[ScreenshotTarget]:
    if platform in TARGETS:
        return [TARGETS[platform]]
    if platform == 'duo':
        return [TARGETS['ios_duo']]
    return [target for target in TARGETS.values() if platform in ('both', target.platform)]


def capture_target(
    target: ScreenshotTarget, demo: StoreDemo, scenes: list[str],
) -> None:
    """Captures [scenes] on one device into [CAPTURES]."""
    print(f'Capturing {target.name}...')
    missing = list(scenes)
    # A busy host can make the app miss a deadline. The second attempt picks up
    # at the scene that failed.
    for last_attempt in (False, True):
        demo.ensure_ready()
        device_id = prepare_device(target)
        defines = [
            *capture_defines(target, demo),
            f'--dart-define=STORE_SCREENSHOT_SCENES={",".join(missing)}',
        ]
        try:
            with display_override(target, device_id), clean_status_bar(target, device_id):
                _run_capture_app(target, device_id, defines, missing)
        except RuntimeError as error:
            if last_attempt:
                raise
            print(f'Trying {", ".join(missing)} again: {error}')
            continue
        if missing:
            raise RuntimeError(f'{target.name} never showed {", ".join(missing)}')
        return


def flutter_environment() -> dict[str, str]:
    env = os.environ.copy()
    if java_home := _java_home_17():
        env['JAVA_HOME'] = java_home
    return env


def capture_defines(target: ScreenshotTarget, demo: StoreDemo) -> list[str]:
    values = {
        'TARGET': target.name,
        'SSH_PORT': demo.port,
        'SSH_USERNAME': demo.username,
        'SSH_PRIVATE_KEY_B64': demo.private_key_b64,
        'SSH_HOST_KEY_B64': demo.host_key_b64,
        'SSH_HOST_KEY_FINGERPRINT': demo.host_key_fingerprint,
        'MUX_SESSION': demo.workspace,
        'WORKSPACE_PATH': demo.directory,
        'PREVIEW_PORT': demo.preview_port,
        'REDACT_IDENTITIES': 'true',
        'DISABLE_NOTIFICATIONS': 'true',
    }
    return [f'--dart-define=STORE_SCREENSHOT_{name}={value}' for name, value in values.items()]


def flutter_command(
    target: ScreenshotTarget, device_id: str, env: dict[str, str], defines: list[str],
) -> list[str]:
    app = ['-t', 'tool/store_screenshot_app.dart', *defines]
    if target.platform == 'macos':
        env['FLUTTER_XCODE_PRODUCT_BUNDLE_IDENTIFIER'] = MAC_BUNDLE_ID
        return ['flutter', 'run', '--debug', '-d', device_id, *app]
    app = ['--flavor', 'production', *app]
    if target.platform == 'ios':
        return ['flutter', 'run', '--debug', '-d', device_id, *app]
    subprocess.run(
        ['flutter', 'build', 'apk', '--debug', '--no-pub', *app],
        cwd=ROOT, env=env, check=True,
    )
    apk = ROOT / 'build/app/outputs/flutter-apk/app-production-debug.apk'
    return [
        'flutter', 'run', '-d', device_id, '--no-pub',
        '--use-application-binary', str(apk),
    ]


def _run_capture_app(
    target: ScreenshotTarget, device_id: str, defines: list[str], missing: list[str],
) -> None:
    """Runs the app and captures each scene it announces, removing it from
    [missing]."""
    env = flutter_environment()
    process = subprocess.Popen(
        flutter_command(target, device_id, env, defines), cwd=ROOT, env=env,
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, text=True, bufsize=1, errors='replace',
    )
    assert process.stdout is not None
    marks: dict[int, str] = {}
    try:
        for raw_line in process.stdout:
            line = raw_line.strip()
            if MARKS_MARKER in line:
                part = json.loads(line.split(MARKS_MARKER, 1)[1])
                marks[part['part']] = part['data']
                continue
            print(line)
            if POSE_MARKER in line:
                _set_duo_pose(target, device_id, json.loads(line.split(POSE_MARKER, 1)[1]))
            elif READY_MARKER in line:
                ready = json.loads(line.split(READY_MARKER, 1)[1])
                scene = ready['scene']
                folder = CAPTURES / target.name
                folder.mkdir(parents=True, exist_ok=True)
                (folder / f'{scene}.json').write_bytes(take_marks(marks))
                capture = folder / f'{scene}.png'
                if target.platform == 'macos':
                    shutil.move(ready['picture'], capture)
                else:
                    _capture_screen(target, device_id, capture, pose=ready.get('pose'))
                missing.remove(scene)
            elif ERROR_MARKER in line:
                raise RuntimeError(
                    f'{target.name} failed in the app: {line.split(ERROR_MARKER, 1)[1]}',
                )
            elif DONE_MARKER in line:
                return
    finally:
        terminate_process(process, timeout=20)
    raise RuntimeError(f'{target.name} ended before its last scene')


def take_marks(parts: dict[int, str]) -> bytes:
    """The widget positions that arrived in numbered [parts], as JSON."""
    data = ''.join(parts[part] for part in sorted(parts))
    parts.clear()
    return gzip.decompress(base64.b64decode(data))


def terminate_process(process: subprocess.Popen, *, timeout: float) -> None:
    if process.poll() is not None:
        return
    process.send_signal(signal.SIGTERM)
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=timeout)


def _capture_screen(
    target: ScreenshotTarget, device_id: str, path: Path, *, pose: str | None,
) -> None:
    if target.platform == 'android':
        _assert_android_capture_foreground(device_id)
        with path.open('wb') as image:
            subprocess.run(
                [str(_adb_path()), '-s', device_id, 'exec-out', 'screencap', '-p'],
                check=True, stdout=image,
            )
        return
    display = []
    if target.name == 'ios_duo':
        if pose not in DUO_POSES:
            raise RuntimeError(f'{path.stem} has no known iPhone Duo pose: {pose}')
        display = [f'--display={DUO_POSES[pose].display}']
    subprocess.run(
        ['xcrun', 'simctl', 'io', device_id, 'screenshot', *display, str(path)],
        check=True,
    )
    if pose is not None:
        with Image.open(path) as image:
            if image.size != DUO_POSES[pose].size:
                raise RuntimeError(
                    f'The {path.stem} capture is {image.size}; '
                    f'{pose} should give {DUO_POSES[pose].size}',
                )


def render_pages(target: ScreenshotTarget, scenes: list[str]) -> None:
    """Sets the captures of [scenes] on their store pages."""
    pages = []
    for index, name in enumerate(SCENES, start=1):
        if name not in scenes:
            continue
        capture = CAPTURES / target.name / name
        if not capture.with_suffix('.png').is_file():
            raise RuntimeError(f'There is no {target.name} capture of {name} yet.')
        pages.append({
            **scene_copy(name, target.noun, target.name),
            'device': target.layout,
            'raw': str(capture),
            'size': target.size,
            'output': str(ROOT / target.pages[0].format(index=index)),
        })
    run_renderer(pages)
    for index, name in enumerate(SCENES, start=1):
        if name not in scenes:
            continue
        first, *copies = (ROOT / page.format(index=index) for page in target.pages)
        for copy in copies:
            copy.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(first, copy)
    print(f'Wrote {len(pages)} {target.name} pages')


def run_renderer(pages: list[dict]) -> None:
    """Draws pages with the Swift renderer."""
    for page in pages:
        Path(page['output']).parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile('w', suffix='.json') as jobs:
        json.dump({'fonts': str(FONTS), 'pages': pages}, jobs)
        jobs.flush()
        subprocess.run([str(compile_swift(*RENDERER)), jobs.name], check=True)


def compile_swift(*sources: Path) -> Path:
    """Compiles a program in Swift, unless it did not change since the last time."""
    folder = ROOT / 'build/store-screenshots'
    folder.mkdir(parents=True, exist_ok=True)
    program = folder / sources[0].stem
    if not program.exists() or program.stat().st_mtime < max(path.stat().st_mtime for path in sources):
        # Another device can be rendering at the same time.
        fresh = folder / f'{program.name}-{os.getpid()}'
        subprocess.run(
            ['xcrun', 'swiftc', '-parse-as-library', '-O', *map(str, sources), '-o', str(fresh)],
            check=True,
        )
        fresh.replace(program)
    return program


def write_feature_graphic() -> None:
    """Draws the banner above the Google Play listing: the pitch of the first
    page beside the app at its most tense."""
    pitch = scene_copy('chat', 'phone')
    pages = [
        {
            **scene_copy('approval', 'phone'),
            **{field: pitch[field] for field in ('headline', 'detail')},
            'device': 'feature',
            'raw': str(CAPTURES / 'android_phone/approval'),
            'size': (1024, 500),
            'output': str(ROOT / f'android/fastlane/metadata-{variant}/android/en-US/images/featureGraphic.png'),
        }
        for variant in ('production', 'private')
    ]
    run_renderer(pages)
    print('Wrote the Google Play feature graphics')


def _write_gallery() -> Path:
    """Puts the first three iPhone pages side by side for the README."""
    width, height, margin = 660, 1434, 24
    canvas = Image.new('RGBA', (width * 3 + margin * 2, height))
    pages = TARGETS['ios_phone'].pages[0]
    for column in range(3):
        with Image.open(ROOT / pages.format(index=column + 1)) as image:
            page = ImageOps.fit(image, (width, height), Image.Resampling.LANCZOS)
            canvas.paste(page, (column * (width + margin), 0))
    output = ROOT / 'build/store-screenshots/monkeyssh-agent-workspace.png'
    output.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(output, optimize=True)
    print(f'Wrote {output.relative_to(ROOT)}')
    return output


def _status_bar_time() -> str:
    """9:41 on a Friday: iPads show the date, and one headline names the day.

    simctl can drop the year and then takes the weekday from 2000, so this is a
    day in 2000.
    """
    return datetime(2000, 1, 14, 9, 41).astimezone().isoformat(timespec='milliseconds')


@contextmanager
def clean_status_bar(target: ScreenshotTarget, device_id: str):
    """Shows 9:41, a full battery and no notifications. Android goes dark as
    well, because its keyboard follows the system and the app is dark."""
    if target.platform == 'macos':
        yield
        return
    if target.platform == 'ios':
        status_bar = ['xcrun', 'simctl', 'status_bar', device_id]
        subprocess.run(
            [*status_bar, 'override', '--time', _status_bar_time(), '--dataNetwork', 'wifi',
             '--wifiMode', 'active', '--wifiBars', '3', '--cellularMode', 'active',
             '--cellularBars', '4', '--batteryState', 'charged', '--batteryLevel', '100'],
            check=True,
        )
        try:
            yield
        finally:
            subprocess.run([*status_bar, 'clear'], check=False)
        return

    shell = [str(_adb_path()), '-s', device_id, 'shell']

    def demo_mode(command: str, *extras: str) -> None:
        subprocess.run(
            [*shell, 'am', 'broadcast', '-a', 'com.android.systemui.demo',
             '-e', 'command', command, *extras],
            check=True, stdout=subprocess.DEVNULL,
        )

    night = [*shell, 'cmd', 'uimode', 'night']
    # Prints `Night mode: no`.
    original_night = subprocess.check_output(night, text=True).rsplit(':', 1)[-1].strip()
    subprocess.run([*night, 'yes'], check=True, stdout=subprocess.DEVNULL)
    subprocess.run([*shell, 'settings', 'put', 'global', 'sysui_demo_allowed', '1'], check=True)
    demo_mode('enter')
    demo_mode('clock', '-e', 'hhmm', '0941')
    demo_mode('battery', '-e', 'level', '100', '-e', 'plugged', 'false')
    demo_mode('network', '-e', 'wifi', 'show', '-e', 'level', '4', '-e', 'fully', 'true')
    demo_mode('notifications', '-e', 'visible', 'false')
    try:
        yield
    finally:
        demo_mode('exit')
        subprocess.run([*night, original_night], check=False, stdout=subprocess.DEVNULL)


def _assert_android_capture_foreground(device_id: str) -> None:
    activities = subprocess.check_output(
        [str(_adb_path()), '-s', device_id, 'shell', 'dumpsys', 'activity', 'activities'],
        text=True, timeout=10,
    )
    lines = activities.splitlines()
    resumed = [line for line in lines if 'topResumedActivity=' in line]
    if not resumed:
        resumed = [line for line in lines if 'mResumedActivity:' in line]
    if not resumed or not all('xyz.depollsoft.monkeyssh/' in line for line in resumed):
        raise RuntimeError(
            'Android capture lost the MonkeySSH foreground activity. '
            'Use a dedicated emulator selected with ANDROID_SERIAL.',
        )


def _duo_hingectl() -> Path | None:
    """Returns the hingectl that sets the Duo pose, or None to use Device Hub.

    STORE_SCREENSHOT_DUO_HINGECTL names another copy; set it empty to press
    Device Hub's buttons instead.
    """
    configured = os.environ.get('STORE_SCREENSHOT_DUO_HINGECTL')
    if configured == '':
        return None
    # Absolute, so a relative path runs that file rather than a PATH lookup.
    tool = Path(configured or DEFAULT_DUO_HINGECTL).expanduser().absolute()
    if tool.is_file():
        return tool
    if configured:
        raise RuntimeError(f'STORE_SCREENSHOT_DUO_HINGECTL names no file: {tool}')
    return None


def _run_hingectl(tool: Path, device_id: str, *args: str) -> None:
    result = subprocess.run(
        [str(tool), device_id, *args],
        capture_output=True, text=True, timeout=120, check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f'hingectl {" ".join(args)} failed: '
            f'{(result.stderr or result.stdout).strip()}',
        )
    print(f'hingectl set {" ".join(args)} on {device_id}')


def _ax_helper(request: dict[str, object]) -> object:
    helper = Path(
        os.environ.get('STORE_SCREENSHOT_AX_HELPER', DEFAULT_AX_HELPER),
    ).expanduser()
    if not helper.is_file():
        raise RuntimeError(
            f'iPhone Duo captures need hingectl at {DEFAULT_DUO_HINGECTL} '
            '(from the iphone-duo-simulator skill; set '
            'STORE_SCREENSHOT_DUO_HINGECTL) or the Device Hub helper at '
            f'{helper} (set STORE_SCREENSHOT_AX_HELPER).',
        )
    result = subprocess.run(
        [sys.executable, str(helper), json.dumps(request)],
        capture_output=True, text=True, timeout=180, check=False,
    )
    output = result.stdout.strip()
    if result.returncode != 0 or output.startswith('ERROR'):
        raise RuntimeError(
            f'Device Hub helper failed on {request.get("cmd")}: '
            f'{output or result.stderr.strip()}',
        )
    return json.loads(output)


def _device_hub_windows(name: str) -> tuple[list[dict], list[dict]]:
    """Returns every Device Hub window and those showing simulator `name`."""
    apps = _ax_helper({'cmd': 'apps'})
    device_hub = apps.get('devicehub', {}) if isinstance(apps, dict) else {}
    windows = device_hub.get('windows', [])
    # Device Hub titles a device window "iPhone Duo – iOS 27.1".
    showing = [
        window for window in windows
        if window.get('frame') and (
            window.get('title') == name
            or str(window.get('title', '')).startswith(f'{name} – ')
        )
    ]
    return windows, showing


def _device_hub_window(name: str, *, alone: bool = False) -> list[float]:
    """Returns the frame of the Device Hub window showing simulator `name`.

    With `alone`, also fails when another Device Hub window overlaps it.
    """
    windows, showing = _device_hub_windows(name)
    if len(showing) != 1:
        titles = [window.get('title') for window in windows]
        raise RuntimeError(
            f'Open one Device Hub window for the {name!r} simulator; '
            f'Device Hub shows {titles}.',
        )
    frame = showing[0]['frame']
    left, top, width, height = frame
    for window in windows:
        other = window.get('frame')
        if not alone or window is showing[0] or not other:
            continue
        if (other[0] < left + width and left < other[0] + other[2]
                and other[1] < top + height and top < other[1] + other[3]):
            raise RuntimeError(
                f'Device Hub window {window.get("title")!r} overlaps the {name!r} '
                'window; move or close it so its buttons are not pressed instead.',
            )
    return frame


def _show_in_device_hub(name: str, device_id: str) -> None:
    """Selects the simulator in Device Hub's sidebar unless a window shows it."""
    if not _device_hub_windows(name)[1]:
        _ax_helper({
            'cmd': 'click', 'app': 'devicehub',
            'match': {
                'role': 'AXStaticText', 'value': name,
                'id': f'TableRow.Device.{device_id}',
            },
        })
        deadline = time.monotonic() + 10
        while not _device_hub_windows(name)[1] and time.monotonic() < deadline:
            time.sleep(0.5)
    _device_hub_window(name)


def _press_device_hub_button(device_name: str, description: str) -> None:
    # Buttons in every Device Hub window match, so pick the one inside the
    # capture simulator's window, which no other window may overlap.
    left, top, width, height = _device_hub_window(device_name, alone=True)
    match = {'role': 'AXButton', 'desc': description}
    buttons = _ax_helper({'cmd': 'find', 'app': 'devicehub', 'match': match})
    for index, button in enumerate(buttons):
        frame = button.get('frame')
        if not frame:
            continue
        center_x = frame[0] + frame[2] / 2
        center_y = frame[1] + frame[3] / 2
        if left <= center_x <= left + width and top <= center_y <= top + height:
            _ax_helper({
                'cmd': 'press', 'app': 'devicehub', 'match': {**match, 'index': index},
            })
            print(f'Pressed {description} in Device Hub for {device_name}')
            return
    raise RuntimeError(f'Device Hub has no {description!r} button for {device_name!r}')


_duo_orientation = DUO_ROTATION[0]


def _set_duo_pose(
    target: ScreenshotTarget, device_id: str, request: dict[str, object],
) -> None:
    global _duo_orientation
    if target.name != 'ios_duo':
        raise RuntimeError(f'{target.name} asked for an iPhone Duo pose')
    hingectl = _duo_hingectl()
    name = _ios_simulator_name(target)
    if request.get('rotate'):
        if hingectl is None:
            _press_device_hub_button(name, 'Rotate Right')
            return
        # hingectl sets an orientation; Rotate Right steps to the next one.
        _duo_orientation = DUO_ROTATION[
            (DUO_ROTATION.index(_duo_orientation) + 1) % len(DUO_ROTATION)
        ]
        _run_hingectl(hingectl, device_id, '--orientation', _duo_orientation)
        return
    pose = request.get('pose')
    if pose not in DUO_POSES:
        raise RuntimeError(f'Unknown iPhone Duo pose: {pose}')
    if hingectl is None:
        _press_device_hub_button(name, DUO_POSES[pose].hinge)
        return
    # Like Device Hub's presets, hingectl's turn the device upright first.
    _run_hingectl(hingectl, device_id, DUO_POSES[pose].preset)
    _duo_orientation = DUO_ROTATION[0]


def _check_duo_environment() -> None:
    """Fails before any capture when nothing can move the Duo hinge."""
    # Older SDKs compile out the fold reader, so no hinge pose would arrive.
    sdk = subprocess.check_output(
        ['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-version'], text=True,
    ).strip()
    if tuple(int(part) for part in sdk.split('.')[:2]) < (27, 1):
        raise RuntimeError(
            f'iPhone Duo captures need the iOS 27.1 SDK; the selected Xcode has '
            f'{sdk}. Set DEVELOPER_DIR to Xcode 27.1 or later.',
        )
    hingectl = _duo_hingectl()
    if hingectl is None:
        trusted = _ax_helper({'cmd': 'trusted'})
        if not (isinstance(trusted, dict) and trusted.get('trusted')):
            raise RuntimeError(
                'The Device Hub helper lacks the Accessibility permission.',
            )
    name = _ios_simulator_name(TARGETS['ios_duo'])
    # The capture finds its simulator by name, as Device Hub's windows show it.
    if len(_ios_simulator_udids(name)) > 1:
        raise RuntimeError(
            f'Several iOS simulators are named {name!r}; rename the extras or set '
            'STORE_SCREENSHOT_IOS_DUO_SIMULATOR to a unique name.',
        )
    device_id = _boot_ios_simulator(name)
    if hingectl is not None:
        print(f'hingectl at {hingectl} sets the hinge of {name} ({device_id}).')
        return
    _show_in_device_hub(name, device_id)
    print(f'Device Hub shows {name} ({device_id}) and can set its hinge.')


def prepare_device(target: ScreenshotTarget) -> str:
    """Returns a ready device id: a freshly reset simulator or the emulator."""
    if target.platform == 'macos':
        return 'macos'
    if target.platform != 'ios':
        return _android_device_id()
    device_id = _boot_ios_simulator(_ios_simulator_name(target))
    _reset_ios_app_state(device_id)
    return device_id


def _ios_simulator_udids(name: str) -> list[str]:
    devices = json.loads(
        subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'available', '--json'])
    )
    matching = [
        device
        for runtime, runtime_devices in devices['devices'].items()
        if runtime.startswith('com.apple.CoreSimulator.SimRuntime.iOS-')
        for device in runtime_devices
        if device['name'] == name
    ]
    matching.sort(key=lambda device: device.get('state') != 'Booted')
    return [device['udid'] for device in matching]


def _boot_ios_simulator(name: str) -> str:
    device_ids = _ios_simulator_udids(name)
    if not device_ids:
        raise RuntimeError(f'Unable to find available iOS simulator named {name!r}')
    last_error: subprocess.CalledProcessError | None = None
    for device_id in device_ids:
        subprocess.run(['xcrun', 'simctl', 'boot', device_id], check=False)
        try:
            subprocess.run(
                ['xcrun', 'simctl', 'bootstatus', device_id, '-b'],
                check=True,
            )
            return device_id
        except subprocess.CalledProcessError as error:
            last_error = error
    assert last_error is not None
    raise last_error


def _ios_simulator_name(target: ScreenshotTarget) -> str:
    override_name = os.environ.get(
        f'STORE_SCREENSHOT_{target.name.upper()}_SIMULATOR',
    )
    return override_name or target.simulator_name or ''


def _reset_ios_app_state(device_id: str) -> None:
    for bundle_id in IOS_BUNDLE_IDS:
        subprocess.run(
            ['xcrun', 'simctl', 'terminate', device_id, bundle_id],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        subprocess.run(
            ['xcrun', 'simctl', 'uninstall', device_id, bundle_id],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )


def _android_device_id() -> str:
    override = os.environ.get('ANDROID_SERIAL') or os.environ.get(
        'STORE_SCREENSHOT_ANDROID_SERIAL',
    )
    adb = _adb_path()
    result = subprocess.check_output([str(adb), 'devices'], text=True)
    devices = [
        parts[0]
        for line in result.splitlines()[1:]
        if len(parts := line.split()) >= 2 and parts[1] == 'device'
    ]
    if override:
        if override not in devices:
            raise RuntimeError(
                f'Configured Android device {override!r} is not connected.',
            )
        return override
    # Prefer emulators for deterministic store resolutions over physical phones.
    for device_id in devices:
        if device_id.startswith('emulator-'):
            return device_id
    if devices:
        return devices[0]
    raise RuntimeError('No running Android device or emulator found')


@contextmanager
def display_override(target: ScreenshotTarget, device_id: str):
    """Gives the device the target's screen or text size while it captures."""
    if target.platform == 'macos':
        yield
        return
    if target.platform == 'ios':
        if target.ios_text_size is None:
            yield
            return
        text_size = ['xcrun', 'simctl', 'ui', device_id, 'content_size']
        original = subprocess.check_output(text_size, text=True).strip()
        subprocess.run([*text_size, target.ios_text_size], check=True)
        try:
            yield
        finally:
            subprocess.run([*text_size, original], check=False)
        return

    adb_command = [str(_adb_path()), '-s', device_id, 'shell', 'wm']
    originals = {}
    for setting in ('size', 'density'):
        output = subprocess.check_output([*adb_command, setting], text=True)
        marker = f'Override {setting}:'
        originals[setting] = (
            output.split(marker, 1)[1].splitlines()[0].strip()
            if marker in output else 'reset'
        )

    try:
        for setting, value in (
            ('size', target.android_size), ('density', target.android_density),
        ):
            subprocess.run([*adb_command, setting, value or 'reset'], check=True)
        yield
    finally:
        failed = sys.exc_info()[0] is not None
        restore_error = None
        for setting, value in originals.items():
            try:
                subprocess.run([*adb_command, setting, value], check=True)
            except Exception as error:
                print(f'Warning: could not restore Android {setting}', file=sys.stderr)
                if restore_error is None:
                    restore_error = error
        if restore_error is not None and not failed:
            raise restore_error


def _adb_path() -> Path:
    global ADB
    if ADB is not None:
        return ADB

    candidates: list[Path] = []
    for env_var in ('ANDROID_HOME', 'ANDROID_SDK_ROOT'):
        sdk_root = os.environ.get(env_var)
        if sdk_root:
            candidates.append(Path(sdk_root) / 'platform-tools' / 'adb')
    if found_adb := shutil.which('adb'):
        candidates.append(Path(found_adb))
    candidates.append(
        Path.home() / 'Library' / 'Android' / 'sdk' / 'platform-tools' / 'adb',
    )

    for candidate in candidates:
        if candidate.exists():
            ADB = candidate
            return candidate
    raise RuntimeError(
        'adb not found. Set ANDROID_HOME or ANDROID_SDK_ROOT, or put adb on PATH.',
    )


def _java_home_17() -> str | None:
    java_home = shutil.which('/usr/libexec/java_home')
    if java_home is None:
        return None
    result = subprocess.run(
        [java_home, '-v', '17'],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    )
    return result.stdout.strip() or None


def _prefer_stable_xcode() -> None:
    # An explicit DEVELOPER_DIR wins over the stable Xcode.
    if os.environ.get('DEVELOPER_DIR'):
        return
    developer_dir = Path('/Applications/Xcode.app/Contents/Developer')
    if developer_dir.exists():
        os.environ['DEVELOPER_DIR'] = str(developer_dir)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(f'error: {error}', file=sys.stderr)
        raise
