package main

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

type codexForegroundRestoreFixture struct {
	cwd     string
	codexID string
}

func setupCodexForegroundRestoreFixture(t *testing.T, openFilePIDs ...int) codexForegroundRestoreFixture {
	t.Helper()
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
		if slices.Contains(openFilePIDs, pid) {
			return []string{rolloutPath}
		}
		return nil
	}
	return codexForegroundRestoreFixture{cwd: cwd, codexID: codexID}
}

func assertCodexForegroundRestoreOutcome(
	t *testing.T,
	cwd string,
	currentCommand string,
	shellHistory []byte,
	wantTool string,
	wantConfirmed bool,
	wantSessionID string,
	wantShellHistory bool,
) {
	t.Helper()
	restore := &serverRestore{
		Windows: []restoreWindowState{{
			ID:                    "@1",
			Name:                  "Codex",
			Cwd:                   cwd,
			CurrentCommand:        currentCommand,
			PaneTitle:             "Codex",
			PanePid:               100,
			HistoryBase64:         base64.StdEncoding.EncodeToString(shellHistory),
			HistoryStartsAtGround: true,
		}},
	}
	enrichRestoreWithAgentSessionIDs(restore)
	window := restore.Windows[0]
	if got := agentToolForRestore(window); got != wantTool {
		t.Fatalf("agentToolForRestore = %q, want %q", got, wantTool)
	}
	if window.AgentToolConfirmed != wantConfirmed {
		t.Fatalf("AgentToolConfirmed = %v, want %v", window.AgentToolConfirmed, wantConfirmed)
	}
	if wantSessionID != "" && window.AgentSessionID != wantSessionID {
		t.Fatalf("AgentSessionID = %q, want %q", window.AgentSessionID, wantSessionID)
	}
	options := createWindowOptionsForRestore(window, false)
	if wantShellHistory {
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
}
