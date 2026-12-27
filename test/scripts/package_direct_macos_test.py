"""Exercise direct Mac packaging without Apple credentials or Xcode."""

import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import package_direct_macos as package


class DirectMacTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.app = self.root / package.APP
        self.contents = self.app / 'Contents'
        for name in ('MacOS/MonkeySSH', 'Helpers/monkeyssh-update',
                     'Frameworks/App.framework/App', 'Frameworks/FlutterMacOS.framework/FlutterMacOS',
                     'Frameworks/Example.framework/Versions/A/Library.dylib'):
            file = self.contents / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(b'fixture')
            file.chmod(0o755)
        self.plist = self.contents / 'Info.plist'
        self.info = dict(CFBundleIdentifier=package.IDENTIFIER, CFBundleExecutable='MonkeySSH',
                         CFBundleShortVersionString='1.2.3', CFBundleVersion='456')
        self.plist.write_bytes(plistlib.dumps(self.info))

    def test_packager_and_updater_require_the_same_identity(self):
        updater = (ROOT / 'desktop/updater/install_darwin.go').read_text()
        self.assertIn(package.REQUIREMENT, updater)
        self.assertIn(package.APP, updater)
        build = (ROOT / 'scripts/build_direct_macos.sh').read_text()
        self.assertIn(package.IDENTIFIER, build)
        self.assertIn(package.APP, build)
        for flag in ['MONKEYSSH_DIRECT_MAC', 'MONKEYSSH_DESKTOP_UPDATES']:
            self.assertIn(f'--dart-define={flag}=true', build)

    def test_only_the_versioned_direct_bundle_can_be_signed(self):
        with mock.patch.object(package, 'run') as run:
            package.validate(self.app, '1.2.3', '456')
            self.assertEqual(run.call_count, 4)
            for call in run.call_args_list:
                self.assertEqual(call.args[-3:], ('-verify_arch', 'arm64', 'x86_64'))
            for field, wrong in [('CFBundleIdentifier', 'xyz.depollsoft.monkeyssh'),
                                 ('CFBundleShortVersionString', '1.2.2'), ('CFBundleVersion', '455')]:
                self.plist.write_bytes(plistlib.dumps({**self.info, field: wrong}))
                with self.assertRaises(ValueError):
                    package.validate(self.app, '1.2.3', '456')
            self.plist.write_bytes(plistlib.dumps(self.info))
            (self.contents / 'embedded.provisionprofile').touch()
            with self.assertRaises(ValueError):
                package.validate(self.app, '1.2.3', '456')

    def test_seals_nested_code_first_and_keeps_store_entitlements_separate(self):
        direct = plistlib.loads(package.ENTITLEMENTS.read_bytes())
        store = plistlib.loads((package.ENTITLEMENTS.parent / 'Release.entitlements').read_bytes())
        self.assertTrue(store['com.apple.security.app-sandbox'])
        self.assertNotIn('com.apple.security.app-sandbox', direct)
        self.assertTrue(direct['com.apple.security.device.camera'])
        self.assertTrue(direct['com.apple.security.device.audio-input'])
        self.assertNotIn('com.apple.security.get-task-allow', direct)
        with mock.patch.object(package, 'run') as run:
            package.sign_app(self.app)
        signed = [c.args for c in run.call_args_list if '--sign' in c.args]
        names = [cmd[-1].name for cmd in signed]
        self.assertLess(names.index('Library.dylib'), names.index('Example.framework'))
        self.assertEqual(names[-2:], ['monkeyssh-update', package.APP])
        for cmd in signed:
            self.assertIn('--timestamp', cmd)
            self.assertIn('runtime', cmd)
            self.assertNotIn('--deep', cmd)
            self.assertEqual('--entitlements' in cmd, cmd[-1] == self.app)
        self.assertIn('-R=' + package.REQUIREMENT, run.call_args.args)
        self.assertIn(package.TEAM, package.REQUIREMENT)

    def test_waits_for_acceptance_before_stapling_or_creating_a_disk_image(self):
        env = dict(APP_STORE_CONNECT_API_KEY_CONTENT='fixture',
                   APP_STORE_CONNECT_API_KEY_ID='test', APP_STORE_CONNECT_API_ISSUER_ID='test')
        for status, expected in [('Invalid', 0), ('Accepted', 2)]:
            with self.subTest(status=status), mock.patch.dict(os.environ, env), \
                    mock.patch.object(package, 'validate'), mock.patch.object(package, 'sign_app'), \
                    mock.patch.object(Path, 'symlink_to'), \
                    mock.patch.object(package, 'run') as run, mock.patch.object(subprocess, 'run') as submit:
                submit.return_value.stdout = '{"status":"' + status + '"}'
                def build():
                    package.package(self.root / 'unsigned.zip', self.root / 'out', '1.2.3', '456')
                if expected:
                    build()
                else:
                    self.assertRaises(RuntimeError, build)
                self.assertEqual(submit.call_count, max(expected, 1))
                for call in submit.call_args_list:
                    cmd = call.args[0]
                    self.assertEqual(cmd[:3], ['xcrun', 'notarytool', 'submit'])
                    self.assertIn('--wait', cmd)
                    self.assertNotIn('fixture', cmd)
                    self.assertFalse(cmd[cmd.index('--key') + 1].exists())
                cmds = [c.args for c in run.call_args_list]
                for action in ['staple', 'validate']:
                    self.assertEqual(sum(c[:3] == ('xcrun', 'stapler', action) for c in cmds), expected)
                self.assertEqual(any(c[0] == '/usr/bin/hdiutil' for c in cmds), bool(expected))


if __name__ == '__main__':
    unittest.main()
