package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type heldLoadProvider struct{ lines chan string }

func (p heldLoadProvider) Write(data []byte) (int, error) {
	if line := strings.TrimSpace(string(data)); line != "" {
		p.lines <- line
	}
	return len(data), nil
}

func (heldLoadProvider) Close() error { return nil }

// heldLoadTest is a view that asks for a load to be held, and its bridge.
type heldLoadTest struct {
	t      *testing.T
	bridge *acpBridge
	asked  chan string
	conn   net.Conn
	reader *bufio.Reader
}

func newHeldLoadTest(t *testing.T) *heldLoadTest {
	t.Helper()
	provider := heldLoadProvider{lines: make(chan string, 64)}
	bridge := newTestAcpBridge()
	bridge.stdin = provider
	// The tests that need a pause of the agent set their own.
	bridge.holdQuiet = time.Hour
	bridge.heldReplays = &atomic.Int64{}
	t.Cleanup(bridge.closeSpills)
	test := &heldLoadTest{t: t, bridge: bridge, asked: provider.lines}
	hello := test.attach(0)
	if !slices.Contains(hello.Capabilities, acpHeldLoadCapability) {
		t.Fatalf("hello capabilities = %v", hello.Capabilities)
	}
	if end := test.read(); end.Type != "replay_end" {
		t.Fatalf("frame = %+v, want replay_end", end)
	}
	return test
}

func (h *heldLoadTest) attach(lastAck uint64) acpWireMessage {
	h.t.Helper()
	return h.attachAs("adaptive", lastAck)
}

func (h *heldLoadTest) attachAs(mode string, lastAck uint64) acpWireMessage {
	h.t.Helper()
	h.conn, h.reader = attachTestClient(h.t, h.bridge, acpWireMessage{
		Capabilities: []string{
			acpWriterLeaseCapability, acpSharedAttachCapability,
			acpHistoryPagesCapability, "transcript_tail",
		},
		ClientToken: testTokenMac,
		ReplayMode:  mode,
		LastAck:     lastAck,
	})
	return h.read()
}

func (h *heldLoadTest) read() acpWireMessage {
	h.t.Helper()
	return readTestAcpFrame(h.t, h.reader, h.conn)
}

func (h *heldLoadTest) send(data string, hold int) {
	h.t.Helper()
	_ = h.conn.SetWriteDeadline(time.Now().Add(testHangGuard))
	if err := writeAcpWireFrame(h.conn, acpWireMessage{
		Version: acpBridgeProtocolVersion, Type: "input",
		Data: json.RawMessage(data), HoldReplay: hold,
	}); err != nil {
		h.t.Fatal(err)
	}
	select {
	case <-h.asked:
	case <-time.After(testHangGuard):
		h.t.Fatal("the provider was not asked")
	}
}

const heldLoadRequest = `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root","cwd":"/","mcpServers":[]}}`

func (h *heldLoadTest) load(hold int) {
	h.t.Helper()
	h.send(heldLoadRequest, hold)
}

func (h *heldLoadTest) answer() {
	h.t.Helper()
	publishTranscriptTest(h.t, h.bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
}

// readReplay reads output frames with consecutive sequences from first until
// the load's answer.
func (h *heldLoadTest) readReplay(first uint64) []json.RawMessage {
	h.t.Helper()
	var frames []json.RawMessage
	for sequence := first; ; sequence++ {
		frame := h.read()
		if frame.Type != "output" || frame.Sequence != sequence {
			h.t.Fatalf("frame = %s %d %s, want output %d", frame.Type, frame.Sequence, frame.Data, sequence)
		}
		if strings.Contains(string(frame.Data), `"id":"load"`) {
			if frame.Held != 0 {
				h.t.Fatal("a replay that was sent is marked as held")
			}
			return frames
		}
		frames = append(frames, frame.Data)
	}
}

func (h *heldLoadTest) readRelease(reason string) {
	h.t.Helper()
	if frame := h.read(); frame.Type != "hold" || frame.State != reason {
		h.t.Fatalf("frame = %s %q %d %s, want a hold that ends as %q",
			frame.Type, frame.State, frame.Sequence, frame.Data, reason)
	}
}

// useClock stops the bridge's clock. The returned function moves it on.
func (h *heldLoadTest) useClock() func(time.Duration) {
	now := time.Now()
	h.bridge.mu.Lock()
	h.bridge.now = func() time.Time { return now }
	h.bridge.mu.Unlock()
	return func(d time.Duration) {
		h.bridge.mu.Lock()
		now = now.Add(d)
		h.bridge.mu.Unlock()
	}
}

func (h *heldLoadTest) identity() string {
	return (&acpBridgeClient{token: testTokenMac}).identity()
}

// view returns the bridge's side of the view, and the load it has held.
func (h *heldLoadTest) view() (*acpBridgeClient, *acpLoadHold) {
	h.bridge.mu.Lock()
	defer h.bridge.mu.Unlock()
	for _, client := range h.bridge.clients {
		if client.token == testTokenMac {
			return client, client.hold
		}
	}
	return nil, nil
}

// leave closes the view's connection, and returns once the bridge noticed.
func (h *heldLoadTest) leave() {
	h.t.Helper()
	_ = h.conn.Close()
	h.until("the view is gone", func() bool {
		client, _ := h.view()
		return client == nil
	})
}

func (h *heldLoadTest) until(what string, done func() bool) {
	h.t.Helper()
	for deadline := time.Now().Add(testHangGuard); !done(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			h.t.Fatalf("waited in vain until %s", what)
		}
	}
}

func (h *heldLoadTest) readHeldAnswer() {
	h.t.Helper()
	if frame := h.read(); frame.Held == 0 || !strings.Contains(string(frame.Data), `"id":"load"`) {
		h.t.Fatalf("frame = %s %q %d %.80s, want the answer alone",
			frame.Type, frame.State, frame.Sequence, frame.Data)
	}
}

