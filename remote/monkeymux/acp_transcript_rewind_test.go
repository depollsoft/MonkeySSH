package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func rewindTestMessage(kind, id, text string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":%q,"messageId":%q,"content":{"type":"text","text":%q}}}}`,
		kind, id, text,
	)
}

func rewindTestCursor(id, anchor string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"cursor_update","cursorId":%q,"anchor":%s,"capabilities":{"rewind":{}}}}}`,
		id, anchor,
	)
}

func rewindTestRewound(id string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"session_rewound","cursorId":%q}}}`,
		id,
	)
}

func TestAcpTranscriptRewindsToBeforeAMessage(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.mu.Lock()
	bridge.initializeResult = json.RawMessage(`{"protocolVersion":2}`)
	bridge.mu.Unlock()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "first")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"messageId":"u1"}}`)
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
	transcriptTestPrompt(t, bridge, "session/prompt", 2, "second")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"messageId":"u2"}}`)
	publishTranscriptTest(t, bridge, rewindTestCursor("c2", `{"type":"user_message","messageId":"u2","position":"before"}`))
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a2", "two"))

	publishTranscriptTest(t, bridge, rewindTestRewound("c2"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "first"},
		transcriptTestUpdate{"agent_message_chunk", "one"},
	)

	// The edited message starts a new entry after what is left.
	transcriptTestPrompt(t, bridge, "session/prompt", 3, "second, edited")
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a3", "three"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "first"},
		transcriptTestUpdate{"agent_message_chunk", "one"},
		transcriptTestUpdate{"user_message_chunk", "second, edited"},
		transcriptTestUpdate{"agent_message_chunk", "three"},
	)
}

func TestAcpTranscriptRewindsToAfterAnEntity(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "first")
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Read"}}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed"}}}`)
	// ACP v1 names no ID for a live prompt, so its cursor follows what came
	// before it.
	transcriptTestPrompt(t, bridge, "session/prompt", 2, "second")
	publishTranscriptTest(t, bridge, rewindTestCursor("c2", `{"type":"tool_call","toolCallId":"t1","position":"after"}`))
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a2", "two"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"usage_update","used":1,"size":2}}}`)

	publishTranscriptTest(t, bridge, rewindTestRewound("c2"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "first"},
		transcriptTestUpdate{"agent_message_chunk", "one"},
		transcriptTestUpdate{"tool_call", ""},
		transcriptTestUpdate{"tool_call_update", ""},
		transcriptTestUpdate{"usage_update", ""},
	)
}

func TestAcpTranscriptRewindToAnUnknownPlaceKeepsNoRemovedMessages(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","messageId":"o1","content":{"type":"text","text":"other"}}}}`)
	publishTranscriptTest(t, bridge, rewindTestCursor("c1", `{"type":"user_message","messageId":"trimmed","position":"before"}`))
	publishTranscriptTest(t, bridge, rewindTestRewound("c1"))

	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if got := len(bridge.transcript.entries); got != 1 || bridge.transcript.entries[0].sessionID != "other" {
		t.Fatalf("entries = %d, want only the other session's", got)
	}
	if want := bridge.transcript.entries[0].bytes; bridge.transcript.bytes != want {
		t.Fatalf("bytes = %d, want %d", bridge.transcript.bytes, want)
	}
}

func TestAcpTranscriptBoundsCursors(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	for i := range acpTranscriptCursorsMax + 5 {
		raw := rewindTestCursor(fmt.Sprint("c", i), `{"type":"agent_message","messageId":"a1","position":"after"}`)
		bridge.recordTranscriptCursorLocked("root", json.RawMessage(raw))
		// A repeat of the same cursor takes no more room.
		bridge.recordTranscriptCursorLocked("root", json.RawMessage(raw))
	}
	if got := len(bridge.transcript.cursors); got != acpTranscriptCursorsMax {
		t.Fatalf("cursors = %d, want %d", got, acpTranscriptCursorsMax)
	}
	if first := bridge.transcript.cursors[0].cursorID; first != "c5" {
		t.Fatalf("oldest cursor = %s, want c5", first)
	}
}

