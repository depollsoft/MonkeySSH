package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
)

// startWholeTestSession starts root on bridge, so its transcript is whole.
func startWholeTestSession(t *testing.T, bridge *acpBridge) {
	t.Helper()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/repo"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"new","result":{"sessionId":"root"}}`)
}

func loadWholeTestSession(t *testing.T, bridge *acpBridge, replay ...string) {
	t.Helper()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
	for _, update := range replay {
		publishTranscriptTest(t, bridge, update)
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
}

type wholeTestAttach struct {
	open   []string
	whole  []string
	frames []string
}

// attachWholeTest attaches a new view and returns what its replay_end names
// and the kind of every update before it, those that say what is true now
// marked with "live ".
func attachWholeTest(t *testing.T, bridge *acpBridge) wholeTestAttach {
	t.Helper()
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "adaptive",
		Capabilities: []string{"transcript_tail", acpSessionSetupCapability},
	})
	var attach wholeTestAttach
	for {
		frame := readTestAcpFrame(t, reader, peer)
		switch frame.Type {
		case "replay_end":
			attach.whole = frame.WholeSessions
			return attach
		case "hello":
			attach.open = frame.OpenSessions
			continue
		}
		var notification struct {
			Params struct {
				Update struct {
					Kind     string `json:"sessionUpdate"`
					Child    string `json:"sessionId"`
					Prompt   string `json:"prompt"`
					CursorID string `json:"cursorId"`
					Content  struct {
						Text string `json:"text"`
					} `json:"content"`
				} `json:"update"`
			} `json:"params"`
		}
		if err := json.Unmarshal(frame.Data, &notification); err != nil {
			t.Fatal(err)
		}
		if update := notification.Params.Update; update.Kind != "" {
			live := ""
			if frame.Type == "output" {
				live = "live "
			}
			attach.frames = append(attach.frames, live+strings.TrimRight(
				update.Kind+":"+update.Child+update.CursorID+update.Content.Text+update.Prompt, ":"))
		}
	}
}

func assertWhole(t *testing.T, bridge *acpBridge, want bool) {
	t.Helper()
	if got := slices.Contains(attachWholeTest(t, bridge).whole, "root"); got != want {
		t.Fatalf("whole = %v, want %v", got, want)
	}
}

func TestAcpWholeTranscriptOfASessionTheBridgeStarted(t *testing.T) {
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	assertWhole(t, bridge, true)
	transcriptTestPrompt(t, bridge, "session/prompt", 1, "question")
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "answer"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)

	attach := attachWholeTest(t, bridge)
	if want := []string{"user_message_chunk:question", "agent_message_chunk:answer"}; !slices.Equal(attach.frames, want) {
		t.Fatalf("frames = %q, want %q", attach.frames, want)
	}
	if !slices.Equal(attach.whole, []string{"root"}) {
		t.Fatalf("whole = %q", attach.whole)
	}
}

