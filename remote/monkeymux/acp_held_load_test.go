package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"slices"
	"strings"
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
	now := time.Now()
	h.bridge.mu.Lock()
	h.bridge.now = func() time.Time { return now }
	h.bridge.mu.Unlock()
	pass := func(d time.Duration) {
		h.bridge.mu.Lock()
		now = now.Add(d)
		h.bridge.mu.Unlock()
	}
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
	if frame := h.read(); frame.Held == 0 || !strings.Contains(string(frame.Data), `"id":"load"`) {
		t.Fatalf("frame = %+v, want the answer", frame)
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
