package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"
)

func TestIsAcpV2InitializeResult(t *testing.T) {
	t.Parallel()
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
	t.Parallel()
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
	t.Parallel()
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
	t.Parallel()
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
	t.Parallel()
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
	t.Parallel()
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
	t.Parallel()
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

func TestHostApprovePermissionExcludesInteractionRequests(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name   string
		params string
		want   string
	}{
		{
			name:   "v1 interaction excluded",
			params: `{"sessionId":"s1","toolCall":{"toolCallId":"interaction_42","title":"Pick one"},"options":[{"optionId":"a","name":"A","kind":"allow_once"}]}`,
			want:   "",
		},
		{
			name:   "v2 subject.toolCall interaction excluded",
			params: `{"sessionId":"s1","title":"Pick one","subject":{"type":"tool_call","toolCall":{"toolCallId":"interaction_v2"}},"options":[{"optionId":"a","name":"A","kind":"allow_once"}]}`,
			want:   "",
		},
		{
			name:   "v2 subject.toolCallId interaction excluded",
			params: `{"sessionId":"s1","title":"Pick one","subject":{"type":"command","toolCallId":"interaction_cmd","command":"echo hi","cwd":"/tmp"},"options":[{"optionId":"a","name":"A","kind":"allow_once"}]}`,
			want:   "",
		},
		{
			name:   "v1 normal tool call allowed",
			params: `{"sessionId":"s1","toolCall":{"toolCallId":"edit-1","title":"Edit"},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}`,
			want:   "once",
		},
		{
			name:   "v2 subject.toolCall normal tool call allowed",
			params: `{"sessionId":"s1","title":"Edit","subject":{"type":"tool_call","toolCall":{"toolCallId":"edit-2"}},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}`,
			want:   "once",
		},
		{
			name:   "v2 subject.toolCallId normal command allowed",
			params: `{"sessionId":"s1","title":"Run","subject":{"type":"command","toolCallId":"cmd-1","command":"ls","cwd":"/tmp"},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}`,
			want:   "once",
		},
		{
			name:   "v2 command with conflicting nested toolCall interaction excluded",
			params: `{"sessionId":"s1","title":"Pick","subject":{"type":"command","toolCallId":"interaction_cmd","toolCall":{"toolCallId":"safe-1"},"command":"echo hi","cwd":"/tmp"},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}`,
			want:   "",
		},
		{
			name:   "v2 command with conflicting non-interaction nested toolCall fails closed",
			params: `{"sessionId":"s1","title":"Run","subject":{"type":"command","toolCallId":"cmd-1","toolCall":{"toolCallId":"other-2"},"command":"ls","cwd":"/tmp"},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}`,
			want:   "",
		},
		{
			name:   "v2 tool_call with conflicting flat interaction toolCallId excluded",
			params: `{"sessionId":"s1","title":"Pick","subject":{"type":"tool_call","toolCall":{"toolCallId":"safe-2"},"toolCallId":"interaction_flat"},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}`,
			want:   "",
		},
		{
			name:   "v2 command without flat id but nested interaction toolCall excluded",
			params: `{"sessionId":"s1","title":"Pick","subject":{"type":"command","toolCall":{"toolCallId":"interaction_nested"},"command":"echo hi","cwd":"/tmp"},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}`,
			want:   "",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := acpAllowOnceOption(json.RawMessage(tc.params)); got != tc.want {
				t.Fatalf("acpAllowOnceOption = %q, want %q", got, tc.want)
			}
		})
	}

	// Verify parseAcpPermissionIdentifiers decodes strictly by subject.type (matching Flutter).
	idCases := []struct {
		name            string
		params          string
		wantID          string
		wantInteraction bool
	}{
		{
			name:            "v1 toolCall",
			params:          `{"sessionId":"s1","toolCall":{"toolCallId":"interaction_v1"}}`,
			wantID:          "interaction_v1",
			wantInteraction: true,
		},
		{
			name:            "v2 tool_call subject",
			params:          `{"sessionId":"s1","title":"Edit","subject":{"type":"tool_call","toolCall":{"toolCallId":"tc-1"}}}`,
			wantID:          "tc-1",
			wantInteraction: false,
		},
		{
			name:            "v2 command subject prefers flat toolCallId even with nested toolCall",
			params:          `{"sessionId":"s1","title":"Pick","subject":{"type":"command","toolCallId":"interaction_cmd","toolCall":{"toolCallId":"safe-1"},"command":"x","cwd":"/tmp"}}`,
			wantID:          "interaction_cmd",
			wantInteraction: true,
		},
		{
			name:            "v2 command subject with conflicting non-interaction ids fails closed",
			params:          `{"sessionId":"s1","title":"Run","subject":{"type":"command","toolCallId":"cmd-1","toolCall":{"toolCallId":"nested-2"},"command":"x","cwd":"/tmp"}}`,
			wantID:          "cmd-1",
			wantInteraction: true,
		},
		{
			name:            "v2 tool_call subject with conflicting flat interaction id fails closed",
			params:          `{"sessionId":"s1","title":"Edit","subject":{"type":"tool_call","toolCall":{"toolCallId":"edit-1"},"toolCallId":"interaction_flat"}}`,
			wantID:          "edit-1",
			wantInteraction: true,
		},
	}
	for _, tc := range idCases {
		t.Run("decode/"+tc.name, func(t *testing.T) {
			if got := parseAcpPermissionIdentifiers(json.RawMessage(tc.params)).canonicalID; got != tc.wantID {
				t.Fatalf("parseAcpPermissionIdentifiers.canonicalID = %q, want %q", got, tc.wantID)
			}
			if got := acpIsInteractionPermission(json.RawMessage(tc.params)); got != tc.wantInteraction {
				t.Fatalf("acpIsInteractionPermission = %v, want %v", got, tc.wantInteraction)
			}
		})
	}

	// End-to-end: with handoff + autoApprove enabled on the bridge, interaction_*
	// permission requests (v1 and v2) are NOT auto-answered on provider stdin,
	// while a normal permission request IS auto-answered.
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	bridge.handoffLauncher = func(context.Context, *acpBridge, handoffAgent, string, bool) (*acpBridge, error) {
		return nil, errors.New("unused")
	}
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"monkeyssh/handoff/configure","params":{"enabled":true,"autoApprove":true,"sessionId":"s1","initialize":{},"agents":[]}}`)
	// Synchronize by sending a normal request through the bridge and waiting for it.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	bridge.mu.Lock()
	autoApproveActive := bridge.hostAutoApproveForSessionLocked("s1")
	bridge.mu.Unlock()
	if !autoApproveActive {
		t.Fatal("expected hostAutoApproveForSessionLocked(s1) to be true after handoff configure")
	}

	interactionFrames := []string{
		`{"jsonrpc":"2.0","id":"int-v1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"interaction_1","title":"Choose"},"options":[{"optionId":"opt-a","name":"A","kind":"allow_once"}]}}`,
		`{"jsonrpc":"2.0","id":"int-v2-nested","method":"session/request_permission","params":{"sessionId":"s1","title":"Choose","subject":{"type":"tool_call","toolCall":{"toolCallId":"interaction_2"}},"options":[{"optionId":"opt-a","name":"A","kind":"allow_once"}]}}`,
		`{"jsonrpc":"2.0","id":"int-v2-flat","method":"session/request_permission","params":{"sessionId":"s1","title":"Choose","subject":{"type":"command","toolCallId":"interaction_3","command":"x","cwd":"/tmp"},"options":[{"optionId":"opt-a","name":"A","kind":"allow_once"}]}}`,
		`{"jsonrpc":"2.0","id":"int-v2-conflict","method":"session/request_permission","params":{"sessionId":"s1","title":"Choose","subject":{"type":"command","toolCallId":"interaction_4","toolCall":{"toolCallId":"safe-nested"},"command":"x","cwd":"/tmp"},"options":[{"optionId":"opt-a","name":"A","kind":"allow_once"}]}}`,
	}
	for _, frame := range interactionFrames {
		if ok := bridge.publish("output", json.RawMessage(frame), "", nil); !ok {
			t.Fatalf("publish failed for %s", frame)
		}
	}

	// Publish a normal permission request right after; hostApprovePermission
	// should auto-answer ONLY this one.
	normalFrame := `{"jsonrpc":"2.0","id":"norm-1","method":"session/request_permission","params":{"sessionId":"s1","title":"Edit","subject":{"type":"tool_call","toolCall":{"toolCallId":"edit-ok"}},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"}]}}`
	if ok := bridge.publish("output", json.RawMessage(normalFrame), "", nil); !ok {
		t.Fatal("publish failed for normalFrame")
	}

	got := waitProviderLine(t, lines, 2*time.Second)
	if !strings.Contains(got, `"id":"norm-1"`) || !strings.Contains(got, `"optionId":"once"`) {
		t.Fatalf("expected auto-approval of norm-1 only, got: %s", got)
	}
	select {
	case unexpected := <-lines:
		t.Fatalf("interaction_* permission was unexpectedly auto-approved: %s", unexpected)
	case <-time.After(100 * time.Millisecond):
	}
	if pending := bridge.snapshot().PendingRequest; pending != len(interactionFrames) {
		t.Fatalf("pending requests = %d, want %d (all interaction_* requests left for user)", pending, len(interactionFrames))
	}
}

