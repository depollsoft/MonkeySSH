//go:build windows

package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

var (
	fakeClaudeWindowsExeOnce sync.Once
	fakeClaudeWindowsExeData []byte
	fakeClaudeWindowsExeErr  error
)

func writeFakeClaudeWindowsExe(t *testing.T, path string, version string, logPath string) {
	t.Helper()
	fakeClaudeWindowsExeOnce.Do(func() {
		dir, err := os.MkdirTemp("", "monkeymux-fake-claude-*")
		if err != nil {
			fakeClaudeWindowsExeErr = err
			return
		}
		defer os.RemoveAll(dir)
		src := `package main

import (
	"fmt"
	"os"
	"strings"
	"time"
)

func main() {
	version := os.Getenv("FAKE_CLAUDE_VERSION")
	if len(os.Args) > 1 && os.Args[1] == "--version" {
		fmt.Printf("%s (Claude Code)\n", version)
		return
	}
	if logPath := os.Getenv("FAKE_CLAUDE_LOG"); logPath != "" {
		f, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err == nil {
			_, _ = fmt.Fprintf(f, "%s|%s\n", version, strings.Join(os.Args[1:], " "))
			_ = f.Close()
		}
	}
	time.Sleep(60 * time.Second)
}
`
		srcPath := filepath.Join(dir, "main.go")
		outPath := filepath.Join(dir, "claude.exe")
		if err := os.WriteFile(srcPath, []byte(src), 0o600); err != nil {
			fakeClaudeWindowsExeErr = err
			return
		}
		cmd := exec.Command("go", "build", "-o", outPath, srcPath)
		if out, err := cmd.CombinedOutput(); err != nil {
			fakeClaudeWindowsExeErr = os.ErrInvalid
			t.Logf("go build fake claude.exe failed: %v\n%s", err, string(out))
			return
		}
		fakeClaudeWindowsExeData, fakeClaudeWindowsExeErr = os.ReadFile(outPath)
	})
	if fakeClaudeWindowsExeErr != nil {
		t.Fatalf("build fake claude.exe: %v", fakeClaudeWindowsExeErr)
	}
	if err := os.WriteFile(path, fakeClaudeWindowsExeData, 0o700); err != nil {
		t.Fatalf("write fake claude.exe: %v", err)
	}
	t.Setenv("FAKE_CLAUDE_VERSION", version)
	t.Setenv("FAKE_CLAUDE_LOG", logPath)
}

func windowsSleepCommand() string {
	return "ping -n 60 127.0.0.1 >nul"
}

