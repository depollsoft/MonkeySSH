# Repository notes for agents

- Branch from `main` and open PRs against `main`; this repository does not use a `develop` branch.
- Use JDK 17 for Android/Gradle builds in this repo. JDK 25 fails in the Android/Kotlin toolchain with `IllegalArgumentException: 25.0.1`.
- Analyze with `python3 scripts/dart_analyze_fast.py --fatal-infos [files]` instead of `flutter analyze`. It reports the same issues from a warm per-worktree server, in about a second instead of 5 to 40. The first call in a worktree starts the server; `--stop` ends it early. A server takes about 2 GB, so at most two run at once over all worktrees (`DART_ANALYZE_DAEMON_MAX`): a new one replaces a server idle for two minutes, or else the check runs `dart analyze`.
- On macOS, set `JAVA_HOME="$(/usr/libexec/java_home -v 17)"` before running `flutter build ...` or `./gradlew ...` for Android.
- Build for the iOS simulator with `FLUTTER_XCODE_ARCHS="$(uname -m)" flutter build ios --simulator ...`. Without it, Xcode compiles every file for Intel as well. `flutter run` already builds for one architecture.
- Run targeted tests with `python3 scripts/flutter_test_fast.py` instead of `flutter test`. It takes the same arguments and runs the same tests, but keeps the compiled app between small and large tests. Name all the test files in one run: two runs in one checkout break each other's compiler cache, so the script lets the second one wait. Outside a terminal, only failures and the final count are printed unless you choose a reporter.

## Material and Cupertino imports

The app uses `package:material_ui/material_ui.dart` and `package:cupertino_ui/cupertino_ui.dart`. Flutter 3.50 deprecates `package:flutter/material.dart` and `package:flutter/cupertino.dart`, and CI rejects them. The two are separate implementations with different classes, so a package that still imports the SDK libraries cannot see the app's `Theme`; `flutter_markdown_plus` is vendored under `third_party/` for that reason.

- In widget tests use `findTooltip` (`test/helpers/tooltip_finder.dart`), not `find.byTooltip`, which misses `material_ui` tooltips built with `excludeFromSemantics: true`.
- Give a `MenuAnchor` `childFocusNode: TerminalMenuStyles.anchorFocusNode`. Without a child focus node it moves focus into the menu on open, which hides the mobile keyboard.

## Everyday work

- **New worktree.** Git ignores the MonkeyMux assets, and without them every test run fails with `Failed to build asset bundle`. `scripts/flutter_test_fast.py` builds them when they are missing. Before any other Flutter command, run `scripts/build_monkeymux_assets.sh` yourself.
- **Checks.** Before you push, run `scripts/dev_check.sh`. It checks the format, analyzes, and runs the tests that belong to the files you changed, Go helper and scripts included.
- **Does it fail without my change?** Run it on a clean copy of main: `python3 scripts/on_main.py flutter test test/foo_test.dart`, or with `--dir remote/monkeymux` for Go. Some tests fail on Windows on main too. Never `git stash`: every worktree shares one stash list, and other sessions are working in them.
- **MonkeyMux helper.** The Go module is in `remote/monkeymux`; run `go` there. Raise `monkeyMuxVersion` in `main.go` with every change to it other than tests and docs, or servers that are already running keep the old helper. Windows skips the tests marked `!windows`, so also run `GOOS=linux go vet ./...`, which compiles them. `go test -race` needs a C compiler.
- **Bugs.** Make the bug happen before you change code, best in a test that fails, and check that the same test passes afterwards. The cause in a report is a guess. If you could not reproduce it, say so instead of calling it fixed.
- **Visual changes.** End with before and after pictures in your message, as `![Before](path)`, without being asked. `python3 scripts/widget_shots.py` takes them from both versions of the code; its `--help` has the format.
- **On Windows.** With pyenv, `python3` is a batch file: it cuts an argument at the first line break, changes every `^`, and trips over `|`, `&`, `<` and `>` in an argument without spaces. Standard input arrives unchanged, so give code to `python3 - <<'EOF'` and patterns to `python3 scripts/on_main.py <<'EOF'`. Set `PYTHONUTF8=1` if it prints or reads anything but ASCII. Git Bash rewrites arguments like `origin/main:.github/x` into Windows paths; prefix the command with `MSYS_NO_PATHCONV=1`. `.claude/settings.json` sets the last two for Claude Code.
- **Skills** live in `.agents/skills`. After adding or renaming one or changing its front matter, run `python3 scripts/sync_claude_skills.py`.

