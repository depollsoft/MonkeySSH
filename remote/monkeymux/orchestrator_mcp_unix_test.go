//go:build !windows

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

func startOrchestratorTestServer(t *testing.T, session string) (*muxServer, string) {
	t.Helper()
	// Keep XDG_RUNTIME_DIR short so macOS Unix socket paths stay under sun_path's 104-byte limit.
	runDir, err := os.MkdirTemp("/tmp", "mmx-o-")
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(runDir) })
	t.Setenv("XDG_RUNTIME_DIR", runDir)
	sock, err := socketPath(session)
	if err != nil {
		t.Fatalf("socketPath: %v", err)
	}
	server := newMuxServer(session)
	server.width = 100
	server.height = 30
	server.publishedWidth = 100
	server.publishedHeight = 30
	server.socketPath = sock
	listener, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("listen %s: %v", sock, err)
	}
	if err := os.Chmod(sock, 0o600); err != nil {
		_ = listener.Close()
		t.Fatalf("chmod socket: %v", err)
	}
	server.listener = listener
	t.Cleanup(func() {
		server.close()
	})
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go server.handleConnection(conn)
		}
	}()
	return server, sock
}

func callOrchestratorToolJSON(t *testing.T, client *orchestratorClient, tool string, args any) map[string]any {
	t.Helper()
	raw, err := json.Marshal(args)
	if err != nil {
		t.Fatalf("marshal %s args: %v", tool, err)
	}
	outcome := client.callTool(context.Background(), tool, raw)
	if outcome.IsError {
		t.Fatalf("%s returned error: %s", tool, outcome.Text)
	}
	var decoded map[string]any
	if err := json.Unmarshal([]byte(outcome.Text), &decoded); err != nil {
		t.Fatalf("decode %s JSON %q: %v", tool, outcome.Text, err)
	}
	return decoded
}