func TestAcpWholeTranscriptNeedsTheConversationsBeginning(t *testing.T) {
	for _, method := range []string{"session/resume", "session/fork"} {
		bridge := newTestAcpBridge()
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":1,"method":%q,"params":{"sessionId":"root"}}`, method))
		publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"root"}}`)
		publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "later"))
		assertWhole(t, bridge, false)

		// A load that replays nothing proves nothing.
		loadWholeTestSession(t, bridge)
		assertWhole(t, bridge, false)
		loadWholeTestSession(t, bridge, transcriptTestChunk("agent_message_chunk", "all of it"))
		assertWhole(t, bridge, true)
	}
}

func TestAcpWholeTranscriptEndsWithAnythingLeftOut(t *testing.T) {
	large := strings.Repeat("x", acpTranscriptEntryMaxBytes)
	for name, lose := range map[string]func(*testing.T, *acpBridge){
		"oversized output": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", large))
		},
		"oversized attachment": func(t *testing.T, bridge *acpBridge) {
			transcriptTestPrompt(t, bridge, "session/prompt", 1, large)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)
		},
		"over budget": func(t *testing.T, bridge *acpBridge) {
			for index := range 20 {
				publishTranscriptTest(t, bridge, transcriptTestChunk(
					"agent_message_chunk", fmt.Sprint(index, strings.Repeat("y", 512*1024))))
				publishTranscriptTest(t, bridge, fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"result":{}}`, 100+index))
			}
		},
		"unknown kind": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, transcriptTestChunk("hologram_update", "new"))
		},
		"subagent content": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","content":[{"type":"text","text":"hi"}]}}}`)
		},
		"loss in a subagent": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
			publishTranscriptTest(t, bridge, sessionChunk("child", large))
		},
		"loss in a subagent not announced yet": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, sessionChunk("child", large))
			assertWhole(t, bridge, true)
			publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
		},
		"loss below a subagent not announced yet": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, childAnnouncement("child", "grandchild"))
			publishTranscriptTest(t, bridge, sessionChunk("grandchild", large))
			assertWhole(t, bridge, true)
			publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
		},
		"more unplaced losses than are kept": func(t *testing.T, bridge *acpBridge) {
			// An update of an unknown kind is as lost as a large one, and small.
			for index := range acpTranscriptSessionsMax + 1 {
				publishTranscriptTest(t, bridge, strings.Replace(
					sessionChunk(fmt.Sprint("child-", index), "new"), "agent_message_chunk", "hologram_update", 1))
			}
		},
		"copilot subagent": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"github.com/copilot/sessionEvent","params":{"sessionId":"root","type":"subagent.started","data":{}}}`)
		},
		"rewind to an unknown place": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, rewindTestRewound("gone"))
		},
		"cursor without its message": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, rewindTestCursor("c1", `{"type":"user_message","messageId":"u9","position":"before"}`))
		},
		"what a cursor allows before its place": func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"cursor_update","cursorId":"c1","capabilities":{"fork":{}}}}}`)
			publishTranscriptTest(t, bridge, rewindTestCursor("c1", `{"type":"agent_message","messageId":"a1","position":"after"}`))
		},
	} {
		t.Run(name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			startWholeTestSession(t, bridge)
			publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "kept"))
			assertWhole(t, bridge, true)
			lose(t, bridge)
			assertWhole(t, bridge, false)
		})
	}
}

