"""Regression coverage for skipped jobs, native inputs, and shallow diffs."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import ci_changes as changes


class ClassificationTest(unittest.TestCase):
    def assert_platforms(self, paths, platforms):
        result = changes.classify(paths)
        self.assertEqual({p for p in changes.PLATFORMS if result[p]}, set(platforms))
        return result

    def test_documentation_is_a_noop(self):
        self.assertFalse(any(changes.classify(['README.md', 'docs/setup.md']).values()))

    def test_dart_changes_keep_analyzer_and_tests_without_native_builds(self):
        for path in ['lib/main.dart', 'test/widget/example_test.dart', 'analysis_options.yaml',
                     'scripts/ci_test_timings.json']:
            with self.subTest(path=path):
                result = self.assert_platforms([path], [])
                self.assertTrue(result['run_check'])

    def test_monkeymux_cleanup_changes_run_windows_coverage(self):
        for path in [
            'lib/domain/services/monkeymux_installer_service.dart',
            'lib/domain/services/monkeymux_windows_cleanup.dart',
            'lib/domain/services/windows_remote_powershell.dart',
            'test/domain/services/monkeymux_installer_service_test.dart',
            'test/domain/services/monkeymux_windows_cleanup_test.dart',
        ]:
            with self.subTest(path=path):
                mac_test = 'monkeymux_installer_service' in path
                platforms = ['windows', 'macos'] if mac_test else ['windows']
                result = self.assert_platforms([path], platforms)
                self.assertEqual(result['macos_native'], mac_test)
                self.assertTrue(result['run_check'])
                self.assertFalse(result['go'])
                # These live outside windows/, but they are the reason the
                # Windows build runs, so they must survive the pull_request
                # gate that requires a native change.
                self.assertTrue(result['windows_native'])

    def test_windows_gating_inputs_reach_the_merge_queue_build_only(self):
        for path in sorted(changes.WINDOWS_GATING_INPUTS):
            with self.subTest(path=path):
                result = self.assert_platforms([path], ['windows'])
                # build-windows needs monkeymux-assets, which run_check enables.
                self.assertTrue(result['run_check'])
                self.assertFalse(result['windows_native'])

    def test_signed_helper_inputs_run_the_mac_build_on_pull_requests(self):
        for path in ('scripts/sign_monkeymux_assets.py', 'scripts/verify_monkeymux_assets.py',
                     'test/scripts/monkeymux_cache_test.py'):
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file(), path)
                result = self.assert_platforms([path], ['macos'])
                self.assertTrue(result['macos_native'])
                self.assertTrue(result['run_check'])
                self.assertTrue(result['tooling'])

    def test_native_pin_inputs_run_the_mac_build_on_pull_requests(self):
        for path in ('lib/data/security/pbkdf2_sha256.dart',
                     'test/data/security/pbkdf2_sha256_cases.dart'):
            with self.subTest(path=path):
                result = self.assert_platforms([path], ['macos'])
                self.assertTrue(result['run_check'])
                self.assertTrue(result['macos_native'])

    def test_ios_test_inputs_run_the_ios_build_on_pull_requests(self):
        for path in sorted(changes.IOS_TEST_INPUTS):
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file(), path)
                result = self.assert_platforms([path], ['ios'])
                # build-ios needs monkeymux-assets, which run_check enables.
                self.assertTrue(result['run_check'])
                self.assertTrue(result['ios_native'])

    def test_release_and_workflow_tooling_do_not_require_flutter(self):
        for path in [
            '.github/workflows/security.yml', '.github/actions/deployment-status/action.yml',
            '.github/dependabot.yml', 'scripts/validate_app_store_metadata.py',
            'scripts/generate_store_screenshots.py', 'store/scenes.json',
            'tool/store_demo_project/src/cart.js', 'test/scripts/preview_release_notes_test.rb',
            'Gemfile.lock', 'ios/fastlane/Fastfile',
            'ios/fastlane/metadata-production/en-US/description.txt',
            'android/fastlane/metadata-private/android/en-US/title.txt',
        ]:
            with self.subTest(path=path):
                result = self.assert_platforms([path], [])
                self.assertTrue(result['tooling'])
                self.assertFalse(result['run_check'])

    def test_each_native_platform_is_checked_in_isolation(self):
        for platform in changes.PLATFORMS:
            with self.subTest(platform=platform):
                result = self.assert_platforms([f'{platform}/native/source'], [platform])
                self.assertTrue(result['run_check'])
                self.assertEqual({p for p in changes.PLATFORMS if result[f'{p}_native']},
                                 {platform})

    def test_shared_dependencies_assets_and_ci_changes_build_every_platform(self):
        for path in [
            'pubspec.yaml', 'pubspec.lock', 'assets/version_codenames.json',
            '.github/workflows/ci.yml', 'scripts/ci_changes.py',
            'scripts/cache_sqlite3_native_assets.sh',
            'third_party/dartssh2/pubspec.yaml',
        ]:
            with self.subTest(path=path):
                result = self.assert_platforms([path], changes.PLATFORMS)
                self.assertTrue(result['run_check'])

    def test_cloud_functions_run_only_their_own_tests(self):
        for path in ['functions/src/index.ts', 'functions/package-lock.json',
                     'firebase.json', '.firebaserc']:
            with self.subTest(path=path):
                result = self.assert_platforms([path], [])
                self.assertTrue(result['functions'])
                self.assertFalse(result['run_check'])
                self.assertFalse(result['go'])
        # The deploy workflow is also workflow tooling, and ci.yml owns the job.
        for path in ['.github/workflows/deploy-functions.yml', '.github/workflows/ci.yml']:
            with self.subTest(path=path):
                result = changes.classify([path])
                self.assertTrue(result['functions'])
                self.assertTrue(result['tooling'])
        self.assertFalse(changes.classify(['docs/push-notifications.md'])['functions'])

    def test_firebase_config_action_builds_only_the_mobile_platforms(self):
        result = self.assert_platforms(['.github/actions/firebase-config/action.yml'],
                                       ['android', 'ios'])
        # The build jobs need monkeymux-assets, which run_check enables.
        self.assertTrue(result['run_check'])
        self.assertFalse(result['ios_native'])

    def test_shared_inputs_are_not_native_changes(self):
        # `<platform>` fires on shared inputs; `<platform>_native` must not, or
        # the pull_request gate on the Apple/Windows builds means nothing.
        for path in ['pubspec.yaml', 'pubspec.lock', 'assets/version_codenames.json',
                     '.github/workflows/ci.yml', 'scripts/ci_changes.py',
                     'third_party/xterm/lib/src/terminal.dart',
                     'ios/fastlane/Fastfile', 'macos/fastlane/Deliverfile']:
            with self.subTest(path=path):
                result = changes.classify([path])
                self.assertFalse(any(result[f'{p}_native'] for p in changes.PLATFORMS))

    def test_dependency_locks_are_flagged_for_apple_cache_warming(self):
        # These are exactly the files the Apple compilation cache keys hash, so
        # a push that moves one still warms build-ios/build-macos from main.
        for path, platforms in [
            ('pubspec.lock', changes.PLATFORMS),
            ('ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved', ['ios']),
            ('macos/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved', ['macos']),
        ]:
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).exists(), path)
                result = self.assert_platforms([path], platforms)
                self.assertTrue(result['deps'])
        for path in ['pubspec.yaml', 'lib/main.dart', 'ios/Runner/AppDelegate.swift']:
            with self.subTest(path=path):
                self.assertFalse(changes.classify([path])['deps'])

    def test_helper_inputs_run_go_and_dart_checks(self):
        # The binary is opaque to the app. Only the verifier also participates
        # in the Mac signing test, which checks the repacked executable.
        for path in [*changes.PAYLOAD_SCRIPTS, 'remote/monkeymux/go.mod',
                     'remote/monkeymux/conpty/ConPTY.dll', 'remote/monkeymux/main.go']:
            with self.subTest(path=path):
                platforms = ['macos'] if path == 'scripts/verify_monkeymux_assets.py' else []
                result = self.assert_platforms([path], platforms)
                self.assertTrue(result['go'])
                self.assertTrue(result['run_check'])

    def test_desktop_updater_go_changes_do_not_rebuild_the_remote_payload(self):
        for path in ['desktop/updater/main.go', 'desktop/updater/go.mod', 'desktop/updater/go.sum']:
            with self.subTest(path=path):
                result = self.assert_platforms([path], [])
                self.assertTrue(result['go'])
                self.assertFalse(result['run_check'])

    def test_daemon_tests_only_run_go_and_readme_is_documentation(self):
        for path in ['remote/monkeymux/main_test.go', 'remote/monkeymux/internal/example_test.go']:
            with self.subTest(path=path):
                result = self.assert_platforms([path], [])
                self.assertTrue(result['go'])
                self.assertFalse(result['run_check'])
        self.assertFalse(any(changes.classify(['remote/monkeymux/README.md']).values()))

    def test_daemon_packaging_exceptions_and_unknown_inputs_stay_conservative(self):
        for path in ['remote/monkeymux/conpty/example_test.go',
                     'remote/monkeymux/conpty/README.md', 'remote/monkeymux/unknown.input']:
            with self.subTest(path=path):
                result = self.assert_platforms([path], [])
                self.assertTrue(result['go'])
                self.assertTrue(result['run_check'])

    def test_mixed_daemon_and_application_changes_retain_their_coverage(self):
        result = self.assert_platforms(['remote/monkeymux/main_test.go', 'lib/main.dart'], [])
        self.assertTrue(result['go'])
        self.assertTrue(result['run_check'])
        result = self.assert_platforms(['remote/monkeymux/README.md', 'ios/native.swift'], ['ios'])
        self.assertFalse(result['go'])
        self.assertTrue(result['run_check'])
        result = self.assert_platforms(
            ['remote/monkeymux/main_test.go', 'remote/monkeymux/main.go'], [])
        self.assertTrue(result['go'])
        self.assertTrue(result['run_check'])

    def test_vendored_terminal_inputs_keep_test_coverage(self):
        for path in ['third_party/xterm/pubspec.yaml', 'third_party/xterm/pubspec.lock',
                     'third_party/xterm/lib/src/terminal.dart']:
            with self.subTest(path=path):
                result = changes.classify([path])
                self.assertTrue(result['run_check'])
                # terminal-test and esctest are gated on third_party alone: the
                # vendored package has no path dependency on lib/.
                self.assertTrue(result['third_party'])
        # ci.yml defines the terminal-test and esctest jobs and pins the SDK
        # they run on.
        self.assertTrue(changes.classify(['.github/workflows/ci.yml'])['third_party'])
        for path in ['lib/main.dart', 'test/widget/example_test.dart', 'pubspec.yaml',
                     'remote/monkeymux/main.go']:
            with self.subTest(path=path):
                self.assertFalse(changes.classify([path])['third_party'])


class GitDiffTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.git('init', '-q')
        self.git('config', 'user.email', 'ci-test@example.invalid')
        self.git('config', 'user.name', 'CI test')
        self.write('android/old.cpp', 'old source')
        self.git('add', '.')
        self.git('commit', '-qm', 'base')
        self.base = self.git('rev-parse', 'HEAD')

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.root, text=True).strip()

    def write(self, path, text):
        dest = self.root / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(text)

    def commit(self, path, text, message):
        self.write(path, text)
        self.git('add', '.')
        self.git('commit', '-qm', message)

    def has_commit(self, sha):
        return subprocess.run(['git', 'cat-file', '-e', f'{sha}^{{commit}}'], cwd=self.root,
                              capture_output=True).returncode == 0

    def shallow_clone(self):
        """Switch to a depth-2 clone, as actions/checkout leaves Detect Changes."""
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        clone = Path(temp.name) / 'clone'
        self.git('clone', '-q', '--depth=2', self.root.as_uri(), str(clone))
        self.root = clone
        self.assertFalse(self.has_commit(self.base))

    def classify(self, event='pull_request', base=None):
        output = self.root / 'output'
        output.write_text('')
        env = {
            **os.environ, 'EVENT_NAME': event,
            'PR_BASE_SHA': base or self.base, 'MG_BASE_SHA': base or self.base,
            'PUSH_BEFORE_SHA': base or self.base, 'HEAD_SHA': self.git('rev-parse', 'HEAD'),
            'GITHUB_OUTPUT': str(output),
        }
        subprocess.run([sys.executable, str(ROOT / 'scripts/ci_changes.py')],
                       cwd=self.root, env=env, check=True, capture_output=True)
        return dict(line.split('=') for line in output.read_text().splitlines())

    def test_pr_push_and_merge_group_diff_include_both_sides_of_a_rename(self):
        (self.root / 'docs').mkdir()
        self.git('mv', 'android/old.cpp', 'docs/old.cpp')
        self.git('commit', '-qm', 'move')
        for event in ['pull_request', 'merge_group', 'push']:
            with self.subTest(event=event):
                result = self.classify(event)
                self.assertEqual(result['android'], 'true')
                self.assertEqual(result['ios'], 'false')

    def test_pull_request_diffs_the_merge_commit_against_its_first_parent(self):
        # GitHub's refs/pull/N/merge is "Merge <head> into <base>" with the
        # current base branch as its first parent, while pull_request.base.sha
        # (self.base here) can be an older main commit. Main's newer native
        # change is not the PR's, and a depth-2 checkout that lacks the stale
        # base must not fall back to every Apple and Windows build.
        trunk = self.git('rev-parse', '--abbrev-ref', 'HEAD')
        self.git('checkout', '-qb', 'feature')
        self.commit('lib/feature.dart', 'feature', 'feature')
        self.git('checkout', '-q', trunk)
        self.commit('ios/Runner/Moved.swift', 'main moved on', 'main moved on')
        self.git('merge', '-q', '--no-ff', '--no-edit', 'feature')
        expected = {'run_check': 'true', 'ios': 'false', 'ios_native': 'false',
                    'macos_native': 'false', 'windows_native': 'false', 'third_party': 'false'}
        for shallow in [False, True]:
            with self.subTest(shallow=shallow):
                if shallow:
                    self.shallow_clone()
                result = self.classify()
                self.assertEqual({name: result[name] for name in expected}, expected)

    def test_push_fetches_a_before_commit_the_shallow_checkout_lacks(self):
        # The merge queue can land several PRs in one push, which moves main by
        # more commits than the depth-2 checkout holds.
        for index in range(3):
            self.commit('lib/feature.dart', str(index), f'landed PR {index}')
        self.shallow_clone()
        result = self.classify('push')
        self.assertEqual(result['run_check'], 'true')
        self.assertEqual(result['deps'], 'false')
        self.assertEqual(result['ios'], 'false')
        self.assertTrue(self.has_commit(self.base))
        self.assertEqual(self.git('rev-parse', '--is-shallow-repository'), 'true')

    def test_daemon_renames_classify_both_old_and_new_paths(self):
        # The payload never triggers the platform builds, so `run_check` and the
        # platform outputs diverge for every packaged daemon input.
        for source, target, run_check, go in [
            ('main.go', 'main_test.go', True, True),
            ('main_test.go', 'main.go', True, True),
            ('main_test.go', 'renamed_test.go', False, True),
            ('README.md', 'unknown.input', True, True),
            ('README.md', '../../docs/daemon.md', False, False),
        ]:
            with self.subTest(source=source, target=target):
                self.write('remote/monkeymux/' + source, 'fixture')
                self.git('add', '.')
                self.git('commit', '-qm', 'daemon input')
                base = self.git('rev-parse', 'HEAD')
                dest = self.root / 'remote/monkeymux' / target
                dest.parent.mkdir(parents=True, exist_ok=True)
                self.git('mv', 'remote/monkeymux/' + source, str(dest))
                self.git('commit', '-qm', 'rename daemon input')
                result = self.classify(base=base)
                self.assertEqual(result['go'], str(go).lower())
                self.assertEqual(result['run_check'], str(run_check).lower())
                for output in changes.PLATFORMS:
                    self.assertEqual(result[output], 'false')

    def resolve_security_commits(self, base, head):
        script = subprocess.check_output(['ruby', '-ryaml', '-e',
            "puts YAML.load_file(ARGV[0])['jobs']['dependency-review']['steps'].find { |s| s['id'] == 'comparison' }['run']",
            str(ROOT / '.github/workflows/security.yml')], text=True)
        output = self.root / 'security-output'
        output.write_text('')
        result = subprocess.run(['bash', '-e', '-c', script], cwd=self.root, capture_output=True,
                                text=True, env={**os.environ, 'BASE_SHA': base, 'HEAD_SHA': head,
                                                'GH_TOKEN': '', 'GITHUB_OUTPUT': str(output)})
        return result, dict(line.split('=', 1) for line in output.read_text().splitlines())

    def test_security_fetches_older_before_commit_in_shallow_multicommit_push(self):
        self.write('pubspec.lock', 'changed dependency')
        self.git('add', '.')
        self.git('commit', '-qm', 'dependency update')
        for index in range(3):
            self.write('docs/new.md', str(index))
            self.git('add', '.')
            self.git('commit', '-qm', 'documentation update')
        origin = self.root
        clone = origin / 'shallow'
        self.git('clone', '--depth=2', origin.as_uri(), str(clone))
        self.root = clone
        self.assertEqual(self.git('rev-parse', '--is-shallow-repository'), 'true')
        self.assertNotEqual(subprocess.run(['git', 'cat-file', '-e', self.base], cwd=clone,
                                          capture_output=True).returncode, 0)
        head = self.git('rev-parse', 'HEAD')
        result, outputs = self.resolve_security_commits(self.base, head)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs, {'base': self.base, 'head': head})
        self.assertEqual(self.git('diff', '--name-only', outputs['base'], outputs['head']).splitlines(),
                         ['docs/new.md', 'pubspec.lock'])
        self.assertEqual(self.classify('push')['run_check'], 'true')
        self.assertEqual(self.git('rev-parse', '--is-shallow-repository'), 'true')
        # A head that arrived after checkout must also be fetched explicitly.
        self.root = origin
        self.write('Gemfile.lock', 'another dependency')
        self.git('add', 'Gemfile.lock')
        self.git('commit', '-qm', 'new head')
        next_head = self.git('rev-parse', 'HEAD')
        self.root = clone
        result, outputs = self.resolve_security_commits(head, next_head)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git('diff', '--name-only', outputs['base'], outputs['head']), 'Gemfile.lock')
        result, _ = self.resolve_security_commits('f' * 40, next_head)
        self.assertNotEqual(result.returncode, 0)

    def test_security_first_push_resolves_parent_or_has_no_baseline(self):
        result, outputs = self.resolve_security_commits('0' * 40, self.base)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs['base'], '')
        self.write('README.md', 'documentation')
        self.git('add', '.')
        self.git('commit', '-qm', 'second commit')
        result, outputs = self.resolve_security_commits('0' * 40, self.git('rev-parse', 'HEAD'))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs['base'], self.base)

    def test_nul_separation_prevents_newlines_in_names_from_inventing_paths(self):
        self.write('docs/newline\nlib/fake.dart', 'documentation')
        self.git('add', '.')
        self.git('commit', '-qm', 'newline')
        # It is a .dart path, so analysis is conservative, but it must not
        # invent a native path from the newline inside a single filename.
        result = self.classify()
        self.assertEqual(result['android'], 'false')
        self.assertEqual(result['go'], 'false')

    def test_missing_shallow_base_and_first_push_fail_open(self):
        for base in ['0' * 40, 'f' * 40]:
            self.assertEqual(set(self.classify('push', base).values()), {'true'})

    def test_empty_diff_skips_every_job(self):
        self.assertEqual(set(self.classify().values()), {'false'})


@unittest.skipUnless(sys.platform.startswith('linux'), 'Ubuntu runner packages')
class ZshInstallTest(unittest.TestCase):
    def test_failed_extraction_retries_even_when_zpty_already_works(self):
        # All package and installation commands are stand-ins. The module probe
        # succeeds on every attempt, like an older installed copy.
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / 'old.deb').touch()
            installer = (ROOT / 'scripts/ci_install_zsh.sh').read_text().replace('/bin/zsh -c', 'true -c')
            helpers = """
