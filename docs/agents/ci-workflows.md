# CI workflow rules

## Workflow lockfile

Every workflow is onboarded to `.github/workflows/actions.lock`
([workflow dependency lockfiles](https://docs.github.com/actions/concepts/security/workflow-dependency-lockfiles)),
so `uses:` names a full release tag and the lockfile holds the commit that runs.
After adding a workflow or adding, removing or retagging a `uses:` reference, run
`gh actions-lock` (extension `github/gh-actions-lock`) and commit both the lockfile and the
workflow rewrites. It writes same-repository actions as `uses: $/.github/actions/...`,
which jactionlint accepts (upstream actionlint 1.7.12 does not).
The `tooling` job fails when a workflow is missing from the lockfile. Dependabot updates
lockfile entries for workflows that are already onboarded, but it never onboards new ones.
Never edit the lockfile by hand.

## Background steps in ci.yml

Setup steps that touch disjoint paths (Apple cache restores, the Android SDK tool
cache restores, the apt install, the Windows Node test) run with `background: true`
and are joined by a named `wait:` before the first step that needs them. Keep
`flutter-setup` in the foreground: it is the longest setup step, so the wait is
short, and its `GITHUB_PATH` edit applies immediately. A composite action can be a
background step but cannot declare one. Give every background step an `id`, never
an `if:` (the runner does not document what `wait:` does for a skipped step, which
is also why `build-deploy.yml` stays sequential), and keep each background step and
its wait at the top level of `steps` so the workflow-structure tests still see
them. `ci_changes_test.py` enforces the pairing. The `tooling` job lints with
`jdx/jactionlint`; upstream `rhysd/actionlint` 1.7.12 rejects these keys.

The runner truncates and rewrites `$GITHUB_EVENT_PATH` at the start of every step,
inner steps of composite actions included ([actions/runner#4641](https://github.com/actions/runner/issues/4641)).
An action that bundles `@actions/github` (`download-artifact`, `upload-artifact`,
`setup-gradle`, `setup-node`, `github-script`) parses that file as it loads and
fails with `SyntaxError: Unexpected end of JSON input` when another step starts at
that moment. Such actions therefore never run in the background, and run in the
foreground only before a background composite starts or after its `wait:`. A
background shell step or single JS action rewrites the file only as it starts, so
the foreground may overlap it, which is how the MonkeyMux payload download and
`setup-gradle` overlap the apt installs and cache restores.
`test_event_file_readers_never_overlap_background_steps` enforces this with a list
of actions checked not to read the file; check a new action's bundle for
`GITHUB_EVENT_PATH` before adding it there.
