package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

func TestSessionMetadataStoreRoundTripAndCrossModeKeying(t *testing.T) {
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
	cliKey, ok := makeSessionMetadataKey("claude", "sess-1")
	if !ok {
		t.Fatal("expected valid claude key")
	}
	if got := lookupSessionWorktree(cliKey); got != "" {
		t.Fatalf("lookup before save = %q, want empty", got)
	}
	statePath, err := sessionMetadataStatePath()
	if err != nil {
		t.Fatalf("sessionMetadataStatePath: %v", err)
	}
	if _, err := os.Stat(statePath); !os.IsNotExist(err) {
		t.Fatalf("expected state file not to exist before save, err=%v", err)
	}

	// Save under terminal tool, look up under native ACP provider ID.
	if err := saveSessionWorktree(cliKey, wtA); err != nil {
		t.Fatalf("saveSessionWorktree: %v", err)
	}
	acpKey, ok := makeSessionMetadataKey("claude-agent-acp", "sess-1")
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

	// Clear deletes the persisted entry when no other metadata fields remain.
	if err := saveSessionWorktree(cliKey, ""); err != nil {
		t.Fatalf("clear saveSessionWorktree: %v", err)
	}
	if _, exists := lookupSessionMetadata(cliKey); exists {
		t.Fatal("expected empty record to be removed after clearing worktree")
	}
}

