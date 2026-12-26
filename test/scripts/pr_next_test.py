"""Tests for the order of steps in scripts/pr_next.py."""

from __future__ import annotations

from datetime import datetime, timezone
import io
import json
from pathlib import Path
import sys
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import pr_next  # noqa: E402

HEAD = 'a' * 40
OLD = 'b' * 40


def check(name: str, status: str = 'COMPLETED', conclusion: 'str | None' = 'SUCCESS', flow: str = 'CI', run: int = 1,
          hour: int = 0) -> dict:
    """A job of a run that was created at hour [run]. A rerun starts its jobs at a later [hour]."""
    return {'name': name, 'status': status, 'conclusion': conclusion, 'startedAt': f'2026-01-02T0{hour or run}:01:00Z',
            'detailsUrl': f'https://ci/{run}/{name}', 'checkSuite': {'workflowRun': {
                'databaseId': run, 'createdAt': f'2026-01-02T0{run}:00:00Z', 'workflow': {'name': flow}}}}


def passed(run: int = 1) -> list:
    return [check('Tests', run=run), check('CI', run=run)]


def event(kind: str, hour: int, **extra) -> dict:
    return {'__typename': f'{kind}Event', 'createdAt': f'2026-01-02T0{hour}:30:00Z', **extra}


def labelled(hour: int) -> dict:
    return event('Labeled', hour, label={'name': 'ready-for-ci'})


def removed(hour: int, head: str = HEAD, reason: str = 'FAILED_CHECKS') -> dict:
    return event('RemovedFromMergeQueue', hour, reason=reason, beforeCommit={'parents': {'nodes': [{'oid': head}]}})


READY = {'nodes': [{'name': 'ready-for-ci'}]}
NO_MORE = {'hasNextPage': False, 'endCursor': None}


def pull(reviewed: 'str | None' = HEAD, threads: int = 0, checks: 'list | None' = None, events: tuple = (), **extra) -> dict:
    reviews = [{'author': {'login': pr_next.COPILOT}, 'state': 'COMMENTED', 'commit': {'oid': reviewed}}] if reviewed else []
    return {
        'title': 'A change', 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'mergeable': 'MERGEABLE',
        'autoMergeRequest': None, 'mergeQueueEntry': None, 'labels': {'nodes': []}, 'reviews': {'nodes': reviews},
        'reviewThreads': {'nodes': [
            {'id': f'PRRT_{i}', 'isResolved': False, 'path': 'a.dart', 'line': 3,
             'comments': {'nodes': [{'author': None, 'body': 'Please look.'}]}} for i in range(threads)
        ]},
        'commits': {'nodes': [{'commit': {}}]}, 'checks': checks or [],
        'timelineItems': {'nodes': list(events)},
        **extra,
    }


