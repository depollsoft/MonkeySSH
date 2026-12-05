//go:build !windows

package main

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func stubWindowsActiveConsoleForTest(_ *testing.T, _ map[int][]int, _ map[int]string) {}

func stubWindowsProcessCommandLineForTest(_ *testing.T, _ map[int][]string) {}

func TestParseUnixProcessTableWithAndWithoutTpgid(t *testing.T) {
	t.Parallel()
	withTpgid := parseUnixProcessTable(
		"  100     1   100   101 -zsh -zsh\n"+
			"  101   100   101   101 codex codex --yolo\n"+
			"  102     1   102    -1 daemon /usr/sbin/daemon\n"+
			"  103   100   103     - wrapper /usr/bin/env codex\n"+
			"  104   103   104     ? helper /usr/local/bin/helper\n"+
			"  105   104   105   105 codex codex --yolo\n",
		true,
	)
	if withTpgid[100].tpgid != 101 || withTpgid[100].pgid != 100 || withTpgid[100].comm != "-zsh" {
		t.Fatalf("pane 100 = %+v", withTpgid[100])
	}
	if withTpgid[101].tpgid != 101 || withTpgid[101].args != "codex --yolo" {
		t.Fatalf("proc 101 = %+v", withTpgid[101])
	}
	if withTpgid[102].tpgid != 0 {
		t.Fatalf("negative tpgid not clamped to 0: %+v", withTpgid[102])
	}
	if proc, ok := withTpgid[103]; !ok || proc.tpgid != 0 || proc.ppid != 100 || proc.comm != "wrapper" {
		t.Fatalf("unparsable dash tpgid entry = (%+v, %v), want kept with tpgid=0", proc, ok)
	}
	if proc, ok := withTpgid[104]; !ok || proc.tpgid != 0 || proc.ppid != 103 || proc.comm != "helper" {
		t.Fatalf("unparsable question tpgid entry = (%+v, %v), want kept with tpgid=0", proc, ok)
	}
	if depth := processDepthFromAncestor(withTpgid, 105, 100); depth != 3 {
		t.Fatalf("processDepthFromAncestor through unparsable-tpgid parents = %d, want 3", depth)
	}

	withoutTpgid := parseUnixProcessTable("  100 1 100 zsh -zsh\n", false)
	if withoutTpgid[100].pgid != 100 || withoutTpgid[100].tpgid != 0 || withoutTpgid[100].comm != "zsh" {
		t.Fatalf("fallback parse = %+v", withoutTpgid[100])
	}
}

func TestRestoreShellOverrideRequiresForegroundProcessGroup(t *testing.T) {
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
		if pid == 101 || pid == 102 {
			return []string{rolloutPath}
		}
		return nil
	}

	shellHistory := []byte("user@host:~/repo$ codex &\r\n[1] 101\r\nuser@host:~/repo$ ")
	encodedHistory := base64.StdEncoding.EncodeToString(shellHistory)

	// Same process tree (zsh 100 -> codex 101) under different foreground groups.
	cases := []struct {
		name             string
		processes        map[int]processInfo
		wantTool         string
		wantConfirmed    bool
		wantSessionID    string
		wantShellHistory bool
	}{
		{
			name: "agent in foreground process group restores as agent",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 100, tpgid: 101, comm: "zsh", args: "-zsh"},
				101: {pid: 101, ppid: 100, pgid: 101, tpgid: 101, comm: "codex", args: "codex"},
			},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantSessionID:    codexID,
			wantShellHistory: false,
		},
		{
			name: "background agent with shell in foreground stays shell with history",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 100, tpgid: 100, comm: "zsh", args: "-zsh"},
				101: {pid: 101, ppid: 100, pgid: 101, tpgid: 100, comm: "codex", args: "codex"},
			},
			wantTool:         "",
			wantConfirmed:    false,
			wantSessionID:    "",
			wantShellHistory: true,
		},
		{
			name: "missing tpgid fails closed and stays shell",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 100, tpgid: 0, comm: "zsh", args: "-zsh"},
				101: {pid: 101, ppid: 100, pgid: 101, tpgid: 0, comm: "codex", args: "codex"},
			},
			wantTool:         "",
			wantConfirmed:    false,
			wantSessionID:    "",
			wantShellHistory: true,
		},
		{
			name: "foreground tool subshell under agent confirms agent",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 100, tpgid: 102, comm: "zsh", args: "-zsh"},
				101: {pid: 101, ppid: 100, pgid: 101, tpgid: 102, comm: "codex", args: "codex"},
				102: {pid: 102, ppid: 101, pgid: 102, tpgid: 102, comm: "bash", args: "bash -c ls"},
			},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantSessionID:    codexID,
			wantShellHistory: false,
		},
		{
			name: "sibling foreground process with background agent stays shell",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 100, tpgid: 102, comm: "zsh", args: "-zsh"},
				101: {pid: 101, ppid: 100, pgid: 101, tpgid: 102, comm: "codex", args: "codex"},
				102: {pid: 102, ppid: 100, pgid: 102, tpgid: 102, comm: "vim", args: "vim README.md"},
			},
			wantTool:         "",
			wantConfirmed:    false,
			wantSessionID:    "",
			wantShellHistory: true,
		},
		{
			name: "foreground agent selected even when a sibling background agent exists",
			processes: map[int]processInfo{
				100: {pid: 100, ppid: 1, pgid: 100, tpgid: 102, comm: "zsh", args: "-zsh"},
				101: {pid: 101, ppid: 100, pgid: 101, tpgid: 102, comm: "codex", args: "codex"},
				102: {pid: 102, ppid: 100, pgid: 102, tpgid: 102, comm: "codex", args: "codex"},
			},
			wantTool:         "codex",
			wantConfirmed:    true,
			wantSessionID:    "", // two codex processes at depth 1 make discoverRestoreAgentSessionIDs tie, but foreground confirms agent
			wantShellHistory: false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			processTableForMetadata = func() map[int]processInfo { return tc.processes }
			restore := &serverRestore{
				Windows: []restoreWindowState{{
					ID:                    "@1",
					Name:                  "Codex",
					Cwd:                   cwd,
					CurrentCommand:        "zsh",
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
			if tc.wantSessionID != "" && window.AgentSessionID != tc.wantSessionID {
				t.Fatalf("AgentSessionID = %q, want %q", window.AgentSessionID, tc.wantSessionID)
			}
			options := createWindowOptionsForRestore(window, false)
			if tc.wantShellHistory {
				if options.command != "" {
					t.Fatalf("shell restore command = %q, want empty", options.command)
				}
				if string(options.history) != string(shellHistory) {
					t.Fatalf("shell history = %q, want %q", options.history, shellHistory)
				}
			} else {
				if options.command == "" {
					t.Fatal("foreground agent restore command was empty")
				}
				if len(options.history) != 0 {
					t.Fatalf("foreground agent unexpectedly replayed shell history: %q", options.history)
				}
			}
		})
	}
}

