//go:build windows

package main

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func stubWindowsActiveConsoleForTest(t *testing.T, activeByPane map[int][]int, exeByPID map[int]string) {
	t.Helper()
	prevConsole := windowsConsoleProcessListForRestore
	prevExe := windowsProcessExecutableForRestore
	prevCmdLine := windowsProcessCommandLineForRestore
	t.Cleanup(func() {
		windowsConsoleProcessListForRestore = prevConsole
		windowsProcessExecutableForRestore = prevExe
		windowsProcessCommandLineForRestore = prevCmdLine
	})
	windowsConsoleProcessListForRestore = func(panePID int) []int {
		return append([]int(nil), activeByPane[panePID]...)
	}
	windowsProcessExecutableForRestore = func(pid int) string {
		return exeByPID[pid]
	}
	windowsProcessCommandLineForRestore = func(int) []string {
		return nil
	}
}

func stubWindowsProcessCommandLineForTest(t *testing.T, argvByPID map[int][]string) {
	t.Helper()
	prevCmdLine := windowsProcessCommandLineForRestore
	t.Cleanup(func() {
		windowsProcessCommandLineForRestore = prevCmdLine
	})
	windowsProcessCommandLineForRestore = func(pid int) []string {
		return append([]string(nil), argvByPID[pid]...)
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
	sessionMeta, err := json.Marshal(map[string]any{"type": "session_meta", "payload": map[string]string{"id": codexID, "cwd": cwd}})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rolloutPath, append(sessionMeta, '\n'), 0o600); err != nil {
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
			name:             "active console agent under Program Files with spaces restores as agent",
			processes:        baseProcesses,
			consolePIDs:      []int{101, 100},
			exeByPID:         map[int]string{101: `C:\Program Files\Codex\CODEX.EXE`},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantShellHistory: false,
		},
		{
			name:             "reversed console list order still confirms active agent",
			processes:        baseProcesses,
			consolePIDs:      []int{100, 101},
			exeByPID:         map[int]string{101: `C:\Users\demo\bin\codex.exe`},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantShellHistory: false,
		},
		{
			name: "monkeymux console-input-mode helper first in console list still confirms agent",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
				101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
				900: {pid: 900, ppid: 50, pgid: 50, comm: "monkeymux.exe", args: "monkeymux.exe --internal-console-input-mode 100"},
			},
			consolePIDs: []int{900, 101, 100},
			exeByPID: map[int]string{
				101: `C:\Users\demo\bin\codex.exe`,
				900: `C:\Program Files\MonkeyMux\monkeymux.exe`,
			},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantShellHistory: false,
		},
		{
			name: "monkeymux helper first with shell before agent still confirms agent",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
				101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
				900: {pid: 900, ppid: 50, pgid: 50, comm: "monkeymux.exe", args: "monkeymux.exe"},
			},
			consolePIDs: []int{900, 100, 101},
			exeByPID: map[int]string{
				101: `C:\Users\demo\bin\codex.exe`,
				900: `C:\Users\demo\.monkeyssh\monkeymux.exe`,
			},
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
			name: "active sibling console process rejects regardless of list order",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
				101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
				102: {pid: 102, ppid: 100, pgid: 100, comm: "vim.exe", args: "vim.exe"},
			},
			consolePIDs:      []int{101, 102, 100},
			exeByPID:         map[int]string{101: `C:\Users\demo\bin\codex.exe`, 102: `C:\bin\vim.exe`},
			wantTool:         "",
			wantConfirmed:    false,
			wantShellHistory: true,
		},
		{
			name: "user monkeymux command inside pane is not treated as internal helper",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
				101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
				102: {pid: 102, ppid: 100, pgid: 100, comm: "monkeymux.exe", args: "monkeymux.exe status"},
			},
			consolePIDs: []int{101, 102, 100},
			exeByPID: map[int]string{
				101: `C:\Users\demo\bin\codex.exe`,
				102: `C:\Users\demo\.monkeyssh\monkeymux.exe`,
			},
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
		{
			name: "active console child under agent confirms across permuted console list",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
				101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
				102: {pid: 102, ppid: 101, pgid: 101, comm: "cmd.exe", args: "cmd.exe"},
			},
			consolePIDs:      []int{100, 101, 102},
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
			if tc.wantConfirmed && window.AgentSessionID != codexID {
				t.Fatalf("AgentSessionID = %q, want %q", window.AgentSessionID, codexID)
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

func TestRestoreWindowsTrackedConsoleInputReaderIgnored(t *testing.T) {
	cwd := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	const readerPID = 987654
	trackConsoleInputModeReaderPID(readerPID)
	t.Cleanup(func() { untrackConsoleInputModeReaderPID(readerPID) })

	previousTable := processTableForMetadata
	t.Cleanup(func() { processTableForMetadata = previousTable })
	processTableForMetadata = func() map[int]processInfo {
		return map[int]processInfo{
			100:       {pid: 100, ppid: 1, pgid: 1, comm: "cmd.exe", args: "cmd.exe"},
			101:       {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
			readerPID: {pid: readerPID, ppid: 42, pgid: 42, comm: "custom-wrapper.exe", args: "custom-wrapper.exe"},
		}
	}
	stubWindowsActiveConsoleForTest(
		t,
		map[int][]int{100: {readerPID, 100, 101}},
		map[int]string{101: `C:\Program Files\Codex\codex.exe`},
	)
	restore := &serverRestore{
		Windows: []restoreWindowState{{
			ID:             "@1",
			Name:           "Codex",
			Cwd:            cwd,
			CurrentCommand: "cmd.exe",
			PaneTitle:      "Codex",
			PanePid:        100,
		}},
	}
	enrichRestoreWithAgentSessionIDs(restore)
	if !restore.Windows[0].AgentToolConfirmed || agentToolForRestore(restore.Windows[0]) != "codex" {
		t.Fatalf("tracked reader PID defeated agent restore: %+v", restore.Windows[0])
	}
}

func TestRestoreWindowsPiNodeRequiresPiEvidenceAndSupportsTitleOnlyPanes(t *testing.T) {
	resetPiMetadataForTest(t)
	root := t.TempDir()
	t.Setenv("PI_CODING_AGENT_SESSION_DIR", root)
	cwd := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Truncate(time.Second)
	sessionPath := filepath.Join(root, "2026-12-05T00-00-00-000Z_pi-win.jsonl")
	writePiTestSession(t, sessionPath, "pi-win", cwd, now)

	previousTable := processTableForMetadata
	previousStarted := processStartedAtForMetadata
	previousOpenFiles := processOpenFilePathsForMetadata
	t.Cleanup(func() {
		processTableForMetadata = previousTable
		processStartedAtForMetadata = previousStarted
		processOpenFilePathsForMetadata = previousOpenFiles
	})
	processStartedAtForMetadata = func(int) time.Time { return now.Add(-time.Second) }

	processes := map[int]processInfo{
		100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
		200: {pid: 200, ppid: 100, pgid: 100, comm: "node.exe", args: "node.exe"},
	}
	processTableForMetadata = func() map[int]processInfo { return processes }
	shellHistory := []byte("PS C:\\repo> node server.js\r\n")
	encodedHistory := base64.StdEncoding.EncodeToString(shellHistory)

	cases := []struct {
		name          string
		window        restoreWindowState
		argv          []string
		openFiles     []string
		wantConfirmed bool
		wantTool      string
	}{
		{
			name: "stale AgentTool=pi rejects unrelated foreground node.exe",
			window: restoreWindowState{
				ID:                    "@1",
				Name:                  "Pi",
				Cwd:                   cwd,
				CurrentCommand:        "pwsh.exe",
				AgentTool:             "pi",
				PanePid:               100,
				HistoryBase64:         encodedHistory,
				HistoryStartsAtGround: true,
			},
			argv:          []string{`C:\Program Files\nodejs\node.exe`, `C:\repo\server.js`},
			wantConfirmed: false,
			wantTool:      "",
		},
		{
			name: "stale AgentTool=pi rejects bare node.exe with no Pi evidence",
			window: restoreWindowState{
				ID:                    "@1",
				Name:                  "Pi",
				Cwd:                   cwd,
				CurrentCommand:        "cmd.exe",
				AgentTool:             "pi",
				PanePid:               100,
				HistoryBase64:         encodedHistory,
				HistoryStartsAtGround: true,
			},
			wantConfirmed: false,
			wantTool:      "",
		},
		{
			name: "title-identified Pi pane with empty AgentTool confirms Pi via package argv",
			window: restoreWindowState{
				ID:                    "@1",
				Name:                  "pwsh",
				PaneTitle:             "π - repo",
				Cwd:                   cwd,
				CurrentCommand:        "pwsh.exe",
				PanePid:               100,
				HistoryBase64:         encodedHistory,
				HistoryStartsAtGround: true,
			},
			argv:          []string{`C:\Program Files\nodejs\node.exe`, `C:\Users\demo\AppData\Roaming\npm\node_modules\@mariozechner\pi-coding-agent\dist\cli.js`},
			wantConfirmed: true,
			wantTool:      "pi",
		},
		{
			name: "title-identified Pi pane with empty AgentTool confirms Pi via open session file",
			window: restoreWindowState{
				ID:                    "@1",
				Name:                  "pwsh",
				PaneTitle:             "π - repo",
				Cwd:                   cwd,
				CurrentCommand:        "pwsh.exe",
				PanePid:               100,
				HistoryBase64:         encodedHistory,
				HistoryStartsAtGround: true,
			},
			openFiles:     []string{sessionPath},
			wantConfirmed: true,
			wantTool:      "pi",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			processOpenFilePathsForMetadata = func(pid int) []string {
				if pid == 200 {
					return tc.openFiles
				}
				return nil
			}
			stubWindowsActiveConsoleForTest(
				t,
				map[int][]int{100: {100, 200}},
				map[int]string{200: `C:\Program Files\nodejs\node.exe`},
			)
			stubWindowsProcessCommandLineForTest(t, map[int][]string{200: tc.argv})
			restore := &serverRestore{Windows: []restoreWindowState{tc.window}}
			enrichRestoreWithAgentSessionIDs(restore)
			window := restore.Windows[0]
			if window.AgentToolConfirmed != tc.wantConfirmed || agentToolForRestore(window) != tc.wantTool {
				t.Fatalf("got confirmed=%v tool=%q, want confirmed=%v tool=%q", window.AgentToolConfirmed, agentToolForRestore(window), tc.wantConfirmed, tc.wantTool)
			}
		})
	}
}

func TestRestoreWindowsMemoizesConsoleProcessListPerPane(t *testing.T) {
	cwd := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	previousTable := processTableForMetadata
	t.Cleanup(func() { processTableForMetadata = previousTable })
	processTableForMetadata = func() map[int]processInfo {
		return map[int]processInfo{
			100: {pid: 100, ppid: 1, pgid: 1, comm: "pwsh.exe", args: "pwsh.exe"},
			101: {pid: 101, ppid: 100, pgid: 100, comm: "codex.exe", args: "codex.exe"},
			102: {pid: 102, ppid: 101, pgid: 101, comm: "codex.exe", args: "codex.exe"},
			103: {pid: 103, ppid: 102, pgid: 102, comm: "codex.exe", args: "codex.exe"},
			200: {pid: 200, ppid: 1, pgid: 1, comm: "cmd.exe", args: "cmd.exe"},
			201: {pid: 201, ppid: 200, pgid: 200, comm: "node.exe", args: "node.exe"},
			202: {pid: 202, ppid: 201, pgid: 201, comm: "node.exe", args: "node.exe"},
			203: {pid: 203, ppid: 202, pgid: 202, comm: "node.exe", args: "node.exe"},
		}
	}

	calls := map[int]int{}
	prevConsole := windowsConsoleProcessListForRestore
	prevExe := windowsProcessExecutableForRestore
	prevCmdLine := windowsProcessCommandLineForRestore
	t.Cleanup(func() {
		windowsConsoleProcessListForRestore = prevConsole
		windowsProcessExecutableForRestore = prevExe
		windowsProcessCommandLineForRestore = prevCmdLine
	})
	windowsConsoleProcessListForRestore = func(panePID int) []int {
		calls[panePID]++
		if panePID == 100 {
			return []int{103, 102, 101, 100}
		}
		return nil // Also verify empty/failed lookups are cached per PanePid.
	}
	windowsProcessExecutableForRestore = func(pid int) string {
		if pid >= 101 && pid <= 103 {
			return `C:\Program Files\Codex\codex.exe`
		}
		return `C:\Program Files\nodejs\node.exe`
	}
	windowsProcessCommandLineForRestore = func(int) []string { return nil }

	restore := &serverRestore{
		Windows: []restoreWindowState{
			{ID: "@1", Name: "Codex", Cwd: cwd, CurrentCommand: "pwsh.exe", PaneTitle: "Codex", PanePid: 100},
			{ID: "@2", Name: "Pi", Cwd: cwd, CurrentCommand: "cmd.exe", PaneTitle: "π - repo", PanePid: 200},
		},
	}
	enrichRestoreWithAgentSessionIDs(restore)
	if calls[100] != 1 {
		t.Fatalf("pane 100 console helper calls = %d, want 1", calls[100])
	}
	if calls[200] != 1 {
		t.Fatalf("pane 200 console helper calls = %d, want 1", calls[200])
	}
	if !restore.Windows[0].AgentToolConfirmed || agentToolForRestore(restore.Windows[0]) != "codex" {
		t.Fatalf("pane 100 was not confirmed: %+v", restore.Windows[0])
	}
}
