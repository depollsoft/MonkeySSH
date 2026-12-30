//go:build !windows

package main

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestOrchestratorMcpToolReportAndRemoveArtifact(t *testing.T) {
	srv, socket := startOrchestratorTestServer(t, "artifacts")
	if err := writeOrchestratorMcpPolicy(filepath.Dir(socket), true); err != nil {
		t.Fatal(err)
	}

	win, err := srv.createWindow(createWindowOptions{
		name:    "Shell",
		command: "exec sleep 30",
	})
	if err != nil {
		t.Fatalf("createWindow: %v", err)
	}
	srv.mu.Lock()
	winToken := win.envToken
	winID := win.id
	srv.mu.Unlock()

	client := newOrchestratorClient(socket, "artifacts", winID, winToken)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	reportRes := client.callTool(ctx, "report_artifact", json.RawMessage(`{
		"kind": "pull_request",
		"url": "https://github.com/depollsoft/MonkeySSH/pull/1447",
		"title": "Show linked PR pills in chats",
		"status": "open"
	}`))
	if reportRes.IsError {
		t.Fatalf("report_artifact failed: %s", reportRes.Text)
	}

	listRes := client.callTool(ctx, "list_windows", json.RawMessage(`{}`))
	if listRes.IsError {
		t.Fatalf("list_windows failed: %s", listRes.Text)
	}
	if !strings.Contains(listRes.Text, "https://github.com/depollsoft/MonkeySSH/pull/1447") ||
		!strings.Contains(listRes.Text, `"number": 1447`) {
		t.Fatalf("list_windows missing reported artifact: %s", listRes.Text)
	}

	removeRes := client.callTool(ctx, "remove_artifact", json.RawMessage(`{
		"url": "https://github.com/depollsoft/MonkeySSH/pull/1447"
	}`))
	if removeRes.IsError || !strings.Contains(removeRes.Text, `"removed": true`) {
		t.Fatalf("remove_artifact failed: %+v", removeRes)
	}
}