func TestOrchestratorEndToEndTerminalWorkspace(t *testing.T) {
	server, sock := startOrchestratorTestServer(t, "orch-e2e")
	initial, err := server.createWindow(createWindowOptions{
		name: "primary",
		cwd:  t.TempDir(),
		args: []string{"/bin/sh"},
	})
	if err != nil {
		t.Fatalf("create primary window: %v", err)
	}

	server.mu.Lock()
	primaryToken := initial.envToken
	server.mu.Unlock()
	if primaryToken == "" {
		t.Fatal("expected primary window to have envToken")
	}

	client := newOrchestratorClient(sock, "orch-e2e", "", primaryToken)

	// 1. list_windows resolves caller self identity via WindowToken.
	listed := callOrchestratorToolJSON(t, client, "list_windows", map[string]any{})
	if listed["callerWindowId"] != initial.id {
		t.Fatalf("callerWindowId = %v, want %q", listed["callerWindowId"], initial.id)
	}

	// 2. create_window opens in the background by default without stealing focus.
	workerDir := t.TempDir()
	created := callOrchestratorToolJSON(t, client, "create_window", map[string]any{
		"name": "worker-a",
		"cwd":  workerDir,
		"args": []string{"/bin/sh"},
		"env":  map[string]string{"ORCH_MARKER": "hello-env"},
	})
	workerMap := created["window"].(map[string]any)
	workerID := workerMap["id"].(string)
	if workerMap["active"].(bool) {
		t.Fatalf("expected background create_window to keep primary active, got %+v", workerMap)
	}
	if server.activeWindowID() != initial.id {
		t.Fatalf("server active window = %q, want %q", server.activeWindowID(), initial.id)
	}

	// 3. rename_window updates the window name live.
	renamed := callOrchestratorToolJSON(t, client, "rename_window", map[string]any{
		"window": workerID,
		"name":   "builder",
	})
	if renamed["window"].(map[string]any)["name"] != "builder" {
		t.Fatalf("unexpected rename response: %+v", renamed)
	}

	// 4. send_prompt injects a command and wait_for_windows matches output pattern.
	callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window": "builder",
		"text":   `echo "BUILD_RESULT:$ORCH_MARKER:$MONKEYMUX_SESSION"`,
	})
	waited := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{"builder"},
		"condition":       "pattern",
		"pattern":         `BUILD_RESULT:hello-env:orch-e2e`,
		"timeout_seconds": 10,
	})
	if waited["timedOut"].(bool) {
		t.Fatalf("wait_for_windows timed out waiting for pattern: %+v", waited)
	}

	// 5. read_window returns clean plain text including the output.
	readResp := callOrchestratorToolJSON(t, client, "read_window", map[string]any{
		"window": "builder",
		"lines":  50,
	})
	screenText, _ := readResp["screen"].(string)
	if !strings.Contains(screenText, "BUILD_RESULT:hello-env:orch-e2e") {
		t.Fatalf("read_window screen missing output: %q", screenText)
	}

	// 5b. send_prompt with wait_seconds waits through a delayed command instead
	// of returning immediately because the pane was previously idle.
	delayedResp := callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window":       "builder",
		"text":         "sleep 0.4 && echo DELAYED_WAIT_OK",
		"wait_seconds": 8,
	})
	waitObj := delayedResp["wait"].(map[string]any)
	if waitObj["timedOut"].(bool) {
		t.Fatalf("send_prompt(wait_seconds) timed out: %+v", delayedResp)
	}
	waitWins := waitObj["windows"].([]any)
	waitPreview, _ := waitWins[0].(map[string]any)["window"].(map[string]any)["preview"].(string)
	if !strings.Contains(waitPreview, "DELAYED_WAIT_OK") {
		t.Fatalf("send_prompt(wait_seconds) returned before delayed command finished: preview=%q", waitPreview)
	}

	// 6. Bracketed paste auto-detection when DEC mode 2004 is enabled.
	callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window": "builder",
		"text":   `printf '\033[?2004h'`,
	})
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		r := callOrchestratorToolJSON(t, client, "read_window", map[string]any{
			"window":      "builder",
			"screen_only": true,
		})
		if bp, _ := r["bracketedPaste"].(bool); bp {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	pasteResp := callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window": "builder",
		"text":   "echo PASTE_OK",
	})
	if bp, _ := pasteResp["bracketedPaste"].(bool); !bp {
		t.Fatalf("expected send_prompt to auto-enable bracketed paste when mode 2004 is on: %+v", pasteResp)
	}
	// Disable mode 2004 again so /bin/sh sees plain input cleanly.
	callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window":          "builder",
		"text":            `printf '\033[?2004l'`,
		"bracketed_paste": false,
	})

	// 7. send_keys Ctrl+C interrupts a running command.
	callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window":          "builder",
		"text":            "echo SLEEPING_NOW && sleep 30",
		"bracketed_paste": false,
	})
	callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{"builder"},
		"condition":       "pattern",
		"pattern":         "SLEEPING_NOW",
		"timeout_seconds": 10,
	})
	callOrchestratorToolJSON(t, client, "send_keys", map[string]any{
		"window": "builder",
		"keys":   []string{"Ctrl+C"},
	})
	callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window":          "builder",
		"text":            "echo AFTER_SIGINT",
		"bracketed_paste": false,
	})
	afterSigint := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{"builder"},
		"condition":       "pattern",
		"pattern":         "AFTER_SIGINT",
		"timeout_seconds": 10,
	})
	if afterSigint["timedOut"].(bool) {
		t.Fatalf("shell did not recover after Ctrl+C: %+v", afterSigint)
	}

	// 8. create_window with initial prompt + broadcast_prompt to all non-self windows.
	origBootSettle := orchestratorBootSettle
	orchestratorBootSettle = 150 * time.Millisecond
	t.Cleanup(func() { orchestratorBootSettle = origBootSettle })

	created3 := callOrchestratorToolJSON(t, client, "create_window", map[string]any{
		"name":   "worker-b",
		"cwd":    workerDir,
		"args":   []string{"/bin/sh"},
		"prompt": "echo INITIAL_PROMPT_OK",
	})
	if ps, _ := created3["promptSent"].(bool); !ps {
		t.Fatalf("expected promptSent=true: %+v", created3)
	}
	w3Wait := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{"worker-b"},
		"condition":       "pattern",
		"pattern":         "INITIAL_PROMPT_OK",
		"timeout_seconds": 10,
	})
	if w3Wait["timedOut"].(bool) {
		t.Fatalf("worker-b did not run initial prompt: %+v", w3Wait)
	}

	broadcast := callOrchestratorToolJSON(t, client, "broadcast_prompt", map[string]any{
		"windows":         []string{"*"},
		"text":            "echo FLEET_SYNC_42",
		"bracketed_paste": false,
	})
	bResults := broadcast["results"].([]any)
	if len(bResults) != 2 {
		t.Fatalf("expected broadcast to hit 2 non-self windows, got %+v", bResults)
	}
	allWaited := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{"builder", "worker-b"},
		"mode":            "all",
		"condition":       "pattern",
		"pattern":         "FLEET_SYNC_42",
		"timeout_seconds": 10,
	})
	if allWaited["timedOut"].(bool) {
		t.Fatalf("wait_for_windows(all) timed out after broadcast: %+v", allWaited)
	}

	// 9. select_window by name, next, and last.
	selBuilder := callOrchestratorToolJSON(t, client, "select_window", map[string]any{"window": "builder"})
	if selBuilder["activeWindow"].(map[string]any)["id"] != workerID {
		t.Fatalf("select_window(builder) active = %+v", selBuilder)
	}
	selLast := callOrchestratorToolJSON(t, client, "select_window", map[string]any{"window": "last"})
	if selLast["activeWindow"].(map[string]any)["id"] != initial.id {
		t.Fatalf("select_window(last) active = %+v, want %q", selLast, initial.id)
	}
	selNext := callOrchestratorToolJSON(t, client, "select_window", map[string]any{"window": "next"})
	if selNext["activeWindow"].(map[string]any)["id"] != workerID {
		t.Fatalf("select_window(next) active = %+v, want %q", selNext, workerID)
	}

	// 10. close_window refuses self without allow_self, succeeds for other windows.
	selfCloseArgs, _ := json.Marshal(map[string]any{"window": "self"})
	selfCloseOutcome := client.callTool(context.Background(), "close_window", selfCloseArgs)
	if !selfCloseOutcome.IsError || !strings.Contains(selfCloseOutcome.Text, "allow_self") {
		t.Fatalf("expected self-close guard error, got %+v", selfCloseOutcome)
	}
	callOrchestratorToolJSON(t, client, "close_window", map[string]any{"window": "builder"})
	callOrchestratorToolJSON(t, client, "close_window", map[string]any{"window": "worker-b"})

	finalList := callOrchestratorToolJSON(t, client, "list_windows", map[string]any{})
	if len(finalList["windows"].([]any)) != 1 {
		t.Fatalf("expected 1 window remaining after closing workers, got %+v", finalList)
	}
}

