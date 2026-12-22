package main

import (
	"net"
	"strings"
	"testing"
	"time"
)

const (
	testAcpChunkLine      = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}` + "\n"
	testAcpPermissionLine = `{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s"}}` + "\n"
)

func TestAcpLineCanWait(t *testing.T) {
	for line, want := range map[string]bool{
		testAcpChunkLine:      true,
		testAcpPermissionLine: false,
		`{"method": "session/update", "params": {"update": {"sessionUpdate": "tool_call_update"}}}`:                                               true,
		`{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call"}}}`:                                                           false,
		`{"method":"session/update","params":{"update":{"sessionUpdate":"state_update","state":"idle"}}}`:                                         false,
		`{"id":6,"method":"session/request_permission","params":{"update":{"sessionUpdate":"tool_call_update"}}}`:                                 false,
		`{"id":3,"result":{"stopReason":"end_turn"}}`:                                                                                             false,
		`{"id":4,"method":"fs/write_text_file","params":{"content":"{\"sessionUpdate\":\"agent_message_chunk\"}"}}`:                               false,
		`{"method":"session/update","params":{"update":{"content":{"text":"\"sessionUpdate\":\"plan\""},"sessionUpdate":"agent_message_chunk"}}}`: true,
		`{"id":5,"method":"_x/ask","params":{"text":"\"sessionUpdate\": \"agent_message_chunk\"","sessionUpdate":["not a kind"]}}`:                false,
	} {
		if got := acpLineCanWait([]byte(line)); got != want {
			t.Errorf("acpLineCanWait(%s) = %v, want %v", line, got, want)
		}
	}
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
