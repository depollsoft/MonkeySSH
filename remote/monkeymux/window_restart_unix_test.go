//go:build !windows

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func writeFakeClaudeBinary(t *testing.T, path string, version string, logPath string) {
	t.Helper()
	script := fmt.Sprintf(`#!/bin/sh
if [ "$1" = "--version" ]; then
  echo "claude %s"
  exit 0
fi
printf '%%s|%%s\n' %q "$*" >> %q
trap 'exit 0' HUP TERM INT
while :; do sleep 1; done
`, version, version, logPath)
	// Replace the file as an installer does. The server may be starting the old
	// script to read its version, and Linux refuses to write to a file that is
	// being executed (ETXTBSY). Nor can it execute one that is open for writing,
	// so keep a concurrent fork from inheriting this descriptor.
	staged := path + ".new"
	syscall.ForkLock.RLock()
	err := os.WriteFile(staged, []byte(script), 0o700)
	syscall.ForkLock.RUnlock()
	if err != nil {
		t.Fatalf("write fake claude: %v", err)
	}
	if err := os.Rename(staged, path); err != nil {
		t.Fatalf("install fake claude: %v", err)
	}
}

func TestRestartWindowPreservesSlotAndRunsUpdatedBinary(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "launch.log")
	claudePath := filepath.Join(binDir, "claude")
	writeFakeClaudeBinary(t, claudePath, "1.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	server := newMuxServer("test-restart-slot")
	defer server.close()

	w0, err := server.createWindow(createWindowOptions{name: "shell-0", cwd: home, command: "sleep 60"})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	w1, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       home,
		command:                   claudePath,
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "11111111-1111-4111-8111-111111111111",
		agentSessionIdentityExact: true,
	})
	if err != nil {
		t.Fatalf("create w1: %v", err)
	}
	w2, err := server.createWindow(createWindowOptions{name: "shell-2", cwd: home, command: "sleep 60"})
	if err != nil {
		t.Fatalf("create w2: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}

	// Wait until the initial launch recorded v1.0.0.
	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		return strings.Contains(string(data), "1.0.0|")
	}, func() {
		data, _ := os.ReadFile(logPath)
		t.Fatalf("timed out waiting for initial fake claude v1.0.0 launch; log=%q", string(data))
	})

	// Upgrade the binary on disk while the window is running.
	writeFakeClaudeBinary(t, claudePath, "2.0.0", logPath)

	restarted, err := server.restartWindow(w1.id, false)
	if err != nil {
		t.Fatalf("restartWindow failed: %v", err)
	}
	if restarted == nil || restarted.id == w1.id {
		t.Fatalf("expected fresh replacement window, got %+v", restarted)
	}

	// Confirm the restarted window kept middle slot index 1 and stayed active.
	snaps := server.snapshots()
	if len(snaps) != 3 {
		t.Fatalf("window count = %d, want 3", len(snaps))
	}
	if snaps[0].ID != w0.id || snaps[1].ID != restarted.id || snaps[2].ID != w2.id {
		t.Fatalf("window order = [%s, %s, %s], want [%s, %s, %s]",
			snaps[0].ID, snaps[1].ID, snaps[2].ID, w0.id, restarted.id, w2.id)
	}
	if snaps[1].Index != 1 || !snaps[1].Active {
		t.Fatalf("restarted snapshot = %+v, want index=1 active=true", snaps[1])
	}

	// Confirm the replacement launched the updated v2.0.0 binary with --resume.
	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		text := string(data)
		return strings.Contains(text, "2.0.0|") &&
			strings.Contains(text, "--resume 11111111-1111-4111-8111-111111111111")
	}, func() {
		data, _ := os.ReadFile(logPath)
		t.Fatalf("timed out waiting for restarted fake claude v2.0.0 with --resume; log=%q", string(data))
	})
}

func TestRestartSingleWindowDoesNotShutDownServer(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "launch.log")
	claudePath := filepath.Join(binDir, "claude")
	writeFakeClaudeBinary(t, claudePath, "1.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	server := newMuxServer("test-restart-single")
	defer server.close()

	only, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       home,
		command:                   claudePath,
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "22222222-2222-4222-8222-222222222222",
		agentSessionIdentityExact: true,
	})
	if err != nil {
		t.Fatalf("create only window: %v", err)
	}

	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		return strings.Contains(string(data), "1.0.0|")
	}, func() {
		data, _ := os.ReadFile(logPath)
		t.Fatalf("timed out waiting for initial launch; log=%q", string(data))
	})

	writeFakeClaudeBinary(t, claudePath, "1.5.0", logPath)
	restarted, err := server.restartWindow(only.id, false)
	if err != nil {
		t.Fatalf("restartWindow on sole window failed: %v", err)
	}
	server.mu.Lock()
	closed := server.closed
	server.mu.Unlock()
	if closed {
		t.Fatal("server shut down while restarting its sole window")
	}
	snaps := server.snapshots()
	if len(snaps) != 1 || snaps[0].ID != restarted.id || !snaps[0].Active {
		t.Fatalf("unexpected snapshots after sole-window restart: %+v", snaps)
	}
	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		return strings.Contains(string(data), "1.5.0|")
	}, func() {
		data, _ := os.ReadFile(logPath)
		t.Fatalf("timed out waiting for restarted fake claude v1.5.0; log=%q", string(data))
	})
}