// A tool that started before the cursor keeps the updates that arrived after
// it, and they do not move the cut past the messages being removed.
func TestAcpTranscriptRewindKeepsLateUpdatesOfWhatStays(t *testing.T) {
	const tool = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Read"}}}`
	const toolDone = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed"}}}`
	for name, anchor := range map[string]string{
		"after the tool":     `{"type":"tool_call","toolCallId":"t1","position":"after"}`,
		"before the message": `{"type":"user_message","messageId":"u2","position":"before"}`,
	} {
		t.Run(name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			for _, frame := range []string{
				tool,
				rewindTestMessage("user_message", "u2", "second"),
				rewindTestMessage("agent_message_chunk", "a2", "two"),
				toolDone,
				rewindTestCursor("c2", anchor),
				rewindTestRewound("c2"),
			} {
				publishTranscriptTest(t, bridge, frame)
			}
			assertTranscriptTail(t, readTranscriptTail(t, bridge),
				transcriptTestUpdate{"tool_call", ""},
				transcriptTestUpdate{"tool_call_update", ""},
			)
		})
	}
}

func rewindTestChildren(bridge *acpBridge) string {
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	var children []string
	for index, child := range bridge.childAssociations {
		if bridge.childIndex[child.Update.Child] != index {
			return "childIndex is out of step"
		}
		children = append(children, child.Update.Child)
	}
	for _, entry := range bridge.transcript.entries {
		children = append(children, entry.sessionID+":"+entry.kind)
	}
	return strings.Join(children, " ")
}

