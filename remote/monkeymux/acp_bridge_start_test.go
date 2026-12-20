package main

import (
	"context"
	"encoding/json"
	"net"
	"runtime"
	"testing"
	"time"
)

// Run a local provider that waits for input, with an isolated socket directory.
func setupAcpStartTest(t *testing.T) string {
	t.Helper()
	setTestHomeDir(t, t.TempDir())
	originalRename := beforeAcpBridgeLifetimeRename
	t.Cleanup(func() { beforeAcpBridgeLifetimeRename = originalRename })
	if runtime.GOOS == "windows" {
		// An absolute temp path can exceed the Unix socket path limit.
		t.Chdir(t.TempDir())
		t.Setenv("XDG_RUNTIME_DIR", ".")
		t.Setenv("ComSpec", "cmd.exe")
		t.Setenv("MONKEYMUX_SHELL", "cmd.exe")
		return "set /p line="
	}
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	t.Setenv("SHELL", "/bin/sh")
	return "cat"
}

// Simulate a cold host taking longer to publish the bridge's lifetime file
// than an ordinary socket request. The provider is already running.
func TestStartAcpBridgeAllowsSlowListenerSetup(t *testing.T) {
	command := setupAcpStartTest(t)
	originalTimeout := socketTimeout
	socketTimeout = 100 * time.Millisecond
	t.Cleanup(func() { socketTimeout = originalTimeout })
	beforeAcpBridgeLifetimeRename = func(string) { time.Sleep(socketTimeout + 50*time.Millisecond) }
	originalArgs := nativeAcpWindowArguments
	t.Cleanup(func() { nativeAcpWindowArguments = originalArgs })
	// The test binary cannot run "acp wait". Keep a shell in the window.
	nativeAcpWindowArguments = func(string) ([]string, error) { return nil, nil }

	server := newMuxServer("test")
	t.Cleanup(server.close)
	conn, peer := net.Pipe()
	t.Cleanup(func() { _ = conn.Close(); _ = peer.Close() })
	client := newControlClient(conn)
	t.Cleanup(client.close)
	client.startAcpBridgeAsync(server, controlMessage{
		ID:         "start",
		Type:       "start_acp_bridge",
		ProviderID: "builtin:codex-acp",
		Provider:   "Test Agent",
		Command:    command,
		Cwd:        ".",
	})
	if err := peer.SetReadDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}
	var response controlResponse
	if err := json.NewDecoder(peer).Decode(&response); err != nil {
		t.Fatal(err)
	}
	if response.Type != "acp_bridge_started" {
		t.Fatalf("start response = %q, error = %q", response.Type, response.Error)
	}
	var started acpWireMessage
	if err := json.Unmarshal([]byte(response.Data), &started); err != nil {
		t.Fatal(err)
	}
	if info, err := acpBridgeStatus(started.BridgeID); err != nil || info.State != "running" {
		t.Fatalf("bridge state = %q, error = %v", info.State, err)
	}
}

func TestStartAcpBridgeCancellationStopsProvider(t *testing.T) {
	command := setupAcpStartTest(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	beforeAcpBridgeLifetimeRename = func(string) { cancel() }
	var started *acpBridge
	bridge, err := startAcpBridgeInProcess(ctx, "test:agent", "Test Agent", command, ".",
		func(b *acpBridge) { started = b })
	if started == nil {
		t.Fatalf("provider failed before cancellation: %v", err)
	}
	defer started.stop()
	if bridge != nil || err == nil {
		t.Fatalf("canceled start returned bridge=%v, err=%v", bridge != nil, err)
	}
	select {
	case <-started.servedDone:
	case <-time.After(5 * time.Second):
		t.Fatal("canceled start left the listener running")
	}
	select {
	case <-started.providerDone:
	case <-time.After(5 * time.Second):
		t.Fatal("canceled start did not reap the provider")
	}
}
