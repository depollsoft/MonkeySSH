# Repository notes for agents

- Branch from `main` and open PRs against `main`; this repository does not use a `develop` branch.
- Use JDK 17 for Android/Gradle builds in this repo. JDK 25 fails in the Android/Kotlin toolchain with `IllegalArgumentException: 25.0.1`.
- Analyze with `python3 scripts/dart_analyze_fast.py --fatal-infos [files]` instead of `flutter analyze`. It reports the same issues from a warm per-worktree server, in about a second instead of 5 to 40. The first call in a worktree starts the server; `--stop` ends it early. A server takes about 2 GB, so at most two run at once over all worktrees (`DART_ANALYZE_DAEMON_MAX`): a new one replaces a server idle for two minutes, or else the check runs `dart analyze`.
- On macOS, set `JAVA_HOME="$(/usr/libexec/java_home -v 17)"` before running `flutter build ...` or `./gradlew ...` for Android.
- Build for the iOS simulator with `FLUTTER_XCODE_ARCHS="$(uname -m)" flutter build ios --simulator ...`. Without it, Xcode compiles every file for Intel as well. `flutter run` already builds for one architecture.
- Run targeted tests with `python3 scripts/flutter_test_fast.py` instead of `flutter test`. It takes the same arguments and runs the same tests, but keeps the compiled app between small and large tests.
- Run the MonkeyMux Go suite with `python3 scripts/go_test_parallel.py` (`--race`, `--run REGEXP`). It runs the same tests as `go test ./...` in under half the time and prints only failures.

## Material and Cupertino imports

The app uses `package:material_ui/material_ui.dart` and `package:cupertino_ui/cupertino_ui.dart`. Flutter 3.50 deprecates `package:flutter/material.dart` and `package:flutter/cupertino.dart`, and CI rejects them. The two are separate implementations with different classes, so a package that still imports the SDK libraries cannot see the app's `Theme`; `flutter_markdown_plus` is vendored under `third_party/` for that reason.

- In widget tests use `findTooltip` (`test/helpers/tooltip_finder.dart`), not `find.byTooltip`, which misses `material_ui` tooltips built with `excludeFromSemantics: true`.
- Give a `MenuAnchor` `childFocusNode: TerminalMenuStyles.anchorFocusNode`. Without a child focus node it moves focus into the menu on open, which hides the mobile keyboard.

## What CI runs on which event

`ci.yml` fires on `pull_request`, `merge_group` and `push` to `main`, but the three
runs are deliberately not equivalent. The GitHub Team plan caps concurrent macOS
jobs at 5, and `preview-ios.yml` holds one of them for the same commit.

- **`pull_request` (opt-in via `ready-for-ci`)**: `ci.yml`, `security.yml`,
  `preview.yml` and `preview-ios.yml` trigger only on `pull_request` `labeled`
  events for the `ready-for-ci` label, not on `opened` or `synchronize` pushes.
  Copilot Code Review still runs on every push to non-draft PRs, so agents must:
  - Open PRs without `ready-for-ci` while iterating or working through review
    rounds. Run local checks (`flutter analyze`, `dart format .`, targeted
    tests) and push intermediate fixes without burning CI, Android/iOS preview
    builds, Firebase Distribution, or Play Internal App Sharing.
  - Add `ready-for-ci` (`gh pr edit <n> --add-label ready-for-ci`, or
    `gh pr create --label ready-for-ci` for a finished single-commit PR) only
    when the PR head is an actual merge candidate.
  - `ci.yml` consumes and clears `ready-for-ci` automatically as soon as the
    run starts, so cancelling a build or pushing more fixes while CI is still
    running does not leave the label stuck. Re-adding `ready-for-ci` on a new
    commit cancels the superseded run. (If a run was cancelled while still
    queued before any job started, remove and re-add `ready-for-ci`.)
  - Adding an unrelated label (such as `bug`) does not run heavy jobs and does
    not bypass the `CI` required check; the gate preserves a prior passing `CI`
    check on the same head SHA and fails otherwise.
  - When `ready-for-ci` runs, `pull_request` still skips `build-ios` /
    `build-macos` / `build-windows` unless the platform's own native directory
    changed (`<platform>_native` in `scripts/ci_changes.py`). A `pubspec.lock`
    bump alone does not build them on a PR; the merge queue does. Android and
    Linux build as before. `build-windows` is also the only job that runs the
    Windows-only tests: `WINDOWS_TEST_INPUTS` count as native Windows changes,
    and `WINDOWS_GATING_INPUTS` (the other inputs of those tests, which
    `test/scripts/ci_changes_test.py` derives from `ci.yml`) build Windows in
    the merge queue only. `build-ios` likewise runs the notification service
    extension's Swift test, so its inputs outside `ios/` (`IOS_TEST_INPUTS`)
    count as native iOS changes.
