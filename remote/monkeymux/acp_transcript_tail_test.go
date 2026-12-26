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
	var want []transcriptTestUpdate
	for index := range 3 {
		early := strings.Repeat(fmt.Sprint(index), acpAdaptiveReplayMaxBytes/2)
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", early))
		publishTranscriptTest(t, bridge, fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"result":{}}`, index))
		want = append(want, transcriptTestUpdate{"agent_message_chunk", early})
	}
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "latest"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		append(want, transcriptTestUpdate{"agent_message_chunk", "latest"})...,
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
	const chunks = 20
	const size = 512 * 1024
	for index := range chunks {
		publishTranscriptTest(t, bridge, transcriptTestChunk(
			"agent_message_chunk",
			fmt.Sprintf("%c%s", 'a'+index, strings.Repeat("x", size)),
		))
		publishTranscriptTest(t, bridge, fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"result":{}}`, index))
	}
	got := readTranscriptTail(t, bridge)
	want := acpTranscriptTailMaxBytes / (size + 1024)
	// Room is made for more than one message at a time.
	want -= acpSpillStepBytes / size
	if len(got) != want || got[len(got)-1].text[0] != 'a'+chunks-1 || got[0].text[0] != byte('a'+chunks-want) {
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
	for _, frame := range bridge.appendTranscriptTailLocked(nil, acpWholeTail) {
		var notification struct {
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
		_ = json.Unmarshal(frame.Data, &notification)
		if notification.Params.Update.Kind == "subagent_update" {
			continue
		}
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
	transcriptTestPrompt(t, bridge, "_session/steering", 2, "steer")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", " more"))
	// The provider echoes only the steer, after more of the first turn.
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "steer"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)
	prompt(3, "follow-up")
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "original"},
		transcriptTestUpdate{"agent_message_chunk", "working"},
		transcriptTestUpdate{"user_message_chunk", "steer"},
		transcriptTestUpdate{"agent_message_chunk", " more"},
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
	const deltas = 1000
	delta := fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"agent_message_chunk","_meta":{"padding":%q},"content":{"type":"text","text":"12345"}}}}`,
		strings.Repeat("p", 2048),
	)
	for index := range deltas {
		publishTranscriptTest(t, bridge, delta)
		if index == deltas/2 {
			// Count the first half as large enough to fill the raw replay.
			bridge.mu.Lock()
			if least := (index + 1) * len(delta); bridge.replayBytes < least {
				bridge.mu.Unlock()
				t.Fatalf("replay counts %d bytes for %d deltas, want at least %d", bridge.replayBytes, index+1, least)
			}
			bridge.replay[index].bytes += acpReplayMaxBytes
			bridge.replayBytes += acpReplayMaxBytes
			bridge.mu.Unlock()
		}
	}
	if bridge.replay[0].message.Sequence <= deltas/2 {
		t.Fatal("the raw replay kept the first half of the deltas")
	}
	text := 0
	for _, update := range readTranscriptTail(t, bridge) {
		text += len(update.text)
	}
	if text != deltas*5 {
		t.Fatalf("transcript kept %d of %d text bytes", text, deltas*5)
	}
}

func TestAcpTranscriptFailedLoadDiscardsItsPartialReplay(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "kept"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "partial"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"error":{"code":-32603,"message":"failed"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "live"))
	got := fmt.Sprint(transcriptTexts(bridge))
	if want := fmt.Sprint([]string{"root:kept", "root:live"}); got != want {
		t.Fatalf("transcript = %s, want %s", got, want)
	}
}

func TestAcpTranscriptSkipsOversizedEntries(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "kept"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	// A load whose only replay is too large to keep must not clear history.
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", strings.Repeat("x", acpTranscriptEntryMaxBytes)))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"result":{}}`)
	got := fmt.Sprint(transcriptTexts(bridge))
	if want := fmt.Sprint([]string{"root:kept"}); got != want {
		t.Fatalf("transcript = %s, want %s", got, want)
	}
}

