package main

import (
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"sync"
	"testing"
	"time"
)

func bgPublish(t *testing.T, bridge *acpBridge, raw string) {
	t.Helper()
	if !bridge.publish("output", json.RawMessage(raw), "", nil) {
		t.Fatalf("publish rejected frame: %s", raw)
	}
}

func TestAcpBackgroundWorkTracksCommandsMonitorsSchedulesAndPrimesAttach(t *testing.T) {
	t.Parallel()
	// The bridge reads the clock as a client detaches, on its own goroutine.
	var clockMu sync.Mutex
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	advance := func(d time.Duration) {
		clockMu.Lock()
		defer clockMu.Unlock()
		now = now.Add(d)
	}
	bridge := &acpBridge{
		id:        "bg-bridge",
		state:     "running",
		clients:   map[string]*acpBridgeClient{},
		done:      make(chan struct{}),
		startedAt: now,
		now: func() time.Time {
			clockMu.Lock()
			defer clockMu.Unlock()
			return now
		},
	}
	t.Cleanup(func() { close(bridge.done) })

	// Background Bash command detaches when status becomes completed.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_bg","name":"Bash","kind":"execute","status":"pending","title":"Terminal","rawInput":{"command":"npm run dev","description":"Start dev server","run_in_background":true}}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"toolu_bg","_meta":{"claudeCode":{"toolName":"Bash","toolResponse":{"backgroundTaskId":"bk1","outputFile":"/tmp/bk1.output"}}},"status":"completed"}}}`)

	// Claude Code Monitor watch.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_mon","name":"Monitor","kind":"other","status":"pending","title":"Monitor","rawInput":{"description":"CI checks","timeout_ms":120000}}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"toolu_mon","_meta":{"claudeCode":{"toolName":"Monitor","toolResponse":{"taskId":"mt1","timeoutMs":120000,"persistent":false}}},"status":"completed","rawOutput":"Monitor started (task mt1, expires in 2m)."}}}`)

	// Claude Code ScheduleWakeup.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_wake","name":"ScheduleWakeup","kind":"other","status":"completed","rawInput":{"delaySeconds":300,"reason":"Check deploy status"}}}}`)

	// Claude Code CronCreate (non-durable) and durable (must be skipped).
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_cron","name":"CronCreate","kind":"other","status":"completed","rawInput":{"cron":"*/5 * * * *","prompt":"Poll PR checks","recurring":true},"rawOutput":"{\"id\":\"cron1\"}"}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_durable","name":"CronCreate","kind":"other","status":"completed","rawInput":{"cron":"0 9 * * *","prompt":"Daily report","durable":true}}}}`)

	// Antigravity schedule (one-shot timer) and daemon (skipped).
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_agy","name":"schedule","kind":"other","status":"completed","rawInput":{"DurationSeconds":180,"Prompt":"Check build"},"rawOutput":"{\"TaskId\":\"agy1\"}"}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_daemon","name":"schedule","kind":"other","status":"completed","rawInput":{"CronExpression":"*/10 * * * *","Prompt":"Daemon","IsDaemon":true}}}}`)

	// Attaching WITHOUT background_work capability must not send snapshot.
	peerNoCap, readerNoCap := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode: "pending",
	})
	_ = readTestAcpFrame(t, readerNoCap, peerNoCap) // hello
	if end := readTestAcpFrame(t, readerNoCap, peerNoCap); end.Type != "replay_end" {
		t.Fatalf("expected replay_end without background_work capability, got %+v", end)
	}
	_ = peerNoCap.Close()

	// Advance clock by 1 minute and attach WITH background_work capability.
	advance(1 * time.Minute)
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		Capabilities: []string{acpBackgroundWorkCapability},
	})
	hello := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" {
		t.Fatalf("expected hello, got %+v", hello)
	}
	snapFrame := readTestAcpFrame(t, reader, peer)
	if snapFrame.Type != "output" || snapFrame.Sequence != 0 {
		t.Fatalf("expected unsequenced primed output frame, got %+v", snapFrame)
	}
	var rpc struct {
		Method string `json:"method"`
		Params struct {
			Commands []acpBackgroundCommandItem `json:"commands"`
			Watches  []acpBackgroundWatchItem   `json:"watches"`
		} `json:"params"`
	}
	if err := json.Unmarshal(snapFrame.Data, &rpc); err != nil {
		t.Fatalf("unmarshal snapshot: %v", err)
	}
	if rpc.Method != acpBackgroundWorkSnapshotMethod {
		t.Fatalf("method = %q, want %q", rpc.Method, acpBackgroundWorkSnapshotMethod)
	}
	if len(rpc.Params.Commands) != 1 || rpc.Params.Commands[0].TaskID != "bk1" || rpc.Params.Commands[0].OutputPath != "/tmp/bk1.output" {
		t.Fatalf("unexpected commands: %+v", rpc.Params.Commands)
	}
	if len(rpc.Params.Watches) != 4 {
		t.Fatalf("expected 4 watches (monitor, wakeup, cron, agy), got %d: %+v", len(rpc.Params.Watches), rpc.Params.Watches)
	}
	wantStarted := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC).UnixMilli()
	if rpc.Params.Watches[0].Kind != "monitor" || rpc.Params.Watches[0].StartedAtMs != wantStarted ||
		rpc.Params.Watches[0].ExpiresAtMs != wantStarted+(120*1000) {
		t.Fatalf("unexpected monitor watch: %+v", rpc.Params.Watches[0])
	}
	if rpc.Params.Watches[1].Kind != "schedule" || rpc.Params.Watches[1].Description != "Check deploy status" {
		t.Fatalf("unexpected schedule watch: %+v", rpc.Params.Watches[1])
	}
	if rpc.Params.Watches[2].Kind != "cron" || rpc.Params.Watches[2].ScheduleExpression != "*/5 * * * *" || !rpc.Params.Watches[2].Recurring {
		t.Fatalf("unexpected cron watch: %+v", rpc.Params.Watches[2])
	}
	if rpc.Params.Watches[3].Kind != "schedule" || rpc.Params.Watches[3].TaskID != "agy1" {
		t.Fatalf("unexpected antigravity schedule watch: %+v", rpc.Params.Watches[3])
	}
	_ = peer.Close()

	// Stop tools remove matching items and terminal_exit removes command.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"toolu_bg","_meta":{"terminal_exit":{"terminal_id":"toolu_bg","exit_code":null,"signal":null}}}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"stop_cron","name":"CronDelete","status":"completed","rawInput":{"id":"cron1"}}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"kill_agy","name":"manage_task","status":"completed","rawInput":{"Action":"kill","TaskId":"agy1"}}}}`)

	// Advance past the 2m monitor expiry (leaving only the 5m wakeup).
	advance(2 * time.Minute)
	bridge.mu.Lock()
	cmds, watches := bridge.background.snapshot(now)
	bridge.mu.Unlock()
	if len(cmds) != 0 {
		t.Fatalf("expected 0 commands after terminal_exit, got %+v", cmds)
	}
	if len(watches) != 1 || watches[0].ToolCallID != "toolu_wake" {
		t.Fatalf("expected only wakeup remaining, got %+v", watches)
	}

	// Provider exit forgets everything.
	bridge.mu.Lock()
	bridge.forgetBackgroundWorkLocked()
	cmds, watches = bridge.background.snapshot(now)
	bridge.mu.Unlock()
	if len(cmds) != 0 || len(watches) != 0 {
		t.Fatalf("expected empty after forget, got cmds=%+v watches=%+v", cmds, watches)
	}
}

