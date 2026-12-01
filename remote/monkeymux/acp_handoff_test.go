package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

const handoffTestScope = "scope-0123456789abcdef"

func handoffSessionRequest(id int, servers string) string {
	return `{"jsonrpc":"2.0","id":` + string(rune('0'+id)) +
		`,"method":"session/new","params":{"cwd":"/tmp","mcpServers":[` + servers + `]}}`
}

func handoffMarker(scope string) string {
	return `{"name":"monkeyssh","command":"monkeymux:agent-handoff","args":["` + scope + `"],"env":[]}`
}

type handoffTestServers struct {
	Params struct {
		McpServers []struct {
			Name    string   `json:"name"`
			Command string   `json:"command"`
			Args    []string `json:"args"`
		} `json:"mcpServers"`
	} `json:"params"`
}

func TestHandoffMarkerBecomesServerCommand(t *testing.T) {
	_, lines, sockPath := newMcpUiTestBridge(t)
	conn, _, hello := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	if !strings.Contains(strings.Join(hello.Capabilities, ","), acpAgentHandoffCapability) {
		t.Fatalf("hello capabilities = %v", hello.Capabilities)
	}

	writeMcpUiClientInput(t, conn, handoffSessionRequest(1,
		`{"name":"plain","command":"node","args":["srv.js"],"env":[]},`+
			handoffMarker(handoffTestScope)+`,`+handoffMarker("bad scope")))
	got := waitProviderLine(t, lines, 2*time.Second)
	if strings.Contains(got, handoffMarkerCommand) {
		t.Fatalf("marker reached the provider: %s", got)
	}
	var parsed handoffTestServers
	if err := json.Unmarshal([]byte(got), &parsed); err != nil {
		t.Fatal(err)
	}
	servers := parsed.Params.McpServers
	if len(servers) != 2 || servers[0].Command != "node" {
		t.Fatalf("servers = %#v", servers)
	}
	want := []string{handoffSubcommand, "--socket", sockPath, "--scope", handoffTestScope}
	if servers[1].Name != "monkeyssh" || strings.Join(servers[1].Args, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("handoff server = %#v", servers[1])
	}
}

func TestHandoffServerIsNotWrappedByMcpUiProxy(t *testing.T) {
	_, lines, sockPath := newMcpUiTestBridge(t)
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	writeMcpUiClientInput(t, conn, handoffSessionRequest(2,
		`{"name":"plain","command":"node","args":["srv.js"],"env":[]},`+handoffMarker(handoffTestScope)))
	var parsed handoffTestServers
	if err := json.Unmarshal([]byte(waitProviderLine(t, lines, 2*time.Second)), &parsed); err != nil {
		t.Fatal(err)
	}
	servers := parsed.Params.McpServers
	if len(servers) != 2 || servers[0].Args[0] != "mcp-proxy" || servers[1].Args[0] != handoffSubcommand {
		t.Fatalf("servers = %#v", servers)
	}
}

// handoffTestServer runs the MCP server against the bridge at sockPath and
// returns a function that sends one line and one that reads the next answer.
func handoffTestServer(t *testing.T, sockPath string, scope string) (func(string), func() map[string]json.RawMessage) {
	t.Helper()
	inReader, inWriter := io.Pipe()
	outReader, outWriter := io.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = runHandoffMcpServer(inReader, outWriter, func(ctx context.Context, request handoffCallRequest) handoffCallOutcome {
			return callHandoffBridge(ctx, sockPath, scope, request)
		})
		_ = outWriter.Close()
	}()
	t.Cleanup(func() {
		_ = inWriter.Close()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Error("handoff MCP server did not stop")
		}
	})
	answers := make(chan map[string]json.RawMessage, 16)
	go func() {
		scanner := bufio.NewScanner(outReader)
		scanner.Buffer(make([]byte, 0, 64*1024), handoffMaxLineBytes)
		for scanner.Scan() {
			var answer map[string]json.RawMessage
			if json.Unmarshal(scanner.Bytes(), &answer) == nil {
				answers <- answer
			}
		}
		close(answers)
	}()
	send := func(line string) {
		t.Helper()
		if _, err := io.WriteString(inWriter, line+"\n"); err != nil {
			t.Fatal(err)
		}
	}
	read := func() map[string]json.RawMessage {
		t.Helper()
		select {
		case answer, ok := <-answers:
			if !ok {
				t.Fatal("handoff MCP server closed its output")
			}
			return answer
		case <-time.After(5 * time.Second):
			t.Fatal("timed out waiting for an MCP answer")
			return nil
		}
	}
	return send, read
}

func handoffToolText(t *testing.T, answer map[string]json.RawMessage) (string, bool) {
	t.Helper()
	var result struct {
		Content []struct {
			Text string `json:"text"`
		} `json:"content"`
		IsError bool `json:"isError"`
	}
	if err := json.Unmarshal(answer["result"], &result); err != nil || len(result.Content) != 1 {
		t.Fatalf("tool answer = %s (%v)", answer["result"], err)
	}
	return result.Content[0].Text, result.IsError
}

