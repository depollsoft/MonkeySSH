package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

// subagentTestBridge returns a bridge whose clock the test moves.
func subagentTestBridge() (*acpBridge, *time.Time) {
	bridge := newTestAcpBridge()
	clock := time.Unix(1_800_000_000, 0)
	bridge.now = func() time.Time { return clock }
	return bridge, &clock
}

func subagentUpdate(parent string, child string, state string) json.RawMessage {
	update := map[string]any{"sessionUpdate": "subagent_update", "sessionId": child}
	if state != "" {
		update["state"] = json.RawMessage(state)
	}
	data, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params":  map[string]any{"sessionId": parent, "update": update},
	})
	return data
}

func subagentPublish(t *testing.T, bridge *acpBridge, data json.RawMessage) {
	t.Helper()
	if !bridge.publish("output", data, "", nil) {
		t.Fatalf("publish refused %s", data)
	}
}

func subagentPrompt(t *testing.T, bridge *acpBridge, id int, session string) {
	t.Helper()
	data, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": id, "method": "session/prompt",
		"params": map[string]any{"sessionId": session, "prompt": []any{}},
	})
	if _, ok := bridge.trackClientRequest(parseAcpEnvelope(data)); !ok {
		t.Fatal("prompt not tracked")
	}
}

func subagentPromptResponse(t *testing.T, bridge *acpBridge, id int) {
	t.Helper()
	data, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"},
	})
	subagentPublish(t, bridge, data)
}

func TestAcpBridgeTracksSubagentStates(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	active := func(want int) {
		t.Helper()
		if got := bridge.snapshot().ActiveChildren; got != want {
			t.Fatalf("active subagents = %d, want %d", got, want)
		}
	}

	// The announcement claude-agent-acp sends during a turn.
	announcement := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child-a","title":"Explore","description":"Look around","capabilities":{"cancel":{}},"state":{"state":"running"}}}}`)
	subagentPublish(t, bridge, announcement)
	active(1)
	// The bridge forwards the update as the provider wrote it.
	bridge.mu.Lock()
	forwarded := bridge.replay[len(bridge.replay)-1].message.Data
	bridge.mu.Unlock()
	if !bytes.Equal(forwarded, announcement) {
		t.Fatalf("forwarded %s", forwarded)
	}

	// An update without a state keeps the previous one.
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", ""))
	active(1)
	// A child of a child counts on its own.
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `{"state":"requires_action"}`))
	active(2)
	// unknown, a cleared state, and a state the bridge does not know are
	// not confirmed work.
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `{"state":"unknown"}`))
	active(1)
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `{"state":"running"}`))
	active(2)
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `null`))
	active(1)
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `{"state":"running"}`))
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `{"state":"_paused"}`))
	active(1)
	// A child cannot move to another parent, so the update is ignored.
	subagentPublish(t, bridge, subagentUpdate("other-root", "child-a", `{"state":"idle"}`))
	active(1)
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"idle","stopReason":"end_turn"}`))
	active(0)
}

func TestAcpBridgeStatusReportsActiveSubagents(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	encoded := func() string {
		t.Helper()
		data, err := json.Marshal(bridge.snapshot())
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
	if status := encoded(); strings.Contains(status, "activeSubagentCount") {
		t.Fatalf("idle bridge reports subagents: %s", status)
	}
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	subagentPublish(t, bridge, subagentUpdate("root", "child-b", `{"state":"requires_action"}`))
	if status := encoded(); !strings.Contains(status, `"activeSubagentCount":2`) {
		t.Fatalf("status = %s", status)
	}
}

func TestAcpBridgeHoldsTurnUntilLastSubagentIsIdle(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	turns := func(want uint64) acpBridgeInfo {
		t.Helper()
		info := bridge.snapshot()
		if info.CompletedTurns != want {
			t.Fatalf("completed turns = %d, want %d", info.CompletedTurns, want)
		}
		return info
	}

	subagentPrompt(t, bridge, 1, "root")
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `{"state":"running"}`))
	subagentPromptResponse(t, bridge, 1)
	if info := turns(0); info.InFlightTurn != 0 {
		t.Fatalf("returned prompt still in flight: %d", info.InFlightTurn)
	} else if !slices.Equal(info.WorkingSessionRefs, []string{acpPushSessionIDRef("root")}) {
		t.Fatalf("working sessions = %v while a child works, want root", info.WorkingSessionRefs)
	}

	// A nested child still works for the root session.
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"idle","stopReason":"end_turn"}`))
	turns(0)
	subagentPublish(t, bridge, subagentUpdate("child-a", "child-b", `{"state":"idle","stopReason":"end_turn"}`))
	info := turns(1)
	if info.CompletedSessionRef != acpPushSessionIDRef("root") || info.CompletedSessionSince != 1 {
		t.Fatalf("released turn lost its session: %+v", info)
	} else if len(info.WorkingSessionRefs) != 0 {
		t.Fatalf("working sessions = %v after the turn, want none", info.WorkingSessionRefs)
	}
	// Reporting idle again counts nothing more.
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"idle"}`))
	turns(1)

	// A turn without working children counts when its prompt returns.
	subagentPrompt(t, bridge, 2, "root")
	subagentPromptResponse(t, bridge, 2)
	turns(2)

	// Another session's children do not hold this one's turn.
	subagentPublish(t, bridge, subagentUpdate("other-root", "child-c", `{"state":"running"}`))
	subagentPrompt(t, bridge, 3, "root")
	subagentPromptResponse(t, bridge, 3)
	turns(3)
}

func TestAcpBridgeHeldTurnWaitsForNextPromptOfItsSession(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	subagentPrompt(t, bridge, 1, "root")
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	subagentPromptResponse(t, bridge, 1)

	// The user prompts again while the child works; the child finishing
	// does not end the new turn.
	subagentPrompt(t, bridge, 2, "root")
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"idle"}`))
	if got := bridge.snapshot().CompletedTurns; got != 0 {
		t.Fatalf("held turn counted while a prompt was in flight: %d", got)
	}
	// Both turns end with the second prompt and count once.
	subagentPromptResponse(t, bridge, 2)
	if got := bridge.snapshot().CompletedTurns; got != 1 {
		t.Fatalf("completed turns = %d, want 1", got)
	}
	bridge.mu.Lock()
	held := len(bridge.push.heldTurns)
	bridge.mu.Unlock()
	if held != 0 {
		t.Fatalf("held turns left behind: %d", held)
	}
}