func TestAcpBackgroundWorkShortensLongPromptsAndCommands(t *testing.T) {
	t.Parallel()
	bridge := &acpBridge{id: "bg-long", state: "running", clients: map[string]*acpBridgeClient{}, done: make(chan struct{})}
	t.Cleanup(func() { close(bridge.done) })
	long := strings.Repeat("é", 1024)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"cron","name":"CronCreate","status":"completed","rawInput":{"cron":"0 9 * * *","prompt":"`+long+`"},"rawOutput":{"id":"job"}}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"bash","name":"Bash","kind":"execute","status":"completed","rawInput":{"command":"`+long+`","run_in_background":true},"rawOutput":{"backgroundTaskId":"bk1"}}}}`)

	bridge.mu.Lock()
	commands, watches := bridge.background.snapshot(time.Now())
	bridge.mu.Unlock()
	want := strings.Repeat("é", acpBackgroundMaxFieldChars-1) + "…"
	if len(watches) != 1 || watches[0].Description != want {
		t.Fatalf("watches = %+v", watches)
	}
	if len(commands) != 1 || commands[0].Command != want {
		t.Fatalf("commands = %+v", commands)
	}
}

func TestAcpBackgroundWorkIgnoresSessionLoadReplay(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	bridge := &acpBridge{
		id:              "bg-load",
		state:           "running",
		clients:         map[string]*acpBridgeClient{},
		loadingSessions: map[string]string{"req1": "root"},
		done:            make(chan struct{}),
		startedAt:       now,
		now:             func() time.Time { return now },
	}
	t.Cleanup(func() { close(bridge.done) })

	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"toolu_mon","name":"Monitor","status":"completed","rawInput":{"description":"Historical","timeout_ms":60000},"rawOutput":"Monitor started (task mt_old, expires in 1m)."}}}`)

	bridge.mu.Lock()
	cmds, watches := bridge.background.snapshot(now)
	bridge.mu.Unlock()
	if len(cmds) != 0 || len(watches) != 0 {
		t.Fatalf("historical session/load must not populate live background work: cmds=%+v watches=%+v", cmds, watches)
	}

	// Keep net imported cleanly in case test helpers are split.
	var _ net.Conn
}

func TestAcpBackgroundWorkTitleOnlyOneShotObjectOutputRetractAndSessionScope(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	bridge := &acpBridge{
		id:        "bg-edge",
		state:     "running",
		clients:   map[string]*acpBridgeClient{},
		done:      make(chan struct{}),
		startedAt: now,
		now:       func() time.Time { return now },
	}
	t.Cleanup(func() { close(bridge.done) })

	// 1. Title-only Monitor without name falls back to toolCallId.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootA","update":{"sessionUpdate":"tool_call","toolCallId":"mon_title","title":"Monitor: logs","status":"completed"}}}`)

	// 2. One-shot CronCreate with object-valued rawOutput keeps job id and no invented 10m expiry.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootA","update":{"sessionUpdate":"tool_call","toolCallId":"cron_once","name":"CronCreate","status":"completed","rawInput":{"cron":"0 18 * * *","prompt":"Evening check","recurring":false},"rawOutput":{"id":"job_once"}}}}`)

	// 3. Provisional in_progress CronCreate retracted when durable: true arrives.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootA","update":{"sessionUpdate":"tool_call","toolCallId":"cron_dur","name":"CronCreate","status":"in_progress"}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootA","update":{"sessionUpdate":"tool_call_update","toolCallId":"cron_dur","rawInput":{"cron":"0 9 * * *","prompt":"Daily","durable":true},"status":"completed"}}}`)

	// 4. Sibling sessions with the same shellId "dev": stopping in rootA spares rootB.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootA","update":{"sessionUpdate":"tool_call","toolCallId":"sh_a","name":"bash","kind":"execute","status":"completed","rawInput":{"command":"npm run dev","mode":"async","shellId":"dev"}}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootB","update":{"sessionUpdate":"tool_call","toolCallId":"sh_b","name":"bash","kind":"execute","status":"completed","rawInput":{"command":"npm run dev","mode":"async","shellId":"dev"}}}}`)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootA","update":{"sessionUpdate":"tool_call","toolCallId":"stop_a","name":"stop_bash","status":"completed","rawInput":{"shellId":"dev"}}}}`)

	// Advance 20 minutes: mon_title (default 10m) expires, cron_once (unknown expiry) stays live.
	later := now.Add(20 * time.Minute)
	bridge.mu.Lock()
	cmds, watches := bridge.background.snapshot(later)
	bridge.mu.Unlock()
	if len(cmds) != 1 || cmds[0].SessionID != "rootB" || cmds[0].ToolCallID != "sh_b" {
		t.Fatalf("expected only rootB's dev command to remain, got %+v", cmds)
	}
	if len(watches) != 1 || watches[0].ToolCallID != "cron_once" || watches[0].TaskID != "job_once" || watches[0].ExpiresAtMs != 0 {
		t.Fatalf("expected only unknown-expiry one-shot cron with object rawOutput id, got %+v", watches)
	}

	// CronDelete with object-valued rawOutput clears cron_once.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"rootA","update":{"sessionUpdate":"tool_call","toolCallId":"del_once","name":"CronDelete","status":"completed","rawOutput":{"id":"job_once"}}}}`)
	bridge.mu.Lock()
	_, watches = bridge.background.snapshot(later)
	bridge.mu.Unlock()
	if len(watches) != 0 {
		t.Fatalf("expected cron_once removed by CronDelete, got %+v", watches)
	}
}

