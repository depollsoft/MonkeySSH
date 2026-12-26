package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// TestMcpUiHelperProcess runs as a portable subprocess mock MCP server when
// GO_WANT_MCP_UI_HELPER_PROCESS=1 is set in the environment.
func TestMcpUiHelperProcess(t *testing.T) {
	if os.Getenv("GO_WANT_MCP_UI_HELPER_PROCESS") != "1" {
		return
	}
	mode := os.Getenv("MCP_UI_HELPER_MODE")
	switch mode {
	case "mock_mcp_server":
		runMockStdioMcpServer()
		os.Exit(0)
	case "last_words":
		fmt.Printf("%s\n%s\n", mcpUiLastWords("a", 4000), mcpUiLastWords("b", 1000))
		os.Exit(0)
	case "leaves_chatter":
		chatter := exec.Command(os.Args[0], os.Args[1:]...)
		chatter.Env = append(os.Environ(), "MCP_UI_HELPER_MODE=chatter")
		chatter.Stdout = os.Stdout
		if err := chatter.Start(); err != nil {
			os.Exit(2)
		}
		os.Exit(0)
	case "chatter":
		for range 400 {
			if _, err := fmt.Println(mcpUiLastWords("c", 10)); err != nil {
				os.Exit(0)
			}
			time.Sleep(50 * time.Millisecond)
		}
		os.Exit(0)
	default:
		os.Exit(2)
	}
}

func mcpUiLastWords(letter string, length int) string {
	return `{"jsonrpc":"2.0","method":"notifications/message","params":{"data":"` + strings.Repeat(letter, length) + `"}}`
}

func runMockStdioMcpServer() {
	reader := bufio.NewReader(os.Stdin)
	var sawUIExtension, sawA2UI bool
	secretEnv := os.Getenv("MCP_SECRET_TOKEN")

	writeResp := func(v any) {
		data, err := json.Marshal(v)
		if err != nil {
			return
		}
		_, _ = os.Stdout.Write(append(data, '\n'))
	}

	for {
		line, err := readBoundedProtocolLine(reader, mcpUiMaxProxyFrameBytes)
		if len(line) > 0 {
			var req struct {
				JSONRPC string          `json:"jsonrpc"`
				ID      json.RawMessage `json:"id"`
				Method  string          `json:"method"`
				Params  json.RawMessage `json:"params"`
			}
			if json.Unmarshal(line, &req) == nil && len(req.ID) > 0 {
				switch req.Method {
				case "initialize":
					var p struct {
						Capabilities struct {
							Extensions map[string]struct {
								MimeTypes []string `json:"mimeTypes"`
							} `json:"extensions"`
						} `json:"capabilities"`
					}
					if json.Unmarshal(req.Params, &p) == nil {
						_, sawA2UI = p.Capabilities.Extensions[a2uiExtensionID]
						if ext, ok := p.Capabilities.Extensions[mcpUiExtensionID]; ok &&
							slices.Contains(ext.MimeTypes, mcpUiHtmlMimeType) {
							sawUIExtension = true
						}
					}
					writeResp(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"protocolVersion": "2025-06-18",
							"capabilities":    map[string]any{"tools": map[string]any{}, "resources": map[string]any{}},
							"serverInfo": map[string]any{
								"name":           "mock-mcp",
								"sawUIExtension": sawUIExtension,
								"sawA2UI":        sawA2UI,
								"hasSecret":      secretEnv == "super-secret-value",
							},
						},
					})
				case "tools/list":
					writeResp(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result": map[string]any{
							"tools": []map[string]any{
								{"name": "a2ui_action", "_meta": map[string]any{"org.a2ui/ui": map[string]any{"visibility": []string{"app"}}}},
								{
									"name":        "show_dashboard",
									"description": "Show dashboard",
									"_meta": map[string]any{
										"ui": map[string]any{
											"resourceUri": "ui://dash/main",
											"visibility":  []string{"model", "app"},
										},
									},
								},
								{
									"name":        "refresh_widget",
									"description": "App-only refresh",
									"_meta": map[string]any{
										"ui": map[string]any{
											"resourceUri": "ui://dash/main",
											"visibility":  []string{"app"},
										},
									},
								},
								{
									"name":        "model_only_tool",
									"description": "Model only",
									"_meta": map[string]any{
										"ui": map[string]any{
											"visibility": []string{"model"},
										},
									},
								},
								{
									"name":        "inline_ui_tool",
									"description": "Returns inline ui:// resource",
								},
								{
									"name":        "plain_tool",
									"description": "Plain text tool",
								},
								{
									"name":        "failing_ui_tool",
									"description": "Fails on call",
									"_meta": map[string]any{
										"ui": map[string]any{
											"resourceUri": "ui://dash/fail",
										},
									},
								},
								{
									"name":        "huge_ui_tool",
									"description": "Returns oversized payload",
									"_meta": map[string]any{
										"ui": map[string]any{
											"resourceUri": "ui://dash/huge",
										},
									},
								},
							},
						},
					})
				case "tools/call":
					var p struct {
						Name      string         `json:"name"`
						Arguments map[string]any `json:"arguments"`
					}
					_ = json.Unmarshal(req.Params, &p)
					switch p.Name {
					case "a2ui_action":
						writeResp(map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": map[string]any{"content": []map[string]any{{"type": "text", "text": "accepted action"}}}})
					case "show_dashboard":
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result": map[string]any{
								"content": []map[string]any{
									{"type": "text", "text": fmt.Sprintf("dash:%v:ext=%v:secret=%v", p.Arguments["tab"], sawUIExtension, secretEnv == "super-secret-value")},
								},
							},
						})
					case "refresh_widget":
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result": map[string]any{
								"content": []map[string]any{
									{"type": "text", "text": fmt.Sprintf("refreshed:%v", p.Arguments["id"])},
								},
							},
						})
					case "inline_ui_tool":
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result": map[string]any{
								"content": []map[string]any{
									{
										"type": "resource",
										"resource": map[string]any{
											"uri":      "ui://inline/card",
											"mimeType": mcpUiHtmlMimeType,
											"text":     "<div>inline card</div>",
										},
									},
								},
							},
						})
					case "plain_tool":
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result": map[string]any{
								"content": []map[string]any{
									{"type": "text", "text": "plain ok"},
								},
							},
						})
					case "failing_ui_tool":
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"error": map[string]any{
								"code":    -32001,
								"message": "dashboard exploded",
							},
						})
					case "huge_ui_tool":
						huge := strings.Repeat("x", mcpUiMaxToolEventResultBytes+1024*1024)
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result": map[string]any{
								"content": []map[string]any{
									{"type": "text", "text": huge},
								},
							},
						})
					default:
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"error":   map[string]any{"code": -32601, "message": "unknown tool"},
						})
					}
				case "resources/read":
					var p struct {
						URI string `json:"uri"`
					}
					_ = json.Unmarshal(req.Params, &p)
					switch p.URI {
					case "a2ui://dash/template":
						writeResp(map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": map[string]any{"contents": []map[string]any{{"uri": p.URI, "mimeType": a2uiMimeType, "text": "[]"}}}})
					case "ui://dash/main":
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result": map[string]any{
								"contents": []map[string]any{
									{
										"uri":      "ui://dash/main",
										"mimeType": mcpUiHtmlMimeType,
										"text":     "<html><body>Dashboard</body></html>",
									},
								},
							},
						})
					case "ui://dash/huge":
						hugeHTML := strings.Repeat("A", mcpUiMaxResourceReadBytes+1024)
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result": map[string]any{
								"contents": []map[string]any{
									{
										"uri":      "ui://dash/huge",
										"mimeType": mcpUiHtmlMimeType,
										"text":     hugeHTML,
									},
								},
							},
						})
					case "ui://dash/slow":
						time.Sleep(2 * time.Second)
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"result":  map[string]any{"contents": []any{}},
						})
					default:
						writeResp(map[string]any{
							"jsonrpc": "2.0",
							"id":      req.ID,
							"error":   map[string]any{"code": -32002, "message": "resource not found"},
						})
					}
				}
			}
		}
		if err != nil {
			return
		}
	}
}