func TestOrchestratorEndToEndNativeAcpWindow(t *testing.T) {
	if os.Getenv("MONKEYMUX_TEST_ORCH_ACP_PROVIDER") == "1" {
		runFakeOrchestratorAcpProvider()
		os.Exit(0)
	}

	server, sock := startOrchestratorTestServer(t, "orch-acp")
	primary, err := server.createWindow(createWindowOptions{
		name: "primary",
		cwd:  t.TempDir(),
		args: []string{"/bin/sh"},
	})
	if err != nil {
		t.Fatalf("create primary window: %v", err)
	}

	providerCmd := "MONKEYMUX_TEST_ORCH_ACP_PROVIDER=1 exec " + shellQuote(os.Args[0]) + " -test.run='^TestOrchestratorEndToEndNativeAcpWindow$'"
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	bridge, err := startAcpBridgeInProcess(ctx, "builtin:test-agent", "Test Agent", providerCmd, t.TempDir(), nil)
	if err != nil {
		t.Fatalf("startAcpBridgeInProcess: %v", err)
	}
	t.Cleanup(func() { bridge.stop() })

	acpWindow, err := server.createWindow(createWindowOptions{
		name:                "Test Agent",
		cwd:                 bridge.cwd,
		args:                []string{"/bin/sh", "-c", "sleep 60"},
		nativeAcpBridgeID:   bridge.id,
		nativeAcpProviderID: "builtin:test-agent",
		background:          true,
	})
	if err != nil {
		t.Fatalf("create native ACP window: %v", err)
	}
	bridge.setOrchestratorContext("orch-acp", sock, acpWindow.id)

	// Run initialize + session/new through the bridge and confirm the provider
	// received the auto-injected "monkeymux" MCP server.
	if _, err := bridge.hostRequest(ctx, "initialize", map[string]any{"protocolVersion": 1}); err != nil {
		t.Fatalf("ACP initialize: %v", err)
	}
	newRes, err := bridge.hostRequest(ctx, "session/new", map[string]any{"cwd": bridge.cwd, "mcpServers": []any{}})
	if err != nil {
		t.Fatalf("ACP session/new: %v", err)
	}
	var newParsed struct {
		SessionID        string   `json:"sessionId"`
		SawOrchestrator  bool     `json:"sawOrchestrator"`
		OrchestratorArgs []string `json:"orchestratorArgs"`
	}
	if err := json.Unmarshal(newRes, &newParsed); err != nil {
		t.Fatalf("decode session/new response %s: %v", newRes, err)
	}
	if !newParsed.SawOrchestrator {
		t.Fatalf("provider did not receive auto-injected monkeymux MCP server: %s", newRes)
	}
	if len(newParsed.OrchestratorArgs) == 0 || newParsed.OrchestratorArgs[0] != "mcp" {
		t.Fatalf("unexpected injected orchestrator args: %v", newParsed.OrchestratorArgs)
	}

	server.mu.Lock()
	primaryToken := primary.envToken
	server.mu.Unlock()
	client := newOrchestratorClient(sock, "orch-acp", "", primaryToken)

	// 1. list_windows shows the native ACP window with live status.
	listed := callOrchestratorToolJSON(t, client, "list_windows", map[string]any{})
	windows := listed["windows"].([]any)
	if len(windows) != 2 {
		t.Fatalf("expected 2 windows, got %d", len(windows))
	}
	var foundAcp map[string]any
	for _, raw := range windows {
		w := raw.(map[string]any)
		if w["id"] == acpWindow.id {
			foundAcp = w
		}
	}
	if foundAcp == nil || foundAcp["kind"] != "native_acp" || foundAcp["status"] != "idle" {
		t.Fatalf("unexpected native ACP window info: %+v", foundAcp)
	}

	// 2. send_prompt sends a real ACP prompt and returns the assistant's reply.
	promptResp := callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window":       acpWindow.id,
		"text":         "check deployment status",
		"wait_seconds": 10,
	})
	if promptResp["status"] != "completed" || promptResp["message"] != "ECHO:check deployment status" {
		t.Fatalf("unexpected native ACP send_prompt response: %+v", promptResp)
	}

	// 3. read_window reads the live native ACP transcript.
	readResp := callOrchestratorToolJSON(t, client, "read_window", map[string]any{
		"window": acpWindow.id,
	})
	transcript := readResp["transcript"].([]any)
	if len(transcript) < 2 {
		t.Fatalf("expected transcript entries, got %+v", readResp)
	}
	lastItem := transcript[len(transcript)-1].(map[string]any)
	if lastItem["role"] != "assistant" || lastItem["text"] != "ECHO:check deployment status" {
		t.Fatalf("unexpected last transcript item: %+v", lastItem)
	}

	// 4. send_keys Ctrl+C cancels an in-flight native ACP turn. Because async
	// send_prompt waits for provider dispatch before returning "sent", the
	// bridge immediately reports an in-flight turn without polling.
	slowResp := callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window": acpWindow.id,
		"text":   "WAIT_CANCEL",
	})
	if slowResp["status"] != "sent" {
		t.Fatalf("expected status=sent for async ACP prompt, got %+v", slowResp)
	}
	if st, err := acpBridgeStatus(bridge.id); err != nil || st.InFlightTurn == 0 {
		t.Fatalf("expected in-flight turn immediately after async send_prompt returned sent, err=%v status=%+v", err, st)
	}
	cancelResp := callOrchestratorToolJSON(t, client, "send_keys", map[string]any{
		"window": acpWindow.id,
		"keys":   []string{"Ctrl+C"},
	})
	if cancelResp["status"] != "cancelled" {
		t.Fatalf("expected status=cancelled, got %+v", cancelResp)
	}
	waitIdle := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{acpWindow.id},
		"condition":       "idle",
		"timeout_seconds": 10,
	})
	if waitIdle["timedOut"].(bool) {
		t.Fatalf("native ACP window did not return to idle after cancel: %+v", waitIdle)
	}
}