func TestAcpTranscriptRewindForgetsTheSubagentsItRemoves(t *testing.T) {
	bridge := newTestAcpBridge()
	child := func(parent, id string) {
		t.Helper()
		publishTranscriptTest(t, bridge, string(subagentUpdate(parent, id, `{"state":"running"}`)))
		publishTranscriptTest(t, bridge, transcriptTestSessionUpdate(id, "agent_message_chunk", id+"-1", id))
	}
	publishTranscriptTest(t, bridge, rewindTestMessage("user_message", "u1", "first"))
	child("root", "kept")
	publishTranscriptTest(t, bridge, rewindTestMessage("user_message", "u2", "second"))
	publishTranscriptTest(t, bridge, rewindTestCursor("c2", `{"type":"user_message","messageId":"u2","position":"before"}`))
	child("root", "gone")
	child("gone", "nested")
	if got := bridge.snapshot().ActiveChildren; got != 3 {
		t.Fatalf("active subagents = %d, want 3", got)
	}

	publishTranscriptTest(t, bridge, rewindTestRewound("c2"))
	const want = "kept root:user_message kept:agent_message_chunk"
	if got := rewindTestChildren(bridge); got != want {
		t.Fatalf("after the rewind = %s, want %s", got, want)
	}
	if got := bridge.snapshot().ActiveChildren; got != 1 {
		t.Fatalf("active subagents = %d, want only the kept one", got)
	}
	bridge.mu.Lock()
	if bridge.provisionalChildren != 1 {
		t.Errorf("provisional children = %d, want 1", bridge.provisionalChildren)
	}
	bridge.mu.Unlock()

	// What a removed subagent still sends does not bring it back, and says
	// so to a device that joined since.
	sent := func(index int) string {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		return string(bridge.replay[index].message.Data)
	}
	late := len(bridge.replay)
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "gone", `{"state":"idle","stopReason":"cancelled"}`)))
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "kept", `{"state":"running"}`)))
	const mark = `"_meta":{"monkeyssh":{"removed":true}}`
	if got := sent(late); !strings.Contains(got, mark) || !strings.Contains(got, `"stopReason":"cancelled"`) {
		t.Fatalf("a removed subagent was announced as %s", got)
	}
	if got := sent(late + 1); strings.Contains(got, "removed") {
		t.Fatalf("a kept subagent was announced as %s", got)
	}
	publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("gone", "agent_message_chunk", "gone-2", "late"))
	child("nested", "later")
	if got := rewindTestChildren(bridge); got != want {
		t.Fatalf("after late updates = %s, want %s", got, want)
	}

	// A history load that still has it does.
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, rewindTestMessage("user_message", "u1", "first"))
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "gone", "")))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"result":{}}`)
	if got := rewindTestChildren(bridge); !strings.Contains(got, "gone") {
		t.Fatalf("after a load = %s, want the subagent back", got)
	}
}

// A removed subagent that still runs is no chat of its own: its state is not
// a turn to wait for or to tell the user about, and what it asks is asked in
// the chat it belonged to, under that chat's rules.
func TestAcpRewoundSubagentStillBelongsToItsChat(t *testing.T) {
	bridge := newTestAcpBridge()
	state := func(session, state string) string {
		return `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + session +
			`","update":{"sessionUpdate":"state_update","state":"` + state + `"}}}`
	}
	publishTranscriptTest(t, bridge, rewindTestMessage("user_message", "u1", "go"))
	publishTranscriptTest(t, bridge, rewindTestCursor("c1", `{"type":"user_message","messageId":"u1","position":"before"}`))
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "gone", `{"state":"running"}`)))
	publishTranscriptTest(t, bridge, string(subagentUpdate("gone", "below", `{"state":"running"}`)))
	publishTranscriptTest(t, bridge, rewindTestRewound("c1"))
	publishTranscriptTest(t, bridge, string(subagentUpdate("below", "later", `{"state":"running"}`)))

	bridge.mu.Lock()
	bridge.hostAutoApprove = true
	bridge.hostAutoApproveBySession = map[string]bool{"root": false}
	bridge.mu.Unlock()
	for _, child := range []string{"gone", "below", "later"} {
		publishTranscriptTest(t, bridge, state(child, "running"))
		if info := bridge.snapshot(); info.InFlightTurn != 0 {
			t.Fatalf("%s: turns in flight = %d, want none", child, info.InFlightTurn)
		}
		publishTranscriptTest(t, bridge, state(child, "idle"))
		if info := bridge.snapshot(); info.CompletedTurns != 0 {
			t.Fatalf("%s: completed turns = %d, want none", child, info.CompletedTurns)
		}

		publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"ask-`+child+`","method":"session/request_permission","params":{"sessionId":"`+child+
			`","toolCall":{"toolCallId":"t"},"options":[{"optionId":"y","name":"Allow","kind":"allow_once"}]}}`)
		info := bridge.snapshot()
		if info.PendingPermission == 0 || info.PermissionSessionRef != acpPushSessionIDRef("root") {
			t.Fatalf("%s: pending = %d for %q, want the root chat", child, info.PendingPermission, info.PermissionSessionRef)
		}
		bridge.mu.Lock()
		approves, inTree := bridge.hostAutoApproveForSessionLocked(child), bridge.sessionInTreeLocked(child, "root")
		bridge.mu.Unlock()
		if approves || !inTree {
			t.Fatalf("%s: approved for the user = %v, in the chat = %v", child, approves, inTree)
		}
	}
}

