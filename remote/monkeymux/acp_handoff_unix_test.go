//go:build !windows

package main

import (
	"bufio"
	"encoding/json"
	"net"
	"testing"
)

func TestBackgroundAcpBridgeWindowKeepsTheActiveWindow(t *testing.T) {
	dir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", dir)
	t.Setenv("SHELL", "/bin/sh")
	originalWindowArguments := nativeAcpWindowArguments
	nativeAcpWindowArguments = func(string) ([]string, error) { return nil, nil }
	t.Cleanup(func() { nativeAcpWindowArguments = originalWindowArguments })
	server := newMuxServer("test")
	t.Cleanup(server.close)
	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() { _ = clientConn.Close(); _ = serverConn.Close() })
	go server.handleControl(serverConn, bufio.NewReader(serverConn))
	h := &acpStreamTestHarness{t: t, client: clientConn, decoder: json.NewDecoder(clientConn)}
	for _, want := range []string{"hello", "window_list"} {
		if response := h.read(); response.Type != want {
			t.Fatalf("response type = %q, want %s", response.Type, want)
		}
	}
	start := func(id string, background bool) (windowID string, events []string) {
		t.Helper()
		h.write(controlMessage{
			ID:         id,
			Type:       "start_acp_bridge",
			ProviderID: "test:cat-acp",
			Provider:   "Test Agent",
			Command:    "cat",
			Cwd:        ".",
			Background: background,
		})
		for {
			response := h.read()
			if response.ID != id {
				events = append(events, response.Type)
				continue
			}
			var frame acpWireMessage
			if err := json.Unmarshal([]byte(response.Data), &frame); err != nil || frame.WindowID == "" {
				t.Fatalf("start response = %#v (%v)", response, err)
			}
			return frame.WindowID, events
		}
	}
	activeID := func() string {
		server.mu.Lock()
		defer server.mu.Unlock()
		return server.activeID
	}

	// A session's first window is active even when asked for in the background.
	first, _ := start("first", true)
	if got := activeID(); got != first {
		t.Fatalf("active window = %q, want the first window %q", got, first)
	}
	second, events := start("second", true)
	if got := activeID(); got != first {
		t.Fatalf("active window = %q after a background window, want %q", got, first)
	}
	sawAdded := false
	for _, event := range events {
		if event == "active_window_changed" {
			t.Fatalf("background window announced an active window change: %v", events)
		}
		sawAdded = sawAdded || event == "window_added"
	}
	if !sawAdded {
		t.Fatalf("background window was not announced: %v", events)
	}
	if windows := server.snapshots(); len(windows) != 2 || windows[1].ID != second || windows[1].Active {
		t.Fatalf("windows = %#v", windows)
	}
	third, _ := start("third", false)
	if got := activeID(); got != third {
		t.Fatalf("active window = %q after a foreground window, want %q", got, third)
	}
}
