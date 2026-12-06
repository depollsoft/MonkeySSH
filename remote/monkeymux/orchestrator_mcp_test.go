package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestTerminalScreenPlainTextLines(t *testing.T) {
	t.Parallel()
	screen := newTerminalScreen(20, 3)
	screen.Write([]byte("line-1\r\nline-2\r\nline-3\r\nline-4\r\nline-5"))

	withScrollback := screen.PlainTextLines(true)
	wantAll := []string{"line-1", "line-2", "line-3", "line-4", "line-5"}
	if strings.Join(withScrollback, "\n") != strings.Join(wantAll, "\n") {
		t.Fatalf("PlainTextLines(true) = %q, want %q", withScrollback, wantAll)
	}

	screenOnly := screen.PlainTextLines(false)
	wantScreen := []string{"line-3", "line-4", "line-5"}
	if strings.Join(screenOnly, "\n") != strings.Join(wantScreen, "\n") {
		t.Fatalf("PlainTextLines(false) = %q, want %q", screenOnly, wantScreen)
	}

	// Alternate screen hides main scrollback even when includeScrollback is true.
	screen.Write([]byte("\x1b[?1049h\x1b[HALT-TOP\r\nALT-MID"))
	altLines := screen.PlainTextLines(true)
	if len(altLines) != 3 || altLines[0] != "ALT-TOP" || altLines[1] != "ALT-MID" {
		t.Fatalf("alt PlainTextLines(true) = %q", altLines)
	}
}

func TestOrchestratorMcpServerProtocol(t *testing.T) {
	t.Parallel()
	inReader, inWriter := io.Pipe()
	outReader, outWriter := io.Pipe()

	blockStarted := make(chan struct{})
	blockCancelled := make(chan struct{})
	var callsMu sync.Mutex
	seenTools := []string{}

	done := make(chan error, 1)
	go func() {
		done <- runOrchestratorMcpServer(inReader, outWriter, func(ctx context.Context, tool string, args json.RawMessage) orchestratorToolOutcome {
			callsMu.Lock()
			seenTools = append(seenTools, tool)
			callsMu.Unlock()
			if tool == "wait_for_windows" {
				close(blockStarted)
				<-ctx.Done()
				close(blockCancelled)
				return orchestratorErrorOutcome("cancelled")
			}
			return orchestratorToolOutcome{Text: "ok:" + tool}
		})
		_ = outWriter.Close()
	}()

	scanner := bufio.NewScanner(outReader)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	send := func(line string) {
		t.Helper()
		if _, err := io.WriteString(inWriter, line+"\n"); err != nil {
			t.Fatalf("write request: %v", err)
		}
	}
	readResp := func() map[string]json.RawMessage {
		t.Helper()
		if !scanner.Scan() {
			t.Fatalf("unexpected EOF reading response: %v", scanner.Err())
		}
		var msg map[string]json.RawMessage
		if err := json.Unmarshal(scanner.Bytes(), &msg); err != nil {
			t.Fatalf("unmarshal response %q: %v", scanner.Text(), err)
		}
		return msg
	}

	send(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	initResp := readResp()
	var initResult struct {
		ProtocolVersion string `json:"protocolVersion"`
		Instructions    string `json:"instructions"`
		ServerInfo      struct {
			Name    string `json:"name"`
			Version string `json:"version"`
		} `json:"serverInfo"`
	}
	if err := json.Unmarshal(initResp["result"], &initResult); err != nil {
		t.Fatalf("decode initialize result: %v", err)
	}
	if initResult.ProtocolVersion != "2025-06-18" ||
		initResult.ServerInfo.Name != orchestratorMcpServerName ||
		initResult.ServerInfo.Version != monkeyMuxVersion ||
		initResult.Instructions == "" {
		t.Fatalf("unexpected initialize result: %+v", initResult)
	}

	send(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)
	send(`{"jsonrpc":"2.0","id":2,"method":"ping"}`)
	if resp := readResp(); string(resp["id"]) != "2" || string(resp["result"]) != "{}" {
		t.Fatalf("unexpected ping response: %v", resp)
	}

	send(`{"jsonrpc":"2.0","id":3,"method":"tools/list"}`)
	listResp := readResp()
	var listResult struct {
		Tools []orchestratorMcpTool `json:"tools"`
	}
	if err := json.Unmarshal(listResp["result"], &listResult); err != nil {
		t.Fatalf("decode tools/list: %v", err)
	}
	if len(listResult.Tools) != len(orchestratorMcpTools) || len(listResult.Tools) < 12 {
		t.Fatalf("unexpected tool count: %d", len(listResult.Tools))
	}
	names := map[string]bool{}
	for _, tool := range listResult.Tools {
		if names[tool.Name] {
			t.Fatalf("duplicate tool name %q", tool.Name)
		}
		names[tool.Name] = true
		if tool.InputSchema["type"] != "object" {
			t.Fatalf("tool %q missing object inputSchema", tool.Name)
		}
	}

	// Unknown tool and unknown method return JSON-RPC errors.
	send(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"no_such_tool","arguments":{}}}`)
	if resp := readResp(); resp["error"] == nil {
		t.Fatalf("expected error for unknown tool: %v", resp)
	}
	send(`{"jsonrpc":"2.0","id":5,"method":"resources/list"}`)
	if resp := readResp(); resp["error"] == nil {
		t.Fatalf("expected error for unknown method: %v", resp)
	}

	// Start a blocking call and verify concurrent tool calls still complete,
	// then cancel the blocking call via notifications/cancelled.
	send(`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"wait_for_windows","arguments":{}}}`)
	<-blockStarted
	send(`{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"list_windows","arguments":{}}}`)
	concurrentResp := readResp()
	if string(concurrentResp["id"]) != "7" || !strings.Contains(string(concurrentResp["result"]), "ok:list_windows") {
		t.Fatalf("unexpected concurrent tool response: %v", concurrentResp)
	}
	send(`{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":6}}`)
	select {
	case <-blockCancelled:
	case <-time.After(2 * time.Second):
		t.Fatal("blocked tool call was not cancelled")
	}

	_ = inWriter.Close()
	if err := <-done; err != nil {
		t.Fatalf("server returned error: %v", err)
	}
}

