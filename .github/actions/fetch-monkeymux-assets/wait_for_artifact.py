#!/usr/bin/env python3
"""Wait until another job of this workflow run has uploaded an artifact.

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
import urllib.request

# The jobs that build, sign and package the helpers, in whichever workflow.
PRODUCERS = re.compile(
    r'(^|/ )(Authorize Windows signing|Build unsigned Windows helpers|Sign Windows helpers'
    r'|Verify signed Windows helpers|Build MonkeyMux Assets)$')
POLL_SECONDS = 5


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


def packaged(jobs):
    """Whether the job that uploads last has finished.

    Calls that reuse another call's artifact list a skipped job of this name.
    """
    return any(job['name'].split(' / ')[-1] == 'Build MonkeyMux Assets'
               and job['conclusion'] == 'success' for job in jobs)


def wait(name, timeout, get=fetch, clock=time.monotonic, sleep=time.sleep):
    """Return None once `name` exists, or the reason it will not."""
    attempt = os.environ['GITHUB_RUN_ATTEMPT']
    deadline = clock() + timeout
    finished_without_it = 0
    while True:
        try:
            artifacts = get(f'/artifacts?name={name}&per_page=100')['artifacts']
            if any(not artifact['expired'] for artifact in artifacts):
                return None
            jobs = get(f'/attempts/{attempt}/jobs?per_page=100')['jobs']
            reason = blocked_by(jobs)
            if reason:
                return reason
            # The artifact list can lag behind the job list for a moment.
            finished_without_it += packaged(jobs)
            if finished_without_it > 6:
                return 'The job that builds it succeeded without uploading it.'
        except (urllib.error.URLError, TimeoutError, ValueError) as error:
            print(f'::warning::Could not read this run: {error}', flush=True)
        if clock() >= deadline:
            return f'It did not appear within {timeout} seconds.'
        sleep(POLL_SECONDS)


def main():
    name = sys.argv[1]
    started = time.monotonic()
    reason = wait(name, int(sys.argv[2]))
    if reason:
        print(f'::error title=Missing {name}::{reason}')
        return 1
    print(f'{name} was ready after {time.monotonic() - started:.0f} s.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