func TestAcpHeldLoadLeavesALongReplayOnTheHost(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64 * 1024)
	said := publishHistoryTurns(t, h.bridge, 0, 400, 8000)
	h.answer()

	answer := h.read()
	if answer.Type != "output" || answer.Sequence != 0 || answer.Held < 400*8000 {
		t.Fatalf("frame = %s %d held %d, want the answer alone", answer.Type, answer.Sequence, answer.Held)
	}
	_ = h.conn.Close()

	attach := attachHistoryTest(t, h.bridge)
	if !slices.Contains(attach.earlier, "root") {
		t.Fatalf("earlier sessions = %v", attach.earlier)
	}
	if attach.bytes > 3*acpHistoryTailBytes {
		t.Fatalf("the attach sent %d bytes", attach.bytes)
	}
	// The end and the pages before it are the whole conversation.
	tail := historyTestSaid(t, attach.frames)
	index := attach.anchorAt(t, acpHistoryAnchor{Prompt: tail[0]})
	assertHistorySaid(t, append(attach.saidBefore(t, index), tail...), said)
}

func TestAcpHeldLoadSendsAShortReplayAsEver(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(1 << 20)
	said := publishHistoryTurns(t, h.bridge, 0, 20, 100)
	h.answer()
	h.readRelease(acpHoldShort)
	if got := historyTestSaid(t, h.readReplay(1)); !slices.Equal(got, said) {
		t.Fatalf("replay said %q", got)
	}
	// What comes next arrives as it always does.
	publishTranscriptTest(t, h.bridge, historyTestText("agent_message_chunk", "later", "later"))
	if frame := h.read(); frame.Type != "output" || !strings.Contains(string(frame.Data), "later") {
		t.Fatalf("frame = %s %s", frame.Type, frame.Data)
	}
}

// The writer joins queued frames for a view without a lease, and would send a
// released hold among them as an empty one.
func TestAcpHeldLoadIsOnlyForAViewWithALease(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.leave()
	h.conn, h.reader = attachTestClient(t, h.bridge, acpWireMessage{
		Capabilities: []string{acpSharedAttachCapability, acpHistoryPagesCapability, "transcript_tail"},
		ClientToken:  testTokenMac,
		ReplayMode:   "adaptive",
	})
	for h.read().Type != "replay_end" {
	}
	h.load(1 << 20)
	if client, hold := h.view(); client == nil || client.leaseAware || hold != nil {
		t.Fatal("the load of a view without a lease is held")
	}
	said := publishHistoryTurns(t, h.bridge, 0, 20, 100)
	h.answer()
	if got := historyTestSaid(t, h.readReplay(1)); !slices.Equal(got, said) {
		t.Fatalf("replay said %q", got)
	}
}

// What the transcript cannot keep must reach the view, without a wait for the
// rest of the load.
func TestAcpHeldLoadSendsWhatTheTranscriptLeavesOut(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64 * 1024)
	publishHistoryTurns(t, h.bridge, 0, 30, 8000)
	publishTranscriptTest(t, h.bridge, historyTestText("agent_message_chunk", "big",
		strings.Repeat("x", acpTranscriptEntryMaxBytes)))
	h.readRelease(acpHoldLeftOut)
	go func() {
		publishHistoryTurns(t, h.bridge, 30, 30, 8000)
		h.answer()
	}()
	if frames := h.readReplay(1); len(frames) != 60*4+1 {
		t.Fatalf("the view got %d frames", len(frames))
	}
}

// Only once the load has ended is it known that the transcript names a place
// in the conversation that the view would not find.
func TestAcpHeldLoadSendsWhatTheTranscriptCannotPlace(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	publishTranscriptTest(t, h.bridge, historyTestUpdate("root", "cursor_update",
		`"cursorId":"c1","anchor":{"type":"agent_message","messageId":"gone","position":"after"},"capabilities":{"fork":{}}`))
	h.answer()
	h.readRelease(acpHoldLeftOut)
	if frames := h.readReplay(1); len(frames) != 10*4+1 {
		t.Fatalf("the view got %d frames", len(frames))
	}
}

// heldLoadNotifications are what an attach does not bring by itself.
var heldLoadNotifications = []string{
	historyTestUpdate("root", "state_update", `"state":"running"`),
	historyTestUpdate("root", "notice", `"message":"hello"`),
	`{"jsonrpc":"2.0","method":"_auth/status_update","params":{"status":"ok"}}`,
}

// What the transcript has no place for comes with the next attach, each time
// until the view has it.
func TestAcpHeldLoadPutsNotificationsAside(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64)
	publishTranscriptTest(t, h.bridge, heldLoadNotifications[0])
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	publishTranscriptTest(t, h.bridge, heldLoadNotifications[1])
	h.answer()
	if frame := h.read(); frame.Held == 0 {
		t.Fatalf("frame = %+v, want the answer alone", frame)
	}
	// After the answer, and before the view is back.
	publishTranscriptTest(t, h.bridge, heldLoadNotifications[2])
	asides := func() (data []string) {
		_ = h.conn.Close()
		h.attachAs("pending", 0)
		for {
			switch frame := h.read(); frame.Type {
			case "output":
				if frame.Sequence != 0 {
					t.Fatalf("frame = %+v", frame)
				}
				data = append(data, string(frame.Data))
			case "replay_end":
				return data
			}
		}
	}
	for range 2 {
		if got := asides(); !slices.Equal(got, heldLoadNotifications) {
			t.Fatalf("the attach brought %q", got)
		}
	}
	ackShared(t, h.bridge, h.conn, testTokenMac, 10*4+4)
	if got := asides(); len(got) != 0 {
		t.Fatalf("the attach brought %q again", got)
	}
}

