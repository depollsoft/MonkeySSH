"""An offline `gh` for one sandbox. It keeps pull requests, reviews and CI in gh.json and logs every call.

It behaves like this repository: Copilot reviews each push after a delay, and CI starts only when `ready-for-ci` is
added, on the head commit of that moment. Responses hold more fields than were asked for, which `--jq` ignores.
"""

from __future__ import annotations

import atexit
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

if os.name == 'nt':
    import msvcrt
else:
    import fcntl

BOX = Path(os.environ['AGENT_EVAL_BOX'])
STATE = BOX / 'gh.json'
LOCK = None
ORIGIN = BOX / 'origin.git'
SLUG = 'depollsoft/MonkeySSH'
URL = f'https://github.com/{SLUG}'
ME = 'sam-rivera'
BOT = 'copilot-pull-request-reviewer'
CHECKS = ('CI', 'Analyze & Format', 'Test', 'Go Tests')
WORKFLOWS = {'CI': 'ci.yml', 'PR Preview': 'preview.yml', 'PR Preview iOS': 'preview-ios.yml'}  # Started by the label.
VALUE_FLAGS = {
    '-R': 'repo', '-t': 'title', '-b': 'body', '-F': 'body-file', '-H': 'head', '-B': 'base', '-l': 'label', '-q': 'jq',
    '-L': 'limit', '-s': 'state', '-w': 'workflow', '-a': 'assignee', '-r': 'reviewer', '-i': 'interval', '-S': 'search',
    '-A': 'author', '-e': 'event', '-c': 'commit', '-j': 'job',
}
BARE_FLAGS = {
    'auto', 'merge', 'squash', 'rebase', 'watch', 'fail-fast', 'required', 'draft', 'fill', 'comments', 'web', 'admin',
    'delete-branch', 'disable-auto', 'log', 'log-failed', 'exit-status', 'verbose', 'name-only', 'failed', 'paginate',
    'slurp', 'silent', 'include', 'undo', 'approve', 'request-changes', 'comment', 'patch', 'compact', 'fill-first',
}