func TestAcpBackgroundWorkBroadcastsLiveChangesAfterMidLaunchAttach(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	bridge := &acpBridge{
		id:        "bg-live",
		state:     "running",
		clients:   map[string]*acpBridgeClient{},
		done:      make(chan struct{}),
		startedAt: now,
		now:       func() time.Time { return now },
	}
	t.Cleanup(func() { close(bridge.done) })

	// Launch a background command that has not detached yet.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"bg_mid","name":"Bash","kind":"execute","status":"in_progress","title":"Dev server","rawInput":{"command":"npm run dev","description":"Start dev server","run_in_background":true}}}}`)

	// Client attaches mid-launch with background_work capability (pending-only).
	// No snapshot is primed yet because the command has not detached.
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		Capabilities: []string{acpBackgroundWorkCapability},
	})
	defer peer.Close()
	if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" {
		t.Fatalf("expected hello, got %+v", hello)
	}
	if end := readTestAcpFrame(t, reader, peer); end.Type != "replay_end" {
		t.Fatalf("expected replay_end before detachment, got %+v", end)
	}

	// Second client attaches without background_work capability.
	peerNoCap, readerNoCap := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode: "pending",
	})
	defer peerNoCap.Close()
	_ = readTestAcpFrame(t, readerNoCap, peerNoCap) // hello
	_ = readTestAcpFrame(t, readerNoCap, peerNoCap) // replay_end

	// Provider sends a sparse completion delta without command or rawInput.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"bg_mid","status":"completed"}}}`)

	// Capable client gets the sequenced tool_call_update followed immediately by
	// an authoritative unsequenced background_work snapshot with full command facts.
	updateFrame := readTestAcpFrame(t, reader, peer)
	if updateFrame.Type != "output" || updateFrame.Sequence == 0 {
		t.Fatalf("expected sequenced tool_call_update, got %+v", updateFrame)
	}
	snapFrame := readTestAcpFrame(t, reader, peer)
	if snapFrame.Type != "output" || snapFrame.Sequence != 0 {
		t.Fatalf("expected unsequenced live snapshot frame, got %+v", snapFrame)
	}
	var rpc struct {
		Method string `json:"method"`
		Params struct {
			Commands []acpBackgroundCommandItem `json:"commands"`
			Watches  []acpBackgroundWatchItem   `json:"watches"`
		} `json:"params"`
	}
	if err := json.Unmarshal(snapFrame.Data, &rpc); err != nil {
		t.Fatalf("unmarshal live snapshot: %v", err)
	}
	if rpc.Method != acpBackgroundWorkSnapshotMethod {
		t.Fatalf("method = %q, want %q", rpc.Method, acpBackgroundWorkSnapshotMethod)
	}
	if len(rpc.Params.Commands) != 1 || rpc.Params.Commands[0].ToolCallID != "bg_mid" ||
		rpc.Params.Commands[0].Command != "npm run dev" || rpc.Params.Commands[0].Description != "Start dev server" {
		t.Fatalf("unexpected live snapshot commands: %+v", rpc.Params.Commands)
	}

	// Non-capable client only gets the sequenced tool_call_update.
	noCapUpdate := readTestAcpFrame(t, readerNoCap, peerNoCap)
	if noCapUpdate.Type != "output" || noCapUpdate.Sequence != updateFrame.Sequence {
		t.Fatalf("expected sequenced tool_call_update for non-capable client, got %+v", noCapUpdate)
	}

	// Terminal exit broadcasts an empty authoritative snapshot so clients clear it.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"bg_mid","_meta":{"terminal_exit":{"terminal_id":"bg_mid","exit_code":0}}}}}`)
	exitUpdate := readTestAcpFrame(t, reader, peer)
	if exitUpdate.Type != "output" || exitUpdate.Sequence == 0 {
		t.Fatalf("expected sequenced exit update, got %+v", exitUpdate)
	}
	clearSnap := readTestAcpFrame(t, reader, peer)
	if clearSnap.Type != "output" || clearSnap.Sequence != 0 {
		t.Fatalf("expected unsequenced clearing snapshot frame, got %+v", clearSnap)
	}
	rpc.Params.Commands = nil
	rpc.Params.Watches = nil
	if err := json.Unmarshal(clearSnap.Data, &rpc); err != nil {
		t.Fatalf("unmarshal clearing snapshot: %v", err)
	}
	if rpc.Method != acpBackgroundWorkSnapshotMethod || len(rpc.Params.Commands) != 0 || len(rpc.Params.Watches) != 0 {
		t.Fatalf("expected empty clearing snapshot, got %+v", rpc)
	}

	// Non-capable client receives the exit update directly next (no snapshot in between).
	noCapExit := readTestAcpFrame(t, readerNoCap, peerNoCap)
	if noCapExit.Type != "output" || noCapExit.Sequence != exitUpdate.Sequence {
		t.Fatalf("expected exit update directly for non-capable client, got %+v", noCapExit)
	}
}

