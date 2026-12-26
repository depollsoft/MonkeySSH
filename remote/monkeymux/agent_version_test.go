package main

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestParseAgentVersionString(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name   string
		input  string
		expect string
	}{
		{"plain semver", "2.1.50 (Claude Code)", "2.1.50"},
		{"v prefix with ansi", "\x1b[32mv0.155.0\x1b[0m\n", "0.155.0"},
		{"prerelease", "opencode 2.0.1-beta.3", "2.0.1-beta.3"},
		{"muse revision", "muse 0.2.1-R42", "0.2.1-R42"},
		{"no version", "claude dev build", ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := parseAgentVersionString(tc.input); got != tc.expect {
				t.Fatalf("parseAgentVersionString(%q) = %q, want %q", tc.input, got, tc.expect)
			}
		})
	}
}

func TestExtractAgentVersionFromPath(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name   string
		tool   string
		path   string
		expect string
	}{
		{
			name:   "claude native versioned dir",
			tool:   "claude",
			path:   "/Users/dev/.local/share/claude/versions/2.1.50/claude",
			expect: "2.1.50",
		},
		{
			name:   "claude native macOS app bundle",
			tool:   "claude",
			path:   "/Users/dev/.local/share/claude/versions/bundles/2.1.351@abcdef.1234/claude.app/Contents/MacOS/claude",
			expect: "2.1.351",
		},
		{
			name:   "pi installer release dir",
			tool:   "pi",
			path:   "/home/dev/.pi/agent/install/releases/0.52.1/bin/pi",
			expect: "0.52.1",
		},
		{
			name:   "cursor native versioned dir",
			tool:   "cursor-agent",
			path:   "/Users/dev/.local/share/cursor-agent/versions/2026.07.01/index.js",
			expect: "2026.07.01",
		},
		{
			name:   "muse binary filename",
			tool:   "muse",
			path:   "/Users/dev/.muse/bin/muse-bin-0.3.4-R12",
			expect: "0.3.4-R12",
		},
		{
			name:   "homebrew cellar strips bottle revision",
			tool:   "opencode",
			path:   "/opt/homebrew/Cellar/opencode-v2/2.3.4_1/bin/opencode",
			expect: "2.3.4",
		},
		{
			name:   "never extracts node nvm version",
			tool:   "claude",
			path:   "/Users/dev/.nvm/versions/node/v22.14.0/bin/node",
			expect: "",
		},
		{
			name:   "never extracts mismatched homebrew formula",
			tool:   "claude",
			path:   "/opt/homebrew/Cellar/node/22.14.0/bin/node",
			expect: "",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := extractAgentVersionFromPath(tc.tool, tc.path); got != tc.expect {
				t.Fatalf("extractAgentVersionFromPath(%q, %q) = %q, want %q", tc.tool, tc.path, got, tc.expect)
			}
		})
	}
}