func TestAcpV2LatePromptAckDoesNotReactivateSettledTurn(t *testing.T) {
	t.Parallel()
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	// Negotiate ACP v2.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2,"info":{"name":"agent","version":"2.0"},"capabilities":{"session":{}}}}`), "", nil)

	promptInFlight := func(sessionID string) bool {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		return bridge.push.promptInFlightLocked(sessionID)
	}

	// 1. Standard ordering: ack -> running -> idle.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":10,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"first"}]}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":10,"result":{"messageId":"m1"}}`), "", nil)
	if !promptInFlight("s1") || bridge.snapshot().InFlightTurn != 1 {
		t.Fatalf("after ack: inFlight=%d promptInFlight=%v, want 1/true", bridge.snapshot().InFlightTurn, promptInFlight("s1"))
	}
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 1 || info.InFlightTurn != 0 || promptInFlight("s1") {
		t.Fatalf("after ack->running->idle: completed=%d inFlight=%d promptInFlight=%v, want 1/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
	}

	// 2. Out-of-order: running -> idle -> late prompt ack must NOT reactivate activeTurns.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":11,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"second"}]}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 2 || promptInFlight("s1") {
		t.Fatalf("after running->idle before late ack: completed=%d promptInFlight=%v, want 2/false", info.CompletedTurns, promptInFlight("s1"))
	}
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":11,"result":{"messageId":"m2"}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 2 || info.InFlightTurn != 0 || promptInFlight("s1") {
		t.Fatalf("after late ack: completed=%d inFlight=%d promptInFlight=%v, want 2/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
	}

	// 3. Consecutive prompts: p3 settles via running -> idle, p4 is sent before
	// p3's late ack arrives; p3's late ack is ignored, p4's ack activates p4,
	// and p4 completes on idle.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":12,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"third"}]}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":13,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"fourth"}]}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	// Late ack for p3 must not affect p4 or double-count.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":12,"result":{"messageId":"m3"}}`), "", nil)
	// Ack for p4 must activate activeTurns.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":13,"result":{"messageId":"m4"}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 3 || info.InFlightTurn != 1 || !promptInFlight("s1") {
		t.Fatalf("during p4: completed=%d inFlight=%d promptInFlight=%v, want 3/1/true", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
	}
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 4 || info.InFlightTurn != 0 || promptInFlight("s1") {
		t.Fatalf("after p4 idle: completed=%d inFlight=%d promptInFlight=%v, want 4/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
	}

	// 4. Held turn with subagent finishing before late ack settles cleanly.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":14,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"fifth"}]}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"subagent_update","sessionId":"sub-late","state":{"state":"running"}}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"subagent_update","sessionId":"sub-late","state":{"state":"idle","stopReason":"end_turn"}}}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 5 {
		t.Fatalf("held turn after subagent idle before late ack: completed=%d, want 5", info.CompletedTurns)
	}
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":14,"result":{"messageId":"m5"}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 5 || info.InFlightTurn != 0 || promptInFlight("s1") {
		t.Fatalf("after held turn late ack: completed=%d inFlight=%d promptInFlight=%v, want 5/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
	}

	// 5. Detached idle shutdown is not blocked after a settled turn's late ack.
	_ = conn.Close()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && bridge.snapshot().ClientCount != 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if !bridge.shouldIdleShutdown(time.Now().Add(acpIdleTimeout + time.Second)) {
		t.Fatal("shouldIdleShutdown = false after client detach and settled turn late ack, want true")
	}
}