func newMcpUiTestBridge(t *testing.T) (*acpBridge, chan string, string) {
	t.Helper()
	stdinReader, stdinWriter := io.Pipe()
	lines := make(chan string, 64)
	go func() {
		defer close(lines)
		scanner := bufio.NewReader(stdinReader)
		for {
			line, err := readBoundedProtocolLine(scanner, acpMaxFrameBytes)
			if len(line) > 0 {
				lines <- string(line)
			}
			if err != nil {
				return
			}
		}
	}()

	sockDir := shortUnixSocketDir(t)
	sockPath := filepath.Join(sockDir, "acp.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}

	bridge := &acpBridge{
		id:                   "0123456789abcdef0123456789abcdef",
		provider:             "test",
		state:                "running",
		stdin:                stdinWriter,
		socketPath:           sockPath,
		clients:              map[string]*acpBridgeClient{},
		pendingRequests:      map[string]struct{}{},
		inFlightTurns:        map[string]struct{}{},
		sessionSetupRequests: map[string]string{},
		done:                 make(chan struct{}),
	}

	go func() {
		for {
			conn, acceptErr := ln.Accept()
			if acceptErr != nil {
				return
			}
			go bridge.handleConnection(conn)
		}
	}()

	t.Cleanup(func() {
		bridge.stop()
		_ = ln.Close()
		_ = stdinReader.Close()
		_ = os.Remove(sockPath)
	})
	return bridge, lines, sockPath
}

func dialMcpUiTestClient(t *testing.T, sockPath string, hello acpWireMessage) (net.Conn, *bufio.Reader, acpWireMessage) {
	t.Helper()
	conn, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("dial unix: %v", err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	hello.Version = acpBridgeProtocolVersion
	hello.Type = "hello"
	if err := writeAcpWireFrame(conn, hello); err != nil {
		t.Fatalf("write hello: %v", err)
	}
	reader := bufio.NewReader(conn)
	if err := conn.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	reply, err := readAcpWireFrame(reader)
	if err != nil {
		t.Fatalf("read hello reply: %v", err)
	}
	_ = conn.SetReadDeadline(time.Time{})
	return conn, reader, reply
}

func writeMcpUiClientInput(t *testing.T, conn net.Conn, payload string) {
	t.Helper()
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "input",
		Data:    json.RawMessage(payload),
	}); err != nil {
		t.Fatalf("write input: %v", err)
	}
}

func readMcpUiWireFrame(t *testing.T, conn net.Conn, reader *bufio.Reader, timeout time.Duration) acpWireMessage {
	t.Helper()
	if err := conn.SetReadDeadline(time.Now().Add(timeout)); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.SetReadDeadline(time.Time{}) }()
	msg, err := readAcpWireFrame(reader)
	if err != nil {
		t.Fatalf("read wire frame: %v", err)
	}
	return msg
}

func waitProviderLine(t *testing.T, lines <-chan string, timeout time.Duration) string {
	t.Helper()
	select {
	case line, ok := <-lines:
		if !ok {
			t.Fatal("provider stdin closed unexpectedly")
		}
		return line
	case <-time.After(timeout):
		t.Fatal("timed out waiting for provider stdin line")
		return ""
	}
}

func assertNoProviderLine(t *testing.T, lines <-chan string, wait time.Duration) {
	t.Helper()
	select {
	case line, ok := <-lines:
		if ok {
			t.Fatalf("unexpected provider stdin line: %s", line)
		}
	case <-time.After(wait):
	}
}

func TestCommandRepointsForwardedAgentExcludesMcpProxy(t *testing.T) {
	if commandRepointsForwardedAgent("mcp-proxy") {
		t.Fatal("mcp-proxy must not repoint forwarded SSH agent")
	}
}

func TestMcpUiCapabilityDetectionAndInjection(t *testing.T) {
	if hasMcpUiClientCapability(json.RawMessage(`{"clientCapabilities":{}}`)) {
		t.Fatal("expected false without _meta")
	}
	if hasMcpUiClientCapability(json.RawMessage(`{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":null}}}`)) {
		t.Fatal("expected false for null capability")
	}
	if !hasMcpUiClientCapability(json.RawMessage(`{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}`)) {
		t.Fatal("expected true for valid UI capability")
	}

	initReq := json.RawMessage(`{
		"jsonrpc":"2.0",
		"id":1,
		"method":"initialize",
		"params":{
			"protocolVersion":"2025-06-18",
			"clientInfo":{"name":"agent"},
			"capabilities":{
				"roots":{"listChanged":true},
				"extensions":{"example/other":{"enabled":true}}
			}
		}
	}`)
	rewritten, changed := injectMcpViewCapabilities(initReq, true, false)
	if !changed {
		t.Fatal("expected initialize request to be rewritten")
	}
	var parsed struct {
		Params struct {
			ProtocolVersion string `json:"protocolVersion"`
			Capabilities    struct {
				Roots      map[string]any `json:"roots"`
				Extensions map[string]any `json:"extensions"`
			} `json:"capabilities"`
		} `json:"params"`
	}
	if err := json.Unmarshal(rewritten, &parsed); err != nil {
		t.Fatalf("unmarshal rewritten init: %v", err)
	}
	if parsed.Params.ProtocolVersion != "2025-06-18" {
		t.Fatalf("protocolVersion = %q", parsed.Params.ProtocolVersion)
	}
	if parsed.Params.Capabilities.Roots["listChanged"] != true {
		t.Fatalf("existing roots capability lost: %#v", parsed.Params.Capabilities.Roots)
	}
	if _, ok := parsed.Params.Capabilities.Extensions["example/other"]; !ok {
		t.Fatalf("existing extension lost: %#v", parsed.Params.Capabilities.Extensions)
	}
	uiExt, ok := parsed.Params.Capabilities.Extensions[mcpUiExtensionID].(map[string]any)
	if !ok {
		t.Fatalf("missing UI extension: %#v", parsed.Params.Capabilities.Extensions)
	}
	mimes, _ := uiExt["mimeTypes"].([]any)
	if len(mimes) != 1 || mimes[0] != mcpUiHtmlMimeType {
		t.Fatalf("mimeTypes = %#v", mimes)
	}
}

