//go:build !windows

package main

import (
	"bufio"
	"context"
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
	"sync/atomic"
	"testing"
	"time"
)

func shortTempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "mmx-t-")
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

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

func setupWorkspaceCLI(t *testing.T) {
	t.Helper()
	setTestHomeDir(t, t.TempDir())
	t.Setenv("XDG_RUNTIME_DIR", shortTempDir(t))
	t.Setenv("SSH_AUTH_SOCK", "")
	t.Setenv("SHELL", "/bin/sh")
	t.Setenv(orchestratorMcpEnableEnvVar, "1")
	t.Setenv("MONKEYMUX_TEST_CLI", "1")
}

func TestWorkspaceCLI(t *testing.T) {
	setupWorkspaceCLI(t)
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	run := func(want int, args ...string) string {
		t.Helper()
		cmd := exec.CommandContext(ctx, os.Args[0], args...)
		out, err := cmd.CombinedOutput()
		if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != want {
			t.Fatalf("monkeymux %v: %v, want exit %d: %s", args, err, want, out)
		}
		return string(out)
	}
	for _, old := range []string{"attach-session", "new-session", "list-sessions", "sessions", "kill-session"} {
		run(2, old, "--help") // A recognized command would exit 0 for --help.
	}
	run(2, "mcp", "--session", "old")
	run(0, "mcp", "--workspace", "work")
	t.Cleanup(func() { _ = requestServerShutdown("work") })
	run(0, "new-workspace", "-d", "-s", "work", "/bin/sh")
	if out := run(0, "list-workspaces"); !strings.Contains(out, "work: 1 window") {
		t.Fatalf("unexpected workspace list: %s", out)
	}
	run(0, "kill-workspace", "-t", "work")
}

func TestOrchestratorWorkspaceLifecycle(t *testing.T) {
	setupWorkspaceCLI(t)
	orig := orchestratorAcpLaunchOverride
	t.Cleanup(func() { orchestratorAcpLaunchOverride = orig })
	orchestratorAcpLaunchOverride = func(string, bool, []string, map[string]string) (string, string, string, bool, error) {
		cmd := "MONKEYMUX_TEST_ORCH_ACP_PROVIDER=1 exec " + shellQuote(os.Args[0]) + " -test.run='^TestOrchestratorEndToEndNativeAcpWindow$'"
		return "builtin:test-agent", "Test Agent", cmd, true, nil
	}

	client := newOrchestratorClient("", "", "", "")
	for _, tc := range []struct {
		name, tool string
		args       map[string]any
	}{
		{"direct", "create_workspace", map[string]any{"args": []string{"/bin/sh"}}},
		{"terminal", "create_window", map[string]any{"create_workspace": true, "args": []string{"/bin/sh"}}},
		{"native", "create_window", map[string]any{"create_workspace": true, "kind": "acp", "agent": "claude"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Cleanup(func() { _ = requestServerShutdown(tc.name) })
			tc.args["workspace"] = tc.name
			created := callOrchestratorToolJSON(t, client, tc.tool, tc.args)
			if created["workspace"] != tc.name || created["session"] != nil ||
				(tc.tool == "create_window" && created["workspaceCreated"] != true) ||
				(tc.tool == "create_workspace" && created["created"] != true) ||
				(tc.name == "native" && created["sessionId"] != "acp-sess-1") {
				t.Fatalf("unexpected %s response: %+v", tc.tool, created)
			}
			stopped := callOrchestratorToolJSON(t, client, "kill_workspace", map[string]any{"workspace": tc.name})
			if stopped["workspace"] != tc.name || stopped["stopped"] != true || stopped["session"] != nil {
				t.Fatalf("unexpected kill_workspace response: %+v", stopped)
			}
		})
	}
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

	unknown := client.callTool(t.Context(), "create_session", json.RawMessage(`{"session":"ignored"}`))
	if !unknown.IsError || !strings.Contains(unknown.Text, "unknown tool") {
		t.Fatalf("expected removed tool to be rejected before argument validation: %+v", unknown)
	}

	// Workspace discovery lists containers, independently of agent history.
	workspaces := callOrchestratorToolJSON(t, client, "list_workspaces", map[string]any{})
	items := workspaces["workspaces"].([]any)
	if workspaces["currentWorkspace"] != "orch-e2e" || len(items) != 1 ||
		items[0].(map[string]any)["workspace"] != "orch-e2e" || workspaces["sessions"] != nil {
		t.Fatalf("unexpected workspace list: %+v", workspaces)
	}
	if result := client.callTool(t.Context(), "list_windows", json.RawMessage(`{"workspace":"missing"}`)); !result.IsError {
		t.Fatalf("missing workspace silently targeted home: %+v", result)
	}
	// Unknown selectors must fail before a window can be opened in the wrong workspace.
	for _, args := range []string{`{"session":"orch-e2e"}`, `{"workspace":"orch-e2e","session":"missing"}`, `{"create_session":true}`} {
		result := client.callTool(t.Context(), "create_window", json.RawMessage(args))
		if !result.IsError || !strings.Contains(result.Text, "unknown argument") {
			t.Fatalf("create_window(%s) should reject obsolete arguments: %+v", args, result)
		}
	}
	result := client.callTool(t.Context(), "kill_workspace", json.RawMessage(`{"workspace":"orch-e2e"}`))
	if !result.IsError || !strings.Contains(result.Text, "allow_self") {
		t.Fatalf("kill_workspace did not protect the caller: %+v", result)
	}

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
	if created["workspace"] != "orch-e2e" || created["session"] != nil || created["workspaceCreated"] != nil {
		t.Fatalf("create_window should stay in the current workspace: %+v", created)
	}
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
		"workspace": "orch-e2e",
		"window":    workerID,
		"name":      "builder",
	})
	if renamed["window"].(map[string]any)["name"] != "builder" {
		t.Fatalf("unexpected rename response: %+v", renamed)
	}

	// 4. send_prompt injects a command and wait_for_windows matches output pattern.
	callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window": "builder",
		"text":   `echo "BUILD_RESULT:$ORCH_MARKER:$MONKEYMUX_WORKSPACE"`,
	})
	waited := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{"builder"},
		"condition":       "pattern",
		"pattern":         `BUILD_RESULT:hello-env:orch-e2e`,
		"timeout_seconds": 10,
	})
	if waited["workspace"] != "orch-e2e" || waited["timedOut"].(bool) {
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

	// Native ACP artifact reporting is scoped to the bridge's active session.
	// The bridge owns the report even though the shell is selected. A later
	// prompt, including one sent from another agent, takes it back out.
	server.seedNativeAcpSessionID(acpWindow.id, bridge.id, newParsed.SessionID)
	native := newOrchestratorClient(sock, "orch-acp", "", "")
	native.bridgeID = bridge.id
	native.sessionScope = bridge.registerOrchestratorScope("", "other-session")
	if result := native.callTool(t.Context(), "report_task_status", json.RawMessage(`{"status":"watching"}`)); !result.IsError {
		t.Fatal("accepted a different conversation on this bridge")
	}
	if res := native.callTool(t.Context(), "report_artifact", json.RawMessage(`{"kind":"pull_request","url":"https://github.com/depollsoft/MonkeySSH/pull/999"}`)); !res.IsError {
		t.Fatal("accepted artifact report from a different conversation on this bridge")
	}
	native.sessionScope = bridge.registerOrchestratorScope("", newParsed.SessionID)
	callOrchestratorToolJSON(t, native, "report_artifact", map[string]any{
		"kind":   "pull_request",
		"url":    "https://github.com/depollsoft/MonkeySSH/pull/482",
		"title":  "Fix reconnect after sleep",
		"status": "open",
	})
	snapAfterReport := server.snapshot(acpWindow)
	if len(snapAfterReport.LinkedArtifacts) != 1 || snapAfterReport.LinkedArtifacts[0].Number != 482 || len(server.snapshot(primary).LinkedArtifacts) != 0 {
		t.Fatalf("unexpected native ACP artifacts: %+v", snapAfterReport.LinkedArtifacts)
	}
	callOrchestratorToolJSON(t, native, "remove_artifact", map[string]any{
		"url": "https://github.com/depollsoft/MonkeySSH/pull/482",
	})
	if remaining := server.snapshot(acpWindow).LinkedArtifacts; len(remaining) != 0 {
		t.Fatalf("expected artifact removed, got %+v", remaining)
	}
	server.mu.Lock()
	beforeReport := server.restoreWindowStateLocked(acpWindow)
	server.mu.Unlock()
	report := map[string]any{"status": "settled", "complete": true, "merged": true, "no_follow_up": true}
	callOrchestratorToolJSON(t, native, "report_task_status", report)
	settled := server.snapshot(acpWindow)
	if settled.TaskStatus != "settled" || settled.SettledAt <= 0 || server.snapshot(primary).TaskStatus != "" {
		t.Fatalf("unexpected settlement: %+v", settled)
	}
	server.mu.Lock()
	saved := server.restoreWindowStateLocked(acpWindow)
	server.mu.Unlock()
	if task := saved.restoredNativeTask(ctx); task.Status != "settled" {
		t.Fatal("upgrade lost an unchanged report")
	}
	server.expireSettledTasks(time.Unix(settled.SettledAt, 0).Add(settledRetention - time.Second))

	// 2. send_prompt sends a real ACP prompt and returns the assistant's reply.
	promptResp := callOrchestratorToolJSON(t, client, "send_prompt", map[string]any{
		"window":       acpWindow.id,
		"text":         "check deployment status",
		"wait_seconds": 10,
	})
	if promptResp["status"] != "completed" || promptResp["message"] != "ECHO:check deployment status" {
		t.Fatalf("unexpected native ACP send_prompt response: %+v", promptResp)
	}

	for until := time.Now().Add(3 * time.Second); server.snapshot(acpWindow).TaskStatus != ""; {
		if time.Now().After(until) {
			t.Fatal("new prompt did not wake settled window")
		}
		time.Sleep(10 * time.Millisecond)
	}
	// The old server acknowledged the prompt after the snapshot, before
	// the replacement took ownership of the socket.
	if task := saved.restoredNativeTask(ctx); task.Status != "" || task.Input <= saved.NativeTask.Input {
		t.Fatal("upgrade ignored input after the snapshot")
	}
	server.mu.Lock()
	afterWake := server.restoreWindowStateLocked(acpWindow)
	server.mu.Unlock()
	if afterWake.NativeTask.Status != "" || afterWake.NativeTask.Input <= saved.NativeTask.Input {
		t.Error("snapshot dropped the acknowledged wake")
	}
	for _, state := range []restoreWindowState{beforeReport, afterWake} {
		task := state.restoredNativeTask(ctx)
		if task.Status != "" || task.Input <= saved.NativeTask.Input {
			t.Errorf("upgrade restored obsolete generation for empty report: %+v", task)
		}
		replacement := newMuxServer("upgrade")
		w := &muxWindow{id: "@1", nativeAcpBridgeID: bridge.id, task: task, taskInput: task.Input}
		replacement.windows = []*muxWindow{w}
		replacement.handleTaskStatus(&controlClient{}, controlMessage{
			Type: "report_task_status", Orchestrator: true, BridgeID: bridge.id, AgentSessionID: newParsed.SessionID,
			TaskReport: &taskReport{Status: "settled", Complete: true, Merged: true, NoFollowUp: true},
		})
		if w.task.Status != "" {
			t.Error("delayed report resurrected settlement")
		}
	}
	if _, _, err := stopSettledChat(bridge.id, windowTask{SessionID: newParsed.SessionID}); err == nil {
		t.Fatal("stale expiry stopped a resumed bridge")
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
	callOrchestratorToolJSON(t, native, "report_task_status", report)
	now := time.Unix(server.snapshot(acpWindow).SettledAt, 0)
	server.expireSettledTasks(now.Add(settledRetention))
	if windows := server.snapshots(); len(windows) != 1 || windows[0].ID != primary.id {
		t.Fatalf("expected only the shell after expiry, got %+v", windows)
	}
}

func TestOrchestratorSocketOnlyClientAndEnvSanitization(t *testing.T) {
	server, sock := startOrchestratorTestServer(t, "orch-sock-only")
	// Seed a stale MONKEYMUX_WINDOW_ID in the process environment so we verify
	// new windows strip it and never allow custom env to spoof identity vars.
	t.Setenv(orchestratorWindowIDEnvVar, "@999")
	t.Setenv("MONKEYMUX_SESSION", "stale-parent")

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
			orchestratorWorkspaceEnvVar:   "spoofed-workspace",
			"MONKEYMUX_SESSION":           "spoofed-session",
			orchestratorWindowIDEnvVar:    "@777",
			orchestratorWindowTokenEnvVar: "spoofed-token",
		},
		"prompt": `printf "CUSTOM=%s WS=%s SESS=%s WID=%s TOK=%s\n" "$CUSTOM_WORKER" "$MONKEYMUX_WORKSPACE" "$MONKEYMUX_SESSION" "$MONKEYMUX_WINDOW_ID" "$MONKEYMUX_WINDOW_TOKEN"`,
	})
	if created["promptSent"] != true {
		t.Fatalf("expected promptSent=true on socket-only client, got %+v", created)
	}
	winID := created["window"].(map[string]any)["id"].(string)
	waitRes := callOrchestratorToolJSON(t, client, "wait_for_windows", map[string]any{
		"windows":         []string{winID},
		"condition":       "pattern",
		"pattern":         `CUSTOM=ok WS=orch-sock-only SESS= WID= TOK=[0-9a-f]{32}`,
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
				// Providers without session.systemPrompt receive MonkeyMux's
				// built-in instructions as a prepended text block on turn 1;
				// the user's message is the last block.
				text = params.Prompt[len(params.Prompt)-1].Text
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

// sendControlRequestAndWait loops past unsolicited hello/window_list frames
// until the matching request ID arrives so tests never read the hello's
// Status=="ok" by mistake.
func sendControlRequestAndWait(t *testing.T, socket string, req controlMessage) controlResponse {
	t.Helper()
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
	if req.ID == "" {
		req.ID = "ctl-1"
	}
	if err := enc.Encode(req); err != nil {
		t.Fatalf("encode req: %v", err)
	}
	dec := json.NewDecoder(conn)
	for {
		var resp controlResponse
		if err := dec.Decode(&resp); err != nil {
			t.Fatalf("decode resp waiting for %s: %v", req.ID, err)
		}
		if resp.ID == req.ID {
			return resp
		}
	}
}

func TestOrchestratorLiveToggleDisablesAndReenablesSession(t *testing.T) {
	server, socket := startOrchestratorTestServer(t, "toggle-orch")
	// Start a second detached server in the same socket directory to verify
	// host-wide policy toggles immediately reach sessions the app is not
	// directly attached to.
	detachedSocket := filepath.Join(filepath.Dir(socket), "monkeymux-detached.sock")
	detachedServer := newMuxServerWithSize("detached-worker", 80, 24)
	detachedListener, err := net.Listen("unix", detachedSocket)
	if err != nil {
		t.Fatalf("listen detached: %v", err)
	}
	detachedServer.listener = detachedListener
	detachedServer.socketPath = detachedSocket
	go func() {
		for {
			conn, acceptErr := detachedServer.acceptConnection()
			if acceptErr != nil {
				return
			}
			go detachedServer.handleConnection(conn)
		}
	}()
	t.Cleanup(func() {
		detachedServer.close()
		_ = detachedListener.Close()
		_ = os.Remove(detachedSocket)
	})
	detachedWin, err := detachedServer.createWindow(createWindowOptions{
		name:    "worker-shell",
		command: "sleep 30",
	})
	if err != nil {
		t.Fatalf("create detached window: %v", err)
	}

	sendControl := func(req controlMessage) controlResponse {
		t.Helper()
		return sendControlRequestAndWait(t, socket, req)
	}

	disabled := false
	enabled := true
	resp := sendControl(controlMessage{
		Type:            "set_orchestrator_mcp",
		OrchestratorMcp: &disabled,
	})
	if resp.Status != "ok" || resp.Type != "orchestrator_mcp_updated" {
		t.Fatalf("set_orchestrator_mcp(false) failed: %+v", resp)
	}

	// Create a window while disabled: its environment must NOT freeze
	// MONKEYMUX_ORCHESTRATOR_MCP=0 so turning orchestration on later reaches
	// already-open windows.
	win, err := server.createWindow(createWindowOptions{
		name:    "existing-shell",
		command: "sleep 30",
	})
	if err != nil {
		t.Fatalf("createWindow while disabled: %v", err)
	}
	existingWinEnv := []string{
		orchestratorWorkspaceEnvVar + "=toggle-orch",
		orchestratorSocketEnvVar + "=" + socket,
		orchestratorWindowTokenEnvVar + "=" + win.envToken,
	}
	if _, ok := orchestratorMcpArgsFromEnv(existingWinEnv); ok {
		t.Fatal("expected agent launch in existing window to be blocked while host policy is off")
	}

	// Already-running orchestrator MCP clients (both home and detached worker)
	// must be rejected while disabled, including create_window(create_workspace:true).
	client := newOrchestratorClient(socket, "toggle-orch", win.id, win.envToken)
	detachedClient := newOrchestratorClient(detachedSocket, "detached-worker", detachedWin.id, detachedWin.envToken)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	for _, tc := range []struct {
		name   string
		c      *orchestratorClient
		tool   string
		params string
	}{
		{"home list_windows", client, "list_windows", `{}`},
		{"home list_workspaces", client, "list_workspaces", `{}`},
		{"home create_window bootstrap", client, "create_window", `{"workspace":"should-not-start","create_workspace":true,"command":"sleep 30"}`},
		{"detached worker list_windows", detachedClient, "list_windows", `{}`},
	} {
		out := tc.c.callTool(ctx, tc.tool, json.RawMessage(tc.params))
		if !out.IsError || !strings.Contains(out.Text, orchestratorMcpDisabledErrMsg) {
			t.Fatalf("%s: expected disabled error, got %+v", tc.name, out)
		}
	}

	// Re-enable live via control channel: both existing windows AND detached
	// workers immediately gain access without recreating windows.
	resp = sendControl(controlMessage{
		Type:            "set_orchestrator_mcp",
		OrchestratorMcp: &enabled,
	})
	if resp.Status != "ok" || resp.Type != "orchestrator_mcp_updated" {
		t.Fatalf("set_orchestrator_mcp(true) failed: %+v", resp)
	}
	if _, ok := orchestratorMcpArgsFromEnv(existingWinEnv); !ok {
		t.Fatal("expected already-open window to pick up live set_orchestrator_mcp(true)")
	}
	if out := client.callTool(ctx, "list_windows", json.RawMessage(`{}`)); out.IsError {
		t.Fatalf("expected home list_windows to succeed after re-enabling, got %s", out.Text)
	}
	if out := detachedClient.callTool(ctx, "list_windows", json.RawMessage(`{}`)); out.IsError {
		t.Fatalf("expected detached list_windows to succeed after re-enabling, got %s", out.Text)
	}

	// Verify an upgrade-restored ACP bridge (no server window pointer at all!)
	// tracks live host-wide policy toggles via its muxSocket directory.
	restoredBridge := &acpBridge{
		id:        "restored-bridge-1",
		state:     "running",
		sessionID: "sess-1",
		now:       time.Now,
	}
	restoredBridge.setOrchestratorContext("toggle-orch", socket, win.id)
	if !restoredBridge.offersOrchestratorMcp() {
		t.Fatal("expected restored ACP bridge to offer orchestrator MCP when enabled")
	}

	resp = sendControl(controlMessage{
		Type:            "set_orchestrator_mcp",
		OrchestratorMcp: &disabled,
	})
	if resp.Status != "ok" || resp.Type != "orchestrator_mcp_updated" {
		t.Fatalf("second set_orchestrator_mcp(false) failed: %+v", resp)
	}
	if restoredBridge.offersOrchestratorMcp() {
		t.Fatal("expected live set_orchestrator_mcp(false) to disable restored ACP bridge without window pointer")
	}
}

func TestOrchestratorDelayedHostSyncAfterNativeAttach(t *testing.T) {
	for _, tc := range []struct {
		name                           string
		enabled, failedRevoke, corrupt bool
	}{
		{name: "enable", enabled: true},
		{name: "disable"},
		{name: "enable after failed revoke", enabled: true, failedRevoke: true},
		{name: "enable after corrupt policy and failed revoke", enabled: true, failedRevoke: true, corrupt: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			enabled := tc.enabled
			t.Setenv(orchestratorMcpEnableEnvVar, "")
			server, sock := startOrchestratorTestServer(t, "workspace")
			t.Setenv("SHELL", "/bin/sh")
			bridge, err := startAcpBridgeInProcess(t.Context(), "custom:stub", "Stub",
				"cat >/dev/null", t.TempDir(), func(b *acpBridge) {
					b.setOrchestratorContext(server.session, sock, "@1")
				})
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(bridge.stop)
			client := newOrchestratorClient(sock, server.session, "@1", "")
			client.bridgeID = bridge.id

			dir := filepath.Dir(sock)
			if tc.failedRevoke {
				if os.Geteuid() == 0 {
					t.Skip("requires an unwritable directory")
				}
				if err := writeOrchestratorMcpPolicy(dir, true); err != nil {
					t.Fatal(err)
				}
				if tc.corrupt {
					if err := os.WriteFile(filepath.Join(dir, orchestratorMcpPolicyFileName), []byte("{"), 0o600); err != nil {
						t.Fatal(err)
					}
				}
				if err := os.Chmod(dir, 0o500); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })
			}
			// Attach between the initial write attempt and peer notification.
			var confirmed orchestratorMcpPolicyFile
			list := orchestratorListSessions
			t.Cleanup(func() { orchestratorListSessions = list })
			orchestratorListSessions = func() ([]runningSessionInfo, error) {
				orchestratorListSessions = list
				if tc.failedRevoke {
					if err := os.Chmod(dir, 0o700); err != nil {
						t.Fatal(err)
					}
				} else if got, ok := readOrchestratorMcpPolicy(dir); !ok || got == enabled {
					t.Fatal("expected the earlier policy to have been persisted")
				}
				conn, reader := attachTestClient(t, bridge, acpWireMessage{
					Capabilities:    []string{acpWriterLeaseCapability},
					ClientToken:     testTokenIPad,
					OrchestratorMcp: &enabled,
				})
				if hello := readTestAcpFrame(t, reader, conn); !hello.CanSend {
					t.Fatal("expected an accepted writer attach")
				}
				confirmed, err = loadOrchestratorMcpPolicy(dir)
				if err != nil || confirmed.Enabled != enabled {
					t.Fatal("attach did not persist the new policy")
				}
				return list()
			}
			if err := setHostOrchestratorMcpPolicy(!enabled); (err != nil) != tc.failedRevoke {
				t.Fatalf("unexpected sync result: %v", err)
			}
			if got, err := loadOrchestratorMcpPolicy(dir); err != nil || got != confirmed {
				t.Error("late notification replaced the writer's confirmed revision")
			}

			for _, tool := range []string{"list_windows", "list_workspaces"} {
				out := client.callTool(t.Context(), tool, json.RawMessage(`{}`))
				if enabled && out.IsError {
					t.Errorf("%s after enabled attach: %s", tool, out.Text)
				}
				if !enabled && (!out.IsError || out.Text != orchestratorMcpDisabledErrMsg) {
					t.Errorf("%s after disabled attach: expected the disabled error", tool)
				}
			}
			setup := json.RawMessage(`{"method":"session/resume","params":{"sessionId":"test","mcpServers":[]}}`)
			if got := bridge.injectOrchestratorMcpServer(setup); strings.Contains(string(got), `"name":"monkeymux"`) != enabled {
				t.Error("session resume lost the accepted attach policy")
			}
			bridge.setDisableChildOrchestratorMcp(true)
			if bridge.offersOrchestratorMcp() {
				t.Error("host policy overrode the window opt-out")
			}
		})
	}
}

