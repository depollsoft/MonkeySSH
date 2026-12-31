package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
)

// returnTestAttach attaches as the app process with token and returns its
// frames up to replay_end.
func returnTestAttach(t *testing.T, bridge *acpBridge, hello acpWireMessage) []acpWireMessage {
	t.Helper()
	hello.Capabilities = append(hello.Capabilities,
		acpSharedAttachCapability, "transcript_tail", acpHistoryPagesCapability)
	hello.ReplayMode = "adaptive"
	peer, reader := attachTestClient(t, bridge, hello)
	var frames []acpWireMessage
	for {
		frames = append(frames, readTestAcpFrame(t, reader, peer))
		if frames[len(frames)-1].Type == "replay_end" {
			return frames
		}
	}
}

func returnTestBytes(frames []acpWireMessage) (bytes int) {
	for _, frame := range frames {
		if frame.Type == "output" {
			bytes += len(frame.Data)
		}
	}
	return bytes
}

func TestAcpRecentFromSaysWhereTheLastMegabyteStarts(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 8, 100*1024)
	if from := bridge.snapshot().RecentFrom; from != 0 {
		t.Fatalf("recentFrom = %d with less than 1 MB of output", from)
	}
	if data, _ := json.Marshal(bridge.snapshot()); strings.Contains(string(data), "recentFrom") {
		t.Fatalf("status = %s", data)
	}

	publishHistoryTurns(t, bridge, 8, 20, 100*1024)
	from := bridge.snapshot().RecentFrom
	missed := func(after uint64) (bytes int) {
		for _, event := range bridge.replay {
			if event.message.Sequence > after {
				bytes += event.bytes
			}
		}
		return bytes
	}
	// A client that has everything before from is sent at most 1 MB.
	if from == 0 || missed(from-1) > acpHistoryTailBytes || missed(from-2) <= acpHistoryTailBytes {
		t.Fatalf("recentFrom = %d: %d bytes come from there on, %d with the one before",
			from, missed(from-1), missed(from-2))
	}
}

func TestAcpRecentFromNeedsAnEndToTakeInstead(t *testing.T) {
	for _, test := range []struct {
		name   string
		change func(t *testing.T, bridge *acpBridge)
		undo   func(t *testing.T, bridge *acpBridge)
	}{
		{"part of the conversation is missing", func(_ *testing.T, bridge *acpBridge) {
			bridge.noteTranscriptLossLocked("root", nil)
		}, nil},
		{"the agent closed the session", func(_ *testing.T, bridge *acpBridge) {
			delete(bridge.openSessions, "root")
		}, nil},
		{"a load replays the conversation", func(t *testing.T, bridge *acpBridge) {
			trackTranscriptTestRequest(t, bridge,
				`{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root","cwd":"/"}}`)
		}, nil},
		{"a device may have run a command", func(t *testing.T, bridge *acpBridge) {
			publishTranscriptTest(t, bridge,
				`{"jsonrpc":"2.0","id":"term","method":"terminal/create","params":{"sessionId":"root","command":"make"}}`)
		}, func(_ *testing.T, bridge *acpBridge) {
			// The bridge can still list it when it has the answer.
			delete(bridge.pendingRequests, `"term"`)
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			bridge := newHistoryTestBridge(t)
			publishHistoryTurns(t, bridge, 0, 20, 100*1024)
			if bridge.snapshot().RecentFrom == 0 {
				t.Fatal("no recentFrom to begin with")
			}
			test.change(t, bridge)
			if from := bridge.snapshot().RecentFrom; from != 0 {
				t.Fatalf("recentFrom = %d", from)
			}
			if test.undo != nil {
				test.undo(t, bridge)
				if bridge.snapshot().RecentFrom == 0 {
					t.Fatal("no recentFrom afterwards")
				}
			}
		})
	}
}

func TestAcpReplacedAtSaysWhereTheConversationLastChangedBehindAView(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	expect := func(what string, want uint64) {
		t.Helper()
		if at := bridge.snapshot().ReplacedAt; at != want {
			t.Fatalf("replacedAt = %d after %s, want %d", at, what, want)
		}
	}
	publishHistoryTurns(t, bridge, 0, 8, 1024)
	publishHistoryCursors(t, bridge, 0, 8)
	expect("8 turns", 0)
	if data, _ := json.Marshal(bridge.snapshot()); strings.Contains(string(data), "replacedAt") {
		t.Fatalf("status = %s", data)
	}

	publishTranscriptTest(t, bridge, rewindTestRewound("c4"))
	rewound := bridge.nextSequence
	expect("a rewind", rewound)
	publishHistoryTurns(t, bridge, 8, 2, 1024)
	expect("more turns", rewound)

	load := func(sessionID string) (before uint64) {
		t.Helper()
		before = bridge.nextSequence
		trackTranscriptTestRequest(t, bridge, fmt.Sprintf(
			`{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":%q}}`, sessionID))
		publishTranscriptTest(t, bridge, sessionChunk(sessionID, "hello"))
		publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
		return before
	}
	load("other")
	bridge.sessionID = "root"
	expect("a load of another conversation", rewound)
	// A client that has all of the load has what replaced the conversation.
	expect("a load", load("root")+1)

	publishHistoryTurns(t, bridge, 10, 1, 1024)
	for range acpTranscriptEpochsMax {
		bridge.mu.Lock()
		bridge.beginEpochLocked(acpTranscriptEpoch{sessionID: "other"})
		bridge.mu.Unlock()
	}
	// That of the load is gone, so it can have been any of what came before.
	expect("many loads of another conversation", bridge.nextSequence)
}