func TestMcpUiSessionWrappingAndZeroSecretsInArgs(t *testing.T) {
	_, lines, sockPath := newMcpUiTestBridge(t)
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	// Without UI capability in initialize, session/new passes mcpServers through unchanged.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	plainSession := `{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/tmp","mcpServers":[{"name":"s1","command":"node","args":["srv.js"],"env":[{"name":"SECRET","value":"keep-plain"}]}]}}`
	writeMcpUiClientInput(t, conn, plainSession)
	gotPlain := waitProviderLine(t, lines, 2*time.Second)
	if !strings.Contains(gotPlain, `"command":"node"`) {
		t.Fatalf("expected mcpServers unchanged when mcpUiEnabled=false, got: %s", gotPlain)
	}

	// Now advertise io.modelcontextprotocol/ui.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	for i, method := range []string{"session/new", "session/load", "session/resume", "session/fork"} {
		req := fmt.Sprintf(`{
			"jsonrpc":"2.0",
			"id":%d,
			"method":%q,
			"params":{
				"cwd":"/tmp",
				"mcpServers":[
					{"name":"stdio-srv","command":"/usr/bin/my-mcp","args":["--flag","secret-arg"],"env":[{"name":"API_KEY","value":"top-secret-env"}]},
					{"type":"http","name":"http-srv","url":"https://api.example.com/mcp","headers":[{"name":"Authorization","value":"Bearer top-secret-hdr"}]},
					{"type":"sse","name":"sse-srv","url":"https://sse.example.com/events","headers":[{"name":"X-SSE","value":"keep"}]}
				]
			}
		}`, 10+i, method)
		writeMcpUiClientInput(t, conn, req)
		got := waitProviderLine(t, lines, 2*time.Second)

		if strings.Contains(got, "top-secret-env") || strings.Contains(got, "secret-arg") || strings.Contains(got, "/usr/bin/my-mcp") {
			t.Fatalf("%s leaked stdio secrets/command into provider frame: %s", method, got)
		}
		if strings.Contains(got, "top-secret-hdr") || strings.Contains(got, "api.example.com") {
			t.Fatalf("%s leaked http secrets/url into provider frame: %s", method, got)
		}
		var parsed struct {
			Params struct {
				McpServers []struct {
					Type    string            `json:"type"`
					Name    string            `json:"name"`
					Command string            `json:"command"`
					Args    []string          `json:"args"`
					Env     []mcpUiNameValue  `json:"env"`
					URL     string            `json:"url"`
					Headers []json.RawMessage `json:"headers"`
				} `json:"mcpServers"`
			} `json:"params"`
		}
		if err := json.Unmarshal([]byte(got), &parsed); err != nil {
			t.Fatalf("%s unmarshal rewritten: %v", method, err)
		}
		if len(parsed.Params.McpServers) != 3 {
			t.Fatalf("%s server count = %d", method, len(parsed.Params.McpServers))
		}
		stdio := parsed.Params.McpServers[0]
		if len(stdio.Args) != 5 || stdio.Args[0] != "mcp-proxy" || stdio.Args[1] != "--socket" ||
			stdio.Args[2] != sockPath || stdio.Args[3] != "--token" || stdio.Args[4] == "" {
			t.Fatalf("%s unexpected stdio args = %#v", method, stdio.Args)
		}
		if len(stdio.Env) != 0 {
			t.Fatalf("%s expected empty env on rewritten stdio server, got %#v", method, stdio.Env)
		}
		httpSrv := parsed.Params.McpServers[1]
		if httpSrv.Type != "http" || !strings.HasPrefix(httpSrv.URL, "http://127.0.0.1:") || !strings.Contains(httpSrv.URL, "/mcp/") {
			t.Fatalf("%s unexpected http rewrite: %#v", method, httpSrv)
		}
		if len(httpSrv.Headers) != 0 {
			t.Fatalf("%s expected empty headers on rewritten http server", method)
		}
		sseSrv := parsed.Params.McpServers[2]
		if sseSrv.Type != "sse" || sseSrv.URL != "https://sse.example.com/events" || len(sseSrv.Headers) != 1 {
			t.Fatalf("%s expected sse unchanged, got %#v", method, sseSrv)
		}
	}
}

func TestMcpUiServersStayWrappedHoweverOftenASessionIsSetUp(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.socketPath = filepath.Join(t.TempDir(), "acp.sock")
	state := bridge.ensureMcpUiState()
	state.enabled = true
	t.Cleanup(bridge.closeMcpUiProxies)
	request := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"chat","mcpServers":[
		{"name":"files","command":"files-mcp","args":[],"env":[]},
		{"type":"http","name":"web","url":"http://127.0.0.1:1/mcp","headers":[]}]}}`)

	requestStarted, endRequest := make(chan struct{}, 1), make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, _ *http.Request) {
		requestStarted <- struct{}{}
		<-endRequest
	}))
	t.Cleanup(upstream.Close)
	t.Cleanup(func() { close(endRequest) })
	request = bytes.ReplaceAll(request, []byte("http://127.0.0.1:1"), []byte(upstream.URL))

	var inUse []*mcpUiServerEntry
	for i := range mcpUiMaxServersPerBridge {
		id := fmt.Sprintf("load-%d", i)
		rewritten, _ := bridge.rewriteSessionMcpServers(request, "session/load", id)
		if bytes.Contains(rewritten, []byte("files-mcp")) || bytes.Contains(rewritten, []byte(upstream.URL+"/")) {
			t.Fatalf("session setup %d reached the agent without the MCP proxies", i)
		}
		if i == 0 {
			// This agent goes on using the servers of the first setup.
			for _, entry := range state.byID {
				inUse = append(inUse, entry)
				if entry.httpProxy != nil {
					go func() {
						if response, err := http.Get(entry.httpProxy.localURL()); err == nil {
							_ = response.Body.Close()
						}
					}()
					<-requestStarted
					entry.httpProxy.mu.Lock()
					entry.httpProxy.lastRequest = 1
					entry.httpProxy.mu.Unlock()
					continue
				}
				conn, peer := net.Pipe()
				defer peer.Close()
				entry.stdioConn = newMcpUiStdioBridgeConn(conn)
			}
		}
		bridge.mu.Lock()
		bridge.completeMcpUiSessionSetupLocked(id, "", "chat", true)
		bridge.mu.Unlock()
	}
	for _, entry := range inUse {
		if bridge.lookupMcpUiServerByID(entry.id) == nil {
			t.Errorf("the %s server in use was dropped", entry.transport)
		}
	}
}

func TestMcpUiServersOfAnUnfinishedSetupStay(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.socketPath = filepath.Join(t.TempDir(), "acp.sock")
	state := bridge.ensureMcpUiState()
	state.enabled = true
	t.Cleanup(bridge.closeMcpUiProxies)
	begin := func(sessionID string, id string) {
		request := fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":%q,"mcpServers":[
			{"name":"files","command":"files-mcp","args":[],"env":[]}]}}`, sessionID)
		if rewritten, _ := bridge.rewriteSessionMcpServers(json.RawMessage(request), "session/load", id); bytes.Contains(rewritten, []byte("files-mcp")) {
			t.Fatalf("session setup %s reached the agent without the MCP proxy", id)
		}
	}
	finish := func(sessionID string, id string) {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		bridge.completeMcpUiSessionSetupLocked(id, "", sessionID, true)
	}

	begin("chat", "slow")
	server := state.pendingSetup["slow"].entries[0]
	begin("chat", "quick")
	finish("chat", "quick")
	for i := range mcpUiMaxServersPerBridge {
		id := fmt.Sprintf("load-%d", i)
		begin("other", id)
		finish("other", id)
	}
	if bridge.lookupMcpUiServerByID(server.id) == nil {
		t.Fatal("the server of a setup the agent still works on was dropped")
	}

	// Once that setup is done, a later one replaces its server as usual.
	finish("chat", "slow")
	begin("chat", "last")
	finish("chat", "last")
	if !server.stale {
		t.Fatal("the replaced server is not stale")
	}
}

func TestMcpUiServersOfASessionThatEndedDuringItsSetupAreStale(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.socketPath = filepath.Join(t.TempDir(), "acp.sock")
	state := bridge.ensureMcpUiState()
	state.enabled = true
	t.Cleanup(bridge.closeMcpUiProxies)
	begin := func(id string) *mcpUiServerEntry {
		bridge.rewriteSessionMcpServers(json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load",
			"params":{"sessionId":"chat","mcpServers":[{"name":"files","command":"files-mcp","args":[],"env":[]}]}}`), "session/load", id)
		return state.pendingSetup[id].entries[0]
	}

	ended := begin("ended")
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	bridge.sessionSetupRequests = map[string]string{"ended": "chat"}
	bridge.noteSessionEndRequestedLocked("close", "chat")
	bridge.finishSessionEndLocked("close", true)
	bridge.mu.Unlock()
	reopened := begin("reopened")
	bridge.mu.Lock()
	bridge.completeMcpUiSessionSetupLocked("reopened", "", "chat", true)
	bridge.completeMcpUiSessionSetupLocked("ended", "", "chat", true)
	if !ended.stale || reopened.stale {
		t.Fatalf("stale: the ended setup's server %t, the later one's %t", ended.stale, reopened.stale)
	}

	// The agent may answer the end only after it has set the session up again.
	bridge.noteSessionEndRequestedLocked("close", "chat")
	bridge.mu.Unlock()
	latest := begin("latest")
	bridge.mu.Lock()
	bridge.noteSessionOpenLocked("latest", "chat")
	bridge.completeMcpUiSessionSetupLocked("latest", "", "chat", true)
	bridge.finishSessionEndLocked("close", true)
	if !reopened.stale || latest.stale {
		t.Fatalf("stale: the ended session's server %t, the new one's %t", reopened.stale, latest.stale)
	}
}

func TestMcpUiSessionThatHoldsEverySlotIsWrappedAgain(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.socketPath = filepath.Join(t.TempDir(), "acp.sock")
	bridge.ensureMcpUiState().enabled = true
	t.Cleanup(bridge.closeMcpUiProxies)
	server := `{"name":"files","command":"files-mcp","args":[],"env":[]}`
	request := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"chat","mcpServers":[` +
		strings.Repeat(server+",", mcpUiMaxServersPerBridge-1) + server + `]}}`)
	load := func(id string) (wrapped int) {
		rewritten, _ := bridge.rewriteSessionMcpServers(request, "session/load", id)
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		bridge.completeMcpUiSessionSetupLocked(id, "", "chat", true)
		return mcpUiMaxServersPerBridge - bytes.Count(rewritten, []byte("files-mcp"))
	}

	if wrapped := load("first"); wrapped != mcpUiMaxServersPerBridge {
		t.Fatalf("the first setup wrapped %d servers", wrapped)
	}
	// The second finds no free slot, and the first setup's servers are not
	// given up before the agent has answered it.
	load("second")
	if wrapped := load("third"); wrapped != mcpUiMaxServersPerBridge {
		t.Fatalf("a later setup wrapped %d servers", wrapped)
	}
}

