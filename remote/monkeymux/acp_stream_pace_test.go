package main

import (
	"bytes"
	"encoding/json"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const (
	testAcpChunkLine      = `{"version":1,"type":"output","bridgeId":"b","sequence":4,"data":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}}` + "\n"
	testAcpPermissionLine = `{"version":1,"type":"output","bridgeId":"b","sequence":5,"data":{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s"}}}` + "\n"
)

func TestAcpLineCanWait(t *testing.T) {
	for line, want := range map[string]bool{
		testAcpChunkLine:      true,
		testAcpPermissionLine: false,
		// The agent's message, without a bridge frame around it.
		`{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update"}}}`:             false,
		`{"type":"provider_exited","data":{"method":"session/update"}}`:                                    false,
		`{"type":"output","data":{"method":"session/update","params":{"update":{"sessionUpdate":"tool_`:    false,
		`{"type":"output","data":[{"method":"session/update"}]}`:                                           false,
		`{"type":"output","data":{"method":"session/update","params":{"update":{"sessionUpdate":["x"]}}}}`: false,
	} {
		if got, _ := acpLineCanWait([]byte(line), nil); got != want {
			t.Errorf("acpLineCanWait(%s) = %v, want %v", line, got, want)
		}
	}
	for data, want := range map[string]bool{
		`{"method": "session/update", "params": {"update": {"sessionUpdate": "tool_call_update"}}}`:                                               true,
		`{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call"}}}`:                                                           false,
		`{"method":"session/update","params":{"update":{"sessionUpdate":"state_update","state":"idle"}}}`:                                         false,
		`{"id":6,"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update"}}}`:                                             false,
		`{"id":6,"method":"session/request_permission","params":{"update":{"sessionUpdate":"tool_call_update"}}}`:                                 false,
		`{"id":3,"result":{"stopReason":"end_turn"}}`:                                                                                             false,
		`{"id":4,"method":"fs/write_text_file","params":{"content":"{\"sessionUpdate\":\"agent_message_chunk\"}"}}`:                               false,
		`{"method":"session/update","params":{"update":{"content":{"text":"\"sessionUpdate\":\"plan\""},"sessionUpdate":"agent_message_chunk"}}}`: true,
		// An update that a request carries along.
		`{"id":8,"method":"session/request_permission","params":{"_meta":{"cause":{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update"}}}}}}`: false,
		`{"method":"_x/notice","params":{"_meta":{"method":"session/update"},"update":{"sessionUpdate":"tool_call_update"}}}`:                                              false,
		`{"id":9,"result":{"_meta":["session/update",{"sessionUpdate":"agent_message_chunk"}]}}`:                                                                           false,
		`{"method":"session/update","params":{"_meta":{"sessionUpdate":"agent_message_chunk"},"update":{"sessionUpdate":"plan"}}}`:                                         false,
	} {
		frame, err := marshalAcpWireFrame(acpWireMessage{Type: "output", Sequence: 1, Data: json.RawMessage(data)})
		if err != nil {
			t.Fatal(err)
		}
		if got, _ := acpLineCanWait(bytes.TrimSuffix(frame, []byte("\n")), nil); got != want {
			t.Errorf("acpLineCanWait(%s) = %v, want %v", frame, got, want)
		}
	}
}

func TestAcpLineOfAPrompt(t *testing.T) {
	prompted := []string{acpPushSessionIDRef("s")}
	for data, want := range map[string][2]bool{
		`{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk"}}}`: {true, true},
		`{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call"}}}`:           {true, true},
		// Another chat on the same bridge, whose agent began by itself.
		`{"method":"session/update","params":{"sessionId":"t","update":{"sessionUpdate":"agent_message_chunk"}}}`: {true, false},
		`{"method":"session/update","params":{"sessionId":"t","update":{"sessionUpdate":"tool_call"}}}`:           {false, false},
		`{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call"}}}`:                           {false, false},
		`{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update"}}}`:        {false, false},
		`{"id":7,"method":"session/request_permission","params":{"sessionId":"s"}}`:                               {false, false},
		`{"id":3,"result":{"stopReason":"end_turn"}}`:                                                             {false, false},
	} {
		wait, prompt := acpLineCanWait([]byte(`{"type":"output","data":`+data+`}`), prompted)
		if wait != want[0] || prompt != want[1] {
			t.Errorf("acpLineCanWait(%s) = %v, %v, want %v", data, wait, prompt, want)
		}
	}
}

// What an agent does for a prompt comes with the end of the prompt, however
// long that takes. What it does by itself comes at the shorter pace.
func TestAcpStreamPaceHoldsAPromptUntilItEnds(t *testing.T) {
	var running atomic.Bool
	running.Store(true)
	original := acpControlStreamPrompts
	acpControlStreamPrompts = func(string) []string {
		if !running.Load() {
			return nil
		}
		return []string{acpPushSessionIDRef("s")}
	}
	t.Cleanup(func() { acpControlStreamPrompts = original })
	h := newAcpStreamTestHarness(t)
	const pace = 30 * time.Millisecond
	h.write(controlMessage{Type: "acp_stream_pace", PaceMs: int(pace / time.Millisecond), PromptPaceMs: 60_000})
	bridge := h.open("s1")
	h.fromBridge(bridge, testAcpChunkLine)
	if response := h.read(); response.Data != testAcpChunkLine {
		t.Fatalf("first update = %#v", response)
	}
	h.waitForPrompts("s1")
	const (
		tool = `{"version":1,"type":"output","data":{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call"}}}}` + "\n"
		end  = `{"version":1,"type":"output","data":{"id":3,"result":{"stopReason":"end_turn"}}}` + "\n"
	)
	h.fromBridge(bridge, testAcpChunkLine)
	h.fromBridge(bridge, tool)
	time.Sleep(4 * pace)
	running.Store(false)
	h.fromBridge(bridge, testAcpChunkLine)
	h.fromBridge(bridge, end)
	if response := h.read(); response.Data != testAcpChunkLine+tool+testAcpChunkLine+end {
		t.Fatalf("frame = %#v, want all of the prompt with its end", response)
	}

	for range 2 {
		h.fromBridge(bridge, testAcpChunkLine)
		if response := h.read(); response.Data != testAcpChunkLine {
			t.Fatalf("frame after the prompt = %#v, want an update", response)
		}
	}
}

// Batches go out at the moments that the terminal uses, and never later than
// the pace after the last one.
func TestAcpStreamPaceOfAPromptKeepsToTheSharedMoments(t *testing.T) {
	const pace = 2 * time.Minute
	moment := time.Date(2026, 1, 2, 3, 4, 0, 0, time.UTC)
	for since, want := range map[time.Duration]time.Duration{
		0:                      pace,
		time.Nanosecond:        pace - time.Nanosecond,
		59 * time.Second:       61 * time.Second,
		pace / 2:               pace / 2,
		61 * time.Second:       59 * time.Second,
		pace - time.Nanosecond: time.Nanosecond,
	} {
		p := acpStreamPace{
			interval: 10 * time.Second, promptInterval: pace, lastSentAt: moment.Add(since),
			prompted: []string{acpPushSessionIDRef("s")}, pending: []byte(testAcpChunkLine),
		}
		if got := p.waitLocked(p.lastSentAt); got != want {
			t.Errorf("%v after a shared moment an update may wait %v, want %v", since, got, want)
		}
	}
}

// What waits for the end of a prompt has to arrive before a chat that comes
// back is current, so less of it is kept than of other output.
func TestAcpStreamPaceKeepsLessOfAPrompt(t *testing.T) {
	now := time.Now()
	for size, want := range map[int][2]bool{
		acpStreamPromptFlushBytes - 1: {true, true},
		acpStreamPromptFlushBytes:     {false, true},
		acpStreamPaceFlushBytes:       {false, false},
	} {
		for i, session := range []string{"s", "t"} {
			p := acpStreamPace{
				interval: time.Minute, promptInterval: 2 * time.Minute, lastSentAt: now,
				prompted: []string{acpPushSessionIDRef(session)}, pending: bytes.Repeat([]byte(testAcpChunkLine), size/len(testAcpChunkLine)),
			}
			p.pending = append(p.pending, strings.Repeat(" ", size-len(p.pending))...)
			if got := p.waitLocked(now) > 0; got != want[i] {
				t.Errorf("%d bytes for session s wait = %v while %s has a prompt, want %v", size, got, session, want[i])
			}
		}
	}
}

// The app times the tools it hears of, so a line says how late it comes.
func TestAcpStreamPaceSaysHowLongALineWaited(t *testing.T) {
	const other = `{"version":1,"type":"output","data":{"id":3,"result":{}}}` + "\n"
	start := time.Now()
	for promptPace, want := range map[time.Duration]string{
		time.Minute: `{"heldMs":5500,` + testAcpChunkLine[1:] + testAcpChunkLine + other,
		0:           testAcpChunkLine + testAcpChunkLine + other, // an older app
	} {
		pace := acpStreamPace{interval: 10 * time.Second, promptInterval: promptPace, lastSentAt: start}
		for _, line := range []struct {
			data string
			at   time.Duration
			wait bool
		}{{testAcpChunkLine, 0, true}, {testAcpChunkLine, 5 * time.Second, true}, {other, 5500 * time.Millisecond, false}} {
			pace.pending = append(pace.pending, line.data...)
			if wait := pace.waitLocked(start.Add(line.at)); (wait > 0) != line.wait {
				t.Fatalf("%s may wait %v", line.data, wait)
			}
		}
		if got := string(pace.takeLocked(start.Add(5500 * time.Millisecond))); got != want {
			t.Errorf("with a pace of %v for prompts the batch is\n%s, want\n%s", promptPace, got, want)
		}
	}
}

// waitForPrompts returns once the bridge's answer about stream arrived.
func (h *acpStreamTestHarness) waitForPrompts(stream string) {
	h.t.Helper()
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); time.Sleep(time.Millisecond) {
		h.server.mu.Lock()
		for client := range h.server.controls {
			if s := client.acpControlStream(stream); s != nil {
				s.mu.Lock()
				known := len(s.pace.prompted) > 0
				s.mu.Unlock()
				if known {
					h.server.mu.Unlock()
					return
				}
			}
		}
		h.server.mu.Unlock()
	}
	h.t.Fatal("the bridge was not asked for its prompts")
}