func TestParseOrchestratorKeySequence(t *testing.T) {
	t.Parallel()
	seq, err := parseOrchestratorKeySequence([]string{
		"Enter", "Tab", "Shift+Tab", "Escape", "Backspace", "Space",
		"Up", "Down", "Left", "Right", "Home", "End", "PageUp", "PageDown",
		"Delete", "F1", "F12", "Ctrl+C", "c-d", "Ctrl+Space", "Alt+x", "hello",
	})
	if err != nil {
		t.Fatalf("parseOrchestratorKeySequence failed: %v", err)
	}
	want := []string{
		"\r", "\t", "\x1b[Z", "\x1b", "\x7f", " ",
		"\x1b[A", "\x1b[B", "\x1b[D", "\x1b[C", "\x1b[H", "\x1b[F", "\x1b[5~", "\x1b[6~",
		"\x1b[3~", "\x1bOP", "\x1b[24~", "\x03", "\x04", "\x00", "\x1bx", "hello",
	}
	if len(seq) != len(want) {
		t.Fatalf("len = %d, want %d", len(seq), len(want))
	}
	for i := range want {
		if string(seq[i]) != want[i] {
			t.Errorf("seq[%d] = %q, want %q", i, string(seq[i]), want[i])
		}
	}
	if _, err := parseOrchestratorKeySequence(nil); err == nil {
		t.Fatal("expected error for empty keys")
	}
	if _, err := parseOrchestratorKeySequence([]string{"Ctrl+invalid"}); err == nil {
		t.Fatal("expected error for invalid Ctrl key")
	}
}

