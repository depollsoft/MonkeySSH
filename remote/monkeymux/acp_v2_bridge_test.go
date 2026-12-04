package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestIsAcpV2InitializeResult(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want bool
	}{
		{
			name: "empty",
			raw:  "",
			want: false,
		},
		{
			name: "v1 agentInfo response",
			raw:  `{"protocolVersion":1,"agentInfo":{"name":"claude","version":"1.0"},"agentCapabilities":{}}`,
			want: false,
		},
		{
			name: "antigravity protocolVersion 2 with v1 agentInfo shape",
			raw:  `{"protocolVersion":2,"agentInfo":{"name":"antigravity","version":"1.0"},"agentCapabilities":{}}`,
			want: false,
		},
		{
			name: "v2 info null",
			raw:  `{"protocolVersion":2,"info":null}`,
			want: false,
		},
		{
			name: "v2 info non-object",
			raw:  `{"protocolVersion":2,"info":"agent"}`,
			want: false,
		},
		{
			name: "v2 info array",
			raw:  `{"protocolVersion":2,"info":[]}`,
			want: false,
		},
		{
			name: "v2 valid info object",
			raw:  `{"protocolVersion":2,"info":{"name":"codex","title":"Codex","version":"2.0.0"},"capabilities":{"session":{}}}`,
			want: true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := isAcpV2InitializeResult(json.RawMessage(tc.raw)); got != tc.want {
				t.Fatalf("isAcpV2InitializeResult(%s) = %v, want %v", tc.raw, got, tc.want)
			}
		})
	}
}

