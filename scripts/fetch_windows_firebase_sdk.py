#!/usr/bin/env python3
"""Fetch only the Windows x64 Release slice of the Firebase C++ SDK.

``firebase_core``'s Windows CMakeLists.txt downloads the full ~915 MB
``firebase_cpp_sdk_windows_<version>.zip`` (~8.4 GB uncompressed across MT/MD,
x86/x64, Debug/Release) on every clean CI build unless ``FIREBASE_CPP_SDK_DIR``
points to a directory whose ``include/firebase/version.h`` matches
``FIREBASE_SDK_VERSION``.

This helper reads the required version from the resolved ``firebase_core``
package, reuses an already-cached ``--dest`` directory when valid, or fetches
only ``CMakeLists.txt``, ``include/**``, and the needed ``VS2019/MD/x64/Release``
``.lib`` files via HTTP Range requests (~7 MB instead of 915 MB / 8.4 GB).

On any error it prints a warning and exits 0 without exporting
``FIREBASE_CPP_SDK_DIR`` so ``firebase_core`` falls back to its built-in full
download.
"""

from __future__ import annotations

import argparse
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import struct
import sys
import urllib.error
import urllib.parse
import urllib.request
import zlib

SDK_URL_TEMPLATE = (
    'https://dl.google.com/firebase/sdk/cpp/'
    'firebase_cpp_sdk_windows_{version}.zip'
)
ZIP_ROOT_PREFIX = 'firebase_cpp_sdk_windows/'
RELEASE_LIB_PREFIX = 'libs/windows/VS2019/MD/x64/Release/'
REQUIRED_FILES = (
    'CMakeLists.txt',
    'include/firebase/version.h',
    f'{RELEASE_LIB_PREFIX}firebase_app.lib',
    f'{RELEASE_LIB_PREFIX}firebase_app_check.lib',
)
# Read up to 4 MiB from the end of the archive to locate the Central Directory.
TAIL_READ_BYTES = 4 * 1024 * 1024


def resolve_firebase_sdk_version(repo_root: Path) -> str:
    """Read ``FIREBASE_SDK_VERSION`` from the resolved ``firebase_core`` plugin."""
    package_config = repo_root / '.dart_tool' / 'package_config.json'
    if not package_config.is_file():
        return ''
    data = json.loads(package_config.read_text(encoding='utf-8'))
    root_uri = next(
        (
            pkg.get('rootUri', '')
            for pkg in data.get('packages', [])
            if pkg.get('name') == 'firebase_core'
        ),
        '',
    )
    if not root_uri:
        return ''
    base_uri = package_config.resolve().as_uri()
    resolved_url = urllib.parse.urljoin(base_uri, root_uri)
    parsed = urllib.parse.urlparse(resolved_url)
    pkg_dir = Path(urllib.request.url2pathname(parsed.path))
    cmake = pkg_dir / 'windows' / 'CMakeLists.txt'
    if not cmake.is_file():
        return ''
    match = re.search(
        r'set\(\s*FIREBASE_SDK_VERSION\s+"([^"]+)"\s*\)',
        cmake.read_text(encoding='utf-8'),
    )
    return match.group(1) if match else ''


def parse_version_header(version_header: Path) -> str:
    """Extract ``MAJOR.MINOR.REVISION`` from ``include/firebase/version.h``."""
    if not version_header.is_file():
        return ''
    text = version_header.read_text(encoding='utf-8', errors='replace')
    major = re.search(r'FIREBASE_VERSION_MAJOR\s+(\d+)', text)
    minor = re.search(r'FIREBASE_VERSION_MINOR\s+(\d+)', text)
    rev = re.search(r'FIREBASE_VERSION_REVISION\s+(\d+)', text)
    if not (major and minor and rev):
        return ''
    return f'{major.group(1)}.{minor.group(1)}.{rev.group(1)}'


def include_firestore_lib(repo_root: Path) -> bool:
    """Return True if ``cloud_firestore`` is present in ``pubspec.lock``."""
    lockfile = repo_root / 'pubspec.lock'
    if not lockfile.is_file():
        return False
    return bool(
        re.search(
            r'(?m)^  cloud_firestore:\s*$',
            lockfile.read_text(encoding='utf-8', errors='replace'),
        )
    )


def should_extract(rel_path: str, *, include_firestore: bool = False) -> bool:
    """Return True if a zip-relative path (stripped of root prefix) is needed."""
    if not rel_path or rel_path.endswith('/'):
        return False
    if '\\' in rel_path or '..' in Path(rel_path).parts or rel_path.startswith('/'):
        return False
    if rel_path == 'CMakeLists.txt':
        return True
    if rel_path.startswith('include/'):
        return True
    if rel_path.startswith(RELEASE_LIB_PREFIX) and rel_path.endswith('.lib'):
        if not include_firestore and rel_path.endswith('/firebase_firestore.lib'):
            return False
        return True
    return False


