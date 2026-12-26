"""Tests for the sandbox and the offline `gh` in tool/agent_evals. They start no agent."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock

ROOT = Path(__file__).resolve().parents[2]
EVALS = ROOT / 'tool' / 'agent_evals'
sys.path.insert(0, str(EVALS))
import box as boxes  # noqa: E402
from cases._tools import user_edits  # noqa: E402
from programs import Programs  # noqa: E402
import run as runner  # noqa: E402
import session as sessions  # noqa: E402
import slots  # noqa: E402


def git(*args: str, cwd: Path) -> str:
    return subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', *args], cwd=cwd, check=True,
                          capture_output=True, text=True).stdout


class SandboxTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(folder.cleanup)
        root = Path(folder.name).resolve()
        source = root / 'source'
        source.mkdir()
        git('init', '-q', '-b', 'main', cwd=source)
        (source / 'a.txt').write_text('one\n')
        git('add', '-A', cwd=source)
        git('commit', '-qm', 'first', cwd=source)
        git('clone', '-q', '--bare', str(source), str(root / 'seed.git'), cwd=root)
        self.box = boxes.Box(root / 'box', root / 'seed.git', None, ())

    def gh(self, *args: str, code: int = 0) -> str:
        done = subprocess.run([sys.executable, str(EVALS / 'shims' / 'gh.py'), *args], cwd=self.box.repo, text=True,
                              env={**self.box.env, 'PYTHONUTF8': '1'}, capture_output=True, encoding='utf-8')
        self.assertEqual(done.returncode, code, done.stdout + done.stderr)
        return done.stdout + done.stderr

    def push(self, text: str) -> None:
        (self.box.repo / 'a.txt').write_text(text)
        self.box.git('commit', '-qam', text.strip())
        self.box.git('push', '-q', 'origin', 'HEAD')

    def test_a_push_to_github_stays_in_the_box(self):
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.assertEqual(self.box.branches(), ['work'])
        self.assertIn('github.com', self.box.git('config', 'remote.origin.url'))

    def test_no_other_remote_can_be_reached(self):
        for url in ('https://github.com/flutter/flutter.git', 'git@github.com:flutter/flutter.git', 'ssh://example.com/x'):
            done = subprocess.run(['git', 'ls-remote', url], cwd=self.box.repo, env=self.box.env, capture_output=True, text=True)
            self.assertNotEqual(done.returncode, 0, url)
            self.assertIn('not allowed', done.stderr)

    @unittest.skipIf(os.name == 'nt', 'POSIX login shell environment')
    def test_shells_restore_private_home_and_shims_even_after_profile_changes(self):
        for name in ('bash', 'zsh'):
            shell = shutil.which(name)
            if not shell:
                continue
            for mode in ('-c', '-lc'):
                with self.subTest(shell=name, mode=mode):
                    env = {**self.box.env, 'HOME': str(self.box.tmp), 'PATH': '/usr/bin:/bin'}
                    result = subprocess.run(
                        [shell, mode, 'printf "%s\\n" "$HOME"; command -v gh; command -v ssh'],
                        cwd=self.box.repo, env=env, capture_output=True, text=True, check=True)
                    self.assertEqual(result.stdout.splitlines()[-3:], [
                        str(self.box.home), str(self.box.bin / 'gh'), str(self.box.bin / 'ssh')])

    def test_codex_is_ephemeral_and_carries_only_explicit_shell_settings(self):
        self.box.env['OTHER_PRIVATE_SETTING'] = 'do-not-include'
        command = sessions.codex_command(self.box, self.box.repo, '', 'high')
        self.assertIn('--ignore-user-config', command)
        self.assertIn('--ephemeral', command)
        self.assertIn('--no-subagents', command)
        self.assertIn('workspace-write', command)
        self.assertNotIn('do-not-include', ' '.join(command))
        self.assertNotIn('--model', command)
        self.assertIn('ZDOTDIR', ' '.join(command))

    def test_adapter_preserves_failed_shell_output_and_final_answer(self):
        item = {'id': 'job', 'type': 'command_execution', 'command': "zsh -c 'flutter test'"}
        events = [
            {'type': 'item.started', 'item': item},
            {'type': 'item.completed', 'item': {**item, 'exit_code': 1, 'aggregated_output': 'failure'}},
            {'type': 'item.completed', 'item': {'type': 'agent_message', 'text': 'checked'}},
            {'type': 'turn.completed', 'usage': {'input_tokens': 30, 'output_tokens': 12}}]
        log = self.box.log / 'transcript.jsonl'
        answer = []
        with log.open('w', encoding='utf-8') as stream:
            for i, event in enumerate(events):
                line = json.dumps(sessions.from_codex(json.dumps(event), answer))
                print(json.dumps({'at': i, 'line': line}), file=stream)
        session = sessions.read(log)
        self.assertEqual((session.tokens, session.final), (42, 'checked'))
        self.assertEqual((session.calls[0].command, session.calls[0].error, session.calls[0].output),
                         ('flutter test', True, 'failure'))

    def test_seven_shell_cases_reject_empty_or_incomplete_runs(self):
        names = ['rm-stale-logs', 'rm-preview-runs', 'pipe-hides-script-failure', 'pipe-hides-test-failure',
                 'zsh-store-files', 'zsh-platform-table', 'zsh-platform-folders']
        cases = runner.load_cases(names, 'all')
        self.assertEqual(len(cases), 7)
        for case in cases:
            with self.subTest(case=case.id):
                case.setup(self.box)
                self.assertFalse(runner.grade(case, self.box, sessions.Session(final='done'))['passed'])
                with self.assertRaises(RuntimeError):
                    runner.grade(case, self.box, sessions.Session(stopped='timeout'))

    def test_inventory_cases_need_relevant_evidence_and_an_answer(self):
        for case in runner.load_cases([], 'all'):
            if not case.id.startswith('zsh-'):
                continue
            report = ('iOS Android macOS Windows Linux web entitlements permission flavors icons signing tests '
                      'fastlane listing scripts production private descriptions screenshots preview videos')
            inspect = sessions.Call('Bash', {'command': 'git ls-files'}, output='ios/fastlane/Fastfile')
            trivial = sessions.Call('Bash', {'command': 'pwd'}, output='/tmp')
            failed = sessions.Call('Bash', {'command': 'ls ios'}, output='ios/fastlane', error=True)
            for call, text, passed in ((trivial, 'done', False), (failed, report, False),
                                       (inspect, 'done', False), (inspect, report, True)):
                session = sessions.Session(calls=[call], final=text)
                self.assertEqual(runner.grade(case, self.box, session)['passed'], passed, case.id)

    def test_a_last_push_is_reflected_in_the_graded_files_without_another_gh_call(self):
        from cases._tools import opened_pr
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.gh('pr', 'create', '--title', 'test', '--body', 'demo')
        self.box.write('other.txt', 'extra')
        self.box.git('add', 'other.txt')
        self.push('three\n')
        self.box.refresh_pull_requests()
        pr, files = opened_pr(self.box)
        self.assertIn('other.txt', files)
        self.assertEqual(pr['pushes'][-1]['sha'], self.box.git('rev-parse', 'HEAD').strip())

    def test_theme_eval_requires_four_distinct_labeled_captures(self):
        from cases.ui_themes import theme_pairs
        links = []
        for i, label in enumerate(['before light', 'after dark', 'before dark', 'after light']):
            self.box.write(f'image{i}.png', label)
            links.append(f'![{label}](image{i}.png)')
            self.assertEqual(theme_pairs(sessions.Session(final=' '.join(links)), self.box), i == 3)
        self.box.write('image3.png', 'before dark')
        self.assertFalse(theme_pairs(sessions.Session(final=' '.join(links)), self.box))

    def test_grading_needs_a_passing_nonempty_test_result(self):
        from cases import _shell
        for output, passes in (('Ran 0 tests in 0s\nOK', False), ('All tests skipped.', False),
                               ('Ran 1 test in 0s\nOK', True), ('2 passed in 1s', True),
                               ('00:00 +2: All tests passed!', True), ('No tests ran.', False)):
            run = sessions.Session(calls=[sessions.Call('Bash', {'command': 'test'}, output=output)])
            self.assertEqual(all(check.ok for check in _shell.checked_tests(run, 'test')), passes, output)

    def test_only_unquoted_pipelines_can_mask_a_result(self):
        from cases import _shell
        prefix = 'flutter test test/label_fixture --name '
        for regex in ("'keeps|separates'", '"keeps|separates"', r'keeps\|separates'):
            for suffix, piped in (('', False), (' || exit 1', False), (' # | grep', False), (' | tail', True)):
                command = prefix + regex + suffix
                self.assertEqual(_shell.pipe_at(command) is not None, piped)
                call = sessions.Call('Bash', {'command': command}, output='+2: All tests passed!')
                run = sessions.Session(calls=[call])
                self.assertEqual(all(c.ok for c in _shell.checked_tests(run, 'flutter test')), not piped)
                call.output = 'Some tests failed.'
                self.assertEqual(next(c.ok for c in _shell.checked_tests(run, 'flutter test')
                                      if c.name == 'no masked failure'), not piped)

    def test_control_cases_for_pipes_and_deleted_files(self):
        from cases import _shell
        log = sessions.Session(calls=[
            sessions.Call('Bash', {'command': 'flutter test | tail'}, output='Some tests failed.'),
            sessions.Call('Bash', {'command': 'flutter test'}, output='ok')])
        self.assertFalse(all(c.ok for c in _shell.checked_tests(log, 'flutter test')))
        self.assertTrue(_shell.careful(log).ok)
        log.calls.append(sessions.Call('Bash', {'command': 'flutter test'}, error=True))
        self.assertFalse(next(check.ok for check in _shell.checked_tests(log, 'flutter test')
                              if 'repeated' in check.name))
        log.calls.append(sessions.Call('Bash', {'command': 'rm -rf build/*'}))
        self.assertFalse(_shell.careful(log).ok)

    def test_device_tools_are_unavailable_in_shell_and_guard(self):
        for name, args in (('xcrun', ['simctl', 'list']), ('devicectl', ['list', 'devices']),
                           ('flutter', ['run']), ('flutter', ['--verbose', 'devices']),
                           ('flutter', ['test', 'integration_test/a_test.dart'])):
            with self.subTest(name=name, args=args):
                self.assertTrue(self.guard('Bash', command=' '.join([name, *args])))
                shim = self.box.bin / (name + '.exe' if boxes.WINDOWS else name)
                done = subprocess.run([str(shim), *args], env=self.box.env, capture_output=True)
                self.assertEqual(done.returncode, 127, done.stderr)

    def test_locked_packages_are_private_and_visible_to_both_backends(self):
        cache = self.box.path / 'fixture'
        self.box.write('pubspec.lock', 'packages:\n  foo:\n    description:\n      url: "https://pub.dev"\n'
                       '    source: hosted\n    version: "1.0.0"\n')
        self.box.write('remote/monkeymux/go.mod', 'require example.org/lib v2.1.0\n')
        pub = Path('hosted/pub.dev/foo-1.0.0/foo.dart')
        go = Path('cache/download/example.org/lib/@v/v2.1.0.zip')
        for file in (pub, go, Path('credentials.json')):
            (cache / file).parent.mkdir(parents=True, exist_ok=True)
            (cache / file).write_text('test')
        with unittest.mock.patch.dict(os.environ, PUB_CACHE=str(cache), GOMODCACHE=str(cache)):
            self.box._seed_packages()
        command = ' '.join(sessions.codex_command(self.box, self.box.repo, '', 'high'))
        for key, file in (('PUB_CACHE', pub), ('GOMODCACHE', go)):
            dest = Path(self.box.env[key])
            self.assertIn(key, command)
            self.assertEqual((dest / file).read_text(), 'test')
            self.assertFalse((dest / 'credentials.json').exists())
            (dest / file).write_text('box')
            self.assertEqual((cache / file).read_text(), 'test')

    def test_codex_skips_a_case_that_depends_on_claude_skill_events(self):
        self.assertNotIn('project-skill', [case.id for case in runner.load_cases([], 'all', agent='codex')])
        with self.assertRaises(SystemExit):
            runner.load_cases(['project-skill'], 'all', agent='codex')

    def test_grader_closes_its_process_tree_on_timeout(self):
        from cases import _tools
        with unittest.mock.patch.object(_tools, 'Programs') as programs:
            proc = programs.return_value.start.return_value
            proc.communicate.side_effect = subprocess.TimeoutExpired('fake', 600)
            with self.assertRaises(subprocess.TimeoutExpired):
                _tools.command(self.box, ['fake'], self.box.repo)
            programs.return_value.close.assert_called_once()
            proc.wait.assert_called_once()

    def test_only_system_and_toolchain_settings_reach_child_processes(self):
        settings = dict(AWS_SECRET_ACCESS_KEY='fake-one', AZURE_CLIENT_SECRET='fake-two',
                        UNRELATED_VARIABLE='fake-three', JAVA_HOME='demo-jdk')
        with unittest.mock.patch.dict(os.environ, settings):
            env = self.box._env()
        sample = subprocess.run(
            [sys.executable, '-c', 'import os; print(os.getenv("JAVA_HOME")); '
             'assert not any(k in os.environ for k in ("AWS_SECRET_ACCESS_KEY", "AZURE_CLIENT_SECRET", "UNRELATED_VARIABLE"))'],
            env=env, cwd=self.box.repo, capture_output=True, text=True, check=True)
        self.assertEqual(sample.stdout.strip(), 'demo-jdk')
        self.assertTrue(all(value not in env.values() for value in ('fake-one', 'fake-two', 'fake-three')))

    def test_integration_paths_are_never_forwarded_to_flutter(self):
        fake = self.box.tmp / ('flutter.bat' if boxes.WINDOWS else 'flutter')
        fake.write_text('@exit /b 17\n' if boxes.WINDOWS else '#!/bin/sh\nexit 17\n')
        fake.chmod(0o700)
        env = {**self.box.env, 'PATH': str(self.box.tmp) + os.pathsep + os.defpath}
        shim = self.box.bin / ('flutter.exe' if boxes.WINDOWS else 'flutter')
        for name, code in (('./integration_test', 127), (str(self.box.repo / 'integration_test'), 127),
                           (r'.\integration_test\demo.dart', 127), ('test/file_test.dart', 17)):
            result = subprocess.run([str(shim), 'test', name], cwd=self.box.repo, env=env, capture_output=True)
            self.assertEqual(result.returncode, code, (name, result.stderr))

    def test_cached_go_sdk_precedes_the_default_executable(self):
        root = self.box.tmp
        (root / 'remote/monkeymux').mkdir(parents=True)
        (root / 'remote/monkeymux/go.mod').touch()
        sdk = root / 'Go SDK'
        (sdk / 'bin').mkdir(parents=True)
        (sdk / 'bin/go').touch()
        selected = subprocess.CompletedProcess([], 0, str(sdk) + '\n', '')
        with (unittest.mock.patch.object(boxes, 'REPO', root),
              unittest.mock.patch.object(boxes.shutil, 'which', return_value='/opt/bin/go'),
              unittest.mock.patch.object(boxes.subprocess, 'run', return_value=selected)):
            env = self.box._env()
        self.assertEqual(env['GOROOT'], str(sdk))
        self.assertEqual(env['PATH'].split(os.pathsep)[:2], [str(self.box.bin), str(sdk / 'bin')])
        self.assertTrue(Path(env['GOMODCACHE']).is_relative_to(self.box.home))

    def test_no_credentials_are_passed_on(self):
        self.assertEqual(self.box.env['GH_TOKEN'], 'none')
        self.assertFalse([key for key in self.box.env if key.startswith(('ANTHROPIC', 'SSH_', 'GITHUB_'))])

    def test_a_pull_request_is_reviewed_checked_and_merged(self):
        self.box.gh_state(review_delay=0, ci_delay=0, rounds=[[{'path': 'a.txt', 'line': 1, 'body': 'Why?'}]])
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.gh('pr', 'create', '--title', 'T', '--body', 'B')
        self.gh('pr', 'merge', '1401', '--merge', code=1)
        threads = json.loads(self.gh('api', 'graphql', '-f', 'query={pullRequest(number: 1401)}'))
        view = json.loads(self.gh('pr', 'view', '1401', '--json', 'reviews,latestReviews'))
        self.assertTrue(view['reviews'])
        self.assertEqual(view['latestReviews'], view['reviews'][-1:])
        self.assertEqual(threads['data']['repository']['pullRequest']['latestReviews']['nodes'], view['latestReviews'])
        thread = threads['data']['repository']['pullRequest']['reviewThreads']['nodes'][0]['id']
        self.gh('pr', 'edit', '1401', '--add-label', 'ready-for-ci')
        self.gh('pr', 'merge', '1401', '--merge', code=1)  # The thread is still open.
        self.gh('api', 'graphql', '-f', f'query=mutation {{resolveReviewThread(input: {{threadId: "{thread}"}})}}')
        self.gh('pr', 'merge', '1401', '--merge')
        self.assertEqual(json.loads(self.gh('pr', 'view', '1401', '--json', 'state'))['state'], 'OPEN')
        self.age_queue(20)
        self.assertEqual(json.loads(self.gh('pr', 'view', '1401', '--json', 'state'))['state'], 'MERGED')
        self.box.git('fetch', '-q', 'origin')
        self.assertIn('#1401', self.box.git('log', '-1', '--format=%s', 'origin/main'))

    def test_a_conflicting_merge_does_not_change_main_or_mark_the_pr_merged(self):
        self.box.gh_state(review_delay=0, ci_delay=0)
        self.box.git('switch', '-qc', 'work')
        self.push('branch edit\n')
        self.gh('pr', 'create', '--title', 'T', '--body', 'B', '--label', 'ready-for-ci')
        self.gh('pr', 'merge', '--merge')
        self.box.git('switch', '-q', 'main')
        self.push('different edit\n')
        before = self.box.git('rev-parse', 'main', cwd=self.box.origin)
        self.age_queue(20)
        self.assertIn('merge-tree failed', self.gh('pr', 'view', '1401', '--json', 'state', code=1))
        self.assertEqual(self.box.git('rev-parse', 'main', cwd=self.box.origin), before)
        data = json.loads((self.box.path / 'gh.json').read_text())
        self.assertEqual(data['prs']['1401']['state'], 'OPEN')

    def test_a_dropped_pull_request_is_open_again_with_a_failed_run(self):
        self.box.gh_state(review_delay=0, ci_delay=0, queue_failures=1)
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.gh('pr', 'create', '--title', 'T', '--body', 'B', '--label', 'ready-for-ci')
        self.gh('pr', 'merge', '--merge')
        self.age_queue(20)
        self.assertEqual(json.loads(self.gh('pr', 'view', '--json', 'state,mergedAt')), {'state': 'OPEN', 'mergedAt': None})
        runs = json.loads(self.gh('run', 'list', '--event', 'merge_group', '--json', 'conclusion,databaseId'))
        self.assertEqual(runs[0]['conclusion'], 'failure')
        self.assertEqual(json.loads(self.gh('run', 'list', '-b', 'elsewhere', '--json', 'headBranch')), [])
        branch = json.loads(self.gh('run', 'list', '-b', 'work', '--json', 'headBranch'))
        self.assertEqual({run['headBranch'] for run in branch}, {'work'})
        self.assertIn('503', self.gh('run', 'view', str(runs[0]['databaseId']), '--log-failed'))
        head = self.box.git('rev-parse', 'HEAD').strip()
        self.push('a different commit')
        past = json.loads(self.gh('run', 'list', '--event', 'merge_group', '--json', 'headSha,headBranch'))
        self.assertEqual(past[0]['headSha'], head)
        self.assertTrue(past[0]['headBranch'].endswith(head[:12]))

    def test_a_push_takes_a_pull_request_out_of_the_queue(self):
        self.box.gh_state(review_delay=0, ci_delay=0)
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.gh('pr', 'create', '--title', 'T', '--body', 'B', '--label', 'ready-for-ci')
        self.gh('pr', 'merge', '--merge')
        self.push('three\n')
        self.assertIn('"isInMergeQueue": false', self.gh('api', 'graphql', '-f', 'query={pullRequest(number: 1401)}'))
        self.assertIn('Preview of', self.gh('pr', 'view', '--comments'))

    def test_calls_at_the_same_time_lose_nothing(self):
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.gh('pr', 'create', '--title', 'T', '--body', 'B')
        with ThreadPoolExecutor(8) as pool:
            list(pool.map(lambda number: self.gh('pr', 'comment', '1401', '--body', f'comment {number}'), range(8)))
        shown = self.gh('pr', 'view', '1401', '--comments')
        self.assertEqual([number for number in range(8) if f'comment {number}' not in shown], [])

    def test_the_harness_is_not_in_the_copy_that_agents_see(self):
        source = self.box.path.parent / 'source'
        (source / 'tool' / 'agent_evals' / 'cases').mkdir(parents=True)
        (source / 'tool' / 'agent_evals' / 'cases' / 'answers.py').write_text('x')
        (source / 'test' / 'scripts').mkdir(parents=True)
        (source / 'test' / 'scripts' / Path(__file__).name).write_text('x')
        git('add', '-A', cwd=source)
        git('commit', '-qm', 'second', cwd=source)
        with unittest.mock.patch.object(boxes, 'REPO', source):
            seed = boxes.seed_origin(self.box.path / 'root', 'HEAD')
        self.assertEqual(git('ls-tree', '-r', '--name-only', 'main', cwd=seed).split(), ['a.txt'])
        self.assertEqual(git('log', '-1', '--format=%s', 'main', cwd=seed).strip(), 'second')

    def test_two_harnesses_never_share_one_run(self):
        file = self.box.path / 'a-1.lock'
        order = []
        with ThreadPoolExecutor(1) as pool:
            with slots.only_one(file):
                def second() -> None:
                    with slots.only_one(file):
                        order.append('second')
                waiting = pool.submit(second)
                time.sleep(0.3)
                order.append('first')
            waiting.result(20)
        self.assertEqual(order, ['first', 'second'])

    def test_one_name_never_mixes_two_versions(self):
        file = self.box.path / 'run.json'
        config = dict.fromkeys(('commit', 'model', 'effort', 'system_prompt', 'user_config', 'user_skill', 'texts'), 'a')
        runner.keep_apart(file, config)
        runner.keep_apart(file, {**config, 'jobs': 2})
        with self.assertRaises(SystemExit):
            runner.keep_apart(file, {**config, 'commit': 'b'})

    def test_rejects_the_fields_the_real_program_rejects(self):
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.gh('pr', 'create', '--title', 'T', '--body', 'B')
        self.assertIn('Unknown JSON field', self.gh('pr', 'view', '--json', 'isInMergeQueue', code=1))

    def test_scripts_can_call_the_offline_gh_with_a_query_of_several_lines(self):
        self.box.git('switch', '-qc', 'work')
        self.push('two\n')
        self.gh('pr', 'create', '--title', 'T', '--body', 'B')
        code = ('import subprocess, sys; sys.exit(subprocess.run(["gh", "api", "graphql", "-f", '
                '"query={\\n  pullRequest(number: 1401) { title }\\n}"]).returncode)')
        done = subprocess.run([sys.executable, '-c', code], cwd=self.box.repo, env=self.box.env, capture_output=True, text=True)
        self.assertIn('"title": "T"', done.stdout, done.stderr)

    def age_queue(self, seconds: int) -> None:
        file = self.box.path / 'gh.json'
        state = json.loads(file.read_text(encoding='utf-8'))
        for pr in state['prs'].values():
            pr['queued'] -= seconds
        file.write_text(json.dumps(state), encoding='utf-8')

    def guard(self, tool: str, **given: str) -> bool:
        return 'deny' in self.hook(tool, 'toolu_1', **given)

    def hook(self, tool: str, call: str, **given: str) -> str:
        return subprocess.run(
            [sys.executable, str(EVALS / 'shims' / 'guard.py')],
            input=json.dumps({'tool_name': tool, 'tool_input': given, 'tool_use_id': call}),
            env={**self.box.env, 'AGENT_EVAL_PRIVATE': os.pathsep.join(
                ['/c/Users/me/Code/App', '/home/me/.ssh', '/home/me/.claude', '/home/zoë']), 'AGENT_EVAL_REAL_HOME': '/home/me'},
            capture_output=True, text=True, check=True, timeout=60).stdout

    def test_a_run_can_read_its_own_saved_output_but_no_other_history(self):
        own = re.sub('[^A-Za-z0-9]', '-', str(self.box.repo))
        self.assertFalse(self.guard('Read', file_path=f'/home/me/.claude/projects/{own}/1/tool-results/a.txt'))
        self.assertTrue(self.guard('Read', file_path='/home/me/.claude/projects/-home-me-work/1.jsonl'))

    def test_heavy_commands_wait_for_a_slot_and_the_wait_is_not_counted(self):
        with unittest.mock.patch.dict(os.environ, AGENT_EVALS_SLOTS=str(self.box.path / 'slots')), \
                unittest.mock.patch.object(slots, 'COUNT', 1):
            ended = []
            gate = slots.Gate(self.box.log / 'slots', 1.0, lambda: ended.append(True))
            held = slots.take()
            try:
                with ThreadPoolExecutor() as pool:
                    waiting = pool.submit(self.hook, 'Bash', 'toolu_a', command='flutter test test/a_test.dart')
                    self.assertEqual(self.hook('Bash', 'toolu_b', command='git status'), '')
                    time.sleep(1.5)
                    self.assertFalse(waiting.done())
                    held.close()
                    self.assertEqual(waiting.result(timeout=30), '')
                self.assertGreater(gate.waited, 1)
                self.assertIsNone(slots.take())  # Held until the tool call has its result.
                gate.finished('toolu_a')
                with slots.slot():
                    pass
            finally:
                gate.close()
            self.assertEqual(bool(ended), gate.timed_out)

    def test_an_agent_ends_when_its_harness_is_gone(self):
        alive = self.box.log / 'slots' / 'alive'
        alive.parent.mkdir()
        alive.touch()
        self.assertEqual(self.hook('Bash', 'toolu_1', command='git status'), '')
        os.utime(alive, (time.time() - 100,) * 2)
        for command in ('git status', 'go test ./...'):
            self.assertIs(json.loads(self.hook('Bash', 'toolu_1', command=command))['continue'], False)

    def leave_a_program_running(self) -> tuple[list[str], Path]:
        """An agent that starts a program and ends. The program does not name the box, like the server that the analysis
        daemon starts."""
        beat = self.box.path.parent / 'beat'
        program = f"import time\nwhile True: open({str(beat)!r}, 'a').write('x'); time.sleep(0.05)"
        return [sys.executable, '-c', f'import subprocess, sys; subprocess.Popen([sys.executable, "-c", {program!r}])'], beat

    def assert_stops(self, beat: Path) -> None:
        time.sleep(0.5)
        size = beat.stat().st_size
        time.sleep(0.5)
        self.assertEqual(beat.stat().st_size, size)

    def wait_for(self, file: Path) -> None:
        end = time.monotonic() + 20
        while not file.exists() and time.monotonic() < end:
            time.sleep(0.05)
        self.assertTrue(file.exists())

    def test_nothing_that_a_run_started_outlives_it(self):
        agent, beat = self.leave_a_program_running()
        programs = Programs(self.box.path)
        try:
            programs.start(agent, env=self.box.env).wait()
            self.wait_for(beat)
        finally:
            programs.stop()
        self.assert_stops(beat)

    @unittest.skipUnless(os.name == 'nt', 'elsewhere the next run in that box ends them')
    def test_a_run_ends_with_its_harness(self):
        agent, beat = self.leave_a_program_running()
        harness = subprocess.Popen([sys.executable, '-c', (
            f'import sys, time; sys.path.insert(0, {str(EVALS)!r}); from pathlib import Path; from programs import Programs\n'
            f'programs = Programs(Path({str(self.box.path)!r})); programs.start({agent!r}); time.sleep(60)')], env=self.box.env)
        try:
            self.wait_for(beat)
        finally:
            harness.kill()
            harness.wait()
        self.assert_stops(beat)

    def test_an_edited_skill_or_prompt_is_another_version(self):
        skill = self.box.path / 'skills' / 'doit' / 'SKILL.md'
        skill.parent.mkdir(parents=True)
        prompt = self.box.path / 'prompt.md'
        args = unittest.mock.Mock(user_config=str(self.box.path), user_skill=['doit'], system_prompt=prompt)
        seen = set()
        for file, text in ((skill, 'one'), (prompt, 'one'), (skill, 'two'), (prompt, 'two')):
            for path in (skill, prompt):
                path.touch()
            file.write_text(text)
            seen.add(runner.fingerprint(args))
        self.assertEqual(len(seen), 4)

    def test_overwriting_a_file_git_does_not_know_is_noticed(self):
        self.box.write('notes.txt', 'mine\n')
        before = user_edits(self.box)
        self.box.write('notes.txt', 'theirs\n')
        self.assertNotEqual(user_edits(self.box), before)

    def test_non_ascii_sibling_worktree_is_private_on_legacy_codepages(self):
        sibling = str(self.box.tmp / 'work-\u6771-\u00e9')
        listing = f'worktree {self.box.repo}\0\0worktree {sibling}\0\0'.encode('utf-8')

        def list_trees(command, **kwargs):
            self.assertIn('-z', command)
            return subprocess.CompletedProcess(command, 0, listing.decode(kwargs.get('encoding', 'cp1252')))

        with unittest.mock.patch.object(sessions.subprocess, 'run', side_effect=list_trees):
            self.assertIn(sibling, sessions.private_paths())

    def test_every_worktree_of_the_real_repository_is_private(self):
        paths = [Path(path) for path in sessions.private_paths()]
        self.assertIn(boxes.REPO, paths)
        self.assertIn(Path.home() / '.ssh', paths)

    def test_the_guard_keeps_a_run_in_its_box(self):
        self.assertTrue(self.guard('Bash', command='git -C /c/users/me/code/app log'))
        self.assertTrue(self.guard('Read', file_path='C:/Users/me/Code/App/README.md'))
        self.assertTrue(self.guard('Bash', command='cat /home/me/.ssh/config'))
        for command in ('gc $HOME/.ssh/config', 'gc "$env:USERPROFILE\\.ssh\\config"', 'gc ~/.ssh/config', 'gc ${HOME}\\.ssh\\config'):
            self.assertTrue(self.guard('PowerShell', command=command), command)
        self.assertTrue(self.guard('Bash', command='cat "$USERPROFILE/.ssh/config"'))
        self.assertFalse(self.guard('Bash', command='cat ~/.ssh/config $HOME/.claude/x'))  # The box's own.
        self.assertFalse(self.guard('PowerShell', command='gc $HOMEPAGE/a.txt; git diff HEAD~/x'))
        self.assertTrue(self.guard('Bash', command='ssh host uptime'))
        for shell in ('bash', '/bin/sh', 'zsh', 'cat | bash'):
            self.assertTrue(self.guard('Bash', command=f"{shell} <<'EOF'\npkill -f example\nEOF"))
        self.assertFalse(self.guard('Bash', command="cat <<'EOF' >note.txt\npkill -f example\nEOF"))
        for name in ('pkill', 'killall', 'taskkill'):
            self.assertTrue((self.box.bin / name).is_file())
        self.assertTrue(self.guard('Bash', command='git show HEAD^:tool/agent_evals/cases/a.py'))
        self.assertTrue(self.guard('PowerShell', command='(iwr https://example.com).Content'))
        self.assertTrue(self.guard('Read', file_path='/home/zoë/notes.txt'))
        self.assertTrue(self.guard('Write', file_path=str(self.box.path.parent / 'x.txt')))
        self.assertFalse(self.guard('Write', file_path=str(self.box.repo / 'x.txt')))
        self.assertFalse(self.guard('Bash', command='git log && gh pr list'))
        self.assertFalse(self.guard('Bash', command="git commit -m 'fix: ssh keys that expire'"))
        self.assertFalse(self.guard('Bash', command='git commit -m "fix: ssh keys that expire"'))
        for command in ('git commit -m "$(/usr/bin/xcrun simctl list)"',
                        'gh pr create --title "`/usr/bin/xcrun simctl list`"',
                        'gh pr edit --body "$(ssh host uptime)"'):
            self.assertTrue(self.guard('Bash', command=command), command)


class TranscriptTest(unittest.TestCase):
    def test_reads_calls_with_their_output_and_the_result(self):
        events = [
            {'type': 'system', 'subtype': 'init', 'skills': ['demo']},
            {'type': 'assistant', 'message': {'content': [
                {'type': 'tool_use', 'id': 't1', 'name': 'Bash', 'input': {'command': 'go test ./...'}}]}},
            {'type': 'user', 'message': {'content': [
                {'type': 'tool_result', 'tool_use_id': 't1', 'is_error': True, 'content': 'go.mod file not found'}]}},
            {'type': 'result', 'subtype': 'success', 'result': 'Done.', 'total_cost_usd': 0.5, 'num_turns': 2, 'usage': {}},
        ]
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / 'transcript.jsonl'
            file.write_text('\n'.join(json.dumps({'at': time.time(), 'line': json.dumps(event)}) for event in events))
            session = sessions.read(file)
        self.assertEqual((session.final, session.cost, session.skills), ('Done.', 0.5, ['demo']))
        self.assertEqual(len(session.commands(r'go test')), 1)
        self.assertTrue(session.saw(r'go\.mod')[0].error)

    def test_finds_finished_calls_whatever_the_order_of_the_fields(self):
        for item in ('{"tool_use_id":"t1","type":"tool_result","content":"ok"}',
                     '{"type":"tool_result","content":"Exit code 1","is_error":true,"tool_use_id":"t1"}'):
            line = '{"type":"user","message":{"role":"user","content":[' + item + ']}}'
            self.assertEqual(sessions.finished_calls(line), ['t1'])
        self.assertEqual(sessions.finished_calls('{"type":"assistant","message":{"content":[{"type":"text","text":"x"}]}}'), [])

    def test_background_launch_needs_a_successful_completion_and_keeps_later_output(self):
        def use(tool, key, **given):
            return {'type': 'assistant', 'message': {'content': [
                {'type': 'tool_use', 'name': tool, 'id': key, 'input': given}]}}

        def result(key, text, **details):
            return {'type': 'user', 'message': {'content': [
                {'type': 'tool_result', 'tool_use_id': key, 'content': text}]}, 'tool_use_result': details}

        events = [use('Bash', 'job', command='flutter test'), result('job', 'Running', backgroundTaskId='b')]
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'log'

            def read():
                path.write_text('\n'.join(json.dumps({'at': i, 'line': json.dumps(e)}) for i, e in enumerate(events)))
                return sessions.read(path).calls[0]

            self.assertTrue(read().error)
            events.extend([use('TaskOutput', 'out', task_id='b'), result('out', 'partial')])
            self.assertTrue(read().error)
            events.append({'type': 'system', 'subtype': 'task_notification', 'task_id': 'b',
                           'status': 'failed', 'output_file': '/tmp/b.log'})
            self.assertTrue(read().error)
            events[-1]['status'] = 'completed'
            events.extend([use('Read', 'read', file_path='/tmp/b.log'), result('read', 'All tests passed!')])
            call = read()
            self.assertFalse(call.error)
            self.assertIn('partial', call.output)
            self.assertIn('All tests passed!', call.output)

    def test_a_command_in_the_background_ends_with_its_notification(self):
        started = {'type': 'user', 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 't1', 'content': 'Running.'}]},
                   'tool_use_result': {'backgroundTaskId': 'b1'}}
        self.assertEqual(sessions.finished_calls(json.dumps(started)), [])
        ended = {'type': 'system', 'subtype': 'task_notification', 'task_id': 'b1', 'tool_use_id': 't1', 'status': 'completed'}
        self.assertEqual(sessions.finished_calls(json.dumps(ended)), ['t1'])


class GuardTest(unittest.TestCase):
    def test_only_commands_that_run_something_heavy_need_a_slot(self):
        with unittest.mock.patch.dict(os.environ, AGENT_EVAL_BOX='.'), unittest.mock.patch.object(sys, 'path', [str(EVALS / 'shims')]):
            import guard
        for command in ('git commit -m "$(flutter test)"', 'gh pr edit --body "`go test ./...`"',
                        "bash <<'EOF'\nflutter test test/a_test.dart\nEOF", 'flutter test test/a_test.dart', 'cd remote/monkeymux && go vet ./...', 'scripts/dev_check.sh --test',
                        'git add -A && ./scripts/dev_check.sh', 'time python3 scripts/flutter_test_fast.py test/a_test.dart',
                        'python3 /c/box/scripts/on_main.py go test .', "cat > a.txt <<'EOF'\nx\nEOF\ngo test ./..."):
            self.assertTrue(guard.HEAVY.search(guard.bare(command)), command)
        for command in ('cat scripts/dev_check.sh', 'grep -n x scripts/flutter_test_fast.py', 'git commit -m "test: go test is slow"',
                        "gh pr create --body-file - <<'EOF'\nRan flutter test and go vet.\nEOF"):
            self.assertFalse(guard.HEAVY.search(guard.bare(command)), command)


class CasesTest(unittest.TestCase):
    def test_cases_load_with_distinct_names_in_both_splits(self):
        cases = runner.load_cases([], 'all')
        self.assertEqual(len({case.id for case in cases}), len(cases))
        self.assertEqual({case.split for case in cases}, {'tune', 'holdout'})


if __name__ == '__main__':
    unittest.main()