func TestMcpUiProxyPassesThroughAcpAndPreservesV2Stdio(t *testing.T) {
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	// Verify v2 capabilities._meta also enables MCP UI proxy detection.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	acpEntry := `{"type":"acp","name":"monkeyssh-tools","serverId":"monkeyssh:7a72"}`
	v2Stdio := `{"type":"stdio","name":"v2-tool","command":"/usr/bin/node","args":["srv.js"],"env":[{"name":"SECRET","value":"shh"}]}`
	v1Stdio := `{"name":"v1-tool","command":"/usr/bin/python3","args":["srv.py"],"env":[]}`
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/tmp","mcpServers":[`+acpEntry+`,`+v2Stdio+`,`+v1Stdio+`]}}`)

	got := waitProviderLine(t, lines, 2*time.Second)
	var parsed struct {
		Params struct {
			McpServers []map[string]json.RawMessage `json:"mcpServers"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(got), &parsed); err != nil {
		t.Fatalf("unmarshal rewritten session/new: %v (%s)", err, got)
	}
	if len(parsed.Params.McpServers) != 3 {
		t.Fatalf("mcpServers len = %d, want 3 (%s)", len(parsed.Params.McpServers), got)
	}

	// 1. type: "acp" must be preserved untouched (not wrapped, not stripped).
	acpOut := parsed.Params.McpServers[0]
	if string(acpOut["type"]) != `"acp"` || string(acpOut["name"]) != `"monkeyssh-tools"` || string(acpOut["serverId"]) != `"monkeyssh:7a72"` {
		t.Fatalf("acp server mutated: %s", got)
	}
	if _, hasCmd := acpOut["command"]; hasCmd {
		t.Fatalf("acp server unexpectedly wrapped with command: %s", got)
	}

	// 2. type: "stdio" must be wrapped while preserving "type": "stdio".
	v2Out := parsed.Params.McpServers[1]
	if string(v2Out["type"]) != `"stdio"` {
		t.Fatalf("v2 stdio lost type discriminator: %s", got)
	}
	var v2Args []string
	if err := json.Unmarshal(v2Out["args"], &v2Args); err != nil || len(v2Args) == 0 || v2Args[0] != "mcp-proxy" {
		t.Fatalf("v2 stdio not wrapped by mcp-proxy: %v (%s)", v2Args, got)
	}
	if strings.Contains(got, "shh") {
		t.Fatalf("v2 stdio env secret leaked to provider: %s", got)
	}

	// 3. untyped v1 stdio stays untyped and wrapped.
	v1Out := parsed.Params.McpServers[2]
	if _, hasType := v1Out["type"]; hasType {
		t.Fatalf("v1 untyped stdio unexpectedly gained type: %s", got)
	}
	var v1Args []string
	if err := json.Unmarshal(v1Out["args"], &v1Args); err != nil || len(v1Args) == 0 || v1Args[0] != "mcp-proxy" {
		t.Fatalf("v1 stdio not wrapped by mcp-proxy: %v (%s)", v1Args, got)
	}

	// Also verify an ACP-only session/new causes zero wrapping changes.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":3,"method":"session/resume","params":{"sessionId":"s1","cwd":"/tmp","replayFrom":{"type":"start"},"mcpServers":[`+acpEntry+`]}}`)
	acpOnly := waitProviderLine(t, lines, 2*time.Second)
	if !strings.Contains(acpOnly, acpEntry) {
		t.Fatalf("acp-only session/resume altered entry: %s", acpOnly)
	}
	_ = bridge
}

func TestHandoffMcpServersV2TypeAndAcpPassthrough(t *testing.T) {
	cases := []struct {
		name       string
		initResult string
		marker     string
		wantType   string // empty means "type" key must be absent
	}{
		{
			name:       "v2 adds type stdio to untyped handoff marker",
			initResult: `{"protocolVersion":2,"info":{"name":"agent","version":"2.0"},"capabilities":{"session":{}}}`,
			marker:     handoffMarker(handoffTestScope),
			wantType:   "stdio",
		},
		{
			name:       "v2 preserves explicit type stdio on handoff marker",
			initResult: `{"protocolVersion":2,"info":{"name":"agent","version":"2.0"},"capabilities":{"session":{}}}`,
			marker:     `{"type":"stdio","name":"monkeyssh","command":"monkeymux:agent-handoff","args":["` + handoffTestScope + `"],"env":[]}`,
			wantType:   "stdio",
		},
		{
			name:       "v1 keeps untyped handoff marker untyped",
			initResult: `{"protocolVersion":1,"agentInfo":{"name":"agent","version":"1.0"},"agentCapabilities":{}}`,
			marker:     handoffMarker(handoffTestScope),
			wantType:   "",
		},
		{
			name:       "antigravity protocolVersion 2 without info stays v1 untyped",
			initResult: `{"protocolVersion":2,"agentInfo":{"name":"antigravity","version":"1.0"},"agentCapabilities":{}}`,
			marker:     handoffMarker(handoffTestScope),
			wantType:   "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			bridge, lines, sockPath := newMcpUiTestBridge(t)
			bridge.handoffLauncher = func(context.Context, *acpBridge, handoffAgent, string, bool) (*acpBridge, error) {
				return nil, errors.New("unused")
			}
			conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

			writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
			_ = waitProviderLine(t, lines, 2*time.Second)
			bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":`+tc.initResult+`}`), "", nil)

			acpEntry := `{"type":"acp","name":"client-tools","serverId":"monkeyssh:9999"}`
			writeMcpUiClientInput(t, conn, handoffSessionRequest(2, acpEntry+","+tc.marker))
			got := waitProviderLine(t, lines, 2*time.Second)

			var parsed struct {
				Params struct {
					McpServers []map[string]json.RawMessage `json:"mcpServers"`
				} `json:"params"`
			}
			if err := json.Unmarshal([]byte(got), &parsed); err != nil {
				t.Fatalf("unmarshal: %v (%s)", err, got)
			}
			if len(parsed.Params.McpServers) != 2 {
				t.Fatalf("mcpServers len = %d, want 2 (%s)", len(parsed.Params.McpServers), got)
			}
			// First entry: type: "acp" untouched.
			if string(parsed.Params.McpServers[0]["type"]) != `"acp"` ||
				string(parsed.Params.McpServers[0]["serverId"]) != `"monkeyssh:9999"` {
				t.Fatalf("acp entry altered: %s", got)
			}
			// Second entry: rewritten handoff server.
			handoffOut := parsed.Params.McpServers[1]
			var args []string
			if err := json.Unmarshal(handoffOut["args"], &args); err != nil || len(args) == 0 || args[0] != handoffSubcommand {
				t.Fatalf("handoff server not rewritten: %s", got)
			}
			rawType, hasType := handoffOut["type"]
			if tc.wantType == "" {
				if hasType {
					t.Fatalf("expected untyped handoff server, got type=%s (%s)", string(rawType), got)
				}
			} else {
				if !hasType || string(rawType) != fmt.Sprintf("%q", tc.wantType) {
					t.Fatalf("handoff server type = %s (present=%v), want %q (%s)", string(rawType), hasType, tc.wantType, got)
				}
			}
		})
	}
}

