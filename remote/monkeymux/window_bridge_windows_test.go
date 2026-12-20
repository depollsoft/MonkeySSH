//go:build windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"sync"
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

func configureWindowBridgeTestShell(t *testing.T) {
	t.Helper()
	t.Setenv("MONKEYMUX_SHELL", "cmd.exe")
}

func writeFakeClaudeForBridgeTest(t *testing.T, binDir, version, logPath string) string {
	t.Helper()
	claudePath := filepath.Join(binDir, "claude.exe")
	writeFakeClaudeWindowsExe(t, claudePath, version, logPath)
	return claudePath
}

func bridgeTestSleepCommand() string {
	return "ping -n 60 127.0.0.1 >nul"
}

func bridgeTestNativeAcpArgs() []string {
	return []string{"cmd.exe", "/c", bridgeTestSleepCommand()}
}

func bridgeTestWaitTimeout() time.Duration {
	return 15 * time.Second
}

func stubBridgePromotePlatformHooks(t *testing.T) {
	t.Helper()
	origConsoleList := windowsConsoleProcessListForPromote
	t.Cleanup(func() {
		windowsConsoleProcessListForPromote = origConsoleList
	})
	// Avoid spawning `monkeymux.test.exe --internal-console-process-list` inside
	// `go test`; descendant capture through Toolhelp covers the real child tree.
	windowsConsoleProcessListForPromote = func(int) []int { return nil }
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