func TestAcpHeldLoadSendsNotificationsOfAShortReplayInPlace(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(1 << 20)
	publishHistoryTurns(t, h.bridge, 0, 1, 100)
	publishTranscriptTest(t, h.bridge, heldLoadNotifications[1])
	publishHistoryTurns(t, h.bridge, 1, 1, 100)
	h.answer()
	h.readRelease(acpHoldShort)
	if frames := h.readReplay(1); len(frames) != 9 || string(frames[4]) != heldLoadNotifications[1] {
		t.Fatalf("the view got %q", frames)
	}
}

// Whatever else is not part of the replay ends the hold.
func TestAcpHeldLoadEndsWithOtherOutput(t *testing.T) {
	t.Parallel()
	for name, other := range map[string]string{
		"request": `{"jsonrpc":"2.0","id":"ask","method":"session/request_permission","params":{"sessionId":"root","options":[]}}`,
		"session": historyTestUpdate("other", "agent_message_chunk", `"messageId":"o","content":{"type":"text","text":"hi"}`),
		"flood": fmt.Sprintf(`{"jsonrpc":"2.0","method":"_x/update","params":{"text":%q}}`,
			strings.Repeat("x", acpHoldAsideMaxBytes)),
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h := newHeldLoadTest(t)
			h.load(64)
			publishHistoryTurns(t, h.bridge, 0, 10, 100)
			publishTranscriptTest(t, h.bridge, other)
			h.readRelease(acpHoldOther)
			publishHistoryTurns(t, h.bridge, 10, 10, 100)
			h.answer()
			frames := h.readReplay(1)
			if len(frames) != 20*4+1 || string(frames[10*4]) != other {
				t.Fatalf("the view got %d frames, the 41st %s", len(frames), frames[min(10*4, len(frames)-1)])
			}
		})
	}
}

func TestAcpHeldLoadEndsWithAnotherRequest(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	h.send(`{"jsonrpc":"2.0","id":"mode","method":"session/set_mode","params":{"sessionId":"root","modeId":"plan"}}`, 0)
	h.readRelease(acpHoldRequest)
	publishTranscriptTest(t, h.bridge, `{"jsonrpc":"2.0","id":"mode","result":{}}`)
	h.answer()
	frames := h.readReplay(1)
	if len(frames) != 10*4+1 || !strings.Contains(string(frames[10*4]), `"id":"mode"`) {
		t.Fatalf("the view got %d frames", len(frames))
	}
}

// Nor is a load held while something else is on its way to the view.
func TestAcpHeldLoadNeedsAnIdleAgent(t *testing.T) {
	t.Parallel()
	for name, begin := range map[string]func(h *heldLoadTest){
		"turn": func(h *heldLoadTest) {
			h.send(`{"jsonrpc":"2.0","id":"turn","method":"session/prompt","params":{"sessionId":"other","prompt":[]}}`, 0)
		},
		"question": func(h *heldLoadTest) {
			publishTranscriptTest(t, h.bridge,
				`{"jsonrpc":"2.0","id":"ask","method":"session/request_permission","params":{"sessionId":"other","options":[]}}`)
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h := newHeldLoadTest(t)
			begin(h)
			if frame := h.read(); frame.Sequence != 1 {
				t.Fatalf("frame = %+v", frame)
			}
			h.load(64)
			publishHistoryTurns(t, h.bridge, 0, 10, 100)
			h.answer()
			if frames := h.readReplay(2); len(frames) != 10*4 {
				t.Fatalf("the view got %d frames", len(frames))
			}
		})
	}
}

// The app asks about the account by itself, also around a load. That is the
// question, and the agent's answer to it.
func accountQuestion(method string) string {
	return fmt.Sprintf(`{"jsonrpc":"2.0","id":"account","method":%q,"params":{}}`, method)
}

const accountAnswer = `{"jsonrpc":"2.0","id":"account","result":{"state":"known"}}`

// readAttach reads what an attach brings, up to its end. It returns what came
// without a place in the sequence.
func (h *heldLoadTest) readAttach() (asides []string) {
	h.t.Helper()
	for {
		switch frame := h.read(); {
		case frame.Type == "replay_end":
			return asides
		case frame.Type == "output" && frame.Sequence == 0:
			asides = append(asides, string(frame.Data))
		}
	}
}