// However many subagents rewinds removed, the ones that still work stay gone.
func TestAcpTranscriptRewindRemembersRemovedSubagentsThatStillWork(t *testing.T) {
	bridge := newTestAcpBridge()
	remove := func(ids ...string) {
		t.Helper()
		publishTranscriptTest(t, bridge, rewindTestMessage("user_message", "u1", "go"))
		publishTranscriptTest(t, bridge, rewindTestCursor("c1", `{"type":"user_message","messageId":"u1","position":"before"}`))
		for _, id := range ids {
			publishTranscriptTest(t, bridge, string(subagentUpdate("root", id, `{"state":"running"}`)))
		}
		publishTranscriptTest(t, bridge, rewindTestRewound("c1"))
	}
	batch := make([]string, 200)
	remove("quiet", "busy")
	for round := 0; round*len(batch) <= acpRewoundChildrenMax; round++ {
		for i := range batch {
			batch[i] = fmt.Sprintf("child-%d-%d", round, i)
		}
		remove(batch...)
		publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("busy", "agent_message_chunk", "m1", "late"))
		publishTranscriptTest(t, bridge, string(subagentUpdate("root", "busy", `{"state":"running"}`)))
		if got := rewindTestChildren(bridge); got != "" {
			t.Fatalf("after round %d = %s, want nothing back", round, got)
		}
	}
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if got := len(bridge.rewoundChildren); got != acpRewoundChildrenMax {
		t.Fatalf("remembered = %d, want %d", got, acpRewoundChildrenMax)
	}
	if _, kept := bridge.rewoundChildren["quiet"]; kept {
		t.Fatal("the quietest subagent was not the one forgotten")
	}
}

// An agent can go on with a message ID after a later prompt. What follows the
// prompt is a new part, also once the agent's own copy of the prompt has
// taken the place of the one recorded when it was sent.
func TestAcpTranscriptRewindSplitsARecurringReplyAtAnEchoedPrompt(t *testing.T) {
	const (
		ack    = `{"jsonrpc":"2.0","id":2,"result":{"messageId":"u2"}}`
		echo   = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"user_message","messageId":"u2","content":[{"type":"text","text":"second"}]}}}`
		before = `{"type":"user_message","messageId":"u2","position":"before"}`
	)
	for name, frames := range map[string][]string{
		"acknowledged":                    {ack},
		"echoed":                          {echo},
		"echoed, then acknowledged":       {echo, ack},
		"acknowledged, then echoed twice": {ack, echo, echo},
	} {
		t.Run(name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			bridge.mu.Lock()
			bridge.initializeResult = json.RawMessage(`{"protocolVersion":2}`)
			bridge.mu.Unlock()
			publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
			transcriptTestPrompt(t, bridge, "session/prompt", 2, "second")
			for _, frame := range frames {
				publishTranscriptTest(t, bridge, frame)
			}
			publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "two"))
			publishTranscriptTest(t, bridge, rewindTestCursor("c2", before))
			publishTranscriptTest(t, bridge, rewindTestRewound("c2"))
			assertTranscriptTail(t, readTranscriptTail(t, bridge),
				transcriptTestUpdate{"agent_message_chunk", "one"},
			)
		})
	}
}

// A load that fails brings nothing back, also not a removed subagent whose
// announcement it had replayed.
func TestAcpTranscriptFailedLoadLeavesRemovedSubagentsGone(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, rewindTestMessage("user_message", "u1", "first"))
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "kept", "")))
	publishTranscriptTest(t, bridge, rewindTestMessage("user_message", "u2", "second"))
	publishTranscriptTest(t, bridge, rewindTestCursor("c2", `{"type":"user_message","messageId":"u2","position":"before"}`))
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "gone", `{"state":"running"}`)))
	publishTranscriptTest(t, bridge, rewindTestRewound("c2"))

	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "kept", "")))
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "gone", "")))
	publishTranscriptTest(t, bridge, string(subagentUpdate("gone", "below", "")))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"error":{"code":-32603,"message":"no"}}`)

	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "gone", `{"state":"running"}`)))
	publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("gone", "agent_message_chunk", "m1", "late"))
	publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("below", "agent_message_chunk", "m2", "late"))
	if got, want := rewindTestChildren(bridge), "kept root:user_message"; got != want {
		t.Fatalf("after the failed load = %s, want %s", got, want)
	}
}

