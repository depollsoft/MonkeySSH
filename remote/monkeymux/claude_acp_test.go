package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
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

// npm puts only claude.cmd on PATH. A global install keeps the package in
// node_modules\ beside the shim, a project install in the node_modules\ that
// holds .bin\.
func TestWindowsClaudeExecutableFollowsNpmShim(t *testing.T) {
	root := t.TempDir()
	global := filepath.Join(root, "prefix")
	projectBin := filepath.Join(root, "project", "node_modules", ".bin")
	packageExe := func(modules string) string {
		return filepath.Join(modules, "@anthropic-ai", "claude-code", "bin", "claude.exe")
	}
	globalExe := packageExe(filepath.Join(global, "node_modules"))
	projectExe := packageExe(filepath.Join(root, "project", "node_modules"))
	for _, exe := range []string{globalExe, projectExe} {
		if err := os.MkdirAll(filepath.Dir(exe), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(exe, []byte("MZ"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	// A package directory where the binary should be is no CLI.
	broken := filepath.Join(root, "broken")
	if err := os.MkdirAll(packageExe(filepath.Join(broken, "node_modules")), 0o700); err != nil {
		t.Fatal(err)
	}
	native := filepath.Join(root, "native", "claude.exe")
	for _, tc := range []struct{ name, path, want string }{
		{"native", native, native},
		{"native any case", filepath.Join(root, "native", "CLAUDE.EXE"), filepath.Join(root, "native", "CLAUDE.EXE")},
		{"global shim", filepath.Join(global, "claude.cmd"), globalExe},
		{"shim any case", filepath.Join(global, "Claude.CMD"), globalExe},
		{"project shim", filepath.Join(projectBin, "claude.cmd"), projectExe},
		{"shim without package", filepath.Join(root, "empty", "claude.cmd"), ""},
		{"shim with directory", filepath.Join(broken, "claude.cmd"), ""},
		{"other batch file", filepath.Join(global, "claude.bat"), ""},
		{"powershell shim", filepath.Join(global, "claude.ps1"), ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := windowsClaudeExecutable(tc.path); got != tc.want {
				t.Fatalf("windowsClaudeExecutable(%q) = %q, want %q", tc.path, got, tc.want)
			}
		})
	}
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