func TestAcpTranscriptPlanOnlyLoadKeepsHistory(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "kept"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("plan", "steps"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("current_mode_update", "code"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"result":{}}`)
	got := fmt.Sprint(transcriptTexts(bridge))
	if want := fmt.Sprint([]string{"root:kept", "root:steps", "root:code"}); got != want {
		t.Fatalf("transcript = %s, want %s", got, want)
	}
}

func TestAcpTranscriptCountsEncodedBytes(t *testing.T) {
	bridge := newTestAcpBridge()
	for range 200 {
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "\"\\n<>"))
	}
	bridge.mu.Lock()
	counted := bridge.transcript.bytes
	bridge.mu.Unlock()
	sent := 0
	for _, frame := range func() []acpWireMessage {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		return bridge.appendTranscriptTailLocked(nil, acpWholeTail)
	}() {
		sent += len(frame.Data) + acpReplayEventOverheadBytes
	}
	if counted < sent {
		t.Fatalf("counted %d bytes but sends %d", counted, sent)
	}
}

func TestAcpTranscriptRecordsInjectedSteersOnly(t *testing.T) {
	bridge := newTestAcpBridge()
	steer := func(id int, text string) {
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":%d,"method":"_session/steering","params":{"sessionId":"root","prompt":[{"type":"text","text":%q}]}}`,
			id,
			text,
		))
	}
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"original"}]}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "working"))
	steer(2, "declined")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"promptRequired"}}`)
	steer(3, "steer")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":3,"result":{"outcome":"injected"}}`)
	// The provider echoes the steer; the original prompt stays.
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "steer"))
	got := fmt.Sprint(transcriptTexts(bridge))
	if want := fmt.Sprint([]string{"root:original", "root:working", "root:steer"}); got != want {
		t.Fatalf("transcript = %s, want %s", got, want)
	}
}

func TestAcpTranscriptFailedLoadNearBudgetKeepsHistory(t *testing.T) {
	bridge := newTestAcpBridge()
	const size = 768 * 1024
	original := acpTranscriptTailMaxBytes / (size + 1024)
	for index := range original {
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", fmt.Sprintf("%c%s", 'a'+index, strings.Repeat("x", size))))
		publishTranscriptTest(t, bridge, fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"result":{}}`, 100+index))
	}
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	for range 3 {
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", strings.Repeat("r", size)))
		publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"usage_update","used":1}}}`)
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"error":{"code":-32603,"message":"failed"}}`)
	got := readTranscriptTail(t, bridge)
	kept := 0
	for _, update := range got {
		if update.kind == "agent_message_chunk" {
			if update.text[0] == 'r' {
				t.Fatal("the failed load's replay was kept")
			}
			kept++
		}
	}
	if kept != original {
		t.Fatalf("kept %d of %d original entries", kept, original)
	}
}

func TestAcpTranscriptKeepsConsecutiveInputsApart(t *testing.T) {
	bridge := newTestAcpBridge()
	for id, text := range []string{"first", "second"} {
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":%d,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":%q},{"type":"text","text":"!"}]}}`,
			id+1,
			text,
		))
	}
	bridge.mu.Lock()
	frames := bridge.appendTranscriptTailLocked(nil, acpWholeTail)
	bridge.mu.Unlock()
	ids := make([]string, 0, len(frames))
	for _, frame := range frames {
		var notification struct {
			Params struct {
				Update struct {
					MessageID string `json:"messageId"`
				} `json:"update"`
			} `json:"params"`
		}
		if err := json.Unmarshal(frame.Data, &notification); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, notification.Params.Update.MessageID)
	}
	if len(ids) != 4 || ids[0] == "" || ids[0] != ids[1] || ids[2] != ids[3] || ids[1] == ids[2] {
		t.Fatalf("message IDs = %q, want one per input shared by its blocks", ids)
	}
}

func TestAcpTranscriptBoundsSessionState(t *testing.T) {
	bridge := newTestAcpBridge()
	const size = 512 * 1024
	for index := range 40 {
		publishTranscriptTest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s%d","update":{"sessionUpdate":"session_info_update","title":%q}}}`,
			index,
			strings.Repeat("t", size),
		))
	}
	bridge.mu.Lock()
	total := bridge.transcript.bytes
	bridge.mu.Unlock()
	if total > acpTranscriptTailMaxBytes {
		t.Fatalf("session state holds %d bytes, over the %d budget", total, acpTranscriptTailMaxBytes)
	}
}

// readTranscriptTailData attaches as a fresh view and returns the raw
// notifications of the transcript it receives before replay_end.
func readTranscriptTailData(t *testing.T, bridge *acpBridge) []string {
	t.Helper()
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		Capabilities: []string{"transcript_tail"},
	})
	if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" {
		t.Fatalf("hello = %s", hello.Type)
	}
	var data []string
	for {
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type == "replay_end" {
			return data
		}
		if frame.Type == "pending" {
			data = append(data, string(frame.Data))
		}
	}
}