func TestSessionMetadataStorePreservesUnknownFields(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	now := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	origNow := sessionMetadataNow
	sessionMetadataNow = func() time.Time { return now }
	t.Cleanup(func() { sessionMetadataNow = origNow })

	statePath, err := sessionMetadataStatePath()
	if err != nil {
		t.Fatalf("sessionMetadataStatePath: %v", err)
	}
	if err := os.MkdirAll(filepath.Dir(statePath), 0o700); err != nil {
		t.Fatalf("mkdir state dir: %v", err)
	}
	wtA := filepath.Join(home, "wt-a")
	wtB := filepath.Join(home, "wt-b")
	for _, dir := range []string{wtA, wtB} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}

	// Simulate an entry written by a newer helper with an extra additive field.
	initial := fmt.Sprintf(`{
  "version": %d,
  "entries": [
    {
      "tool": "claude",
      "sessionId": "sess-extra",
      "worktreePath": %q,
      "projectId": "proj-42",
      "updatedAt": %d
    }
  ]
}`, sessionMetadataSchemaVersion, wtA, now.Unix())
	if err := os.WriteFile(statePath, []byte(initial), 0o600); err != nil {
		t.Fatalf("write initial state: %v", err)
	}

	key, _ := makeSessionMetadataKey("claude", "sess-extra")
	if err := saveSessionWorktree(key, wtB); err != nil {
		t.Fatalf("saveSessionWorktree update: %v", err)
	}

	// Clearing worktreePath must keep the record because projectId is still set.
	if err := saveSessionWorktree(key, ""); err != nil {
		t.Fatalf("saveSessionWorktree clear: %v", err)
	}

	raw, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatalf("read state: %v", err)
	}
	var parsed struct {
		Entries []map[string]any `json:"entries"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		t.Fatalf("unmarshal state: %v", err)
	}
	if len(parsed.Entries) != 1 {
		t.Fatalf("expected 1 entry preserved, got %+v", parsed.Entries)
	}
	if parsed.Entries[0]["projectId"] != "proj-42" {
		t.Fatalf("expected projectId to survive clear, got %+v", parsed.Entries[0])
	}
	if _, hasWT := parsed.Entries[0]["worktreePath"]; hasWT {
		t.Fatalf("expected cleared worktreePath to be omitted, got %+v", parsed.Entries[0])
	}
	if _, hasWTs := parsed.Entries[0]["worktreePaths"]; hasWTs {
		t.Fatalf("expected cleared worktreePaths to be omitted, got %+v", parsed.Entries[0])
	}
}

func TestSessionMetadataStorePrunesExpiredCapsEntriesAndRespectsNewerSchema(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	now := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	origNow := sessionMetadataNow
	sessionMetadataNow = func() time.Time { return now }
	t.Cleanup(func() { sessionMetadataNow = origNow })

	wt := filepath.Join(home, "wt")
	if err := os.MkdirAll(wt, 0o755); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	oldKey, _ := makeSessionMetadataKey("codex", "old-sess")
	if err := saveSessionWorktree(oldKey, wt); err != nil {
		t.Fatalf("save oldKey: %v", err)
	}

	// Advance past TTL: entry expires.
	now = now.Add(sessionMetadataTTL + time.Hour)
	if got := lookupSessionWorktree(oldKey); got != "" {
		t.Fatalf("expected expired entry to be pruned, got %q", got)
	}

	// Entry cap drops oldest entries first.
	state := sessionMetadataFile{Version: sessionMetadataSchemaVersion}
	for i := range sessionMetadataMaxEntries + 5 {
		state.Entries = append(state.Entries, sessionMetadataRecord{
			Tool:          "codex",
			SessionID:     fmt.Sprintf("sess-%04d", i),
			WorktreePaths: []string{wt},
			UpdatedAt:     now.Unix() + int64(i),
		})
	}
	pruneSessionMetadata(&state, now)
	if len(state.Entries) != sessionMetadataMaxEntries {
		t.Fatalf("pruned len = %d, want %d", len(state.Entries), sessionMetadataMaxEntries)
	}
	if state.Entries[0].SessionID != "sess-0005" {
		t.Fatalf("oldest kept session = %q, want sess-0005", state.Entries[0].SessionID)
	}

	// A newer schema version is never overwritten.
	statePath, _ := sessionMetadataStatePath()
	future, _ := json.Marshal(sessionMetadataFile{
		Version: sessionMetadataSchemaVersion + 1,
		Entries: []sessionMetadataRecord{{Tool: "codex", SessionID: "future", WorktreePaths: []string{wt}, UpdatedAt: now.Unix()}},
	})
	if err := os.WriteFile(statePath, future, 0o600); err != nil {
		t.Fatalf("write future schema: %v", err)
	}
	newKey, _ := makeSessionMetadataKey("codex", "new-sess")
	if err := saveSessionWorktree(newKey, wt); err != errSessionMetadataVersion {
		t.Fatalf("expected errSessionMetadataVersion, got %v", err)
	}
}

func TestNormalizeWorktreePathsPreservesTrailingSpaces(t *testing.T) {
	spacePath := filepath.FromSlash("/repo/feature ")
	plainPath := filepath.FromSlash("/repo/feature")
	trailingSep := spacePath + string(filepath.Separator)
	got := normalizeWorktreePaths([]string{spacePath, plainPath, trailingSep}, "")
	want := []string{spacePath, plainPath}
	if !slices.Equal(got, want) {
		t.Fatalf("normalizeWorktreePaths = %q, want %q", got, want)
	}
	gotLegacy := normalizeWorktreePaths(nil, spacePath)
	if !slices.Equal(gotLegacy, []string{spacePath}) {
		t.Fatalf("normalizeWorktreePaths(legacy) = %q, want %q", gotLegacy, []string{spacePath})
	}
}

func TestBuiltinWorktreeGuidanceSurvivesCLIArgTruncation(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	project := filepath.Join(home, "project")
	if err := os.MkdirAll(project, 0o755); err != nil {
		t.Fatalf("mkdir: %v", err)
	}

	// Oversized user instructions + oversized Codex config.toml instructions.
	huge := ""
	for len(huge) < customInstructionsMaxCLIArgBytesPOSIX+8192 {
		huge += "User workspace rule line that should be truncated before built-in guidance.\n"
	}
	if err := os.MkdirAll(filepath.Join(home, ".codex"), 0o755); err != nil {
		t.Fatalf("mkdir .codex: %v", err)
	}
	if err := os.WriteFile(
		filepath.Join(home, ".codex", "config.toml"),
		[]byte("developer_instructions = "+quoteTOMLBasicString(huge)+"\n"),
		0o600,
	); err != nil {
		t.Fatalf("write config.toml: %v", err)
	}
	bundle := customInstructionsBundle{
		Sources: []customInstructionSource{{
			Scope:       "project",
			DisplayPath: ".agents/monkeymux.md",
			Content:     huge,
		}},
		Combined: huge,
	}.withBuiltinInstruction(orchestratorWorktreeSystemPrompt)

	env := []string{"HOME=" + home, "USERPROFILE=" + home}
	for _, goos := range []string{"linux", "windows"} {
		claudeArgs := claudeCustomInstructionsArgsForOS(bundle, nil, goos)
		if len(claudeArgs) != 2 || !customInstructionsCLIArgFits(claudeArgs[1], goos) {
			t.Fatalf("claude(%s) exceeded limit or missing: len=%d", goos, len(claudeArgs))
		}
		if !containsWorktreePrompt(claudeArgs[1]) {
			t.Fatalf("claude(%s) truncated away built-in worktree guidance", goos)
		}

		codexArgs := codexCustomInstructionsArgsForOS(bundle, nil, env, project, goos)
		if len(codexArgs) != 2 || !customInstructionsCLIArgFits(codexArgs[1], goos) {
			t.Fatalf("codex(%s) exceeded limit or missing: len=%d", goos, len(codexArgs))
		}
		val, ok := parseTopLevelTOMLStringKey(codexArgs[1], "developer_instructions")
		if !ok || !containsWorktreePrompt(val) {
			t.Fatalf("codex(%s) truncated away built-in worktree guidance", goos)
		}
	}
}

func containsWorktreePrompt(text string) bool {
	return len(text) >= len(orchestratorWorktreeSystemPrompt) &&
		text[len(text)-len(orchestratorWorktreeSystemPrompt):] == orchestratorWorktreeSystemPrompt
}

func TestSessionMetadataSkipsProfileScopedTools(t *testing.T) {
	for _, tool := range []string{"hermes", "openclaw", "builtin:hermes-acp", "builtin:openclaw-acp", "HERMES"} {
		if _, ok := makeSessionMetadataKey(tool, "profile-sess-1"); ok {
			t.Fatalf("makeSessionMetadataKey(%q, ...) = true, want false for profile-scoped tool", tool)
		}
		if key, ok := makeWindowSessionKey(tool, "profile-sess-1"); !ok || key.isPersistable() {
			t.Fatalf("makeWindowSessionKey(%q, ...) = (%+v, %v), want ok=true, isPersistable=false", tool, key, ok)
		}
	}
}

func TestMutateSessionWorktreesPreservesConcurrentAdds(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	key, _ := makeSessionMetadataKey("claude", "sess-concurrent-adds")
	dirs := make([]string, 8)
	for i := range dirs {
		dirs[i] = filepath.Join(home, "wt-"+string(rune('a'+i)))
		if err := os.MkdirAll(dirs[i], 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dirs[i], err)
		}
	}

	errCh := make(chan error, len(dirs))
	start := make(chan struct{})
	for _, dir := range dirs {
		go func(p string) {
			<-start
			_, _, err := mutateSessionWorktrees(key, nil, "add", p)
			errCh <- err
		}(dir)
	}
	close(start)
	for range dirs {
		if err := <-errCh; err != nil {
			t.Fatalf("mutateSessionWorktrees: %v", err)
		}
	}

	got := lookupSessionWorktrees(key)
	if len(got) != len(dirs) {
		t.Fatalf("concurrent adds lost entries: got %d (%v), want %d", len(got), got, len(dirs))
	}
	for _, dir := range dirs {
		if !slices.Contains(got, dir) {
			t.Fatalf("missing concurrently added worktree %q in %v", dir, got)
		}
	}
}