func TestRestartNonResumableWindowRefusesWithoutClosing(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	server := newMuxServer("test-restart-nonresumable")
	defer server.close()

	shellWin, err := server.createWindow(createWindowOptions{
		name:    "shell",
		cwd:     home,
		command: "sleep 60",
	})
	if err != nil {
		t.Fatalf("create shell window: %v", err)
	}
	if _, err := server.restartWindow(shellWin.id, false); err == nil {
		t.Fatal("expected error restarting non-resumable shell window")
	}
	snaps := server.snapshots()
	if len(snaps) != 1 || snaps[0].ID != shellWin.id {
		t.Fatalf("non-resumable window should remain open, got %+v", snaps)
	}
}

func TestReplaceAcpBridgeWindowGuardsInvalidAndConcurrentRequests(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	server := newMuxServer("replace-guards")
	t.Cleanup(server.close)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	win, err := server.createWindow(createWindowOptions{
		name:                "Custom Chat",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "copilot-cli",
	})
	if err != nil {
		t.Fatalf("create native window: %v", err)
	}

	client := &controlClient{}
	handled, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-invalid",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeID,
		ProviderID:      "copilot-cli",
		Provider:        "Copilot",
		Command:         "",
		Cwd:             home,
	})
	if !handled || err == nil {
		t.Fatalf("expected invalid launch to be rejected before retiring window, got handled=%v err=%v", handled, err)
	}
	if snaps := server.snapshots(); len(snaps) != 1 || snaps[0].ID != win.id {
		t.Fatalf("old window should remain intact after invalid request, got %+v", snaps)
	}

	server.mu.Lock()
	win.restarting = true
	server.mu.Unlock()

	handled, err = client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-dup",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeID,
		ProviderID:      "copilot-cli",
		Provider:        "Copilot",
		Command:         "copilot --acp",
		Cwd:             home,
	})
	if !handled || err == nil || !strings.Contains(err.Error(), "already restarting") {
		t.Fatalf("expected concurrent replace to be rejected, got handled=%v err=%v", handled, err)
	}
}

func TestReplaceAcpBridgeWindowRejectsConcurrentAfterRetireAndPreservesFocus(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	origArgs := nativeAcpWindowArguments
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
		nativeAcpWindowArguments = origArgs
	})
	stopNativeAcpBridgeForWindow = func(string) error { return nil }
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return []string{"/bin/sh", "-c", "sleep 60"}, nil
	}

	startedCh := make(chan struct{})
	releaseCh := make(chan struct{})
	var startCalls atomic.Int32
	startAcpBridgeForReplace = func(
		ctx context.Context,
		providerID string,
		providerLabel string,
		command string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		startCalls.Add(1)
		close(startedCh)
		<-releaseCh
		return &acpBridge{id: "fedcba9876543210fedcba9876543210"}, nil
	}

	server := newMuxServer("replace-concurrent-focus")
	t.Cleanup(server.close)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	w0, err := server.createWindow(createWindowOptions{name: "shell", cwd: home, command: "sleep 60"})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	w1, err := server.createWindow(createWindowOptions{
		name:                "Custom Chat",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "copilot-cli",
	})
	if err != nil {
		t.Fatalf("create w1: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}

	client := &controlClient{}
	req := controlMessage{
		ID:              "req-1",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeID,
		ProviderID:      "copilot-cli",
		Provider:        "Copilot",
		Command:         "copilot --acp",
		Cwd:             home,
	}

	type replaceResult struct {
		handled bool
		err     error
	}
	firstDone := make(chan replaceResult, 1)
	go func() {
		handled, err := client.replaceAcpBridgeWindow(context.Background(), server, req)
		firstDone <- replaceResult{handled: handled, err: err}
	}()

	<-startedCh

	// Old window has now been retired; a second replacement request for the
	// same bridge ID must still be rejected instead of starting a duplicate.
	dupHandled, dupErr := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-2",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeID,
		ProviderID:      "copilot-cli",
		Provider:        "Copilot",
		Command:         "copilot --acp",
		Cwd:             home,
	})
	if !dupHandled || dupErr == nil || !strings.Contains(dupErr.Error(), "already restarting") {
		t.Fatalf("expected second replace after retire to be rejected, got handled=%v err=%v", dupHandled, dupErr)
	}

	// User switches focus to w0 while replacement bridge startup is pending.
	if err := server.selectWindow(w0.id); err != nil {
		t.Fatalf("select w0 during replace: %v", err)
	}
	close(releaseCh)

	res := <-firstDone
	if !res.handled || res.err != nil {
		t.Fatalf("first replace failed: handled=%v err=%v", res.handled, res.err)
	}
	if got := startCalls.Load(); got != 1 {
		t.Fatalf("startAcpBridgeForReplace calls = %d, want 1", got)
	}
	snaps := server.snapshots()
	if len(snaps) != 2 {
		t.Fatalf("window count = %d, want 2", len(snaps))
	}
	if snaps[0].ID != w0.id || !snaps[0].Active {
		t.Fatalf("expected user-selected w0 to stay active, snaps=%+v", snaps)
	}
	if snaps[1].Index != 1 || snaps[1].Active || snaps[1].NativeAcpBridgeID != "fedcba9876543210fedcba9876543210" {
		t.Fatalf("unexpected replacement snapshot: %+v", snaps[1])
	}
}