// A load replays a subagent's announcement later than it first arrived, so
// the subagent takes its place in the history the load brought.
func TestAcpTranscriptRewindPlacesSubagentsWhereALoadPutThem(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, string(subagentUpdate("root", "child", "")))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	for _, frame := range []string{
		rewindTestMessage("user_message", "u1", "first"),
		rewindTestCursor("c1", `{"type":"user_message","messageId":"u1","position":"after"}`),
		rewindTestMessage("agent_message_chunk", "a1", "one"),
		string(subagentUpdate("root", "child", "")),
		`{"jsonrpc":"2.0","id":5,"result":{}}`,
		rewindTestRewound("c1"),
	} {
		publishTranscriptTest(t, bridge, frame)
	}
	if got := rewindTestChildren(bridge); got != "root:user_message" {
		t.Fatalf("after the rewind = %s, want no subagent", got)
	}
}

const (
	testRewindInput = `{"jsonrpc":"2.0","id":"rewind-1","method":"session/rewind","params":{"sessionId":"s","cursorId":"c1"}}`
	testPadSteer    = `{"jsonrpc":"2.0","id":"steer-pad","method":"_session/steering","params":{"sessionId":"s","prompt":[{"type":"text","text":"and the pad"}]}}`
)

// While one device's rewind is under way, another device's prompt would be
// shown to everyone and then removed with the messages being rewound.
func TestAcpRewindKeepsPromptsOfOtherDevicesOut(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	refused := func(id string) {
		t.Helper()
		message := readTestAcpFrame(t, iphoneReader, iphone)
		if text := string(message.Data); !strings.Contains(text, id) || !strings.Contains(text, `"code":-32603`) {
			t.Fatalf("answer = %#v (data %s), want %s refused", message, text, id)
		}
		// The other device hears nothing of it.
		if message := readTestAcpFrame(t, ipadReader, ipad); !message.Passive || len(message.Data) != 0 {
			t.Fatalf("iPad got %s", message.Data)
		}
	}
	sendTestClientInput(t, ipad, testRewindInput)
	if line := nextProviderLine(t, lines); line != testRewindInput {
		t.Fatalf("provider input = %s, want the rewind", line)
	}
	sendTestClientInput(t, iphone, testPhonePrompt)
	refused(`"prompt-phone"`)
	sendTestClientInput(t, iphone, testPadSteer)
	refused(`"steer-pad"`)
	sendTestClientInput(t, iphone, strings.Replace(testRewindInput, "rewind-1", "rewind-2", 1))
	refused(`"rewind-2"`)
	expectNoProviderLine(t, lines)
	bridge.mu.Lock()
	busy, held := bridge.hostSessionBusyLocked("s"), bridge.queueSessionBusyLocked("s")
	bridge.mu.Unlock()
	if !busy || !held {
		t.Fatalf("host busy = %v, queue busy = %v, want both to wait", busy, held)
	}

	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"rewind-1","result":{}}`)
	sendTestClientInput(t, iphone, testPhonePrompt)
	if line := nextProviderLine(t, lines); line != testPhonePrompt {
		t.Fatalf("provider input = %s, want the prompt", line)
	}

	// Now the prompt keeps a rewind out.
	sendTestClientInput(t, ipad, testRewindInput)
	expectNoProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"prompt-phone","result":{"stopReason":"end_turn"}}`)
	sendTestClientInput(t, ipad, testRewindInput)
	if line := nextProviderLine(t, lines); line != testRewindInput {
		t.Fatalf("provider input = %s, want the rewind", line)
	}

	// So does a steer the agent has not answered, turn or no turn.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"rewind-1","result":{}}`)
	sendTestClientInput(t, iphone, testPadSteer)
	if line := nextProviderLine(t, lines); line != testPadSteer {
		t.Fatalf("provider input = %s, want the steer", line)
	}
	sendTestClientInput(t, ipad, testRewindInput)
	expectNoProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"steer-pad","result":{}}`)
	sendTestClientInput(t, ipad, testRewindInput)
	if line := nextProviderLine(t, lines); line != testRewindInput {
		t.Fatalf("provider input = %s, want the rewind", line)
	}

	// An agent that never answers does not lock the chat.
	clock.Advance(acpRewindMaxWait)
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if bridge.rewindInFlightLocked("s") {
		t.Fatal("an unanswered rewind still keeps prompts out")
	}
}

// What a load replays goes to the device that asked, so a rewind at the same
// time would pass the others by.
func TestAcpRewindAndLoadOfOneChatTakeTurns(t *testing.T) {
	t.Parallel()
	for name, load := range map[string]string{
		"load":   `{"jsonrpc":"2.0","id":"load-1","method":"session/load","params":{"sessionId":"s","cwd":"/tmp"}}`,
		"resume": `{"jsonrpc":"2.0","id":"load-1","method":"session/resume","params":{"sessionId":"s","cwd":"/tmp","replayFrom":{"type":"start"}}}`,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bridge, lines := newCancelTestBridge(t)
			ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
			iphone, _, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

			// The phone opens the chat while the tablet rewinds it: it waits.
			sendTestClientInput(t, ipad, testRewindInput)
			if line := nextProviderLine(t, lines); line != testRewindInput {
				t.Fatalf("provider input = %s, want the rewind", line)
			}
			sendTestClientInput(t, iphone, load)
			expectNoProviderLine(t, lines)
			publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"rewind-1","result":{}}`)
			if message := readTestAcpFrame(t, ipadReader, ipad); !strings.Contains(string(message.Data), `"rewind-1"`) {
				t.Fatalf("iPad got %s, want its rewind answered", message.Data)
			}
			if line := nextProviderLine(t, lines); !strings.Contains(line, `"load-1"`) {
				t.Fatalf("provider input = %s, want the load", line)
			}

			// While it loads, a rewind is refused.
			sendTestClientInput(t, ipad, testRewindInput)
			expectNoProviderLine(t, lines)
			if message := readTestAcpFrame(t, ipadReader, ipad); !strings.Contains(string(message.Data), "loading") {
				t.Fatalf("iPad got %s, want the rewind refused", message.Data)
			}
			publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-1","result":{}}`)
			sendTestClientInput(t, ipad, testRewindInput)
			if line := nextProviderLine(t, lines); line != testRewindInput {
				t.Fatalf("provider input = %s, want the rewind", line)
			}
		})
	}
}

