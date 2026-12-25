#!/usr/bin/env python3
"""Wait for a pull request's required CI check, or for it to merge, and no longer.

``gh pr checks --watch`` waits for every check, so it also sits through preview
builds that nothing depends on, and it prints no reason when a job fails. This
returns as soon as the required check has a result, or as soon as one of its
jobs has failed, and then prints the end of that job's log.

    python3 scripts/wait_for_pr.py 1234            # until the CI check is done
    python3 scripts/wait_for_pr.py 1234 --merged   # until the merge queue is done

Exit status: 0 passed or merged; 1 failed, conflicting, closed or out of the
queue; 3 nothing is running or queued; 75 still going at --timeout (run it again).
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time

REQUIRED_CHECK = 'CI'
WORKFLOW = 'CI'
READY_LABEL = 'ready-for-ci'
# A run of ci.yml for some other label skips this job and only repeats the
# previous verdict, or fails while a real run is still going.
CHANGES_JOB = 'Detect Changes'
# This one takes the label off, and the required check does not depend on it.
LABEL_JOB = 'Clear ready-for-ci label'
FAILED = {'FAILURE', 'TIMED_OUT', 'STARTUP_FAILURE', 'ACTION_REQUIRED'}
# GitHub takes a moment to create a run after a label or a push, and a merged
# PR leaves the queue some seconds before its state changes.
SETTLE_SECONDS = 90
PENDING, OK, BAD, IDLE = 75, 0, 1, 3

_CHECKS = '''statusCheckRollup { contexts(first: 100, after: $%s) {
  pageInfo { hasNextPage endCursor }
  nodes { ... on CheckRun { name status conclusion startedAt databaseId
    checkSuite { workflowRun { id createdAt workflow { name } } } } } } }'''
_QUERY = '''query($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) {
    state mergeable isInMergeQueue headRefOid
    autoMergeRequest { enabledAt }
    labels(first: 50) { nodes { name } }
    timelineItems(last: 20, itemTypes: LABELED_EVENT) { nodes {
      ... on LabeledEvent { createdAt label { name } } } }
    mergeQueueEntry { position headCommit { oid } }
    commits(last: 1) { nodes { commit { %s } } } } } }''' % (_CHECKS % 'after')
_COMMIT_QUERY = '''query($owner: String!, $name: String!, $oid: GitObjectID!, $after: String) {
  repository(owner: $owner, name: $name) { object(oid: $oid) {
    ... on Commit { %s } } } }''' % (_CHECKS % 'after')


class GhError(Exception):
    pass


def gh(*args: str) -> str:
    done = subprocess.run(
        ['gh', *args], capture_output=True, text=True, encoding='utf-8', errors='replace')
    if done.returncode:
        raise GhError(done.stderr.strip() or f'gh exited with status {done.returncode}')
    return done.stdout


def graphql(query: str, **variables: object) -> dict:
    args = ['api', 'graphql', '-f', f'query={query}']
    for key, value in variables.items():
        if value is not None:
            args += ['-F' if isinstance(value, int) else '-f', f'{key}={value}']
    return json.loads(gh(*args))['data']['repository']


def _all_checks(fetch) -> tuple[dict, list[dict]]:
    """Return the first page's node and the check runs of every page."""
    first, checks, after = None, [], None
    while True:
        node, commit = fetch(after)
        first = first or node
        contexts = ((commit or {}).get('statusCheckRollup') or {}).get('contexts')
        if not contexts:
            return first, checks
        checks += [check for check in contexts['nodes'] if check.get('name')]
        if not contexts['pageInfo']['hasNextPage']:
            return first, checks
        after = contexts['pageInfo']['endCursor']


def fetch_pull_request(owner: str, name: str, number: int) -> tuple[dict, list[dict]]:
    def page(after):
        node = graphql(_QUERY, owner=owner, name=name, number=number, after=after)['pullRequest']
        return node, node['commits']['nodes'][0]['commit']
    return _all_checks(page)


def fetch_commit_checks(owner: str, name: str, oid: str) -> list[dict]:
    def page(after):
        node = graphql(_COMMIT_QUERY, owner=owner, name=name, oid=oid, after=after)['object']
        return node or {}, node
    return _all_checks(page)[1]


def started(job: dict) -> str:
    """Return a sortable start time. A job yet to start is later than any other."""
    if job['startedAt']:
        return job['startedAt']
    # A job cancelled before it started has no time of its own.
    return '9' if job['status'] != 'COMPLETED' else job['checkSuite']['workflowRun']['createdAt']


def latest_attempt(jobs: dict[str, dict]) -> list[dict]:
    """Leave out results that a run which was started again has yet to replace.

    GitHub adds the jobs of a new attempt one by one, as the jobs they need finish.
    """
    first = started(jobs[CHANGES_JOB]) if CHANGES_JOB in jobs else ''
    gate = jobs.get(REQUIRED_CHECK)
    # Every other job needs the first one, and the gate needs all of them.
    outdated = gate and any(job['status'] != 'COMPLETED' or started(job) > started(gate)
                            for job in jobs.values()
                            if job is not gate and job['conclusion'] != 'SKIPPED')
    return [job for name, job in jobs.items()
            if not (job is gate and outdated and gate['status'] == 'COMPLETED')
            and not (job['conclusion'] in FAILED and started(job) < first)]