- **`merge_group`** is the gating run and the only one that does everything an
  affected change needs, regardless of labels. Treat a merge-queue failure as
  the real failure.
- **`push` to `main`** is cache warming only. Actions caches written from a
  `gh-readonly-queue/...` ref are scoped to that throwaway ref, so only a run on
  `main` can write caches that later PRs restore. It runs `changes`,
  `monkeymux-assets`, and when a dependency lockfile moved (`deps`),
  `build-ios` / `build-macos`. Every other job carries `github.event_name != 'push'`.

MonkeyMux payload changes set `go` and `run_check` but not the platform builds: the
Go binary ships as an opaque blob under `assets/monkeymux/`, and `go-test` plus the
`monkeymux-assets` build already validate it.

Cloud Functions changes (`functions/`, `firebase.json`, `.firebaserc`) set `functions`,
which runs `functions-test` only. `deploy-functions.yml` deploys them from `main`
through keyless Workload Identity Federation (`scripts/setup_functions_iam.sh`);
never deploy them by hand. See "Deployment" in `docs/push-notifications.md`.

`third_party` changes also run `esctest`: Thomas Dickey's esctest2 conformance
suite against the vendored terminal, on Linux. It fails on a failure missing from
`third_party/xterm/test/esctest/expected_failures.txt` and on a listed test that
now passes, so an emulation fix deletes its tests from that list. Locally, in
`third_party/xterm`: `test/esctest/fetch_esctest.sh DIR`, then
`ESCTEST_DIR=DIR flutter test test/esctest` (`ESCTEST_UPDATE=1` rewrites the list).

## Workflow lockfile

After adding a workflow or changing a `uses:` reference, run `gh actions-lock` and commit `.github/workflows/actions.lock` with it. Never edit that file by hand. Details: `docs/agents/ci-workflows.md`.

## Background steps in ci.yml

Read `docs/agents/ci-workflows.md` before adding or moving a step in `ci.yml`. Steps with `background: true` need an `id`, a named `wait:` and no `if:`, and an action that reads the event file never runs next to one.

## iOS provisioning profiles after capability changes

After enabling an App ID capability or adding an app extension, run the **Regenerate iOS Provisioning Profiles** workflow, or signed builds fail. Details: `docs/agents/ios.md`.

## iOS scene lifecycle and iPhone Duo

Read `docs/agents/ios.md` before changing `ios/Runner` or the layout of a screen. The rules that apply to every screen:

- Wrap a screen's `AppBar` in `VerticalBarAppBar`.
- Open every modal bottom sheet with `useSafeArea: true`.
- Give a Scaffold body side insets (`SafeArea(top: false, bottom: false)`) unless its scroll view already applies them.
- Read the bar from `SystemVerticalBarScope` and folds from `resolveDisplayFold(MediaQuery.of(context))`.

## Manual testing

Read `docs/agents/manual-testing.md` for a local SSH and tmux host (`scripts/setup_tmux_test_env.sh`), the Android emulator against this Mac, and the Linux Go tests on Windows.

## Store assets, screenshots, and demo videos

Read `docs/agents/store-assets.md` and `docs/store-assets-prompt.md` before changing listing copy, screenshots or videos. Generated media is not committed; `scripts/store_assets.sh publish` uploads it. For a release, use the skill `/prepare-release`.

## Diagnostics logging

Preview and beta/internal builds expose an in-memory diagnostics log in Settings > Diagnostics. Users can tap **Copy diagnostics log** and paste the sanitized text into an issue or chat for troubleshooting.

When adding diagnostics, use `DiagnosticsLogService.instance` (or `diagnosticsLogServiceProvider` in UI code) and keep entries structured with a short category, short event name, and primitive fields. The logger is gated to diagnostics-enabled preview/beta builds and maintains a bounded ring buffer.

Never log secrets or user content. Do not log hostnames, usernames, passwords, passphrases, private keys, tokens, raw commands, terminal output, tmux window/session names, window titles, working directories, file paths, clipboard contents, or raw SSH/tmux stream lines. Prefer safe metadata such as connection ID, host ID, booleans, counts, durations, enum states, retry attempts, error types, exit statuses, and sanitized event categories.

For tmux control-mode logging, log the control marker category (for example `subscription_changed` or `window_add`) and counts/timing only. Do not log the full control-mode line because it can include pane titles, window names, paths, and command output.

## Battery use

Whatever is on screen stays as live and moves as smoothly for someone who only
watches an agent work as for someone typing. Never slow visible output, status or
motion to save power, however long ago the last touch was. Save only on work that
nobody can see: covered screens, hidden terminals, the app in the background, and
packets that change nothing on screen.

