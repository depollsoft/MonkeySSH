#!/usr/bin/env python3

from __future__ import annotations

import argparse
import hashlib
import platform
import re
import shutil
from pathlib import Path

import store_media

from PIL import Image, ImageChops

ROOT = store_media.ROOT
# OCR markers each scene must show, in the app's scene order.
SCENE_MARKERS = {
    1: ['Copilot'],
    2: ['Hosts', 'Add Host'],
    3: ['Snippets'],
    4: ['Workspace'],
    5: ['AGENTS.md'],
    6: ['Claude Code'],
    7: ['Message the agent', 'reconnect'],
    8: ['Agent Management', 'PRO', 'Copilot CLI', 'Claude Code'],
}
SCREENSHOT_COUNT = len(SCENE_MARKERS)
IOS_SCREENSHOTS = {
    ROOT / 'ios/fastlane/screenshots/en-US': {
        'iphone_6_9': (1320, 2868),
        'ipad_13': (2064, 2752),
    },
}
# iPhone Duo screenshots in product page order: scene, size, OCR markers.
# Outer display shots are 1398x2034; inner display shots are 2853x2007 held
# wide or 2007x2853 upright. Must match _duoScenes in
# tool/store_screenshot_app.dart.
DUO_SCREENSHOTS = (
    ('duo_book_terminal', (2853, 2007), ['Claude Code', 'Copilot CLI']),
    # The outer display cuts the Copilot window's name short ("Mobile Copil…").
    ('duo_closed_terminal', (1398, 2034), ['Mobile Copil']),
    ('duo_propped_terminal', (2007, 2853), ['Claude Code', 'Workspace']),
    # With a vertical bar, Add Host is a + key in the bar, so check a host.
    ('duo_book_home', (2853, 2007), ['Hosts', 'Build runner', 'Connections']),
    ('duo_open_native', (2853, 2007), ['Message the agent', 'reconnect']),
    ('duo_closed_windows', (1398, 2034), ['Workspace']),
    ('duo_closed_hosts', (1398, 2034), ['Hosts', 'Build runner']),
    (
        'duo_closed_agent_management',
        (1398, 2034),
        ['Agent Management', 'PRO', 'Copilot CLI', 'Claude Code'],
    ),
)
# Duo scenes that list MonkeyMux windows; together they must show every agent.
DUO_WINDOW_SCENES = {'duo_book_terminal', 'duo_propped_terminal', 'duo_closed_windows'}
ANDROID_SCREENSHOTS = {
    'phoneScreenshots': (1440, 2560),
    'sevenInchScreenshots': (1200, 1920),
    'tenInchScreenshots': (1600, 2560),
}
BAD_OCR_PATTERNS = {
    'placeholder agent pane': re.compile(r'agent session ready|CLI \(demo\)', re.IGNORECASE),
    'splash screen': re.compile(r'MonkeySSH\s*[βB]\s+SSH Terminal', re.IGNORECASE),
    'old prompt transcript': re.compile(
        r'Next two checks|release[- ]readiness|64 concise|sign[- ]off',
        re.IGNORECASE,
    ),
    'old AGENTS text scene': re.compile(
        r'Do not show emails|store-demo agents %|shared agent instructions',
        re.IGNORECASE,
    ),
    'notification prompt': re.compile(
        r'Would Like to Send You Notifications|Notifications may include',
        re.IGNORECASE,
    ),
    'private local path': re.compile(r'/Users/depoll|/private/var/folders', re.IGNORECASE),
    'private local username': re.compile(r'\bdepoll@', re.IGNORECASE),
    'Copilot admin model override notice': re.compile(
        r'administrator-managed setting replaced model',
        re.IGNORECASE,
    ),
    'Copilot connector failure': re.compile(
        r'MCP servers?[^\n]{0,35}\b\d+\s+failed\b|Connected Connectors could not be loaded',
        re.IGNORECASE,
    ),
    'disabled streamer mode': re.compile(r'Streamer mode disabled', re.IGNORECASE),
    'enabled streamer mode': re.compile(r'Streamer mode enabled', re.IGNORECASE),
    'visible API key': re.compile(r'ANTHROPIC_API_KEY|sk-ant-', re.IGNORECASE),
    'Claude account banner': re.compile(
        r'Account\s+(?:settings|details|email|plan|billing)',
        re.IGNORECASE,
    ),
    'Claude plan-mode footer': re.compile(r'plan mode on', re.IGNORECASE),
    'Claude unavailable model notice': re.compile(
        # A usage label such as "Fable 100% remaining" is not a model notice.
        r'Fable\s+\d+(?!\d|\s*%)|currently unavailable|fable-mythos-access',
        re.IGNORECASE,
    ),
    'Claude setup warning': re.compile(
        r'setup issue|run claude install|claude command at',
        re.IGNORECASE,
    ),
}


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description='Validate generated store screenshot counts and dimensions.',
    )
    parser.add_argument(
        'platform',
        choices=['ios', 'android', 'both'],
        nargs='?',
        default='both',
        help='Which store screenshot set to validate. ios includes the iPhone Duo set.',
    )
    return parser.parse_args()