def current_run(checks: list[dict]) -> list[dict]:
    """Return the checks of the newest CI run that really validates the commit."""
    runs: dict[str, dict[str, dict]] = {}
    for check in sorted(checks, key=lambda check: int(check['databaseId'])):
        run = (check.get('checkSuite') or {}).get('workflowRun')
        if run and run['workflow']['name'] == WORKFLOW and check['name'] != LABEL_JOB:
            # A job that ran again replaces its earlier result.
            runs.setdefault(run['id'], {})[check['name']] = check

    def last_activity(jobs: list[dict]) -> str:
        # Running an old run again keeps its ID, so go by when its jobs started.
        return max(started(job) for job in jobs if job['conclusion'] != 'SKIPPED')

    real = [
        latest_attempt(jobs) for jobs in runs.values()
        if CHANGES_JOB not in jobs or jobs[CHANGES_JOB]['conclusion'] != 'SKIPPED'
    ]
    real = [jobs for jobs in real if any(job['conclusion'] != 'SKIPPED' for job in jobs)]
    return max(real, key=last_activity, default=[])


def awaits_new_run(pr: dict, jobs: list[dict]) -> bool:
    """Whether the ready label was set after the current run was created.

    CI removes the label, but not on forks, and it can fail to.
    """
    if not any(node['name'] == READY_LABEL for node in pr['labels']['nodes']):
        return False
    labeled = max((event['createdAt'] for event in pr['timelineItems']['nodes']
                   if event and event['label']['name'] == READY_LABEL), default='')
    # A run started by hand again also counts as an answer to the label.
    return not jobs or max(
        jobs[0]['checkSuite']['workflowRun']['createdAt'],
        *(job['startedAt'] or '' for job in jobs)) < labeled


def judge(jobs: list[dict]) -> tuple[int, list[dict]]:
    """Return the verdict on one CI run and the jobs that failed in it."""
    failed = [job for job in jobs if job['conclusion'] in FAILED]
    causes = [job for job in failed if job['name'] != REQUIRED_CHECK]
    if failed:
        return BAD, causes or failed
    gate = next((job for job in jobs if job['name'] == REQUIRED_CHECK), None)
    if gate and gate['status'] == 'COMPLETED':
        return (OK if gate['conclusion'] == 'SUCCESS' else BAD), []
    return PENDING, []


def progress(jobs: list[dict]) -> str:
    waiting = [job['name'] for job in jobs
               if job['status'] != 'COMPLETED' and job['name'] != REQUIRED_CHECK]
    done = sum(job['status'] == 'COMPLETED' for job in jobs)
    names = ', '.join(sorted(waiting)[:4]) + (', ...' if len(waiting) > 4 else '')
    return f'{done}/{len(jobs)} jobs done' + (f'; waiting for {names}' if names else '')


def job_log(repo: str, job_id: int) -> str:
    path = f'repos/{repo}/actions/jobs/{job_id}/logs'
    try:
        return gh('api', path)
    except GhError as error:
        # Newer versions of gh want to be told that a log may contain colours.
        flag = '--allow-escape-sequences'
        if flag not in str(error):
            raise
        return gh('api', flag, path)


def plain(line: str) -> str:
    """Leave out whatever a terminal would act on: a log can hold anything."""
    line = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', line)  # colours and cursor movement
    line = re.sub(r'\x1b[\]PX^_].*?(\x07|\x1b\\|$)', '', line)  # titles, clipboard, images
    return re.sub(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]', '', line)


def log_excerpt(log: str, tail: int = 25) -> str:
    """Return the failed tests a job logged and the lines before its last error."""
    text = [re.sub(r'^\ufeff?\d{4}-\d\d-\d\dT[\d:.]+Z ', '', line) for line in log.splitlines()]
    text = [plain(line).removeprefix('##[group]') for line in text]
    # Without passed tests and stack frames, which bury everything else.
    text = [line for line in text
            if line.strip() and line != '##[endgroup]' and not re.match(r'\s*(✅|#\d+ |<asynchronous suspension>)', line)]
    errors = [i for i, line in enumerate(text) if line.startswith('##[error]')]
    end = errors[-1] if errors else len(text) - 1
    failures = [i for i, line in enumerate(text) if re.match(r'\s*(❌|--- FAIL)', line)]
    shown = {k for i in failures[:5] for k in range(i, min(i + 10, len(text)))}
    shown |= set(range(max(0, end - tail + 1), end + 1))
    return '\n'.join(text[i] for i in sorted(shown))