func TestPromoteWindowToAcpPreservesWindowIDOrderPinAndCwdWindows(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("MONKEYMUX_SHELL", "cmd.exe")

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	workDir := filepath.Join(home, "project")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "launch.log")
	claudePath := filepath.Join(binDir, "claude.exe")
	writeFakeClaudeWindowsExe(t, claudePath, "1.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	origStart := startAcpBridgeForPromote
	origArgs := nativeAcpWindowArguments
	origStop := stopNativeAcpBridgeForWindow
	origConsoleList := windowsConsoleProcessListForPromote
	t.Cleanup(func() {
		startAcpBridgeForPromote = origStart
		nativeAcpWindowArguments = origArgs
		stopNativeAcpBridgeForWindow = origStop
		windowsConsoleProcessListForPromote = origConsoleList
	})
	// Avoid spawning `monkeymux.test.exe --internal-console-process-list` inside
	// `go test`; descendant capture through Toolhelp covers the real child tree.
	windowsConsoleProcessListForPromote = func(int) []int { return nil }

	const promotedBridgeID = "abcdef0123456789abcdef0123456789"
	reqCtx, cancelReq := context.WithCancel(context.Background())
	defer cancelReq()
	var startedProviderID, startedCwd string
	var startedBridge *acpBridge
	startAcpBridgeForPromote = func(
		startCtx context.Context,
		providerID string,
		provider string,
		_ string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		cancelReq()
		if err := startCtx.Err(); err != nil {
			t.Errorf("startAcpBridgeForPromote context canceled by caller disconnect: %v", err)
		}
		startedProviderID = providerID
		startedCwd = cwd
		bridge := &acpBridge{
			id:         promotedBridgeID,
			providerID: providerID,
			provider:   provider,
			cwd:        cwd,
			state:      "running",
			servedDone: make(chan struct{}),
		}
		if configure != nil {
			configure(bridge)
		}
		startedBridge = bridge
		return bridge, nil
	}
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return []string{"cmd.exe", "/c", windowsSleepCommand()}, nil
	}
	stopNativeAcpBridgeForWindow = func(string) error { return nil }

	server := newMuxServer("promote-inplace-win")
	t.Cleanup(server.close)

	w0, err := server.createWindow(createWindowOptions{
		name:    "shell-0",
		cwd:     home,
		command: windowsSleepCommand(),
		pinned:  true,
	})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	const sessionUUID = "11111111-1111-4111-8111-111111111111"
	w1, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       workDir,
		command:                   claudePath,
		pinned:                    true,
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            sessionUUID,
		agentSessionIdentityExact: true,
	})
	if err != nil {
		t.Fatalf("create w1: %v", err)
	}
	w2, err := server.createWindow(createWindowOptions{
		name:    "shell-2",
		cwd:     home,
		command: windowsSleepCommand(),
	})
	if err != nil {
		t.Fatalf("create w2: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}
	waitUntil(t, 15*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		return strings.Contains(string(data), "1.0.0|")
	}, func() {
		t.Fatalf("timed out waiting for fake claude.exe to start")
	})

	promoted, bridgeID, tool, sessionID, err := server.promoteWindowToAcp(reqCtx, controlMessage{
		ID:         "req-promote-win",
		Type:       "promote_window_to_acp",
		WindowID:   w1.id,
		ProviderID: "builtin:claude-agent-acp",
		Provider:   "Claude Code",
		Command:    "claude-agent-acp",
		Cwd:        workDir,
	})
	if err != nil {
		t.Fatalf("promoteWindowToAcp failed on Windows: %v", err)
	}
	if promoted.id != w1.id {
		t.Fatalf("promoted window ID = %q, want preserved %q", promoted.id, w1.id)
	}
	if bridgeID != promotedBridgeID || tool != "claude" || sessionID != sessionUUID {
		t.Fatalf("promoted metadata = (%q, %q, %q), want (%q, claude, %q)",
			bridgeID, tool, sessionID, promotedBridgeID, sessionUUID)
	}
	if startedProviderID != "builtin:claude-agent-acp" || startedCwd != workDir {
		t.Fatalf("bridge started with (%q, %q), want (builtin:claude-agent-acp, %q)",
			startedProviderID, startedCwd, workDir)
	}
	server.mu.Lock()
	_, trackedInProcess := server.inProcessBridges[promotedBridgeID]
	server.mu.Unlock()
	if !trackedInProcess {
		t.Fatalf("promoted bridge %q was not registered in server.inProcessBridges", promotedBridgeID)
	}
	if startedBridge == nil || startedBridge.resumeSessionID != sessionUUID {
		t.Fatalf("promoted bridge resumeSessionID = %q, want %q", startedBridge.resumeSessionID, sessionUUID)
	}

	// Give the old process exit goroutine time to run and confirm it does NOT
	// close the replacement window sharing the same @N ID.
	time.Sleep(150 * time.Millisecond)

	snaps := server.snapshots()
	if len(snaps) != 3 {
		t.Fatalf("window count = %d, want 3", len(snaps))
	}
	if snaps[0].ID != w0.id || snaps[1].ID != w1.id || snaps[2].ID != w2.id {
		t.Fatalf("window order = [%s, %s, %s], want [%s, %s, %s]",
			snaps[0].ID, snaps[1].ID, snaps[2].ID, w0.id, w1.id, w2.id)
	}
	if !snaps[1].Pinned || !snaps[1].Active || snaps[1].Index != 1 {
		t.Fatalf("promoted snapshot = %+v, want pinned=true active=true index=1", snaps[1])
	}
	if snaps[1].NativeAcpBridgeID != promotedBridgeID || snaps[1].NativeAcpProviderID != "builtin:claude-agent-acp" {
		t.Fatalf("promoted ACP fields = (%q, %q)", snaps[1].NativeAcpBridgeID, snaps[1].NativeAcpProviderID)
	}
	if snaps[1].NativeAcpSessionID != sessionUUID {
		t.Fatalf("promoted NativeAcpSessionID = %q, want %q", snaps[1].NativeAcpSessionID, sessionUUID)
	}
	if normalizedMetadataPath(snaps[1].CurrentPath) != normalizedMetadataPath(workDir) {
		t.Fatalf("promoted cwd = %q, want %q", snaps[1].CurrentPath, workDir)
	}
}