class AssessTest(unittest.TestCase):
    def assert_next(self, pr: dict, waiting: bool, text: str, queue_run: dict | None = None, minute: int = 31) -> pr_next.Status:
        status = pr_next.assess(pr, 7, queue_run, datetime(2026, 1, 2, 1, minute, tzinfo=timezone.utc))
        self.assertEqual(status.waiting, waiting, status.next)
        self.assertIn(text, status.next)
        return status

    def test_does_not_ask_for_ci_before_the_head_is_reviewed(self):
        for reviewed in (None, OLD):
            status = self.assert_next(pull(reviewed), True, 'Wait for Copilot')
            self.assertNotIn('--add-label', status.next)

    def test_open_threads_come_before_ci_and_are_shown(self):
        status = self.assert_next(pull(threads=2), False, 'open thread')
        self.assertIn('PRRT_1', '\n'.join(status.facts))
        self.assertIn('Please look.', '\n'.join(status.facts))

    def test_asks_for_ci_on_a_reviewed_head(self):
        self.assert_next(pull(), False, 'gh pr edit 7 --add-label ready-for-ci')

    def test_a_run_for_another_label_is_no_verdict(self):
        other = [check('Tests', conclusion='SKIPPED', run=2), check('CI', conclusion='FAILURE', run=2)]
        self.assert_next(pull(checks=other), False, '--add-label ready-for-ci')
        self.assert_next(pull(checks=[*passed(1), *other]), False, 'CI passed')

    def test_only_the_newest_run_counts(self):
        failed = [check('Go Tests', conclusion='FAILURE', run=2), check('CI', conclusion='FAILURE', run=2)]
        self.assert_next(pull(checks=[*passed(1), *failed]), False, 'https://ci/2/Go Tests')
        self.assert_next(pull(checks=[*passed(1), check('Go Tests', 'QUEUED', None, run=2)]), True, 'CI is running')

    def test_a_rerun_of_an_older_run_counts_as_the_newest(self):
        rerun = [check('Go Tests', conclusion='FAILURE', run=1, hour=3), check('CI', conclusion='FAILURE', run=1, hour=3)]
        self.assert_next(pull(checks=[*rerun, *passed(2)]), False, 'https://ci/1/Go Tests')
        self.assert_next(pull(checks=[check('Go Tests', 'QUEUED', None, run=1), *passed(2)]), True, 'CI is running')

    def test_waits_for_a_job_that_is_run_again(self):
        self.assert_next(pull(checks=[check('Tests', 'IN_PROGRESS', None), check('CI')]), True, 'CI is running')
        label = check('Clear ready-for-ci label', 'QUEUED', None)
        self.assert_next(pull(checks=[*passed(), label]), False, 'CI passed')

    def test_reports_a_gate_that_fails_by_itself(self):
        checks = [check('Tests'), check('CI', conclusion='TIMED_OUT')]
        self.assert_next(pull(checks=checks), False, 'https://ci/1/CI')

    def test_open_threads_are_reported_even_in_the_queue(self):
        queued = {'state': 'AWAITING_CHECKS', 'position': 1}
        self.assert_next(pull(threads=1, mergeQueueEntry=queued), False, 'open thread')

    def test_cancelled_run_with_label_still_present_needs_remove_then_add(self):
        checks = [check('Tests', conclusion='CANCELLED'), check('CI', conclusion='SKIPPED')]
        status = self.assert_next(pull(checks=checks, labels=READY), False, '--remove-label')
        self.assertLess(status.next.index('--remove-label'), status.next.index('--add-label'))

    def test_a_cancelled_run_has_to_be_asked_for_again(self):
        checks = [check('Tests', conclusion='CANCELLED'), check('CI', conclusion='SKIPPED')]
        self.assert_next(pull(checks=checks), False, '--add-label ready-for-ci')

    def test_reports_failed_checks_with_their_link(self):
        checks = [check('CI', conclusion='FAILURE'), check('Go Tests', conclusion='FAILURE')]
        self.assertNotIn('https://ci/1/CI', self.assert_next(pull(checks=checks), False, 'https://ci/1/Go Tests').next)

    def test_reports_a_failed_job_while_others_still_run(self):
        checks = [check('Go Tests', conclusion='FAILURE'), check('Flutter Tests', 'IN_PROGRESS', None)]
        self.assert_next(pull(checks=checks), False, 'https://ci/1/Go Tests')

    def test_previews_neither_hold_up_nor_fail_ci(self):
        for preview in (check('iOS Preview', 'IN_PROGRESS', None, 'PR Preview iOS', 2),
                        check('Android Preview', conclusion='FAILURE', flow='PR Preview', run=2)):
            self.assert_next(pull(checks=[*passed(), preview]), False, 'CI passed')

    def test_waits_for_the_run_that_the_label_starts(self):
        self.assert_next(pull(labels=READY, events=[labelled(1)]), True, 'should start in a moment')
        failed = [check('Tests', conclusion='FAILURE')]
        self.assert_next(pull(checks=failed, labels=READY, events=[labelled(1)]), True, 'should start in a moment')

    def test_late_gate_of_a_previous_attempt_does_not_answer_a_new_label(self):
        gate = dict(check('CI', conclusion='FAILURE'), startedAt='2026-01-02T01:31:00Z')
        jobs = [check('Detect Changes'), check('Tests', conclusion='FAILURE'), gate]
        pr = pull(checks=jobs, labels=READY, events=[labelled(1)])
        self.assert_next(pr, True, 'should start in a moment')

    def test_skipped_gate_with_no_start_time_ends_a_cancelled_run(self):
        jobs = [check('Detect Changes'), check('Tests', conclusion='CANCELLED'),
                dict(check('CI', conclusion='SKIPPED'), startedAt=None)]
        self.assert_next(pull(checks=jobs), False, '--add-label ready-for-ci')

    def test_stuck_label_must_also_wait_for_the_new_head_review(self):
        status = self.assert_next(pull(OLD, labels=READY, events=[labelled(1)]), True, 'Wait for Copilot', minute=36)
        self.assertNotIn('--add-label', status.next)

    def test_cleanup_of_new_run_does_not_reuse_old_verdict_after_label_disappears(self):
        cleanup = check('Clear ready-for-ci label', run=2)
        cleanup['checkSuite']['workflowRun']['createdAt'] = '2026-01-02T01:30:01Z'
        for outcome in ('SUCCESS', 'FAILURE'):
            old = [check('Tests', conclusion=outcome), check('CI', conclusion=outcome)]
            pr = pull(checks=[*old, cleanup], events=[labelled(1)])
            self.assert_next(pr, True, 'should start in a moment', minute=31)
            self.assert_next(pr, False, '--add-label', minute=36)
        self.assert_next(pull(checks=[cleanup, *passed(2)]), False, 'CI passed')

    def test_says_when_the_label_did_not_start_ci(self):
        self.assert_next(pull(labels=READY, events=[labelled(1)]), True, 'should start in a moment', minute=34)
        self.assert_next(pull(labels=READY, events=[labelled(1)]), False, '--remove-label ready-for-ci', minute=36)

    def test_a_label_that_ci_failed_to_take_off_holds_nothing_up(self):
        self.assert_next(pull(checks=passed(2), labels=READY, events=[labelled(1)]), False, 'CI passed')
        rerun = [check('Tests', run=1, hour=3), check('CI', run=1, hour=3)]
        self.assert_next(pull(checks=rerun, labels=READY, events=[labelled(2)]), False, 'CI passed')

    def test_does_not_offer_the_merge_before_the_review(self):
        self.assert_next(pull(OLD, checks=passed()), True, 'Wait for Copilot')

    def test_waits_for_ci_and_then_offers_the_merge(self):
        self.assert_next(pull(checks=[check('Tests'), check('CI', 'IN_PROGRESS', None)]), True, 'CI is running')
        self.assert_next(pull(checks=passed()), False, 'gh pr merge 7 --merge --auto')

    def test_waits_in_the_queue_and_notices_a_drop(self):
        queued = {'mergeQueueEntry': {'state': 'AWAITING_CHECKS', 'position': 1}}
        self.assert_next(pull(checks=passed(), **queued), True, 'in the merge queue')
        run = {'url': 'https://ci/run/9', 'databaseId': 9}
        status = self.assert_next(pull(checks=passed(), events=[removed(3)]), False, 'queue it again', run)
        self.assertIn('gh run view 9 --log-failed', '\n'.join(status.facts))

    def test_a_drop_of_an_earlier_head_says_nothing_about_this_one(self):
        self.assert_next(pull(checks=passed(), events=[removed(3, OLD)]), False, 'CI passed')
        self.assert_next(pull(checks=passed(), events=[event('RemovedFromMergeQueue', 3, beforeCommit=None)]), False, 'CI passed')

    def test_says_when_it_merged_or_conflicts(self):
        self.assert_next(pull(state='MERGED'), False, 'Merged')
        self.assert_next(pull(mergeable='CONFLICTING'), False, 'conflicts with main')
        self.assert_next(pull(isDraft=True), False, 'gh pr ready 7')


    def test_rerun_replaces_stale_gate_and_retried_job(self):
        old = dict(check('Tests', conclusion='FAILURE'), databaseId=1)
        failed_gate = dict(check('CI', conclusion='FAILURE'), databaseId=2)
        fresh = dict(check('Tests', 'IN_PROGRESS', None, hour=2), databaseId=3)
        self.assert_next(pull(checks=[fresh, old, failed_gate]), True, 'CI is running')
        fresh.update(status='COMPLETED', conclusion='SUCCESS')
        self.assert_next(pull(checks=[fresh, old, failed_gate]), True, 'CI is running')
        gate = dict(check('CI', hour=3), databaseId=4)
        self.assertEqual(self.assert_next(pull(checks=[fresh, old, failed_gate, gate]), False, 'CI passed').code, 0)

    def test_queued_detect_changes_supersedes_old_failure_without_a_start_time(self):
        fresh = dict(check('Detect Changes', 'QUEUED', None), startedAt=None, databaseId=4)
        checks = [check('Detect Changes'), check('Tests', conclusion='FAILURE'),
                  check('CI', conclusion='FAILURE'), fresh]
        self.assert_next(pull(checks=checks), True, 'CI is running')

    def test_label_cleanup_does_not_fail_ci(self):
        label = check('Clear ready-for-ci label', conclusion='FAILURE')
        self.assert_next(pull(checks=[*passed(), label]), False, 'CI passed')

    def test_failed_queue_job_stops_the_wait_before_removal(self):
        failed = dict(check('Tests', conclusion='FAILURE'), databaseId=91)
        pr = pull(checks=passed(), mergeQueueEntry={'state': 'AWAITING_CHECKS', 'position': 1}, queue=[failed])
        status = self.assert_next(pr, False, 'queue run failed')
        self.assertEqual(status.code, 1)
        self.assertEqual(status.failed_jobs, [failed])

    def test_exit_codes(self):
        for pr, code in ((pull(), 3), (pull(state='CLOSED'), 1), (pull(state='MERGED'), 0),
                         (pull(mergeable='CONFLICTING'), 1), (pull(checks=passed(), events=[removed(3)]), 1)):
            self.assertEqual(pr_next.assess(pr, 7).code, code)

    def test_log_excerpt_keeps_failed_tests_and_strips_control_sequences(self):
        output = pr_next.log_excerpt('\x1b[31m--- FAIL: example\x1b[0m\n\x1b]0;title\x07details')
        self.assertEqual(output, '--- FAIL: example\ndetails')


