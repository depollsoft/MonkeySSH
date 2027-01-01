#!/usr/bin/env python3
"""Classify a complete Git diff without requiring Flutter or full history."""

import os
from pathlib import Path
import subprocess


PLATFORMS = ('android', 'ios', 'macos', 'windows', 'linux')
# `<platform>_native` is true only when that platform's own native sources moved,
# which is a much narrower signal than `<platform>` (which also fires on shared
# inputs such as pubspec.lock). CI uses it to keep the expensive Apple/Windows
# builds off the pull_request path unless the platform itself changed.
NATIVE_OUTPUTS = tuple(f'{platform}_native' for platform in PLATFORMS)
OUTPUTS = ('run_check', 'go', 'tooling', 'third_party', 'deps', 'functions',
           *PLATFORMS, *NATIVE_OUTPUTS)

# Inputs of the Cloud Functions in functions/. deploy-functions.yml deploys on
# the same paths; the regression test checks its trigger against this list.
FUNCTIONS_PATHS = [
    'functions/**',
    'firebase.json',
    '.firebaserc',
    '.github/workflows/deploy-functions.yml',
]

# Lockfiles that key the Apple compilation caches. Only a run on main can write
# a cache that later PR and merge-queue runs restore, so CI keeps the otherwise
# cache-warm-only push run building iOS/macOS when one of these moves.
DEPENDENCY_LOCKS = {
    'pubspec.lock',
    'ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved',
    'macos/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved',
}
PAYLOAD_SCRIPTS = {
    'scripts/build_monkeymux_assets.sh',
    'scripts/verify_monkeymux_assets.py',
}

# These Dart paths exercise Windows filesystem behavior that Linux test shards
# cannot cover, even though they are outside the native windows/ directory.
WINDOWS_TEST_INPUTS = {
    'lib/domain/services/monkeymux_installer_service.dart',
    'lib/domain/services/monkeymux_windows_cleanup.dart',
    'lib/domain/services/windows_remote_powershell.dart',
    'test/domain/services/monkeymux_installer_service_test.dart',
    'test/domain/services/monkeymux_windows_cleanup_test.dart',
}
# Inputs of build-ios's notification text test that live outside ios/. They
# count as native iOS changes so a pull request that edits them runs the test.
IOS_TEST_INPUTS = {
    'docs/push-notification-vectors.json',
    'scripts/test_ios_push_notification_content.sh',
}
# The Linux shards cannot exercise the CommonCrypto implementation.
MACOS_PIN_INPUTS = {
    'lib/data/security/pbkdf2_sha256.dart',
    'test/data/security/pbkdf2_sha256_cases.dart',
}

# Installing and repacking release helpers both use the host's actual codesign.
MACOS_INSTALLER_INPUTS = {
    'scripts/sign_monkeymux_assets.py',
    'scripts/verify_monkeymux_assets.py',
    'test/scripts/monkeymux_cache_test.py',
    'lib/domain/services/monkeymux_installer_service.dart',
    'test/domain/services/monkeymux_installer_service_test.dart',
}

# Cross-language contract verified by Dart, Go, and Node test suites.
AGENT_CONTRACT_INPUTS = {
    'docs/agent-contract.json',
}
# Inputs of the other Windows-only tests in build-windows. They gate only the
# merge-queue build (not `windows_native`), so a PR keeps the cheap path.
# ci_changes_test derives the required set from ci.yml so the two cannot drift.
WINDOWS_GATING_INPUTS = {
    'dart_test.yaml',
    'lib/domain/models/acp_provider.dart',
    'lib/domain/models/agent_catalog.dart',
    'lib/domain/models/agent_runtime_info.dart',
    'lib/domain/services/agent_list_command_channel.dart',
    'lib/domain/services/agent_management_service.dart',
    'lib/domain/services/agent_session_discovery_service.dart',
    'lib/domain/services/agent_usage_windows_command.dart',
    'lib/domain/services/authorized_key_install_service.dart',
    'lib/domain/services/monkeymux_acp_bridge_service.dart',
    'lib/domain/services/windows_authorized_keys.dart',
    'lib/domain/services/windows_port_watcher_command.dart',
    'test/domain/services/agent_list_command_channel_cases.dart',
    'test/domain/services/agent_management_service_test.dart',
    'test/domain/services/agent_probe_parallel_test.dart',
    'test/domain/services/agent_usage_windows_command_test.dart',
    'test/domain/services/authorized_key_install_service_cases.dart',
    'test/domain/services/domain_services_bundle_1_test.dart',
    'test/domain/services/domain_services_bundle_4_test.dart',
    'test/domain/services/domain_services_bundle_6_test.dart',
    'test/domain/services/muse_code_cases.dart',
    'test/domain/services/official_agent_installers_cases.dart',
    'test/domain/services/ssh_transport_perf_cases.dart',
    'test/domain/services/windows_port_watcher_command_test.dart',
    'test/domain/services/windows_remote_powershell_cases.dart',
    'test/helpers/powershell_test_helpers.dart',
    'test/scripts/agent_usage_windows_test.cjs',
}
WINDOWS_GATING_PREFIXES = (
    'lib/domain/services/agent_session_discovery/',
)