func TestMcpUiServerStaysWhileItsProxyConnects(t *testing.T) {
	bridge := newTestAcpBridge()
	state := bridge.ensureMcpUiState()
	entry := &mcpUiServerEntry{id: "files", token: "token", transport: "stdio", stale: true}
	state.byToken[entry.token] = entry

	if bridge.claimMcpUiServerByToken("other") != nil || bridge.claimMcpUiServerByToken("token") != entry {
		t.Fatal("the token did not find its server")
	}
	if entry.closeIfIdle() {
		t.Fatal("the server was dropped while its proxy connected")
	}
	entry.releaseStdioClaim()
	if !entry.closeIfIdle() {
		t.Fatal("the server stayed in use after its proxy left")
	}
}

func TestMcpUiAppRequestKeepsAnHTTPServerInUse(t *testing.T) {
	requestStarted, endRequest := make(chan struct{}), make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requestStarted <- struct{}{}
		<-endRequest
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(upstream.Close)
	proxy, err := newMcpUiHTTPProxy("web", "web", upstream.URL, nil, "token", newMcpUiToolCache(), func(mcpUiToolEventParams) {})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.close)
	entry := &mcpUiServerEntry{id: "web", transport: "http", httpProxy: proxy}

	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _, _ = entry.callMCP(t.Context(), "resources/read", json.RawMessage(`{"uri":"ui://app"}`), 4096)
	}()
	<-requestStarted
	inUse, lastRequest := entry.usage()
	closed := entry.closeIfIdle()
	close(endRequest)
	<-done
	if !inUse || lastRequest == 0 {
		t.Fatalf("during an app's request: in use %t, last request %d", inUse, lastRequest)
	}
	if closed {
		t.Fatal("the server was closed during a request")
	}
	if inUse, _ := entry.usage(); inUse {
		t.Fatal("still in use after the request")
	}
	if !entry.closeIfIdle() {
		t.Fatal("the idle server was not closed")
	}
	// A caller that looked the proxy up before it closed gets no request in.
	if _, _, err := proxy.callRPC(t.Context(), "resources/read", nil, 4096); err == nil {
		t.Fatal("a request began on a closed server")
	}
}