func TestOrchestratorAgentLaunchMcpInjection(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	exe := filepath.Join(t.TempDir(), "monkeymux")
	env := []string{
		"A=1",
		orchestratorSessionEnvVar + "=work",
		orchestratorSocketEnvVar + "=/tmp/monkeymux-test.sock",
		orchestratorWindowTokenEnvVar + "=tok123",
	}

	// Claude: --mcp-config precedes --settings so variadic --mcp-config cannot
	// consume trailing positional prompts.
	claudeLaunch, err := prepareAgentLaunch("claude", []string{"fix the tests"}, env, exe)
	if err != nil {
		t.Fatalf("claude prepareAgentLaunch: %v", err)
	}
	if len(claudeLaunch.args) < 4 || claudeLaunch.args[0] != "--mcp-config" || claudeLaunch.args[2] != "--settings" {
		t.Fatalf("unexpected claude args ordering: %q", claudeLaunch.args)
	}
	if claudeLaunch.args[len(claudeLaunch.args)-1] != "fix the tests" {
		t.Fatalf("positional prompt lost: %q", claudeLaunch.args)
	}
	claudeMcpData, err := os.ReadFile(claudeLaunch.args[1])
	if err != nil {
		t.Fatalf("read claude mcp config: %v", err)
	}
	var claudeMcp struct {
		McpServers map[string]struct {
			Type    string   `json:"type"`
			Command string   `json:"command"`
			Args    []string `json:"args"`
		} `json:"mcpServers"`
	}
	if err := json.Unmarshal(claudeMcpData, &claudeMcp); err != nil {
		t.Fatalf("parse claude mcp config: %v", err)
	}
	entry := claudeMcp.McpServers[orchestratorMcpServerName]
	if entry.Type != "stdio" || entry.Command != exe || len(entry.Args) == 0 || entry.Args[0] != "mcp" {
		t.Fatalf("unexpected claude mcp entry: %+v", entry)
	}

	// Copilot: --additional-mcp-config @<path> with type=local and tools=["*"].
	copilotLaunch, err := prepareAgentLaunch("copilot", nil, env, exe)
	if err != nil {
		t.Fatalf("copilot prepareAgentLaunch: %v", err)
	}
	addIdx := -1
	for i, arg := range copilotLaunch.args {
		if arg == "--additional-mcp-config" {
			addIdx = i
			break
		}
	}
	if addIdx < 0 || addIdx+1 >= len(copilotLaunch.args) || !strings.HasPrefix(copilotLaunch.args[addIdx+1], "@") {
		t.Fatalf("copilot missing --additional-mcp-config @path: %q", copilotLaunch.args)
	}
	copilotMcpData, err := os.ReadFile(strings.TrimPrefix(copilotLaunch.args[addIdx+1], "@"))
	if err != nil {
		t.Fatalf("read copilot mcp config: %v", err)
	}
	if !strings.Contains(string(copilotMcpData), `"type":"local"`) || !strings.Contains(string(copilotMcpData), `"tools":["*"]`) {
		t.Fatalf("unexpected copilot mcp config: %s", copilotMcpData)
	}

	// Codex: -c mcp_servers.monkeymux={command=...,args=[...]}.
	codexLaunch, err := prepareAgentLaunch("codex", nil, env, exe)
	if err != nil {
		t.Fatalf("codex prepareAgentLaunch: %v", err)
	}
	foundCodexMcp := false
	for _, arg := range codexLaunch.args {
		if strings.HasPrefix(arg, "mcp_servers.monkeymux={command=") && strings.Contains(arg, `"--window-token","tok123"`) {
			foundCodexMcp = true
		}
	}
	if !foundCodexMcp {
		t.Fatalf("codex missing mcp_servers.monkeymux override: %q", codexLaunch.args)
	}

	// OpenCode: merges into OPENCODE_CONFIG_CONTENT preserving existing config.
	ocEnv := append(append([]string(nil), env...), `OPENCODE_CONFIG_CONTENT={"theme":"system","mcp":{"other":{"type":"local","command":["foo"]}}}`)
	ocLaunch, err := prepareAgentLaunch("opencode", nil, ocEnv, exe)
	if err != nil {
		t.Fatalf("opencode prepareAgentLaunch: %v", err)
	}
	ocContent, ok := envLookupValue(ocLaunch.env, "OPENCODE_CONFIG_CONTENT")
	if !ok {
		t.Fatalf("opencode missing OPENCODE_CONFIG_CONTENT: %q", ocLaunch.env)
	}
	var ocConfig struct {
		Theme string `json:"theme"`
		Mcp   map[string]struct {
			Type    string   `json:"type"`
			Command []string `json:"command"`
			Enabled bool     `json:"enabled"`
		} `json:"mcp"`
	}
	if err := json.Unmarshal([]byte(ocContent), &ocConfig); err != nil {
		t.Fatalf("parse OPENCODE_CONFIG_CONTENT: %v (%s)", err, ocContent)
	}
	if ocConfig.Theme != "system" || len(ocConfig.Mcp["other"].Command) != 1 ||
		ocConfig.Mcp[orchestratorMcpServerName].Type != "local" ||
		!ocConfig.Mcp[orchestratorMcpServerName].Enabled ||
		len(ocConfig.Mcp[orchestratorMcpServerName].Command) < 2 ||
		ocConfig.Mcp[orchestratorMcpServerName].Command[0] != exe ||
		ocConfig.Mcp[orchestratorMcpServerName].Command[1] != "mcp" {
		t.Fatalf("unexpected OPENCODE_CONFIG_CONTENT: %+v", ocConfig)
	}

	// Cursor Agent: hashed plugin dir includes .mcp.json.
	cursorLaunch, err := prepareAgentLaunch("cursor-agent", nil, env, exe)
	if err != nil {
		t.Fatalf("cursor-agent prepareAgentLaunch: %v", err)
	}
	if len(cursorLaunch.args) < 2 || cursorLaunch.args[0] != "--plugin-dir" {
		t.Fatalf("unexpected cursor-agent args: %q", cursorLaunch.args)
	}
	if _, err := os.Stat(filepath.Join(cursorLaunch.args[1], ".mcp.json")); err != nil {
		t.Fatalf("cursor-agent missing .mcp.json: %v", err)
	}

	// Opt-out via MONKEYMUX_ORCHESTRATOR_MCP=0 suppresses injection everywhere.
	disabledEnv := append(append([]string(nil), env...), orchestratorMcpEnableEnvVar+"=0")
	disabledClaude, err := prepareAgentLaunch("claude", nil, disabledEnv, exe)
	if err != nil {
		t.Fatalf("disabled claude prepareAgentLaunch: %v", err)
	}
	if len(disabledClaude.args) == 0 || disabledClaude.args[0] != "--settings" {
		t.Fatalf("expected opt-out claude args to omit --mcp-config: %q", disabledClaude.args)
	}

	// Windows helper injects MCP configs cleanly across all 5 wrapped tools.
	for _, tool := range []string{"claude", "copilot", "codex", "opencode", "cursor-agent"} {
		winArgs, winEnv, changed := prepareWindowsOrchestratorMcpLaunch(tool, []string{"prompt"}, env, exe)
		if !changed {
			t.Fatalf("prepareWindowsOrchestratorMcpLaunch(%q) did not inject", tool)
		}
		if tool == "claude" && (len(winArgs) < 5 || winArgs[0] != "--mcp-config" || winArgs[2] != "--settings" || winArgs[4] != "prompt") {
			t.Fatalf("windows claude args = %q", winArgs)
		}
		if tool == "opencode" {
			if _, ok := envLookupValue(winEnv, "OPENCODE_CONFIG_CONTENT"); !ok {
				t.Fatalf("windows opencode missing OPENCODE_CONFIG_CONTENT")
			}
		}
	}
}