# Keep the non-required preview/deployment workflow triggers aligned with these
# inputs. The regression test checks all three YAML lists against this one.
MOBILE_PATHS = [
    'lib/**',
    'pubspec.yaml',
    'pubspec.lock',
    'assets/**',
    'remote/monkeymux/**',
    '!remote/monkeymux/**/*_test.go',
    'remote/monkeymux/conpty/**',
    '!remote/monkeymux/README.md',
    'third_party/**',
    '!third_party/**/test/**',
    '!third_party/**/android/src/test/**',
    'android/**',
    '!android/fastlane/metadata-*/**',
    'ios/**',
    '!ios/fastlane/metadata-*/**',
    *sorted(PAYLOAD_SCRIPTS),
    'scripts/android_signing.sh',
    'scripts/sign_monkeymux_assets.py',
    'scripts/windows_monkeymux_signing.py',
    'scripts/verify_windows_signatures.ps1',
    'scripts/cache_sqlite3_native_assets.sh',
    'scripts/fetch_pr_commits.py',
    'scripts/version_codename.py',
    'scripts/preview_release_notes.rb',
    'scripts/preview_build_number.py',
    'scripts/store_metadata.rb',
    'scripts/match_git_persistence.rb',
    'scripts/testflight_delivery.rb',
    'Gemfile',
    'Gemfile.lock',
    '.github/workflows/build-deploy.yml',
    '.github/workflows/deploy-private.yml',
    '.github/workflows/monkeymux-release-assets.yml',
    '.github/workflows/sign-windows-monkeymux.yml',
    '.github/workflows/firebase-distribution.yml',
    '.github/workflows/preview.yml',
    '.github/workflows/preview-ios.yml',
    '.github/actions/apple-cache-restore/**',
    '.github/actions/apple-cache-save/**',
    '.github/actions/compute-version/**',
    '.github/actions/deployment-status/**',
    '.github/actions/fetch-monkeymux-assets/**',
    '.github/actions/firebase-config/**',
    '.github/actions/flutter-setup/**',
]

# deploy-private.yml ships macOS TestFlight builds alongside Android and iOS.
PRIVATE_DEPLOY_PATHS = [
    *MOBILE_PATHS[: MOBILE_PATHS.index('!ios/fastlane/metadata-*/**') + 1],
    'macos/**',
    '!macos/fastlane/metadata-*/**',
    *MOBILE_PATHS[MOBILE_PATHS.index('!ios/fastlane/metadata-*/**') + 1 :],
]


