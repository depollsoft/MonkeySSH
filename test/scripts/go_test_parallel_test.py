"""Tests for how scripts/go_test_parallel.py splits the suite and reports it."""

from pathlib import Path
import sys
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import go_test_parallel as runner  # noqa: E402


class GoTestParallelTest(unittest.TestCase):
    def test_batches_hold_every_listed_test_exactly_once(self):
        names = runner.parse_names('TestA\r\nTestB\nExampleC\nFuzzD\nTestA\nok  \texample.com\t0.1s\n')
        self.assertEqual(names, ['TestA', 'TestB', 'ExampleC', 'FuzzD'])
        for count in (1, 3, 9):
            batches = runner.batches(names, count)
            self.assertTrue(all(batches))
            self.assertLessEqual(len(batches), count)
            self.assertEqual([name for batch in batches for name in batch], names)

    def test_adds_batches_rather_than_exceed_a_command_line(self):
        names = [f'Test{"x" * 90}{i}' for i in range(2000)]
        batches = runner.batches(names, 2)
        self.assertGreater(len(batches), 2)
        self.assertTrue(all(len('|'.join(batch)) < runner._MAX_PATTERN for batch in batches))
        self.assertEqual(sum(map(len, batches)), len(names))

    def test_failure_output_follows_interleaved_parallel_tests(self):
        output = (
            '=== RUN   TestGood\n=== PAUSE TestGood\n'
            '=== RUN   TestBad\n=== PAUSE TestBad\n'
            '=== CONT  TestGood\n    a_test.go:1: good detail\n'
            '=== CONT  TestBad\n    a_test.go:2: bad detail\n'
            '=== NAME  TestGood\n    a_test.go:3: more good\n'
            '--- PASS: TestGood (0.10s)\n--- FAIL: TestBad (0.20s)\n'
        )
        kept = runner.failure_output(output)
        self.assertIn('bad detail', kept)
        self.assertIn('--- FAIL: TestBad', kept)
        self.assertNotIn('good', kept)

    def test_failure_output_keeps_a_panic_and_the_test_it_stopped(self):
        output = (
            '=== RUN   TestGood\n--- PASS: TestGood (0.00s)\n'
            '=== RUN   TestStopped\n    a_test.go:9: about to stop\n'
            'panic: test timed out after 8m0s\n\ngoroutine 1 [running]:\n'
        )
        kept = runner.failure_output(output)
        self.assertIn('about to stop', kept)
        self.assertIn('goroutine 1 [running]', kept)
        self.assertEqual(kept.count('panic: '), 1)

    def test_a_test_that_exits_the_process_fails_as_under_go_test(self):
        with mock.patch.object(runner.subprocess, 'run') as run:
            runner.run_shard(Path('monkeymux.test'), '^(TestA|TestB)$/child', 1, '8m')
        self.assertIn('-test.paniconexit0', run.call_args.args[0])


if __name__ == '__main__':
    unittest.main()