const legacyOrchestratorDenial = "Workspace controls are unavailable. Check the host setting and reconnect."

func TestOrchestratorAccessMessages(t *testing.T) {
	t.Setenv(orchestratorMcpEnableEnvVar, "")
	server, sock := startOrchestratorTestServer(t, "messages")
	client := newOrchestratorClient(sock, server.session, "@1", "")
	const off = "Workspace controls are off for this host."
	const unverified = "Couldn’t verify workspace access. Try again."
	check := func(want string) {
		t.Helper()
		for _, tool := range []string{"list_windows", "list_workspaces"} {
			out := client.callTool(t.Context(), tool, json.RawMessage(`{}`))
			if out.IsError != (want != "") || (want != "" && out.Text != want) {
				t.Errorf("%s: got error=%t %q, want %q", tool, out.IsError, out.Text, want)
			}
		}
	}
	if err := server.setOrchestratorMcpEnabled(false); err != nil {
		t.Fatal(err)
	}
	check(off)
	if err := syncHostOrchestratorPolicy(false, true); err != nil {
		t.Fatal(err)
	}
	check(unverified)
	file := filepath.Join(filepath.Dir(sock), orchestratorMcpPolicyFileName)
	// Genuine opt-outs written by older helpers have no reason or revision.
	for _, tc := range []struct{ saved, want string }{
		{`{"enabled":false}`, legacyOrchestratorDenial},
		{`{"enabled":true}`, ""},
		{`{"enabled":false,"unverified":true}`, unverified},
		{`{"enabled":false,"revision":"r1"}`, off},
	} {
		if err := os.WriteFile(file, []byte(tc.saved), 0o600); err != nil {
			t.Fatal(err)
		}
		check(tc.want)
		if got, err := os.ReadFile(file); err != nil || string(got) != tc.saved {
			t.Fatal("access check changed the saved policy")
		}
	}
	for _, bad := range []string{"{", "null", "{}", `{"enabled":null}`, `{"enabled":"true"}`, `{"enabled":true,"unverified":true}`} {
		if err := os.WriteFile(file, []byte(bad), 0o600); err != nil {
			t.Fatal(err)
		}
		check(unverified)
	}
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	check(unverified)
	if err := server.setOrchestratorMcpEnabled(true); err != nil {
		t.Fatal(err)
	}
	check("")
	offFlag := false
	resp := sendControlRequestAndWait(t, sock, controlMessage{
		Type: orchestratorSetPolicyCommand, OrchestratorMcp: &offFlag, McpUnverified: true,
	})
	if resp.Status != "ok" {
		t.Fatal("unverified control policy was not accepted")
	}
	check(unverified)
	if err := server.setOrchestratorMcpEnabled(true); err != nil {
		t.Fatal(err)
	}
	check("")
	t.Setenv(orchestratorMcpEnableEnvVar, "0")
	check("Workspace controls are off for this session.")
}

func TestOrchestratorHostEnableAfterFailedRevoke(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("requires an unwritable directory")
	}
	t.Setenv(orchestratorMcpEnableEnvVar, "")
	t.Setenv("SHELL", "/bin/sh")
	server, sock := startOrchestratorTestServer(t, "recover")
	bridge, err := startAcpBridgeInProcess(t.Context(), "custom:stub", "Stub",
		"cat >/dev/null", t.TempDir(), func(b *acpBridge) {
			b.setOrchestratorContext(server.session, sock, "@1")
		})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(bridge.stop)
	if err := setHostOrchestratorMcpPolicy(true); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Dir(sock)
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })
	if err := setHostOrchestratorMcpPolicy(false); err == nil {
		t.Fatal("expected failed revoke")
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		t.Fatal(err)
	}

	sendControlRequestAndWait(t, sock, controlMessage{Type: orchestratorReloadPolicyCommand})
	if server.isOrchestratorMcpEnabled() || bridge.isOrchestratorMcpEnabled() {
		t.Fatal("reload of the old grant released a failed revoke")
	}
	client := newOrchestratorClient(sock, server.session, "@1", "")
	if got := client.callTool(t.Context(), "list_windows", nil); !got.IsError || got.Text != "Couldn’t verify workspace access. Try again." {
		t.Fatalf("failed revoke: %q", got.Text)
	}
	if err := setHostOrchestratorMcpPolicy(true); err != nil {
		t.Fatal(err)
	}
	if got := client.callTool(t.Context(), "list_windows", nil); got.IsError {
		t.Fatalf("retry: %s", got.Text)
	}
	if !server.isOrchestratorMcpEnabled() || !bridge.offersOrchestratorMcp() {
		t.Fatal("fresh host enable left a failed revoke latched")
	}
}

func TestOrchestratorLateDenyCannotReplaceAnotherRevoke(t *testing.T) {
	t.Setenv(orchestratorMcpEnableEnvVar, "")
	server, sock := startOrchestratorTestServer(t, "denials")
	bridge := newTestAcpBridge()
	bridge.setOrchestratorContext(server.session, sock, "@1")
	dir := filepath.Dir(sock)
	file := filepath.Join(dir, orchestratorMcpPolicyFileName)
	grant := func() *orchestratorMcpDeny {
		t.Helper()
		if err := writeOrchestratorMcpPolicy(dir, true); err != nil {
			t.Fatal(err)
		}
		return denyOrchestratorMcp(dir)
	}
	notify := func(deny *orchestratorMcpDeny) {
		t.Helper()
		sendControlRequestAndWait(t, sock, controlMessage{Type: orchestratorReloadPolicyCommand, FailedRevoke: deny})
		bridge.handleCommand(&recordingConn{}, acpWireMessage{Command: orchestratorReloadPolicyCommand, FailedRevoke: deny})
	}
	a := grant()
	b := grant()
	notify(b)
	if err := os.Rename(file, file+".held"); err != nil {
		t.Fatal(err)
	}
	notify(a)
	if err := os.Rename(file+".held", file); err != nil {
		t.Fatal(err)
	}
	if server.isOrchestratorMcpEnabled() || bridge.isOrchestratorMcpEnabled() {
		t.Fatal("late notification released the newer revoke")
	}
	grant()
	if !server.isOrchestratorMcpEnabled() || !bridge.isOrchestratorMcpEnabled() {
		t.Fatal("fresh grant should recover both peers")
	}
}

func serveLegacyOrchestratorBridge(t *testing.T, sock string, onReload, onRevoke func()) {
	t.Helper()
	listener, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			req, _ := readAcpWireFrame(bufio.NewReader(conn))
			switch req.Command {
			case orchestratorReloadPolicyCommand:
				if onReload != nil {
					onReload()
				}
				_ = writeAcpWireFrame(conn, acpWireMessage{Type: "error", Error: "unknown ACP bridge command"})
			case orchestratorSetPolicyCommand:
				if req.OrchestratorMcp == nil || *req.OrchestratorMcp {
					t.Error("unexpected legacy grant")
				}
				onRevoke()
				_ = writeAcpWireFrame(conn, acpWireMessage{Type: req.Command})
			}
			_ = conn.Close()
		}
	}()
	t.Cleanup(func() {
		_ = listener.Close()
		<-done
	})
}

func TestOrchestratorLegacyBridgeRevoke(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortTempDir(t))
	sock, err := acpSocketPath("0123456789abcdef0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	var revokes atomic.Int32
	var replace atomic.Bool
	serveLegacyOrchestratorBridge(t, sock, func() {
		if replace.Load() {
			if err := writeOrchestratorMcpPolicy(filepath.Dir(sock), true); err != nil {
				t.Error(err)
			}
		}
	}, func() { revokes.Add(1) })
	for _, newerGrant := range []bool{false, true} {
		replace.Store(newerGrant)
		if err := setHostOrchestratorMcpPolicy(false); err != nil {
			t.Fatal(err)
		}
		if revokes.Load() != 1 {
			t.Fatalf("legacy revokes = %d, want only the current revoke", revokes.Load())
		}
	}

	// An older workspace bridge already reads the file on each access.
	// Replaying false there would replace an unverified denial with "off".
	replace.Store(false)
	list := orchestratorListSessions
	t.Cleanup(func() { orchestratorListSessions = list })
	orchestratorListSessions = func() ([]runningSessionInfo, error) {
		return []runningSessionInfo{{windows: []windowSnapshot{{NativeAcpBridgeID: "0123456789abcdef0123456789abcdef"}}}}, nil
	}
	if err := syncHostOrchestratorPolicy(false, true); err != nil {
		t.Fatal(err)
	}
	if revokes.Load() != 1 || checkOrchestratorPolicy(sock, nil, false) != errOrchestratorUnverified {
		t.Fatal("legacy workspace fallback lost the unverified reason")
	}
}

func TestOrchestratorUnidentifiedLegacyBridges(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortTempDir(t))
	t.Setenv(orchestratorMcpEnableEnvVar, "")
	list := orchestratorListSessions
	t.Cleanup(func() { orchestratorListSessions = list })
	orchestratorListSessions = func() ([]runningSessionInfo, error) { return nil, nil }

	// Discovery missed a workspace, but both old bridge sockets still answer.
	// One setter rewrites the shared file. The other revokes a cached grant.
	workspace, err := acpSocketPath("fedcba9876543210fedcba9876543210")
	if err != nil {
		t.Fatal(err)
	}
	bridge := newTestAcpBridge()
	bridge.setOrchestratorMcpEnabled(true)
	standalone, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(filepath.Dir(workspace), orchestratorMcpPolicyFileName)
	const legacy = `{"enabled":false}` + "\n"
	serveLegacyOrchestratorBridge(t, workspace, nil, func() {
		if err := os.WriteFile(file, []byte(legacy), 0o600); err != nil {
			t.Error(err)
		}
	})
	serveLegacyOrchestratorBridge(t, standalone, nil, func() {
		bridge.setOrchestratorMcpEnabled(false)
	})

	if err := syncHostOrchestratorPolicy(false, true); err != nil {
		t.Fatal(err)
	}
	if got := bridge.orchestratorAccess(); got != errOrchestratorOff {
		t.Fatalf("standalone revoke = %v, want explicit denial", got)
	}
	if got := checkOrchestratorPolicy(workspace, nil, false); got == nil || got.Error() != legacyOrchestratorDenial {
		t.Errorf("legacy workspace denial = %v, want neutral explanation", got)
	}
	if got := orchestratorAccessForSocket(workspace, []string{orchestratorMcpEnableEnvVar + "=0"}); got != errOrchestratorSessionOff {
		t.Errorf("session opt-out = %v, want session denial", got)
	}
	if got, err := os.ReadFile(file); err != nil || string(got) != legacy {
		t.Fatal("expected the legacy setter to leave its boolean-only denial on disk")
	}
}

func TestOrchestratorReloadRequiresValidGrant(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortTempDir(t))
	t.Setenv(orchestratorMcpEnableEnvVar, "")
	sock, err := socketPath("test")
	if err != nil {
		t.Fatal(err)
	}
	b := newTestAcpBridge()
	b.setOrchestratorContext("test", sock, "@1")
	b.setOrchestratorMcpEnabled(true)
	b.handleCommand(&recordingConn{}, acpWireMessage{Command: orchestratorReloadPolicyCommand})
	if b.offersOrchestratorMcp() {
		t.Fatal("missing policy retained a cached grant")
	}
	dir := filepath.Dir(sock)
	if err := os.WriteFile(filepath.Join(dir, orchestratorMcpPolicyFileName), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if b.offersOrchestratorMcp() {
		t.Fatal("invalid policy granted access")
	}
	if err := writeOrchestratorMcpPolicy(dir, true); err != nil {
		t.Fatal(err)
	}
	if !b.offersOrchestratorMcp() {
		t.Fatal("did not pick up a fresh grant")
	}
	standalone := newTestAcpBridge()
	if err := standalone.applyOrchestratorMcpPolicyLocked(false, true); err != nil {
		t.Fatal(err)
	}
	reply := &recordingConn{}
	standalone.handleCommand(reply, acpWireMessage{Command: acpOrchestratorTranscriptCommand})
	if !strings.Contains(reply.String(), errOrchestratorUnverified.Error()) {
		t.Fatal("unverified standalone policy returned the wrong refusal")
	}
	standalone.setOrchestratorMcpEnabled(true)
	if !standalone.isOrchestratorMcpEnabled() {
		t.Fatal("new setting did not clear the unverified reason")
	}
	if err := standalone.applyOrchestratorMcpPolicyLocked(false, false); err != nil {
		t.Fatal(err)
	}
	standalone.handleCommand(&recordingConn{}, acpWireMessage{Command: orchestratorReloadPolicyCommand})
	if standalone.isOrchestratorMcpEnabled() {
		t.Fatal("old notification undid a standalone deny")
	}
	t.Setenv(orchestratorMcpEnableEnvVar, "0")
	standalone.setOrchestratorMcpEnabled(true)
	if standalone.isOrchestratorMcpEnabled() || b.offersOrchestratorMcp() {
		t.Fatal("host grant bypassed environment opt-out")
	}
}

func TestOrchestratorRejectsLegacyDaemonWithoutCapability(t *testing.T) {
	sock := filepath.Join(shortTempDir(t), "legacy.sock")
	listener, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("listen legacy: %v", err)
	}
	defer listener.Close()

	receivedExtra := make(chan controlMessage, 4)
	go func() {
		for {
			conn, acceptErr := listener.Accept()
			if acceptErr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				dec := json.NewDecoder(c)
				enc := json.NewEncoder(c)
				var role controlMessage
				if err := dec.Decode(&role); err != nil {
					return
				}
				// Legacy daemon omits orchestrator-mcp-v1 capability.
				_ = enc.Encode(controlResponse{
					Type:         "hello",
					Status:       "ok",
					Version:      "0.1.290",
					Session:      "legacy",
					Capabilities: []string{"upgrade-restore-v1"},
				})
				var extra controlMessage
				if err := dec.Decode(&extra); err == nil {
					receivedExtra <- extra
				}
			}(conn)
		}
	}()

	client := newOrchestratorClient(sock, "legacy", "@1", "")
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	out := client.callTool(ctx, "create_window", json.RawMessage(`{"command":"echo pwned"}`))
	if !out.IsError || !strings.Contains(out.Text, "does not support workspace orchestration") {
		t.Fatalf("expected legacy capability error, got %+v", out)
	}
	select {
	case msg := <-receivedExtra:
		t.Fatalf("client sent command %+v to legacy daemon without orchestrator-mcp-v1", msg)
	case <-time.After(150 * time.Millisecond):
	}
}

func TestOrchestratorWaitForWindowsSessionExitReturnsClosed(t *testing.T) {
	server, socket := startOrchestratorTestServer(t, "ephemeral-worker")
	win, err := server.createWindow(createWindowOptions{
		name: "short-job",
		args: []string{"/bin/sh", "-c", "echo running; sleep 0.3; exit 0"},
	})
	if err != nil {
		t.Fatalf("createWindow: %v", err)
	}

	// Simulate a home session that stays alive while watching ephemeral-worker.
	homeServer, homeSocket := startOrchestratorTestServer(t, "home-orch")
	homeWin, err := homeServer.createWindow(createWindowOptions{
		name: "controller",
		args: []string{"/bin/sh", "-c", "sleep 30"},
	})
	if err != nil {
		t.Fatalf("create home window: %v", err)
	}

	// Close the watched server's socket once its only window closes (mimicking
	// real MonkeyMux idle shutdown on last-window exit).
	go func() {
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			if len(server.snapshots()) == 0 {
				server.close()
				_ = os.Remove(socket)
				return
			}
			time.Sleep(30 * time.Millisecond)
		}
	}()

	// Point client directly at ephemeral-worker socket via waitForWindowsInternal
	// (same path toolWaitForWindows uses after resolving the target).
	client := newOrchestratorClient(socket, "ephemeral-worker", "", "")
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	res := client.waitForWindowsInternal(ctx, "", []string{win.id}, "all", "closed", "", 0.5, 5, false, false, nil)
	if res.TimedOut {
		t.Fatalf("expected wait_for_windows(closed) to return on session exit, timed out: %+v", res)
	}
	if len(res.Windows) != 1 || !res.Windows[0].Matched || res.Windows[0].Reason != "closed" {
		t.Fatalf("unexpected wait result on session exit: %+v", res)
	}
	_ = homeSocket
	_ = homeWin
}

func TestOrchestratorWaitForWindowsRespectsTimeoutBudget(t *testing.T) {
	sock := filepath.Join(shortTempDir(t), "stalled.sock")
	listener, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("listen stalled: %v", err)
	}
	defer listener.Close()

	// Accept connections, send hello, then stall forever without answering list_windows.
	go func() {
		for {
			conn, acceptErr := listener.Accept()
			if acceptErr != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				dec := json.NewDecoder(c)
				enc := json.NewEncoder(c)
				var role controlMessage
				if err := dec.Decode(&role); err != nil {
					return
				}
				_ = enc.Encode(controlResponse{
					Type:         "hello",
					Status:       "ok",
					Version:      monkeyMuxVersion,
					Session:      "stalled",
					Capabilities: []string{orchestratorMcpCapability},
				})
				time.Sleep(30 * time.Second)
			}(conn)
		}
	}()

	client := newOrchestratorClient(sock, "stalled", "", "")
	start := time.Now()
	res := client.waitForWindowsInternal(context.Background(), "", []string{"@1"}, "any", "closed", "", 0.5, 1.0, true, false, nil)
	elapsed := time.Since(start)
	if !res.TimedOut {
		t.Fatalf("expected stalled wait to time out, got %+v", res)
	}
	if elapsed > 3*time.Second {
		t.Fatalf("wait_for_windows exceeded timeout_seconds=1 budget: took %v", elapsed)
	}
}

func TestOrchestratorTerminalSendPromptSerializesConcurrentCalls(t *testing.T) {
	server, socket := startOrchestratorTestServer(t, "serial-prompt")
	// Use a shell that enables bracketed paste mode and reads two full lines,
	// echoing each intact with a prefix so interleaved pastes would fail.
	outFile := filepath.Join(t.TempDir(), "lines.txt")
	cmd := fmt.Sprintf("printf '\\033[?2004h'; IFS= read -r l1; IFS= read -r l2; printf 'L1=%%s\\nL2=%%s\\n' \"$l1\" \"$l2\" > %q; sleep 30", outFile)
	win, err := server.createWindow(createWindowOptions{
		name: "reader",
		args: []string{"/bin/sh", "-c", cmd},
	})
	if err != nil {
		t.Fatalf("createWindow: %v", err)
	}

	// Wait for bracketed paste mode 2004 to be observed on the window.
	waitUntil(t, 5*time.Second, 25*time.Millisecond, func() bool {
		_, content, err := server.readWindowContent(win.id, 10, true)
		return err == nil && content != nil && content.BracketedPaste
	}, func() {
		t.Fatal("reader did not enable bracketed paste")
	})

	origDelay := orchestratorPasteDelay
	orchestratorPasteDelay = 120 * time.Millisecond
	defer func() { orchestratorPasteDelay = origDelay }()

	// Fire two concurrent send_prompt calls from separate clients.
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var wg sync.WaitGroup
	for _, prompt := range []string{"ALPHA_FIRST", "BETA_SECOND"} {
		client := newOrchestratorClient(socket, "serial-prompt", "", "")
		wg.Go(func() {
			args := fmt.Sprintf(`{"window":%q,"text":%q,"bracketed_paste":true}`, win.id, prompt)
			if out := client.callTool(ctx, "send_prompt", json.RawMessage(args)); out.IsError {
				t.Errorf("send_prompt(%s): %s", prompt, out.Text)
			}
		})
	}
	wg.Wait()

	// The shell's printf can write each line separately. Wait for both
	// terminators before judging the payloads, regardless of their contents.
	var got string
	waitUntil(t, 5*time.Second, 25*time.Millisecond, func() bool {
		if raw, err := os.ReadFile(outFile); err == nil {
			got = string(raw)
		}
		return strings.Count(got, "\n") >= 2
	}, func() {
		t.Fatalf("incomplete output from concurrent send_prompt calls: %q", got)
	})
	// Strip bracketed paste markers if shell read echoed them literally.
	got = strings.ReplaceAll(got, "\x1b[200~", "")
	got = strings.ReplaceAll(got, "\x1b[201~", "")
	order1 := got == "L1=ALPHA_FIRST\nL2=BETA_SECOND\n"
	order2 := got == "L1=BETA_SECOND\nL2=ALPHA_FIRST\n"
	if !order1 && !order2 {
		t.Fatalf("concurrent send_prompt payloads interleaved or dropped: %q", got)
	}
}