func transcriptTestPrompt(t *testing.T, bridge *acpBridge, method string, id int, text string) {
	t.Helper()
	trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
		`{"jsonrpc":"2.0","id":%d,"method":%q,"params":{"sessionId":"root","prompt":[{"type":"text","text":%q}]}}`,
		id,
		method,
		text,
	))
}

func TestAcpTranscriptMatchesADelayedEchoToItsPrompt(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "original")
	transcriptTestPrompt(t, bridge, "_session/steering", 2, "steer")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	// The provider echoes the original prompt only after the steer went out.
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "original"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "working"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "original"},
		transcriptTestUpdate{"user_message_chunk", "steer"},
		transcriptTestUpdate{"agent_message_chunk", "working"},
	)
}

func TestAcpTranscriptV2ConcurrentSteerPreservesPromptEchoAndDropsCancelledUninserted(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.mu.Lock()
	bridge.initializeResult = json.RawMessage(`{"protocolVersion":2,"info":{"name":"@agentclientprotocol/claude-agent-acp","version":"0.115.0"}}`)
	bridge.mu.Unlock()

	transcriptTestPrompt(t, bridge, "session/prompt", 1, "original")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"messageId":"m1"}}`)
	transcriptTestPrompt(t, bridge, "session/prompt", 2, "steer")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"messageId":"m2"}}`)
	// A delayed echo for the original prompt still suppresses cleanly after the
	// concurrent v2 steering prompt was sent.
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "original"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "working"))

	// An uninserted concurrent v2 prompt cancelled with -32800 (or rejected
	// with another error) is dropped even when Turn 1 emits output while the
	// steer is awaiting insertion.
	transcriptTestPrompt(t, bridge, "session/prompt", 3, "cancelled-before-insert")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", " still working"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":3,"error":{"code":-32800,"message":"Request cancelled"}}`)

	transcriptTestPrompt(t, bridge, "session/prompt", 4, "declined-while-streaming")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", " and more"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":4,"error":{"code":-32000,"message":"Busy"}}`)

	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "original"},
		transcriptTestUpdate{"user_message_chunk", "steer"},
		transcriptTestUpdate{"agent_message_chunk", "working"},
		transcriptTestUpdate{"agent_message_chunk", " still working"},
		transcriptTestUpdate{"agent_message_chunk", " and more"},
	)
}

func TestAcpTranscriptFollowsAnEchoStreamedInPieces(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "hello world")
	transcriptTestPrompt(t, bridge, "_session/steering", 2, "hello there")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "hello"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", " world"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "hello world"},
		transcriptTestUpdate{"user_message_chunk", "hello there"},
	)
}

func TestAcpTranscriptDropsPromptsRejectedBeforeOutput(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "rejected")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Authentication required"}}`)
	transcriptTestPrompt(t, bridge, "session/prompt", 2, "ran")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "partial"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Internal error"}}`)
	transcriptTestPrompt(t, bridge, "session/prompt", 3, "cancelled")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":3,"error":{"code":-32800,"message":"Request cancelled"}}`)
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "ran"},
		transcriptTestUpdate{"agent_message_chunk", "partial"},
		transcriptTestUpdate{"user_message_chunk", "cancelled"},
	)
}

func TestAcpTranscriptTailOmitsAnUnfinishedLoad(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "original"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "question"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "replayed"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"agent_message_chunk", "original"},
	)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"result":{}}`)
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "question"},
		transcriptTestUpdate{"agent_message_chunk", "replayed"},
	)
}

func TestAcpTranscriptFailedLoadKeepsCommittedSessionState(t *testing.T) {
	bridge := newTestAcpBridge()
	mode := func(id string) string {
		return fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"current_mode_update","currentModeId":%q}}}`, id)
	}
	publishTranscriptTest(t, bridge, mode("code"))
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, mode("plan"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"error":{"code":-32603,"message":"failed"}}`)
	if got := readTranscriptTailData(t, bridge); fmt.Sprint(got) != fmt.Sprint([]string{mode("code")}) {
		t.Fatalf("transcript = %v", got)
	}
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":6,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, mode("ask"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":6,"result":{}}`)
	if got := readTranscriptTailData(t, bridge); fmt.Sprint(got) != fmt.Sprint([]string{mode("ask")}) {
		t.Fatalf("transcript = %v", got)
	}
}