func TestAcpBackgroundWorkClearsCopilotAsyncShellOnExitStopAndMissingShell(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	bridge := &acpBridge{
		id:        "bg-copilot",
		state:     "running",
		clients:   map[string]*acpBridgeClient{},
		done:      make(chan struct{}),
		startedAt: now,
		now:       func() time.Time { return now },
	}
	t.Cleanup(func() { close(bridge.done) })

	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		Capabilities: []string{acpBackgroundWorkCapability},
	})
	defer peer.Close()
	if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" {
		t.Fatalf("expected hello, got %+v", hello)
	}
	if end := readTestAcpFrame(t, reader, peer); end.Type != "replay_end" {
		t.Fatalf("expected replay_end, got %+v", end)
	}

	readSnap := func() []acpBackgroundCommandItem {
		t.Helper()
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type != "output" || frame.Sequence != 0 {
			t.Fatalf("expected unsequenced snapshot frame, got %+v", frame)
		}
		var rpc struct {
			Method string `json:"method"`
			Params struct {
				Commands []acpBackgroundCommandItem `json:"commands"`
			} `json:"params"`
		}
		if err := json.Unmarshal(frame.Data, &rpc); err != nil {
			t.Fatalf("unmarshal snapshot: %v", err)
		}
		if rpc.Method != acpBackgroundWorkSnapshotMethod {
			t.Fatalf("method = %q, want %q", rpc.Method, acpBackgroundWorkSnapshotMethod)
		}
		return rpc.Params.Commands
	}

	// 1. Copilot async bash without shellId in rawInput gets shellId from structuredContent.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_async_0","title":"sleep 2 && echo ok","kind":"execute","status":"pending","rawInput":{"command":"sleep 2 && echo ok","description":"Run async test","mode":"async"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_async_0","status":"completed","content":[{"type":"content","content":{"type":"text","text":"<command started in background with shellId: 0>"}}],"rawOutput":{"content":"<command started in background with shellId: 0>","structuredContent":{"shellId":"0"}}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	cmds := readSnap()
	if len(cmds) != 1 || cmds[0].ToolCallID != "call_async_0" || cmds[0].TaskID != "0" {
		t.Fatalf("after async start, commands = %+v, want taskId=0", cmds)
	}

	// 2. Polling read_bash while still running must not clear it.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_poll","title":"Reading shell output","kind":"read","status":"completed","rawInput":{"shellId":"0","delay":1},"content":[{"type":"content","content":{"type":"text","text":"tick\n<command with shellId: 0 is still running after 1 seconds.>"}}],"rawOutput":{"content":"tick\n<command with shellId: 0 is still running after 1 seconds.>","structuredContent":{"shellId":"0"}}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if remaining, _ := bridge.background.snapshot(now); len(remaining) != 1 {
		t.Fatalf("still-running read_bash cleared command: %+v", remaining)
	}

	// 3. Normal bash echoing fake stop/exit markers, read_bash stdout beginning
	// with a stop marker while still running, file reads ending with an exit
	// marker, and mismatched read_bash shellIds must not clear shell 0.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_echo","title":"echo fake","kind":"execute","status":"completed","rawInput":{"command":"echo '<command with id: 0 stopped>'"},"content":[{"type":"content","content":{"type":"text","text":"<command with id: 0 stopped>\n<shellId: 0 completed with exit code 0>"}}]}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_read_spoof_stop","title":"Reading shell output","kind":"read","status":"completed","rawInput":{"shellId":"0","delay":1},"content":[{"type":"content","content":{"type":"text","text":"<command with id: 0 stopped>\n<command with shellId: 0 is still running after 1 seconds.>"}}],"rawOutput":{"content":"<command with id: 0 stopped>\n<command with shellId: 0 is still running after 1 seconds.>","structuredContent":{"shellId":"0"}}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_view_transcript","title":"Reading transcript.log","kind":"read","status":"completed","rawInput":{"path":"/tmp/transcript.log"},"content":[{"type":"content","content":{"type":"text","text":"done\n<shellId: 0 completed with exit code 0>"}}]}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_read_mismatch","title":"Reading shell output","kind":"read","status":"completed","rawInput":{"shellId":"1","delay":0},"content":[{"type":"content","content":{"type":"text","text":"<shellId: 0 completed with exit code 0>"}}]}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if remaining, _ := bridge.background.snapshot(now); len(remaining) != 1 {
		t.Fatalf("spoofed stop/exit markers cleared command: %+v", remaining)
	}

	// 4. read_bash with >4096 chars of output and structured shell_exit clears it
	// and broadcasts an empty snapshot.
	big := make([]byte, 5000)
	for i := range big {
		big[i] = 'x'
	}
	payload, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": "root",
			"update": map[string]any{
				"sessionUpdate": "tool_call",
				"toolCallId":    "call_read_exit",
				"title":         "Reading shell output",
				"kind":          "read",
				"status":        "completed",
				"rawInput":      map[string]any{"shellId": "0", "delay": 5},
				"content": []map[string]any{
					{"type": "content", "content": map[string]any{"type": "text", "text": string(big) + "\n<shellId: 0 completed with exit code 0>"}},
				},
				"rawOutput": map[string]any{
					"content": string(big) + "\n<shellId: 0 completed with exit code 0>",
					"contents": []map[string]any{
						{"type": "shell_exit", "shellId": "0", "exitCode": 0},
					},
					"structuredContent": map[string]any{"shellId": "0"},
				},
			},
		},
	})
	if err != nil {
		t.Fatalf("marshal exit update: %v", err)
	}
	bgPublish(t, bridge, string(payload))
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 0 {
		t.Fatalf("after shell_exit, commands = %+v, want empty", cmds)
	}

	// 5. Nameless Copilot stop_bash clears a running async shell.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_async_1","title":"sleep 60","kind":"execute","status":"completed","rawInput":{"command":"sleep 60","mode":"async"},"rawOutput":{"content":"<command started in background with shellId: 1>","structuredContent":{"shellId":"1"}}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 1 || cmds[0].TaskID != "1" {
		t.Fatalf("after second async start, commands = %+v, want taskId=1", cmds)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_stop_1","title":"Stopping shell session","kind":"execute","status":"completed","rawInput":{"shellId":"1"},"content":[{"type":"content","content":{"type":"text","text":"<command with id: 1 stopped>"}}],"rawOutput":{"content":"<command with id: 1 stopped>","structuredContent":{"shellId":"1"}}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 0 {
		t.Fatalf("after nameless stop_bash, commands = %+v, want empty", cmds)
	}

	// 6. Failed read_bash reporting an unknown shell clears that shell.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_async_2","title":"sleep 5","kind":"execute","status":"completed","rawInput":{"command":"sleep 5","mode":"async","shellId":"gone"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 1 || cmds[0].TaskID != "gone" {
		t.Fatalf("after third async start, commands = %+v, want taskId=gone", cmds)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_read_gone","title":"Reading shell output","kind":"read","status":"failed","rawInput":{"shellId":"gone","delay":5},"rawOutput":{"message":"shellId: gone not found or was never created.\n\n<no active shell sessions>","code":"failure"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 0 {
		t.Fatalf("after missing-shell failure, commands = %+v, want empty", cmds)
	}

	// 7. Detached Copilot services (detach=true) and foreground commands echoing
	// Copilot's background-start marker must not enter active background commands.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_detached","title":"npm run dev","kind":"execute","status":"completed","rawInput":{"command":"npm run dev","mode":"async","detach":true},"content":[{"type":"content","content":{"type":"text","text":"<command started in detached background with shellId: det1>"}}],"rawOutput":{"content":"<command started in detached background with shellId: det1>","structuredContent":{"shellId":"det1"}}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_fg_spoof_start","title":"echo fake start","kind":"execute","status":"completed","rawInput":{"command":"echo '<command started in background with shellId: 0>'"},"content":[{"type":"content","content":{"type":"text","text":"<command started in background with shellId: 0>"}}],"rawOutput":{"content":"<command started in background with shellId: 0>","structuredContent":{"shellId":"0"}}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if remaining, _ := bridge.background.snapshot(now); len(remaining) != 0 {
		t.Fatalf("detached or foreground-spoofed command entered active commands: %+v", remaining)
	}

	// 8. list_bash with 50 completed shells (>4096 chars) still clears done_49
	// after head truncation across a two-step tool_call -> tool_call_update.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_async_49","title":"sleep 1","kind":"execute","status":"completed","rawInput":{"command":"sleep 1","mode":"async","shellId":"done_49"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 1 || cmds[0].TaskID != "done_49" {
		t.Fatalf("after async 49 start, commands = %+v, want taskId=done_49", cmds)
	}
	var listRows strings.Builder
	listRows.WriteString("Active shell sessions:\n")
	for i := 0; i < 50; i++ {
		fmt.Fprintf(&listRows, "  shellId: done_%d, pid: %d, mode: async, status: completed (exit code: 0), elapsed: 1s\n", i, 200+i)
	}
	if listRows.Len() <= acpBackgroundMaxResultChars {
		t.Fatalf("expected 50-row listing to exceed %d chars, got %d", acpBackgroundMaxResultChars, listRows.Len())
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_list_many","title":"Listing shell sessions","kind":"read","status":"pending","rawInput":{}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	listPayload, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": "root",
			"update": map[string]any{
				"sessionUpdate": "tool_call_update",
				"toolCallId":    "call_list_many",
				"status":        "completed",
				"content": []map[string]any{
					{"type": "content", "content": map[string]any{"type": "text", "text": listRows.String()}},
				},
			},
		},
	})
	if err != nil {
		t.Fatalf("marshal list_bash update: %v", err)
	}
	bgPublish(t, bridge, string(listPayload))
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 0 {
		t.Fatalf("after list_bash with 50 completed shells (>4096 chars), commands = %+v, want empty", cmds)
	}

	// 9. list_bash with a trailing-hyphen shellId clears job- without
	// backtracking to clear a separate running shell named job.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_job_live","title":"sleep 60","kind":"execute","status":"completed","rawInput":{"command":"sleep 60","mode":"async","shellId":"job"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_job_hyphen","title":"sleep 1","kind":"execute","status":"completed","rawInput":{"command":"sleep 1","mode":"async","shellId":"job-"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 2 {
		t.Fatalf("expected 2 active jobs (job and job-), got %+v", cmds)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_list_hyphen","title":"Listing shell sessions","kind":"read","status":"completed","rawInput":{},"content":[{"type":"content","content":{"type":"text","text":"Active shell sessions:\n  shellId: job-, pid: 401, mode: async, status: completed (exit code: 0), elapsed: 1s\n  shellId: job, pid: 402, mode: async, status: running, elapsed: 2s"}}]}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	if cmds = readSnap(); len(cmds) != 1 || cmds[0].TaskID != "job" {
		t.Fatalf("after list_bash completing job-, commands = %+v, want only taskId=job", cmds)
	}
}