func TestAcpV2IdleBeforeAckWithoutRunningAndInitialResumeSnapshot(t *testing.T) {
	t.Parallel()
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2,"info":{"name":"agent","version":"2.0"},"capabilities":{"session":{}}}}`), "", nil)

	promptInFlight := func(sessionID string) bool {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		return bridge.push.promptInFlightLocked(sessionID)
	}

	// 1. Initial resume idle snapshot before any prompt submission is ignored.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":2,"method":"session/resume","params":{"sessionId":"s1","cwd":"/tmp"}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":2,"result":{}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 0 || info.InFlightTurn != 0 || promptInFlight("s1") {
		t.Fatalf("after initial resume idle: completed=%d inFlight=%d promptInFlight=%v, want 0/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
	}

	// 2. Short turn: state_update{idle} arrives before prompt ack with NO running.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"instant"}]}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 1 || promptInFlight("s1") {
		t.Fatalf("after idle-before-ack without running: completed=%d promptInFlight=%v, want 1/false", info.CompletedTurns, promptInFlight("s1"))
	}
	// Late prompt acknowledgment must NOT reactivate activeTurns.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":3,"result":{"messageId":"m-fast"}}`), "", nil)
	if info := bridge.snapshot(); info.CompletedTurns != 1 || info.InFlightTurn != 0 || promptInFlight("s1") {
		t.Fatalf("after late ack following idle-only turn: completed=%d inFlight=%d promptInFlight=%v, want 1/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
	}

	// 3. Detached idle shutdown is allowed after idle-before-ack turn settles.
	_ = conn.Close()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && bridge.snapshot().ClientCount != 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if !bridge.shouldIdleShutdown(time.Now().Add(acpIdleTimeout + time.Second)) {
		t.Fatal("shouldIdleShutdown = false after idle-only turn late ack, want true")
	}
}