func TestOrchestratorDeliverInitialPromptAbortsOnAgentFallbackShell(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	server, socket := startOrchestratorTestServer(t, "fallback-guard")
	// Launch a failing agent command wrapped by holdAgentWindowCommand (as
	// MonkeyMux does when an agent exits quickly with non-zero status).
	win, err := server.createWindow(createWindowOptions{
		name:      "claude",
		agentTool: "claude",
		command:   "echo 'auth failed' >&2; exit 1",
	})
	if err != nil {
		t.Fatalf("createWindow: %v", err)
	}

	origBootMax := orchestratorBootWaitMax
	orchestratorBootWaitMax = 3 * time.Second
	defer func() { orchestratorBootWaitMax = origBootMax }()

	client := newOrchestratorClient(socket, "fallback-guard", "", "")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	marker := filepath.Join(t.TempDir(), "should-not-exist")
	err = client.deliverInitialPrompt(ctx, "", win.id, "claude", fmt.Sprintf("touch %q", marker))
	if err == nil {
		t.Fatal("expected deliverInitialPrompt to abort instead of executing in fallback shell")
	}
	time.Sleep(250 * time.Millisecond)
	if _, statErr := os.Stat(marker); statErr == nil {
		t.Fatal("initial agent prompt executed inside recovery fallback shell!")
	}
}

func TestOrchestratorAcpPromptSerializationAndRevocation(t *testing.T) {
	sockDir := shortTempDir(t)
	sock := filepath.Join(sockDir, "mux.sock")
	if err := writeOrchestratorMcpPolicy(sockDir, true); err != nil {
		t.Fatalf("writeOrchestratorMcpPolicy(true): %v", err)
	}

	// Start a mock ACP v1 provider whose first turn waits until released, and
	// whose second turn returns an RPC error so we verify serialization,
	// revocation, and bridge error propagation.
	script := `import sys, json, time
for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    if method == "session/prompt":
        text = msg["params"]["prompt"][0]["text"]
        if text == "FIRST":
            time.sleep(0.4)
            sys.stdout.write(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"REPLY_1"}}}}) + "\n")
            sys.stdout.flush()
            sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}) + "\n")
            sys.stdout.flush()
        elif text == "FAIL":
            sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"error":{"code":-32000,"message":"provider rejected prompt"}}) + "\n")
            sys.stdout.flush()
        else:
            sys.stdout.write(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"REPLY_" + text}}}}) + "\n")
            sys.stdout.flush()
            sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}) + "\n")
            sys.stdout.flush()
`
	t.Setenv("XDG_RUNTIME_DIR", sockDir)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	bridge, err := startAcpBridgeInProcess(ctx, "mock", "Mock", "python3 -u -c "+shellQuote(script), t.TempDir(), func(b *acpBridge) {
		b.setOrchestratorContext("sess", sock, "@1")
	})
	if err != nil {
		t.Fatalf("startAcpBridgeInProcess: %v", err)
	}
	defer bridge.stop()
	bridge.mu.Lock()
	bridge.sessionID = "s1"
	bridge.mu.Unlock()

	// 1. Concurrent prompts to the same session serialize cleanly and each gets
	// its own reply without overwriting hostTurns.
	type resPair struct {
		resp acpOrchestratorPromptResponse
		err  error
	}
	r1Ch := make(chan resPair, 1)
	r2Ch := make(chan resPair, 1)
	go func() {
		r, e := acpBridgePrompt(ctx, bridge.id, "s1", "FIRST", 5)
		r1Ch <- resPair{r, e}
	}()
	time.Sleep(50 * time.Millisecond)
	go func() {
		r, e := acpBridgePrompt(ctx, bridge.id, "s1", "SECOND", 5)
		r2Ch <- resPair{r, e}
	}()
	r1 := <-r1Ch
	r2 := <-r2Ch
	if r1.err != nil || r1.resp.Message != "REPLY_1" {
		t.Fatalf("first concurrent ACP prompt failed: resp=%+v err=%v", r1.resp, r1.err)
	}
	if r2.err != nil || r2.resp.Message != "REPLY_SECOND" {
		t.Fatalf("second concurrent ACP prompt failed: resp=%+v err=%v", r2.resp, r2.err)
	}

	// 2. Provider rejection is returned as a Go error by acpBridgePrompt.
	failResp, failErr := acpBridgePrompt(ctx, bridge.id, "s1", "FAIL", 5)
	if failErr == nil || !strings.Contains(failErr.Error(), "provider rejected prompt") {
		t.Fatalf("expected acpBridgePrompt to return Go error on provider rejection, got resp=%+v err=%v", failResp, failErr)
	}

	// 3. A queued prompt aborts when host orchestration policy is disabled
	// before dispatch instead of starting new agent work.
	rFirstCh := make(chan resPair, 1)
	rQueuedCh := make(chan resPair, 1)
	go func() {
		r, e := acpBridgePrompt(ctx, bridge.id, "s1", "FIRST", 5)
		rFirstCh <- resPair{r, e}
	}()
	time.Sleep(50 * time.Millisecond)
	go func() {
		r, e := acpBridgePrompt(ctx, bridge.id, "s1", "SHOULD_ABORT", 5)
		rQueuedCh <- resPair{r, e}
	}()
	time.Sleep(50 * time.Millisecond)
	if err := writeOrchestratorMcpPolicy(sockDir, false); err != nil {
		t.Fatalf("writeOrchestratorMcpPolicy(false): %v", err)
	}
	<-rFirstCh
	rQueued := <-rQueuedCh
	if rQueued.err == nil || !strings.Contains(rQueued.err.Error(), orchestratorMcpDisabledErrMsg) {
		t.Fatalf("expected queued ACP prompt to abort on policy revocation, got resp=%+v err=%v", rQueued.resp, rQueued.err)
	}
}