func TestOrchestratorAcpMcpInjection(t *testing.T) {
	origSpec := orchestratorMcpCommandSpec
	origEnv := osEnvironSlice
	defer func() {
		orchestratorMcpCommandSpec = origSpec
		osEnvironSlice = origEnv
	}()
	orchestratorMcpCommandSpec = func(socketPath, session, windowID, windowToken string) (string, []string, error) {
		return "/opt/monkeymux", buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken), nil
	}
	osEnvironSlice = func() []string { return nil }

	bridge := &acpBridge{
		muxSession:  "main",
		muxSocket:   "/tmp/mux.sock",
		muxWindowID: "@4",
	}
	raw := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	rewritten := bridge.injectOrchestratorMcpServer(raw)

	var parsed struct {
		Params struct {
			McpServers []map[string]json.RawMessage `json:"mcpServers"`
		} `json:"params"`
	}
	if err := json.Unmarshal(rewritten, &parsed); err != nil {
		t.Fatalf("unmarshal rewritten setup: %v", err)
	}
	if len(parsed.Params.McpServers) != 1 {
		t.Fatalf("expected 1 injected mcp server, got %d (%s)", len(parsed.Params.McpServers), rewritten)
	}
	if !isOrchestratorMcpServer(parsed.Params.McpServers[0]) {
		t.Fatalf("isOrchestratorMcpServer returned false for injected entry: %s", rewritten)
	}
	// Duplicate prevention: injecting again must not add a second entry.
	second := bridge.injectOrchestratorMcpServer(rewritten)
	if string(second) != string(rewritten) {
		t.Fatalf("expected duplicate injection to be a no-op, got %s", second)
	}

	// Delegated handoff child bridges do not receive orchestrator tools.
	childBridge := &acpBridge{
		muxSession:    "main",
		muxSocket:     "/tmp/mux.sock",
		handoffParent: "parent-bridge",
	}
	if got := childBridge.injectOrchestratorMcpServer(raw); string(got) != string(raw) {
		t.Fatalf("handoff child bridge should not inject orchestrator MCP: %s", got)
	}

	// Opt-out via MONKEYMUX_ORCHESTRATOR_MCP=0 disables ACP injection.
	osEnvironSlice = func() []string { return []string{orchestratorMcpEnableEnvVar + "=0"} }
	if got := bridge.injectOrchestratorMcpServer(raw); string(got) != string(raw) {
		t.Fatalf("opt-out should disable ACP injection: %s", got)
	}
}