def is_valid_sdk_dir(
    dest: Path, expected_version: str, *, include_firestore: bool = False
) -> bool:
    """Return True if ``dest`` already holds a valid minimal SDK for ``expected_version``."""
    if parse_version_header(dest / 'include' / 'firebase' / 'version.h') != expected_version:
        return False
    required = list(REQUIRED_FILES)
    if include_firestore:
        required.append(f'{RELEASE_LIB_PREFIX}firebase_firestore.lib')
    return all((dest / rel).is_file() and (dest / rel).stat().st_size > 0 for rel in required)


def parse_central_directory(cd: bytes) -> list[dict]:
    """Parse zip Central Directory entries from raw bytes."""
    entries: list[dict] = []
    pos = 0
    end = len(cd)
    while pos + 46 <= end and cd[pos : pos + 4] == b'PK\x01\x02':
        method = struct.unpack('<H', cd[pos + 10 : pos + 12])[0]
        crc32, comp_size, uncomp_size, fn_len, ex_len, cm_len = struct.unpack(
            '<IIIHHH', cd[pos + 16 : pos + 34]
        )
        lh_offset = struct.unpack('<I', cd[pos + 42 : pos + 46])[0]
        name_end = pos + 46 + fn_len
        name = cd[pos + 46 : name_end].decode('utf-8', errors='replace')
        entries.append(
            {
                'name': name,
                'method': method,
                'crc32': crc32,
                'comp_size': comp_size,
                'uncomp_size': uncomp_size,
                'fn_len': fn_len,
                'ex_len': ex_len,
                'lh_offset': lh_offset,
            }
        )
        pos = name_end + ex_len + cm_len
    return entries


def _http_range(
    url: str,
    start: int,
    end_inclusive: int,
    *,
    urlopen=urllib.request.urlopen,
    timeout: int = 30,
) -> bytes:
    req = urllib.request.Request(
        url, headers={'Range': f'bytes={start}-{end_inclusive}'}
    )
    with urlopen(req, timeout=timeout) as resp:
        status = getattr(resp, 'status', 206)
        if status != 206:
            raise RuntimeError(
                f'Expected HTTP 206 Partial Content for range request, got {status}'
            )
        return resp.read()


def _extract_entry_bytes(blob: bytes, entry: dict) -> bytes:
    if len(blob) < 30 or blob[:4] != b'PK\x03\x04':
        raise ValueError(f"Invalid zip local header for {entry['name']}")
    l_fn, l_ex = struct.unpack('<HH', blob[26:30])
    payload_start = 30 + l_fn + l_ex
    comp = blob[payload_start : payload_start + entry['comp_size']]
    if len(comp) != entry['comp_size']:
        raise ValueError(f"Truncated payload for {entry['name']}")
    method = entry['method']
    if method == 0:
        raw = comp
    elif method == 8:
        raw = zlib.decompress(comp, -15)
    else:
        raise ValueError(f"Unsupported zip compression method {method} for {entry['name']}")
    if len(raw) != entry['uncomp_size']:
        raise ValueError(f"Uncompressed size mismatch for {entry['name']}")
    if (zlib.crc32(raw) & 0xFFFFFFFF) != entry['crc32']:
        raise ValueError(f"CRC-32 mismatch for {entry['name']}")
    return raw