func TestReplaceAcpBridgeWindowPropagatesStopErrorAndPreservesWindow(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
	})

	stopErr := errors.New("bridge busy")
	stopNativeAcpBridgeForWindow = func(string) error { return stopErr }
	var startCalls atomic.Int32
	startAcpBridgeForReplace = func(
		ctx context.Context,
		providerID string,
		providerLabel string,
		command string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		startCalls.Add(1)
		return nil, errors.New("unexpected start")
	}

	server := newMuxServer("replace-stop-error")
	t.Cleanup(server.close)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	win, err := server.createWindow(createWindowOptions{
		name:                "Chat",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "copilot-cli",
	})
	if err != nil {
		t.Fatalf("create native window: %v", err)
	}

	client := &controlClient{}
	handled, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-stop-fail",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeID,
		ProviderID:      "copilot-cli",
		Provider:        "Copilot",
		Command:         "copilot --acp",
		Cwd:             home,
	})
	if !handled || !errors.Is(err, stopErr) {
		t.Fatalf("expected stop error to propagate, got handled=%v err=%v", handled, err)
	}
	if startCalls.Load() != 0 {
		t.Fatalf("replacement bridge must not start when stop fails; calls=%d", startCalls.Load())
	}
	snaps := server.snapshots()
	if len(snaps) != 1 || snaps[0].ID != win.id {
		t.Fatalf("old window should remain open for retry after stop error, got %+v", snaps)
	}
	server.mu.Lock()
	restarting := win.restarting
	closing := win.closing
	server.mu.Unlock()
	if restarting || closing {
		t.Fatalf("old window flags should reset after stop error: restarting=%v closing=%v", restarting, closing)
	}

	// Missing-window fallback must also propagate bridge stop errors.
	handled, err = client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-missing-stop-fail",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		ProviderID:      "copilot-cli",
		Provider:        "Copilot",
		Command:         "copilot --acp",
		Cwd:             home,
	})
	if !handled || !errors.Is(err, stopErr) {
		t.Fatalf("expected missing-window fallback to propagate stop error, got handled=%v err=%v", handled, err)
	}
	if startCalls.Load() != 0 {
		t.Fatalf("missing-window fallback must not start replacement when stop fails; calls=%d", startCalls.Load())
	}
}

func TestReplaceSoleAcpBridgeWindowFailureTriggersIdleShutdown(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
	})
	stopNativeAcpBridgeForWindow = func(string) error { return nil }
	startAcpBridgeForReplace = func(
		ctx context.Context,
		providerID string,
		providerLabel string,
		command string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		return nil, errors.New("start failed")
	}

	server := newMuxServer("replace-sole-fail")
	t.Cleanup(server.close)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	if _, err := server.createWindow(createWindowOptions{
		name:                "Solo Chat",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "copilot-cli",
	}); err != nil {
		t.Fatalf("create sole native window: %v", err)
	}

	client := &controlClient{}
	handled, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-sole-fail",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeID,
		ProviderID:      "copilot-cli",
		Provider:        "Copilot",
		Command:         "copilot --acp",
		Cwd:             home,
	})
	if !handled || err == nil {
		t.Fatalf("expected failed sole replacement, got handled=%v err=%v", handled, err)
	}

	waitUntil(t, 3*time.Second, 10*time.Millisecond, func() bool {
		server.mu.Lock()
		defer server.mu.Unlock()
		return server.closed
	}, func() {
		t.Fatal("server stayed open with zero windows after sole replacement failed")
	})
}

