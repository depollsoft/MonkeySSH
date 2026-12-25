# Manual and local testing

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

**Do not run the suite over `/mnt/c`.** The repository has no `.gitattributes` and Git for Windows checks out CRLF, so `gofmt -l` flags every file. `os.Symlink` also fails on `/mnt/c` without Developer Mode, and `TestAssignCopilotSessionsByWorkingDirectoryNormalizesPaths` has a `t.Skipf` guard, so that coverage is silently lost rather than reported. Cloning into the Linux filesystem gives an LF checkout and working symlinks. A local `file://` clone avoids needing GitHub credentials in the distro; use `--depth 1` because `.git` is several GB.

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
