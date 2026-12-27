# Local SSH testing

## tmux and MonkeyMux navigation

Use a real SSH connection. On a Mac with tmux installed and localhost SSH
available, run [scripts/setup_tmux_test_env.sh](../scripts/setup_tmux_test_env.sh)
from the repo root. It temporarily adds a key to `~/.ssh/authorized_keys`
and replaces any existing tmux session named `monkeyssh-test` with a
three-window session.

1. Run `flutter run --flavor private -d <simulator-id>` and add the test host
   using the key and connection details printed by the script.
2. Check switching and creating windows and recovery when the session ends.
   For MonkeyMux, select `remoteMuxBackend: monkeyMux` on the host and also
   check recent agent sessions and alerts. See [native chat tests](manual_testing_acp.md).
3. Run `scripts/setup_tmux_test_env.sh teardown` to remove the test key and
   session when finished.

SSH exec channels have their own environment. Check the login profile for
Homebrew paths and use `tmux list-sessions` or `tmux display-message` to query
state. An interactive shell's `$TMUX` won't carry over. For `tmux -F`, separate
fields with the ASCII unit separator (`\x1f`). A literal `\t` stays literal
and window titles can contain `|`.

## Android emulator on a Mac

The emulator reaches services on the Mac's loopback interface at `10.0.2.2`.
Use the test server's port, username and authentication. Leave auto-connect
empty unless testing that Pro feature.

```bash
export JAVA_HOME="$(/usr/libexec/java_home -v 17)"
flutter run -d emulator-5554 --debug --flavor private -t lib/main.dart
```

For a local test server, match the Mac's usual SSH sessions.

- Use `/bin/zsh` for interactive shells and `/bin/zsh -lc` for exec probes.
  Start with a clean environment and temporary home. Include Homebrew in
  `PATH` and set `SHELL=/bin/zsh`, `TERM=xterm-256color` and `COLORTERM=truecolor`.
  An inherited `TMUX` can change how terminal apps behave.
- Apply both `pty-req` and `window-change` sizes to the local PTY with
  `TIOCSWINSZ`. A bogus row count can leave the viewport blank.
- To start a terminal app without depending on the emulator's input method,
  put its `exec` command in the test home's `.zshrc` for the run. For OpenCode
  system theme tests use `{"theme":{"mode":"system"}}` in
  `.config/opencode/cli.json` for V2 or `{"theme":"system"}` in
  `.config/opencode/tui.json` for V1.

Use `adb shell cmd uimode night yes` or `no` to switch themes,
`adb shell input keyevent SPACE` to enter spaces and
`adb exec-out screencap -p > /tmp/monkeyssh.png` to capture the screen.