func TestPromoteWindowToAcpRejectsUnverifiedAndMismatchedProviderWindows(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("MONKEYMUX_SHELL", "cmd.exe")

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "launch.log")
	claudePath := filepath.Join(binDir, "claude.exe")
	writeFakeClaudeWindowsExe(t, claudePath, "1.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	server := newMuxServer("promote-guards-win")
	t.Cleanup(server.close)

	unverified, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       home,
		command:                   claudePath,
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "11111111-1111-4111-8111-111111111111",
		agentSessionIdentityExact: false,
	})
	if err != nil {
		t.Fatalf("create unverified window: %v", err)
	}
	waitUntil(t, 15*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		return strings.Contains(string(data), "1.0.0|")
	}, func() {
		t.Fatalf("timed out waiting for fake claude.exe")
	})

	if _, _, _, _, err := server.promoteWindowToAcp(context.Background(), controlMessage{
		ID:         "req-unverified-win",
		Type:       "promote_window_to_acp",
		WindowID:   unverified.id,
		ProviderID: "builtin:claude-agent-acp",
		Provider:   "Claude Code",
		Command:    "claude-agent-acp",
		Cwd:        home,
	}); err == nil || !strings.Contains(err.Error(), "exact") {
		t.Fatalf("expected unverified session identity error, got %v", err)
	}

	server.mu.Lock()
	unverified.agentSessionIdentityExact = true
	server.mu.Unlock()

	if _, _, _, _, err := server.promoteWindowToAcp(context.Background(), controlMessage{
		ID:         "req-mismatch-win",
		Type:       "promote_window_to_acp",
		WindowID:   unverified.id,
		ProviderID: "builtin:codex-acp",
		Provider:   "Codex",
		Command:    "codex-acp",
		Cwd:        home,
	}); err == nil || !strings.Contains(err.Error(), "does not match") {
		t.Fatalf("expected mismatched provider error, got %v", err)
	}

	origClaim := claimAcpSessionStartForPromote
	t.Cleanup(func() { claimAcpSessionStartForPromote = origClaim })
	claimAcpSessionStartForPromote = func(_ context.Context, _ string, _ string, _ string) (*acpBridgeInfo, func(), error) {
		return &acpBridgeInfo{ID: "existing-bridge"}, func() {}, nil
	}
	if _, _, _, _, err := server.promoteWindowToAcp(context.Background(), controlMessage{
		ID:         "req-already-open-win",
		Type:       "promote_window_to_acp",
		WindowID:   unverified.id,
		ProviderID: "builtin:claude-agent-acp",
		Provider:   "Claude Code",
		Command:    "claude-agent-acp",
		Cwd:        home,
	}); err == nil || !strings.Contains(err.Error(), "already open") {
		t.Fatalf("expected already-open session error, got %v", err)
	}

	server.mu.Lock()
	stillRestarting := unverified.restarting
	stillClosing := unverified.closing
	server.mu.Unlock()
	if stillRestarting || stillClosing {
		t.Fatalf("window flags not rolled back after claim conflict: restarting=%v closing=%v", stillRestarting, stillClosing)
	}
	if snaps := server.snapshots(); len(snaps) != 1 || snaps[0].ID != unverified.id || snaps[0].NativeAcpBridgeID != "" {
		t.Fatalf("window should remain intact terminal after rejected promote: %+v", snaps)
	}
}