func TestAcpTranscriptOverlappingLoadsOfOneSessionKeepOneCopy(t *testing.T) {
	for _, failed := range []int{1, 2} {
		bridge := newTestAcpBridge()
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "original"))
		for id := 1; id <= 2; id++ {
			trackTranscriptTestRequest(t, bridge, fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"method":"session/load","params":{"sessionId":"root"}}`, id))
		}
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "replayed"))
		for id := 1; id <= 2; id++ {
			response := `{"jsonrpc":"2.0","id":%d,"result":{}}`
			if id == failed {
				response = `{"jsonrpc":"2.0","id":%d,"error":{"code":-32603,"message":"failed"}}`
			}
			publishTranscriptTest(t, bridge, fmt.Sprintf(response, id))
		}
		// The newer load owns the replay: if it failed, the older one replayed
		// nothing and the original history stays.
		want := "replayed"
		if failed == 2 {
			want = "original"
		}
		assertTranscriptTail(t, readTranscriptTail(t, bridge),
			transcriptTestUpdate{"agent_message_chunk", want},
		)
	}
}

func TestAcpTranscriptKeepsCompleteSessionMessages(t *testing.T) {
	bridge := newTestAcpBridge()
	message := `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"session_message","messageId":"m1","senderSessionId":"a","recipientSessionId":"root","content":[{"type":"text","text":"hi"}]}}}`
	publishTranscriptTest(t, bridge, message)
	if got := readTranscriptTailData(t, bridge); fmt.Sprint(got) != fmt.Sprint([]string{message}) {
		t.Fatalf("transcript = %v", got)
	}
}

func TestAcpTranscriptMergesSessionInfoPatches(t *testing.T) {
	bridge := newTestAcpBridge()
	info := func(fields string) string {
		return fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"session_info_update",%s}}}`, fields)
	}
	publishTranscriptTest(t, bridge, info(`"title":"Plan","updatedAt":"1"`))
	publishTranscriptTest(t, bridge, info(`"updatedAt":"2"`))
	want := `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"session_info_update","title":"Plan","updatedAt":"2"}}}`
	if got := readTranscriptTailData(t, bridge); fmt.Sprint(got) != fmt.Sprint([]string{want}) {
		t.Fatalf("transcript = %v", got)
	}
	// An explicit null clears the title.
	publishTranscriptTest(t, bridge, info(`"title":null`))
	want = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"session_info_update","title":null,"updatedAt":"2"}}}`
	if got := readTranscriptTailData(t, bridge); fmt.Sprint(got) != fmt.Sprint([]string{want}) {
		t.Fatalf("transcript = %v", got)
	}
}

func TestAcpTranscriptBoundsMergedSessionInfo(t *testing.T) {
	bridge := newTestAcpBridge()
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"session_info_update","title":"Plan"}}}`)
	for index := range 200 {
		publishTranscriptTest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"session_info_update","_meta":{"x":1},"field%d":%q}}}`,
			index,
			strings.Repeat("v", 1024),
		))
	}
	got := readTranscriptTailData(t, bridge)
	if len(got) != 1 || len(got[0]) > acpSessionInfoMergedMaxBytes || !strings.Contains(got[0], `"title":"Plan"`) ||
		!strings.Contains(got[0], `"field199"`) {
		t.Fatalf("session info = %d entries, %d bytes", len(got), len(got[0]))
	}
}

func TestAcpChildKeepsItsTitleThroughAFailedLoad(t *testing.T) {
	bridge := newTestAcpBridge()
	announce := func(title string) {
		publishTranscriptTest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","title":%q}}}`,
			title,
		))
	}
	announce("Live")
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"root"}}`)
	announce("Historical")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"failed"}}`)
	encoded, err := json.Marshal(bridge.childAssociations[0])
	if err != nil || !strings.Contains(string(encoded), `"title":"Live"`) {
		t.Fatalf("association = %s, %v", encoded, err)
	}
}

func TestAcpHistoricalChildTakesLaterTitleAndDescriptionPatchesInLoad(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","capabilities":{}}}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","title":"Scout"}}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","description":"Explore"}}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{}}`)

	encoded, err := json.Marshal(bridge.childAssociations[0])
	if err != nil || !strings.Contains(string(encoded), `"title":"Scout"`) || !strings.Contains(string(encoded), `"description":"Explore"`) {
		t.Fatalf("association = %s, %v", encoded, err)
	}

	// Even without an intervening live update, a later failed load cannot
	// overwrite the labels retained from the completed load.
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":2,"method":"session/load","params":{"sessionId":"root"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","title":"Stale","description":"StaleRole"}}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"failed"}}`)

	encoded, err = json.Marshal(bridge.childAssociations[0])
	if err != nil || !strings.Contains(string(encoded), `"title":"Scout"`) || !strings.Contains(string(encoded), `"description":"Explore"`) {
		t.Fatalf("association after failed load = %s, %v", encoded, err)
	}
}

func TestAcpTranscriptDropsTheEchoOfARejectedPrompt(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "rejected")
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "rejected"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Authentication required"}}`)
	transcriptTestPrompt(t, bridge, "session/prompt", 2, "retried")
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "retried"},
	)
}