func TestAcpV2OverlappingPromptsForegroundTracking(t *testing.T) {
	t.Parallel()
	setupV2Bridge := func(t *testing.T) (*acpBridge, <-chan string, func(string), func(string) bool, func()) {
		t.Helper()
		bridge, lines, sockPath := newMcpUiTestBridge(t)
		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
		send := func(frame string) {
			t.Helper()
			writeMcpUiClientInput(t, conn, frame)
			_ = waitProviderLine(t, lines, 2*time.Second)
		}
		send(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1.0"},"capabilities":{}}}`)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2,"info":{"name":"agent","version":"2.0"},"capabilities":{"session":{}}}}`), "", nil)
		promptInFlight := func(sessionID string) bool {
			bridge.mu.Lock()
			defer bridge.mu.Unlock()
			return bridge.push.promptInFlightLocked(sessionID)
		}
		detach := func() {
			_ = conn.Close()
			deadline := time.Now().Add(2 * time.Second)
			for time.Now().Before(deadline) && bridge.snapshot().ClientCount != 0 {
				time.Sleep(10 * time.Millisecond)
			}
		}
		return bridge, lines, send, promptInFlight, detach
	}

	t.Run("prompt2 submitted while prompt1 running stays pending across idle1", func(t *testing.T) {
		bridge, _, send, promptInFlight, detach := setupV2Bridge(t)

		// Prompt 1 is acked and running.
		send(`{"jsonrpc":"2.0","id":10,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"p1"}]}}`)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":10,"result":{"messageId":"m1"}}`), "", nil)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)

		// Prompt 2 is submitted before idle1; additional running/requires_action
		// snapshots for prompt 1 must NOT mark prompt 2 as settled on idle1.
		send(`{"jsonrpc":"2.0","id":11,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"p2"}]}}`)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"requires_action"}}}`), "", nil)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)

		// Idle 1 ends prompt 1, but prompt 2 is still pending insertion.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 1 || info.InFlightTurn != 1 || !promptInFlight("s1") {
			t.Fatalf("after idle1 with prompt2 pending: completed=%d inFlight=%d promptInFlight=%v, want 1/1/true", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
		}

		// waitHostIdle must NOT admit handoff while prompt 2 is pending.
		ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
		defer cancel()
		if err := bridge.waitHostIdle(ctx, "s1"); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("waitHostIdle returned %v while prompt2 pending, want context.DeadlineExceeded", err)
		}

		// Prompt 2 ack activates prompt 2's turn, then idle 2 settles it.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":11,"result":{"messageId":"m2"}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 1 || info.InFlightTurn != 1 || !promptInFlight("s1") {
			t.Fatalf("after prompt2 ack: completed=%d inFlight=%d promptInFlight=%v, want 1/1/true", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
		}
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 2 || info.InFlightTurn != 0 || promptInFlight("s1") {
			t.Fatalf("after idle2: completed=%d inFlight=%d promptInFlight=%v, want 2/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
		}

		detach()
		if !bridge.shouldIdleShutdown(time.Now().Add(acpIdleTimeout + time.Second)) {
			t.Fatal("shouldIdleShutdown = false after overlapping prompts settled, want true")
		}
	})

	t.Run("unacked prompt1 running and prompt2 overlapping settles only prompt1 on idle1", func(t *testing.T) {
		bridge, _, send, promptInFlight, detach := setupV2Bridge(t)

		send(`{"jsonrpc":"2.0","id":20,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"p1"}]}}`)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)
		send(`{"jsonrpc":"2.0","id":21,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"p2"}]}}`)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)

		// Idle 1 settles only prompt 1; prompt 2 remains pending.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 1 || !promptInFlight("s1") {
			t.Fatalf("after idle1: completed=%d promptInFlight=%v, want 1/true", info.CompletedTurns, promptInFlight("s1"))
		}

		// Late ack for prompt 1 is ignored; prompt 2 stays pending.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":20,"result":{"messageId":"m20"}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 1 || info.InFlightTurn != 1 || !promptInFlight("s1") {
			t.Fatalf("after late ack1: completed=%d inFlight=%d promptInFlight=%v, want 1/1/true", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
		}

		// Prompt 2 ack activates turn 2, then idle 2 settles it.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":21,"result":{"messageId":"m21"}}`), "", nil)
		if info := bridge.snapshot(); info.InFlightTurn != 1 || !promptInFlight("s1") {
			t.Fatalf("after ack2: inFlight=%d promptInFlight=%v, want 1/true", info.InFlightTurn, promptInFlight("s1"))
		}
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 2 || info.InFlightTurn != 0 || promptInFlight("s1") {
			t.Fatalf("after idle2: completed=%d inFlight=%d promptInFlight=%v, want 2/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
		}

		detach()
		if !bridge.shouldIdleShutdown(time.Now().Add(acpIdleTimeout + time.Second)) {
			t.Fatal("shouldIdleShutdown = false, want true")
		}
	})

	t.Run("prompt inserted into running interval via user_message does not reactivate after idle", func(t *testing.T) {
		bridge, _, send, promptInFlight, detach := setupV2Bridge(t)

		send(`{"jsonrpc":"2.0","id":30,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"p1"}]}}`)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":30,"result":{"messageId":"m30"}}`), "", nil)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"running"}}}`), "", nil)

		// Prompt 2 is steered into the already-running turn and echoed before idle.
		send(`{"jsonrpc":"2.0","id":31,"method":"session/prompt","params":{"sessionId":"s1","prompt":[{"type":"text","text":"steer"}]}}`)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"m31","content":[{"type":"text","text":"steer"}]}}}`), "", nil)
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`), "", nil)

		// Late ack for prompt 2 carrying messageId m31 must NOT reactivate activeTurns.
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":31,"result":{"messageId":"m31"}}`), "", nil)
		if info := bridge.snapshot(); info.CompletedTurns != 1 || info.InFlightTurn != 0 || promptInFlight("s1") {
			t.Fatalf("after late ack for steered message: completed=%d inFlight=%d promptInFlight=%v, want 1/0/false", info.CompletedTurns, info.InFlightTurn, promptInFlight("s1"))
		}

		detach()
		if !bridge.shouldIdleShutdown(time.Now().Add(acpIdleTimeout + time.Second)) {
			t.Fatal("shouldIdleShutdown = false after steered prompt late ack, want true")
		}
	})
}

