# MonkeyMux

MonkeyMux is MonkeySSH's purpose-built remote terminal multiplexer. It is a
per-user helper that runs on the SSH target and exposes:

- `monkeymux attach <workspace>` for the foreground terminal path.
- `monkeymux control <workspace> --json` for newline-delimited JSON control.
- `monkeymux acp` for persistent, local-only Agent Client Protocol (ACP)
  provider bridges.

## Using MonkeyMux on the host

MonkeySSH installs a managed launcher at `~/.local/bin/monkeymux`. Add that
directory to `PATH` once if the host does not already include it:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

Running `monkeymux` with no arguments creates `main` when no workspaces exist,
attaches immediately when there is one workspace, or shows a numbered chooser
when several workspaces are available.

A **workspace** is a named group of windows. Each window holds a terminal or
a native chat. An **agent session** is a conversation with a coding agent.
For a fresh session, open a window in your current workspace and start the
agent there. Create a workspace when you want a separate group of windows.

```sh
monkeymux                           # attach, create, or choose
monkeymux attach work               # attach to work
monkeymux attach --existing work    # attach only if work is still running
monkeymux new-workspace -s review   # create and attach
monkeymux new-workspace -d -s build # create in the background
monkeymux list-workspaces           # aliases: ls, workspaces
monkeymux kill-workspace -t review
```

`attach-workspace` is an alias for `attach`. The control protocol keeps its
`session` field for the workspace name.

Every attached terminal remains connected. The active window is shared, as it
is for clients attached to the same tmux session, so a switch made on the phone
also switches a host terminal. Input from every client reaches that window.
The client that most recently types, taps the MonkeySSH terminal, or selects a
window becomes primary, and MonkeyMux resizes the shared PTY to that client's
viewport. Other clients stay attached and follow the same window; interacting
with one immediately makes its screen size authoritative. A stalled client is
disconnected instead of blocking the others.

### Restore windows after a reboot

When a host reboots or the helper stops unexpectedly, reconnect to the same
workspace in MonkeySSH or run `monkeymux attach work` on the host. With no live
workspaces, interactive `monkeymux` also finds saved workspaces by name. Check the
preview for the last active window. With more than four windows, tap **Show all**
or type `all` at the CLI prompt to see every name in order. Choose **Restore**
or **Start fresh**.
Closing the last window clears the saved workspace, except for windows that
Restore could not bring back. `kill-workspace` clears it completely.
Reattaching to a live server leaves it running.

Restore reopens the windows in order with their names, IDs, pins, last reported
directories and active selection. It restarts recognized CLI agents with their
normal permissions and tries to resume known exact conversation IDs. Starting
with helper 0.1.331, it also restarts built-in native chat providers in their
saved directories. MonkeySSH loads each saved conversation on its new bridge
when it attaches.

A native chat can outlive its workspace server when an older helper still hosts
it. Starting with helper 0.1.336, Restore reattaches to that running chat
instead of starting a second one. It leaves a chat alone if another live
workspace shows it, or if a live workspace does not answer the check.

If Restore cannot bring a window back, it says so and keeps the window in the
saved workspace. The next Restore tries again. The entry goes away when you
open its conversation another way, stop the workspace with `kill-workspace`, or
choose **Start fresh**.

Automatic recovery requires an installed adapter, a verified default session
store and a confirmed session ID. It skips custom providers, package runners
that might install an adapter, profile-based Hermes and OpenClaw chats, and
orchestrator launches with argument or environment overrides. If the agent
cannot start, try opening the chat from Recents.

Checkpoints with native chats require helper 0.1.331 or later. After a
downgrade, older helpers cannot recover these layouts. Terminal-only
checkpoints remain compatible. Old checkpoints lack native chat identities.
A chat inherited from an older helper needs a restart on the new helper
before it can be saved with a verified store. Other programs come back as
shells. Running processes and scrollback do not survive a reboot.

Each server checks the layout once a second and saves changes atomically in a
private file under `~/.monkeyssh/state/workspaces/`. After a sudden power loss
the most recent second of changes may be missing. The file excludes terminal
output, command lines, environment variables and program-supplied resume commands.

For a client without a terminal prompt, `monkeymux recovery-info work` returns
`null` or a JSON summary with a snapshot token, window and agent counts, and
the window names with their active state and agent type. Pass the
choice to `attach --recovery restore-TOKEN work` or
`attach --recovery fresh-TOKEN work`. A changed snapshot requires a new
decision. Quiet and noninteractive attaches never prompt. If a saved workspace
exists, they leave it untouched and fail without a decision. `--existing`
always requires a live workspace. Explicit `new-workspace` starts fresh.

### Downgrade the signed Mac helper