def classify(paths):
    result = dict.fromkeys(OUTPUTS, False)
    for path in paths:
        daemon = path.startswith('remote/monkeymux/') and path != 'remote/monkeymux/README.md'
        # conpty/ files are packaged regardless of their extension. Unknown
        # daemon inputs remain conservative; only ordinary tests are excluded.
        payload = (
            daemon and (not path.endswith('_test.go')
                        or path.startswith('remote/monkeymux/conpty/'))
        ) or path in PAYLOAD_SCRIPTS
        contract = path in AGENT_CONTRACT_INPUTS
        tooling = (
            path.startswith(('scripts/', 'test/scripts/', '.github/', 'tool/store_', 'tool/agent_evals/'))
            # The script tests hold the store scenes and the capture app together.
            or path in {'Gemfile', 'Gemfile.lock', 'store/scenes.json'}
            or '/fastlane/' in path
            or contract
        )
        result['tooling'] |= tooling
        # ci.yml owns the pinned Flutter SDK and the terminal-test and esctest
        # jobs themselves, so changes to it must exercise the vendored suite too.
        result['third_party'] |= (
            path.startswith('third_party/') or path == '.github/workflows/ci.yml'
        )
        result['deps'] |= path in DEPENDENCY_LOCKS
        windows_test_input = (
            path in WINDOWS_TEST_INPUTS
            or path in WINDOWS_GATING_INPUTS
            or path.startswith(WINDOWS_GATING_PREFIXES)
        )
        result['windows'] |= windows_test_input
        result['windows_native'] |= path in WINDOWS_TEST_INPUTS
        result['go'] |= daemon or payload or contract or path.startswith('desktop/updater/') or path in {
            '.github/workflows/ci.yml', 'scripts/go_test_parallel.py',
        }
        result['functions'] |= (
            path.startswith('functions/')
            or path in FUNCTIONS_PATHS
            or path == '.github/workflows/ci.yml'
        )

        # Changes to the CI builder itself must exercise all its build jobs.
        # Other workflow/tooling edits use the independent tooling job.
        #
        # The MonkeyMux payload is deliberately *not* here. It ships as an
        # opaque binary blob under assets/monkeymux/, so it cannot break a
        # native toolchain; go-test and the monkeymux-assets build already
        # validate it. It still needs the Dart checks (run_check below) because
        # the blob is bundled as a Flutter asset.
        global_build = (
            path.startswith('.github/actions/apple-cache-')
            or path.startswith('.github/actions/flutter-setup/')
            or path.startswith('third_party/')
            or (path.startswith('assets/')
                and not path.startswith('assets/monkeymux/'))
            or path in {
                'pubspec.yaml', 'pubspec.lock',
                '.github/workflows/ci.yml',
                'scripts/ci_changes.py',
                'scripts/cache_sqlite3_native_assets.sh',
            }
        )
        # Only the mobile builds configure Firebase.
        firebase = path.startswith('.github/actions/firebase-config/')
        native = False
        for platform in PLATFORMS:
            platform_source = (
                path.startswith(f'{platform}/') and '/fastlane/' not in path
            ) or (platform == 'ios' and path in IOS_TEST_INPUTS) or (
                platform == 'macos' and path in (MACOS_PIN_INPUTS | MACOS_INSTALLER_INPUTS)
            ) or (
                platform == 'windows' and path == 'scripts/fetch_windows_firebase_sdk.py'
            )
            result[f'{platform}_native'] |= platform_source
            result[platform] |= global_build or platform_source or (
                firebase and platform in {'android', 'ios'})
            native |= platform_source
        # Every build job needs monkeymux-assets, which run_check enables.
        result['run_check'] |= (
            global_build or native or payload or windows_test_input or firebase
            or contract
            or path.endswith('.dart')
            or path in {
                'analysis_options.yaml',
                'scripts/ci_install_zsh.sh',
                'scripts/ci_test_kernel.py',
                'scripts/ci_test_shard.py',
                'scripts/ci_test_timings.json',
                '.github/actions/fetch-monkeymux-assets/action.yml',
            }
            or path.startswith('web/')
        )
    return result


def merge_first_parent(head):
    """Return the first parent of `head` if it is a merge commit, else None."""
    proc = subprocess.run(['git', 'rev-list', '--parents', '-n', '1', head],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    commits = proc.stdout.split() if proc.returncode == 0 else []
    return commits[1] if len(commits) == 3 else None


def has_commit(sha):
    return subprocess.run(['git', 'cat-file', '-e', f'{sha}^{{commit}}'],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def ensure_commit(sha):
    """Fetch `sha` on its own when the shallow checkout does not contain it.

    `git diff` between two commits needs only their trees, so a depth-1 fetch
    is enough for a push that moved main by more commits than the checkout's
    depth. Any failure leaves the caller on its run-everything fallback.
    """
    if has_commit(sha):
        return True
    try:
        subprocess.run(['git', 'fetch', '--quiet', '--no-tags', '--depth=1', 'origin', sha],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=120,
                       env={**os.environ, 'GIT_TERMINAL_PROMPT': '0'})
    except subprocess.TimeoutExpired:
        return False
    return has_commit(sha)


def changed_paths(env):
    event = env.get('EVENT_NAME')
    base = {
        'pull_request': env.get('PR_BASE_SHA'),
        'merge_group': env.get('MG_BASE_SHA'),
        'push': env.get('PUSH_BEFORE_SHA'),
    }.get(event)
    head = env.get('HEAD_SHA')
    if event == 'pull_request' and head:
        # A pull_request run checks out refs/pull/N/merge, the PR head merged
        # onto the current base branch. Its first parent is that base.
        # pull_request.base.sha lags behind once main moves: diffing against it
        # would count main's newer changes as the PR's, and the depth-2
        # checkout usually lacks it, which fell back to every Apple build.
        base = merge_first_parent(head) or base
    if not base or base == '0' * 40 or not head or not ensure_commit(base):
        return None
    # Disabling rename detection includes both old and new paths. A move out
    # of a platform directory must still validate the platform losing a file.
    try:
        diff = subprocess.run(
            ['git', 'diff', '--name-only', '--no-renames', '-z', base, head, '--'],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
    except subprocess.CalledProcessError:
        return None
    return [os.fsdecode(path) for path in diff.stdout.split(b'\0') if path]


def main():
    paths = changed_paths(os.environ)
    if paths is None:
        print('::warning::Diff unavailable; running every CI check and platform.')
        result = dict.fromkeys(OUTPUTS, True)
    else:
        result = classify(paths)
    output = ''.join(f'{name}={str(value).lower()}\n' for name, value in result.items())
    with Path(os.environ['GITHUB_OUTPUT']).open('a') as destination:
        destination.write(output)
    print(output, end='')


if __name__ == '__main__':
    main()
