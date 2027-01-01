"""Exercise independent build identity and deployment workflow handoffs."""

import contextlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import urllib.error

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(ROOT / '.github/actions/fetch-monkeymux-assets'))
import fetch_pr_commits
import wait_for_artifact
from metadata_changes import classify
from preview_build_number import build_number


class PreviewVersionTest(unittest.TestCase):
    def test_same_event_is_stable_for_both_platforms_and_retries(self):
        event = {'pull_request': {'updated_at': '2026-09-07T12:34:56Z'}}
        self.assertEqual(build_number(event), 178878449)
        self.assertEqual(build_number(event), build_number(event))
        self.assertEqual(build_number(event), build_number({
            'pull_request': {'updated_at': '2026-09-07T05:34:56-07:00'}}))

    def test_invalid_or_ambiguous_event_does_not_guess_a_version(self):
        for value in ['invalid', '2026-09-07T12:34:56', '1960-01-01T00:00:00Z',
                      '3000-01-01T00:00:00Z']:
            with self.subTest(value=value), self.assertRaises(ValueError):
                build_number({'pull_request': {'updated_at': value}})

    def compute_version(self, source, **inputs):
        action = json.loads(subprocess.check_output(
            ['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV[0]))',
             str(ROOT / '.github/actions/compute-version/action.yml')], text=True))
        step = action['runs']['steps'][0]
        output = Path(source) / 'output'
        output.write_text('')
        event = Path(source) / 'event.json'
        event.write_text(json.dumps({'pull_request': {'updated_at': '2026-09-07T12:34:56Z'}}))
        result = subprocess.run(['bash', '-e', '-c', step['run']], capture_output=True, text=True, env={
            **os.environ, 'SOURCE': str(source), 'BUILD_NAME': inputs.get('name', ''),
            'BUILD_NUMBER': inputs.get('number', ''), 'GITHUB_OUTPUT': str(output),
            'GITHUB_EVENT_PATH': str(event),
            'BUILD_NUMBER_SCRIPT': str(ROOT / 'scripts/preview_build_number.py')})
        return result, dict(line.split('=', 1) for line in output.read_text().splitlines())

    def test_compute_version_action_resolves_and_validates_once(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp)
            shutil.copytree(ROOT / 'scripts', source / 'scripts')
            (source / 'assets').mkdir()
            (source / 'assets/version_codenames.json').write_text(
                json.dumps({'codenames': [{'major': 1, 'name': 'Fox'}]}))
            (source / 'pubspec.yaml').write_text('name: app\nversion: 1.2.3+9\n')
            result, outputs = self.compute_version(source, number='pull-request')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(outputs, {'build-name': '1.2.3', 'build-number': '178878449',
                                       'build-codename': 'Fox', 'build-display': '1.2.3 "Fox"'})
            result, outputs = self.compute_version(source, name='2.0.0-pr.4', number='42')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(outputs['build-display'], '2.0.0-pr.4')
            self.assertEqual(outputs['build-number'], '42')
            _, outputs = self.compute_version(source)
            self.assertRegex(outputs['build-number'], r'^[1-9][0-9]{8,9}$')
            for inputs in [{'name': '1.2'}, {'name': '1.2.3;x'}, {'number': '0'},
                           {'number': '2147483648'}, {'number': 'abc'}]:
                with self.subTest(**inputs):
                    result, outputs = self.compute_version(source, **inputs)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(outputs, {})
            (source / 'pubspec.yaml').write_text('name: app\nversion: latest\n')
            self.assertNotEqual(self.compute_version(source)[0].returncode, 0)

    def test_every_build_workflow_uses_the_shared_version_action(self):
        for name in ['preview.yml', 'preview-ios.yml', 'preview-deploy.yml', 'deploy-private.yml',
                     'release.yml']:
            with self.subTest(workflow=name):
                text = (ROOT / '.github/workflows' / name).read_text()
                self.assertIn('uses: $/.github/actions/compute-version', text)
                self.assertNotIn('version_codename.py "', text)


class WaitForArtifactTest(unittest.TestCase):
    ASSETS = 'monkeymux-assets / Build MonkeyMux Assets'
    SIGN = 'monkeymux-assets / Sign Windows Helpers / Sign Windows helpers'

    def wait(self, *rounds, attempt='1', timeout=120):
        """Run the wait against one (artifact exists, jobs) pair per poll."""
        now, polls = [0], iter(rounds)
        state = {}

        def get(path):
            if path.startswith('/artifacts'):
                self.assertIn('name=assets+%26+more&', path)
                return {'artifacts': [{'expired': False}] if state['now'][0] else []}
            self.assertTrue(path.startswith(f'/attempts/{attempt}/jobs'))
            state['now'] = next(polls, rounds[-1])
            if isinstance(state['now'], Exception):
                raise state['now']
            return {'jobs': [dict(zip(('name', 'status', 'conclusion'), job)) for job in state['now'][1]]}

        with mock.patch.dict(os.environ, {'GITHUB_RUN_ATTEMPT': attempt}), contextlib.redirect_stdout(io.StringIO()):
            return wait_for_artifact.wait(
                'assets & more', 'Build MonkeyMux Assets', timeout, get, lambda: now[0],
                lambda seconds: now.__setitem__(0, now[0] + seconds)), now[0]

    def test_waits_through_producers_and_read_errors(self):
        done = (True, [(self.ASSETS, 'completed', 'success')])
        self.assertEqual(self.wait(done), (None, 0))
        running = (False, [(self.ASSETS, 'in_progress', None),
                           # A call that reuses this artifact lists a skipped producer.
                           ('Build Private iOS / Build MonkeyMux Assets', 'completed', 'skipped'),
                           ('Build Private Android / Build & Deploy Android (private)', 'completed', 'failure')])
        self.assertEqual(self.wait(running, urllib.error.URLError('reset'), running, done), (None, 30))
        refused = urllib.error.HTTPError('', 403, 'rate limit', {}, None)
        self.assertEqual(self.wait(refused, done), (None, 60))

    def test_the_upload_alone_is_not_enough(self):
        running = (True, [(self.ASSETS, 'in_progress', None)])
        done = (True, [(self.ASSETS, 'completed', 'success')])
        for attempt in ['1', '2']:
            with self.subTest(attempt=attempt):
                self.assertEqual(self.wait((True, []), running, done, attempt=attempt), (None, 20))
                # A producer that fails after its upload still stops the build.
                for job in [self.ASSETS, self.SIGN]:
                    reason, elapsed = self.wait(
                        running, (True, [(job, 'completed', 'failure')]), attempt=attempt)
                    self.assertIn('failure', reason)
                    self.assertEqual(elapsed, 10)

    def test_stops_when_a_producer_can_no_longer_deliver(self):
        for status, conclusion, message in [
            ('completed', 'failure', 'failure'), ('completed', 'cancelled', 'cancelled'),
            ('completed', 'timed_out', 'timed_out'), ('waiting', None, 'Approve it'),
        ]:
            with self.subTest(status=status, conclusion=conclusion):
                reason, elapsed = self.wait((False, [(self.SIGN, status, conclusion)]))
                self.assertIn(message, reason)
                self.assertEqual(elapsed, 0)
        reason, elapsed = self.wait((False, [(self.ASSETS, 'completed', 'success')]))
        self.assertIn('without uploading', reason)
        self.assertLess(elapsed, 120)
        self.assertIn('120 seconds', self.wait((False, []))[0])

    def test_every_producer_name_matches_a_real_job(self):
        names = set(re.findall(r'^    name: (.+)$', ''.join(
            (ROOT / '.github/workflows' / f).read_text()
            for f in ['sign-windows-monkeymux.yml', 'monkeymux-release-assets.yml']), re.M))
        self.assertEqual({n for n in names if wait_for_artifact.PRODUCERS.search(f'call / {n}')},
                         names - {'Sign Windows Helpers'})