## What CI runs on which event

`ci.yml` fires on `pull_request`, `merge_group` and `push` to `main`, but the three
runs are deliberately not equivalent. The GitHub Team plan caps concurrent macOS
jobs at 5, and `preview-ios.yml` holds one of them for the same commit.

- **`pull_request` (opt-in via `ready-for-ci`)**: `ci.yml`, `security.yml`,
  `preview.yml` and `preview-ios.yml` trigger only on `pull_request` `labeled`
  events for the `ready-for-ci` label, not on `opened` or `synchronize` pushes.
  Copilot Code Review still runs on every push to non-draft PRs, so agents must:
  - Ask `python3 scripts/pr_next.py <number>` what a PR needs next. `--wait`
    returns once there is something for you to do, so run it in the background
    instead of writing a polling loop. Wait for the PR to show as merged. The queue can drop it. The command returns 0 on success,
    1 on failure, 3 for action or an idle check, and 75 on timeout.
  - Open PRs without `ready-for-ci` while iterating or working through review
    rounds. Run `scripts/dev_check.sh` and push intermediate fixes without
    burning CI, Android/iOS preview builds, Firebase Distribution, or Play
    Internal App Sharing.
  - Add `ready-for-ci` (`gh pr edit <n> --add-label ready-for-ci`) only when the
    PR head is an actual merge candidate: Copilot has reviewed that commit and no
    review thread is open. So never create a PR with the label.
  - The label also builds the Android and iOS previews. Add it as well when the
    user wants to try a change on a device, and leave the merge to them.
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
  `monkeymux-assets`, `warm-linux-tests`, and when a dependency lockfile moved (`deps`),
  `build-ios` / `build-macos`. Every other job carries `github.event_name != 'push'`.

Test shards start from a compiled copy of every suite (`scripts/ci_test_kernel.py`)
that `warm-linux-tests` saves once a day. Flutter compares it with the sources by
content and compiles only what differs, which takes seconds instead of half a minute.
After a change to a `pubspec` file or the Flutter version there is no copy until the
change reaches `main`, so those runs compile everything.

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

## Shell commands

- On macOS the default shell is zsh. An unmatched glob can stop a command. Quote globs meant for a program (`--include='*.dart'`). Find files that may be missing with `git ls-files '*name*'`.
- Redirect test and analyzer output to a file before filtering it with `tail`, `grep` or `head`. A pipeline can hide the exit status or cut off the failure.
- In a Unix shell, delete files by exact path with `rm` and remove empty directories with `rmdir`. Avoid recursive deletion, force flags and globs.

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

## Repeated local tests

When editing one widget or service repeatedly on macOS or Linux, run
`python3 scripts/flutter_test_warm.py test/foo_test.dart [--plain-name ...]`.
The first run uses `flutter_test_fast.py` and starts a compiler. Later runs can reuse it.
A compiler can use about 2 GB and stops after ten idle minutes. Use `--stop` to end it sooner.
Windows, CI, unsupported flags and custom engine settings go through `flutter_test_fast.py`.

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

## iOS provisioning profiles after capability changes

After enabling a new App ID capability in the Apple Developer portal (e.g. Access WiFi Information, Push Notifications, App Groups), the existing provisioning profiles in the match git repo are stale — they don't include the new entitlement, so signing with the new entitlements file in `ios/Runner/Runner.entitlements` will fail.

