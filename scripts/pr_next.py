#!/usr/bin/env python3
"""Say what a pull request needs next, and optionally wait until it needs something.

    python3 scripts/pr_next.py 1234
    python3 scripts/pr_next.py 1234 --wait          # returns when there is something to do
    python3 scripts/pr_next.py 1234 --reply PRRT_x --resolve <<'EOF'
    Fixed in abc123.
    EOF

It follows the order this repository needs: Copilot reviews the head, every
thread is answered, `ready-for-ci` goes on that head, CI passes, the merge queue
merges. The queue can drop a pull request without a comment; this notices and
names the failed run. It reads only, apart from --reply and --resolve.

The answer comes from standard input because arguments are not safe for free
text: a shell runs what stands in backticks, and pyenv's `python3` on Windows, a
batch file, cuts an argument at the first line break.

Exit status: 0 merged, or something for you to do; 3 still waiting when --timeout ran out.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
import json
import subprocess
import sys
import time

COPILOT = 'copilot-pull-request-reviewer'
FAILED = ('FAILURE', 'TIMED_OUT', 'STARTUP_FAILURE', 'ACTION_REQUIRED')
# CI takes the label off within seconds.
LABEL_PATIENCE = timedelta(minutes=5)
QUERY = '''
query($owner: String!, $repo: String!, $number: Int!, $threads: String, $checks: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      title state isDraft headRefOid mergeable
      autoMergeRequest { enabledAt }
      mergeQueueEntry { state position }
      labels(first: 100) { nodes { name } }
      reviews(last: 60) { nodes { author { login } commit { oid } } }
      reviewThreads(first: 100, after: $threads) {
        pageInfo { hasNextPage endCursor }
        nodes { id isResolved path line comments(first: 30) { nodes { author { login } body } } }
      }
      commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100, after: $checks) {
        pageInfo { hasNextPage endCursor }
        nodes { ... on CheckRun {
          name status conclusion startedAt detailsUrl checkSuite { workflowRun { databaseId createdAt workflow { name } } }
        } }
      } } } } }
      timelineItems(last: 50, itemTypes: [LABELED_EVENT, ADDED_TO_MERGE_QUEUE_EVENT, REMOVED_FROM_MERGE_QUEUE_EVENT]) {
        nodes {
          __typename
          ... on LabeledEvent { createdAt label { name } }
          ... on AddedToMergeQueueEvent { createdAt }
          ... on RemovedFromMergeQueueEvent { createdAt reason beforeCommit { parents(last: 1) { nodes { oid } } } }
        }
      }
    }
  }
}'''


@dataclass
class Status:
    waiting: bool
    next: str
    facts: list[str] = field(default_factory=list)


def gh(*args: str) -> str:
    done = subprocess.run(['gh', *args], capture_output=True, text=True, encoding='utf-8', check=False)
    if done.returncode:
        raise RuntimeError(done.stderr.strip() or f'gh {args[0]} failed')
    return done.stdout


def fetch(number: int) -> dict:
    """The pull request, with all its threads, and all checks of its head under `checks`."""
    owner, repo = json.loads(gh('repo', 'view', '--json', 'nameWithOwner'))['nameWithOwner'].split('/')
    pr, cursors = None, {}
    while True:
        after = [arg for name, cursor in cursors.items() for arg in ('-f', f'{name}={cursor}')]
        page = json.loads(gh('api', 'graphql', '-f', f'query={QUERY}', '-f', f'owner={owner}', '-f', f'repo={repo}',
                             '-F', f'number={number}', *after))['data']['repository']['pullRequest']
        rollup = page['commits']['nodes'][0]['commit']['statusCheckRollup']
        parts = {'threads': page['reviewThreads'], **({'checks': rollup['contexts']} if rollup else {})}
        if pr is None:
            pr = {**page, 'checks': []}
        else:
            pr['reviewThreads']['nodes'] += parts['threads']['nodes']
        pr['checks'] += [check for check in parts.get('checks', {'nodes': []})['nodes'] if check.get('name')]
        cursors.update({name: part['pageInfo']['endCursor'] for name, part in parts.items() if part['pageInfo']['endCursor']})
        if not any(part['pageInfo']['hasNextPage'] for part in parts.values()):
            return pr


def failed_queue_run(number: int, added: str, removed: str) -> dict | None:
    """The run that failed while the pull request was in the queue between these two times."""
    runs = json.loads(gh('run', 'list', '--event', 'merge_group', '--limit', '60', '--json',
                         'databaseId,headBranch,conclusion,url,createdAt'))
    return next((run for run in runs if f'/pr-{number}-' in run['headBranch'] and run['conclusion'].upper() in FAILED
                 and added <= run['createdAt'] <= removed), None)


def events(pr: dict, kind: str) -> list[dict]:
    return [item for item in pr['timelineItems']['nodes'] if item.get('__typename') == kind]


def current_run(pr: dict) -> list[dict]:
    """The jobs of the CI run that tested the head last. A run for another label skips them and repeats the last verdict."""
    runs: dict[int, list[dict]] = {}
    for check in pr['checks']:
        run = (check.get('checkSuite') or {}).get('workflowRun')
        if run and run['workflow']['name'] == 'CI':
            runs.setdefault(run['databaseId'], []).append(check)
    real = [jobs for jobs in runs.values() if any(job['name'] != 'CI' and job['conclusion'] != 'SKIPPED' for job in jobs)]
    return max(real, key=lambda jobs: (any(job['status'] != 'COMPLETED' for job in jobs), last_start(jobs)), default=[])


def last_start(jobs: list[dict]) -> str:
    """When the newest job of a run began. The run itself keeps its creation time when it is run again."""
    return max(job['startedAt'] or job['checkSuite']['workflowRun']['createdAt'] for job in jobs)


def ci_state(pr: dict, now: datetime) -> tuple[str, list[str]]:
    """The state of CI on the head, and the names of failed jobs."""
    jobs = current_run(pr)
    asked = max((event['createdAt'] for event in events(pr, 'LabeledEvent') if event['label']['name'] == 'ready-for-ci'), default='')
    # CI takes the label off as it starts, but it can fail to. Then the run is newer than the label.
    if 'ready-for-ci' in [label['name'] for label in pr['labels']['nodes']] and (
            not jobs or last_start(jobs) < asked):
        stuck = asked and now - datetime.fromisoformat(asked.replace('Z', '+00:00')) > LABEL_PATIENCE
        return 'did not start' if stuck else 'about to start', []
    failed = [job for job in jobs if job['conclusion'] in FAILED]
    if failed:
        causes = [job for job in failed if job['name'] != 'CI'] or failed
        return 'failed', [f'{job["name"]} {job["detailsUrl"]}' for job in causes]
    gate = next((job for job in jobs if job['name'] == 'CI'), None)
    # When one job is run again, the gate keeps its old verdict until that job ends. The gate does not wait for the job that
    # takes off the label.
    if jobs and (gate is None or any(job['status'] != 'COMPLETED' for job in jobs if job['name'] != 'Clear ready-for-ci label')):
        return 'running', []
    # A cancelled run ends with a skipped gate.
    return ('passed' if gate and gate['conclusion'] == 'SUCCESS' else 'not started'), []


def assess(pr: dict, number: int, queue_run: dict | None = None, now: datetime | None = None) -> Status:
    head = pr['headRefOid']
    facts = [f'#{number} {pr["title"]}', f'head {head[:9]}']
    if pr['state'] == 'MERGED':
        return Status(False, 'Merged. Nothing left to do.', facts)
    if pr['state'] != 'OPEN':
        return Status(False, 'The pull request is closed.', facts)
    if pr['isDraft']:
        return Status(False, f'It is a draft, which Copilot does not review. Run `gh pr ready {number}` when it is done.', facts)
    if pr['mergeable'] == 'CONFLICTING':
        return Status(False, 'It conflicts with main. Merge origin/main into the branch and push.', facts)

    reviewed = any(r['commit'] and r['commit']['oid'] == head and (r['author'] or {}).get('login') == COPILOT
                   for r in pr['reviews']['nodes'])
    threads = [thread for thread in pr['reviewThreads']['nodes'] if not thread['isResolved']]
    ci, failed = ci_state(pr, now or datetime.now(timezone.utc))
    facts += [f'review of this head: {"done" if reviewed else "not in yet"}, {len(threads)} open threads', f'CI on this head: {ci}']
    if pr['mergeQueueEntry']:
        facts.append(f'merge queue: {pr["mergeQueueEntry"]["state"].lower()}, position {pr["mergeQueueEntry"]["position"]}')
        return Status(True, 'It is in the merge queue. Wait until it has merged before you say so.', facts)
    if threads:
        for thread in threads:
            first = thread['comments']['nodes'][0]
            facts.append(f'\n{thread["id"]}  {thread["path"]}:{thread["line"]}  ({len(thread["comments"]["nodes"]) - 1} replies)\n'
                         + first['body'].strip())
        return Status(False, 'Check each open thread against the code. Fix it or explain why not, push, then answer it with '
                             '--reply THREAD --resolve and the text on standard input.', facts)
    if ci == 'failed':
        return Status(False, 'CI failed:\n' + '\n'.join(failed), facts)
    if ci == 'running':
        return Status(True, 'CI is running.', facts)
    if ci == 'about to start':
        return Status(True, 'ready-for-ci is set, and CI should start in a moment.', facts)
    if ci == 'did not start':
        return Status(False, 'ready-for-ci has been set for more than five minutes and CI has not started. Remove the label and '
                             f'add it again: gh pr edit {number} --remove-label ready-for-ci, then --add-label.', facts)
    if not reviewed:
        return Status(True, 'Wait for Copilot to review this head.' + (
            ' `ready-for-ci` now would test a commit that its comments may replace.' if ci == 'not started' else ''), facts)
    if ci == 'not started':
        return Status(False, f'Reviewed, nothing open. If you are to merge it, start CI: gh pr edit {number} --add-label ready-for-ci', facts)
    removed = dropped(pr)
    if removed and not pr['autoMergeRequest']:
        facts.append(f'the merge queue dropped it at {removed["createdAt"]}: {removed.get("reason") or "no reason given"}')
        if queue_run:
            facts.append(f'failed queue run: {queue_run["url"]}\n  gh run view {queue_run["databaseId"]} --log-failed')
        return Status(False, 'Read the failed queue run. Fix the cause, or queue it again if the cause was not this change: '
                             f'gh pr merge {number} --merge --auto', facts)
    if pr['autoMergeRequest']:
        return Status(True, 'CI passed and auto-merge is on. It should enter the merge queue.', facts)
    return Status(False, f'CI passed. If you are to merge it: gh pr merge {number} --merge --auto', facts)


def dropped(pr: dict) -> dict | None:
    """The last time the merge queue let go of the present head without merging it."""
    def tested(event: dict) -> str | None:
        # The queue's own merge commit. Its parents are main and the head it tested.
        parents = ((event.get('beforeCommit') or {}).get('parents') or {}).get('nodes')
        return parents[0]['oid'] if parents else None

    return next((event for event in reversed(events(pr, 'RemovedFromMergeQueueEvent')) if tested(event) == pr['headRefOid']), None)


def look(number: int) -> Status:
    pr = fetch(number)
    removed = dropped(pr) if pr['state'] == 'OPEN' and not pr['mergeQueueEntry'] else None
    if not removed:
        return assess(pr, number)
    added = max((event['createdAt'] for event in events(pr, 'AddedToMergeQueueEvent')
                 if event['createdAt'] < removed['createdAt']), default='')
    return assess(pr, number, failed_queue_run(number, added, removed['createdAt']))


def answer(thread: str, text: str, resolve: bool) -> None:
    gh('api', 'graphql', '-F', f'thread={thread}', '-f', f'body={text}', '-f', '''query=mutation($thread: ID!, $body: String!) {
      addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $thread, body: $body}) { comment { url } } }''')
    if resolve:
        gh('api', 'graphql', '-F', f'thread={thread}', '-f', '''query=mutation($thread: ID!) {
          resolveReviewThread(input: {threadId: $thread}) { thread { isResolved } } }''')


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('number', type=int)
    parser.add_argument('--wait', action='store_true', help='return only when there is something to do, or it merged')
    parser.add_argument('--timeout', type=int, default=3000, help='seconds to wait at most (default: 3000)')
    parser.add_argument('--interval', type=int, default=30, help=argparse.SUPPRESS)
    parser.add_argument('--reply', metavar='THREAD', help='answer a review thread with the text on standard input')
    parser.add_argument('--resolve', action='store_true', help='with --reply: also resolve the thread')
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding='utf-8')
    if args.reply:
        text = sys.stdin.buffer.read().decode('utf-8-sig').strip()
        if not text:
            parser.error("give the answer on standard input: --reply THREAD <<'EOF'")
        answer(args.reply, text, args.resolve)
        print(f'Answered {args.reply}' + (' and resolved it.' if args.resolve else '.'))
        return 0
    deadline, errors = time.monotonic() + args.timeout, 0
    while True:
        try:
            status, errors = look(args.number), 0
        except (RuntimeError, ValueError, KeyError) as error:  # A lost connection must not end a long wait.
            errors += 1
            if not args.wait or errors > 5:
                print(f'Could not read the pull request: {error}', file=sys.stderr)
                return 1
            status = None
        if status and (not args.wait or not status.waiting):
            break
        if time.monotonic() >= deadline:
            break
        time.sleep(args.interval)
    if status is None:
        return 1
    print('\n'.join(status.facts))
    print(f'\nNEXT: {status.next}')
    return 3 if args.wait and status.waiting else 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
