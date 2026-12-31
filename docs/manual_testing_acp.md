# ACP over SSH validation

Use the deterministic fake provider before testing a network-backed agent. It
uses ACP v1 over stdio, needs no credentials, never calls the network, and emits
small fixed fixtures for every supported surface.

## Automated harness

From the repository root on a machine with localhost SSH access:

```bash
./scripts/setup_acp_test_env.sh
source "$HOME/.local/state/monkeyssh/acp-test/env.sh"
flutter test test/integration/acp_ssh_bridge_e2e_test.dart
./scripts/setup_acp_test_env.sh teardown
```

The setup script reuses the localhost SSH-key helper used by the tmux harness.
It builds the current `remote/monkeymux` source, installs it and
`fake-acp-provider` in an isolated state directory, verifies key-only localhost
SSH, and prints the exact MonkeySSH host and provider configuration. Teardown
stops bridges labeled `MonkeySSH ACP E2E`, removes the authorized test key, and
deletes the isolated files.

The SSH test is skipped with setup instructions unless
`MONKEYSSH_RUN_LOCAL_SSH_E2E=1` and the printed environment is loaded. The
credential-free provider protocol and script checks always run in CI:

```bash
flutter test test/scripts
```

Automated coverage includes initialization and auth metadata, create/list/load/
resume/close, config options, slash commands, user/assistant/thought replay,
plan and usage updates, tool creation/update, exact permission choices, bounded
image/resource content, prompt cancellation, SSH disconnect/reconnect replay,
and bridge stop. The fake-provider script tests also drive sign-in methods and
logout, form and URL elicitation, `$/cancel_request` in both directions, and a
client terminal embedded in a tool call.

## Fake-provider app setup

Use the values printed by `setup_acp_test_env.sh`:

1. Add the localhost SSH host with the generated key.
2. In **Settings → Agents → Custom providers**, add `Fake ACP v1`.
3. Set the command to the printed absolute `fake-acp-provider` path.
4. Approve that exact command and use the printed working directory.
5. Configure the host to use MonkeyMux, connect its terminal, and open the
   window navigator.
6. Choose **New Window → Other native agent**, select `Fake ACP v1`, and start
   the session.

The provider advertises these commands:

- `/echo` replies with the given text.
- `/fixtures` emits all rendering fixtures and a permission request.
- `/wait` stays active until Cancel is tapped.
- `/elicit` asks for structured input with a form.
- `/elicit-url` asks the user to open a page, then sends `elicitation/complete`.
- `/cancel-permission` requests a permission and withdraws it with
  `$/cancel_request`.
- `/terminal` runs a two-line command in a client terminal, embeds it in a
  tool call next to an embedded text resource, then releases the terminal.

Start the provider with `--require-auth` to reject session setup until the user
signs in. It advertises one `agent` method, a `terminal` method when the client
supports terminal auth (the method reruns the provider with `--login`), and
logout.

## Mobile one-handed flow

Test on the smallest supported phone size:

1. Open a MonkeyMux terminal and its window navigator with one thumb.
2. Choose **New Window → Other native agent** and create a fake-provider session
   without rotating the device.
3. Enter `/fixtures`, select it from the slash-command picker, and send.
4. Scroll through thought, plan, tool, image, resource, and usage cards.
5. Choose each permission option in separate turns; the exact choices are
   **Allow once**, **Always allow**, **Reject once**, and **Always reject**.
6. While a response streams, type and queue a follow-up; verify the submitted
   text moves into chat immediately and the keyboard remains open.
7. Type `/` and continue entering a command while autocomplete stays visible
   without dismissing the keyboard. Then run `/wait` and tap Cancel. No
   critical control should require a two-handed reach or be hidden behind the
   keyboard/safe area.
8. Tap the toolbar's keyboard button: the keyboard closes and the composer
   folds to one row of **+**, the draft's first line, and send, with an
   attachment count on **+** if anything is attached. Tap it again: the
   composer opens upward with the keyboard, and **+** and send stay where they
   were. On Android, close the keyboard with Back, then tap the button: it
   folds the composer instead of doing nothing.

Check VoiceOver/TalkBack labels, Dynamic Type/font scaling, landscape, and
light/dark mode while completing the same flow.