func TestAcpBridgeSubagentQuietLimitReleasesHeldTurn(t *testing.T) {
	t.Parallel()
	bridge, clock := subagentTestBridge()
	subagentPrompt(t, bridge, 1, "root")
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	subagentPromptResponse(t, bridge, 1)

	*clock = clock.Add(acpSubagentQuietLimit - time.Minute)
	if info := bridge.snapshot(); info.ActiveChildren != 1 || info.CompletedTurns != 0 {
		t.Fatalf("before the quiet limit: %+v", info)
	}
	// The child's own traffic shows it is still observed.
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-a","update":{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed"}}}`))
	*clock = clock.Add(acpSubagentQuietLimit - time.Minute)
	if info := bridge.snapshot(); info.ActiveChildren != 1 || info.CompletedTurns != 0 {
		t.Fatalf("after child traffic: %+v", info)
	}
	// So does a request for it.
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"child-a","toolCall":{"toolCallId":"t2"},"options":[]}}`))
	*clock = clock.Add(acpSubagentQuietLimit - time.Minute)
	if info := bridge.snapshot(); info.ActiveChildren != 1 || info.CompletedTurns != 0 {
		t.Fatalf("after a child request: %+v", info)
	}

	*clock = clock.Add(time.Minute)
	info := bridge.snapshot()
	if info.ActiveChildren != 0 || info.CompletedTurns != 1 ||
		info.CompletedSessionRef != acpPushSessionIDRef("root") {
		t.Fatalf("after the quiet limit: %+v", info)
	}
	// A late idle report counts nothing more.
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"idle"}`))
	if got := bridge.snapshot().CompletedTurns; got != 1 {
		t.Fatalf("completed turns = %d, want 1", got)
	}
}

func TestAcpBridgeIgnoresReplayedSubagentStateDuringLoad(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	load := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"root","cwd":"/","mcpServers":[]}}`))
	if _, ok := bridge.trackClientRequest(load); !ok {
		t.Fatal("load not tracked")
	}
	// A replayed running state is history: it does not show the child works.
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	if got := bridge.snapshot().ActiveChildren; got != 0 {
		t.Fatalf("replayed state counted: %d", got)
	}
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{}}`))
	// The current state follows the response.
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	if got := bridge.snapshot().ActiveChildren; got != 1 {
		t.Fatalf("current state not counted: %d", got)
	}
}

func TestAcpProviderExitClearsSubagentsAndCountsHeldTurns(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	subagentPrompt(t, bridge, 1, "root")
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	subagentPromptResponse(t, bridge, 1)
	if info := bridge.snapshot(); info.ActiveChildren != 1 || info.CompletedTurns != 0 {
		t.Fatalf("before exit: %+v", info)
	}

	cmd := newAcpProviderCommand("exit 0")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	bridge.cmd = cmd
	bridge.providerDone = make(chan struct{})
	bridge.providerOutputDone = make(chan struct{})
	close(bridge.providerOutputDone)
	done := make(chan struct{})
	go func() {
		bridge.waitForProvider()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("provider exit was not handled")
	}

	info := bridge.snapshot()
	if info.State != "exited" || info.ActiveChildren != 0 || info.CompletedTurns != 1 {
		t.Fatalf("after exit: %+v", info)
	}
	bridge.mu.Lock()
	remaining := len(bridge.subagents) + len(bridge.push.heldTurns)
	retained := bridge.childLiveStateRetainedLocked()
	bridge.mu.Unlock()
	if remaining != 0 || retained {
		t.Fatalf("subagent state survived the provider: %d, %v", remaining, retained)
	}
	// The child stays associated for routing and history, without a state
	// or a Stop capability from the exited process.
	if got := subagentAssociation(t, bridge, "child-a"); got != `{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child-a"}}` {
		t.Fatalf("association after exit = %s", got)
	}
}