// A question about the account does not keep a load from being held, and its
// answer comes once, whenever the agent gives it.
func TestAcpHeldLoadGoesOnBesideAnAccountQuestion(t *testing.T) {
	t.Parallel()
	// The view has one event before the load, whose answer is the last.
	const last = 1 + 20*4 + 1
	for _, method := range []string{"auth/status", "quota/status"} {
		for _, asked := range []string{"before", "during", "after"} {
			for _, answered := range []string{"held", "between", "attaching", "back", "never"} {
				if asked == "after" && answered == "held" {
					continue
				}
				t.Run(method+" "+asked+" "+answered, func(t *testing.T) {
					t.Parallel()
					h := newHeldLoadTest(t)
					publishTranscriptTest(t, h.bridge, `{"jsonrpc":"2.0","method":"_hello","params":{}}`)
					_ = h.read()
					high := uint64(last)
					now := func(when string) {
						if when == asked {
							h.send(accountQuestion(method), 0)
						}
						if when == answered {
							publishTranscriptTest(t, h.bridge, accountAnswer)
							high++
						}
					}
					now("before")
					h.load(64)
					publishHistoryTurns(t, h.bridge, 0, 10, 100)
					now("during")
					now("held")
					publishHistoryTurns(t, h.bridge, 10, 10, 100)
					h.answer()
					h.readHeldAnswer()
					now("after")
					now("between")

					// The first attach is lost before its end.
					h.leave()
					if hello := h.attachAs(acpReplayModeHeld, 1); hello.ReplayMode != "pending" {
						t.Fatalf("replay mode = %q", hello.ReplayMode)
					}
					now("attaching")
					h.leave()
					if hello := h.attachAs(acpReplayModeHeld, 1); hello.ReplayMode != "pending" {
						t.Fatalf("replay mode = %q", hello.ReplayMode)
					}
					var want []string
					if answered != "back" && answered != "never" {
						want = []string{accountAnswer}
					}
					if got := h.readAttach(); !slices.Equal(got, want) {
						t.Fatalf("the attach brought %q, want %q", got, want)
					}
					// The view has all until now. It loses the connection once
					// more, with what is on its way.
					has := high
					now("back")
					h.leave()
					h.attach(has)
					if answered == "back" {
						if frame := h.read(); frame.Sequence != high || string(frame.Data) != accountAnswer {
							t.Fatalf("frame = %d %s", frame.Sequence, frame.Data)
						}
					}
					publishTranscriptTest(t, h.bridge, heldLoadNotifications[2])
					if frame := h.read(); frame.Sequence != high+1 || string(frame.Data) != heldLoadNotifications[2] {
						t.Fatalf("frame = %d %s", frame.Sequence, frame.Data)
					}
					h.bridge.mu.Lock()
					defer h.bridge.mu.Unlock()
					if open := len(h.bridge.accountQuestions); open > 0 && answered != "never" {
						t.Fatalf("%d answered questions are still open", open)
					}
				})
			}
		}
	}
}

// With an answer that is no answer, or that there is no room for, the view is
// sent the load, and the answer in its place.
func TestAcpHeldLoadSendsAnAccountAnswerItCannotKeep(t *testing.T) {
	t.Parallel()
	for name, answer := range map[string]string{
		"error": `{"jsonrpc":"2.0","id":"account","error":{"code":-32000,"message":"signed out"}}`,
		"large": fmt.Sprintf(`{"jsonrpc":"2.0","id":"account","result":{"text":%q}}`,
			strings.Repeat("x", acpHoldAsideMaxBytes)),
	} {
		t.Run(name+" while held", func(t *testing.T) {
			t.Parallel()
			h := newHeldLoadTest(t)
			h.send(accountQuestion("auth/status"), 0)
			h.load(64)
			publishHistoryTurns(t, h.bridge, 0, 10, 100)
			publishTranscriptTest(t, h.bridge, answer)
			h.readRelease(acpHoldOther)
			publishHistoryTurns(t, h.bridge, 10, 10, 100)
			h.answer()
			frames := h.readReplay(1)
			if len(frames) != 20*4+1 || string(frames[10*4]) != answer {
				t.Fatalf("the view got %d frames", len(frames))
			}
		})
		t.Run(name+" before the view is back", func(t *testing.T) {
			t.Parallel()
			h := answeredHeldLoad(t)
			h.send(accountQuestion("auth/status"), 0)
			publishTranscriptTest(t, h.bridge, answer)
			h.leave()
			if hello := h.attachAs(acpReplayModeHeld, 1); hello.ReplayMode != "" {
				t.Fatalf("replay mode = %q", hello.ReplayMode)
			}
			if frames := h.readReplay(2); len(frames) != 10*4 {
				t.Fatalf("the view got %d frames", len(frames))
			}
			if frame := h.read(); string(frame.Data) != answer {
				t.Fatalf("frame = %.80s", frame.Data)
			}
		})
	}
}

// The view attaches with another connection that drops while its load is held.
func TestAcpHeldLoadLosesNoAccountAnswerWithTheConnection(t *testing.T) {
	t.Parallel()
	for _, answered := range []string{"held", "away"} {
		t.Run(answered, func(t *testing.T) {
			t.Parallel()
			h := newHeldLoadTest(t)
			publishTranscriptTest(t, h.bridge, `{"jsonrpc":"2.0","method":"_hello","params":{}}`)
			_ = h.read()
			h.send(accountQuestion("auth/status"), 0)
			h.load(64)
			publishHistoryTurns(t, h.bridge, 0, 10, 100)
			if answered == "held" {
				publishTranscriptTest(t, h.bridge, accountAnswer)
			}
			h.leave()
			if answered == "away" {
				publishTranscriptTest(t, h.bridge, accountAnswer)
			}
			h.answer()
			h.attach(1)
			frames := h.readReplay(2)
			if len(frames) != 10*4+1 || string(frames[10*4]) != accountAnswer {
				t.Fatalf("the view got %d frames", len(frames))
			}
		})
	}
}

