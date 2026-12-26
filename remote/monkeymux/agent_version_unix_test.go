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
	got := probeBinaryAgentVersionForProcess("claude", hangingLauncher, time.Time{}, 0, false, nil)
	elapsed := time.Since(start)
	if got != "" {
		t.Fatalf("probeBinaryAgentVersionForProcess(hanging) = %q, want empty", got)
	}
	if elapsed > 2*time.Second {
		t.Fatalf("probeBinaryAgentVersionForProcess(hanging) took %v, want bounded timeout", elapsed)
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
	got = probeBinaryAgentVersionForProcess("claude", leakingLauncher, time.Time{}, 0, false, nil)
	elapsed = time.Since(start)
	if got != "2.4.6" {
		t.Fatalf("probeBinaryAgentVersionForProcess(leaking) = %q, want 2.4.6", got)
	}
	if elapsed > 1500*time.Millisecond {
		t.Fatalf("probeBinaryAgentVersionForProcess(leaking) took %v, want WaitDelay bound", elapsed)
	}
}

func TestProbeBinaryAgentVersionBoundsOutputMemory(t *testing.T) {
	clearAgentBinaryVersionCacheForTest()
	t.Cleanup(clearAgentBinaryVersionCacheForTest)

	dir := t.TempDir()

	// Noisy launcher: prints a valid version up front followed by >128 KiB
	// across stdout and stderr. The bounded writer must keep draining both
	// streams without blocking while still parsing the retained prefix.
	noisyPrefix := filepath.Join(dir, "noisy-prefix-codex")
	noisyPrefixScript := "#!/bin/sh\n" +
		"echo 'codex-cli 0.155.0'\n" +
		"awk 'BEGIN { s = \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"; for (i = 0; i < 2048; i++) { print s; print s > \"/dev/stderr\" } }'\n"
	if err := os.WriteFile(noisyPrefix, []byte(noisyPrefixScript), 0o755); err != nil {
		t.Fatalf("write noisy-prefix launcher: %v", err)
	}
	if got := probeBinaryAgentVersionForProcess("codex", noisyPrefix, time.Time{}, 0, false, nil); got != "0.155.0" {
		t.Fatalf("probeBinaryAgentVersionForProcess(noisy-prefix) = %q, want 0.155.0", got)
	}

	// Noisy launcher where the version only appears past the 16 KiB retention
	// limit: boundedCommandOutput drops bytes after agentVersionMaxOutputReadBytes
	// instead of buffering the full stream in memory first.
	noisyLate := filepath.Join(dir, "noisy-late-codex")
	noisyLateScript := "#!/bin/sh\n" +
		"awk 'BEGIN { s = \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"; for (i = 0; i < 400; i++) print s }'\n" +
		"echo 'codex-cli 0.155.0'\n"
	if err := os.WriteFile(noisyLate, []byte(noisyLateScript), 0o755); err != nil {
		t.Fatalf("write noisy-late launcher: %v", err)
	}
	if got := probeBinaryAgentVersionForProcess("codex", noisyLate, time.Time{}, 0, false, nil); got != "" {
		t.Fatalf("probeBinaryAgentVersionForProcess(noisy-late) = %q, want empty past 16 KiB bound", got)
	}
}

