//go:build !windows

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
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

// newRealBridgeTestHarness serves one control connection to a server that starts
// real bridges in the returned runtime directory, and reads its first frames.
func newRealBridgeTestHarness(t *testing.T) (*acpStreamTestHarness, string) {
	t.Helper()
	dir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", dir)
	t.Setenv("SHELL", "/bin/sh")
	originalWindowArguments := nativeAcpWindowArguments
	nativeAcpWindowArguments = func(string) ([]string, error) { return nil, nil }
	t.Cleanup(func() { nativeAcpWindowArguments = originalWindowArguments })
	server := newMuxServer("test")
	t.Cleanup(server.close)
	h := connectControlTestHarness(t, server)
	for _, want := range []string{"hello", "window_list"} {
		if response := h.read(); response.Type != want {
			t.Fatalf("response type = %q, want %s", response.Type, want)
		}
	}
	return h, dir
}

// A handoff through a real server: the calling chat's bridge starts the other
// agent with no window and no client of its own, shows it as a subagent of
// the calling session, returns that agent's answer, and stops it when the
// calling chat's bridge stops.
func TestHandoffStartsTheOtherAgentWithoutAWindow(t *testing.T) {
	h, dir := newRealBridgeTestHarness(t)
	server := h.server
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
	frames := make(chan string, 256)
	go func() {
		for {
			frame, err := readAcpWireFrame(reader)
			if err != nil {
				return
			}
			frames <- string(frame.Data)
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

	if windows := server.snapshots(); len(windows) != 1 {
		t.Fatalf("windows = %#v", windows)
	}
	eventsMu.Lock()
	if slices.Contains(events, "active_window_changed") || slices.Contains(events, "window_added") {
		t.Fatalf("control events = %v", events)
	}
	eventsMu.Unlock()
	// The calling chat's client was shown the other agent and its answer.
	for _, want := range []string{
		`"sessionUpdate":"subagent_update","state":{"state":"running"},"title":"Second Agent · Say the word banana"`,
		`"update":{"content":{"text":"Say the word\nbanana","type":"text"},"sessionUpdate":"user_message_chunk"}`,
		`"text":"helper saw: banana"`,
		`"state":{"state":"idle","stopReason":"end_turn"}`,
	} {
		deadline := time.After(5 * time.Second)
		for found := false; !found; {
			select {
			case frame := <-frames:
				found = strings.Contains(frame, want)
			case <-deadline:
				t.Fatalf("the client was not sent %s", want)
			}
		}
	}

	ids, err := listAcpBridgeIDs()
	if err != nil || len(ids) != 2 {
		t.Fatalf("bridges = %v (%v)", ids, err)
	}
	childID := ids[0]
	if childID == started.BridgeID {
		childID = ids[1]
	}
	if err := requestAcpBridgeStopAndWait(started.BridgeID); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		if _, err := acpBridgeStatus(childID); err != nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the other agent outlived the calling chat's bridge")
		}
	}
}
