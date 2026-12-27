#!/usr/bin/env python3
"""Developer ID distribution of MonkeySSH Direct, independent of StoreKit."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

from sign_monkeymux_assets import TEAM

APP = 'MonkeySSH Direct.app'
IDENTIFIER = 'xyz.depollsoft.monkeyssh.direct'
IDENTITY = 'Developer ID Application'
REQUIREMENT = (
    f'identifier "{IDENTIFIER}" and anchor apple generic '
    'and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
    'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
    f'and certificate leaf[subject.OU] = "{TEAM}"'
)
ENTITLEMENTS = Path(__file__).resolve().parents[1] / 'macos/Runner/Direct.entitlements'


def run(*command):
    subprocess.run(command, check=True)


def validate(app, version, number):
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    expected = {
        'CFBundleIdentifier': IDENTIFIER,
        'CFBundleExecutable': 'MonkeySSH',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': number,
    }
    if any(info.get(key) != value for key, value in expected.items()):
        raise ValueError('Unexpected direct Mac identity or version')
    if (app / 'Contents/embedded.provisionprofile').exists():
        raise ValueError('A direct Mac package cannot contain a store profile')
    for relative in ['MacOS/MonkeySSH', 'Helpers/monkeyssh-update',
                     'Frameworks/App.framework/App', 'Frameworks/FlutterMacOS.framework/FlutterMacOS']:
        binary = app / 'Contents' / relative
        # Frameworks are loaded as libraries. Only launched programs need +x.
        if not binary.is_file() or (not relative.startswith('Frameworks/') and not os.access(binary, os.X_OK)):
            raise ValueError(f'Missing executable {relative}')
        run('/usr/bin/lipo', binary, '-verify_arch', 'arm64', 'x86_64')


def sign_app(app):
    # Sign nested executables before their containing frameworks and seal
    # the outer app last. Only the GUI executable gets resource permissions.
    sign = ['/usr/bin/codesign', '--force', '--timestamp', '--options', 'runtime',
            '--sign', IDENTITY]
    contents = app / 'Contents'
    for item in sorted(contents.rglob('*'), key=lambda p: len(p.parts), reverse=True):
        if item.is_symlink():
            continue
        if item.is_dir() and item.suffix in ('.framework', '.app', '.xpc', '.appex'):
            run(*sign, item)
        elif item.is_file() and item.suffix in ('.dylib', '.so'):
            run('/usr/bin/lipo', item, '-verify_arch', 'arm64', 'x86_64')
            run(*sign, item)
    run(*sign, '--identifier', IDENTIFIER + '.updater', contents / 'Helpers/monkeyssh-update')
    run(*sign, '--entitlements', ENTITLEMENTS, app)
    run('/usr/bin/codesign', '--verify', '--strict', '--deep', '-R=' + REQUIREMENT, app)


def notarize(file, credentials):
    result = subprocess.run(
        ['xcrun', 'notarytool', 'submit', file, *credentials,
         '--wait', '--timeout', '10m', '--output-format', 'json'],
        stdout=subprocess.PIPE, check=True)
    submission = json.loads(result.stdout)
    if submission.get('status') != 'Accepted':
        raise RuntimeError(f"Notarization failed for {file.name}, submission {submission.get('id')}")


def staple(path):
    run('xcrun', 'stapler', 'staple', path)
    run('xcrun', 'stapler', 'validate', path)


def package(archive, output, version, number):
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version) or not re.fullmatch(r'[1-9][0-9]*', number):
        raise ValueError('Expected release version and build number')
    output.mkdir(parents=True, exist_ok=True)
    dmg = output / f'MonkeySSH-{version}-macos-universal.dmg'
    with tempfile.TemporaryDirectory() as folder:
        work = Path(folder)
        # The existing team API key is used only for Apple's notary service.
        key = work / 'AuthKey.p8'
        key.write_text(os.environ.pop('APP_STORE_CONNECT_API_KEY_CONTENT').replace('\\n', '\n'))
        key.chmod(0o600)
        credentials = ['--key', key, '--key-id', os.environ['APP_STORE_CONNECT_API_KEY_ID'],
                       '--issuer', os.environ['APP_STORE_CONNECT_API_ISSUER_ID']]
        root = work / 'volume'
        root.mkdir()
        run('/usr/bin/ditto', '-x', '-k', archive, root)
        app = root / APP
        validate(app, version, number)
        sign_app(app)
        # Staple the app itself so it also passes the updater's Gatekeeper
        # check after it has been copied off the disk image.
        signed = work / 'signed.zip'
        run('/usr/bin/ditto', '-c', '-k', '--keepParent', app, signed)
        notarize(signed, credentials)
        staple(app)
        run('/usr/sbin/spctl', '--assess', '--type', 'execute', app)

        (root / 'Applications').symlink_to('/Applications')
        run('/usr/bin/hdiutil', 'create', '-volname', 'MonkeySSH Direct', '-format', 'UDZO',
            '-fs', 'HFS+', '-srcfolder', root, dmg)
        run('/usr/bin/codesign', '--sign', IDENTITY, '--timestamp',
            '--identifier', IDENTIFIER + '.dmg', dmg)
        notarize(dmg, credentials)
        staple(dmg)
        run('/usr/bin/codesign', '--verify', '--strict', dmg)
        run('/usr/sbin/spctl', '--assess', '--type', 'open', '--context', 'context:primary-signature', dmg)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('version')
    parser.add_argument('number')
    args = parser.parse_args()
    package(args.archive, args.output, args.version, args.number)