class FetchTest(unittest.TestCase):
    def look(self, pages: list, runs: tuple = ()) -> pr_next.Status:
        answers = iter(pages)

        def gh(*args: str) -> str:
            if args[0] == 'repo':
                return '{"nameWithOwner": "o/r"}'
            if args[0] == 'run':
                return json.dumps(runs)
            self.asked.append(args)
            return json.dumps({'data': {'repository': {'pullRequest': next(answers)}}})

        self.asked: list = []
        with mock.patch.object(pr_next, 'gh', gh):
            return pr_next.look(7)

    def page(self, threads: list, checks: list, after: 'dict | None' = None, **extra) -> dict:
        page = pull(**extra)
        del page['checks']
        page['reviewThreads'] = {'nodes': threads, 'pageInfo': after or NO_MORE}
        page['commits']['nodes'][0]['commit']['statusCheckRollup'] = {'contexts': {'nodes': checks, 'pageInfo': NO_MORE}}
        return page

    def test_rerun_can_reuse_detect_changes_from_before_the_label(self):
        checks = [check('Detect Changes'), check('Tests', hour=3), check('CI', hour=3)]
        pr = pull(checks=checks, labels=READY, events=[labelled(2)])
        for job in checks:
            job['checkSuite']['workflowRun']['runAttempt'] = 2
        status = self.retry_status(pr, 'completed', 'success')
        self.assertEqual(status.code, 0)

    def retry_status(self, pr, state, conclusion):
        retry = json.dumps({'run_started_at': '2026-01-02T03:00:00Z', 'status': state,
                            'conclusion': conclusion, 'html_url': 'https://ci/1'})
        job = dict(id=11, name='Test A', run_attempt=2, status=state, conclusion=conclusion, html_url='https://ci/1/a')
        pages = json.dumps([{'jobs': [job]}])
        with mock.patch.object(pr_next, 'fetch', return_value=pr), mock.patch.object(pr_next, 'gh', side_effect=[retry, pages]):
            return pr_next.look(7)

    def test_retried_job_supersedes_the_old_failure_of_a_second_job(self):
        jobs = [check('Test A', 'IN_PROGRESS', None), check('Test B', conclusion='FAILURE'),
                check('CI', conclusion='FAILURE')]
        for job in jobs:
            job['checkSuite']['workflowRun']['runAttempt'] = 2
        for queued in (False, True):
            pr = (pull(mergeQueueEntry={'position': 1, 'state': 'AWAITING_CHECKS'}, queue=jobs)
                  if queued else pull(checks=jobs))
            self.assertTrue(self.retry_status(pr, 'in_progress', None).waiting)
            self.assertEqual(self.retry_status(pr, 'completed', 'failure').code, 1)

    def test_cancelled_before_start_cannot_reuse_a_successful_gate(self):
        jobs = [dict(check('Tests', conclusion='CANCELLED'), startedAt=None), check('CI')]
        self.assertIn('--add-label', pr_next.assess(pull(checks=jobs), 7).next)

    def test_newer_human_reviews_cannot_displace_the_copilot_review(self):
        status = self.look([self.page([], [])])
        self.assertIn('--add-label', status.next)
        self.assertIn('author: "copilot-pull-request-reviewer[bot]"', self.asked[0][3])

    def test_reads_every_page_of_threads(self):
        thread = pull(threads=1)['reviewThreads']['nodes'][0]
        first = self.page([{**thread, 'isResolved': True}] * 100, passed(), {'hasNextPage': True, 'endCursor': 'abc'})
        self.assertIn('open thread', self.look([first, self.page([thread], [])]).next)
        self.assertIn('threads=abc', self.asked[1])

    def test_names_the_queue_run_of_this_attempt(self):
        def run(number: int, hour: int) -> dict:
            return {'databaseId': number, 'headBranch': 'gh-readonly-queue/main/pr-7-abc', 'conclusion': 'failure',
                    'url': f'https://ci/{number}', 'createdAt': f'2026-01-02T0{hour}:45:00Z'}

        page = self.page([], passed(), events=[
            event('AddedToMergeQueue', 1), removed(2), event('AddedToMergeQueue', 4), removed(6, reason='manual')])
        self.assertNotIn('failed queue run', '\n'.join(self.look([page], (run(1, 1),)).facts))
        self.assertIn('https://ci/2', '\n'.join(self.look([page], (run(2, 4), run(1, 1))).facts))