func TestDetachedMcpOverAcpRequestsReturn33001(t *testing.T) {
	bridge, lines, sockPath := newMcpUiTestBridge(t)

	// 1. Detached: all three MCP-over-ACP agent->client requests get immediate -33001 errors.
	detachedCases := []struct {
		name   string
		frame  string
		wantID string
	}{
		{
			name:   "mcp/connect numeric id",
			frame:  `{"jsonrpc":"2.0","id":10,"method":"mcp/connect","params":{"serverId":"monkeyssh:1"}}`,
			wantID: "10",
		},
		{
			name:   "mcp/message string id",
			frame:  `{"jsonrpc":"2.0","id":"mcp-20","method":"mcp/message","params":{"serverId":"monkeyssh:1","requestId":"r1","method":"tools/list"}}`,
			wantID: `"mcp-20"`,
		},
		{
			name:   "mcp/disconnect numeric id",
			frame:  `{"jsonrpc":"2.0","id":30,"method":"mcp/disconnect","params":{"connectionId":"c1"}}`,
			wantID: "30",
		},
	}

	for _, tc := range detachedCases {
		t.Run(tc.name, func(t *testing.T) {
			if ok := bridge.publish("output", json.RawMessage(tc.frame), "", nil); !ok {
				t.Fatalf("publish returned false for %s", tc.name)
			}
			got := waitProviderLine(t, lines, 2*time.Second)
			var resp struct {
				JSONRPC string          `json:"jsonrpc"`
				ID      json.RawMessage `json:"id"`
				Error   *struct {
					Code    int    `json:"code"`
					Message string `json:"message"`
				} `json:"error"`
			}
			if err := json.Unmarshal([]byte(got), &resp); err != nil {
				t.Fatalf("unmarshal error response: %v (%s)", err, got)
			}
			if resp.JSONRPC != "2.0" || string(resp.ID) != tc.wantID {
				t.Fatalf("response id = %s, want %s (%s)", string(resp.ID), tc.wantID, got)
			}
			if resp.Error == nil || resp.Error.Code != acpMcpServerUnavailableCode || resp.Error.Message != acpMcpDetachedErrorMessage {
				t.Fatalf("response error = %+v, want code=%d msg=%q", resp.Error, acpMcpServerUnavailableCode, acpMcpDetachedErrorMessage)
			}
		})
	}

	info := bridge.snapshot()
	if info.PendingRequest != 0 {
		t.Fatalf("detached mcp/* requests leaked pending requests: %d", info.PendingRequest)
	}
	if info.NextSequence != 0 {
		t.Fatalf("detached mcp/* requests polluted replay sequence: %d", info.NextSequence)
	}

	// 2. Attached: mcp/* requests and notifications are forwarded transparently.
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	reqFrame := `{"jsonrpc":"2.0","id":40,"method":"mcp/message","params":{"serverId":"monkeyssh:1","requestId":"r2","method":"tools/call","params":{"name":"ping"}}}`
	if ok := bridge.publish("output", json.RawMessage(reqFrame), "", nil); !ok {
		t.Fatal("publish returned false while attached")
	}

	forwarded, err := readAcpWireFrame(reader)
	if err != nil {
		t.Fatalf("read forwarded mcp/message: %v", err)
	}
	if forwarded.Type != "output" || string(forwarded.Data) != reqFrame {
		t.Fatalf("forwarded = %+v (%s), want %s", forwarded.Type, string(forwarded.Data), reqFrame)
	}
	if got := bridge.snapshot().PendingRequest; got != 1 {
		t.Fatalf("pending requests while attached = %d, want 1", got)
	}

	// Client replies with outcome carrier; bridge forwards response to provider and clears pending.
	replyFrame := `{"jsonrpc":"2.0","id":40,"result":{"result":{"content":[{"type":"text","text":"pong"}]}}}`
	writeMcpUiClientInput(t, conn, replyFrame)
	if got := waitProviderLine(t, lines, 2*time.Second); got != replyFrame {
		t.Fatalf("provider got %s, want %s", got, replyFrame)
	}
	if got := bridge.snapshot().PendingRequest; got != 0 {
		t.Fatalf("pending requests after client answer = %d, want 0", got)
	}

	// Bidirectional mcp/message notifications pass through transparently.
	clientNotif := `{"jsonrpc":"2.0","method":"mcp/message","params":{"serverId":"monkeyssh:1","requestId":"r2","method":"notifications/progress","params":{"progress":1}}}`
	writeMcpUiClientInput(t, conn, clientNotif)
	if got := waitProviderLine(t, lines, 2*time.Second); got != clientNotif {
		t.Fatalf("provider got notification %s, want %s", got, clientNotif)
	}

	agentNotif := `{"jsonrpc":"2.0","method":"mcp/message","params":{"connectionId":"c1","method":"notifications/cancelled","params":{"requestId":"r2"}}}`
	if ok := bridge.publish("output", json.RawMessage(agentNotif), "", nil); !ok {
		t.Fatal("publish agent mcp/message notification failed")
	}
	gotNotif, err := readAcpWireFrame(reader)
	if err != nil {
		t.Fatalf("read agent mcp/message notification: %v", err)
	}
	if string(gotNotif.Data) != agentNotif {
		t.Fatalf("client got notification %s, want %s", string(gotNotif.Data), agentNotif)
	}
}

