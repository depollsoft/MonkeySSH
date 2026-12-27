#!/usr/bin/env python3
"""Wait until another job of this workflow run has made an artifact.

`needs:` starts a job only after its producer ends. A build that needs the
MonkeyMux helpers only for its last step starts at once instead and joins the
producer here. Stops early when a producer can no longer deliver.
"""

import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

# The jobs that build, sign and package the helpers, in whichever workflow.
PRODUCERS = re.compile(
    r'(^|/ )(Authorize Windows signing|Build unsigned Windows helpers|Sign Windows helpers'
    r'|Verify signed Windows helpers|Build MonkeyMux Assets)$')
# GITHUB_TOKEN allows 1,000 requests an hour for the whole repository.
POLL_SECONDS = 10
REFUSED_SECONDS = 60


def fetch(path):
    request = urllib.request.Request(
        f'{os.environ["GITHUB_API_URL"]}/repos/{os.environ["GITHUB_REPOSITORY"]}'
        f'/actions/runs/{os.environ["GITHUB_RUN_ID"]}{path}',
        headers={'Accept': 'application/vnd.github+json',
                 'Authorization': f'Bearer {os.environ["GH_TOKEN"]}'})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def blocked_by(jobs):
    """Return why no producer can deliver the artifact any more, or None."""
    for job in jobs:
        if not PRODUCERS.search(job['name']):
            continue
        if job['status'] == 'completed' and job['conclusion'] not in ('success', 'skipped'):
            return f'"{job["name"]}" ended with {job["conclusion"]}.'
        # A maintainer may approve hours later. Do not hold a runner for it.
        if job['status'] == 'waiting':
            return (f'"{job["name"]}" is waiting for a maintainer. '
                    'Approve it, then re-run the failed jobs.')
    return None


def wait(name, producer, timeout, get=fetch, clock=time.monotonic, sleep=time.sleep):
    """Return None once `name` is ready, or the reason it will not be.

    `producer` is the job that uploads it. Like `needs:`, this lets the build go
    on only after that whole job succeeded in this attempt. The artifact alone
    proves less: the job can still fail after the upload, and a re-run lists the
    artifacts of earlier attempts.
    """
    query = urllib.parse.urlencode({'name': name, 'per_page': 100})
    deadline = clock() + timeout
    finished_without_it = 0
    while True:
        pause = POLL_SECONDS
        try:
            jobs = get(f'/attempts/{os.environ["GITHUB_RUN_ATTEMPT"]}/jobs?per_page=100')['jobs']
            reason = blocked_by(jobs)
            if reason:
                return reason
            # Calls that reuse another call's artifact list a skipped job of
            # this name.
            if any(job['name'].split(' / ')[-1] == producer
                   and job['conclusion'] == 'success' for job in jobs):
                if any(not artifact['expired'] for artifact in get(f'/artifacts?{query}')['artifacts']):
                    return None
                # The artifact list can lag behind the job list for a moment.
                finished_without_it += 1
                if finished_without_it > 2:
                    return f'"{producer}" succeeded without uploading it.'
        except (urllib.error.URLError, TimeoutError, ValueError) as error:
            print(f'::warning::Could not read this run: {error}', flush=True)
            # Asking again soon would prolong a rate limit.
            if getattr(error, 'code', None) in (403, 429):
                pause = REFUSED_SECONDS
        if clock() >= deadline:
            return f'It was not ready within {timeout} seconds.'
        sleep(pause)


def main():
    name, producer, timeout = sys.argv[1:]
    started = time.monotonic()
    reason = wait(name, producer, int(timeout))
    if reason:
        print(f'::error title=Missing {name}::{reason}')
        return 1
    print(f'{name} was ready after {time.monotonic() - started:.0f} s.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
