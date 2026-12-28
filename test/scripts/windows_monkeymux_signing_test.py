"""Exercise unpacking, content checks and packaging of signed Windows helpers."""

import hashlib
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from verify_monkeymux_assets import PLATFORMS, verify, write_helpers
from windows_monkeymux_signing import check, check_contents, package, unpack

CHECKSUM = 0x80 + 24 + 64
SECURITY = 0x80 + 24 + 112 + 32


def pe(body, magic=0x20B):
    header = bytearray(0x200)
    header[:2] = b'MZ'
    struct.pack_into('<I', header, 0x3C, 0x80)
    header[0x80:0x84] = b'PE\0\0'
    struct.pack_into('<H', header, 0x80 + 24, magic)
    return bytes(header) + body


def sign(data, signature=b'signature bytes!'):
    """Do what signtool does: pad, append the table, fill in the header."""
    signed = bytearray(data + bytes(-len(data) % 8))
    struct.pack_into('<I', signed, CHECKSUM, 0x1234)
    struct.pack_into('<II', signed, SECURITY, len(signed), len(signature))
    return bytes(signed) + signature


class WindowsMonkeyMuxSigningTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.assets = self.root / 'assets/monkeymux'
        self.unsigned, self.signed = self.root / 'unsigned', self.root / 'signed'
        self.payloads = {p: pe(p.encode()) for p in PLATFORMS}
        write_helpers(self.assets, '1.2.3', self.payloads)
        self.stamp = self.assets / '.build-inputs.sha256'
        self.stamp.write_text('fingerprint')
        unpack(self.assets, '1.2.3', self.unsigned)
        for helper in self.unsigned.rglob('*.exe'):
            target = self.signed / helper.relative_to(self.unsigned)
            target.parent.mkdir(parents=True)
            target.write_bytes(sign(helper.read_bytes()))

    def manifest(self):
        return json.loads((self.assets / 'manifest.json').read_text())

    def test_round_trip_replaces_only_the_windows_payloads(self):
        before = {e['platform']: e for e in self.manifest()['entries']}
        check(self.unsigned, self.signed)
        package(self.assets, '1.2.3', self.signed)
        _, helpers = verify(self.assets, '1.2.3')
        self.assertFalse(self.stamp.exists())
        for entry in self.manifest()['entries']:
            platform = entry['platform']
            data = helpers[platform]
            # Each CPU archive contains one changed Windows executable.
            # All three members need its new archive digest.
            path = self.root / entry['asset']
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertEqual(entry['archiveSha256'], digest)
            self.assertNotEqual(digest, before[platform]['archiveSha256'])
            if platform.startswith('windows-'):
                self.assertEqual(data, sign(self.payloads[platform]))
                self.assertNotEqual(entry['sha256'], before[platform]['sha256'])
            else:
                self.assertEqual(data, self.payloads[platform])
                self.assertEqual(entry, {**before[platform], 'archiveSha256': digest})

    def test_a_missing_or_wrong_helper_leaves_every_payload_unchanged(self):
        manifest = (self.assets / 'manifest.json').read_bytes()
        # The arm64 helper is packaged last, after amd64 has been accepted.
        digest = next(e['sha256'] for e in self.manifest()['entries'] if e['platform'] == 'windows-arm64')
        helper = self.signed / digest / 'monkeymux.exe'
        for replacement in [None, sign(pe(b'other build'))]:
            with self.subTest(replacement=replacement is not None):
                helper.unlink(missing_ok=True)
                if replacement:
                    helper.write_bytes(replacement)
                with self.assertRaises((OSError, ValueError)):
                    check(self.unsigned, self.signed)
                with self.assertRaises((OSError, ValueError)):
                    package(self.assets, '1.2.3', self.signed)
                self.assertEqual((self.assets / 'manifest.json').read_bytes(), manifest)
                self.assertTrue(self.stamp.exists())
                verify(self.assets, '1.2.3')

    def test_an_extra_file_is_rejected(self):
        (self.signed / 'extra.exe').write_bytes(sign(pe(b'extra')))
        with self.assertRaises(ValueError):
            check(self.unsigned, self.signed)

    def test_contents_must_match_apart_from_the_signature(self):
        original = pe(b'helper code')
        signed = sign(original)
        check_contents(original, signed)
        patched = bytearray(signed)
        patched[0x200] ^= 1
        for name, unsigned, candidate in [
            ('changed code', original, bytes(patched)),
            ('no signature', original, original),
            ('trailing data', original, signed + b'overlay'),
            ('already signed input', signed, sign(original)),
            ('not a PE', original, b'#!/bin/sh'),
            ('32-bit', pe(b'x', 0x10B), sign(pe(b'x', 0x10B))),
        ]:
            with self.subTest(name), self.assertRaises(ValueError):
                check_contents(unsigned, candidate)


if __name__ == '__main__':
    unittest.main()