def fetch_minimal_sdk(
    version: str,
    dest: Path,
    *,
    include_firestore: bool = False,
    url_template: str = SDK_URL_TEMPLATE,
    urlopen=urllib.request.urlopen,
) -> tuple[int, int]:
    """Download and extract only the minimal Windows x64 Release SDK files.

    Returns ``(file_count, total_downloaded_bytes)``.
    """
    url = url_template.format(version=version)
    head_req = urllib.request.Request(url, method='HEAD')
    with urlopen(head_req, timeout=30) as resp:
        content_length = int(resp.headers['Content-Length'])

    tail_size = min(TAIL_READ_BYTES, content_length)
    tail_start = content_length - tail_size
    tail = _http_range(url, tail_start, content_length - 1, urlopen=urlopen)
    downloaded = len(tail)

    eocd = tail.rfind(b'PK\x05\x06')
    if eocd < 0 or eocd + 22 > len(tail):
        raise ValueError('Zip End of Central Directory not found')
    cd_size, cd_offset = struct.unpack('<II', tail[eocd + 12 : eocd + 20])
    if cd_size == 0xFFFFFFFF or cd_offset == 0xFFFFFFFF:
        raise ValueError('ZIP64 archives are not supported')
    if cd_offset >= tail_start:
        cd_start = cd_offset - tail_start
        cd = tail[cd_start : cd_start + cd_size]
    else:
        cd = _http_range(url, cd_offset, cd_offset + cd_size - 1, urlopen=urlopen)
        downloaded += len(cd)

    entries = parse_central_directory(cd)
    selected: list[tuple[str, dict]] = []
    for entry in entries:
        name = entry['name']
        if not name.startswith(ZIP_ROOT_PREFIX):
            continue
        rel = name[len(ZIP_ROOT_PREFIX) :]
        if should_extract(rel, include_firestore=include_firestore):
            if (
                entry['comp_size'] == 0xFFFFFFFF
                or entry['uncomp_size'] == 0xFFFFFFFF
                or entry['lh_offset'] == 0xFFFFFFFF
            ):
                raise ValueError('ZIP64 archives are not supported')
            selected.append((rel, entry))

    if not selected:
        raise ValueError('No matching Firebase C++ SDK entries found in archive')

    def _est_end(ent: dict) -> int:
        return (
            ent['lh_offset']
            + 30
            + ent['fn_len']
            + max(512, ent['ex_len'] + 256)
            + ent['comp_size']
        )

    # Sort by archive offset and coalesce adjacent entries into coarse Range
    # requests (up to 256 KiB gap) so ~95 tiny headers fetch in 1-2 HTTP requests.
    selected.sort(key=lambda pair: pair[1]['lh_offset'])
    groups: list[list[tuple[str, dict]]] = []
    for item in selected:
        entry = item[1]
        est_end = _est_end(entry)
        if not groups:
            groups.append([item])
            continue
        prev = groups[-1][-1][1]
        prev_end = _est_end(prev)
        group_start = groups[-1][0][1]['lh_offset']
        if entry['lh_offset'] - prev_end <= 256 * 1024 and (est_end - group_start) <= 16 * 1024 * 1024:
            groups[-1].append(item)
        else:
            groups.append([item])

    staging = dest.parent / f'.{dest.name}.staging-{os.getpid()}'
    if staging.exists():
        shutil.rmtree(staging)
    staging.mkdir(parents=True, exist_ok=True)
    staging_root = staging.resolve()
    try:
        for group in groups:
            start = group[0][1]['lh_offset']
            last = group[-1][1]
            end = min(content_length - 1, _est_end(last))
            chunk = _http_range(url, start, end, urlopen=urlopen)
            downloaded += len(chunk)
            for rel, entry in group:
                rel_off = entry['lh_offset'] - start
                raw = _extract_entry_bytes(chunk[rel_off:], entry)
                target = (staging_root / rel).resolve()
                if not target.is_relative_to(staging_root):
                    raise ValueError(f'Path traversal detected in archive entry: {rel}')
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(raw)

        if not is_valid_sdk_dir(staging, version, include_firestore=include_firestore):
            raise ValueError(f'Extracted Firebase C++ SDK failed validation for {version}')

        if dest.exists():
            shutil.rmtree(dest)
        staging.rename(dest)
    finally:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)

    return len(selected), downloaded


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dest', required=True, help='Destination directory for minimal SDK')
    parser.add_argument('--repo-root', default='.', help='Repository root directory')
    parser.add_argument('--version', default='', help='Override Firebase C++ SDK version')
    args = parser.parse_args(argv)

    repo_root = Path(args.repo_root).resolve()
    dest = Path(args.dest).resolve()

    try:
        version = args.version.strip() or resolve_firebase_sdk_version(repo_root)
        if not version:
            print('::warning::Could not determine FIREBASE_SDK_VERSION; falling back to CMake download.')
            return 0

        need_firestore = include_firestore_lib(repo_root)
        if is_valid_sdk_dir(dest, version, include_firestore=need_firestore):
            print(f'Reusing cached minimal Firebase C++ SDK {version} at {dest}')
        else:
            count, dl_bytes = fetch_minimal_sdk(
                version,
                dest,
                include_firestore=need_firestore,
            )
            print(
                f'Fetched minimal Firebase C++ SDK {version} '
                f'({count} files, {dl_bytes / (1024 * 1024):.1f} MiB downloaded) to {dest}'
            )

        sdk_dir_str = dest.as_posix()
        github_env = os.environ.get('GITHUB_ENV')
        if github_env:
            with Path(github_env).open('a', encoding='utf-8') as env_file:
                env_file.write(f'FIREBASE_CPP_SDK_DIR={sdk_dir_str}\n')
        else:
            print(f'FIREBASE_CPP_SDK_DIR={sdk_dir_str}')
    except (
        urllib.error.URLError,
        http.client.HTTPException,
        OSError,
        ValueError,
        KeyError,
        RuntimeError,
        struct.error,
        zlib.error,
    ) as exc:
        print(
            f'::warning::Minimal Firebase C++ SDK fetch failed ({exc}); '
            'falling back to firebase_core CMake download.'
        )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
