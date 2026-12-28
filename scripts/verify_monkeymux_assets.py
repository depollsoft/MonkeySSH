#!/usr/bin/env python3
"""Pack the MonkeyMux helpers, and verify a payload before it is reused.

The three helpers for one CPU share most of their code, so each CPU has one
solid xz archive. An archive decompresses to its helpers one after another, and
the manifest records the offset, size and SHA-256 of each.
"""

from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import json
import lzma
from pathlib import Path
import struct
import sys
import tempfile


ARCHES = ('amd64', 'arm64')
# The app decodes from the start of an archive to the end of the helper it
# needs, so the most common hosts come first.
SYSTEMS = ('linux', 'darwin', 'windows')
PLATFORMS = {f'{system}-{arch}' for system in SYSTEMS for arch in ARCHES}
ENCODING = 'xz'
MAX_MEMBER_BYTES = 32 << 20
# The dictionary has to reach back over a whole helper to find the same code in
# the previous one. The app needs this much memory while it unpacks.
FILTERS = [{'id': lzma.FILTER_LZMA2, 'preset': 9 | lzma.PRESET_EXTREME, 'dict_size': 16 << 20}]
# Windows charges every process for zeroed variables from the start, used or not.
# The helpers need less than 1 MB of them.
MAX_WINDOWS_ZEROED_BYTES = 4 << 20
# Go files that the Windows helpers are built with an edited copy of.
GO_EDITS = {
    # Go 1.26 and 1.27 hold a 32 MB buffer that only FIPS mode uses.
    # Go 1.28 allocates it when needed. These edits do the same until then.
    'src/crypto/internal/fips140/drbg/entropy_fips140.go': (
        ('import entropy "crypto/internal/entropy/v1.0.0"\n',
         'import entropy "crypto/internal/entropy/v1.0.0"\nimport "sync"\n'),
        ('var memory entropy.ScratchBuffer\n',
         'var memory = sync.OnceValue(func() *entropy.ScratchBuffer { return new(entropy.ScratchBuffer) })\n'),
        ('entropy.Seed(&memory)', 'entropy.Seed(memory())'),
    ),
    # Go asks Windows for a notice when the PC wakes up, so that its timers catch
    # up. Some versions of Windows take 75 ms to drop that request when a process
    # ends, one process at a time. Ask after a second, so that quick commands
    # never do. A PC that sleeps within that second makes a timer a second late.
    'src/runtime/os_windows.go': (
        ('\n\tmonitorSuspendResume()\n}\n',
         '}\n\nfunc init() {\n\tgo func() {\n\t\ttimeSleep(1e9)\n'
         '\t\tsystemstack(monitorSuspendResume)\n\t}()\n}\n'),
    ),
}


def _asset(entry):
    platform = entry['platform']
    if entry['encoding'] == 'gzip':
        return f'assets/monkeymux/bin/{platform}/monkeymux.gz'
    if entry['encoding'] == ENCODING:
        return f"assets/monkeymux/bin/helpers-{platform.split('-')[1]}.xz"
    raise ValueError('unknown payload encoding')


def _check(entry, data):
    if len(data) != entry['size'] or hashlib.sha256(data).hexdigest() != entry['sha256']:
        raise ValueError(f"{entry['platform']} payload does not match manifest")
    return data


def _unpack_archive(path, entries):
    """Return the checked helpers that fill the archive at ``path``."""
    # The offsets alone cannot show that two helpers have swapped names.
    if tuple(entry['platform'].split('-')[0] for entry in entries) != SYSTEMS:
        raise ValueError('helpers are not in their archive order')
    end = 0
    for entry in entries:
        if entry['offset'] != end or not 0 < entry['size'] <= MAX_MEMBER_BYTES:
            raise ValueError('helpers do not fill their archive')
        end += entry['size']
    archive = path.read_bytes()
    digest = hashlib.sha256(archive).hexdigest()
    if any(entry.get('archiveSha256') != digest for entry in entries):
        raise ValueError('archive digest does not match manifest')
    decoder = lzma.LZMADecompressor(format=lzma.FORMAT_XZ, memlimit=20 << 20)
    try:
        # One byte more than expected is enough to notice extra data.
        data = decoder.decompress(archive, max_length=end + 1)
    except lzma.LZMAError as error:
        raise ValueError(f'damaged archive: {error}') from error
    if len(data) != end or not decoder.eof or decoder.unused_data:
        raise ValueError('archive does not match manifest')
    return {e['platform']: _check(e, data[e['offset']:e['offset'] + e['size']]) for e in entries}


def read_helpers(asset_dir, manifest):
    """Return ``{platform: executable}``, checked against the manifest.

    Also reads the layout with one gzip file per helper: the Windows signing
    workflow runs main's scripts on assets built from other commits.
    """
    entries = manifest['entries']
    if len(entries) != len(PLATFORMS) or {e['platform'] for e in entries} != PLATFORMS:
        raise ValueError('manifest must contain exactly the six supported platforms')
    if any(entry['asset'] != _asset(entry) for entry in entries):
        raise ValueError('invalid payload path')
    helpers = {}
    archives = {}
    for entry in entries:
        path = asset_dir / Path(entry['asset']).relative_to('assets/monkeymux')
        if entry['encoding'] == ENCODING:
            archives.setdefault(path, []).append(entry)
        else:
            with gzip.open(path, 'rb') as payload:
                helpers[entry['platform']] = _check(entry, payload.read(entry['size'] + 1))
    for path, members in archives.items():
        helpers.update(_unpack_archive(path, sorted(members, key=lambda e: e['offset'])))
    return helpers