The same applies after adding an app extension target: its bundle ID needs a profile before any signed build. `regenerate_profiles` registers missing extension bundle IDs (via the App Store Connect API) before running match.

Refresh once via the **Regenerate iOS Provisioning Profiles** GitHub Actions workflow (`workflow_dispatch`), or run locally:

```bash
cd ios
bundle exec fastlane regenerate_profiles            # both Private + Production
bundle exec fastlane regenerate_profiles scheme:Private
```

For Firebase App Distribution, select `profile-type: adhoc` in that workflow,
or run `bundle exec fastlane regenerate_profiles scheme:Private type:adhoc`.
The default `appstore` profile type is for TestFlight and App Store builds.
Preview distribution intentionally uses readonly match profiles; refresh them
through this maintenance workflow when required.

Local Xcode builds with automatic signing pick up the new entitlement on next build without any extra step (Xcode regenerates dev profiles via the developer portal automatically).

## iOS scene lifecycle and iPhone Duo

The iOS runner uses the UIScene lifecycle (`UIApplicationSceneManifest` with `SceneDelegate`), which the iOS 27 SDK requires for an app to launch. UIKit no longer calls `application(_:didFinishLaunchingWithOptions:)` with a URL, `application(_:open:options:)`, or `applicationDidEnterBackground`/`WillEnterForeground`. Register plugins and method channels in `AppDelegate.didInitializeImplicitFlutterEngine`, and handle URL opens and background/foreground in the `FlutterSceneLifeCycleDelegate` extension on `AppDelegate`.

iPhone Duo layout facts (iOS 27.1 simulator, hinge moved through Device Hub): the outer display is 466×678 pt and turns to 678×466; the inner display is 951×669 pt open wide and 669×951 turned upright. iOS 27.1 draws a **vertical bar** down one edge: a strip 84 pt wide that holds the camera, the status cluster (174 pt tall, 264 pt while a Live Activity shows in it), and, in native apps, the navigation and tab bar items. It runs down the right of the outer display in portrait (safe area right 84, bottom 34, top 0), down whichever side has the camera in landscape, and down the right of the inner display held wide; the inner display held upright has none (top 82, bottom 34). The fold is a 40 pt band (455.5–495.5 on either axis), reported flat when open and half-opened at Partially Open. The inner display's corners are rounded 55 pt; the outer display's 59 pt on the side away from the hinge and 8 pt beside it. Held wide, the inner display's safe area leaves its top-left corner bare on both sides (top 0, left 0), as does the outer display's far top corner when turned on its side. Propped up, the keyboard covers the whole bottom page: its inset reaches the top of the fold. Opening or closing the device moves the app to the other display and dismisses the keyboard. Native code reports the bar's item column (`UIView.edgeInsets(for: .bar(onEdge:extent: 44))`), the fold (`reservedRegions(kind: .division)`), and the window's corner radii (a hidden view with `containerConcentric` corners) over `xyz.depollsoft.monkeyssh/display_features` (`MainFlutterViewController`, `PlatformDisplayFeaturesController`); the reader is compiled only with the iOS 27.1 SDK (`#if canImport(UIKit, _version: 9127.0.85)`). Screens read the bar from `SystemVerticalBarScope` and fold layouts from `resolveDisplayFold(MediaQuery.of(context))`:
- Wrap a screen's `AppBar` in `VerticalBarAppBar`; with a vertical bar its Back button and actions move into the bar and only the title stays across the top. When the bar runs short (keyboard up, Live Activity showing), the actions farthest from the thumb fold into a menu key, and with one key left Back folds in too; icon buttons, button-style actions, Back/Close and popup menus convert, other widgets stay as keys. Home and the connection screen lay out their own rails (`VerticalBarRail`, `VerticalBarTabs`).
- A native chat's prompt rail (`AcpPromptRail`: one dot per sent message, dragged to pick one, over a line that jumps to the latest) stands in the bar between Back and the trailing keys. While a chat shows, `resolveTerminalVerticalBarCapacity` folds Files, then the extra keys key, into the menu until `AcpPromptRail.minHeight` (70 pt) is free, which happens only with the outer display on its side under a Live Activity. Back, the menu and the keyboard key never fold for it. Without that room (the keyboard covers the bar) it stands in the transcript's 12 pt right margin, where only a drag moves it so taps reach the text; the line takes taps in both places. In the bar, or in a wide window's gutter, it fades while the chat is not scrolling, no further than 3:1 contrast, and still takes touches; in the margin it goes away once the chat is back at the latest.
- Open every modal bottom sheet with `useSafeArea: true` (a test enforces it). A sheet is at most 640 pt wide, so on the inner display it stops short of the bar; without the flag its content still pads by the bar's inset, and it does not line up with sheets that set it.
- Give a Scaffold body side insets (`SafeArea(top: false, bottom: false)`) unless its scroll view already applies them; explicit list or form padding replaces the inset and puts content under the status cluster.
- `PlatformDisplayFeaturesMediaQuery` widens `MediaQuery` padding around a corner the safe area leaves bare to `radius × (1 − 1/√2)` on both edges (16 pt for the inner display; `resolveDisplayCornerPadding`), so content that keeps to the padding clears the curve. Content placed at fixed window coordinates does not.
- The system keyboard spans the whole outer display and covers the bottom of the bar; rails that hold keys end above it (`resolveVerticalBarColumn`).
- Android foldables report folds through the engine; widget tests simulate one with `tester.view.displayFeatures` and a bar with `SystemVerticalBarScope`.