func TestDemoteAcpWindowToTerminalPreservesWindowIDOrderPinAndCwdWindows(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("MONKEYMUX_SHELL", "cmd.exe")

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	workDir := filepath.Join(home, "repo")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "demote.log")
	claudePath := filepath.Join(binDir, "claude.exe")
	writeFakeClaudeWindowsExe(t, claudePath, "2.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	origStop := stopNativeAcpBridgeIfIdleForDemote
	t.Cleanup(func() { stopNativeAcpBridgeIfIdleForDemote = origStop })
	var stoppedBridge atomic.Value
	var stoppedSession atomic.Value
	stopNativeAcpBridgeIfIdleForDemote = func(id string, sessionID string) error {
		stoppedBridge.Store(id)
		stoppedSession.Store(sessionID)
		return nil
	}

	server := newMuxServer("demote-inplace-win")
	t.Cleanup(server.close)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	const parentSessionUUID = "22222222-2222-4222-8222-222222222222"
	const forkSessionUUID = "33333333-3333-4333-8333-333333333333"

	w0, err := server.createWindow(createWindowOptions{
		name:    "shell-0",
		cwd:     home,
		command: windowsSleepCommand(),
		pinned:  true,
	})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	w1, err := server.createWindow(createWindowOptions{
		name:                "Claude Code",
		cwd:                 workDir,
		command:             windowsSleepCommand(),
		pinned:              true,
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "builtin:claude-agent-acp",
	})
	if err != nil {
		t.Fatalf("create native window w1: %v", err)
	}
	server.seedNativeAcpSessionID(w1.id, bridgeID, forkSessionUUID)
	w2, err := server.createWindow(createWindowOptions{
		name:    "shell-2",
		cwd:     home,
		command: windowsSleepCommand(),
	})
	if err != nil {
		t.Fatalf("create w2: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}

	demoted, err := server.demoteAcpWindowToTerminal(controlMessage{
		ID:             "req-demote-win",
		Type:           "demote_acp_window_to_terminal",
		WindowID:       w1.id,
		AgentSessionID: parentSessionUUID,
	})
	if err != nil {
		t.Fatalf("demoteAcpWindowToTerminal failed on Windows: %v", err)
	}
	if got, _ := stoppedBridge.Load().(string); got != bridgeID {
		t.Fatalf("stopped bridge = %q, want %q", got, bridgeID)
	}
	if got, _ := stoppedSession.Load().(string); got != parentSessionUUID {
		t.Fatalf("stopped session = %q, want %q", got, parentSessionUUID)
	}
	if demoted.id != w1.id {
		t.Fatalf("demoted window ID = %q, want preserved %q", demoted.id, w1.id)
	}

	snaps := server.snapshots()
	if len(snaps) != 3 {
		t.Fatalf("window count = %d, want 3", len(snaps))
	}
	if snaps[0].ID != w0.id || snaps[1].ID != w1.id || snaps[2].ID != w2.id {
		t.Fatalf("window order = [%s, %s, %s], want [%s, %s, %s]",
			snaps[0].ID, snaps[1].ID, snaps[2].ID, w0.id, w1.id, w2.id)
	}
	if !snaps[1].Pinned || !snaps[1].Active || snaps[1].Index != 1 {
		t.Fatalf("demoted snapshot = %+v, want pinned=true active=true index=1", snaps[1])
	}
	if snaps[1].NativeAcpBridgeID != "" || snaps[1].AgentTool != "claude" || snaps[1].AgentSessionID != parentSessionUUID || !snaps[1].AgentSessionIdentityExact {
		t.Fatalf("demoted agent snapshot = %+v", snaps[1])
	}

	waitUntil(t, 15*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		text := string(data)
		return strings.Contains(text, "2.0.0|") && strings.Contains(text, "--resume "+parentSessionUUID)
	}, func() {
		data, _ := os.ReadFile(logPath)
		t.Fatalf("timed out waiting for demoted claude --resume on Windows; log=%q", string(data))
	})
}

func TestDemoteAcpWindowRejectsNonResumableAgentWithoutStoppingBridgeWindows(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("MONKEYMUX_SHELL", "cmd.exe")

	origStop := stopNativeAcpBridgeIfIdleForDemote
	t.Cleanup(func() { stopNativeAcpBridgeIfIdleForDemote = origStop })
	var stopCalls atomic.Int32
	stopNativeAcpBridgeIfIdleForDemote = func(string, string) error {
		stopCalls.Add(1)
		return nil
	}

	server := newMuxServer("demote-non-resumable-win")
	t.Cleanup(server.close)

	const bridgeID = "fedcba9876543210fedcba9876543210"
	win, err := server.createWindow(createWindowOptions{
		name:                "Hermes",
		cwd:                 home,
		command:             windowsSleepCommand(),
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "builtin:hermes-acp",
	})
	if err != nil {
		t.Fatalf("create hermes native window: %v", err)
	}
	server.seedNativeAcpSessionID(win.id, bridgeID, "session-1")

	if _, err := server.demoteAcpWindowToTerminal(controlMessage{
		ID:       "req-demote-hermes-win",
		Type:     "demote_acp_window_to_terminal",
		WindowID: win.id,
	}); err == nil || !strings.Contains(err.Error(), "does not support resuming") {
		t.Fatalf("expected non-resumable error, got %v", err)
	}
	if stopCalls.Load() != 0 {
		t.Fatalf("bridge stop should not be called for non-resumable agent")
	}
	if snaps := server.snapshots(); len(snaps) != 1 || snaps[0].NativeAcpBridgeID != bridgeID {
		t.Fatalf("native ACP window should remain intact: %+v", snaps)
	}
}

type fakePromoteWindowsProcess struct {
	pid      int
	hungUp   bool
	killed   bool
	onHangup func()
	onKill   func()
}

func (p *fakePromoteWindowsProcess) Pid() int    { return p.pid }
func (p *fakePromoteWindowsProcess) Wait() error { return nil }
func (p *fakePromoteWindowsProcess) Hangup() {
	p.hungUp = true
	if p.onHangup != nil {
		p.onHangup()
	}
}
func (p *fakePromoteWindowsProcess) Kill() {
	p.killed = true
	if p.onKill != nil {
		p.onKill()
	}
}

func TestGracefulShutdownWindowForPromoteTerminatesChildrenAndWaitsCodexLockWindows(t *testing.T) {
	origReadTable := windowsReadProcessTableForPromote
	origConsoleList := windowsConsoleProcessListForPromote
	origCreationTime := windowsProcessCreationTimeForPromote
	origAlive := windowsTrackedProcessAliveForPromote
	origTerminate := windowsTerminateTrackedProcessForPromote
	origCodexWait := waitForCodexSessionOnPromote
	t.Cleanup(func() {
		windowsReadProcessTableForPromote = origReadTable
		windowsConsoleProcessListForPromote = origConsoleList
		windowsProcessCreationTimeForPromote = origCreationTime
		windowsTrackedProcessAliveForPromote = origAlive
		windowsTerminateTrackedProcessForPromote = origTerminate
		waitForCodexSessionOnPromote = origCodexWait
	})

	const (
		leaderPID    = 4001
		childPID     = 4002
		unrelatedPID = 4099
	)
	startedAt := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	alive := map[int]bool{
		leaderPID:    true,
		childPID:     true,
		unrelatedPID: true,
	}
	windowsReadProcessTableForPromote = func() map[int]processInfo {
		return map[int]processInfo{
			leaderPID:    {pid: leaderPID, ppid: 1000, comm: "pwsh.exe"},
			childPID:     {pid: childPID, ppid: leaderPID, comm: "codex.exe"},
			unrelatedPID: {pid: unrelatedPID, ppid: 1000, comm: "notepad.exe"},
		}
	}
	windowsConsoleProcessListForPromote = func(int) []int { return nil }
	windowsProcessCreationTimeForPromote = func(pid int) time.Time {
		if alive[pid] {
			return startedAt
		}
		return time.Time{}
	}
	windowsTrackedProcessAliveForPromote = func(proc windowsTrackedProcess) bool {
		return alive[proc.pid] && proc.started.Equal(startedAt)
	}
	var terminated []windowsTrackedProcess
	windowsTerminateTrackedProcessForPromote = func(proc windowsTrackedProcess) {
		terminated = append(terminated, proc)
		alive[proc.pid] = false
	}
	var waitedCodexSession string
	waitForCodexSessionOnPromote = func(sessionID string) {
		waitedCodexSession = sessionID
	}

	proc := &fakePromoteWindowsProcess{
		pid: leaderPID,
		onHangup: func() {
			// Leader shell exits promptly on ConPTY close while its child
			// agent lingers past the grace deadline.
			alive[leaderPID] = false
		},
	}
	win := &muxWindow{id: "@1", proc: proc}
	gracefulShutdownWindowForPromote(
		win,
		"codex",
		"codex-session-123",
		proc,
		nil,
		nil,
		nil,
		time.Now().Add(60*time.Millisecond),
	)

	if !proc.hungUp {
		t.Fatal("expected leader Hangup to be called")
	}
	if proc.killed {
		t.Fatal("did not expect Kill for leader that exited on Hangup")
	}
	if len(terminated) != 1 || terminated[0].pid != childPID {
		t.Fatalf("terminated children = %+v, want only pid %d", terminated, childPID)
	}
	if !alive[unrelatedPID] {
		t.Fatal("unrelated process should not be terminated")
	}
	if waitedCodexSession != "codex-session-123" {
		t.Fatalf("waitForCodexSessionOnPromote called with %q, want %q", waitedCodexSession, "codex-session-123")
	}
}
