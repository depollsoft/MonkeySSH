"""Tests for the order of steps in scripts/pr_next.py."""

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


def check(name: str, status: str = 'COMPLETED', conclusion: 'str | None' = 'SUCCESS', flow: str = 'CI', run: int = 1) -> dict:
    return {'name': name, 'status': status, 'conclusion': conclusion, 'detailsUrl': f'https://ci/{run}/{name}', 'checkSuite': {
        'workflowRun': {'databaseId': run, 'createdAt': f'2026-01-02T0{run}:00:00Z', 'workflow': {'name': flow}}}}


def passed(run: int = 1) -> list:
    return [check('Tests', run=run), check('CI', run=run)]


def event(kind: str, hour: int, **extra) -> dict:
    return {'__typename': f'{kind}Event', 'createdAt': f'2026-01-02T0{hour}:30:00Z', **extra}


def labelled(hour: int) -> dict:
    return event('Labeled', hour, label={'name': 'ready-for-ci'})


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
        'commits': {'nodes': [{'commit': {'committedDate': '2026-01-01T00:00:00Z'}}]}, 'checks': checks or [],
        'timelineItems': {'nodes': list(events)},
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

    def test_a_run_for_another_label_is_no_verdict(self):
        other = [check('Tests', conclusion='SKIPPED', run=2), check('CI', conclusion='FAILURE', run=2)]
        self.assert_next(pull(checks=other), False, '--add-label ready-for-ci')
        self.assert_next(pull(checks=[*passed(1), *other]), False, 'CI passed')

    def test_only_the_newest_run_counts(self):
        failed = [check('Go Tests', conclusion='FAILURE', run=2), check('CI', conclusion='FAILURE', run=2)]
        self.assert_next(pull(checks=[*passed(1), *failed]), False, 'https://ci/2/Go Tests')
        self.assert_next(pull(checks=[*passed(1), check('Go Tests', 'QUEUED', None, run=2)]), True, 'CI is running')

    def test_reports_a_gate_that_fails_by_itself(self):
        checks = [check('Tests'), check('CI', conclusion='TIMED_OUT')]
        self.assert_next(pull(checks=checks), False, 'https://ci/1/CI')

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

    def test_a_label_that_ci_failed_to_take_off_holds_nothing_up(self):
        self.assert_next(pull(checks=passed(2), labels=READY, events=[labelled(1)]), False, 'CI passed')

    def test_does_not_offer_the_merge_before_the_review(self):
        self.assert_next(pull(OLD, checks=passed()), True, 'Wait for Copilot')

    def test_waits_for_ci_and_then_offers_the_merge(self):
        self.assert_next(pull(checks=[check('Tests'), check('CI', 'IN_PROGRESS', None)]), True, 'CI is running')
        self.assert_next(pull(checks=passed()), False, 'gh pr merge 7 --merge --auto')

    def test_waits_in_the_queue_and_notices_a_drop(self):
        queued = {'mergeQueueEntry': {'state': 'AWAITING_CHECKS', 'position': 1}}
        self.assert_next(pull(checks=passed(), **queued), True, 'in the merge queue')
        run = {'url': 'https://ci/run/9', 'databaseId': 9}
        status = self.assert_next(pull(checks=passed(), events=[event('RemovedFromMergeQueue', 3, reason='FAILED_CHECKS')]), False, 'queue it again', run)
        self.assertIn('gh run view 9 --log-failed', '\n'.join(status.facts))

    def test_says_when_it_merged_or_conflicts(self):
        self.assert_next(pull(state='MERGED'), False, 'Merged')
        self.assert_next(pull(mergeable='CONFLICTING'), False, 'conflicts with main')
        self.assert_next(pull(isDraft=True), False, 'draft')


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
            event('AddedToMergeQueue', 1), event('RemovedFromMergeQueue', 2, reason='FAILED_CHECKS'),
            event('AddedToMergeQueue', 4), event('RemovedFromMergeQueue', 6, reason='manual')])
        self.assertNotIn('failed queue run', '\n'.join(self.look([page], (run(1, 1),)).facts))
        self.assertIn('https://ci/2', '\n'.join(self.look([page], (run(2, 4), run(1, 1))).facts))


if __name__ == '__main__':
    unittest.main()
