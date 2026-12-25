"""Tests for the order of steps in scripts/pr_next.py."""

from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import pr_next  # noqa: E402

HEAD = 'a' * 40
OLD = 'b' * 40


def check(name: str, status: str = 'COMPLETED', conclusion: str | None = 'SUCCESS', flow: str = 'CI') -> dict:
    return {'__typename': 'CheckRun', 'name': name, 'status': status, 'conclusion': conclusion, 'detailsUrl': f'https://ci/{name}',
            'checkSuite': {'workflowRun': {'workflow': {'name': flow}}}}


def pull(reviewed: str | None = HEAD, threads: int = 0, checks: list[dict] | None = None, removed: bool = False, **extra) -> dict:
    reviews = [{'author': {'login': pr_next.COPILOT}, 'state': 'COMMENTED', 'commit': {'oid': reviewed}}] if reviewed else []
    return {
        'title': 'A change', 'state': 'OPEN', 'isDraft': False, 'headRefOid': HEAD, 'mergeable': 'MERGEABLE',
        'autoMergeRequest': None, 'mergeQueueEntry': None, 'labels': {'nodes': []}, 'reviews': {'nodes': reviews},
        'reviewThreads': {'nodes': [
            {'id': f'PRRT_{i}', 'isResolved': False, 'path': 'a.dart', 'line': 3,
             'comments': {'nodes': [{'author': None, 'body': 'Please look.'}]}} for i in range(threads)
        ]},
        'commits': {'nodes': [{'commit': {
            'committedDate': '2026-01-01T00:00:00Z',
            'statusCheckRollup': {'contexts': {'nodes': checks}} if checks else None}}]},
        'timelineItems': {'nodes': [{'createdAt': '2026-01-02T00:00:00Z', 'reason': 'FAILED_CHECKS'}] if removed else []},
        **extra,
    }


class AssessTest(unittest.TestCase):
    def assert_next(self, pr: dict, waiting: bool, text: str, queue_run: dict | None = None) -> pr_next.Status:
        status = pr_next.assess(pr, 7, queue_run)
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

    def test_a_gate_that_only_misses_the_label_is_not_a_failed_test(self):
        self.assert_next(pull(checks=[check('CI', conclusion='FAILURE')]), False, '--add-label ready-for-ci')

    def test_reports_failed_checks_with_their_link(self):
        checks = [check('CI', conclusion='FAILURE'), check('Go Tests', conclusion='FAILURE')]
        self.assert_next(pull(checks=checks), False, 'https://ci/Go Tests')

    def test_reports_a_failed_job_while_others_still_run(self):
        checks = [check('Go Tests', conclusion='FAILURE'), check('Flutter Tests', 'IN_PROGRESS', None)]
        self.assert_next(pull(checks=checks), False, 'https://ci/Go Tests')

    def test_previews_neither_hold_up_nor_fail_ci(self):
        for preview in (check('iOS Preview', 'IN_PROGRESS', None, 'PR Preview iOS'),
                        check('Android Preview', conclusion='FAILURE', flow='PR Preview')):
            self.assert_next(pull(checks=[check('CI'), preview]), False, 'CI passed')

    def test_waits_for_the_run_that_the_label_starts(self):
        self.assert_next(pull(labels={'nodes': [{'name': 'ready-for-ci'}]}), True, 'should start in a moment')

    def test_waits_for_ci_and_then_offers_the_merge(self):
        self.assert_next(pull(checks=[check('CI', 'IN_PROGRESS', None)]), True, 'CI is running')
        self.assert_next(pull(checks=[check('CI')]), False, 'gh pr merge 7 --merge --auto')

    def test_waits_in_the_queue_and_notices_a_drop(self):
        queued = {'mergeQueueEntry': {'state': 'AWAITING_CHECKS', 'position': 1}}
        self.assert_next(pull(checks=[check('CI')], **queued), True, 'in the merge queue')
        run = {'url': 'https://ci/run/9', 'databaseId': 9}
        status = self.assert_next(pull(checks=[check('CI')], removed=True), False, 'queue it again', run)
        self.assertIn('gh run view 9 --log-failed', '\n'.join(status.facts))

    def test_says_when_it_merged_or_conflicts(self):
        self.assert_next(pull(state='MERGED'), False, 'Merged')
        self.assert_next(pull(mergeable='CONFLICTING'), False, 'conflicts with main')
        self.assert_next(pull(isDraft=True), False, 'draft')


if __name__ == '__main__':
    unittest.main()