func TestReadNpmPackageVersionForPathModTimeGuard(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	pkgDir := filepath.Join(root, "node_modules", "@github", "copilot")
	if err := os.MkdirAll(filepath.Join(pkgDir, "dist"), 0o700); err != nil {
		t.Fatal(err)
	}
	pkgPath := filepath.Join(pkgDir, "package.json")
	scriptPath := filepath.Join(pkgDir, "dist", "index.js")
	if err := os.WriteFile(pkgPath, []byte(`{"name":"@github/copilot","version":"0.0.410"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(scriptPath, []byte("// copilot\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	installedAt := time.Now().Add(-10 * time.Minute)
	if err := os.Chtimes(pkgPath, installedAt, installedAt); err != nil {
		t.Fatal(err)
	}

	// Process started after install: safe to read package version.
	version, modifiedAfter := readNpmPackageVersionForPath(scriptPath, "@github/copilot", installedAt.Add(time.Minute))
	if modifiedAfter || version != "0.0.410" {
		t.Fatalf("got (%q, %v), want (%q, false)", version, modifiedAfter, "0.0.410")
	}

	// Process started BEFORE an upgrade modified package.json: must refuse to
	// stamp the newer version onto the older process.
	version, modifiedAfter = readNpmPackageVersionForPath(scriptPath, "@github/copilot", installedAt.Add(-time.Minute))
	if !modifiedAfter || version != "" {
		t.Fatalf("got (%q, %v), want (\"\", true)", version, modifiedAfter)
	}
}

func TestProbeBinaryAgentVersionModTimeGuard(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell test script is unix-only")
	}
	dir := t.TempDir()
	bin := filepath.Join(dir, "codex")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\necho 'codex-cli 0.155.0'\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	installedAt := time.Now().Add(-5 * time.Minute)
	if err := os.Chtimes(bin, installedAt, installedAt); err != nil {
		t.Fatal(err)
	}

	if got := probeBinaryAgentVersionForProcess("codex", bin, installedAt.Add(time.Minute), 0, false, nil); got != "0.155.0" {
		t.Fatalf("probeBinaryAgentVersionForProcess = %q, want %q", got, "0.155.0")
	}
	if got := probeBinaryAgentVersionForProcess("codex", bin, installedAt.Add(-time.Minute), 0, false, nil); got != "" {
		t.Fatalf("probeBinaryAgentVersionForProcess after-start upgrade = %q, want empty", got)
	}
}

func TestProbeBinaryAgentVersionSymlinkRetargetGuard(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlinks and shell scripts are unix-only in this test")
	}
	root := t.TempDir()
	binDir := filepath.Join(root, ".local", "bin")
	versionDir := filepath.Join(root, ".local", "share", "claude", "versions", "2.1.55")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(versionDir, 0o700); err != nil {
		t.Fatal(err)
	}
	targetBin := filepath.Join(versionDir, "claude")
	if err := os.WriteFile(targetBin, []byte("#!/bin/sh\necho '2.1.55 (Claude Code)'\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	// Backdate the target binary to simulate an extracted release archive
	// whose file mtime predates launch, while the launcher symlink itself was
	// retargeted after the running process started.
	oldTargetTime := time.Now().Add(-time.Hour)
	if err := os.Chtimes(targetBin, oldTargetTime, oldTargetTime); err != nil {
		t.Fatal(err)
	}
	launcher := filepath.Join(binDir, "claude")
	if err := os.Symlink(targetBin, launcher); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	startedBeforeUpgrade := time.Now().Add(-time.Minute)
	startedAfterUpgrade := time.Now().Add(time.Minute)

	// Launcher symlink retargeted after launch must NOT stamp 2.1.55 onto the
	// older running process, whether resolved by explicit symlink path or PATH.
	if got := probeBinaryAgentVersionForProcess("claude", launcher, startedBeforeUpgrade, 0, false, nil); got != "" {
		t.Fatalf("retargeted symlink path returned %q, want empty", got)
	}
	if got := probeBinaryAgentVersionForProcess("claude", "claude", startedBeforeUpgrade, 0, false, nil); got != "" {
		t.Fatalf("PATH lookup through retargeted symlink returned %q, want empty", got)
	}

	// Process started AFTER the symlink/binary were installed resolves 2.1.55
	// directly from the versioned target path.
	if got := probeBinaryAgentVersionForProcess("claude", launcher, startedAfterUpgrade, 0, false, nil); got != "2.1.55" {
		t.Fatalf("symlink installed before launch returned %q, want 2.1.55", got)
	}
	if got := probeBinaryAgentVersionForProcess("claude", "claude", startedAfterUpgrade, 0, false, nil); got != "2.1.55" {
		t.Fatalf("PATH lookup installed before launch returned %q, want 2.1.55", got)
	}

	// A direct path known to belong to the running process (such as from
	// /proc/<pid>/exe or kern.procargs2) still extracts its version directly.
	directRunningPath := filepath.Join(root, ".local", "share", "claude", "versions", "2.1.50", "claude")
	if got := probeBinaryAgentVersionForProcess("claude", directRunningPath, startedBeforeUpgrade, 0, false, nil); got != "2.1.50" {
		t.Fatalf("direct running process path returned %q, want 2.1.50", got)
	}
}

func TestWindowAgentResumableLocked(t *testing.T) {
	t.Parallel()
	w := &muxWindow{
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "11111111-1111-4111-8111-111111111111",
		agentSessionAssigned:      true,
		agentSessionIdentityExact: false,
	}
	if w.agentResumableLocked() {
		t.Fatal("unpersisted assigned session should not be marked resumable")
	}
	w.agentSessionPersisted = true
	w.agentSessionPersistedKey = "claude\x0011111111-1111-4111-8111-111111111111"
	if !w.agentResumableLocked() {
		t.Fatal("persisted assigned session should be resumable")
	}
	w.agentSessionPersisted = false
	w.agentSessionIdentityExact = true
	if !w.agentResumableLocked() {
		t.Fatal("exact session identity should be resumable")
	}
	w.agentSessionID = ""
	w.agentSessionIdentityExact = false
	if w.agentResumableLocked() {
		t.Fatal("window without session id or programResume should not be resumable")
	}
	w.programResume = map[int]programResumeRecord{123: {argv: []string{"claude", "--resume", "abc"}}}
	if !w.agentResumableLocked() {
		t.Fatal("window with OSC 7577 programResume should be resumable")
	}
	// A pane whose foreground process returned to a shell (or unrelated
	// command) must not report resumable even when stale agent metadata or
	// OSC 7577 records remain on the window.
	w.agentSessionID = "11111111-1111-4111-8111-111111111111"
	w.agentSessionIdentityExact = true
	w.foregroundCommand = "zsh"
	if w.agentResumableLocked() {
		t.Fatal("shell pane retaining agent metadata should not be marked resumable")
	}
	w.foregroundCommand = "vim"
	if w.agentResumableLocked() {
		t.Fatal("non-agent pane retaining agent metadata should not be marked resumable")
	}
	w.foregroundCommand = "claude"
	if !w.agentResumableLocked() {
		t.Fatal("live agent pane should be marked resumable")
	}
	w.nativeAcpBridgeID = "0123456789abcdef0123456789abcdef"
	if w.agentResumableLocked() {
		t.Fatal("native ACP window should not set terminal agentResumable")
	}
}
