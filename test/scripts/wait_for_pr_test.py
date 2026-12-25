import importlib.util
from pathlib import Path
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts' / 'wait_for_pr.py'
spec = importlib.util.spec_from_file_location('wait_for_pr', SCRIPT)
wait_for_pr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wait_for_pr)

OK, BAD = wait_for_pr.OK, wait_for_pr.BAD
PENDING, IDLE = wait_for_pr.PENDING, wait_for_pr.IDLE
LATER = wait_for_pr.SETTLE_SECONDS + 1


def job(name, conclusion=None, run=1, workflow='CI', started=None, check=7):
    return {
        'name': name, 'conclusion': conclusion, 'databaseId': str(check),
        'status': 'COMPLETED' if conclusion else 'IN_PROGRESS',
        'startedAt': f'2026-01-01T00:{started or run:02}:30Z',
        'checkSuite': {'workflowRun': {
            'id': f'run{run}', 'createdAt': f'2026-01-01T00:{run:02}:00Z',
            'workflow': {'name': workflow}}},
    }


def labeled(minute):
    return {
        'labels': {'nodes': [{'name': 'ready-for-ci'}]},
        'timelineItems': {'nodes': [
            {'createdAt': f'2026-01-01T00:{minute:02}:00Z', 'label': {'name': 'ready-for-ci'}},
            {'createdAt': '2026-01-01T00:59:00Z', 'label': {'name': 'bug'}}]},
    }


def pull(**changes):
    return {
        'state': 'OPEN', 'mergeable': 'MERGEABLE', 'isInMergeQueue': False,
        'autoMergeRequest': None, 'labels': {'nodes': []}, 'mergeQueueEntry': None,
        'timelineItems': {'nodes': []}, **changes,
    }


def step(pr, checks=(), queue=(), merged=False, now=0.0, queue_oid=None):
    waiter = wait_for_pr.Waiter(merged, 0.0)
    waiter.queue_oid = queue_oid
    return waiter.step(pr, list(checks), list(queue), now)


PASSED = [job('Detect Changes', 'SUCCESS'), job('Tests', 'SUCCESS'), job('CI', 'SUCCESS')]
RUNNING = [job('Detect Changes', 'SUCCESS'), job('Tests')]