func TestDetectRunningAgentVersionRejectsReplacedDiskBinaryAndProbesRunningImage(t *testing.T) {
	clearAgentBinaryVersionCacheForTest()
	prevExePath := processExecutablePathForVersion
	prevExeID := processExecutableIdentityForVersion
	prevMatches := processExecutableMatchesDiskPathForVersion
	prevDirect := processExecutableDirectProbePathForVersion
	prevCmdLine := processCommandLineForVersion
	prevMembers := processGroupMembersForVersion
	t.Cleanup(func() {
		processExecutablePathForVersion = prevExePath
		processExecutableIdentityForVersion = prevExeID
		processExecutableMatchesDiskPathForVersion = prevMatches
		processExecutableDirectProbePathForVersion = prevDirect
		processCommandLineForVersion = prevCmdLine
		processGroupMembersForVersion = prevMembers
		clearAgentBinaryVersionCacheForTest()
	})

	dir := t.TempDir()
	// Replacement binary at the original path on disk AND on PATH, with a
	// backdated archive timestamp predating process start so the mtime guard
	// alone would accept it.
	diskPath := filepath.Join(dir, "codex")
	if err := os.WriteFile(diskPath, []byte("#!/bin/sh\necho 'codex-cli 0.160.0'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	oldArchiveTime := time.Now().Add(-time.Hour)
	if err := os.Chtimes(diskPath, oldArchiveTime, oldArchiveTime); err != nil {
		t.Fatal(err)
	}
	runningImage := filepath.Join(dir, "running-codex-image")
	if err := os.WriteFile(runningImage, []byte("#!/bin/sh\necho 'codex-cli 0.155.0'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))

	const fakePID = 4242
	pidStarted := time.Now().Add(-5 * time.Minute)
	processGroupMembersForVersion = func(int) []int { return nil }
	processCommandLineForVersion = func(pid int) []string {
		if pid == fakePID {
			return []string{diskPath}
		}
		return nil
	}
	processExecutablePathForVersion = func(pid int) string {
		if pid == fakePID {
			return diskPath
		}
		return ""
	}
	processExecutableIdentityForVersion = func(pid int) string {
		if pid == fakePID {
			return diskPath + "\x001:1001"
		}
		return ""
	}
	processExecutableMatchesDiskPathForVersion = func(pid int, resolved string) (bool, bool) {
		if pid == fakePID {
			return false, true
		}
		return false, false
	}

	// When the running image can be probed directly (/proc/<pid>/exe), report
	// the running 0.155.0 version instead of the replacement 0.160.0 file.
	processExecutableDirectProbePathForVersion = func(pid int) string {
		if pid == fakePID {
			return runningImage
		}
		return ""
	}
	if got := detectRunningAgentVersion("codex", fakePID, pidStarted, "codex"); got != "0.155.0" {
		t.Fatalf("detectRunningAgentVersion(direct probe) = %q, want 0.155.0", got)
	}

	// When the running image cannot be probed directly, reject disk and PATH
	// fallback instead of stamping the replacement binary's 0.160.0 version.
	clearAgentBinaryVersionCacheForTest()
	processExecutableDirectProbePathForVersion = func(int) string { return "" }
	if got := detectRunningAgentVersion("codex", fakePID, pidStarted, "codex"); got != "" {
		t.Fatalf("detectRunningAgentVersion(no direct probe) = %q, want empty", got)
	}
}

func TestDetectRunningAgentVersionDeduplicatesFallbackAndCachesCleanEmptyProbe(t *testing.T) {
	clearAgentBinaryVersionCacheForTest()
	prevExePath := processExecutablePathForVersion
	prevCmdLine := processCommandLineForVersion
	prevMembers := processGroupMembersForVersion
	t.Cleanup(func() {
		processExecutablePathForVersion = prevExePath
		processCommandLineForVersion = prevCmdLine
		processGroupMembersForVersion = prevMembers
		clearAgentBinaryVersionCacheForTest()
	})

	dir := t.TempDir()
	counterPath := filepath.Join(dir, "invocations")
	codexPath := filepath.Join(dir, "codex")
	script := "#!/bin/sh\necho x >> '" + counterPath + "'\nexit 0\n"
	if err := os.WriteFile(codexPath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))

	processGroupMembersForVersion = func(int) []int { return nil }
	processExecutablePathForVersion = func(int) string { return "/bin/sh" }
	processCommandLineForVersion = func(int) []string { return []string{"/bin/sh", codexPath} }

	pidStarted := time.Now().Add(time.Minute)
	if got := detectRunningAgentVersion("codex", 4242, pidStarted, "codex"); got != "" {
		t.Fatalf("first detectRunningAgentVersion = %q, want empty", got)
	}
	if got := detectRunningAgentVersion("codex", 4242, pidStarted, "codex"); got != "" {
		t.Fatalf("second detectRunningAgentVersion = %q, want empty", got)
	}
	raw, err := os.ReadFile(counterPath)
	if err != nil {
		t.Fatalf("read invocation counter: %v", err)
	}
	lines := strings.Fields(string(raw))
	if len(lines) != 1 {
		t.Fatalf("fallback binary probed %d times across repeated calls, want 1", len(lines))
	}

	// Uncacheable probe (non-zero exit with no output) must still be invoked
	// at most once per detectRunningAgentVersion call even when fallbackCommand
	// matches agentRegistry[tool].launch.executable.
	clearAgentBinaryVersionCacheForTest()
	failCounterPath := filepath.Join(dir, "fail-invocations")
	failScript := "#!/bin/sh\necho x >> '" + failCounterPath + "'\nexit 1\n"
	if err := os.WriteFile(codexPath, []byte(failScript), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := detectRunningAgentVersion("codex", 4242, pidStarted, "codex"); got != "" {
		t.Fatalf("failing detectRunningAgentVersion = %q, want empty", got)
	}
	rawFail, err := os.ReadFile(failCounterPath)
	if err != nil {
		t.Fatalf("read fail invocation counter: %v", err)
	}
	if got := len(strings.Fields(string(rawFail))); got != 1 {
		t.Fatalf("uncacheable fallback binary probed %d times in one call, want 1", got)
	}
}