func TestOrchestratorSocketOnlyClientAndEnvSanitization(t *testing.T) {
	server, sock := startOrchestratorTestServer(t, "orch-sock-only")
	// Seed a stale MONKEYMUX_WINDOW_ID in the process environment so we verify
	// new windows strip it and never allow custom env to spoof identity vars.
	t.Setenv(orchestratorWindowIDEnvVar, "@999")

	if _, err := server.createWindow(createWindowOptions{
		name: "primary",
		args: []string{"/bin/sh"},
	}); err != nil {
		t.Fatalf("createWindow primary: %v", err)
	}

	// Client configured with ONLY a custom socket path (no defaultSession).
	// Follow-up calls like initial prompt delivery and list_windows preview
	// must stay pinned to this socket instead of re-deriving socketPath.
	client := newOrchestratorClient(sock, "", "", "")
	created := callOrchestratorToolJSON(t, client, "create_window", map[string]any{
		"name": "env-check",
		"args": []string{"/bin/sh"},
		"env": map[string]string{
			"CUSTOM_WORKER":               "ok",
			orchestratorSessionEnvVar:     "spoofed-session",
			orchestratorWindowIDEnvVar:    "@777",
			orchestratorWindowTokenEnvVar: "spoofed-token",
		},
		"prompt": `printf "CUSTOM=%s SESS=%s WID=%s TOK=%s\n" "$CUSTOM_WORKER" "$MONKEYMUX_SESSION" "$MONKEYMUX_WINDOW_ID" "$MONKEYMUX_WINDOW_TOKEN"`,
	})
	if created["promptSent"] != true {
		t.Fatalf("expected promptSent=true on socket-only client, got %+v", created)
	}
	winID := created["window"].(map[string]any)["id"].(string)
	waitRes := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{winID},
		"condition":       "pattern",
		"pattern":         `CUSTOM=ok SESS=orch-sock-only WID= TOK=[0-9a-f]{32}`,
		"timeout_seconds": 10,
		"include_preview": true,
	})
	if waitRes["timedOut"].(bool) {
		readResp := callOrchestratorToolJSON(t, client, "read_window", map[string]any{"window": winID})
		t.Fatalf("env check pattern not matched; screen=%+v", readResp["screen"])
	}
	listed := callOrchestratorToolJSON(t, client, "list_windows", map[string]any{
		"include_preview": true,
	})
	foundPreview := false
	for _, raw := range listed["windows"].([]any) {
		w := raw.(map[string]any)
		if w["id"] == winID && strings.Contains(w["preview"].(string), "CUSTOM=ok") {
			foundPreview = true
		}
	}
	if !foundPreview {
		t.Fatalf("expected socket-only list_windows preview to contain CUSTOM=ok, got %+v", listed)
	}
}

