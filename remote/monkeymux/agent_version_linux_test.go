//go:build linux

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestLinuxReplacedBinaryInodeMismatchAvoidsReplacementProbe(t *testing.T) {
	clearAgentBinaryVersionCacheForTest()
	t.Cleanup(clearAgentBinaryVersionCacheForTest)

	// A copy of this test binary stands in for the agent (see TestMain). Some
	// distributions build sleep into one program that goes by its own name, so
	// a copy of it named codex exits at once.
	standIn, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	standInBytes, err := os.ReadFile(standIn)
	if err != nil {
		t.Fatal(err)
	}

	dir := t.TempDir()
	codexPath := filepath.Join(dir, "codex")
	if err := os.WriteFile(codexPath, standInBytes, 0o755); err != nil {
		t.Fatalf("write copied binary: %v", err)
	}

	cmd := exec.Command(codexPath)
	cmd.Env = append(os.Environ(), "MONKEYMUX_TEST_STAND_IN=1")
	if err := cmd.Start(); err != nil {
		t.Fatalf("start copied binary: %v", err)
	}
	pid := cmd.Process.Pid
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})

	if matched, checked := processExecutableMatchesDiskPath(pid, codexPath); !checked || !matched {
		t.Fatalf("before replacement: processExecutableMatchesDiskPath = (%v, %v), want (true, true)", matched, checked)
	}

	// Replace the binary on disk with a new executable whose preserved archive
	// mtime predates the running process, and place it first on PATH.
	replacementPath := filepath.Join(dir, "codex.new")
	if err := os.WriteFile(replacementPath, []byte("#!/bin/sh\necho 'codex-cli 0.160.0'\n"), 0o755); err != nil {
		t.Fatalf("write replacement binary: %v", err)
	}
	oldArchiveTime := time.Now().Add(-time.Hour)
	if err := os.Chtimes(replacementPath, oldArchiveTime, oldArchiveTime); err != nil {
		t.Fatalf("backdate replacement binary: %v", err)
	}
	if err := os.Rename(replacementPath, codexPath); err != nil {
		t.Fatalf("rename replacement binary: %v", err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))

	rawLink, err := os.Readlink(filepath.Join("/proc", strconv.Itoa(pid), "exe"))
	if err != nil {
		t.Fatalf("readlink /proc/%d/exe: %v", pid, err)
	}
	if !strings.HasSuffix(rawLink, " (deleted)") {
		t.Fatalf("expected deleted suffix in /proc/%d/exe, got %q", pid, rawLink)
	}
	if matched, checked := processExecutableMatchesDiskPath(pid, codexPath); !checked || matched {
		t.Fatalf("after replacement: processExecutableMatchesDiskPath = (%v, %v), want (false, true)", matched, checked)
	}

	// Must never probe the replacement file on disk or via PATH (0.160.0).
	if got := detectRunningAgentVersion("codex", pid, time.Now(), "codex"); got == "0.160.0" {
		t.Fatalf("detectRunningAgentVersion misidentified replacement binary version %q", got)
	}
}