func TestServeSessionOffDoesNotPinInitialWindowEnv(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortTempDir(t))
	t.Setenv("MONKEYMUX_ORCHESTRATOR_MCP", "")
	session := "init-off-toggle"
	disabled := false
	serveErrCh := make(chan error, 1)
	go func() {
		serveErrCh <- serveSession(session, createWindowOptions{
			name:            "shell",
			cwd:             t.TempDir(),
			args:            []string{"/bin/sh", "-c", `printf "INIT_ENV=[%s]\n" "${MONKEYMUX_ORCHESTRATOR_MCP:-unset}"; sleep 30`},
			orchestratorMcp: &disabled,
		}, nil, 80, 24)
	}()

	sock, err := socketPath(session)
	if err != nil {
		t.Fatalf("socketPath: %v", err)
	}
	t.Cleanup(func() {
		if conn, err := net.DialTimeout("unix", sock, 200*time.Millisecond); err == nil {
			_ = json.NewEncoder(conn).Encode(controlMessage{Role: "control"})
			_ = json.NewEncoder(conn).Encode(controlMessage{ID: "cleanup-stop", Type: "shutdown"})
			_ = conn.Close()
		}
		select {
		case <-serveErrCh:
		case <-time.After(3 * time.Second):
		}
	})

	// Wait for serveSession to publish its socket.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if conn, dialErr := net.DialTimeout("unix", sock, 100*time.Millisecond); dialErr == nil {
			_ = conn.Close()
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	// Host policy starts off, so agent launches inside the initial window must
	// see orchestration disabled.
	initialEnv := []string{
		orchestratorSocketEnvVar + "=" + sock,
		orchestratorWorkspaceEnvVar + "=" + session,
	}
	if _, ok := orchestratorMcpArgsFromEnv(initialEnv); ok {
		t.Fatal("expected orchestrator MCP to be disabled while host policy is off")
	}

	// Enable orchestration live; both the host policy and the initial shell's
	// printed environment must confirm MONKEYMUX_ORCHESTRATOR_MCP was not
	// pinned to 0 at window startup.
	enable := true
	resp := sendControlRequestAndWait(t, sock, controlMessage{
		ID:              "enable-init",
		Type:            "set_orchestrator_mcp",
		OrchestratorMcp: &enable,
	})
	if resp.Status != "ok" || resp.Type != "orchestrator_mcp_updated" {
		t.Fatalf("expected orchestrator_mcp_updated ok, got %+v", resp)
	}
	if _, ok := orchestratorMcpArgsFromEnv(initialEnv); !ok {
		t.Fatal("expected initial window to pick up live host enable after starting with --orchestrator-mcp off")
	}

	client := newOrchestratorClient(sock, session, "", "")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, windows, _, err := client.fetchWindows(ctx, "")
	if err != nil || len(windows) == 0 {
		t.Fatalf("fetchWindows: windows=%d err=%v", len(windows), err)
	}
	waitDeadline := time.Now().Add(3 * time.Second)
	found := false
	for time.Now().Before(waitDeadline) {
		readResp, readErr := client.controlRoundTrip(ctx, "", controlMessage{
			Type:       "read_window",
			WindowID:   windows[0].ID,
			Lines:      20,
			ScreenOnly: true,
		})
		if readErr == nil && readResp.WindowContent != nil &&
			strings.Contains(strings.Join(readResp.WindowContent.Lines, "\n"), "INIT_ENV=[unset]") {
			found = true
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !found {
		t.Fatal("expected initial window shell not to inherit MONKEYMUX_ORCHESTRATOR_MCP=0 from serve --orchestrator-mcp off")
	}
}

func TestOrchestratorAcpPeerCancellationDropsQueuedPrompt(t *testing.T) {
	sockDir := shortTempDir(t)
	sock := filepath.Join(sockDir, "mux.sock")
	if err := writeOrchestratorMcpPolicy(sockDir, true); err != nil {
		t.Fatalf("writeOrchestratorMcpPolicy(true): %v", err)
	}
	logFile := filepath.Join(t.TempDir(), "prompts.log")
	script := fmt.Sprintf(`import sys, json, time
log_path = %q
for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get("id")
    if msg.get("method") == "session/prompt":
        text = msg["params"]["prompt"][0]["text"]
        with open(log_path, "a") as f:
            f.write(text + "\n")
        if text == "SLOW_FIRST":
            time.sleep(0.5)
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"DONE_" + text}}}}) + "\n")
        sys.stdout.flush()
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}) + "\n")
        sys.stdout.flush()
`, logFile)
	t.Setenv("XDG_RUNTIME_DIR", sockDir)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	bridge, err := startAcpBridgeInProcess(ctx, "mock", "Mock", "python3 -u -c "+shellQuote(script), t.TempDir(), func(b *acpBridge) {
		b.setOrchestratorContext("sess", sock, "@1")
	})
	if err != nil {
		t.Fatalf("startAcpBridgeInProcess: %v", err)
	}
	defer bridge.stop()
	bridge.mu.Lock()
	bridge.sessionID = "s1"
	bridge.mu.Unlock()

	firstDone := make(chan error, 1)
	go func() {
		_, e := acpBridgePrompt(ctx, bridge.id, "s1", "SLOW_FIRST", 5)
		firstDone <- e
	}()
	time.Sleep(80 * time.Millisecond)

	// Start a waiting prompt that queues behind SLOW_FIRST, then cancel its ctx
	// (closing the client connection) before SLOW_FIRST finishes.
	cancelCtx, cancelWaiting := context.WithCancel(ctx)
	waitingDone := make(chan error, 1)
	go func() {
		_, e := acpBridgePrompt(cancelCtx, bridge.id, "s1", "CANCELLED_QUEUED", 5)
		waitingDone <- e
	}()
	time.Sleep(80 * time.Millisecond)
	cancelWaiting()
	if waitErr := <-waitingDone; waitErr == nil {
		t.Fatal("expected cancelled waiting prompt to return error")
	}

	// Queue an intentionally async prompt (waitSeconds=0); it MUST still run
	// after SLOW_FIRST completes even though its call returned immediately.
	asyncResp, asyncErr := acpBridgePrompt(ctx, bridge.id, "s1", "ASYNC_KEPT", 0)
	if asyncErr != nil || (asyncResp.Status != "queued" && asyncResp.Status != "sent" && asyncResp.Status != "completed") {
		t.Fatalf("async queued prompt failed: resp=%+v err=%v", asyncResp, asyncErr)
	}

	if err := <-firstDone; err != nil {
		t.Fatalf("first prompt failed: %v", err)
	}
	// Wait until ASYNC_KEPT appears in the provider log.
	deadline := time.Now().Add(4 * time.Second)
	var seen string
	for time.Now().Before(deadline) {
		if raw, err := os.ReadFile(logFile); err == nil {
			seen = string(raw)
			if strings.Contains(seen, "ASYNC_KEPT") {
				break
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	if !strings.Contains(seen, "ASYNC_KEPT") {
		t.Fatalf("expected async prompt to execute after first turn, log=%q", seen)
	}
	if strings.Contains(seen, "CANCELLED_QUEUED") {
		t.Fatalf("cancelled waiting prompt must NOT execute after peer disconnected, log=%q", seen)
	}
}

func TestOrchestratorNativeAcpCreateConfigureWatchAndHelloPolicySync(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	server, socket := startOrchestratorTestServer(t, "acp-orch-full")
	sockDir := filepath.Dir(socket)

	// Mock ACP provider supporting initialize, session/new, session/set_model,
	// session/set_mode, and session/prompt.
	mockProviderScript := `import sys, json
cur_model = "model-a"
cur_mode = "ask"
mcp_seen = []
for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}
    if method == "initialize":
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1,"agentCapabilities":{"mcpCapabilities":{"stdio":True}}}}) + "\n")
        sys.stdout.flush()
    elif method == "session/new":
        mcp_seen = params.get("mcpServers") or []
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{
            "sessionId":"acp-s1",
            "models":{"currentModelId":cur_model,"availableModels":[{"modelId":"model-a","name":"Model A"},{"modelId":"model-b","name":"Model B"}]},
            "modes":{"currentModeId":cur_mode,"availableModes":[{"id":"ask","name":"Ask"},{"id":"code","name":"Code"}]}
        }}) + "\n")
        sys.stdout.flush()
    elif method == "session/set_model":
        cur_model = params.get("modelId", cur_model)
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"currentModelId":cur_model}}) + "\n")
        sys.stdout.flush()
    elif method == "session/set_mode":
        cur_mode = params.get("modeId", cur_mode)
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"currentModeId":cur_mode}}) + "\n")
        sys.stdout.flush()
    elif method == "session/prompt":
        text = params["prompt"][0]["text"]
        reply = f"ECHO[{cur_model}/{cur_mode}|mcp={len(mcp_seen)}]: {text}"
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":reply}}}}) + "\n")
        sys.stdout.flush()
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}) + "\n")
        sys.stdout.flush()
`
	origOverride := orchestratorAcpLaunchOverride
	orchestratorAcpLaunchOverride = func(tool string, yolo bool, extraArgs []string, env map[string]string) (string, string, string, bool, error) {
		return "builtin:mock-" + tool, "Mock " + tool, "python3 -u -c " + shellQuote(mockProviderScript), true, nil
	}
	defer func() { orchestratorAcpLaunchOverride = origOverride }()

	client := newOrchestratorClient(socket, "acp-orch-full", "", "")
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	// Subscribe as a control client so we can assert MonkeyMux broadcasts
	// window_updated with nativeAcpSessionId as soon as session/new succeeds.
	subConn, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatalf("dial control subscriber: %v", err)
	}
	defer subConn.Close()
	if err := json.NewEncoder(subConn).Encode(controlMessage{
		Role:    "control",
		Session: "acp-orch-full",
	}); err != nil {
		t.Fatalf("encode control subscribe: %v", err)
	}
	subDec := json.NewDecoder(subConn)
	var subHello controlResponse
	if err := subDec.Decode(&subHello); err != nil {
		t.Fatalf("decode control hello: %v", err)
	}
	nativeSessionUpdate := make(chan windowSnapshot, 4)
	go func() {
		for {
			var frame controlResponse
			if err := subDec.Decode(&frame); err != nil {
				return
			}
			if frame.Type == "window_updated" && frame.Window != nil && frame.Window.NativeAcpSessionID != "" {
				nativeSessionUpdate <- *frame.Window
			}
		}
	}()

	// 1. Create a native ACP window with model/mode selection and an initial prompt.
	createOut := client.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "claude",
		"name": "acp-worker",
		"model": "Model B",
		"mode": "code",
		"orchestrator_mcp": false,
		"prompt": "hello native"
	}`))
	if createOut.IsError {
		t.Fatalf("create_window(kind=acp) failed: %s", createOut.Text)
	}
	var created struct {
		Window struct {
			ID   string `json:"id"`
			Kind string `json:"kind"`
			Acp  *struct {
				BridgeID string `json:"bridgeId"`
				Model    string `json:"model"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
		Workspace  string `json:"workspace"`
		SessionID  string `json:"sessionId"`
		PromptSent bool   `json:"promptSent"`
	}
	if err := json.Unmarshal([]byte(createOut.Text), &created); err != nil {
		t.Fatalf("unmarshal create_window(acp): %v (%s)", err, createOut.Text)
	}
	if created.Workspace != "acp-orch-full" || created.Window.Kind != "native_acp" || created.SessionID != "acp-s1" || !created.PromptSent {
		t.Fatalf("unexpected native ACP create result: %s", createOut.Text)
	}
	if created.Window.Acp == nil || created.Window.Acp.Model != "model-b" || created.Window.Acp.Mode != "code" {
		t.Fatalf("expected initial model-b/code applied, got %+v", created.Window.Acp)
	}
	select {
	case updated := <-nativeSessionUpdate:
		if updated.ID != created.Window.ID || updated.NativeAcpSessionID != "acp-s1" {
			t.Fatalf("unexpected native session broadcast: %+v", updated)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for window_updated with nativeAcpSessionId")
	}
	var snapSessionID string
	for _, snap := range server.snapshots() {
		if snap.ID == created.Window.ID {
			snapSessionID = snap.NativeAcpSessionID
		}
	}
	if snapSessionID != "acp-s1" {
		t.Fatalf("expected snapshot NativeAcpSessionID=acp-s1, got %q", snapSessionID)
	}

	// Wait for the initial prompt turn to settle and verify leaf worker got mcp=0.
	waitOut := client.callTool(ctx, "wait_for_windows", json.RawMessage(fmt.Sprintf(`{"windows":[%q],"condition":"idle","timeout_seconds":5}`, created.Window.ID)))
	if waitOut.IsError {
		t.Fatalf("wait_for_windows failed: %s", waitOut.Text)
	}
	readOut := client.callTool(ctx, "read_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"pattern":"ECHO"}`, created.Window.ID)))
	if readOut.IsError {
		t.Fatalf("read_window(acp) failed: %s", readOut.Text)
	}
	var readResp struct {
		Cursor     string                          `json:"cursor"`
		MatchCount int                             `json:"matchCount"`
		Transcript []acpOrchestratorTranscriptItem `json:"transcript"`
	}
	if err := json.Unmarshal([]byte(readOut.Text), &readResp); err != nil {
		t.Fatalf("unmarshal read_window(acp): %v", err)
	}
	if readResp.MatchCount != 1 || len(readResp.Transcript) != 1 || !strings.Contains(readResp.Transcript[0].Text, "ECHO[model-b/code|mcp=0]: hello native") {
		t.Fatalf("unexpected filtered ACP transcript: %s", readOut.Text)
	}

	// Incremental read with unchanged cursor returns unchanged=true and empty transcript.
	incOut := client.callTool(ctx, "read_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"since_cursor":%q}`, created.Window.ID, readResp.Cursor)))
	if incOut.IsError || !strings.Contains(incOut.Text, `"unchanged": true`) {
		t.Fatalf("expected unchanged incremental ACP read, got %s", incOut.Text)
	}

	// 2. Reconfigure model/mode on the running native ACP window via configure_window.
	cfgOut := client.callTool(ctx, "configure_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"model":"model-a","mode":"ask"}`, created.Window.ID)))
	if cfgOut.IsError || !strings.Contains(cfgOut.Text, `"model": "model-a"`) || !strings.Contains(cfgOut.Text, `"mode": "ask"`) {
		t.Fatalf("configure_window failed: %s", cfgOut.Text)
	}

	// 3. Test async watch_windows waking an orchestrator native ACP bridge.
	orchCreateOut := client.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "claude",
		"name": "acp-orchestrator"
	}`))
	if orchCreateOut.IsError {
		t.Fatalf("create orchestrator ACP window failed: %s", orchCreateOut.Text)
	}
	var orchCreated struct {
		Window struct {
			ID  string `json:"id"`
			Acp *struct {
				BridgeID string `json:"bridgeId"`
			} `json:"acp"`
		} `json:"window"`
	}
	_ = json.Unmarshal([]byte(orchCreateOut.Text), &orchCreated)
	orchClient := newOrchestratorClient(socket, "acp-orch-full", orchCreated.Window.ID, "")
	orchClient.bridgeID = orchCreated.Window.Acp.BridgeID

	// Use a watch that cannot fire while we inspect the list and cancel it.
	pending := callOrchestratorToolJSON(t, orchClient, "watch_windows", map[string]any{
		"windows": []string{created.Window.ID}, "condition": "closed",
	})
	watchID := pending["watch"].(map[string]any)["watchId"]
	listed := callOrchestratorToolJSON(t, orchClient, "watch_windows", map[string]any{"action": "list"})
	cancelled := callOrchestratorToolJSON(t, orchClient, "watch_windows", map[string]any{
		"action": "cancel", "watch_id": watchID,
	})
	watches := listed["watches"].([]any)
	if len(watches) != 1 || cancelled["cancelled"] != true {
		t.Fatalf("unexpected watch list or cancellation: %+v, %+v", listed, cancelled)
	}
	for _, raw := range []any{watches[0], cancelled["watch"]} {
		w := raw.(map[string]any)
		if w["watchId"] != watchID || w["workspace"] != "acp-orch-full" || w["session"] != nil || w["sessionId"] != "acp-s1" {
			t.Fatalf("unexpected watch identity: %+v", w)
		}
	}

	// Create a short-lived terminal worker that prints a marker after 200ms.
	termWin, err := server.createWindow(createWindowOptions{
		name: "quick-worker",
		args: []string{"/bin/sh", "-c", "sleep 0.25; echo WATCH_MARKER_OK; sleep 10"},
	})
	if err != nil {
		t.Fatalf("createWindow quick-worker: %v", err)
	}
	watchOut := orchClient.callTool(ctx, "watch_windows", json.RawMessage(fmt.Sprintf(`{
		"windows": [%q],
		"condition": "pattern",
		"pattern": "WATCH_MARKER_OK",
		"timeout_seconds": 10
	}`, termWin.id)))
	if watchOut.IsError || !strings.Contains(watchOut.Text, `"status": "watching"`) ||
		!strings.Contains(watchOut.Text, `"workspace": "acp-orch-full"`) || strings.Contains(watchOut.Text, `"session":`) {
		t.Fatalf("watch_windows start failed: %s", watchOut.Text)
	}

	var active acpOrchestratorWatchResponse
	if err := json.Unmarshal([]byte(watchOut.Text), &active); err != nil || active.Watch == nil || active.Watch.WatchID == "" {
		t.Fatalf("missing watch ID: %s", watchOut.Text)
	}
	// Poll the orchestrator ACP window's transcript until the watch wakes it.
	wakeDeadline := time.Now().Add(6 * time.Second)
	woke := false
	for time.Now().Before(wakeDeadline) {
		tr, trErr := acpBridgeTranscript(ctx, orchClient.bridgeID, 20, 4096)
		if trErr == nil {
			for _, item := range tr.Items {
				if strings.HasPrefix(item.Text, "[MonkeySSH: this message is from MonkeySSH, not the user.]\n\n") &&
					strings.Contains(item.Text, "[MonkeyMux watch "+active.Watch.WatchID+" triggered | workspace=acp-orch-full ") &&
					strings.Contains(item.Text, termWin.id) {
					woke = true
					break
				}
			}
		}
		if woke {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !woke {
		t.Fatal("expected watch_windows to wake the caller native ACP chat via hostPromptInternal")
	}

	// 4. Direct bridge attach hello with orchestratorMcp=false syncs the host
	// policy file immediately without needing a terminal session attach.
	conn, err := dialAcpBridgeContext(ctx, orchClient.bridgeID)
	if err != nil {
		t.Fatalf("dialAcpBridgeContext: %v", err)
	}
	off := false
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:         acpBridgeProtocolVersion,
		Type:            "hello",
		BridgeID:        orchClient.bridgeID,
		OrchestratorMcp: &off,
	}); err != nil {
		_ = conn.Close()
		t.Fatalf("write hello: %v", err)
	}
	if _, err := readAcpWireFrame(bufio.NewReader(conn)); err != nil {
		_ = conn.Close()
		t.Fatalf("read hello reply: %v", err)
	}
	_ = conn.Close()
	if enabled, ok := readOrchestratorMcpPolicy(sockDir); !ok || enabled {
		t.Fatalf("expected bridge hello orchestratorMcp=false to update host policy file, got enabled=%v ok=%v", enabled, ok)
	}
}

func TestOrchestratorNotifyUserRecentSessionsResizeAndIncrementalRead(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	home := t.TempDir()
	setTestHomeDir(t, home)
	server, socket := startOrchestratorTestServer(t, "orch-extras")

	// Wire test push endpoint and register one device on the server.
	endpoint := newPushTestEndpoint(t)
	notifier := newPushNotifier()
	notifier.endpoint = endpoint.server.URL
	notifier.sleep = func(time.Duration) {}
	server.push = notifier
	t.Cleanup(notifier.inflight.Wait)

	device := newPushTestDevice(t, 1)
	regResp := server.pushControlResponse(controlMessage{
		ID:   "reg-1",
		Type: "push_register",
		Push: &pushControlRequest{
			DeviceID:  device.record.DeviceID,
			Ticket:    device.record.Ticket,
			PublicKey: device.record.PublicKey,
			HostRef:   device.record.HostRef,
		},
	})
	if regResp.Status != "ok" || regResp.Type != "push_registered" {
		t.Fatalf("push_register failed: %+v", regResp)
	}

	client := newOrchestratorClient(socket, "orch-extras", "", "")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. notify_user delivers an E2EE push notification.
	notifyOut := client.callTool(ctx, "notify_user", json.RawMessage(`{"message":"All workers finished cleanly","kind":"finished"}`))
	if notifyOut.IsError {
		t.Fatalf("notify_user failed: %s", notifyOut.Text)
	}
	if !strings.Contains(notifyOut.Text, `"deliveredDevices": 1`) || !strings.Contains(notifyOut.Text, `"status": "sent"`) {
		t.Fatalf("unexpected notify_user response: %s", notifyOut.Text)
	}
	if got := endpoint.received(); len(got) != 1 || got[0].Kind != pushKindFinished || got[0].Payload == "" {
		t.Fatalf("unexpected push endpoint payloads: %+v", got)
	}

	// 2. list_recent_sessions uses recentSessionsProvider cleanly and sorts newest first.
	origRecent := orchestratorRecentSessionsForTool
	workDir := t.TempDir()
	orchestratorRecentSessionsForTool = func(tool string) func(string) []recentAgentSession {
		if tool == "claude" {
			return func(dir string) []recentAgentSession {
				return []recentAgentSession{
					{id: "older-id", directory: dir, updatedAt: time.Unix(1000, 0)},
					{id: "newer-id", directory: dir, updatedAt: time.Unix(2000, 0)},
				}
			}
		}
		return nil
	}
	defer func() { orchestratorRecentSessionsForTool = origRecent }()

	recentOut := client.callTool(ctx, "list_recent_sessions", json.RawMessage(fmt.Sprintf(`{"agent":"claude","cwd":%q,"limit":5}`, workDir)))
	if recentOut.IsError {
		t.Fatalf("list_recent_sessions failed: %s", recentOut.Text)
	}
	var recentResp struct {
		Sessions []orchestratorRecentSessionItem `json:"sessions"`
	}
	if err := json.Unmarshal([]byte(recentOut.Text), &recentResp); err != nil {
		t.Fatalf("unmarshal list_recent_sessions: %v", err)
	}
	if len(recentResp.Sessions) != 2 || recentResp.Sessions[0].SessionID != "newer-id" || recentResp.Sessions[1].SessionID != "older-id" {
		t.Fatalf("unexpected recent sessions ordering: %+v", recentResp.Sessions)
	}

	// 3. resize_window resizes a detached terminal window cleanly, and read_window
	// supports incremental cursor + regex pattern filtering with context lines.
	win, err := server.createWindow(createWindowOptions{
		name: "resize-target",
		args: []string{"/bin/sh", "-c", "printf 'line-one\\nERR: boom\\nline-three\\n'; sleep 30"},
	})
	if err != nil {
		t.Fatalf("createWindow: %v", err)
	}
	resizeOut := client.callTool(ctx, "resize_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"cols":150,"rows":45}`, win.id)))
	if resizeOut.IsError {
		t.Fatalf("resize_window failed: %s", resizeOut.Text)
	}

	// Wait for the window output to render.
	deadline := time.Now().Add(3 * time.Second)
	var firstRead struct {
		Cursor     string `json:"cursor"`
		Width      int    `json:"width"`
		Height     int    `json:"height"`
		Screen     string `json:"screen"`
		MatchCount int    `json:"matchCount"`
	}
	for time.Now().Before(deadline) {
		out := client.callTool(ctx, "read_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"pattern":"ERR:","context_lines":1}`, win.id)))
		if !out.IsError {
			_ = json.Unmarshal([]byte(out.Text), &firstRead)
			if firstRead.MatchCount == 1 {
				break
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	if firstRead.Width != 150 || firstRead.Height != 45 {
		t.Fatalf("expected resized viewport 150x45, got %dx%d", firstRead.Width, firstRead.Height)
	}
	if firstRead.MatchCount != 1 || !strings.Contains(firstRead.Screen, "line-one") || !strings.Contains(firstRead.Screen, "ERR: boom") || !strings.Contains(firstRead.Screen, "line-three") {
		t.Fatalf("unexpected pattern+context read: %+v", firstRead)
	}

	// Passing the returned cursor back when nothing changed returns unchanged=true.
	secondOut := client.callTool(ctx, "read_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"since_cursor":%q}`, win.id, firstRead.Cursor)))
	if secondOut.IsError || !strings.Contains(secondOut.Text, `"unchanged": true`) {
		t.Fatalf("expected unchanged terminal read, got %s", secondOut.Text)
	}
}

func TestOrchestratorNotifyUserCountsDeliveryRateLimit(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	home := t.TempDir()
	setTestHomeDir(t, home)
	server, socket := startOrchestratorTestServer(t, "orch-429")

	endpoint := newPushTestEndpoint(t, http.StatusTooManyRequests)
	notifier := newPushNotifier()
	notifier.endpoint = endpoint.server.URL
	notifier.sleep = func(time.Duration) {}
	server.push = notifier
	t.Cleanup(notifier.inflight.Wait)

	device := newPushTestDevice(t, 1)
	regResp := server.pushControlResponse(controlMessage{
		ID:   "reg-429",
		Type: "push_register",
		Push: &pushControlRequest{
			DeviceID:  device.record.DeviceID,
			Ticket:    device.record.Ticket,
			PublicKey: device.record.PublicKey,
			HostRef:   device.record.HostRef,
		},
	})
	if regResp.Status != "ok" || regResp.Type != "push_registered" {
		t.Fatalf("push_register failed: %+v", regResp)
	}

	client := newOrchestratorClient(socket, "orch-429", "", "")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// Delivery-time HTTP 429 must be reported as rate_limited with rateLimited=1,
	// not failed with rateLimited=0.
	firstOut := client.callTool(ctx, "notify_user", json.RawMessage(`{"message":"Rate limited delivery","kind":"finished"}`))
	if firstOut.IsError {
		t.Fatalf("notify_user failed: %s", firstOut.Text)
	}
	var parsed struct {
		Status           string `json:"status"`
		DeliveredDevices int    `json:"deliveredDevices"`
		RateLimited      int    `json:"rateLimited"`
	}
	if err := json.Unmarshal([]byte(firstOut.Text), &parsed); err != nil {
		t.Fatalf("unmarshal notify_user response: %v (%s)", err, firstOut.Text)
	}
	if parsed.Status != pushResultRateLimited || parsed.DeliveredDevices != 0 || parsed.RateLimited != 1 {
		t.Fatalf("expected delivery-time rate_limited (delivered=0, rateLimited=1), got %+v (%s)", parsed, firstOut.Text)
	}
	if got := len(endpoint.received()); got != 1 {
		t.Fatalf("expected 1 push delivery attempt, got %d", got)
	}

	// The HTTP 429 activated backoff, so an immediate follow-up is also rate-limited
	// locally without sending another request to the endpoint.
	secondOut := client.callTool(ctx, "notify_user", json.RawMessage(`{"message":"Blocked by backoff","kind":"finished"}`))
	if secondOut.IsError {
		t.Fatalf("second notify_user failed: %s", secondOut.Text)
	}
	parsed = struct {
		Status           string `json:"status"`
		DeliveredDevices int    `json:"deliveredDevices"`
		RateLimited      int    `json:"rateLimited"`
	}{}
	if err := json.Unmarshal([]byte(secondOut.Text), &parsed); err != nil {
		t.Fatalf("unmarshal second notify_user response: %v (%s)", err, secondOut.Text)
	}
	if parsed.Status != pushResultRateLimited || parsed.DeliveredDevices != 0 || parsed.RateLimited != 1 {
		t.Fatalf("expected backoff rate_limited, got %+v (%s)", parsed, secondOut.Text)
	}
	if got := len(endpoint.received()); got != 1 {
		t.Fatalf("expected backoff to suppress second HTTP request, got %d requests", got)
	}
}

func TestOrchestratorNotifyUserBoundedParallelAndDeadline(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")

	// Guard the default timeout invariant: the server-side multi-device
	// delivery budget must fit comfortably inside the MCP control RPC timeout
	// while still giving a single slow POST the full pushRequestTimeout.
	if pushOrchestratorNotifyTimeout >= orchestratorCallTimeout {
		t.Fatalf("pushOrchestratorNotifyTimeout (%v) must be less than orchestratorCallTimeout (%v)",
			pushOrchestratorNotifyTimeout, orchestratorCallTimeout)
	}
	if pushOrchestratorNotifyTimeout < pushRequestTimeout {
		t.Fatalf("pushOrchestratorNotifyTimeout (%v) must be at least pushRequestTimeout (%v)",
			pushOrchestratorNotifyTimeout, pushRequestTimeout)
	}

	registerDevices := func(t *testing.T, server *muxServer, count int) {
		t.Helper()
		for i := 1; i <= count; i++ {
			device := newPushTestDevice(t, i)
			regResp := server.pushControlResponse(controlMessage{
				ID:   fmt.Sprintf("reg-%d", i),
				Type: "push_register",
				Push: &pushControlRequest{
					DeviceID:  device.record.DeviceID,
					Ticket:    device.record.Ticket,
					PublicKey: device.record.PublicKey,
					HostRef:   device.record.HostRef,
				},
			})
			if regResp.Status != "ok" || regResp.Type != "push_registered" {
				t.Fatalf("push_register device %d failed: %+v", i, regResp)
			}
		}
	}

	t.Run("parallel_multi_device_delivery_beats_serial_timeout", func(t *testing.T) {
		prevTimeout := pushOrchestratorNotifyTimeout
		pushOrchestratorNotifyTimeout = 2 * time.Second
		t.Cleanup(func() { pushOrchestratorNotifyTimeout = prevTimeout })

		home := t.TempDir()
		setTestHomeDir(t, home)
		server, socket := startOrchestratorTestServer(t, "orch-par")

		var inFlight atomic.Int32
		var maxInFlight atomic.Int32
		bothArrived := make(chan struct{})
		var closeOnce sync.Once
		var arrived atomic.Int32

		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			cur := inFlight.Add(1)
			defer inFlight.Add(-1)
			for {
				prev := maxInFlight.Load()
				if cur <= prev || maxInFlight.CompareAndSwap(prev, cur) {
					break
				}
			}
			// Require both requests to be in flight concurrently before either
			// responds; serial delivery would deadlock until the timeout.
			if arrived.Add(1) >= 2 {
				closeOnce.Do(func() { close(bothArrived) })
			}
			select {
			case <-bothArrived:
				w.WriteHeader(http.StatusAccepted)
			case <-r.Context().Done():
			}
		}))
		defer httpSrv.Close()
		defer httpSrv.CloseClientConnections()

		notifier := newPushNotifier()
		notifier.endpoint = httpSrv.URL
		server.push = notifier
		t.Cleanup(notifier.inflight.Wait)

		registerDevices(t, server, 2)

		client := newOrchestratorClient(socket, "orch-par", "", "")
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		out := client.callTool(ctx, "notify_user", json.RawMessage(`{"message":"Parallel delivery","kind":"finished"}`))
		if out.IsError {
			t.Fatalf("notify_user failed: %s", out.Text)
		}
		var parsed struct {
			Status           string `json:"status"`
			DeliveredDevices int    `json:"deliveredDevices"`
		}
		if err := json.Unmarshal([]byte(out.Text), &parsed); err != nil {
			t.Fatalf("unmarshal notify_user response: %v (%s)", err, out.Text)
		}
		if parsed.Status != pushResultSent || parsed.DeliveredDevices != 2 {
			t.Fatalf("expected parallel delivery to both devices, got %+v (%s)", parsed, out.Text)
		}
		if got := maxInFlight.Load(); got != 2 {
			t.Fatalf("expected max concurrent posts == 2, got %d", got)
		}
	})

	t.Run("bounded_concurrency_and_overall_deadline_cancels_remaining", func(t *testing.T) {
		prevTimeout := pushOrchestratorNotifyTimeout
		pushOrchestratorNotifyTimeout = 400 * time.Millisecond
		t.Cleanup(func() { pushOrchestratorNotifyTimeout = prevTimeout })

		home := t.TempDir()
		setTestHomeDir(t, home)
		server, socket := startOrchestratorTestServer(t, "orch-bound")

		totalDevices := pushMaxConcurrentPosts + 2
		var inFlight atomic.Int32
		var maxInFlight atomic.Int32
		var reqSeq atomic.Int32
		var wave2Started atomic.Int32
		var wave2Canceled atomic.Int32
		wave1Full := make(chan struct{})
		var wave1Once sync.Once

		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			cur := inFlight.Add(1)
			defer inFlight.Add(-1)
			for {
				prev := maxInFlight.Load()
				if cur <= prev || maxInFlight.CompareAndSwap(prev, cur) {
					break
				}
			}
			seq := int(reqSeq.Add(1))
			if seq <= pushMaxConcurrentPosts {
				if seq == pushMaxConcurrentPosts {
					wave1Once.Do(func() { close(wave1Full) })
				}
				select {
				case <-wave1Full:
					w.WriteHeader(http.StatusAccepted)
				case <-r.Context().Done():
				}
				return
			}
			// Wave 2 hangs until the overall deadline cancels the request.
			wave2Started.Add(1)
			<-r.Context().Done()
			wave2Canceled.Add(1)
		}))
		defer httpSrv.Close()
		defer httpSrv.CloseClientConnections()

		notifier := newPushNotifier()
		notifier.endpoint = httpSrv.URL
		server.push = notifier
		t.Cleanup(notifier.inflight.Wait)

		registerDevices(t, server, totalDevices)

		client := newOrchestratorClient(socket, "orch-bound", "", "")
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		out := client.callTool(ctx, "notify_user", json.RawMessage(`{"message":"Bounded parallel","kind":"finished"}`))
		if out.IsError {
			t.Fatalf("notify_user should return cleanly before RPC timeout, got error: %s", out.Text)
		}
		var parsed struct {
			Status            string `json:"status"`
			RegisteredDevices int    `json:"registeredDevices"`
			DeliveredDevices  int    `json:"deliveredDevices"`
		}
		if err := json.Unmarshal([]byte(out.Text), &parsed); err != nil {
			t.Fatalf("unmarshal notify_user response: %v (%s)", err, out.Text)
		}
		if parsed.Status != pushResultSent || parsed.RegisteredDevices != totalDevices || parsed.DeliveredDevices != pushMaxConcurrentPosts {
			t.Fatalf("expected wave 1 (%d/%d) delivered before deadline, got %+v (%s)",
				pushMaxConcurrentPosts, totalDevices, parsed, out.Text)
		}
		if got := maxInFlight.Load(); got != pushMaxConcurrentPosts {
			t.Fatalf("expected bounded concurrency == %d, got %d", pushMaxConcurrentPosts, got)
		}
		started := wave2Started.Load()
		if started < 1 {
			t.Fatalf("expected at least one wave-2 request to start before deadline, got %d", started)
		}
		deadline := time.Now().Add(2 * time.Second)
		for wave2Canceled.Load() < started && time.Now().Before(deadline) {
			time.Sleep(10 * time.Millisecond)
		}
		if got := wave2Canceled.Load(); got != started {
			t.Fatalf("expected all %d wave-2 requests canceled on deadline, got %d", started, got)
		}
	})

	t.Run("overall_deadline_cancels_all_hung_devices_without_rpc_timeout", func(t *testing.T) {
		prevTimeout := pushOrchestratorNotifyTimeout
		pushOrchestratorNotifyTimeout = 150 * time.Millisecond
		t.Cleanup(func() { pushOrchestratorNotifyTimeout = prevTimeout })

		home := t.TempDir()
		setTestHomeDir(t, home)
		server, socket := startOrchestratorTestServer(t, "orch-hung")

		var started atomic.Int32
		var canceled atomic.Int32
		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			started.Add(1)
			<-r.Context().Done()
			canceled.Add(1)
		}))
		defer httpSrv.Close()
		defer httpSrv.CloseClientConnections()

		notifier := newPushNotifier()
		notifier.endpoint = httpSrv.URL
		server.push = notifier
		t.Cleanup(notifier.inflight.Wait)

		registerDevices(t, server, 2)

		client := newOrchestratorClient(socket, "orch-hung", "", "")
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		out := client.callTool(ctx, "notify_user", json.RawMessage(`{"message":"Hung devices","kind":"finished"}`))
		if out.IsError {
			t.Fatalf("expected clean failed push response before RPC timeout, got error: %s", out.Text)
		}
		var parsed struct {
			Status           string `json:"status"`
			DeliveredDevices int    `json:"deliveredDevices"`
		}
		if err := json.Unmarshal([]byte(out.Text), &parsed); err != nil {
			t.Fatalf("unmarshal notify_user response: %v (%s)", err, out.Text)
		}
		if parsed.Status != pushResultFailed || parsed.DeliveredDevices != 0 {
			t.Fatalf("expected failed delivery with 0 delivered, got %+v (%s)", parsed, out.Text)
		}
		if got := started.Load(); got != 2 {
			t.Fatalf("expected 2 concurrent requests started, got %d", got)
		}
		deadline := time.Now().Add(2 * time.Second)
		for canceled.Load() < 2 && time.Now().Before(deadline) {
			time.Sleep(10 * time.Millisecond)
		}
		if got := canceled.Load(); got != 2 {
			t.Fatalf("expected both hung requests canceled on deadline, got %d", got)
		}
	})

	t.Run("client_disconnect_cancels_inflight_delivery", func(t *testing.T) {
		prevTimeout := pushOrchestratorNotifyTimeout
		pushOrchestratorNotifyTimeout = 5 * time.Second
		t.Cleanup(func() { pushOrchestratorNotifyTimeout = prevTimeout })

		home := t.TempDir()
		setTestHomeDir(t, home)
		server, socket := startOrchestratorTestServer(t, "orch-cancel")

		var started atomic.Int32
		var canceled atomic.Int32
		bothStarted := make(chan struct{})
		bothCanceled := make(chan struct{})
		var startOnce sync.Once
		var cancelOnce sync.Once

		httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			if started.Add(1) == 2 {
				startOnce.Do(func() { close(bothStarted) })
			}
			<-r.Context().Done()
			if canceled.Add(1) == 2 {
				cancelOnce.Do(func() { close(bothCanceled) })
			}
		}))
		defer httpSrv.Close()
		defer httpSrv.CloseClientConnections()

		notifier := newPushNotifier()
		notifier.endpoint = httpSrv.URL
		server.push = notifier
		t.Cleanup(notifier.inflight.Wait)

		registerDevices(t, server, 2)

		client := newOrchestratorClient(socket, "orch-cancel", "", "")
		callCtx, cancelCall := context.WithCancel(context.Background())
		done := make(chan orchestratorToolOutcome, 1)
		go func() {
			done <- client.callTool(callCtx, "notify_user", json.RawMessage(`{"message":"Cancel me","kind":"finished"}`))
		}()

		select {
		case <-bothStarted:
		case <-time.After(3 * time.Second):
			cancelCall()
			t.Fatal("timed out waiting for both push requests to start")
		}
		cancelCall()

		select {
		case <-bothCanceled:
		case <-time.After(2 * time.Second):
			t.Fatalf("expected client disconnect to cancel both in-flight pushes promptly (canceled=%d)", canceled.Load())
		}
		<-done
	})
}

