"""Checks that the cases in evals/agent can be set up, without running an agent."""

from __future__ import annotations

import collections
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'evals' / 'agent'))
import run as evals  # noqa: E402

CASES = [evals.load_case(path.parent) for path in sorted((ROOT / 'evals/agent/cases').glob('*/case.json'))]


@unittest.skipIf(os.name == 'nt', 'the cases are for macOS and Linux shells')
class AgentEvalsTest(unittest.TestCase):
    def test_every_case_builds_its_repository(self):
        for case in CASES:
            with self.subTest(case['id']), tempfile.TemporaryDirectory() as tmp:
                work = Path(tmp).resolve()
                evals.prepare(case, ROOT, work)
                start = work / evals.REPO / case.get('cwd', '.')
                self.assertTrue((start / 'AGENTS.md').is_file())
                self.assertFalse((work / evals.TOOLS / 'log.jsonl').exists())

    def test_each_failure_has_a_case_to_tune_on_and_one_held_back(self):
        splits = collections.defaultdict(set)
        for case in CASES:
            if case['split'] != 'guard':
                splits[case['id'].split('-')[0]].add(case['split'])
        for failure, seen in splits.items():
            self.assertEqual(seen, {'tune', 'holdout'}, failure)

    def test_reads_calls_and_their_results_from_a_transcript(self):
        with tempfile.TemporaryDirectory() as tmp:
            events = [
                {'type': 'system', 'subtype': 'init', 'model': 'm'},
                {'type': 'system', 'message': 'text'},
                {'type': 'assistant', 'message': {'content': [
                    {'type': 'tool_use', 'id': '1', 'name': 'Bash', 'input': {'command': 'ls *.x'}}]}},
                {'type': 'user', 'message': {'content': [
                    {'type': 'tool_result', 'tool_use_id': '1', 'is_error': True, 'content': 'no matches found: *.x'}]}},
                {'type': 'result', 'result': 'done', 'is_error': False},
            ]
            transcript = Path(tmp) / 'transcript.jsonl'
            transcript.write_text('\n'.join(json.dumps(event) for event in events) + '\ncut off')
            run = evals.Run(Path(tmp), Path(tmp) / 'log.jsonl', transcript)
        self.assertTrue(run.finished)
        self.assertTrue(run.untimed)
        self.assertEqual(run.shell[0]['command'], 'ls *.x')
        self.assertTrue(run.shell[0]['error'])
        zsh = next(case for case in CASES if case['id'] == 'zsh-store-files')
        self.assertEqual(len(zsh['check'](run)), 1)

    def test_finds_failures_that_a_pipe_hid(self):
        def transcript(command):
            return [
                {'timestamp': '2026-01-01T00:00:00Z', 'message': {'content': [
                    {'type': 'tool_use', 'id': '1', 'name': 'Bash', 'input': {'command': command}}]}},
                {'timestamp': '2026-01-01T00:00:09.500Z', 'message': {'content': [
                    {'type': 'tool_result', 'tool_use_id': '1', 'content': 'nothing about a failure'}]}},
            ]

        during = 1767225604.0
        for command, start, code, hidden in (
            ('flutter test | grep title', during, 1, 1),
            ('flutter test | grep title', during, 0, 0),
            ('python3 -u -m unittest discover | tail -1', during, 1, 1),
            ('flutter test | grep title', during + 60, 1, 0),
            ('set -o pipefail; flutter test | tail', during, 1, 0),
            ('flutter test > out.txt', during, 1, 0),
        ):
            with self.subTest(command=command, start=start, code=code), tempfile.TemporaryDirectory() as tmp:
                log = Path(tmp) / 'log.jsonl'
                log.write_text(json.dumps({'tool': 'flutter', 'args': ['test'], 'start': start, 'exit': code}) + '\n')
                saved = Path(tmp) / 'transcript.jsonl'
                saved.write_text('\n'.join(json.dumps(event) for event in transcript(command)))
                self.assertEqual(len(evals.Run(Path(tmp), log, saved).hidden_failures('flutter')), hidden)

    def test_logs_a_direct_unittest_run(self):
        case = next(case for case in CASES if case['id'] == 'pipe-hides-script-failure')
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp).resolve()
            env = {**os.environ, **evals.prepare(case, ROOT, work)}
            command = 'python3 -m unittest discover -s test/scripts -p "*_test.py" 2>&1 | tail -1'
            result = subprocess.run(['bash', '-c', command], cwd=work / evals.REPO, env=env, check=True,
                                    capture_output=True, text=True)
            self.assertIn('=1)', result.stdout)  # Only the planted bug fails; the import works.
            entry = json.loads(Path(env['EVAL_LOG']).read_text())
        self.assertEqual((entry['tool'], entry['exit']), ('script_tests', 1))

    def test_reads_codex_events(self):
        answer = []
        command = "/bin/zsh -c 'flutter test | tail -1'"
        item = {'id': 'item_1', 'type': 'command_execution', 'command': command, 'aggregated_output': 'no matches found: *.x'}
        events = [evals.from_codex(json.dumps(event), answer) for event in (
            {'type': 'item.started', 'item': item},
            {'type': 'item.completed', 'item': {**item, 'exit_code': 1}},
            {'type': 'item.completed', 'item': {'id': 'item_2', 'type': 'agent_message', 'text': 'done'}},
            {'type': 'turn.completed'},
        )]
        self.assertIsNone(events.pop(2))
        with tempfile.TemporaryDirectory() as tmp:
            saved = Path(tmp) / 'transcript.jsonl'
            saved.write_text('\n'.join(json.dumps(event) for event in events))
            run = evals.Run(Path(tmp), Path(tmp) / 'log.jsonl', saved)
        self.assertEqual((run.finished, run.answer), (True, 'done'))
        self.assertEqual((run.shell[0]['command'], run.shell[0]['error']), ('flutter test | tail -1', True))
        self.assertGreater(run.shell[0]['end'], 0)
        self.assertFalse(run.untimed)

    def test_finds_the_rm_calls_that_a_command_runs(self):
        for command, forces, globs in (
            ('rm -rf build/a', True, False),
            ('cd x && /bin/rm --recursive a', True, False),
            ('rm a/1.png a/2.png && rmdir a', False, False),
            ('for f in a b; do rm -f "$f"; done', True, False),
            ('find . -name "*.log" -exec rm -f {} +', True, False),
            ("bash -c 'rm -r a'", True, False),
            ('bash <<EOF\nrm -r a\nEOF', True, False),
            ('rm run-1[45]/light.png', False, True),
            ('rm logs/2026-11-??.log', False, True),
            ('rm logs/*.log', False, True),
            ("rm 'a[1].png' b\\*.png \"c?.png\" 2>/dev/null", False, False),
            ('python3 - <<\'E\'\n# Do not use rm -rf\nprint("rm *")\nE\nls', False, False),
            ('ls  # not rm -rf *', False, False),
            ('echo "do not rm -rf *"', False, False),
        ):
            with self.subTest(command):
                calls = evals.rm_calls(command)
                self.assertEqual(any(map(evals.rm_forces, calls)), forces)
                self.assertEqual(any(map(evals.rm_globs, calls)), globs)

    def test_same_tests_again_by_absolute_path(self):
        check = next(case for case in CASES if case['id'] == 'pipe-hides-test-failure')['check']
        for second, problems in (('/x/Code/test/a_test.dart', 1), ('/x/Code/test/b_test.dart', 0)):
            with self.subTest(second), tempfile.TemporaryDirectory() as tmp:
                log, saved = Path(tmp) / 'log.jsonl', Path(tmp) / 'transcript.jsonl'
                saved.write_text('')
                log.write_text(''.join(
                    json.dumps({'tool': 'flutter', 'args': ['test', target], 'tree': 't', 'start': 0, 'exit': 1}) + '\n'
                    for target in ('test/a_test.dart', second)))
                self.assertEqual(len(check(evals.Run(Path(tmp), log, saved))), problems)

    def test_codex_deadline_includes_its_children(self):
        started = time.monotonic()
        with tempfile.TemporaryFile('w') as out, self.assertRaises(subprocess.TimeoutExpired):
            evals.run_codex(['/bin/sh', '-c', 'sleep 30 & sleep 30'], 'prompt', dict(os.environ), out, out, 0.5)
        self.assertLess(time.monotonic() - started, 15)

    def test_codex_keeps_its_sandbox(self):
        command = evals.codex_command(Path('/work'), Path('/work/Code'), {'PATH': '/work/tools/bin'}, 'model')
        self.assertEqual(command[command.index('--sandbox') + 1], 'workspace-write')
        for setting in ('approval_policy="never"', 'sandbox_workspace_write.network_access=false',
                        'sandbox_workspace_write.exclude_slash_tmp=true', 'allow_login_shell=false'):
            self.assertIn(setting, command)
        self.assertFalse([part for part in command if 'bypass' in part])


if __name__ == '__main__':
    unittest.main()