func TestAcpWholeTranscriptKeepsThroughWhatIsNotConversation(t *testing.T) {
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	for _, update := range []string{
		`{"sessionUpdate":"state_update","state":"idle"}`,
		`{"sessionUpdate":"notice","title":"Heads up"}`,
		`{"sessionUpdate":"prompt_suggestions_update","suggestions":[]}`,
		`{"sessionUpdate":"usage_update","used":1,"size":2}`,
		`{"sessionUpdate":"token_usage","model":"m","usage":{"totalTokens":3,"inputTokens":2,"outputTokens":1}}`,
	} {
		publishTranscriptTest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":%s}}`, update))
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"github.com/copilot/sessionEvent","params":{"sessionId":"root","type":"assistant.message_delta","data":{}}}`)
	// A subagent's usage arrives on its own session.
	publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
	publishTranscriptTest(t, bridge, strings.Replace(sessionChunk("child", "3"), "agent_message_chunk", "token_usage", 1))
	// Another session's loss is its own.
	publishTranscriptTest(t, bridge, sessionChunk("other", strings.Repeat("x", acpTranscriptEntryMaxBytes)))
	assertWhole(t, bridge, true)
}

func TestAcpWholeTranscriptAfterLoads(t *testing.T) {
	replay := transcriptTestChunk("agent_message_chunk", "history")
	for name, test := range map[string]struct {
		run  func(*testing.T, *acpBridge)
		want bool
	}{
		"replayed":  {func(t *testing.T, bridge *acpBridge) { loadWholeTestSession(t, bridge, replay) }, true},
		"refused":   {func(t *testing.T, bridge *acpBridge) { failWholeTestLoad(t, bridge) }, true},
		"cut short": {func(t *testing.T, bridge *acpBridge) { failWholeTestLoad(t, bridge, replay) }, false},
		"too large for the transcript": {func(t *testing.T, bridge *acpBridge) {
			loadWholeTestSession(t, bridge, replay,
				transcriptTestChunk("agent_message_chunk", strings.Repeat("x", acpTranscriptEntryMaxBytes)))
		}, false},
		"during a prompt": {func(t *testing.T, bridge *acpBridge) {
			transcriptTestPrompt(t, bridge, "session/prompt", 1, "question")
			loadWholeTestSession(t, bridge, replay)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)
		}, false},
		"still running": {func(t *testing.T, bridge *acpBridge) {
			trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":9,"method":"session/load","params":{"sessionId":"root"}}`)
		}, false},
		"without an earlier subagent": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
			loadWholeTestSession(t, bridge, replay)
		}, false},
		"with more cursors than are kept": {func(t *testing.T, bridge *acpBridge) {
			updates := []string{rewindTestMessage("agent_message_chunk", "a1", "one")}
			for i := range acpTranscriptCursorsMax + 1 {
				updates = append(updates, rewindTestCursor(fmt.Sprintf("c%d", i),
					`{"type":"agent_message","messageId":"a1","position":"after"}`))
			}
			loadWholeTestSession(t, bridge, updates...)
		}, false},
		"refused with output too large to keep": {func(t *testing.T, bridge *acpBridge) {
			failWholeTestLoad(t, bridge,
				transcriptTestChunk("agent_message_chunk", strings.Repeat("x", acpTranscriptEntryMaxBytes)))
		}, false},
		"refused with output of an unknown kind": {func(t *testing.T, bridge *acpBridge) {
			failWholeTestLoad(t, bridge, transcriptTestChunk("hologram_update", "new"))
		}, false},
		"refused after moving a cursor": {func(t *testing.T, bridge *acpBridge) {
			at := func(message string) string {
				return rewindTestCursor("c1", fmt.Sprintf(`{"type":"agent_message","messageId":%q,"position":"after"}`, message))
			}
			publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
			publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a2", "two"))
			publishTranscriptTest(t, bridge, at("a1"))
			assertWhole(t, bridge, true)
			failWholeTestLoad(t, bridge, at("a2"))
		}, false},
		"refused after changing what a cursor allows": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
			publishTranscriptTest(t, bridge, rewindTestCursor("c1", `{"type":"agent_message","messageId":"a1","position":"after"}`))
			assertWhole(t, bridge, true)
			failWholeTestLoad(t, bridge, cursorCapabilitiesUpdate("c1", `{"fork":{}}`))
			if got, want := cursorCapabilities(t, bridge), `{"rewind":{}}`; got != want {
				t.Errorf("c1 allows %s, want %s", got, want)
			}
		}, false},
		"with what a cursor allows before its place": {func(t *testing.T, bridge *acpBridge) {
			loadWholeTestSession(t, bridge, replay, cursorCapabilitiesUpdate("c1", `{"fork":{}}`),
				rewindTestCursor("c1", `{"type":"agent_message","messageId":"a1","position":"after"}`))
		}, false},
		"refused during a prompt": {func(t *testing.T, bridge *acpBridge) {
			transcriptTestPrompt(t, bridge, "session/prompt", 1, "question")
			failWholeTestLoad(t, bridge)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}`)
		}, true},
		"with a subagent still at work": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, string(subagentUpdate("root", "child", `{"state":"running"}`)))
			loadWholeTestSession(t, bridge, childAnnouncement("root", "child"), replay, sessionChunk("child", "now"))
		}, false},
		"with a loss in a subagent it announces later": {func(t *testing.T, bridge *acpBridge) {
			loadWholeTestSession(t, bridge, replay,
				sessionChunk("child", strings.Repeat("x", acpTranscriptEntryMaxBytes)), childAnnouncement("root", "child"))
		}, false},
		"with a subagent that is done": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, string(subagentUpdate("root", "child", `{"state":"running"}`)))
			publishTranscriptTest(t, bridge, string(subagentUpdate("root", "child", `{"state":"idle"}`)))
			loadWholeTestSession(t, bridge, childAnnouncement("root", "child"), replay, sessionChunk("child", "then"))
		}, true},
		"resumed from the start": {func(t *testing.T, bridge *acpBridge) {
			resumeWholeTestSession(t, bridge, `{"type":"start"}`, replay)
		}, true},
		"resumed from a cursor": {func(t *testing.T, bridge *acpBridge) {
			resumeWholeTestSession(t, bridge, `{"type":"cursor","cursorId":"c1"}`, replay)
		}, false},
		"with its subagent": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
			loadWholeTestSession(t, bridge, childAnnouncement("root", "child"), replay)
		}, true},
		"with what its subagent was known to be asked": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, describedChild(`"title":"Now","prompt":"look"`))
			loadWholeTestSession(t, bridge, describedChild(`"title":"Then","prompt":"look"`), replay)
		}, true},
		"with a subagent's prompt that was not known": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, describedChild(`"title":"Now"`))
			loadWholeTestSession(t, bridge, describedChild(`"title":"Now","prompt":"look"`), replay)
		}, false},
		"with another prompt for its subagent": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, describedChild(`"prompt":"look"`))
			loadWholeTestSession(t, bridge, describedChild(`"prompt":"look again"`), replay)
		}, false},
		"with a subagent's title that was not known": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, describedChild(`"prompt":"look"`))
			loadWholeTestSession(t, bridge, describedChild(`"prompt":"look","title":"Then"`), replay)
		}, false},
	} {
		t.Run(name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			startWholeTestSession(t, bridge)
			test.run(t, bridge)
			assertWhole(t, bridge, test.want)
		})
	}
}

func describedChild(fields string) string {
	return fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child",%s}}}`, fields)
}