func runFakeOrchestratorAcpProvider() {
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	write := func(v any) {
		data, _ := json.Marshal(v)
		_, _ = os.Stdout.Write(append(data, '\n'))
	}
	var pendingPromptID json.RawMessage
	for scanner.Scan() {
		var msg struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		if json.Unmarshal(scanner.Bytes(), &msg) != nil {
			continue
		}
		switch msg.Method {
		case "initialize":
			write(map[string]any{
				"jsonrpc": "2.0",
				"id":      msg.ID,
				"result": map[string]any{
					"protocolVersion":   1,
					"agentCapabilities": map[string]any{},
				},
			})
		case "session/new":
			var params struct {
				McpServers []struct {
					Name string   `json:"name"`
					Args []string `json:"args"`
				} `json:"mcpServers"`
			}
			_ = json.Unmarshal(msg.Params, &params)
			saw := false
			var orchArgs []string
			for _, srv := range params.McpServers {
				if srv.Name == orchestratorMcpServerName {
					saw = true
					orchArgs = srv.Args
				}
			}
			write(map[string]any{
				"jsonrpc": "2.0",
				"id":      msg.ID,
				"result": map[string]any{
					"sessionId":        "acp-sess-1",
					"sawOrchestrator":  saw,
					"orchestratorArgs": orchArgs,
				},
			})
		case "session/prompt":
			var params struct {
				SessionID string `json:"sessionId"`
				Prompt    []struct {
					Text string `json:"text"`
				} `json:"prompt"`
			}
			_ = json.Unmarshal(msg.Params, &params)
			text := ""
			if len(params.Prompt) > 0 {
				text = params.Prompt[0].Text
			}
			if text == "WAIT_CANCEL" {
				pendingPromptID = append(json.RawMessage(nil), msg.ID...)
				continue
			}
			write(map[string]any{
				"jsonrpc": "2.0",
				"method":  "session/update",
				"params": map[string]any{
					"sessionId": params.SessionID,
					"update": map[string]any{
						"sessionUpdate": "agent_message_chunk",
						"content": map[string]any{
							"type": "text",
							"text": "ECHO:" + text,
						},
					},
				},
			})
			write(map[string]any{
				"jsonrpc": "2.0",
				"id":      msg.ID,
				"result":  map[string]any{"stopReason": "end_turn"},
			})
		case "session/cancel":
			if len(pendingPromptID) > 0 {
				write(map[string]any{
					"jsonrpc": "2.0",
					"id":      pendingPromptID,
					"result":  map[string]any{"stopReason": "cancelled"},
				})
				pendingPromptID = nil
			}
		}
	}
}

