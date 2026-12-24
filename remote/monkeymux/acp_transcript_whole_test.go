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
	} {
		publishTranscriptTest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":%s}}`, update))
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","method":"github.com/copilot/sessionEvent","params":{"sessionId":"root","type":"assistant.message_delta","data":{}}}`)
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
		"with its subagent": {func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
			loadWholeTestSession(t, bridge, childAnnouncement("root", "child"), replay)
		}, true},
	} {
		t.Run(name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			startWholeTestSession(t, bridge)
			test.run(t, bridge)
			assertWhole(t, bridge, test.want)
		})
	}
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