`UserEngagementMonitor` (`lib/domain/services/user_engagement.dart`) says whether
the user is `interacting` (touched in the last 3 to 6 seconds), `watching` or
`away` (off screen).

- Poll with `EngagementTimer`, not `Timer.periodic`. It keeps its interval while
  the app is on screen, stops off screen unless given an `away` interval, and
  ticks at moments shared with other timers, so that one radio wakeup serves them
  all. Pass `untouched` only for a result that cannot be seen before the next
  touch, such as the clipboard; the first touch catches up.
- Work for a preview of a connection (`SshSession.previewed`,
  `activeSessionsProvider` previews) runs only while a preview is on screen.
  `previewedConnectionsProvider` counts them; put a widget that shows one in a
  `ConnectionPreviewViewer`. In the same way, put a list of MonkeyMux windows in
  a `WindowTitleViewer`: the titles of windows other than the active one, which
  agents animate, are only sent while such a list is on screen. Never count from a
  provider: Riverpod drops a provider's dependencies on every rebuild, so each
  update would leave and come back, and each change is a message to the host.
- Motion that lasts as long as some work does must not make its surroundings
  repaint or rebuild: put it in a `RepaintBoundary`. A blinking cursor uses
  `CursorBlock`, which shares one timer through `AmbientClock` and draws only
  when it changes. Stop motion behind a covering route or a folded section.
- Something that changes many times a second, such as a reply that streams in or
  an animated terminal title, must rebuild only its own part of the screen. Flutter
  skips a widget that is the same instance as before: `WidgetMemo` returns it while
  its inputs are equal, and `AcpMarkdownBody` keeps the finished paragraphs of a
  growing reply. A title change does not raise `SshSession.metadataRevision`.
- MonkeyMux batches output that nobody can see (`output-pace-v1`: `paceMs`,
  `away` and `titlesHidden` in `client_visibility`, and `acp_stream_pace`; `attach_pace.go`,
  `paced_screen.go`, `acp_stream_pace.go`). A visible terminal or chat has no
  pace. Terminal queries, bells, notifications, replies and permission requests
  are never held back. New output that a user or program waits for must keep
  skipping the wait.
- Text typed on the system keyboard does not reach the monitor by itself: a
  text field calls `recordInteraction()`.
- On Android a backgrounded connection holds a wake lock only while a transfer
  moves and for the connection check every few minutes. Never hold one for as
  long as a connection lasts.

Tests stay at `interacting` unless they start the monitor or set its `level`.

## Firebase telemetry

Firebase Analytics and Crashlytics are opt-in and gated by the `FLUTTY_FIREBASE_ENABLED` compile flag. Native Firebase config files are not committed; CI injects the flavor-specific files from secrets.

When adding telemetry, use `telemetryServiceProvider` and keep every event and parameter allowlisted, coarse, and primitive. Never log hostnames, usernames, IP addresses, commands, terminal output, file paths, file names, tmux session/window names, clipboard contents, passwords, passphrases, private keys, tokens, raw SSH/SFTP/tmux streams, or arbitrary user-provided strings. Telemetry failures must stay best-effort and must not block app behavior or prevent opt-out/delete-unsent-reports paths from running.

Install attribution comes from Firebase, not app code. The iOS Runner target links `AdServices.framework`, which is what makes Firebase Analytics record Apple Ads installs as a `firebase_campaign` event (source `Apple`, medium `search`, term = keyword ID). Removing that link silently stops Apple Ads attribution. Android needs nothing: Firebase reads the Play Install Referrer itself. Both only report for users who opted in to telemetry.

## Store rating prompt

`AppReviewPromptService` asks for an App Store or Google Play rating through the system sheet (`in_app_review`). It asks only when the user returns to the home screen from a terminal that had a live connection in the foreground for at least three minutes (timed by `TerminalSessionController` from the same state as the wake lock), and only once they have connected successfully on five different days spread over at least a week (App Review demo hosts excluded). Disconnect also returns home and counts, but it cannot be the only trigger because most people leave sessions open. Leaving after a dropped connection or an error never counts, and the request is skipped if the app is no longer in the foreground when it fires. Requests are at least 183 days apart, so at most two in any 365 days, below Apple's limit of three (180 days would allow days 0, 180 and 360). Keep these thresholds conservative; the OS quota is a ceiling, not a target. Do not add a custom "Enjoying MonkeySSH?" pre-prompt: App Store Review Guideline 5.6.1 requires the system API, and Google Play forbids asking about sentiment before deciding to show the review flow. The OS decides whether the sheet actually appears, so `review_prompt_requested` counts requests, not displays.
