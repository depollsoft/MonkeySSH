#!/usr/bin/env python3
"""Sign the two Darwin executables after the deterministic six-target build."""

import argparse
import gzip
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

from verify_monkeymux_assets import verify

IDENTIFIER = 'xyz.depollsoft.monkeyssh.monkeymux'
TEAM = '43AWMS3YJX'
# Require the Apple Developer ID intermediate and Developer ID Application leaf.
REQUIREMENT = (
    f'identifier "{IDENTIFIER}" and anchor apple generic '
    'and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
    'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
    f'and certificate leaf[subject.OU] = "{TEAM}"'
)


def verify_signature(binary):
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict',
                    f'-R={REQUIREMENT}', binary], check=True)


def sign_assets(assets, version, cache, *, reuse=False):
    verify(assets, version)
    manifest_path = assets / 'manifest.json'
    manifest = json.loads(manifest_path.read_text())
    # Sign and verify both slices before changing any packaged bytes. A cache
    # hit uses the original timestamped signatures so an app-only release does
    # not change the checksum and prompt for a fresh upload.
    with tempfile.TemporaryDirectory(dir=assets.parent) as staging:
        pending = []
        for entry in manifest['entries']:
            platform = entry['platform']
            if not platform.startswith('darwin-'):
                continue
            payload = assets / 'bin' / platform / 'monkeymux.gz'
            binary = cache / entry['sha256'] / 'monkeymux'
            if not reuse:
                binary.parent.mkdir(parents=True, exist_ok=True)
                binary.write_bytes(gzip.decompress(payload.read_bytes()))
                binary.chmod(0o700)
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', 'Developer ID Application',
                                '--identifier', IDENTIFIER, '--timestamp', '--options', 'runtime',
                                binary], check=True)
            verify_signature(binary)
            signed = binary.read_bytes()
            entry.update(size=len(signed), sha256=hashlib.sha256(signed).hexdigest(),
                         macosSigningIdentifier=IDENTIFIER)
            packed = Path(staging) / platform
            packed.write_bytes(gzip.compress(signed, mtime=0))
            pending.append((packed, payload))

        # Never let the regular cross-platform builder reuse release output
        # as a deterministic, unsigned build.
        (assets / '.build-inputs.sha256').unlink(missing_ok=True)
        for packed, payload in pending:
            packed.replace(payload)
        manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')
    verify(assets, version)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('cache', type=Path)
    parser.add_argument('--reuse', action='store_true')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    source_version = subprocess.check_output(
        ['sh', root / 'remote/monkeymux/monkeymux-version.sh'], text=True).strip()
    sign_assets(root / 'assets/monkeymux', source_version, args.cache, reuse=args.reuse)