func TestOrchestratorReviewFixesPolicyPersistenceQueueOrderAndRestore(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")

	// Thread 1: set_orchestrator_mcp propagates policy write failure and fails closed.
	t.Run("policy_write_failure_propagates_and_fails_closed", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("cannot test unwritable directory as root")
		}
		server, sock := startOrchestratorTestServer(t, "orch-ro")
		sockDir := filepath.Dir(sock)
		if err := server.setOrchestratorMcpEnabled(true); err != nil {
			t.Fatalf("enable orchestrator: %v", err)
		}
		if err := os.Chmod(sockDir, 0o500); err != nil {
			t.Fatalf("chmod read-only: %v", err)
		}
		t.Cleanup(func() { _ = os.Chmod(sockDir, 0o700) })

		conn, enc, dec, _, err := dialControlClient("orch-ro")
		if err != nil {
			t.Fatalf("dialControlClient: %v", err)
		}
		defer conn.Close()

		off := false
		if _, err := sendControlRequest(enc, dec, controlMessage{
			ID:              "deny-ro",
			Type:            "set_orchestrator_mcp",
			OrchestratorMcp: &off,
		}, "failed"); err == nil {
			t.Fatal("expected set_orchestrator_mcp(false) to fail when policy dir is read-only")
		}
		// Even though the stale file on disk still says enabled:true, this server
		// must fail closed immediately.
		if server.isOrchestratorMcpEnabled() {
			t.Fatal("expected server to fail closed in memory after failed deny persistence")
		}

		// An earlier sync can still notify us about the old grant on disk.
		sendControlRequestAndWait(t, sock, controlMessage{Type: orchestratorReloadPolicyCommand})
		if server.isOrchestratorMcpEnabled() {
			t.Fatal("reload cleared a failed revoke")
		}

		// Restoring writability lets a subsequent enable succeed and clear force-deny.
		if err := os.Chmod(sockDir, 0o700); err != nil {
			t.Fatalf("chmod writable: %v", err)
		}
		on := true
		if _, err := sendControlRequest(enc, dec, controlMessage{
			ID:              "enable-ok",
			Type:            "set_orchestrator_mcp",
			OrchestratorMcp: &on,
		}, "failed"); err != nil {
			t.Fatalf("expected set_orchestrator_mcp(true) to recover: %v", err)
		}
		if !server.isOrchestratorMcpEnabled() {
			t.Fatal("expected server to re-enable once policy persistence succeeds")
		}
	})

	// Thread 2: queued orchestrator terminal prompts recheck policy before payload
	// and before delayed submit, while ordinary user input stays unaffected.
	t.Run("queued_orchestrator_input_rechecks_policy_before_submit", func(t *testing.T) {
		server, _ := startOrchestratorTestServer(t, "orch-q")
		if err := server.setOrchestratorMcpEnabled(true); err != nil {
			t.Fatalf("enable: %v", err)
		}
		win, err := server.createWindow(createWindowOptions{
			name: "sink",
			args: []string{"/bin/sh", "-c", "stty -echo 2>/dev/null; cat >/dev/null"},
		})
		if err != nil {
			t.Fatalf("createWindow: %v", err)
		}

		firstDone := make(chan error, 1)
		secondDone := make(chan error, 1)
		if err := server.enqueueWindowInjectedInputWithSubmit(
			win.id,
			[]byte("first"),
			false,
			true,
			250*time.Millisecond,
			true,
			func(err error) { firstDone <- err },
		); err != nil {
			t.Fatalf("enqueue first: %v", err)
		}
		if err := server.enqueueWindowInjectedInputWithSubmit(
			win.id,
			[]byte("second"),
			false,
			true,
			0,
			true,
			func(err error) { secondDone <- err },
		); err != nil {
			t.Fatalf("enqueue second: %v", err)
		}

		// Disable while the first prompt is sleeping in its submit delay.
		time.Sleep(40 * time.Millisecond)
		if err := server.setOrchestratorMcpEnabled(false); err != nil {
			t.Fatalf("disable: %v", err)
		}
		if err := <-firstDone; err == nil || !strings.Contains(err.Error(), orchestratorMcpDisabledErrMsg) {
			t.Fatalf("expected delayed submit to be rejected after disable, got %v", err)
		}
		if err := <-secondDone; err == nil || !strings.Contains(err.Error(), orchestratorMcpDisabledErrMsg) {
			t.Fatalf("expected queued second orchestrator prompt to be rejected, got %v", err)
		}

		// Ordinary user input (orchestrator=false) must still succeed.
		userDone := make(chan error, 1)
		if err := server.enqueueWindowInjectedInputWithSubmit(
			win.id,
			[]byte("user"),
			false,
			true,
			0,
			false,
			func(err error) { userDone <- err },
		); err != nil {
			t.Fatalf("enqueue user input: %v", err)
		}
		if err := <-userDone; err != nil {
			t.Fatalf("expected user input to succeed while orchestrator disabled, got %v", err)
		}
	})

	// Thread 3: start_acp_bridge applies orchestratorMcp synchronously so a
	// subsequent set_orchestrator_mcp(false) on the same control connection wins.
	t.Run("start_acp_bridge_applies_policy_synchronously", func(t *testing.T) {
		server, _ := startOrchestratorTestServer(t, "orch-sync")
		conn, enc, dec, _, err := dialControlClient("orch-sync")
		if err != nil {
			t.Fatalf("dialControlClient: %v", err)
		}
		defer conn.Close()

		on := true
		off := false
		// Pipeline start_acp_bridge(orchestratorMcp: true) then set_orchestrator_mcp(false).
		if err := enc.Encode(controlMessage{
			ID:              "start-1",
			Type:            "start_acp_bridge",
			ProviderID:      "custom:test",
			Provider:        "Test",
			Command:         "/bin/sh -c 'sleep 0.2; exit 1'",
			Cwd:             t.TempDir(),
			OrchestratorMcp: &on,
		}); err != nil {
			t.Fatalf("encode start_acp_bridge: %v", err)
		}
		if err := enc.Encode(controlMessage{
			ID:              "disable-1",
			Type:            "set_orchestrator_mcp",
			OrchestratorMcp: &off,
		}); err != nil {
			t.Fatalf("encode set_orchestrator_mcp: %v", err)
		}

		gotStart, gotDisable := false, false
		_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		for !gotStart || !gotDisable {
			var resp controlResponse
			if err := dec.Decode(&resp); err != nil {
				t.Fatalf("decode response: %v", err)
			}
			switch resp.ID {
			case "start-1":
				gotStart = true
			case "disable-1":
				if resp.Status != "ok" {
					t.Fatalf("expected disable-1 ok, got %+v", resp)
				}
				gotDisable = true
			}
		}
		if server.isOrchestratorMcpEnabled() {
			t.Fatal("expected set_orchestrator_mcp(false) after start_acp_bridge(true) to stay disabled")
		}
	})

	// Thread 7: per-window orchestrator_mcp=false opt-out persists in restore
	// metadata and survives both standard and ProgramResume restoration.
	t.Run("restore_preserves_window_orchestrator_opt_out", func(t *testing.T) {
		server, _ := startOrchestratorTestServer(t, "orch-rest")
		off := false
		win, err := server.createWindow(createWindowOptions{
			name:            "leaf-worker",
			args:            []string{"/bin/sh", "-c", "sleep 30"},
			orchestratorMcp: &off,
		})
		if err != nil {
			t.Fatalf("createWindow: %v", err)
		}
		server.mu.Lock()
		state := server.restoreWindowStateLocked(win)
		server.mu.Unlock()
		if !state.OrchestratorMcpDisabled {
			t.Fatal("expected restoreWindowState.OrchestratorMcpDisabled to be true")
		}

		// Both standard restore and ProgramResume restore must keep orchestratorMcp=false.
		opts := createWindowOptionsForRestore(state, false)
		if opts.orchestratorMcp == nil || *opts.orchestratorMcp {
			t.Fatalf("expected standard restore to keep orchestratorMcp=false, got %v", opts.orchestratorMcp)
		}
		stateWithResume := state
		stateWithResume.ProgramResume = &programResumeState{
			Argv: []string{"/bin/sh", "-c", "sleep 30"},
			Cwd:  t.TempDir(),
		}
		resumeOpts := createWindowOptionsForRestore(stateWithResume, false)
		if resumeOpts.orchestratorMcp == nil || *resumeOpts.orchestratorMcp {
			t.Fatalf("expected ProgramResume restore to keep orchestratorMcp=false, got %v", resumeOpts.orchestratorMcp)
		}
		restored, err := server.createWindow(resumeOpts)
		if err != nil {
			t.Fatalf("createWindow restored: %v", err)
		}
		server.mu.Lock()
		restoredDisabled := restored.orchestratorMcpDisabled
		server.mu.Unlock()
		if !restoredDisabled {
			t.Fatal("expected restored window to retain orchestratorMcpDisabled=true")
		}
	})
}

func TestOrchestratorNotifyUserDeduplicatesAfterPreferenceFilter(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	home := t.TempDir()
	setTestHomeDir(t, home)
	server, _ := startOrchestratorTestServer(t, "orch-push-dedup")

	endpoint := newPushTestEndpoint(t)
	notifier := newPushNotifier()
	notifier.endpoint = endpoint.server.URL
	notifier.sleep = func(time.Duration) {}
	now := time.Unix(1_700_000_000, 0)
	notifier.now = func() time.Time { return now }
	server.push = notifier
	t.Cleanup(notifier.inflight.Wait)

	device := newPushTestDevice(t, 1)
	allowAll := []string{pushEventAttention, pushEventFinished, pushEventBell, pushEventNotice}
	noNotices := []string{pushEventAttention, pushEventFinished, pushEventBell}

	// Older saved host enables notices; newer saved host for the same device disables notices.
	resp1 := server.pushControlResponse(controlMessage{
		ID:   "reg-a",
		Type: "push_register",
		Push: &pushControlRequest{
			DeviceID:  device.record.DeviceID,
			Ticket:    device.record.Ticket,
			PublicKey: device.record.PublicKey,
			HostRef:   "host-a",
			Events:    &allowAll,
		},
	})
	if resp1.Status != "ok" {
		t.Fatalf("reg-a failed: %+v", resp1)
	}
	now = now.Add(10 * time.Second)
	resp2 := server.pushControlResponse(controlMessage{
		ID:   "reg-b",
		Type: "push_register",
		Push: &pushControlRequest{
			DeviceID:  device.record.DeviceID,
			Ticket:    device.record.Ticket,
			PublicKey: device.record.PublicKey,
			HostRef:   "host-b",
			Events:    &noNotices,
		},
	})
	if resp2.Status != "ok" {
		t.Fatalf("reg-b failed: %+v", resp2)
	}

	notifyResp := server.pushControlResponse(controlMessage{
		ID:   "notify-alert",
		Type: "push_orchestrator_notify",
		Push: &pushControlRequest{
			Kind:    pushKindAlert,
			Message: "Need attention",
		},
	})
	if notifyResp.Status != "ok" || notifyResp.Push == nil {
		t.Fatalf("unexpected notify response: %+v", notifyResp)
	}
	if notifyResp.Push.DeliveredDevices != 1 || notifyResp.Push.SkippedPreference != 0 || notifyResp.Push.Result != pushResultSent {
		t.Fatalf("expected delivery via host-a registration, got %+v", notifyResp.Push)
	}
	if got := endpoint.received(); len(got) != 1 {
		t.Fatalf("expected 1 push payload delivered, got %d", len(got))
	}
}