func TestAcpV2SessionResumeWithReplayFromActsAsLoad(t *testing.T) {
	if !isAcpSessionSetupMethod("session/resume") {
		t.Fatal("session/resume must be a session setup method")
	}
	if !isAcpReplayingLoadRequest("session/load", json.RawMessage(`{"sessionId":"s1"}`)) {
		t.Fatal("session/load must be a replaying load")
	}
	if isAcpReplayingLoadRequest("session/resume", json.RawMessage(`{"sessionId":"s1","cwd":"/tmp"}`)) {
		t.Fatal("session/resume without replayFrom must not be a replaying load")
	}
	if isAcpReplayingLoadRequest("session/resume", json.RawMessage(`{"sessionId":"s1","cwd":"/tmp","replayFrom":null}`)) {
		t.Fatal("session/resume with null replayFrom must not be a replaying load")
	}
	if !isAcpReplayingLoadRequest("session/resume", json.RawMessage(`{"sessionId":"s1","cwd":"/tmp","replayFrom":{"type":"start"}}`)) {
		t.Fatal("session/resume with replayFrom object must be a replaying load")
	}

	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	// Send v2 session/resume with replayFrom; verify loadingSessions tracks it
	// so replayed subagent_update state is treated as historical.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":10,"method":"session/resume","params":{"sessionId":"s-v2","cwd":"/tmp","replayFrom":{"type":"start"}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-v2","update":{"sessionUpdate":"subagent_update","sessionId":"child-old","state":{"state":"running"}}}}`), "", nil)
	if got := bridge.snapshot().ActiveChildren; got != 0 {
		t.Fatalf("replayed subagent during v2 session/resume(replayFrom) counted as active: %d", got)
	}

	// Replayed session_info_update title is staged and committed on success.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-v2","update":{"sessionUpdate":"session_info_update","title":"Resumed V2 Chat"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":10,"result":{}}`), "", nil)

	info := bridge.snapshot()
	if info.SessionID != "s-v2" {
		t.Fatalf("sessionId = %q, want s-v2", info.SessionID)
	}
	if info.SessionTitle != "Resumed V2 Chat" {
		t.Fatalf("sessionTitle = %q, want Resumed V2 Chat", info.SessionTitle)
	}
}