class FetchPrCommitsTest(unittest.TestCase):
    def test_keeps_the_newest_commits_and_lists_them_newest_first(self):
        history = [{'sha': f'{index:040x}', 'commit': {'message': f'subject {index}\n\nbody'}}
                   for index in range(230)]
        requests = []

        def urlopen(request):
            requests.append(request.full_url)
            start = (len(requests) - 1) * 100
            return io.BytesIO(json.dumps(history[start:start + 100]).encode())

        commits = fetch_pr_commits.fetch_commits('owner/repo', '7', 'token', urlopen)
        self.assertEqual(commits, history[130:])
        self.assertEqual(requests, [
            f'https://api.github.com/repos/owner/repo/pulls/7/commits?per_page=100&page={page}'
            for page in (1, 2, 3)])
        commits = [{**commit, 'sha': str(index) * 40} for index, commit in enumerate(history[:2])]
        self.assertEqual(fetch_pr_commits.env_block(commits, 'EOF'),
                         'FLUTTY_PR_COMMITS<<EOF\n1111111 subject 1\n0000000 subject 0\nEOF\n')

    def test_failures_warn_without_failing_the_step(self):
        env = {key: value for key, value in os.environ.items() if key != 'GH_TOKEN'}
        result = subprocess.run([sys.executable, str(ROOT / 'scripts/fetch_pr_commits.py')],
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0)
        self.assertIn('Warning: failed to fetch PR commits', result.stderr)


class MetadataChangesTest(unittest.TestCase):
    def test_copy_only_changes_skip_all_media(self):
        for platform in ['ios', 'android']:
            result = classify([f'{platform}/fastlane/metadata-private/en-US/description.txt'])
            self.assertTrue(result[platform])
            self.assertFalse(any(result[key] for key in
                                 ['ios_screenshots', 'ios_app_previews', 'android_screenshots']))

    def test_icons_and_android_images_require_android_media(self):
        for path in ['assets/icons/icon.png', 'scripts/sync_play_store_icons.py',
                     'android/fastlane/metadata-production/android/en-US/images/icon.png']:
            result = classify([path])
            self.assertTrue(result['android_screenshots'])
            self.assertFalse(result['ios'])

    def test_missing_base_and_pipeline_edits_validate_all_media(self):
        for paths in [None, ['scripts/store_assets.sh'], ['scripts/validate_store_screenshots.py'],
                      ['.github/workflows/sync-metadata.yml'], ['scripts/store_media.py'],
                      ['store/scenes.json']]:
            result = classify(paths)
            self.assertTrue(all(result[key] for key in
                                ['ios', 'android', 'ios_screenshots', 'ios_app_previews', 'android_screenshots']))

    def test_manual_sync_limits_platform_and_listing(self):
        result = classify(None, 'ios', 'private')
        self.assertEqual(json.loads(result['apps']), ['private'])
        self.assertTrue(result['ios_app_previews'])
        self.assertFalse(result['android_screenshots'])
        self.assertFalse(result['android'])
        self.assertEqual(json.loads(classify([], app='both')['apps']), ['private', 'production'])

    def test_preflight_helper_change_syncs_ios_copy(self):
        self.assertTrue(classify(['scripts/store_metadata.rb'])['ios'])

    def test_invalid_selectors_fail(self):
        with self.assertRaises(ValueError):
            classify([], 'other')
        with self.assertRaises(ValueError):
            classify([], app='other')


class DeploymentContractsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        script = "require 'yaml'; require 'json'; puts JSON.generate(ARGV.to_h { |f| [File.basename(f), YAML.load_file(f)] })"
        cls.workflows = json.loads(subprocess.check_output(
            ['ruby', '-e', script, *map(str, (ROOT / '.github/workflows').glob('*.yml'))], text=True))

    def test_comment_helpers_are_loaded_from_the_workflow_revision(self):
        for filename, names in [('preview-deploy.yml', ['comment-start', 'comment-finish']),
                                ('preview-deploy-command.yml', ['dispatch'])]:
            for name in names:
                job = self.workflows[filename]['jobs'][name]
                self.assertEqual(job['permissions']['contents'], 'read')
                checkout, script = job['steps']
                self.assertEqual(checkout['with']['ref'], '${{ github.workflow_sha }}')
                self.assertFalse(checkout['with']['persist-credentials'])
                self.assertIn('scripts/preview_deploy_comments.cjs', script['with']['script'])
                self.assertIn('upsertStatusComment({', script['with']['script'])

    def test_source_builds_restore_workflow_tooling_after_the_source_checkout(self):
        workflow = self.workflows['build-deploy.yml']
        tooling = workflow['env']['WORKFLOW_TOOLING'].split()
        # Local actions and the scripts deploy steps run must come from the
        # workflow commit even when the build checks out an older PR head.
        for path in ['.github/actions', 'scripts/android_signing.sh', 'scripts/fetch_pr_commits.py']:
            self.assertIn(path, tooling)
        for platform, label in [('android', 'Android'), ('ios', 'iOS'), ('macos', 'macOS')]:
            with self.subTest(platform=platform):
                steps = workflow['jobs'][f'build-{platform}']['steps']
                index = {s.get('name'): i for i, s in enumerate(steps)}
                preserve, restore = index['Preserve workflow tooling'], index['Restore workflow tooling']
                source = index[f'Checkout resolved source SHA for {label} build']
                self.assertLess(preserve, source)
                self.assertLess(source, restore)
                for step in [steps[preserve], steps[restore]]:
                    self.assertNotIn('if', step)
                    self.assertIn('"$RUNNER_TEMP/workflow-tooling.tar"', step['run'])
                self.assertIn('$WORKFLOW_TOOLING', steps[preserve]['run'])
                local = [i for i, s in enumerate(steps) if s.get('uses', '').startswith('$/.github/actions/')]
                self.assertGreater(min(local), restore)
                self.assertEqual(steps[0]['with']['ref'], '${{ github.sha }}')

    def test_firebase_config_action_writes_flavor_files_or_disables_firebase(self):
        action = json.loads(subprocess.check_output(
            ['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV[0]))',
             str(ROOT / '.github/actions/firebase-config/action.yml')], text=True))
        script = action['runs']['steps'][0]['run']
        for platform, flavor, config, required, destination, enabled in [
            ('android', 'private', '{}', 'true', 'android/app/src/private/google-services.json', 'true'),
            ('ios', 'production', '<plist/>', 'false', 'ios/Runner/Firebase/production/GoogleService-Info.plist', 'true'),
            ('android', 'production', '', 'false', None, 'false'),
        ]:
            with self.subTest(platform=platform, flavor=flavor), tempfile.TemporaryDirectory() as temp:
                env_file = Path(temp, 'env')
                subprocess.run(['bash', '-e', '-c', script], cwd=temp, check=True, env={
                    **os.environ, 'PLATFORM': platform, 'FLAVOR': flavor, 'CONFIG': config,
                    'REQUIRED': required, 'GITHUB_ENV': str(env_file)})
                self.assertEqual(env_file.read_text(), f'FLUTTY_FIREBASE_ENABLED={enabled}\n')
                if destination:
                    self.assertEqual(Path(temp, destination).read_text(), config)
        with tempfile.TemporaryDirectory() as temp:
            result = subprocess.run(['bash', '-e', '-c', script], cwd=temp, capture_output=True, text=True,
                                    env={**os.environ, 'PLATFORM': 'ios', 'FLAVOR': 'private', 'CONFIG': '',
                                         'REQUIRED': 'true', 'GITHUB_ENV': str(Path(temp, 'env'))})
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('FIREBASE_IOS_PRIVATE_GOOGLE_SERVICE_INFO_PLIST', result.stdout)
            self.assertFalse(Path(temp, 'env').exists())

    def test_main_builds_once_per_platform_and_reuses_identical_binary(self):
        jobs = self.workflows['deploy-private.yml']['jobs']
        for platform, artifact in [('android', 'aab'), ('ios', 'ipa')]:
            producer = jobs[f'build-{platform}']['with']
            self.assertTrue(producer[f'build-{platform}-unsigned-{artifact}'])
            self.assertNotIn(f'{platform}-reuse-run-id', producer)
            consumers = [jobs[f'distribute-{platform}-{channel}'] for channel in ['store', 'firebase']]
            for consumer in consumers:
                self.assertEqual(consumer['needs'], ['compute-version', f'build-{platform}'])
                inputs = consumer['with']
                for field in ['source-ref', 'build-name', 'build-number', 'build-codename',
                              'pr-number', 'pr-title', 'enable-diagnostics', 'flavor']:
                    self.assertEqual(inputs[field], producer[field])
                self.assertEqual(inputs[f'{platform}-reuse-run-id'], '${{ github.run_id }}')
                self.assertEqual(inputs[f'{platform}-reuse-source-sha'], '${{ github.sha }}')
                self.assertTrue(inputs[f'{platform}-reuse-{artifact}-is-unsigned'])
            self.assertEqual(consumers[0]['with'][f'{platform}-reuse-{artifact}-artifact-name'],
                             consumers[1]['with'][f'{platform}-reuse-{artifact}-artifact-name'])
        firebase = self.workflows['firebase-distribution.yml']
        self.assertNotIn('push', firebase.get('on', firebase.get('true')))
        groups = [job['with']['deployment-concurrency-group'] for job in jobs.values()
                  if job.get('uses') == './.github/workflows/build-deploy.yml']
        self.assertEqual(len(groups), len(set(groups)))
        # deploy-private builds MonkeyMux assets once and shares the artifact
        # across build-android and build-ios.
        assets = self.workflows['monkeymux-release-assets.yml']['jobs']['monkeymux-assets']
        upload = next(
            s for s in assets['steps']
            if s.get('uses', '').startswith('actions/upload-artifact@')
        )
        shared_artifact = upload['with']['name']
        for platform in ['android', 'ios']:
            self.assertEqual(jobs[f'build-{platform}']['needs'], ['compute-version', 'monkeymux-assets'])
            self.assertEqual(jobs[f'build-{platform}']['with']['monkeymux-assets-artifact-name'], shared_artifact)
            self.assertTrue(jobs[f'build-{platform}']['with']['monkeymux-assets-reuse-existing'])
        release = self.workflows['release.yml']['jobs']['deploy']
        self.assertIn('monkeymux-assets', release['needs'])
        self.assertTrue(release['with']['monkeymux-assets-reuse-existing'])
        self.assertEqual(release['with']['monkeymux-assets-artifact-name'], shared_artifact)
        # Android source deploy builds use ubicloud-standard-8, while reuse-only
        # Android distribute jobs run on free ubuntu-latest.
        self.assertEqual(
            self.workflows['build-deploy.yml']['jobs']['build-android']['runs-on'],
            "${{ inputs.android-reuse-aab-artifact-name != '' && 'ubuntu-latest' || inputs.android-runner }}",
        )
        self.assertEqual(jobs['build-android']['with']['android-runner'], 'ubicloud-standard-8')
        self.assertEqual(
            self.workflows['release.yml']['jobs']['deploy']['with']['android-runner'],
            'ubicloud-standard-8',
        )
        self.assertEqual(
            self.workflows['preview-deploy.yml']['jobs']['deploy']['with']['android-runner'],
            'ubicloud-standard-8',
        )

    def test_direct_mac_dispatch_requires_a_release_tag_and_ignores_store_inputs(self):
        jobs = self.workflows['release.yml']['jobs']
        self.assertIn("channel != 'mac-direct'", jobs['deploy']['if'])
        self.assertNotIn('deploy', jobs['build-direct-mac']['needs'])
        resolve = next(s for s in jobs['compute-version']['steps'] if s.get('id') == 'release')
        self.assertIn("inputs.channel == 'production'", resolve['env']['PREPARE_APP_STORE'])
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / 'pubspec.yaml').write_text('version: 1.0.0+1\n')
            (folder / 'gh').write_text('#!/bin/bash\necho "$DRAFT"\n')
            (folder / 'gh').chmod(0o755)
            output = folder / 'out'
            for ref, draft, ok in [('heads/main', 'false', False), ('tags/v1.2.3', 'true', False),
                                   ('tags/store-assets', 'false', False), ('tags/v1.2.3', 'false', True)]:
                with self.subTest(ref=ref, draft=draft):
                    output.write_text('')
                    result = subprocess.run(['bash', '-ec', resolve['run']], cwd=temp, capture_output=True, env={
                        **os.environ, 'PATH': temp + os.pathsep + os.environ['PATH'], 'DRAFT': draft,
                        'EVENT_NAME': 'workflow_dispatch', 'INPUT_CHANNEL': 'mac-direct',
                        'INPUT_IOS': 'true', 'INPUT_MACOS': 'true', 'INPUT_ANDROID': 'true',
                        'INPUT_VERSION': '9.9.9', 'PREPARE_APP_STORE': 'false', 'GITHUB_REF': 'refs/' + ref,
                        'GITHUB_REF_NAME': ref.split('/')[-1], 'GITHUB_OUTPUT': str(output)})
                    self.assertEqual(result.returncode == 0, ok, result.stderr)
                    if ok:
                        self.assertEqual(dict(line.split('=', 1) for line in output.read_text().splitlines()),
                                         {'build-name': '1.2.3', 'channel': 'mac-direct', 'release-ios': 'false',
                                          'release-macos': 'false', 'release-android': 'false'})

    def test_direct_mac_publication_requires_signed_notarized_artifacts(self):
        jobs = self.workflows['release.yml']['jobs']
        build = jobs['build-direct-mac']
        self.assertNotIn('secrets.', json.dumps(build))
        self.assertIn("github.event_name == 'release'", build['if'])
        self.assertIn("inputs.channel == 'mac-direct'", build['if'])
        self.assertIn('monkeymux-assets', build['needs'])
        self.assertIn('macos-arm64 macos-x64', json.dumps(build))
        signing = jobs['sign-direct-mac']
        self.assertIn('build-direct-mac', signing['needs'])
        self.assertIn('setup_monkeymux_signing', json.dumps(signing))
        self.assertIn('package_direct_macos.py', json.dumps(signing))
        publish = jobs['publish-direct-mac']
        self.assertIn('sign-direct-mac', publish['needs'])
        self.assertNotIn('actions/checkout', json.dumps(publish))
        self.assertEqual(publish['steps'][0]['with']['name'], signing['steps'][-1]['with']['name'])
        upload = publish['steps'][-1]['run']
        self.assertLess(upload.index('gh attestation verify'), upload.index('gh release upload'))
        self.assertIn('macos.sigstore.jsonl', upload)
        self.assertNotIn('desktop.sigstore.jsonl', upload)

    def test_desktop_releases_sign_both_windows_stages_and_attest_all_downloads(self):
        jobs = self.workflows['release.yml']['jobs']
        build = jobs['build-desktop']
        self.assertEqual(build['if'], "github.event_name == 'release'")
        self.assertIn('monkeymux-assets', build['needs'])
        self.assertEqual({entry['platform'] for entry in build['strategy']['matrix']['include']},
                         {'windows', 'linux'})
        flutter = next(step for step in build['steps'] if step.get('uses', '').endswith('/flutter-setup'))
        self.assertEqual(flutter['with']['flutter-version'], self.workflows['ci.yml']['env']['FLUTTER_VERSION'])
        for target, previous in [('app', 'build-desktop'), ('setup', 'package-windows')]:
            job = jobs['sign-windows-' + target]
            self.assertEqual(job['uses'], './.github/workflows/sign-windows-desktop.yml')
            self.assertIn(previous, job['needs'])
            self.assertEqual(job['with']['target'], target)
            self.assertEqual(job['with']['signing-environment'],
                             '${{ needs.monkeymux-assets.outputs.windows-environment }}')
        self.assertIn('sign-windows-app', jobs['package-windows']['needs'])
        self.assertIn('sign-windows-setup', jobs['attest-desktop']['needs'])
        self.assertIn('attest-desktop', jobs['upload-release-artifacts']['needs'])
        self.assertIn('artifacts/desktop/*', jobs['upload-release-artifacts']['steps'][-1]['with']['files'])
        attest = jobs['attest-desktop']['steps']
        check = next(step for step in attest if step.get('name') == 'Require all four release packages')
        with tempfile.TemporaryDirectory() as temp:
            desktop = Path(temp) / 'desktop'
            desktop.mkdir()
            for suffix in ['linux-x64.AppImage', 'linux-amd64.deb', 'windows-x64.zip', 'windows-x64-setup.exe']:
                (desktop / f'MonkeySSH-1.2.3-{suffix}').write_bytes(b'package')
            for missing in [None, *desktop.iterdir()]:
                if missing:
                    missing.rename(Path(temp) / missing.name)
                code = subprocess.run(['bash', '-ec', check['run']], cwd=temp,
                                      env={**os.environ, 'VERSION': '1.2.3'}).returncode
                self.assertEqual(code == 0, missing is None)
                if missing:
                    (Path(temp) / missing.name).rename(missing)

    def test_release_signs_and_ships_the_updater_alongside_the_app(self):
        jobs = self.workflows['release.yml']['jobs']
        steps = jobs['build-desktop']['steps']
        updater = next(s for s in steps if s.get('working-directory') == 'desktop/updater')
        self.assertIn('main.current=$VERSION', updater['run'])
        self.assertIn('MONKEYSSH_DESKTOP_UPDATES=true', json.dumps(steps))
        upload = next(s for s in steps if s.get('with', {}).get('name') == 'windows-app-unsigned')
        self.assertEqual(set(upload['with']['path'].splitlines()), {
            'build/desktop/windows/monkeyssh.exe', 'build/desktop/windows/monkeyssh-update.exe'})
        self.assertIn('monkeyssh-update.exe', json.dumps(jobs['package-windows']))
        signer = self.workflows['sign-windows-desktop.yml']['jobs']['sign']
        self.assertIn('monkeyssh-update.exe', json.dumps(signer['steps']))

    def test_desktop_releases_regenerate_production_plugin_registrants(self):
        steps = self.workflows['release.yml']['jobs']['build-desktop']['steps']
        builds = [s['run'] for s in steps if 'flutter build' in s.get('run', '')]
        self.assertEqual(len(builds), 1)
        builds.append((ROOT / 'scripts/build_direct_macos.sh').read_text())
        for script in builds:
            self.assertIn('--release', script)
            self.assertNotIn('--no-pub', script)

    def test_desktop_signer_runs_without_a_checkout_or_cache(self):
        job = self.workflows['sign-windows-desktop.yml']['jobs']['sign']
        self.assertIn("github.event_name == 'release'", job['if'])
        self.assertIn('windows-signing-review', job['if'])
        self.assertEqual(job['permissions'], {'id-token': 'write'})
        actions = [step['uses'].split('@')[0] for step in job['steps'] if 'uses' in step]
        self.assertEqual(actions, ['actions/download-artifact', 'azure/login',
                                   'azure/artifact-signing-action', 'actions/upload-artifact'])
        signer, = [step for step in job['steps'] if step.get('uses', '').startswith('azure/artifact-signing-action@')]
        self.assertFalse(signer['with']['cache-dependencies'])
        self.assertEqual(signer['with']['timestamp-digest'], 'SHA256')
        verify = job['steps'][-2]['run']
        for field in ['Get-AuthenticodeSignature', 'TimeStamperCertificate', 'PUBLISHER', 'Valid']:
            self.assertIn(field, verify)

    def test_only_distribution_jobs_can_sign_monkeymux(self):
        name = 'monkeymux-release-assets.yml'
        callers = {filename: job for filename, workflow in self.workflows.items()
                   for job in workflow['jobs'].values()
                   if job.get('uses') == './.github/workflows/' + name}
        self.assertEqual(set(callers), {'deploy-private.yml', 'release.yml'})
        for job in callers.values():
            self.assertEqual(set(job['secrets']), {'MATCH_GIT_URL', 'MATCH_PASSWORD',
                                                   'MATCH_GIT_BASIC_AUTHORIZATION'})
        assets = self.workflows[name]['jobs']['monkeymux-assets']
        self.assertIn("vars.MONKEYMUX_DEVELOPER_ID == 'true' && 'macos-", assets['runs-on'])
        steps = assets['steps']
        guard = steps[0]['run']
        for event, ref, ok in [('push', 'refs/heads/main', True), ('release', 'refs/tags/v1.2.3', True),
                               ('pull_request', 'refs/pull/1/merge', False),
                               ('workflow_dispatch', 'refs/heads/branch', False)]:
            result = subprocess.run(['bash', '-ec', guard], capture_output=True, env={
                **os.environ, 'SIGNING': 'true', 'GITHUB_EVENT_NAME': event, 'GITHUB_REF': ref})
            self.assertEqual(result.returncode == 0, ok)
        match, = [s for s in steps if 'MATCH_PASSWORD' in s.get('env', {})]
        self.assertIn('setup_monkeymux_signing', match['run'])
        self.assertIn("steps.signed.outputs.cache-hit != 'true'", match['if'])
        sign = next(s for s in steps if 'python3 scripts/sign_monkeymux_assets.py' in s.get('run', ''))
        self.assertEqual(sign['if'], "vars.MONKEYMUX_DEVELOPER_ID == 'true'")
        self.assertLess(steps.index(match), steps.index(sign))
        self.assertLess(steps.index(sign), next(i for i, s in enumerate(steps)
                                                if s.get('uses', '').startswith('actions/upload-artifact@')))
        save = next(s for s in steps if s.get('uses', '').startswith('actions/cache/save@'))
        self.assertIn("github.ref == 'refs/heads/main'", save['if'])
        self.assertNotIn('assets/monkeymux/', save['with']['path'])

    def authorize_windows_signing(self, roles, *, reviewers='1', author='owner', fork=False, **env):
        """Run the real authorization step against a stub `gh`."""
        step, = self.workflows['sign-windows-monkeymux.yml']['jobs']['authorize']['steps']
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            head = 'someone/fork' if fork else 'org/repo'
            cases = ''.join(f"*/collaborators/{user}/permission) echo {role} ;;\n" for user, role in roles.items())
            (root / 'gh').write_text(
                f'#!/bin/bash\ncase "$2" in\n{cases}*/pulls/7) echo "{author} {head}" ;;\n'
                f'*/environments/windows-signing-review) echo "{reviewers}" ;;\n*) exit 1 ;;\nesac\n')
            (root / 'gh').chmod(0o755)
            output = root / 'output'
            output.write_text('')
            result = subprocess.run(['bash', '-ec', step['run']], capture_output=True, text=True, env={
                **os.environ, 'PATH': f"{tmp}{os.pathsep}{os.environ['PATH']}", 'GITHUB_OUTPUT': str(output),
                'GITHUB_REPOSITORY': 'org/repo', 'GITHUB_SHA': 'a' * 40, 'SOURCE_REF': 'a' * 40, 'PR_NUMBER': '',
                'GITHUB_TRIGGERING_ACTOR': 'owner',
                **{name: 'set' for name in step['env'] if name not in ('GH_TOKEN', 'PR_NUMBER', 'SOURCE_REF')}, **env})
            return output.read_text().strip().removeprefix('environment=') if result.returncode == 0 else None

    def test_windows_signing_is_automatic_only_for_main_and_maintainers(self):
        roles = {'owner': 'admin', 'lead': 'maintain', 'writer': 'write'}
        pr = {'GITHUB_EVENT_NAME': 'pull_request', 'GITHUB_REF': 'refs/pull/7/merge',
              'PR_NUMBER': '7', 'SOURCE_REF': 'b' * 40}
        deploy = {**pr, 'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_REF': 'refs/heads/main'}
        main = {'GITHUB_EVENT_NAME': 'push', 'GITHUB_REF': 'refs/heads/main'}
        release = {'GITHUB_EVENT_NAME': 'release', 'GITHUB_REF': 'refs/tags/v1.2.3'}
        auto, review = 'windows-signing', 'windows-signing-review'
        for expected, options in [
            (auto, main), (auto, release), (auto, pr), (auto, {**pr, 'author': 'lead'}), (auto, deploy),
            (review, {**pr, 'author': 'writer'}), (review, {**pr, 'author': 'Copilot'}),
            # /deploy runs on main, but signs the PR author's code.
            (review, {**deploy, 'author': 'writer'}),
            (review, {**release, 'GITHUB_TRIGGERING_ACTOR': 'writer'}),
            # An environment without reviewers would sign at once.
            (None, {**pr, 'author': 'writer', 'reviewers': '0'}),
            (None, {**pr, 'fork': True}), (None, {**pr, 'PR_NUMBER': ''}), (None, {**deploy, 'PR_NUMBER': ''}),
            (None, {'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_REF': 'refs/heads/branch'}),
            (None, {**main, 'PUBLISHER': ''}),
        ]:
            with self.subTest(**options):
                self.assertEqual(self.authorize_windows_signing(roles, **options), expected)

    def test_only_the_windows_sign_job_can_reach_the_certificate(self):
        name = 'sign-windows-monkeymux.yml'
        jobs = self.workflows[name]['jobs']
        self.assertEqual([job for job, body in jobs.items() if 'id-token' in body['permissions']], ['sign'])
        sign = jobs['sign']
        self.assertEqual(sign['environment'], '${{ needs.authorize.outputs.environment }}')
        # No checkout and no shell: PR code cannot run beside the credentials.
        self.assertFalse([s for s in sign['steps'] if 'run' in s or 'checkout' in s['uses']])
        # Nor through a cached signing module that PR code could have written.
        self.assertFalse([s for s in sign['steps'] if s['uses'].startswith('actions/cache')])
        signer, = [s for s in sign['steps'] if s['uses'].startswith('azure/artifact-signing-action@')]
        self.assertIs(signer['with']['cache-dependencies'], False)
        steps = jobs['verify']['steps']
        check = next(i for i, s in enumerate(steps) if 'verify_windows_signatures.ps1' in s.get('run', ''))
        self.assertNotIn('if', steps[check])
        save = next(i for i, s in enumerate(steps) if s.get('uses', '').startswith('actions/cache/save@'))
        self.assertLess(check, save)
        self.assertIn("github.event_name == 'push' && github.ref == 'refs/heads/main'", steps[save]['if'])
        self.assertNotIn('workflow_dispatch', steps[save]['if'])

        callers = [(filename, job, body) for filename, workflow in self.workflows.items()
                   for job, body in workflow['jobs'].items() if body.get('uses') == './.github/workflows/' + name]
        self.assertEqual({c[0] for c in callers},
                         {'monkeymux-release-assets.yml', 'preview.yml', 'preview-ios.yml', 'preview-deploy.yml'})
        for filename, job, body in callers:
            with self.subTest(workflow=filename):
                self.assertIn("vars.MONKEYMUX_WINDOWS_SIGNING == 'true'", body['if'])
                self.assertEqual('pr-number' in body['with'], filename != 'monkeymux-release-assets.yml')
                consumers = [b for b in self.workflows[filename]['jobs'].values() if job in b.get('needs', [])]
                if filename in ('preview.yml', 'preview-ios.yml'):
                    # The preview build starts beside signing and joins it by
                    # waiting for the verified artifact (WaitForArtifactTest).
                    self.assertEqual(consumers, [])
                    self.assertNotIn('needs', body)
                    build, = [b for b in self.workflows[filename]['jobs'].values()
                              if b.get('uses') == './.github/workflows/build-deploy.yml']
                    self.assertEqual(build['with']['signed-windows-artifact-name'],
                                     "${{ vars.MONKEYMUX_WINDOWS_SIGNING == 'true' && 'monkeymux-windows-signed' || '' }}")
                    continue
                self.assertEqual(len(consumers), 1)
                # Signing may be off, but a failed or rejected run stops the build.
                for rule in ['!cancelled()', f"needs.{job}.result == 'success'", f"needs.{job}.result == 'skipped'"]:
                    self.assertIn(rule, consumers[0]['if'])

    def test_signed_windows_helpers_are_packaged_after_mac_signing_and_before_upload(self):
        for filename in ['monkeymux-release-assets.yml', 'build-deploy.yml']:
            with self.subTest(workflow=filename):
                steps = self.workflows[filename]['jobs']['monkeymux-assets']['steps']
                def index(text):
                    return next(i for i, s in enumerate(steps) if text in s.get('run', '') + s.get('uses', ''))
                self.assertLess(index('python3 scripts/sign_monkeymux_assets.py'),
                                index('windows_monkeymux_signing.py package'))
                self.assertLess(index('windows_monkeymux_signing.py package'), index('actions/upload-artifact@'))

    def test_preview_reuses_only_an_exact_verified_main_cache_without_credentials(self):
        jobs = self.workflows['build-deploy.yml']['jobs']
        validate = jobs['validate-build-inputs']
        probe = {step.get('id'): step for step in validate['steps']}
        checkout = probe['preview-checkout']
        for rule in ["github.event_name == 'pull_request'", "github.base_ref == 'main'",
                     'github.event.pull_request.head.repo.full_name == github.repository',
                     'inputs.source-ref == github.event.pull_request.head.sha',
                     "vars.MONKEYMUX_DEVELOPER_ID == 'true'"]:
            self.assertIn(rule, checkout['if'])
        self.assertEqual(checkout['with']['fetch-depth'], 2)
        self.assertIn("steps.preview-cache.outputs.hit == 'true'", validate['outputs']['signed-preview-key'])
        self.assertIn('ci_cache_probe.py --check-key', probe['preview-cache']['run'])
        packaging = jobs['monkeymux-assets']
        steps = packaging['steps']
        self.assertNotIn('secrets.', json.dumps([validate, packaging]))
        cache = next(s for s in steps if s.get('id') == 'signed-preview')
        self.assertTrue(cache['uses'].startswith('actions/cache/restore@'))
        self.assertNotIn('restore-keys', cache['with'])
        self.assertIn('steps.monkeymux-fingerprint.outputs.value', cache['if'])
        self.assertIn("hashFiles('scripts/sign_monkeymux_assets.py')", cache['if'])
        release = self.workflows['monkeymux-release-assets.yml']['jobs']['monkeymux-assets']
        source = next(s for s in release['steps'] if s.get('id') == 'signed')
        self.assertEqual(cache['with']['path'], source['with']['path'])
        self.assertEqual(cache['with']['key'], "${{ needs.validate-build-inputs.outputs.signed-preview-key }}")
        self.assertIn(source['with']['key'].split('${{')[0], cache['if'])
        verify, = [s for s in steps if 'python3 scripts/sign_monkeymux_assets.py' in s.get('run', '')]
        self.assertEqual(verify['if'], "steps.signed-preview.outputs.cache-hit == 'true'")
        self.assertTrue(verify['run'].endswith(' --reuse'))
        self.assertLess(steps.index(verify), next(i for i, s in enumerate(steps)
                                                 if s.get('uses', '').startswith('actions/upload-artifact@')))

    def test_preview_compares_real_head_and_base_even_when_merge_tree_matches_main(self):
        validate = self.workflows['build-deploy.yml']['jobs']['validate-build-inputs']
        compare = next(s for s in validate['steps'] if s.get('id') == 'preview-inputs')
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def git(*args):
                return subprocess.check_output(['git', '-C', tmp, '-c', 'user.name=Test',
                                                '-c', 'user.email=test@example.invalid',
                                                '-c', 'commit.gpgsign=false', *args], text=True).strip()

            def commit(path, content):
                (root / path).write_text(content)
                git('add', '.')
                git('commit', '-qm', 'fixture')
                return git('rev-parse', 'HEAD')

            def preview_key(base, head):
                output = root / '.git/result'
                output.write_text('')
                subprocess.run(['bash', '-ec', compare['run']], check=True, cwd=tmp, env={
                    **os.environ, 'BASE_SHA': base, 'SOURCE_REF': head,
                    'TMPDIR': str(root / '.git'), 'GITHUB_OUTPUT': str(output), 'SIGNER_HASH': 'a' * 64})
                return output.read_text().strip()

            git('init', '-q')
            (root / 'scripts').mkdir()
            for name in ('build_monkeymux_assets.sh', 'verify_monkeymux_assets.py',
                         'sign_monkeymux_assets.py'):
                shutil.copyfile(ROOT / 'scripts' / name, root / 'scripts' / name)
            (root / 'remote/monkeymux').mkdir(parents=True)
            for name in ('go.mod', 'go.sum', 'monkeymux-version.sh'):
                shutil.copyfile(ROOT / 'remote/monkeymux' / name, root / 'remote/monkeymux' / name)
            source = 'remote/monkeymux/main.go'
            base = commit(source, 'const dummy = 0\nmonkeyMuxVersion = "0.1.311"\n')
            app = commit('main.dart', 'app change')
            exact = preview_key(base, app)
            self.assertRegex(exact, r'^key=monkeymux-developer-id-v1-[0-9a-f]{64}-a{64}$')
            tests = commit('remote/monkeymux/fixture_test.go', 'test only')
            self.assertEqual(preview_key(base, tests), exact)
            changed = commit(source, 'const dummy = 1\nmonkeyMuxVersion = "0.1.311"\n')
            self.assertEqual(preview_key(base, changed), '')
            self.assertEqual(preview_key(changed, app), '')
            signer = commit('scripts/sign_monkeymux_assets.py', 'new signing policy')
            self.assertEqual(preview_key(changed, signer), '')

    def test_build_deploy_skips_monkeymux_when_reusing_artifacts_and_preserves_source_sha(self):
        jobs = self.workflows['build-deploy.yml']['jobs']
        mm_if = jobs['monkeymux-assets']['if']
        self.assertIn('!inputs.monkeymux-assets-reuse-existing', mm_if)
        self.assertIn("inputs.android-reuse-aab-artifact-name == ''", mm_if)
        self.assertIn("inputs.ios-reuse-ipa-artifact-name == ''", mm_if)
        for platform in ['android', 'ios']:
            job = jobs[f'build-{platform}']
            if platform == 'ios':
                self.assertEqual(job['needs'], 'validate-build-inputs')
                self.assertEqual(job['if'], 'inputs.build-ios')
            else:
                self.assertIn('!cancelled()', job['if'])
                self.assertIn("needs.validate-build-inputs.result == 'success'", job['if'])
                self.assertIn(
                    "(needs.monkeymux-assets.result == 'success' || needs.monkeymux-assets.result == 'skipped')",
                    job['if'],
                )
            expected_sha = (
                f'${{{{ inputs.{platform}-reuse-source-sha || '
                f'needs.validate-build-inputs.outputs.source-sha }}}}'
            )
            self.assertEqual(job['env']['SOURCE_SHA'], expected_sha)
            self.assertEqual(job['outputs']['source-sha'], expected_sha)

    def test_the_ios_build_waits_for_the_helpers_before_it_packages_or_deploys(self):
        jobs = self.workflows['build-deploy.yml']['jobs']
        steps = jobs['build-ios']['steps']
        fetch, = [i for i, s in enumerate(steps) if s.get('name') == 'Fetch MonkeyMux assets']
        self.assertNotIn('if', steps[fetch])
        self.assertGreater(int(steps[fetch]['with']['wait-seconds']), 0)
        self.assertLess(fetch, next(i for i, s in enumerate(steps) if s.get('name') == 'Build or configure iOS'))
        self.assertLess(fetch, next(i for i, s in enumerate(steps) if s.get('id') == 'ios-deploy'))
        # The others start after the helpers. Android must not idle on a paid
        # runner while the helper job queues for a Mac.
        for platform in ['android', 'macos']:
            self.assertIn('monkeymux-assets', jobs[f'build-{platform}']['needs'])
        # Every caller must let the jobs read this run's artifacts and jobs.
        for filename, workflow in self.workflows.items():
            for name, job in workflow['jobs'].items():
                if job.get('uses') == './.github/workflows/build-deploy.yml':
                    with self.subTest(workflow=filename, job=name):
                        permissions = job.get('permissions', workflow.get('permissions', {}))
                        self.assertIn(permissions.get('actions'), ['read', 'write'])

    def test_the_job_a_wait_names_uploads_that_artifact(self):
        action = (ROOT / '.github/actions/fetch-monkeymux-assets/action.yml').read_text()
        self.assertIn('default: Build MonkeyMux Assets\n', action)
        for filename, job, artifact in [
            ('sign-windows-monkeymux.yml', 'Verify signed Windows helpers', 'monkeymux-windows-signed'),
            ('monkeymux-release-assets.yml', 'Build MonkeyMux Assets', 'monkeymux-assets-main'),
            ('build-deploy.yml', 'Build MonkeyMux Assets', '${{ inputs.monkeymux-assets-artifact-name }}'),
        ]:
            uploads = [step['with']['name'] for body in self.workflows[filename]['jobs'].values()
                       if body.get('name') == job for step in body['steps']
                       if step.get('uses', '').startswith('actions/upload-artifact@')]
            self.assertIn(artifact, uploads, filename)
        signed, = [s for s in self.workflows['build-deploy.yml']['jobs']['monkeymux-assets']['steps']
                   if s.get('name') == 'Download signed Windows helpers']
        self.assertEqual(signed['with']['producer'], 'Verify signed Windows helpers')

    def test_the_source_commit_is_resolved_once_and_never_guessed(self):
        step, = [s for s in self.workflows['build-deploy.yml']['jobs']['validate-build-inputs']['steps']
                 if s.get('id') == 'source-sha']
        sha, resolved = 'a' * 40, 'b' * 40
        for ref, answer, expected in [('', '', 'c' * 40), (sha, '', sha), ('feat/a b', resolved, resolved),
                                      ('missing', '', None)]:
            with self.subTest(ref=ref), tempfile.TemporaryDirectory() as temp:
                Path(temp, 'gh').write_text(f'#!/bin/sh\necho "$2" > {temp}/asked\necho "{answer}"\n')
                Path(temp, 'gh').chmod(0o755)
                output = Path(temp, 'output')
                output.write_text('')
                result = subprocess.run(['bash', '-e', '-c', step['run']], capture_output=True, text=True, env={
                    **os.environ, 'PATH': f"{temp}{os.pathsep}{os.environ['PATH']}", 'SOURCE_REF': ref,
                    'GITHUB_SHA': 'c' * 40, 'GITHUB_REPOSITORY': 'org/repo', 'GITHUB_OUTPUT': str(output)})
                self.assertEqual(result.returncode == 0, expected is not None, result.stderr)
                self.assertEqual(output.read_text(), f'value={expected}\n' if expected else '')
                if answer:
                    self.assertEqual(Path(temp, 'asked').read_text(), 'repos/org/repo/commits/feat%2Fa%20b\n')

    def test_sync_metadata_has_non_cancelling_concurrency_and_deploy_command_prefilters(self):
        sync = self.workflows['sync-metadata.yml']
        self.assertEqual(sync['concurrency']['group'], 'sync-metadata')
        self.assertFalse(sync['concurrency']['cancel-in-progress'])
        dispatch = self.workflows['preview-deploy-command.yml']['jobs']['dispatch']
        self.assertIn("contains(github.event.comment.body, '/deploy')", dispatch['if'])
        script = next(s for s in dispatch['steps'] if s.get('uses', '').startswith('actions/github-script@'))
        self.assertIn("commandBody !== '/deploy'", script['with']['script'])

    def test_a_waiting_private_deploy_is_never_replaced(self):
        for name in ['deploy-private.yml', 'preview-deploy.yml']:
            with self.subTest(workflow=name):
                self.assertEqual(
                    self.workflows[name]['concurrency'],
                    {'group': 'deploy-private', 'queue': 'max', 'cancel-in-progress': False},
                )

    def test_platform_previews_start_on_same_event_and_use_same_version_function(self):
        for name in ['preview.yml', 'preview-ios.yml']:
            workflow = self.workflows[name]
            triggers = workflow.get('on', workflow.get('true'))
            self.assertIn('pull_request', triggers)
            self.assertEqual(triggers['pull_request']['types'], ['labeled'])
            self.assertNotIn('workflow_run', triggers)
            self.assertIn("github.event.label.name != 'ready-for-ci'", workflow['concurrency']['group'])
            for job_name, job in workflow['jobs'].items():
                self.assertIn('!github.event.pull_request.draft', job['if'], (name, job_name))
                self.assertIn("github.event.label.name == 'ready-for-ci'", job['if'], (name, job_name))
            job = workflow['jobs']['compute-version']
            self.assertIn('head.repo.full_name == github.repository', job['if'])
            version_step = next(s for s in job['steps'] if s.get('id') == 'version')
            self.assertEqual(version_step['uses'], '$/.github/actions/compute-version')
            self.assertEqual(version_step['with'], {'source': 'source', 'build-number': 'pull-request'})
            checkouts = [step for step in job['steps'] if step.get('uses', '').startswith('actions/checkout@')]
            self.assertEqual([step['with']['ref'] for step in checkouts],
                             ['${{ github.sha }}', '${{ github.event.pull_request.head.sha }}'])
            self.assertEqual(checkouts[1]['with']['path'], 'source')
            uploads = [
                step.get('with', {}).get('name')
                for j in workflow['jobs'].values()
                for step in j.get('steps', [])
                if step.get('uses', '').startswith('actions/upload-artifact@')
            ]
            self.assertNotIn('preview-version-metadata', uploads)
        self.assertIn('github.event.pull_request.updated_at', self.workflows['preview-ios.yml']['run-name'])
        # Downstream workflow_run distributors ignore draft PRs cleanly.
        self.assertIn(
            'pull.draft',
            self.workflows['firebase-distribution.yml']['jobs']['resolve-preview']['steps'][0]['with']['script'],
        )
        self.assertIn(
            'pullRequest.draft',
            self.workflows['preview-internal-app-sharing.yml']['jobs']['upload-android']['steps'][0]['with']['script'],
        )

    def test_preview_consumers_skip_all_skipped_runs_and_fail_on_missing_built_artifacts(self):
        # Execute the real github-script bodies for both workflow_run consumers
        # to confirm label-gated (all-skipped) PR Preview runs skip cleanly
        # while runs that executed jobs without producing an AAB still fail.
        cases = [
            (
                'firebase-distribution.yml',
                self.workflows['firebase-distribution.yml']['jobs']['resolve-preview']['steps'][0]['with']['script'],
                'should-distribute',
            ),
            (
                'preview-internal-app-sharing.yml',
                self.workflows['preview-internal-app-sharing.yml']['jobs']['upload-android']['steps'][0]['with']['script'],
                'should-upload',
            ),
        ]
        harness = r"""
const [scriptJson, jobsJson] = process.argv.slice(1);
const script = JSON.parse(scriptJson);
const jobs = JSON.parse(jobsJson);
const sha = 'a'.repeat(40);
const outputs = {};
const notices = [];
const failed = [];
const core = {
  notice: (msg) => notices.push(msg),
  warning: (msg) => notices.push(msg),
  setOutput: (k, v) => { outputs[k] = v; },
  setFailed: (msg) => failed.push(msg),
};
const context = {
  repo: {owner: 'depollsoft', repo: 'MonkeySSH'},
  payload: {
    workflow_run: {
      id: 4242,
      workflow_id: 7,
      run_attempt: 2,
      event: 'pull_request',
      head_sha: sha,
      pull_requests: [{number: 1150}],
    },
  },
};
const listArtifacts = () => 'listArtifacts';
const listJobs = () => 'listJobs';
const github = {
  paginate: async (fn, params) => {
    if (fn === listArtifacts) return [];
    if (fn === listJobs) {
      if (params.run_id !== 4242 || params.attempt_number !== 2) {
        throw new Error('Unexpected job lookup params: ' + JSON.stringify(params));
      }
      return jobs;
    }
    throw new Error('Unexpected paginate fn');
  },
  rest: {
    actions: {
      listWorkflowRunArtifacts: listArtifacts,
      listJobsForWorkflowRunAttempt: listJobs,
      getWorkflow: async () => ({data: {name: 'PR Preview'}}),
    },
    pulls: {
      get: async () => ({
        data: {
          number: 1150,
          state: 'open',
          draft: false,
          title: 'Test PR',
          head: {sha, ref: 'ci/test', repo: {full_name: 'depollsoft/MonkeySSH'}},
        },
      }),
    },
  },
};
(async () => {
  const fn = new Function('github', 'context', 'core', `return (async () => {\n${script}\n})();`);
  await fn(github, context, core);
  process.stdout.write(JSON.stringify({outputs, notices, failed}));
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
"""
        for wf_name, script, output_key in cases:
            # All jobs skipped (e.g. unrelated label): skip cleanly.
            with self.subTest(workflow=wf_name, case='all_skipped'):
                skipped_jobs = [
                    {'name': 'Compute Version', 'conclusion': 'skipped'},
                    {'name': 'Build Android Preview', 'conclusion': 'skipped'},
                ]
                proc = subprocess.run(
                    ['node', '-e', harness, json.dumps(script), json.dumps(skipped_jobs)],
                    capture_output=True, text=True, check=True,
                )
                result = json.loads(proc.stdout)
                self.assertEqual(result['failed'], [])
                self.assertEqual(result['outputs'].get(output_key), 'false')
                self.assertTrue(result['notices'])

            # Build ran without producing an AAB: must still fail.
            with self.subTest(workflow=wf_name, case='ran_missing_artifact'):
                ran_jobs = [
                    {'name': 'Compute Version', 'conclusion': 'success'},
                    {'name': 'Build Android Preview / Build & Deploy Android (private)', 'conclusion': 'success'},
                ]
                proc = subprocess.run(
                    ['node', '-e', harness, json.dumps(script), json.dumps(ran_jobs)],
                    capture_output=True, text=True, check=True,
                )
                result = json.loads(proc.stdout)
                self.assertEqual(len(result['failed']), 1)
                self.assertNotEqual(result['outputs'].get(output_key), 'true')

            # Empty job list: fail closed rather than silently skipping.
            with self.subTest(workflow=wf_name, case='empty_jobs'):
                proc = subprocess.run(
                    ['node', '-e', harness, json.dumps(script), json.dumps([])],
                    capture_output=True, text=True, check=True,
                )
                result = json.loads(proc.stdout)
                self.assertEqual(len(result['failed']), 1)

    def test_distribution_uses_workflow_identity_instead_of_custom_run_title(self):
        jobs = self.workflows['firebase-distribution.yml']['jobs']
        script = jobs['resolve-preview']['steps'][0]['with']['script']
        self.assertIn('github.rest.actions.getWorkflow', script)
        self.assertIn('workflow_id: workflowRun.workflow_id', script)
        self.assertIn('const sourceWorkflow = producerWorkflow.name', script)

    def test_processing_leaves_mac_but_remains_part_of_final_status(self):
        jobs = self.workflows['build-deploy.yml']['jobs']
        followup = jobs['finish-testflight']
        self.assertEqual(followup['runs-on'], 'ubuntu-latest')
        self.assertEqual(followup['needs'], 'build-ios')
        self.assertIn('finish-testflight', jobs['deploy-status-summary']['needs'])
        marker = jobs['record-private-deploy-build-number']
        self.assertNotIn('finish-testflight', marker['needs'])
        self.assertIn('always()', marker['if'])
        self.assertIn('outputs.store-uploaded', marker['if'])

    def test_copy_only_metadata_can_run_when_media_jobs_are_skipped(self):
        jobs = self.workflows['sync-metadata.yml']['jobs']
        restore = jobs['restore-store-assets']
        self.assertIn('outputs.ios_screenshots', restore['if'])
        self.assertNotIn("outputs.ios == 'true'", restore['if'])
        for platform in ['ios', 'android']:
            job = jobs[f'sync-{platform}']
            self.assertIn("needs.restore-store-assets.result == 'skipped'", job['if'])
            self.assertIn('!cancelled()', job['if'])
        self.assertEqual(jobs['sync-ios']['strategy']['matrix']['app'],
                         '${{ fromJSON(needs.preflight-ios.outputs.apps) }}')
        for required_need in [
            'preflight-ios',
            'restore-store-assets',
            'validate_ios_screenshots',
            'validate_android_screenshots',
            'validate_ios_app_previews',
            'sync-ios',
            'sync-android',
        ]:
            self.assertIn(required_need, jobs['metadata-result']['needs'])
        self.assertGreaterEqual(jobs['validate_ios_app_previews']['timeout-minutes'], 10)

    def test_metadata_matrix_preserves_flavor_identity_media_and_deployment_status(self):
        jobs = self.workflows['sync-metadata.yml']['jobs']
        for platform, label, store, argument in [
            ('ios', 'iOS', 'App Store', 'app_identifier'),
            ('android', 'Android', 'Play Store', 'package_name'),
        ]:
            with self.subTest(platform=platform):
                job = jobs[f'sync-{platform}']
                self.assertEqual(job['env']['APP_IDENTIFIER'],
                                 "${{ matrix.app == 'private' && 'xyz.depollsoft.monkeyssh.private' || 'xyz.depollsoft.monkeyssh' }}")
                self.assertEqual(job['env']['APP_LABEL'],
                                 "${{ matrix.app == 'private' && 'Private' || 'Production' }}")
                steps = job['steps']
                sync = next(s for s in steps if s.get('id') == 'sync-metadata')
                self.assertNotIn('if', sync)
                self.assertIn(f'{argument}:"$APP_IDENTIFIER" skip_media:"$SKIP_MEDIA"', sync['run'])
                media = f"needs.changes.outputs.{platform}_screenshots == 'true'"
                if platform == 'ios':
                    media += " || needs.changes.outputs.ios_app_previews == 'true'"
                self.assertEqual(sync['env']['SKIP_MEDIA'], "${{ (" + media + ") && 'false' || 'true' }}")
                deployments = [s for s in steps if s.get('uses') == '$/.github/actions/deployment-status']
                self.assertEqual([s['with']['action'] for s in deployments], ['start', 'finish'])
                start, finish = deployments
                self.assertEqual(start['id'], 'start-metadata-deployment')
                self.assertNotIn('if', start)
                self.assertEqual(finish['if'], "always() && steps.start-metadata-deployment.outputs['deployment-id'] != ''")
                self.assertEqual(finish['with']['deployment-id'], "${{ steps.start-metadata-deployment.outputs['deployment-id'] }}")
                self.assertEqual(finish['with']['state'], "${{ steps.sync-metadata.outcome == 'success' && 'success' || 'failure' }}")
                for step in deployments:
                    self.assertTrue(step['continue-on-error'])
                    self.assertEqual(step['with']['environment'], label + ' ${{ env.APP_LABEL }} / ' + store + ' Metadata')
                    if platform == 'android':
                        self.assertEqual(step['with']['production-environment'], "${{ matrix.app == 'production' && 'true' || 'false' }}")
                        self.assertEqual(step['with']['environment-url'], "${{ matrix.app == 'production' && 'https://play.google.com/store/apps/details?id=xyz.depollsoft.monkeyssh' || '' }}")

    def test_missing_editable_app_store_version_warns_instead_of_failing(self):
        # A version in review or Ready for Distribution has no editable
        # metadata. That is the normal state between releases, so it must not
        # leave sync-metadata permanently red on main; only a real upload
        # failure or cancellation fails the run.
        gate = self.workflows['sync-metadata.yml']['jobs']['metadata-result']['steps'][0]
        self.assertEqual(gate['env']['BLOCKED'], '${{ needs.preflight-ios.outputs.blocked }}')
        blocked, failed = gate['run'].split('if [[ "$RESULTS"')
        self.assertIn('::warning::', blocked)
        self.assertNotIn('exit 1', blocked)
        self.assertIn('$GITHUB_STEP_SUMMARY', blocked)
        self.assertNotIn('BLOCKED', failed)
        self.assertIn('*failure*', failed)
        self.assertIn('*cancelled*', failed)
        self.assertIn('::error::', failed)
        self.assertIn('exit 1', failed)

    def test_published_validation_applies_to_the_same_artifact_snapshot(self):
        publisher = self.workflows['publish-store-assets.yml']['jobs']['sync-metadata']
        self.assertTrue(publisher['with']['use-validated-store-assets'])
        jobs = self.workflows['sync-metadata.yml']['jobs']
        restore = next(s for s in jobs['restore-store-assets']['steps'] if s.get('name') == 'Download published store assets')
        self.assertIn('download --run-id "$GITHUB_RUN_ID"', restore['run'])
        for job in ['validate_ios_screenshots', 'validate_android_screenshots', 'validate_ios_app_previews']:
            self.assertIn('!inputs.use-validated-store-assets', jobs[job]['if'])

    def test_store_and_profile_writers_share_locks(self):
        builds = self.workflows['build-deploy.yml']['jobs']
        metadata = self.workflows['sync-metadata.yml']['jobs']
        for platform, group in [('ios', 'app-store'), ('android', 'play-store')]:
            self.assertIn(group, builds[f'build-{platform}']['concurrency']['group'])
            self.assertEqual(metadata[f'sync-{platform}']['concurrency']['group'], group + '-${{ matrix.app }}')
        maintenance = self.workflows['regenerate-ios-profiles.yml']['concurrency']['group']
        self.assertIn(maintenance, builds['build-ios']['concurrency']['group'])

    def test_every_runner_job_has_a_bounded_timeout(self):
        for name, workflow in self.workflows.items():
            for job_name, job in workflow['jobs'].items():
                with self.subTest(workflow=name, job=job_name):
                    if 'runs-on' in job:
                        self.assertGreater(job['timeout-minutes'], 0)
                        self.assertLessEqual(job['timeout-minutes'], 30)


if __name__ == '__main__':
    unittest.main()