func TestAcpBridgeIdleShutdownWaitsForSubagents(t *testing.T) {
	t.Parallel()
	bridge, clock := subagentTestBridge()
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	bridge.mu.Lock()
	bridge.lastActivity = clock.Add(-acpIdleTimeout)
	bridge.mu.Unlock()
	if bridge.shouldIdleShutdown(*clock) {
		t.Fatal("bridge shut down under a working subagent")
	}
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"idle"}`))
	bridge.mu.Lock()
	bridge.lastActivity = clock.Add(-acpIdleTimeout)
	bridge.mu.Unlock()
	if !bridge.shouldIdleShutdown(*clock) {
		t.Fatal("idle bridge kept running")
	}
}

func TestAcpSubagentPatchesKeepOnlyProtocolFields(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ raw, want string }{
		{"", ""},
		{`null`, `null`},
		{`{"state":"running"}`, `{"state":"running"}`},
		{`{"state":"idle","stopReason":"error","error":{"code":-32000,"message":"secret"}}`, `{"state":"idle","stopReason":"error"}`},
		{`{"state":"idle","stopReason":null}`, `{"state":"idle"}`},
		{`{"state":"` + strings.Repeat("x", acpSubagentFieldMaxBytes+1) + `"}`, `null`},
		{`"running"`, `null`},
		{`{"stopReason":"end_turn"}`, `null`},
	} {
		var raw json.RawMessage
		if tc.raw != "" {
			raw = json.RawMessage(tc.raw)
		}
		if got := string(acpSubagentStatePatch(raw)); got != tc.want {
			t.Errorf("state %s = %s, want %s", tc.raw, got, tc.want)
		}
	}
	for _, tc := range []struct{ raw, want string }{
		{"", ""},
		{`{"cancel":{},"_meta":{"note":"x"}}`, `{"cancel":{}}`},
		{`{"cancel":null}`, `{}`},
		{`{}`, `{}`},
		{`null`, `{}`},
	} {
		var raw json.RawMessage
		if tc.raw != "" {
			raw = json.RawMessage(tc.raw)
		}
		if got := string(acpSubagentCapabilitiesPatch(raw)); got != tc.want {
			t.Errorf("capabilities %s = %s, want %s", tc.raw, got, tc.want)
		}
	}
}

func subagentAssociation(t *testing.T, bridge *acpBridge, child string) string {
	t.Helper()
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	index, ok := bridge.childIndex[child]
	if !ok {
		t.Fatalf("child %s not retained", child)
	}
	encoded, err := json.Marshal(bridge.childAssociations[index])
	if err != nil {
		t.Fatal(err)
	}
	return string(encoded)
}

func TestAcpChildAssociationKeepsLatestLiveStateAndCapabilities(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","title":"Explore","capabilities":{"cancel":{}},"state":{"state":"running"}}}}`))
	const prefix = `{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child"`
	if got := subagentAssociation(t, bridge, "child"); got != prefix+`,"capabilities":{"cancel":{}},"state":{"state":"running"},"title":"Explore"}}` {
		t.Fatalf("association = %s", got)
	}
	// Omitted fields keep their values; present ones replace them whole.
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","state":{"state":"idle","stopReason":"error","error":{"code":1,"message":"private"}}}}}`))
	if got := subagentAssociation(t, bridge, "child"); got != prefix+`,"capabilities":{"cancel":{}},"state":{"state":"idle","stopReason":"error"},"title":"Explore"}}` {
		t.Fatalf("association = %s", got)
	}
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","capabilities":{},"state":null}}}`))
	if got := subagentAssociation(t, bridge, "child"); got != prefix+`,"title":"Explore"}}` {
		t.Fatalf("association = %s", got)
	}
}