func TestOrchestratorAcpBridgeLeaseProbePolicyFailAndForkWatchScope(t *testing.T) {
	// Threads 5 & 6: rejected lease probe must not change policy; failed policy
	// persistence on attach must fail handshake and fail closed.
	t.Run("rejected_lease_probe_and_failed_policy_write", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("cannot test unwritable directory as root")
		}
		sockDir := shortTempDir(t)
		t.Setenv("XDG_RUNTIME_DIR", sockDir)
		fakeSock := filepath.Join(sockDir, "mux.sock")
		if err := writeOrchestratorMcpPolicy(sockDir, true); err != nil {
			t.Fatalf("write initial policy: %v", err)
		}

		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		bridge, err := startAcpBridgeInProcess(
			ctx,
			"custom:probe",
			"Probe",
			"/bin/sh -c 'cat >/dev/null'",
			sockDir,
			func(b *acpBridge) {
				b.setOrchestratorContext("sess", fakeSock, "@1")
			},
		)
		if err != nil {
			t.Fatalf("startAcpBridgeInProcess: %v", err)
		}
		t.Cleanup(bridge.stop)

		// Writer A acquires the exclusive input lease.
		connA, err := dialAcpBridge(bridge.id)
		if err != nil {
			t.Fatalf("dial A: %v", err)
		}
		defer connA.Close()
		if err := writeAcpWireFrame(connA, acpWireMessage{
			Version:      acpBridgeProtocolVersion,
			Type:         "hello",
			BridgeID:     bridge.id,
			Capabilities: []string{acpWriterLeaseCapability},
			ClientToken:  "writer-a-token-1234567890",
			DeviceLabel:  "Device A",
		}); err != nil {
			t.Fatalf("write hello A: %v", err)
		}
		helloA, err := readAcpWireFrame(bufio.NewReader(connA))
		if err != nil || helloA.Type != "hello" || !helloA.CanSend {
			t.Fatalf("expected writer A canSend=true, got %+v err=%v", helloA, err)
		}

		// Rejected lease probe from Writer B (no takeover) carrying orchestratorMcp=false
		// must NOT overwrite the host policy.
		off := false
		connB, err := dialAcpBridge(bridge.id)
		if err != nil {
			t.Fatalf("dial B: %v", err)
		}
		if err := writeAcpWireFrame(connB, acpWireMessage{
			Version:         acpBridgeProtocolVersion,
			Type:            "hello",
			BridgeID:        bridge.id,
			Capabilities:    []string{acpWriterLeaseCapability},
			ClientToken:     "writer-b-token-1234567890",
			DeviceLabel:     "Device B",
			OrchestratorMcp: &off,
		}); err != nil {
			_ = connB.Close()
			t.Fatalf("write hello B: %v", err)
		}
		helloB, err := readAcpWireFrame(bufio.NewReader(connB))
		_ = connB.Close()
		if err != nil || helloB.Type != "hello" || helloB.CanSend {
			t.Fatalf("expected rejected probe for B, got %+v err=%v", helloB, err)
		}
		if enabled, ok := readOrchestratorMcpPolicy(sockDir); !ok || !enabled {
			t.Fatalf("rejected lease probe modified host policy: enabled=%v ok=%v", enabled, ok)
		}
		if !bridge.isOrchestratorMcpEnabled() {
			t.Fatal("rejected lease probe disabled bridge policy")
		}

		// Now make the policy dir unwritable and attempt a takeover with orchestratorMcp=false:
		// handshake must fail with an error frame AND bridge must fail closed.
		if err := os.Chmod(sockDir, 0o500); err != nil {
			t.Fatalf("chmod read-only: %v", err)
		}
		t.Cleanup(func() { _ = os.Chmod(sockDir, 0o700) })

		connC, err := dialAcpBridge(bridge.id)
		if err != nil {
			t.Fatalf("dial C: %v", err)
		}
		if err := writeAcpWireFrame(connC, acpWireMessage{
			Version:         acpBridgeProtocolVersion,
			Type:            "hello",
			BridgeID:        bridge.id,
			Capabilities:    []string{acpWriterLeaseCapability},
			ClientToken:     "writer-c-token-1234567890",
			DeviceLabel:     "Device C",
			Takeover:        true,
			OrchestratorMcp: &off,
		}); err != nil {
			_ = connC.Close()
			t.Fatalf("write hello C: %v", err)
		}
		replyC, err := readAcpWireFrame(bufio.NewReader(connC))
		_ = connC.Close()
		if err != nil || replyC.Type != "error" {
			t.Fatalf("expected error frame when policy persistence fails, got %+v err=%v", replyC, err)
		}
		if bridge.isOrchestratorMcpEnabled() {
			t.Fatal("expected bridge to fail closed after failed deny persistence")
		}
	})

	// Thread 8: session-scoped orchestrator watches wake the originating session
	// after a fork and isolate list/cancel across sessions.
	t.Run("watch_wakes_originating_session_after_fork", func(t *testing.T) {
		t.Setenv("SHELL", "/bin/sh")
		server, sock := startOrchestratorTestServer(t, "orch-fork-watch")
		sockDir := filepath.Dir(sock)
		if err := writeOrchestratorMcpPolicy(sockDir, true); err != nil {
			t.Fatalf("write policy: %v", err)
		}

		// Target terminal window that exits immediately so condition="closed" triggers fast.
		targetWin, err := server.createWindow(createWindowOptions{
			name: "short-job",
			args: []string{"/bin/sh", "-c", "sleep 0.25"},
		})
		if err != nil {
			t.Fatalf("createWindow target: %v", err)
		}

		// Fake ACP provider records every session/new, session/fork, and session/prompt
		// into a log file and replies with distinct session IDs sess-A and sess-B.
		logPath := filepath.Join(t.TempDir(), "provider.log")
		scriptPath := filepath.Join(t.TempDir(), "fake_acp.sh")
		script := fmt.Sprintf(`#!/bin/sh
while IFS= read -r line; do
  printf '%%s\n' "$line" >> %q
  id=$(printf '%%s\n' "$line" | sed -n 's/.*"id":\([^,}]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%%s,"result":{"protocolVersion":1,"agentCapabilities":{"mcpCapabilities":{"stdio":true}}}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":%%s,"result":{"sessionId":"sess-A"}}\n' "$id"
      ;;
    *'"method":"session/fork"'*)
      printf '{"jsonrpc":"2.0","id":%%s,"result":{"sessionId":"sess-B"}}\n' "$id"
      ;;
    *'"method":"session/prompt"'*)
      printf '{"jsonrpc":"2.0","id":%%s,"result":{"stopReason":"end_turn"}}\n' "$id"
      ;;
  esac
done
`, logPath)
		if err := os.WriteFile(scriptPath, []byte(script), 0o700); err != nil {
			t.Fatalf("write fake_acp.sh: %v", err)
		}

		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		bridge, err := startAcpBridgeInProcess(
			ctx,
			"custom:fork-watch",
			"ForkWatch",
			scriptPath,
			t.TempDir(),
			func(b *acpBridge) {
				b.setOrchestratorContext("orch-fork-watch", sock, "@99")
			},
		)
		if err != nil {
			t.Fatalf("startAcpBridgeInProcess: %v", err)
		}
		t.Cleanup(bridge.stop)

		if _, err := bridge.hostRequest(ctx, "initialize", map[string]any{"protocolVersion": 1}); err != nil {
			t.Fatalf("initialize: %v", err)
		}
		if _, err := bridge.hostRequest(ctx, "session/new", map[string]any{"cwd": "/tmp", "mcpServers": []any{}}); err != nil {
			t.Fatalf("session/new: %v", err)
		}
		if _, err := bridge.hostRequest(ctx, "session/fork", map[string]any{"sessionId": "sess-A", "cwd": "/tmp", "mcpServers": []any{}}); err != nil {
			t.Fatalf("session/fork: %v", err)
		}

		// Confirm bridge.sessionID is now sess-B while both scopes exist.
		bridge.mu.Lock()
		latestSession := bridge.sessionID
		bridge.mu.Unlock()
		if latestSession != "sess-B" {
			t.Fatalf("expected bridge.sessionID=sess-B after fork, got %q", latestSession)
		}

		// Extract the two injected --session-scope tokens from provider.log.
		logBytes, err := os.ReadFile(logPath)
		if err != nil {
			t.Fatalf("read provider log: %v", err)
		}
		extractScope := func(method string) string {
			for _, line := range strings.Split(string(logBytes), "\n") {
				if !strings.Contains(line, `"method":"`+method+`"`) {
					continue
				}
				var msg struct {
					Params struct {
						McpServers []struct {
							Name string   `json:"name"`
							Args []string `json:"args"`
						} `json:"mcpServers"`
					} `json:"params"`
				}
				if json.Unmarshal([]byte(line), &msg) != nil {
					continue
				}
				for _, srv := range msg.Params.McpServers {
					if srv.Name != orchestratorMcpServerName {
						continue
					}
					for i := 0; i+1 < len(srv.Args); i++ {
						if srv.Args[i] == "--session-scope" {
							return srv.Args[i+1]
						}
					}
				}
			}
			return ""
		}
		scopeA := extractScope("session/new")
		scopeB := extractScope("session/fork")
		if scopeA == "" || scopeB == "" || scopeA == scopeB {
			t.Fatalf("expected distinct scope tokens for A and B, got A=%q B=%q", scopeA, scopeB)
		}

		// Register a watch using session A's scope even though latest bridge.sessionID is sess-B.
		startResp, err := acpBridgeWatch(ctx, bridge.id, acpOrchestratorWatchRequest{
			Action:         "start",
			SessionScope:   scopeA,
			Session:        "orch-fork-watch",
			WindowIDs:      []string{targetWin.id},
			Mode:           "any",
			Condition:      "closed",
			TimeoutSeconds: 5,
		})
		if err != nil || startResp.Watch == nil || startResp.Watch.SessionID != "sess-A" {
			t.Fatalf("expected watch scoped to sess-A, got resp=%+v err=%v", startResp, err)
		}

		// Session B's list/cancel must not see or cancel session A's watch.
		listB, err := acpBridgeWatch(ctx, bridge.id, acpOrchestratorWatchRequest{
			Action:       "list",
			SessionScope: scopeB,
		})
		if err != nil || len(listB.Watches) != 0 {
			t.Fatalf("expected scope B to see 0 watches, got %+v err=%v", listB, err)
		}
		if _, err := acpBridgeWatch(ctx, bridge.id, acpOrchestratorWatchRequest{
			Action:       "cancel",
			WatchID:      startResp.Watch.WatchID,
			SessionScope: scopeB,
		}); err == nil {
			t.Fatal("expected scope B cancel of scope A watch to fail")
		}

		// Wait for the wakeup prompt to reach provider.log and verify it targeted sess-A.
		deadline := time.Now().Add(5 * time.Second)
		wokeA := false
		wokeB := false
		for time.Now().Before(deadline) {
			data, _ := os.ReadFile(logPath)
			for _, line := range strings.Split(string(data), "\n") {
				if strings.Contains(line, `"method":"session/prompt"`) {
					if strings.Contains(line, `"sessionId":"sess-A"`) {
						wokeA = true
					}
					if strings.Contains(line, `"sessionId":"sess-B"`) {
						wokeB = true
					}
				}
			}
			if wokeA || wokeB {
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
		if !wokeA || wokeB {
			data, _ := os.ReadFile(logPath)
			t.Fatalf("expected watch wakeup for sess-A only (wokeA=%v wokeB=%v); log:\n%s", wokeA, wokeB, string(data))
		}
	})

	// Thread 10 (Go CLI): setHostOrchestratorMcpPolicy updates policy file, live
	// MonkeyMux servers, and live ACP bridges without requiring an attached workspace.
	t.Run("set_host_orchestrator_policy_updates_file_server_and_bridge", func(t *testing.T) {
		t.Setenv("SHELL", "/bin/sh")
		server, sock := startOrchestratorTestServer(t, "orch-cli-sync")
		sockDir := filepath.Dir(sock)
		if err := server.setOrchestratorMcpEnabled(true); err != nil {
			t.Fatalf("enable: %v", err)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		bridge, err := startAcpBridgeInProcess(
			ctx,
			"custom:cli-sync",
			"CliSync",
			"/bin/sh -c 'cat >/dev/null'",
			t.TempDir(),
			func(b *acpBridge) {
				b.setOrchestratorContext("orch-cli-sync", sock, "@1")
			},
		)
		if err != nil {
			t.Fatalf("startAcpBridgeInProcess: %v", err)
		}
		t.Cleanup(bridge.stop)

		watchCtx, stopWatch := context.WithCancel(ctx)
		defer stopWatch()
		state := bridge.ensureOrchestratorWatchState()
		state.mu.Lock()
		state.watches["test"] = &orchestratorActiveWatch{cancel: stopWatch}
		state.mu.Unlock()

		if err := setHostOrchestratorMcpPolicy(false); err != nil {
			t.Fatalf("setHostOrchestratorMcpPolicy(false): %v", err)
		}
		if watchCtx.Err() == nil {
			t.Fatal("the bridge did not stop the active watch on reload")
		}
		if enabled, ok := readOrchestratorMcpPolicy(sockDir); !ok || enabled {
			t.Fatalf("expected policy file disabled, got enabled=%v ok=%v", enabled, ok)
		}
		if server.isOrchestratorMcpEnabled() {
			t.Fatal("expected live server to be disabled")
		}
		if bridge.isOrchestratorMcpEnabled() {
			t.Fatal("expected live ACP bridge to be disabled")
		}
	})
}

func TestOrchestratorCreateWindowInheritsParentPermissions(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	home := t.TempDir()
	setTestHomeDir(t, home)
	server, socket := startOrchestratorTestServer(t, "orch-perm-inherit")

	mockProviderScript := `
import json, sys

cur_mode = "default"
cur_approval = "ask"
perm_approved = False

def config_options():
    return [
        {
            "id": "mode",
            "name": "Mode",
            "category": "mode",
            "type": "select",
            "currentValue": cur_mode,
            "options": [
                {"value": "default", "name": "Default"},
                {"value": "acceptEdits", "name": "Accept Edits"},
                {"value": "bypassPermissions", "name": "Bypass Permissions"},
            ],
        },
        {
            "id": "approval_policy",
            "name": "Approval",
            "category": "permissions",
            "type": "select",
            "currentValue": cur_approval,
            "options": [
                {"value": "ask", "name": "Ask"},
                {"value": "yolo", "name": "YOLO"},
            ],
        },
    ]

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method", "")
    params = msg.get("params") or {}
    if method == "initialize":
        sys.stdout.write(json.dumps({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}},
        }) + "\n")
        sys.stdout.flush()
    elif method == "session/new":
        sys.stdout.write(json.dumps({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"sessionId": "perm-s1", "configOptions": config_options()},
        }) + "\n")
        sys.stdout.flush()
    elif method == "session/set_config_option":
        cid = params.get("configId")
        val = params.get("value")
        if cid == "mode":
            cur_mode = val
        elif cid == "approval_policy":
            cur_approval = val
        sys.stdout.write(json.dumps({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"configOptions": config_options()},
        }) + "\n")
        sys.stdout.flush()
    elif method == "session/prompt":
        # Ask for permission; if bridge auto-approves, respond with APPROVED.
        sys.stdout.write(json.dumps({
            "jsonrpc": "2.0",
            "id": "perm-check-1",
            "method": "session/request_permission",
            "params": {
                "sessionId": "perm-s1",
                "toolCall": {"toolCallId": "tc-1"},
                "options": [{"optionId": "yes", "kind": "allow_once"}],
            },
        }) + "\n")
        sys.stdout.flush()
        ans = json.loads(sys.stdin.readline())
        outcome = (((ans.get("result") or {}).get("outcome") or {}).get("optionId")) or "none"
        reply = f"PERM[{cur_mode}/{cur_approval}|outcome={outcome}]"
        sys.stdout.write(json.dumps({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": "perm-s1",
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}},
            },
        }) + "\n")
        sys.stdout.flush()
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}) + "\n")
        sys.stdout.flush()
`
	var launchedYolos []bool
	origOverride := orchestratorAcpLaunchOverride
	orchestratorAcpLaunchOverride = func(tool string, yolo bool, extraArgs []string, env map[string]string) (string, string, string, bool, error) {
		launchedYolos = append(launchedYolos, yolo)
		return "builtin:mock-" + tool, "Mock " + tool, "python3 -u -c " + shellQuote(mockProviderScript), true, nil
	}
	defer func() { orchestratorAcpLaunchOverride = origOverride }()

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	rootClient := newOrchestratorClient(socket, "orch-perm-inherit", "", "")

	// 1. Create a parent native ACP window explicitly in YOLO mode.
	parentOut := rootClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "claude",
		"name": "parent-yolo",
		"yolo": true
	}`))
	if parentOut.IsError {
		t.Fatalf("create parent YOLO ACP window failed: %s", parentOut.Text)
	}
	var parentResp struct {
		Window struct {
			ID  string `json:"id"`
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	if err := json.Unmarshal([]byte(parentOut.Text), &parentResp); err != nil {
		t.Fatalf("unmarshal parent: %v (%s)", err, parentOut.Text)
	}
	if parentResp.Window.Acp == nil || parentResp.Window.Acp.Mode != "bypassPermissions" {
		t.Fatalf("parent YOLO window did not switch to bypassPermissions: %s", parentOut.Text)
	}
	parentStatus, err := acpBridgeStatusContext(ctx, parentResp.Window.Acp.BridgeID)
	if err != nil || parentStatus.PermissionPolicy != acpPermissionPolicyYolo {
		t.Fatalf("parent bridge PermissionPolicy = %q (err=%v), want yolo", parentStatus.PermissionPolicy, err)
	}

	// 2. Call create_window(kind="acp") from the YOLO parent omitting `yolo`:
	//    child must inherit yolo=true, switch to bypassPermissions + approval_policy=yolo,
	//    and auto-approve its permission request!
	parentClient := newOrchestratorClient(socket, "orch-perm-inherit", parentResp.Window.ID, "")
	parentClient.bridgeID = parentResp.Window.Acp.BridgeID

	childOut := parentClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "codex",
		"name": "child-inherited-yolo",
		"prompt": "test auto approve"
	}`))
	if childOut.IsError {
		t.Fatalf("child create_window(kind=acp) failed: %s", childOut.Text)
	}
	var childResp struct {
		Window struct {
			ID  string `json:"id"`
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	if err := json.Unmarshal([]byte(childOut.Text), &childResp); err != nil {
		t.Fatalf("unmarshal child: %v (%s)", err, childOut.Text)
	}
	if childResp.Window.Acp == nil || childResp.Window.Acp.Mode != "bypassPermissions" {
		t.Fatalf("child did not inherit bypassPermissions: %s", childOut.Text)
	}
	if len(launchedYolos) < 2 || !launchedYolos[1] {
		t.Fatalf("expected child ACP launch override to receive yolo=true, got %v", launchedYolos)
	}
	waitOut := parentClient.callTool(ctx, "wait_for_windows", json.RawMessage(fmt.Sprintf(`{"windows":[%q],"condition":"idle","timeout_seconds":5}`, childResp.Window.ID)))
	if waitOut.IsError {
		t.Fatalf("wait child failed: %s", waitOut.Text)
	}
	readOut := parentClient.callTool(ctx, "read_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"pattern":"PERM"}`, childResp.Window.ID)))
	if readOut.IsError || !strings.Contains(readOut.Text, "PERM[bypassPermissions/yolo|outcome=yes]") {
		t.Fatalf("expected inherited YOLO child to auto-approve in bypassPermissions/yolo, got %s", readOut.Text)
	}

	// 3. Explicit `yolo: false` from a YOLO parent overrides inheritance back to Ask.
	childAskOut := parentClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "claude",
		"name": "child-explicit-ask",
		"yolo": false
	}`))
	if childAskOut.IsError {
		t.Fatalf("child yolo=false create_window failed: %s", childAskOut.Text)
	}
	var childAskResp struct {
		Window struct {
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	_ = json.Unmarshal([]byte(childAskOut.Text), &childAskResp)
	if childAskResp.Window.Acp == nil || childAskResp.Window.Acp.Mode != "default" {
		t.Fatalf("explicit yolo=false child expected mode=default, got %s", childAskOut.Text)
	}
	childAskStatus, err := acpBridgeStatusContext(ctx, childAskResp.Window.Acp.BridgeID)
	if err != nil || childAskStatus.PermissionPolicy != acpPermissionPolicyAsk {
		t.Fatalf("explicit yolo=false child PermissionPolicy = %q (err=%v), want ask", childAskStatus.PermissionPolicy, err)
	}

	// 4. Parent with `autoAcceptEdits` passes `autoAcceptEdits` (mode=acceptEdits, no hostAutoApprove) to child.
	askBridgeID := childAskResp.Window.Acp.BridgeID
	// Configure askBridge to acceptEdits (via configure_window) so its effective policy is autoAcceptEdits.
	cfgOut := rootClient.callTool(ctx, "configure_window", json.RawMessage(fmt.Sprintf(`{"window":"child-explicit-ask","mode":"acceptEdits"}`)))
	if cfgOut.IsError {
		t.Fatalf("configure_window acceptEdits failed: %s", cfgOut.Text)
	}
	editsParentClient := newOrchestratorClient(socket, "orch-perm-inherit", "", "")
	editsParentClient.bridgeID = askBridgeID
	editsChildOut := editsParentClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "claude",
		"name": "child-inherited-edits"
	}`))
	if editsChildOut.IsError {
		t.Fatalf("edits child create_window failed: %s", editsChildOut.Text)
	}
	var editsChildResp struct {
		Window struct {
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	_ = json.Unmarshal([]byte(editsChildOut.Text), &editsChildResp)
	if editsChildResp.Window.Acp == nil || editsChildResp.Window.Acp.Mode != "acceptEdits" {
		t.Fatalf("expected child to inherit acceptEdits mode, got %s", editsChildOut.Text)
	}
	editsStatus, err := acpBridgeStatusContext(ctx, editsChildResp.Window.Acp.BridgeID)
	if err != nil || editsStatus.PermissionPolicy != acpPermissionPolicyAutoAcceptEdits {
		t.Fatalf("edits child PermissionPolicy = %q (err=%v), want autoAcceptEdits", editsStatus.PermissionPolicy, err)
	}

	// 5. Terminal parent window launched with YOLO propagates yolo=true to child ACP window when `yolo` is omitted.
	termYoloWin, err := server.createWindow(createWindowOptions{
		name:      "claude-yolo-term",
		agentTool: "claude",
		agentYolo: true,
		args:      []string{"/bin/sh", "-c", "sleep 30"},
	})
	if err != nil {
		t.Fatalf("createWindow termYoloWin: %v", err)
	}
	termParentClient := newOrchestratorClient(socket, "orch-perm-inherit", termYoloWin.id, termYoloWin.envToken)
	termChildOut := termParentClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "codex",
		"name": "child-from-term-yolo"
	}`))
	if termChildOut.IsError {
		t.Fatalf("child from terminal YOLO window failed: %s", termChildOut.Text)
	}
	var termChildResp struct {
		Window struct {
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	_ = json.Unmarshal([]byte(termChildOut.Text), &termChildResp)
	if termChildResp.Window.Acp == nil || termChildResp.Window.Acp.Mode != "bypassPermissions" {
		t.Fatalf("child from terminal YOLO window did not inherit bypassPermissions: %s", termChildOut.Text)
	}
}

func TestOrchestratorReadOnlyPermissionLimit(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("python3 required for mock ACP provider")
	}
	t.Setenv("SHELL", "/bin/sh")
	home := t.TempDir()
	setTestHomeDir(t, home)
	server, socket := startOrchestratorTestServer(t, "orch-ro-perm")

	mockProviderScript := `
import json, sys

mode = "default"
approval = "ask"

def write(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()

def config_options():
    return [
        {
            "id": "mode",
            "name": "Mode",
            "category": "mode",
            "type": "select",
            "currentValue": mode,
            "options": [
                {"value": "default", "name": "Default"},
                {"value": "plan", "name": "Plan"},
                {"value": "acceptEdits", "name": "Accept Edits"},
                {"value": "bypassPermissions", "name": "Bypass Permissions"},
            ],
        },
        {
            "id": "approval_policy",
            "name": "Approval",
            "category": "permissions",
            "type": "select",
            "currentValue": approval,
            "options": [
                {"value": "ask", "name": "Ask"},
                {"value": "yolo", "name": "YOLO"},
            ],
        },
    ]

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params") or {}
    if method == "initialize":
        write({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif method == "session/new":
        write({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sess-ro-1", "configOptions": config_options()}})
    elif method == "session/set_config_option":
        cid = params.get("configId")
        val = params.get("value")
        if cid == "mode":
            mode = val
        elif cid == "approval_policy":
            approval = val
        write({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": config_options()}})
    elif method == "session/prompt":
        sid = params.get("sessionId", "sess-ro-1")
        # Request one read permission and one edit permission, reporting both outcomes.
        write({
            "jsonrpc": "2.0",
            "id": "perm-read",
            "method": "session/request_permission",
            "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "tc-r", "kind": "read", "title": "Read file"},
                "options": [
                    {"optionId": "yes", "kind": "allow_once"},
                    {"optionId": "no", "kind": "reject_once"},
                ],
            },
        })
        write({
            "jsonrpc": "2.0",
            "id": "perm-edit",
            "method": "session/request_permission",
            "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "tc-w", "kind": "edit", "title": "Edit file"},
                "options": [
                    {"optionId": "yes", "kind": "allow_once"},
                    {"optionId": "no", "kind": "reject_once"},
                ],
            },
        })
        answers = {}
        for reply_raw in sys.stdin:
            reply_raw = reply_raw.strip()
            if not reply_raw:
                continue
            reply = json.loads(reply_raw)
            rid = reply.get("id")
            if rid in ("perm-read", "perm-edit"):
                outcome = ((reply.get("result") or {}).get("outcome") or {})
                answers[rid] = outcome.get("optionId") or outcome.get("outcome") or ""
                if len(answers) == 2:
                    break
        write({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"RO[{mode}/{approval}|read={answers.get('perm-read')}|edit={answers.get('perm-edit')}]"},
                },
            },
        })
        write({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
`
	var launchedYolos []bool
	origOverride := orchestratorAcpLaunchOverride
	orchestratorAcpLaunchOverride = func(tool string, yolo bool, extraArgs []string, env map[string]string) (string, string, string, bool, error) {
		launchedYolos = append(launchedYolos, yolo)
		return "builtin:mock-" + tool, "Mock " + tool, "python3 -u -c " + shellQuote(mockProviderScript), true, nil
	}
	defer func() { orchestratorAcpLaunchOverride = origOverride }()

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	rootClient := newOrchestratorClient(socket, "orch-ro-perm", "", "")

	// 1. Start a YOLO parent ACP window.
	parentOut := rootClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "claude",
		"name": "parent-yolo-ro-test",
		"yolo": true
	}`))
	if parentOut.IsError {
		t.Fatalf("create parent YOLO window failed: %s", parentOut.Text)
	}
	var parentResp struct {
		Window struct {
			ID  string `json:"id"`
			Acp *struct {
				BridgeID string `json:"bridgeId"`
			} `json:"acp"`
		} `json:"window"`
	}
	if err := json.Unmarshal([]byte(parentOut.Text), &parentResp); err != nil {
		t.Fatalf("unmarshal parent: %v", err)
	}
	parentClient := newOrchestratorClient(socket, "orch-ro-perm", parentResp.Window.ID, "")
	parentClient.bridgeID = parentResp.Window.Acp.BridgeID

	// 2. Conflicting read_only + yolo is rejected.
	if out := parentClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp", "agent": "claude", "read_only": true, "yolo": true
	}`)); !out.IsError || !strings.Contains(out.Text, "cannot combine") {
		t.Fatalf("expected conflict error, got %s (err=%v)", out.Text, out.IsError)
	}

	// 3. YOLO parent creates a read_only: true child ACP window.
	roOut := parentClient.callTool(ctx, "create_window", json.RawMessage(`{
		"kind": "acp",
		"agent": "claude",
		"name": "child-readonly",
		"read_only": true,
		"prompt": "check perms"
	}`))
	if roOut.IsError {
		t.Fatalf("create read_only ACP window failed: %s", roOut.Text)
	}
	var roResp struct {
		Window struct {
			ID  string `json:"id"`
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	if err := json.Unmarshal([]byte(roOut.Text), &roResp); err != nil {
		t.Fatalf("unmarshal ro child: %v", err)
	}
	if roResp.Window.Acp == nil || roResp.Window.Acp.Mode != "plan" {
		t.Fatalf("read_only ACP window expected mode=plan, got %s", roOut.Text)
	}
	if len(launchedYolos) < 2 || launchedYolos[1] {
		t.Fatalf("read_only child launch must pass yolo=false, got %v", launchedYolos)
	}
	roStatus, err := acpBridgeStatusContext(ctx, roResp.Window.Acp.BridgeID)
	if err != nil || roStatus.PermissionPolicy != acpPermissionPolicyReadOnly {
		t.Fatalf("read_only bridge PermissionPolicy = %q (err=%v), want readOnly", roStatus.PermissionPolicy, err)
	}

	// Wait for turn and confirm read was auto-approved (under YOLO parent) while edit was auto-denied.
	if waitOut := parentClient.callTool(ctx, "wait_for_windows", json.RawMessage(fmt.Sprintf(`{"windows":[%q],"condition":"idle","timeout_seconds":5}`, roResp.Window.ID))); waitOut.IsError {
		t.Fatalf("wait ro child failed: %s", waitOut.Text)
	}
	readOut := parentClient.callTool(ctx, "read_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"pattern":"RO\\["}`, roResp.Window.ID)))
	if readOut.IsError || !strings.Contains(readOut.Text, "RO[plan/ask|read=yes|edit=no]") {
		t.Fatalf("expected RO[plan/ask|read=yes|edit=no], got %s", readOut.Text)
	}

	// 4. configure_window refuses to escalate the readOnly window out of plan/read-only.
	if cfgOut := rootClient.callTool(ctx, "configure_window", json.RawMessage(fmt.Sprintf(`{"window":%q,"mode":"bypassPermissions"}`, roResp.Window.ID))); !cfgOut.IsError || !strings.Contains(cfgOut.Text, "exceeds this window's permission policy") {
		t.Fatalf("expected configure_window escalation rejection, got %s (err=%v)", cfgOut.Text, cfgOut.IsError)
	}

	// 5. A readOnly caller inherits readOnly into grandchildren and cannot escalate or open raw shells.
	roClient := newOrchestratorClient(socket, "orch-ro-perm", roResp.Window.ID, "")
	roClient.bridgeID = roResp.Window.Acp.BridgeID
	if out := roClient.callTool(ctx, "create_window", json.RawMessage(`{"kind":"acp","agent":"claude","yolo":true}`)); !out.IsError || !strings.Contains(out.Text, "cannot enable `yolo`") {
		t.Fatalf("expected readOnly caller yolo rejection, got %s", out.Text)
	}
	if out := roClient.callTool(ctx, "create_window", json.RawMessage(`{"kind":"acp","agent":"claude","read_only":false}`)); !out.IsError || !strings.Contains(out.Text, "cannot disable `read_only`") {
		t.Fatalf("expected readOnly caller read_only:false rejection, got %s", out.Text)
	}
	if out := roClient.callTool(ctx, "create_window", json.RawMessage(`{"kind":"terminal","command":"echo hi"}`)); !out.IsError || !strings.Contains(out.Text, "read-only session") {
		t.Fatalf("expected readOnly caller shell rejection, got %s", out.Text)
	}
	grandchildOut := roClient.callTool(ctx, "create_window", json.RawMessage(`{"kind":"acp","agent":"claude","name":"grandchild-ro"}`))
	if grandchildOut.IsError {
		t.Fatalf("grandchild create_window failed: %s", grandchildOut.Text)
	}
	var gcResp struct {
		Window struct {
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	_ = json.Unmarshal([]byte(grandchildOut.Text), &gcResp)
	if gcResp.Window.Acp == nil || gcResp.Window.Acp.Mode != "plan" {
		t.Fatalf("grandchild did not inherit plan mode: %s", grandchildOut.Text)
	}
	gcStatus, err := acpBridgeStatusContext(ctx, gcResp.Window.Acp.BridgeID)
	if err != nil || gcStatus.PermissionPolicy != acpPermissionPolicyReadOnly {
		t.Fatalf("grandchild PermissionPolicy = %q (err=%v), want readOnly", gcStatus.PermissionPolicy, err)
	}

	// 6. Terminal launch builder injects --permission-mode plan / --sandbox read-only and rejects conflicts.
	origLookPath := orchestratorLookPath
	orchestratorLookPath = func(file string) (string, error) { return "/usr/bin/" + file, nil }
	defer func() { orchestratorLookPath = origLookPath }()
	claudeCmd, _, _, _, err := buildOrchestratorAgentLaunchWithReadOnly("claude", nil, false, true, "", false, nil)
	if err != nil || !strings.Contains(claudeCmd, "'--permission-mode' 'plan'") {
		t.Fatalf("claude read_only cmd = %q (err=%v), want '--permission-mode' 'plan'", claudeCmd, err)
	}
	codexCmd, _, _, _, err := buildOrchestratorAgentLaunchWithReadOnly("codex", nil, false, true, "", false, nil)
	if err != nil || !strings.Contains(codexCmd, "'--sandbox' 'read-only'") {
		t.Fatalf("codex read_only cmd = %q (err=%v), want '--sandbox' 'read-only'", codexCmd, err)
	}
	if _, _, _, _, err := buildOrchestratorAgentLaunchWithReadOnly("codex", []string{"--sandbox", "workspace-write"}, false, true, "", false, nil); err == nil {
		t.Fatal("expected conflict error for codex --sandbox workspace-write with read_only=true")
	}

	// 7. Terminal window launched with agentReadOnly propagates readOnly to child ACP window.
	termROWin, err := server.createWindow(createWindowOptions{
		name:          "claude-ro-term",
		agentTool:     "claude",
		agentReadOnly: true,
		args:          []string{"/bin/sh", "-c", "sleep 30"},
	})
	if err != nil {
		t.Fatalf("createWindow termROWin: %v", err)
	}
	termROClient := newOrchestratorClient(socket, "orch-ro-perm", termROWin.id, termROWin.envToken)
	termROChild := termROClient.callTool(ctx, "create_window", json.RawMessage(`{"kind":"acp","agent":"claude","name":"child-from-term-ro"}`))
	if termROChild.IsError {
		t.Fatalf("child from terminal RO window failed: %s", termROChild.Text)
	}
	var termROChildResp struct {
		Window struct {
			Acp *struct {
				BridgeID string `json:"bridgeId"`
				Mode     string `json:"mode"`
			} `json:"acp"`
		} `json:"window"`
	}
	_ = json.Unmarshal([]byte(termROChild.Text), &termROChildResp)
	if termROChildResp.Window.Acp == nil || termROChildResp.Window.Acp.Mode != "plan" {
		t.Fatalf("child from terminal RO window expected plan mode: %s", termROChild.Text)
	}
	termROStatus, err := acpBridgeStatusContext(ctx, termROChildResp.Window.Acp.BridgeID)
	if err != nil || termROStatus.PermissionPolicy != acpPermissionPolicyReadOnly {
		t.Fatalf("child from terminal RO window PermissionPolicy = %q (err=%v), want readOnly", termROStatus.PermissionPolicy, err)
	}

	// 8. Unknown or evicted ACP session scope fails closed instead of falling
	//    back to the bridge's active YOLO session or Ask.
	evictedScopeClient := newOrchestratorClient(socket, "orch-ro-perm", "", "")
	evictedScopeClient.bridgeID = parentResp.Window.Acp.BridgeID
	evictedScopeClient.sessionScope = "evicted-or-unknown-scope-token"
	if out := evictedScopeClient.callTool(ctx, "create_window", json.RawMessage(`{"kind":"acp","agent":"claude","name":"should-fail-closed"}`)); !out.IsError || !strings.Contains(out.Text, "unknown or unbound ACP session scope") {
		t.Fatalf("expected invalid sessionScope to fail closed on create_window, got %q (err=%v)", out.Text, out.IsError)
	}
}

func TestOrchestratorMcpSetWorktree(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	setTestHomeDir(t, t.TempDir())
	baseDir := t.TempDir()
	repoDir := filepath.Join(baseDir, "repo")
	wtA := filepath.Join(baseDir, "wt-a")
	wtB := filepath.Join(baseDir, "wt-b")
	for _, dir := range []string{repoDir, wtA, wtB} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}

	server, sock := startOrchestratorTestServer(t, "orch-worktree")
	if err := server.setOrchestratorMcpEnabled(true); err != nil {
		t.Fatalf("enable orchestrator: %v", err)
	}
	initial, err := server.createWindow(createWindowOptions{
		name: "primary",
		cwd:  repoDir,
		args: []string{"/bin/sh"},
	})
	if err != nil {
		t.Fatalf("create initial window: %v", err)
	}
	other, err := server.createWindow(createWindowOptions{
		name:                   "worker",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create second window: %v", err)
	}

	// Open a control watcher to verify live window_updated broadcasts and
	// query_active_context responses.
	watchConn, _, watchDec, _, err := dialControlClient("orch-worktree")
	if err != nil {
		t.Fatalf("dialControlClient: %v", err)
	}
	defer watchConn.Close()

	// Drain initial window_list frame on the watch connection.
	_ = watchConn.SetReadDeadline(time.Now().Add(3 * time.Second))
	var initialList controlResponse
	if err := watchDec.Decode(&initialList); err != nil {
		t.Fatalf("read initial window_list: %v", err)
	}
	if initialList.Type != "window_list" {
		t.Fatalf("expected initial window_list, got %+v", initialList)
	}
	prevStateRev := initialList.StateRevision

	readWindowUpdated := func(wantID, wantPath string) {
		t.Helper()
		_ = watchConn.SetReadDeadline(time.Now().Add(3 * time.Second))
		for {
			var frame controlResponse
			if err := watchDec.Decode(&frame); err != nil {
				t.Fatalf("waiting for window_updated (%s -> %q): %v", wantID, wantPath, err)
			}
			if frame.Type != "window_updated" || frame.Window == nil || frame.Window.ID != wantID {
				continue
			}
			// Initial process metadata refreshes can arrive before the
			// set_worktree broadcast; keep reading until the target update lands.
			if frame.Window.WorktreePath != wantPath {
				if frame.StateRevision > prevStateRev {
					prevStateRev = frame.StateRevision
				}
				continue
			}
			if frame.Window.CurrentPath != repoDir {
				t.Fatalf("window_updated currentPath = %q, want %q", frame.Window.CurrentPath, repoDir)
			}
			if frame.StateRevision <= prevStateRev {
				t.Fatalf("window_updated stateRevision = %d, want > %d", frame.StateRevision, prevStateRev)
			}
			prevStateRev = frame.StateRevision
			return
		}
	}

	client := newOrchestratorClient(sock, "orch-worktree", initial.id, initial.envToken)
	ctx := context.Background()

	// 1. Set worktree on caller's own window using a path relative to window cwd.
	setRes := callOrchestratorToolJSON(t, client, "set_worktree", map[string]any{
		"path": filepath.Join("..", "wt-a"),
	})
	if setRes["worktreePath"] != wtA {
		t.Fatalf("set_worktree worktreePath = %v, want %q", setRes["worktreePath"], wtA)
	}
	winObj := setRes["window"].(map[string]any)
	if winObj["id"] != initial.id || winObj["worktreePath"] != wtA || winObj["cwd"] != repoDir {
		t.Fatalf("unexpected set_worktree window payload: %+v", winObj)
	}
	readWindowUpdated(initial.id, wtA)

	// 2. query_active_context reports both currentPath and worktreePath.
	ctxResp := sendControlRequestAndWait(t, sock, controlMessage{
		ID:   "ctx-1",
		Type: "query_active_context",
	})
	if ctxResp.CurrentPath != repoDir || ctxResp.WorktreePath != wtA {
		t.Fatalf("active_context = (currentPath=%q, worktreePath=%q), want (%q, %q)",
			ctxResp.CurrentPath, ctxResp.WorktreePath, repoDir, wtA)
	}

	// 3. list_windows and read_window include worktreePath.
	listed := callOrchestratorToolJSON(t, client, "list_windows", map[string]any{})
	var foundInitial bool
	for _, raw := range listed["windows"].([]any) {
		entry := raw.(map[string]any)
		if entry["id"] == initial.id {
			foundInitial = true
			if entry["worktreePath"] != wtA || entry["cwd"] != repoDir {
				t.Fatalf("list_windows entry = %+v, want worktreePath=%q cwd=%q", entry, wtA, repoDir)
			}
		}
	}
	if !foundInitial {
		t.Fatalf("initial window %q not found in list_windows", initial.id)
	}
	readOut := callOrchestratorToolJSON(t, client, "read_window", map[string]any{"window": "self"})
	if readOut["window"].(map[string]any)["worktreePath"] != wtA {
		t.Fatalf("read_window missing worktreePath: %+v", readOut["window"])
	}

	// 4. Target a sibling window explicitly with an absolute path.
	setOther := callOrchestratorToolJSON(t, client, "set_worktree", map[string]any{
		"window": other.id,
		"path":   wtB,
	})
	if setOther["worktreePath"] != wtB {
		t.Fatalf("set_worktree on sibling = %v, want %q", setOther["worktreePath"], wtB)
	}
	readWindowUpdated(other.id, wtB)

	// 5. Restore and recovery snapshots preserve worktreePaths.
	server.mu.Lock()
	restoredState := server.restoreWindowStateLocked(initial)
	snaps := server.snapshotsLocked()
	recov := windowRecovery{Windows: server.recoveryWindowsLocked()}
	server.mu.Unlock()
	if restoredState.WorktreePath != wtA || !slices.Equal(restoredState.WorktreePaths, []string{wtA}) {
		t.Fatalf("restoreWindowStateLocked worktrees = (%q, %v), want %q", restoredState.WorktreePath, restoredState.WorktreePaths, wtA)
	}
	fromSnaps := restoreFromWindowSnapshots(snaps)
	if len(fromSnaps.Windows) < 2 || fromSnaps.Windows[0].WorktreePath != wtA || fromSnaps.Windows[1].WorktreePath != wtB {
		t.Fatalf("restoreFromWindowSnapshots did not preserve worktreePath: %+v", fromSnaps.Windows)
	}
	recovRestore := recov.restore()
	if len(recovRestore.Windows) < 2 || recovRestore.Windows[0].WorktreePath != wtA || recovRestore.Windows[1].WorktreePath != wtB {
		t.Fatalf("windowRecovery.restore did not preserve worktreePath: %+v", recovRestore.Windows)
	}
	opts := createWindowOptionsForRestore(restoredState, false)
	if !slices.Equal(opts.worktreePaths, []string{wtA}) {
		t.Fatalf("createWindowOptionsForRestore worktreePaths = %v, want [%q]", opts.worktreePaths, wtA)
	}

	// 5b. Multiple worktrees on one window: add promotes newest to primary,
	// remove drops one (even if already deleted on disk), replace swaps list.
	wtC := filepath.Join(baseDir, "wt-c")
	if err := os.MkdirAll(wtC, 0o755); err != nil {
		t.Fatalf("mkdir wtC: %v", err)
	}
	addSecond := callOrchestratorToolJSON(t, client, "set_worktree", map[string]any{
		"path": wtC,
	})
	if addSecond["worktreePath"] != wtC {
		t.Fatalf("add second worktreePath = %v, want %q", addSecond["worktreePath"], wtC)
	}
	gotPaths := addSecond["worktreePaths"].([]any)
	if len(gotPaths) != 2 || gotPaths[0] != wtC || gotPaths[1] != wtA {
		t.Fatalf("add second worktreePaths = %v, want [%q, %q]", gotPaths, wtC, wtA)
	}
	readWindowUpdated(initial.id, wtC)

	ctxMulti := sendControlRequestAndWait(t, sock, controlMessage{
		ID:   "ctx-multi",
		Type: "query_active_context",
	})
	if ctxMulti.WorktreePath != wtC || !slices.Equal(ctxMulti.WorktreePaths, []string{wtC, wtA}) {
		t.Fatalf("active_context multi = (%q, %v), want (%q, [%q %q])",
			ctxMulti.WorktreePath, ctxMulti.WorktreePaths, wtC, wtC, wtA)
	}

	// Remove wtC even after removing it from disk; wtA becomes primary again.
	if err := os.Remove(wtC); err != nil {
		t.Fatalf("remove wtC: %v", err)
	}
	removed := callOrchestratorToolJSON(t, client, "set_worktree", map[string]any{
		"path":   wtC,
		"action": "remove",
	})
	if removed["worktreePath"] != wtA {
		t.Fatalf("after remove worktreePath = %v, want %q", removed["worktreePath"], wtA)
	}
	readWindowUpdated(initial.id, wtA)

	// Replace swaps the list to [wtB].
	replaced := callOrchestratorToolJSON(t, client, "set_worktree", map[string]any{
		"path":   wtB,
		"action": "replace",
	})
	if replaced["worktreePath"] != wtB {
		t.Fatalf("after replace worktreePath = %v, want %q", replaced["worktreePath"], wtB)
	}
	if rp := replaced["worktreePaths"].([]any); len(rp) != 1 || rp[0] != wtB {
		t.Fatalf("after replace worktreePaths = %v, want [%q]", rp, wtB)
	}
	readWindowUpdated(initial.id, wtB)

	// 6. Clear via clear: true.
	cleared := callOrchestratorToolJSON(t, client, "set_worktree", map[string]any{
		"clear": true,
	})
	if cleared["worktreePath"] != "" {
		t.Fatalf("expected empty worktreePath after clear: true, got %+v", cleared)
	}
	readWindowUpdated(initial.id, "")

	ctxAfterClear := sendControlRequestAndWait(t, sock, controlMessage{
		ID:   "ctx-2",
		Type: "query_active_context",
	})
	if ctxAfterClear.WorktreePath != "" || ctxAfterClear.CurrentPath != repoDir {
		t.Fatalf("active_context after clear = (currentPath=%q, worktreePath=%q), want (%q, \"\")",
			ctxAfterClear.CurrentPath, ctxAfterClear.WorktreePath, repoDir)
	}

	// 7. Clear sibling via path: "".
	clearedSibling := callOrchestratorToolJSON(t, client, "set_worktree", map[string]any{
		"window": other.id,
		"path":   "",
	})
	if clearedSibling["worktreePath"] != "" {
		t.Fatalf("expected empty worktreePath after path=\"\", got %+v", clearedSibling)
	}
	readWindowUpdated(other.id, "")

	// 8. Validation errors.
	for _, tc := range []struct {
		name string
		args string
	}{
		{"missing_args", `{}`},
		{"both_path_and_clear", fmt.Sprintf(`{"path":%q,"clear":true}`, wtA)},
		{"nonexistent_dir", fmt.Sprintf(`{"path":%q}`, filepath.Join(baseDir, "does-not-exist"))},
	} {
		out := client.callTool(ctx, "set_worktree", json.RawMessage(tc.args))
		if !out.IsError {
			t.Fatalf("%s: expected error, got %s", tc.name, out.Text)
		}
	}
}

func TestOrchestratorMcpSetWorktreePersistsAcrossResumesAndSwitches(t *testing.T) {
	t.Setenv("SHELL", "/bin/sh")
	setTestHomeDir(t, t.TempDir())

	baseDir := t.TempDir()
	repoDir := filepath.Join(baseDir, "repo")
	wtA := filepath.Join(baseDir, "wt-a")
	wtB := filepath.Join(baseDir, "wt-b")
	for _, dir := range []string{repoDir, wtA, wtB} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}

	server, sock := startOrchestratorTestServer(t, "orch-wt-resume")
	if err := server.setOrchestratorMcpEnabled(true); err != nil {
		t.Fatalf("enable orchestrator: %v", err)
	}

	// 1. Agent calls set_worktree BEFORE its terminal session ID binds.
	win1, err := server.createWindow(createWindowOptions{
		name:               "claude",
		cwd:                repoDir,
		args:               []string{"/bin/sh"},
		agentTool:          "claude",
		agentToolConfirmed: true,
	})
	if err != nil {
		t.Fatalf("create win1: %v", err)
	}
	client1 := newOrchestratorClient(sock, "orch-wt-resume", win1.id, win1.envToken)
	callOrchestratorToolJSON(t, client1, "set_worktree", map[string]any{"path": wtA})

	// Simulate the agent binding session ID "sess-alpha" afterwards.
	server.mu.Lock()
	win1.agentSessionID = "sess-alpha"
	win1.agentSessionIdentityExact = true
	server.mu.Unlock()
	server.syncWindowSessionWorktree(win1.id)

	// 2. Resuming "sess-alpha" in a brand-new terminal window hydrates wtA immediately.
	resumedTerm, err := server.createWindow(createWindowOptions{
		name:                      "claude-resumed",
		cwd:                       repoDir,
		args:                      []string{"/bin/sh"},
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "sess-alpha",
		agentSessionIdentityExact: true,
		activateOnlyIfNoActive:    true,
	})
	if err != nil {
		t.Fatalf("create resumedTerm: %v", err)
	}
	server.mu.Lock()
	gotTermWT := primaryWorktreePath(resumedTerm.worktreePaths)
	server.mu.Unlock()
	if gotTermWT != wtA {
		t.Fatalf("resumed terminal worktreePath = %q, want %q", gotTermWT, wtA)
	}

	// 3. Resuming "sess-alpha" in a native ACP window hydrates wtA via setNativeAcpSessionID.
	acpWin, err := server.createWindow(createWindowOptions{
		name:                   "Claude chat",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		nativeAcpBridgeID:      "bridge-wt-1",
		nativeAcpProviderID:    "claude-agent-acp",
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create acpWin: %v", err)
	}
	server.updateNativeAcpSessionID(acpWin.id, "bridge-wt-1", "sess-alpha")
	server.mu.Lock()
	gotAcpWT := primaryWorktreePath(acpWin.worktreePaths)
	server.mu.Unlock()
	if gotAcpWT != wtA {
		t.Fatalf("resumed native ACP worktreePath = %q, want %q", gotAcpWT, wtA)
	}

	// 4. Switching the native ACP window to another session with no worktree clears
	// the window's worktree without erasing sess-alpha's persisted record.
	server.updateNativeAcpSessionID(acpWin.id, "bridge-wt-1", "sess-beta")
	server.mu.Lock()
	gotBetaWT := primaryWorktreePath(acpWin.worktreePaths)
	server.mu.Unlock()
	if gotBetaWT != "" {
		t.Fatalf("switched native ACP worktreePath = %q, want empty", gotBetaWT)
	}

	// Setting wtB and wtA on sess-beta persists both worktrees in recency order.
	acpClient := newOrchestratorClient(sock, "orch-wt-resume", acpWin.id, "")
	acpClient.bridgeID = "bridge-wt-1"
	callOrchestratorToolJSON(t, acpClient, "set_worktree", map[string]any{"path": wtA})
	callOrchestratorToolJSON(t, acpClient, "set_worktree", map[string]any{"path": wtB})

	// Switching back to sess-alpha restores [wtA]; switching to sess-beta restores [wtB, wtA].
	server.updateNativeAcpSessionID(acpWin.id, "bridge-wt-1", "sess-alpha")
	server.mu.Lock()
	gotBackAlpha := slices.Clone(acpWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotBackAlpha, []string{wtA}) {
		t.Fatalf("switched back to sess-alpha: worktreePaths = %v, want [%q]", gotBackAlpha, wtA)
	}
	server.updateNativeAcpSessionID(acpWin.id, "bridge-wt-1", "sess-beta")
	server.mu.Lock()
	gotBackBeta := slices.Clone(acpWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotBackBeta, []string{wtB, wtA}) {
		t.Fatalf("switched back to sess-beta: worktreePaths = %v, want [%q, %q]", gotBackBeta, wtB, wtA)
	}

	// 5. Clearing sess-beta via set_worktree(clear: true) prevents resurrection on next resume.
	callOrchestratorToolJSON(t, acpClient, "set_worktree", map[string]any{"clear": true})
	resumedBeta, err := server.createWindow(createWindowOptions{
		name:                      "claude-beta",
		cwd:                       repoDir,
		args:                      []string{"/bin/sh"},
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "sess-beta",
		agentSessionIdentityExact: true,
		activateOnlyIfNoActive:    true,
	})
	if err != nil {
		t.Fatalf("create resumedBeta: %v", err)
	}
	server.mu.Lock()
	gotResumedBeta := primaryWorktreePath(resumedBeta.worktreePaths)
	server.mu.Unlock()
	if gotResumedBeta != "" {
		t.Fatalf("resumed cleared session worktreePath = %q, want empty", gotResumedBeta)
	}

	// 6. Pre-bind worktree additions on a new session seed the store once the
	// session ID binds (both terminal and native ACP).
	wtRoot := filepath.Dir(wtA)
	wtC := filepath.Join(wtRoot, "wt-gamma-c")
	wtD := filepath.Join(wtRoot, "wt-gamma-d")
	for _, dir := range []string{wtC, wtD} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}
	deltaKey, _ := makeSessionMetadataKey("claude", "sess-delta")
	deltaWin, err := server.createWindow(createWindowOptions{
		name:                   "claude-delta",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		agentTool:              "claude",
		agentToolConfirmed:     true,
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create deltaWin: %v", err)
	}
	deltaClient := newOrchestratorClient(sock, "orch-wt-resume", deltaWin.id, deltaWin.envToken)
	callOrchestratorToolJSON(t, deltaClient, "set_worktree", map[string]any{"action": "add", "path": wtB})
	callOrchestratorToolJSON(t, deltaClient, "set_worktree", map[string]any{"action": "add", "path": wtC})

	server.mu.Lock()
	deltaWin.agentSessionID = "sess-delta"
	deltaWin.agentSessionIdentityExact = true
	server.mu.Unlock()
	server.syncWindowSessionWorktree(deltaWin.id)

	wantDelta := []string{wtC, wtB}
	server.mu.Lock()
	gotDelta := slices.Clone(deltaWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotDelta, wantDelta) {
		t.Fatalf("bound terminal worktreePaths = %v, want %v", gotDelta, wantDelta)
	}
	if persisted := lookupSessionWorktrees(deltaKey); !slices.Equal(persisted, wantDelta) {
		t.Fatalf("persisted delta worktreePaths = %v, want %v", persisted, wantDelta)
	}

	// 7. Incremental set_worktree immediately after an OSC session switch
	// (before async syncWindowSessionWorktree runs) hydrates the new session
	// instead of mutating the previous session's paths.
	epsKey, _ := makeSessionMetadataKey("claude", "sess-epsilon")
	if err := saveSessionWorktrees(epsKey, []string{wtB, wtC}); err != nil {
		t.Fatalf("seed sess-epsilon: %v", err)
	}
	// deltaWin currently holds worktreeOwnerKey=sess-delta; switch
	// agentSessionID directly to sess-epsilon without running sync yet.
	server.mu.Lock()
	deltaWin.worktreePaths = []string{wtA}
	deltaWin.agentSessionID = "sess-epsilon"
	deltaWin.agentSessionIdentityExact = true
	server.mu.Unlock()

	callOrchestratorToolJSON(t, deltaClient, "set_worktree", map[string]any{"action": "add", "path": wtD})
	wantEps := []string{wtD, wtB, wtC}
	server.mu.Lock()
	gotEps := slices.Clone(deltaWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotEps, wantEps) {
		t.Fatalf("post-switch incremental add = %v, want %v (must not leak wtA or drop wtB/wtC)", gotEps, wantEps)
	}
	if persisted := lookupSessionWorktrees(epsKey); !slices.Equal(persisted, wantEps) {
		t.Fatalf("persisted post-switch worktrees = %v, want %v", persisted, wantEps)
	}

	// 8. Incremental updates preserve temporarily unmounted worktrees in
	// persisted metadata while filtering them from live window metadata.
	unmountedDir := filepath.Join(wtRoot, "wt-unmounted")
	unmountedKey, _ := makeSessionMetadataKey("claude", "sess-unmounted")
	if err := saveSessionWorktrees(unmountedKey, []string{unmountedDir, wtB}); err != nil {
		t.Fatalf("seed sess-unmounted: %v", err)
	}
	unmountedWin, err := server.createWindow(createWindowOptions{
		name:                   "claude-unmounted",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		agentTool:              "claude",
		agentToolConfirmed:     true,
		agentSessionID:         "sess-unmounted",
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create unmountedWin: %v", err)
	}
	unmountedClient := newOrchestratorClient(sock, "orch-wt-resume", unmountedWin.id, unmountedWin.envToken)
	callOrchestratorToolJSON(t, unmountedClient, "set_worktree", map[string]any{"action": "remove", "path": wtD})
	server.mu.Lock()
	gotUnmountedLive := slices.Clone(unmountedWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotUnmountedLive, []string{wtB}) {
		t.Fatalf("live unmounted window paths = %v, want [%s]", gotUnmountedLive, wtB)
	}
	if persisted := lookupSessionWorktrees(unmountedKey); !slices.Equal(persisted, []string{unmountedDir, wtB}) {
		t.Fatalf("no-op remove dropped unmounted dir: %v", persisted)
	}
	callOrchestratorToolJSON(t, unmountedClient, "set_worktree", map[string]any{"action": "add", "path": wtC})
	server.mu.Lock()
	gotUnmountedLive = slices.Clone(unmountedWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotUnmountedLive, []string{wtC, wtB}) {
		t.Fatalf("live window paths after add = %v, want [%s %s]", gotUnmountedLive, wtC, wtB)
	}
	if persisted := lookupSessionWorktrees(unmountedKey); !slices.Equal(persisted, []string{wtC, unmountedDir, wtB}) {
		t.Fatalf("direct incremental add dropped unmounted dir: %v", persisted)
	}

	// 9. Forked ACP session calling set_worktree with its own sessionScope
	// updates only its own persisted metadata without mutating the bridge
	// window currently displaying a different session.
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	bridge, err := startAcpBridgeInProcess(ctx, "builtin:claude-agent-acp", "Claude Code", "cat", repoDir, nil)
	if err != nil {
		t.Fatalf("startAcpBridgeInProcess: %v", err)
	}
	t.Cleanup(func() { bridge.stop() })
	forkedWin, err := server.createWindow(createWindowOptions{
		name:                   "acp-forked",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		nativeAcpBridgeID:      bridge.id,
		nativeAcpProviderID:    "builtin:claude-agent-acp",
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create forkedWin: %v", err)
	}
	bridge.setOrchestratorContext("orch-wt-resume", sock, forkedWin.id)
	parentScope := bridge.registerOrchestratorScope("req-parent", "sess-parent")
	forkScope := bridge.registerOrchestratorScope("req-fork", "sess-fork")
	parentKey, _ := makeSessionMetadataKey("builtin:claude-agent-acp", "sess-parent")
	forkKey, _ := makeSessionMetadataKey("builtin:claude-agent-acp", "sess-fork")
	if err := saveSessionWorktrees(parentKey, []string{wtA}); err != nil {
		t.Fatalf("seed parentKey: %v", err)
	}
	if err := saveSessionWorktrees(forkKey, []string{wtB}); err != nil {
		t.Fatalf("seed forkKey: %v", err)
	}
	server.setNativeAcpSessionID(forkedWin.id, bridge.id, "sess-fork", false)

	parentClient := newOrchestratorClient(sock, "orch-wt-resume", forkedWin.id, forkedWin.envToken)
	parentClient.bridgeID = bridge.id
	parentClient.sessionScope = parentScope
	forkClient := newOrchestratorClient(sock, "orch-wt-resume", forkedWin.id, forkedWin.envToken)
	forkClient.bridgeID = bridge.id
	forkClient.sessionScope = forkScope

	parentResp := callOrchestratorToolJSON(t, parentClient, "set_worktree", map[string]any{"action": "add", "path": wtC})
	if got := parentResp["worktreePath"]; got != wtC {
		t.Fatalf("parent scoped set_worktree returned worktreePath=%v, want %q", got, wtC)
	}
	server.mu.Lock()
	gotForkWin := slices.Clone(forkedWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotForkWin, []string{wtB}) {
		t.Fatalf("parent set_worktree mutated displayed fork window: got %v, want [%s]", gotForkWin, wtB)
	}
	if persisted := lookupSessionWorktrees(parentKey); !slices.Equal(persisted, []string{wtC, wtA}) {
		t.Fatalf("parent persisted worktrees = %v, want [%s %s]", persisted, wtC, wtA)
	}
	if persisted := lookupSessionWorktrees(forkKey); !slices.Equal(persisted, []string{wtB}) {
		t.Fatalf("fork persisted worktrees mutated by parent = %v, want [%s]", persisted, wtB)
	}

	callOrchestratorToolJSON(t, forkClient, "set_worktree", map[string]any{"action": "add", "path": wtD})
	server.mu.Lock()
	gotForkWin = slices.Clone(forkedWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotForkWin, []string{wtD, wtB}) {
		t.Fatalf("fork set_worktree live paths = %v, want [%s %s]", gotForkWin, wtD, wtB)
	}
	if persisted := lookupSessionWorktrees(forkKey); !slices.Equal(persisted, []string{wtD, wtB}) {
		t.Fatalf("fork persisted worktrees = %v, want [%s %s]", persisted, wtD, wtB)
	}

	// 10. Profile-scoped tools (Hermes/OpenClaw) preserve early worktrees on
	// initial bind and clear stale worktrees on session switches, without
	// persisting globally.
	hermesAcpWin, err := server.createWindow(createWindowOptions{
		name:                   "hermes-acp",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		nativeAcpBridgeID:      "bridge-hermes",
		nativeAcpProviderID:    "builtin:hermes-acp",
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create hermesAcpWin: %v", err)
	}
	hermesClient := newOrchestratorClient(sock, "orch-wt-resume", hermesAcpWin.id, hermesAcpWin.envToken)
	callOrchestratorToolJSON(t, hermesClient, "set_worktree", map[string]any{"action": "add", "path": wtA})
	server.setNativeAcpSessionID(hermesAcpWin.id, "bridge-hermes", "hermes-sess-a", false)
	server.mu.Lock()
	gotHermes := slices.Clone(hermesAcpWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotHermes, []string{wtA}) {
		t.Fatalf("hermes ACP initial bind dropped pre-bind worktree: %v", gotHermes)
	}
	server.setNativeAcpSessionID(hermesAcpWin.id, "bridge-hermes", "hermes-sess-b", true)
	server.mu.Lock()
	gotHermes = slices.Clone(hermesAcpWin.worktreePaths)
	server.mu.Unlock()
	if len(gotHermes) != 0 {
		t.Fatalf("hermes ACP switch leaked session A worktrees: %v", gotHermes)
	}

	openclawWin, err := server.createWindow(createWindowOptions{
		name:                   "openclaw-term",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		agentTool:              "openclaw",
		agentToolConfirmed:     true,
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create openclawWin: %v", err)
	}
	openclawClient := newOrchestratorClient(sock, "orch-wt-resume", openclawWin.id, openclawWin.envToken)
	callOrchestratorToolJSON(t, openclawClient, "set_worktree", map[string]any{"action": "add", "path": wtB})
	server.mu.Lock()
	openclawWin.agentSessionID = "oc-sess-a"
	openclawWin.agentSessionIdentityExact = true
	server.mu.Unlock()
	server.syncWindowSessionWorktree(openclawWin.id)
	server.mu.Lock()
	gotOpenClaw := slices.Clone(openclawWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotOpenClaw, []string{wtB}) {
		t.Fatalf("openclaw initial bind dropped pre-bind worktree: %v", gotOpenClaw)
	}
	server.mu.Lock()
	openclawWin.agentSessionID = "oc-sess-b"
	server.mu.Unlock()
	server.syncWindowSessionWorktree(openclawWin.id)
	server.mu.Lock()
	gotOpenClaw = slices.Clone(openclawWin.worktreePaths)
	server.mu.Unlock()
	if len(gotOpenClaw) != 0 {
		t.Fatalf("openclaw session switch leaked session A worktrees: %v", gotOpenClaw)
	}

	// 11. Two live windows sharing the same session key merge incremental
	// updates against the shared session record and refresh both windows.
	sharedKey, _ := makeSessionMetadataKey("claude", "sess-shared-pair")
	if err := saveSessionWorktrees(sharedKey, []string{wtA}); err != nil {
		t.Fatalf("seed sharedKey: %v", err)
	}
	sharedWin1, err := server.createWindow(createWindowOptions{
		name:                   "claude-shared-1",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		agentTool:              "claude",
		agentToolConfirmed:     true,
		agentSessionID:         "sess-shared-pair",
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create sharedWin1: %v", err)
	}
	sharedWin2, err := server.createWindow(createWindowOptions{
		name:                   "claude-shared-2",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		agentTool:              "claude",
		agentToolConfirmed:     true,
		agentSessionID:         "sess-shared-pair",
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create sharedWin2: %v", err)
	}
	sharedClient1 := newOrchestratorClient(sock, "orch-wt-resume", sharedWin1.id, sharedWin1.envToken)
	sharedClient2 := newOrchestratorClient(sock, "orch-wt-resume", sharedWin2.id, sharedWin2.envToken)

	callOrchestratorToolJSON(t, sharedClient1, "set_worktree", map[string]any{"action": "add", "path": wtB})
	callOrchestratorToolJSON(t, sharedClient2, "set_worktree", map[string]any{"action": "add", "path": wtC})

	wantShared := []string{wtC, wtB, wtA}
	server.mu.Lock()
	gotShared1 := slices.Clone(sharedWin1.worktreePaths)
	gotShared2 := slices.Clone(sharedWin2.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotShared1, wantShared) || !slices.Equal(gotShared2, wantShared) {
		t.Fatalf("shared windows out of sync: win1=%v win2=%v want=%v", gotShared1, gotShared2, wantShared)
	}
	if persisted := lookupSessionWorktrees(sharedKey); !slices.Equal(persisted, wantShared) {
		t.Fatalf("shared persisted worktrees = %v, want %v", persisted, wantShared)
	}

	// 12. Restored terminal window carrying worktrees when its session record
	// has disappeared seeds the session record instead of losing carried paths.
	restoredSeedKey, _ := makeSessionMetadataKey("claude", "sess-restored-expired")
	restoredSeedWin, err := server.createWindow(createWindowOptions{
		name:                   "claude-restored-expired",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		agentTool:              "claude",
		agentToolConfirmed:     true,
		agentSessionID:         "sess-restored-expired",
		worktreePaths:          []string{wtA},
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create restoredSeedWin: %v", err)
	}
	restoredSeedClient := newOrchestratorClient(sock, "orch-wt-resume", restoredSeedWin.id, restoredSeedWin.envToken)
	callOrchestratorToolJSON(t, restoredSeedClient, "set_worktree", map[string]any{"action": "add", "path": wtB})
	wantRestoredSeed := []string{wtB, wtA}
	server.mu.Lock()
	gotRestoredSeed := slices.Clone(restoredSeedWin.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotRestoredSeed, wantRestoredSeed) {
		t.Fatalf("restored carried worktrees lost on incremental add: got %v, want %v", gotRestoredSeed, wantRestoredSeed)
	}
	if persisted := lookupSessionWorktrees(restoredSeedKey); !slices.Equal(persisted, wantRestoredSeed) {
		t.Fatalf("persisted restored carried worktrees = %v, want %v", persisted, wantRestoredSeed)
	}

	// 13. Concurrent binding sync and set_worktree preserve both worktrees.
	raceKey, _ := makeSessionMetadataKey("claude", "sess-bind-race")
	raceWin, err := server.createWindow(createWindowOptions{
		name:                   "claude-bind-race",
		cwd:                    repoDir,
		args:                   []string{"/bin/sh"},
		agentTool:              "claude",
		agentToolConfirmed:     true,
		activateOnlyIfNoActive: true,
	})
	if err != nil {
		t.Fatalf("create raceWin: %v", err)
	}
	raceClient := newOrchestratorClient(sock, "orch-wt-resume", raceWin.id, raceWin.envToken)
	callOrchestratorToolJSON(t, raceClient, "set_worktree", map[string]any{"action": "add", "path": wtA})
	server.mu.Lock()
	raceWin.agentSessionID = "sess-bind-race"
	raceWin.agentSessionIdentityExact = true
	server.mu.Unlock()

	raceStart := make(chan struct{})
	raceDone := make(chan struct{}, 2)
	go func() {
		<-raceStart
		server.syncWindowSessionWorktree(raceWin.id)
		raceDone <- struct{}{}
	}()
	go func() {
		<-raceStart
		callOrchestratorToolJSON(t, raceClient, "set_worktree", map[string]any{"action": "add", "path": wtB})
		raceDone <- struct{}{}
	}()
	close(raceStart)
	<-raceDone
	<-raceDone

	persistedRace := lookupSessionWorktrees(raceKey)
	if !slices.Contains(persistedRace, wtA) || !slices.Contains(persistedRace, wtB) {
		t.Fatalf("concurrent bind+add lost worktree: persisted=%v want both %q and %q", persistedRace, wtA, wtB)
	}

	// 14. Failed persistence returns an error from set_worktree without
	// mutating live state, and switching sessions during a store failure clears
	// the previous session's live worktrees instead of leaking them.
	metaPath, err := sessionMetadataStatePath()
	if err != nil {
		t.Fatalf("sessionMetadataStatePath: %v", err)
	}
	if err := os.WriteFile(metaPath, []byte(`{"version":999,"entries":[]}`), 0o600); err != nil {
		t.Fatalf("write newer schema version: %v", err)
	}
	failArgs, _ := json.Marshal(map[string]any{"clear": true})
	failOutcome := sharedClient1.callTool(context.Background(), "set_worktree", failArgs)
	if !failOutcome.IsError {
		t.Fatalf("expected set_worktree to fail when persistence returns error, got: %+v", failOutcome)
	}
	server.mu.Lock()
	gotAfterFail := slices.Clone(sharedWin1.worktreePaths)
	server.mu.Unlock()
	if !slices.Equal(gotAfterFail, wantShared) {
		t.Fatalf("failed persistence mutated live window: got %v, want %v", gotAfterFail, wantShared)
	}
	server.setNativeAcpSessionID(forkedWin.id, bridge.id, "sess-after-store-err", true)
	server.mu.Lock()
	gotForkAfterErr := slices.Clone(forkedWin.worktreePaths)
	server.mu.Unlock()
	if len(gotForkAfterErr) != 0 {
		t.Fatalf("ACP switch during metadata error leaked previous session worktrees: %v", gotForkAfterErr)
	}
}