func TestRefreshProcessMetadataSkipsProcessStartLookupForShellsAndUnchangedAgents(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStarted := processStartedAtForMetadata
	origVersion := detectRunningAgentVersionForMetadata
	origImage := processImageIdentityForMetadata
	t.Cleanup(func() {
		processStartedAtForMetadata = origStarted
		detectRunningAgentVersionForMetadata = origVersion
		processImageIdentityForMetadata = origImage
	})

	var startedCalls atomic.Int32
	var versionCalls atomic.Int32
	var currentImage atomic.Value
	currentImage.Store("/usr/bin/node\x00/opt/claude/2.1.50/index.js")
	var currentVersion atomic.Value
	currentVersion.Store("2.1.50")

	fixedStart := time.Now().Add(-time.Minute).Truncate(time.Second)
	processStartedAtForMetadata = func(pid int) time.Time {
		startedCalls.Add(1)
		return fixedStart
	}
	processImageIdentityForMetadata = func(pid int) string {
		return currentImage.Load().(string)
	}
	detectRunningAgentVersionForMetadata = func(tool string, pid int, pidStarted time.Time, command string) string {
		versionCalls.Add(1)
		return currentVersion.Load().(string)
	}

	sleepPath, err := exec.LookPath("sleep")
	if err != nil {
		t.Fatalf("look up sleep: %v", err)
	}

	server := newMuxServer("metadata-start-skip")
	t.Cleanup(server.close)

	shellWin, err := server.createWindow(createWindowOptions{
		name: "shell",
		cwd:  home,
		args: []string{sleepPath, "60"},
	})
	if err != nil {
		t.Fatalf("create shell window: %v", err)
	}
	server.mu.Lock()
	shellWin.lastProcessMetadataRefresh = time.Time{}
	server.mu.Unlock()
	server.refreshProcessMetadata(shellWin.id)
	if got := startedCalls.Load(); got != 0 {
		t.Fatalf("shell window should not trigger process start lookup; calls=%d", got)
	}

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	claudePath := filepath.Join(binDir, "claude")
	writeFakeClaudeBinary(t, claudePath, "2.1.50", filepath.Join(home, "claude.log"))

	agentWin, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       home,
		args:                      []string{claudePath},
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "11111111-1111-4111-8111-111111111111",
		agentSessionIdentityExact: true,
	})
	if err != nil {
		t.Fatalf("create agent window: %v", err)
	}
	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(filepath.Join(home, "claude.log"))
		return strings.Contains(string(data), "2.1.50|")
	}, func() {
		t.Fatal("timed out waiting for fake claude process to start")
	})
	// Prime the session-binding watch so later refreshes only count
	// refreshProcessMetadata's own start-time lookups.
	server.refreshAgentSessionBinding(agentWin.id)

	// First refresh probes the agent process start time and version.
	server.mu.Lock()
	agentWin.lastProcessMetadataRefresh = time.Time{}
	agentWin.lastForegroundCommandRefresh = time.Time{}
	agentWin.lastProcessStartRefresh = time.Time{}
	agentWin.agentVersionProbed = false
	agentWin.agentVersion = ""
	agentWin.agentVersionTool = ""
	agentWin.agentVersionPid = 0
	agentWin.agentVersionStarted = time.Time{}
	agentWin.agentVersionImage = ""
	server.mu.Unlock()
	startedCalls.Store(0)
	versionCalls.Store(0)
	server.refreshProcessMetadataForce(agentWin.id)
	if got := startedCalls.Load(); got != 1 {
		t.Fatalf("initial agent refresh should query process start once; calls=%d", got)
	}

	// Second refresh within processCommandRecheckInterval with unchanged pgrp
	// must reuse the cached start time without calling processStartedAtForMetadata again.
	server.mu.Lock()
	agentWin.lastProcessMetadataRefresh = time.Now().Add(-time.Second)
	agentWin.lastForegroundCommandRefresh = time.Now()
	server.mu.Unlock()
	server.refreshProcessMetadata(agentWin.id)
	if got := startedCalls.Load(); got != 1 {
		t.Fatalf("unchanged agent refresh should reuse cached start time; calls=%d", got)
	}

	// Once processCommandRecheckInterval elapses, the periodic recheck queries
	// the start time and image identity again. With the image unchanged, it
	// keeps the cached version without re-probing.
	server.mu.Lock()
	agentWin.lastProcessMetadataRefresh = time.Now().Add(-time.Second)
	agentWin.lastProcessStartRefresh = time.Now().Add(-processCommandRecheckInterval - time.Second)
	server.mu.Unlock()
	server.refreshProcessMetadata(agentWin.id)
	if got := startedCalls.Load(); got != 2 {
		t.Fatalf("periodic recheck should query process start again; calls=%d", got)
	}
	if got := versionCalls.Load(); got != 1 {
		t.Fatalf("unchanged image must not re-probe version; calls=%d", got)
	}

	// Dropping only the script path (e.g. Node process.title overwrite) must
	// not trigger a false re-probe.
	currentImage.Store("/usr/bin/node")
	server.mu.Lock()
	agentWin.lastProcessMetadataRefresh = time.Now().Add(-time.Second)
	agentWin.lastProcessStartRefresh = time.Now().Add(-processCommandRecheckInterval - time.Second)
	server.mu.Unlock()
	server.refreshProcessMetadata(agentWin.id)
	if got := versionCalls.Load(); got != 1 {
		t.Fatalf("script-path erasure alone must not re-probe version; calls=%d", got)
	}

	// Exec-in-place into an updated binary/script keeps the same PID, tool, and
	// process start time, but changes image identity -> must re-probe and
	// refresh agentVersion.
	currentImage.Store("/usr/bin/node\x00/opt/claude/2.1.55/index.js")
	currentVersion.Store("2.1.55")
	server.mu.Lock()
	agentWin.lastProcessMetadataRefresh = time.Now().Add(-time.Second)
	agentWin.lastProcessStartRefresh = time.Now().Add(-processCommandRecheckInterval - time.Second)
	server.mu.Unlock()
	server.refreshProcessMetadata(agentWin.id)
	if got := versionCalls.Load(); got != 2 {
		t.Fatalf("exec-in-place image change must re-probe version; calls=%d", got)
	}
	server.mu.Lock()
	gotVersion := agentWin.agentVersion
	server.mu.Unlock()
	if gotVersion != "2.1.55" {
		t.Fatalf("agentVersion after exec-in-place = %q, want 2.1.55", gotVersion)
	}
}

