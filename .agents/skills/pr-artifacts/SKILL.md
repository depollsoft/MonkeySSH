---
name: pr-artifacts
description: Prepare MonkeySSH pull request evidence from a diff and optionally publish it to GitHub's Artifacts tab. Use for /pr-artifacts, before-and-after UI comparisons, behavior recordings and regression reports. For APKs or preview distribution use the existing build workflows.
---

# MonkeySSH PR artifacts

Run `/pr-artifacts [PR number or URL] [--publish]`. Default to a local report for
the current change. Publish only with `--publish` or an explicit request to publish.
Honor a request for a specific scenario or type of evidence. Keep this independent
of CI labels, deployments, PR comments and store media.

## Choose evidence from the diff

1. Resolve the target with `gh pr view [PR] --json url,baseRefOid,headRefOid,state`
   when a PR exists. Confirm it belongs to `depollsoft/MonkeySSH`. For a local
   branch without a PR, use `origin/main` and `HEAD`. Record the full head SHA **before**
   testing as `HEAD_SHA`. Set `BASE` to the output of `git merge-base` on the
   base commit and that head. Keep credentials out of untrusted PR checkouts.
2. Inspect `git diff --stat "$BASE" "$HEAD_SHA"`, relevant hunks and tests.
   For comparisons, run the same scenario in separate clean worktrees. Reuse a
   matching checkout or add detached worktrees alongside the repo. Leave unrelated
   edits alone. If the head or baseline is unavailable, fetch the relevant refs.
   Never label uncommitted app changes as tested at a commit.
3. Choose the smallest set that proves the change. Combine evidence for the same
   scenario in one report. If there is no useful demonstration or regression to
   show, explain that and skip publishing. Avoid a generic green test summary.

| Change | Evidence to collect |
| --- | --- |
| Layout, color, clipping | Capture a matched PNG pair per affected state. Fix the fixture, time, viewport, scale, fonts and theme. Include dark/light, narrow widths, Duo folds or the keyboard when relevant. Inspect the highlighted pixels for unrelated movement. |
| Timing, focus, gestures, loading | Record a short MP4 on the head showing the trigger and outcome. For example, start a slow native chat, switch to a shell, and show which window retains focus when the load finishes. |
| Bug fix or state transition | Run the focused reproducer on both revisions. If the regression test is new, apply just the test fixture to the baseline in isolation. Record the failing assertion, actual head result and test name. A compile error or missing prerequisite does not prove a regression. |

For Flutter layout, reuse the closest widget harness with a temporary
`RepaintBoundary` capture at a deterministic frame. For system keyboard or native
behavior, use a simulator, emulator or device. Capture with `xcrun simctl io`
or `adb` screencap/screenrecord. Follow the local SSH and MonkeyMux setup in
[AGENTS.md](../../../AGENTS.md) for live flows. Identify widget simulations,
fake adapters, live backends and physical devices accurately. If a capture is
unavailable, use a meaningful test when possible and state the gap explicitly.

## Prepare and inspect locally

Use disposable accounts, synthetic conversations and an isolated test host.
Keep inputs and output under ignored `build/pr-artifacts/` or a temporary directory.
Exclude personal data, host details, credentials, private paths, notifications,
clipboard contents, real transcripts and raw logs. Check the whole recording,
including audio and metadata. The helper copies MP4s unchanged. For example,
strip audio and metadata with `ffmpeg -i raw.mov -map 0:v:0 -map_metadata -1 -an -c:v libx264 -pix_fmt yuv420p demo.mp4`.

From the repo root, run [scripts/pr_artifacts.py](../../../scripts/pr_artifacts.py)
with Python 3. Screenshots require Pillow (or run `uv run --with pillow python` in place of `python3`). Use the full SHA values recorded above,
a fresh output directory, and only observations you verified. Replace the example
values. Repeat or omit any evidence flag, keeping at least one.

```bash
python3 scripts/pr_artifacts.py prepare build/pr-artifacts/report-1 \
  --base "$BASE" --head "$HEAD_SHA" \
  --summary "Typing keeps the running box in place" \
  --environment "Flutter widget captures at 390 × 844 and Android emulator" \
  --compare "Dark theme with suggestions" before.png after.png \
  --demo "Type to hide the suggestions" demo.mp4 \
  --regression "Type with suggestions visible" "Box moved" "Gap stayed fixed" "Composer spacing widget test" \
  --untested "Physical devices and iOS"
```

Read `report.md`, open every generated image and play every clip before sending.
Check the claims, both SHAs, omissions and privacy. Only use a directory you
prepared yourself. Regenerate into a new directory for corrections. Never commit
the files. For a local request, return the report path and limitations here.

## Publish and verify

Use the authenticated [GitHub extension](https://github.com/github/gh-pr-artifact)
(`gh extension install github/gh-pr-artifact` if needed and authorized). GitHub
may require enabling Pull Request Artifacts under Feature preview.

```bash
python3 scripts/pr_artifacts.py publish build/pr-artifacts/report-1 123
gh pr-artifact list 123 -R depollsoft/MonkeySSH --json number,name,commitOid,url
gh pr-artifact view 123 NUMBER -R depollsoft/MonkeySSH --json body,commitOid,url
```

Use the actual PR and returned artifact number. Publishing updates your
**MonkeySSH verification** report by name, so preserve still-relevant scenarios
and retest on each new head. Verify the commit, rendered links and attachment
count. Return the artifact URL, tested SHA and gaps. If publication fails, check
for a partial upload before retrying. Report any blocker and retain the local
files. Never substitute an external upload or change the SHA to bypass a mismatch.