type handoffTestCall struct {
	Method string `json:"method"`
	Params struct {
		CallID    string          `json:"callId"`
		Scope     string          `json:"scope"`
		Tool      string          `json:"tool"`
		Arguments json.RawMessage `json:"arguments"`
	} `json:"params"`
}

func readHandoffTestCall(t *testing.T, conn net.Conn, reader *bufio.Reader) handoffTestCall {
	t.Helper()
	for {
		frame := readMcpUiWireFrame(t, conn, reader, 5*time.Second)
		var call handoffTestCall
		if frame.Type == "output" && json.Unmarshal(frame.Data, &call) == nil &&
			call.Method == handoffMethodCall {
			if frame.Sequence != 0 {
				t.Fatalf("handoff call was sequenced: %d", frame.Sequence)
			}
			return call
		}
	}
}

// takeHandoffTestCall acknowledges callID as a request and returns whether
// the bridge says the call is still waiting.
func takeHandoffTestCall(t *testing.T, conn net.Conn, reader *bufio.Reader, callID string) bool {
	t.Helper()
	ack, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": "ack-" + callID,
		"method": handoffMethodAck, "params": map[string]any{"callId": callID}})
	writeMcpUiClientInput(t, conn, string(ack))
	for {
		frame := readMcpUiWireFrame(t, conn, reader, 5*time.Second)
		var answer struct {
			ID     string `json:"id"`
			Result struct {
				Pending bool `json:"pending"`
			} `json:"result"`
		}
		if frame.Type == "output" && json.Unmarshal(frame.Data, &answer) == nil &&
			answer.ID == "ack-"+callID {
			return answer.Result.Pending
		}
	}
}

func TestHandoffCallReachesWriterAndReturnsItsAnswer(t *testing.T) {
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
	_ = waitProviderLine(t, lines, 2*time.Second)

	send, read := handoffTestServer(t, sockPath, handoffTestScope)
	send(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{}}}`)
	var initialized struct {
		ProtocolVersion string `json:"protocolVersion"`
		Instructions    string `json:"instructions"`
	}
	if err := json.Unmarshal(read()["result"], &initialized); err != nil ||
		initialized.ProtocolVersion != "2025-03-26" || initialized.Instructions == "" {
		t.Fatalf("initialize = %#v (%v)", initialized, err)
	}
	send(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)
	send(`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	var listed struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(read()["result"], &listed); err != nil || len(listed.Tools) != len(handoffMcpTools) {
		t.Fatalf("tools/list = %#v (%v)", listed, err)
	}
	send(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"no_such_tool","arguments":{}}}`)
	if answer := read(); len(answer["error"]) == 0 {
		t.Fatalf("unknown tool answer = %v", answer)
	}

	send(`{"jsonrpc":"2.0","id":"call-4","method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"review"}}}`)
	call := readHandoffTestCall(t, conn, reader)
	if call.Params.Scope != handoffTestScope || call.Params.Tool != "delegate_task" ||
		!strings.Contains(string(call.Params.Arguments), `"review"`) {
		t.Fatalf("call = %#v", call)
	}
	if !takeHandoffTestCall(t, conn, reader, call.Params.CallID) {
		t.Fatal("bridge reported a waiting call as gone")
	}
	result, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "method": handoffMethodResult,
		"params": map[string]any{"callId": call.Params.CallID, "text": "started t1"}})
	writeMcpUiClientInput(t, conn, string(result))
	// A second answer and one for a call that is gone are dropped.
	writeMcpUiClientInput(t, conn, string(result))

	answer := read()
	if string(answer["id"]) != `"call-4"` {
		t.Fatalf("answer id = %s", answer["id"])
	}
	if text, isError := handoffToolText(t, answer); text != "started t1" || isError {
		t.Fatalf("answer = %q, %v", text, isError)
	}
	assertNoProviderLine(t, lines, 100*time.Millisecond)
	bridge.handoff.mu.Lock()
	pending := len(bridge.handoff.calls)
	bridge.handoff.mu.Unlock()
	if pending != 0 {
		t.Fatalf("pending calls = %d", pending)
	}
}

func setHandoffTestTimeouts(t *testing.T, attach, result, tick time.Duration) {
	t.Helper()
	originalAttach, originalResult, originalTick := handoffAttachTimeout, handoffResultTimeout, handoffRedeliverTick
	handoffAttachTimeout, handoffResultTimeout, handoffRedeliverTick = attach, result, tick
	t.Cleanup(func() {
		handoffAttachTimeout, handoffResultTimeout, handoffRedeliverTick = originalAttach, originalResult, originalTick
	})
}

func TestHandoffCallFailsWhenNoClientTakesIt(t *testing.T) {
	setHandoffTestTimeouts(t, 150*time.Millisecond, time.Second, 20*time.Millisecond)
	bridge, _, sockPath := newMcpUiTestBridge(t)
	bridge.ensureHandoffState().registerScope(handoffTestScope)

	outcome := callHandoffBridge(context.Background(), sockPath, handoffTestScope,
		handoffCallRequest{CallID: "1", Tool: "list_agents"})
	if !outcome.IsError || outcome.Text != handoffNotConnectedText {
		t.Fatalf("outcome = %#v", outcome)
	}
}