func TestOrchestratorLiveToggleDisablesAndReenablesSession(t *testing.T) {
	server, socket := startOrchestratorTestServer(t, "toggle-orch")

	// Disable orchestrator MCP on the session and verify windows + client calls
	// reflect the disabled state immediately.
	sendControl := func(req controlMessage) controlResponse {
		conn, err := net.DialTimeout("unix", socket, 2*time.Second)
		if err != nil {
			t.Fatalf("dial control: %v", err)
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
		enc := json.NewEncoder(conn)
		if err := enc.Encode(controlMessage{Role: "control"}); err != nil {
			t.Fatalf("encode role: %v", err)
		}
		req.ID = "ctl-1"
		if err := enc.Encode(req); err != nil {
			t.Fatalf("encode req: %v", err)
		}
		var resp controlResponse
		if err := json.NewDecoder(conn).Decode(&resp); err != nil {
			t.Fatalf("decode resp: %v", err)
		}
		return resp
	}

	waitForOutput := func(windowID, needle string) {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			_, content, err := server.readWindowContent(windowID, 50, true)
			if err == nil && content != nil && strings.Contains(strings.Join(content.Lines, "\n"), needle) {
				return
			}
			time.Sleep(25 * time.Millisecond)
		}
		_, content, _ := server.readWindowContent(windowID, 50, true)
		var lines []string
		if content != nil {
			lines = content.Lines
		}
		t.Fatalf("timed out waiting for %q in window %s; got %q", needle, windowID, strings.Join(lines, "\n"))
	}

	disabled := false
	enabled := true
	resp := sendControl(controlMessage{
		Type:            "set_orchestrator_mcp",
		OrchestratorMcp: &disabled,
	})
	if resp.Status != "ok" {
		t.Fatalf("set_orchestrator_mcp(false) failed: %+v", resp)
	}

	// Create a window while disabled: it must receive MONKEYMUX_ORCHESTRATOR_MCP=0.
	win, err := server.createWindow(createWindowOptions{
		name:    "envcheck-off",
		command: "printf 'ORCH=%s\\n' \"$MONKEYMUX_ORCHESTRATOR_MCP\"; sleep 30",
	})
	if err != nil {
		t.Fatalf("createWindow while disabled: %v", err)
	}
	waitForOutput(win.id, "ORCH=0")

	// Already-running orchestrator MCP client must be rejected while disabled.
	client := newOrchestratorClient(socket, "toggle-orch", win.id, "")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	listWhileOff := client.callTool(ctx, "list_windows", json.RawMessage(`{}`))
	if !listWhileOff.IsError || !strings.Contains(listWhileOff.Text, orchestratorMcpDisabledErrMsg) {
		t.Fatalf("expected disabled error for list_windows, got %+v", listWhileOff)
	}
	sessionsWhileOff := client.callTool(ctx, "list_sessions", json.RawMessage(`{}`))
	if !sessionsWhileOff.IsError || !strings.Contains(sessionsWhileOff.Text, orchestratorMcpDisabledErrMsg) {
		t.Fatalf("expected disabled error for list_sessions, got %+v", sessionsWhileOff)
	}

	// Re-enable live via control channel: client calls succeed and new windows
	// receive MONKEYMUX_ORCHESTRATOR_MCP=1.
	resp = sendControl(controlMessage{
		Type:            "set_orchestrator_mcp",
		OrchestratorMcp: &enabled,
	})
	if resp.Status != "ok" {
		t.Fatalf("set_orchestrator_mcp(true) failed: %+v", resp)
	}
	listWhileOn := client.callTool(ctx, "list_windows", json.RawMessage(`{}`))
	if listWhileOn.IsError {
		t.Fatalf("expected list_windows to succeed after re-enabling, got %s", listWhileOn.Text)
	}
	winOn, err := server.createWindow(createWindowOptions{
		name:    "envcheck-on",
		command: "printf 'ORCH=%s\\n' \"$MONKEYMUX_ORCHESTRATOR_MCP\"; sleep 30",
	})
	if err != nil {
		t.Fatalf("createWindow while enabled: %v", err)
	}
	waitForOutput(winOn.id, "ORCH=1")

	// Verify an ACP bridge attached to this server tracks live toggles too.
	bridge := &acpBridge{
		id:        "toggle-bridge-1",
		state:     "running",
		sessionID: "sess-1",
		now:       time.Now,
	}
	bridge.setOrchestratorContext("toggle-orch", socket, winOn.id)
	bridge.setOrchestratorMcpEnabled(true)
	server.mu.Lock()
	winOn.acpBridge = bridge
	server.mu.Unlock()
	if !bridge.offersOrchestratorMcp() {
		t.Fatal("expected ACP bridge to offer orchestrator MCP when enabled")
	}

	resp = sendControl(controlMessage{
		Type:            "set_orchestrator_mcp",
		OrchestratorMcp: &disabled,
	})
	if resp.Status != "ok" {
		t.Fatalf("second set_orchestrator_mcp(false) failed: %+v", resp)
	}
	if bridge.offersOrchestratorMcp() {
		t.Fatal("expected live set_orchestrator_mcp(false) to disable hosted ACP bridge")
	}
}
