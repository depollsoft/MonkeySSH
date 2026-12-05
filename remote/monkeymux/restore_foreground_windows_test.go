//go:build windows

package main

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func stubWindowsActiveConsoleForTest(t *testing.T, activeByPane map[int][]int, exeByPID map[int]string) {
	t.Helper()
	prevConsole := windowsConsoleProcessListForRestore
	prevExe := windowsProcessExecutableForRestore
	t.Cleanup(func() {
		windowsConsoleProcessListForRestore = prevConsole
		windowsProcessExecutableForRestore = prevExe
	})
	windowsConsoleProcessListForRestore = func(panePID int) []int {
		return append([]int(nil), activeByPane[panePID]...)
	}
	windowsProcessExecutableForRestore = func(pid int) string {
		return exeByPID[pid]
	}
}

func TestRestoreShellOverrideRequiresActiveWindowsConsoleProcess(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	cwd := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	const codexID = "12345678-1234-4123-8123-123456789abc"
	rolloutDir := filepath.Join(home, ".codex", "sessions", "2026", "12", "05")
	if err := os.MkdirAll(rolloutDir, 0o700); err != nil {
		t.Fatal(err)
	}
	rolloutPath := filepath.Join(rolloutDir, "rollout-2026-12-05T00-00-00-"+codexID+".jsonl")
	if err := os.WriteFile(rolloutPath, []byte(`{"type":"session_meta","payload":{"id":"`+codexID+`","cwd":"`+cwd+`"}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	started := time.Now().Add(-2 * time.Second)
	previousTable := processTableForMetadata
	previousStarted := processStartedAtForMetadata
	previousOpenFiles := processOpenFilePathsForMetadata
	previousCwd := processWorkingDirectoryForMetadata
	t.Cleanup(func() {
		processTableForMetadata = previousTable
		processStartedAtForMetadata = previousStarted
		processOpenFilePathsForMetadata = previousOpenFiles
		processWorkingDirectoryForMetadata = previousCwd
	})
	processStartedAtForMetadata = func(int) time.Time { return started }
	processWorkingDirectoryForMetadata = func(int) string { return cwd }
	processOpenFilePathsForMetadata = func(pid int) []string {
		if pid == 101 {
			return []string{rolloutPath}
		}
		return nil
	}

	shellHistory := []byte("PS C:\\repo> ")
	encodedHistory := base64.StdEncoding.EncodeToString(shellHistory)
	baseProcesses := map[int]processInfo{
		100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
		101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
	}

	cases := []struct {
		name             string
		processes        map[int]processInfo
		consolePIDs      []int
		exeByPID         map[int]string
		wantTool         string
		wantConfirmed    bool
		wantShellHistory bool
	}{
		{
			name:             "active console agent executable restores as agent",
			processes:        baseProcesses,
			consolePIDs:      []int{101, 100},
			exeByPID:         map[int]string{101: `C:\Users\demo\bin\codex.exe`},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantShellHistory: false,
		},
		{
			name:             "detached background agent leaves shell with history",
			processes:        baseProcesses,
			consolePIDs:      []int{100},
			exeByPID:         map[int]string{101: `C:\Users\demo\bin\codex.exe`},
			wantTool:         "",
			wantConfirmed:    false,
			wantShellHistory: true,
		},
		{
			name: "active sibling console process rejects background agent",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
				101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
				102: {pid: 102, ppid: 100, pgid: 100, comm: "vim.exe", args: "vim.exe"},
			},
			consolePIDs:      []int{102, 101, 100},
			exeByPID:         map[int]string{101: `C:\Users\demo\bin\codex.exe`, 102: `C:\bin\vim.exe`},
			wantTool:         "",
			wantConfirmed:    false,
			wantShellHistory: true,
		},
		{
			name:             "mismatched active executable rejects override",
			processes:        baseProcesses,
			consolePIDs:      []int{101, 100},
			exeByPID:         map[int]string{101: `C:\bin\other.exe`},
			wantTool:         "",
			wantConfirmed:    false,
			wantShellHistory: true,
		},
		{
			name: "active console child under agent confirms agent",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
				101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
				102: {pid: 102, ppid: 101, pgid: 101, comm: "cmd.exe", args: "cmd.exe"},
			},
			consolePIDs:      []int{102, 101, 100},
			exeByPID:         map[int]string{101: `C:\Users\demo\bin\codex.exe`, 102: `C:\Windows\System32\cmd.exe`},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantShellHistory: false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			processTableForMetadata = func() map[int]processInfo { return tc.processes }
			stubWindowsActiveConsoleForTest(t, map[int][]int{100: tc.consolePIDs}, tc.exeByPID)
			restore := &serverRestore{
				Windows: []restoreWindowState{{
					ID:                    "@1",
					Name:                  "Codex",
					Cwd:                   cwd,
					CurrentCommand:        "pwsh.exe",
					PaneTitle:             "Codex",
					PanePid:               100,
					HistoryBase64:         encodedHistory,
					HistoryStartsAtGround: true,
				}},
			}
			enrichRestoreWithAgentSessionIDs(restore)
			window := restore.Windows[0]
			if got := agentToolForRestore(window); got != tc.wantTool {
				t.Fatalf("agentToolForRestore = %q, want %q", got, tc.wantTool)
			}
			if window.AgentToolConfirmed != tc.wantConfirmed {
				t.Fatalf("AgentToolConfirmed = %v, want %v", window.AgentToolConfirmed, tc.wantConfirmed)
			}
			options := createWindowOptionsForRestore(window, false)
			if tc.wantShellHistory {
				if options.command != "" || string(options.history) != string(shellHistory) {
					t.Fatalf("shell options: command=%q history=%q", options.command, options.history)
				}
			} else {
				if options.command == "" || len(options.history) != 0 {
					t.Fatalf("agent options: command=%q history=%q", options.command, options.history)
				}
			}
		})
	}
}