class WaitTest(unittest.TestCase):
    def invoke(self, status):
        stream = io.StringIO()
        stream.reconfigure = mock.Mock()
        with (mock.patch.object(pr_next, 'look', return_value=status),
              mock.patch.object(sys, 'argv', ['pr_next', '7', '--wait', '--timeout', '0']),
              mock.patch.object(sys, 'stdout', stream)):
            code = pr_next.main()
        return code, stream.getvalue()

    def test_titles_and_thread_text_are_printed_without_terminal_controls(self):
        marker = '\x1b]0;title\x07'
        status = pr_next.Status(False, f'next{marker}', [f'title{marker}', 'review\x1b[0m\nbody'])
        code, output = self.invoke(status)
        self.assertEqual(code, 3)
        self.assertEqual(output, 'title\nreview\nbody\n\nNEXT: next\n')

    def test_short_deadline_caps_sleep_and_does_not_start_another_query(self):
        stream = io.StringIO()
        stream.reconfigure = mock.Mock()
        with (mock.patch.object(pr_next, 'look', return_value=pr_next.Status(True, 'waiting')) as look,
              mock.patch.object(sys, 'argv', ['pr_next', '7', '--wait', '--timeout', '2']),
              mock.patch.object(sys, 'stdout', stream),
              mock.patch.object(pr_next.time, 'monotonic', side_effect=[0, 0.5, 2]),
              mock.patch.object(pr_next.time, 'sleep') as sleep):
            self.assertEqual(pr_next.main(), 75)
            sleep.assert_called_once_with(1.5)
            look.assert_called_once_with(7)

    def test_timeout_differs_from_a_failure(self):
        self.assertEqual(self.invoke(pr_next.Status(True, 'waiting'))[0], 75)

    def test_fetches_the_failing_job_and_keeps_the_failure_code(self):
        job = dict(check('Tests', conclusion='FAILURE'), databaseId=42)
        with mock.patch.object(pr_next, 'gh', return_value='--- FAIL: test') as gh:
            code, output = self.invoke(pr_next.assess(pull(checks=[job]), 7))
        self.assertEqual(code, 1)
        self.assertIn('--- FAIL: test', output)
        gh.assert_called_once_with('api', 'repos/{owner}/{repo}/actions/jobs/42/logs')


