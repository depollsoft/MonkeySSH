package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestSessionWorktreeStoreRoundTripAndCrossModeKeying(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	wtA := filepath.Join(home, "wt-a")
	wtB := filepath.Join(home, "wt-b")
	for _, dir := range []string{wtA, wtB} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}

	// Lookup before any save returns empty and does not create the state file.
	cliKey, ok := makeSessionWorktreeKey("claude", "sess-1")
	if !ok {
		t.Fatal("expected valid claude key")
	}
	if got := lookupSessionWorktree(cliKey); got != "" {
		t.Fatalf("lookup before save = %q, want empty", got)
	}
	statePath, err := sessionWorktreeStatePath()
	if err != nil {
		t.Fatalf("sessionWorktreeStatePath: %v", err)
	}
	if _, err := os.Stat(statePath); !os.IsNotExist(err) {
		t.Fatalf("expected state file not to exist before save, err=%v", err)
	}

	// Save under terminal tool, look up under native ACP provider ID.
	if err := saveSessionWorktree(cliKey, wtA); err != nil {
		t.Fatalf("saveSessionWorktree: %v", err)
	}
	acpKey, ok := makeSessionWorktreeKey("claude-agent-acp", "sess-1")
	if !ok {
		t.Fatal("expected valid native ACP key")
	}
	if cliKey != acpKey {
		t.Fatalf("expected claude CLI and claude-agent-acp to share key: %+v vs %+v", cliKey, acpKey)
	}
	if got := hydrateSessionWorktree(acpKey); got != wtA {
		t.Fatalf("hydrateSessionWorktree(acpKey) = %q, want %q", got, wtA)
	}

	// Update existing session to a second worktree.
	if err := saveSessionWorktree(acpKey, wtB); err != nil {
		t.Fatalf("update saveSessionWorktree: %v", err)
	}
	if got := hydrateSessionWorktree(cliKey); got != wtB {
		t.Fatalf("hydrateSessionWorktree after update = %q, want %q", got, wtB)
	}

	// Missing directory skips hydration without deleting the record.
	if err := os.Remove(wtB); err != nil {
		t.Fatalf("remove wtB: %v", err)
	}
	if got := hydrateSessionWorktree(cliKey); got != "" {
		t.Fatalf("hydrateSessionWorktree for removed dir = %q, want empty", got)
	}
	if got := lookupSessionWorktree(cliKey); got != wtB {
		t.Fatalf("lookupSessionWorktree should preserve entry for removed dir: got %q, want %q", got, wtB)
	}

	// Clear deletes the persisted entry.
	if err := saveSessionWorktree(cliKey, ""); err != nil {
		t.Fatalf("clear saveSessionWorktree: %v", err)
	}
	if got := lookupSessionWorktree(cliKey); got != "" {
		t.Fatalf("lookup after clear = %q, want empty", got)
	}
}

func TestSessionWorktreeStorePrunesExpiredAndRespectsNewerSchema(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	now := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	origNow := sessionWorktreeNow
	sessionWorktreeNow = func() time.Time { return now }
	t.Cleanup(func() { sessionWorktreeNow = origNow })

	wt := filepath.Join(home, "wt")
	if err := os.MkdirAll(wt, 0o755); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	oldKey, _ := makeSessionWorktreeKey("codex", "old-sess")
	if err := saveSessionWorktree(oldKey, wt); err != nil {
		t.Fatalf("save oldKey: %v", err)
	}

	// Advance past TTL: entry expires.
	now = now.Add(sessionWorktreeTTL + time.Hour)
	if got := lookupSessionWorktree(oldKey); got != "" {
		t.Fatalf("expected expired entry to be pruned, got %q", got)
	}

	// A newer schema version is never overwritten.
	statePath, _ := sessionWorktreeStatePath()
	future, _ := json.Marshal(sessionWorktreeFile{
		Version: sessionWorktreeSchemaVersion + 1,
		Entries: []sessionWorktreeRecord{{Tool: "codex", SessionID: "future", WorktreePath: wt, UpdatedAt: now.Unix()}},
	})
	if err := os.WriteFile(statePath, future, 0o600); err != nil {
		t.Fatalf("write future schema: %v", err)
	}
	newKey, _ := makeSessionWorktreeKey("codex", "new-sess")
	if err := saveSessionWorktree(newKey, wt); err != errSessionWorktreeVersion {
		t.Fatalf("expected errSessionWorktreeVersion, got %v", err)
	}
}
