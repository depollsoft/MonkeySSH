package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func transcriptTestChunk(kind, text string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":%q,"content":{"type":"text","text":%q}}}}`,
		kind,
		text,
	)
}

func publishTranscriptTest(t *testing.T, bridge *acpBridge, raw string) {
	t.Helper()
	if !bridge.publish("output", json.RawMessage(raw), "", nil) {
		t.Fatal("publish failed")
	}
}

func trackTranscriptTestRequest(t *testing.T, bridge *acpBridge, raw string) {
	t.Helper()
	if _, ok := bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(raw))); !ok {
		t.Fatal("request was not tracked")
	}
}

type transcriptTestUpdate struct {
	kind string
	text string
}

// readTranscriptTail attaches as a fresh view and returns the transcript it
// receives before replay_end.
func readTranscriptTail(t *testing.T, bridge *acpBridge) []transcriptTestUpdate {
	t.Helper()
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		Capabilities: []string{"transcript_tail"},
	})
	if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" || hello.ReplayMode != "pending" {
		t.Fatalf("hello = %s/%s", hello.Type, hello.ReplayMode)
	}
	var updates []transcriptTestUpdate
	for {
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type == "replay_end" {
			return updates
		}
		if frame.Type != "pending" || frame.Sequence != 0 {
			t.Fatalf("unexpected frame %s/%d", frame.Type, frame.Sequence)
		}
		var notification struct {
			Method string `json:"method"`
			Params struct {
				SessionID string `json:"sessionId"`
				Update    struct {
					Kind    string `json:"sessionUpdate"`
					Content struct {
						Text string `json:"text"`
					} `json:"content"`
				} `json:"update"`
			} `json:"params"`
		}
		if err := json.Unmarshal(frame.Data, &notification); err != nil {
			t.Fatal(err)
		}
		if notification.Method != "session/update" || notification.Params.SessionID != "root" {
			t.Fatalf("unexpected transcript frame %s", frame.Data)
		}
		updates = append(updates, transcriptTestUpdate{
			kind: notification.Params.Update.Kind,
			text: notification.Params.Update.Content.Text,
		})
	}
}

func assertTranscriptTail(t *testing.T, got []transcriptTestUpdate, want ...transcriptTestUpdate) {
	t.Helper()
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("transcript = %v, want %v", got, want)
	}
}

func TestAcpTranscriptTailKeepsHistoryBeyondTheAdaptiveBudget(t *testing.T) {
	bridge := newTestAcpBridge()
	early := strings.Repeat("e", acpAdaptiveReplayMaxBytes)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", early))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":42,"result":{}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "latest"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"agent_message_chunk", early},
		transcriptTestUpdate{"agent_message_chunk", "latest"},
	)
}

func TestAcpTranscriptTailStartsAtTheLastHistoryLoad(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "first copy"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "question"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "replayed"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"result":{}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "live"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "question"},
		transcriptTestUpdate{"agent_message_chunk", "replayed"},
		transcriptTestUpdate{"agent_message_chunk", "live"},
	)
}

func TestAcpTranscriptTailKeepsHistoryAfterALoadThatReplayedNothing(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"/repo"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "kept"))
	for id, response := range []string{
		`{"jsonrpc":"2.0","id":2,"result":{}}`,
		`{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"Session root is already loaded"}}`,
	} {
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":%d,"method":"session/load","params":{"sessionId":"root"}}`,
			id+2,
		))
		publishTranscriptTest(t, bridge, response)
	}
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"agent_message_chunk", "kept"},
	)
}

func TestAcpTranscriptTailDropsAnEarlierConversation(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"/repo"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "old chat"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/repo"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "new chat"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"agent_message_chunk", "new chat"},
	)
}

func TestAcpTranscriptTailRestoresPromptsTheProviderDoesNotEcho(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"question"}]}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "answer"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":7,"result":{"stopReason":"end_turn"}}`)
	// A prompt that never reached the provider is not part of the transcript.
	failedID, _ := bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(
		`{"jsonrpc":"2.0","id":8,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"unsent"}]}}`,
	)))
	bridge.untrackClientRequest(failedID)
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":9,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"follow-up"}]}}`)
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "question"},
		transcriptTestUpdate{"agent_message_chunk", "answer"},
		transcriptTestUpdate{"user_message_chunk", "follow-up"},
	)
}

func TestAcpTranscriptTailOmitsPromptsTheProviderEchoes(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"question"}]}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "question"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "answer"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "question"},
		transcriptTestUpdate{"agent_message_chunk", "answer"},
	)
}

func TestAcpTranscriptTailMergesAdjacentTextDeltas(t *testing.T) {
	bridge := newTestAcpBridge()
	for _, text := range []string{"Hel", "lo", " world"} {
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", text))
	}
	// A turn boundary between two answers keeps them apart.
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":7,"result":{"stopReason":"end_turn"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "Next"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_thought_chunk", "thinking"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_thought_chunk", " more"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"agent_message_chunk", "Hello world"},
		transcriptTestUpdate{"agent_message_chunk", "Next"},
		transcriptTestUpdate{"agent_thought_chunk", "thinking more"},
	)
}

func TestAcpTranscriptTailKeepsChunksWithDifferentMessages(t *testing.T) {
	bridge := newTestAcpBridge()
	withID := func(id, text string) string {
		return fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"agent_message_chunk","messageId":%q,"content":{"type":"text","text":%q}}}}`,
			id,
			text,
		)
	}
	publishTranscriptTest(t, bridge, withID("a", "one"))
	publishTranscriptTest(t, bridge, withID("a", " two"))
	publishTranscriptTest(t, bridge, withID("b", "three"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"agent_message_chunk", "one two"},
		transcriptTestUpdate{"agent_message_chunk", "three"},
	)
}

func TestAcpTranscriptTailKeepsTheNewestWithinItsBudget(t *testing.T) {
	bridge := newTestAcpBridge()
	const chunks = 9
	for index := range chunks {
		publishTranscriptTest(t, bridge, transcriptTestChunk(
			"agent_message_chunk",
			fmt.Sprintf("%d%s", index, strings.Repeat("x", 1024*1024)),
		))
		publishTranscriptTest(t, bridge, fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"result":{}}`, index))
	}
	got := readTranscriptTail(t, bridge)
	want := acpTranscriptTailMaxBytes / (1024*1024 + 1024)
	if len(got) != want || got[len(got)-1].text[0] != '0'+chunks-1 || got[0].text[0] != byte('0'+chunks-want) {
		t.Fatalf("kept %d chunks, want the newest %d", len(got), want)
	}
}