func TestOrchestratorWindowResolution(t *testing.T) {
	t.Parallel()
	windows := []windowSnapshot{
		{ID: "@1", Index: 0, Name: "orchestrator", Active: true, AgentTool: "claude"},
		{ID: "@2", Index: 1, Name: "backend-tests", AgentTool: "codex"},
		{ID: "@3", Index: 2, Name: "frontend-build", AgentTool: "copilot"},
	}

	for _, tc := range []struct {
		target string
		wantID string
	}{
		{"@2", "@2"},
		{"2", "@3"},
		{"BACKEND-TESTS", "@2"},
		{"codex", "@2"},
		{"front", "@3"},
		{"self", "@1"},
		{"active", "@1"},
		{"", "@1"},
	} {
		got, err := resolveWindowTarget(windows, "@1", tc.target)
		if err != nil || got.ID != tc.wantID {
			t.Errorf("resolveWindowTarget(%q) = (%q, %v), want %q", tc.target, got.ID, err, tc.wantID)
		}
	}

	// Ambiguous substring fails with helpful error instead of guessing.
	if _, err := resolveWindowTarget(windows, "@1", "end"); err == nil || !strings.Contains(err.Error(), "ambiguous") {
		t.Fatalf("expected ambiguity error for 'end', got %v", err)
	}

	// Wildcard "*" expands to all non-self windows.
	allNonSelf, err := resolveWindowTargetList(windows, "@1", []string{"*"})
	if err != nil || len(allNonSelf) != 2 || allNonSelf[0].ID != "@2" || allNonSelf[1].ID != "@3" {
		t.Fatalf("resolveWindowTargetList(*) = %+v, %v", allNonSelf, err)
	}
}

func TestOrchestratorWindowClassification(t *testing.T) {
	t.Parallel()
	now := time.Unix(1000, 0)

	// OSC 7501 blocked status.
	pct := 45
	wBlocked := windowSnapshot{
		ID:                    "@2",
		Name:                  "claude",
		ProgramStatusReporter: true,
		ProgramStatus: &programStatusSnapshot{
			State:    "blocked",
			Kind:     "permission",
			Progress: &pct,
			Message:  "Approve bash?",
		},
		LastActivityEpochSeconds: 995,
	}
	info := classifyOrchestratorWindow(wBlocked, nil, "@1", now)
	if info.Status != "blocked" || info.StatusDetail != "permission" || info.StatusMessage != "Approve bash?" || info.Progress == nil || *info.Progress != 45 {
		t.Fatalf("unexpected OSC 7501 classification: %+v", info)
	}

	// Native ACP window waiting for user approval.
	wAcp := windowSnapshot{
		ID:                  "@3",
		Name:                "Any Agent",
		NativeAcpBridgeID:   "0123456789abcdef0123456789abcdef",
		NativeAcpProviderID: anyAgentProviderID,
	}
	acpBlocked := &acpBridgeInfo{
		ID:                wAcp.NativeAcpBridgeID,
		State:             "running",
		InFlightTurn:      1,
		PendingPermission: 1,
		SessionID:         "sess-1",
		SessionTitle:      "Refactor API",
		LastActivity:      998,
	}
	acpClassified := classifyOrchestratorWindow(wAcp, acpBlocked, "@3", now)
	if !acpClassified.IsSelf || acpClassified.Kind != "native_acp" || acpClassified.Status != "blocked" || acpClassified.StatusDetail != "permission" || acpClassified.AgentSessionTitle != "Refactor API" {
		t.Fatalf("unexpected ACP classification: %+v", acpClassified)
	}

	// Background OSC 777 notification decoding.
	notif := pendingWindowOscNotification{
		Seq:     1,
		Payload: base64.StdEncoding.EncodeToString([]byte("777;notify;Build;All tests passed")),
	}
	wNotif := windowSnapshot{
		ID:                       "@4",
		Name:                     "shell",
		LastActivityEpochSeconds: 990,
		Notifications:            []pendingWindowOscNotification{notif},
	}
	notifInfo := classifyOrchestratorWindow(wNotif, nil, "@1", now)
	if len(notifInfo.Notifications) != 1 || notifInfo.Notifications[0] != "Build: All tests passed" {
		t.Fatalf("unexpected decoded notifications: %+v", notifInfo.Notifications)
	}
}