sudo() {
  if [ "$1" = tar ]; then cat >/dev/null; fi
}
dpkg-deb() {
  echo "$2" >> attempts
  [[ "$2" != *old.deb ]]
}
apt-get() { touch new.deb; }
"""
            subprocess.run(['bash', '-c', helpers + installer, 'test', str(root)], cwd=root, check=True)
            self.assertEqual([Path(line).name for line in (root / 'attempts').read_text().splitlines()],
                             ['old.deb', 'new.deb'])


class WorkflowContractsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        script = "require 'yaml'; require 'json'; puts JSON.generate(ARGV.to_h { |f| [File.basename(f), YAML.load_file(f)] })"
        cls.workflows = json.loads(subprocess.check_output(
            ['ruby', '-e', script, *map(str, (ROOT / '.github/workflows').glob('*.yml'))],
            text=True,
        ))

    def test_apple_cache_keys_limits_and_save_conditions(self):
        actions = json.loads(subprocess.check_output(['ruby', '-ryaml', '-rjson', '-e',
            'puts JSON.generate(ARGV.map { |f| YAML.load_file(f) })',
            *[str(ROOT / '.github/actions' / name / 'action.yml')
              for name in ['apple-cache-restore', 'apple-cache-save']]], text=True))
        restore, save = [action['runs']['steps'] for action in actions]
        keyed = {step['id']: step for step in restore if 'id' in step}
        prefix = '${{ runner.os }}-${{ runner.arch }}-${{ inputs.flutter-version }}'
        xcode = '${{ steps.toolchain.outputs.xcode }}'
        self.assertEqual(
            keyed['compilation']['with']['key'],
            '${{ inputs.platform }}-compile-v1-' + prefix +
            '-${{ inputs.configuration }}-${{ inputs.dependency-fingerprint }}-' + xcode,
        )
        self.assertEqual(
            keyed['workspace']['with']['key'],
            'spm-workspace-v1-' + prefix +
            '-${{ inputs.platform }}-${{ inputs.dependency-fingerprint }}-' + xcode,
        )
        spm_key = "spm-${{ runner.os }}-${{ hashFiles('ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved', 'macos/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved') }}"
        self.assertEqual(keyed['swiftpm']['with']['key'], spm_key)
        self.assertEqual(keyed['swiftpm']['with']['restore-keys'], 'spm-${{ runner.os }}-')
        self.assertEqual(save[-1]['with']['key'], spm_key)
        self.assertEqual(restore[1]['run'], 'rm -rf ~/Library/Caches/org.swift.swiftpm/manifests')
        build_phase = "inputs.phase == 'build' && inputs.restore-build == 'true'"
        for step_id in ['toolchain', 'workspace']:
            self.assertEqual(keyed[step_id]['if'], build_phase)
        self.assertEqual(
            keyed['compilation']['if'],
            build_phase + " && inputs.restore-compilation == 'true'",
        )
        for kind in ['compilation', 'workspace']:
            step = next(step for step in save if step.get('with', {}).get('key') == '${{ inputs.' + kind + '-key }}')
            self.assertEqual(step['if'], "steps.sizes.outputs." + kind + " == 'true' && inputs." + kind + "-hit != 'true'")
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'build/ios/SourcePackages').mkdir(parents=True)
            du = root / 'du'
            du.write_text('#!/bin/sh\nprintf "%s\\tcache\\n" "$TEST_CACHE_KIB"\n')
            du.chmod(0o755)
            for limit in [3145728, 5242880]:
                for size in [0, 1, limit, limit + 1]:
                    output = root / 'output'
                    output.write_text('')
                    proc = subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', save[0]['run']],
                                   cwd=root, check=True, capture_output=True, text=True, env={**os.environ,
                                       'PATH': str(root) + os.pathsep + os.environ['PATH'],
                                       'PLATFORM': 'ios', 'TEST_CACHE_KIB': str(size),
                                       'COMPILATION_LIMIT_KIB': str(limit), 'WORKSPACE_LIMIT_KIB': '2097152',
                                       'GITHUB_OUTPUT': str(output), 'GITHUB_STEP_SUMMARY': str(root / 'summary')})
                    expected = ('compilation=true\n' if 0 < size <= limit else '') + (
                        'workspace=true\n' if 0 < size <= 2097152 else '')
                    self.assertEqual(output.read_text(), expected)
                    self.assertIn(f'Compilation cache: {size} KiB', proc.stdout)
        for workflow, platform, configuration, limit in [('ci.yml', 'ios', 'production', 3145728),
                ('ci.yml', 'macos', 'release-arm64', 5242880), ('build-deploy.yml', 'ios', '${{ inputs.flavor }}', 3145728)]:
            steps = self.workflows[workflow]['jobs']['build-' + platform]['steps']
            caches = [step for step in steps if step.get('with', {}).get('phase') == 'build']
            self.assertEqual(caches[0]['with']['configuration'], configuration)
            self.assertEqual(caches[0]['with']['dependency-fingerprint'],
                             "${{ hashFiles('pubspec.lock', '" + platform + "/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved') }}")
            self.assertEqual(caches[1]['with']['compilation-limit-kib'], limit)
            self.assertEqual(caches[1]['with']['workspace-limit-kib'], 2097152)
            for kind in ['compilation', 'workspace']:
                for field in ['key', 'hit']:
                    self.assertEqual(caches[1]['with'][kind + '-' + field], '${{ steps.apple-cache.outputs.' + kind + '-' + field + ' }}')
            if workflow == 'ci.yml':
                self.assertEqual(caches[1]['if'], "github.event_name != 'merge_group'")
                self.assertEqual(steps[-1]['if'],
                                 "github.event_name != 'merge_group' && steps.spm-cache.outputs.swiftpm-hit != 'true'")
            else:
                self.assertTrue(caches[0]['background'])
                self.assertNotIn('if', caches[0])
                self.assertEqual(
                    caches[0]['with']['restore-build'],
                    "${{ inputs.ios-reuse-ipa-artifact-name == '' && inputs.deploy-ios-to == 'none' }}",
                )
                self.assertEqual(
                    caches[1]['if'],
                    "inputs.ios-reuse-ipa-artifact-name == '' && inputs.deploy-ios-to == 'none' && steps.apple-cache.outcome == 'success'",
                )
                ruby_step = next(s for s in steps if s.get('uses', '').startswith('ruby/setup-ruby@'))
                self.assertEqual(ruby_step['if'], "inputs.deploy-ios-to != 'none'")
                self.assertFalse(any(step.get('with', {}).get('phase') == 'swiftpm' and
                                     step.get('uses') == '$/.github/actions/apple-cache-save' for step in steps))
        # A macOS deploy starts from the resolved packages that main saved, and
        # saves nothing back.
        macos_deploy = self.workflows['build-deploy.yml']['jobs']['build-macos']['steps']
        restore_step, save_step = [
            step for step in macos_deploy if step.get('with', {}).get('phase') == 'build']
        self.assertNotIn('restore-build', restore_step['with'])
        self.assertEqual(
            restore_step['with']['restore-compilation'],
            "${{ inputs.deploy-macos-to == 'none' }}",
        )
        self.assertEqual(
            save_step['if'],
            "inputs.deploy-macos-to == 'none' && steps.apple-cache.outcome == 'success'",
        )
        # CI Build macOS is single-arch arm64 only.
        macos_steps = self.workflows['ci.yml']['jobs']['build-macos']['steps']
        macos_setup = next(s for s in macos_steps if s.get('uses') == '$/.github/actions/flutter-setup')
        self.assertEqual(macos_setup['with']['sqlite-targets'], 'macos-arm64')
        macos_build = next(s for s in macos_steps if s.get('id') == 'apple-build')
        self.assertIn('FLUTTER_XCODE_ARCHS=arm64', macos_build['run'])
        self.assertIn('FLUTTER_XCODE_ONLY_ACTIVE_ARCH=YES', macos_build['run'])

    def test_mobile_triggers_share_all_compile_and_packaging_inputs(self):
        for file, event, expected in [
            ('preview.yml', 'pull_request', changes.MOBILE_PATHS),
            ('deploy-private.yml', 'push', changes.PRIVATE_DEPLOY_PATHS),
            ('preview-ios.yml', 'pull_request', changes.MOBILE_PATHS),
        ]:
            with self.subTest(file=file):
                workflow = self.workflows[file]
                triggers = workflow.get('on', workflow.get('true'))
                self.assertEqual(triggers[event]['paths'], expected)
                self.assertNotIn('**.dart', triggers[event]['paths'])
                self.assertIn('remote/monkeymux/**', triggers[event]['paths'])
                self.assertIn('third_party/**', triggers[event]['paths'])
                self.assertIn('!third_party/**/test/**', triggers[event]['paths'])
                self.assertIn('!third_party/**/android/src/test/**', triggers[event]['paths'])

    def test_daemon_test_jobs_receive_the_asset_manifest(self):
        jobs = self.workflows['ci.yml']['jobs']
        mm_if = jobs['monkeymux-assets']['if']
        self.assertIn("needs.changes.outputs.run_check == 'true' || needs.changes.outputs.go == 'true'", mm_if)
        self.assertIn("needs.changes.outputs.monkeymux_cached != 'true'", mm_if)
        # Ubicloud runners cannot read GitHub's cache, where the payload lives,
        # so any change that builds on them needs the artifact.
        self.assertIn(
            "((github.event_name == 'merge_group' || github.event_name == 'pull_request') && "
            "(needs.changes.outputs.android == 'true' || needs.changes.outputs.linux == 'true'))",
            ' '.join(mm_if.split()),
        )
        self.assertIn("needs.changes.outputs.go == 'true'", mm_if)
        self.assertIn('monkeymux-assets', jobs['go-test']['needs'])
        self.assertEqual(self.workflows['build-deploy.yml']['jobs']['monkeymux-assets']['runs-on'],
                         "${{ needs.validate-build-inputs.outputs.signed-preview-key != '' && 'macos-26' || 'ubuntu-latest' }}")

    def test_tooling_discovers_all_python_suites_and_publication_validates_artifacts(self):
        steps = self.workflows['ci.yml']['jobs']['tooling']['steps']
        python = next(s['run'] for s in steps if "-p '*_test.py'" in s.get('run', ''))
        self.assertIn('pip install --quiet Pillow', python)
        self.assertIn('scripts/run_script_tests.py -s test/scripts', python)
        publisher = self.workflows['publish-store-assets.yml']['jobs']['publish']['steps']
        commands = '\n'.join(s.get('run', '') for s in publisher)
        self.assertNotIn('unittest', commands)
        self.assertNotIn('scripts/validate_store_screenshots.py', commands)
        self.assertIn('--require-screenshots', commands)
        self.assertIn('scripts/validate_store_demo_videos.py', commands)

    def test_mac_build_exercises_the_native_pin_implementation(self):
        steps = self.workflows['ci.yml']['jobs']['build-macos']['steps']
        tests = [s for s in steps if 'PBKDF2-HMAC-SHA256' in s.get('run', '')]
        self.assertEqual(len(tests), 1)
        self.assertIn('flutter test --no-pub test/unit/unit_bundle_test.dart', tests[0]['run'])
        self.assertIn("github.event_name != 'push'", tests[0]['if'])

    def test_mac_installer_uses_only_existing_signed_builds(self):
        steps = self.workflows['ci.yml']['jobs']['build-macos']['steps']
        verify = next(step for step in steps if 'MONKEYMUX_SIGNED_TEST_CACHE' in step.get('env', {}))
        self.assertIn('monkeymux_installer_service_test.dart', verify['run'])
        self.assertIn('monkeymux_cache_test.py SignedMacHelpersTest', verify['run'])
        self.assertIn("github.event_name != 'push'", verify['if'])
        restore = next(step for step in steps if step.get('id') == 'signed-helper-fixture')
        self.assertIn('actions/cache/restore@', restore['uses'])
        self.assertEqual(restore['with']['path'], verify['env']['MONKEYMUX_SIGNED_TEST_CACHE'])

    def test_ios_notification_text_test_runs_in_build_ios(self):
        steps = self.workflows['ci.yml']['jobs']['build-ios']['steps']
        commands = '\n'.join(step.get('run', '') for step in steps)
        self.assertIn('scripts/test_ios_push_notification_content.sh', commands)

    def test_windows_only_tests_are_gated_by_their_own_inputs(self):
        # build-windows is the only job that runs these tests, so each test file,
        # its lib/ subject, tagged *_cases.dart files, and whole-file imports must
        # enable that job (and run_check, for the monkeymux-assets it needs).
        steps = self.workflows['ci.yml']['jobs']['build-windows']['steps']
        flutter_test_steps = [s for s in steps if 'flutter test' in s.get('run', '')]
        self.assertEqual(len(flutter_test_steps), 1)
        self.assertIn('-t windows-ci', flutter_test_steps[0]['run'])
        self.assertEqual(flutter_test_steps[0]['if'], "github.event_name != 'push'")

        expected = set()
        flutter_test_entrypoints = set()
        for step in steps:
            run_text = step.get('run', '')
            is_tag_filtered = '-t windows-ci' in run_text
            for test in re.findall(r'test/\S+_test\.(?:dart|cjs)', run_text):
                expected.add(test)
                if is_tag_filtered:
                    flutter_test_entrypoints.add(test)
                subject = 'lib/' + test.removeprefix('test/').replace('_test.dart', '.dart')
                if (ROOT / subject).exists():
                    expected.add(subject)
                if is_tag_filtered or '--plain-name' in run_text or '--name' in run_text:
                    continue
                source = (ROOT / test).read_text()
                for target in re.findall(r"""(?:import|require\()\s*['"]([^'"]+)['"]""", source):
                    if target.startswith('package:monkeyssh/'):
                        expected.add('lib/' + target.removeprefix('package:monkeyssh/'))
                    elif target.startswith('.'):
                        expected.add(os.path.normpath(os.path.join(os.path.dirname(test), target)))

        # Every file tagged with `windows-ci` (directly or via a *_cases.dart
        # bundle) must be covered both by build-windows and by ci_changes.py.
        tagged_files = sorted(
            p.relative_to(ROOT).as_posix()
            for p in (ROOT / 'test').rglob('*.dart')
            if "'windows-ci'" in p.read_text(encoding='utf-8', errors='replace')
            or '"windows-ci"' in p.read_text(encoding='utf-8', errors='replace')
        )
        if tagged_files:
            self.assertTrue((ROOT / 'dart_test.yaml').is_file())
            expected.add('dart_test.yaml')
            for rel in tagged_files:
                expected.add(rel)
                if rel.endswith('_test.dart'):
                    self.assertIn(rel, flutter_test_entrypoints)
                    subject = 'lib/' + rel.removeprefix('test/').replace('_test.dart', '.dart')
                else:
                    subject = 'lib/' + rel.removeprefix('test/').replace('_cases.dart', '.dart')
                    importers = [
                        p.relative_to(ROOT).as_posix()
                        for p in (ROOT / rel).parent.glob('*_test.dart')
                        if Path(rel).name in p.read_text(encoding='utf-8', errors='replace')
                    ]
                    self.assertTrue(importers, rel)
                    for importer in importers:
                        self.assertIn(importer, flutter_test_entrypoints)
                        expected.add(importer)
                if (ROOT / subject).exists():
                    expected.add(subject)
                source = (ROOT / rel).read_text(encoding='utf-8', errors='replace')
                if re.search(r"@Tags\s*\([^)]*['\"]windows-ci['\"]", source):
                    for target in re.findall(r"""import\s+['"]([^'"]+)['"]""", source):
                        if target.startswith('package:monkeyssh/'):
                            expected.add('lib/' + target.removeprefix('package:monkeyssh/'))
                        elif target.startswith('.'):
                            expected.add(os.path.normpath(os.path.join(os.path.dirname(rel), target)))

        self.assertGreaterEqual(len(expected), 14)
        for path in sorted(expected):
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file(), path)
                result = changes.classify([path])
                self.assertTrue(result['windows'])
                self.assertTrue(result['run_check'])
        # dart_test.yaml gates Windows CI even before its sibling branch lands.
        dart_test_res = changes.classify(['dart_test.yaml'])
        self.assertTrue(dart_test_res['windows'])
        self.assertTrue(dart_test_res['run_check'])

    def test_security_shallow_comparison_passes_the_resolved_baseline(self):
        jobs = self.workflows['security.yml']['jobs']
        steps = jobs['dependency-review']['steps']
        self.assertEqual(steps[0]['with']['fetch-depth'], 2)
        for name in ['Detect changed dependency lockfiles', 'Compare changed dependencies with OSV']:
            step = next(s for s in steps if s.get('name') == name)
            self.assertEqual(step['env']['BASE_SHA'], '${{ steps.comparison.outputs.base }}')
            self.assertNotIn('git rev-parse', step['run'])

    def test_gate_waits_for_independent_tooling_and_terminal_checks(self):
        jobs = self.workflows['ci.yml']['jobs']
        self.assertIn('tooling', jobs['ci']['needs'])
        self.assertIn('terminal-test', jobs['ci']['needs'])
        self.assertIn('esctest', jobs['ci']['needs'])
        self.assertIn('"esctest:$ESCTEST_RESULT"', jobs['ci']['steps'][0]['run'])
        self.assertEqual(jobs['tooling']['needs'], 'changes')
        self.assertNotIn('monkeymux-assets', jobs['terminal-test']['needs'])
        self.assertEqual(jobs['esctest']['needs'], 'changes')
        # The gate itself must stay unconditional so it reports on pull_request,
        # merge_group and the cache-warm push run alike; `skipped` counts as
        # success there, which is what keeps the push run green.
        self.assertNotIn('push', jobs['ci']['if'])
        self.assertIn('skipped)', jobs['ci']['steps'][0]['run'])

    def test_esctest_runs_on_linux_against_the_fetched_pin(self):
        job = self.workflows['ci.yml']['jobs']['esctest']
        # No goldens, so it stays off the 5-slot macOS pool.
        self.assertTrue(job['runs-on'].startswith('ubicloud-'))
        fetch = next(s for s in job['steps'] if s.get('id') == 'esctest-fetch')
        self.assertIn('third_party/xterm/test/esctest/fetch_esctest.sh', fetch['run'])
        run = next(s for s in job['steps'] if s.get('name') == 'Run esctest')
        self.assertEqual(run['working-directory'], 'third_party/xterm')
        self.assertIn('flutter test --no-pub test/esctest', run['run'])
        self.assertEqual(run['env']['ESCTEST_DIR'], '${{ runner.temp }}/esctest2')
        # esctest2 is GPL-2.0: fetched at a pinned commit, never vendored.
        script = (ROOT / 'third_party/xterm/test/esctest/fetch_esctest.sh').read_text()
        self.assertRegex(script, r'(?m)^ESCTEST2_COMMIT=[0-9a-f]{40}$')
        self.assertFalse((ROOT / 'third_party/xterm/test/esctest/esctest').exists())

    def test_push_to_main_only_warms_caches(self):
        ci = self.workflows['ci.yml']
        self.assertEqual(
            ci['concurrency']['cancel-in-progress'],
            "${{ github.event_name == 'pull_request' }}",
        )
        jobs = ci['jobs']
        warm = {
            'changes', 'cache-probe', 'monkeymux-assets', 'warm-linux-flutter',
            'warm-linux-tests', 'ci', 'build-ios', 'build-macos', 'warm-windows-pub',
            'warm-windows-go', 'build-windows',
        }
        for name, job in jobs.items():
            with self.subTest(job=name):
                if name in warm:
                    continue
                self.assertNotIn("github.event_name == 'push'", job['if'])
                self.assertTrue(
                    "github.event_name != 'push'" in job['if']
                    or "github.event_name == 'pull_request'" in job['if'],
                    job['if'],
                )
        # Push-only cache-warming jobs must never run on PRs or merge_group.
        for name in ['cache-probe', 'warm-linux-flutter', 'warm-linux-tests',
                     'warm-windows-pub', 'warm-windows-go']:
            self.assertIn("github.event_name == 'push'", jobs[name]['if'])
            self.assertIn("github.ref == 'refs/heads/main'", jobs[name]['if'])
        # The payload cache is written from main, so that job stays enabled on push.
        self.assertNotIn("github.event_name != 'push'", jobs['monkeymux-assets']['if'])
        # Apple builds and Windows build/pub warmers gate deps on their own platform so
        # a single-platform Package.resolved push does not burn other platform slots.
        for platform, probe_key in [
            ('ios', 'warm_ios'),
            ('macos', 'warm_macos'),
            ('windows', 'warm_windows_ccache'),
        ]:
            condition = jobs[f'build-{platform}']['if']
            self.assertIn("github.event_name == 'push'", condition)
            self.assertIn(f"needs.cache-probe.outputs.{probe_key} == 'true'", condition)
            self.assertIn(
                f"(needs.changes.outputs.deps == 'true' && needs.changes.outputs.{platform} == 'true')",
                condition,
            )
        self.assertIn(
            "(needs.changes.outputs.deps == 'true' && needs.changes.outputs.windows == 'true')",
            jobs['warm-windows-pub']['if'],
        )
        self.assertIn(
            "needs.cache-probe.outputs.warm_windows_go == 'true'",
            jobs['warm-windows-go']['if'],
        )
        self.assertIn(
            "(needs.changes.outputs.deps == 'true' && needs.changes.outputs.linux == 'true')",
            jobs['warm-linux-flutter']['if'],
        )
        self.assertIn(
            "needs.cache-probe.outputs.warm_linux_flutter == 'true'",
            jobs['warm-linux-flutter']['if'],
        )
        self.assertIn('warm-windows-go', jobs['ci']['needs'])
        self.assertIn('"warm-windows-go:$WARM_WINDOWS_GO_RESULT"', jobs['ci']['steps'][0]['run'])
        self.assertIn('warm-linux-flutter', jobs['ci']['needs'])
        self.assertIn('"warm-linux-flutter:$WARM_LINUX_FLUTTER_RESULT"', jobs['ci']['steps'][0]['run'])
        self.assertIn('warm-linux-tests', jobs['ci']['needs'])
        self.assertIn('"warm-linux-tests:$WARM_LINUX_TESTS_RESULT"', jobs['ci']['steps'][0]['run'])
        # CI Apple builds and unsigned build-deploy iOS builds skip dsymutil,
        # while signed/archive deploy builds retain dwarf-with-dsym.
        for platform in ['ios', 'macos']:
            build_step = next(s for s in jobs[f'build-{platform}']['steps'] if s.get('id') == 'apple-build')
            self.assertIn('FLUTTER_XCODE_DEBUG_INFORMATION_FORMAT=dwarf', build_step['run'])
            upload_step = next(
                s for s in jobs[f'build-{platform}']['steps']
                if s.get('with', {}).get('name') == f'ci-{platform}-build-log'
            )
            self.assertIn('failure()', upload_step['if'])
            self.assertNotIn('always()', upload_step['if'])
        deploy_ios_steps = self.workflows['build-deploy.yml']['jobs']['build-ios']['steps']
        deploy_ios_build = next(s for s in deploy_ios_steps if s.get('id') == 'ios-build')
        unsigned_branch, signed_branch = deploy_ios_build['run'].split('\nelse\n', 1)
        self.assertIn('FLUTTER_XCODE_DEBUG_INFORMATION_FORMAT=dwarf', unsigned_branch)
        self.assertNotIn('FLUTTER_XCODE_DEBUG_INFORMATION_FORMAT=dwarf', signed_branch)
        for step in deploy_ios_steps:
            if step.get('id') != 'ios-build':
                self.assertNotIn('FLUTTER_XCODE_DEBUG_INFORMATION_FORMAT=dwarf', step.get('run', ''))
        deploy_log_upload = next(
            s for s in deploy_ios_steps
            if s.get('with', {}).get('name', '').startswith('ios-build-log-')
        )
        self.assertIn('failure()', deploy_log_upload['if'])
        self.assertNotIn('always()', deploy_log_upload['if'])
        # Linux Go jobs refresh GOCACHE mtimes immediately after setup-go.
        for workflow_name, job_name in [
            ('ci.yml', 'monkeymux-assets'),
            ('ci.yml', 'go-test'),
            ('build-deploy.yml', 'monkeymux-assets'),
            ('monkeymux-release-assets.yml', 'monkeymux-assets'),
        ]:
            steps = self.workflows[workflow_name]['jobs'][job_name]['steps']
            setup_idx = next(i for i, s in enumerate(steps) if s.get('uses', '').startswith('actions/setup-go@'))
            self.assertIn('go env GOCACHE', steps[setup_idx + 1].get('run', ''), (workflow_name, job_name))
            self.assertIn('touch -c', steps[setup_idx + 1].get('run', ''), (workflow_name, job_name))
        for name in ['check', 'test']:
            fetch = next(
                s for s in jobs[name]['steps']
                if s.get('uses') == '$/.github/actions/fetch-monkeymux-assets'
            )
            self.assertEqual(
                fetch['with']['source'],
                "${{ needs.monkeymux-assets.result == 'skipped' && 'cache' || 'artifact' }}",
            )
        for name in ['build-android', 'build-linux', 'go-test']:
            fetch = next(
                s for s in jobs[name]['steps']
                if s.get('uses') == '$/.github/actions/fetch-monkeymux-assets'
            )
            self.assertEqual(fetch['with']['source'], 'artifact')
            self.assertIn("needs.monkeymux-assets.result == 'success'", jobs[name]['if'])
            self.assertNotIn("needs.monkeymux-assets.result == 'skipped'", jobs[name]['if'])
        for name in ['changes', 'monkeymux-assets', 'tooling']:
            self.assertEqual(jobs[name]['runs-on'], 'ubuntu-latest')
        # Linux test shards install zsh in background so /bin/zsh tests execute.
        test_steps = jobs['test']['steps']
        zsh_step = next(s for s in test_steps if s.get('id') == 'install-zsh')
        self.assertTrue(zsh_step['background'])
        self.assertIn('scripts/ci_install_zsh.sh', zsh_step['run'])
        zsh_script = (ROOT / 'scripts/ci_install_zsh.sh').read_text(encoding='utf-8')
        linux_step = next(s for s in jobs['build-linux']['steps'] if s.get('id') == 'apt-packages')
        for script in (zsh_script, linux_step['run']):
            self.assertIn('Acquire::Retries=3', script)
            self.assertIn('Acquire::Languages=none', script)
            self.assertIn('Acquire::IndexTargets::deb::DEP-11::DefaultEnabled=false', script)
            self.assertIn('Acquire::IndexTargets::deb::CNF::DefaultEnabled=false', script)
            # A vendor archive that is down must not fail the update.
            self.assertIn('Dir::Etc::sourceparts=-', script)

    def test_test_shards_start_from_caches_that_main_writes(self):
        jobs = self.workflows['ci.yml']['jobs']

        def cache_steps(job, path):
            return {
                step['uses'].split('@')[0].split('/')[-1] + ('-lookup' if step['with'].get('lookup-only') else ''): step
                for step in jobs[job]['steps']
                if step.get('uses', '').startswith('actions/cache') and step['with']['path'] == path
            }

        for path in ['~/zsh-packages', 'build/test_cache/build']:
            with self.subTest(path=path):
                # Runs outside main only read: a pull request must not decide
                # what another one starts from.
                shard = cache_steps('test', path)
                self.assertEqual(list(shard), ['restore'])
                warm = cache_steps('warm-linux-tests', path)
                self.assertEqual(sorted(warm), ['restore-lookup', 'save'])
                lookup = warm['restore-lookup']
                self.assertEqual(
                    warm['save']['with']['key'],
                    f"${{{{ steps.{lookup['id']}.outputs.cache-primary-key }}}}",
                )
                self.assertEqual(
                    warm['save']['if'], f"steps.{lookup['id']}.outputs.cache-hit != 'true'"
                )
                wanted = shard['restore']['with']
                prefix = wanted.get('restore-keys', wanted['key'])
                self.assertTrue(lookup['with']['key'].startswith(prefix), prefix)
        # The compiler checks sources, but not package versions or language
        # versions, so a kernel must come from the same pubspec files.
        self.assertIn(
            "hashFiles('pubspec.yaml', 'pubspec.lock', 'third_party/*/pubspec.yaml')", prefix
        )
        self.assertIn('env.FLUTTER_VERSION', prefix)

    def test_test_kernel_covers_every_suite(self):
        import ci_test_kernel

        source = ci_test_kernel.seed_source(['a_test.dart', 'app/b_test.dart'])
        self.assertIn("import 'a_test.dart' as s0;\nimport 'app/b_test.dart' as s1;\n", source)
        self.assertIn('expect([s0.main, s1.main], hasLength(2))', source)
        # The shards must neither run the seed nor find one left behind.
        self.assertFalse((ROOT / ci_test_kernel.SEED).exists())

    def test_writeback_benchmark_requires_opt_in_on_same_repo_pr(self):
        steps = self.workflows['ci.yml']['jobs']['test']['steps']
        tuning = next(s for s in steps if 'sysctl -w' in s.get('run', ''))
        self.assertIn("github.event_name == 'pull_request'", tuning['if'])
        self.assertIn('github.event.pull_request.head.repo.full_name == github.repository', tuning['if'])
        self.assertIn("contains(github.event.pull_request.body, '[benchmark-writeback]')", tuning['if'])
        self.assertIn("contains(fromJSON('[1,3,5,7,9,11,13,15]'), matrix.shard-index)", tuning['if'])
        setup = next(s for s in steps if s.get('uses') == '$/.github/actions/flutter-setup')
        self.assertLess(steps.index(tuning), steps.index(setup))

    def test_jobs_downstream_of_skippable_prerequisites_override_implicit_success(self):
        # cache-probe only runs on push to main and monkeymux-assets is skipped
        # on cached Linux-only PRs. In GitHub Actions, any job without an
        # explicit status check (!cancelled() / always()) gets implicit
        # success(), which evaluates transitive skipped ancestors as false and
        # silently skips the job.
        jobs = self.workflows['ci.yml']['jobs']

        def transitive_needs(name):
            seen = set()
            stack = list(jobs[name].get('needs', []) if isinstance(jobs[name].get('needs'), list)
                         else ([jobs[name]['needs']] if jobs[name].get('needs') else []))
            while stack:
                dep = stack.pop()
                if dep in seen:
                    continue
                seen.add(dep)
                dep_needs = jobs[dep].get('needs')
                if isinstance(dep_needs, list):
                    stack.extend(dep_needs)
                elif isinstance(dep_needs, str):
                    stack.append(dep_needs)
            return seen

        skippable = {'cache-probe', 'monkeymux-assets'}
        for name, job in jobs.items():
            if name == 'ci':
                continue
            ancestors = transitive_needs(name)
            if not (ancestors & skippable):
                continue
            with self.subTest(job=name):
                cond = job.get('if', '')
                self.assertTrue(
                    '!cancelled()' in cond or 'always()' in cond,
                    f'{name} depends on {ancestors & skippable} without overriding implicit success()',
                )
                direct = job.get('needs', [])
                if isinstance(direct, str):
                    direct = [direct]
                for dep in direct:
                    self.assertIn(f'needs.{dep}.result', cond, (name, dep))

        for required_job in ['go-test', 'build-windows']:
            cond = jobs[required_job]['if']
            self.assertIn('!cancelled()', cond, required_job)
            self.assertIn("needs.changes.result == 'success'", cond, required_job)
            self.assertIn("needs.monkeymux-assets.result == 'success'", cond, required_job)

    def test_pull_requests_skip_apple_and_windows_builds_without_native_changes(self):
        jobs = self.workflows['ci.yml']['jobs']
        outputs = self.workflows['ci.yml']['jobs']['changes']['outputs']
        for platform in ['ios', 'macos', 'windows']:
            with self.subTest(platform=platform):
                self.assertEqual(outputs[f'{platform}_native'],
                                 '${{ steps.filter.outputs.' + platform + '_native }}')
                self.assertIn(
                    "(github.event_name != 'pull_request' || "
                    f"needs.changes.outputs.{platform}_native == 'true')",
                    jobs[f'build-{platform}']['if'])
        # Android and Linux do not use the 5-slot macOS pool and stay unchanged.
        for platform in ['android', 'linux']:
            self.assertNotIn('pull_request', jobs[f'build-{platform}']['if'])
        self.assertEqual(outputs['third_party'], '${{ steps.filter.outputs.third_party }}')
        self.assertEqual(outputs['deps'], '${{ steps.filter.outputs.deps }}')
        for name in ['terminal-test', 'esctest']:
            self.assertIn("needs.changes.outputs.third_party == 'true'",
                          jobs[name]['if'])

    def test_shards_use_the_whole_runner_and_no_build_artifacts_are_uploaded(self):
        jobs = self.workflows['ci.yml']['jobs']
        self.assertEqual(jobs['test']['runs-on'], 'ubuntu-latest')
        self.assertEqual(jobs['test']['strategy']['matrix']['shard-index'], list(range(16)))
        self.assertIn('Shard ${{ matrix.shard-index }}/16', jobs['test']['name'])
        shard = next(s for s in jobs['test']['steps'] if s.get('name') == 'Run tests')
        self.assertIn('scripts/ci_test_shard.py --total-shards 16', shard['run'])
        self.assertIn('flutter test --no-pub -j 4', shard['run'])
        # Lightweight gates and Flutter analyze/test run on free ubuntu-latest;
        # heavy Android/Linux builds stay on Ubicloud for 8-core compute + free
        # Ubicloud Gradle cache.
        self.assertEqual(jobs['check']['runs-on'], 'ubuntu-latest')
        self.assertEqual(jobs['warm-linux-flutter']['runs-on'], 'ubuntu-latest')
        self.assertEqual(jobs['functions-test']['runs-on'], 'ubuntu-latest')
        self.assertEqual(jobs['ci']['runs-on'], 'ubuntu-latest')
        self.assertEqual(self.workflows['security.yml']['jobs']['dependency-review']['runs-on'], 'ubuntu-latest')
        self.assertEqual(self.workflows['security.yml']['jobs']['secret-scan']['runs-on'], 'ubuntu-latest')
        self.assertEqual(self.workflows['deploy-functions.yml']['jobs']['deploy']['runs-on'], 'ubuntu-latest')
        self.assertEqual(jobs['build-linux']['runs-on'], 'ubicloud-standard-4')
        self.assertEqual(jobs['build-android']['runs-on'], 'ubicloud-standard-8')
        gradle = next(s for s in jobs['build-android']['steps'] if s.get('id') == 'gradle-setup')
        self.assertIs(gradle['with']['cache-read-only'], True)
        deploy_gradle = next(s for s in self.workflows['build-deploy.yml']['jobs']['build-android']['steps']
                             if s.get('uses', '').startswith('gradle/actions/setup-gradle@'))
        self.assertEqual(deploy_gradle['with']['cache-read-only'], "${{ github.event_name == 'pull_request' }}")
        # Release platform builds must NOT pass --no-pub: Flutter skips
        # regeneratePlatformSpecificTooling(releaseMode: true) when --no-pub is
        # set, leaving dev-only plugins (e.g. integration_test) in generated
        # registrants (breaking Android release compilation and polluting other
        # release registrants). Flutter's cachePubGet already avoids redundant
        # pub resolution when flutter-setup's package_config.json is up to date.
        for job_name, prefix in [
            ('build-android', 'flutter build apk'),
            ('build-ios', 'flutter build ios'),
            ('build-macos', 'flutter build macos'),
            ('build-windows', 'flutter build windows'),
            ('build-linux', 'flutter build linux'),
        ]:
            build_steps = [
                s.get('run', '')
                for s in jobs[job_name]['steps']
                if prefix in s.get('run', '')
            ]
            self.assertEqual(len(build_steps), 1, job_name)
            self.assertNotIn('--no-pub', build_steps[0], job_name)
        # Nothing downstream consumes the compiled builds; only the diagnostics
        # logs are worth retaining.
        uploads = [step['with']['name'] for job in jobs.values()
                   for step in job.get('steps', [])
                   if step.get('uses', '').startswith('actions/upload-artifact@')
                   and 'name' in step.get('with', {})]
        self.assertEqual(sorted(uploads), [
            'ci-ios-build-log', 'ci-macos-build-log', 'esctest-logs',
            'flutter-test-failures-${{ matrix.shard-index }}',
            'monkeymux-assets', 'terminal-test-failures',
        ])

    def test_go_suite_runs_every_test_in_exactly_one_linux_shard(self):
        import go_test_parallel as runner
        job = self.workflows['ci.yml']['jobs']['go-test']
        entries = job['strategy']['matrix']['include']
        linux = [entry for entry in entries if entry['os'] == 'ubicloud-standard-4']
        self.assertEqual([entry['part'] for entry in linux],
                         [f'{index}/{len(linux)}' for index in range(1, len(linux) + 1)])
        self.assertEqual([entry for entry in entries if entry not in linux], [
            {'name': 'linux vet', 'os': 'ubuntu-latest'},
            {'name': 'windows', 'os': 'windows-2025', 'part': '1/1'},
        ])
        steps = {step.get('name'): step for step in job['steps']}
        self.assertEqual(steps['Check formatting']['if'], '!matrix.part')
        self.assertEqual(steps['Vet other platforms']['if'], '!matrix.part')
        self.assertEqual(steps['Vet']['if'], "!matrix.part || runner.os == 'Windows'")
        self.assertEqual(steps['Test']['if'], 'matrix.part')
        self.assertIn('go_test_parallel.py --race ', steps['Test']['run'])
        self.assertEqual(steps['Test']['run'].count('--part "$PART"'), 2)
        self.assertTrue(changes.classify(['scripts/go_test_parallel.py'])['go'])
        # The script tests one package. A second one would need it to test more.
        packages = {path.parent for path in runner.PACKAGE_DIR.rglob('*.go')}
        self.assertEqual(packages, {runner.PACKAGE_DIR})

        names = ['TestA', 'TestB', 'ExampleC', 'FuzzD', 'TestE']
        parts = [runner.select_part(names, f'{index}/4') for index in range(1, 5)]
        self.assertEqual(sorted(name for part in parts for name in part), sorted(names))
        self.assertEqual(runner.select_part(names, '1/1'), names)
        for invalid in ['0/4', '5/4', '1', 'a/b', '1/2/3']:
            with self.assertRaises(ValueError):
                runner.select_part(names, invalid)

    def test_flutter_setup_is_shared_and_pins_the_action(self):
        action = json.loads(subprocess.check_output(
            ['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV[0]))',
             str(ROOT / '.github/actions/flutter-setup/action.yml')], text=True))
        steps = action['runs']['steps']
        # The workflow names a release tag; actions.lock pins it to a commit.
        setup = next(s for s in steps if s.get('uses', '').startswith('subosito/'))
        flutter_action = setup['uses']
        self.assertRegex(flutter_action, r'^subosito/flutter-action@v\d+\.\d+\.\d+$')
        lock = json.loads(subprocess.check_output(
            ['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV[0]))',
             str(ROOT / '.github/workflows/actions.lock')], text=True))
        self.assertRegex(lock['dependencies'][flutter_action]['commit'], r'^sha1-[0-9a-f]{40}$')
        pub_get, sqlite = steps[-2:]
        self.assertEqual(pub_get['if'], "inputs.run-pub-get == 'true'")
        self.assertEqual(pub_get['run'], 'flutter pub get')
        self.assertEqual(sqlite['if'], "inputs.run-pub-get == 'true' && inputs.sqlite-targets != ''")
        # Apple jobs restore a smaller SDK to the path that flutter-action then
        # finds in place, and only a trimmed SDK is ever saved under that key.
        restore, trim, save = (next(s for s in steps if s.get('name') == name) for name in [
            'Restore Apple-only Flutter SDK',
            'Remove Android and web files from the Flutter SDK',
            'Save Apple-only Flutter SDK',
        ])
        order = [steps.index(s) for s in [restore, setup, trim, save, pub_get]]
        self.assertEqual(order, sorted(order))
        self.assertEqual(restore['with']['path'], save['with']['path'])
        self.assertEqual(restore['if'], "inputs.apple-only-sdk == 'true'")
        for step in [trim, save]:
            self.assertIn(restore['if'], step['if'])
            self.assertIn("steps.apple-sdk.outputs.cache-hit != 'true'", step['if'])
        self.assertIn("github.event_name != 'merge_group'", save['if'])
        self.assertEqual(setup['with']['cache'],
                         "${{ inputs.cache == 'true' && inputs.apple-only-sdk != 'true' }}")
        self.assertEqual(action['inputs']['apple-only-sdk']['default'], 'false')
        for name, job in [*self.workflows['ci.yml']['jobs'].items(),
                          *self.workflows['build-deploy.yml']['jobs'].items()]:
            for step in job.get('steps', []):
                if step.get('uses') == '$/.github/actions/flutter-setup':
                    self.assertEqual(step['with'].get('apple-only-sdk', 'false'),
                                     str(name in {'build-ios', 'build-macos'}).lower(), name)
        self.assertEqual(action['inputs']['cache']['default'], 'true')
        self.assertEqual(action['inputs']['pub-cache']['default'], 'true')
        self.assertEqual(action['inputs']['run-pub-get']['default'], 'true')
        for workflow, expected in [
                ('ci.yml', {'warm-linux-flutter', 'warm-linux-tests', 'check', 'test', 'build-android',
                            'build-ios', 'build-macos', 'warm-windows-pub', 'build-windows', 'build-linux'}),
                ('build-deploy.yml', {'build-android', 'build-ios', 'build-macos'})]:
            jobs = self.workflows[workflow]['jobs']
            users = {name for name, job in jobs.items() for step in job.get('steps', [])
                     if step.get('uses') == '$/.github/actions/flutter-setup'}
            self.assertEqual(users, expected)
            for name, job in jobs.items():
                for step in job.get('steps', []):
                    if step.get('uses', '').startswith('subosito/flutter-action@'):
                        # terminal-test and esctest run pub get inside
                        # third_party/xterm, so they are the jobs that are not
                        # the setup trio.
                        self.assertIn((workflow, name),
                                      {('ci.yml', 'terminal-test'), ('ci.yml', 'esctest')})
        jobs = self.workflows['ci.yml']['jobs']
        windows = next(s for s in jobs['build-windows']['steps']
                       if s.get('uses') == '$/.github/actions/flutter-setup')
        # The 2.1 GB SDK archive cancelled jobs during post-job save; download it
        # instead and restore the main-warmed Windows pub cache read-only in the
        # background while the SDK downloads, then run pub get + sqlite3 after wait.
        self.assertEqual(windows['with']['cache'], 'false')
        self.assertEqual(windows['with']['pub-cache'], 'false')
        self.assertEqual(windows['with']['run-pub-get'], 'false')
        win_steps = jobs['build-windows']['steps']
        win_restore_idx = next(i for i, s in enumerate(win_steps)
                               if s.get('name') == 'Restore Windows pub cache')
        win_restore = win_steps[win_restore_idx]
        self.assertEqual(win_restore['uses'], 'actions/cache/restore@v6.1.0')
        self.assertIn('windows-pub-v1-', win_restore['with']['key'])
        self.assertTrue(win_restore['background'])
        wait_idx = next(i for i, s in enumerate(win_steps) if 'wait' in s)
        self.assertIn(win_restore['id'], win_steps[wait_idx]['wait'])
        pub_get_idx = next(i for i, s in enumerate(win_steps)
                           if 'flutter pub get' in s.get('run', ''))
        self.assertGreater(pub_get_idx, wait_idx)
        self.assertIn('scripts/cache_sqlite3_native_assets.sh windows-x64', win_steps[pub_get_idx]['run'])
        self.assertIn('scripts/fetch_windows_firebase_sdk.py', win_steps[pub_get_idx]['run'])
        win_build_step = next(s for s in win_steps if s.get('name') == 'Build Windows')
        self.assertIn('MONKEYSSH_WINDOWS_CCACHE', win_build_step['run'])
        self.assertIn('--show-stats', win_build_step['run'])
        for save_name in ['Save Windows MSVC ccache', 'Save minimal Windows Firebase C++ SDK cache']:
            save_step = next(s for s in win_steps if s.get('name') == save_name)
            self.assertIn("github.event_name != 'merge_group'", save_step['if'])

    def test_background_steps_are_joined_before_their_consumers(self):
        # Setup steps overlap via `background: true`; a later `wait:` in the
        # same job must join each one, and nothing may read its results first.
        # (Outputs and PATH changes only land after the wait.) Keep the longest
        # setup step, flutter-setup, in the foreground so the wait is short.
        seen = 0
        for filename, workflow in self.workflows.items():
            for name, job in workflow['jobs'].items():
                steps = job.get('steps', [])
                pending = {}
                for index, step in enumerate(steps):
                    waited = step.get('wait')
                    if waited is not None:
                        self.assertNotIn('if', step, (filename, name, index))
                        for step_id in [waited] if isinstance(waited, str) else waited:
                            self.assertIn(step_id, pending, (filename, name, step_id))
                            del pending[step_id]
                    if step.get('background'):
                        seen += 1
                        self.assertIn('id', step, (filename, name, index))
                        self.assertNotIn('if', step, (filename, name, index))
                        self.assertNotEqual(step.get('uses'), '$/.github/actions/flutter-setup')
                        pending[step['id']] = index
                    self.assertNotIn('parallel', step)
                    self.assertNotIn('wait-all', step)
                self.assertEqual(pending, {}, (filename, name))
        self.assertGreaterEqual(seen, 7)
        windows = self.workflows['ci.yml']['jobs']['build-windows']['steps']
        node = next(s for s in windows if 'node --test' in s.get('run', ''))
        self.assertTrue(node['background'])

    # Actions whose bundles at the locked commit never read GITHUB_EVENT_PATH.
    # Before adding one, grep its bundle (the `main` file of its action.yml)
    # for GITHUB_EVENT_PATH; anything bundling @actions/github reads it.
    # subosito/flutter-action is a composite of shell steps and actions/cache@v5.
    EVENT_FILE_SAFE_ACTIONS = {
        'actions/cache/restore', 'actions/cache/save', 'actions/checkout',
        'actions/setup-go', 'actions/setup-java', 'ruby/setup-ruby',
        'subosito/flutter-action',
    }

    def test_event_file_readers_never_overlap_background_steps(self):
        # The runner truncates and rewrites $GITHUB_EVENT_PATH at the start of
        # every step, inner steps of composite actions included
        # (actions/runner#4641). Anything bundling @actions/github parses that
        # file as its module loads, about 250 ms into its step, and fails with
        # "Unexpected end of JSON input" when another step starts at that
        # moment. A background step overlaps the steps started after it, and a
        # background composite starts its inner steps while the foreground
        # runs. So background steps, and every foreground step while a
        # background composite runs, may use only actions that never read the
        # file. Run download-artifact, setup-gradle and the like in the
        # foreground before such composites start, or after their wait.
        composites = json.loads(subprocess.check_output(['ruby', '-ryaml', '-rjson', '-e',
            'puts JSON.generate(ARGV.to_h { |f| [File.basename(File.dirname(f)), YAML.load_file(f)] })',
            *map(str, (ROOT / '.github/actions').glob('*/action.yml'))], text=True))

        def actions_run_by(step):
            uses = step.get('uses')
            if uses is None:
                return set(), False
            local = '$/.github/actions/'
            if uses.startswith(local):
                runs = composites[uses[len(local):]]['runs']
                self.assertEqual(runs['using'], 'composite', uses)
                inner = set()
                for inner_step in runs['steps']:
                    inner |= actions_run_by(inner_step)[0]
                return inner, True
            name = uses.split('@')[0]
            return {name}, name == 'subosito/flutter-action'

        checked = 0
        for filename, workflow in self.workflows.items():
            for job_name, job in workflow['jobs'].items():
                running_composites = set()
                for index, step in enumerate(job.get('steps', [])):
                    waited = step.get('wait')
                    if waited is not None:
                        running_composites -= {waited} if isinstance(waited, str) else set(waited)
                    actions, composite = actions_run_by(step)
                    if step.get('background') or running_composites:
                        checked += 1
                        where = (filename, job_name, index, step.get('name') or step.get('uses'))
                        self.assertEqual(actions - self.EVENT_FILE_SAFE_ACTIONS, set(), where)
                    if step.get('background') and composite:
                        running_composites.add(step['id'])
        self.assertGreaterEqual(checked, 20)

    def test_payload_cache_can_only_be_saved_by_push_to_main_ci(self):
        for filename, workflow in self.workflows.items():
            for job in workflow['jobs'].values():
                for step in job.get('steps', []):
                    if step.get('with', {}).get('path') != 'assets/monkeymux/':
                        continue
                    uses = step.get('uses', '')
                    if uses.startswith('actions/cache/save@'):
                        self.assertEqual(filename, 'ci.yml')
                        self.assertIn("github.event_name == 'push'", step['if'])
                        self.assertIn("github.ref == 'refs/heads/main'", step['if'])
                    self.assertFalse(uses.startswith('actions/cache@'))
                    if uses.startswith('actions/upload-artifact@'):
                        self.assertTrue(step['with']['include-hidden-files'])

    def test_deployment_source_is_an_immutable_commit(self):
        for job in self.workflows['deploy-private.yml']['jobs'].values():
            if job.get('uses') == './.github/workflows/monkeymux-release-assets.yml':
                steps = self.workflows['monkeymux-release-assets.yml']['jobs']['monkeymux-assets']['steps']
                checkout = next(s for s in steps if s.get('uses', '').startswith('actions/checkout@'))
                self.assertEqual(checkout['with']['ref'], '${{ github.sha }}')
            elif 'uses' in job:
                self.assertEqual(job['with']['source-ref'], '${{ github.sha }}')
        for job in self.workflows['build-deploy.yml']['jobs'].values():
            for step in job.get('steps', []):
                if step.get('uses', '').startswith('actions/checkout@'):
                    self.assertNotEqual(step.get('with', {}).get('ref'), '${{ github.ref }}')

    def test_functions_are_tested_by_ci_and_deployed_only_from_main(self):
        jobs = self.workflows['ci.yml']['jobs']
        self.assertEqual(jobs['changes']['outputs']['functions'],
                         '${{ steps.filter.outputs.functions }}')
        self.assertIn("needs.changes.outputs.functions == 'true'", jobs['functions-test']['if'])
        self.assertIn('functions-test', jobs['ci']['needs'])
        self.assertIn('functions-test:$FUNCTIONS_TEST_RESULT', jobs['ci']['steps'][0]['run'])

        workflow = self.workflows['deploy-functions.yml']
        triggers = workflow.get('on', workflow.get('true'))
        self.assertEqual(triggers['push']['branches'], ['main'])
        self.assertEqual(triggers['push']['paths'], changes.FUNCTIONS_PATHS)
        self.assertNotIn('pull_request', triggers)
        self.assertNotIn('pull_request_target', triggers)
        # Only the deploy job may mint an OIDC token, and only on main; the
        # Workload Identity provider enforces the same ref and workflow file.
        self.assertEqual(workflow['permissions'], {'contents': 'read'})
        self.assertFalse(workflow['concurrency']['cancel-in-progress'])
        deploy = workflow['jobs']['deploy']
        self.assertEqual(deploy['if'], "github.ref == 'refs/heads/main'")
        self.assertEqual(deploy['permissions']['id-token'], 'write')
        steps = deploy['steps']
        names = [step.get('name') for step in steps]
        self.assertLess(names.index('Install and test'), names.index('Deploy'))
        # firebase-tools can exit 0 with a function missing, so the job checks
        # every deployed endpoint after the deploy.
        self.assertLess(names.index('Deploy'), names.index('Verify deployment'))
        verify = steps[names.index('Verify deployment')]['run']
        for function in ('pushNotify', 'registerPushDevice'):
            self.assertIn(function, verify)
        auth = next(s for s in steps if s.get('uses', '').startswith('google-github-actions/auth@'))
        self.assertNotIn('credentials_json', auth['with'])
        self.assertIn('workload_identity_provider', auth['with'])

    def test_profile_maintenance_supports_both_distribution_types(self):
        workflow = self.workflows['regenerate-ios-profiles.yml']
        triggers = workflow.get('on', workflow.get('true'))
        self.assertEqual(triggers['workflow_dispatch']['inputs']['profile-type']['options'],
                         ['appstore', 'adhoc'])

    def test_cache_probe_prefixes_match_workflow_cache_keys(self):
        import ci_cache_probe as cache_probe

        ci = self.workflows['ci.yml']
        jobs = ci['jobs']
        flutter_version = ci['env']['FLUTTER_VERSION']
        restore_action = json.loads(subprocess.check_output(
            ['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV[0]))',
             str(ROOT / '.github/actions/apple-cache-restore/action.yml')], text=True))
        restore_steps = {step['id']: step for step in restore_action['runs']['steps'] if 'id' in step}

        hashed_paths = set()

        def expand_template(template, variables, *, crlf=False):
            def replace_hash(match):
                paths = re.findall(r"'([^']+)'", match.group(1))
                self.assertTrue(paths, match.group(0))
                hashed_paths.update(paths)
                return cache_probe.github_hash_files(ROOT, paths, crlf=crlf)

            expanded = re.sub(r'\$\{\{\s*hashFiles\(([^)]+)\)\s*\}\}', replace_hash, template)
            for key, value in variables.items():
                expanded = expanded.replace('${{ ' + key + ' }}', value)
            expanded = expanded.removesuffix('${{ steps.toolchain.outputs.xcode }}')
            self.assertNotIn('${{', expanded)
            return expanded

        prefixes = cache_probe.required_cache_prefixes(ROOT, flutter_version)

        # Windows checks these files out with CRLF, and hashFiles hashes those
        # bytes, as long as .gitattributes sets no line endings for them.
        attributes = subprocess.check_output(
            ['git', 'check-attr', 'text', 'eol', '--', 'pubspec.lock', 'windows/CMakeLists.txt',
             'windows/runner/CMakeLists.txt', 'remote/monkeymux/go.sum'], cwd=ROOT, text=True)
        self.assertEqual(
            [line for line in attributes.splitlines() if not line.endswith(': unspecified')], [],
            'Update the Windows EOL handling in scripts/ci_cache_probe.py',
        )
        # Windows pub cache: warm-windows-pub and build-windows run on Windows.
        self.assertTrue(jobs['warm-windows-pub']['runs-on'].startswith('windows-'))
        self.assertTrue(jobs['build-windows']['runs-on'].startswith('windows-'))
        warm_win = next(s for s in jobs['warm-windows-pub']['steps']
                        if s.get('name') == 'Restore Windows pub cache')
        save_win = next(s for s in jobs['warm-windows-pub']['steps']
                        if s.get('name') == 'Save Windows pub cache')
        build_win = next(s for s in jobs['build-windows']['steps']
                         if s.get('name') == 'Restore Windows pub cache')
        self.assertEqual(warm_win['with']['key'], build_win['with']['key'])
        self.assertEqual(
            save_win['with']['key'],
            '${{ steps.' + warm_win['id'] + '.outputs.cache-primary-key }}',
        )
        expected_win_key = expand_template(
            warm_win['with']['key'], {'env.FLUTTER_VERSION': flutter_version}, crlf=True,
        )
        lf_win_key = expand_template(
            warm_win['with']['key'], {'env.FLUTTER_VERSION': flutter_version}, crlf=False,
        )
        self.assertNotEqual(expected_win_key, lf_win_key)
        self.assertEqual(prefixes['warm_windows_pub'], [expected_win_key])

        # Windows Go cache: warm-windows-go and go-test (windows) run on Windows,
        # so actions/setup-go hashes CRLF go.sum bytes.
        self.assertTrue(jobs['warm-windows-go']['runs-on'].startswith('windows-'))
        warm_go = next(s for s in jobs['warm-windows-go']['steps']
                       if s.get('uses', '').startswith('actions/setup-go@'))
        self.assertEqual(warm_go['with']['go-version-file'], 'remote/monkeymux/go.mod')
        self.assertEqual(warm_go['with']['cache-dependency-path'], 'remote/monkeymux/go.sum')
        go_version = cache_probe.go_version_from_mod(ROOT)
        self.assertTrue(go_version)
        go_sum_crlf = cache_probe.github_hash_files(ROOT, ['remote/monkeymux/go.sum'], crlf=True)
        go_sum_lf = cache_probe.github_hash_files(ROOT, ['remote/monkeymux/go.sum'], crlf=False)
        self.assertNotEqual(go_sum_crlf, go_sum_lf)
        self.assertEqual(
            prefixes['warm_windows_go'],
            [f'setup-go-Windows-x64-go-{go_version}-{go_sum_crlf}'],
        )
        hashed_paths.update({'remote/monkeymux/go.mod', 'remote/monkeymux/go.sum'})

        # Windows ccache + minimal Firebase C++ SDK caches (CRLF on Windows).
        win_ccache_restore = next(s for s in jobs['build-windows']['steps']
                                  if s.get('id') == 'win-ccache')
        win_ccache_save = next(s for s in jobs['build-windows']['steps']
                               if s.get('name') == 'Save Windows MSVC ccache')
        self.assertEqual(
            win_ccache_save['with']['key'],
            '${{ steps.win-ccache.outputs.cache-primary-key }}',
        )
        win_fb_restore = next(s for s in jobs['build-windows']['steps']
                              if s.get('id') == 'win-firebase-cache')
        win_fb_save = next(s for s in jobs['build-windows']['steps']
                           if s.get('name') == 'Save minimal Windows Firebase C++ SDK cache')
        self.assertEqual(
            win_fb_save['with']['key'],
            '${{ steps.win-firebase-cache.outputs.cache-primary-key }}',
        )
        expected_win_ccache = [
            expand_template(win_ccache_restore['with']['key'], {}, crlf=True),
            expand_template(win_fb_restore['with']['key'], {}, crlf=True),
        ]
        self.assertEqual(prefixes['warm_windows_ccache'], expected_win_ccache)

        # Linux Flutter/pub caches for ubuntu-latest test/check jobs.
        self.assertEqual(
            prefixes['warm_linux_flutter'],
            [
                f'flutter-linux-stable-{flutter_version}-x64-',
                f'flutter-pub-linux-stable-{flutter_version}-x64-',
            ],
        )
        linux_locks = cache_probe.all_pubspec_lock_paths(ROOT)
        self.assertIn('pubspec.lock', linux_locks)
        self.assertIn('third_party/xterm/pubspec.lock', linux_locks)
        hashed_paths.update(linux_locks)
        suffixes = cache_probe.required_cache_suffixes(ROOT, flutter_version)
        self.assertEqual(
            suffixes[f'flutter-pub-linux-stable-{flutter_version}-x64-'],
            '-' + cache_probe.github_hash_files(ROOT, linux_locks, crlf=False),
        )

        # Apple compilation and SPM workspace caches (LF checkout on macOS ARM64).
        for platform, target in [('ios', 'warm_ios'), ('macos', 'warm_macos')]:
            with self.subTest(platform=platform):
                apple_step = next(s for s in jobs[f'build-{platform}']['steps']
                                  if s.get('id') == 'apple-cache')
                dep_fp = expand_template(apple_step['with']['dependency-fingerprint'], {}, crlf=False)
                variables = {
                    'runner.os': 'macOS',
                    'runner.arch': 'ARM64',
                    'inputs.platform': apple_step['with']['platform'],
                    'inputs.configuration': apple_step['with']['configuration'],
                    'inputs.flutter-version': expand_template(
                        apple_step['with']['flutter-version'],
                        {'env.FLUTTER_VERSION': flutter_version},
                    ),
                    'inputs.dependency-fingerprint': dep_fp,
                }
                expected_apple_prefixes = [
                    expand_template(restore_steps[step_id]['with']['key'], variables)
                    for step_id in ['compilation', 'workspace']
                ]
                self.assertEqual(prefixes[target], expected_apple_prefixes)

        # cache-probe's sparse checkout must include every file hashed by the probe.
        sparse = {
            line.strip()
            for line in jobs['cache-probe']['steps'][0]['with']['sparse-checkout'].splitlines()
            if line.strip()
        }
        self.assertTrue(
            (hashed_paths | {'scripts/ci_cache_probe.py'}).issubset(sparse),
            f'Missing from cache-probe sparse-checkout: {(hashed_paths | {"scripts/ci_cache_probe.py"}) - sparse}',
        )

    def test_pull_request_workflows_gate_on_ready_for_ci_label(self):
        # All four PR workflows trigger only on `labeled` so intermediate agent
        # and review pushes stay silent, and isolate unrelated labels in their
        # concurrency groups so adding another label cannot cancel a live run.
        for name in ['ci.yml', 'security.yml', 'preview.yml', 'preview-ios.yml']:
            with self.subTest(workflow=name):
                workflow = self.workflows[name]
                triggers = workflow.get('on', workflow.get('true'))
                self.assertEqual(triggers['pull_request']['types'], ['labeled'])
                self.assertIn(
                    "github.event.label.name != 'ready-for-ci' && '-other-label'",
                    workflow['concurrency']['group'],
                )

        ci_jobs = self.workflows['ci.yml']['jobs']
        self.assertEqual(
            ci_jobs['changes']['if'],
            "github.event_name != 'pull_request' || github.event.label.name == 'ready-for-ci'",
        )
        gate = ci_jobs['ci']
        self.assertEqual(gate['permissions'], {
            'actions': 'read',
            'checks': 'read',
            'contents': 'read',
        })
        clear_job = ci_jobs['clear-ready-label']
        self.assertNotIn('needs', clear_job)
        self.assertEqual(clear_job['runs-on'], 'ubuntu-latest')
        self.assertEqual(clear_job['permissions'], {
            'actions': 'read',
            'contents': 'read',
            'issues': 'write',
            'pull-requests': 'write',
        })
        self.assertIn("github.event_name == 'pull_request'", clear_job['if'])
        self.assertIn("github.event.label.name == 'ready-for-ci'", clear_job['if'])
        self.assertIn('head.repo.full_name == github.repository', clear_job['if'])
        self.assertIn("github.run_attempt == '1'", clear_job['if'])
        self.assertFalse(any(s.get('uses', '').startswith('actions/checkout@') for s in clear_job['steps']))
        clear_step = next(s for s in clear_job['steps'] if s.get('name') == 'Clear ready-for-ci label')
        self.assertEqual(clear_step['if'], 'always()')
        self.assertTrue(clear_step['continue-on-error'])

        sec_jobs = self.workflows['security.yml']['jobs']
        self.assertEqual(
            sec_jobs['dependency-review']['if'],
            "github.event_name == 'push' || (github.event_name == 'pull_request' && github.event.label.name == 'ready-for-ci')",
        )
        self.assertEqual(
            sec_jobs['secret-scan']['if'],
            "github.event_name != 'pull_request' || github.event.label.name == 'ready-for-ci'",
        )

    def test_ci_gate_unrelated_label_preserves_prior_status_and_blocks_missing(self):
        gate_script = self.workflows['ci.yml']['jobs']['ci']['steps'][0]['run']
        self.assertIn('check_name=Detect%20Changes&filter=all', gate_script)
        self.assertIn('check_name=CI&filter=all', gate_script)
        base_env = {
            'GITHUB_REPOSITORY': 'depollsoft/MonkeySSH',
            'PR_HEAD_SHA': 'a' * 40,
            'CURRENT_RUN_ID': '999',
            'GH_TOKEN': 'test-token',
            'CHANGES_RESULT': 'skipped',
            'CACHE_PROBE_RESULT': 'skipped',
            'MONKEYMUX_ASSETS_RESULT': 'skipped',
            'WARM_LINUX_FLUTTER_RESULT': 'skipped',
            'WARM_LINUX_TESTS_RESULT': 'skipped',
            'CHECK_RESULT': 'skipped',
            'TOOLING_RESULT': 'skipped',
            'TEST_RESULT': 'skipped',
            'TERMINAL_TEST_RESULT': 'skipped',
            'ESCTEST_RESULT': 'skipped',
            'GO_TEST_RESULT': 'skipped',
            'FUNCTIONS_TEST_RESULT': 'skipped',
            'ANDROID_RESULT': 'skipped',
            'IOS_RESULT': 'skipped',
            'MACOS_RESULT': 'skipped',
            'WARM_WINDOWS_PUB_RESULT': 'skipped',
            'WARM_WINDOWS_GO_RESULT': 'skipped',
            'WINDOWS_RESULT': 'skipped',
            'LINUX_RESULT': 'skipped',
        }

        def ck(check_id, run_id, status='completed', conclusion='success', app='github-actions'):
            url = (
                f'https://github.com/depollsoft/MonkeySSH/actions/runs/{run_id}/job/{check_id}'
                if app == 'github-actions' else f'https://example.com/{check_id}'
            )
            return {
                'id': check_id,
                'app': {'slug': app},
                'status': status,
                'conclusion': conclusion,
                'details_url': url,
            }

        def wf_run(run_id, status='completed', conclusion='success', event='pull_request'):
            return {'id': run_id, 'status': status, 'conclusion': conclusion, 'event': event}

        def run_gate(
            event_label,
            runs_pages=None,
            dc_pages=None,
            ci_pages=None,
            fail_on='',
            event_name='pull_request',
            changes_result='skipped',
        ):
            def encode(pages, key):
                if pages is None:
                    return json.dumps({key: []})
                if isinstance(pages, str):
                    return pages
                return '\n'.join(json.dumps({key: page}) for page in pages)

            with tempfile.TemporaryDirectory() as temp:
                bin_dir = Path(temp)
                (bin_dir / 'runs.json').write_text(encode(runs_pages, 'workflow_runs'))
                (bin_dir / 'dc.json').write_text(encode(dc_pages, 'check_runs'))
                (bin_dir / 'ci.json').write_text(encode(ci_pages, 'check_runs'))
                gh = bin_dir / 'gh'
                gh.write_text(
                    '#!/bin/sh\n'
                    'endpoint="$3"\n'
                    'case "$endpoint" in\n'
                    '  *"/actions/workflows/ci.yml/runs?"*)\n'
                    '    [ "$FAKE_FAIL_ON" = "runs" ] && exit 1\n'
                    '    cat "$FAKE_DIR/runs.json"\n'
                    '    ;;\n'
                    '  *"check_name=Detect%20Changes&filter=all"*)\n'
                    '    [ "$FAKE_FAIL_ON" = "dc" ] && exit 1\n'
                    '    cat "$FAKE_DIR/dc.json"\n'
                    '    ;;\n'
                    '  *"check_name=CI&filter=all"*)\n'
                    '    [ "$FAKE_FAIL_ON" = "ci" ] && exit 1\n'
                    '    cat "$FAKE_DIR/ci.json"\n'
                    '    ;;\n'
                    '  *)\n'
                    '    echo "unexpected endpoint: $endpoint" >&2\n'
                    '    exit 2\n'
                    '    ;;\n'
                    'esac\n',
                )
                gh.chmod(0o755)
                env = {
                    **os.environ,
                    **base_env,
                    'PATH': str(bin_dir) + os.pathsep + os.environ['PATH'],
                    'EVENT_NAME': event_name,
                    'EVENT_LABEL': event_label,
                    'CHANGES_RESULT': changes_result,
                    'FAKE_DIR': str(bin_dir),
                    'FAKE_FAIL_ON': fail_on,
                }
                return subprocess.run(
                    ['bash', '-e', '-c', gate_script],
                    capture_output=True,
                    text=True,
                    env=env,
                )

        # No prior validation run: unrelated label must fail closed, not bypass.
        res = run_gate('bug')
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('ready-for-ci', res.stdout)
        self.assertIn('latest validation state: missing', res.stdout)

        # Prior validation A passed, then active validation B is still running:
        # unrelated label must fail closed rather than copying A's stale success.
        res = run_gate(
            'bug',
            runs_pages=[[wf_run(100), wf_run(200, status='in_progress', conclusion=None)]],
            dc_pages=[[ck(10, 100), ck(20, 200)]],
            ci_pages=[[ck(15, 100)]],
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('latest validation state: active', res.stdout)

        # Prior validation A passed, unrelated-label run C copied A with a higher
        # CI check ID, and newer validation B failed: C (skipped Detect Changes)
        # must be ignored so B's failure is not masked.
        res = run_gate(
            'bug',
            runs_pages=[[wf_run(100), wf_run(200, conclusion='failure'), wf_run(300), wf_run(999)]],
            dc_pages=[[
                ck(10, 100),
                ck(20, 200),
                ck(30, 300, conclusion='skipped'),
                ck(90, 999, conclusion='skipped'),
            ]],
            ci_pages=[[
                ck(15, 100),
                ck(25, 200, conclusion='failure'),
                ck(35, 300, conclusion='success'),
                ck(40, 400, conclusion='success', app='third-party-app'),
                ck(95, 999, conclusion='success'),
            ]],
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('latest validation state: failure', res.stdout)

        # Prior validation succeeded across paginated output (even after an
        # earlier cancelled validation run and alongside unrelated-label runs).
        res = run_gate(
            'enhancement',
            runs_pages=[
                [wf_run(100, conclusion='cancelled'), wf_run(150)],
                [wf_run(250), wf_run(260, conclusion='failure'), wf_run(999)],
            ],
            dc_pages=[
                [ck(10, 100, conclusion='cancelled'), ck(15, 150, conclusion='skipped')],
                [ck(20, 250), ck(26, 260, conclusion='skipped'), ck(90, 999, conclusion='skipped')],
            ],
            ci_pages=[
                [ck(11, 100, conclusion='cancelled'), ck(16, 150)],
                [ck(25, 250), ck(27, 260, conclusion='failure'), ck(95, 999)],
            ],
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('Preserving prior passing CI check', res.stdout)

        # Re-running failed jobs on an earlier failed validation run A produces a
        # higher CI check ID than B's failure and preserves green once completed.
        res = run_gate(
            'enhancement',
            runs_pages=[[wf_run(100), wf_run(200, conclusion='failure')]],
            dc_pages=[[ck(10, 100), ck(20, 200)]],
            ci_pages=[[ck(15, 100, conclusion='failure'), ck(25, 200, conclusion='failure'), ck(35, 100)]],
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        # While a re-run of A is still in_progress, fail closed even if an earlier
        # attempt succeeded.
        res = run_gate(
            'enhancement',
            runs_pages=[[wf_run(100, status='in_progress', conclusion=None)]],
            dc_pages=[[ck(10, 100)]],
            ci_pages=[[ck(15, 100)]],
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('latest validation state: active', res.stdout)

        # A successful workflow with no matching CI check must fail closed
        # rather than falling back to run.conclusion == 'success'.
        res = run_gate(
            'enhancement',
            runs_pages=[[wf_run(100, conclusion='success')]],
            dc_pages=[[ck(10, 100, conclusion='success')]],
            ci_pages=[],
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('latest validation state: incomplete', res.stdout)

        # A cancelled re-run whose older attempt had a green CI check must fail
        # closed rather than returning the stale CI check's 'success'.
        res = run_gate(
            'enhancement',
            runs_pages=[[wf_run(100, conclusion='cancelled')]],
            dc_pages=[[ck(10, 100, conclusion='success')]],
            ci_pages=[[ck(15, 100, conclusion='success')]],
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('latest validation state: cancelled', res.stdout)

        # A newer Detect Changes check (dc.id > ci.id) with only an older green
        # CI check must fail closed rather than returning 'success'.
        res = run_gate(
            'enhancement',
            runs_pages=[[wf_run(100, conclusion='success')]],
            dc_pages=[[ck(10, 100), ck(20, 100)]],
            ci_pages=[[ck(15, 100, conclusion='success')]],
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('latest validation state: incomplete', res.stdout)

        # API error on any lookup fails closed.
        for fail_target in ['runs', 'dc', 'ci']:
            with self.subTest(fail_target=fail_target):
                res = run_gate(
                    'enhancement',
                    runs_pages=[[wf_run(100)]],
                    dc_pages=[[ck(10, 100)]],
                    ci_pages=[[ck(15, 100)]],
                    fail_on=fail_target,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertIn('latest validation state: api_error', res.stdout)

        # Defense in depth: ready-for-ci PR run requires changes == success.
        res = run_gate('ready-for-ci', changes_result='skipped')
        self.assertNotEqual(res.returncode, 0)
        res = run_gate('ready-for-ci', changes_result='success')
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_clear_ready_label_guards_newer_events_and_handles_http_statuses(self):
        clear_script = next(
            s['run'] for s in self.workflows['ci.yml']['jobs']['clear-ready-label']['steps']
            if s.get('name') == 'Clear ready-for-ci label'
        )

        def run_clear(
            http_code='200',
            run_created_at='2026-12-05T23:00:51Z',
            event_pages=None,
            fail_on='',
        ):
            if event_pages is None:
                event_pages = [[
                    {'id': 1, 'event': 'labeled', 'label': {'name': 'ready-for-ci'}, 'created_at': '2026-12-05T23:00:49Z'},
                    {'id': 2, 'event': 'labeled', 'label': {'name': 'bug'}, 'created_at': '2026-12-05T23:00:55Z'},
                    {'id': 3, 'event': 'review_requested', 'label': None, 'created_at': '2026-12-05T23:00:56Z'},
                ]]
            with tempfile.TemporaryDirectory() as temp:
                bin_dir = Path(temp)
                called_marker = bin_dir / 'curl_called'
                (bin_dir / 'events.json').write_text('\n'.join(json.dumps(page) for page in event_pages))
                gh = bin_dir / 'gh'
                gh.write_text(
                    '#!/bin/sh\n'
                    'case "$*" in\n'
                    '  *"/actions/runs/"*)\n'
                    '    [ "$FAKE_FAIL_ON" = "run" ] && exit 1\n'
                    '    printf "%s\\n" "$FAKE_RUN_CREATED_AT"\n'
                    '    ;;\n'
                    '  *"/issues/123/events?"*)\n'
                    '    [ "$FAKE_FAIL_ON" = "events" ] && exit 1\n'
                    '    cat "$FAKE_DIR/events.json"\n'
                    '    ;;\n'
                    '  *)\n'
                    '    echo "unexpected gh args: $*" >&2\n'
                    '    exit 2\n'
                    '    ;;\n'
                    'esac\n',
                )
                gh.chmod(0o755)
                curl = bin_dir / 'curl'
                curl.write_text(
                    '#!/bin/sh\n'
                    'touch "$FAKE_DIR/curl_called"\n'
                    'printf "%s" "$FAKE_HTTP_CODE"\n',
                )
                curl.chmod(0o755)
                res = subprocess.run(
                    ['bash', '-e', '-c', clear_script],
                    capture_output=True,
                    text=True,
                    env={
                        **os.environ,
                        'PATH': str(bin_dir) + os.pathsep + os.environ['PATH'],
                        'GITHUB_API_URL': 'https://api.github.com',
                        'GITHUB_REPOSITORY': 'depollsoft/MonkeySSH',
                        'PR_NUMBER': '123',
                        'CURRENT_RUN_ID': '500',
                        'GH_TOKEN': 'test-token',
                        'FAKE_DIR': str(bin_dir),
                        'FAKE_HTTP_CODE': http_code,
                        'FAKE_RUN_CREATED_AT': run_created_at,
                        'FAKE_FAIL_ON': fail_on,
                    },
                )
                return res, called_marker.exists()

        # Clears label cleanly on 200/204/404 and warns (exits non-zero) on 500,
        # ignoring unrelated newer labels like 'bug'.
        for http_code, should_pass in [('200', True), ('204', True), ('404', True), ('500', False)]:
            with self.subTest(http_code=http_code):
                res, called = run_clear(http_code=http_code)
                self.assertTrue(called)
                if should_pass:
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                else:
                    self.assertNotEqual(res.returncode, 0)

        # Newer ready-for-ci labeled event on a later page postdates this run:
        # skip deletion without invoking curl so the newer run's label stays intact.
        res, called = run_clear(
            event_pages=[
                [{'id': 1, 'event': 'labeled', 'label': {'name': 'ready-for-ci'}, 'created_at': '2026-12-05T23:00:49Z'}],
                [
                    {'id': 2, 'event': 'unlabeled', 'label': {'name': 'ready-for-ci'}, 'created_at': '2026-12-05T23:00:53Z'},
                    {'id': 3, 'event': 'labeled', 'label': {'name': 'ready-for-ci'}, 'created_at': '2026-12-05T23:00:55Z'},
                ],
            ],
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertFalse(called)
        self.assertIn('Skipping label cleanup', res.stdout)

        # Lookup failure leaves the label untouched instead of deleting blindly.
        for fail_target in ['run', 'events']:
            with self.subTest(fail_target=fail_target):
                res, called = run_clear(fail_on=fail_target)
                self.assertNotEqual(res.returncode, 0)
                self.assertFalse(called)


class TestShardAndHelperScriptsTest(unittest.TestCase):
    def test_ci_test_shard_covers_every_repo_test_file_exactly_once(self):
        import ci_test_shard as sharder

        test_root = ROOT / 'test'
        discovered = sharder.discover_test_files(test_root)
        self.assertGreater(len(discovered), 0)
        expected = sorted(p.relative_to(ROOT).as_posix() for p in discovered)

        timings = json.loads((ROOT / 'scripts/ci_test_timings.json').read_text())
        self.assertTrue(timings)
        shards_a = sharder.partition_shards(discovered, 16, test_root, ROOT, timings=timings)
        shards_b = sharder.partition_shards(discovered[::-1], 16, test_root, ROOT, timings=timings)
        self.assertEqual(shards_a, shards_b)

        seen = []
        weights = []
        for weight, items in shards_a:
            self.assertGreater(weight, 0)
            weights.append(weight)
            seen.extend(items)
        # Zero omissions and zero duplicates across shards.
        self.assertEqual(len(seen), len(set(seen)))
        self.assertEqual(sorted(seen), expected)
        # LPT packing keeps shard weights tightly balanced.
        self.assertLessEqual(max(weights) - min(weights), max(weights) * 0.15)

    def test_sliced_suites_have_an_entry_point_for_every_slice(self):
        # A missing entry point would drop its slice of the tests in silence.
        screens = ROOT / 'test/presentation/screens'
        parts = {}
        for path in screens.glob('terminal_screen*_test.dart'):
            call = re.search(
                r'registerTerminalScreenTests\(\s*partIndex: (\d+)(?:,\s*slice: (\d+))?(?:,\s*slices: (\d+))?,?\s*\)',
                path.read_text(encoding='utf-8'))
            if call:
                part, index, count = (int(value or default) for value, default in zip(call.groups(), (0, 0, 1)))
                parts.setdefault(part, []).append((index, count))
        cases = (screens / 'terminal_screen_cases.dart').read_text(encoding='utf-8')
        self.assertEqual(set(parts), {int(n) for n in re.findall(r'partIndex == (\d+)', cases)})
        for part, slices in parts.items():
            self.assertEqual(sorted(slices), [(i, len(slices)) for i in range(len(slices))], part)

        chat = (ROOT / 'test/widget/agent_chat_screen_test.dart').read_text(encoding='utf-8')
        count = int(re.search(r'TestSlice\(slice, count: (\d+)\)', chat)[1])
        indexes = [
            int(call[1]) for path in (ROOT / 'test/widget').glob('agent_chat_screen*_test.dart')
            if (call := re.search(r'=> registerAgentChatScreenTests\(slice: (\d+)\)', path.read_text(encoding='utf-8')))
        ]
        self.assertEqual(sorted(indexes), list(range(count)))

    def test_ci_test_shard_uses_history_and_runs_slowest_first(self):
        # With identical source and misleading filenames, the longest
        # suites should start on different runners, ahead of the short ones.
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'test').mkdir()
            (root / 'scripts').mkdir()
            for name in 'abcde':
                (root / f'test/{name}_test.dart').write_text('void main() {}')
            (root / 'scripts/ci_test_timings.json').write_text(json.dumps({
                'test/a_test.dart': 0.0,
                'test/b_test.dart': 1.0,
                'test/d_test.dart': 25.0,
                'test/e_test.dart': 26.0,
                'test/deleted_test.dart': 300.0,
            }))
            shards = []
            for index in range(2):
                proc = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/ci_test_shard.py'),
                     '--total-shards', '2', '--shard-index', str(index), '--run', '--',
                     sys.executable, '-c', 'import json, sys; print(json.dumps(sys.argv[1:]))'],
                    cwd=root, capture_output=True, text=True, check=True,
                )
                shards.append(json.loads(proc.stdout))
            self.assertEqual([items[0] for items in shards], ['test/e_test.dart', 'test/d_test.dart'])
            self.assertEqual(sorted(p for items in shards for p in items),
                             [f'test/{name}_test.dart' for name in 'abcde'])

    def test_ci_timings_distinguish_interleaved_suites_and_other_jobs(self):
        from ci_test_timings import suite_spans

        def line(stamp, path, job='Test (Shard 1/10)'):
            return (f'{job}\tRun tests\t2026-12-12T00:00:{stamp}Z '
                    f'✅ /home/runner/work/repo/repo/test/{path}_test.dart: passes')

        spans = suite_spans([
            line('01.0000000', 'a'), line('02.0000000', 'b'), line('02.5000000', 'a'),
            line('03.0000000', 'c'), line('04.0000000', 'b'), line('05.0000000', 'b'),
            line('06.0000000', 'a', job='Build Windows'), 'unrelated log line',
        ])
        self.assertEqual(spans, {'test/a_test.dart': 1.5, 'test/b_test.dart': 3.0})

    def test_ci_timings_strips_utf8_bom_on_timestamps(self):
        from ci_test_timings import suite_spans

        spans = suite_spans([
            'Test (Shard 0/10)\tRun tests\t\ufeff2026-12-20T09:00:01.0000000Z '
            '✅ /home/runner/work/repo/repo/test/bom_test.dart: first',
            'Test (Shard 0/10)\tRun tests\t2026-12-20T09:00:04.2500000Z '
            '✅ /home/runner/work/repo/repo/test/bom_test.dart: second',
        ])
        self.assertEqual(spans, {'test/bom_test.dart': 3.25})

    def test_ci_test_shard_weights_bundled_cases_and_handles_empty_shards(self):
        import ci_test_shard as sharder

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            test_dir = root / 'test'
            test_dir.mkdir()
            (test_dir / 'heavy_cases.dart').write_text(
                'void register() {\n' + '  testWidgets("w", (t) async {});\n' * 20 + '}\n'
            )
            (test_dir / 'heavy_test.dart').write_text("import 'heavy_cases.dart';\nvoid main() {}\n")
            (test_dir / 'light_test.dart').write_text('void main() { test("x", () {}); }\n')

            files = sharder.discover_test_files(test_dir)
            self.assertGreater(
                sharder.estimate_weight(test_dir / 'heavy_test.dart', test_dir),
                sharder.estimate_weight(test_dir / 'light_test.dart', test_dir) * 5,
            )
            # 2 files across 4 shards leaves shards 2 and 3 empty; --run must skip cleanly.
            shards = sharder.partition_shards(files, 4, test_dir, base_dir=root)
            self.assertEqual(sorted(p for _, items in shards for p in items),
                             ['test/heavy_test.dart', 'test/light_test.dart'])
            proc = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/ci_test_shard.py'),
                 '--total-shards', '4', '--shard-index', '3', '--run', '--', 'false'],
                cwd=root, capture_output=True, text=True, check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            proc_nonempty = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/ci_test_shard.py'),
                 '--total-shards', '4', '--shard-index', '0', '--run', '--',
                 sys.executable, '-c', 'import sys; print(",".join(sys.argv[1:]))'],
                cwd=root, capture_output=True, text=True, check=True,
            )
            self.assertEqual(proc_nonempty.stdout.strip(), 'test/heavy_test.dart')

            # Zero total discovered test files must fail --run instead of passing silently.
            empty_dir = root / 'empty_tests'
            empty_dir.mkdir()
            proc_empty_root = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/ci_test_shard.py'),
                 '--test-dir', 'empty_tests', '--total-shards', '4',
                 '--shard-index', '0', '--run', '--', 'true'],
                cwd=root, capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(proc_empty_root.returncode, 0)
            self.assertIn('No *_test.dart files discovered', proc_empty_root.stderr)

    def test_ci_test_shard_divides_shared_cases_weight_by_importer_count(self):
        import ci_test_shard as sharder

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            test_dir = root / 'test'
            test_dir.mkdir()
            cases_body = 'void register() {\n' + '  testWidgets("w", (t) async {});\n' * 40 + '}\n'
            (test_dir / 'shared_cases.dart').write_text(cases_body)
            for idx in range(1, 5):
                (test_dir / f'shared_part{idx}_test.dart').write_text(
                    "import 'shared_cases.dart';\nvoid main() {}\n"
                )
            (test_dir / 'solo_cases.dart').write_text(cases_body)
            (test_dir / 'solo_test.dart').write_text(
                "import 'solo_cases.dart';\nvoid main() {}\n"
            )

            files = sharder.discover_test_files(test_dir)
            shards = sharder.partition_shards(files, 5, test_dir, base_dir=root)
            weight_by_file = {items[0]: weight for weight, items in shards}
            solo_weight = weight_by_file['test/solo_test.dart']
            part_weights = [weight_by_file[f'test/shared_part{i}_test.dart'] for i in range(1, 5)]
            # Each of the 4 shared entrypoints gets 1/4 of shared_cases.dart rather
            # than counting the entire file 4x.
            self.assertEqual(len(set(part_weights)), 1)
            self.assertLess(part_weights[0], solo_weight // 2)
            self.assertLessEqual(sum(part_weights), solo_weight + 3 * sharder.BASE_FILE_WEIGHT)

        # Verify against the real repo's 4-way terminal_screen_cases.dart split.
        repo_test_root = ROOT / 'test'
        repo_files = sharder.discover_test_files(repo_test_root)
        unshared = sharder.estimate_weight(
            repo_test_root / 'presentation/screens/terminal_screen_test.dart',
            repo_test_root,
        )
        importers = {}
        for path in repo_files:
            for src in sharder._collect_local_sources(path, repo_test_root):
                importers[src] = importers.get(src, 0) + 1
        shared = sharder.estimate_weight(
            repo_test_root / 'presentation/screens/terminal_screen_test.dart',
            repo_test_root,
            source_importers=importers,
        )
        self.assertLess(shared, unshared // 3)

    def test_ci_cache_probe_matches_cache_prefixes_and_fails_open(self):
        import ci_cache_probe as cache_probe

        prefixes = cache_probe.required_cache_prefixes(ROOT, '3.50.4')
        self.assertEqual(
            set(prefixes.keys()),
            {
                'warm_ios', 'warm_macos', 'warm_linux_flutter',
                'warm_windows_pub', 'warm_windows_go', 'warm_windows_ccache',
            },
        )
        for key in prefixes['warm_ios']:
            self.assertIn('-3.50.4-', key)
            self.assertTrue(key.endswith('-'))
        for key in prefixes['warm_macos']:
            self.assertIn('-3.50.4-', key)
            self.assertTrue(key.endswith('-'))
        self.assertEqual(
            prefixes['warm_linux_flutter'],
            ['flutter-linux-stable-3.50.4-x64-', 'flutter-pub-linux-stable-3.50.4-x64-'],
        )
        self.assertTrue(prefixes['warm_windows_pub'][0].startswith('windows-pub-v1-3.50.4-'))
        self.assertTrue(prefixes['warm_windows_go'][0].startswith('setup-go-Windows-x64-go-'))
        self.assertTrue(prefixes['warm_windows_ccache'][0].startswith('windows-ccache-v1-'))
        self.assertTrue(prefixes['warm_windows_ccache'][1].startswith('windows-firebase-sdk-v1-'))

        # go_version_from_mod prefers `toolchain goX.Y.Z` and falls back to `go X.Y`.
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            (tmp / 'a.mod').write_text('module m\ngo 1.26.0\ntoolchain go1.26.9\n')
            (tmp / 'b.mod').write_text('module m\ngo 1.25.1\n')
            self.assertEqual(cache_probe.go_version_from_mod(tmp, 'a.mod'), '1.26.9')
            self.assertEqual(cache_probe.go_version_from_mod(tmp, 'b.mod'), '1.25.1')

        # github_hash_files normalizes line endings deterministically regardless
        # of host checkout EOL style.
        with tempfile.TemporaryDirectory() as temp:
            tmp = Path(temp)
            (tmp / 'lf.txt').write_bytes(b'line1\nline2\n')
            (tmp / 'crlf.txt').write_bytes(b'line1\r\nline2\r\n')
            lf_from_lf = cache_probe.github_hash_files(tmp, ['lf.txt'], crlf=False)
            lf_from_crlf = cache_probe.github_hash_files(tmp, ['crlf.txt'], crlf=False)
            crlf_from_lf = cache_probe.github_hash_files(tmp, ['lf.txt'], crlf=True)
            crlf_from_crlf = cache_probe.github_hash_files(tmp, ['crlf.txt'], crlf=True)
            self.assertEqual(lf_from_lf, lf_from_crlf)
            self.assertEqual(crlf_from_lf, crlf_from_crlf)
            self.assertNotEqual(lf_from_lf, crlf_from_lf)

        # Simulate iOS warm, Linux Flutter SDK+pub warm (matching suffix),
        # macOS compile missing, Windows caches missing.
        pub_suffix = cache_probe.required_cache_suffixes(ROOT, '3.50.4')[
            'flutter-pub-linux-stable-3.50.4-x64-'
        ]

        class _FakeResp:
            def __init__(self, count, keys=None):
                body = {'total_count': count}
                if keys is not None:
                    body['actions_caches'] = [{'key': k} for k in keys]
                self._payload = json.dumps(body).encode('utf-8')
            def read(self):
                return self._payload
            def __enter__(self):
                return self
            def __exit__(self, *args):
                return False

        def fake_urlopen(request, timeout=15):
            url = request.full_url
            if 'ios-compile-v1-' in url or 'spm-workspace-v1-macOS-ARM64-3.50.4-ios-' in url:
                return _FakeResp(1)
            if 'spm-workspace-v1-macOS-ARM64-3.50.4-macos-' in url:
                return _FakeResp(1)
            if 'flutter-linux-stable-3.50.4-x64-' in url:
                return _FakeResp(1)
            if 'flutter-pub-linux-stable-3.50.4-x64-' in url:
                return _FakeResp(
                    1,
                    keys=[f'flutter-pub-linux-stable-3.50.4-x64-deadbeef{pub_suffix}'],
                )
            return _FakeResp(0)

        result = cache_probe.probe(ROOT, '3.50.4', 'owner/repo', 'tok', urlopen=fake_urlopen)
        self.assertEqual(
            result,
            {
                'warm_ios': False,
                'warm_macos': True,
                'warm_linux_flutter': False,
                'warm_windows_pub': True,
                'warm_windows_go': True,
                'warm_windows_ccache': True,
            },
        )

        # Missing token fails open cleanly with exit 0 and all false;
        # --check-key fails closed to hit=false.
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / 'gh_output'
            proc = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/ci_cache_probe.py')],
                cwd=ROOT, capture_output=True, text=True, check=True,
                env={**os.environ, 'FLUTTER_VERSION': '3.50.4', 'GITHUB_REPOSITORY': 'o/r',
                     'GH_TOKEN': '', 'GITHUB_OUTPUT': str(out)},
            )
            self.assertIn('::warning::', proc.stdout)
            self.assertEqual(
                out.read_text(),
                'warm_ios=false\nwarm_macos=false\nwarm_linux_flutter=false\n'
                'warm_windows_pub=false\nwarm_windows_go=false\nwarm_windows_ccache=false\n',
            )
            key_out = Path(temp) / 'key_output'
            proc_key = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/ci_cache_probe.py'), '--check-key', 'monkeymux-assets-v1-Linux-abc'],
                cwd=ROOT, capture_output=True, text=True, check=True,
                env={**os.environ, 'GITHUB_REPOSITORY': 'o/r', 'GH_TOKEN': '', 'GITHUB_OUTPUT': str(key_out)},
            )
            self.assertIn('::warning::', proc_key.stdout)
            self.assertEqual(key_out.read_text(), 'hit=false\n')

    def test_fetch_windows_firebase_sdk_extracts_minimal_slice_and_fails_open(self):
        import io
        import zipfile
        import fetch_windows_firebase_sdk as fb

        buf = io.BytesIO()
        with zipfile.ZipFile(buf, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr('firebase_cpp_sdk_windows/CMakeLists.txt', 'cmake_minimum_required(VERSION 3.22)\n')
            zf.writestr(
                'firebase_cpp_sdk_windows/include/firebase/version.h',
                '#define FIREBASE_VERSION_MAJOR 14\n'
                '#define FIREBASE_VERSION_MINOR 0\n'
                '#define FIREBASE_VERSION_REVISION 0\n',
            )
            zf.writestr('firebase_cpp_sdk_windows/libs/windows/VS2019/MD/x64/Release/firebase_app.lib', b'APP' * 100)
            zf.writestr('firebase_cpp_sdk_windows/libs/windows/VS2019/MD/x64/Release/firebase_app_check.lib', b'CHK' * 50)
            zf.writestr('firebase_cpp_sdk_windows/libs/windows/VS2019/MD/x64/Release/firebase_firestore.lib', b'FS' * 200)
            zf.writestr('firebase_cpp_sdk_windows/libs/windows/VS2019/MT/x64/Debug/firebase_app.lib', b'MT' * 200)
        archive = buf.getvalue()

        class _RangeResp:
            def __init__(self, status, data, headers=None):
                self.status = status
                self._data = data
                self.headers = headers or {}
            def read(self):
                return self._data
            def __enter__(self):
                return self
            def __exit__(self, *args):
                return False

        def fake_urlopen(request, timeout=30):
            if request.get_method() == 'HEAD':
                return _RangeResp(200, b'', {'Content-Length': str(len(archive))})
            rng = request.get_header('Range')
            start, end = map(int, rng.removeprefix('bytes=').split('-'))
            return _RangeResp(206, archive[start : end + 1])

        with tempfile.TemporaryDirectory() as temp:
            dest = Path(temp) / 'sdk'
            count, _ = fb.fetch_minimal_sdk('14.0.0', dest, include_firestore=False, urlopen=fake_urlopen)
            self.assertEqual(count, 4)
            self.assertTrue(fb.is_valid_sdk_dir(dest, '14.0.0'))
            self.assertFalse(fb.is_valid_sdk_dir(dest, '14.0.0', include_firestore=True))
            self.assertFalse((dest / 'libs/windows/VS2019/MD/x64/Release/firebase_firestore.lib').exists())
            self.assertFalse((dest / 'libs/windows/VS2019/MT').exists())

            # Backslash traversal and ZIP64 sentinels must be rejected cleanly.
            self.assertFalse(fb.should_extract('include\\..\\evil.h'))
            self.assertFalse(fb.should_extract('include/..\\evil.h'))
            zip64_eocd = b'PK\x05\x06' + b'\x00' * 8 + b'\xff\xff\xff\xff\xff\xff\xff\xff\x00\x00'

            def fake_zip64_urlopen(request, timeout=30):
                if request.get_method() == 'HEAD':
                    return _RangeResp(200, b'', {'Content-Length': str(len(zip64_eocd))})
                return _RangeResp(206, zip64_eocd)

            with self.assertRaisesRegex(ValueError, 'ZIP64'):
                fb.fetch_minimal_sdk('14.0.0', Path(temp) / 'z64', urlopen=fake_zip64_urlopen)

            # HTTP 200 on a Range request must fail before reading the full body.
            class _NoReadResp:
                status = 200
                headers = {}

                def read(self):
                    raise AssertionError('must not read HTTP 200 body on range request')

                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False

            with self.assertRaisesRegex(RuntimeError, '206'):
                fb._http_range(
                    'https://example.invalid/sdk.zip',
                    0,
                    15,
                    urlopen=lambda req, timeout=30: _NoReadResp(),
                )

            # Corrupted DEFLATE payloads (zlib.error) must still fail open in main().
            import zlib
            from unittest import mock

            zlib_env = Path(temp) / 'gh_env_zlib'
            buf_out = io.StringIO()
            with (
                mock.patch.dict(os.environ, {'GITHUB_ENV': str(zlib_env)}),
                mock.patch.object(fb, 'fetch_minimal_sdk', side_effect=zlib.error('bad deflate')),
                mock.patch('sys.stdout', buf_out),
            ):
                rc = fb.main(['--repo-root', temp, '--dest', str(Path(temp) / 'bad-sdk'), '--version', '14.0.0'])
            self.assertEqual(rc, 0)
            self.assertIn('::warning::', buf_out.getvalue())
            self.assertFalse(zlib_env.exists())

            # Fails open with exit 0 and does not write FIREBASE_CPP_SDK_DIR when package_config is missing.
            env_file = Path(temp) / 'gh_env'
            proc = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/fetch_windows_firebase_sdk.py'),
                 '--repo-root', temp, '--dest', str(Path(temp) / 'empty-sdk')],
                capture_output=True, text=True, check=True,
                env={**os.environ, 'GITHUB_ENV': str(env_file)},
            )
            self.assertIn('::warning::', proc.stdout)
            self.assertFalse(env_file.exists())

        # Editing the helper triggers windows + windows_native + run_check.
        res = changes.classify(['scripts/fetch_windows_firebase_sdk.py'])
        self.assertTrue(res['windows'])
        self.assertTrue(res['windows_native'])
        self.assertTrue(res['run_check'])

    def test_run_script_tests_discovers_parallel_suites_and_propagates_failures(self):
        import run_script_tests as runner

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            suite_dir = root / 'tests'
            suite_dir.mkdir()
            (suite_dir / 'a_test.py').write_text(
                'import unittest\nclass A(unittest.TestCase):\n    def test_ok(self): self.assertTrue(True)\n'
            )
            (suite_dir / 'b_test.py').write_text(
                'import unittest\nclass B(unittest.TestCase):\n    def test_ok(self): self.assertEqual(1, 1)\n'
            )
            code, results = runner.run_suites(suite_dir, jobs=2, repo_root=root)
            self.assertEqual(code, 0)
            self.assertEqual([r[0] for r in results], ['tests/a_test.py', 'tests/b_test.py'])

            (suite_dir / 'c_test.py').write_text(
                'import unittest\nclass C(unittest.TestCase):\n    def test_fail(self): self.fail("boom")\n'
            )
            code, results = runner.run_suites(suite_dir, jobs=2, repo_root=root)
            self.assertEqual(code, 1)
            self.assertEqual(len(results), 3)


if __name__ == '__main__':
    unittest.main()
