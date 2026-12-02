//go:build !windows

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// TestHandoffAgentHelper is a minimal ACP agent, run as a bridge's provider.
// It answers every prompt with the prompt's last line.
func TestHandoffAgentHelper(t *testing.T) {
	if os.Getenv("MONKEYMUX_TEST_HANDOFF_AGENT") != "1" {
		t.Skip("helper process")
	}
	reader := bufio.NewReader(os.Stdin)
	for {
		line, err := reader.ReadBytes('\n')
		if err != nil {
			os.Exit(0)
		}
		var message struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params struct {
				Prompt []struct {
					Text string `json:"text"`
				} `json:"prompt"`
			} `json:"params"`
		}
		if json.Unmarshal(line, &message) != nil {
			continue
		}
		switch message.Method {
		case "initialize":
			fmt.Printf(`{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{}}}`+"\n", message.ID)
		case "session/new":
			fmt.Printf(`{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"helper-session"}}`+"\n", message.ID)
		case "session/prompt":
			lines := strings.Split(message.Params.Prompt[0].Text, "\n")
			text, _ := json.Marshal("helper saw: " + lines[len(lines)-1])
			fmt.Printf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"helper-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%s}}}}`+"\n", text)
			fmt.Printf(`{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}`+"\n", message.ID)
		}
	}
}

// A handoff through a real server: the calling chat's bridge starts the other
// agent as a native chat in a background window, with no client attached to
// it, and returns that agent's answer.
func TestHandoffStartsTheOtherAgentInABackgroundWindow(t *testing.T) {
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
	agentCommand := "MONKEYMUX_TEST_HANDOFF_AGENT=1 exec " + shellQuote(os.Args[0]) + " -test.run='^TestHandoffAgentHelper$'"
	h.write(controlMessage{
		ID:         "start",
		Type:       "start_acp_bridge",
		ProviderID: "test:first",
		Provider:   "First Agent",
		Command:    agentCommand,
		Cwd:        dir,
	})
	var started acpWireMessage
	var eventsMu sync.Mutex
	var events []string
	for {
		response := h.read()
		if response.ID != "start" {
			continue
		}
		if err := json.Unmarshal([]byte(response.Data), &started); err != nil || started.WindowID == "" {
			t.Fatalf("start response = %#v (%v)", response, err)
		}
		break
	}
	go func() {
		// Keep the control connection drained, and note what it announces.
		for {
			var response controlResponse
			if h.decoder.Decode(&response) != nil {
				return
			}
			eventsMu.Lock()
			events = append(events, response.Type)
			eventsMu.Unlock()
		}
	}()

	socket, err := acpSocketPath(started.BridgeID)
	if err != nil {
		t.Fatal(err)
	}
	conn, reader, hello := dialMcpUiTestClient(t, socket, acpWireMessage{})
	if !slices.Contains(hello.Capabilities, acpAgentHandoffCapability) {
		t.Fatalf("hello capabilities = %v", hello.Capabilities)
	}
	go func() {
		for {
			if _, err := readAcpWireFrame(reader); err != nil {
				return
			}
		}
	}()
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}`)
	cwd, _ := json.Marshal(dir)
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":`+string(cwd)+
		`,"mcpServers":[`+handoffMarker(handoffTestScope)+`]}}`)
	config, _ := json.Marshal(map[string]any{
		"enabled":    true,
		"initialize": map[string]any{"protocolVersion": 1},
		"agents": []map[string]any{{
			"id": "second", "label": "Second Agent", "providerId": "test:second", "command": agentCommand,
		}},
	})
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","method":"`+handoffMethodConfigure+`","params":`+string(config)+`}`)

	var outcome handoffCallOutcome
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		// The scope exists once the session setup has passed through.
		outcome = callHandoffBridge(context.Background(), socket, handoffTestScope, handoffCallRequest{
			CallID: "call", Tool: "delegate_task",
			Arguments: json.RawMessage(`{"agent":"second","task":"Say the word\nbanana","wait_seconds":30}`),
		})
		if outcome.Text != handoffUnreachableText {
			break
		}
	}
	if outcome.IsError || outcome.Text != "Task t1: Second Agent finished. Its final message:\n\nhelper saw: banana" {
		t.Fatalf("outcome = %#v", outcome)
	}

	windows := server.snapshots()
	if len(windows) != 2 || !windows[0].Active || windows[1].Active || windows[1].Name != "Second Agent" {
		t.Fatalf("windows = %#v", windows)
	}
	server.mu.Lock()
	childID := server.windows[1].nativeAcpBridgeID
	server.mu.Unlock()
	childSocket, err := acpSocketPath(childID)
	if err != nil {
		t.Fatal(err)
	}
	// The app can open the chat like one it started: the bridge knows its
	// session, and offers that chat's agent no handoff of its own.
	_, _, childHello := dialMcpUiTestClient(t, childSocket, acpWireMessage{})
	if childHello.Bridge == nil || childHello.Bridge.SessionID != "helper-session" ||
		childHello.Bridge.Cwd != dir || slices.Contains(childHello.Capabilities, acpAgentHandoffCapability) {
		t.Fatalf("child hello = %#v (bridge %#v)", childHello, childHello.Bridge)
	}
	eventsMu.Lock()
	defer eventsMu.Unlock()
	if slices.Contains(events, "active_window_changed") || !slices.Contains(events, "window_added") {
		t.Fatalf("control events = %v", events)
	}
}