func TestAcpTranscriptCountsOversizedOutputAsARun(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "ran")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", strings.Repeat("x", acpTranscriptEntryMaxBytes)))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"Internal error"}}`)
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "ran"},
	)
}

func TestAcpTranscriptMatchesEchoesWithinTheCurrentTurn(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "continue")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "done"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)
	transcriptTestPrompt(t, bridge, "session/prompt", 2, "continue")
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "continue"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "continue"},
		transcriptTestUpdate{"agent_message_chunk", "done"},
		transcriptTestUpdate{"user_message_chunk", "continue"},
	)
}

func TestAcpTranscriptSplitEchoSettlesOnTheLaterPrompt(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "hello world")
	transcriptTestPrompt(t, bridge, "_session/steering", 2, "hello there")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "hello"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", " there"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "hello world"},
		transcriptTestUpdate{"user_message_chunk", "hello there"},
	)
}

func TestAcpTranscriptFollowsAnEchoAcrossOtherOutput(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "original")
	transcriptTestPrompt(t, bridge, "_session/steering", 2, "hello world")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "hello"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "working"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", " world"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "original"},
		transcriptTestUpdate{"user_message_chunk", "hello world"},
		transcriptTestUpdate{"agent_message_chunk", "working"},
	)
}

func TestAcpTranscriptMatchesNonTextEchoes(t *testing.T) {
	bridge := newTestAcpBridge()
	image := func(data string) string {
		return fmt.Sprintf(`{"type":"image","mimeType":"image/png","data":%q}`, data)
	}
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"root","prompt":[`+image("AAAA")+`]}}`)
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":2,"method":"_session/steering","params":{"sessionId":"root","prompt":[`+image("BBBB")+`]}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"user_message_chunk","content":`+image("BBBB")+`}}}`)
	got := readTranscriptTailData(t, bridge)
	if len(got) != 2 || !strings.Contains(got[0], "AAAA") || !strings.Contains(got[1], "BBBB") {
		t.Fatalf("transcript = %v", got)
	}
}

func TestAcpTranscriptFollowsALongEchoInSmallPieces(t *testing.T) {
	bridge := newTestAcpBridge()
	text := strings.Repeat("abcdefgh", 100*1024)
	transcriptTestPrompt(t, bridge, "session/prompt", 1, text)
	for offset := 0; offset < len(text); offset += 100 {
		publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", text[offset:min(offset+100, len(text))]))
	}
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", text},
	)
}

func TestAcpTranscriptKeepsAPromptAndAShorterSteerItBegins(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "hello world")
	transcriptTestPrompt(t, bridge, "_session/steering", 2, "hello")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "hello"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "hello world"},
		transcriptTestUpdate{"user_message_chunk", "hello"},
	)
}

func TestAcpTranscriptEchoProgressIsPerSession(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "original")
	transcriptTestPrompt(t, bridge, "_session/steering", 2, "hello world")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "hello"))
	// A prompt in a forked session does not end the root's echo.
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"fork","prompt":[{"type":"text","text":"other"}]}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", " world"))
	got := readTranscriptTailData(t, bridge)
	if len(got) != 3 || !strings.Contains(got[0], `"text":"original"`) ||
		!strings.Contains(got[1], `"text":"hello world"`) || !strings.Contains(got[2], `"text":"other"`) {
		t.Fatalf("transcript = %v", got)
	}
}

func transcriptTestSessionUpdate(sessionID, kind, messageID, text string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":%q,"messageId":%q,"content":{"type":"text","text":%q}}}}`,
		sessionID,
		kind,
		messageID,
		text,
	)
}

