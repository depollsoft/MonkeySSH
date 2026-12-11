package main

import (
	"bufio"
	"encoding/json"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestWindowPromoteDemoteCapabilityAdvertised(t *testing.T) {
	if !slices.Contains(capabilities, windowPromoteDemoteCapability) {
		t.Fatalf("capabilities missing %q: %v", windowPromoteDemoteCapability, capabilities)
	}
}

func TestPromoteTargetAcpSessionID(t *testing.T) {
	const uuid = "11111111-1111-4111-8111-111111111111"
	if got := promoteTargetAcpSessionID("builtin:claude-agent-acp", "claude", uuid); got != uuid {
		t.Fatalf("native provider target = %q, want %q", got, uuid)
	}
	if got := promoteTargetAcpSessionID(anyAgentProviderID, "claude", uuid); got != "claude~"+uuid {
		t.Fatalf("any-agent claude target = %q, want %q", got, "claude~"+uuid)
	}
	if got := promoteTargetAcpSessionID(anyAgentProviderID, "cursor-agent", uuid); got != "cursor~"+uuid {
		t.Fatalf("any-agent cursor-agent target = %q, want %q", got, "cursor~"+uuid)
	}
}

func TestNormalizeAgentToolForDemote(t *testing.T) {
	cases := map[string]string{
		"claude":       "claude",
		"CLAUDE":       "claude",
		"codex":        "codex",
		"copilot":      "copilot",
		"cursor":       "cursor-agent",
		"cursor-agent": "cursor-agent",
		"opencode":     "opencode",
		"pi":           "pi",
		"muse":         "muse",
		"unknown-tool": "",
		"":             "",
	}
	for input, want := range cases {
		if got := normalizeAgentToolForDemote(input); got != want {
			t.Errorf("normalizeAgentToolForDemote(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestDefaultResolveAnyAgentDemoteTarget(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	tool, sessionID := defaultResolveAnyAgentDemoteTarget(
		"claude~11111111-1111-4111-8111-111111111111",
		"",
		"",
	)
	if tool != "claude" || sessionID != "11111111-1111-4111-8111-111111111111" {
		t.Fatalf("got (%q, %q), want (claude, uuid)", tool, sessionID)
	}

	tool, sessionID = defaultResolveAnyAgentDemoteTarget(
		"cursor~22222222-2222-4222-8222-222222222222",
		"",
		"",
	)
	if tool != "cursor-agent" || sessionID != "22222222-2222-4222-8222-222222222222" {
		t.Fatalf("got (%q, %q), want (cursor-agent, uuid)", tool, sessionID)
	}

	// An unresolved plain router UUID must be rejected rather than passed as
	// a backend CLI session ID.
	tool, sessionID = defaultResolveAnyAgentDemoteTarget(
		"plain-uuid",
		"codex",
		"33333333-3333-4333-8333-333333333333",
	)
	if tool != "" || sessionID != "" {
		t.Fatalf("got (%q, %q), want empty for unresolved router UUID", tool, sessionID)
	}
}

func TestAcpBridgeStopIfIdleRejectsBusyAndBlocksRaces(t *testing.T) {
	now := time.Unix(1700000000, 0)
	providerIn, providerPeer := net.Pipe()
	defer providerPeer.Close()
	defer providerIn.Close()
	b := &acpBridge{
		id:                   "bridge-idle-test",
		state:                "running",
		stdin:                providerIn,
		sessionID:            "session-parent",
		done:                 make(chan struct{}),
		clients:              map[string]*acpBridgeClient{},
		pendingRequests:      map[string]struct{}{},
		claimedRequests:      map[string]bool{},
		inFlightTurns:        map[string]struct{}{},
		inFlightAuthRequests: map[string]struct{}{},
		sessionSetupRequests: map[string]string{},
		sessionTitles:        map[string]string{"session-parent": "Parent", "session-fork": "Fork"},
		now:                  func() time.Time { return now },
	}

	callStopIfIdle := func(sessionID string) acpWireMessage {
		t.Helper()
		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		done := make(chan struct{})
		go func() {
			defer close(done)
			defer serverConn.Close()
			b.handleStopIfIdleCommand(serverConn, sessionID)
		}()
		reply, err := readAcpWireFrame(bufio.NewReader(clientConn))
		if err != nil {
			t.Fatalf("readAcpWireFrame: %v", err)
		}
		<-done
		return reply
	}

	// Unknown session is rejected without stopping.
	reply := callStopIfIdle("session-other")
	if reply.Type != "error" || !strings.Contains(reply.Error, "does not belong") {
		t.Fatalf("unknown session reply = %+v", reply)
	}

	// In-flight turn rejects idle stop.
	b.inFlightTurns["turn-1"] = struct{}{}
	reply = callStopIfIdle("session-parent")
	if reply.Type != "error" || !strings.Contains(reply.Error, "responding") {
		t.Fatalf("busy turn reply = %+v", reply)
	}
	delete(b.inFlightTurns, "turn-1")

	// Pending request rejects idle stop.
	b.pendingRequests["req-1"] = struct{}{}
	reply = callStopIfIdle("session-fork")
	if reply.Type != "error" || !strings.Contains(reply.Error, "in progress") {
		t.Fatalf("pending request reply = %+v", reply)
	}
	delete(b.pendingRequests, "req-1")

	// Queued shared messages reject idle stop.
	b.queues = map[string]*acpSessionQueue{
		"session-parent": {prompts: []*acpQueuedPrompt{{id: "q-1"}}},
	}
	reply = callStopIfIdle("session-parent")
	if reply.Type != "error" || !strings.Contains(reply.Error, "queued") {
		t.Fatalf("queued prompts reply = %+v", reply)
	}
	b.queues = nil

	// Idle stop succeeds for a known fork session and blocks further provider input.
	reply = callStopIfIdle("session-fork")
	if reply.Type != "stopping" {
		t.Fatalf("idle reply = %+v, want stopping", reply)
	}
	if err := b.queueProviderInput(json.RawMessage(`{"jsonrpc":"2.0"}`), make(chan error, 1)); err != errAcpProviderInputClosed {
		t.Fatalf("queueProviderInput after stop-if-idle = %v, want errAcpProviderInputClosed", err)
	}
}

func TestAttachClientClearOutputReplayForWindow(t *testing.T) {
	client := &attachClient{}
	client.markOutputReplay("@2", 42)
	if !client.suppressesReplayedOutput("@2", 10) {
		t.Fatalf("expected generation <= 42 to be suppressed before clear")
	}
	client.clearOutputReplayForWindow("@3")
	if !client.suppressesReplayedOutput("@2", 10) {
		t.Fatalf("clearing unrelated window @3 should not clear @2")
	}
	client.clearOutputReplayForWindow("@2")
	if client.suppressesReplayedOutput("@2", 1) {
		t.Fatalf("clearing @2 should allow generation 1 on replacement @2")
	}
}

func TestWriteAttachOutputIfActiveForWindowSkipsReplacedInstance(t *testing.T) {
	server := newMuxServer("stale-output-guard")
	oldWin := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	newWin := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	server.windows = []*muxWindow{newWin}
	server.activeID = "@1"

	attach := &recordingConn{}
	registerTestAttachClient(t, server, attach, "primary", server.width, server.height)

	// Stale output from oldWin must NOT be forwarded onto the replacement @1.
	server.writeAttachOutputIfActiveForWindow(
		oldWin,
		"@1",
		attach,
		[]byte("STALE"),
		[]byte("STALE"),
		[]byte("STALE"),
		nil,
		kittyClipboardDelivery{},
		^uint64(0),
		1,
	)
	// Output from the current newWin MUST be forwarded.
	server.writeAttachOutputIfActiveForWindow(
		newWin,
		"@1",
		attach,
		[]byte("FRESH"),
		[]byte("FRESH"),
		[]byte("FRESH"),
		nil,
		kittyClipboardDelivery{},
		^uint64(0),
		1,
	)

	waitForRecordedOutput(t, attach, "FRESH")
}
