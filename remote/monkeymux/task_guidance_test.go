package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// Inspect what the agent actually receives, including plugin and env files.
func terminalInstructions(t *testing.T, tool string, args, env []string) string {
	t.Helper()
	read := func(path string) string {
		content, err := os.ReadFile(path)
		if err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		return string(content)
	}
	switch tool {
	case "copilot":
		dirs, _ := envLookupValue(env, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS")
		if dirs != "" {
			return read(filepath.Join(dirs, ".claude", "rules", "monkeymux.md"))
		}
	case "cursor-agent":
		if i := slices.Index(args, "--plugin-dir"); i >= 0 {
			return read(filepath.Join(args[i+1], "rules", "monkeymux.mdc"))
		}
	case "opencode":
		raw, _ := envLookupValue(env, "OPENCODE_CONFIG_CONTENT")
		var config struct {
			Instructions []string `json:"instructions"`
		}
		if raw != "" && json.Unmarshal([]byte(raw), &config) != nil {
			t.Fatal("invalid config")
		}
		for _, path := range config.Instructions {
			if strings.Contains(path, "monkeymux-opencode-instructions-") {
				return read(path)
			}
		}
	default:
		return strings.Join(args, "\n")
	}
	return ""
}

func TestTaskGuidanceTerminal(t *testing.T) {
	root := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", root)
	exe := filepath.Join(root, "monkeymux")
	base := append(testHomeEnv(root),
		orchestratorWorkspaceEnvVar+"=test",
		orchestratorSocketEnvVar+"="+filepath.Join(root, "mux.sock"),
		orchestratorWindowTokenEnvVar+"=test-token",
	)
	for _, tool := range []string{"codex", "claude", "copilot", "opencode", "cursor-agent"} {
		for _, windows := range []bool{false, true} {
			name := tool
			if windows {
				name += "-windows"
			}
			t.Run(name, func(t *testing.T) {
				cwd := t.TempDir()
				check := func(env []string, want, project bool) {
					t.Helper()
					var args, output []string
					if windows {
						args, output, _ = prepareWindowsAgentLaunch(tool, nil, env, exe, cwd)
					} else {
						launch, err := prepareAgentLaunchInDir(tool, nil, env, exe, cwd)
						if err != nil {
							t.Fatal(err)
						}
						args, output = launch.args, launch.env
					}
					instructions := terminalInstructions(t, tool, args, output)
					if strings.Contains(instructions, "report_task_status") != want || strings.Contains(instructions, "Keep my rule.") != project {
						t.Fatalf("wanted status=%v project=%v, got %q", want, project, instructions)
					}
					if want {
						if strings.Count(instructions, "When your MonkeyMux workspace provides report_task_status") != 1 {
							t.Fatal("expected exactly one task status rule")
						}
						for _, term := range []string{"in_progress", "watching", "needs_input", "settled", "merged", "no_follow_up"} {
							if !strings.Contains(instructions, term) {
								t.Fatalf("missing %s", term)
							}
						}
					}
				}
				check(base, true, false)
				writeCustomInstructionsFixture(t, filepath.Join(cwd, ".agents", "monkeymux.md"), "Keep my rule.")
				check(base, true, true)
				check(append(slices.Clone(base), "MONKEYMUX_ORCHESTRATOR_MCP=0"), false, true)
				check(append(slices.Clone(base), "MONKEYMUX_CUSTOM_INSTRUCTIONS=0"), false, false)
				check(base[:len(base)-1], false, true)
				if tool == "opencode" {
					check(append(slices.Clone(base), `OPENCODE_CONFIG_CONTENT={"mcp":{"monkeymux":{"enabled":false}}}`), false, true)
					check(append(slices.Clone(base), `OPENCODE_CONFIG_CONTENT={"mcp":{"servers":{"monkeymux":{"enabled":false}}}}`), false, true)
				}
			})
		}
	}
}

func TestTaskGuidanceNative(t *testing.T) {
	for _, tc := range []struct {
		name                                           string
		system, viaEnv, disabled, other, child, revoke bool
	}{
		{name: "system", system: true},
		{name: "prompt"},
		{name: "env", viaEnv: true},
		{name: "disabled", disabled: true},
		{name: "other", system: true, other: true},
		{name: "child", child: true},
		{name: "revoked before first prompt", revoke: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			t.Setenv("XDG_RUNTIME_DIR", root)
			setTestHomeDir(t, root)
			t.Setenv(orchestratorMcpEnableEnvVar, "1")
			t.Setenv(customInstructionsEnableEnvVar, "1")
			b, lines := newCancelTestBridge(t)
			b.cwd = root
			b.setOrchestratorContext("test", filepath.Join(root, "mux.sock"), "@1")
			b.setOrchestratorMcpEnabled(!tc.disabled)
			b.setDisableChildOrchestratorMcp(tc.child)
			if tc.viaEnv {
				writeCustomInstructionsFixture(t, filepath.Join(root, ".agents", "monkeymux.md"), "Delivered via environment.")
				b.customInstructions = &acpCustomInstructionsBridgeState{deliveredViaEnv: true}
			}
			if tc.system {
				b.initializeResult = json.RawMessage(`{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"systemPrompt":true}}}`)
			}
			send := func(frame string) string {
				t.Helper()
				if err := b.forwardInput(json.RawMessage(frame), parseAcpEnvelope(json.RawMessage(frame))); err != nil {
					t.Fatal(err)
				}
				return nextProviderLine(t, lines)
			}
			servers := "[]"
			if tc.other {
				servers = `[{"name":"monkeymux","command":"other","args":[],"env":[]}]`
			}
			start := send(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"mcpServers":` + servers + `}}`)
			publishTestProviderFrame(t, b, `{"jsonrpc":"2.0","id":1,"result":{"sessionId":"chat"}}`)
			if tc.revoke {
				b.setOrchestratorMcpEnabled(false)
			}
			prompt := send(`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"chat","prompt":[{"type":"text","text":"first"}]}}`)
			publishTestProviderFrame(t, b, `{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}`)
			second := send(`{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"chat","prompt":[{"type":"text","text":"second"}]}}`)
			want := !tc.disabled && !tc.child && !tc.other && !tc.revoke
			if want && (!strings.Contains(start, `"name":"XDG_RUNTIME_DIR"`) || !strings.Contains(start, jsonQuote(root))) {
				t.Fatal("MCP child would lose the native bridge runtime directory")
			}
			if tc.viaEnv && strings.Contains(start+prompt, "Delivered via environment.") {
				t.Fatal("repeated instructions that arrived via the provider environment")
			}
			if strings.Contains(start, "report_task_status") != (want && tc.system) ||
				strings.Contains(prompt, "report_task_status") != (want && !tc.system) ||
				strings.Contains(second, "report_task_status") {
				t.Fatalf("unexpected delivery: setup %s, first %s, second %s", start, prompt, second)
			}
		})
	}
}
