# GitHub Actions

## Selecting jobs

[ci.yml](ci.yml) uses [ci_changes.py](../../scripts/ci_changes.py) to select
jobs. Keep the path filters and [workflow tests](../../test/scripts/ci_changes_test.py)
in sync when adding a build or changing its inputs.

- On a PR, `ready-for-ci` starts the expensive jobs. Other labels must preserve
  a prior passing check on the same commit and cannot satisfy CI on their own.
  Apple and Windows builds require the corresponding `*_native` flag.
  Include test inputs outside the platform directory in `IOS_TEST_INPUTS` or
  `WINDOWS_TEST_INPUTS` as appropriate.
- The merge queue runs all affected jobs, including builds for dependency
  changes and `WINDOWS_GATING_INPUTS`. Treat a queue failure as a real failure.
- Pushes to `main` warm caches that later PRs can restore. Caches saved under a
  temporary merge queue ref don't serve that purpose.
- MonkeyMux payload changes need Go, asset and Dart checks. The binary is an
  opaque Flutter asset, so changing it alone doesn't require a native build.

## Workflow lockfile

Use full release tags for external actions. After adding a workflow or adding,
removing or retagging a `uses:` reference, run `gh actions-lock` from the repo
root (extension `github/gh-actions-lock`). Commit the rewritten workflows and
[actions.lock](actions.lock) together. Never edit the lockfile by hand.
Keep the generated `$/` prefix on local actions. CI uses `jdx/jactionlint`.

## Background steps in ci.yml

- Overlap only independent work. Give each `background: true` step an `id`
  and a matching `wait:` before its first consumer, including consumers of
  PATH changes. Keep both at job level under `steps`, without `if:`.
  A composite action can run in the background but cannot declare background
  steps. Keep `flutter-setup` in the foreground.
- The runner [rewrites the event file](https://github.com/actions/runner/issues/4641)
  at each step start, including inside composite actions. An action that reads
  `GITHUB_EVENT_PATH` during a rewrite can parse partial JSON. Run readers
  (including actions bundling `@actions/github`) in the foreground, before a
  background composite starts or after its `wait:`. A single background
  shell or JS step only rewrites the file at startup.
- Check the locked action's bundle for `GITHUB_EVENT_PATH` before adding it to
  `EVENT_FILE_SAFE_ACTIONS`. The workflow tests check both overlap and waits.
  Run `python3 -m unittest test.scripts.ci_changes_test.WorkflowContractsTest`
  from the repo root.