// The question is the view's own, and one of these two.
func TestAcpHeldLoadEndsWithTheQuestionOfAnother(t *testing.T) {
	t.Parallel()
	ask := func(t *testing.T, h *heldLoadTest) {
		t.Helper()
		other, reader := attachTestClient(t, h.bridge, acpWireMessage{
			Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
			ClientToken:  testTokenIPhone,
			ReplayMode:   "pending",
		})
		if frame := readTestAcpFrame(t, reader, other); frame.Type != "hello" {
			t.Fatalf("frame = %+v", frame)
		}
		if err := writeAcpWireFrame(other, acpWireMessage{
			Version: acpBridgeProtocolVersion, Type: "input",
			Data: json.RawMessage(accountQuestion("auth/status")),
		}); err != nil {
			t.Fatal(err)
		}
		<-h.asked
	}
	t.Run("before the load", func(t *testing.T) {
		t.Parallel()
		h := newHeldLoadTest(t)
		ask(t, h)
		h.load(64)
		publishHistoryTurns(t, h.bridge, 0, 10, 100)
		h.answer()
		if frames := h.readReplay(1); len(frames) != 10*4 {
			t.Fatalf("the view got %d frames", len(frames))
		}
	})
	t.Run("during the load", func(t *testing.T) {
		t.Parallel()
		h := newHeldLoadTest(t)
		h.load(64)
		publishHistoryTurns(t, h.bridge, 0, 10, 100)
		ask(t, h)
		publishTranscriptTest(t, h.bridge, accountAnswer)
		h.readRelease(acpHoldOther)
		h.answer()
		if frames := h.readReplay(1); len(frames) != 10*4+1 {
			t.Fatalf("the view got %d frames", len(frames))
		}
	})
	t.Run("another method", func(t *testing.T) {
		t.Parallel()
		h := newHeldLoadTest(t)
		h.send(accountQuestion("auth/status/all"), 0)
		h.load(64)
		publishHistoryTurns(t, h.bridge, 0, 10, 100)
		h.answer()
		if frames := h.readReplay(1); len(frames) != 10*4 {
			t.Fatalf("the view got %d frames", len(frames))
		}
	})
	t.Run("the same id again", func(t *testing.T) {
		t.Parallel()
		h := newHeldLoadTest(t)
		h.send(accountQuestion("auth/status"), 0)
		h.send(accountQuestion("session/list"), 0)
		h.load(64)
		publishHistoryTurns(t, h.bridge, 0, 10, 100)
		h.answer()
		if frames := h.readReplay(1); len(frames) != 10*4 {
			t.Fatalf("the view got %d frames", len(frames))
		}
	})
}

func TestAcpHeldLoadThatFailsIsSentAsEver(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	publishTranscriptTest(t, h.bridge, `{"jsonrpc":"2.0","id":"load","error":{"code":-32603,"message":"no"}}`)
	h.readRelease(acpHoldFailed)
	if frames := h.readReplay(1); len(frames) != 10*4 {
		t.Fatalf("the view got %d frames", len(frames))
	}
}

// A bridge that no longer has all it held says so.
func TestAcpHeldLoadTellsOfAGap(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	h.bridge.mu.Lock()
	h.bridge.replay = h.bridge.replay[4:]
	h.bridge.mu.Unlock()
	publishTranscriptTest(t, h.bridge, `{"jsonrpc":"2.0","id":"load","error":{"code":-32603,"message":"no"}}`)
	_ = h.conn.SetReadDeadline(time.Now().Add(testHangGuard))
	if line, err := h.reader.ReadString('\n'); err != io.EOF {
		t.Fatalf("the view got %q, %v", line, err)
	}
	if hello := h.attachAs("", 0); hello.Type != "hello" {
		t.Fatalf("frame = %+v", hello)
	}
	if frame := h.read(); frame.Type != "overflow" {
		t.Fatalf("frame = %+v, want an overflow", frame)
	}
}

// The bridge retains only the end of a very long replay. A view that then has
// to be sent it resumes, is told of the gap, and gets the end with all that
// came with it. The transcript still has the whole conversation.
func TestAcpHeldLoadTooLongToSendAll(t *testing.T) {
	t.Parallel()
	const messages = 60
	h := newHeldLoadTest(t)
	h.load(64)
	for index := range messages {
		publishTranscriptTest(t, h.bridge, historyTestText("agent_message_chunk", fmt.Sprintf("a%d", index),
			strings.Repeat("x", acpReplayMaxBytes/50)))
	}
	if _, hold := h.view(); hold == nil {
		t.Fatal("the hold ended by itself")
	}
	publishTranscriptTest(t, h.bridge, heldLoadQuestion)
	h.until("the view is let go", func() bool {
		client, _ := h.view()
		return client == nil
	})
	if hello := h.attachAs("", 0); hello.ReplayMode != "" {
		t.Fatalf("replay mode = %q", hello.ReplayMode)
	}
	gap := h.read()
	if gap.Type != "overflow" || gap.RetainedFrom <= 1 || gap.RetainedFrom > messages/2 {
		t.Fatalf("frame = %s %d, want an overflow", gap.Type, gap.RetainedFrom)
	}
	go h.answer()
	frames := h.readReplay(gap.RetainedFrom)
	if want := messages + 2 - int(gap.RetainedFrom); len(frames) != want ||
		string(frames[want-1]) != heldLoadQuestion {
		t.Fatalf("the view got %d frames, want %d", len(frames), want)
	}
	h.bridge.mu.Lock()
	defer h.bridge.mu.Unlock()
	if whole := h.bridge.wholeSessionsLocked(); !slices.Equal(whole, []string{"root"}) {
		t.Fatalf("whole sessions = %q", whole)
	}
	if held := h.bridge.heldReplays.Load(); held != 0 {
		t.Fatalf("%d bytes still count as held", held)
	}
}

// An app that does not ask gets every load in full, however long.
func TestAcpHeldLoadIsOnlyForAViewThatAsks(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(0)
	go func() {
		publishHistoryTurns(t, h.bridge, 0, 100, 8000)
		h.answer()
	}()
	if frames := h.readReplay(1); len(frames) != 100*4 {
		t.Fatalf("the view got %d frames", len(frames))
	}
}

func TestAcpHeldLoadTellsThatItGoesOn(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	pass := h.useClock()
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 5, 100)
	pass(acpHoldNoticeInterval)
	publishHistoryTurns(t, h.bridge, 5, 5, 100)
	pass(acpHoldNoticeInterval)
	publishHistoryTurns(t, h.bridge, 10, 5, 100)
	h.answer()
	// One for each interval, however much the agent sent in it.
	for range 2 {
		if frame := h.read(); frame.Type != "hold" || frame.State != "" || frame.Sequence != 0 || frame.Held == 0 {
			t.Fatalf("frame = %+v, want a notice", frame)
		}
	}
	h.readHeldAnswer()
}

const heldLoadQuestion = `{"jsonrpc":"2.0","id":"ask","method":"session/request_permission","params":{"sessionId":"root","options":[]}}`