// A rewind the agent never answers holds the queue for a while, not for good.
func TestAcpRewindWithoutAnAnswerLetsTheQueueGoOn(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad := attachQueueClient(t, bridge, "iPad", testTokenIPad, "s")
	ipad.expectQueue("s", "")
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")

	sendTestClientInput(t, ipad.conn, testRewindInput)
	nextProviderLine(t, lines)
	if reason := iphone.add("s", "q1", "run the tests"); reason != "" {
		t.Fatalf("add refused: %s", reason)
	}
	expectNoProviderLine(t, lines)

	clock.Advance(acpRewindMaxWait)
	requestID := nextQueuedSend(t, lines, "s", "run the tests")
	endTestTurn(t, bridge, requestID)
	if info := bridge.snapshot(); info.InFlightTurn != 0 {
		t.Fatalf("in flight = %d, want the rewind forgotten", info.InFlightTurn)
	}
}

func TestAcpRewindOfOneSessionLeavesOthersAlone(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, testRewindInput)
	if err := bridge.admitPrompt(parseAcpEnvelope(json.RawMessage(testPhonePrompt))); err == nil {
		t.Fatal("prompt of the rewinding session was admitted")
	}
	other := strings.Replace(testPhonePrompt, `"sessionId":"s"`, `"sessionId":"other"`, 1)
	if err := bridge.admitPrompt(parseAcpEnvelope(json.RawMessage(other))); err != nil {
		t.Fatal(err)
	}
	// The provider did not take the rewind.
	bridge.untrackClientRequest(`"rewind-1"`)
	if err := bridge.admitPrompt(parseAcpEnvelope(json.RawMessage(testPhonePrompt))); err != nil {
		t.Fatal(err)
	}
}