func cursorCapabilitiesUpdate(cursor, capabilities string) string {
	return fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"cursor_update","cursorId":%q,"capabilities":%s}}}`, cursor, capabilities)
}

// cursorCapabilities returns what the only cursor of bridge allows.
func cursorCapabilities(t *testing.T, bridge *acpBridge) string {
	t.Helper()
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if len(bridge.transcript.cursors) != 1 {
		t.Fatalf("cursors = %d, want 1", len(bridge.transcript.cursors))
	}
	return string(bridge.transcript.cursors[0].capabilities)
}

// A client starts over with a loaded conversation, and allows nothing at a
// cursor until the load says so.
func TestAcpTranscriptLoadDoesNotKeepWhatACursorAllowed(t *testing.T) {
	const anchor = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"cursor_update","cursorId":"c1","anchor":{"type":"agent_message","messageId":"a1","position":"after"}}}}`
	message := rewindTestMessage("agent_message_chunk", "a1", "one")
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	publishTranscriptTest(t, bridge, message)
	publishTranscriptTest(t, bridge, anchor)
	publishTranscriptTest(t, bridge, cursorCapabilitiesUpdate("c1", `{"fork":{}}`))
	publishTranscriptTest(t, bridge, anchor)
	if got, want := cursorCapabilities(t, bridge), `{"fork":{}}`; got != want {
		t.Fatalf("c1 allows %q, want %q", got, want)
	}
	loadWholeTestSession(t, bridge, message, anchor)
	if got := cursorCapabilities(t, bridge); got != "" {
		t.Fatalf("c1 allows %q after a load that did not say so", got)
	}
	assertWhole(t, bridge, true)

	// Of a cursor that the next load leaves out, nothing is left to change.
	loadWholeTestSession(t, bridge, message)
	assertWhole(t, bridge, true)
	publishTranscriptTest(t, bridge, cursorCapabilitiesUpdate("c1", `{"fork":{}}`))
	assertWhole(t, bridge, false)
}

func resumeWholeTestSession(t *testing.T, bridge *acpBridge, from string, replay ...string) {
	t.Helper()
	trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
		`{"jsonrpc":"2.0","id":"load","method":"session/resume","params":{"sessionId":"root","replayFrom":%s}}`, from))
	for _, update := range replay {
		publishTranscriptTest(t, bridge, update)
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
}

