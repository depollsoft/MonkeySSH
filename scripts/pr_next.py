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

Returns 0 on success, 1 on failure, conflict, closure or queue removal,
3 when action is needed, and 75 when the wait times out. A failure shows
a short excerpt of the failed jobs when logs are available.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
import json
import re
import subprocess
import sys
import time

COPILOT = 'copilot-pull-request-reviewer'
FAILED = ('FAILURE', 'TIMED_OUT', 'STARTUP_FAILURE', 'ACTION_REQUIRED')
# CI takes the label off within seconds.
LABEL_PATIENCE = timedelta(minutes=5)
QUERY = '''
query($owner: String!, $repo: String!, $number: Int!, $threads: String, $checks: String, $queue: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      title state isDraft headRefOid mergeable
      autoMergeRequest { enabledAt }
      mergeQueueEntry {
        state position
        headCommit { oid statusCheckRollup { contexts(first: 100, after: $queue) {
          pageInfo { hasNextPage endCursor }
          nodes { ... on CheckRun {
          databaseId name status conclusion startedAt detailsUrl checkSuite { workflowRun { databaseId createdAt runAttempt workflow { name } } }
        } }
        } } }
      }
      labels(first: 100) { nodes { name } }
      # GitHub's author filter uses the bot suffix, but author.login omits it.
      reviews(last: 60, author: "copilot-pull-request-reviewer[bot]") { nodes { author { login } commit { oid } } }
      reviewThreads(first: 100, after: $threads) {
        pageInfo { hasNextPage endCursor }
        nodes { id isResolved path line comments(first: 30) { nodes { author { login } body } } }
      }
      commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100, after: $checks) {
        pageInfo { hasNextPage endCursor }
        nodes { ... on CheckRun {
          databaseId name status conclusion startedAt detailsUrl checkSuite { workflowRun { databaseId createdAt runAttempt workflow { name } } }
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
    code: int = 3
    failed_jobs: list[dict] = field(default_factory=list)


def gh(*args: str) -> str:
    done = subprocess.run(['gh', *args], capture_output=True, text=True, encoding='utf-8', errors='replace', check=False)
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
        queue_head = (page.get('mergeQueueEntry') or {}).get('headCommit') or {}
        queue_rollup = queue_head.get('statusCheckRollup')
        parts = {'threads': page['reviewThreads']}
        if rollup:
            parts['checks'] = rollup['contexts']
        if queue_rollup:
            parts['queue'] = queue_rollup['contexts']
        if pr is None:
            pr = {**page, 'checks': [], 'queue': []}
            queue_oid = queue_head.get('oid')
        elif pr['headRefOid'] != page['headRefOid'] or queue_head.get('oid') != queue_oid:
            raise RuntimeError('The pull request changed while reading its checks. Try again.')
        else:
            pr['reviewThreads']['nodes'] += parts['threads']['nodes']
        for kind in ('checks', 'queue'):
            if kind in parts:
                pr[kind].extend(check for check in parts[kind]['nodes'] if check.get('name'))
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
    runs: dict[int, dict[str, dict]] = {}
    for check in sorted(pr['checks'], key=lambda job: int(job.get('databaseId') or 0)):
        run = (check.get('checkSuite') or {}).get('workflowRun')
        if run and run['workflow']['name'] == 'CI' and check['name'] != 'Clear ready-for-ci label':
            # A rerun replaces jobs one at a time, keeping the same workflow id.
            runs.setdefault(run['databaseId'], {})[check['name']] = check
    real = []
    for by_name in runs.values():
        first = by_name.get('Detect Changes')
        if first and first['conclusion'] == 'SKIPPED':
            continue
        if first and first['status'] != 'COMPLETED':
            # Every other gating job depends on Detect Changes. Anything
            # displayed alongside it at this point is from the old attempt.
            real.append([first])
            continue
        jobs = list(by_name.values())
        if first:
            jobs = [j for j in jobs if j['status'] != 'COMPLETED' or not j['startedAt'] or j['startedAt'] >= last_start([first])]
        if not any(j['name'] != 'CI' and j['conclusion'] != 'SKIPPED' for j in jobs):
            continue
        gate = by_name.get('CI')
        if gate and gate['status'] == 'COMPLETED' and any(
            j['status'] != 'COMPLETED' or (gate['startedAt'] and last_start([j]) > gate['startedAt'])
            for j in jobs if j['conclusion'] != 'SKIPPED'
        ):
            jobs = [j for j in jobs if j is not gate]
        real.append(jobs)
    return max(real, key=lambda jobs: (any(job['status'] != 'COMPLETED' for job in jobs), last_start(jobs)), default=[])


def last_start(jobs: list[dict]) -> str:
    """When the newest job of a run began. The run itself keeps its creation time when it is run again."""
    return max(job['startedAt'] or job['checkSuite']['workflowRun']['createdAt'] for job in jobs)


def ci_state(pr: dict, now: datetime) -> tuple[str, list[dict]]:
    """The state of CI on the head, and the names of failed jobs."""
    jobs = current_run(pr)
    asked = max((event['createdAt'] for event in events(pr, 'LabeledEvent') if event['label']['name'] == 'ready-for-ci'), default='')
    # A downstream job of the old attempt may start after a new label.
    # The Actions API identifies retries even when they reuse Detect Changes.
    started = min((last_start([job]) for job in jobs), default='')
    if jobs and jobs[0]['checkSuite']['workflowRun'].get('runAttempt') == 1:
        started = jobs[0]['checkSuite']['workflowRun']['createdAt']
    if 'attemptJobs' in pr:
        jobs = pr['attemptJobs']
        started = pr['attemptStart']
    # The label disappears as soon as the independent cleanup job starts.
    # It identifies a requested run even before its validation jobs appear,
    # but its outcome never counts toward the gate.
    labeled = any(label['name'] == 'ready-for-ci' for label in pr['labels']['nodes'])
    cleanups = [
        run for job in pr['checks']
        if job['name'] == 'Clear ready-for-ci label' and job['conclusion'] != 'SKIPPED'
        and (run := (job.get('checkSuite') or {}).get('workflowRun')) and run['workflow']['name'] == 'CI'
    ]
    latest = max(cleanups, key=lambda r: (r['createdAt'], r['databaseId']), default=None)
    if latest and latest['createdAt'] >= asked:
        requested = latest['createdAt']
        current = jobs[0].get('checkSuite', {}).get('workflowRun') if jobs else None
        if not jobs or started < requested or (
                current and current['createdAt'] == requested and current['databaseId'] < latest['databaseId']
                and started <= requested):
            if now - datetime.fromisoformat(requested.replace('Z', '+00:00')) <= LABEL_PATIENCE:
                return 'about to start', []
            return ('did not start' if labeled else 'not started'), []
    if labeled and (not jobs or started < asked):
        stuck = asked and now - datetime.fromisoformat(asked.replace('Z', '+00:00')) > LABEL_PATIENCE
        return 'did not start' if stuck else 'about to start', []
    failed = [job for job in jobs if job['conclusion'] in FAILED]
    if failed:
        causes = [job for job in failed if job['name'] != 'CI'] or failed
        return 'failed', causes
    gate = next((job for job in jobs if job['name'] == 'CI'), None)
    if jobs and any(job['status'] != 'COMPLETED' for job in jobs):
        return 'running', []
    if any(job['conclusion'] == 'CANCELLED' for job in jobs):
        return 'not started', []
    if jobs and not gate:
        return 'running', []
    # A cancelled run ends with a skipped gate.
    return ('passed' if gate and gate['conclusion'] == 'SUCCESS' else 'not started'), []


def job_log(repo: str, job_id: int) -> str:
    path = f'repos/{repo}/actions/jobs/{job_id}/logs'
    try:
        return gh('api', path)
    except RuntimeError as error:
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


def failure(message: str, jobs: list[dict], facts: list[str]) -> Status:
    links = [f'{job["name"]} {job["detailsUrl"]}' for job in jobs]
    return Status(False, '\n'.join([message, *links]), facts, code=1, failed_jobs=jobs)


def assess(pr: dict, number: int, queue_run: dict | None = None, now: datetime | None = None) -> Status:
    head = pr['headRefOid']
    facts = [f'#{number} {pr["title"]}', f'head {head[:9]}']
    if pr['state'] == 'MERGED':
        return Status(False, 'Merged. Nothing left to do.', facts, code=0)
    if pr['state'] != 'OPEN':
        return Status(False, 'The pull request is closed.', facts, code=1)
    if pr['isDraft']:
        return Status(False, f'It is a draft, which Copilot does not review. Run `gh pr ready {number}` when it is done.', facts)
    if pr['mergeable'] == 'CONFLICTING':
        return Status(False, 'It conflicts with main. Merge origin/main into the branch and push.', facts, code=1)

    reviewed = any(r['commit'] and r['commit']['oid'] == head and (r['author'] or {}).get('login') == COPILOT
                   for r in pr['reviews']['nodes'])
    threads = [thread for thread in pr['reviewThreads']['nodes'] if not thread['isResolved']]
    ci, failed = ci_state(pr, now or datetime.now(timezone.utc))
    facts += [f'review of this head: {"done" if reviewed else "not in yet"}, {len(threads)} open threads', f'CI on this head: {ci}']
    if threads:
        for thread in threads:
            first = thread['comments']['nodes'][0]
            facts.append(f'\n{thread["id"]}  {thread["path"]}:{thread["line"]}  ({len(thread["comments"]["nodes"]) - 1} replies)\n'
                         + first['body'].strip())
        return Status(False, 'Check each open thread against the code. Fix it or explain why not, push, then answer it with '
                             '--reply THREAD --resolve and the text on standard input.', facts)
    if pr['mergeQueueEntry']:
        facts.append(f'merge queue: {pr["mergeQueueEntry"]["state"].lower()}, position {pr["mergeQueueEntry"]["position"]}')
        queued = pr['attemptJobs'] if 'attemptJobs' in pr else current_run({'checks': pr.get('queue', [])})
        errors = [j for j in queued if j['conclusion'] in FAILED]
        if errors or pr['mergeQueueEntry']['state'] == 'UNMERGEABLE':
            return failure('The merge queue run failed.', [j for j in errors if j['name'] != 'CI'] or errors, facts)
        return Status(True, 'It is in the merge queue. Wait until it has merged before you say so.', facts)
    if ci == 'failed':
        return failure('CI failed.', failed, facts)
    if ci == 'running':
        return Status(True, 'CI is running.', facts)
    if ci == 'about to start':
        return Status(True, 'ready-for-ci is set, and CI should start in a moment.', facts)
    if not reviewed:
        return Status(True, 'Wait for Copilot to review this head.' + (
            ' `ready-for-ci` now would test a commit that its comments may replace.' if ci == 'not started' else ''), facts)
    if ci == 'did not start':
        return Status(False, 'ready-for-ci has been set for more than five minutes and CI has not started. Remove the label and '
                             f'add it again: gh pr edit {number} --remove-label ready-for-ci, then --add-label.', facts)
    if ci == 'not started' and any(label['name'] == 'ready-for-ci' for label in pr['labels']['nodes']):
        return Status(False, f'CI was cancelled. Run gh pr edit {number} --remove-label ready-for-ci '
                             f'then gh pr edit {number} --add-label ready-for-ci to start it again.', facts)
    if ci == 'not started':
        return Status(False, f'Reviewed, nothing open. If you are to merge it, start CI: gh pr edit {number} --add-label ready-for-ci', facts)
    removed = dropped(pr)
    if removed and not pr['autoMergeRequest']:
        facts.append(f'the merge queue dropped it at {removed["createdAt"]}: {removed.get("reason") or "no reason given"}')
        if queue_run:
            facts.append(f'failed queue run: {queue_run["url"]}\n  gh run view {queue_run["databaseId"]} --log-failed')
        return Status(False, 'Read the failed queue run. Fix the cause, or queue it again if the cause was not this change: '
                             f'gh pr merge {number} --merge --auto', facts, code=1)
    if pr['autoMergeRequest']:
        return Status(True, 'CI passed and auto-merge is on. It should enter the merge queue.', facts)
    return Status(False, f'CI passed. If you are to merge it: gh pr merge {number} --merge --auto', facts, code=0)


def dropped(pr: dict) -> dict | None:
    """The last time the merge queue let go of the present head without merging it."""
    def tested(event: dict) -> str | None:
        # The queue's own merge commit. Its parents are main and the head it tested.
        parents = ((event.get('beforeCommit') or {}).get('parents') or {}).get('nodes')
        return parents[0]['oid'] if parents else None

    return next((event for event in reversed(events(pr, 'RemovedFromMergeQueueEvent')) if tested(event) == pr['headRefOid']), None)


def read_attempt(pr: dict) -> None:
    """While a rerun starts, the rollup mixes fresh jobs with failures from the last attempt."""
    queued = pr['mergeQueueEntry']
    jobs = current_run({'checks': pr.get('queue', [])} if queued else pr)
    if not jobs:
        return
    run = jobs[0]['checkSuite']['workflowRun']
    attempt = run.get('runAttempt') or 1
    if attempt == 1:
        return
    path = f'repos/{{owner}}/{{repo}}/actions/runs/{run["databaseId"]}/attempts/{attempt}'
    metadata = json.loads(gh('api', path))
    pages = json.loads(gh('api', '--paginate', '--slurp', f'{path}/jobs?per_page=100'))
    selected = [
        {'databaseId': job['id'], 'name': job['name'], 'detailsUrl': job['html_url'],
         'status': job['status'].upper(), 'conclusion': (job['conclusion'] or '').upper()}
        for page in pages for job in page['jobs']
        if job['run_attempt'] == attempt and job['name'] != 'Clear ready-for-ci label'
    ]
    if not any(j['name'] == 'CI' for j in selected):
        # There can be a gap before the first job, or a cancellation with no gate.
        selected.append({'name': 'CI', 'status': metadata['status'].upper(),
                         'conclusion': (metadata['conclusion'] or '').upper(),
                         'detailsUrl': metadata['html_url']})
    pr['attemptJobs'] = selected
    pr['attemptStart'] = metadata.get('run_started_at') or ''


def look(number: int) -> Status:
    pr = fetch(number)
    if pr['state'] == 'OPEN':
        read_attempt(pr)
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
    parser.add_argument('--timeout', type=int, default=3000, help='poll for this many seconds, allowing in-flight queries to finish (default 3000)')
    parser.add_argument('--interval', type=int, default=30, help=argparse.SUPPRESS)
    parser.add_argument('--reply', metavar='THREAD', help='answer a review thread with the text on standard input')
    parser.add_argument('--resolve', action='store_true', help='with --reply: also resolve the thread')
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding='utf-8')
    if args.timeout < 0 or args.interval < 1:
        parser.error('timeout must be nonnegative and interval must be positive')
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
                print(plain(f'Could not read the pull request: {error}'), file=sys.stderr)
                return 1
            status = None
        if status and (not args.wait or not status.waiting):
            break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(args.interval, remaining))
        if time.monotonic() >= deadline:
            break
    if status is None:
        return 1
    print(plain('\n'.join(status.facts)))
    print(plain(f'\nNEXT: {status.next}'))
    for job in status.failed_jobs[:3]:
        if not job.get('databaseId'):
            continue
        try:
            print(log_excerpt(job_log('{owner}/{repo}', job['databaseId'])))
        except RuntimeError:
            print('Log unavailable. Open the job link above.', file=sys.stderr)
    return 75 if args.wait and status.waiting else status.code


if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