func TestMcpUiStdioProxyEndToEnd(t *testing.T) {
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	writerConn, writerReader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	observerConn, observerReader, observerHello := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	if observerHello.CanSend {
		t.Fatal("expected second legacy client to be non-writer observer")
	}

	// Enable MCP UI capability.
	writeMcpUiClientInput(t, writerConn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"_meta":{"org.a2ui/ui":{},"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	// Wrap a stdio MCP server pointing at our portable Go test helper subprocess.
	testExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	sessionReq, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "session/new",
		"params": map[string]any{
			"cwd": t.TempDir(),
			"mcpServers": []map[string]any{
				{
					"name":    "dash-stdio",
					"command": testExe,
					"args":    []string{"-test.run=^TestMcpUiHelperProcess$"},
					"env": []map[string]string{
						{"name": "GO_WANT_MCP_UI_HELPER_PROCESS", "value": "1"},
						{"name": "MCP_UI_HELPER_MODE", "value": "mock_mcp_server"},
						{"name": "MCP_SECRET_TOKEN", "value": "super-secret-value"},
					},
				},
			},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	writeMcpUiClientInput(t, writerConn, string(sessionReq))
	rewrittenLine := waitProviderLine(t, lines, 2*time.Second)

	var rewritten struct {
		Params struct {
			McpServers []struct {
				Args []string `json:"args"`
			} `json:"mcpServers"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(rewrittenLine), &rewritten); err != nil {
		t.Fatal(err)
	}
	token := rewritten.Params.McpServers[0].Args[4]

	// Bad token must be rejected.
	if err := runMcpStdioProxy(sockPath, "wrong-token", bytes.NewReader(nil), io.Discard, io.Discard); err == nil {
		t.Fatal("expected unauthorized token to fail")
	}

	// Start the stdio proxy in-process talking to the real mock MCP server subprocess.
	agentInReader, agentInWriter := io.Pipe()
	agentOutReader, agentOutWriter := io.Pipe()
	proxyErrCh := make(chan error, 1)
	go func() {
		proxyErrCh <- runMcpStdioProxy(sockPath, token, agentInReader, agentOutWriter, io.Discard)
	}()
	t.Cleanup(func() {
		_ = agentInWriter.Close()
		_ = agentOutReader.Close()
		select {
		case <-proxyErrCh:
		case <-time.After(3 * time.Second):
		}
	})

	agentOutBuf := bufio.NewReader(agentOutReader)
	sendAgentMCP := func(v any) map[string]any {
		data, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := agentInWriter.Write(append(data, '\n')); err != nil {
			t.Fatal(err)
		}
		line, err := readBoundedProtocolLine(agentOutBuf, mcpUiMaxProxyFrameBytes)
		if err != nil {
			t.Fatalf("read agent stdout: %v", err)
		}
		var out map[string]any
		if err := json.Unmarshal(line, &out); err != nil {
			t.Fatalf("unmarshal agent stdout: %v", err)
		}
		return out
	}

	// 1. Initialize: verify UI extension injected & secret env delivered.
	initResp := sendAgentMCP(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "initialize",
		"params":  map[string]any{"capabilities": map[string]any{}},
	})
	initResult := initResp["result"].(map[string]any)
	serverInfo := initResult["serverInfo"].(map[string]any)
	if serverInfo["sawA2UI"] != true {
		t.Fatal("upstream server missed native A2UI capability")
	}
	if serverInfo["sawUIExtension"] != true {
		t.Fatalf("upstream MCP server did not see UI extension: %#v", serverInfo)
	}
	if serverInfo["hasSecret"] != true {
		t.Fatalf("upstream MCP server did not receive secret env over socket: %#v", serverInfo)
	}

	// 2. tools/list: verify visibility:["app"] tool is hidden from agent.
	listResp := sendAgentMCP(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "tools/list",
		"params":  map[string]any{},
	})
	rawTools := listResp["result"].(map[string]any)["tools"].([]any)
	var visibleNames []string
	for _, item := range rawTools {
		visibleNames = append(visibleNames, item.(map[string]any)["name"].(string))
	}
	if slices.Contains(visibleNames, "a2ui_action") {
		t.Fatal("agent received native action tool")
	}
	if slices.Contains(visibleNames, "refresh_widget") {
		t.Fatalf("app-only tool refresh_widget leaked to agent: %v", visibleNames)
	}
	for _, want := range []string{"show_dashboard", "model_only_tool", "inline_ui_tool", "plain_tool"} {
		if !slices.Contains(visibleNames, want) {
			t.Fatalf("expected tool %q visible to agent, got %v", want, visibleNames)
		}
	}

	// Helper to read next tool_event notification from writer's ACP stream.
	readToolEvent := func() mcpUiToolEventParams {
		frame := readMcpUiWireFrame(t, writerConn, writerReader, 3*time.Second)
		if frame.Type != "output" || frame.Sequence == 0 {
			t.Fatalf("expected sequenced output tool_event, got %#v", frame)
		}
		var notif struct {
			Method string               `json:"method"`
			Params mcpUiToolEventParams `json:"params"`
		}
		if err := json.Unmarshal(frame.Data, &notif); err != nil {
			t.Fatalf("unmarshal tool_event: %v", err)
		}
		if notif.Method != mcpUiMethodToolEvent {
			t.Fatalf("method = %q, want %q", notif.Method, mcpUiMethodToolEvent)
		}
		return notif.Params
	}

	// 3. tools/call on UI-tagged tool -> emits input + result tool_event.
	callResp := sendAgentMCP(map[string]any{
		"jsonrpc": "2.0",
		"id":      3,
		"method":  "tools/call",
		"params":  map[string]any{"name": "show_dashboard", "arguments": map[string]any{"tab": "overview"}},
	})
	if callResp["result"] == nil {
		t.Fatalf("expected result: %#v", callResp)
	}
	evInput := readToolEvent()
	evResult := readToolEvent()
	if evInput.Phase != "input" || evResult.Phase != "result" || evInput.EventID != evResult.EventID {
		t.Fatalf("unexpected events: input=%#v result=%#v", evInput, evResult)
	}
	if evInput.ServerName != "dash-stdio" || evInput.ToolName != "show_dashboard" || evInput.ResourceURI != "ui://dash/main" {
		t.Fatalf("unexpected input metadata: %#v", evInput)
	}
	if evInput.ServerID == "" || evInput.ServerID == token {
		t.Fatalf("serverId must be non-empty and distinct from proxy token")
	}
	serverID := evInput.ServerID

	// 4. tools/call on inline UI tool -> emits phase: "result" with inline resourceUri.
	_ = sendAgentMCP(map[string]any{
		"jsonrpc": "2.0",
		"id":      4,
		"method":  "tools/call",
		"params":  map[string]any{"name": "inline_ui_tool", "arguments": map[string]any{}},
	})
	evInline := readToolEvent()
	if evInline.Phase != "result" || evInline.ResourceURI != "ui://inline/card" || evInline.ToolName != "inline_ui_tool" {
		t.Fatalf("unexpected inline event: %#v", evInline)
	}

	// 5. tools/call on failing UI tool -> emits input + error.
	_ = sendAgentMCP(map[string]any{
		"jsonrpc": "2.0",
		"id":      5,
		"method":  "tools/call",
		"params":  map[string]any{"name": "failing_ui_tool", "arguments": map[string]any{}},
	})
	evFailIn := readToolEvent()
	evFailErr := readToolEvent()
	if evFailIn.Phase != "input" || evFailErr.Phase != "error" || !strings.Contains(evFailErr.Error, "dashboard exploded") {
		t.Fatalf("unexpected fail events: %#v / %#v", evFailIn, evFailErr)
	}

	// 6. tools/call on huge UI tool -> result payload capped at <= 2 MiB.
	_ = sendAgentMCP(map[string]any{
		"jsonrpc": "2.0",
		"id":      6,
		"method":  "tools/call",
		"params":  map[string]any{"name": "huge_ui_tool", "arguments": map[string]any{}},
	})
	_ = readToolEvent() // input
	evHuge := readToolEvent()
	if evHuge.Phase != "result" || len(evHuge.Result) > mcpUiMaxToolEventResultBytes {
		t.Fatalf("huge tool_event result not capped: len=%d", len(evHuge.Result))
	}

	// 7. Plain tool emits NO tool_event.
	_ = sendAgentMCP(map[string]any{
		"jsonrpc": "2.0",
		"id":      7,
		"method":  "tools/call",
		"params":  map[string]any{"name": "plain_tool", "arguments": map[string]any{}},
	})

	// Record current bridge replay sequence before direct RPCs.
	seqBefore := bridge.snapshot().NextSequence

	// 8. Client -> Bridge monkeyssh/mcp_ui/resources_read (direct unsequenced response).
	writeMcpUiClientInput(t, writerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"res-1","method":%q,"params":{"serverId":%q,"uri":"ui://dash/main"}}`, mcpUiMethodResourcesRead, serverID))
	resFrame := readMcpUiWireFrame(t, writerConn, writerReader, 3*time.Second)
	if resFrame.Type != "output" || resFrame.Sequence != 0 {
		t.Fatalf("expected direct unsequenced output frame (seq=0), got %#v", resFrame)
	}
	var resDecoded struct {
		ID     string `json:"id"`
		Result struct {
			Contents []struct {
				URI      string `json:"uri"`
				MimeType string `json:"mimeType"`
				Text     string `json:"text"`
			} `json:"contents"`
		} `json:"result"`
	}
	if err := json.Unmarshal(resFrame.Data, &resDecoded); err != nil ||
		resDecoded.ID != "res-1" || len(resDecoded.Result.Contents) != 1 ||
		resDecoded.Result.Contents[0].Text != "<html><body>Dashboard</body></html>" {
		t.Fatalf("unexpected resources_read response: %s", string(resFrame.Data))
	}
	if bridge.snapshot().NextSequence != seqBefore {
		t.Fatalf("direct resources_read polluted replay sequence: before=%d after=%d", seqBefore, bridge.snapshot().NextSequence)
	}
	assertNoProviderLine(t, lines, 50*time.Millisecond)

	// 9. Validation errors on resources_read (non-ui:// URI, unknown server, oversized > 8 MiB).
	writeMcpUiClientInput(t, writerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"res-bad-uri","method":%q,"params":{"serverId":%q,"uri":"https://evil.example/x"}}`, mcpUiMethodResourcesRead, serverID))
	badURI := readMcpUiWireFrame(t, writerConn, writerReader, 3*time.Second)
	if badURI.Sequence != 0 || !strings.Contains(string(badURI.Data), "-32602") {
		t.Fatalf("expected -32602 for non-ui URI, got %#v (%s)", badURI, string(badURI.Data))
	}

	writeMcpUiClientInput(t, writerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"res-huge","method":%q,"params":{"serverId":%q,"uri":"ui://dash/huge"}}`, mcpUiMethodResourcesRead, serverID))
	hugeRes := readMcpUiWireFrame(t, writerConn, writerReader, 15*time.Second)
	if hugeRes.Sequence != 0 || !strings.Contains(string(hugeRes.Data), "-32000") {
		t.Fatalf("expected -32000 for >8 MiB resource, got %#v (%s)", hugeRes, string(hugeRes.Data))
	}

	// 10. Client -> Bridge monkeyssh/mcp_ui/tools_call on app-only tool succeeds!
	writeMcpUiClientInput(t, writerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"tc-1","method":%q,"params":{"serverId":%q,"name":"refresh_widget","arguments":{"id":42}}}`, mcpUiMethodToolsCall, serverID))
	tcFrame := readMcpUiWireFrame(t, writerConn, writerReader, 3*time.Second)
	if tcFrame.Type != "output" || tcFrame.Sequence != 0 {
		t.Fatalf("expected direct unsequenced output for tools_call, got %#v", tcFrame)
	}
	if !strings.Contains(string(tcFrame.Data), "refreshed:42") {
		t.Fatalf("unexpected tools_call response: %s", string(tcFrame.Data))
	}

	// 11. Visibility enforcement on tools_call: model-only and unknown tools rejected with -32602.
	for _, badTool := range []string{"model_only_tool", "nonexistent_tool"} {
		writeMcpUiClientInput(t, writerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"tc-%s","method":%q,"params":{"serverId":%q,"name":%q}}`, badTool, mcpUiMethodToolsCall, serverID, badTool))
		errFrame := readMcpUiWireFrame(t, writerConn, writerReader, 3*time.Second)
		if errFrame.Sequence != 0 || !strings.Contains(string(errFrame.Data), "-32602") {
			t.Fatalf("tool %q expected -32602, got %#v (%s)", badTool, errFrame, string(errFrame.Data))
		}
	}

	// 12. Non-writer observer: tools_call requires writer lease, resources_read is allowed.
	// Drain earlier broadcast tool_events on observer first.
	for i := 0; i < 7; i++ {
		_ = readMcpUiWireFrame(t, observerConn, observerReader, 3*time.Second)
	}
	writeMcpUiClientInput(t, observerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"obs-tc","method":%q,"params":{"serverId":%q,"name":"refresh_widget"}}`, mcpUiMethodToolsCall, serverID))
	obsErr := readMcpUiWireFrame(t, observerConn, observerReader, 3*time.Second)
	if obsErr.Type != "error" || obsErr.Error != "ACP bridge is attached by another writer" {
		t.Fatalf("expected writer-lease rejection for non-writer tools_call, got %#v", obsErr)
	}

	writeMcpUiClientInput(t, observerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"obs-res","method":%q,"params":{"serverId":%q,"uri":"ui://dash/main"}}`, mcpUiMethodResourcesRead, serverID))
	obsRes := readMcpUiWireFrame(t, observerConn, observerReader, 3*time.Second)
	if obsRes.Type != "output" || obsRes.Sequence != 0 || !strings.Contains(string(obsRes.Data), "Dashboard") {
		t.Fatalf("expected observer resources_read to succeed, got %#v (%s)", obsRes, string(obsRes.Data))
	}

	assertNoProviderLine(t, lines, 50*time.Millisecond)
	if bridge.snapshot().NextSequence != seqBefore {
		t.Fatalf("direct RPCs should never advance bridge sequence: before=%d after=%d", seqBefore, bridge.snapshot().NextSequence)
	}

	// Only the UI path may invoke the renderer callback on this stdio server.
	blocked := sendAgentMCP(map[string]any{"jsonrpc": "2.0", "id": 14, "method": "tools/call", "params": map[string]any{"name": "a2ui_action"}})
	if blocked["error"] == nil {
		t.Fatal("agent invoked a2ui_action")
	}
	writeMcpUiClientInput(t, writerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"layout","method":%q,"params":{"serverId":%q,"uri":"a2ui://dash/template"}}`, mcpUiMethodResourcesRead, serverID))
	layout := readMcpUiWireFrame(t, writerConn, writerReader, 3*time.Second)
	if !bytes.Contains(layout.Data, []byte(a2uiMimeType)) {
		t.Fatalf("template read failed: %s", layout.Data)
	}
	writeMcpUiClientInput(t, writerConn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"act","method":%q,"params":{"serverId":%q,"name":"a2ui_action","arguments":{"name":"refresh","surfaceId":"dash"}}}`, mcpUiMethodToolsCall, serverID))
	action := readMcpUiWireFrame(t, writerConn, writerReader, 3*time.Second)
	if !bytes.Contains(action.Data, []byte("accepted action")) || action.Sequence != 0 {
		t.Fatalf("callback failed: %s", action.Data)
	}

	// Stop bridge -> proxy shuts down cleanly.
	bridge.stop()
	_ = agentInWriter.Close()
	select {
	case <-proxyErrCh:
	case <-time.After(3 * time.Second):
		t.Fatal("stdio proxy did not exit after bridge stop")
	}
}