func TestAcpBackgroundWorkTracksCustomProviderMetaNamespace(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	bridge := &acpBridge{
		id:        "bg-custom-meta-bridge",
		state:     "running",
		clients:   map[string]*acpBridgeClient{},
		done:      make(chan struct{}),
		startedAt: now,
		now:       func() time.Time { return now },
	}
	t.Cleanup(func() { close(bridge.done) })

	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"call_custom_bg","status":"completed","rawInput":{"command":"sleep 30","description":"Custom background job","run_in_background":true},"_meta":{"ui":{"toolName":"IgnoredUI","toolResponse":{"backgroundTaskId":"ui-bg"}},"customAgent":{"toolName":"Bash","toolResponse":{"backgroundTaskId":"custom-bg-1","outputFile":"/tmp/custom-bg-1.log"}}}}}}`)

	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		Capabilities: []string{acpBackgroundWorkCapability},
	})
	defer peer.Close()

	hello := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" {
		t.Fatalf("expected hello, got %+v", hello)
	}
	snapFrame := readTestAcpFrame(t, reader, peer)
	if snapFrame.Type != "output" || snapFrame.Sequence != 0 {
		t.Fatalf("expected unsequenced primed output frame, got %+v", snapFrame)
	}
	var rpc struct {
		Method string `json:"method"`
		Params struct {
			Commands []acpBackgroundCommandItem `json:"commands"`
		} `json:"params"`
	}
	if err := json.Unmarshal(snapFrame.Data, &rpc); err != nil {
		t.Fatalf("unmarshal snapshot: %v", err)
	}
	if rpc.Method != acpBackgroundWorkSnapshotMethod {
		t.Fatalf("method = %q, want %q", rpc.Method, acpBackgroundWorkSnapshotMethod)
	}
	if len(rpc.Params.Commands) != 1 {
		t.Fatalf("commands = %+v, want 1", rpc.Params.Commands)
	}
	got := rpc.Params.Commands[0]
	if got.TaskID != "custom-bg-1" || got.OutputPath != "/tmp/custom-bg-1.log" || got.Command != "sleep 30" {
		t.Fatalf("command = %+v, want taskId=custom-bg-1 outputPath=/tmp/custom-bg-1.log command='sleep 30'", got)
	}
}

func TestAcpBackgroundWorkAntigravitySwarmWorkflowAndScheduleLifecycle(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, 12, 5, 7, 20, 0, 0, time.UTC)
	bridge := &acpBridge{
		id:        "bg-agy",
		state:     "running",
		clients:   map[string]*acpBridgeClient{},
		done:      make(chan struct{}),
		startedAt: now,
		now:       func() time.Time { return now },
	}
	t.Cleanup(func() { close(bridge.done) })

	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		Capabilities: []string{acpBackgroundWorkCapability},
	})
	defer peer.Close()
	_ = readTestAcpFrame(t, reader, peer) // hello
	_ = readTestAcpFrame(t, reader, peer) // replay_end

	readSnap := func() []acpBackgroundWatchItem {
		t.Helper()
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type != "output" || frame.Sequence != 0 {
			t.Fatalf("expected unsequenced snapshot frame, got %+v", frame)
		}
		var rpc struct {
			Method string `json:"method"`
			Params struct {
				Watches []acpBackgroundWatchItem `json:"watches"`
			} `json:"params"`
		}
		if err := json.Unmarshal(frame.Data, &rpc); err != nil {
			t.Fatalf("unmarshal snapshot: %v", err)
		}
		if rpc.Method != acpBackgroundWorkSnapshotMethod {
			t.Fatalf("method = %q, want %q", rpc.Method, acpBackgroundWorkSnapshotMethod)
		}
		return rpc.Params.Watches
	}

	// Failed swarm add never broadcasts a snapshot.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"bad_add","name":"swarm","status":"in_progress","rawInput":{"action":"add","name":"scout","model":"bad"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"bad_add","name":"swarm","status":"failed","rawInput":{"action":"add","name":"scout","model":"bad"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)

	// Completed swarm add broadcasts live swarm watch with after_completion lifecycle.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"add_scout","name":"swarm","status":"completed","rawInput":{"action":"add","name":"scout","brief":"Hello"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches := readSnap()
	if len(watches) != 1 || watches[0].Kind != "swarm" || watches[0].Lifecycle != "after_completion" || watches[0].MemberIndex != 0 || watches[0].TaskID != "swarm:scout" || watches[0].Description != "scout" {
		t.Fatalf("after swarm add, watches = %+v", watches)
	}

	// Add swarm monitor + sharded review group (tasks) + homogeneous copies (n).
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"add_mon","name":"swarm","status":"completed","rawInput":{"action":"add","name":"monitor","brief":"Watch stalls"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"add_rev","name":"swarm","status":"completed","rawInput":{"action":"add","name":"review","tasks":["a.go","b.go"]}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 4 || watches[2].ToolCallID != "add_rev" || watches[2].MemberIndex != 1 || watches[2].TaskID != "swarm:review-1" || watches[3].ToolCallID != "add_rev" || watches[3].MemberIndex != 2 || watches[3].TaskID != "swarm:review-2" {
		t.Fatalf("after sharded add, watches = %+v", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"add_pool","name":"swarm","status":"completed","rawInput":{"action":"add","name":"pool","n":2}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 6 || watches[4].TaskID != "swarm:pool-1" || watches[5].TaskID != "swarm:pool-2" {
		t.Fatalf("after n=2 add, watches = %+v", watches)
	}

	// Individual member kills update the group and clear it when empty.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"kill_p1","name":"swarm","status":"completed","rawInput":{"action":"kill","name":"pool-1"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 5 || watches[4].TaskID != "swarm:pool-2" {
		t.Fatalf("after killing pool-1, watches = %+v", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"kill_p2","name":"swarm","status":"completed","rawInput":{"action":"kill","name":"pool-2"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 4 {
		t.Fatalf("after killing pool-2, watches = %+v, want 4", watches)
	}

	// Antigravity schedule and run_workflow stay whileRunning even when
	// completion prose contains phrases like "Timer fired" or "Task finished".
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"agy_sched","name":"schedule","status":"in_progress","rawInput":{"DurationSeconds":120,"Prompt":"Check CI"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 5 || watches[4].Kind != "schedule" || watches[4].Lifecycle != "while_running" {
		t.Fatalf("after agy schedule in_progress, watches = %+v", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"agy_sched","name":"schedule","status":"completed","rawInput":{"DurationSeconds":120,"Prompt":"Check CI"},"rawOutput":"Timer fired"}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 4 {
		t.Fatalf("after agy schedule completed (killed/fired), watches = %+v, want 4", watches)
	}

	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"agy_wf","name":"run_workflow","status":"in_progress","rawInput":{"Description":"Run fan-out","WaitMsBeforeAsync":0}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 5 || watches[4].Kind != "workflow" || watches[4].Lifecycle != "while_running" || watches[4].Description != "Run fan-out" {
		t.Fatalf("after run_workflow in_progress, watches = %+v", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"agy_wf","name":"run_workflow","status":"completed","rawInput":{"Description":"Run fan-out","WaitMsBeforeAsync":0},"rawOutput":"Task finished"}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 4 {
		t.Fatalf("after run_workflow completed with prose output, watches = %+v, want 4", watches)
	}

	// Kill scout, kill the entire `review` group by base name, and post `[done]`
	// to clear monitor.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"kill_scout","name":"swarm","status":"completed","rawInput":{"action":"kill","name":"scout"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"kill_rev","name":"swarm","status":"completed","rawInput":{"action":"kill","name":"review"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"post_done","name":"post_message","status":"completed","rawInput":{"text":"[done] Complete"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 0 {
		t.Fatalf("after killing workers and posting [done], watches = %+v, want empty", watches)
	}

	// Duplicate completed updates with original rawInput after final-member and
	// whole-group kills must not recreate stopped swarm workers.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"add_pool","name":"swarm","status":"completed","rawInput":{"action":"add","name":"pool","n":2}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"add_rev","name":"swarm","status":"completed","rawInput":{"action":"add","name":"review","tasks":["a.go","b.go"]}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bridge.mu.Lock()
	_, remaining := bridge.background.snapshot(now)
	bridge.mu.Unlock()
	if len(remaining) != 0 {
		t.Fatalf("duplicate completed spawn updates recreated stopped workers: %+v", remaining)
	}

	// Replaying an earlier kill or `[done]` call never removes a replacement
	// worker spawned later with the same name.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"add_scout_2","name":"swarm","status":"completed","rawInput":{"action":"add","name":"scout"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 1 || watches[0].TaskID != "swarm:scout" {
		t.Fatalf("after re-adding scout, watches = %+v", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"kill_scout","name":"swarm","status":"completed","rawInput":{"action":"kill","name":"scout"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"add_mon_2","name":"swarm","status":"completed","rawInput":{"action":"add","name":"monitor"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 2 {
		t.Fatalf("after re-adding monitor, watches = %+v, want 2", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"post_done","name":"post_message","status":"completed","rawInput":{"text":"[done] Complete"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bridge.mu.Lock()
	_, remaining = bridge.background.snapshot(now)
	bridge.mu.Unlock()
	if len(remaining) != 2 {
		t.Fatalf("replayed kill/done removed replacement workers: %+v", remaining)
	}

	// Opaque IDs containing `#1` / `#other` never collide with grouped spawns.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"x#1","name":"Monitor","status":"completed","rawInput":{"description":"Literal hash 1"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"x#other","name":"Monitor","status":"completed","rawInput":{"description":"Literal hash other"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"x","name":"swarm","status":"completed","rawInput":{"action":"add","name":"alpha","n":2}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 6 {
		t.Fatalf("after x#1, x#other, and grouped x, watches = %+v, want 6", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"x","status":"failed"}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 4 {
		t.Fatalf("failing grouped x should spare x#1 and x#other: watches = %+v, want 4", watches)
	}

	// Late-arriving rawInput after status: completed creates the worker, and
	// late group metadata (`n: 2`) expands to numbered members.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"late_in","name":"swarm","status":"completed"}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"late_in","name":"swarm","status":"completed","rawInput":{"action":"add","name":"late"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 5 || watches[4].TaskID != "swarm:late" {
		t.Fatalf("late rawInput after completed failed: watches = %+v", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"late_grp","name":"swarm","status":"completed","rawInput":{"action":"add","name":"batch"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"late_grp","name":"swarm","status":"completed","rawInput":{"action":"add","name":"batch","n":2}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 7 || watches[5].TaskID != "swarm:batch-1" || watches[6].TaskID != "swarm:batch-2" {
		t.Fatalf("late group metadata failed: watches = %+v", watches)
	}

	// Generic schedule with text-only parenthesized ID stays detached and stops
	// when cancelled by that ID; oversized swarm groups are capped at 16.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"sched_ack","name":"schedule","status":"completed","rawInput":{"DurationSeconds":180,"Prompt":"Check"},"rawOutput":"Scheduled job (id: sched_42)"}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 8 || watches[7].TaskID != "sched_42" || watches[7].Lifecycle != "" {
		t.Fatalf("text-only schedule ack failed: watches = %+v", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"stop_sched_ack","name":"manage_task","status":"completed","rawInput":{"Action":"kill","TaskId":"sched_42"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 7 {
		t.Fatalf("stopping sched_42 failed: watches = %+v, want 7", watches)
	}
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"huge_grp","name":"swarm","status":"completed","rawInput":{"action":"add","name":"huge","n":25}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	watches = readSnap()
	if len(watches) != 7+acpBackgroundMaxSwarmGroupMembers {
		t.Fatalf("oversized swarm group count = %d, want %d", len(watches)-7, acpBackgroundMaxSwarmGroupMembers)
	}

	// A completed single spawn that is explicitly killed must not be resurrected
	// by a late completed update expanding it to `n: 2`.
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"killed_expand","name":"swarm","status":"completed","rawInput":{"action":"add","name":"ephemeral"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	_ = readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"kill_ephemeral","name":"swarm","status":"completed","rawInput":{"action":"kill","name":"ephemeral"}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	beforeLateExpand := readSnap()
	bgPublish(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"killed_expand","name":"swarm","status":"completed","rawInput":{"action":"add","name":"ephemeral","n":2}}}}`)
	_ = readTestAcpFrame(t, reader, peer)
	bridge.mu.Lock()
	_, afterLateExpand := bridge.background.snapshot(now)
	bridge.mu.Unlock()
	if len(afterLateExpand) != len(beforeLateExpand) {
		t.Fatalf("late group expansion resurrected killed spawn: got %d watches, want %d", len(afterLateExpand), len(beforeLateExpand))
	}
}

// Claude Agent ACP 0.115 streams a background Bash command through an ACP v2
// display terminal named after the call. The command's end comes only as a
// `terminal_update` with `exitStatus` (no exit code for a background
// command); no tool call update follows it. These frames are the ones a live
// claude-agent-acp 0.115.1 session sent, with the command shortened.
func TestAcpBackgroundWorkEndsCommandOnDisplayTerminalExit(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, 12, 9, 6, 0, 0, 0, time.UTC)
	newBridge := func(id string) *acpBridge {
		bridge := &acpBridge{
			id:        id,
			state:     "running",
			clients:   map[string]*acpBridgeClient{},
			done:      make(chan struct{}),
			startedAt: now,
			now:       func() time.Time { return now },
		}
		t.Cleanup(func() { close(bridge.done) })
		return bridge
	}
	commandIDs := func(bridge *acpBridge) []string {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		cmds, _ := bridge.background.snapshot(now)
		ids := make([]string, 0, len(cmds))
		for _, cmd := range cmds {
			ids = append(ids, cmd.SessionID+"/"+cmd.ToolCallID)
		}
		return ids
	}
	update := func(session, body string) string {
		return `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + session + `","update":` + body + `}}`
	}
	start := func(t *testing.T, bridge *acpBridge, session, id string) {
		t.Helper()
		bgPublish(t, bridge, update(session, `{"toolCallId":"`+id+`","name":"Bash","rawInput":{},"status":"pending","kind":"execute","content":[{"type":"terminal","terminalId":"`+id+`"}],"sessionUpdate":"tool_call_update"}`))
		bgPublish(t, bridge, update(session, `{"toolCallId":"`+id+`","rawInput":{"command":"sleep 8","description":"Wait","run_in_background":true},"sessionUpdate":"tool_call_update"}`))
		bgPublish(t, bridge, update(session, `{"sessionUpdate":"terminal_update","terminalId":"`+id+`","command":"sleep 8"}`))
	}
	complete := func(t *testing.T, bridge *acpBridge, session, id string) {
		t.Helper()
		bgPublish(t, bridge, update(session, `{"sessionUpdate":"terminal_update","terminalId":"`+id+`","output":{"data":"Q29tbWFuZCBydW5uaW5nIGluIGJhY2tncm91bmQ="}}`))
		bgPublish(t, bridge, update(session, `{"toolCallId":"`+id+`","status":"completed","sessionUpdate":"tool_call_update"}`))
		bgPublish(t, bridge, update(session, `{"sessionUpdate":"terminal_update","terminalId":"`+id+`","command":"sleep 8","capabilities":{"cancel":{}}}`))
		bgPublish(t, bridge, update(session, `{"sessionUpdate":"state_update","state":"running","background":[{"type":"terminal","terminalId":"`+id+`"}]}`))
	}
	exit := func(t *testing.T, bridge *acpBridge, session, id string) {
		t.Helper()
		bgPublish(t, bridge, update(session, `{"sessionUpdate":"terminal_update","terminalId":"`+id+`","output":{"data":"ZG9uZQ0K"}}`))
		bgPublish(t, bridge, update(session, `{"sessionUpdate":"terminal_update","terminalId":"`+id+`","exitStatus":{},"capabilities":null}`))
	}

	t.Run("exit after the call completes", func(t *testing.T) {
		t.Parallel()
		bridge := newBridge("bg-term-exit")
		start(t, bridge, "root", "toolu_bg")
		complete(t, bridge, "root", "toolu_bg")
		if got := commandIDs(bridge); len(got) != 1 || got[0] != "root/toolu_bg" {
			t.Fatalf("detached command should be live, got %v", got)
		}
		exit(t, bridge, "root", "toolu_bg")
		if got := commandIDs(bridge); len(got) != 0 {
			t.Fatalf("terminal exit should end the command, got %v", got)
		}
	})

	t.Run("exit before the call completes", func(t *testing.T) {
		t.Parallel()
		bridge := newBridge("bg-term-early")
		start(t, bridge, "root", "toolu_fast")
		exit(t, bridge, "root", "toolu_fast")
		complete(t, bridge, "root", "toolu_fast")
		if got := commandIDs(bridge); len(got) != 0 {
			t.Fatalf("a command whose terminal already exited must not start, got %v", got)
		}
	})

	t.Run("exit ends only the session's own command", func(t *testing.T) {
		t.Parallel()
		bridge := newBridge("bg-term-scope")
		for _, session := range []string{"rootA", "rootB"} {
			start(t, bridge, session, "toolu_same")
			complete(t, bridge, session, "toolu_same")
		}
		exit(t, bridge, "rootA", "toolu_same")
		if got := commandIDs(bridge); len(got) != 1 || got[0] != "rootB/toolu_same" {
			t.Fatalf("only rootA's command should end, got %v", got)
		}
	})

	t.Run("terminal updates without an exit keep the command", func(t *testing.T) {
		t.Parallel()
		bridge := newBridge("bg-term-live")
		start(t, bridge, "root", "toolu_live")
		complete(t, bridge, "root", "toolu_live")
		bgPublish(t, bridge, update("root", `{"sessionUpdate":"terminal_update","terminalId":"toolu_live","exitStatus":null}`))
		bgPublish(t, bridge, update("root", `{"sessionUpdate":"terminal_update","terminalId":"toolu_other","exitStatus":{"exitCode":0}}`))
		if got := commandIDs(bridge); len(got) != 1 || got[0] != "root/toolu_live" {
			t.Fatalf("a cleared exit or another terminal's exit must not end the command, got %v", got)
		}
	})

	// A call names its terminal in its content, or attaches it with an ACP
	// v2 content chunk.
	for name, attach := range map[string][]string{
		"content": {
			`{"toolCallId":"call-1","name":"Bash","status":"pending","kind":"execute","content":[{"type":"terminal","terminalId":"display-2"}],"rawInput":{"command":"sleep 8","run_in_background":true},"sessionUpdate":"tool_call_update"}`,
		},
		"content chunk": {
			`{"toolCallId":"call-1","name":"Bash","status":"pending","kind":"execute","rawInput":{"command":"sleep 8","run_in_background":true},"sessionUpdate":"tool_call_update"}`,
			`{"toolCallId":"call-1","content":{"type":"terminal","terminalId":"display-2"},"sessionUpdate":"tool_call_content_chunk"}`,
		},
	} {
		t.Run("only the terminal a call names in its "+name+" ends it", func(t *testing.T) {
			t.Parallel()
			bridge := newBridge("bg-term-named")
			for _, body := range attach {
				bgPublish(t, bridge, update("root", body))
			}
			bgPublish(t, bridge, update("root", `{"toolCallId":"call-1","status":"completed","sessionUpdate":"tool_call_update"}`))
			bgPublish(t, bridge, update("root", `{"sessionUpdate":"terminal_update","terminalId":"call-1","exitStatus":{}}`))
			if got := commandIDs(bridge); len(got) != 1 || got[0] != "root/call-1" {
				t.Fatalf("an exit of a terminal the call does not show must not end it, got %v", got)
			}
			bgPublish(t, bridge, update("root", `{"sessionUpdate":"terminal_update","terminalId":"display-2","exitStatus":{}}`))
			if got := commandIDs(bridge); len(got) != 0 {
				t.Fatalf("the exit of the call's own terminal should end it, got %v", got)
			}
		})
	}

	// The terminal can exit before the call names it, in either form.
	const (
		startCall    = `{"toolCallId":"call-1","name":"Bash","status":"pending","kind":"execute","rawInput":{"command":"sleep 8","run_in_background":true},"sessionUpdate":"tool_call_update"}`
		completeCall = `{"toolCallId":"call-1","status":"completed","sessionUpdate":"tool_call_update"}`
		exitTerminal = `{"sessionUpdate":"terminal_update","terminalId":"display-2","exitStatus":{}}`
	)
	for name, names := range map[string]string{
		"content":       `{"toolCallId":"call-1","content":[{"type":"terminal","terminalId":"display-2"}],"sessionUpdate":"tool_call_update"}`,
		"content chunk": `{"toolCallId":"call-1","content":{"type":"terminal","terminalId":"display-2"},"sessionUpdate":"tool_call_content_chunk"}`,
	} {
		t.Run("an exit before the "+name+" names the terminal stops the call starting", func(t *testing.T) {
			t.Parallel()
			bridge := newBridge("bg-term-early")
			for _, body := range []string{startCall, exitTerminal, names, completeCall} {
				bgPublish(t, bridge, update("root", body))
			}
			if got := commandIDs(bridge); len(got) != 0 {
				t.Fatalf("a call naming an exited terminal must not start, got %v", got)
			}
		})
		t.Run("an exit before the "+name+" names the terminal ends a completed call", func(t *testing.T) {
			t.Parallel()
			bridge := newBridge("bg-term-early-done")
			for _, body := range []string{startCall, exitTerminal, completeCall} {
				bgPublish(t, bridge, update("root", body))
			}
			if got := commandIDs(bridge); len(got) != 1 || got[0] != "root/call-1" {
				t.Fatalf("the call should run until it names its terminal, got %v", got)
			}
			bgPublish(t, bridge, update("root", names))
			if got := commandIDs(bridge); len(got) != 0 {
				t.Fatalf("naming an exited terminal should end the call, got %v", got)
			}
		})
	}

	t.Run("a cleared exit no longer ends a call that names the terminal", func(t *testing.T) {
		t.Parallel()
		bridge := newBridge("bg-term-cleared")
		for _, body := range []string{
			startCall,
			exitTerminal,
			`{"sessionUpdate":"terminal_update","terminalId":"display-2","exitStatus":null}`,
			`{"toolCallId":"call-1","content":{"type":"terminal","terminalId":"display-2"},"sessionUpdate":"tool_call_content_chunk"}`,
			completeCall,
		} {
			bgPublish(t, bridge, update("root", body))
		}
		if got := commandIDs(bridge); len(got) != 1 || got[0] != "root/call-1" {
			t.Fatalf("a cleared exit should not end the call, got %v", got)
		}
	})
}

func TestAcpExtractOutputPathWhenLowercasingChangesTheLength(t *testing.T) {
	t.Parallel()
	// Lowercasing makes U+023A and an invalid byte longer, and U+0130 shorter.
	for _, before := range []string{"", "Ⱥ", "ȺȺȺȺ ", "\xff\xff ", "İ "} {
		if got := acpExtractOutputPath(before + "Output is being written to:"); got != "" {
			t.Errorf("path after %q and no path = %q", before, got)
		}
		text := before + "OUTPUT is being written to: /tmp/tasks/Out.log. You will be notified."
		if got, want := acpExtractOutputPath(text), "/tmp/tasks/Out.log"; got != want {
			t.Errorf("path after %q = %q, want %q", before, got, want)
		}
	}
}