To test a fold layout without moving the simulator's hinge, inject the fold with `PlatformDisplayFeaturesController.debugSetState` from a scratch entry point.

## MonkeyMux Go tests on a Windows dev machine

CI runs the MonkeyMux Go suite on both Linux and Windows (the `go-test` job), because the two platforms cover disjoint sets: most of the suite is `//go:build !windows` and needs `creack/pty` plus the `unixPty` type, while the ConPTY backend tests are `//go:build windows`.

Run the suite locally with `python3 scripts/go_test_parallel.py` (`--race`, `--run REGEXP`). It runs the same tests as `go test ./...` in under half the time by splitting them over processes, and prints only failures.

On a Windows workstation `go test ./...` in `remote/monkeymux` therefore only runs the ~17 portable + Windows-tagged tests. To run the full Linux set locally, use WSL:

```powershell
wsl --install Ubuntu-26.04 --no-launch   # WSL2 kernel ships with Windows; a clean machine may still require a reboot first
```

Then, once the distro is available (after a reboot if Windows prompts for one), install Go (the module needs the toolchain in `go.mod`, not the older apt package) and clone into the **Linux** filesystem:

```bash
curl -sSLO https://go.dev/dl/go1.27.4.linux-amd64.tar.gz
sudo tar -C /usr/local -xzf go1.27.4.linux-amd64.tar.gz
echo 'export PATH=$PATH:/usr/local/go/bin' | sudo tee /etc/profile.d/go.sh
sudo apt-get install -y build-essential   # cgo, needed for `go test -race`

git clone --depth 1 --single-branch file:///mnt/c/path/to/MonkeySSH ~/MonkeySSH
cd ~/MonkeySSH/remote/monkeymux && go test -race ./...
```

**Do not run the suite over `/mnt/c`.** `os.Symlink` fails there without Developer Mode, and `TestAssignCopilotSessionsByWorkingDirectoryNormalizesPaths` has a `t.Skipf` guard, so that coverage is silently lost rather than reported. Cloning into the Linux filesystem gives an LF checkout and working symlinks. A local `file://` clone avoids needing GitHub credentials in the distro; use `--depth 1` because `.git` is several GB.