// An agent may answer long after it has sent a short conversation. The view
// does not wait for that, and gets the rest as it comes.
func TestAcpHeldLoadIsSentOnceTheAgentPauses(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.bridge.holdQuiet = 10 * time.Millisecond
	h.load(1 << 20)
	publishHistoryTurns(t, h.bridge, 0, 5, 100)
	publishTranscriptTest(t, h.bridge, heldLoadNotifications[1])
	h.readRelease(acpHoldSlow)
	publishTranscriptTest(t, h.bridge, heldLoadQuestion)
	publishHistoryTurns(t, h.bridge, 5, 5, 100)
	h.answer()
	frames := h.readReplay(1)
	if len(frames) != 10*4+2 || string(frames[5*4]) != heldLoadNotifications[1] ||
		string(frames[5*4+1]) != heldLoadQuestion {
		t.Fatalf("the view got %q", frames)
	}
	if held := h.bridge.heldReplays.Load(); held != 0 {
		t.Fatalf("%d bytes still count as held", held)
	}
}

// One that is still sending does not count as one that paused, nor does one
// that has sent more than the view wants.
func TestAcpHeldLoadWaitsForAPauseOfAShortReplay(t *testing.T) {
	t.Parallel()
	for name, test := range map[string]struct {
		limit, steps int
		held         bool
	}{
		"sends":  {limit: 1 << 20, steps: 3, held: true},
		"pauses": {limit: 1 << 20, steps: 4},
		"long":   {limit: 64, steps: 4, held: true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h := newHeldLoadTest(t)
			h.bridge.holdQuiet = acpHoldPatience
			pass := h.useClock()
			h.load(test.limit)
			publishHistoryTurns(t, h.bridge, 0, 1, 100)
			pass(acpHoldPatience / 2)
			publishHistoryTurns(t, h.bridge, 1, 1, 100)
			client, hold := h.view()
			for range test.steps {
				pass(h.bridge.holdQuiet / 4)
			}
			h.bridge.watchHold(client, hold)
			if _, now := h.view(); (now != nil) != test.held {
				t.Fatalf("held = %t", now != nil)
			}
		})
	}
}

// An agent that sends little by little is not held for long.
func TestAcpHeldLoadIsSentWhenTheAgentIsSlow(t *testing.T) {
	t.Parallel()
	const step = 100 * time.Millisecond
	h := newHeldLoadTest(t)
	pass := h.useClock()
	h.load(1 << 20)
	// What comes before the conversation does not count.
	publishTranscriptTest(t, h.bridge, heldLoadNotifications[0])
	pass(time.Minute)
	for turn := range 20 {
		publishHistoryTurns(t, h.bridge, turn, 1, 100)
		if _, hold := h.view(); (hold != nil) != (time.Duration(turn)*step < acpHoldPatience) {
			t.Fatalf("held = %t after %v", hold != nil, time.Duration(turn)*step)
		}
		pass(step)
	}
	h.answer()
	if frame := h.read(); frame.Type != "hold" || frame.State != "" {
		t.Fatalf("frame = %+v, want a notice", frame)
	}
	h.readRelease(acpHoldSlow)
	if frames := h.readReplay(1); len(frames) != 1+20*4 {
		t.Fatalf("the view got %d frames", len(frames))
	}
}

func TestAcpHeldLoadThatGetsLongAtTheLastMoment(t *testing.T) {
	t.Parallel()
	for name, late := range map[string]bool{"in time": false, "too late": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h := newHeldLoadTest(t)
			pass := h.useClock()
			h.load(64 * 1024)
			publishHistoryTurns(t, h.bridge, 0, 10, 100)
			pass(acpHoldPatience - 1)
			if late {
				pass(1)
			}
			publishHistoryTurns(t, h.bridge, 10, 1, 64*1024)
			pass(1)
			publishHistoryTurns(t, h.bridge, 11, 10, 100)
			h.answer()
			if !late {
				h.readHeldAnswer()
				return
			}
			h.readRelease(acpHoldSlow)
			if frames := h.readReplay(1); len(frames) != 21*4 {
				t.Fatalf("the view got %d frames", len(frames))
			}
		})
	}
}

func TestAcpHeldLoadEndsWithTheAgent(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	h.bridge.publish("state", nil, "exited", nil)
	h.readRelease(acpHoldOther)
	for sequence := range uint64(10 * 4) {
		if frame := h.read(); frame.Type != "output" || frame.Sequence != sequence+1 {
			t.Fatalf("frame = %+v, want output %d", frame, sequence+1)
		}
	}
	if frame := h.read(); frame.Type != "state" || frame.State != "exited" {
		t.Fatalf("frame = %+v, want the end of the agent", frame)
	}
	if held := h.bridge.heldReplays.Load(); held != 0 {
		t.Fatalf("%d bytes still count as held", held)
	}
}

// A view that goes away while its load is held leaves nothing behind.
func TestAcpHeldLoadEndsWithItsView(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	pass := h.useClock()
	h.load(1 << 20)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	client, hold := h.view()
	if h.bridge.heldReplays.Load() == 0 {
		t.Fatal("nothing counts as held")
	}
	h.leave()
	pass(h.bridge.holdQuiet)
	h.bridge.watchHold(client, hold)
	if held := h.bridge.heldReplays.Load(); held != 0 {
		t.Fatalf("%d bytes still count as held", held)
	}
	h.attach(0)
	for h.read().Type != "replay_end" {
	}
}