def write_helpers(asset_dir, version, helpers, entries=()):
    """Pack all six ``helpers`` and publish the archives and their manifest.

    Other fields in the manifest ``entries`` being replaced are kept. Nothing
    in ``asset_dir`` changes until both archives are complete.
    """
    if set(helpers) != PLATFORMS:
        raise ValueError('expected exactly the six supported platforms')
    previous = {entry['platform']: entry for entry in entries}
    packed_entries = []
    solid = {}
    for arch in ARCHES:
        solid[arch] = b''
        for system in SYSTEMS:
            platform = f'{system}-{arch}'
            data = helpers[platform]
            if not 0 < len(data) <= MAX_MEMBER_BYTES:
                raise ValueError('helper size outside the supported range')
            entry = {**previous.get(platform, {}), 'platform': platform, 'encoding': ENCODING}
            entry.update(asset=_asset(entry), offset=len(solid[arch]), size=len(data),
                         sha256=hashlib.sha256(data).hexdigest())
            packed_entries.append(entry)
            solid[arch] += data
    # liblzma releases the GIL, so two threads pack at the same time.
    with ThreadPoolExecutor(len(ARCHES)) as pool:
        packed = dict(zip(ARCHES, pool.map(
            lambda arch: lzma.compress(solid[arch], check=lzma.CHECK_CRC32, filters=FILTERS), ARCHES)))
    digests = {arch: hashlib.sha256(data).hexdigest() for arch, data in packed.items()}
    for entry in packed_entries:
        entry['archiveSha256'] = digests[entry['platform'].split('-')[1]]
    (asset_dir / 'bin').mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=asset_dir.parent) as staging:
        pending = []
        for arch in ARCHES:
            name = f'helpers-{arch}.xz'
            (Path(staging) / name).write_bytes(packed[arch])
            pending.append((Path(staging) / name, asset_dir / 'bin' / name))
        for staged, target in pending:
            staged.replace(target)
    (asset_dir / 'manifest.json').write_text(
        json.dumps({'version': version, 'entries': packed_entries}, indent=2) + '\n')


def verify(asset_dir, version):
    """Check every helper, and return the manifest and the helpers."""
    manifest = json.loads((asset_dir / 'manifest.json').read_text())
    if manifest['version'] != version:
        raise ValueError('manifest version does not match source')
    return manifest, read_helpers(asset_dir, manifest)


def write_go_overlay(goroot, work_dir):
    """Write ``overlay.json`` for ``go build -overlay``, which applies ``GO_EDITS``.

    A file that this Go does not have in the expected form is left out, and its
    name returned. If the helpers then still hold Go's buffer, ``pack`` rejects them.
    """
    replace = {}
    left_out = []
    for name, edits in GO_EDITS.items():
        source = goroot / name
        text = source.read_text(encoding='utf-8') if source.is_file() else ''
        if not all(old in text for old, _ in edits):
            left_out.append(name)
            continue
        for old, new in edits:
            text = text.replace(old, new)
        edited = work_dir / source.name
        edited.write_text(text, encoding='utf-8', newline='\n')
        replace[str(source)] = str(edited)
    (work_dir / 'overlay.json').write_text(json.dumps({'Replace': replace}), encoding='utf-8')
    return left_out


def windows_zeroed_bytes(data):
    """Return the size of the variables an executable has beyond its file."""
    header, = struct.unpack_from('<I', data, 0x3C)
    count, optional = struct.unpack_from('<6xH12xH', data, header)
    sections = (struct.unpack_from('<8xI4xI', data, header + 24 + optional + 40 * i)
                for i in range(count))
    return sum(max(0, in_memory - in_file) for in_memory, in_file in sections)


def pack(raw_dir, asset_dir, version):
    """Pack ``<raw_dir>/<platform>/monkeymux`` for all six platforms."""
    helpers = {p: (raw_dir / p / 'monkeymux').read_bytes() for p in PLATFORMS}
    for arch in ARCHES:
        size = windows_zeroed_bytes(helpers[f'windows-{arch}'])
        if size > MAX_WINDOWS_ZEROED_BYTES:
            raise SystemExit(
                f'The windows-{arch} helper has {size >> 20} MB of zeroed variables, which every process '
                f'on Windows pays for. The limit is {MAX_WINDOWS_ZEROED_BYTES >> 20} MB. If a Go update '
                'brought this, compare its files with GO_EDITS in scripts/verify_monkeymux_assets.py.')
    write_helpers(asset_dir, version, helpers)


if __name__ == '__main__':
    if sys.argv[1] == 'pack':
        pack(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4])
        sys.exit()
    if sys.argv[1] == 'overlay':
        for left_out in write_go_overlay(Path(sys.argv[2]), Path(sys.argv[4])):
            print(f'This Go has another {left_out}. Update or delete its edits in GO_EDITS.', file=sys.stderr)
        # The files of the module cache as a proxy, for the build that uses the overlay.
        print((Path(sys.argv[3]) / 'cache/download').as_uri(), end='')
        sys.exit()
    try:
        checked, _ = verify(Path(sys.argv[1]), sys.argv[2])
        # Signing still reads the older layout, but the app bundles only this one.
        if any(entry['encoding'] != ENCODING for entry in checked['entries']):
            raise ValueError('payload has an older layout')
    except (OSError, EOFError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(f'MonkeyMux assets need rebuilding: {error}', file=sys.stderr)
        sys.exit(1)