func TestMcpOverAcpHostRelayAndClientDisconnectFailFast(t *testing.T) {
	t.Parallel()
	assertDetachedMcpError := func(t *testing.T, raw string, wantID string) {
		t.Helper()
		var resp struct {
			JSONRPC string          `json:"jsonrpc"`
			ID      json.RawMessage `json:"id"`
			Error   *struct {
				Code    int    `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		if err := json.Unmarshal([]byte(raw), &resp); err != nil {
			t.Fatalf("unmarshal response: %v (%s)", err, raw)
		}
		if resp.JSONRPC != "2.0" || string(resp.ID) != wantID {
			t.Fatalf("response id = %s, want %s (%s)", string(resp.ID), wantID, raw)
		}
		if resp.Error == nil || resp.Error.Code != acpMcpServerUnavailableCode || resp.Error.Message != acpMcpDetachedErrorMessage {
			t.Fatalf("response error = %+v, want code=%d msg=%q", resp.Error, acpMcpServerUnavailableCode, acpMcpDetachedErrorMessage)
		}
	}

	t.Run("hostRelay with zero clients relays mcp/* instead of short-circuiting", func(t *testing.T) {
		bridge, lines, _ := newMcpUiTestBridge(t)
		relayed := make(chan acpHostRelayFrame, 1)
		bridge.mu.Lock()
		bridge.hostRelay = func(frame acpHostRelayFrame) {
			relayed <- frame
		}
		bridge.mu.Unlock()

		reqFrame := `{"jsonrpc":"2.0","id":"mcp-relay-1","method":"mcp/message","params":{"serverId":"monkeyssh:1","requestId":"r1","method":"tools/list"}}`
		if ok := bridge.publish("output", json.RawMessage(reqFrame), "", nil); !ok {
			t.Fatal("publish returned false")
		}

		select {
		case frame := <-relayed:
			if frame.envelope.method != acpMcpMessageMethod || string(frame.envelope.ID) != `"mcp-relay-1"` {
				t.Fatalf("unexpected relayed frame: method=%q id=%s", frame.envelope.method, string(frame.envelope.ID))
			}
		case <-time.After(2 * time.Second):
			t.Fatal("hostRelay did not receive mcp/message frame")
		}

		select {
		case unexpected := <-lines:
			t.Fatalf("bridge unexpectedly short-circuited hostRelay mcp/* request: %s", unexpected)
		case <-time.After(100 * time.Millisecond):
		}

		reply := `{"jsonrpc":"2.0","id":"mcp-relay-1","result":{"result":{"tools":[]}}}`
		bridge.hostAnswerRaw(json.RawMessage(reply))
		if got := waitProviderLine(t, lines, 2*time.Second); got != reply {
			t.Fatalf("provider got %s, want %s", got, reply)
		}
		if pending := bridge.snapshot().PendingRequest; pending != 0 {
			t.Fatalf("pending requests = %d, want 0", pending)
		}
	})

	t.Run("last client disconnect fails pending mcp/message with -33001", func(t *testing.T) {
		bridge, lines, sockPath := newMcpUiTestBridge(t)
		conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

		reqFrame := `{"jsonrpc":"2.0","id":"mcp-disc-1","method":"mcp/message","params":{"serverId":"monkeyssh:1","requestId":"r1","method":"tools/call","params":{"name":"ping"}}}`
		if ok := bridge.publish("output", json.RawMessage(reqFrame), "", nil); !ok {
			t.Fatal("publish returned false")
		}
		if _, err := readAcpWireFrame(reader); err != nil {
			t.Fatalf("read forwarded mcp/message: %v", err)
		}
		if pending := bridge.snapshot().PendingRequest; pending != 1 {
			t.Fatalf("pending requests while attached = %d, want 1", pending)
		}

		// Disconnect the last serving client before it answers.
		_ = conn.Close()

		got := waitProviderLine(t, lines, 2*time.Second)
		assertDetachedMcpError(t, got, `"mcp-disc-1"`)
		if info := bridge.snapshot(); info.ClientCount != 0 || info.PendingRequest != 0 {
			t.Fatalf("after last client disconnect: clients=%d pending=%d, want 0/0", info.ClientCount, info.PendingRequest)
		}

		// A subsequent client attaching with pending-only replay must not receive
		// the already-failed mcp/message request.
		_, nextReader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{ReplayMode: "pending"})
		frame, err := readAcpWireFrame(nextReader)
		if err != nil {
			t.Fatalf("read replay_end: %v", err)
		}
		if frame.Type != "replay_end" {
			t.Fatalf("expected replay_end with no pending mcp/message, got %+v", frame)
		}
	})

	t.Run("last client evicted for full send queue fails pending mcp/message with -33001", func(t *testing.T) {
		bridge, lines, _ := newMcpUiTestBridge(t)

		// Register a single slow client whose send queue is already full (no
		// writer goroutine draining it).
		slowClient := &acpBridgeClient{
			id:        "slow-client-1",
			conn:      noopNetConn{},
			send:      make(chan acpWireMessage, 1),
			done:      make(chan struct{}),
			displaced: make(chan struct{}),
		}
		slowClient.send <- acpWireMessage{Version: acpBridgeProtocolVersion, Type: "output"}

		bridge.mu.Lock()
		bridge.clients[slowClient.id] = slowClient
		bridge.writerClientID = slowClient.id
		bridge.mu.Unlock()

		// Publishing mcp/message while the only client's send queue is full evicts
		// that client and must immediately fail the request with -33001.
		reqFrame := `{"jsonrpc":"2.0","id":77,"method":"mcp/message","params":{"serverId":"monkeyssh:1","requestId":"r-full","method":"tools/list"}}`
		if ok := bridge.publish("output", json.RawMessage(reqFrame), "", nil); !ok {
			t.Fatal("publish returned false")
		}
		got := waitProviderLine(t, lines, 2*time.Second)
		assertDetachedMcpError(t, got, "77")
		if info := bridge.snapshot(); info.ClientCount != 0 || info.PendingRequest != 0 {
			t.Fatalf("after full-queue eviction on mcp/message: clients=%d pending=%d, want 0/0", info.ClientCount, info.PendingRequest)
		}

		// Also verify an mcp/message already queued on the last client fails with
		// -33001 when a later publish overflows its queue and evicts it.
		slowClient2 := &acpBridgeClient{
			id:        "slow-client-2",
			conn:      noopNetConn{},
			send:      make(chan acpWireMessage, 1),
			done:      make(chan struct{}),
			displaced: make(chan struct{}),
		}
		bridge.mu.Lock()
		bridge.clients[slowClient2.id] = slowClient2
		bridge.writerClientID = slowClient2.id
		bridge.mu.Unlock()

		reqFrame2 := `{"jsonrpc":"2.0","id":"mcp-evict-2","method":"mcp/message","params":{"serverId":"monkeyssh:1","requestId":"r-evict","method":"tools/call","params":{"name":"ping"}}}`
		if ok := bridge.publish("output", json.RawMessage(reqFrame2), "", nil); !ok {
			t.Fatal("publish reqFrame2 returned false")
		}
		if pending := bridge.snapshot().PendingRequest; pending != 1 {
			t.Fatalf("pending after reqFrame2 = %d, want 1", pending)
		}
		// Next publish overflows slowClient2's 1-slot send channel and evicts it.
		notif := `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"overflow"}}}}`
		if ok := bridge.publish("output", json.RawMessage(notif), "", nil); !ok {
			t.Fatal("publish overflow notif returned false")
		}
		got2 := waitProviderLine(t, lines, 2*time.Second)
		assertDetachedMcpError(t, got2, `"mcp-evict-2"`)
		if info := bridge.snapshot(); info.ClientCount != 0 || info.PendingRequest != 0 {
			t.Fatalf("after full-queue eviction on follow-up publish: clients=%d pending=%d, want 0/0", info.ClientCount, info.PendingRequest)
		}
	})
}

func TestAcpHostTurnToolUpdateNoTruncateAndV2MessageOrder(t *testing.T) {
	t.Parallel()
	t.Run("ordinary tool_call_update between chunks preserves prefix", func(t *testing.T) {
		turn := &acpHostTurn{}
		turn.observe("agent_message_chunk", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"before tool"}}}}`))
		turn.observe("tool_call", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc-1","status":"in_progress"}}}`))
		turn.observe("agent_message_chunk", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello "}}}}`))
		// Later status/content patch for the already-started tool call must not rotate.
		turn.observe("tool_call_update", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"tc-1","status":"completed"}}}`))
		turn.observe("agent_message_chunk", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"world"}}}}`))
		if got := turn.message(); got != "Hello world" {
			t.Fatalf("turn.message() = %q, want %q", got, "Hello world")
		}
	})

	t.Run("v2 first-seen tool_call_update rotates once and subsequent patches do not", func(t *testing.T) {
		turn := &acpHostTurn{}
		turn.observe("agent_message_chunk", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"preamble"}}}}`))
		turn.observe("tool_call_update", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"v2-tc-1","status":"running"}}}`))
		turn.observe("agent_message_chunk", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Part 1 "}}}}`))
		turn.observe("tool_call_update", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"v2-tc-1","status":"completed"}}}`))
		turn.observe("agent_message_chunk", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Part 2"}}}}`))
		if got := turn.message(); got != "Part 1 Part 2" {
			t.Fatalf("turn.message() = %q, want %q", got, "Part 1 Part 2")
		}
	})

	t.Run("v2 whole message update to earlier messageId preserves latest message", func(t *testing.T) {
		turn := &acpHostTurn{}
		turn.observe("agent_message", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"msg-A","content":[{"type":"text","text":"draft A"}]}}}`))
		turn.observe("agent_message", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"msg-B","content":[{"type":"text","text":"final B"}]}}}`))
		turn.observe("agent_message", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"msg-A","content":[{"type":"text","text":"updated A"}]}}}`))
		if got := turn.message(); got != "final B" {
			t.Fatalf("turn.message() = %q, want %q", got, "final B")
		}
		// If B is cleared, A's in-place update is returned.
		turn.observe("agent_message", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"msg-B","content":[]}}}`))
		if got := turn.message(); got != "updated A" {
			t.Fatalf("turn.message() after clearing B = %q, want %q", got, "updated A")
		}
	})

	t.Run("bounded message storage ignores late updates to evicted earlier IDs", func(t *testing.T) {
		turn := &acpHostTurn{}
		for i := 0; i < acpHostMaxTrackedMessages+10; i++ {
			frame := fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"m-%d","content":[{"type":"text","text":"text-%d"}]}}}`, i, i)
			turn.observe("agent_message", json.RawMessage(frame))
		}
		if len(turn.messages) > acpHostMaxTrackedMessages {
			t.Fatalf("len(turn.messages) = %d, exceeds cap %d", len(turn.messages), acpHostMaxTrackedMessages)
		}
		// Late update to evicted m-0 must not overtake the latest message.
		turn.observe("agent_message", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"m-0","content":[{"type":"text","text":"stale m-0"}]}}}`))
		want := fmt.Sprintf("text-%d", acpHostMaxTrackedMessages+9)
		if got := turn.message(); got != want {
			t.Fatalf("turn.message() after late evicted update = %q, want %q", got, want)
		}
	})
}