func TestOrchestratorAcpTranscriptExtraction(t *testing.T) {
	t.Parallel()
	b := &acpBridge{
		id:        "0123456789abcdef0123456789abcdef",
		state:     "running",
		sessionID: "sess-1",
		now:       time.Now,
	}
	b.transcript.entries = []*acpTranscriptEntry{
		{
			sessionID: "sess-1",
			prompt:    true,
			data:      json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"sess-1","prompt":[{"type":"text","text":"Run tests"}]}}`),
		},
		{
			sessionID: "sess-1",
			kind:      "tool_call",
			data:      json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"tool_call","title":"bash: go test","status":"completed"}}}`),
		},
		{
			sessionID: "sess-1",
			kind:      "agent_message_chunk",
			data:      json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All 42 tests passed."}}}}`),
		},
	}
	snap := b.orchestratorTranscriptSnapshot(10, 4096)
	if len(snap.Items) != 3 {
		t.Fatalf("expected 3 transcript items, got %+v", snap.Items)
	}
	if snap.Items[0].Role != "user" || snap.Items[0].Text != "Run tests" ||
		snap.Items[1].Role != "tool" || snap.Items[1].Title != "bash: go test" ||
		snap.Items[2].Role != "assistant" || snap.Items[2].Text != "All 42 tests passed." {
		t.Fatalf("unexpected transcript items: %+v", snap.Items)
	}
}

func TestInitialEnvFileRoundTripAndCleanup(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	want := []string{"OPENCODE_PERMISSION={\"*\":\"allow\"}", "MONKEYMUX_ORCHESTRATOR_MCP=0"}
	path, err := writeInitialEnvFile("worker-session", want)
	if err != nil {
		t.Fatalf("writeInitialEnvFile: %v", err)
	}
	got, err := readInitialEnvFile(path)
	if err != nil {
		t.Fatalf("readInitialEnvFile: %v", err)
	}
	if !slices.Equal(got, want) {
		t.Fatalf("initial env = %v, want %v", got, want)
	}
	if _, statErr := os.Stat(path); !os.IsNotExist(statErr) {
		t.Fatalf("expected managed initial env file %q to be removed after read, stat err = %v", path, statErr)
	}

	filtered := withoutEnvironmentKeys(
		[]string{
			"PATH=/bin",
			orchestratorSessionEnvVar + "=parent",
			orchestratorSocketEnvVar + "=/tmp/parent.sock",
			orchestratorWindowIDEnvVar + "=@1",
			orchestratorWindowTokenEnvVar + "=secret",
			"CUSTOM=1",
		},
		orchestratorSessionEnvVar,
		orchestratorSocketEnvVar,
		orchestratorWindowIDEnvVar,
		orchestratorWindowTokenEnvVar,
	)
	if !slices.Equal(filtered, []string{"PATH=/bin", "CUSTOM=1"}) {
		t.Fatalf("withoutEnvironmentKeys = %v", filtered)
	}
}

func TestParseOrchestratorMcpFlag(t *testing.T) {
	t.Parallel()
	if got, err := parseOrchestratorMcpFlag(""); err != nil || got != nil {
		t.Fatalf("empty flag = (%v, %v), want (nil, nil)", got, err)
	}
	for _, on := range []string{"on", "ON", "true", "1", "yes"} {
		got, err := parseOrchestratorMcpFlag(on)
		if err != nil || got == nil || !*got {
			t.Fatalf("parseOrchestratorMcpFlag(%q) = (%v, %v), want (true, nil)", on, got, err)
		}
	}
	for _, off := range []string{"off", "OFF", "false", "0", "no"} {
		got, err := parseOrchestratorMcpFlag(off)
		if err != nil || got == nil || *got {
			t.Fatalf("parseOrchestratorMcpFlag(%q) = (%v, %v), want (false, nil)", off, got, err)
		}
	}
	if _, err := parseOrchestratorMcpFlag("maybe"); err == nil {
		t.Fatal("expected error for invalid --orchestrator-mcp value")
	}
}
