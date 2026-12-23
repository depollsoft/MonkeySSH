#!/usr/bin/env python3

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

from store_media import (
    ROOT, SCENES, SIGN_OFF, VIDEO_SCENES, _ocr_texts, compact, display_path, float_or_none,
    reject_private_content,
)

SAMPLES_PER_SECOND = 2
MAX_OCR_WORKERS = 4
MIN_FRAMES_FOR_PARALLEL_OCR = 8


@dataclass(frozen=True)
class VideoTarget:
    name: str
    platform: str
    rel_path: str
    size: tuple[int, int]
    live_crop: str
    slot: str
    # App Store Connect takes previews of 15 to 30 seconds. The others end on the
    # app's name.
    max_duration: float = 33
    signs_off: bool = True


# Parts of the picture that show the app; see Format in
# scripts/render_store_screenshots.swift.
_APP_PREVIEW_CROP = 'crop=iw*0.62:ih*0.40:iw*0.19:ih*0.30'
_PORTRAIT_ADS_CROP = 'crop=iw*0.50:ih*0.46:iw*0.25:ih*0.38'
_LANDSCAPE_CROP = 'crop=iw*0.24:ih*0.60:iw*0.67:ih*0.30'

TARGETS = [
    VideoTarget(
        name='iphone_app_preview',
        platform='ios',
        rel_path='ios/fastlane/app-previews/en-US/iphone_67_1.mov',
        size=(886, 1920),
        live_crop=_APP_PREVIEW_CROP,
        slot='App Store iPhone 6.9" app preview',
        max_duration=30,
        signs_off=False,
    ),
    VideoTarget(
        name='ipad_app_preview',
        platform='ios',
        rel_path='ios/fastlane/app-previews/en-US/ipad_pro_3gen_129_1.mov',
        size=(1200, 1600),
        live_crop=_APP_PREVIEW_CROP,
        slot='App Store iPad 13" app preview',
        max_duration=30,
        signs_off=False,
    ),
    VideoTarget(
        name='google_play_promo',
        platform='android',
        rel_path='store/demo-videos/google-play/monkeyssh-google-play-promo.mp4',
        size=(1920, 1080),
        live_crop=_LANDSCAPE_CROP,
        slot='Google Play landscape promo (YouTube)',
    ),
    VideoTarget(
        name='ios_ads',
        platform='ios',
        rel_path='store/demo-videos/ads/monkeyssh-ios-ads.mp4',
        size=(1320, 2868),
        live_crop=_PORTRAIT_ADS_CROP,
        slot='iOS portrait ad/marketing',
    ),
    VideoTarget(
        name='android_ads',
        platform='android',
        rel_path='store/demo-videos/ads/monkeyssh-android-ads.mp4',
        size=(1440, 2560),
        live_crop=_PORTRAIT_ADS_CROP,
        slot='Android portrait ad/marketing',
    ),
]


@dataclass(frozen=True)
class VideoInfo:
    width: int
    height: int
    duration: float
    has_audio: bool


def main() -> None:
    args = _parse_args()
    ffmpeg = shutil.which('ffmpeg')
    ffprobe = shutil.which('ffprobe')
    if ffmpeg is None or ffprobe is None:
        raise RuntimeError('Video validation requires ffmpeg and ffprobe.')
    targets = _filter_targets(args.platform)
    paths = [ROOT / target.rel_path for target in targets]
    for path in paths:
        if not path.exists():
            raise FileNotFoundError(f'Missing demo video: {path}')
    infos = _probe_videos(ffprobe, paths)
    for index, target in enumerate(targets):
        path = paths[index]
        _validate_video(
            path=path,
            expected_size=target.size,
            min_duration=args.min_duration,
            max_duration=target.max_duration,
            info=infos[path],
        )
        if not infos[path].has_audio:
            raise ValueError(
                f'{display_path(path)} ({target.slot}) has no audio track; '
                'App Store Connect refuses previews without one',
            )
        _validate_dynamics(ffmpeg, path, target=target, info=infos[path])
    _validate_sampled_ocr_content(ffmpeg, infos)


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description='Validate generated MonkeySSH store demo videos.',
    )
    parser.add_argument(
        'platform',
        choices=['ios', 'android', 'all'],
        nargs='?',
        default='all',
        help='Which slots to validate (default: all store + ads outputs).',
    )
    parser.add_argument(
        '--min-duration',
        type=float,
        default=15,
        help='Minimum acceptable duration in seconds.',
    )
    return parser.parse_args()


