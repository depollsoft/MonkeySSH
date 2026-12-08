//go:build !windows

package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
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
	if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
		t.Fatalf("write fake claude: %v", err)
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
