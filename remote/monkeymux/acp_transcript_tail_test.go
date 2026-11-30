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

func TestAcpTranscriptTailKeepsTheLatestSessionState(t *testing.T) {
	bridge := newTestAcpBridge()
	state := func(kind, value string) string {
		return fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":%q,"content":{"type":"text","text":%q}}}}`,
			kind,
			value,
		)
	}
	publishTranscriptTest(t, bridge, state("available_commands_update", "commands"))
	publishTranscriptTest(t, bridge, state("current_mode_update", "ask"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "old copy"))
	// A load that replays the conversation supersedes the transcript before
	// it, but not the session state, which it need not resend.
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "replayed"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"result":{}}`)
	publishTranscriptTest(t, bridge, state("current_mode_update", "code"))
	publishTranscriptTest(t, bridge, state("plan", "steps"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"available_commands_update", "commands"},
		transcriptTestUpdate{"agent_message_chunk", "replayed"},
		transcriptTestUpdate{"current_mode_update", "code"},
		transcriptTestUpdate{"plan", "steps"},
	)
}

func TestAcpTranscriptTailClientSkipsDirectReplay(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"question"}]}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "answer"))
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "adaptive",
		Capabilities: []string{"transcript_tail"},
	})
	if hello := readTestAcpFrame(t, reader, peer); hello.ReplayMode != "pending" {
		t.Fatalf("replay mode = %q, want pending for a small replay too", hello.ReplayMode)
	}
}

func childAnnouncement(parent, child string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"subagent_update","sessionId":%q}}}`,
		parent,
		child,
	)
}

func sessionChunk(session, text string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%q}}}}`,
		session,
		text,
	)
}

func transcriptTexts(bridge *acpBridge) []string {
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	var texts []string
	for _, frame := range bridge.appendTranscriptTailLocked(nil) {
		var notification struct {
			Params struct {
				SessionID string `json:"sessionId"`
				Update    struct {
					Content struct {
						Text string `json:"text"`
					} `json:"content"`
				} `json:"update"`
			} `json:"params"`
		}
		_ = json.Unmarshal(frame.Data, &notification)
		texts = append(texts, notification.Params.SessionID+":"+notification.Params.Update.Content.Text)
	}
	return texts
}

func TestAcpTranscriptLoadKeepsOtherSessionsHistory(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, sessionChunk("fork", "fork history"))
	publishTranscriptTest(t, bridge, sessionChunk("root", "root old copy"))
	publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
	publishTranscriptTest(t, bridge, sessionChunk("child", "child old copy"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, sessionChunk("root", "root replayed"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"result":{}}`)
	got := fmt.Sprint(transcriptTexts(bridge))
	if want := fmt.Sprint([]string{"fork:fork history", "root:root replayed"}); got != want {
		t.Fatalf("transcript = %s, want %s", got, want)
	}
}

func TestAcpTranscriptOverlappingLoadsOnlyCountTheirOwnReplay(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, sessionChunk("a", "a history"))
	publishTranscriptTest(t, bridge, sessionChunk("b", "b history"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"a"}}`)
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":2,"method":"session/load","params":{"sessionId":"b"}}`)
	publishTranscriptTest(t, bridge, sessionChunk("a", "a replayed"))
	// b's load replays nothing, so its earlier history is the only copy.
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{}}`)
	got := fmt.Sprint(transcriptTexts(bridge))
	if want := fmt.Sprint([]string{"b:b history", "a:a replayed"}); got != want {
		t.Fatalf("transcript = %s, want %s", got, want)
	}
}

func TestAcpTranscriptSteerEchoKeepsOtherPrompts(t *testing.T) {
	bridge := newTestAcpBridge()
	prompt := func(id int, text string) {
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":%d,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":%q}]}}`,
			id,
			text,
		))
	}
	prompt(1, "original")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "working"))
	prompt(2, "steer")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", " more"))
	// The provider echoes only the steer, after more of the first turn.
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "steer"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)
	prompt(3, "follow-up")
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "original"},
		transcriptTestUpdate{"agent_message_chunk", "working"},
		transcriptTestUpdate{"agent_message_chunk", " more"},
		transcriptTestUpdate{"user_message_chunk", "steer"},
		transcriptTestUpdate{"user_message_chunk", "follow-up"},
	)
}

func TestAcpTranscriptLargePromptKeepsEarlierPrompts(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"first"}]}}`)
	image := fmt.Sprintf(`{"type":"image","mimeType":"image/png","data":%q}`, strings.Repeat("A", 900*1024))
	trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
		`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"look"},%s,%s,%s,%s,%s]}}`,
		image, image, image, image, image,
	))
	got := readTranscriptTail(t, bridge)
	if len(got) != 3 || got[0].text != "first" || got[1].text != "look" || got[2].text != "" {
		t.Fatalf("transcript = %v, want first, look and one image", got)
	}
}

func TestAcpTranscriptOutlivesRawReplayEviction(t *testing.T) {
	bridge := newTestAcpBridge()
	// Identical metadata on every delta fills the raw replay quickly, as a
	// provider's per-delta envelope does; merging keeps one copy of it.
	const deltas = 25_000
	delta := fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"agent_message_chunk","_meta":{"padding":%q},"content":{"type":"text","text":"12345"}}}}`,
		strings.Repeat("p", 2048),
	)
	for range deltas {
		publishTranscriptTest(t, bridge, delta)
	}
	if bridge.replay[0].message.Sequence == 1 {
		t.Fatal("the raw replay kept every delta; the test needs more")
	}
	text := 0
	for _, update := range readTranscriptTail(t, bridge) {
		text += len(update.text)
	}
	if text != deltas*5 {
		t.Fatalf("transcript kept %d of %d text bytes", text, deltas*5)
	}
}