func TestHandoffCallWaitsForAClientThatAttachesLate(t *testing.T) {
	setHandoffTestTimeouts(t, 5*time.Second, 5*time.Second, 20*time.Millisecond)
	bridge, _, sockPath := newMcpUiTestBridge(t)
	bridge.ensureHandoffState().registerScope(handoffTestScope)

	outcomes := make(chan handoffCallOutcome, 1)
	go func() {
		outcomes <- callHandoffBridge(context.Background(), sockPath, handoffTestScope,
			handoffCallRequest{CallID: "1", Tool: "list_agents"})
	}()
	time.Sleep(100 * time.Millisecond)
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	call := readHandoffTestCall(t, conn, reader)
	result, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "method": handoffMethodResult,
		"params": map[string]any{"callId": call.Params.CallID, "text": "none", "isError": true}})
	writeMcpUiClientInput(t, conn, string(result))
	select {
	case outcome := <-outcomes:
		if outcome.Text != "none" || !outcome.IsError || outcome.CallID != "1" {
			t.Fatalf("outcome = %#v", outcome)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("call did not finish")
	}
}

func TestHandoffTakenCallTimesOutWithoutAnAnswer(t *testing.T) {
	setHandoffTestTimeouts(t, 5*time.Second, 150*time.Millisecond, 20*time.Millisecond)
	bridge, _, sockPath := newMcpUiTestBridge(t)
	bridge.ensureHandoffState().registerScope(handoffTestScope)
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	outcomes := make(chan handoffCallOutcome, 1)
	go func() {
		outcomes <- callHandoffBridge(context.Background(), sockPath, handoffTestScope,
			handoffCallRequest{CallID: "1", Tool: "task_status"})
	}()
	call := readHandoffTestCall(t, conn, reader)
	if !takeHandoffTestCall(t, conn, reader, call.Params.CallID) {
		t.Fatal("bridge reported a waiting call as gone")
	}
	select {
	case outcome := <-outcomes:
		if outcome.Text != handoffTimedOutText || !outcome.IsError {
			t.Fatalf("outcome = %#v", outcome)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("call did not time out")
	}
}

func TestHandoffCallReadLateIsReportedGone(t *testing.T) {
	setHandoffTestTimeouts(t, 150*time.Millisecond, time.Second, 20*time.Millisecond)
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	bridge.ensureHandoffState().registerScope(handoffTestScope)
	// The client is attached and is sent the call, but answers only after
	// the bridge has given up on it, like an app that was suspended.
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	outcome := callHandoffBridge(context.Background(), sockPath, handoffTestScope,
		handoffCallRequest{CallID: "1", Tool: "delegate_task"})
	if !outcome.IsError || outcome.Text != handoffNotConnectedText {
		t.Fatalf("outcome = %#v", outcome)
	}
	call := readHandoffTestCall(t, conn, reader)
	if takeHandoffTestCall(t, conn, reader, call.Params.CallID) {
		t.Fatal("bridge reported a call it gave up on as still waiting")
	}
	assertNoProviderLine(t, lines, 100*time.Millisecond)
}

func TestHandoffRefusesUnknownScope(t *testing.T) {
	_, _, sockPath := newMcpUiTestBridge(t)
	outcome := callHandoffBridge(context.Background(), sockPath, "scope-nobody-registered",
		handoffCallRequest{CallID: "1", Tool: "list_agents"})
	if !outcome.IsError || outcome.Text != handoffNotConnectedText {
		t.Fatalf("outcome = %#v", outcome)
	}
}

func TestHandoffCancelledCallIsWithdrawn(t *testing.T) {
	setHandoffTestTimeouts(t, 5*time.Second, 5*time.Second, 20*time.Millisecond)
	bridge, _, sockPath := newMcpUiTestBridge(t)
	bridge.ensureHandoffState().registerScope(handoffTestScope)
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	send, read := handoffTestServer(t, sockPath, handoffTestScope)
	send(`{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"task_status","arguments":{"task_id":"t1"}}}`)
	_ = readHandoffTestCall(t, conn, reader)
	send(`{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}`)
	deadline := time.Now().Add(5 * time.Second)
	for {
		bridge.handoff.mu.Lock()
		pending := len(bridge.handoff.calls)
		bridge.handoff.mu.Unlock()
		if pending == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("cancelled call stayed pending")
		}
		time.Sleep(10 * time.Millisecond)
	}
	// The withdrawn call gets no answer; the next request is the next answer.
	send(`{"jsonrpc":"2.0","id":8,"method":"ping"}`)
	if answer := read(); string(answer["id"]) != "8" {
		t.Fatalf("answer after cancel = %v", answer)
	}
}

func TestCommandRepointsForwardedAgentExcludesHandoffServer(t *testing.T) {
	if commandRepointsForwardedAgent(handoffSubcommand) {
		t.Fatal("mcp-handoff must not repoint the forwarded SSH agent")
	}
}