func TestAcpTranscriptKeepsExpectingASteerThatFillsTheEchoBudget(t *testing.T) {
	bridge := newTestAcpBridge()
	large := strings.Repeat("a", acpPromptEchoesMaxBytes/2+1)
	transcriptTestPrompt(t, bridge, "session/prompt", 1, large)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "working"))
	steer := strings.Repeat("b", acpPromptEchoesMaxBytes/2+1)
	transcriptTestPrompt(t, bridge, "_session/steering", 2, steer)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"outcome":"injected"}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", steer[:1000]))
	// Both prompts are too large to keep, and the steer's echo is left out.
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"agent_message_chunk", "working"},
	)
}

func TestAcpTranscriptFreesEchoSlotsOnceEchoesComplete(t *testing.T) {
	bridge := newTestAcpBridge()
	for index := range acpTranscriptSessionsMax + 1 {
		session := fmt.Sprintf("session-%d", index)
		text := fmt.Sprintf("prompt-%d", index)
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":%d,"method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":%q}]}}`,
			index,
			session,
			text,
		))
		publishTranscriptTest(t, bridge, transcriptTestSessionUpdate(session, "user_message_chunk", "m", text))
		publishTranscriptTest(t, bridge, transcriptTestSessionUpdate(session, "agent_message_chunk", "a", "done"))
	}
	bridge.mu.Lock()
	slots := len(bridge.transcript.echoes)
	bridge.mu.Unlock()
	last := fmt.Sprintf(`"text":"prompt-%d"`, acpTranscriptSessionsMax)
	count := 0
	for _, data := range readTranscriptTailData(t, bridge) {
		if strings.Contains(data, last) {
			count++
		}
	}
	if slots != 0 || count != 1 {
		t.Fatalf("echo slots = %d, last prompt appears %d times", slots, count)
	}
}

func TestAcpTranscriptSuppressesEchoesContentMatchingMisses(t *testing.T) {
	bridge := newTestAcpBridge()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"root","prompt":[{"type":"text","text":"hello "},{"type":"text","text":"world"}]}}`)
	// Adjacent blocks echoed as one chunk, then a trailing newline with the
	// same message ID.
	publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("root", "user_message_chunk", "echo", "hello world"))
	publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("root", "user_message_chunk", "echo", "\n"))
	publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("root", "agent_message_chunk", "reply", "hi"))
	// After the agent answered, a user chunk is no longer the prompt's echo.
	publishTranscriptTest(t, bridge, transcriptTestSessionUpdate("root", "user_message_chunk", "other", "later"))
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "hello "},
		transcriptTestUpdate{"user_message_chunk", "world"},
		transcriptTestUpdate{"agent_message_chunk", "hi"},
		transcriptTestUpdate{"user_message_chunk", "later"},
	)
}

func TestAcpTranscriptConcurrentV1SteerKeepsEchoesAndHandlesRejections(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "original")
	transcriptTestPrompt(t, bridge, "session/prompt", 2, "steered")
	// Both echoes are suppressed without duplicating either user message.
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "original"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("user_message_chunk", "steered"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "working"))
	// A rejected concurrent steer with no output after dispatch rolls back.
	transcriptTestPrompt(t, bridge, "session/prompt", 3, "rejected-no-output")
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"busy"}}`)
	// A confirmed pre-admission protocol error (-32602) rolls back even after output.
	transcriptTestPrompt(t, bridge, "session/prompt", 4, "rejected-invalid")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", " more"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":4,"error":{"code":-32602,"message":"invalid params"}}`)
	// An ambiguous/executed -32603 after output stays in the transcript so
	// replay matches the client's AcpPromptFailedMidTurnException handling.
	transcriptTestPrompt(t, bridge, "session/prompt", 5, "failed-after-output")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", " partial"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":5,"error":{"code":-32603,"message":"failed"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"cancelled"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}`)
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "original"},
		transcriptTestUpdate{"user_message_chunk", "steered"},
		transcriptTestUpdate{"agent_message_chunk", "working"},
		transcriptTestUpdate{"agent_message_chunk", " more"},
		transcriptTestUpdate{"user_message_chunk", "failed-after-output"},
		transcriptTestUpdate{"agent_message_chunk", " partial"},
	)
}

func TestAcpTranscriptOriginalPromptWithOutputSurvivesProtocolError(t *testing.T) {
	bridge := newTestAcpBridge()
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "original")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "already ran"))
	// An aggregated steer -32602 error returned on the original prompt's
	// response must not delete the executed original prompt.
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"invalid steer"}}`)
	assertTranscriptTail(t, readTranscriptTail(t, bridge),
		transcriptTestUpdate{"user_message_chunk", "original"},
		transcriptTestUpdate{"agent_message_chunk", "already ran"},
	)
}