def _image_size(path: Path) -> tuple[int, int]:
    if not path.exists():
        raise FileNotFoundError(f'Missing screenshot: {path}')

    with Image.open(path) as image:
        return image.size


def _validate_file(path: Path, expected_size: tuple[int, int]) -> None:
    actual_size = _image_size(path)
    if actual_size != expected_size:
        raise ValueError(
            f'{path.relative_to(ROOT)} is {actual_size[0]}x{actual_size[1]}; '
            f'expected {expected_size[0]}x{expected_size[1]}',
        )
    if path.stat().st_size < 10_000:
        raise ValueError(
            f'{path.relative_to(ROOT)} is unexpectedly small; '
            'regenerate real app screenshots before syncing metadata',
        )

    print(
        f'Validated {path.relative_to(ROOT)} '
        f'({actual_size[0]}x{actual_size[1]})',
    )


# The demo image border, (64, 196, 255), is hue 198 degrees. Accept 188-208
# degrees (iOS link blue is 211, ANSI cyan 180), saturation from 0.45 and
# brightness from 0.75, in PIL's 0-255 HSV units.
FRAME_HUE_RANGE = (round(188 / 360 * 255), round(208 / 360 * 255))
FRAME_MIN_SATURATION = round(0.45 * 255)
FRAME_MIN_VALUE = round(0.75 * 255)


def _validate_copilot_image_frame(path: Path) -> None:
    """Reject accidental slivers while allowing one intentionally cropped edge."""
    with Image.open(path) as image:
        rgb = image.convert('RGB')
        width, height = rgb.size
        # The harness frames the demo image with a (64, 196, 255) border. The
        # app scales the image to its cell box, which blends that thin border
        # with the dark frame and light screenshot beside it: the hue stays,
        # saturation and brightness drop. So match the border's hue band with
        # floors on both, not one exact colour. PIL's HSV bands run 0-255.
        hue, saturation, value = rgb.convert('HSV').split()
        bands = [
            band.point([255 if low <= level <= high else 0 for level in range(256)])
            for band, (low, high) in zip(
                (hue, saturation, value),
                (FRAME_HUE_RANGE, (FRAME_MIN_SATURATION, 255), (FRAME_MIN_VALUE, 255)),
            )
        ]
        mask = ImageChops.multiply(ImageChops.multiply(bands[0], bands[1]), bands[2])

        horizontal_rows = [
            y
            for y in range(height)
            if mask.crop((0, y, width, y + 1)).histogram()[255] >= width * 0.2
        ]
        vertical_columns = [
            x
            for x in range(width)
            if mask.crop((x, 0, x + 1, height)).histogram()[255] >= height * 0.1
        ]

    def group_count(values: list[int]) -> int:
        if not values:
            return 0
        return 1 + sum(
            values[index] != values[index - 1] + 1
            for index in range(1, len(values))
        )

    horizontal_edges = group_count(horizontal_rows)
    vertical_edges = group_count(vertical_columns)
    visible_edges = horizontal_edges + vertical_edges
    if horizontal_edges == 0 or vertical_edges == 0 or visible_edges < 3:
        raise ValueError(
            f'{path.relative_to(ROOT)} shows only a sliver of the inline '
            f'Copilot image (horizontal edges: {horizontal_edges}, vertical '
            f'edges: {vertical_edges}); regenerate with enough app content '
            'visible to look intentional',
        )