class Waiter:
    """Turns successive snapshots of a pull request into a verdict."""

    def __init__(self, merged: bool, started: float):
        self.merged = merged
        self.idle_since: float | None = started
        self.queue_oid: str | None = None

    def _idle(self, now: float, message: str) -> tuple[int, str, list[dict]]:
        if self.idle_since is None:
            self.idle_since = now
        waited = now - self.idle_since >= SETTLE_SECONDS
        return (IDLE if waited else PENDING), message, []

    def step(self, pr: dict, checks: list[dict], queue_checks: list[dict],
             now: float) -> tuple[int, str, list[dict]]:
        if pr['state'] == 'MERGED':
            return OK, 'Merged.', []
        if pr['state'] == 'CLOSED':
            return BAD, 'The pull request is closed.', []
        if pr['mergeable'] == 'CONFLICTING':
            return BAD, 'The pull request conflicts with its base branch.', []

        if pr['isInMergeQueue']:
            self.idle_since = None
            jobs = current_run(queue_checks)
            verdict, failed = judge(jobs)
            if verdict == BAD:
                return BAD, 'The merge queue run failed.', failed
            if not self.merged:
                return OK, 'CI passed; the pull request is in the merge queue.', []
            position = (pr['mergeQueueEntry'] or {}).get('position')
            return PENDING, f'merge queue position {position}: {progress(jobs)}', []

        if self.merged and self.queue_oid:
            # It merges some seconds after leaving the queue, or it was dropped.
            verdict, message, _ = self._idle(
                now, 'The pull request left the merge queue without merging.')
            return (BAD if verdict == IDLE else verdict), message, []

        jobs = current_run(checks)
        verdict, failed = judge(jobs)
        if awaits_new_run(pr, jobs):
            return self._idle(now, f'{READY_LABEL} is set, but no run has picked it up')
        if verdict == BAD:
            return BAD, 'CI failed.' if failed else 'CI was cancelled or skipped.', failed
        if verdict == PENDING and jobs:
            self.idle_since = None
            return PENDING, progress(jobs), []
        if not jobs:
            return self._idle(now, f'no CI run for this commit; add the {READY_LABEL} label')
        if not self.merged:
            return OK, 'CI passed.', []
        if pr['autoMergeRequest']:
            self.idle_since = None
            return PENDING, 'CI passed; auto-merge has not queued it yet', []
        return self._idle(now, 'CI passed, but the pull request is not queued to merge')


def wait(owner: str, name: str, number: int, merged: bool, interval: float,
         timeout: float) -> tuple[int, str, list[dict]]:
    started = time.monotonic()
    waiter, last, errors = Waiter(merged, started), None, 0
    while True:
        try:
            pr, checks = fetch_pull_request(owner, name, number)
            entry = pr['mergeQueueEntry'] or {}
            waiter.queue_oid = (entry.get('headCommit') or {}).get('oid') or waiter.queue_oid
            # Read the queue's run even just after leaving it: that is where the
            # reason for being thrown out is.
            queued = waiter.queue_oid and (pr['isInMergeQueue'] or pr['state'] == 'OPEN')
            queue_checks = fetch_commit_checks(owner, name, waiter.queue_oid) if queued else []
            errors = 0
        except (GhError, OSError, ValueError, KeyError, TypeError) as error:
            errors += 1
            if errors >= 5:
                raise GhError(f'GitHub did not answer {errors} times in a row: {error}') from error
            verdict, message, failed = PENDING, 'GitHub did not answer; trying again', []
        else:
            verdict, message, failed = waiter.step(pr, checks, queue_checks, time.monotonic())
            if not pr['isInMergeQueue'] and pr['state'] == 'OPEN' and queue_checks:
                queue_verdict, queue_failed = judge(current_run(queue_checks))
                if queue_verdict == BAD:
                    verdict, message, failed = BAD, 'The merge queue run failed.', queue_failed
        elapsed = time.monotonic() - started
        if verdict != PENDING or elapsed + interval > timeout:
            return verdict, message, failed
        if message != last:
            print(f'[{elapsed:.0f}s] {message}', flush=True)
            last = message
        time.sleep(interval)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('number', type=int, help='pull request number')
    parser.add_argument('--merged', action='store_true', help='wait until it has merged')
    parser.add_argument('--interval', type=float, default=10, help='seconds between checks')
    parser.add_argument('--timeout', type=float, default=540,
                        help='seconds before giving up with status 75 (default 540, '
                             'below the 10 minute limit agents have on one command)')
    parser.add_argument('--repo', help='owner/name (default: the current repository)')
    args = parser.parse_args(argv)
    try:
        repo = args.repo or gh(
            'repo', 'view', '--json', 'nameWithOwner', '-q', '.nameWithOwner').strip()
        owner, _, name = repo.partition('/')
        verdict, message, failed = wait(
            owner, name, args.number, args.merged, args.interval, args.timeout)
        print(message + (' Still waiting; run this again.' if verdict == PENDING else ''))
        for job in failed[:3]:
            print(f"\n--- {job['name']} ({job['conclusion'].lower()})")
            try:
                print(log_excerpt(job_log(repo, job['databaseId'])))
            except GhError as error:
                print(f'(log not available: {error})')
        if len(failed) > 3:
            print('\nAlso failed: ' + ', '.join(job['name'] for job in failed[3:]))
        return verdict
    except GhError as error:
        print(error, file=sys.stderr)
        return BAD


if __name__ == '__main__':
    sys.exit(main())
