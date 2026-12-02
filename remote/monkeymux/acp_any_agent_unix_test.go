//go:build !windows

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestAnyAgentProviderHelper stands in for the router as a bridge's provider
// process and records what the bridge sends it.
func TestAnyAgentProviderHelper(t *testing.T) {
	path := os.Getenv("MONKEYMUX_TEST_ANY_PROVIDER")
	if path == "" {
		t.Skip("helper process")
	}
	seen, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		os.Exit(1)
	}
	_, _ = seen.WriteString("started\n")
	reader := bufio.NewReader(os.Stdin)
	for {
		line, err := reader.ReadBytes('\n')
		_, _ = seen.Write(line)
		if err != nil {
			os.Exit(0)
		}
	}
}

// The bridge of an any-agent chat runs MonkeyMux itself as its provider,
// whatever command the client sent, and passes on the client's list of
// agents, which that provider starts.
func TestAnyAgentBridgeRunsTheRouterAndTellsItTheAgents(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	t.Setenv("SHELL", "/bin/sh")
	seen := filepath.Join(t.TempDir(), "seen")
	t.Setenv("MONKEYMUX_TEST_ANY_PROVIDER", seen)
	original := anyAgentProviderCommand
	anyAgentProviderCommand = func() (*exec.Cmd, error) {
		cmd := exec.Command(os.Args[0], "-test.run=^TestAnyAgentProviderHelper$")
		setCommandProcessGroup(cmd)
		return cmd, nil
	}
	t.Cleanup(func() { anyAgentProviderCommand = original })

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	bridge, err := startAcpBridgeInProcess(ctx, anyAgentProviderID, "Any agent", "exit 7", t.TempDir(), offerAgentHandoff)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(bridge.stop)
	configure := `{"jsonrpc":"2.0","method":"monkeyssh/handoff/configure","params":{"enabled":true,` +
		`"initialize":{"protocolVersion":1},"agents":[` +
		`{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex-acp"}]}}`
	if !bridge.handleHandoffClientMessage(nil, json.RawMessage(configure)) {
		t.Fatal("the bridge did not take the configuration")
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		data, _ := os.ReadFile(seen)
		got := string(data)
		if strings.Contains(got, `"method":"`+anyAgentMethodConfigure+`"`) {
			if !strings.HasPrefix(got, "started\n") || !strings.Contains(got, `"command":"codex-acp"`) {
				t.Fatalf("the provider saw:\n%s", got)
			}
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the provider was not told the agents; it saw:\n%s", got)
		}
		time.Sleep(20 * time.Millisecond)
	}
}