def _ocr_texts(paths: list[Path]) -> dict[Path, str]:
    if platform.system() != 'Darwin' or shutil.which('swift') is None:
        raise RuntimeError(
            'OCR screenshot validation requires macOS with Swift/Vision. '
            'Run this validator on a macOS runner before syncing metadata.',
        )

    return store_media._ocr_texts(paths)


def _reject_bad_ocr_content(texts: dict[Path, str]) -> None:
    for path, text in texts.items():
        for label, pattern in BAD_OCR_PATTERNS.items():
            if pattern.search(text):
                raise ValueError(
                    f'{path.relative_to(ROOT)} appears to contain {label}; '
                    'regenerate store-quality screenshots before syncing metadata',
                )


def _validate_ocr_content(paths: list[Path]) -> None:
    texts = _ocr_texts(paths)
    _reject_bad_ocr_content(texts)

    monkeymux_texts: dict[str, list[tuple[Path, str]]] = {}
    for path, text in texts.items():
        # iOS names start with "01_", Android names are "1.png".
        scene = int(re.match(r'\d+', path.name).group())
        _require_ocr_markers(path, text, SCENE_MARKERS[scene])
        if scene == 1:
            _validate_copilot_scene(path, text)
        elif scene == 4:
            monkeymux_texts.setdefault(_monkeymux_scene_group(path), []).append(
                (path, text),
            )
        elif scene == 7:
            _validate_native_copilot_scene(path, text)

    for grouped_texts in monkeymux_texts.values():
        paths_description = ', '.join(
            str(path.relative_to(ROOT)) for path, _ in grouped_texts
        )
        store_media.require_agent_family(
            ' '.join(text for _, text in grouped_texts), paths_description,
        )


def _validate_native_copilot_scene(path: Path, text: str) -> None:
    """Require a visible assistant reply between the prompt and composer."""
    lower = text.casefold()
    end = lower.find('message the agent')
    prefix = text if end == -1 else text[:end]
    prefix_lower = prefix.casefold()

    start = prefix_lower.find('load skills')
    if start != -1:
        start += len('load skills')
    else:
        sticky = prefix_lower.find('review this reconnect plan')
        if sticky != -1:
            ellipsis = prefix_lower.find('...', sticky)
            if ellipsis != -1:
                start = ellipsis + 3
            else:
                start = sticky + len('review this reconnect plan')
        else:
            start = 0

    reply_slice = prefix[start:]
    # Strip the context-usage footer (e.g. "32.5k / 200k context 16%") so a
    # blank reply with only the prompt and usage bar fails.
    reply_body = re.sub(
        r'\d+(?:\.\d+)?[km]?\s*/\s*\d+(?:\.\d+)?[km]?\s*context\b[^a-zA-Z]*?(?:\b\d{1,3}%\b)?',
        '',
        reply_slice,
        flags=re.IGNORECASE,
    )
    reply_body = re.sub(r'[^a-zA-Z0-9]+', '', reply_body)
    if len(reply_body) < 80:
        raise ValueError(
            f'{store_media.display_path(path)} shows the native Copilot prompt '
            'without a visible assistant reply; regenerate with a model that '
            'renders a full response',
        )


def _validate_copilot_scene(path: Path, text: str) -> None:
    _validate_copilot_image_frame(path)
    # Require labels unique to the embedded light-mode hosts screenshot
    # (not words that also appear in the submitted Copilot prompt).
    _require_ocr_markers(
        path,
        text,
        ['Add Host', 'Build runner'],
        require_any=True,
    )