func TestAcpChildAssociationIgnoresLoadSourcedState(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	load := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"root","cwd":"/","mcpServers":[]}}`))
	if _, ok := bridge.trackClientRequest(load); !ok {
		t.Fatal("load not tracked")
	}
	// A recorded run replays as running with a Stop capability.
	replayed := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","capabilities":{"cancel":{}},"state":{"state":"running"}}}}`)
	subagentPublish(t, bridge, replayed)
	if got := subagentAssociation(t, bridge, "child"); strings.Contains(got, "state") || strings.Contains(got, "cancel") {
		t.Fatalf("load-sourced state retained: %s", got)
	}
	bridge.mu.Lock()
	retained := bridge.childLiveStateRetainedLocked()
	bridge.mu.Unlock()
	if retained || bridge.snapshot().ActiveChildren != 0 {
		t.Fatal("load-sourced state counted as live")
	}
	// The same frame after the load response is live.
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{}}`))
	subagentPublish(t, bridge, replayed)
	if got := subagentAssociation(t, bridge, "child"); !strings.Contains(got, `"state":{"state":"running"}`) {
		t.Fatalf("live state not retained: %s", got)
	}
}

func TestAcpCaughtUpAttachPrimesRetainedChildState(t *testing.T) {
	t.Parallel()
	bridge, _ := subagentTestBridge()
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"plain"}}}`))
	attachCaughtUp := func() (net.Conn, *bufio.Reader) {
		t.Helper()
		peer, reader := attachTestClient(t, bridge, acpWireMessage{LastAck: bridge.snapshot().NextSequence})
		if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" {
			t.Fatalf("first frame = %s", hello.Type)
		}
		return peer, reader
	}

	// Nothing to restore: a client that missed nothing gets only live output.
	peer, reader := attachCaughtUp()
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"live-1"}`))
	if frame := readTestAcpFrame(t, reader, peer); frame.Sequence == 0 || !bytes.Contains(frame.Data, []byte("live-1")) {
		t.Fatalf("caught-up client got %s %s", frame.Type, frame.Data)
	}

	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"worker","capabilities":{"cancel":{}},"state":{"state":"running"}}}}`))
	peer, reader = attachCaughtUp()
	var snapshot []string
	for range 2 {
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type != "output" || frame.Sequence != 0 || frame.HistoricalChild {
			t.Fatalf("association frame = %#v", frame)
		}
		snapshot = append(snapshot, string(frame.Data))
	}
	if strings.Contains(snapshot[0], "state") ||
		!strings.Contains(snapshot[1], `"sessionId":"worker","capabilities":{"cancel":{}},"state":{"state":"running"}`) {
		t.Fatalf("snapshot = %q", snapshot)
	}
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"live-2"}`))
	if frame := readTestAcpFrame(t, reader, peer); !bytes.Contains(frame.Data, []byte("live-2")) {
		t.Fatalf("after the snapshot: %s", frame.Data)
	}
}

func TestAcpBridgeLoadReplayDoesNotRefreshSubagentQuietLimit(t *testing.T) {
	t.Parallel()
	bridge, clock := subagentTestBridge()
	subagentPublish(t, bridge, subagentUpdate("root", "child-a", `{"state":"running"}`))
	*clock = clock.Add(acpSubagentQuietLimit - time.Minute)

	load := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"root","cwd":"/","mcpServers":[]}}`))
	if _, ok := bridge.trackClientRequest(load); !ok {
		t.Fatal("load not tracked")
	}
	// The load replays the child's recorded tool traffic: history, not work.
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-a","update":{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed"}}}`))
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{}}`))

	*clock = clock.Add(time.Minute)
	if got := bridge.snapshot().ActiveChildren; got != 0 {
		t.Fatalf("replayed traffic kept the child active: %d", got)
	}
}

func TestAcpAttachSnapshotReportsQuietChildAsUnknown(t *testing.T) {
	t.Parallel()
	bridge, clock := subagentTestBridge()
	subagentPublish(t, bridge, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"worker","capabilities":{"cancel":{}},"state":{"state":"running"}}}}`))
	*clock = clock.Add(acpSubagentQuietLimit)
	if got := bridge.snapshot().ActiveChildren; got != 0 {
		t.Fatalf("quiet child still active: %d", got)
	}

	peer, reader := attachTestClient(t, bridge, acpWireMessage{LastAck: bridge.snapshot().NextSequence})
	if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" {
		t.Fatalf("first frame = %s", hello.Type)
	}
	frame := readTestAcpFrame(t, reader, peer)
	if frame.Type != "output" || frame.Sequence != 0 ||
		!strings.Contains(string(frame.Data), `"sessionId":"worker","capabilities":{"cancel":{}},"state":{"state":"unknown"}`) {
		t.Fatalf("snapshot = %s %s", frame.Type, frame.Data)
	}
	// The retained association itself is unchanged.
	if got := subagentAssociation(t, bridge, "worker"); !strings.Contains(got, `"state":{"state":"running"}`) {
		t.Fatalf("association = %s", got)
	}
}