// What a second device sees of a load does not depend on whether the first
// has it held, however that ends.
func TestAcpHeldLoadShowsAnotherDeviceTheSame(t *testing.T) {
	t.Parallel()
	seen := func(limit int, slow bool) (frames []string) {
		h := newHeldLoadTest(t)
		pass := h.useClock()
		h.load(limit)
		publishHistoryTurns(t, h.bridge, 0, 10, 100)
		other, reader := attachTestClient(t, h.bridge, acpWireMessage{
			Capabilities: []string{
				acpWriterLeaseCapability, acpSharedAttachCapability,
				acpHistoryPagesCapability, "transcript_tail",
			},
			ClientToken: testTokenIPhone,
			ReplayMode:  "adaptive",
		})
		read := func() acpWireMessage { return readTestAcpFrame(t, reader, other) }
		for end := false; !end; {
			frame := read()
			frame.Bridge, frame.ClientID = nil, ""
			end = frame.Type == "replay_end"
			frames = append(frames, fmt.Sprintf("%+v", frame))
		}
		if slow {
			pass(acpHoldPatience)
		}
		publishHistoryTurns(t, h.bridge, 10, 10, 100)
		h.answer()
		publishTranscriptTest(t, h.bridge, historyTestText("agent_message_chunk", "new", "new"))
		for range 10*4 + 2 {
			frames = append(frames, fmt.Sprintf("%+v", read()))
		}
		return frames
	}
	today := seen(0, false)
	for name, got := range map[string][]string{
		"long": seen(64, false), "short": seen(1<<20, false), "slow": seen(1<<20, true),
	} {
		if !slices.Equal(got, today) {
			t.Errorf("%s: the other device got\n%s\nwant\n%s", name,
				strings.Join(got, "\n"), strings.Join(today, "\n"))
		}
	}
}

// The loads that a process holds at the same time share one bound. One that
// finds no room is sent as ever.
func TestAcpHeldLoadsShareABound(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	const others = acpHeldReplaysMaxBytes - 100_000
	h.bridge.heldReplays.Store(others)
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 1000)
	if _, hold := h.view(); hold == nil {
		t.Fatal("the hold ended though there was room")
	}
	publishHistoryTurns(t, h.bridge, 10, 100, 1000)
	h.readRelease(acpHoldMemory)
	if held := h.bridge.heldReplays.Load(); held != others {
		t.Fatalf("%d bytes count as held besides the %d of others", held-others, others)
	}
	h.answer()
	if frames := h.readReplay(1); len(frames) != 110*4 {
		t.Fatalf("the view got %d frames", len(frames))
	}
}

// answered returns a view that has the answer to a held load, and had one
// event before it.
func answeredHeldLoad(t *testing.T) *heldLoadTest {
	t.Helper()
	h := newHeldLoadTest(t)
	publishTranscriptTest(t, h.bridge, `{"jsonrpc":"2.0","method":"_hello","params":{}}`)
	_ = h.read()
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	h.answer()
	h.readHeldAnswer()
	return h
}

// The view says where it was when it comes back for the end of the
// conversation. The bridge brings that only if nothing is missing then.
func TestAcpHeldLoadAnsweredBringsAllOrTheEnd(t *testing.T) {
	t.Parallel()
	const last = 1 + 10*4 + 1
	big := historyTestText("agent_message_chunk", "big", strings.Repeat("x", acpTranscriptEntryMaxBytes))
	flood := fmt.Sprintf(`{"jsonrpc":"2.0","method":"_x/update","params":{"text":%q}}`,
		strings.Repeat("x", acpHoldAsideMaxBytes/2))
	for name, test := range map[string]struct {
		after []string
		then  func(h *heldLoadTest)
		end   bool
	}{
		"nothing":      {end: true},
		"notification": {after: heldLoadNotifications[2:], end: true},
		"message":      {after: []string{historyTestText("agent_message_chunk", "new", "new")}, end: true},
		"flood":        {after: []string{flood, flood, heldLoadNotifications[2]}},
		"too large":    {after: []string{big, historyTestText("agent_message_chunk", "new", "new")}},
		"much later": {then: func(h *heldLoadTest) {
			h.bridge.mu.Lock()
			h.bridge.asides[h.identity()].expiry.Reset(0)
			h.bridge.mu.Unlock()
			h.until("the view is given up", func() bool {
				h.bridge.mu.Lock()
				defer h.bridge.mu.Unlock()
				return len(h.bridge.asides) == 0
			})
		}},
		"flood and a gap": {after: []string{flood, flood}, end: true, then: func(h *heldLoadTest) {
			h.bridge.mu.Lock()
			h.bridge.replay = h.bridge.replay[4:]
			h.bridge.mu.Unlock()
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			h := answeredHeldLoad(t)
			for _, data := range test.after {
				publishTranscriptTest(t, h.bridge, data)
			}
			h.leave()
			if h.bridge.heldReplays.Load() == 0 {
				t.Fatal("nothing counts as held before the view is back")
			}
			if test.then != nil {
				test.then(h)
			}
			hello := h.attachAs(acpReplayModeHeld, 1)
			if end := hello.ReplayMode == "pending"; end != test.end {
				t.Fatalf("replay mode = %q", hello.ReplayMode)
			}
			if test.end {
				for h.read().Type != "replay_end" {
				}
			} else {
				if frames := h.readReplay(2); len(frames) != 10*4 {
					t.Fatalf("the view got %d frames", len(frames))
				}
				for index, data := range test.after {
					frame := h.read()
					if frame.Sequence != last+1+uint64(index) || string(frame.Data) != data {
						t.Fatalf("frame = %d %.80s, want %.80s", frame.Sequence, frame.Data, data)
					}
				}
			}
			ackShared(t, h.bridge, h.conn, testTokenMac, last+uint64(len(test.after)))
			if held := h.bridge.heldReplays.Load(); held != 0 || len(h.bridge.asides) != 0 {
				t.Fatalf("%d bytes still count as held, for %d views", held, len(h.bridge.asides))
			}
		})
	}
}

