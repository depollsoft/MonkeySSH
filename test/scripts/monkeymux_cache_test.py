"""Exercise the real asset builder's fingerprint and cache reuse decisions."""

import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from verify_monkeymux_assets import (
    GO_EDITS, MAX_WINDOWS_ZEROED_BYTES, PLATFORMS, pack, read_helpers, verify, write_go_overlay,
    write_helpers)
from sign_monkeymux_assets import IDENTIFIER, TEAM, sign_assets, verify_signature


class MonkeyMuxCacheTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'scripts').mkdir()
        for name in ['build_monkeymux_assets.sh', 'verify_monkeymux_assets.py']:
            shutil.copyfile(ROOT / 'scripts' / name, self.root / 'scripts' / name)
        self.remote = self.root / 'remote/monkeymux'
        (self.remote / 'conpty').mkdir(parents=True)
        (self.remote / 'go.mod').write_text('module fixture\n\ngo 1.26.0\ntoolchain go1.26.5\n')
        (self.remote / 'go.sum').write_text('fixture dependency')
        (self.remote / 'main.go').write_text('package main\n')
        (self.remote / 'monkeymux-version.sh').write_text('echo 1.2.3\n')
        (self.remote / 'conpty/payload.dll').write_bytes(b'fixture DLL')
        self.assets = self.root / 'assets/monkeymux'
        self.helpers = {p: f'payload for {p}'.encode() * 100 for p in PLATFORMS}
        write_helpers(self.assets, '1.2.3', self.helpers)
        self.manifest = json.loads((self.assets / 'manifest.json').read_text())
        self.payloads = {path.relative_to(self.assets): path.read_bytes()
                         for path in self.assets.glob('bin/*.xz')}
        self.assertEqual(len(self.payloads), 2)
        # Any attempt to compile is observable, without requiring a Go install
        # or cross-compiling six binaries for every cache regression case.
        bindir = self.root / 'bin'
        bindir.mkdir()
        go = bindir / 'go'
        go.write_text('#!/bin/sh\necho "compile requested" >&2\nexit 42\n')
        go.chmod(0o755)
        self.local_cache = self.root / 'local-cache'
        self.env = {
            **os.environ,
            'PATH': f'{bindir}{os.pathsep}{os.environ.get("PATH", os.defpath)}',
            'MONKEYMUX_LOCAL_CACHE': '0',
            'MONKEYMUX_LOCAL_CACHE_DIR': str(self.local_cache),
        }
        self.stamp = self.assets / '.build-inputs.sha256'
        self.base_fingerprint = self.fingerprint()
        self.stamp.write_text(self.base_fingerprint + '\n')

    def builder(self, *args, env=None):
        return subprocess.run(['bash', str(self.root / 'scripts/build_monkeymux_assets.sh'), *args],
                              capture_output=True, text=True, env=env or self.env)

    def fingerprint(self):
        result = self.builder('--print-fingerprint')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout.strip(), r'^[0-9a-f]{64}$')
        return result.stdout.strip()

    def write_manifest(self):
        (self.assets / 'manifest.json').write_text(json.dumps(self.manifest))

    def test_signing_and_verified_cache_hits_only_replace_darwin_payloads(self):
        cache = self.root / 'signed'
        commands = []

        def codesign(args, check):
            self.assertTrue(check)
            self.assertEqual(args[0], '/usr/bin/codesign')
            binary = args[-1]
            commands.append(args)
            if '--sign' in args:
                self.assertIn('Developer ID Application', args)
                self.assertEqual(args[args.index('--identifier') + 1], IDENTIFIER)
                self.assertIn('--timestamp', args)
                self.assertEqual(args[args.index('--options') + 1], 'runtime')
                binary.write_bytes(binary.read_bytes() + b' signed')
            else:
                self.assertIn('--verify', args)
                self.assertIn('--strict', args)
                self.assertIn(TEAM, args[-2])
                self.assertIn(IDENTIFIER, args[-2])
                self.assertTrue(binary.read_bytes().endswith(b' signed'))

        for reuse in (False, True):
            commands.clear()
            self.write_manifest()
            for relative, data in self.payloads.items():
                (self.assets / relative).write_bytes(data)
            with patch('sign_monkeymux_assets.subprocess.run', side_effect=codesign):
                sign_assets(self.assets, '1.2.3', cache, reuse=reuse)
            self.assertEqual(sum('--sign' in cmd for cmd in commands), 0 if reuse else 2)
            self.assertEqual(sum('--verify' in cmd for cmd in commands), 2)
            verify(self.assets, '1.2.3')
            self.assertFalse(self.stamp.exists())
            manifest = json.loads((self.assets / 'manifest.json').read_text())
            helpers = read_helpers(self.assets, manifest)
            for old, new in zip(self.manifest['entries'], manifest['entries']):
                platform = new['platform']
                if platform.startswith('darwin-'):
                    self.assertEqual(new['macosSigningIdentifier'], IDENTIFIER)
                    self.assertEqual(helpers[platform], self.helpers[platform] + b' signed')
                else:
                    self.assertEqual(old['sha256'], new['sha256'])
                    self.assertNotIn('macosSigningIdentifier', new)
                    self.assertEqual(helpers[platform], self.helpers[platform])
                # Every helper after the grown one moves.
                moved = len(b' signed') if platform.startswith('windows-') else 0
                self.assertEqual(new['offset'], old['offset'] + moved)

    def test_packing_is_deterministic(self):
        write_helpers(self.assets, '1.2.3', dict(reversed(self.helpers.items())))
        for relative, data in self.payloads.items():
            self.assertEqual((self.assets / relative).read_bytes(), data)
        self.assertEqual(json.loads((self.assets / 'manifest.json').read_text()), self.manifest)

    def test_one_replaced_helper_keeps_the_others_and_their_fields(self):
        self.manifest['entries'][0]['macosSigningIdentifier'] = IDENTIFIER
        first = self.manifest['entries'][0]['platform']
        self.helpers['darwin-arm64'] = b'other'
        write_helpers(self.assets, '1.2.3', self.helpers, self.manifest['entries'])
        manifest, helpers = verify(self.assets, '1.2.3')
        self.assertEqual(helpers, self.helpers)
        self.assertEqual([e['platform'] for e in manifest['entries']
                          if 'macosSigningIdentifier' in e], [first])

    def test_the_layout_with_one_gzip_file_per_helper_is_still_readable(self):
        old = self.root / 'old/assets/monkeymux'
        entries = []
        for platform, data in self.helpers.items():
            payload = old / f'bin/{platform}/monkeymux.gz'
            payload.parent.mkdir(parents=True)
            payload.write_bytes(gzip.compress(data))
            entries.append({'platform': platform, 'asset': f'assets/monkeymux/bin/{platform}/monkeymux.gz',
                            'encoding': 'gzip', 'size': len(data),
                            'sha256': hashlib.sha256(data).hexdigest()})
        (old / 'manifest.json').write_text(json.dumps({'version': '1.2.3', 'entries': entries}))
        self.assertEqual(verify(old, '1.2.3')[1], self.helpers)
        # Signing reads it, but a build must not reuse it: the app would not
        # find the archives it bundles.
        script = Path(__file__).resolve().parents[2] / 'scripts/verify_monkeymux_assets.py'
        for assets, code in [(old, 1), (self.assets, 0)]:
            result = subprocess.run([sys.executable, script, assets, '1.2.3'], capture_output=True)
            self.assertEqual(result.returncode, code)
        payload.write_bytes(gzip.compress(b'other'))
        with self.assertRaises(ValueError):
            verify(old, '1.2.3')

    def test_helpers_that_swapped_names_are_rejected(self):
        entries = {e['platform']: e for e in self.manifest['entries']}
        entries['linux-amd64']['platform'] = 'darwin-amd64'
        entries['darwin-amd64']['platform'] = 'linux-amd64'
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, 'order'):
            verify(self.assets, '1.2.3')

    def test_all_members_must_name_the_digest_of_their_archive(self):
        self.manifest['entries'][1]['archiveSha256'] = '0' * 64
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, 'archive digest'):
            verify(self.assets, '1.2.3')

    def test_rejects_sizes_before_decompressing(self):
        self.manifest['entries'][0]['size'] = 1 << 40
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, 'fill their archive'):
            verify(self.assets, '1.2.3')

    def test_damaged_archives_are_rejected(self):
        archive = self.assets / 'bin/helpers-amd64.xz'
        data = archive.read_bytes()
        flipped = bytearray(data)
        flipped[len(data) // 2] ^= 0xFF
        for name, damaged in [('truncated', data[:-20]), ('flipped', bytes(flipped)),
                              ('trailing data', data + data), ('empty', b''),
                              ('other CPU', self.payloads[Path('bin/helpers-arm64.xz')])]:
            with self.subTest(name):
                archive.write_bytes(damaged)
                with self.assertRaises(ValueError):
                    verify(self.assets, '1.2.3')

    def test_invalid_signature_aborts_before_publishing_either_architecture(self):
        original = (self.assets / 'manifest.json').read_bytes()
        failure = subprocess.CalledProcessError(3, 'codesign')
        with patch('sign_monkeymux_assets.subprocess.run', side_effect=[None, None, None, failure]):
            with self.assertRaises(subprocess.CalledProcessError):
                sign_assets(self.assets, '1.2.3', self.root / 'signed')
        self.assertEqual((self.assets / 'manifest.json').read_bytes(), original)
        self.assertTrue(self.stamp.exists())
        verify(self.assets, '1.2.3')

    def test_valid_cache_skips_go_entirely(self):
        result = self.builder()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('assets are current', result.stdout)

    def test_all_build_inputs_invalidate_the_fingerprint(self):
        before = self.base_fingerprint
        paths = ['remote/monkeymux/main.go', 'remote/monkeymux/go.sum',
                 'remote/monkeymux/go.mod', 'remote/monkeymux/conpty/payload.dll',
                 'remote/monkeymux/monkeymux-version.sh',
                 'scripts/build_monkeymux_assets.sh', 'scripts/verify_monkeymux_assets.py']
        for path in paths:
            with self.subTest(path=path):
                target = self.root / path
                original = target.read_bytes()
                target.write_bytes(original + b'\n# modified input\n')
                try:
                    self.assertNotEqual(before, self.fingerprint())
                finally:
                    target.write_bytes(original)

    def test_unreadable_version_fails_instead_of_building_a_placeholder(self):
        (self.remote / 'monkeymux-version.sh').write_text('echo broken >&2\nexit 3\n')
        manifest = (self.assets / 'manifest.json').read_text()
        result = self.builder('--force')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('broken', result.stderr)
        self.assertNotIn('compile requested', result.stderr)
        self.assertEqual((self.assets / 'manifest.json').read_text(), manifest)

    def test_go_test_edits_do_not_invalidate_the_fingerprint(self):
        before = self.base_fingerprint
        test = self.remote / 'main_test.go'
        for content in ['package main\n', 'package main\n// changed test\n']:
            test.write_text(content)
            self.assertEqual(before, self.fingerprint())
        self.assertEqual(self.builder().returncode, 0)

    def test_conpty_files_remain_packaged_even_with_test_or_documentation_names(self):
        before = self.base_fingerprint
        for name in ['payload_test.go', 'README.md']:
            with self.subTest(name=name):
                extra = self.remote / 'conpty' / name
                extra.write_text('packaged input')
                try:
                    self.assertNotEqual(before, self.fingerprint())
                finally:
                    extra.unlink()

    def test_app_only_edits_and_checkout_location_do_not_invalidate(self):
        before = self.base_fingerprint
        (self.root / 'lib').mkdir()
        (self.root / 'lib/main.dart').write_text('changed app')
        (self.remote / 'README.md').write_text('changed documentation')
        self.assertEqual(before, self.fingerprint())
        clone = self.root / 'another-checkout'
        shutil.copytree(self.root / 'scripts', clone / 'scripts')
        shutil.copytree(self.root / 'remote', clone / 'remote')
        result = subprocess.check_output(['bash', str(clone / 'scripts/build_monkeymux_assets.sh'),
                                          '--print-fingerprint'], text=True)
        self.assertEqual(before, result.strip())

    def test_missing_stamp_missing_payload_and_corruption_request_a_rebuild(self):
        payload = self.assets / 'bin/helpers-amd64.xz'
        for scenario in ['stamp', 'missing', 'corrupt']:
            with self.subTest(scenario=scenario):
                self.stamp.write_text(self.base_fingerprint + '\n')
                for relative, data in self.payloads.items():
                    dest = self.assets / relative
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_bytes(data)
                if scenario == 'stamp':
                    self.stamp.unlink()
                elif scenario == 'missing':
                    payload.unlink()
                else:
                    payload.write_bytes(b'corrupt compressed file')
                result = self.builder()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('compile requested', result.stderr)
                self.assertFalse(self.stamp.exists())

    def test_stale_input_stamp_requests_a_rebuild(self):
        (self.remote / 'main.go').write_text('package main\n// changed\n')
        result = self.builder()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('compile requested', result.stderr)
        self.assertFalse(self.stamp.exists())

    def test_local_cross_worktree_cache_restores_valid_and_rejects_corrupt_or_ci(self):
        # Seed a valid entry in the shared local cache directory.
        cached = self.local_cache / self.base_fingerprint
        shutil.copytree(self.assets, cached)

        # Wipe checkout assets (simulating a brand-new git worktree).
        shutil.rmtree(self.assets)
        env_enabled = {**self.env, 'MONKEYMUX_LOCAL_CACHE': '1', 'CI': ''}
        resumed = self.builder(env=env_enabled)
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertIn('local cache', resumed.stdout)
        verify(self.assets, '1.2.3')
        self.assertEqual(self.stamp.read_text().strip(), self.base_fingerprint)

        # --force must bypass the local cache and request compilation.
        forced = self.builder('--force', env=env_enabled)
        self.assertNotEqual(forced.returncode, 0)
        self.assertIn('compile requested', forced.stderr)

        # CI=true must ignore the local cache and request compilation.
        shutil.rmtree(self.assets)
        ci_res = self.builder(env={**env_enabled, 'CI': 'true'})
        self.assertNotEqual(ci_res.returncode, 0)
        self.assertIn('compile requested', ci_res.stderr)

        # Corrupt local cache entry must be rejected and fall back to compile.
        (cached / 'bin/helpers-amd64.xz').write_bytes(b'corrupt')
        corrupt_res = self.builder(env=env_enabled)
        self.assertNotEqual(corrupt_res.returncode, 0)
        self.assertIn('compile requested', corrupt_res.stderr)

    def test_manifest_version_hash_size_and_target_set_are_checked(self):
        for scenario in ['version', 'hash', 'size', 'offset', 'duplicate', 'encoding', 'path']:
            with self.subTest(scenario=scenario):
                original = json.loads(json.dumps(self.manifest))
                if scenario == 'version':
                    self.manifest['version'] = '0.0.0'
                elif scenario == 'hash':
                    self.manifest['entries'][0]['sha256'] = '0' * 64
                elif scenario == 'size':
                    self.manifest['entries'][0]['size'] += 1
                elif scenario == 'offset':
                    self.manifest['entries'][1]['offset'] -= 1
                elif scenario == 'encoding':
                    self.manifest['entries'][0]['encoding'] = 'none'
                elif scenario == 'duplicate':
                    self.manifest['entries'][0] = self.manifest['entries'][1]
                else:
                    self.manifest['entries'][0]['asset'] = '../../outside'
                self.write_manifest()
                with self.assertRaises(ValueError):
                    verify(self.assets, '1.2.3')
                self.manifest = original
                self.write_manifest()


def windows_executable(zeroed):
    """The headers of an executable whose variables outgrow its file by ``zeroed`` bytes."""
    sections = [(b'.text', 0x1000, 0x1200), (b'.data', 0x800 + zeroed, 0x800)]
    data = b'MZ'.ljust(0x3C, b'\0') + struct.pack('<I', 0x80)
    data = data.ljust(0x80, b'\0') + b'PE\0\0' + struct.pack('<HHIIIHH', 0x8664, len(sections), 0, 0, 0, 240, 0)
    data += bytes(240)
    for name, in_memory, in_file in sections:
        data += struct.pack('<8sIIIIIIHHI', name, in_memory, 0x1000, in_file, 0x400, 0, 0, 0, 0, 0)
    return data


class GoEditsTest(unittest.TestCase):
    SOURCE = 'src/crypto/internal/fips140/drbg/entropy_fips140.go'

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def overlay(self, text):
        source = self.root / 'go' / self.SOURCE
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_text(text, encoding='utf-8')
        write_go_overlay(self.root / 'go', self.root)
        self.assertEqual(source.read_text(encoding='utf-8'), text)
        replace = json.loads((self.root / 'overlay.json').read_text(encoding='utf-8'))['Replace']
        return replace.get(str(source)), replace

    def test_the_buffer_becomes_an_allocation_at_first_use(self):
        edited, _ = self.overlay(
            'package drbg\n\nimport entropy "crypto/internal/entropy/v1.0.0"\n\n'
            '// memory is shared.\nvar memory entropy.ScratchBuffer\n\nfunc getEntropy() {\n'
            '\tentropy.Seed(&memory)\n\tentropy.Seed(&memory)\n}\n')
        self.assertEqual(
            Path(edited).read_text(encoding='utf-8'),
            'package drbg\n\nimport entropy "crypto/internal/entropy/v1.0.0"\nimport "sync"\n\n'
            '// memory is shared.\nvar memory = sync.OnceValue(func() *entropy.ScratchBuffer '
            '{ return new(entropy.ScratchBuffer) })\n\nfunc getEntropy() {\n'
            '\tentropy.Seed(memory())\n\tentropy.Seed(memory())\n}\n')

    def test_a_go_with_another_file_is_left_alone(self):
        whole = ''.join(old for old, _ in GO_EDITS[self.SOURCE])
        self.assertEqual(len(self.overlay(whole)[1]), 1)
        for old, _ in GO_EDITS[self.SOURCE]:
            with self.subTest(missing=old):
                self.assertEqual(self.overlay(whole.replace(old, ''))[1], {})
        write_go_overlay(self.root / 'no-go', self.root)
        self.assertEqual(json.loads((self.root / 'overlay.json').read_text()), {'Replace': {}})

    def test_wake_notices_are_requested_after_a_second(self):
        name = 'src/runtime/os_windows.go'
        source = self.root / 'go' / name
        source.parent.mkdir(parents=True)
        declared = 'func monitorSuspendResume() {\n\tregister()\n}\n'
        source.write_text(declared + '\nfunc goenvs() {\n\tother()\n\n\tmonitorSuspendResume()\n}\n')
        self.assertEqual(write_go_overlay(self.root / 'go', self.root), [self.SOURCE])
        self.assertEqual(
            (self.root / 'os_windows.go').read_text(),
            declared + '\nfunc goenvs() {\n\tother()\n}\n\nfunc init() {\n\tgo func() {\n'
            '\t\ttimeSleep(1e9)\n\t\tsystemstack(monitorSuspendResume)\n\t}()\n}\n')
        source.write_text(declared)
        self.assertEqual(write_go_overlay(self.root / 'go', self.root), [self.SOURCE, name])

    def test_a_windows_helper_with_the_buffer_is_not_packed(self):
        for platform in PLATFORMS:
            (self.root / platform).mkdir()
            (self.root / platform / 'monkeymux').write_bytes(windows_executable(MAX_WINDOWS_ZEROED_BYTES))
        assets = self.root / 'assets'
        pack(self.root, assets, '1.2.3')
        verify(assets, '1.2.3')
        for platform in ('windows-amd64', 'windows-arm64'):
            with self.subTest(platform=platform):
                helper = self.root / platform / 'monkeymux'
                helper.write_bytes(windows_executable(32 << 20))
                with self.assertRaisesRegex(SystemExit, f'{platform} helper has 32 MB of zeroed variables'):
                    pack(self.root, self.root / 'other', '1.2.3')
                self.assertFalse((self.root / 'other').exists())
                helper.write_bytes(windows_executable(0))


class SignedMacHelpersTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform == 'darwin' and os.getenv('MONKEYMUX_SIGNED_TEST_CACHE'),
                         'requires the macOS release fixture')
    def test_repack_preserves_both_developer_id_signatures(self):
        cache = Path(os.environ['MONKEYMUX_SIGNED_TEST_CACHE'])
        original = ROOT / 'assets/monkeymux'
        manifest = json.loads((original / 'manifest.json').read_text())
        version = manifest['version']
        expected = read_helpers(original, manifest)
        signed = {}
        for entry in manifest['entries']:
            if entry['platform'].startswith('darwin-'):
                binary = cache / entry['sha256'] / 'monkeymux'
                if not binary.is_file():
                    self.skipTest('No release signature for this exact build')
                signed[entry['platform']] = binary.read_bytes()
        self.assertEqual(set(signed), {'darwin-arm64', 'darwin-amd64'})
        with tempfile.TemporaryDirectory() as scratch:
            work = Path(scratch)
            assets = work / 'monkeymux'
            shutil.copytree(original, assets)
            sign_assets(assets, version, cache, reuse=True)
            _, result = verify(assets, version)
            expected.update(signed)
            self.assertTrue(result == expected, 'repacking changed executable bytes')
            for platform in signed:
                unpacked = work / platform
                unpacked.write_bytes(result[platform])
                unpacked.chmod(0o700)
                verify_signature(unpacked)


if __name__ == '__main__':
    unittest.main()
