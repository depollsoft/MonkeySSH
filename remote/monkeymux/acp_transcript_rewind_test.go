package main

import (
	"encoding/json"
	"fmt"
	"testing"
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
