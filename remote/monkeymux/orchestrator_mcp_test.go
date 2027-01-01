package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf16"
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
		initResult.ServerInfo.Version != monkeyMuxVersion {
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
	descriptions := map[string]string{}
	for _, tool := range listResult.Tools {
		if _, exists := descriptions[tool.Name]; exists {
			t.Fatalf("duplicate tool name %q", tool.Name)
		}
		wantReadOnly := slices.Contains([]string{
			"list_workspaces", "list_available_agents", "list_recent_sessions",
			"list_windows", "read_window", "wait_for_windows",
		}, tool.Name)
		if got := tool.Annotations["readOnlyHint"]; got != wantReadOnly {
			t.Errorf("%s readOnlyHint = %t, want %t", tool.Name, got, wantReadOnly)
		}
		descriptions[tool.Name] = tool.Description
		props := tool.InputSchema["properties"].(map[string]any)
		switch tool.Name {
		case "report_task_status", "report_artifact", "remove_artifact":
			if props["workspace"] != nil || props["window"] != nil {
				t.Errorf("%s must only address the calling conversation", tool.Name)
			}
		case "list_workspaces", "list_available_agents", "list_recent_sessions":
		default:
			if props["workspace"] == nil {
				t.Errorf("%s lacks workspace parameter", tool.Name)
			}
		}
		switch tool.Name {
		case "create_workspace", "kill_workspace":
			if required := tool.InputSchema["required"].([]any); len(required) != 1 || required[0] != "workspace" {
				t.Errorf("%s must require workspace, got %v", tool.Name, required)
			}
		case "create_window":
			if props["create_workspace"] == nil || props["resume_session"] == nil || props["continue_last"] == nil {
				t.Errorf("unexpected create_window properties: %v", props)
			}
		}
		if tool.InputSchema["type"] != "object" {
			t.Fatalf("tool %q missing object inputSchema", tool.Name)
		}
	}
	for _, name := range []string{"list_workspaces", "create_workspace", "kill_workspace", "list_recent_sessions", "report_task_status", "set_worktree", "report_artifact", "remove_artifact"} {
		if descriptions[name] == "" {
			t.Errorf("missing tool %s", name)
		}
	}
	if !strings.Contains(initResult.Instructions, "set_worktree") {
		t.Errorf("expected instructions to mention set_worktree, got %q", initResult.Instructions)
	}
	setWorktreeProps := orchestratorToolProperties("set_worktree")
	if setWorktreeProps["path"] == nil || setWorktreeProps["action"] == nil || setWorktreeProps["clear"] == nil || setWorktreeProps["window"] == nil {
		t.Fatalf("unexpected set_worktree properties: %v", setWorktreeProps)
	}
	reportArtifactProps := orchestratorToolProperties("report_artifact")
	if reportArtifactProps["pinned"] == nil || reportArtifactProps["placement"] == nil {
		t.Fatalf("unexpected report_artifact ordering properties: %v", reportArtifactProps)
	}
	for source, guidance := range map[string]string{
		"initialize":       initResult.Instructions,
		"create_window":    descriptions["create_window"],
		"create_workspace": descriptions["create_workspace"],
	} {
		if !strings.Contains(guidance, "new session") || !strings.Contains(guidance, "`create_window`") ||
			!strings.Contains(guidance, "current workspace") {
			t.Errorf("%s lacks new session guidance: %q", source, guidance)
		}
		if source == "create_workspace" {
			if strings.Contains(guidance, "Omit `workspace`") {
				t.Error("create_workspace tells callers to omit its required argument")
			}
		} else if !strings.Contains(guidance, "explicit request for a new window") {
			t.Errorf("%s does not distinguish a new session from delegation", source)
		}
		first, rest, _ := strings.Cut(guidance, "MonkeySSH Agent Handoff")
		handoff, last, _ := strings.Cut(rest, "separate MonkeyMux window or workspace")
		if !strings.Contains(first, "prefer your own subagents") ||
			!strings.Contains(handoff, "Antigravity (`agy`) for Gemini") ||
			!strings.Contains(handoff, "Claude Code for Claude") ||
			!strings.Contains(handoff, "Codex for GPT") ||
			!strings.Contains(last, "last resort") || !strings.Contains(last, "explicitly requests") {
			t.Errorf("%s missing or misordered delegation guidance: %q", source, guidance)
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
		"M-x", "M-Left", "M-C-a", "c-style", "C-", "m-files",
	})
	if err != nil {
		t.Fatalf("parseOrchestratorKeySequence failed: %v", err)
	}
	want := []string{
		"\r", "\t", "\x1b[Z", "\x1b", "\x7f", " ",
		"\x1b[A", "\x1b[B", "\x1b[D", "\x1b[C", "\x1b[H", "\x1b[F", "\x1b[5~", "\x1b[6~",
		"\x1b[3~", "\x1bOP", "\x1b[24~", "\x03", "\x04", "\x00", "\x1bx", "hello",
		"\x1bx", "\x1b\x1b[D", "\x1b\x01", "c-style", "C-", "m-files",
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
	// Each prefix used to double the work.
	prefixes := strings.Repeat("M-", 64)
	if seq, err := parseOrchestratorKeySequence([]string{prefixes + "x", prefixes + "text"}); err != nil ||
		string(seq[0]) != strings.Repeat("\x1b", 64)+"x" || string(seq[1]) != prefixes+"text" {
		t.Fatalf("nested Alt = %q, %v", seq, err)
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
		orchestratorWorkspaceEnvVar + "=work",
		orchestratorSocketEnvVar + "=/tmp/monkeymux-test.sock",
		orchestratorWindowTokenEnvVar + "=tok123",
	}

	// Claude: --mcp-config precedes --append-system-prompt and --settings so
	// variadic --mcp-config cannot consume trailing positional prompts.
	claudeLaunch, err := prepareAgentLaunch("claude", []string{"fix the tests"}, env, exe)
	if err != nil {
		t.Fatalf("claude prepareAgentLaunch: %v", err)
	}
	if len(claudeLaunch.args) < 6 ||
		claudeLaunch.args[0] != "--mcp-config" ||
		claudeLaunch.args[2] != "--append-system-prompt" ||
		!strings.Contains(claudeLaunch.args[3], "set_worktree") ||
		!strings.Contains(claudeLaunch.args[3], "report_artifact") ||
		claudeLaunch.args[4] != "--settings" {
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
	if !slices.Contains(entry.Args, "--workspace") || slices.Contains(entry.Args, "--session") {
		t.Fatalf("unexpected workspace flags: %q", entry.Args)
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

	// Windows helper injects MCP configs and built-in worktree guidance cleanly
	// across all 5 wrapped tools without injecting unrelated Claude --settings overrides.
	for _, tool := range []string{"claude", "copilot", "codex", "opencode", "cursor-agent"} {
		winArgs, winEnv, changed := prepareWindowsOrchestratorMcpLaunch(tool, []string{"prompt"}, env, exe)
		if !changed {
			t.Fatalf("prepareWindowsOrchestratorMcpLaunch(%q) did not inject", tool)
		}
		if tool == "claude" && (len(winArgs) != 5 || winArgs[0] != "--mcp-config" || winArgs[2] != "--append-system-prompt" || !strings.Contains(winArgs[3], "set_worktree") || !strings.Contains(winArgs[3], "report_artifact") || winArgs[4] != "prompt") {
			t.Fatalf("windows claude args = %q", winArgs)
		}
		if tool == "codex" && !strings.Contains(strings.Join(winArgs, " "), "developer_instructions=") {
			t.Fatalf("windows codex missing developer_instructions: %q", winArgs)
		}
		if tool == "opencode" {
			if _, ok := envLookupValue(winEnv, "OPENCODE_CONFIG_CONTENT"); !ok {
				t.Fatalf("windows opencode missing OPENCODE_CONFIG_CONTENT")
			}
		}
	}
	// Windows Claude with leading flag omits unnecessary "--".
	winClaudeFlagArgs, _, changed := prepareWindowsOrchestratorMcpLaunch("claude", []string{"--resume", "abc"}, env, exe)
	if !changed || len(winClaudeFlagArgs) != 6 || winClaudeFlagArgs[0] != "--mcp-config" || winClaudeFlagArgs[2] != "--append-system-prompt" || winClaudeFlagArgs[4] != "--resume" {
		t.Fatalf("windows claude flag args = %q", winClaudeFlagArgs)
	}
}

func TestOrchestratorAcpMcpInjection(t *testing.T) {
	origSpec := orchestratorMcpCommandSpec
	origEnv := osEnvironSlice
	defer func() {
		orchestratorMcpCommandSpec = origSpec
		osEnvironSlice = origEnv
	}()
	orchestratorMcpCommandSpec = func(socketPath, session, windowID, windowToken, bridgeID string) (string, []string, error) {
		return "/opt/monkeymux", buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken, bridgeID), nil
	}
	osEnvironSlice = func() []string { return nil }

	sockDir := t.TempDir()
	sock := filepath.Join(sockDir, "mux.sock")
	bridge := &acpBridge{
		id:          "bridge-abc",
		muxSession:  "main",
		muxSocket:   sock,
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
	if !strings.Contains(string(rewritten), `"--bridge-id","bridge-abc"`) {
		t.Fatalf("expected injected server to embed --bridge-id, got %s", rewritten)
	}
	// Duplicate prevention: injecting again must not add a second entry.
	second := bridge.injectOrchestratorMcpServer(rewritten)
	if string(second) != string(rewritten) {
		t.Fatalf("expected duplicate injection to be a no-op, got %s", second)
	}

	// Unrelated user stdio MCP server whose args[0] == "mcp" must NOT match
	// isOrchestratorMcpServer so its UI proxy stays intact.
	unrelated := map[string]json.RawMessage{
		"name":    json.RawMessage(`"user-tool"`),
		"command": json.RawMessage(`"/usr/local/bin/user-tool"`),
		"args":    json.RawMessage(`["mcp","--serve"]`),
	}
	if isOrchestratorMcpServer(unrelated) {
		t.Fatal("unrelated user MCP server with args[0]==mcp must not be treated as MonkeyMux orchestrator")
	}
	sameNameOtherBin := map[string]json.RawMessage{
		"name":    json.RawMessage(`"monkeymux"`),
		"command": json.RawMessage(`"/usr/local/bin/other-binary"`),
		"args":    json.RawMessage(`["mcp"]`),
	}
	if isOrchestratorMcpServer(sameNameOtherBin) {
		t.Fatal("non-monkeymux binary must not match isOrchestratorMcpServer")
	}

	// ACP v2 without capabilities.session.mcp.stdio must NOT inject stdio MCP.
	v2NoStdio := &acpBridge{
		id:               "bridge-v2-no-stdio",
		muxSession:       "main",
		muxSocket:        sock,
		muxWindowID:      "@5",
		initializeResult: json.RawMessage(`{"info":{"name":"v2-agent"},"capabilities":{"session":{"mcp":{"http":true}}}}`),
	}
	if got := v2NoStdio.injectOrchestratorMcpServer(raw); string(got) != string(raw) {
		t.Fatalf("ACP v2 without stdio capability should not inject stdio MCP: %s", got)
	}

	// ACP v2 advertising capabilities.session.mcp.stdio: true injects with type: "stdio".
	v2Stdio := &acpBridge{
		id:               "bridge-v2-stdio",
		muxSession:       "main",
		muxSocket:        sock,
		muxWindowID:      "@6",
		initializeResult: json.RawMessage(`{"info":{"name":"v2-agent"},"capabilities":{"session":{"mcp":{"stdio":true}}}}`),
	}
	gotV2 := v2Stdio.injectOrchestratorMcpServer(raw)
	if !strings.Contains(string(gotV2), `"type":"stdio"`) || !strings.Contains(string(gotV2), `"name":"monkeymux"`) {
		t.Fatalf("ACP v2 with stdio:true should inject typed stdio MCP: %s", gotV2)
	}

	// Delegated handoff child bridges do not receive orchestrator tools.
	childBridge := &acpBridge{
		muxSession:    "main",
		muxSocket:     sock,
		handoffParent: "parent-bridge",
	}
	if got := childBridge.injectOrchestratorMcpServer(raw); string(got) != string(raw) {
		t.Fatalf("handoff child bridge should not inject orchestrator MCP: %s", got)
	}

	// Host policy file controls injection dynamically.
	if err := writeOrchestratorMcpPolicy(sockDir, false); err != nil {
		t.Fatalf("writeOrchestratorMcpPolicy(false): %v", err)
	}
	if got := bridge.injectOrchestratorMcpServer(raw); string(got) != string(raw) {
		t.Fatalf("disabled host policy should block ACP injection: %s", got)
	}
	if err := writeOrchestratorMcpPolicy(sockDir, true); err != nil {
		t.Fatalf("writeOrchestratorMcpPolicy(true): %v", err)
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
		Name:                "Claude Code",
		NativeAcpBridgeID:   "0123456789abcdef0123456789abcdef",
		NativeAcpProviderID: "builtin:claude-agent-acp",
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

	// ACP v2 repeated whole-message snapshots for the same messageId must
	// replace earlier drafts in place, and distinct messageIds stay separate.
	bV2 := &acpBridge{
		id:        "0123456789abcdef0123456789abcde0",
		state:     "running",
		sessionID: "sess-v2",
		now:       time.Now,
	}
	bV2.transcript.entries = []*acpTranscriptEntry{
		{
			sessionID: "sess-v2",
			kind:      "agent_message",
			data:      json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-v2","update":{"sessionUpdate":"agent_message","messageId":"m1","content":[{"type":"text","text":"First draft"}]}}}`),
		},
		{
			sessionID: "sess-v2",
			kind:      "agent_message",
			data:      json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-v2","update":{"sessionUpdate":"agent_message","messageId":"m1","content":[{"type":"text","text":"Final v2 answer"}]}}}`),
		},
		{
			sessionID: "sess-v2",
			kind:      "agent_message",
			data:      json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-v2","update":{"sessionUpdate":"agent_message","messageId":"m2","content":[{"type":"text","text":"Second message"}]}}}`),
		},
	}
	v2Snap := bV2.orchestratorTranscriptSnapshot(10, 4096)
	if len(v2Snap.Items) != 2 {
		t.Fatalf("expected 2 distinct v2 messages, got %+v", v2Snap.Items)
	}
	if v2Snap.Items[0].Text != "Final v2 answer" || v2Snap.Items[1].Text != "Second message" {
		t.Fatalf("unexpected v2 transcript replacement: %+v", v2Snap.Items)
	}
}

func TestBoundReadWindowControlResponseRespectsFrameLimit(t *testing.T) {
	t.Parallel()
	// 1,000 rows of 200 '&' characters expand to >1.2 MiB when JSON-escaped as \u0026.
	row := strings.Repeat("&", 200)
	lines := make([]string, 1000)
	for i := range lines {
		lines[i] = row
	}
	lines[999] = "TAIL-MARKER-" + strings.Repeat("&", 180)
	resp := controlResponse{
		ID:      "orch-1",
		Type:    "window_content",
		Status:  "ok",
		Session: "work",
		Window:  &windowSnapshot{ID: "@1", Name: "heavy"},
		WindowContent: &windowContentSnapshot{
			Lines:      lines,
			TotalLines: len(lines),
			Width:      200,
			Height:     40,
		},
	}
	const limit = controlMaxFrameBytes - 4096
	bounded := boundReadWindowControlResponse(resp, limit)
	encoded, err := json.Marshal(bounded)
	if err != nil {
		t.Fatalf("marshal bounded response: %v", err)
	}
	if len(encoded) > limit {
		t.Fatalf("bounded response size %d exceeds limit %d", len(encoded), limit)
	}
	if !bounded.WindowContent.Truncated {
		t.Fatal("expected bounded response to mark WindowContent.Truncated = true")
	}
	if len(bounded.WindowContent.Lines) == 0 || !strings.HasPrefix(bounded.WindowContent.Lines[len(bounded.WindowContent.Lines)-1], "TAIL-MARKER-") {
		t.Fatalf("expected bounded tail to retain newest line, got %d lines", len(bounded.WindowContent.Lines))
	}
}

func TestResolveOrchestratorMcpClientConfigDiscardsStaleEnvForOtherWorkspace(t *testing.T) {
	t.Parallel()
	env := map[string]string{
		orchestratorSocketEnvVar:      "/tmp/orig.sock",
		orchestratorWorkspaceEnvVar:   "orig",
		orchestratorWindowIDEnvVar:    "@1",
		orchestratorWindowTokenEnvVar: "secret-tok",
	}
	getenv := func(k string) string { return env[k] }

	// Explicit --workspace targeting another workspace discards inherited socket/window/token.
	sock, sess, win, tok, bridge := resolveOrchestratorMcpClientConfig("", "worker", "", "", "", getenv)
	if sess != "worker" || sock != "" || win != "" || tok != "" || bridge != "" {
		t.Fatalf("different --workspace inherited stale env: sock=%q sess=%q win=%q tok=%q bridge=%q", sock, sess, win, tok, bridge)
	}
	// Explicit overrides are still preserved.
	sock, sess, win, tok, bridge = resolveOrchestratorMcpClientConfig("/tmp/worker.sock", "worker", "@9", "", "br-1", getenv)
	if sock != "/tmp/worker.sock" || sess != "worker" || win != "@9" || tok != "" || bridge != "br-1" {
		t.Fatalf("explicit overrides lost: sock=%q sess=%q win=%q tok=%q bridge=%q", sock, sess, win, tok, bridge)
	}
	// Matching --workspace (or omitted) inherits ambient identity.
	sock, sess, win, tok, _ = resolveOrchestratorMcpClientConfig("", "orig", "", "", "", getenv)
	if sock != "/tmp/orig.sock" || sess != "orig" || win != "@1" || tok != "secret-tok" {
		t.Fatalf("same session did not inherit env: sock=%q sess=%q win=%q tok=%q", sock, sess, win, tok)
	}
}

func TestOrchestratorAcpTranscriptTitleTruncationBudget(t *testing.T) {
	t.Parallel()
	b := &acpBridge{
		id:        "0123456789abcdef0123456789abcde1",
		state:     "running",
		sessionID: "sess-title",
		now:       time.Now,
	}
	longCmd := "bash: " + strings.Repeat("a", 4096)
	b.transcript.entries = []*acpTranscriptEntry{
		{
			sequence:  1,
			serial:    0,
			sessionID: "sess-title",
			kind:      "tool_call",
			data:      json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-title","update":{"sessionUpdate":"tool_call","title":%q,"status":"in_progress"}}}`, longCmd)),
		},
	}
	b.nextSequence = 1
	b.transcript.serial = 1

	snap := b.orchestratorTranscriptSnapshot(10, 256)
	if !snap.Truncated {
		t.Fatal("expected oversized tool-call title snapshot to report Truncated=true")
	}
	if len(snap.Items) != 1 {
		t.Fatalf("expected 1 kept item, got %d", len(snap.Items))
	}
	gotLen := len(snap.Items[0].Title) + len(snap.Items[0].Text)
	if gotLen > 256-32 {
		t.Fatalf("tool-call item exceeded remaining budget: title+text=%d > %d", gotLen, 256-32)
	}
	if !strings.HasPrefix(snap.Items[0].Title, "bash: aaa") {
		t.Fatalf("expected title prefix preserved, got %q", snap.Items[0].Title)
	}
}

func TestOrchestratorAcpPendingOptionsSubagentsAndIncrementalCursor(t *testing.T) {
	t.Parallel()
	now := time.Now()
	assoc := acpChildAssociation{Parent: "sess-rich"}
	assoc.Update.Child = "child-1"
	assoc.Update.Title = json.RawMessage(`"Codebase Researcher"`)
	assoc.Update.Description = json.RawMessage(`"Scanning tests"`)
	assoc.Update.State = json.RawMessage(`{"state":"running"}`)
	b := &acpBridge{
		id:                "0123456789abcdef0123456789abcde2",
		state:             "running",
		sessionID:         "sess-rich",
		now:               func() time.Time { return now },
		pendingRequests:   map[string]struct{}{"perm-1": {}, "elic-2": {}},
		subagents:         map[string]acpSubagentActivity{"child-1": {root: "sess-rich", lastSeen: now}},
		childAssociations: []acpChildAssociation{assoc},
		replay: []acpReplayEvent{
			{
				pendingID: "perm-1",
				message: acpWireMessage{
					Type: "output",
					Data: json.RawMessage(`{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"sess-rich","toolCall":{"toolCallId":"tc-1","title":"Run rm -rf /tmp/foo","kind":"execute","rawInput":{"command":"rm -rf /tmp/foo"}},"options":[{"optionId":"allow_once","name":"Allow once","kind":"allow_once"},{"optionId":"reject_once","name":"Reject","kind":"reject_once"}]}}`),
				},
			},
			{
				pendingID: "elic-2",
				message: acpWireMessage{
					Type: "output",
					Data: json.RawMessage(`{"jsonrpc":"2.0","id":"elic-2","method":"elicitation/create","params":{"sessionId":"sess-rich","mode":"form","message":"Which environment should I deploy to?","requestedSchema":{"type":"object","required":["env"],"properties":{"env":{"type":"string","title":"Environment","description":"staging or prod"}}}}}`),
				},
			},
		},
	}
	b.mu.Lock()
	b.observeSessionOptionsSetupLocked("sess-rich", json.RawMessage(`{"sessionId":"sess-rich","models":{"currentModelId":"sonnet","availableModels":[{"modelId":"sonnet","name":"Sonnet"},{"modelId":"opus","name":"Opus"}]},"modes":{"currentModeId":"code","availableModes":[{"id":"plan","name":"Plan"},{"id":"code","name":"Code"}]}}`))
	b.observeSessionOptionsUpdateLocked("sess-rich", "current_model_update", json.RawMessage(`{"sessionId":"sess-rich","update":{"sessionUpdate":"current_model_update","currentModelId":"opus"}}`))
	b.mu.Unlock()

	b.transcript.entries = []*acpTranscriptEntry{
		{
			sequence:  1,
			serial:    0,
			sessionID: "sess-rich",
			kind:      "agent_message",
			data:      json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-rich","update":{"sessionUpdate":"agent_message","messageId":"m1","content":[{"type":"text","text":"First turn"}]}}}`),
		},
	}
	b.nextSequence = 1
	b.transcript.serial = 1

	snap := b.orchestratorTranscriptSnapshot(10, 4096)
	if len(snap.PendingRequests) != 2 {
		t.Fatalf("expected 2 pending requests, got %+v", snap.PendingRequests)
	}
	if snap.PendingRequests[0].Kind != "permission" || snap.PendingRequests[0].Title != "Run rm -rf /tmp/foo" || !strings.Contains(snap.PendingRequests[0].Summary, "command: rm -rf /tmp/foo") || len(snap.PendingRequests[0].Options) != 2 {
		t.Fatalf("unexpected permission detail: %+v", snap.PendingRequests[0])
	}
	if snap.PendingRequests[1].Kind != "input" || snap.PendingRequests[1].Message != "Which environment should I deploy to?" || len(snap.PendingRequests[1].Fields) != 1 || !snap.PendingRequests[1].Fields[0].Required {
		t.Fatalf("unexpected elicitation detail: %+v", snap.PendingRequests[1])
	}
	if snap.Options == nil || snap.Options.Model != "opus" || snap.Options.Mode != "code" || len(snap.Options.AvailableModels) != 2 {
		t.Fatalf("unexpected options snapshot: %+v", snap.Options)
	}
	if len(snap.Subagents) != 1 || !snap.Subagents[0].Active || snap.Subagents[0].Title != "Codebase Researcher" {
		t.Fatalf("unexpected subagents snapshot: %+v", snap.Subagents)
	}

	// Incremental read with unchanged cursor returns 0 items.
	incEmpty := b.orchestratorTranscriptSnapshotWithOptions(acpOrchestratorTranscriptRequest{
		HasSince:    true,
		SinceSeq:    snap.LastSeq,
		SinceSerial: snap.LastSerial,
	}, 10, 4096)
	if len(incEmpty.Items) != 0 {
		t.Fatalf("expected 0 incremental items when unchanged, got %+v", incEmpty.Items)
	}

	// Appending a second message returns only the new item.
	b.transcript.entries = append(b.transcript.entries, &acpTranscriptEntry{
		sequence:  2,
		serial:    1,
		sessionID: "sess-rich",
		kind:      "agent_message",
		data:      json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-rich","update":{"sessionUpdate":"agent_message","messageId":"m2","content":[{"type":"text","text":"Second turn"}]}}}`),
	})
	b.nextSequence = 2
	b.transcript.serial = 2
	incNew := b.orchestratorTranscriptSnapshotWithOptions(acpOrchestratorTranscriptRequest{
		HasSince:    true,
		SinceSeq:    snap.LastSeq,
		SinceSerial: snap.LastSerial,
	}, 10, 4096)
	if len(incNew.Items) != 1 || incNew.Items[0].Text != "Second turn" {
		t.Fatalf("expected only second turn from incremental read, got %+v", incNew.Items)
	}
}

func TestBuildOrchestratorAgentLaunchResumeContinueAndWarnings(t *testing.T) {
	origLookPath := orchestratorLookPath
	orchestratorLookPath = func(file string) (string, error) {
		switch file {
		case "claude", "opencode", "pi", "hermes":
			return "/usr/local/bin/" + file, nil
		default:
			return "", os.ErrNotExist
		}
	}
	defer func() { orchestratorLookPath = origLookPath }()

	// Resume specific session on Claude.
	cmd, _, tool, warnings, err := buildOrchestratorAgentLaunch("claude", nil, true, "sess-123", false, nil)
	if err != nil {
		t.Fatalf("claude resume launch: %v", err)
	}
	if tool != "claude" || !strings.Contains(cmd, "--resume") || !strings.Contains(cmd, "sess-123") || !strings.Contains(cmd, "--dangerously-skip-permissions") {
		t.Fatalf("unexpected claude resume command: %q", cmd)
	}
	if len(warnings) != 0 {
		t.Fatalf("expected no warnings for wrapped claude with yolo, got %v", warnings)
	}

	// Continue last on OpenCode (which declares continueArgs in agentRegistry).
	cmdCont, _, _, _, err := buildOrchestratorAgentLaunch("opencode", nil, false, "", true, nil)
	if err != nil || !strings.Contains(cmdCont, "--continue") {
		t.Fatalf("opencode continue launch = (%q, %v)", cmdCont, err)
	}

	// Passing both resume_session and continue_last fails.
	if _, _, _, _, err := buildOrchestratorAgentLaunch("claude", nil, false, "sess-123", true, nil); err == nil {
		t.Fatal("expected error when both resume_session and continue_last are set")
	}

	// Yolo on pi emits a warning because pi defines no CLI permission flags,
	// and non-wrapped terminal launch also warns about MCP injection.
	_, _, _, piWarnings, err := buildOrchestratorAgentLaunch("pi", nil, true, "", false, nil)
	if err != nil {
		t.Fatalf("pi launch: %v", err)
	}
	joined := strings.Join(piWarnings, " | ")
	if !strings.Contains(joined, "no CLI auto-approve flag") || !strings.Contains(joined, "does not auto-inject") {
		t.Fatalf("expected yolo and auto-inject warnings for pi, got %v", piWarnings)
	}

	// Detached viewport defaults to 140x42 and clamps out-of-range sizes.
	if cols, rows := resolveOrchestratorViewportSize(0, 0); cols != 140 || rows != 42 {
		t.Fatalf("default viewport = %dx%d, want 140x42", cols, rows)
	}
	if cols, rows := resolveOrchestratorViewportSize(10, 500); cols != 40 || rows != 200 {
		t.Fatalf("clamped viewport = %dx%d, want 40x200", cols, rows)
	}
}

func TestOrchestratorCallerIdentityNormalizationAndBridgeID(t *testing.T) {
	t.Parallel()
	windows := []windowSnapshot{
		{ID: "@1", Index: 0, Name: "shell"},
		{ID: "@2", Index: 1, Name: "chat", NativeAcpBridgeID: "bridge-surviving"},
	}

	// Whitespace-padded session still counts as home session.
	termClient := newOrchestratorClient("/tmp/work.sock", "work", "@1", "tok")
	if !termClient.isHomeSession(" work ") {
		t.Fatal("expected padded home session to match defaultSession")
	}
	if termClient.resolveCallerWindowID(" work ", windows, "@1") != "@1" {
		t.Fatal("expected caller window ID to resolve for padded home session")
	}

	// Native ACP caller resolves by stable bridgeID even if numeric windowID changed.
	nativeClient := newOrchestratorClient("/tmp/work.sock", "work", "@99", "")
	nativeClient.bridgeID = "bridge-surviving"
	if got := nativeClient.resolveCallerWindowID("", windows, ""); got != "@2" {
		t.Fatalf("expected bridgeID caller resolution to return @2 (ignoring stale @99), got %q", got)
	}
	// If bridge is no longer in the window list, do not misattribute stale @99.
	nativeClient.bridgeID = "bridge-gone"
	if got := nativeClient.resolveCallerWindowID("", windows, ""); got != "" {
		t.Fatalf("expected missing bridgeID not to fall back to stale windowID, got %q", got)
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

	filtered := withoutWorkspaceIdentity([]string{
		"PATH=/bin",
		"MONKEYMUX_SESSION=stale",
		orchestratorWorkspaceEnvVar + "=parent",
		orchestratorSocketEnvVar + "=/tmp/parent.sock",
		orchestratorWindowIDEnvVar + "=@1",
		orchestratorWindowTokenEnvVar + "=secret",
		"CUSTOM=1",
	})
	if !slices.Equal(filtered, []string{"PATH=/bin", "CUSTOM=1"}) {
		t.Fatalf("withoutWorkspaceIdentity = %v", filtered)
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

func TestBuildOrchestratorAcpShellCommandForOSAndEnvValidation(t *testing.T) {
	t.Parallel()
	// Reject invalid env keys (shell injection protection).
	for _, badKey := range []string{"", "1BAD", "FOO;id", "FOO BAR", "A-B"} {
		if _, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS("linux", []string{"/bin/agent"}, map[string]string{badKey: "1"}); err == nil {
			t.Fatalf("expected error for invalid env key %q", badKey)
		}
	}

	posixCmd, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS(
		"linux",
		[]string{"/usr/bin/opencode", "acp", "--note", "it's ok"},
		map[string]string{"OPENCODE_PERMISSION": `{"*":"allow"}`, "MONKEYMUX_SESSION": "stale"},
	)
	if err != nil {
		t.Fatalf("posix command error: %v", err)
	}
	if strings.Contains(posixCmd, "MONKEYMUX_SESSION") || !strings.Contains(posixCmd, `OPENCODE_PERMISSION='{"*":"allow"}'`) ||
		!strings.Contains(posixCmd, `exec '/usr/bin/opencode' 'acp' '--note'`) {
		t.Fatalf("unexpected posix command: %q", posixCmd)
	}

	winCmd, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS(
		"windows",
		[]string{`C:\Program Files\Agent\agent.exe`, "--flag", "a&b | c'd"},
		map[string]string{"NO_BROWSER": "1", "monkeymux_session": "stale"},
	)
	if err != nil {
		t.Fatalf("windows command error: %v", err)
	}
	const prefix = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "
	if !strings.HasPrefix(winCmd, prefix) {
		t.Fatalf("windows command missing EncodedCommand prefix: %q", winCmd)
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(winCmd, prefix))
	if err != nil || len(raw)%2 != 0 {
		t.Fatalf("invalid UTF-16LE base64 payload: err=%v len=%d", err, len(raw))
	}
	units := make([]uint16, len(raw)/2)
	for i := range units {
		units[i] = uint16(raw[2*i]) | uint16(raw[2*i+1])<<8
	}
	decoded := string(utf16.Decode(units))
	if strings.Contains(decoded, "monkeymux_session") || !strings.Contains(decoded, "$env:NO_BROWSER='1';") ||
		!strings.Contains(decoded, `& 'C:\Program Files\Agent\agent.exe' '--flag' 'a&b | c''d';`) ||
		!strings.Contains(decoded, "$LASTEXITCODE") {
		t.Fatalf("unexpected decoded Windows PowerShell script: %q", decoded)
	}
}

func TestTaskInputAcrossWrites(t *testing.T) {
	for input, resumes := range map[string]bool{
		"\x1b[I":                    false,
		"\x1b[O":                    false,
		"\x1b[<64;1;1M":             false,
		"\x1b[<66;1;1M":             false,
		"\x1b[<67;11;22M":           false,
		"\x1b[M\142!!":              false,
		"\x1b[96;1;1M":              false,
		"\x1b[99;1;1M":              false,
		"\x1b[100;1;1M":             false,
		"\x1b[32;1;1M":              true,
		"\x1b[96;1;1Mx":             true,
		"\x1b[1;2A":                 true,
		"\x1b[M\140!!":              false,
		"\x1b[O\x1b[<65;1;1M\x1b[I": false,
		"\x1b[<0;1;1M":              true,
		"\x1b[M !!":                 true,
		"\x1b[<64;1;1Mhello":        true,
	} {
		for i := 0; i <= len(input); i++ {
			var task windowTask
			if got := task.inputResumes([]byte(input[:i]), false) || task.inputResumes([]byte(input[i:]), false); got != resumes {
				t.Fatalf("input %q split at %d resumed=%t, want %t", input, i, got, resumes)
			}
			if !resumes && task.inputPrefix != "" {
				t.Fatalf("left input buffered for %q", input)
			}
		}
	}
}