func TestOverlappingRestartsPreserveWindowOrder(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	origArgs := nativeAcpWindowArguments
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
		nativeAcpWindowArguments = origArgs
	})
	stopNativeAcpBridgeForWindow = func(string) error { return nil }
	// Nothing serves these bridges, which would close their windows.
	nativeAcpWindowArguments = func(string) ([]string, error) { return []string{"/bin/sleep", "60"}, nil }

	aRetired := make(chan struct{})
	bRetired := make(chan struct{})
	releaseA := make(chan struct{})
	releaseB := make(chan struct{})

	const (
		bridgeA1 = "11111111111111111111111111111111"
		bridgeA2 = "22222222222222222222222222222222"
		bridgeB1 = "33333333333333333333333333333333"
		bridgeB2 = "44444444444444444444444444444444"
	)

	startAcpBridgeForReplace = func(
		ctx context.Context,
		providerID string,
		providerLabel string,
		command string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		switch providerLabel {
		case "AgentA":
			close(aRetired)
			<-releaseA
			return &acpBridge{id: bridgeA2}, nil
		case "AgentB":
			close(bRetired)
			<-releaseB
			return &acpBridge{id: bridgeB2}, nil
		default:
			return nil, fmt.Errorf("unexpected provider %q", providerLabel)
		}
	}

	server := newMuxServer("overlap-order")
	t.Cleanup(server.close)

	if _, err := server.createWindow(createWindowOptions{
		name:                "A",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeA1,
		nativeAcpProviderID: "copilot-cli",
	}); err != nil {
		t.Fatalf("create A: %v", err)
	}
	if _, err := server.createWindow(createWindowOptions{
		name:                "B",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeB1,
		nativeAcpProviderID: "copilot-cli",
	}); err != nil {
		t.Fatalf("create B: %v", err)
	}
	winC, err := server.createWindow(createWindowOptions{
		name:    "C",
		cwd:     home,
		command: "sleep 60",
	})
	if err != nil {
		t.Fatalf("create C: %v", err)
	}

	client := &controlClient{}
	doneA := make(chan error, 1)
	doneB := make(chan error, 1)

	// Retire A first, then retire B while A is still starting its replacement.
	go func() {
		_, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
			ID:              "req-a",
			Type:            "start_acp_bridge",
			ReplaceBridgeID: bridgeA1,
			ProviderID:      "copilot-cli",
			Provider:        "AgentA",
			Command:         "copilot --acp",
			Cwd:             home,
		})
		doneA <- err
	}()
	<-aRetired

	go func() {
		_, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
			ID:              "req-b",
			Type:            "start_acp_bridge",
			ReplaceBridgeID: bridgeB1,
			ProviderID:      "copilot-cli",
			Provider:        "AgentB",
			Command:         "copilot --acp",
			Cwd:             home,
		})
		doneB <- err
	}()
	<-bRetired

	// Complete A before B (previously produced [B', A', C] because both saved
	// array position 0 after earlier windows were retired).
	close(releaseA)
	if err := <-doneA; err != nil {
		t.Fatalf("replace A failed: %v", err)
	}
	close(releaseB)
	if err := <-doneB; err != nil {
		t.Fatalf("replace B failed: %v", err)
	}

	snaps := server.snapshots()
	if len(snaps) != 3 {
		t.Fatalf("window count = %d, want 3", len(snaps))
	}
	if snaps[0].Name != "A" || snaps[0].Index != 0 || snaps[0].NativeAcpBridgeID != bridgeA2 ||
		snaps[1].Name != "B" || snaps[1].Index != 1 || snaps[1].NativeAcpBridgeID != bridgeB2 ||
		snaps[2].ID != winC.id || snaps[2].Index != 2 {
		t.Fatalf("overlapping replacements reordered windows: %+v", snaps)
	}
}

func TestRestartRejectedAfterDeferredExitClosesSoleWindow(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origEnrich := enrichRestoreForRestart
	t.Cleanup(func() {
		enrichRestoreForRestart = origEnrich
	})

	sleepPath, err := exec.LookPath("sleep")
	if err != nil {
		t.Fatalf("look up sleep: %v", err)
	}

	server := newMuxServer("rejected-deferred-exit")
	t.Cleanup(server.close)

	win, err := server.createWindow(createWindowOptions{
		name: "plain-shell",
		cwd:  home,
		args: []string{sleepPath, "60"},
	})
	if err != nil {
		t.Fatalf("create sole window: %v", err)
	}

	enrichRestoreForRestart = func(restore *serverRestore) {
		// Kill the sole window's process during resume discovery so
		// markWindowClosed observes window.restarting == true and defers close
		// via exitedDuringRestart. Use SIGKILL rather than SIGHUP because test
		// runners launched under nohup/background shells ignore SIGHUP.
		server.mu.Lock()
		proc := win.proc
		server.mu.Unlock()
		if proc != nil {
			proc.Kill()
		}
		waitUntil(t, 3*time.Second, 10*time.Millisecond, func() bool {
			server.mu.Lock()
			defer server.mu.Unlock()
			return win.exitedDuringRestart
		}, func() {
			t.Error("timed out waiting for deferred exit during resume discovery")
		})
	}

	if _, err := server.restartWindow(win.id, false); err == nil {
		t.Fatal("expected non-resumable restartWindow to be rejected")
	}

	waitUntil(t, 3*time.Second, 10*time.Millisecond, func() bool {
		server.mu.Lock()
		defer server.mu.Unlock()
		return server.closed && len(server.windows) == 0
	}, func() {
		server.mu.Lock()
		defer server.mu.Unlock()
		t.Fatalf("sole dead window remained open after rejected restart: closed=%v windows=%d",
			server.closed, len(server.windows))
	})
}