## Manual testing: tmux navigation

The tmux/MonkeyMux navigator feature requires a real SSH connection to a host running tmux or MonkeyMux. Use the setup script to create a local tmux test environment:

```bash
# Set up local SSH + tmux test environment
./scripts/setup_tmux_test_env.sh

# Run the app in a simulator
flutter run --device-id <simulator-id>

# When done, tear down
./scripts/setup_tmux_test_env.sh teardown
```

The script generates a temporary SSH key, authorizes it for localhost, and creates a tmux session with 3 windows. Follow the on-screen instructions to add a host in the app and test the navigator. For MonkeyMux-specific validation, prefer a host configured with `remoteMuxBackend: monkeyMux` and verify window switching, new-window creation, recent agent sessions, alerts, and session-end recovery.

## Manual testing: Android emulator local SSH

For Android emulator validation against the Mac host, use `10.0.2.2` from the emulator to reach services bound to `127.0.0.1` on macOS. Run the private flavor with JDK 17:

```bash
JAVA_HOME="$(/usr/libexec/java_home -v 17)" \
  flutter run -d emulator-5554 --debug --flavor private -t lib/main.dart
```

A no-auth Paramiko SSH server is useful for quick simulator testing, but make it behave like the Mac default SSH environment:

- Use `/bin/zsh` for both shell channels and exec probes (`/bin/zsh -lc <command>`).
- Set `SHELL=/bin/zsh`, `TERM=xterm-256color`, `COLORTERM=truecolor`, and include Homebrew in `PATH` (`/Users/depoll/homebrew/bin`, `/opt/homebrew/bin`, `/usr/local/bin`).
- Do not launch `bash --noprofile --norc`; it hides Homebrew tools and does not match a normal Mac SSH session.
- Build a clean environment instead of copying the agent process environment; inherited variables such as `TMUX` make TUIs think they are running inside tmux and can change their terminal protocol behavior.
- Honor SSH `pty-req` and `window-change` dimensions by applying them to the local PTY with `TIOCSWINSZ`; otherwise TUIs such as Codex can think the terminal has an invalid size (for example 65,535 rows) and render a blank viewport.
- For OpenCode system-theme testing, create a temp HOME with `.config/opencode/cli.json` containing `{"theme":{"mode":"system"}}` for V2, or `.config/opencode/tui.json` containing `{"theme":"system"}` for V1.

In the app, create or seed a host with hostname `10.0.2.2`, the test server port (for example `2223`), the test username, and no password/key for no-auth. Leave auto-connect fields empty unless you specifically need to test Pro-gated auto-connect behavior. To start a TUI without fragile ADB text input, put a temporary zsh startup command such as `exec opencode` in the test HOME `.zshrc`, then remove it when done. V2 does not accept V1's `--pure` flag.

Useful emulator commands:

```bash
ADB="$HOME/Library/Android/sdk/platform-tools/adb"
"$ADB" shell cmd uimode night no      # light mode
"$ADB" shell cmd uimode night yes     # dark mode
"$ADB" exec-out screencap -p > /tmp/monkeyssh.png
```

ADB text injection is IME-dependent. Prefer separate key events for spaces (`adb shell input keyevent SPACE`) rather than relying on escaped spaces in `adb shell input text`.

### Key gotchas for tmux over SSH exec channels

- **PATH**: SSH exec channels use a minimal PATH that excludes Homebrew. The tmux service sources `~/.profile`, `~/.bash_profile`, and `~/.zprofile` before running commands.
- **Format strings**: tmux's `-F` option does **not** interpret `\t` as tab. Use ASCII Unit Separator (`\x1f`) delimiters instead so window names and titles can still contain `|`.
- **Environment variables**: Exec channels don't share the interactive shell's environment. Use `tmux list-sessions` / `tmux display-message` instead of `echo $TMUX`.

