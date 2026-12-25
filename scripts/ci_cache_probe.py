#!/usr/bin/env python3
"""Check whether GitHub Actions main-branch build caches need warming on push.

Queries the GitHub Actions Caches API for ``refs/heads/main`` so push-to-main
CI can warm Apple compilation/SPM caches, Linux Flutter/pub caches, and Windows
pub/Go/ccache/Firebase SDK caches when they are missing (e.g. after a
Flutter/lockfile bump or LRU eviction; Xcode-only image bumps are not detected
because prefixes stop before the Xcode key) without allocating runners when
caches are already warm.

Also supports ``--check-key KEY`` (fail-closed to ``hit=false`` on error) so
Ubicloud jobs can verify whether a GitHub Actions cache entry exists on
``refs/heads/main`` before skipping ``monkeymux-assets``.

In default push-to-main probe mode, fails open (outputs ``false`` with a
warning) on transient API errors so a GitHub API hiccup never fails a
push-to-main run.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def go_version_from_mod(root: Path, rel_path: str = 'remote/monkeymux/go.mod') -> str:
    """Resolve the Go toolchain version the same way ``actions/setup-go`` does.

    Prefers the ``toolchain goX.Y.Z`` directive when present and falls back to
    the ``go X.Y[.Z]`` directive.
    """
    target = root / rel_path
    if not target.is_file():
        return ''
    text = target.read_text(encoding='utf-8')
    toolchain = re.search(r'(?m)^toolchain\s+go(\S+)\s*$', text)
    if toolchain:
        return toolchain.group(1)
    directive = re.search(r'(?m)^go\s+(\S+)\s*$', text)
    return directive.group(1) if directive else ''


def github_hash_files(root: Path, paths: list[str], *, crlf: bool = False) -> str:
    """Match GitHub Actions ``hashFiles(...)`` SHA-256 algorithm.

    Set ``crlf=True`` when predicting ``hashFiles(...)`` on Windows runners:
    without a ``.gitattributes`` file, Git for Windows checks out text files
    with CRLF line endings (``core.autocrlf=true``), so ``hashFiles`` on
    Windows hashes CRLF bytes while Linux and macOS runners hash LF bytes.
    """
    outer = hashlib.sha256()
    matched = 0
    for rel in paths:
        target = root / rel
        if not target.is_file():
            continue
        matched += 1
        data = target.read_bytes().replace(b'\r\n', b'\n')
        if crlf:
            data = data.replace(b'\n', b'\r\n')
        outer.update(hashlib.sha256(data).digest())
    return outer.hexdigest() if matched else ''


def all_pubspec_lock_paths(root: Path) -> list[str]:
    """Return sorted repo-relative ``**/pubspec.lock`` paths matching ``subosito/flutter-action``."""
    return sorted(
        p.relative_to(root).as_posix()
        for p in root.rglob('pubspec.lock')
        if p.is_file() and '.dart_tool' not in p.parts
    )


def required_cache_prefixes(root: Path, flutter_version: str) -> dict[str, list[str]]:
    """Return ``main``-branch cache key prefixes required for each warm target."""
    ios_fp = github_hash_files(
        root, ['pubspec.lock', 'ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved']
    )
    macos_fp = github_hash_files(
        root, ['pubspec.lock', 'macos/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved']
    )
    pub_fp = github_hash_files(root, ['pubspec.lock'], crlf=True)
    win_ccache_fp = github_hash_files(
        root,
        ['pubspec.lock', 'windows/CMakeLists.txt', 'windows/runner/CMakeLists.txt'],
        crlf=True,
    )
    go_version = go_version_from_mod(root)
    go_sum_fp = github_hash_files(root, ['remote/monkeymux/go.sum'], crlf=True)
    prefixes = {
        'warm_ios': [
            f'ios-compile-v1-macOS-ARM64-{flutter_version}-production-{ios_fp}-',
            f'spm-workspace-v1-macOS-ARM64-{flutter_version}-ios-{ios_fp}-',
        ],
        'warm_macos': [
            f'macos-compile-v1-macOS-ARM64-{flutter_version}-release-arm64-{macos_fp}-',
            f'spm-workspace-v1-macOS-ARM64-{flutter_version}-macos-{macos_fp}-',
        ],
        'warm_linux_flutter': [
            f'flutter-linux-stable-{flutter_version}-x64-',
            f'flutter-pub-linux-stable-{flutter_version}-x64-',
        ],
        'warm_test_kernel': [
            f'test-kernel-v1-{flutter_version}-{github_hash_files(root, ["pubspec.lock"])}-'
            + time.strftime('%Y%m%d', time.gmtime()),
        ],
        'warm_windows_pub': [
            f'windows-pub-v1-{flutter_version}-{pub_fp}',
        ],
        'warm_windows_ccache': [
            f'windows-ccache-v1-{win_ccache_fp}',
            f'windows-firebase-sdk-v1-{pub_fp}',
        ],
    }
    if go_version and go_sum_fp:
        prefixes['warm_windows_go'] = [
            f'setup-go-Windows-x64-go-{go_version}-{go_sum_fp}',
        ]
    return prefixes


def required_cache_suffixes(root: Path, flutter_version: str) -> dict[str, str]:
    """Return optional exact-suffix checks for prefix-queried cache entries."""
    locks = all_pubspec_lock_paths(root)
    pub_locks_fp = github_hash_files(root, locks, crlf=False)
    if not pub_locks_fp:
        return {}
    return {
        f'flutter-pub-linux-stable-{flutter_version}-x64-': f'-{pub_locks_fp}',
    }


def cache_prefix_exists(
    repo: str,
    prefix: str,
    token: str,
    *,
    suffix: str = '',
    ref: str = 'refs/heads/main',
    api_url: str = 'https://api.github.com',
    urlopen=urllib.request.urlopen,
) -> bool:
    """Return True if at least one cache matching ``prefix`` (and optional ``suffix``) exists on ``ref``."""
    per_page = 100 if suffix else 1
    query = urllib.parse.urlencode({'ref': ref, 'key': prefix, 'per_page': per_page})
    url = f'{api_url.rstrip("/")}/repos/{repo}/actions/caches?{query}'
    request = urllib.request.Request(
        url,
        headers={
            'Accept': 'application/vnd.github+json',
            'Authorization': f'Bearer {token}',
            'X-GitHub-Api-Version': '2022-11-28',
        },
    )
    with urlopen(request, timeout=15) as response:
        payload = json.loads(response.read().decode('utf-8'))
    if suffix:
        return any(
            str(entry.get('key', '')).endswith(suffix)
            for entry in payload.get('actions_caches', [])
        )
    return int(payload.get('total_count', 0)) > 0


def probe(
    root: Path,
    flutter_version: str,
    repo: str,
    token: str,
    *,
    api_url: str = 'https://api.github.com',
    urlopen=urllib.request.urlopen,
) -> dict[str, bool]:
    """Return whether each warm target is missing one or more required caches."""
    prefixes = required_cache_prefixes(root, flutter_version)
    suffixes = required_cache_suffixes(root, flutter_version)
    results: dict[str, bool] = {}
    for target, keys in prefixes.items():
        missing = False
        for prefix in keys:
            if not cache_prefix_exists(
                repo,
                prefix,
                token,
                suffix=suffixes.get(prefix, ''),
                api_url=api_url,
                urlopen=urlopen,
            ):
                missing = True
                break
        results[target] = missing
    return results


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        '--check-key',
        default='',
        help='Check whether a single cache key prefix exists on refs/heads/main (fails closed to hit=false).',
    )
    args = parser.parse_args(argv)

    root = Path.cwd()
    repo = os.environ.get('GITHUB_REPOSITORY', '').strip()
    token = os.environ.get('GH_TOKEN', '').strip()
    api_url = os.environ.get('GITHUB_API_URL', 'https://api.github.com')

    if args.check_key:
        hit = False
        if not repo or not token:
            print('::warning::GitHub cache key check skipped (missing GITHUB_REPOSITORY or GH_TOKEN).')
        else:
            try:
                hit = cache_prefix_exists(repo, args.check_key, token, api_url=api_url)
            except (urllib.error.URLError, OSError, ValueError, KeyError) as exc:
                print(f'::warning::GitHub cache key check failed ({exc}); treating as miss.')
        output = f'hit={str(hit).lower()}\n'
        github_output = os.environ.get('GITHUB_OUTPUT')
        if github_output:
            with Path(github_output).open('a', encoding='utf-8') as dest:
                dest.write(output)
        print(output, end='')
        return 0

    flutter_version = os.environ.get('FLUTTER_VERSION', '').strip()
    results = {
        'warm_ios': False,
        'warm_macos': False,
        'warm_linux_flutter': False,
        'warm_test_kernel': False,
        'warm_windows_pub': False,
        'warm_windows_go': False,
        'warm_windows_ccache': False,
    }
    if not flutter_version or not repo or not token:
        print(
            '::warning::Cache probe skipped (missing FLUTTER_VERSION, GITHUB_REPOSITORY, or GH_TOKEN).'
        )
    else:
        try:
            results = probe(root, flutter_version, repo, token, api_url=api_url)
        except (urllib.error.URLError, OSError, ValueError, KeyError) as exc:
            print(f'::warning::Cache probe failed ({exc}); skipping extra cache warming.')

    output = ''.join(f'{name}={str(val).lower()}\n' for name, val in results.items())
    github_output = os.environ.get('GITHUB_OUTPUT')
    if github_output:
        with Path(github_output).open('a', encoding='utf-8') as dest:
            dest.write(output)
    print(output, end='')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