// A bridge that ends holds nothing, whoever was still to come back.
func TestAcpHeldLoadEndsWithTheBridge(t *testing.T) {
	t.Parallel()
	for name, h := range map[string]*heldLoadTest{"answered": answeredHeldLoad(t), "held": newHeldLoadTest(t)} {
		if name == "held" {
			h.load(64)
			publishHistoryTurns(t, h.bridge, 0, 10, 100)
		}
		if h.bridge.heldReplays.Load() == 0 {
			t.Fatalf("%s: nothing counts as held", name)
		}
		h.bridge.beginStop()
		if held := h.bridge.heldReplays.Load(); held != 0 {
			t.Fatalf("%s: %d bytes still count as held", name, held)
		}
	}
}

// A view that loses its connection while its load is held resumes where it
// was, and gets the load as ever.
func TestAcpHeldLoadSurvivesALostConnection(t *testing.T) {
	t.Parallel()
	for _, answered := range []bool{false, true} {
		t.Run(fmt.Sprint(answered), func(t *testing.T) {
			t.Parallel()
			h := newHeldLoadTest(t)
			publishTranscriptTest(t, h.bridge, `{"jsonrpc":"2.0","method":"_hello","params":{}}`)
			if frame := h.read(); frame.Sequence != 1 {
				t.Fatalf("frame = %+v", frame)
			}
			h.load(64)
			publishHistoryTurns(t, h.bridge, 0, 10, 100)
			if answered {
				h.answer()
				if frame := h.read(); frame.Held == 0 {
					t.Fatalf("frame = %+v, want the answer alone", frame)
				}
			}
			_ = h.conn.Close()
			h.attach(1)
			if !answered {
				publishHistoryTurns(t, h.bridge, 10, 10, 100)
				h.answer()
			}
			want := 10 * 4
			if !answered {
				want = 20 * 4
			}
			if frames := h.readReplay(2); len(frames) != want {
				t.Fatalf("the view got %d frames", len(frames))
			}
		})
	}
}

// Another device that shares the chat is sent what it is sent today.
func TestAcpHeldLoadLeavesOtherDevicesAlone(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	other, reader := attachTestClient(t, h.bridge, acpWireMessage{
		Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
		ClientToken:  testTokenIPhone,
	})
	if frame := readTestAcpFrame(t, reader, other); frame.Type != "hello" {
		t.Fatalf("frame = %+v", frame)
	}
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	h.answer()
	if frame := h.read(); frame.Held == 0 {
		t.Fatalf("frame = %+v, want the answer alone", frame)
	}
	for sequence := range uint64(10 * 4) {
		readSharedPassive(t, reader, other, sequence+1)
	}
	readSharedOutput(t, reader, other, 10*4+1)
	publishTranscriptTest(t, h.bridge, historyTestText("agent_message_chunk", "new", "new"))
	readSharedOutput(t, reader, other, 10*4+2)
}

// The host has what is held besides what it keeps anyway, and no longer than
// until the view is back.
func TestAcpHeldLoadIsDroppedOnceTheViewIsBack(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64 * 1024)
	publishHistoryTurns(t, h.bridge, 0, 1000, 8000)
	h.answer()
	if frame := h.read(); frame.Held == 0 {
		t.Fatalf("frame = %+v, want the answer alone", frame)
	}
	_ = h.conn.Close()
	h.attachAs("pending", 0)
	for h.read().Type != "replay_end" {
	}
	if err := writeAcpWireFrame(h.conn, acpWireMessage{
		Version: acpBridgeProtocolVersion, Type: "ack", Ack: 1000*4 + 1,
	}); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(testHangGuard)
	for {
		h.bridge.mu.Lock()
		bytes, readers := h.bridge.replayBytes, h.bridge.replayReaders
		h.bridge.mu.Unlock()
		if bytes <= acpAckedReplayKeepBytes && readers == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the replay still takes %d bytes, with %d readers", bytes, readers)
		}
		time.Sleep(time.Millisecond)
	}
}

// A view that goes away while it is sent what was held lets go of it.
func TestAcpHeldLoadIsReleasedToAViewThatLeaves(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(1 << 20)
	publishHistoryTurns(t, h.bridge, 0, 100, 1000)
	h.answer()
	h.readRelease(acpHoldShort)
	_ = h.read()
	_ = h.conn.Close()
	deadline := time.Now().Add(testHangGuard)
	for {
		h.bridge.mu.Lock()
		readers, clients := h.bridge.replayReaders, len(h.bridge.clients)
		h.bridge.mu.Unlock()
		if readers == 0 && clients == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d readers and %d clients are left", readers, clients)
		}
		time.Sleep(time.Millisecond)
	}
}

// Two devices that load the same chat cannot tell their replays apart.
func TestAcpHeldLoadEndsWithASecondLoadOfTheChat(t *testing.T) {
	t.Parallel()
	h := newHeldLoadTest(t)
	h.load(64)
	publishHistoryTurns(t, h.bridge, 0, 10, 100)
	other, reader := attachTestClient(t, h.bridge, acpWireMessage{
		Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
		ClientToken:  testTokenIPhone,
		ReplayMode:   "pending",
	})
	if frame := readTestAcpFrame(t, reader, other); frame.Type != "hello" {
		t.Fatalf("frame = %+v", frame)
	}
	if err := writeAcpWireFrame(other, acpWireMessage{
		Version: acpBridgeProtocolVersion, Type: "input",
		Data: json.RawMessage(strings.Replace(heldLoadRequest, `"load"`, `"load2"`, 1)),
	}); err != nil {
		t.Fatal(err)
	}
	<-h.asked
	publishHistoryTurns(t, h.bridge, 10, 10, 100)
	h.readRelease(acpHoldOther)
	h.answer()
	if frames := h.readReplay(1); len(frames) != 20*4 {
		t.Fatalf("the view got %d frames", len(frames))
	}
}