## Store assets, screenshots, and demo videos

Store listing **copy** lives under `ios/fastlane/metadata-*` and `android/fastlane/metadata-*` and stays in git. Keep production and private/beta copy aligned while preserving their distinct app names and beta wording. Validate text limits with:

```bash
python3 scripts/validate_app_store_metadata.py
python3 scripts/validate_play_store_metadata.py
```

Regenerated store **media** (screenshots, App Previews, demo videos) is not committed. Publish it with `scripts/store_assets.sh publish` to the rolling `store-assets` GitHub Release; CI re-hosts the archive as Actions artifacts and Sync Store Metadata / production releases download it before Fastlane upload. Restore locally with `scripts/store_assets.sh download`.

`store/scenes.json` holds the headline and detail of every screenshot page and video scene. `docs/store-assets-prompt.md` describes the pitch, the eight scenes, the voice (fun and a little edgy, plain benefit under the joke) and how the capture works. Read it before changing listing copy or media.

```bash
python3 scripts/generate_store_screenshots.py [ios|android|both|<target>] [--scene NAME] [--render-only]
python3 scripts/generate_store_demo_videos.py [ios|android|both|<target>] [--compose-only]
```

- Everything inside a device frame is the real app on a simulator, an emulator or, for the Mac pages, the capture host, over a private local SSH server and MonkeyMux workspace with live Claude Code, Codex, Copilot CLI and OpenCode chats (`scripts/store_demo_workspace.py`). A capture must fail rather than fall back to a mockup. Do not add fixtures, redaction or capture flags to `lib/` beyond `lib/app/store_capture.dart`.
- `scripts/render_store_screenshots.swift` draws the frame, headline, mascot and notes around the capture. Notes find their target by the text the app reported, so do not hard-code positions.
- The demo workspace has its own `XDG_RUNTIME_DIR`. Without it, a capture shares `~/.monkeyssh/run` with the developer's own MonkeyMux workspaces and can change their settings.
- iPhone Duo pages come from the iPhone Duo simulator. The generator moves the hinge with `hingectl` from the user-level iphone-duo-simulator skill (`STORE_SCREENSHOT_DUO_HINGECTL`, default `~/.agents/skills/iphone-duo-simulator/scripts/hingectl`), which needs no Accessibility permission and works while the Mac's screen is locked. Without it, the generator presses Device Hub's buttons through an Accessibility helper (`STORE_SCREENSHOT_AX_HELPER`, default `~/Library/Application Support/SimAXHelper/ax.py`), which needs Device Hub running and the screen unlocked; set `STORE_SCREENSHOT_DUO_HINGECTL` empty to use that path.
- The Mac app draws its own window into a picture (`_drawMacWindow`; the debug-only `macos/Runner/StoreCapturePlugin.swift` adds web pages), so the screen can be locked. It runs under its own bundle ID, which keeps it away from an installed MonkeySSH, with an in-memory keychain. `both` includes the Mac; `ios` does not. Only a production release uploads the Mac pages.
- Only a scene that is entirely Pro-only gets a Pro badge (`"pro": true`). One native chat at a time is free, so chat scenes stay unbadged.
- `scripts/render_store_film.swift` draws the same look over the video recordings, and `scripts/render_store_music.swift` synthesizes their music. Scenes are cut to its beat (`VIDEO_SCENES` in `scripts/store_media.py`), and nothing cross-fades.
- App Store Connect accepts App Previews only at the exact slot size (iPhone 886x1920, iPad 1200x1600), 15 to 30 seconds long, with an audio track. App Review rejects a device frame or a margin around the recording, so previews stay full screen with overlays. The Google Play promo is uploaded to YouTube by hand.

Publish with `./scripts/store_assets.sh publish --generate all --platform both --sync`. For a guided end-to-end release (copy, media and optional ship), use the repo skill `/prepare-release` (`.agents/skills/prepare-release/SKILL.md`).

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