func TestAcpTailBytesShortensTheEndThatAnAttachBrings(t *testing.T) {
	const turn = 10 * 1024
	for _, test := range []struct{ asked, want int }{
		{0, acpHistoryTailBytes},
		{-1, acpHistoryTailBytes},
		{128 * 1024, 128 * 1024},
		{1, acpHistoryTailMinBytes},
		{100 * acpHistoryTailBytes, acpHistoryTailBytes},
	} {
		t.Run(fmt.Sprint(test.asked), func(t *testing.T) {
			bridge := newHistoryTestBridge(t)
			want := publishHistoryTurns(t, bridge, 0, 400, turn)
			attach := attachHistoryTest(t, bridge, test.asked)
			// The bridge counts what it keeps beside the text too.
			if attach.bytes < test.want*9/10 || attach.bytes > test.want+2*turn {
				t.Fatalf("the attach sent %d bytes, want about %d", attach.bytes, test.want)
			}
			// The rest comes as the user scrolls, without a gap or a repeat.
			said := historyTestSaid(t, attach.frames)
			index := attach.anchorAt(t, acpHistoryAnchor{Prompt: said[0]})
			assertHistorySaid(t, append(attach.saidBefore(t, index), said...), want)
		})
	}
}

func TestAcpShortEndNeedsAllThatIsBeforeIt(t *testing.T) {
	for _, test := range []struct {
		asked int
		lost  bool
		want  []string
	}{
		{128 * 1024, false, []string{"root"}},
		{128 * 1024, true, nil},
		{0, true, []string{"root"}},
	} {
		t.Run(fmt.Sprintf("asked=%d lost=%v", test.asked, test.lost), func(t *testing.T) {
			bridge := newHistoryTestBridge(t)
			publishHistoryTurns(t, bridge, 0, 20, 100*1024)
			if bridge.snapshot().RecentFrom == 0 {
				t.Fatal("no recentFrom")
			}
			if test.lost {
				// After the client saw that status, before it attached.
				publishTranscriptTest(t, bridge,
					historyTestText("agent_message_chunk", "huge", strings.Repeat("x", acpTranscriptEntryMaxBytes)))
			}
			frames := returnTestAttach(t, bridge, acpWireMessage{TailBytes: test.asked})
			end := frames[len(frames)-1]
			if !slices.Equal(end.EarlierSessions, test.want) || len(end.WholeSessions) != 0 {
				t.Fatalf("earlier = %v, whole = %v, want %v and none", end.EarlierSessions, end.WholeSessions, test.want)
			}
		})
	}
}

func TestAcpReturnToTheEndLeavesTheOtherDeviceAlone(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	stays, stayed := attachTestClient(t, bridge, acpWireMessage{
		ClientToken: "tablet", DeviceLabel: "Tablet",
		LastAck: bridge.nextSequence, Capabilities: []string{acpSharedAttachCapability},
	})
	if hello := readTestAcpFrame(t, stayed, stays); hello.Type != "hello" || !hello.CanSend {
		t.Fatalf("hello = %#v", hello)
	}
	seen := make(chan uint64, 1000)
	go func() {
		defer close(seen)
		for {
			frame, err := readAcpWireFrame(stayed)
			if err != nil {
				return
			}
			if frame.Type == "output" && frame.Sequence != 0 {
				seen <- frame.Sequence
			}
		}
	}()
	first := bridge.nextSequence + 1
	publishHistoryTurns(t, bridge, 0, 20, 100*1024)
	publishTranscriptTest(t, bridge,
		`{"jsonrpc":"2.0","id":"may-i","method":"session/request_permission","params":{"sessionId":"root","options":[]}}`)

	// The phone, which has the start of the conversation, returns.
	frames := returnTestAttach(t, bridge, acpWireMessage{
		ClientToken: "phone", DeviceLabel: "Phone", TailBytes: 128 * 1024,
	})
	end := frames[len(frames)-1]
	if bytes := returnTestBytes(frames); bytes > 128*1024+200*1024 || !slices.Equal(end.EarlierSessions, []string{"root"}) {
		t.Fatalf("%d bytes, earlier = %v", bytes, end.EarlierSessions)
	}
	asked := 0
	for _, frame := range frames {
		if frame.Type == "pending" && strings.Contains(string(frame.Data), `"may-i"`) {
			asked++
		}
	}
	if asked != 1 {
		t.Fatalf("the phone was asked %d times", asked)
	}

	publishTranscriptTest(t, bridge, historyTestText("agent_message_chunk", "last", "both see this"))
	last := bridge.nextSequence
	for want := first; want <= last; want++ {
		if got, open := <-seen; !open || got != want {
			t.Fatalf("the tablet got %d (open: %v), want %d", got, open, want)
		}
	}
}
