"""Checks that the cases in evals/agent can be set up, without running an agent."""

from __future__ import annotations

import collections
import json
import os
from pathlib import Path
import sys
import tempfile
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
        self.assertEqual(run.shell[0]['command'], 'ls *.x')
        self.assertTrue(run.shell[0]['error'])
        zsh = next(case for case in CASES if case['id'] == 'zsh-store-files')
        self.assertEqual(len(zsh['check'](run)), 1)


if __name__ == '__main__':
    unittest.main()