func TestAcpV2PushSignalsPermissionAndAsyncStateUpdate(t *testing.T) {
	t.Run("v2 async prompt completes on idle state_update and counts v2 permission", func(t *testing.T) {
		bridge, lines, sockPath := newMcpUiTestBridge(t)
		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

		// Negotiate ACP v2.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{}}}`)
		_ = waitProviderLine(t, lines, 2*time.Second)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2,"info":{"name":"agent","version":"2.0"},"capabilities":{"session":{}}}}`), "", nil)

		// Initial idle snapshot during session/resume must not count as a completed turn.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":2,"method":"session/resume","params":{"sessionId":"s1","cwd":"/tmp"}}`)
		_ = waitProviderLine(t, lines, 2*time.Second)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle"}}}`), "", nil)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":2,"result":{}}`), "", nil)
		if got := bridge.snapshot().CompletedTurns; got != 0 {
			t.Fatalf("initial idle state_update incremented completedTurns: %d", got)
		}

		// Pre-insertion error on v2 session/prompt must not count as a completed turn.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"bad"}]}}`)
		_ = waitProviderLine(t, lines, 2*time.Second)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"invalid"}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 0 || info.InFlightTurn != 0 {
			t.Fatalf("rejected v2 prompt: completedTurns=%d inFlight=%d, want 0/0", info.CompletedTurns, info.InFlightTurn)
		}

		// Accepted v2 prompt: insertion ack does NOT complete the turn yet.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"hello"}]}}`)
		_ = waitProviderLine(t, lines, 2*time.Second)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":4,"result":{"messageId":"msg_1"}}`), "", nil)
		info := bridge.snapshot()
		if info.CompletedTurns != 0 {
			t.Fatalf("v2 insertion ack prematurely incremented completedTurns = %d", info.CompletedTurns)
		}
		if info.InFlightTurn != 1 {
			t.Fatalf("v2 active turn inFlight = %d, want 1", info.InFlightTurn)
		}

		// v2 session/request_permission uses title/subject instead of toolCall.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"s1","title":"Run tests","description":"Execute go test","subject":{"type":"command","command":"go test ./...","cwd":"/tmp"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}`), "", nil)
		info = bridge.snapshot()
		if info.PermissionRequests != 1 || info.PendingPermission != 1 {
			t.Fatalf("v2 permission counts = %d/%d, want 1/1", info.PermissionRequests, info.PendingPermission)
		}
		wantRef := acpPushSessionIDRef("s1")
		if info.PermissionSessionRef != wantRef {
			t.Fatalf("permissionSessionRef = %q, want %q", info.PermissionSessionRef, wantRef)
		}

		// Answer permission.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":"perm-1","result":{"outcome":{"outcome":"selected","optionId":"allow"}}}`)
		_ = waitProviderLine(t, lines, 2*time.Second)

		// Active subagent holds the completed turn even after v2 state_update idle.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"subagent_update","sessionId":"sub-1","state":{"state":"running"}}}}`), "", nil)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
		info = bridge.snapshot()
		if info.CompletedTurns != 0 || info.InFlightTurn != 0 {
			t.Fatalf("while subagent running: completedTurns=%d inFlight=%d, want 0/0", info.CompletedTurns, info.InFlightTurn)
		}

		// Subagent finishes -> held v2 turn counts once with right sessionRef.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"subagent_update","sessionId":"sub-1","state":{"state":"idle","stopReason":"end_turn"}}}}`), "", nil)
		info = bridge.snapshot()
		if info.CompletedTurns != 1 || info.CompletedSessionRef != wantRef {
			t.Fatalf("after subagent idle: completedTurns=%d ref=%q, want 1/%q", info.CompletedTurns, info.CompletedSessionRef, wantRef)
		}

		// Duplicate idle state_update must not double-count.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
		if got := bridge.snapshot().CompletedTurns; got != 1 {
			t.Fatalf("duplicate idle state_update incremented completedTurns to %d", got)
		}
	})

	t.Run("v1 blocking prompt still increments completedTurns on response", func(t *testing.T) {
		bridge, lines, sockPath := newMcpUiTestBridge(t)
		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientInfo":{"name":"monkeyssh","version":"1.0"}}}`)
		_ = waitProviderLine(t, lines, 2*time.Second)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"name":"agent","version":"1.0"},"agentCapabilities":{}}}`), "", nil)

		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"s-v1","prompt":[{"type":"text","text":"hi"}]}}`)
		_ = waitProviderLine(t, lines, 2*time.Second)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}`), "", nil)

		info := bridge.snapshot()
		if info.CompletedTurns != 1 || info.CompletedSessionRef != acpPushSessionIDRef("s-v1") {
			t.Fatalf("v1 completedTurns=%d ref=%q, want 1/%q", info.CompletedTurns, info.CompletedSessionRef, acpPushSessionIDRef("s-v1"))
		}
	})
}

func TestHandoffRelayAndHostTurnSupportAcpV2(t *testing.T) {
	// Verify handoffRelaysUpdate accepts v2 conversation updates and excludes state_update.
	for _, kind := range []string{
		"agent_message",
		"agent_thought",
		"tool_call_content_chunk",
		"terminal_update",
		"terminal_output_chunk",
		"agent_message_chunk",
	} {
		params := json.RawMessage(fmt.Sprintf(`{"sessionId":"child-1","update":{"sessionUpdate":%q}}`, kind))
		if !handoffRelaysUpdate(params) {
			t.Fatalf("handoffRelaysUpdate(%q) = false, want true", kind)
		}
	}
	if handoffRelaysUpdate(json.RawMessage(`{"sessionId":"child-1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}`)) {
		t.Fatal("handoffRelaysUpdate(state_update) = true, want false")
	}

	// End-to-end: handed-off ACP v2 child bridge using async session/prompt + whole-message agent_message + state_update idle.
	child, childLines, _ := newMcpUiTestBridge(t)
	go func() {
		for line := range childLines {
			var msg struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
			}
			if json.Unmarshal([]byte(line), &msg) != nil {
				continue
			}
			switch msg.Method {
			case "initialize":
				child.publish("output", json.RawMessage(fmt.Sprintf(
					`{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":2,"info":{"name":"v2-child","version":"2.0"},"capabilities":{"session":{}}}}`,
					msg.ID,
				)), "", nil)
			case "session/new":
				child.publish("output", json.RawMessage(fmt.Sprintf(
					`{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"child-v2"}}`,
					msg.ID,
				)), "", nil)
			case "session/prompt":
				// Async v2 insertion ack first.
				child.publish("output", json.RawMessage(fmt.Sprintf(
					`{"jsonrpc":"2.0","id":%s,"result":{"messageId":"m-1"}}`,
					msg.ID,
				)), "", nil)
				child.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-v2","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)
				child.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-v2","update":{"sessionUpdate":"agent_message","messageId":"a-1","content":[{"type":"text","text":"First draft"}]}}}`), "", nil)
				child.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-v2","update":{"sessionUpdate":"agent_message","messageId":"a-1","content":[{"type":"text","text":"Final v2 answer"}]}}}`), "", nil)
				child.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-v2","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
			}
		}
	}()

	parent, parentLines, sockPath := newMcpUiTestBridge(t)
	parent.handoffLauncher = func(context.Context, *acpBridge, handoffAgent, string, bool) (*acpBridge, error) {
		return child, nil
	}
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
	_ = waitProviderLine(t, parentLines, 2*time.Second)
	parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"parent-1"}}`), "", nil)

	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":2,"method":"monkeyssh/handoff/configure","params":{"enabled":true,"autoApprove":false,"initialize":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{}},"agents":[{"id":"v2","label":"V2 Agent","providerId":"builtin:v2","command":"echo hi"}]}}`)

	sendMcp, readMcp := handoffTestServer(t, sockPath, handoffTestScope)
	sendMcp(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"v2","task":"Check it","summary":"Check","wait_seconds":5}}}`)
	answer := readMcp()
	text, isErr := handoffToolText(t, answer)
	if isErr {
		t.Fatalf("handoff tool returned error: %s", text)
	}
	if !strings.Contains(text, "Final v2 answer") {
		t.Fatalf("handoff result = %q, want it to contain %q", text, "Final v2 answer")
	}

	// Verify the parent client received the relayed agent_message and idle subagent_update.
	sawRelayedMsg := false
	sawIdleSubagent := false
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && (!sawRelayedMsg || !sawIdleSubagent) {
		_ = conn.SetReadDeadline(deadline)
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			break
		}
		data := string(frame.Data)
		if strings.Contains(data, `"sessionUpdate":"agent_message"`) && strings.Contains(data, "Final v2 answer") {
			sawRelayedMsg = true
		}
		if strings.Contains(data, `"sessionUpdate":"subagent_update"`) && strings.Contains(data, `"state":"idle"`) {
			sawIdleSubagent = true
		}
	}
	if !sawRelayedMsg {
		t.Fatal("parent client did not receive relayed v2 agent_message")
	}
	if !sawIdleSubagent {
		t.Fatal("parent client did not receive idle subagent_update after v2 child turn")
	}
}