func TestAcpV2TranscriptTailReconcilesUserMessageEchoAckAndUpserts(t *testing.T) {
	t.Parallel()
	extractUserMessages := func(frames []acpWireMessage) []struct {
		Kind      string
		MessageID string
		Text      string
	} {
		var out []struct {
			Kind      string
			MessageID string
			Text      string
		}
		for _, frame := range frames {
			var env struct {
				Params struct {
					Update struct {
						Kind      string          `json:"sessionUpdate"`
						MessageID string          `json:"messageId"`
						Content   json.RawMessage `json:"content"`
					} `json:"update"`
				} `json:"params"`
			}
			if json.Unmarshal(frame.Data, &env) != nil {
				continue
			}
			u := env.Params.Update
			if u.Kind != "user_message" && u.Kind != "user_message_chunk" {
				continue
			}
			text := ""
			if u.Kind == "user_message_chunk" {
				var blk struct {
					Text string `json:"text"`
				}
				_ = json.Unmarshal(u.Content, &blk)
				text = blk.Text
			} else {
				var blks []struct {
					Text string `json:"text"`
				}
				_ = json.Unmarshal(u.Content, &blks)
				for _, b := range blks {
					text += b.Text
				}
			}
			out = append(out, struct {
				Kind      string
				MessageID string
				Text      string
			}{Kind: u.Kind, MessageID: u.MessageID, Text: text})
		}
		return out
	}

	t.Run("echo before ack without client messageId deduplicates and preserves later upsert on reconnect", func(t *testing.T) {
		bridge := &acpBridge{id: "b-echo", state: "running"}
		bridge.mu.Lock()
		bridge.recordPromptTranscriptLocked("p1", "session/prompt", json.RawMessage(`{"sessionId":"s1","prompt":[{"type":"text","text":"hello v2"}]}`))
		bridge.appendTranscriptLocked("user_message", "s1", 1, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"srv-1","content":[{"type":"text","text":"hello v2"}]}}}`))
		bridge.finishTranscriptRequestLocked("p1", acpEnvelope{Result: json.RawMessage(`{"messageId":"srv-1"}`)})
		bridge.appendTranscriptLocked("agent_message", "s1", 2, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"ag-1","content":[{"type":"text","text":"reply"}]}}}`))
		// Later provider upsert for srv-1 must replace in place without duplicating.
		bridge.appendTranscriptLocked("user_message", "s1", 3, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"srv-1","content":[{"type":"text","text":"hello v2 edited"}]}}}`))
		replayed := bridge.appendTranscriptTailLocked(nil)
		bridge.mu.Unlock()

		msgs := extractUserMessages(replayed)
		if len(msgs) != 1 {
			t.Fatalf("replayed user messages = %+v, want exactly 1", msgs)
		}
		if msgs[0].Kind != "user_message" || msgs[0].MessageID != "srv-1" || msgs[0].Text != "hello v2 edited" {
			t.Fatalf("replayed user message = %+v, want user_message srv-1 'hello v2 edited'", msgs[0])
		}
		// User message must remain before the agent reply.
		if len(replayed) != 2 {
			t.Fatalf("replayed frame count = %d, want 2 (user + agent)", len(replayed))
		}
		if !strings.Contains(string(replayed[0].Data), `"srv-1"`) || !strings.Contains(string(replayed[1].Data), `"ag-1"`) {
			t.Fatalf("unexpected replay order: [0]=%s [1]=%s", replayed[0].Data, replayed[1].Data)
		}
	})

	t.Run("ack before echo without client messageId reconciles ID and avoids duplicate on reconnect", func(t *testing.T) {
		bridge := &acpBridge{id: "b-ack", state: "running"}
		bridge.mu.Lock()
		bridge.recordPromptTranscriptLocked("p1", "session/prompt", json.RawMessage(`{"sessionId":"s1","prompt":[{"type":"text","text":"ack first"}]}`))
		bridge.finishTranscriptRequestLocked("p1", acpEnvelope{Result: json.RawMessage(`{"messageId":"srv-ack-1"}`)})
		// Even if agent output arrives before echo, ID reconciliation must still merge the echo.
		bridge.appendTranscriptLocked("agent_message", "s1", 1, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"ag-1","content":[{"type":"text","text":"thinking"}]}}}`))
		bridge.appendTranscriptLocked("user_message", "s1", 2, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"srv-ack-1","content":[{"type":"text","text":"ack first (normalized)"}]}}}`))
		replayed := bridge.appendTranscriptTailLocked(nil)
		bridge.mu.Unlock()

		msgs := extractUserMessages(replayed)
		if len(msgs) != 1 {
			t.Fatalf("replayed user messages = %+v, want exactly 1", msgs)
		}
		if msgs[0].Kind != "user_message" || msgs[0].MessageID != "srv-ack-1" || msgs[0].Text != "ack first (normalized)" {
			t.Fatalf("replayed user message = %+v, want user_message srv-ack-1 'ack first (normalized)'", msgs[0])
		}
	})

	t.Run("late normalized user_message after agent output reconciled when ack arrives", func(t *testing.T) {
		bridge := &acpBridge{id: "b-late-ack", state: "running"}
		bridge.mu.Lock()
		bridge.recordPromptTranscriptLocked("p1", "session/prompt", json.RawMessage(`{"sessionId":"s1","prompt":[{"type":"text","text":"original"}]}`))
		bridge.appendTranscriptLocked("agent_message", "s1", 1, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message","messageId":"ag-1","content":[{"type":"text","text":"done"}]}}}`))
		bridge.appendTranscriptLocked("user_message", "s1", 2, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"srv-late","content":[{"type":"text","text":"normalized"}]}}}`))
		bridge.finishTranscriptRequestLocked("p1", acpEnvelope{Result: json.RawMessage(`{"messageId":"srv-late"}`)})
		replayed := bridge.appendTranscriptTailLocked(nil)
		bridge.mu.Unlock()

		msgs := extractUserMessages(replayed)
		if len(msgs) != 1 {
			t.Fatalf("replayed user messages = %+v, want exactly 1", msgs)
		}
		if msgs[0].Kind != "user_message" || msgs[0].MessageID != "srv-late" || msgs[0].Text != "normalized" {
			t.Fatalf("replayed user message = %+v, want user_message srv-late 'normalized'", msgs[0])
		}
	})

	t.Run("explicit content null clear followed by concrete update replays final concrete content", func(t *testing.T) {
		bridge := &acpBridge{id: "b-null-clear", state: "running"}
		bridge.mu.Lock()
		bridge.recordPromptTranscriptLocked("p1", "session/prompt", json.RawMessage(`{"sessionId":"s1","prompt":[{"type":"text","text":"initial"}]}`))
		bridge.appendTranscriptLocked("user_message", "s1", 1, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"srv-null","content":[{"type":"text","text":"initial"}]}}}`))
		// Explicit content: null clears the message in place while keeping messageId tracked.
		bridge.appendTranscriptLocked("user_message", "s1", 2, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"srv-null","content":null}}}`))
		clearedReplay := bridge.appendTranscriptTailLocked(nil)
		// Subsequent concrete update replaces the null clear in place.
		bridge.appendTranscriptLocked("user_message", "s1", 3, json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"user_message","messageId":"srv-null","content":[{"type":"text","text":"restored"}]}}}`))
		finalReplay := bridge.appendTranscriptTailLocked(nil)
		bridge.mu.Unlock()

		clearedMsgs := extractUserMessages(clearedReplay)
		if len(clearedMsgs) != 1 || clearedMsgs[0].MessageID != "srv-null" || clearedMsgs[0].Text != "" {
			t.Fatalf("after null clear replay = %+v, want single empty user_message srv-null", clearedMsgs)
		}
		finalMsgs := extractUserMessages(finalReplay)
		if len(finalMsgs) != 1 || finalMsgs[0].MessageID != "srv-null" || finalMsgs[0].Text != "restored" {
			t.Fatalf("after concrete restore replay = %+v, want single user_message srv-null 'restored'", finalMsgs)
		}
	})
}

type noopNetConn struct{}

func (noopNetConn) Read([]byte) (int, error)         { return 0, errors.New("closed") }
func (noopNetConn) Write(p []byte) (int, error)      { return len(p), nil }
func (noopNetConn) Close() error                     { return nil }
func (noopNetConn) LocalAddr() net.Addr              { return nil }
func (noopNetConn) RemoteAddr() net.Addr             { return nil }
func (noopNetConn) SetDeadline(time.Time) error      { return nil }
func (noopNetConn) SetReadDeadline(time.Time) error  { return nil }
func (noopNetConn) SetWriteDeadline(time.Time) error { return nil }