func failWholeTestLoad(t *testing.T, bridge *acpBridge, replay ...string) {
	t.Helper()
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
	for _, update := range replay {
		publishTranscriptTest(t, bridge, update)
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","error":{"code":-32602,"message":"Session root is already loaded"}}`)
}

func TestAcpTranscriptTailAnnouncesSubagentsWhereTheyStarted(t *testing.T) {
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "before"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","prompt":" looks"}}}`)
	publishTranscriptTest(t, bridge, sessionChunk("child", "inside"))
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "after"))
	attach := attachWholeTest(t, bridge)
	want := []string{
		"agent_message_chunk:before", "subagent_update:child looks", "agent_message_chunk:inside", "agent_message_chunk:after",
	}
	if !slices.Equal(attach.frames, want) || len(attach.whole) != 1 {
		t.Fatalf("attach = %+v, want %q", attach, want)
	}
}

// A view shows a subagent at work, and offers to cancel it, only when told so
// by something other than history.
func TestAcpTranscriptTailIsFollowedByWhatSubagentsDoNow(t *testing.T) {
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"quiet"}}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","prompt":" looks","state":{"state":"running"},"capabilities":{"cancel":{}}}}}`)
	publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "after"))
	attach := attachWholeTest(t, bridge)
	want := []string{
		"subagent_update:quiet", "subagent_update:child looks", "agent_message_chunk:after", "live subagent_update:child",
	}
	if !slices.Equal(attach.frames, want) || len(attach.whole) != 1 {
		t.Fatalf("attach = %+v, want %q", attach, want)
	}
}

func TestAcpTranscriptTailEndsWithTheCursorsInPlace(t *testing.T) {
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
	publishTranscriptTest(t, bridge, rewindTestCursor("c1", `{"type":"agent_message","messageId":"a1","position":"after"}`))
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a2", "two"))
	publishTranscriptTest(t, bridge, rewindTestCursor("c2", `{"type":"agent_message","messageId":"a2","position":"after"}`))
	// A patch without an anchor changes only what the cursor allows.
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"cursor_update","cursorId":"c1","capabilities":{"fork":{}}}}}`)
	attach := attachWholeTest(t, bridge)
	want := []string{"agent_message_chunk:one", "agent_message_chunk:two", "cursor_update:c1", "cursor_update:c2"}
	if !slices.Equal(attach.frames, want) || len(attach.whole) != 1 {
		t.Fatalf("attach = %+v, want %q", attach, want)
	}
	bridge.mu.Lock()
	if got := string(bridge.transcript.cursors[0].capabilities); got != `{"fork":{}}` {
		t.Errorf("c1 allows %s", got)
	}
	bridge.mu.Unlock()

	// A rewind takes the cursors of what it removes with it.
	publishTranscriptTest(t, bridge, rewindTestRewound("c1"))
	attach = attachWholeTest(t, bridge)
	if want := []string{"agent_message_chunk:one"}; !slices.Equal(attach.frames, want) || len(attach.whole) != 1 {
		t.Fatalf("attach after a rewind = %+v, want %q", attach, want)
	}
}

// A client that saw the first anchor does not move the cursor, so one that
// attaches later must not either. A load starts over.
func TestAcpTranscriptCursorStaysWhereItWasPlaced(t *testing.T) {
	anchor := func(bridge *acpBridge) string {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		if len(bridge.transcript.cursors) != 1 {
			t.Fatalf("cursors = %d, want 1", len(bridge.transcript.cursors))
		}
		cursor := bridge.transcript.cursors[0]
		return cursor.entityID + string(cursor.capabilities)
	}
	at := func(message string) string {
		return rewindTestCursor("c1", fmt.Sprintf(`{"type":"agent_message","messageId":%q,"position":"after"}`, message))
	}
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a1", "one"))
	publishTranscriptTest(t, bridge, at("a1"))
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "a2", "two"))
	publishTranscriptTest(t, bridge, at("a2"))
	if got := anchor(bridge); !strings.HasPrefix(got, "a1") {
		t.Fatalf("cursor at %s, want a1", got)
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"cursor_update","cursorId":"c1","anchor":{"type":"agent_message","messageId":"a2","position":"after"},"capabilities":{"fork":{}}}}}`)
	if got, want := anchor(bridge), `a1{"fork":{}}`; got != want {
		t.Fatalf("cursor = %s, want %s", got, want)
	}
	loadWholeTestSession(t, bridge,
		rewindTestMessage("agent_message_chunk", "b1", "one"),
		rewindTestMessage("agent_message_chunk", "b2", "two"), at("b2"), at("b1"))
	if got := anchor(bridge); !strings.HasPrefix(got, "b2") {
		t.Fatalf("cursor after a load at %s, want b2", got)
	}
	assertWhole(t, bridge, true)
}

