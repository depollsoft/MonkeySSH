# MonkeySSH

**Run coding agents on your own servers from iPhone, iPad, or Android.** Start a task at your desk, check the diff from your phone, and answer a permission request without opening your laptop. MonkeySSH brings native chat, an SSH terminal, and SFTP into the same workspace.

[App Store](https://apps.apple.com/app/monkeyssh/id6758901191) · [Google Play](https://play.google.com/store/apps/details?id=xyz.depollsoft.monkeyssh) · [Releases](https://github.com/depollsoft/MonkeySSH/releases/latest) · [Privacy](docs/privacy-policy.md)

[![CI](https://github.com/depollsoft/MonkeySSH/actions/workflows/ci.yml/badge.svg)](https://github.com/depollsoft/MonkeySSH/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

## From the terminal to your phone

1. **Connect to your host.** Use a password or SSH key. If you already have a server list, import it from `ssh_config`.
2. **Open a project.** Launch a coding agent in a MonkeyMux window. Choose native chat to read tool calls and review changes, or use the terminal for the full CLI.
3. **Keep working across devices.** Leave the agent running on the host. Reconnect to the same window, follow the conversation from another device, or browse the project's files over SFTP.

[![Three MonkeySSH screens on iPhone: a finished agent chat, an agent asking to deploy, and Claude Code getting a review from Codex](https://github.com/depollsoft/MonkeySSH/releases/download/store-assets/monkeyssh-agent-workspace.png)](https://github.com/depollsoft/MonkeySSH/releases/tag/store-assets)

One connected native chat is free, and [MonkeySSH Pro](#monkeyssh-pro) adds more at once. [See screenshots and videos for iPhone, iPhone Duo, iPad, Android, and Mac](https://github.com/depollsoft/MonkeySSH/releases/tag/store-assets).

## Save several projects on one host

In **Edit Host → Launch after connect**, choose **Plain SSH**, **MonkeyMux** or **tmux**. Select **Add project** and enter a remote directory and a name. You can also open a folder's menu in **Files** and choose **Add as project**. Each project can use its own light and dark terminal themes with Pro.

- **Plain SSH** starts a login shell in the selected directory. The first project is the default. A new login starts a fresh shell.
- **MonkeyMux and tmux** use the project name as the workspace or session name. The directory applies when the workspace is created. Reopening it keeps the running windows and their current directories. The original workspace remains the default.

In **Hosts**, tap the host to open its default project or tap a folder below it to open that project. **Connections** groups projects that share one SSH login. Close one project to leave its siblings running, or choose **Disconnect all projects** to close the group. The last close releases the shared login. **New connection** creates an independent login. Changes to credentials or the jump route can also require a new login.

Once a host has a project besides its default one, tap **projects** in the Hosts header to list everything by project instead. Projects with the same name are grouped across hosts, with each host's open windows underneath. Open projects come first, and the app remembers the view you chose. Default projects are left out because opening their host opens them.

Tap a project heading to collapse the hosts and windows under it. The heading still counts windows whose agents are waiting for you. Tap its pin to keep the project at the top. For a project on a single row, choose **Pin to top** in its menu. The app remembers your collapsed and pinned projects.

When the app comes back from the background or after an unexpected close, MonkeySSH reconnects the hosts and projects that were still open, a few at a time. It waits for you to open a project before starting a shell. To turn this off, use **Settings → Terminal & Input → Reconnect open hosts**. To connect to a host every time you open the app, even if you had closed it, turn on **Edit Host → Connect when the app opens**. Nearby sync, encrypted host transfers and app backups include project settings. Files and running workspaces stay on the server.

## Give agents project instructions

Open the terminal menu and choose **Options**, then **Custom instructions**. Select **Project** to edit `.agents/monkeymux.md` in the current folder or **User** to edit `~/.agents/monkeymux.md` on the host. The SFTP editor can create either file.

For example, put the test command in your project's file so you don't have to repeat it in every chat.

```markdown
Run `flutter test test/presentation/widgets` after changing a widget.
If a test fails, include its name and the first failing assertion.
```

MonkeyMux reads user instructions first, then project files from the Git root down to the launch folder. Supported agents receive them in new terminal and native chat windows. [How each agent loads instructions](remote/monkeymux/README.md#custom-instructions)

## Coding agents

MonkeySSH supports Claude Code, Copilot CLI, Codex, OpenCode, Antigravity, Pi, Hermes, OpenClaw, Grok Build, and Muse Code (with deprecated legacy support for Cursor Agent, which is now Grok Build). Each one can open as a terminal window or as a native chat. Available chat controls depend on the agent's ACP adapter. [Muse Code setup and support](docs/muse-code.md).

- **Native agent windows** run the agent through the Agent Client Protocol (ACP) over SSH and a persistent MonkeyMux bridge, so a conversation keeps running while the phone sleeps or the connection drops. Prompts, tool calls, plans, diffs, permission requests, images, and attachments from your photos, files, or the remote host over SFTP all render natively. Sessions can be resumed, forked, stopped, or deleted, and background completions and permission requests raise notifications.
  While an agent is responding, tap the queue button to send a follow-up later. If the agent supports steering, hold or swipe up from the queue button and slide to **Steer now** or **Queue message**.
- **Inline terminal commands** run on the connected host in the chat's working directory. Type `!git status` to send the command, exit status and terminal output to the agent when it finishes. Type `!!git status` to keep the result in this chat only. Tap the sharing label to switch before running. Reopening the same window on this device restores recent runs in place without executing them again. A separate window starts with its own command history.
- **Agent window mode** decides whether a launch opens native chat, a terminal window, or asks each time.
- **Recent sessions** use the same picker in chat and the terminal. Find live MonkeyMux windows for the current project alongside sessions from installed agents that support resuming.
- **Saved launch presets** with working-directory changes, MonkeyMux workspace names or tmux session names, extra arguments, YOLO mode where the agent supports it, and optional one-tap automation.
- **Agent Management** installs, repairs, and updates agent CLIs and ACP adapters on the connected host through npm, pipx, Homebrew, or the agent's own updater. It shows installed and latest versions, updates supported installations together, and flags available updates with a dot on the terminal menu. Expand **Changes since** on an agent with an update to read what the update adds, or **Latest changes** in the details of any other agent. Tools that need a manual install or update are labeled. Hold an installed agent to hide it on this host. Its CLI and adapter no longer count toward the update dot or **Update all**. Hidden agents stay out of new-session and recent-session pickers and agent handoff. Existing windows stay accessible. Expand the hidden group to update an agent individually or hold it again to unhide it. With a keyboard, expand the agent’s details and tab to **Hide agent** or **Unhide agent**.
- **Remote window navigation** for discovering sessions and windows, tracking the active pane path, launching agents into persistent workspaces, and switching windows from a bottom sheet or wide-screen sidebar.
- **IME keyboard support** so autocorrect, suggestions, swipe typing, keyboard dictation, and password-friendly prompt input behave more like a normal mobile text field, even in a terminal.
- **Safer command handling** with review prompts for suspicious pasted or auto-run shell text before it is inserted or executed.
- **Remote clipboard sync** so it is easier to move code and commands between your device and the remote machine.

Native Codex chats use the host's `codex` executable so they can use the same models as the terminal. Set `CODEX_PATH` in your host's shell profile to select a specific executable. If the variable is unset and MonkeySSH can't find `codex`, the `codex-acp` adapter uses its bundled copy. Open a new native window to pick up a change.

### Ask a side question

In native chat, choose **+ → Side chat** or send `/ask Why did you choose that approach?`
Send `/ask` on its own to type your question in the sheet. It opens immediately,
even while the main task is running. The aliases `/btw`, `/wtf`, and `/side` work
the same way. Ask follow-ups in the sheet and close it to return to the main
chat. Any files you attached stay in the main draft.

Side chats use a second live session (Pro) on the same host with the same
agent. MonkeySSH sends a snapshot of recent conversation context with the
first question, including relevant command output and file changes. It leaves
queued messages and drafts out. Side chats are text-only and decline ACP
permission requests. The agent may use its own tools and keep session history.

## Feature overview

| Area | What you get |
| --- | --- |
| **SSH connections** | Password and key auth, jump hosts, cancellable connection attempts, multiple concurrent sessions, host organization, search, favorites, home-screen shortcuts |
| **Terminal** | xterm-256color, customizable themes, adjustable fonts, modifier keys, function keys, gestures, macros, bell, inline images and animations, tap-to-show keyboard, and IME-friendly typing with autocorrect, swipe, keyboard dictation, and password-friendly prompt input |
| **Native agent chat** | ACP conversations for supported agents with streamed responses, tool progress, plans, diffs, permission controls, images, attachments, slash commands, model and mode selectors, session history, fork, and background notifications |
| **Coding workflow** | Terminal or native window per agent, AI session picker, scoped recent session resume, MonkeyMux/tmux launch flows, MonkeyMux workspaces shared with your desktop, window switcher, wide-screen sidebar, clickable file paths, shared clipboard, safer paste review |
| **Agent Management** | Install, repair, and update agent CLIs and ACP adapters on a host, installed and latest versions, update all, update indicators on the terminal menu |
| **Files** | SFTP browser, upload/download, remote file creation, direct remote text editing, syntax highlighting, path-aware navigation from terminal output |
| **Automation** | Snippets, variable-aware snippet insertion, host auto-connect commands, saved agent launch presets |
| **Networking** | Local and remote port forwards for tunnels, dashboards, previews, and remote services, live per-session forward controls, automatic proxying for detected remote listeners, an in-app browser for forwarded ports with file uploads, downloads, and site permissions, and Android device debugging over the current SSH session |
| **Keys and trust** | Generate, import and export Ed25519, hybrid ML-DSA-44 + Ed25519 and RSA keys, verify SSH host fingerprints, track trusted hosts locally |
| **Security and portability** | PIN + biometrics, auto-lock, encrypted offline transfer bundles, encrypted full-app migration packages, no required cloud sync, telemetry sharing off by default |

For post-quantum sign-in, choose **ML-DSA** in **Add SSH Key** or **Generate a post-quantum key** in **Key Login**. The server must accept `ssh-mldsa44-ed25519`, enabled in [OpenSSH 10.6](https://www.openssh.org/txt/release-10.6). Regenerate any experimental `ssh-mldsa44-ed25519@openssh.com` keys before importing them. Ed25519 remains the default for compatibility.

Tap the terminal title to see the negotiated algorithms for the destination and each jump. **Require post-quantum SSH** in the host editor limits new connections to ML-KEM-768 + X25519 key exchange and hybrid ML-DSA-44 + Ed25519 signatures for both the server and your login. Configure each jump separately. First install and test your hybrid login key, confirm the server has a hybrid host key, and verify any changed fingerprint through a trusted channel. Strict mode skips passwords and keyboard-interactive login, including extra prompts. Keep a separate recovery method available. The setting is local to the device for nearby sync and included in encrypted host exports and backups.

Key Login installs the public key over SSH and verifies a new login before switching the host to that key. If a server starts presenting a hybrid host key, verify its new fingerprint with the administrator before replacing a saved key. Session key exchange separately prefers `mlkem768x25519-sha256` whenever the server offers it.

The SFTP editor opens UTF-8 text files up to 10 MB. It shows files over 1 MB in pages, including Markdown source. Use the arrows to turn pages or tap the page number to jump. **Save** writes the entire file, including edits on other pages.

SFTP opens `.html` and `.htm` files as source initially. On Android, iOS, and macOS, choose **Preview** to render the entire HTML document, including unsaved edits across pages, or **Preview HTML** from the file menu to open the saved version. Start with the top-level `index.html` to use its folder as the site root.

To open HTML in preview on all hosts, choose **Enable** in the preview or turn on **Settings → Terminal & Input → Preview HTML by default**. Turn the switch off to return to source first. **Edit** always opens the source.

The preview runs inline and local JavaScript. Follow links within the site or confirm an outside link to open it in your device’s browser. The preview loads web assets over SFTP, skips symlinks, and limits each file to 10 MB. Scripts run in a sandbox without network requests or browser storage.

## MonkeySSH Pro

MonkeySSH Pro is a monthly or annual subscription. It unlocks:

- parallel native chats with instant switching, session forks, and side chats
- agent launch presets and recent terminal-session discovery
- Agent Management, automatic update checks, and usage rings for supported agents
- SSH agent forwarding
- auto-connect automation
- encrypted host and key transfers
- encrypted backups and [nearby device sync](docs/nearby-sync.md)
- host and project terminal themes

Core SSH, terminal, SFTP, the agent window mode choice, and one connected native chat with supported chat and tool controls stay available without Pro.

## Backup and sync

On Mac, iPhone, iPad, Android, Windows or Linux, open **Settings → Import & Export → Nearby sync**.
Start a group on a device with Pro. Your other devices can join to share Pro
and the library, including passwords and private keys. Keep at least one
purchase device syncing with the group every 30 days. On each additional
device, choose **Scan code** or **Enter code** (Windows and Linux use **Enter code**).
For camera-free pairing, choose **Show text code** on
the device displaying the QR. Select **Preview libraries** to compare item
counts. Merge both libraries or confirm which one should replace the other.
Keep MonkeySSH active on the same local network
to sync edits automatically or tap **Sync now**. Use **Export app data** to
save a separate encrypted recovery copy. See [pairing, conflicts and recovery](docs/nearby-sync.md).

## Privacy and telemetry

MonkeySSH stores hosts, keys, snippets, transfer packages, and settings on device. SSH, SFTP, clipboard, port-forwarding, and agent conversation traffic goes directly between your device and the servers you configure.

Firebase Analytics and Crashlytics are compiled only into telemetry-enabled builds and stay off until you opt in. Opt-in analytics uses coarse allowlisted events for broad feature usage, setup funnels, connection reliability, SFTP transfer outcomes, remote window usage, and agent launch/session-history usage. It excludes hostnames, usernames, IP addresses, commands, terminal output, file paths, file names, tmux session/window names, clipboard contents, passwords, passphrases, private keys, tokens, and raw SSH/SFTP/tmux data.

## Platforms

Store releases target iPhone, iPhone Duo, iPad, Android, and macOS (Mac App Store and TestFlight).

Download desktop builds from [GitHub Releases](https://github.com/depollsoft/MonkeySSH/releases/latest).

**Mac without the App Store** — Open the universal `.dmg` on Apple silicon or
Intel and drag **MonkeySSH Direct** to Applications. Launch the installed copy.
It keeps its own library and Keychain entries, so the Mac App Store version
can stay installed. To share Pro and your library, join your existing group
under **Settings → Import & Export → Nearby sync**. The direct build has no
store checkout or restore flow.

Choose the **Windows x64 installer** for a Start menu entry, or extract the entire
portable ZIP and run `monkeyssh.exe`. On **Linux x64**, install the `.deb`
with `sudo apt install ./MonkeySSH-1.2.3-linux-amd64.deb` (substitute the
downloaded filename), or make the AppImage executable and run it. The Linux
build targets Ubuntu 24.04 and compatible systems. It uses GTK 3, a desktop
Secret Service keyring and Avahi for Nearby sync.

See [desktop verification and setup](docs/deployment.md#desktop-downloads)
to check a package before installing it. GitHub desktop builds check for stable
updates daily. Under **Settings → About → Automatic updates**, you can turn off
future checks or check manually. MonkeySSH Direct installs updates when you
quit. Windows installs when you close all windows.
An AppImage updates in place for the next launch. Debian users choose **Install
update** and approve the system prompt. No update forces an SSH session to close.

## Development

```bash
./scripts/build_monkeymux_assets.sh
flutter pub get
dart run build_runner build
flutter analyze
dart format .
flutter test
```

MonkeyMux executables are generated build outputs rather than Git-tracked
files. The ensure script cross-compiles all supported remote-host targets with
the pinned Go toolchain and skips the work when its inputs have not changed.

### Android builds

Use **JDK 17** for Android and Gradle work in this repo:

```bash
export JAVA_HOME="$(/usr/libexec/java_home -v 17)"
```

### Integration and manual testing

```bash
flutter test integration_test
```

To test tmux navigation against a real SSH target:

```bash
./scripts/setup_tmux_test_env.sh
# ... run the app and connect to localhost ...
./scripts/setup_tmux_test_env.sh teardown
```

For deterministic ACP validation over a real SSH exec channel and persistent
MonkeyMux bridge, see [ACP manual testing](docs/manual_testing_acp.md).

## Deployment

Release automation, app variants, store setup, and signing details live in [docs/deployment.md](docs/deployment.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE).