def _validate_duo_ocr_content(paths: dict[str, Path]) -> None:
    texts = _ocr_texts(list(paths.values()))
    _reject_bad_ocr_content(texts)
    for scene, _, markers in DUO_SCREENSHOTS:
        path = paths[scene]
        _require_ocr_markers(path, texts[path], markers)
    _validate_copilot_scene(
        paths['duo_closed_terminal'], texts[paths['duo_closed_terminal']],
    )
    _validate_native_copilot_scene(
        paths['duo_open_native'], texts[paths['duo_open_native']],
    )
    window_paths = [paths[scene] for scene in sorted(DUO_WINDOW_SCENES)]
    store_media.require_agent_family(
        ' '.join(texts[path] for path in window_paths),
        ', '.join(str(path.relative_to(ROOT)) for path in window_paths),
    )


def _monkeymux_scene_group(path: Path) -> str:
    relative_parts = path.relative_to(ROOT).parts
    if relative_parts[:3] == ('ios', 'fastlane', 'screenshots'):
        return '/'.join(relative_parts[:4])
    if relative_parts[:2] == ('android', 'fastlane'):
        return '/'.join(relative_parts[:5])
    return str(path.parent.relative_to(ROOT))


def _require_ocr_markers(
    path: Path | str,
    text: str,
    markers: list[str],
    *,
    require_any: bool = False,
) -> None:
    normalized_text = text.casefold()
    compacted_text = _compact_ocr_text(text)
    matched = [
        marker
        for marker in markers
        if _text_contains_marker(marker, normalized_text, compacted_text)
    ]
    if require_any:
        if matched:
            return
        raise ValueError(
            f'{store_media.display_path(path)} is missing expected store screenshot '
            f'content (any of: {", ".join(markers)})',
        )
    missing = [marker for marker in markers if marker not in matched]
    if missing:
        raise ValueError(
            f'{store_media.display_path(path)} is missing expected store screenshot '
            f'content: {", ".join(missing)}',
        )


def _text_contains_marker(
    marker: str,
    normalized_text: str,
    compacted_text: str,
) -> bool:
    if marker == 'PRO':
        # A substring match would accept "prompt", "progress" or "provider"
        # even when the store-only badge was accidentally omitted.
        return re.search(r'\bpro\b', normalized_text) is not None
    return (
        marker.casefold() in normalized_text
        or _compact_ocr_text(marker) in compacted_text
    )


def _compact_ocr_text(text: str) -> str:
    return re.sub(r'[^a-z0-9]+', '', text.casefold())


def _validate_ios() -> None:
    paths = []
    for locale_dir, devices in IOS_SCREENSHOTS.items():
        for index in range(1, SCREENSHOT_COUNT + 1):
            for device_name, expected_size in devices.items():
                path = locale_dir / f'{index:02d}_{device_name}.png'
                _validate_file(path, expected_size)
                paths.append(path)
    _validate_ocr_content(paths)

    duo_paths = {}
    for index, (scene, expected_size, _) in enumerate(DUO_SCREENSHOTS, start=1):
        path = ROOT / f'ios/fastlane/screenshots/en-US/{index:02d}_iphone_duo.png'
        _validate_file(path, expected_size)
        duo_paths[scene] = path
    _validate_duo_ocr_content(duo_paths)


def _validate_android() -> None:
    paths = []
    for variant in ('production', 'private'):
        images_dir = ROOT / f'android/fastlane/metadata-{variant}/android/en-US/images'
        for screenshot_dir, expected_size in ANDROID_SCREENSHOTS.items():
            for index in range(1, SCREENSHOT_COUNT + 1):
                path = images_dir / screenshot_dir / f'{index}.png'
                _validate_file(path, expected_size)
                paths.append(path)
    # The harness writes each capture to both listings; OCR each image once.
    _validate_ocr_content(_unique_by_content(paths))


def _unique_by_content(paths: list[Path]) -> list[Path]:
    unique: dict[str, Path] = {}
    for path in paths:
        unique.setdefault(hashlib.sha256(path.read_bytes()).hexdigest(), path)
    return list(unique.values())


def main() -> None:
    args = _parse_args()
    if args.platform in ('ios', 'both'):
        _validate_ios()
    if args.platform in ('android', 'both'):
        _validate_android()


if __name__ == '__main__':
    main()