With an agent that streams reasoning, watch the collapsed thought summary. A
highlight should sweep across the text until the thought ends. Expand it while
it streams: only the `Thinking…` label should shimmer, not the reasoning below.
With Reduce Motion enabled, both should stay still as new text arrives.

## Inline terminal commands

1. In a native chat on a POSIX host, run `!printf 'first\n'`. Verify that the
   agent receives the command, its output and exit status once. Start a second
   command while the agent is busy and check that its result queues.
2. Type `!pwd`, tap **Send output to agent** to switch to `!!pwd`, and run it.
   Check that it produces a terminal card without starting or queuing a turn.
   Tap **Run again without sending** and verify both runs stay in the thread.
3. Send a follow-up, restart the app and reopen the window. Check the order of
   messages and runs, search for `first`, and copy the output. No command or
   agent turn should start on restore.

## Resume in place

Use a real agent that has earlier sessions on the host (Claude Code or Codex).

1. Open a native window, type `/res`, and pick `/resume` from the
   slash-command picker. The session sheet opens and nothing is sent to the
   agent. The terminal's overflow menu offers the same sheet as **Resume
   Session**.
2. Rows appear within about a second. The open session is marked `current`
   and does not respond to taps.
3. Pick an earlier session. The current chat stays on screen with a
   `loading <title>` strip above the composer, then the same window shows the
   earlier session's history. The navigator still lists one window for it.
4. Send a prompt. The agent answers with the earlier session's context.
5. Start a turn, run `/resume` while it streams, and pick a session. A message
   says to stop the current turn first, and the chat is unchanged.
6. Background and reopen the app. The window reopens on the resumed session.
7. Send `/resume <session ID>`, then try `/resume Fix the parser` with the
   full name of a recent session. Each should load directly in the same
   window. Names ignore case and need no quotes. If two sessions have the
   same name, only those sessions should appear in the picker.
8. Try an unknown multiword name and the current session ID. The chat should
   stay open and ready to send. A single word that matches no name is tried
   as an ID, so IDs outside the recent list can still work.

## Editing a sent message

Use a real agent that supports `session/rewind`: Claude Code with
`claude-agent-acp` 0.119 or later, or Codex with `codex-acp` 2.17 or later. Neither can
go back to before the first message of a chat.

1. Send two prompts, the second one asking for a file change, and let both
   finish. Tap the time under the second message, then the pencil. Confirm. The
   message and its reply leave the chat, its text is in the composer, and the
   file is still changed.
2. Change the text and send it. The agent answers with no memory of the
   removed turn. Reopen the chat: the removed turn does not come back.
3. While the agent answers, open the corner of an earlier message. There is no
   pencil until the turn ends.
4. Edit a message, send it, and background the app until it reconnects while
   the agent still works. The removed messages do not come back.

## Usage limits and links between agents

1. Open a Claude Code or Codex chat signed in with a subscription. The chat's
   menu has **Usage limits**. It lists the same limits as `/usage`, and they
   change after a turn without reopening the sheet.
2. With Pro and usage rings on, the ring of that window follows the same
   figures.
3. Ask for a subagent. Tap the button beside "Main agent → ...". The subagent's
   transcript opens at the prompt it got. On its answer the button opens the
   transcript at that answer.

## Tool output, resources, and permission details

1. Run `/terminal`. The tool card shows `$ sh -c ...`, the first line, a
   blinking cursor while the command runs, then the second line and `exit 0`
   with a check icon.
2. Collapse and expand the card after the turn ends. The output is still there
   even though the provider released the terminal.
3. Tap the `terminal-notes.md` chip in the same card. A sheet shows the
   embedded text in a code block with a copy action. It offers no "Open in
   files" button because the URI is not a remote path.
4. Run `/fixtures` and check that the permission prompt names the tool and its
   path rather than a raw tool ID.
5. Reconnect the app after a `/terminal` turn. The card says the terminal
   output is no longer available instead of expanding onto nothing.

## Sign-in, elicitation, and withdrawn requests

- With `--require-auth`, starting a session opens the sign-in sheet. The
  `agent` method signs in and the session starts. The `terminal` method opens
  the sign-in terminal, and a zero exit starts a fresh session. With a real
  agent whose login waits on a browser, Cancel sign-in sends
  `$/cancel_request`.
- Sign out from the chat menu. The next new session asks to sign in again.
- `/elicit` shows a form with defaults filled in. Submit, Decline, and
  swipe-to-dismiss answer `accept`, `decline`, and `cancel`, and the reply
  text echoes the result.