// A task handed off by a call that a rewind removed is stopped, and neither
// its progress nor its result shows up again.
func TestHandoffTaskOfARewoundCallIsForgotten(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	publish := func(update string) {
		rig.parent.publish("output", json.RawMessage(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent-1","update":`+update+`}}`), "", nil)
	}
	publish(`{"sessionUpdate":"user_message","messageId":"u1","content":[]}`)
	publish(`{"sessionUpdate":"cursor_update","cursorId":"c1","anchor":{"type":"user_message","messageId":"u1","position":"before"}}`)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"Review calc.py"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	shown := rig.shown("t1")
	_ = rig.frame(func(data string) bool { return strings.Contains(data, shown) })

	publish(`{"sessionUpdate":"session_rewound","cursorId":"c1"}`)
	select {
	case <-child.cancels:
	case <-time.After(5 * time.Second):
		t.Fatal("the task was not stopped")
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		rig.parent.mu.Lock()
		busy := rig.parent.handoffBusy["parent-1"]
		rig.parent.mu.Unlock()
		if !busy {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the chat still counts the task as running")
		}
		time.Sleep(time.Millisecond)
	}
	rig.noWake(200 * time.Millisecond)
	if text, _ := rig.call("list_agents", `{}`); strings.Contains(text, "t1") {
		t.Fatalf("list_agents = %q", text)
	}
	if got := rewindTestChildren(rig.parent); strings.Contains(got, shown) {
		t.Fatalf("subagents = %s", got)
	}
}

// A request of a removed task that waited to be shown while the chat loaded
// does not stay open once it is.
func TestHandoffRequestShownAfterItsTaskWasForgottenIsWithdrawn(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"Review calc.py"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	shown := rig.shown("t1")
	state := rig.parent.ensureHandoffState()
	state.mu.Lock()
	task := state.tasks[0]
	state.mu.Unlock()

	rig.parent.mu.Lock()
	rig.parent.loadingSessions = map[string]string{"load-1": "parent-1"}
	rig.parent.mu.Unlock()
	// This waits for the load.
	go child.publish(`{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"child-1","toolCall":{"toolCallId":"tc-1","title":"Run"},"options":[{"optionId":"allow","kind":"allow_once","name":"Allow"}]}}`)
	deadline := time.Now().Add(5 * time.Second)
	for {
		state.mu.Lock()
		waiting := len(task.relayed)
		state.mu.Unlock()
		if waiting == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the request was not taken")
		}
		time.Sleep(time.Millisecond)
	}
	state.forgetRewound(rig.parent, map[string]bool{shown: true})
	select {
	case <-child.answers:
	case <-child.bridge.done:
		// It is ended as well, which can come before it reads the answer.
	case <-time.After(5 * time.Second):
		t.Fatal("the agent still waits for an answer")
	}
	rig.parent.mu.Lock()
	delete(rig.parent.loadingSessions, "load-1")
	rig.parent.mu.Unlock()

	_ = rig.frame(func(data string) bool { return strings.Contains(data, acpPermissionRequestMethod) })
	_ = rig.frame(func(data string) bool {
		return strings.Contains(data, acpCancelRequestMethod) && strings.Contains(data, acpHostRelayIDPrefix)
	})
	rig.parent.mu.Lock()
	routes, pending := len(rig.parent.hostRoutes), len(rig.parent.pendingRequests)
	rig.parent.mu.Unlock()
	if routes != 0 || pending != 0 {
		t.Fatalf("routes = %d, pending = %d, want none", routes, pending)
	}
}