On a Mac with [Developer ID builds](../../docs/monkeymux-assets.md#mac-helper-identity),
list the verified older builds available for your architecture. Pick one of
the listed versions, for example `0.1.310` if you have it.

```sh
monkeymux downgrade --list
monkeymux downgrade 0.1.310
```

Check both versions and type `yes` to switch the default for new workspaces.
If multiple builds share a version, append the full SHA-256 shown by
`--list`. The command checks both builds again after confirmation. If a
different device changed the default, run the command again to review it.
Only retained signed builds qualify. Old ad hoc helpers and PR previews
cannot be selected.

[Background cleanup](../../docs/monkeymux-assets.md#cleanup-on-ssh-hosts)
keeps two previous releases, recently used builds and live workspaces' helpers.
Running workspaces and connected clients keep their selected builds.
Reconnect to use the new default. A newer app can still ask to install an
upgrade. Approving it advances the default again.

### Prefix keys

The default prefix is `Ctrl-B`:

| Keys | Action |
| --- | --- |
| `Ctrl-B c` | Create a window in the active window's directory |
| `Ctrl-B n` / `Ctrl-B p` | Select the next / previous window |
| `Ctrl-B 0` ... `Ctrl-B 9` | Select a window by index |
| `Ctrl-B l` | Return to the last window |
| `Ctrl-B &`, then `y` | Close the current window |
| `Ctrl-B d` | Detach only this terminal |
| `Ctrl-B Ctrl-B` | Send a literal `Ctrl-B` to the program |

Use `monkeymux attach --no-prefix <workspace>` when an application must receive
every `Ctrl-B` unchanged.

Prefix keys also work after a program switches the terminal to the kitty
keyboard protocol or xterm `modifyOtherKeys`, as Claude Code, Codex, Copilot
CLI, and OpenCode do. MonkeyMux tracks those keyboard modes per window, for the
main and alternate screens separately, and restores the selected window's modes
on every switch, so a shell selected after an agent gets plain keys again. When
an attach ends, MonkeyMux leaves the alternate screen and switches those
keyboard modes, mouse and focus reporting, bracketed paste, and application
cursor keys back off, and shows the cursor again.

Ordinary foreground output is relayed directly without terminal emulation.
MonkeyMux observes metadata and routes response-producing terminal queries only
to the primary client so simultaneous terminals cannot send duplicate replies.
All structured state and commands belong on the control backchannel.

### Persistent ACP bridges

`monkeymux acp start --provider-id ID --provider LABEL --command COMMAND --cwd DIR` starts an
already-approved ACP provider in `DIR` without a PTY. The provider's stdin and
stdout are strictly NDJSON; stderr is discarded separately and is never
relayed, logged, or persisted. The bridge daemon is detached from its launching
SSH exec channel, so provider work continues across phone suspension and
reconnects.

Each bridge has an opaque ID and a distinct user-only socket in MonkeyMux's
existing runtime directory. The bridge namespace is intentionally separate from
workspace sockets. The supported operations are:

```text
monkeymux acp start --provider-id ID --provider LABEL --command COMMAND --cwd DIR [--resume-session SESSION_ID]
monkeymux acp attach BRIDGE_ID       # `connect` is an alias
monkeymux acp list
monkeymux acp status BRIDGE_ID
monkeymux acp stop [--wait | --unattached] BRIDGE_ID
monkeymux acp gc
```

`stop --unattached` stops the bridge only if no client is attached to it, and
prints `{"type":"in_use"}` when one still is after three seconds. The app
uses it for a bridge it started and then gave up, because a start by another
device may have been answered with that bridge meanwhile. A bridge left
running with no client stops by itself once idle.

A start that is answered with a running bridge first tells that bridge
(`expect_client`). The bridge then counts as in use for 30 seconds, which
gives the client time to attach, so `stop --unattached` spares it. A bridge
that is already stopping says so, and the start gets a new agent. A bridge
from before 0.1.303 does not know the command and is joined as before.

Each bridge holds an exclusive lock on `monkeymux-acp-ID.alive` beside its
socket while it runs, and the OS drops that lock when the process ends. `stop`
also succeeds for a bridge that already exited, and `gc` clears what it left,
when its socket refuses connections or is missing and that lock is free. A held
lock means the bridge still runs (a live bridge with a full accept queue
refuses connections too), so `stop` retries for about a second and then fails,
and `gc` keeps the socket. A bridge started before lifetime files existed
counts as exited when its socket is missing or keeps refusing for that second.
Sockets are looked up in the current runtime directory, so a bridge started
under a different `XDG_RUNTIME_DIR` counts as gone, as it does for `attach`,
`list` and `status`.

One agent process runs a session. A client that finds its chat's agent gone
starts another and loads the session into it, and clients sharing a chat all
find it gone at once, when one of them restarts the agent or the agent dies.
So a start names the session it is for: `--resume-session SESSION_ID`, or
`resumeSessionId` in a `start_acp_bridge` control request, with or without
`replaceBridgeId`. When a running bridge of the same provider already has
that session, nothing starts and the `started` frame names that bridge with
`"existing":true`; the client attaches to it and must not stop it if the
attach fails. Starts of one session wait for each other, up to about ten
seconds, behind a lock file `monkeymux-session-HASH.lock` in the runtime
directory, so the second is answered with the bridge the first started. A
restart holds the session from before the old agent stops until the new one
answers. A restart of a bridge that still runs always restarts it. Bridge
metadata lists the sessions a bridge has open beside `sessionId` in
`openSessionIds` (the one it was started to load, and those its clients
show; an id over 256 bytes is listed as `sha256:` and its hex digest), and
marks the bridge of a handed-off task with `handoffChild`, which never counts
as running a chat's session. A start that names no session
starts a new agent, as before.

Native chat uses the host's Claude Code when it supports the adapter's
startup protocol (2.1.327 or later). On Windows, an npm install puts only the
`claude.cmd` shim on PATH, so MonkeyMux passes the `claude.exe` it runs.
An explicit `CLAUDE_CODE_EXECUTABLE`
takes priority. If MonkeyMux cannot find a compatible CLI, it leaves the
adapter to choose its bundled version. Copilot starts with `--acp` and uses
its usual update policy. For SSH sign-in, Codex defaults to `NO_BROWSER=1`
unless the user set it, so device-code and API-key login stay available.

To use Claude in Chrome in native chat, turn on **Enabled by default** in
`/chrome` in Claude Code on the host, then start or restart the native agent.
The SDK runs in print mode, so MonkeyMux passes `--chrome` through
`_meta.claudeCode.options.extraArgs` when the host has opted in. An explicit
`no-chrome` option wins.
Claude Code and the extension still enforce their usual permissions.

`attach` speaks newline-delimited JSON over its stdin/stdout. Its first frame is
`{"version":1,"type":"hello","bridgeId":"...","lastAck":N}`. Provider output is
relayed as `output` frames with a monotonically increasing `sequence`; clients
reply with `ack` frames and may reconnect using `lastAck`. The bridge retains a
bounded in-memory replay window. If a requested sequence was evicted, it sends
an `overflow` frame with `retainedFrom` before the retained events. When a tool
sends its whole card again with every step, the window keeps the first and the
newest copy, and replays the ones between with only their `toolCallId`. State changes
are sequenced `state` frames. Client-to-provider ACP messages use
`{"version":1,"type":"input","data":{...}}`.

Multiple clients may attach safely as readers. Unless they share the chat (see
`shared_attach` below), only one attached client holds the input writer lease
at a time; another client can take the lease after that writer disconnects. Provider-originated JSON-RPC requests, including permission
requests, remain pending while no client is attached. MonkeyMux never creates a
permission response.

The bridge hello advertises `"capabilities":["writer_lease"]`. A client that
lists the same capability in its own hello may also send a short `deviceLabel`
(for example `iPad`; never a hostname or user name) and an opaque per-process
`clientToken`. When such a client cannot write, the bridge answers with a hello
carrying `canSend:false` and `writer:{"label":...,"idleSeconds":N}`, where
`idleSeconds` counts from the writer's last input, and then sends nothing else;
the client closes the connection. `list` and `status` report the same `writer`
for an attached writer, with `stale:true` once it has gone quiet. Attaching
with `"takeover":true` moves the lease to the new client. The lease also moves
without asking when the attaching client presents the writer's own
`clientToken` (the same app process reconnecting while its old connection is
half-open), or when a lease-aware writer has sent no frame for 90 seconds;
those writers send an `ack` heartbeat well inside that bound. An older client
sends nothing while its user reads, so it keeps the lease until another client
takes it over explicitly. A lease-aware client resuming from a `lastAck` after
a different client held the lease gets the same `canSend:false` answer even if
the lease is free, because the replay from that position may contain requests
the other client already answered; it continues with a fresh attach.

The displaced writer stops receiving output at once. A lease-aware one is sent
`{"type":"lease","writer":{"label":...},"acceptedInputs":N}` ahead of any
queued output, where `acceptedInputs` counts the input frames the bridge took
from that connection before the lease moved (later ones were dropped; zero is
written out), and is disconnected 10 seconds later even if it never reads it.
If the provider fails to take an input frame, that frame is not counted and
the connection's later input is refused with the provider error, so the count
is always the exact prefix the provider received. The bridge also remembers
each lease-aware connection's count when it ends. A client names, as
`previousClientId`, the `clientId` of its last connection whose hello it read,
and the next hello reports that connection's count as
`previousAcceptedInputs` (only for the same `clientToken`), so a client that
reconnects knows which of its prompts the old connection delivered, even if a
reconnect in between never got its hello back. Any other client is
disconnected so it reattaches as a reader. Pending provider requests and
in-flight turns belong to the bridge, so they carry over to the new writer,
which receives them through the normal attach replay. Only one answer to a
provider request reaches the provider; a second answer from another client is
dropped without touching the request, so it can still be replayed if the
first answer cannot be written. If the provider cancels the request while
that answer is being written and the write then fails, the bridge answers it
as cancelled instead of replaying it. A resuming client without a token is always
sent to a fresh attach, since the bridge cannot tell it wrote last.

The hello also advertises `shared_attach`. Clients that list it, together with
`writer_lease` and a `clientToken`, attach to a chat at the same time: each gets
`canSend:true`, receives the provider's output and may send input. Between them
the lease only names the primary, the one device that serves the requests a
single device must act on. `writer` carries `shared:true` for such a holder, a
sharing client that attaches joins it, and `takeover` moves nothing. The
primary becomes whichever device last sent `session/prompt` or
`_session/steering`, or answered a request sent to every device.

Provider requests are routed by kind. `session/request_permission` and
`elicitation/create` go to every client. The first answer is the one sent on,
and the bridge then publishes
`{"method":"monkeyssh/peer/request_resolved","params":{"requestId":...}}` so
the others drop the request without answering. Every other request (files,
terminals, MCP) goes to one device: the one that created the terminal or MCP
connection the request names, or else the primary, or else a device that has
the request's chat open when the primary does not. The other sharing clients
receive that event as `{"type":"output","sequence":N,"passive":true}` with no
`data`, which they commit and acknowledge like any other. Only that device's
answer is sent on; one from another sharing client is dropped.

The bridge takes a request ID to name one request. ACP SDKs count request IDs
up, so an agent does not use one again. The bridge does not defend against an
agent that reuses an ID while a device may still hold the earlier request: a
late answer or a late `request_resolved` could then be taken for the new one.

One provider can run several chats, such as a fork beside the chat it was made
from, and a client shows its user only the requests of a chat it has open. A
file write sent to a device without that chat would wait for an approval
nobody is asked for. A sharing client therefore says which sessions it has
open. Its hello may list their IDs as `sessions`, and it sends
`{"type":"sessions","sessions":[...]}` when the list changes. Each list
replaces the one before. A client has to say this itself: it joins a chat
whose turn is running, and closes any chat, without sending the provider
anything.

A request that names a `sessionId` goes to the primary when the primary has
listed that session or a session above it, since a subagent's request shows in
its parent's chat. Otherwise it goes to the attached device heard from most
recently that has, and to the primary when none has. A request already given
to an attached device stays with it, even after that device closes the chat.

Permission requests go to every client whichever chat they are about, so a
client must not approve one on its own for a chat it does not have open. The
app keeps a permission policy for each session it has set up and for their
subagents. On a bridge that advertises `shared_attach` it applies that policy
only while one of its attached chats shows the session, which is the same
record it sends as `sessions`. It treats a request about any other session as
one to ask about: a session it never set up, and one whose chat it detached
while another chat keeps the connection. It shows such a request in no chat,
which leaves the answer to a device that has the chat, and keeps the request
for when its own chat is attached again. The same goes for a file write that
reaches it for such a session.

The app names each pending request by a key of its own when it shows it, so a
decision made on a card whose request is gone answers nothing.

Before a sharing client's prompt or steer is written to the provider, the
bridge publishes
`{"method":"monkeyssh/peer/prompt","params":{"sessionId":...,"requestId":...,"prompt":[...]}}`
(content blocks up to 1 MiB in total, so `prompt` is empty when none fits;
the sender's copy is passive). The status counts that prompt as in flight
from before the notice, so a client that hears of it and asks is not told the
session is idle. A steer is announced before the provider says
whether it took it. If the answer is an error or any outcome but `injected`,
the sender keeps the input to send as a prompt, and the bridge publishes
`{"method":"monkeyssh/peer/prompt_withdrawn","params":{"sessionId":...,"requestId":...}}`
to the others, who take the announced prompt out of the conversation. It
publishes the same notice for a prompt or a steer it could not write to the
provider, whose sender gets an `error` frame. These
notices are sequenced, so a client that resumes later replays them in order.

Only the client that sent `session/set_config_option` can read its answer, and
an agent need not also report a change it was asked for. So when the answer
carries `configOptions`, the bridge publishes them to the other sharing
clients as a `session/update` with `sessionUpdate:"config_option_update"`,
and their model and mode selectors follow. An agent that defers a change made
during a turn answers with the old values and reports the new ones itself
when the turn ends. So the update also names the change that was asked for,
in `_meta.monkeyssh.requestedConfig` as `{"configId":...,"value":...}` (left
out above 1 KiB). The app shows that choice as pending on every device, and
the last one asked for replaces a pending choice made on another device.

A bridge that advertises `shared_queue` keeps each session's queue of prompts
and sends from it, for a sharing client that lists `shared_queue` in its
hello. A prompt sent while a turn runs then waits in the bridge, not on the
device it was typed on. Every device with the chat open shows the same queue
and can edit, cancel or steer with any prompt in it, and the bridge sends the
next one when the turn ends whether or not a device is attached. A prompt
sent to an idle session with nothing queued still goes straight from the
device as `session/prompt`.

A client changes a queue with a `queue` frame:
`{"type":"queue","data":{"op":...,"ref":...,"sessionId":...,"id":...,"prompt":[...],"first":true}}`.
The client chooses `id`, which names the prompt on every device, and `ref`,
which names the change. The operations are:

- `add` queues `prompt` last, or first with `first`. Adding a prompt that is
  already queued changes nothing and succeeds. Adding one that was sent or
  cancelled is refused as `gone`, so a client that sends the change again
  after a dropped connection cannot queue a prompt twice.
- `replace` changes the content and ends a hold.
- `remove` cancels the prompt, even one another device holds.
- `take` removes the prompt so the client can steer the running turn with
  it. It can be added again, with `first`, if the agent declines the steer.
- `promote` moves the prompt to the front, behind one that is being sent.
- `hold` and `release` mark the prompt as open in a device's composer. The
  bridge sends nothing while the first prompt is held. A hold ends when its
  device gives up its place, 15 seconds after its connection drops.

The bridge answers each change, before any queue notice that reflects it:
`{"method":"monkeyssh/queue/reply","params":{"ref":...,"ok":false,"reason":...}}`.
`reason` is `invalid`, `full`, `gone`, or `held` for a prompt another device
holds. A session's queue holds up to 16 prompts and 12 MiB, and the bridge
keeps queues for up to 64 sessions. The app puts a prompt refused as `full`
back in the composer.

To each such client with the session open, the bridge sends
`{"method":"monkeyssh/queue","params":{"sessionId":...,"prompts":[{"id":...,"rev":...,"prompt":[...],"held":true}]}}`:
everything that waits, in the order it will be sent, and an empty list when
nothing does. It is sent when the queue changes, with the hello for the
sessions the hello names, and when a `sessions` frame names a new one. The
frame has no sequence and is not replayed, since each one replaces the last.
`rev` changes with the content. `prompt` is left out when the client was
already sent that `rev`, and for a prompt the client itself added or
replaced. `held` marks a prompt another device holds.

The bridge sends the first prompt once the session has no prompt, steer,
load or setup in flight and the prompt is not held. If a client without
`shared_queue` is attached, it also waits 750 ms, so that client's own queued
prompt goes first. It publishes `monkeyssh/peer/prompt` with a `queueId`
naming the queued prompt and the `requestId` of its own request, then the
queue without the prompt, then writes the request to the provider. If the
write fails it publishes `monkeyssh/peer/prompt_withdrawn`, puts the prompt
first in the queue again and sends nothing more until a provider is running.

No client sent that request, so none gets the provider's answer. When the
turn ends the bridge publishes, sequenced,
`{"method":"monkeyssh/queue/done","params":{"sessionId":...,"id":...,"requestId":...,"result":{...},"error":{...},"busy":true}}`
with either the provider's `result` or its `error`. `busy` means another
prompt or steer of the session is still in flight. After an error the bridge
goes on to the next prompt.

While a history load is in flight, the `session/update` frames it replays go
only to the client that asked for it. Two things go to every client: a
`state_update`, and everything a load replays while a prompt or another load
of that session is in flight, because the bridge cannot tell whose it is. A
device may then show part of the conversation twice until it loads it again.

A sharing client whose connection drops keeps its place for 15 seconds: the
primary role, its unanswered requests and its terminals. While the primary's
place is kept, a new request goes to an attached device that has the request's
chat open, and waits for the primary when none has. If the device has not come
back by then, the sharing client heard from most recently becomes primary, and
each request the lost device was serving is answered to the provider with an
error (`-32603`, or `-33001` for `mcp/*`), because the device may have acted
on it and a second device would, say, run the command again. If the provider's
input queue has no room for that error, the provider is failed with
`protocol_error`, as it is when it cannot be told a request was cancelled: no
device could answer the request any more. The device that had the request is
told `request_resolved` when it returns, and an answer it sends later is
dropped. A sharing client silent for 90 seconds while another client is
attached is disconnected without the wait.

A client that attaches when no other client is attached takes the pending
requests over instead, as a writer taking a free lease does. An app the OS
killed in the background comes back as a new process, and its user is shown
again the approval the old process was showing. The requests reach it through
its replay, so one it resumes past is failed as above.

A sharing client may resume from its `lastAck` after another one was primary:
the replay marks as passive what was never for it and the requests answered
meanwhile. The exception is input from a client that does not share, which is
not announced, so a resume from before it is sent to a fresh attach.

A client that does not share sees `writer` as before and gets `canSend:false`.
When it takes the lease, by `takeover` or because the lease is free, every
sharing client is sent the `lease` frame and disconnected, since it could no
longer write. A sharing client cannot join a writer that does not share; it
gets `canSend:false` and may take over.

The bridge also keeps each session's conversation, apart from the replay
buffer. The newest 8 MB stay in memory. What is older goes to files in
`~/.monkeyssh/history`, readable only by the user and up to 512 MB for a
bridge. Where the system allows it the file is deleted as soon as it is open,
so it ends with the bridge; elsewhere the bridge deletes it as it stops, and a
later one deletes what a crash left.

A client that lists `history_pages`, which the bridge hello advertises, gets
about the last 1 MB of a longer conversation as it attaches. The `replay_end`
frame then names the session in `earlierSessions`. The client asks for the
rest with `{"version":1,"type":"history","data":{"ref":N,"sessionId":...,"op":...}}`:

- `"op":"index"` lists every prompt with the position where it starts and its
  first 160 characters. `anchors` names entries the client has, as
  `{"entity":"message","id":...}` or `{"prompt":...}`, and the answer says
  where the first of them is that has one place in the conversation.
  `complete` means that the conversation starts with what the bridge has.
- `"op":"page"` returns the notifications before the position `before`, or
  from the position `from` up to `until`. A page has up to 768 KB or 400
  entries, starts at a prompt where it can, and never splits a message or a
  tool call from its later updates. The cursors that name its messages come
  after them, so that a client can fork from and go back to old messages too.

The answer is a `history` frame whose `data` has the `ref` and a `body`, which
is gzipped JSON in base64. A page request carries the `epoch` of the index. A
load that replaces the conversation or a rewind that shortens it starts a new
epoch, and the bridge answers a request of an older one with `stale`.

`"tailBytes":N` in the hello of such a client asks for a shorter end, down to
about 64 KB. It is for a client that comes back after it missed a lot. The
`bridge` of a status answer has `recentFrom` if the bridge has more than 1 MB of
output and all of the conversation of its `sessionId`: a sequence from which on
the output is at most 1 MB. A client whose `lastAck` is older than that can
attach as a new one, with no `lastAck`, and get there with less to send. If the
bridge has lost a part of the conversation in between, `earlierSessions` does not
name it, and the client is better off with all that it missed. So it is with a
`lastAck` before `replacedAt`, the sequence at which that conversation was last
rewound or loaded again: the end does not say what is gone.

A bridge whose hello advertises `history_rewinds` helps a client to follow a
rewind without starting over:

- An index request with `since`, an epoch, is answered with `kept`: positions
  of that epoch below it still hold. It is absent when the bridge no longer
  knows.
- A page request with `rewound`, the cursor that a `session_rewound` named,
  returns the end of the conversation as that rewind left it, whatever came
  since. A client asks for it when the rewind went back to before what it has.
  It needs no `epoch`. `children` lists every subagent that is left, also those
  that started before the page. The answer is `stale` when the bridge does not
  have the place that the rewind went back to.

A bridge whose hello advertises `held_load` can keep the replay of a load on
the host. The client asks for that with `"holdReplay":BYTES` beside `data` in
the input frame that has the `session/load`, and says up to which size it still
wants all of the replay. Until the provider answers, the client is sent only
`{"type":"hold","held":BYTES}`, every 2 seconds that the replay goes on:

- If the replay stayed within the limit, a `hold` frame with
  `"state":"short"` comes next, then the replay and the answer as without
  `holdReplay`. The same goes, without a wait for the answer, for a replay that
  pauses for 250 ms before it passes the limit, or has not passed it 1.5
  seconds after its first message (`slow`). What the provider sends from then on
  comes as it does.
- If it did not, the answer comes alone, with no `sequence` and with the size
  of the replay as `held`. The client then attaches again with the `lastAck` it
  has and `"replayMode":"held"`. If the hello says `"replayMode":"pending"`, it
  gets the end of the conversation, as a new client does. Otherwise the end
  would leave out something that came since, and the client gets all that came
  after `lastAck`, with the replay and the answer. That is also the case when
  it stays away for more than 2 minutes.
- The bridge sends all of the replay as soon as the end of the conversation
  would not make up for it: another request or other output comes in between
  (`request`, `other_output`), the load fails (`failed`), or the bridge's
  record of the conversation lacks a part (`left_out`). It also does so when
  the replays held at the same time by all bridges of the server take more than
  48 MB (`memory`). Each bridge holds up to 40 MB. If it has to send a longer
  replay after all, it closes the connection. The client then resumes, and is
  told what is missing by an `overflow`, as after any lost connection.

Notifications that are not part of the conversation wait on the host, up to
256 KB, and come with the next attach. So does the answer to an `auth/status` or
`quota/status` that the same client sent, before the load or since: neither
keeps a replay from being held, and the client attaches again without waiting
for the answer. If that is an error, the client is sent all of the replay. Loads
of other clients are not affected.

The replay buffer is memory-only. Bridge metadata exposed by `list` and
`status` contains bounded provider/session IDs, working directory, state,
counts, timing, and a command hash so clients can rediscover native windows; it
never contains the command, stderr, prompts, responses, or other ACP payload.
`inFlightTurnCount` covers every session on the bridge. `inFlightSessionRefs`
lists the sessions it counts a request or a turn for, each as the hex SHA-256
of its ID, so a client showing one chat can tell whether that chat is the busy
one. It is `null` when more than 64 sessions are busy, and absent from older
bridges; a client then falls back to the count. `workingSessionRefs` lists in
the same way the sessions whose prompt the agent or its subagents work on.
Unlike the other two it leaves out a prompt that has ended but whose request the
agent has not answered yet.
Explicit `stop` terminates the provider process tree. Bridges persist until
explicitly stopped, like MonkeyMux terminal windows. `gc` performs deliberate
idle cleanup and removes stale socket artifacts. ACP children use ordinary
pipes on every platform—never a POSIX PTY or Windows ConPTY.

`status` also reports cumulative counts of permission requests, input
(elicitation) requests and completed prompt turns, plus how many permission and
input requests are pending right now. Push notifications use them; see below.

### Output that nobody can see

An agent's spinner redraws many times a second, and each redraw wakes the
radio and processor of a phone, also while another screen covers the terminal
or the app is in the background. A server that reports the `output-pace-v1`
capability sends output in batches to a client that asks:

- `{"type":"client_visibility", "clientId":..., "paceMs":1000}` lets terminal
  output for that attach client wait up to a second (at most five minutes).
  With a pace of a second or more, screen changes that are only a spinner, a
  counter or a color wait twelve times as long. Input from the client, bells,
  notifications, clipboard writes and queries a program sends its terminal end
  the wait at once. Without `paceMs` output is sent as it arrives, which is what
  the app asks for whenever the terminal is on screen.
- `"away":true` in the same message says that nothing on screen shows the
  workspace: another page covers it, or the app is in the background.
  The control connection then skips window updates that only change a title or
  the time of the last activity, and sends the latest ones when the app returns.
  `"titlesHidden":true` does the same for every window but the active one, while
  no list of windows is on screen.
- `{"type":"acp_stream_pace", "paceMs":10000}` lets the text and tool updates
  of the native chats on a control connection wait. Replies, permission
  requests and all other messages go out at once, after the updates before them.

### Agent handoff

An agent in one native chat can give a task to another agent on the same
machine, and MonkeyMux carries the handoff out without a client attached. A
bridge started by `start_acp_bridge` advertises `agent_handoff` in its hello;
a bridge started by `monkeymux acp start` and the bridge of an agent that was
itself handed a task do not.

A client that wants its session's agent to have the tools adds this entry to
the `mcpServers` of `session/new`, `session/load`, `session/resume` or
`session/fork`:

```json
{"name":"monkeyssh","command":"monkeymux:agent-handoff","args":["SCOPE"],"env":[]}
```

`SCOPE` is 8 to 64 characters of `A-Z a-z 0-9 _ -` that the client picks to
tell its sessions apart. The bridge replaces the entry with
`monkeymux mcp-handoff --socket BRIDGE_SOCKET --scope SCOPE`, a stdio MCP
server, before the request reaches the provider; an entry it cannot honor is
removed, so the marker itself is never run. The server offers `list_agents`,
`delegate_task`, `task_status`, `task_send` and `task_cancel`, and passes each
call to the bridge, which remembers the session and working directory the
scope was set up with.

The client says how agents are started, since it knows which are set up and
with which flags. It sends this `input` notification whenever that changes,
and again after every attach (a request is answered `{"accepted":bool}`):

```json
{"jsonrpc":"2.0","method":"monkeyssh/handoff/configure","params":{
  "enabled":true,"autoApprove":false,
  "initialize":{"protocolVersion":1,"clientCapabilities":{},"clientInfo":{}},
  "agents":[{"id":"codex","label":"Codex","aliases":["codex-cli"],
             "providerId":"builtin:codex-acp","command":"exec codex-acp"},
            {"id":"antigravity","label":"Antigravity","providerId":"builtin:antigravity-acp",
             "problem":"Antigravity is not set up for native chat."}]}}
```

`initialize` holds the params of the ACP `initialize` request the bridge sends
an agent it starts, which should leave out what only an attached client can
serve (`fs`, `terminal`). A call made before the first configure waits 10
seconds for it.

For `delegate_task` the bridge starts the agent's `command` (or `safeCommand`
when `auto_approve: false` opts out of YOLO mode) behind a second bridge of the
same server, with no window, in the calling session's working directory (or
`cwd` when given). It then sends that bridge `initialize`, `session/new`, any
requested option switches (`model`, `thought_level`, `mode`, `config_options`
via `session/set_config_option`, legacy `session/set_model`, or legacy
`session/set_mode`), and the task as a `session/prompt` itself (cancelling the
turn automatically if `timeout_seconds` elapses). `task_send` accepts the same
session option and timeout overrides before a follow-up turn, and `list_agents`
surfaces known/cached models and supports `agent` and `probe: true` to inspect
an agent's live options without auto-approval.

Clients see the other agent as a subagent of the calling session, in the ACP
frames an agent uses for subagents it runs itself, so a client that shows
subagents needs nothing else:

- `subagent_update` on the calling session names it: `title` combines the
  agent's label and the task's summary (`AGENT · SUMMARY`), `capabilities`
  is `{"cancel":{}}` and `state` is `running`, `requires_action` or `idle`
  (with `stopReason` `end_turn` or `cancelled`). Its `sessionId` is
  `handoff-BRIDGE-TASK`, which the bridge makes up, so the subagent shows
  from the moment the task is handed off, before its agent has started.
- The task is published as a `user_message_chunk` of that session, followed
  by what the agent streams (messages, thoughts, tool calls, plans, its own
  subagents). Its session state (modes, models, commands, usage) is left out.
- A `session/request_permission` or `elicitation/create` of the agent is
  published under the id `monkeymux-relay-N`, and the client's answer is
  carried back to it. A request it withdraws is withdrawn with
  `$/cancel_request`. The calling bridge's status counts these requests, so
  the push notification for a pending request fires for the calling chat.
- A client's `session/cancel` for the subagent's session stops the task. Any
  other request addressed to it is answered with an error; nothing addressed
  to it reaches the calling agent's provider.
- A history load of the calling session cannot bring another agent's work
  back, since the calling agent's provider never saw it. The bridge publishes
  what its transcript holds of each such subagent into the load: after the
  tool call that started the task when the load replays one, and before the
  load's response otherwise. Its state follows once the load is over.

While a task runs or its result is still on its way, the calling session
counts as working: `activeSubagentCount` is at least 1 and the finished-turn
notification waits, as it does for an agent's own subagents.

Rules the bridge applies:

- **Permissions.** With `autoApprove` the bridge answers
  `session/request_permission` with the request's `allow_once` option, for the
  handed-off agent and for the calling chat, as the client does for such a
  session while it is attached. Without it every request waits for the user in
  the calling chat. A handed-off agent never gets more than the chat that
  started it, and the calling agent cannot approve anything: `task_status`
  only reports that the task waits for the user, and a waiting call returns
  early.
- **Results.** A task's result is its agent's last message. A call that waits
  (`wait_seconds`, at most 40) returns it. Otherwise the bridge sends it to the
  calling agent as a new prompt once that session has no turn or setup in
  flight (and, with a client attached, has had none for 750 ms, so the
  client's own queued prompt goes first). Results that end meanwhile share one
  prompt, and one already read through `task_status` is not sent again. The
  prompt starts with the line
  `[MonkeySSH: this message is from MonkeySSH, not the user.]`, which is how a
  client tells it from what the user wrote when it comes back in the agent's
  history.
- **Stop.** A client's `session/cancel` for the calling session also cancels
  its running tasks and drops the results it was owed; they stay readable
  through `task_status`. Cancelling one subagent ends its task, and the
  calling agent is told.
- **Limits.** One level: a handed-off agent gets no handoff tools. Four
  running tasks per session. A bridge keeps at most four handed-off agents
  alive, working or kept for a follow-up (`task_send`); the one that has waited
  longest makes room, and one that finished is stopped after 30 minutes. Tasks
  live in the calling chat's bridge, and their agents stop with it.

The bridge tells clients about a prompt it sent, so they can show it and treat
the turn as running until the bridge status reports none in flight. The notice
is numbered like the agent's output, so a client that was away gets it too. If
the agent never got the prompt, `monkeyssh/peer/prompt_withdrawn` names its
`requestId` and the client takes it out again:

```json
{"jsonrpc":"2.0","method":"monkeyssh/host/prompt","params":{"sessionId":"...","requestId":"...","prompt":[{"type":"text","text":"..."}]}}
```

### Orchestrator MCP server

`monkeymux mcp` runs a stdio MCP server (server name `monkeymux`) that lets any
agent inspect and control MonkeyMux workspaces and their windows on the same
host. Omit `workspace` to target the current workspace.

A request for a new session explicitly asks for a window. The delegation
guidance below applies when assigning work to another agent.

- For “open a new Codex session”, call `create_window` with `{"agent":"codex"}`.
  Add `"kind":"acp"` for native chat. This starts a fresh agent session in a
  background window. Omit `resume_session` and `continue_last`.
- To resume a conversation, find it with `list_recent_sessions` and pass its
  ID as `resume_session` to `create_window` with the matching `agent`.
- For a separate group of windows, call `create_workspace` with a `workspace`
  name. To open a window in another workspace and create it if missing,
  pass `workspace` and `create_workspace: true` to `create_window`.

Unless the user specifies otherwise, agents should delegate to their own
subagents first. Next, they should use MonkeySSH Agent Handoff in the current
chat with an agent that matches the model provider, such as Antigravity
(`agy`) for Gemini, Claude Code for Claude, or Codex for GPT. Opening a separate
MonkeyMux window or workspace is the last resort for delegation.

MonkeyMux injects this MCP server automatically into both native ACP chats and
wrapped terminal agent launches:

- **Native ACP bridges.** Every bridge started inside a MonkeyMux workspace
  injects `monkeymux` into `mcpServers` on `session/new`, `session/load`,
  `session/resume`, and `session/fork`. Delegated child handoff bridges stay
  excluded.
- **Terminal agent launches.** Every window sets `MONKEYMUX_WORKSPACE`,
  `MONKEYMUX_SOCKET`, and `MONKEYMUX_WINDOW_TOKEN` in its environment. Wrapped
  launches (`monkeymux agent-launch`) inject `monkeymux` for Claude Code
  (`--mcp-config`), Copilot CLI (`--additional-mcp-config`), Codex
  (`-c mcp_servers.monkeymux=...`), OpenCode (`OPENCODE_CONFIG_CONTENT`), and
  Cursor Agent (`.mcp.json` in the launch plugin directory).
- **Direct CLI.** Any other agent can register `monkeymux mcp` directly. It
  reads `MONKEYMUX_SOCKET`, `MONKEYMUX_WORKSPACE`, `MONKEYMUX_WINDOW_ID`, and
  `MONKEYMUX_WINDOW_TOKEN` from the environment, accepts explicit `--socket`,
  `--workspace`, and `--window` flags, and falls back to the sole running
  workspace.
- **Opt-in / per-host control.** MonkeySSH configures this per host (off by
  default) via `monkeymux attach --orchestrator-mcp on|off`, ACP attach `hello`
  handshakes (`orchestratorMcp`), and live `set_orchestrator_mcp` control
  updates, persisted in the host's runtime directory
  (`orchestrator-mcp-policy.json`). Toggling it on or off takes effect
  immediately across all workspaces on that host (including detached workspaces,
  already-open terminal windows, already-running `monkeymux mcp` processes, and
  live or upgrade-restored native ACP bridges). Standalone CLI users can also
  set `MONKEYMUX_ORCHESTRATOR_MCP=0` in the environment or pass
  `orchestrator_mcp: false` to `create_window` / `create_workspace` for leaf
  workers (terminal or native ACP).

Tools exposed by `monkeymux mcp`:

- `list_workspaces`, `create_workspace`, `kill_workspace` to manage workspaces
  (including optional `cols`/`rows` detached viewport sizing).
- `list_available_agents` to check installed coding agents, their terminal and
  native ACP capabilities, auto-MCP injection, and YOLO support (`supportsYolo` for terminals and
  `supportsNativeAcpYolo` for native launches), plus
  `list_recent_sessions` to discover recent resumable sessions on the host.
- `list_windows` for unified per-window progress across terminal windows (OSC
  7501 program status, OSC 9;4 progress, background notifications, idle time)
  and native ACP windows (in-flight turns, active subagents with names/states,
  current model/mode/config options, and pending permission/elicitation prompt
  details), plus optional output previews.
- `report_task_status` to share the assignment's status in the caller's own
  window. `list_windows` returns it as `taskStatus` alongside live `status`.
  Use `in_progress` while doing the work, `watching` while monitoring checks,
  review or a merge, and `needs_input` when the user must act. A finished
  turn alone never settles a conversation. As your last tool call, use
  `{"status":"settled","complete":true,"merged":true,"no_follow_up":true}`
  only after verifying the entire assignment is done, the merge has landed
  and nobody needs to act. The agent makes these assertions. MonkeyMux
  does not contact the Git host to verify them.
- `create_window` to open a terminal window (`kind: "terminal"`, default) or
  initialized native ACP window (`kind: "acp"`), in the background by default,
  with optional `yolo`, `resume_session` / `continue_last`, `model`, `mode`,
  `thought_level`, `config_options`, `cols`/`rows`, `env`, `cwd`,
  `orchestrator_mcp`, and initial `prompt`.
- `configure_window` (switch `model`, `mode`, `thought_level`, or
  `config_options` on a live native ACP window), `resize_window` (set explicit
  terminal `cols`/`rows`), `select_window`, `rename_window`, `set_worktree`
  (add, replace, remove, or clear active git worktree paths for a window so
  MonkeySSH reads working-tree diffs from the right location, persisted per
  agent session in `~/.monkeyssh/state/session-metadata.json` across resumes
  and terminal/ACP switches), and `close_window`
  (closing the caller's own window requires `allow_self: true`).
- `read_window` for plain-text terminal screen/scrollback or native ACP
  status, options, subagents, pending requests, and transcript items, with
  incremental `since_cursor` deltas and regex `pattern` filtering.
- `send_prompt` (auto-frames bracketed paste on terminals with DEC mode 2004
  enabled, or sends `hostPrompt` on native ACP windows, with optional
  `wait_seconds`), `send_keys` (named keys, control shortcuts, or `session/cancel`
  on native ACP windows), and `broadcast_prompt`.
- `wait_for_windows` (blocking wait for `any` or `all` target windows to settle
  idle, block on a permission or question, match a regex pattern, emit new
  activity, or close), `watch_windows` (asynchronous background watch for
  native ACP orchestrators that wakes the calling chat with a MonkeySSH host
  prompt when matched or timed out), and `notify_user` (explicit E2EE push
  notification to registered MonkeySSH devices, respecting per-device
  preferences, attendance suppression, and rate budgets).
- `report_artifact` and `remove_artifact` to attach, update, or remove durable
  artifacts (`pull_request`, `issue`, or remote `file` on disk) on the caller's
  own MonkeyMux window (`window-artifacts-v1`). Artifacts upsert idempotently by
  canonical HTTPS URL or normalized remote path, persist across helper upgrades
  and terminal/native chat conversions, clear on ACP session switches, and
  surface in `list_windows` and MonkeySSH's top floating pills and sheet.

When workspace controls are on, MonkeyMux asks agents in new native chats
and wrapped terminal windows to report task changes automatically. No
`.agents/monkeymux.md` file is needed. The instruction follows the same
delivery paths as custom instructions and respects
`MONKEYMUX_CUSTOM_INSTRUCTIONS=0`. Existing instructions and tool
permissions still apply. Agents decide whether to call the tool.

Copilot CLI can ask before reporting. To allow just this call for a
trusted launch, pass `--allow-tool=monkeymux(report_task_status)` as one
agent argument (quote it in a shell). MonkeyMux never adds this permission.

The regular window list shows every open window in workspace order.
Task reports change the badges without moving the rows. Use the inbox
icon to turn on **Inbox view** for this device. It folds background work
into **Working** and completed conversations into **Settled**, newest
first. A request, error or new input brings a conversation back into
view. Reading a chat leaves it settled. Arrange always shows the full
window list.

MonkeyMux checks hourly for windows settled for at least 72 hours. It
closes eligible windows through the normal close path, leaving the agent's
saved history alone. It skips visible terminals, busy chats and native
chats with an attached or expected client. A terminal must still have
a quiet, resumable agent in the original process group. A new native
prompt, queued message, steering input, terminal typing or mouse click
clears the report. A replacement agent starts with no report.

MCP results identify workspaces with `workspace`, `workspaces`,
`currentWorkspace` and `workspaceCreated`. The `sessionId` field and the
`sessions` array from `list_recent_sessions` refer to agent conversations.

### Custom instructions

MonkeyMux loads optional Markdown instructions from `.agents/monkeymux.md` for
both terminal agent launches and native ACP windows, without modifying `AGENTS.md`
or other repository files:

- **Scopes and order.** MonkeyMux reads `~/.agents/monkeymux.md` first, then
  project-level `.agents/monkeymux.md` files. Inside a Git repository or
  worktree it walks from the repository root down to the launch working
  directory; outside Git it reads only the working directory. Duplicate paths
  (such as when the working directory is `$HOME` or symlinked to it), empty
  files, and binary files are skipped. Files are capped at 64 KiB each (128 KiB
  total). Set `MONKEYMUX_CUSTOM_INSTRUCTIONS=0` to disable loading for a run.
- **Terminal agent launches.** `monkeymux agent-launch` and `monkeymux pi-agent`
  inject the combined instructions using each CLI's own mechanism on both POSIX
  and Windows: Claude Code (`--append-system-prompt`, bounded for OS CLI arg
  limits), Codex (`-c developer_instructions=...`, appending to any existing
  user or trusted-project `config.toml` value and bounded for OS CLI arg
  limits), Copilot CLI (`COPILOT_CUSTOM_INSTRUCTIONS_DIRS` with a staged
  `.claude/rules/monkeymux.md`), OpenCode (`OPENCODE_CONFIG_CONTENT`
  `instructions` pointing to a staged, size-capped file), Cursor Agent
  (`rules/monkeymux.mdc` with `alwaysApply: true` inside `--plugin-dir`), and
  Pi (`--append-system-prompt`).
- **Native ACP windows.** ACP bridges deliver instructions in three tiers:
  native ACP `systemPrompt` (mode `append`) for providers that advertise
  `systemPrompt` capability (including `claude-agent-acp` and `codex-acp`) and
  `_meta.antigravity.systemPrompt.append` for Antigravity;
  subprocess environment injection for `copilot --acp` and `opencode acp`; and
  a one-shot prepended prompt block on the first non-slash `session/prompt` for
  any other provider, stripped from echoed or replayed `user_message_chunk`
  updates so the chat transcript stays clean.

### Push notifications

When the app opts in, it registers each device with the `push_register`
control operation. Registrations live in `~/.monkeyssh/state/push-devices.json`
(mode 0600, at most 8 devices and 4 saved hosts per device, expiring after 30
days without a refresh) and are shared by every MonkeyMux server for the user,
which lock `push-devices.json.lock` around every read and write. Each entry
holds a device id, a ticket sealed by the MonkeySSH Firebase Function, the
device's public key and an opaque host reference; the host never sees the push
token itself.

A native agent waiting for permission or input, a finished native turn, and a
bell or desktop notification (OSC 9 text, OSC 777 `notify`, OSC 99) in a window
raise an event. MonkeyMux skips devices that are looking at that window or did
so in the last 30 seconds, and devices whose app is alive in the background and
alerting by itself. A permission or input request that is still pending is
raised again once that stops being true. Repeats are coalesced, each device has
separate hourly budgets for approval requests and for routine events, and the
event is encrypted to the device before it is posted to the function. Only the
coarse kind is readable outside the device. The full protocol is in
`docs/push-notifications.md` at the repository root. `MONKEYMUX_PUSH_ENDPOINT`
overrides the function URL for testing.

### Window pinning and reordering

Servers advertising `window-layout-v1` keep open windows in two ordered
partitions: pinned windows first, unpinned windows after them, with contiguous
`0..N-1` indices. New windows append to the unpinned partition (or to the
pinned partition when restored with `pinned: true`).

Two control commands mutate layout:

- `pin_window` (`windowId`, `pinned`): moves a pinned window to the end of the
  pinned group or an unpinned window to the start of the unpinned group.
- `move_window` (`windowId`, `pinned`, `beforeWindowId`): moves `windowId`
  within its partition before `beforeWindowId`, or to the end of that partition
  when `beforeWindowId` is `null`. Moves fail if either window's pin state does
  not match `pinned`, so a move never crosses the partition boundary.

Every `hello`, `window_list`, `active_window_changed`, `window_updated`,
`window_added`, `window_removed`, `window_pinned`, and `window_moved` frame
carries the daemon's random `serverId`, a structural `orderRevision` that
increments on create, close, pin, and move, and a monotonic `stateRevision`
that also increments on active-window and metadata updates. Broadcasts triggered
by `pin_window` and `move_window` echo `appliedRequestId` so clients can pair
them with their direct acknowledgements. Upgrade restore snapshots preserve
window order, `pinned` state, and each window's `@N` ID.

### Workspace details

`attach` and `new-workspace` can start a workspace server. Optional `--cwd`,
`--name`, and `--command` flags seed the initial window only when a new server
is created, so MonkeySSH can launch a coding agent without creating a duplicate
window on reconnect. If a workspace process is still alive but its socket is not
accepting connections, `attach` refuses to steal the socket path and create a
replacement server — on Windows that race previously orphaned the real windows
behind an unreachable helper while auto-connect surfaced a fresh one-window
workspace. Helper upgrades similarly refuse to replace a running server when a
window snapshot cannot be collected. An upgrade also waits for the outgoing
helper's process to exit and only unlinks the socket inode it created, so a
still-closing old helper cannot delete the replacement's rebound path. If that
path does disappear, the live server republishes it instead of staying
unreachable. Pi windows resolve an explicit `--session`, then a uniquely open
JSONL file. Named sessions are matched against Pi's published terminal title
(official builds use `π - <name> - <cwd>`), using the latest `session_info`
record even when large image records appear earlier in the JSONL. This remains
reliable when Pi creates the JSONL only after its first assistant response or
several restored processes started at once. A validated exact identity is kept
on the live window for later helper upgrades, including unnamed sessions on
Windows where process arguments cannot recover it. For unnamed same-directory
windows inherited from an older helper, MonkeyMux pairs a unique JSONL write
time with that window's most recent terminal output; overlapping timestamps
stay ambiguous. MonkeyMux otherwise correlates a unique session-header creation
time with the live process start and relaunches a matched session by its exact
file path. A later unowned write in the same working directory marks that match
ambiguous (including `/new` and `/resume` rotation), so it launches fresh rather
than risking the wrong conversation. Plain working-directory fallback is used
only for one live window and one unused session updated during that foreground
process. Across Copilot, Codex, OpenCode, Claude Code, Antigravity, and
Cursor Agent, argv, open-file, or live-lock identity wins; cwd/history fallback
only accepts state updated during that foreground process. Claude Code's cwd
fallback follows a session that moved: entering a git worktree relocates the
JSONL into the worktree's project directory, so that directory's name — which
encodes where the session lives — decides ownership, not the directory the
session opened in or the per-message `cwd`, which tracks the agent's own shell
through any `cd`. Directories the session recorded remain the fallback for a
project directory name that encoding cannot account for. A carried resume ID
is revalidated because a failed resume may have fallen back to a fresh agent.
Stale or ambiguous evidence leaves the restored window fresh instead of
injecting an older conversation. `--session-dir`,
environment, and global/project `settings.json` session directories are honored,
while nested child-agent stores are excluded. The server inherits the environment from
the shell that launched it exactly, so profile-managed values such as `PATH`
and tool-specific variables remain user-owned. PTY windows inherit that
environment and add terminal defaults such as `TERM=xterm-256color` and
`COLORTERM=truecolor` only when the launch environment does not already provide
usable terminal hints. They also advertise `FORCE_HYPERLINK=1` (unless already
set) so OSC 8 capable CLIs such as Copilot and `gh` emit clickable hyperlinks,
which MonkeySSH renders and opens.

SSH agent forwarding outlives reconnects through a stable path. sshd gives
each forwarding connection its own agent socket and deletes it when the
connection closes, while windows outlive connections. On POSIX hosts every
`attach`, `new-workspace`, `control` and `acp` command whose `SSH_AUTH_SOCK` is a
live socket points `agent.sock` in the MonkeyMux runtime directory at it, and
windows and ACP agents started after that get `SSH_AUTH_SOCK` set to the link,
so `git push` in a window opened before a reconnect uses the agent the client
is forwarding now. Hosts that never forward keep their own `SSH_AUTH_SOCK`.

Window switching and reconnect repaint from raw byte history for the selected
window. Main-screen shell history is capped for responsive switching; active
alternate-screen, agent, and non-shell foreground program windows replay the
larger retained history so scrollback is restored before the next resize/redraw.
MonkeyMux still does not emulate terminal screen state; the history is
only a best-effort direct replay so the foreground terminal visibly moves to
the selected PTY. Replay strips old terminal response queries, such as device
attributes and OSC color queries, so re-showing history does not synthesize new
input into the live PTY.

A client can hand MonkeyMux its static terminal replies with
`attach --capability-hint-base64` (the `capabilityHint` field of the attach
hello). MonkeyMux answers device attribute, XTVERSION, and device-status probes
from that cache for any window no terminal is currently showing. Without it an
agent relaunched by an upgrade restore — which starts before the client
reattaches, or in a background window — never gets a reply in time and falls
back to a less capable rendering mode. Queries with no cached reply, and every
query whose answer depends on live terminal state, are still buffered and
re-delivered to the terminal on the next attach or window switch.

The server drops an attach client whose socket refuses output for a second,
and a client behind a stalled SSH channel stops reading. When the server
advertises `attach-output-delivery`, `monkeymux attach` keeps reading into a
buffer of up to 16 MiB instead. It sends an `attachToken` in its hello and,
over a control connection of its own, `attach_delivered` requests that carry
how many output bytes its terminal has been written. Because the client reads
ahead, the socket taking a query no longer means the terminal has it, so the
server keeps that query's replies expected until a report covers it, and only
then starts their usual grace. Past the grace a reply is routed to the window
as typed input. Against a server without the capability the client copies
without reading ahead.

MonkeyMux observes 7-bit and C1 OSC title and working-directory reports for
metadata only, without stripping or rewriting those bytes from the foreground
stream. It also retains each window's OSC 9;4 progress state on the control
backchannel so the MonkeySSH window bar can show active and background work
independently. Normal reconnects and live native ACP handoffs retain progress.
Upgrade restores that relaunch CLI or shell processes start without the old
process's progress, so an idle resumed agent does not inherit a stuck busy bar.
Restored shell history also drops old OSC 9;4 markers; normal reconnect history
is unchanged.

MonkeyMux implements the [Program Resume Protocol](https://superlogical.com/rex/docs/build/program-resume)
(OSC 7577, revision 0.5) the same way, so a program that reports how to bring
itself back survives an upgrade that restarts its window. Each window's first
process starts with its own random `OSC7577_TOKEN`; a token inherited from the
terminal MonkeyMux runs in is never passed on. A report is
`OSC 7577 ; pid=…:time=…:argv=…[:cwd=…]:mac=… ST`, where `mac` is the SHA-256
of the body, a colon and the token. MonkeyMux checks the `mac` and that `time`
is within 60 seconds of its clock and not older than the owner's last report
before reading anything else, so output that does not hold the token (a file
printed to the terminal, a remote host) cannot create or remove a command.
Parsing is strict: a report that passes those checks but breaks a rule (a
relative program or directory, both `argv` and `clear`, a `need` key MonkeyMux
lacks, a value with a character the protocol does not send, bad base64 or
control characters, more than 256 arguments) removes the
owner's command instead of leaving an older one in place. RIS, prompt marks
and screen switches leave a command alone. MonkeyMux records when each owner
started, so a zombie or a later process that was given the owner's pid does
not keep the command alive.

A command ends when its owning process exits or sends `clear=1`; a report for
a process outside the window's terminal session is refused (a program in a
pid namespace reports a number that names some other process here). The time
of each owner's last report is remembered apart from the commands, so an
evicted or cleared command cannot be brought back by showing an old report
again.

The upgrade restore snapshot carries one command per window, never the token.
When several processes of a window reported, an ancestor wins over what it
started, then the most recent report. The command runs in the directory it
reported, or else the directory its owner was in (read from the system, not
from OSC 7, which any output can send), or else the home directory.

The restored window gets a new token and starts the program through
`monkeymux program-resume-exec <file>`. The command and directory travel in a
private file, so no part of the report is ever shell text. The helper changes
to the directory after the shell's startup files have run, finds the program
on the shell's `PATH` itself (so no shell function, alias or builtin can stand
in for it), reports the command under the new token so a second upgrade still
brings it back, and becomes the program. A window that was a shell starts its
login shell as usual and types the helper's command line as its first input,
so the program is an ordinary job of that shell: Ctrl-Z, `fg` and the prompt
afterwards work as before. Any other window runs the helper from a login,
interactive shell and closes with the program. The resumed program starts
with default terminal modes.

The command is not run when its directory is gone, when a program named by a
path is no longer an executable file, when the default shell is not a POSIX
shell, or when MonkeyMux already knows the agent session to resume, which
also restores the agent's launch flags. On Windows the command starts directly
as the window's process, and only when its program is found and is an `.exe`
or `.com` (a batch file would hand its arguments to `cmd.exe` to read again).
A window whose reported command cannot start is restored the usual way. Set
`MONKEYMUX_PROGRAM_RESUME=0` in the server's environment to turn the protocol
off; windows then get no token.

A server that runs as root (or, on Windows, elevated) has the protocol off
unless `MONKEYMUX_PROGRAM_RESUME=1` is set: a program in one of its windows
that dropped privileges but kept the token could otherwise report a command
that an upgrade runs with the server's privileges. Windows OpenSSH gives
members of the Administrators group an elevated session, so the protocol is
off for them until it is turned on.

Report times are whole seconds, and reports apply in the order they arrive. A
report with the same time as the owner's last one is taken unless the window
has taken that exact report already, so a program can clear and report a new
command within one second, while output that is shown again cannot bring a
command back or replace a newer one. A clear is always taken, even a repeated
one, because it can only remove a command. An owner gets 8 different reports per
second, and a report body can be 4087 bytes. A command is taken only when
MonkeyMux's own report of it, for the longest process ID, fits in that too.

MonkeyMux implements the [Program Status Protocol](https://superlogical.com/rex/docs/build/program-status)
(OSC 7501, revision 0.4) as each window's terminal. It answers the `OSC 7501 ; ?`
feature query itself, even in a window no client is showing, and strips that
query from what clients receive (it answers exactly the queries it strips, so
none is answered twice); Claude Code reports nothing until it gets the reply. Each window keeps up to 64 records with the spec's id hierarchy, `app`
inheritance and limits, and window snapshots carry the most urgent one as
`programStatus` (blocked, then error, working, done, idle). Idle, working and
blocked records end at an OSC 133 or 633 `A` prompt, on RIS, or when the process group
that sent them has exited (checked every two seconds, so a crashed agent in a
shell without prompt marks does not stay "working"). Windows has no process
groups, so there the sender is the window shell's only child process, found on
the next check. Done and error records
outlive their program. Restored shell history drops OSC 7501 like OSC 9;4.
A window whose program asked the feature query or sent a report also carries
`programStatusReporter` until that program exits (or RIS). Clients then show
only what it reports, or a neutral status when it reports nothing, instead of
guessing from output timing, and ignore its OSC 9;4 progress. MonkeyMux
also tracks the PTY foreground process group for snapshots,
so shell-launched tools
such as Codex can be surfaced as agent windows even when the terminal title is
only the current directory. Window replay resets stale local mouse/focus modes
before replaying history so touch input from one window is not leaked into a
plain shell prompt in another. Closing the active window selects the next open
window immediately before the old PTY is torn down.

Control clients can ask MonkeyMux to run bounded metadata commands through the
server process. This keeps app-side probes on the MonkeyMux backchannel and
uses the environment inherited by the foreground `attach` shell instead of
opening unrelated SSH exec sessions.

Theme/focus refresh requests are backchannel hints. On a theme change MonkeyMux
proactively sends a color-scheme status notification to programs that enabled
DEC mode 2031 and a focus transition to programs that enabled focus reporting.
Any resulting color queries receive the new palette immediately. These rules
are the same for every program, with no agent-name list. OSC color replies are
never replayed merely because a program asked for them earlier.

The terminal's default and indexed colors update directly in MonkeySSH. A
program that caches explicit RGB colors must respond to a notification or
re-query the palette to update its own theme; focus reporting alone does not
promise that behavior. MonkeyMux cannot safely force an uncooperative program
to change its internal theme by injecting color replies into its input.

Live terminal identity, status, and color queries are sent to one primary
terminal only. Ordinary output and notifications still reach every attached
terminal. This prevents several real terminals from returning duplicate query
responses to the foreground program.

When `attach` finds a newer running server, it keeps it even with an automatic
update or forced reload. For an older server the default policy asks
before replacing that workspace. Choosing no attaches to the running server
best-effort so app updates do not silently discard in-progress windows. If the
old helper predates safe shutdown support, the prompt says the update may
abandon existing windows before starting the newer helper.

`monkeyMuxVersion` in `main.go` is the single source of truth for that
comparison: it is compiled into the binary, reported in the server `hello`
frame, and checked by `attach` before it restarts anything.
`monkeymux-version.sh` derives the packaging version from that same constant so
`assets/monkeymux/manifest.json` always describes the binary it ships. Bump the
constant and run `scripts/build_monkeymux_assets.sh`; never edit the version in
the generated manifest by hand. The manifest and compressed binaries are
ignored build outputs. CI builds them once from the checked-out source and
fans the resulting artifact out to every Flutter package job. If the manifest
ever claims a version the binary does not report, MonkeySSH offers an "update
and restore" that `attach` then skips as a no-op, so the prompt returns on every
connect without ever applying. The targeted Flutter asset test and the
MonkeyMux Go tests both fail when generated assets drift.

The target matrix covers Linux and macOS on amd64 and arm64, plus Windows on
amd64 and arm64. On Windows the foreground path is backed by a ConPTY
(pseudo console) instead of a POSIX pty; window creation, switching, resize,
byte-relay, and the JSON control channel all work the same way. Windows has no
controlling-terminal foreground process group, so agent detection there falls
back to walking the window shell's child processes, and POSIX-only metadata
probes (process arguments, open files) degrade gracefully.
