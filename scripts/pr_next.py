#!/usr/bin/env python3
"""Say what a pull request needs next, and optionally wait until it needs something.

    python3 scripts/pr_next.py 1234
    python3 scripts/pr_next.py 1234 --wait          # returns when there is something to do
    python3 scripts/pr_next.py 1234 --reply PRRT_x "Fixed in abc123." --resolve

It follows the order this repository needs: Copilot reviews the head, every
thread is answered, `ready-for-ci` goes on that head, CI passes, the merge queue
merges. The queue can drop a pull request without a comment; this notices and
names the failed run. It reads only, apart from --reply and --resolve.

Exit status: 0 merged, or something for you to do; 3 still waiting when --timeout ran out.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import json
import subprocess
import sys
import time

COPILOT = 'copilot-pull-request-reviewer'
QUERY = '''
query($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      title url state isDraft headRefName headRefOid mergeable createdAt
      autoMergeRequest { enabledAt }
      mergeQueueEntry { state position }
      labels(first: 20) { nodes { name } }
      reviews(last: 60) { nodes { author { login } state submittedAt commit { oid } } }
      reviewThreads(first: 100) { nodes {
        id isResolved path line
        comments(first: 30) { nodes { author { login } body } }
      } }
      commits(last: 1) { nodes { commit { committedDate statusCheckRollup { contexts(first: 100) { nodes {
        __typename
        ... on CheckRun { name status conclusion detailsUrl checkSuite { workflowRun { workflow { name } } } }
      } } } } } }
      timelineItems(last: 5, itemTypes: [REMOVED_FROM_MERGE_QUEUE_EVENT]) { nodes {
        ... on RemovedFromMergeQueueEvent { createdAt reason }
      } }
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
    owner, repo = json.loads(gh('repo', 'view', '--json', 'nameWithOwner'))['nameWithOwner'].split('/')
    data = json.loads(gh(
        'api', 'graphql', '-f', f'query={QUERY}', '-F', f'owner={owner}', '-F', f'repo={repo}', '-F', f'number={number}'))
    return data['data']['repository']['pullRequest']


def failed_queue_run(number: int) -> dict | None:
    runs = json.loads(gh('run', 'list', '--event', 'merge_group', '--limit', '40', '--json',
                         'databaseId,headBranch,conclusion,url,createdAt'))
    return next((run for run in runs if f'/pr-{number}-' in run['headBranch'] and run['conclusion'] == 'failure'), None)


def ci_state(pr: dict) -> tuple[str, list[str]]:
    """The state of the required `CI` check on the head, and the names of failed checks. Previews don't count."""
    rollup = pr['commits']['nodes'][0]['commit']['statusCheckRollup'] if pr['commits']['nodes'] else None
    checks = [item for item in (rollup or {'contexts': {'nodes': []}})['contexts']['nodes'] if item.get('name')]
    checks = [item for item in checks if workflow(item) == 'CI']
    failed = [f'{c["name"]} {c["detailsUrl"]}' for c in checks if c['conclusion'] in ('FAILURE', 'TIMED_OUT', 'STARTUP_FAILURE')]
    gate = [check for check in checks if check['name'] == 'CI']
    if any(check['conclusion'] == 'SUCCESS' for check in gate) and all(check['status'] == 'COMPLETED' for check in gate):
        return 'passed', []
    # Without the label, the gate itself reports a failure. That is not a failed test.
    if [name for name in failed if not name.startswith('CI ')]:
        return 'failed', failed
    return ('running' if any(check['status'] != 'COMPLETED' for check in checks) else 'not started'), []


def workflow(check: dict) -> str:
    return (((check.get('checkSuite') or {}).get('workflowRun') or {}).get('workflow') or {}).get('name', '')


def assess(pr: dict, number: int, queue_run: dict | None = None) -> Status:
    head = pr['headRefOid']
    facts = [f'#{number} {pr["title"]}', f'head {head[:9]}']
    if pr['state'] == 'MERGED':
        return Status(False, 'Merged. Nothing left to do.', facts)
    if pr['state'] != 'OPEN':
        return Status(False, 'The pull request is closed.', facts)
    if pr['isDraft']:
        return Status(False, 'It is a draft, which Copilot does not review. Run `gh pr ready` when it is done.', facts)
    if pr['mergeable'] == 'CONFLICTING':
        return Status(False, 'It conflicts with main. Merge origin/main into the branch and push.', facts)

    reviewed = any(r['commit'] and r['commit']['oid'] == head and (r['author'] or {}).get('login') == COPILOT
                   for r in pr['reviews']['nodes'])
    threads = [thread for thread in pr['reviewThreads']['nodes'] if not thread['isResolved']]
    ci, failed = ci_state(pr)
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
                             '--reply THREAD "TEXT" --resolve.', facts)
    if ci == 'failed':
        return Status(False, 'CI failed:\n' + '\n'.join(failed), facts)
    if ci == 'running':
        return Status(True, 'CI is running.', facts)
    if 'ready-for-ci' in [label['name'] for label in pr['labels']['nodes']]:
        return Status(True, 'ready-for-ci is set, and CI should start in a moment. If it has not after five minutes, remove '
                            'the label and add it again.', facts)
    if ci == 'not started':
        if not reviewed:
            return Status(True, 'Wait for Copilot to review this head. `ready-for-ci` now would test a commit that its '
                                'comments may replace.', facts)
        return Status(False, f'Reviewed, nothing open. If you are to merge it, start CI: gh pr edit {number} --add-label ready-for-ci', facts)
    removed = pr['timelineItems']['nodes']
    if removed and not pr['autoMergeRequest']:
        facts.append(f'the merge queue dropped it at {removed[-1]["createdAt"]}: {removed[-1].get("reason") or "no reason given"}')
        if queue_run:
            facts.append(f'failed queue run: {queue_run["url"]}\n  gh run view {queue_run["databaseId"]} --log-failed')
        return Status(False, 'Read the failed queue run. Fix the cause, or queue it again if the cause was not this change: '
                             f'gh pr merge {number} --merge --auto', facts)
    if pr['autoMergeRequest']:
        return Status(True, 'CI passed and auto-merge is on. It should enter the merge queue.', facts)
    return Status(False, f'CI passed. If you are to merge it: gh pr merge {number} --merge --auto', facts)


def look(number: int) -> Status:
    pr = fetch(number)
    # A removal from before the last commit was about another version of the change.
    since = pr['commits']['nodes'][0]['commit']['committedDate'] if pr['commits']['nodes'] else ''
    pr['timelineItems']['nodes'] = [item for item in pr['timelineItems']['nodes'] if item['createdAt'] > since]
    dropped = pr['state'] == 'OPEN' and pr['timelineItems']['nodes'] and not pr['mergeQueueEntry']
    return assess(pr, number, failed_queue_run(number) if dropped else None)


def answer(thread: str, text: str | None, resolve: bool) -> None:
    if text:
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
    parser.add_argument('--reply', nargs=2, metavar=('THREAD', 'TEXT'), help='answer a review thread')
    parser.add_argument('--resolve', action='store_true', help='with --reply: also resolve the thread')
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding='utf-8')
    if args.reply:
        answer(args.reply[0], args.reply[1], args.resolve)
        print(f'Answered {args.reply[0]}' + (' and resolved it.' if args.resolve else '.'))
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