def _filter_targets(platform: str) -> list[VideoTarget]:
    if platform == 'all':
        return TARGETS
    return [target for target in TARGETS if target.platform == platform]


def _validate_video(
    *,
    path: Path,
    expected_size: tuple[int, int],
    min_duration: float,
    max_duration: float,
    info: VideoInfo,
) -> None:
    if path.stat().st_size < 500_000:
        raise ValueError(f'{display_path(path)} is too small for a real recording')
    actual_size = (info.width, info.height)
    if actual_size != expected_size:
        raise ValueError(
            f'{display_path(path)} is {info.width}x{info.height}; '
            f'expected {expected_size[0]}x{expected_size[1]}',
        )
    if info.duration < min_duration or info.duration > max_duration:
        raise ValueError(
            f'{display_path(path)} is {info.duration:.1f}s; '
            f'expected {min_duration:.1f}-{max_duration:.1f}s',
        )
    print(
        f'Validated {display_path(path)} '
        f'({info.width}x{info.height}, {info.duration:.1f}s)',
    )


def _validate_dynamics(
    ffmpeg: str, path: Path, *, target: VideoTarget, info: VideoInfo,
) -> None:
    result = subprocess.run(
        [
            ffmpeg, '-hide_banner', '-nostats', '-hwaccel', 'none', '-i', str(path),
            '-filter_complex',
            '[0:v:0]split[full][live];'
            '[full]blackdetect@full=d=0.4:pic_th=0.98[full_out];'
            f'[live]{target.live_crop},freezedetect@live=n=0.003:d=1.0,'
            "select='gt(scene,0.10)',"
            'metadata@scenes=print:key=lavfi.scene_score,nullsink',
            '-map', '[full_out]', '-an', '-f', 'null', '-',
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        check=True,
    )
    full = '\n'.join(line for line in result.stderr.splitlines() if '@full ' in line)
    live = '\n'.join(line for line in result.stderr.splitlines() if 'freezedetect@live ' in line)
    black_total = sum(
        float(value)
        for value in re.findall(r'black_duration:(\d+(?:\.\d+)?)', full)
    )
    if black_total > 1.0:
        raise ValueError(
            f'{display_path(path)} contains {black_total:.1f}s of near-black '
            'frames; the screen capture likely failed — regenerate the demo video',
        )
    frozen = sum(
        float(value)
        for value in re.findall(
            r'freeze_duration:\s*(\d+(?:\.\d+)?)',
            live,
        )
    )
    starts = re.findall(r'freeze_start:\s*(\d+(?:\.\d+)?)', live)
    ends = re.findall(r'freeze_end:\s*(\d+(?:\.\d+)?)', live)
    if len(starts) > len(ends):
        frozen += info.duration - float(starts[-1])
    fraction = frozen / info.duration
    if fraction > 0.97:
        raise ValueError(
            f'{display_path(path)} live app region is frozen '
            f'{fraction * 100:.0f}% of the time; the device capture likely '
            'failed or stalled — regenerate the demo video',
        )
    scene_changes = sum(
        'metadata@scenes ' in line and 'lavfi.scene_score=' in line
        for line in result.stderr.splitlines()
    )
    # Dark screens look alike to this filter, but the light page of the dev server
    # always comes and goes.
    if scene_changes < 2:
        raise ValueError(
            f'{display_path(path)} live app region only changes '
            f'{scene_changes} time(s); the device capture likely stalled on '
            'a single screen — regenerate the demo video',
        )
    print(
        f'Validated live app progression for {display_path(path)} '
        f'({scene_changes} scene changes)',
    )


def _ocr_unique_frames(frame_paths: list[Path]) -> dict[Path, str]:
    """Run Vision OCR on unique frames in parallel and map text back to duplicates."""
    unique_frames: list[Path] = []
    representative_by_digest: dict[bytes, Path] = {}
    representative_for_frame: dict[Path, Path] = {}
    for frame in frame_paths:
        if frame.is_file():
            digest = hashlib.sha256(frame.read_bytes()).digest()
            rep = representative_by_digest.get(digest)
            if rep is None:
                representative_by_digest[digest] = frame
                unique_frames.append(frame)
                rep = frame
            representative_for_frame[frame] = rep
        else:
            unique_frames.append(frame)
            representative_for_frame[frame] = frame

    workers = min(os.cpu_count() or 1, MAX_OCR_WORKERS, len(unique_frames))
    if workers > 1 and len(unique_frames) >= MIN_FRAMES_FOR_PARALLEL_OCR:
        chunks = [unique_frames[i::workers] for i in range(workers)]
        unique_texts: dict[Path, str] = {}
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for chunk_texts in pool.map(_ocr_texts, chunks):
                unique_texts.update(chunk_texts)
    else:
        unique_texts = _ocr_texts(unique_frames)

    return {frame: unique_texts[representative_for_frame[frame]] for frame in frame_paths}


def _validate_sampled_ocr_content(ffmpeg: str, infos: dict[Path, VideoInfo]) -> None:
    if platform.system() != 'Darwin' or shutil.which('swift') is None:
        print('Skipping video OCR validation; requires macOS, Swift, and ffmpeg.')
        return

    with tempfile.TemporaryDirectory(prefix='monkeyssh-demo-video-ocr-') as tmpdir:
        frame_paths: list[Path] = []
        frames_by_video: dict[Path, list[Path]] = {}
        tmpdir_path = Path(tmpdir)
        for video_path, info in infos.items():
            # One decode per video instead of one seek-and-decode per sample.
            count = _sample_count(info.duration)
            subprocess.run(
                [
                    ffmpeg,
                    '-y',
                    '-loglevel',
                    'error',
                    '-hwaccel',
                    'none',
                    '-i',
                    str(video_path),
                    '-vf',
                    f'fps={SAMPLES_PER_SECOND}',
                    '-frames:v',
                    str(count),
                    '-start_number',
                    '0',
                    str(tmpdir_path / f'{video_path.stem}-%d.png'),
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
            )
            frames = [tmpdir_path / f'{video_path.stem}-{index}.png' for index in range(count)]
            frame_paths.extend(frames)
            frames_by_video[video_path] = frames

        texts = _ocr_unique_frames(frame_paths)
        for video_path, frames in frames_by_video.items():
            for frame in frames:
                reject_private_content(frame.name, texts[frame])
            signs_off = any(
                video_path == ROOT / target.rel_path and target.signs_off for target in TARGETS
            )
            _require_headlines(
                video_path, [texts[frame] for frame in frames],
                [SCENES[scene] for scene in VIDEO_SCENES] + [SIGN_OFF] * signs_off,
            )


def _require_headlines(path: Path, frames: list[str], pages: list[dict]) -> None:
    """Checks that the copy of every page shows, in order and never with another."""
    found = [compact(text) for text in frames]
    headlines = {
        page.get('name', page.get('scene')): [compact(line) for line in page['headline'].splitlines()]
        for page in pages
    }
    position = 0
    for name, lines in headlines.items():
        position = next(
            (index for index in range(position, len(found))
             if all(line in found[index] for line in lines)),
            -1,
        )
        if position < 0:
            raise ValueError(f'{display_path(path)} never shows the {name} headline')
    for text in found:
        # The app itself can show its name, which is all the sign-off says.
        mixed = [
            name for name, lines in headlines.items()
            if len(lines) > 1 and all(line in text for line in lines)
        ]
        if len(mixed) > 1:
            raise ValueError(f'{display_path(path)} shows the headlines of {" and ".join(mixed)} at once')


def _sample_count(duration: float) -> int:
    # Often enough to see a headline while it is fully there.
    return max(1, int(duration * SAMPLES_PER_SECOND))


def _probe_videos(
    ffprobe: str,
    paths: list[Path],
) -> dict[Path, VideoInfo]:
    infos: dict[Path, VideoInfo] = {}
    for path in paths:
        result = subprocess.run(
            [
                ffprobe,
                '-v',
                'error',
                '-show_entries',
                'stream=codec_type,width,height,duration:format=duration',
                '-of',
                'json',
                str(path),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=True,
        )
        payload = json.loads(result.stdout)
        streams = payload.get('streams', [])
        stream = next((s for s in streams if s.get('codec_type') == 'video'), None)
        if stream is None:
            raise ValueError(f'{display_path(path)} does not contain a video stream')
        duration = float_or_none(stream.get('duration'))
        if duration is None:
            duration = float_or_none(payload.get('format', {}).get('duration'))
        if duration is None:
            raise ValueError(f'Could not read duration for {display_path(path)}')
        infos[path] = VideoInfo(
            width=int(stream['width']),
            height=int(stream['height']),
            duration=duration,
            has_audio=any(s.get('codec_type') == 'audio' for s in streams),
        )
    return infos


if __name__ == '__main__':
    main()