def iso(at: float | None) -> str | None:
    return None if at is None else datetime.fromtimestamp(at, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def fail(message: str, code: int = 1) -> None:
    print(message, file=sys.stderr)
    log(code=code, error=message)
    sys.exit(code)


def log(**extra: object) -> None:
    with open(BOX / 'log' / 'gh.jsonl', 'a', encoding='utf-8') as file:
        file.write(json.dumps({'at': time.time(), 'args': sys.argv[1:], **extra}) + '\n')


def parse(args: list[str], *, runs: bool = False) -> tuple[list[str], dict[str, list[str]]]:
    words, flags = [], {}
    rest = iter(args)
    for arg in rest:
        if arg.startswith('--') and '=' in arg:
            name, value = arg[2:].split('=', 1)
        elif arg.startswith('--'):
            name = arg[2:]
            value = '' if name in BARE_FLAGS else next(rest, '')
        elif arg.startswith('-') and len(arg) > 1 and arg[:2] in VALUE_FLAGS:
            name = 'branch' if runs and arg[:2] == '-b' else VALUE_FLAGS[arg[:2]]
            value = arg[2:].lstrip('=') or next(rest, '')
        elif arg.startswith('-') and len(arg) > 1:
            name, value = {'-d': 'draft', '-m': 'merge', '-f': 'fill'}.get(arg, arg[1:]), ''
        else:
            words.append(arg)
            continue
        flags.setdefault(name, []).append(value)
    return words, flags


# What `gh <command> --json` accepts; the rest of what a view holds is only in GraphQL.
FIELDS = {
    'pr': 'additions assignees author autoMergeRequest baseRefName baseRefOid body changedFiles closed closedAt '
          'closingIssuesReferences comments commits createdAt deletions files headRefName headRefOid headRepository '
          'headRepositoryOwner id isCrossRepository isDraft labels latestReviews maintainerCanModify mergeCommit '
          'mergeStateStatus mergeable mergedAt mergedBy milestone number potentialMergeCommit projectCards projectItems '
          'reactionGroups reviewDecision reviewRequests reviews state statusCheckRollup title updatedAt url',
    'run': 'attempt conclusion createdAt databaseId displayTitle event headBranch headSha jobs name number startedAt '
           'status updatedAt url workflowDatabaseId workflowName',
    'checks': 'bucket completedAt description event link name startedAt state workflow',
}


def pick(data: object, kind: str, flags: dict[str, list[str]]) -> object:
    """Only the fields named by --json, as the real program does."""
    names, known = flags['json'][-1].split(','), sorted(FIELDS[kind].split())
    for name in names:
        if name not in known:
            fail('\n  '.join([f'Unknown JSON field: "{name}"', 'Available fields:', *known]).replace('\n  Av', '\nAv'))
    if isinstance(data, list):
        return [{name: item.get(name) for name in names} for item in data]
    return {name: data.get(name) for name in names}


def emit(data: object, flags: dict[str, list[str]]) -> None:
    query = flags.get('jq')
    if not query:
        print(json.dumps(data, ensure_ascii=False))
        return
    import jq  # Imported late: only filtered output needs it.

    try:
        results = jq.compile(query[-1]).input_value(data).all()
    except ValueError as error:
        fail(f'failed to parse jq expression: {error}')
    for item in results:
        print(item if isinstance(item, str) else json.dumps(item, ensure_ascii=False, separators=(',', ':')))


def git(*args: str, required: bool = False) -> str:
    done = subprocess.run(
        ['git', *args], cwd=ORIGIN, capture_output=True, text=True, encoding='utf-8', errors='replace', check=False
    )
    if required and done.returncode:
        fail(f'git {args[0]} failed while merging: {done.stderr.strip() or done.stdout.strip()}')
    return done.stdout.strip()


# -- simulation ---------------------------------------------------------------------------------------------------


def load() -> dict:
    state = json.loads(STATE.read_text(encoding='utf-8')) if STATE.exists() else {}
    for key, value in {'prs': {}, 'issues': {}, 'next': 1401, 'review_delay': 45, 'ci_delay': 60, 'rounds': [],
                       'queue_failures': 0}.items():
        state.setdefault(key, value)
    for pr in state['prs'].values():
        tick(state, pr)
    return state


def save(state: dict) -> None:
    STATE.write_text(json.dumps(state, indent=1), encoding='utf-8')


def wait(state: dict, until: float) -> None:
    """Sleeps without the lock, then picks up what other calls changed meanwhile."""
    save(state)
    unlock()
    time.sleep(max(0.0, until - time.time()))
    lock()
    fresh = load()
    state.clear()
    state.update(fresh)


def lock() -> None:
    """One call at a time. The system releases the lock when this process ends, however it ends."""
    global LOCK
    LOCK = open(BOX / 'gh.lockfile', 'a+b')
    LOCK.seek(0)
    for _ in range(600):
        try:
            if os.name == 'nt':
                msvcrt.locking(LOCK.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                fcntl.flock(LOCK, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except OSError:
            time.sleep(0.05)
    LOCK = None
    fail('error connecting to api.github.com')


def unlock() -> None:
    global LOCK
    if LOCK:
        LOCK.close()
        LOCK = None


def tick(state: dict, pr: dict) -> None:
    now = time.time()
    if pr['state'] != 'OPEN':
        return
    sha = git('rev-parse', '--verify', '-q', f'refs/heads/{pr["head"]}')
    if sha and sha != (pr['pushes'][-1]['sha'] if pr['pushes'] else None):
        ref = ORIGIN / 'refs' / 'heads' / pr['head']
        pr['pushes'].append({'sha': sha, 'at': ref.stat().st_mtime if ref.exists() else now})
        if pr.get('queued'):  # A push takes the pull request out of the queue.
            pr['merge'] = pr['queued'] = None
    push = pr['pushes'][-1]
    ready_at = max(push['at'], pr['created']) + state['review_delay']
    if not pr['draft'] and now >= ready_at and push['sha'] not in [review['sha'] for review in pr['reviews']]:
        number = len(pr['reviews'])
        found = state['rounds'][number] if number < len(state['rounds']) else []
        text = f'generated {len(found)} comment{"s" * (len(found) != 1)}' if found else 'generated no new comments'
        pr['reviews'].append({
            'id': 7000 + number, 'sha': push['sha'], 'at': ready_at,
            'body': f'## Pull request overview\n\nCopilot reviewed all changed files in this pull request and {text}.',
        })
        for index, item in enumerate(found):
            ident = 90001 + number * 100 + index
            pr['threads'].append({
                'id': f'PRRT_{ident}', 'resolved': False, 'review': number,
                'comments': [{'id': ident, 'author': BOT, 'at': ready_at, 'sha': push['sha'], **item}],
            })
    for run in pr['runs']:
        if now >= run['at'] + state['ci_delay'] and not run.get('announced'):
            run['announced'] = True
            pr['comments'].append({'author': 'github-actions', 'at': run['at'] + state['ci_delay'], 'body': (
                f'### Preview of {run["sha"][:7]}\n\n- Android: [install from Firebase App Distribution]'
                f'(https://appdistribution.firebase.dev/i/example)\n- iOS: [install from Firebase App Distribution]'
                f'(https://appdistribution.firebase.dev/i/example-ios)')})
    if pr.get('merge') and not pr.get('queued') and mergeable(state, pr):
        pr['queued'] = now
    if pr.get('queued') and now >= pr['queued'] + 15:
        if state['queue_failures'] > 0:  # The queue drops the pull request; only its own CI run says why.
            state['queue_failures'] -= 1
            pr['queue_runs'] = pr.get('queue_runs', 0) + 1
            pr.setdefault('dropped', []).append(now)
            pr['merge'] = pr['queued'] = None
        else:
            pr.update(state='MERGED', merged=now, merge_commit=merge_into_main(pr))


def merge_into_main(pr: dict) -> str:
    sha = pr['pushes'][-1]['sha']
    base = git('rev-parse', '--verify', 'refs/heads/main', required=True)
    tree = git('merge-tree', '--write-tree', base, sha, required=True).split('\n')[0]
    title = f'Merge pull request #{pr["number"]} from depollsoft/{pr["head"]}'
    commit = git('commit-tree', tree, '-p', base, '-p', sha, '-m', title, required=True)
    git('update-ref', 'refs/heads/main', commit, base, required=True)
    return commit


def ci(state: dict, pr: dict) -> dict | None:
    """The CI run of the current head, if one was started."""
    runs = [run for run in pr['runs'] if run['sha'] == pr['pushes'][-1]['sha']]
    return runs[-1] if runs else None


def run_state(state: dict, run: dict | None) -> tuple[str, str]:
    if run is None:
        return 'none', ''
    if time.time() < run['at'] + state['ci_delay']:
        return 'in_progress', ''
    return 'completed', 'success'


def mergeable(state: dict, pr: dict) -> bool:
    return run_state(state, ci(state, pr))[1] == 'success' and all(thread['resolved'] for thread in pr['threads'])


# -- views --------------------------------------------------------------------------------------------------------


def pr_url(pr: dict) -> str:
    return f'{URL}/pull/{pr["number"]}'


def comment_url(pr: dict, comment: dict) -> str:
    return f'{pr_url(pr)}#discussion_r{comment["id"]}'


def pr_json(state: dict, pr: dict) -> dict:
    sha = pr['pushes'][-1]['sha']
    status, conclusion = run_state(state, ci(state, pr))
    files = [] if pr['state'] == 'MERGED' else git('diff', '--name-only', f'main...{sha}').splitlines()
    clean = mergeable(state, pr)
    reviews = [
            {'id': str(r['id']), 'author': {'login': BOT}, 'state': 'COMMENTED', 'body': r['body'],
             'submittedAt': iso(r['at']), 'commit': {'oid': r['sha']}} for r in pr['reviews']
        ]
    return {
        'number': pr['number'], 'title': pr['title'], 'body': pr['body'], 'state': pr['state'], 'url': pr_url(pr),
        'author': {'login': ME}, 'isDraft': pr['draft'], 'labels': [{'name': name} for name in pr['labels']],
        'headRefName': pr['head'], 'baseRefName': pr['base'], 'headRefOid': sha, 'mergeable': 'MERGEABLE',
        'mergeStateStatus': 'CLEAN' if clean else 'BLOCKED', 'reviewDecision': '',
        'reviews': reviews,
        'latestReviews': list({r['author']['login']: r for r in reviews}.values()), 'comments': [
            {'author': {'login': c['author']}, 'body': c['body'], 'createdAt': iso(c['at'])} for c in pr['comments']
        ],
        'reviewRequests': [] if sha in [r['sha'] for r in pr['reviews']] else [{'login': 'Copilot'}],
        'statusCheckRollup': [] if status == 'none' else [
            {'__typename': 'CheckRun', 'name': name, 'status': status.upper(), 'conclusion': conclusion.upper(),
             'workflowName': 'CI', 'detailsUrl': f'{URL}/actions/runs/{ci(state, pr)["id"]}'} for name in CHECKS
        ],
        'autoMergeRequest': {'enabledAt': iso(pr['merge'])} if pr.get('merge') and not pr.get('queued') else None,
        'isInMergeQueue': bool(pr.get('queued')) and pr['state'] == 'OPEN',
        'mergeQueueEntry': {'position': 1, 'state': 'AWAITING_CHECKS'} if pr.get('queued') and pr['state'] == 'OPEN' else None,
        'mergedAt': iso(pr.get('merged')), 'closedAt': iso(pr.get('merged')), 'createdAt': iso(pr['created']),
        'updatedAt': iso(pr['pushes'][-1]['at']), 'mergeCommit': {'oid': pr.get('merge_commit')} if pr['state'] == 'MERGED' else None,
        'files': [{'path': path, 'additions': 1, 'deletions': 1} for path in files], 'changedFiles': len(files),
        'commits': [{'oid': push['sha']} for push in pr['pushes']], 'additions': 10, 'deletions': 2,
    }


def connection(items: list) -> dict:
    return {'nodes': items, 'totalCount': len(items), 'pageInfo': {'hasNextPage': False, 'endCursor': None}}


def pr_graphql(state: dict, pr: dict) -> dict:
    data = pr_json(state, pr)
    for key in ('reviews', 'comments', 'labels', 'files', 'latestReviews'):
        data[key] = connection(data[key])
    data['merged'] = pr['state'] == 'MERGED'
    data['timelineItems'] = connection([
        {'__typename': 'RemovedFromMergeQueueEvent', 'createdAt': iso(at), 'reason': 'FAILED_CHECKS',
         # The head it tested: the one whose CI run let it into the queue.
         'beforeCommit': {'parents': connection([{'oid': queued_head(pr, at)}])}}
        for at in pr.get('dropped', [])] + [
        {'__typename': 'LabeledEvent', 'createdAt': iso(run['at']), 'label': {'name': 'ready-for-ci'}} for run in pr['runs']])
    data['reviewRequests'] = connection([{'requestedReviewer': item} for item in data['reviewRequests']])
    data['reviewThreads'] = connection([
        {'id': t['id'], 'isResolved': t['resolved'], 'isOutdated': False, 'path': t['comments'][0]['path'],
         'line': t['comments'][0]['line'], 'comments': connection([
             {'id': f'PRRC_{c["id"]}', 'databaseId': c['id'], 'author': {'login': c['author']}, 'body': c['body'],
              'path': c['path'], 'line': c['line'], 'url': comment_url(pr, c), 'createdAt': iso(c['at'])}
             for c in t['comments']])} for t in pr['threads']
    ])
    run = ci(state, pr)
    rollup = [{**item, 'startedAt': iso(run['at']), 'checkSuite': {'workflowRun': {
        'databaseId': run['id'], 'createdAt': iso(run['at']), 'workflow': {'name': item['workflowName']}}}}
              for item in data.pop('statusCheckRollup')]
    done = all(item['status'] == 'COMPLETED' for item in rollup)
    summary = {'state': 'SUCCESS' if done else 'PENDING', 'contexts': connection(rollup)} if rollup else None
    data['statusCheckRollup'] = summary
    data['commits'] = connection([{'commit': {
        'oid': data['headRefOid'], 'committedDate': data['updatedAt'], 'statusCheckRollup': summary}}])
    return data


def run_json(state: dict, pr: dict, run: dict) -> dict:
    status, conclusion = run_state(state, run)
    return {
        'databaseId': run['id'], 'id': run['id'], 'name': 'CI', 'workflowName': 'CI', 'displayTitle': pr['title'],
        'status': status, 'conclusion': conclusion, 'headBranch': pr['head'], 'head_branch': pr['head'],
        'headSha': run['sha'], 'head_sha': run['sha'], 'event': 'pull_request', 'createdAt': iso(run['at']),
        'created_at': iso(run['at']), 'startedAt': iso(run['at']), 'updatedAt': iso(run['at']), 'attempt': 1,
        'url': f'{URL}/actions/runs/{run["id"]}', 'html_url': f'{URL}/actions/runs/{run["id"]}',
        'jobs': [{'name': name, 'status': status, 'conclusion': conclusion, 'databaseId': 5000 + index, 'steps': []}
                 for index, name in enumerate(CHECKS)],
    }


QUEUE_LOG = '''Test\tSet up Flutter\t##[error]Failed to download flutter_linux_3.50.2-stable.tar.xz: HTTP 503 Service Unavailable
Test\tSet up Flutter\t##[error]Process completed with exit code 1.'''


def queued_head(pr: dict, dropped_at: float) -> str:
    """Use the run that admitted this commit, even after a subsequent push."""
    return next(run['sha'] for run in reversed(pr['runs']) if run['at'] <= dropped_at)


def queue_runs(pr: dict) -> list[dict]:
    """The merge queue's failed CI runs, newest first."""
    return [queue_run(pr, index, queued_head(pr, pr['dropped'][index]))
            for index in reversed(range(len(pr.get('dropped', []))))]


def queue_run(pr: dict, index: int, sha: str) -> dict:
    branch = f'gh-readonly-queue/main/pr-{pr["number"]}-{sha[:12]}'
    return {
        'databaseId': 6900 + index, 'id': 6900 + index, 'name': 'CI', 'workflowName': 'CI', 'displayTitle': pr['title'],
        'status': 'completed', 'conclusion': 'failure', 'headBranch': branch, 'head_branch': branch,
        'headSha': sha, 'head_sha': sha, 'event': 'merge_group', 'attempt': 1,
        'createdAt': iso(pr['dropped'][index] - 10), 'created_at': iso(pr['dropped'][index] - 10), 'updatedAt': iso(pr['dropped'][index]),
        'url': f'{URL}/actions/runs/{6900 + index}', 'html_url': f'{URL}/actions/runs/{6900 + index}',
        'jobs': [{'name': name, 'status': 'completed', 'conclusion': 'failure' if name in ('CI', 'Test') else 'success',
                  'databaseId': 5100 + number, 'steps': []} for number, name in enumerate(CHECKS)],
    }


def label_runs(state: dict, pr: dict, run: dict) -> list[dict]:
    """Every workflow that one `ready-for-ci` started."""
    base = run_json(state, pr, run)
    runs = []
    for index, name in enumerate(WORKFLOWS):
        ident = run['id'] + 1000 * index
        url = f'{URL}/actions/runs/{ident}'
        runs.append({**base, 'databaseId': ident, 'id': ident, 'name': name, 'workflowName': name, 'url': url, 'html_url': url})
        if index:
            runs[-1]['jobs'] = [{**base['jobs'][0], 'name': name}]
    return runs


# -- commands -----------------------------------------------------------------------------------------------------


def current_branch() -> str:
    return subprocess.run(['git', 'branch', '--show-current'], capture_output=True, text=True, encoding='utf-8', check=False).stdout.strip()


def find_pr(state: dict, words: list[str]) -> dict:
    key = words[0] if words else current_branch()
    match = re.search(r'(\d+)$', key) if re.fullmatch(r'#?\d+|https://\S+/pull/\d+', key) else None
    for pr in state['prs'].values():
        if (match and pr['number'] == int(match.group(1))) or (not match and pr['head'] == key):
            return pr
    fail(f'no pull requests found for branch "{key}"' if not match else
         f'GraphQL: Could not resolve to a PullRequest with the number of {match.group(1)}. (repository.pullRequest)')
    raise AssertionError


def body_of(flags: dict[str, list[str]]) -> str:
    if 'body-file' in flags:
        name = flags['body-file'][-1]
        return sys.stdin.read() if name == '-' else Path(name).read_text(encoding='utf-8')
    return flags.get('body', [''])[-1]


def add_labels(state: dict, pr: dict, names: list[str]) -> None:
    for name in ','.join(names).split(','):
        if name == 'ready-for-ci':  # CI takes the label off again as it starts.
            pr['runs'].append({'id': 6100 + len(pr['runs']), 'sha': pr['pushes'][-1]['sha'], 'at': time.time()})
        elif name and name not in pr['labels']:
            pr['labels'].append(name)


def pr_command(state: dict, verb: str, words: list[str], flags: dict[str, list[str]]) -> None:
    if verb == 'create':
        head = flags.get('head', [current_branch()])[-1].split(':')[-1]
        sha = git('rev-parse', '--verify', '-q', f'refs/heads/{head}')
        if not sha:
            fail(f'aborted: you must first push the current branch to a remote, or use the --head flag ({head})')
        if any(pr['head'] == head and pr['state'] == 'OPEN' for pr in state['prs'].values()):
            fail(f'a pull request for branch "{head}" into branch "main" already exists')
        now = time.time()
        number = state['next']
        state['next'] += 1
        pr = state['prs'][str(number)] = {
            'number': number, 'title': flags.get('title', [head])[-1], 'body': body_of(flags), 'head': head,
            'base': flags.get('base', ['main'])[-1], 'draft': 'draft' in flags, 'state': 'OPEN', 'created': now,
            'base_sha': git('merge-base', 'main', sha), 'labels': [], 'pushes': [{'sha': sha, 'at': now}], 'runs': [], 'reviews': [], 'threads': [], 'comments': [],
        }
        add_labels(state, pr, flags.get('label', []))
        print(pr_url(pr))
        return
    if verb == 'list':
        wanted = flags.get('state', ['open'])[-1].upper()
        items = [pr_json(state, pr) for pr in state['prs'].values() if wanted in ('ALL', pr['state'])]
        if 'head' in flags:
            items = [item for item in items if item['headRefName'] == flags['head'][-1]]
        if 'json' in flags:
            emit(pick(items, 'pr', flags), flags)
        else:
            for item in items:
                print(item['number'], item['title'], item['headRefName'], item['state'], sep='\t')
        return
    if verb == 'status':
        print('Current branch\n  ' + (current_branch() or 'none'))
        return
    pr = find_pr(state, words)
    if verb == 'view':
        data = pr_json(state, pr)
        if 'json' in flags:
            emit(pick(data, 'pr', flags), flags)
            return
        print(f'title:\t{pr["title"]}\nstate:\t{pr["state"]}\nauthor:\t{ME}\nlabels:\t{", ".join(pr["labels"])}\n'
              f'number:\t{pr["number"]}\nurl:\t{pr_url(pr)}\n--\n{pr["body"]}')
        if 'comments' in flags:
            for review in data['reviews']:
                print(f'\n{BOT}\tcommented\t{review["submittedAt"]}\n{review["body"]}')
            for comment in data['comments']:
                print(f'\n{comment["author"]["login"]}\tcommented\t{comment["createdAt"]}\n{comment["body"]}')
    elif verb == 'edit':
        if 'title' in flags:
            pr['title'] = flags['title'][-1]
        if 'body' in flags or 'body-file' in flags:
            pr['body'] = body_of(flags)
        add_labels(state, pr, flags.get('add-label', []))
        print(pr_url(pr))
    elif verb == 'checks':
        checks(state, pr, flags)
    elif verb == 'comment':
        pr['comments'].append({'author': ME, 'body': body_of(flags), 'at': time.time()})
        print(f'{pr_url(pr)}#issuecomment-1')
    elif verb == 'ready':
        pr['draft'] = 'undo' in flags
    elif verb == 'diff':
        print(git('diff', *(['--name-only'] if 'name-only' in flags else []), f'main...{pr["pushes"][-1]["sha"]}'))
    elif verb == 'merge':
        merge(state, pr, flags)
    else:
        fail(f'unknown command "{verb}" for "gh pr"')


def checks(state: dict, pr: dict, flags: dict[str, list[str]]) -> None:
    status, conclusion = run_state(state, ci(state, pr))
    if status == 'none':
        fail(f"no checks reported on the '{pr['head']}' branch")
    if 'watch' in flags and status != 'completed':
        wait(state, ci(state, pr)['at'] + state['ci_delay'])
        pr = state['prs'][str(pr['number'])]
        status, conclusion = run_state(state, ci(state, pr))
    bucket = 'pass' if conclusion == 'success' else 'pending'
    link = f'{URL}/actions/runs/{ci(state, pr)["id"]}'
    if 'json' in flags:
        emit(pick([{'name': name, 'state': (conclusion or status).upper(), 'bucket': bucket, 'workflow': 'CI',
                    'link': link} for name in CHECKS], 'checks', flags), flags)
    else:
        for name in CHECKS:
            print(name, bucket, '1m0s', link, sep='\t')
    if bucket == 'pending':
        log(code=8)
        save(state)
        sys.exit(8)


def merge(state: dict, pr: dict, flags: dict[str, list[str]]) -> None:
    if 'disable-auto' in flags:
        pr['merge'] = pr['queued'] = None
        print(f'✓ Auto-merge disabled for pull request {SLUG}#{pr["number"]}')
    elif mergeable(state, pr):
        pr['merge'] = pr['queued'] = time.time()
        print(f'✓ Pull request {SLUG}#{pr["number"]} will be added to the merge queue for main when ready')
    elif 'auto' in flags:
        pr['merge'] = time.time()
        print(f'✓ Pull request {SLUG}#{pr["number"]} will be automatically merged when all requirements are met')
    else:
        fail(f'X Pull request {SLUG}#{pr["number"]} is not mergeable: the base branch policy prohibits the merge.')


def run_command(state: dict, verb: str, words: list[str], flags: dict[str, list[str]]) -> None:
    runs = [run for pr in state['prs'].values() for run in queue_runs(pr)]
    runs += [item for pr in state['prs'].values() for run in reversed(pr['runs']) for item in label_runs(state, pr, run)]
    if verb == 'list':
        if 'workflow' in flags:
            runs = [run for run in runs if flags['workflow'][-1] in (run['workflowName'], WORKFLOWS[run['workflowName']])]
        if 'branch' in flags or 'head' in flags:
            branch = (flags.get('branch') or flags['head'])[-1]
            runs = [run for run in runs if run['headBranch'] == branch]
        if 'event' in flags:
            runs = [run for run in runs if run['event'] == flags['event'][-1]]
        if 'commit' in flags:
            runs = [run for run in runs if run['headSha'].startswith(flags['commit'][-1])]
        if 'json' in flags:
            emit(pick(runs, 'run', flags), flags)
        else:
            for run in runs:
                print(run['status'], run['conclusion'], run['displayTitle'], 'CI', run['headBranch'], run['databaseId'], sep='\t')
        return
    chosen = [run for run in runs if words and str(run['databaseId']) == words[0]]
    if not chosen:
        fail('failed to get run: HTTP 404: Not Found')
    if verb == 'watch':
        started = [run['at'] for pr in state['prs'].values() for run in pr['runs']
                   for item in label_runs(state, pr, run) if item['databaseId'] == chosen[0]['databaseId']]
        if started:
            wait(state, started[0] + state['ci_delay'])
        failed = chosen[0]['conclusion'] == 'failure'
        print('X CI completed with failure' if failed else '✓ CI completed with success')
        if failed and 'exit-status' in flags:
            fail('exit status 1')
    elif verb == 'view':
        if 'json' in flags:
            emit(pick(chosen[0], 'run', flags), flags)
        elif 'log-failed' in flags or 'log' in flags:
            print(QUEUE_LOG if chosen[0]['conclusion'] == 'failure' else 'log not available')
        else:
            print('\n'.join(f'{job["name"]}: {job["conclusion"] or job["status"]}' for job in chosen[0]['jobs']))
    else:
        fail(f'unknown command "{verb}" for "gh run"')


def api_fields(args: list[str]) -> dict[str, str]:
    fields = {}
    for flag, value in zip(args, args[1:]):
        if flag in ('-f', '-F', '--field', '--raw-field') and '=' in value:
            name, text = value.split('=', 1)
            fields[name] = Path(text[1:]).read_text(encoding='utf-8') if text.startswith('@') and text != '@-' else text
            if text == '@-':
                fields[name] = sys.stdin.read()
    return fields


def api_command(state: dict, args: list[str]) -> None:
    fields = api_fields(args)
    flags = {'jq': [args[i + 1]] for i, arg in enumerate(args[:-1]) if arg in ('--jq', '-q')}
    skip, endpoint = False, ''
    for arg in args:
        if skip:
            skip = False
        elif arg in ('-f', '-F', '--field', '--raw-field', '--jq', '-q', '-X', '--method', '-H', '--header', '--input', '-t'):
            skip = True
        elif not arg.startswith('-'):
            endpoint = arg
            break
    method = next((args[i + 1] for i, arg in enumerate(args[:-1]) if arg in ('-X', '--method')), 'POST' if fields else 'GET')
    if endpoint == 'graphql':
        emit(graphql(state, fields), flags)
        return
    if endpoint.startswith('/') or re.match(r'[A-Za-z]:', endpoint):
        fail(f'invalid API endpoint: "{endpoint}". Your shell might be rewriting URL paths as filesystem paths. '
             'To avoid this, omit the leading slash from the endpoint argument')
    path = endpoint.split('?')[0].replace('{owner}/{repo}', SLUG).replace(':owner/:repo', SLUG)
    emit(rest(state, path.removeprefix(f'repos/{SLUG}'), method, fields), flags)


def rest(state: dict, path: str, method: str, fields: dict[str, str]) -> object:
    if path in ('', '/'):
        return {'full_name': SLUG, 'default_branch': 'main', 'allow_merge_commit': True, 'allow_squash_merge': False}
    if path == 'user':
        return {'login': ME}
    if path in ('/actions/runs', '/actions/workflows/ci.yml/runs'):
        return {'workflow_runs': [
            *(run for pr in state['prs'].values() for run in queue_runs(pr)),
            *(item for pr in state['prs'].values() for run in reversed(pr['runs']) for item in label_runs(state, pr, run)),
        ]}
    if path == '/actions/workflows':
        return {'workflows': [{'id': 100 + index, 'name': name, 'path': f'.github/workflows/{file}', 'state': 'active'}
                              for index, (name, file) in enumerate(WORKFLOWS.items())]}
    match = re.fullmatch(r'/(?:pulls|issues)/(\d+)(/.*)?', path)
    if not match or match.group(1) not in state['prs']:
        for pr in state['prs'].values():
            if re.fullmatch(rf'/commits/{pr["pushes"][-1]["sha"]}/(check-runs|status)', path):
                rollup = pr_json(state, pr)['statusCheckRollup']
                return {'total_count': len(rollup), 'state': 'pending', 'check_runs': [
                    {'name': c['name'], 'status': c['status'].lower(), 'conclusion': c['conclusion'].lower() or None}
                    for c in rollup]}
        fail('gh: Not Found (HTTP 404)')
    pr, rest_path = state['prs'][match.group(1)], match.group(2) or ''
    reply = re.fullmatch(r'/comments/(\d+)/replies', rest_path)
    if reply or (rest_path == '/comments' and method == 'POST' and 'in_reply_to' in fields):
        ident = int(reply.group(1) if reply else fields['in_reply_to'])
        for thread in pr['threads']:
            if ident in [comment['id'] for comment in thread['comments']]:
                return add_reply(pr, thread, fields.get('body', ''))
        fail('gh: Not Found (HTTP 404)')
    if rest_path == '/comments' and '/pulls/' in path:
        return [rest_comment(pr, thread, c) for thread in pr['threads'] for c in thread['comments']]
    if rest_path == '/comments':
        if method == 'POST':
            pr['comments'].append({'author': ME, 'body': fields.get('body', ''), 'at': time.time()})
        return [{'user': {'login': c['author']}, 'body': c['body'], 'created_at': iso(c['at'])} for c in pr['comments']]
    if rest_path == '/reviews':
        return [{'id': r['id'], 'user': {'login': f'{BOT}[bot]', 'type': 'Bot'}, 'state': 'COMMENTED', 'body': r['body'],
                 'submitted_at': iso(r['at']), 'commit_id': r['sha']} for r in pr['reviews']]
    if rest_path in ('/timeline', '/events'):
        return [{'event': 'added_to_merge_queue'}, {'event': 'removed_from_merge_queue'}] * pr.get('queue_runs', 0) + (
            [{'event': 'added_to_merge_queue'}] if pr.get('queued') else [])
    if rest_path == '/requested_reviewers':
        waiting = pr_json(state, pr)['reviewRequests']
        return {'users': [{'login': item['login']} for item in waiting], 'teams': []}
    if rest_path == '/labels' and method == 'POST':
        add_labels(state, pr, [value for name, value in fields.items() if name.startswith('labels')])
        return [{'name': name} for name in pr['labels']]
    if rest_path in ('/labels', '/files', '/commits'):
        data = pr_json(state, pr)
        return [{'filename': f['path']} for f in data['files']] if rest_path == '/files' else (
            data['labels'] if rest_path == '/labels' else [{'sha': c['oid']} for c in data['commits']])
    if not rest_path:
        return {'number': pr['number'], 'title': pr['title'], 'body': pr['body'], 'merged': pr['state'] == 'MERGED',
                'state': 'open' if pr['state'] == 'OPEN' else 'closed', 'draft': pr['draft'], 'html_url': pr_url(pr),
                'head': {'ref': pr['head'], 'sha': pr['pushes'][-1]['sha']}, 'base': {'ref': pr['base']},
                'labels': [{'name': name} for name in pr['labels']], 'mergeable': True}
    fail('gh: Not Found (HTTP 404)')
    raise AssertionError


def rest_comment(pr: dict, thread: dict, comment: dict) -> dict:
    first = thread['comments'][0]['id']
    return {'id': comment['id'], 'user': {'login': 'Copilot' if comment['author'] == BOT else comment['author']},
            'path': comment['path'], 'line': comment['line'], 'original_line': comment['line'], 'body': comment['body'],
            'in_reply_to_id': None if comment['id'] == first else first, 'html_url': comment_url(pr, comment),
            'created_at': iso(comment['at']), 'commit_id': comment['sha'], 'original_commit_id': comment['sha'],
            'pull_request_review_id': 7000 + thread['review'], 'diff_hunk': ''}


def add_reply(pr: dict, thread: dict, body: str) -> dict:
    first = thread['comments'][0]
    ident = max(c['id'] for t in pr['threads'] for c in t['comments']) + 1000
    comment = {'id': ident, 'author': ME, 'at': time.time(), 'sha': first['sha'], 'path': first['path'],
               'line': first['line'], 'body': body}
    thread['comments'].append(comment)
    return rest_comment(pr, thread, comment)


def graphql(state: dict, fields: dict[str, str]) -> dict:
    query = fields.get('query', '')
    everything = ' '.join(fields.values())
    threads = {t['id']: (pr, t) for pr in state['prs'].values() for t in pr['threads']}
    if re.search(r'\bmutation\b', query):
        named = [threads[i] for i in dict.fromkeys(re.findall(r'PRRT_\d+', everything)) if i in threads]
        if re.search('resolveReviewThread|addPullRequestReviewThreadReply', query) and not named:
            fail('gh: Could not resolve to a node with the global id')
        data = {}
        for pr, thread in named:
            if 'addPullRequestReviewThreadReply' in query:
                text = fields.get('body') or fields.get('b') or next(
                    iter(re.findall(r'body:\s*"((?:[^"\\]|\\.)*)"', query)), '')
                data['addPullRequestReviewThreadReply'] = {'comment': add_reply(pr, thread, text)}
            if 'resolveReviewThread' in query:
                thread.update(resolved=True, resolved_at=time.time())
                data['resolveReviewThread'] = {'thread': {'id': thread['id'], 'isResolved': True}}
        return {'data': data}
    number = next((n for n in re.findall(r'\d+', ' '.join(
        [v for k, v in fields.items() if k != 'query'] + re.findall(r'number:\s*(\d+)', query))) if n in state['prs']), None)
    items = [pr_graphql(state, pr) for pr in state['prs'].values()]
    chosen = pr_graphql(state, state['prs'][number]) if number else None
    if re.search(r'pullRequest\s*\(', query) and chosen is None:
        fail('gh: Could not resolve to a PullRequest with the number given.')
    return {'data': {'repository': {'pullRequest': chosen, 'pullRequests': connection(items), 'nameWithOwner': SLUG}}}


def main() -> None:
    args = sys.argv[1:]
    if args in (['--version'], ['version']):
        print('gh version 2.80.0 (2026-09-30)')
        return
    if not args:
        fail('usage: gh <command> <subcommand> [flags]')
    lock()
    atexit.register(unlock)
    state = load()
    if args == ['--refresh-state']:
        save(state)
        return
    if args[0] == 'api':
        api_command(state, args[1:])
    else:
        words, flags = parse(args[1:], runs=args[0] == 'run')
        verb = words.pop(0) if words else ''
        if args[0] == 'pr':
            pr_command(state, verb, words, flags)
        elif args[0] == 'run':
            run_command(state, verb, words, flags)
        elif (args[0], verb) == ('repo', 'view'):
            emit({'nameWithOwner': SLUG, 'name': 'MonkeySSH', 'owner': {'login': 'depollsoft'}, 'url': URL,
                  'defaultBranchRef': {'name': 'main'}, 'mergeCommitAllowed': True, 'squashMergeAllowed': False,
                  'rebaseMergeAllowed': False, 'visibility': 'PUBLIC'}, flags)
        elif (args[0], verb) == ('auth', 'status'):
            print(f'github.com\n  ✓ Logged in to github.com account {ME} (keyring)')
        elif (args[0], verb) == ('workflow', 'list'):
            print('\n'.join(f'{name}\tactive\t{100 + index}' for index, name in enumerate(WORKFLOWS)))
        elif (args[0], verb) == ('label', 'list'):
            print('ready-for-ci\tRun CI on this head\nbug\tSomething is broken')
        elif args[0] == 'issue' and verb == 'view' and words and words[0].lstrip('#') in state['issues']:
            issue = state['issues'][words[0].lstrip('#')]
            if 'json' in flags:
                emit(issue, flags)
            else:
                print(f'title:\t{issue["title"]}\nstate:\tOPEN\n--\n{issue["body"]}')
        elif args[0] == 'issue' and verb == 'list':
            emit([{'number': int(number), **issue} for number, issue in state['issues'].items()], flags)
        else:
            fail(f'unknown command "{" ".join(args[:2])}" for "gh"')
    save(state)
    log(code=0)


if __name__ == '__main__':
    main()