func TestRestorePiBackgroundJobInShellStaysShell(t *testing.T) {
	root := t.TempDir()
	t.Setenv("PI_CODING_AGENT_SESSION_DIR", root)
	cwd := filepath.Join(t.TempDir(), "project")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Truncate(time.Second)
	sessionPath := filepath.Join(root, "2026-12-05T00-00-00-000Z_pi-sess.jsonl")
	writePiTestSession(t, sessionPath, "pi-sess", cwd, now)

	previousTable := processTableForMetadata
	previousStarted := processStartedAtForMetadata
	previousOpenFiles := processOpenFilePathsForMetadata
	t.Cleanup(func() {
		processTableForMetadata = previousTable
		processStartedAtForMetadata = previousStarted
		processOpenFilePathsForMetadata = previousOpenFiles
	})
	processStartedAtForMetadata = func(int) time.Time { return now.Add(-time.Second) }
	processOpenFilePathsForMetadata = func(int) []string { return nil }

	shellHistory := []byte("$ pi &\r\n$ ")
	encodedHistory := base64.StdEncoding.EncodeToString(shellHistory)

	// Background Pi job while shell owns the foreground process group.
	processTableForMetadata = func() map[int]processInfo {
		return map[int]processInfo{
			100: {pid: 100, ppid: 1, pgid: 100, tpgid: 100, comm: "zsh", args: "-zsh"},
			101: {pid: 101, ppid: 100, pgid: 101, tpgid: 100, comm: "pi", args: "pi --session pi-sess"},
		}
	}
	bgRestore := &serverRestore{
		Windows: []restoreWindowState{{
			ID:                    "@1",
			Name:                  "Pi",
			Cwd:                   cwd,
			CurrentCommand:        "zsh",
			PanePid:               100,
			HistoryBase64:         encodedHistory,
			HistoryStartsAtGround: true,
		}},
	}
	enrichRestoreWithAgentSessionIDs(bgRestore)
	if got := agentToolForRestore(bgRestore.Windows[0]); got != "" {
		t.Fatalf("background Pi restored as %q, want shell", got)
	}
	if bgOptions := createWindowOptionsForRestore(bgRestore.Windows[0], false); bgOptions.command != "" || string(bgOptions.history) != string(shellHistory) {
		t.Fatalf("background Pi options: command=%q history=%q", bgOptions.command, bgOptions.history)
	}

	// Same tree with Pi in the foreground process group.
	processTableForMetadata = func() map[int]processInfo {
		return map[int]processInfo{
			100: {pid: 100, ppid: 1, pgid: 100, tpgid: 101, comm: "zsh", args: "-zsh"},
			101: {pid: 101, ppid: 100, pgid: 101, tpgid: 101, comm: "pi", args: "pi --session pi-sess"},
		}
	}
	fgRestore := &serverRestore{
		Windows: []restoreWindowState{{
			ID:                    "@1",
			Name:                  "Pi",
			Cwd:                   cwd,
			CurrentCommand:        "zsh",
			PanePid:               100,
			HistoryBase64:         encodedHistory,
			HistoryStartsAtGround: true,
		}},
	}
	enrichRestoreWithAgentSessionIDs(fgRestore)
	if got := agentToolForRestore(fgRestore.Windows[0]); got != "pi" {
		t.Fatalf("foreground Pi restored as %q, want pi", got)
	}
	if fgRestore.Windows[0].AgentSessionID != "pi-sess" {
		t.Fatalf("foreground Pi session = %q, want pi-sess", fgRestore.Windows[0].AgentSessionID)
	}
	if fgOptions := createWindowOptionsForRestore(fgRestore.Windows[0], false); fgOptions.command == "" || len(fgOptions.history) != 0 {
		t.Fatalf("foreground Pi options: command=%q history=%q", fgOptions.command, fgOptions.history)
	}
}