class CiTest(unittest.TestCase):
    def test_does_not_wait_for_preview_builds(self):
        preview = job('Build iOS', run=9, workflow='Preview iOS')
        self.assertEqual(step(pull(), [*PASSED, preview])[0], OK)

    def test_preview_failure_is_not_a_ci_failure(self):
        preview = job('Build iOS', 'FAILURE', run=9, workflow='Preview iOS')
        self.assertEqual(step(pull(), [*RUNNING, preview])[0], PENDING)

    def test_fails_as_soon_as_one_job_has_failed(self):
        verdict, _, failed = step(pull(), [*RUNNING, job('Go', 'FAILURE')])
        self.assertEqual((verdict, [j['name'] for j in failed]), (BAD, ['Go']))

    def test_names_the_cause_and_not_the_gate(self):
        checks = [job('Tests', 'TIMED_OUT'), job('CI', 'FAILURE')]
        self.assertEqual([j['name'] for j in step(pull(), checks)[2]], ['Tests'])

    def test_cancelled_gate_is_not_a_pass(self):
        self.assertEqual(step(pull(), [job('CI', 'CANCELLED')])[0], BAD)

    def test_uses_the_newest_run(self):
        old = [job('Detect Changes', 'SUCCESS'), job('CI', 'FAILURE')]
        new = [job('Detect Changes', 'SUCCESS', run=2), job('Tests', run=2)]
        self.assertEqual(step(pull(), [*old, *new])[0], PENDING)

    def test_ignores_runs_started_by_another_label(self):
        other = [job('Detect Changes', 'SKIPPED', run=2), job('CI', 'FAILURE', run=2)]
        self.assertEqual(step(pull(), [*RUNNING, *other])[0], PENDING)
        self.assertEqual(step(pull(), [*PASSED, *other])[0], OK)

    def test_an_older_run_that_runs_again_is_the_current_one(self):
        newer = [job('Detect Changes', 'SUCCESS', run=2), job('CI', 'SUCCESS', run=2)]
        again = [job('Detect Changes', 'SUCCESS'), job('Tests', started=5, check=9)]
        self.assertEqual(step(pull(), [*again, *newer])[0], PENDING)
        queued = {**job('Tests', check=9), 'status': 'QUEUED', 'startedAt': None}
        self.assertEqual(step(pull(), [again[0], queued, *newer])[0], PENDING)

    def test_a_newer_run_cancelled_before_it_started_is_not_a_pass(self):
        cancelled = [{**job(name, 'CANCELLED', run=2), 'startedAt': None} for name in ('Detect Changes', 'CI')]
        self.assertEqual(step(pull(), [*PASSED, *cancelled])[0], BAD)

    def test_taking_the_label_off_is_not_part_of_the_verdict(self):
        for result in (None, 'TIMED_OUT', 'SUCCESS'):
            clear = job('Clear ready-for-ci label', result, started=9)
            self.assertEqual(step(pull(), [*PASSED, clear])[0], OK)
            self.assertEqual(step(pull(), [*RUNNING, clear])[0], PENDING)

    def test_a_run_that_starts_again_waits_for_its_new_results(self):
        for result in ('SUCCESS', 'FAILURE'):
            before = [job('Detect Changes', 'SUCCESS'), job('Go', result, started=2), job('CI', result, started=3)]
            changes = job('Detect Changes', started=5, check=9)
            self.assertEqual(step(pull(), [*before, changes])[0], PENDING)
            changes = job('Detect Changes', 'SUCCESS', started=5, check=9)
            self.assertEqual(step(pull(), [*before, changes])[0], PENDING)
            self.assertEqual(step(pull(), [*before, changes, job('Go', started=6, check=10)])[0], PENDING)
            again = [changes, job('Go', 'SUCCESS', started=6, check=10)]
            self.assertEqual(step(pull(), [*before, *again])[0], PENDING)
            self.assertEqual(step(pull(), [*before, *again, job('CI', 'SUCCESS', started=7, check=11)])[0], OK)

    def test_a_job_that_ran_again_replaces_its_failure(self):
        checks = [job('Tests', 'SUCCESS', started=5, check=9), job('Tests', 'FAILURE'),
                  job('CI', 'SUCCESS', started=6, check=10), job('CI', 'FAILURE')]
        self.assertEqual(step(pull(), checks)[0], OK)

    def test_fresh_label_hides_the_previous_result(self):
        self.assertEqual(step(pull(**labeled(3)), PASSED)[0], PENDING)
        self.assertEqual(step(pull(**labeled(3)))[0], PENDING)

    def test_label_that_was_never_removed_does_not_hide_its_run(self):
        self.assertEqual(step(pull(**labeled(0)), PASSED, now=LATER)[0], OK)
        self.assertEqual(step(pull(**labeled(0)), RUNNING, now=LATER)[0], PENDING)

    def test_gives_up_when_no_run_appears(self):
        self.assertEqual(step(pull())[0], PENDING)
        self.assertEqual(step(pull(), now=LATER)[0], IDLE)

    def test_conflict_and_closed_end_the_wait(self):
        self.assertEqual(step(pull(mergeable='CONFLICTING'), RUNNING)[0], BAD)
        self.assertEqual(step(pull(state='CLOSED'), RUNNING)[0], BAD)