func TestRestartWindowRejectsShellPaneRetainingAgentMetadata(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	shPath, err := exec.LookPath("sh")
	if err != nil {
		t.Fatalf("look up sh: %v", err)
	}

	server := newMuxServer("shell-retaining-agent")
	t.Cleanup(server.close)

	win, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       home,
		args:                      []string{shPath, "-c", "sleep 60"},
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "11111111-1111-4111-8111-111111111111",
		agentSessionIdentityExact: true,
	})
	if err != nil {
		t.Fatalf("create window: %v", err)
	}

	server.mu.Lock()
	win.foregroundCommand = "zsh"
	win.lastProcessMetadataRefresh = time.Now()
	resumable := win.agentResumableLocked()
	server.mu.Unlock()
	if resumable {
		t.Fatal("expected shell window retaining agent metadata to report agentResumable=false")
	}

	if _, err := server.restartWindow(win.id, false); err == nil {
		t.Fatal("expected restartWindow to reject shell window retaining stale agent metadata")
	}

	server.mu.Lock()
	stillOpen := server.windowByIDLocked(win.id) == win && !win.closed && !win.restarting && !win.closing
	server.mu.Unlock()
	if !stillOpen {
		t.Fatal("rejected shell restart should leave the shell window intact")
	}
}

func TestReplaceAcpBridgeWindowRemembersRetiredBridges(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	origArgs := nativeAcpWindowArguments
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
		nativeAcpWindowArguments = origArgs
	})
	stopNativeAcpBridgeForWindow = func(string) error { return nil }
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return []string{"/bin/sh", "-c", "sleep 60"}, nil
	}
	bridgeIDs := []string{
		"0123456789abcdef0123456789abcdef",
		"11111111111111111111111111111111",
		"22222222222222222222222222222222",
	}
	next := 1
	startAcpBridgeForReplace = func(
		context.Context, string, string, string, string, func(*acpBridge),
	) (*acpBridge, error) {
		bridge := &acpBridge{id: bridgeIDs[next]}
		next++
		return bridge, nil
	}

	server := newMuxServer("replace-remembers-bridges")
	t.Cleanup(server.close)
	if _, err := server.createWindow(createWindowOptions{
		name:                "Chat",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeIDs[0],
		nativeAcpProviderID: "copilot-cli",
	}); err != nil {
		t.Fatalf("create window: %v", err)
	}

	client := &controlClient{}
	for round := 0; round < 2; round++ {
		handled, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
			ID:              fmt.Sprintf("req-%d", round),
			Type:            "start_acp_bridge",
			ReplaceBridgeID: bridgeIDs[round],
			ProviderID:      "copilot-cli",
			Provider:        "Copilot",
			Command:         "copilot --acp",
			Cwd:             home,
		})
		if !handled || err != nil {
			t.Fatalf("replace %d: handled=%v err=%v", round, handled, err)
		}
		snaps := server.snapshots()
		if len(snaps) != 1 || snaps[0].NativeAcpBridgeID != bridgeIDs[round+1] {
			t.Fatalf("replace %d: unexpected snapshots %+v", round, snaps)
		}
		if got, want := snaps[0].NativeAcpPreviousBridgeIDs, bridgeIDs[:round+1]; !slices.Equal(got, want) {
			t.Fatalf("replace %d: previous bridges = %v, want %v", round, got, want)
		}
	}

	// A server upgrade restores the window from its snapshot.
	restored := restoreFromWindowSnapshots(server.snapshots())
	options := createWindowOptionsForRestore(restored.Windows[0], false)
	if got, want := options.nativeAcpPreviousBridgeIDs, bridgeIDs[:2]; !slices.Equal(got, want) {
		t.Fatalf("restored previous bridges = %v, want %v", got, want)
	}
}

func TestPreviousNativeAcpBridgeIDsAreBoundedAndDistinct(t *testing.T) {
	id := func(n int) string { return fmt.Sprintf("%032x", n) }
	var previous []string
	for n := 1; n <= maxPreviousNativeAcpBridgeIDs+3; n++ {
		previous = previousNativeAcpBridgeIDs(previous, id(n), "")
	}
	if len(previous) != maxPreviousNativeAcpBridgeIDs || previous[len(previous)-1] != id(maxPreviousNativeAcpBridgeIDs+3) {
		t.Fatalf("unexpected bounded list: %v", previous)
	}
	current := previous[len(previous)-1]
	got := previousNativeAcpBridgeIDs(previous, previous[0], current)
	if slices.Contains(got, current) || got[len(got)-1] != previous[0] || len(got) != len(previous)-1 {
		t.Fatalf("expected current dropped and repeat moved last: %v", got)
	}
	if got := previousNativeAcpBridgeIDs(nil, "not-a-bridge", ""); len(got) != 0 {
		t.Fatalf("invalid id kept: %v", got)
	}
}

