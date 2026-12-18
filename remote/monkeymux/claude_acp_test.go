package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeClaudeConfig(t *testing.T, dir, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, ".claude.json"), []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

func testClaudeLaunch(t *testing.T, provider string) claudeAcpLaunch {
	t.Helper()
	if nativeAgentToolForProvider(provider) != "claude" {
		return ""
	}
	dir := t.TempDir()
	t.Setenv("MONKEYMUX_CLAUDE_DIR", dir)
	t.Setenv("CLAUDE_CODE_EXECUTABLE", "override")
	claudeAcpProbe()
	return claudeAcpLaunch(dir)
}

func TestClaudeChromeNativeSetup(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	writeClaudeConfig(t, home, `{"claudeInChromeDefaultEnabled":true,"private":"never copied"}`)
	const chrome = `"_meta":{"claudeCode":{"options":{"extraArgs":{"chrome":null}}}}`
	for _, tc := range []struct{ method, params, want string }{
		{"session/new", `"mcpServers":[]`, `"mcpServers":[],` + chrome},
		{"session/load", `"sessionId":"s"`, `"sessionId":"s",` + chrome},
		{"session/resume", `"sessionId":"s","replayFrom":{"type":"start"}`, `"sessionId":"s","replayFrom":{"type":"start"},` + chrome},
		{"session/fork", `"sessionId":"s","_meta":{"x":42,"claudeCode":{"options":{"effort":"high","extraArgs":{"debug":"mcp"}}}}`,
			`"sessionId":"s","_meta":{"x":42,"claudeCode":{"options":{"effort":"high","extraArgs":{"debug":"mcp","chrome":null}}}}`},
	} {
		t.Run(tc.method, func(t *testing.T) {
			b, lines := newCancelTestBridge(t)
			b.providerID = "builtin:claude-agent-acp"
			b.claudeLaunch = testClaudeLaunch(t, b.providerID)
			frame := func(fields string) string {
				return fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":%q,"params":{"cwd":%s,%s}}`, tc.method, jsonQuote(home), fields)
			}
			raw := json.RawMessage(frame(tc.params))
			if err := b.forwardInput(raw, parseAcpEnvelope(raw)); err != nil {
				t.Fatal(err)
			}
			if got := nextProviderLine(t, lines); !handoffJSONEqual(t, got, frame(tc.want)) {
				t.Fatalf("provider got %s, want %s", got, frame(tc.want))
			}
		})
	}
}

func TestClaudeChromeLeavesOtherRequestsAlone(t *testing.T) {
	const enabled = `{"claudeInChromeDefaultEnabled":true}`
	const claude = "builtin:claude-agent-acp"
	for _, tc := range []struct{ name, provider, config, method, params string }{
		{"unset", claude, `{"cachedChromeExtensionInstalled":true}`, "session/new", `{}`},
		{"disabled", claude, `{"claudeInChromeDefaultEnabled":false}`, "session/new", `{}`},
		{"broken", claude, `{"claudeInChromeDefaultEnabled":true`, "session/new", `{}`},
		{"other provider", "builtin:codex-acp", enabled, "session/new", `{}`},
		{"custom", "custom:claude", enabled, "session/new", `{}`},
		{"prompt", claude, enabled, "session/prompt", `{"sessionId":"s","prompt":[]}`},
		{"opt out", claude, enabled, "session/load", `{"sessionId":"s","_meta":{"claudeCode":{"options":{"extraArgs":{"no-chrome":null}}}}}`},
		{"explicit", claude, enabled, "session/new", `{"_meta":{"claudeCode":{"options":{"extraArgs":{"chrome":null}}}}}`},
		{"unexpected shape", claude, enabled, "session/new", `{"_meta":{"claudeCode":{"options":[]}}}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			setTestHomeDir(t, home)
			t.Setenv("CLAUDE_CONFIG_DIR", "")
			writeClaudeConfig(t, home, tc.config)
			b, lines := newCancelTestBridge(t)
			b.providerID = tc.provider
			b.claudeLaunch = testClaudeLaunch(t, b.providerID)
			b.cwd = home
			raw := json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"method":%q,"params":%s}`, tc.method, tc.params))
			if err := b.forwardInput(raw, parseAcpEnvelope(raw)); err != nil {
				t.Fatal(err)
			}
			if got := nextProviderLine(t, lines); got != string(raw) {
				t.Fatalf("unexpected rewrite: %s", got)
			}
		})
	}
}

func TestClaudeChromeAnyAgent(t *testing.T) {
	setTestHomeDir(t, t.TempDir())
	dir := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", dir)
	writeClaudeConfig(t, dir, `{"claudeInChromeDefaultEnabled":true}`)
	claude := &anyTestAgent{id: "claude", setup: anyTestAlphaSetup}
	rig := newAnyTestRig(t, t.TempDir(), claude)
	rig.send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"claude","label":"Claude Code","providerId":"builtin:claude-agent-acp","command":"run"}]}}`, anyAgentMethodConfigure)
	launch := testClaudeLaunch(t, "builtin:claude-agent-acp")
	rig.router.launch = func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
		p := claude.launch()
		p.claudeLaunch = launch
		return p, nil
	}
	rig.newSession()
	claude.mu.Lock()
	defer claude.mu.Unlock()
	if len(claude.newSessionRaw) != 1 || !strings.Contains(claude.newSessionRaw[0], `"extraArgs":{"chrome":null}`) {
		t.Fatalf("Claude setup = %v", claude.newSessionRaw)
	}
}

func TestClaudeChromeConfigSelection(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	if claudeChromeDefaultEnabled() {
		t.Fatal("no config should mean no Chrome")
	}
	writeClaudeConfig(t, home, `{"claudeInChromeDefaultEnabled":true}`)
	legacy := filepath.Join(home, ".claude")
	if err := os.Mkdir(legacy, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(legacy, ".config.json"), []byte(`{"claudeInChromeDefaultEnabled":false}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if claudeChromeDefaultEnabled() {
		t.Fatal("ignored legacy config opt-out")
	}
	t.Setenv("CLAUDE_CONFIG_DIR", t.TempDir())
	if claudeChromeDefaultEnabled() {
		t.Fatal("another profile inherited the home config")
	}
}