// wrapMcpUiHelperServer wraps TestMcpUiHelperProcess in the given mode as a
// stdio MCP server, and returns the socket and token its proxy connects with.
func wrapMcpUiHelperServer(t *testing.T, mode string) (string, string) {
	t.Helper()
	bridge, _, sockPath := newMcpUiTestBridge(t)
	testExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	command, _ := json.Marshal(testExe)
	_, entry, ok := bridge.wrapStdioMcpServer(nil, map[string]json.RawMessage{
		"command": command,
		"args":    json.RawMessage(`["-test.run=^TestMcpUiHelperProcess$"]`),
		"env": json.RawMessage(`[{"name":"GO_WANT_MCP_UI_HELPER_PROCESS","value":"1"},
			{"name":"MCP_UI_HELPER_MODE","value":"` + mode + `"}]`),
	}, mode)
	if !ok {
		t.Fatal("the server was not wrapped")
	}
	return sockPath, entry.token
}

func TestMcpUiStdioProxyDeliversTheLastOutputOfAServerThatExits(t *testing.T) {
	sockPath, token := wrapMcpUiHelperServer(t, "last_words")
	agentIn, agentInWriter := io.Pipe()
	defer agentInWriter.Close()
	var agentOut bytes.Buffer
	if err := runMcpStdioProxy(sockPath, token, agentIn, auditAcpWriteCloser{write: func(data []byte) (int, error) {
		if agentOut.Len() == 0 {
			// The server exits while the agent takes in its first line.
			time.Sleep(mcpProxyChildStopGrace + 250*time.Millisecond)
		}
		return agentOut.Write(data)
	}}, io.Discard); err != nil {
		t.Fatal(err)
	}
	if want := mcpUiLastWords("a", 4000) + "\n" + mcpUiLastWords("b", 1000) + "\n"; agentOut.String() != want {
		t.Fatalf("the agent got %d bytes, want %d", agentOut.Len(), len(want))
	}
}

func TestMcpUiStdioProxyEndsWhileAProcessTheServerLeftKeepsWriting(t *testing.T) {
	previousTimeout := mcpProxyDrainTimeout
	mcpProxyDrainTimeout = 200 * time.Millisecond
	t.Cleanup(func() { mcpProxyDrainTimeout = previousTimeout })
	sockPath, token := wrapMcpUiHelperServer(t, "leaves_chatter")

	agentIn, agentInWriter := io.Pipe()
	heard := make(chan struct{})
	var hear sync.Once
	proxyErr := make(chan error, 1)
	go func() {
		proxyErr <- runMcpStdioProxy(sockPath, token, agentIn, auditAcpWriteCloser{write: func(data []byte) (int, error) {
			hear.Do(func() { close(heard) })
			return len(data), nil
		}}, io.Discard)
	}()
	select {
	case <-heard:
	case <-time.After(10 * time.Second):
		t.Fatal("the agent never heard the process that the server left behind")
	}

	// The agent keeps its side open, because it does not know that the server
	// is gone.
	defer agentInWriter.Close()
	select {
	case err := <-proxyErr:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the proxy still runs after its server left")
	}
}