- `/elicit-url` shows the full URL with its host emphasized. Opening it sends
  `accept` first, and the "Continue in browser" row clears when the provider
  sends `elicitation/complete`.
- `/cancel-permission` shows a permission prompt that disappears on its own.
  Background the app before it is withdrawn and confirm reconnect does not
  bring the prompt back.

## MCP servers and additional directories

1. In **Settings → agents → MCP servers**, add one stdio server and one HTTP
   server with a header. Mark only the stdio server as a default.
2. Open the new-session sheet. The stdio server is preselected. Add an
   additional directory and start the session.
3. Ask the agent to list its MCP tools. Stdio servers are always sent; HTTP
   and SSE servers are sent only when the agent advertises them. A skipped
   server shows up as a count in the chat, never by name.
4. Ask the agent to read a file in the additional directory. File reads and
   writes inside it are allowed.
5. Reopen the session from Recents and confirm it keeps the same servers and
   directories.

## Native A2UI and MCP Apps

Use a new chat with a configured stdio or Streamable HTTP MCP server and an
agent that accepts session MCP servers. MonkeyMux 0.1.333 proxies these
servers. The provider's own private MCP connections can bypass that proxy.
A self-contained ACP embedded resource can still render without a proxy,
but its buttons have no server to call.

For a minimal [A2UI v1.0](https://a2ui.org/specification/v1.0-a2ui/) check,
have the server return this MCP tool result. Also list `a2ui_action` with
`_meta["org.a2ui/ui"].visibility` set to `["app"]` so the renderer can send
the approved event back to the server.

```json
{
  "content": [{"type": "text", "text": "Choose a branch for the report."}],
  "_meta": {
    "org.a2ui/ui": {
      "messages": [{
        "version": "1.0",
        "createSurface": {
          "surfaceId": "report",
          "catalogId": "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json",
          "dataModel": {"branch": "main"},
          "components": [
            {"id": "root", "component": "Column", "children": ["branch", "submit"]},
            {"id": "branch", "component": "TextField", "label": "Branch", "value": {"@path": "/branch"}},
            {"id": "submit", "component": "Button", "child": "label", "action": {"event": {"name": "report", "context": {"branch": {"@path": "/branch"}}}}},
            {"id": "label", "component": "Text", "text": "Create report"}
          ]
        }
      }]
    }
  }
}
```

1. Confirm the native form appears once, including on a platform without
   a WebView. Edit the branch, tap **Create report**, and cancel. No tool
   call should reach the server. The branch should keep its edited value.
2. Submit again. Verify the server and arguments before tapping **Send action**.
   Only that server should receive `a2ui_action`. Return an `updateComponents`
   or `updateDataModel` message for `report` and check the card updates.
3. Repeat with the message array serialized as the text of an
   `application/a2ui+json` resource under `a2ui://`. For a linked template,
   set `_meta["org.a2ui/ui"].resourceUri` on the descriptor or result.
   Check that **Load view** reads the template on demand. A dual-mode tool
   can suppress its template with an empty URI list and use its
   [HTML MCP App](https://modelcontextprotocol.io/extensions/apps/overview).
4. Verify read-only chats cannot submit. A malformed layout should leave the
   server's text summary available.

The renderer supports fixed layouts from the Basic catalog, with text,
icons, dividers, cards, rows, columns, static lists, text fields, choices,
checkboxes, sliders and event buttons. It reads one linked template per
result and accepts inline updates in the same result or an action reply.
Each card owns its state. Keep a text fallback for unsupported catalogs,
function calls, validation expressions, remote media and automatic data
model synchronization. See the [A2UI MCP binding](https://a2ui.org/specification/v1.0-mcp-extension-specification/)
for the wire format and [MCP capability negotiation](https://modelcontextprotocol.io/extensions/overview)
for the differences between initialization and per-request metadata.

## Agent handoff

Needs a MonkeyMux host with two agents installed, for example Claude and
Codex, and **Settings → agents → Agent handoff** turned on (it is off by
default). Chats started before the setting was turned on do not have the tools.
MonkeyMux runs the handoff on the host, so it carries on while the app is away.

1. Open a Claude native chat and ask it to hand a small task to Codex, such as
   "have Codex review calc.py and tell me what it found".
2. Codex appears in Claude's chat as a subagent, named **Codex · <summary>**
   as soon as Claude hands the task off. No window is added to
   the window bar. Open the subagent: the task is its first message, followed
   by what Codex says and does. Claude's window shows as working for as long
   as Codex is.
3. When Codex finishes, Claude gets its final message: in the tool's result if
   Claude chose to wait, otherwise as a folded **Codex finished** entry in
   Claude's chat, after which Claude answers. Send Claude something while
   Codex is still working and confirm the result waits its turn behind it.
4. Hand off a longer task, then close the app (or turn on airplane mode) before
   Codex finishes. Reopen it a few minutes later: Codex has finished, Claude
   has received the result and answered it, and the chat shows the whole
   exchange, with the Codex subagent and its transcript where Claude handed
   the task off. One notification says Claude finished, after it answered the
   result, if notifications are on.
5. With YOLO mode off for the host, hand off a task that needs a command.
   Codex's permission request appears in Claude's chat, the subagent shows
   **Needs input**, and Claude, asked how the task is going, says it is
   waiting for you. Approve it and Codex carries on. With YOLO mode on, both
   agents run without asking, also while the app is closed.
6. Ask Claude to follow up with Codex ("ask it to also check the tests"). The
   same subagent takes the message and keeps its context.
7. While Codex works on a task, press Stop on the Codex subagent. Codex stops
   and Claude is told the task was stopped. Hand off again and press Stop in
   Claude's chat instead: Codex stops too, and no result arrives afterwards.
8. Ask Claude to hand a task to an agent that is not installed. It is told
   which agents are available and no subagent appears.
9. Close Claude's chat while Codex works. Codex's process ends with it
   (`monkeymux acp list` on the host no longer lists it).
10. Turn the setting off and ask Claude, in the same chat, to hand off again.
    It is told handoff is turned off.

## Handing a native chat to another agent

Needs a MonkeyMux host with at least two supported agents installed and signed
in. Does not require the host **Agent handoff** toggle (that toggle controls
MCP task delegation only).

1. Start a native chat with one agent and exchange a message or two.
2. Open the model selector. Below the agent's own models, **Hand off to**
   lists the other agents set up on this host (respecting hidden-agent
   settings). While a turn runs it refuses with a notice.
3. Pick another agent. A bar reads **handing off to** with its name, then a
   real chat opens for the picked agent in the same working directory and
   permission mode, and the previous chat stops.
4. Before you send a message, a compact **Handed off from** banner appears
   above the composer showing that conversation context will be sent with your
   next prompt (with a dismiss button if you want a fresh start instead).
5. Ask about something from before the handoff. The new agent knows, a compact
   **Handed off from** status row sits above your message, and your own message
   bubble stays clean. With Codex, also try a handoff where the first message
   invokes a skill (for example, `/$doit` with a task that refers to the earlier
   conversation). Stop it mid-reply. The earlier messages should still be
   visible above your skill prompt.
6. Close and reopen the chat from Recents. The **Handed off from** status row
   and clean prompt bubble stay intact on replay.
7. Hand off again from the new agent to a third agent (or back to the first).
   The conversation context carries forward into the next real agent chat.
8. A chat nobody has written in yet hands off cleanly too: the new agent opens
   empty with no handoff context banner.

## Audio

Audio attachments appear only for agents that advertise
`promptCapabilities.audio`, so the fake provider does not offer them. With such
an agent, attach a short clip and confirm it plays inline in your own prompt.
Clips over 10 MB are refused before sending. On Windows and Linux the player
offers Open and Save instead of in-app playback.

## Free and Pro concurrency

| Check | Free | Pro |
| --- | --- | --- |
| First active ACP session | Starts normally | Starts normally |
| Second simultaneous session | Upgrade/concurrency choice appears; existing session remains safe | Starts and both sessions remain independently usable |
| Switch during streaming | Existing turn is not duplicated or silently stopped | Both timelines retain the correct host/provider/session |
| Stop one session | Only that bridge/session stops | Only that bridge/session stops |

Repeat with sessions on two different hosts. Declining an upgrade or cancelling
the concurrency choice must not stop an already running session.

## Attachments and permissions

- Send a small image, text file, and remote SFTP file. Verify previews, removal,
  retry, and prompt ordering.
- Ask Copilot to view a remote PNG larger than 512 KiB. Its preview should
  appear in the tool card without expanding it. Tap the preview to zoom,
  then expand the tool details and open the original file link.
- Add a photo taken upright with **Photo or video**. After a moment the chip shows
  the photo and a size below 1 MB, and the agent describes it the right way up.
  Under **Choose file** the same photo keeps its size and its location data.
- Try an unsupported or oversized attachment. The UI must reject it clearly
  without sending partial content.
- Confirm image/resource bytes appear only in the intended session and are not
  copied into diagnostics or telemetry.
- For each fake permission option, verify the selected `optionId` reaches the
  matching tool card and that reject/cancel does not report success.
- Background the app while the permission sheet is open. Returning must restore
  the same request once, without auto-approval.

## Background, reconnect, and notifications

1. Start `/fixtures`, background the app before answering permission, briefly
   disable connectivity, restore it, and foreground the app.
2. Verify MonkeyMux reconnects, replay is deduplicated, the pending permission
   returns, and the prompt completes once.
3. Start `/wait`, background the app, restore it, then cancel. Verify the final
   stop reason is `cancelled`.
4. Let a background turn finish and tap its notification. Navigation must open
   the correct host, provider, and session rather than the most recently viewed
   session.
5. Stop the session and confirm its bridge disappears from
   `monkeymux acp list`; reconnect must not resurrect it.
6. With Pro, keep a tracked chat whose bridge is in `monkeymux acp list` but
   has no row in the server's window list. Drop SSH and reconnect to that
   host. The navigator should show the chat attached again without a tap or
   a change to the selected window. Repeat after explicitly detaching the
   chat. This time it should stay detached.
7. Reopen a MonkeyMux host whose selected chat has a long history. During
   replay, briefly interrupt the connection and restore it. The chat and
   window bar should keep showing `resuming` without flashing an empty
   transcript or a reconnect warning. Once loaded, interrupt it again.
   The transcript should stay visible with the reconnect status.

## Real-provider matrix

Record provider version, install method, shell, remote OS/version, advertised
ACP capabilities, and failures. Capabilities are negotiated at runtime, so an
empty cell is a test result—not an assumption. Authentication and model access
are the only steps that may require provider credentials.

| Remote OS | Copilot CLI (`copilot --acp`) | OpenCode (`opencode acp`) | Pi (`pi-acp`) | Expected differences to record |
| --- | --- | --- | --- | --- |
| macOS | Initialize, login handoff, new/list/load/resume, text/image/resource, permission, cancel, reconnect | Initialize, `opencode auth login`, new/list/load/resume, text/image/resource, permission, cancel, reconnect | Detect installed `pi-acp`; test text/image/tool output, slash completion, queueing, cancel, and reconnect | Homebrew/npm PATH in SSH exec shells; provider-specific slash commands, modes/models, session titles, and permission wording |
| Linux | Same flow; test package and npm installs | Same flow; test installer and npm installs | Same flow; verify standalone adapter installation and PATH | Distribution shell/PATH, sandbox/tool availability, notification behavior when the phone backgrounds |
| Windows | Test native OpenSSH + PowerShell; repeat in WSL when used | Test native OpenSSH + PowerShell; repeat in WSL when used | Test native executable resolution and WSL separately | Native path/quoting and executable suffixes versus POSIX paths in WSL; some versions may advertise different load/resume, image, or embedded-resource capabilities |

For every cell:

1. Compare advertised capabilities with visible controls; unsupported controls
   must be absent or disabled.
2. Run a harmless read-only prompt, then a tool requiring permission.
3. Test attachment types separately; do not infer resource support from image
   support.
4. Disconnect during streaming and during permission, then verify replay and
   session identity after reconnect.
5. Close/stop from the native chat or MonkeyMux window navigator and confirm
   no provider or bridge process remains.

## Privacy checks

- Inspect Settings → Diagnostics after the flow. It may contain IDs, counts,
  durations, states, and error types only.
- It must not contain hostnames, usernames, IPs, commands, prompts, responses,
  thought text, tool input/output, session/window names, paths, attachment
  names/data, clipboard contents, credentials, or raw ACP/SSH frames.
- With telemetry disabled, no analytics or crash upload should occur. With
  telemetry enabled, inspect only allowlisted coarse events and verify opt-out
  and delete-unsent-reports still work.
- Remove provider credentials and the generated localhost key after testing.
