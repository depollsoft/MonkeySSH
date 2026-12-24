#!/usr/bin/env python3
"""Checks the store screenshots before they are published or synced."""

from __future__ import annotations

import argparse
import hashlib
import operator
import platform
import shutil
from pathlib import Path

from PIL import Image

import store_media
from store_media import ROOT, SCENES, STORE_PAGES, compact, display_path


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        'platform', choices=['ios', 'android', 'mac', 'both'], nargs='?', default='both',
        help='Which screenshots to check. ios includes the iPhone Duo, both the Mac.',
    )
    wanted = parser.parse_args().platform
    pages: dict[Path, dict] = {}
    for device, (size, patterns) in STORE_PAGES.items():
        if wanted != 'both' and not device.startswith(wanted):
            continue
        for index, scene in enumerate(SCENES, start=1):
            for pattern in patterns:
                path = ROOT / pattern.format(index=index)
                validate_file(path, size)
                pages[path] = store_media.scene_on(scene, device)
    validate_content(unique_pages(pages))


def validate_file(path: Path, expected: tuple[int, int]) -> None:
    if not path.exists():
        raise FileNotFoundError(f'Missing screenshot: {path}')
    with Image.open(path) as image:
        size, mode = image.size, image.mode
    if size != expected:
        raise ValueError(
            f'{display_path(path)} is {size[0]}x{size[1]}; expected {expected[0]}x{expected[1]}',
        )
    if mode != 'RGB':
        raise ValueError(f'{display_path(path)} has an alpha channel, which the stores refuse')
    print(f'Validated {display_path(path)} ({size[0]}x{size[1]})')


def unique_pages(pages: dict[Path, dict]) -> dict[Path, dict]:
    """Drops copies of a scene: both Google Play listings show the same pages.
    A copy in the place of another scene stays, and fails."""
    unique: dict[tuple[str, str], Path] = {}
    for path, scene in pages.items():
        unique.setdefault((scene['name'], hashlib.sha256(path.read_bytes()).hexdigest()), path)
    return {path: pages[path] for path in unique.values()}


def validate_content(pages: dict[Path, dict]) -> None:
    if platform.system() != 'Darwin' or shutil.which('swift') is None:
        raise RuntimeError('Reading the screenshots needs macOS with Swift and Vision.')
    for path, text in store_media._ocr_texts(list(pages)).items():
        store_media.reject_private_content(display_path(path), text)
        require_scene(path, text, pages[path])


def has(found: str, wanted: str) -> bool:
    """Whether [found] has [wanted], give or take a misread letter in every eight.
    Vision always gets the end of "They won't." wrong on the iPad page."""
    return any(
        sum(map(operator.ne, found[start:start + len(wanted)], wanted)) <= len(wanted) // 8
        for start in range(len(found) - len(wanted) + 1)
    )


def require_scene(path: Path, text: str, scene: dict) -> None:
    """Checks that a page has its own headline and that the app got to the scene."""
    found = compact(text)
    missing = [
        wanted for wanted in (*scene['headline'].splitlines(), *scene['shows'])
        if not has(found, compact(wanted))
    ]
    if scene.get('pro') and 'includedinmonkeysshpro' not in found:
        missing.append('the Pro badge')
    if missing:
        raise ValueError(
            f'{display_path(path)} should be the {scene["name"]} page, but does not show '
            + ', '.join(repr(text) for text in missing),
        )


if __name__ == '__main__':
    main()