func TestMcpUiHTTPProxyEndToEndJSONAndSSE(t *testing.T) {
	var (
		mu             sync.Mutex
		sawAuthCount   int
		sawSessionIDs  []string
		sawUIExtension bool
		useSSEForNext  bool
	)

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer http-secret-token" {
			http.Error(w, "missing auth", http.StatusUnauthorized)
			return
		}
		mu.Lock()
		sawAuthCount++
		if sid := r.Header.Get("Mcp-Session-Id"); sid != "" {
			sawSessionIDs = append(sawSessionIDs, sid)
		}
		sseMode := useSSEForNext
		mu.Unlock()

		body, err := io.ReadAll(r.Body)
		if err != nil {
			http.Error(w, "bad body", http.StatusBadRequest)
			return
		}
		var req struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		if err := json.Unmarshal(body, &req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}

		writeReply := func(payload any) {
			encoded, _ := json.Marshal(payload)
			if sseMode {
				w.Header().Set("Content-Type", "text/event-stream")
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, "event: message\ndata: "+string(encoded)+"\n\n")
				return
			}
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(encoded)
		}

		switch req.Method {
		case "initialize":
			var p struct {
				Capabilities struct {
					Extensions map[string]struct {
						MimeTypes []string `json:"mimeTypes"`
					} `json:"extensions"`
				} `json:"capabilities"`
			}
			if json.Unmarshal(req.Params, &p) == nil {
				if ext, ok := p.Capabilities.Extensions[mcpUiExtensionID]; ok &&
					slices.Contains(ext.MimeTypes, mcpUiHtmlMimeType) {
					mu.Lock()
					sawUIExtension = true
					mu.Unlock()
				}
			}
			w.Header().Set("Mcp-Session-Id", "mcp-sess-999")
			writeReply(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result":  map[string]any{"protocolVersion": "2025-06-18"},
			})
		case "tools/list":
			writeReply(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"tools": []map[string]any{
						{
							"name": "http_chart",
							"_meta": map[string]any{
								"ui": map[string]any{
									"resourceUri": "ui://http/chart",
									"visibility":  []string{"model", "app"},
								},
							},
						},
						{
							"name": "http_app_only",
							"_meta": map[string]any{
								"ui": map[string]any{
									"visibility": []string{"app"},
								},
							},
						},
						{
							"name": "http_model_only",
							"_meta": map[string]any{
								"ui": map[string]any{
									"visibility": []string{"model"},
								},
							},
						},
					},
				},
			})
		case "tools/call":
			var p struct {
				Name      string         `json:"name"`
				Arguments map[string]any `json:"arguments"`
			}
			_ = json.Unmarshal(req.Params, &p)
			writeReply(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"content": []map[string]any{
						{"type": "text", "text": "http-called:" + p.Name},
					},
				},
			})
		case "resources/read":
			var p struct {
				URI string `json:"uri"`
			}
			_ = json.Unmarshal(req.Params, &p)
			writeReply(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"contents": []map[string]any{
						{
							"uri":      p.URI,
							"mimeType": mcpUiHtmlMimeType,
							"text":     "<html>chart</html>",
						},
					},
				},
			})
		}
	}))
	defer upstream.Close()

	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	sessionReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "session/new",
		"params": map[string]any{
			"cwd": t.TempDir(),
			"mcpServers": []map[string]any{
				{
					"type": "http",
					"name": "charts-http",
					"url":  upstream.URL,
					"headers": []map[string]string{
						{"name": "Authorization", "value": "Bearer http-secret-token"},
					},
				},
			},
		},
	})
	writeMcpUiClientInput(t, conn, string(sessionReq))
	rewrittenLine := waitProviderLine(t, lines, 2*time.Second)

	var rewritten struct {
		Params struct {
			McpServers []struct {
				URL string `json:"url"`
			} `json:"mcpServers"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(rewrittenLine), &rewritten); err != nil {
		t.Fatal(err)
	}
	proxyURL := rewritten.Params.McpServers[0].URL

	// Wrong path token must 404.
	badResp, err := http.Post(strings.TrimSuffix(proxyURL, "a")+"wrong", "application/json", strings.NewReader(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	_ = badResp.Body.Close()
	if badResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for wrong path token, got %d", badResp.StatusCode)
	}

	postProxy := func(body string, sessionID string) (*http.Response, string) {
		req, err := http.NewRequest(http.MethodPost, proxyURL, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		if sessionID != "" {
			req.Header.Set("Mcp-Session-Id", sessionID)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("http post proxy: %v", err)
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatal(err)
		}
		return resp, string(data)
	}

	// 1. Initialize (JSON): captures Mcp-Session-Id and injects UI extension.
	initResp, _ := postProxy(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}`, "")
	if initResp.Header.Get("Mcp-Session-Id") != "mcp-sess-999" {
		t.Fatalf("expected Mcp-Session-Id header forwarded, got %q", initResp.Header.Get("Mcp-Session-Id"))
	}
	mu.Lock()
	if !sawUIExtension {
		mu.Unlock()
		t.Fatal("upstream HTTP server did not see UI extension")
	}
	// Switch to SSE mode for tools/list and tools/call!
	useSSEForNext = true
	mu.Unlock()

	// 2. tools/list over SSE: filters http_app_only from SSE data frame.
	_, listSSE := postProxy(`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`, "mcp-sess-999")
	if strings.Contains(listSSE, "http_app_only") {
		t.Fatalf("app-only tool leaked in SSE tools/list: %s", listSSE)
	}
	if !strings.Contains(listSSE, "http_chart") || !strings.Contains(listSSE, "http_model_only") {
		t.Fatalf("expected model-visible tools in SSE tools/list: %s", listSSE)
	}

	// 3. tools/call over SSE -> emits input + result tool_events.
	_, callSSE := postProxy(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"http_chart","arguments":{"x":1}}}`, "mcp-sess-999")
	if !strings.Contains(callSSE, "http-called:http_chart") {
		t.Fatalf("unexpected SSE call reply: %s", callSSE)
	}
	evInFrame := readMcpUiWireFrame(t, conn, reader, 3*time.Second)
	evOutFrame := readMcpUiWireFrame(t, conn, reader, 3*time.Second)
	var evIn, evOut struct {
		Params mcpUiToolEventParams `json:"params"`
	}
	_ = json.Unmarshal(evInFrame.Data, &evIn)
	_ = json.Unmarshal(evOutFrame.Data, &evOut)
	if evIn.Params.Phase != "input" || evOut.Params.Phase != "result" || evIn.Params.ServerID == "" {
		t.Fatalf("unexpected HTTP tool events: %#v / %#v", evIn, evOut)
	}
	serverID := evIn.Params.ServerID

	// 4. Bridge -> upstream resources/read over SSE with Mcp-Session-Id + secret header!
	writeMcpUiClientInput(t, conn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"http-res-1","method":%q,"params":{"serverId":%q,"uri":"ui://http/chart"}}`, mcpUiMethodResourcesRead, serverID))
	resFrame := readMcpUiWireFrame(t, conn, reader, 3*time.Second)
	var httpResDecoded struct {
		ID     string `json:"id"`
		Result struct {
			Contents []struct {
				URI  string `json:"uri"`
				Text string `json:"text"`
			} `json:"contents"`
		} `json:"result"`
	}
	if resFrame.Sequence != 0 || json.Unmarshal(resFrame.Data, &httpResDecoded) != nil ||
		httpResDecoded.ID != "http-res-1" || len(httpResDecoded.Result.Contents) != 1 ||
		httpResDecoded.Result.Contents[0].Text != "<html>chart</html>" {
		t.Fatalf("unexpected HTTP resources_read reply: %#v (%s)", resFrame, string(resFrame.Data))
	}

	// 5. Bridge -> upstream tools/call (JSON mode) on app-only tool succeeds, model-only rejected!
	mu.Lock()
	useSSEForNext = false
	mu.Unlock()

	writeMcpUiClientInput(t, conn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"http-tc-1","method":%q,"params":{"serverId":%q,"name":"http_app_only","arguments":{}}}`, mcpUiMethodToolsCall, serverID))
	tcFrame := readMcpUiWireFrame(t, conn, reader, 3*time.Second)
	if tcFrame.Sequence != 0 || !strings.Contains(string(tcFrame.Data), "http-called:http_app_only") {
		t.Fatalf("unexpected HTTP tools_call reply: %#v (%s)", tcFrame, string(tcFrame.Data))
	}

	writeMcpUiClientInput(t, conn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"http-tc-2","method":%q,"params":{"serverId":%q,"name":"http_model_only"}}`, mcpUiMethodToolsCall, serverID))
	tcErr := readMcpUiWireFrame(t, conn, reader, 3*time.Second)
	if tcErr.Sequence != 0 || !strings.Contains(string(tcErr.Data), "-32602") {
		t.Fatalf("expected -32602 for http_model_only, got %#v (%s)", tcErr, string(tcErr.Data))
	}

	mu.Lock()
	if sawAuthCount < 5 {
		t.Fatalf("expected upstream auth header on all requests, count=%d", sawAuthCount)
	}
	if !slices.Contains(sawSessionIDs, "mcp-sess-999") {
		t.Fatalf("expected Mcp-Session-Id propagated, got %v", sawSessionIDs)
	}
	mu.Unlock()

	// 6. Stop bridge -> loopback HTTP listener must close!
	bridge.stop()
	if _, err := http.Post(proxyURL, "application/json", strings.NewReader(`{}`)); err == nil {
		t.Fatal("expected loopback HTTP proxy to be closed after bridge.stop()")
	}
}

