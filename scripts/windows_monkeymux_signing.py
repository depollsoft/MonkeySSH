#!/usr/bin/env python3
"""Move the Windows helpers out of the packaged assets for signing and back.

Signed and unsigned executables are kept as ``<unsigned SHA-256>/monkeymux.exe``.
Signing itself happens in .github/workflows/sign-windows-monkeymux.yml.
"""

import argparse
import gzip
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile

from verify_monkeymux_assets import verify

NAME = 'monkeymux.exe'


def _split_signature(data):
    """Return the PE bytes Authenticode covers, and the certificate table."""
    try:
        header = struct.unpack_from('<I', data, 0x3C)[0]
        optional = header + 24
        if data[:2] != b'MZ' or data[header:header + 4] != b'PE\0\0':
            raise ValueError('not a PE executable')
        # Both helpers are 64-bit (PE32+), whose data directories start at 112.
        if struct.unpack_from('<H', data, optional)[0] != 0x20B:
            raise ValueError('not a 64-bit PE executable')
        checksum, directory = optional + 64, optional + 112 + 4 * 8
        offset, size = struct.unpack_from('<II', data, directory)
    except struct.error as error:
        raise ValueError('truncated PE executable') from error
    if offset and offset + size != len(data):
        raise ValueError('certificate table is not at the end of the file')
    body = bytearray(data[:offset] if offset else data)
    body[checksum:checksum + 4] = bytes(4)
    body[directory:directory + 8] = bytes(8)
    return bytes(body), data[offset:] if offset else b''


def check_contents(unsigned, signed):
    """Require ``signed`` to be ``unsigned`` plus a signature and nothing else."""
    original, existing = _split_signature(unsigned)
    body, signature = _split_signature(signed)
    if existing:
        raise ValueError('unsigned helper already has a signature')
    if not signature:
        raise ValueError('helper is not signed')
    # The certificate table starts on an 8-byte boundary.
    if body != original + bytes(-len(original) % 8):
        raise ValueError('signed helper does not match the unsigned build')


def _windows_entries(manifest):
    return [e for e in manifest['entries'] if e['platform'].startswith('windows-')]


def _payload(assets, entry):
    return assets / 'bin' / entry['platform'] / 'monkeymux.gz'


def unpack(assets, version, unsigned):
    verify(assets, version)
    for entry in _windows_entries(json.loads((assets / 'manifest.json').read_text())):
        helper = unsigned / entry['sha256'] / NAME
        helper.parent.mkdir(parents=True)
        helper.write_bytes(gzip.decompress(_payload(assets, entry).read_bytes()))


def check(unsigned, signed):
    names = sorted(p.relative_to(unsigned) for p in unsigned.rglob('*') if p.is_file())
    if len(names) != 2:
        raise ValueError('expected two unsigned helpers')
    if names != sorted(p.relative_to(signed) for p in signed.rglob('*') if p.is_file()):
        raise ValueError('signed helpers do not match the unsigned set')
    for name in names:
        check_contents((unsigned / name).read_bytes(), (signed / name).read_bytes())


def package(assets, version, signed):
    """Replace both Windows payloads, or neither, and update the manifest."""
    verify(assets, version)
    manifest_path = assets / 'manifest.json'
    manifest = json.loads(manifest_path.read_text())
    with tempfile.TemporaryDirectory(dir=assets.parent) as staging:
        pending = []
        for entry in _windows_entries(manifest):
            payload = _payload(assets, entry)
            helper = (signed / entry['sha256'] / NAME).read_bytes()
            check_contents(gzip.decompress(payload.read_bytes()), helper)
            entry.update(size=len(helper), sha256=hashlib.sha256(helper).hexdigest())
            packed = Path(staging) / entry['platform']
            packed.write_bytes(gzip.compress(helper, mtime=0))
            pending.append((packed, payload))
        # Never let the regular builder reuse signed output as an unsigned build.
        (assets / '.build-inputs.sha256').unlink(missing_ok=True)
        for packed, payload in pending:
            packed.replace(payload)
        manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')
    verify(assets, version)


def _source_version(assets):
    script = assets.resolve().parents[1] / 'remote/monkeymux/monkeymux-version.sh'
    return subprocess.check_output(['sh', script], text=True).strip()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    for command, first, second in [('unpack', 'assets', 'unsigned'), ('check', 'unsigned', 'signed'),
                                   ('package', 'assets', 'signed')]:
        sub = commands.add_parser(command)
        sub.add_argument(first, type=Path)
        sub.add_argument(second, type=Path)
    args = parser.parse_args()
    if args.command == 'unpack':
        unpack(args.assets, _source_version(args.assets), args.unsigned)
    elif args.command == 'check':
        check(args.unsigned, args.signed)
    else:
        package(args.assets, _source_version(args.assets), args.signed)