func (h *acpStreamTestHarness) openPaced(stream string, pace time.Duration) net.Conn {
	h.t.Helper()
	h.write(controlMessage{Type: "acp_stream_pace", PaceMs: int(pace / time.Millisecond)})
	bridge := h.open(stream)
	// The first update after a quiet spell goes out at once.
	h.fromBridge(bridge, testAcpChunkLine)
	if response := h.read(); response.Data != testAcpChunkLine {
		h.t.Fatalf("first update = %#v", response)
	}
	return bridge
}

func (h *acpStreamTestHarness) fromBridge(bridge net.Conn, data string) {
	h.t.Helper()
	if err := bridge.SetWriteDeadline(time.Now().Add(2 * time.Second)); err != nil {
		h.t.Fatal(err)
	}
	if _, err := bridge.Write([]byte(data)); err != nil {
		h.t.Fatal(err)
	}
}

func TestAcpStreamPaceBatchesTranscriptUpdates(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", 150*time.Millisecond)
	for range 5 {
		h.fromBridge(bridge, testAcpChunkLine)
	}
	want := strings.Repeat(testAcpChunkLine, 5)
	if response := h.read(); response.Data != want || response.Bytes != len(want) {
		t.Fatalf("batch = %#v, want five updates in one frame", response)
	}
}