// The app refuses a hello above 64 KiB.
func TestAcpHelloNamesNoMoreOpenSessionsThanFit(t *testing.T) {
	bridge := newTestAcpBridge()
	startWholeTestSession(t, bridge)
	for index := range 40 {
		// A quote takes two bytes of JSON.
		session := fmt.Sprintf("%02d%s", index, strings.Repeat(`"`, 4000))
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":"open","method":"session/resume","params":{"sessionId":%q}}`, session))
		publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"open","result":{}}`)
	}
	open := attachWholeTest(t, bridge).open
	encoded, err := json.Marshal(open)
	if err != nil {
		t.Fatal(err)
	}
	if len(encoded) > acpOpenSessionsMaxBytes+2 || !slices.Contains(open, "root") || len(open) < 2 {
		t.Fatalf("open = %d sessions in %d bytes", len(open), len(encoded))
	}
}

// The bridge can outlive a session, for the others it runs. A view of one that
// the agent has ended must have it loaded again before it sends a prompt.
func TestAcpWholeTranscriptEndsWithItsSession(t *testing.T) {
	end := func(t *testing.T, bridge *acpBridge, method, session string) {
		t.Helper()
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":"end","method":%q,"params":{"sessionId":%q}}`, method, session))
	}
	for _, method := range []string{"session/close", "session/delete", "session/archive"} {
		t.Run(method, func(t *testing.T) {
			bridge := newTestAcpBridge()
			startWholeTestSession(t, bridge)
			end(t, bridge, method, "another")
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"end","result":{}}`)
			assertWhole(t, bridge, true)
			if open := attachWholeTest(t, bridge).open; !slices.Equal(open, []string{"root"}) {
				t.Fatalf("open = %q", open)
			}

			end(t, bridge, method, "root")
			assertWhole(t, bridge, false)
			if open := attachWholeTest(t, bridge).open; len(open) != 0 {
				t.Fatalf("open after %s = %q", method, open)
			}
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"end","result":{}}`)
			assertWhole(t, bridge, false)

			// Nothing of the conversation was lost, so opening it is enough.
			trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"open","method":"session/resume","params":{"sessionId":"root"}}`)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"open","result":{}}`)
			assertWhole(t, bridge, true)

			// Asked for during a load, whichever the agent answers first.
			for _, answers := range [][]string{{"load", "end"}, {"end", "load"}} {
				trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
				publishTranscriptTest(t, bridge, transcriptTestChunk("agent_message_chunk", "all of it"))
				end(t, bridge, method, "root")
				for _, id := range answers {
					publishTranscriptTest(t, bridge, fmt.Sprintf(`{"jsonrpc":"2.0","id":%q,"result":{}}`, id))
				}
				if open := attachWholeTest(t, bridge).open; len(open) != 0 {
					t.Fatalf("open after %s answered in order %q = %q", method, answers, open)
				}
			}

			// A setup asked for after the end does open it, and so does a fork
			// asked for before the end, but only its own session.
			end(t, bridge, method, "root")
			trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/resume","params":{"sessionId":"root"}}`)
			trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"fork","method":"session/fork","params":{"sessionId":"root"}}`)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"end","result":{}}`)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
			if open := attachWholeTest(t, bridge).open; !slices.Equal(open, []string{"root"}) {
				t.Fatalf("open after a resume = %q", open)
			}
			end(t, bridge, method, "root")
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"fork","result":{"sessionId":"forked"}}`)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"end","result":{}}`)
			if open := attachWholeTest(t, bridge).open; !slices.Equal(open, []string{"forked"}) {
				t.Fatalf("open after a fork = %q", open)
			}
		})
	}
}