class ReplyTest(unittest.TestCase):
    def reply(self, text: str, *args: str) -> list:
        sent: list = []
        stdin = io.TextIOWrapper(io.BytesIO(text.encode('utf-8')))
        with (mock.patch.object(pr_next, 'gh', lambda *words: sent.append(words)), mock.patch.object(sys, 'stdin', stdin),
              mock.patch.object(sys, 'stdout', io.TextIOWrapper(io.BytesIO())),
              mock.patch.object(sys, 'stderr', io.StringIO()),
              mock.patch.object(sys, 'argv', ['pr_next.py', '7', '--reply', 'T1', *args])):
            pr_next.main()
        return sent

    def test_sends_every_line_of_the_answer(self):
        text = 'Renamed `a^b`.\n\n- “one” | two'
        sent = self.reply(text + '\n', '--resolve')
        self.assertIn(f'body={text}', sent[0])
        self.assertIn('resolveReviewThread', sent[1][-1])
        self.assertEqual(len(self.reply(text)), 1)

    def test_sends_nothing_without_an_answer(self):
        for text, args in (('', ['--resolve']), ('text', ['an old argument', '--resolve'])):
            with self.assertRaises(SystemExit):
                self.assertIsNone(self.reply(text, *args))


if __name__ == '__main__':
    unittest.main()