func TestAcpStreamPaceSendsRequestsAtOnceInOrder(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", time.Minute)
	h.fromBridge(bridge, testAcpChunkLine)
	h.fromBridge(bridge, testAcpPermissionLine[:20])
	h.fromBridge(bridge, testAcpPermissionLine[20:])
	if response := h.read(); response.Data != testAcpChunkLine+testAcpPermissionLine {
		t.Fatalf("frame = %#v, want the update and the request behind it", response)
	}
}

func TestAcpStreamPaceSendsALongLineWhole(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", time.Minute)
	line := strings.Replace(testAcpChunkLine, "hi", strings.Repeat("日本語🙂", 24000), 1)
	go func() { _, _ = bridge.Write([]byte(line)) }()
	var received strings.Builder
	for received.Len() < len(line) {
		response := h.read()
		if len(response.Data) > acpControlStreamChunkBytes {
			t.Fatalf("frame of %d bytes", len(response.Data))
		}
		received.WriteString(response.Data)
	}
	if received.String() != line {
		t.Fatal("the line arrived changed")
	}
}

func TestAcpStreamPaceReleasesWhenTheUserReturnsOrTheBridgeEnds(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", time.Minute)
	h.fromBridge(bridge, testAcpChunkLine)
	h.write(controlMessage{Type: "acp_stream_pace"})
	if response := h.read(); response.Data != testAcpChunkLine {
		t.Fatalf("frame after return = %#v", response)
	}

	h.write(controlMessage{Type: "acp_stream_pace", PaceMs: 60_000})
	h.write(controlMessage{ID: "sync", Type: "acp_stream_open", Stream: "bad id!"})
	if response := h.read(); response.ID != "sync" {
		t.Fatalf("sync response = %#v", response)
	}
	h.fromBridge(bridge, testAcpChunkLine)
	_ = bridge.Close()
	if response := h.read(); response.Data != testAcpChunkLine {
		t.Fatalf("frame at the end = %#v", response)
	}
	if response := h.read(); response.Type != "acp_stream_closed" {
		t.Fatalf("last frame = %#v", response)
	}
}
