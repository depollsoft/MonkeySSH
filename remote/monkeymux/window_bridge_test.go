package main

import (
	"context"
	"runtime"
	"slices"
	"strings"
	"testing"
)

func TestWindowPromoteDemoteCapabilityAdvertised(t *testing.T) {
	if !slices.Contains(capabilities, windowPromoteDemoteCapability) {
		t.Fatalf("capabilities missing %q: %v", windowPromoteDemoteCapability, capabilities)
	}
}

func TestNormalizeAgentToolForDemote(t *testing.T) {
	cases := map[string]string{
		"claude":       "claude",
		"CLAUDE":       "claude",
		"codex":        "codex",
		"copilot":      "copilot",
		"cursor":       "cursor-agent",
		"cursor-agent": "cursor-agent",
		"opencode":     "opencode",
		"pi":           "pi",
		"muse":         "muse",
		"unknown-tool": "",
		"":             "",
	}
	for input, want := range cases {
		if got := normalizeAgentToolForDemote(input); got != want {
			t.Errorf("normalizeAgentToolForDemote(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestDefaultResolveAnyAgentDemoteTarget(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)

	tool, sessionID := defaultResolveAnyAgentDemoteTarget(
		"claude~11111111-1111-4111-8111-111111111111",
		"",
		"",
	)
	if tool != "claude" || sessionID != "11111111-1111-4111-8111-111111111111" {
		t.Fatalf("got (%q, %q), want (claude, uuid)", tool, sessionID)
	}

	tool, sessionID = defaultResolveAnyAgentDemoteTarget(
		"cursor~22222222-2222-4222-8222-222222222222",
		"",
		"",
	)
	if tool != "cursor-agent" || sessionID != "22222222-2222-4222-8222-222222222222" {
		t.Fatalf("got (%q, %q), want (cursor-agent, uuid)", tool, sessionID)
	}

	tool, sessionID = defaultResolveAnyAgentDemoteTarget(
		"plain-uuid",
		"codex",
		"33333333-3333-4333-8333-333333333333",
	)
	if tool != "codex" || sessionID != "33333333-3333-4333-8333-333333333333" {
		t.Fatalf("got (%q, %q), want (codex, uuid)", tool, sessionID)
	}
}

func TestAttachClientClearOutputReplayForWindow(t *testing.T) {
	client := &attachClient{}
	client.markOutputReplay("@2", 42)
	if !client.suppressesReplayedOutput("@2", 10) {
		t.Fatalf("expected generation <= 42 to be suppressed before clear")
	}
	client.clearOutputReplayForWindow("@3")
	if !client.suppressesReplayedOutput("@2", 10) {
		t.Fatalf("clearing unrelated window @3 should not clear @2")
	}
	client.clearOutputReplayForWindow("@2")
	if client.suppressesReplayedOutput("@2", 1) {
		t.Fatalf("clearing @2 should allow generation 1 on replacement @2")
	}
}

func TestPromoteWindowToAcpRejectedOnWindows(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("windows-only host rejection check")
	}
	server := newMuxServer("promote-win-reject")
	t.Cleanup(server.close)

	_, _, _, _, err := server.promoteWindowToAcp(context.Background(), controlMessage{
		ID:         "req-win",
		Type:       "promote_window_to_acp",
		WindowID:   "@1",
		ProviderID: "builtin:claude-agent-acp",
		Provider:   "Claude Code",
		Command:    "claude-agent-acp",
		Cwd:        t.TempDir(),
	})
	if err == nil || !strings.Contains(strings.ToLower(err.Error()), "windows") {
		t.Fatalf("expected clear Windows unsupported error, got %v", err)
	}
}