class MergeTest(unittest.TestCase):
    queued = pull(isInMergeQueue=True, mergeQueueEntry={'position': 1, 'headCommit': None})

    def test_waits_through_the_queue(self):
        self.assertEqual(step(self.queued, PASSED, RUNNING, merged=True)[0], PENDING)
        self.assertEqual(step(self.queued, PASSED, PASSED, merged=True)[0], PENDING)
        self.assertEqual(step(pull(state='MERGED'), merged=True)[0], OK)

    def test_queue_failure_ends_the_wait_at_once(self):
        queue = [*RUNNING, job('Build', 'FAILURE')]
        self.assertEqual(step(self.queued, PASSED, queue, merged=True)[0], BAD)

    def test_leaving_the_queue_gets_time_to_become_a_merge(self):
        left = dict(checks=PASSED, merged=True, queue_oid='abc')
        self.assertEqual(step(pull(), **left)[0], PENDING)
        self.assertEqual(step(pull(), **left, now=LATER)[0], BAD)

    def test_leaving_the_queue_is_reported_while_other_ci_runs(self):
        left = dict(checks=RUNNING, merged=True, queue_oid='abc')
        self.assertEqual(step(pull(), **left)[0], PENDING)
        self.assertEqual(step(pull(), **left, now=LATER)[0], BAD)

    def test_unqueued_pull_request_is_reported(self):
        self.assertEqual(step(pull(), PASSED, merged=True, now=LATER)[0], IDLE)
        auto = pull(autoMergeRequest={'enabledAt': 'now'})
        self.assertEqual(step(auto, PASSED, merged=True, now=LATER)[0], PENDING)


class LogTest(unittest.TestCase):
    def test_log_with_colours_is_requested_again(self):
        def fake_gh(*args):
            if '--allow-escape-sequences' not in args:
                raise wait_for_pr.GhError('pass --allow-escape-sequences to output it anyway')
            return 'the log'

        with mock.patch.object(wait_for_pr, 'gh', fake_gh):
            self.assertEqual(wait_for_pr.job_log('owner/name', 7), 'the log')

    def test_other_log_errors_are_reported(self):
        with mock.patch.object(wait_for_pr, 'gh', side_effect=wait_for_pr.GhError('gone')):
            with self.assertRaises(wait_for_pr.GhError):
                wait_for_pr.job_log('owner/name', 7)

    def test_excerpt_shows_failed_tests_and_not_passed_ones(self):
        log = '\n'.join([
            '##[group]❌ a: breaks', 'Expected: 1', '#0  main (a.dart:1:2)', '##[endgroup]',
            *['✅ b: works'] * 90, *['noise'] * 60, '##[error]1 failed'])
        excerpt = wait_for_pr.log_excerpt(log, 2).splitlines()
        self.assertEqual(excerpt[:3], ['❌ a: breaks', 'Expected: 1', 'noise'])
        self.assertEqual(excerpt[-1], '##[error]1 failed')
        self.assertLess(len(excerpt), 15)

    def test_excerpt_holds_nothing_a_terminal_acts_on(self):
        for sequence in ('\x1b]52;c;ZXZpbA==\x07', '\x1b]0;title\x1b\\', '\x1b[2J', '\x1b[1;31m', '\x1bPq\x1b\\',
                         '\x9b2J', '\x08', '\x07', '\x1bc', '\x1b]52;c;never ended'):
            shown = wait_for_pr.log_excerpt(f'a\tb {sequence}\n##[error]{sequence}')
            with self.subTest(repr(sequence)):
                self.assertNotRegex(shown, '[\x00-\x08\x0b-\x1f\x7f-\x9f]')
                self.assertNotIn('ZXZpbA', shown)
                self.assertIn('a\tb', shown)

    def test_excerpt_ends_at_the_last_error(self):
        lines = [f'line {i}' for i in range(9)] + ['##[error]early', 'line 9', '##[error]exit code 1', 'cleanup']
        log = '\n'.join(f'2026-01-01T00:00:00.0000000Z {line}' for line in lines)
        self.assertEqual(wait_for_pr.log_excerpt(log, 3), '##[error]early\nline 9\n##[error]exit code 1')


if __name__ == '__main__':
    unittest.main()
