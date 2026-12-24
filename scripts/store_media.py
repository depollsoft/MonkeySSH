"""Scene copy and probes shared by the store media scripts."""

from __future__ import annotations

import getpass
import json
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

# The store pages in order, by scene name. The capture app has the same scenes in
# the same order.
SCENES: dict[str, dict] = {
    scene['name']: scene
    for scene in json.loads((ROOT / 'store/scenes.json').read_text())
}


_IOS_SCREENSHOTS = 'ios/fastlane/screenshots/en-US'


def _android_pages(folder: str) -> tuple[str, ...]:
    # Both listings show the same pages.
    return tuple(
        f'android/fastlane/metadata-{variant}/android/en-US/images/{folder}/{{index}}.png'
        for variant in ('production', 'private')
    )


# The scenes of the store videos, in the order _runVideoDemoScenes in
# tool/store_screenshot_app.dart announces them. Each has its length in beats of
# the music, and the beat on which its last tap lands, or its notes if nothing is
# tapped. Lengths are whole bars of four beats, so scenes change on a downbeat.
VIDEO_SCENES = {
    'chat': (12, 6),
    'handoff': (8, 6),
    'windows': (8, 6.5),
    'approval': (12, 8),
    'terminal': (12, 8),
    'preview': (8, 3),
}
# Seconds. The first scene lasts past second 5, whose frame the App Store shows
# before a preview plays.
BEAT = 60 / 126
# The last page of the videos that run where nobody knows the app yet.
SIGN_OFF = {
    'scene': 'sign-off', 'ground': 'teal', 'eyes': ['>', '_'], 'pro': False,
    'headline': 'MonkeySSH', 'detail': 'Your agents are waiting.',
}

# The size the store asks for on each device, and where the pages go. {index}
# counts the scenes from 1.
STORE_PAGES: dict[str, tuple[tuple[int, int], tuple[str, ...]]] = {
    'ios_phone': ((1320, 2868), (f'{_IOS_SCREENSHOTS}/{{index:02d}}_iphone_6_9.png',)),
    'ios_ipad': ((2064, 2752), (f'{_IOS_SCREENSHOTS}/{{index:02d}}_ipad_13.png',)),
    'ios_duo': ((2853, 2007), (f'{_IOS_SCREENSHOTS}/{{index:02d}}_iphone_duo.png',)),
    'android_phone': ((1440, 2560), _android_pages('phoneScreenshots')),
    'android_7_tablet': ((1200, 1920), _android_pages('sevenInchScreenshots')),
    'android_10_tablet': ((1600, 2560), _android_pages('tenInchScreenshots')),
    'mac': ((2880, 1800), ('macos/fastlane/screenshots/en-US/{index:02d}_mac.png',)),
}

# What must not be in anything a store shows.
PRIVATE_CONTENT = {
    'a home directory': re.compile(r'/Users/(?!Shared(?![\w-]))\w|/home/\w|/private/var/folders', re.IGNORECASE),
    'an API key': re.compile(r'ANTHROPIC_API_KEY|OPENAI_API_KEY|sk-ant-', re.IGNORECASE),
    'an account name': re.compile(
        rf'\b(?:depoll|{re.escape(getpass.getuser())})@|Account\s+(?:settings|details|email|plan|billing)',
        re.IGNORECASE,
    ),
    'a notification prompt': re.compile(
        r'Would Like to Send You Notifications|Notifications may include', re.IGNORECASE,
    ),
    'a system error': re.compile(
        r"isn[’']t responding|not responding|Close app", re.IGNORECASE,
    ),
}


def reject_private_content(source: str, text: str) -> None:
    for description, pattern in PRIVATE_CONTENT.items():
        if pattern.search(text):
            raise ValueError(f'{source} appears to show {description}. Capture it again.')


def compact(text: str) -> str:
    """Letters and digits only, because OCR is unreliable about the rest."""
    return re.sub(r'[^a-z0-9]+', '', text.casefold())


def scene_on(name: str, device: str) -> dict:
    """A scene as one of [STORE_PAGES] has it: some say things differently there."""
    scene = SCENES[name]
    return {**scene, **scene.get(device, {})}


def scene_copy(name: str, noun: str, device: str = '') -> dict:
    """What the renderer needs to know about a scene, for a device called [noun]."""
    scene = scene_on(name, device)
    return {
        'scene': name,
        **{field: scene[field] for field in ('ground', 'eyes')},
        'pro': scene.get('pro', False),
        **{field: scene[field].replace('{device}', noun) for field in ('headline', 'detail')},
    }


def _ocr_texts(paths: list[Path]) -> dict[Path, str]:
    swift_source = r'''
import Foundation
import Vision
import AppKit

let listPath = CommandLine.arguments[1]
let contents = try String(contentsOfFile: listPath, encoding: .utf8)
let urls = contents.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
request.recognitionLanguages = ["en-US"]

for url in urls {
    guard let image = NSImage(contentsOf: url),
          let tiff = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: tiff),
          let cgImage = bitmap.cgImage else {
        print("FILE\t\(url.path)\tERROR\tCould not load image")
        continue
    }
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    // Keep raw recognition for paths, keys, and CLI names. A second pass
    // resolves ordinary UI words such as "Add Host" misread as "Ada Host".
    var passes: [String] = []
    for correction in [false, true] {
        request.usesLanguageCorrection = correction
        try handler.perform([request])
        passes.append((request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " "))
    }
    let text = passes.joined(separator: " ")
        .replacingOccurrences(of: "\n", with: " ")
    print("FILE\t\(url.path)")
    print(text)
    print("END_FILE")
}
'''
    with tempfile.NamedTemporaryFile('w', suffix='.swift') as script:
        with tempfile.NamedTemporaryFile('w') as file_list:
            script.write(swift_source)
            script.flush()
            file_list.write('\n'.join(str(path) for path in paths))
            file_list.flush()
            result = subprocess.run(
                ['swift', script.name, file_list.name],
                stdout=subprocess.PIPE,
                text=True,
                check=True,
            )

    for line in result.stdout.splitlines():
        if line.startswith('FILE\t') and '\tERROR\t' in line:
            path, error = line[5:].split('\tERROR\t', 1)
            raise ValueError(f'OCR failed for {path}: {error}')
    texts: dict[Path, str] = {}
    for block in result.stdout.split('END_FILE')[:-1]:
        lines = [line for line in block.strip().splitlines() if line]
        if not lines or not lines[0].startswith('FILE\t'):
            continue
        path = Path(lines[0].split('\t', 1)[1])
        texts[path] = ' '.join(lines[1:])
    missing = [str(path) for path in paths if path not in texts]
    if missing:
        raise ValueError(f'OCR did not return text for {", ".join(missing)}.')
    return texts


def float_or_none(value: object) -> float | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, (float, int)):
        return float(value)
    if isinstance(value, str):
        try:
            return float(value)
        except ValueError:
            return None
    return None


def display_path(path: Path | str) -> str:
    if isinstance(path, str):
        return path
    try:
        return str(path.relative_to(ROOT))
    except ValueError:
        return str(path)