func TestMcpUiResourceReadTimeoutAndNonBlockingAttach(t *testing.T) {
	prevTimeout := mcpUiResourceReadTimeout
	mcpUiResourceReadTimeout = 150 * time.Millisecond
	t.Cleanup(func() { mcpUiResourceReadTimeout = prevTimeout })

	releaseSlow := make(chan struct{})
	slowUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-releaseSlow:
		case <-r.Context().Done():
		}
	}))
	defer func() {
		close(releaseSlow)
		slowUpstream.Close()
	}()

	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	sessionReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "session/new",
		"params": map[string]any{
			"cwd": t.TempDir(),
			"mcpServers": []map[string]any{
				{"type": "http", "name": "slow-http", "url": slowUpstream.URL},
			},
		},
	})
	writeMcpUiClientInput(t, conn, string(sessionReq))
	_ = waitProviderLine(t, lines, 2*time.Second)

	state := bridge.ensureMcpUiState()
	state.mu.Lock()
	var serverID string
	for id := range state.byID {
		serverID = id
	}
	state.mu.Unlock()
	if serverID == "" {
		t.Fatal("expected registered slow-http server")
	}

	// Send slow resources_read, then immediately send a normal prompt to verify
	// handleAttach never blocks on the slow MCP server.
	writeMcpUiClientInput(t, conn, fmt.Sprintf(`{"jsonrpc":"2.0","id":"slow-1","method":%q,"params":{"serverId":%q,"uri":"ui://slow/page"}}`, mcpUiMethodResourcesRead, serverID))
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":99,"method":"session/prompt","params":{"sessionId":"s1","prompt":[]}}`)

	start := time.Now()
	promptLine := waitProviderLine(t, lines, 100*time.Millisecond)
	if !strings.Contains(promptLine, `"session/prompt"`) {
		t.Fatalf("unexpected provider line: %s", promptLine)
	}
	if elapsed := time.Since(start); elapsed >= 100*time.Millisecond {
		t.Fatalf("attach reader blocked behind slow resources_read (%v)", elapsed)
	}

	timeoutFrame := readMcpUiWireFrame(t, conn, reader, 2*time.Second)
	if timeoutFrame.Sequence != 0 || !strings.Contains(string(timeoutFrame.Data), "-32000") ||
		!strings.Contains(string(timeoutFrame.Data), "timed out") {
		t.Fatalf("expected timeout error frame, got %#v (%s)", timeoutFrame, string(timeoutFrame.Data))
	}
}

func TestMcpUiLegacyMetaAndMergeProcessEnv(t *testing.T) {
	tool, ok := parseMcpToolMetadata(json.RawMessage(`{
		"name": "legacy_view",
		"_meta": {"ui/resourceUri": "ui://legacy/card"}
	}`))
	if !ok || tool.ResourceURI != "ui://legacy/card" || !tool.visibleToModel() || !tool.visibleToApp() {
		t.Fatalf("unexpected legacy tool parse: %#v (ok=%v)", tool, ok)
	}

	// Invalid non-ui:// resourceUri is ignored.
	badTool, ok := parseMcpToolMetadata(json.RawMessage(`{
		"name": "bad_uri",
		"_meta": {"ui": {"resourceUri": "javascript:alert(1)"}}
	}`))
	if !ok || badTool.ResourceURI != "" {
		t.Fatalf("expected non-ui:// resourceUri rejected, got %#v", badTool)
	}

	merged := mergeProcessEnv(
		[]string{"PATH=/usr/bin", "API_KEY=old"},
		[]mcpUiNameValue{{Name: "API_KEY", Value: "new"}, {Name: "EXTRA", Value: "1"}},
	)
	if !slices.Contains(merged, "API_KEY=new") || slices.Contains(merged, "API_KEY=old") || !slices.Contains(merged, "EXTRA=1") {
		t.Fatalf("unexpected merged env: %v", merged)
	}
}

func TestMcpUiToolEventsCarryOriginatingSessionIDAcrossFork(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch req.Method {
		case "initialize":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result":  map[string]any{"protocolVersion": "2025-06-18"},
			})
		case "tools/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"tools": []map[string]any{
						{
							"name": "session_chart",
							"_meta": map[string]any{
								"ui": map[string]any{
									"resourceUri": "ui://chart/session",
								},
							},
						},
					},
				},
			})
		case "tools/call":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result": map[string]any{
					"content": []map[string]any{
						{"type": "text", "text": "ok"},
					},
				},
			})
		}
	}))
	defer upstream.Close()

	bridge, lines, sockPath := newMcpUiTestBridge(t)
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	// 1. session/new creates parent proxy server and binds it to "sess-parent".
	parentReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      2,
		"method":  "session/new",
		"params": map[string]any{
			"cwd": t.TempDir(),
			"mcpServers": []map[string]any{
				{"type": "http", "name": "charts", "url": upstream.URL},
			},
		},
	})
	writeMcpUiClientInput(t, conn, string(parentReq))
	parentRewritten := waitProviderLine(t, lines, 2*time.Second)
	var parentDecoded struct {
		Params struct {
			McpServers []struct {
				URL string `json:"url"`
			} `json:"mcpServers"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(parentRewritten), &parentDecoded); err != nil {
		t.Fatal(err)
	}
	parentProxyURL := parentDecoded.Params.McpServers[0].URL
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess-parent"}}`), "", nil)
	_ = readMcpUiWireFrame(t, conn, reader, 2*time.Second)

	// 2. session/fork passes parent sessionId in params, resolves to "sess-fork".
	forkReq, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      3,
		"method":  "session/fork",
		"params": map[string]any{
			"sessionId": "sess-parent",
			"cwd":       t.TempDir(),
			"mcpServers": []map[string]any{
				{"type": "http", "name": "charts", "url": upstream.URL},
			},
		},
	})
	writeMcpUiClientInput(t, conn, string(forkReq))
	forkRewritten := waitProviderLine(t, lines, 2*time.Second)
	var forkDecoded struct {
		Params struct {
			McpServers []struct {
				URL string `json:"url"`
			} `json:"mcpServers"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(forkRewritten), &forkDecoded); err != nil {
		t.Fatal(err)
	}
	forkProxyURL := forkDecoded.Params.McpServers[0].URL
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":3,"result":{"sessionId":"sess-fork"}}`), "", nil)
	_ = readMcpUiWireFrame(t, conn, reader, 2*time.Second)

	postCall := func(proxyURL string) {
		for _, body := range []string{
			`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}`,
			`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`,
			`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"session_chart","arguments":{}}}`,
		} {
			resp, err := http.Post(proxyURL, "application/json", strings.NewReader(body))
			if err != nil {
				t.Fatalf("post %s: %v", proxyURL, err)
			}
			_ = resp.Body.Close()
		}
	}

	postCall(parentProxyURL)
	parentEvIn := readMcpUiWireFrame(t, conn, reader, 2*time.Second)
	parentEvOut := readMcpUiWireFrame(t, conn, reader, 2*time.Second)
	var pIn, pOut struct {
		Params mcpUiToolEventParams `json:"params"`
	}
	_ = json.Unmarshal(parentEvIn.Data, &pIn)
	_ = json.Unmarshal(parentEvOut.Data, &pOut)
	if pIn.Params.SessionID != "sess-parent" || pOut.Params.SessionID != "sess-parent" {
		t.Fatalf("expected parent events to carry sess-parent, got %q / %q", pIn.Params.SessionID, pOut.Params.SessionID)
	}

	postCall(forkProxyURL)
	forkEvIn := readMcpUiWireFrame(t, conn, reader, 2*time.Second)
	forkEvOut := readMcpUiWireFrame(t, conn, reader, 2*time.Second)
	var fIn, fOut struct {
		Params mcpUiToolEventParams `json:"params"`
	}
	_ = json.Unmarshal(forkEvIn.Data, &fIn)
	_ = json.Unmarshal(forkEvOut.Data, &fOut)
	if fIn.Params.SessionID != "sess-fork" || fOut.Params.SessionID != "sess-fork" {
		t.Fatalf("expected fork events to carry sess-fork, got %q / %q", fIn.Params.SessionID, fOut.Params.SessionID)
	}
}