func TestReplaceAcpBridgeWindowCrossProviderKeepsSlotUpdatesNameAndDoesNotLeakSessionID(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	origArgs := nativeAcpWindowArguments
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
		nativeAcpWindowArguments = origArgs
	})

	var (
		eventsMu sync.Mutex
		events   []string
	)
	recordEvent := func(event string) {
		eventsMu.Lock()
		events = append(events, event)
		eventsMu.Unlock()
	}
	stopNativeAcpBridgeForWindow = func(id string) error {
		recordEvent("stop:" + id)
		return nil
	}
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return []string{"/bin/sh", "-c", "sleep 60"}, nil
	}

	nextIDs := []string{
		"22222222222222222222222222222222",
		"33333333333333333333333333333333",
	}
	startIdx := 0
	var configuredSessionIDs []string
	startAcpBridgeForReplace = func(
		ctx context.Context,
		providerID string,
		providerLabel string,
		command string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		id := nextIDs[startIdx]
		startIdx++
		recordEvent("start:" + id)
		b := &acpBridge{id: id, providerID: providerID}
		if configure != nil {
			configure(b)
		}
		if b.resumeSessionID != "" {
			configuredSessionIDs = append(configuredSessionIDs, b.resumeSessionID)
		}
		return b, nil
	}

	server := newMuxServer("replace-cross-provider")
	t.Cleanup(server.close)

	const bridgeA = "11111111111111111111111111111111"
	const bridgeB = "44444444444444444444444444444444"
	if _, err := server.createWindow(createWindowOptions{name: "shell-0", cwd: home, command: "sleep 60"}); err != nil {
		t.Fatalf("create shell-0: %v", err)
	}
	// Default-named Claude window in slot 1 (pinned + active).
	w1, err := server.createWindow(createWindowOptions{
		name:                "Claude Code",
		cwd:                 home,
		pinned:              true,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeA,
		nativeAcpProviderID: "builtin:claude-agent-acp",
	})
	if err != nil {
		t.Fatalf("create w1: %v", err)
	}
	// Custom-named Claude window in slot 2.
	if _, err := server.createWindow(createWindowOptions{
		name:                "Auth refactor",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeB,
		nativeAcpProviderID: "builtin:claude-agent-acp",
	}); err != nil {
		t.Fatalf("create w2: %v", err)
	}
	if _, err := server.createWindow(createWindowOptions{name: "shell-3", cwd: home, command: "sleep 60"}); err != nil {
		t.Fatalf("create shell-3: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}

	client := &controlClient{}
	// Hand off default-named pinned window in slot 0 (pinned partition) to Codex.
	handled, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-handoff-default-name",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeA,
		ProviderID:      "builtin:codex",
		Provider:        "Codex",
		Command:         "codex-acp",
		Cwd:             home,
	})
	if !handled || err != nil {
		t.Fatalf("handoff default-named window: handled=%v err=%v", handled, err)
	}
	// New bridge must start before stopping the outgoing bridge on handoff.
	eventsMu.Lock()
	gotEvents := slices.Clone(events)
	eventsMu.Unlock()
	if want := []string{"start:" + nextIDs[0], "stop:" + bridgeA}; !slices.Equal(gotEvents, want) {
		t.Fatalf("events = %v, want %v", gotEvents, want)
	}
	if len(configuredSessionIDs) != 0 {
		t.Fatalf("cross-provider handoff leaked openSessionIDs: %v", configuredSessionIDs)
	}

	snaps := server.snapshots()
	if len(snaps) != 4 {
		t.Fatalf("window count = %d, want 4", len(snaps))
	}
	// Pinned window stays in pinned slot 0, active, renamed to "Codex", with no previous bridge IDs.
	if snaps[0].NativeAcpBridgeID != nextIDs[0] ||
		snaps[0].NativeAcpProviderID != "builtin:codex" ||
		snaps[0].Name != "Codex" ||
		!snaps[0].Pinned ||
		!snaps[0].Active ||
		len(snaps[0].NativeAcpPreviousBridgeIDs) != 0 {
		t.Fatalf("unexpected handed-off pinned snapshot: %+v", snaps[0])
	}

	// Hand off custom-named unpinned window in slot 2 to Codex: custom name and slot stay.
	handled, err = client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-handoff-custom-name",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeB,
		ProviderID:      "builtin:codex",
		Provider:        "Codex",
		Command:         "codex-acp",
		Cwd:             home,
	})
	if !handled || err != nil {
		t.Fatalf("handoff custom-named window: handled=%v err=%v", handled, err)
	}
	snaps = server.snapshots()
	if snaps[2].NativeAcpBridgeID != nextIDs[1] ||
		snaps[2].NativeAcpProviderID != "builtin:codex" ||
		snaps[2].Name != "Auth refactor" ||
		snaps[2].Pinned ||
		snaps[2].Active ||
		len(snaps[2].NativeAcpPreviousBridgeIDs) != 0 {
		t.Fatalf("unexpected handed-off custom-named snapshot: %+v", snaps[2])
	}
}

