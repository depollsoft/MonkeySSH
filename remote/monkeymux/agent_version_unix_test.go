//go:build !windows

package main

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

func clearAgentBinaryVersionCacheForTest() {
	agentBinaryVersionCache.mu.Lock()
	defer agentBinaryVersionCache.mu.Unlock()
	agentBinaryVersionCache.entries = nil
	agentBinaryVersionCache.order = nil
}

func TestProbeBinaryAgentVersionTimeoutKillsDescendantsAndHonorsWaitDelay(t *testing.T) {
	clearAgentBinaryVersionCacheForTest()
	prevTimeout := agentVersionProbeTimeout
	prevWaitDelay := agentVersionProbeWaitDelay
	agentVersionProbeTimeout = 300 * time.Millisecond
	agentVersionProbeWaitDelay = 100 * time.Millisecond
	t.Cleanup(func() {
		agentVersionProbeTimeout = prevTimeout
		agentVersionProbeWaitDelay = prevWaitDelay
		clearAgentBinaryVersionCacheForTest()
	})

	dir := t.TempDir()
	pidFile := filepath.Join(dir, "child.pid")
	hangingLauncher := filepath.Join(dir, "hanging-claude")
	script := "#!/bin/sh\nsleep 30 &\necho $! > '" + pidFile + "'\nwait\n"
	if err := os.WriteFile(hangingLauncher, []byte(script), 0o755); err != nil {
		t.Fatalf("write hanging launcher: %v", err)
	}

	start := time.Now()
	got := probeBinaryAgentVersion("claude", hangingLauncher, time.Time{})
	elapsed := time.Since(start)
	if got != "" {
		t.Fatalf("probeBinaryAgentVersion(hanging) = %q, want empty", got)
	}
	if elapsed > 2*time.Second {
		t.Fatalf("probeBinaryAgentVersion(hanging) took %v, want bounded timeout", elapsed)
	}

	rawPID, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatalf("read child pid file: %v", err)
	}
	childPID, err := strconv.Atoi(strings.TrimSpace(string(rawPID)))
	if err != nil || childPID <= 0 {
		t.Fatalf("invalid child pid %q: %v", string(rawPID), err)
	}
	t.Cleanup(func() {
		_ = syscall.Kill(childPID, syscall.SIGKILL)
	})
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if !processIDAlive(childPID) {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if processIDAlive(childPID) {
		t.Fatalf("descendant pid %d still alive after probe timeout", childPID)
	}

	// A launcher that prints a version and exits while a background child keeps
	// stdout/stderr open must still return promptly via WaitDelay.
	agentVersionProbeTimeout = 3 * time.Second
	agentVersionProbeWaitDelay = 100 * time.Millisecond
	leakedPIDFile := filepath.Join(dir, "leaked.pid")
	leakingLauncher := filepath.Join(dir, "leaking-claude")
	leakingScript := "#!/bin/sh\nsleep 30 &\necho $! > '" + leakedPIDFile + "'\necho 2.4.6\nexit 0\n"
	if err := os.WriteFile(leakingLauncher, []byte(leakingScript), 0o755); err != nil {
		t.Fatalf("write leaking launcher: %v", err)
	}
	t.Cleanup(func() {
		if raw, err := os.ReadFile(leakedPIDFile); err == nil {
			if pid, err := strconv.Atoi(strings.TrimSpace(string(raw))); err == nil && pid > 0 {
				_ = syscall.Kill(pid, syscall.SIGKILL)
			}
		}
	})

	start = time.Now()
	got = probeBinaryAgentVersion("claude", leakingLauncher, time.Time{})
	elapsed = time.Since(start)
	if got != "2.4.6" {
		t.Fatalf("probeBinaryAgentVersion(leaking) = %q, want 2.4.6", got)
	}
	if elapsed > 1500*time.Millisecond {
		t.Fatalf("probeBinaryAgentVersion(leaking) took %v, want WaitDelay bound", elapsed)
	}
}
