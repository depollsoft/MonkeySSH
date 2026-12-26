//go:build !windows

package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestAcpControlStreamReachesARealBridge(t *testing.T) {
	h, _ := newRealBridgeTestHarness(t)
	h.write(controlMessage{
		ID:         "start",
		Type:       "start_acp_bridge",
		ProviderID: "test:cat-acp",
		Provider:   "Test Agent",
		Command:    "cat",
		Cwd:        ".",
	})
	var started controlResponse
	for started.ID != "start" {
		started = h.read()
	}
	var startedFrame acpWireMessage
	if err := json.Unmarshal([]byte(started.Data), &startedFrame); err != nil ||
		!validAcpBridgeID(startedFrame.BridgeID) {
		t.Fatalf("start response = %#v (%v)", started, err)
	}

	h.write(controlMessage{
		ID:       "open",
		Type:     "acp_stream_open",
		Stream:   "chat",
		BridgeID: startedFrame.BridgeID,
	})
	// The new window's own events may come first.
	var opened controlResponse
	for opened.ID != "open" {
		opened = h.read()
	}
	if opened.Type != "acp_stream_opened" {
		t.Fatalf("open response = %#v", opened)
	}
	// Bridge frames arrive in pieces; read whole lines back out of them.
	var pending strings.Builder
	nextFrame := func() acpWireMessage {
		t.Helper()
		for !strings.Contains(pending.String(), "\n") {
			response := h.read()
			if response.Type != "acp_stream_data" || response.Stream != "chat" {
				continue
			}
			pending.WriteString(response.Data)
			h.write(controlMessage{Type: "acp_stream_ack", Stream: "chat", Bytes: response.Bytes})
		}
		text := pending.String()
		line, rest, _ := strings.Cut(text, "\n")
		pending.Reset()
		pending.WriteString(rest)
		var frame acpWireMessage
		if err := json.Unmarshal([]byte(line), &frame); err != nil {
			t.Fatalf("bridge frame %q: %v", line, err)
		}
		return frame
	}
	send := func(frame map[string]any) {
		t.Helper()
		data, err := json.Marshal(frame)
		if err != nil {
			t.Fatal(err)
		}
		h.write(controlMessage{Type: "acp_stream_write", Stream: "chat", Data: string(data) + "\n"})
	}

	send(map[string]any{"version": 1, "type": "hello", "bridgeId": startedFrame.BridgeID, "lastAck": 0})
	if frame := nextFrame(); frame.Type != "hello" || frame.BridgeID != startedFrame.BridgeID {
		t.Fatalf("bridge hello = %#v", frame)
	}
	send(map[string]any{
		"version": 1,
		"type":    "input",
		"data":    map[string]any{"jsonrpc": "2.0", "method": "session/cancel", "params": map[string]any{"sessionId": "s"}},
	})
	for {
		frame := nextFrame()
		if frame.Type == "output" {
			if !strings.Contains(string(frame.Data), "session/cancel") {
				t.Fatalf("echoed output = %s", frame.Data)
			}
			break
		}
	}
}
