# MonkeySSH

MonkeySSH is a Flutter SSH client (`lib/`) with a Go helper
(`remote/monkeymux/`) that keeps terminals and agent chats running on the host.

- Branch from `origin/main` and target `main`. Never use `git stash` because
  worktrees share the stash list.
- Keep secrets and user content out of logs and telemetry. This includes host
  and user names, addresses, paths, titles, commands, clipboard contents and
  raw SSH, SFTP, tmux or terminal data. Log categories, counts and timings.
- Keep visible output, status and animations equally responsive while watching
  and typing. Save power on hidden or redundant work.

## Check a change

For the app, use these wrappers in place of `flutter analyze` and `flutter test`.
In a fresh worktree, `flutter_test_fast.py` builds the missing MonkeyMux assets
and fetches packages. Before other Flutter commands, run
`scripts/build_monkeymux_assets.sh` then `flutter pub get`.

| From the repo root | Command |
| --- | --- |
| Analyze Dart | `python3 scripts/dart_analyze_fast.py --fatal-infos [files]` |
| Test Flutter | `python3 scripts/flutter_test_fast.py <files>` (pass all files in one run) |
| Repeat one test file on macOS or Linux | `python3 scripts/flutter_test_warm.py <file> [--plain-name <name>]` |
| Test MonkeyMux | `python3 scripts/go_test_parallel.py` (supports `--run REGEXP` and `--race`) |
| Before every push | `scripts/dev_check.sh` (format, analysis and tests for changed files) |

- **Bugs.** Reproduce the symptom before editing, ideally with a failing test.
  Run the same check afterwards. Say if you couldn't reproduce it.
  Compare with a clean baseline using `python3 scripts/on_main.py <command>`
  (add `--dir remote/monkeymux` before a Go command).
- **Visual changes.** Include before and after images in the final reply.
  `python3 scripts/widget_shots.py` captures both versions in light and dark
  and prints the Markdown to paste. See `--help` for the scene format.
- **Shell.** Redirect test and analyzer output to a file before filtering it so
  you keep the exit status. Quote globs for zsh. Delete by exact path with
  `rm` or `rmdir`, without recursion, force flags or globs.
- **Windows.** Use `PYTHONUTF8=1`. Pass multiline code and patterns to Python
  on stdin to avoid pyenv rewriting arguments. In Git Bash use
  `MSYS_NO_PATHCONV=1` for Git paths like `origin/main:.github/x`.

## Project conventions

- **Flutter.** Import `package:material_ui/material_ui.dart` and
  `package:cupertino_ui/cupertino_ui.dart` in place of the SDK equivalents.
  Use `findTooltip` from `test/helpers/tooltip_finder.dart` in widget tests.
  Follow the [app guide](docs/app-development.md) for layouts, focus, battery
  use, diagnostics, telemetry, ratings and iOS lifecycle or signing changes.
- **Builds.** Use JDK 17 for Android and Gradle (on macOS,
  `export JAVA_HOME="$(/usr/libexec/java_home -v 17)"`). For the iOS simulator
  use `FLUTTER_XCODE_ARCHS="$(uname -m)" flutter build ios --simulator --flavor private`.
- **MonkeyMux.** Run Go commands in `remote/monkeymux/`. Bump
  `monkeyMuxVersion` in `main.go` for every helper change except tests and
  docs so running servers pick up the new binary. Windows skips Unix tests.
  Compile them with `GOOS=linux CGO_ENABLED=0 go vet ./...`. To run them in
  WSL, clone into its Linux filesystem so symlinks work outside `/mnt/c`.
- **Terminal emulation.** In `third_party/xterm/`, run the
  [esctest suite](third_party/xterm/test/esctest/esctest_test.dart) and remove
  newly passing cases from `test/esctest/expected_failures.txt`.
- **SSH testing.** See [local tmux and Android setup](docs/local-ssh-testing.md)
  and [native chat validation](docs/manual_testing_acp.md).
- **Workflows.** Follow the [lockfile and background step rules](.github/workflows/AGENTS.md).
  Leave [Cloud Functions deployment](docs/push-notifications.md#deployment) to CI on `main`.
- **Skills.** Edit `.agents/skills/`. Run `python3 scripts/sync_claude_skills.py`
  after adding or renaming a skill or changing its front matter.

## Pull requests

Open PRs without `ready-for-ci`. Copilot reviews each push to a non-draft PR.
Use `python3 scripts/pr_next.py <number>` to see what needs attention. When
waiting, run it with `--wait` in the background instead of polling.

- For a merge, add `ready-for-ci` only after Copilot has reviewed the current
  head and all review threads are resolved. CI consumes the label. Confirm
  the PR reaches `MERGED` because the queue can drop it.
- For a requested device preview, add `ready-for-ci` to trigger the Android
  and iOS previews. Leave merging to the user.

## Store assets

Read [the store guide](docs/store-assets-prompt.md) before editing copy or
media. Commit listing copy and feature graphics. Publish screenshots, previews
and demo videos with `scripts/store_assets.sh publish` and keep them out of Git.
Use the [prepare-release skill](.agents/skills/prepare-release/SKILL.md) for releases.