func TestReplaceAcpBridgeWindowCrossProviderStartFailureKeepsOldWindowAlive(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
	})

	var stopCalls atomic.Int32
	stopNativeAcpBridgeForWindow = func(string) error {
		stopCalls.Add(1)
		return nil
	}
	startAcpBridgeForReplace = func(
		ctx context.Context,
		providerID string,
		providerLabel string,
		command string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		return nil, errors.New("codex failed to spawn")
	}

	server := newMuxServer("replace-cross-provider-fail")
	t.Cleanup(server.close)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	win, err := server.createWindow(createWindowOptions{
		name:                "Claude Code",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "builtin:claude-agent-acp",
	})
	if err != nil {
		t.Fatalf("create window: %v", err)
	}

	client := &controlClient{}
	handled, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-handoff-fail",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: bridgeID,
		ProviderID:      "builtin:codex",
		Provider:        "Codex",
		Command:         "codex-acp",
		Cwd:             home,
	})
	if !handled || err == nil {
		t.Fatalf("expected error on failed start, got handled=%v err=%v", handled, err)
	}
	if got := stopCalls.Load(); got != 0 {
		t.Fatalf("outgoing bridge must not be stopped when handoff target fails to start; stopCalls=%d", got)
	}
	snaps := server.snapshots()
	if len(snaps) != 1 || snaps[0].ID != win.id || snaps[0].NativeAcpBridgeID != bridgeID {
		t.Fatalf("original window must remain intact after failed handoff start: %+v", snaps)
	}
	server.mu.Lock()
	restarting := win.restarting
	closing := win.closing
	closed := server.closed
	server.mu.Unlock()
	if restarting || closing || closed {
		t.Fatalf("original window/server state corrupted: restarting=%v closing=%v closed=%v", restarting, closing, closed)
	}
}

func TestReplaceAcpBridgeWindowCrossProviderStopFailureStopsNewBridgeAndKeepsOldWindow(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	origStop := stopNativeAcpBridgeForWindow
	origStart := startAcpBridgeForReplace
	origArgs := nativeAcpWindowArguments
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = origStop
		startAcpBridgeForReplace = origStart
		nativeAcpWindowArguments = origArgs
	})

	const oldBridgeID = "0123456789abcdef0123456789abcdef"
	const newBridgeID = "fedcba9876543210fedcba9876543210"
	stopErr := errors.New("outgoing bridge busy")

	var (
		stopsMu sync.Mutex
		stops   []string
	)
	stopNativeAcpBridgeForWindow = func(id string) error {
		stopsMu.Lock()
		stops = append(stops, id)
		stopsMu.Unlock()
		if id == oldBridgeID {
			return stopErr
		}
		return nil
	}
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return []string{"/bin/sh", "-c", "sleep 60"}, nil
	}
	startAcpBridgeForReplace = func(
		ctx context.Context,
		providerID string,
		providerLabel string,
		command string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		return &acpBridge{id: newBridgeID, providerID: providerID}, nil
	}

	server := newMuxServer("replace-cross-provider-stop-fail")
	t.Cleanup(server.close)

	win, err := server.createWindow(createWindowOptions{
		name:                "Claude Code",
		cwd:                 home,
		command:             "sleep 60",
		nativeAcpBridgeID:   oldBridgeID,
		nativeAcpProviderID: "builtin:claude-agent-acp",
	})
	if err != nil {
		t.Fatalf("create window: %v", err)
	}

	client := &controlClient{}
	handled, err := client.replaceAcpBridgeWindow(context.Background(), server, controlMessage{
		ID:              "req-handoff-stop-fail",
		Type:            "start_acp_bridge",
		ReplaceBridgeID: oldBridgeID,
		ProviderID:      "builtin:codex",
		Provider:        "Codex",
		Command:         "codex-acp",
		Cwd:             home,
	})
	if !handled || !errors.Is(err, stopErr) {
		t.Fatalf("expected stop error to propagate, got handled=%v err=%v", handled, err)
	}
	stopsMu.Lock()
	gotStops := slices.Clone(stops)
	stopsMu.Unlock()
	if want := []string{oldBridgeID, newBridgeID}; !slices.Equal(gotStops, want) {
		t.Fatalf("stops = %v, want %v", gotStops, want)
	}
	snaps := server.snapshots()
	if len(snaps) != 1 || snaps[0].ID != win.id || snaps[0].NativeAcpBridgeID != oldBridgeID {
		t.Fatalf("original window must remain intact after stop failure: %+v", snaps)
	}
	server.mu.Lock()
	restarting := win.restarting
	closing := win.closing
	server.mu.Unlock()
	if restarting || closing {
		t.Fatalf("original window flags should reset after stop failure: restarting=%v closing=%v", restarting, closing)
	}
}
