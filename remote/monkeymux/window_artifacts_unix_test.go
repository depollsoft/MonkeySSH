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
	if !strings.Contains(reportRes.Text, `"pinned": true`) || !strings.Contains(reportRes.Text, `"order": 1`) {
		t.Fatalf("expected active PR report to default to pinned order 1: %s", reportRes.Text)
	}

	// Report a newer file and a background issue; PR should stick first, file second, issue last.
	fileRes := client.callTool(ctx, "report_artifact", json.RawMessage(`{
		"kind": "file",
		"path": "/tmp/report.md",
		"title": "Summary report"
	}`))
	if fileRes.IsError || !strings.Contains(fileRes.Text, `"order": 2`) {
		t.Fatalf("file report_artifact failed: %+v", fileRes)
	}

	issueRes := client.callTool(ctx, "report_artifact", json.RawMessage(`{
		"kind": "issue",
		"url": "https://github.com/depollsoft/MonkeySSH/issues/99",
		"title": "Context issue",
		"placement": "back"
	}`))
	if issueRes.IsError || !strings.Contains(issueRes.Text, `"order": 3`) {
		t.Fatalf("issue report_artifact failed: %+v", issueRes)
	}

	badPlacement := client.callTool(ctx, "report_artifact", json.RawMessage(`{
		"kind": "file",
		"path": "/tmp/report.md",
		"placement": "sideways"
	}`))
	if !badPlacement.IsError {
		t.Fatalf("expected invalid placement to fail: %+v", badPlacement)
	}

	listRes := client.callTool(ctx, "list_windows", json.RawMessage(`{}`))
	if listRes.IsError {
		t.Fatalf("list_windows failed: %s", listRes.Text)
	}
	prPos := strings.Index(listRes.Text, "https://github.com/depollsoft/MonkeySSH/pull/1447")
	filePos := strings.Index(listRes.Text, "/tmp/report.md")
	issuePos := strings.Index(listRes.Text, "https://github.com/depollsoft/MonkeySSH/issues/99")
	if prPos < 0 || filePos < 0 || issuePos < 0 || !(prPos < filePos && filePos < issuePos) ||
		!strings.Contains(listRes.Text, `"number": 1447`) {
		t.Fatalf("list_windows missing ordered artifacts: %s", listRes.Text)
	}

	removeRes := client.callTool(ctx, "remove_artifact", json.RawMessage(`{
		"url": "https://github.com/depollsoft/MonkeySSH/pull/1447"
	}`))
	if removeRes.IsError || !strings.Contains(removeRes.Text, `"removed": true`) {
		t.Fatalf("remove_artifact failed: %+v", removeRes)
	}
}
