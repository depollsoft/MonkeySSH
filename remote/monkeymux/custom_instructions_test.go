package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

func writeCustomInstructionsFixture(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(path), err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func testHomeEnv(home string) []string {
	if runtime.GOOS == "windows" {
		return []string{"USERPROFILE=" + home, "HOME=" + home}
	}
	return []string{"HOME=" + home}
}

func TestResolveCustomInstructionsScopesAndOrder(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	repo := filepath.Join(tmp, "repo")
	sub := filepath.Join(repo, "packages", "app")
	if err := os.MkdirAll(filepath.Join(repo, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(sub, 0o755); err != nil {
		t.Fatal(err)
	}

	env := testHomeEnv(home)
	if bundle := resolveCustomInstructions(sub, env); bundle.HasInstructions() {
		t.Fatalf("expected empty bundle when no files exist, got %+v", bundle)
	}

	userFile := filepath.Join(home, ".agents", "monkeymux.md")
	repoFile := filepath.Join(repo, ".agents", "monkeymux.md")
	subFile := filepath.Join(sub, ".agents", "monkeymux.md")
	writeCustomInstructionsFixture(t, userFile, "Keep replies short.\r\n")
	writeCustomInstructionsFixture(t, repoFile, "Use JDK 17.\n")
	writeCustomInstructionsFixture(t, subFile, "Run package tests.\n")

	bundle := resolveCustomInstructions(sub, env)
	if !bundle.HasInstructions() {
		t.Fatal("expected non-empty bundle")
	}
	if len(bundle.Sources) != 3 {
		t.Fatalf("expected 3 sources, got %d: %+v", len(bundle.Sources), bundle.Sources)
	}
	if bundle.Sources[0].Scope != "user" || bundle.Sources[0].Content != "Keep replies short." {
		t.Fatalf("unexpected user source: %+v", bundle.Sources[0])
	}
	if bundle.Sources[1].Scope != "project" || bundle.Sources[1].DisplayPath != ".agents/monkeymux.md" {
		t.Fatalf("unexpected repo source: %+v", bundle.Sources[1])
	}
	if bundle.Sources[2].Scope != "project" || bundle.Sources[2].DisplayPath != "packages/app/.agents/monkeymux.md" {
		t.Fatalf("unexpected subdir source: %+v", bundle.Sources[2])
	}
	userIdx := strings.Index(bundle.Combined, "Keep replies short.")
	repoIdx := strings.Index(bundle.Combined, "Use JDK 17.")
	subIdx := strings.Index(bundle.Combined, "Run package tests.")
	if !(userIdx >= 0 && repoIdx > userIdx && subIdx > repoIdx) {
		t.Fatalf("unexpected combined ordering:\n%s", bundle.Combined)
	}

	// Disabled via env var.
	disabledEnv := append(slices.Clone(env), "MONKEYMUX_CUSTOM_INSTRUCTIONS=0")
	if got := resolveCustomInstructions(sub, disabledEnv); got.HasInstructions() {
		t.Fatalf("expected empty bundle when disabled, got %+v", got)
	}
}

func TestResolveCustomInstructionsWorktreeAndNonGitAndDeduplication(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	writeCustomInstructionsFixture(t, filepath.Join(home, ".agents", "monkeymux.md"), "User rule.\n")

	env := testHomeEnv(home)
	// When cwd == home, user instructions must not be duplicated as project instructions.
	homeBundle := resolveCustomInstructions(home, env)
	if len(homeBundle.Sources) != 1 {
		t.Fatalf("expected 1 deduplicated source when cwd==home, got %d: %+v", len(homeBundle.Sources), homeBundle.Sources)
	}

	// Non-git nested directory must only check cwd, not walk up into arbitrary parent dirs.
	outer := filepath.Join(tmp, "outer")
	inner := filepath.Join(outer, "inner")
	if err := os.MkdirAll(inner, 0o755); err != nil {
		t.Fatal(err)
	}
	writeCustomInstructionsFixture(t, filepath.Join(outer, ".agents", "monkeymux.md"), "Outer non-git rule.\n")
	nonGitBundle := resolveCustomInstructions(inner, env)
	if len(nonGitBundle.Sources) != 1 || nonGitBundle.Sources[0].Scope != "user" {
		t.Fatalf("expected non-git child to ignore parent folder, got %+v", nonGitBundle.Sources)
	}

	// Git worktree with `.git` file (not directory) stops at worktree root.
	wt := filepath.Join(outer, "wt")
	wtSub := filepath.Join(wt, "sub")
	if err := os.MkdirAll(wtSub, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(wt, ".git"), []byte("gitdir: /somewhere\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	writeCustomInstructionsFixture(t, filepath.Join(wt, ".agents", "monkeymux.md"), "Worktree rule.\n")
	wtBundle := resolveCustomInstructions(wtSub, env)
	if len(wtBundle.Sources) != 2 || wtBundle.Sources[1].Content != "Worktree rule." {
		t.Fatalf("expected user + worktree root sources, got %+v", wtBundle.Sources)
	}

	// Empty and binary files are ignored.
	emptyDir := filepath.Join(tmp, "empty")
	writeCustomInstructionsFixture(t, filepath.Join(emptyDir, ".agents", "monkeymux.md"), "   \n\t\n")
	if b := resolveCustomInstructions(emptyDir, []string{"HOME=" + filepath.Join(tmp, "missing-home")}); b.HasInstructions() {
		t.Fatalf("expected whitespace-only file to be ignored, got %+v", b)
	}
	binDir := filepath.Join(tmp, "bin")
	writeCustomInstructionsFixture(t, filepath.Join(binDir, ".agents", "monkeymux.md"), "abc\x00def")
	if b := resolveCustomInstructions(binDir, []string{"HOME=" + filepath.Join(tmp, "missing-home")}); b.HasInstructions() {
		t.Fatalf("expected binary file to be ignored, got %+v", b)
	}
}

func TestCustomInstructionsPromptBlockStripRoundTrip(t *testing.T) {
	instructions := "Line 1\n" + customInstructionsPromptFooter + "\nLine 2"
	block := formatCustomInstructionsPromptBlock(instructions)
	if remaining, stripped := stripCustomInstructionsPromptBlock(block); !stripped || remaining != "" {
		t.Fatalf("exact block strip = (%q, %v), want (\"\", true)", remaining, stripped)
	}
	combined := block + "\n\nFix the bug please."
	if remaining, stripped := stripCustomInstructionsPromptBlock(combined); !stripped || remaining != "Fix the bug please." {
		t.Fatalf("concatenated strip = (%q, %v), want (\"Fix the bug please.\", true)", remaining, stripped)
	}
	if remaining, stripped := stripCustomInstructionsPromptBlock("Just a user message"); stripped || remaining != "Just a user message" {
		t.Fatalf("unrelated text strip = (%q, %v), want unchanged", remaining, stripped)
	}
}

func TestPrepareAgentLaunchInjectsCustomInstructionsAllTools(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix prepareAgentLaunch test")
	}
	tmp := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", filepath.Join(tmp, "run"))
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	writeCustomInstructionsFixture(t, filepath.Join(home, ".agents", "monkeymux.md"), "User instruction.")
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), "Project instruction.")
	writeCustomInstructionsFixture(t, filepath.Join(home, ".codex", "config.toml"), "developer_instructions = \"Existing codex rule.\"\n\n[profiles.alt]\ndeveloper_instructions = \"Ignored section rule.\"\n")
	writeCustomInstructionsFixture(t, filepath.Join(home, ".config", "opencode", "opencode.jsonc"), "{\n  // comment\n  \"instructions\": [\"/global/existing.md\"],\n}\n")

	baseEnv := []string{
		"HOME=" + home,
		"XDG_RUNTIME_DIR=" + filepath.Join(tmp, "run"),
		"MONKEYMUX_ORCHESTRATOR_MCP=0",
	}

	// Claude Code: injects --append-system-prompt before --settings.
	claudeLaunch, err := prepareAgentLaunchInDir("claude", []string{"--resume", "11111111-1111-4111-8111-111111111111"}, baseEnv, "/usr/local/bin/monkeymux", project)
	if err != nil {
		t.Fatalf("claude prepare: %v", err)
	}
	appendIdx := slices.Index(claudeLaunch.args, "--append-system-prompt")
	settingsIdx := slices.Index(claudeLaunch.args, "--settings")
	if appendIdx < 0 || settingsIdx < 0 || appendIdx >= settingsIdx {
		t.Fatalf("unexpected claude args: %q", claudeLaunch.args)
	}
	if !strings.Contains(claudeLaunch.args[appendIdx+1], "User instruction.") ||
		!strings.Contains(claudeLaunch.args[appendIdx+1], "Project instruction.") {
		t.Fatalf("claude prompt missing instructions: %q", claudeLaunch.args[appendIdx+1])
	}
	// Claude non-interactive subcommand skips custom instructions.
	claudeAuth, err := prepareAgentLaunchInDir("claude", []string{"auth", "status"}, baseEnv, "/usr/local/bin/monkeymux", project)
	if err != nil {
		t.Fatalf("claude auth prepare: %v", err)
	}
	if slices.Contains(claudeAuth.args, "--append-system-prompt") {
		t.Fatalf("claude subcommand should not get --append-system-prompt: %q", claudeAuth.args)
	}

	// Codex: injects -c developer_instructions appending to existing config.toml value.
	codexLaunch, err := prepareAgentLaunchInDir("codex", []string{"resume", "abc"}, baseEnv, "/usr/local/bin/monkeymux", project)
	if err != nil {
		t.Fatalf("codex prepare: %v", err)
	}
	foundCodexInst := false
	for i := 0; i+1 < len(codexLaunch.args); i++ {
		if codexLaunch.args[i] == "-c" && strings.HasPrefix(codexLaunch.args[i+1], "developer_instructions=") {
			val := codexLaunch.args[i+1]
			if !strings.Contains(val, "Existing codex rule.") ||
				!strings.Contains(val, "User instruction.") ||
				!strings.Contains(val, "Project instruction.") ||
				strings.Contains(val, "Ignored section rule.") {
				t.Fatalf("unexpected codex developer_instructions: %q", val)
			}
			foundCodexInst = true
		}
	}
	if !foundCodexInst {
		t.Fatalf("codex args missing developer_instructions: %q", codexLaunch.args)
	}

	// Copilot: stages .claude/rules/monkeymux.md and appends to COPILOT_CUSTOM_INSTRUCTIONS_DIRS.
	copilotEnv := append(slices.Clone(baseEnv), "COPILOT_CUSTOM_INSTRUCTIONS_DIRS=/existing/dir")
	copilotLaunch, err := prepareAgentLaunchInDir("copilot", nil, copilotEnv, "/usr/local/bin/monkeymux", project)
	if err != nil {
		t.Fatalf("copilot prepare: %v", err)
	}
	dirsVal, ok := envLookupValue(copilotLaunch.env, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS")
	if !ok {
		t.Fatal("missing COPILOT_CUSTOM_INSTRUCTIONS_DIRS")
	}
	parts := strings.Split(dirsVal, ",")
	if len(parts) != 2 || parts[0] != "/existing/dir" {
		t.Fatalf("unexpected COPILOT_CUSTOM_INSTRUCTIONS_DIRS=%q", dirsVal)
	}
	stagedBytes, err := os.ReadFile(filepath.Join(parts[1], ".claude", "rules", "monkeymux.md"))
	if err != nil {
		t.Fatalf("read staged copilot rules: %v", err)
	}
	if !strings.Contains(string(stagedBytes), "Project instruction.") {
		t.Fatalf("unexpected staged copilot content: %q", string(stagedBytes))
	}

	// OpenCode: merges global and custom instructions into OPENCODE_CONFIG_CONTENT.
	opencodeLaunch, err := prepareAgentLaunchInDir("opencode", nil, baseEnv, "/usr/local/bin/monkeymux", project)
	if err != nil {
		t.Fatalf("opencode prepare: %v", err)
	}
	ocConfigRaw, ok := envLookupValue(opencodeLaunch.env, "OPENCODE_CONFIG_CONTENT")
	if !ok {
		t.Fatal("missing OPENCODE_CONFIG_CONTENT")
	}
	var ocConfig struct {
		Instructions []string `json:"instructions"`
	}
	if err := json.Unmarshal([]byte(ocConfigRaw), &ocConfig); err != nil {
		t.Fatalf("unmarshal OPENCODE_CONFIG_CONTENT: %v", err)
	}
	wantOc := []string{
		"/global/existing.md",
		filepath.Join(home, ".agents", "monkeymux.md"),
		filepath.Join(project, ".agents", "monkeymux.md"),
	}
	if !slices.Equal(ocConfig.Instructions, wantOc) {
		t.Fatalf("opencode instructions = %q, want %q", ocConfig.Instructions, wantOc)
	}

	// Cursor Agent: writes rules/monkeymux.mdc into plugin dir.
	cursorLaunch, err := prepareAgentLaunchInDir("cursor-agent", nil, baseEnv, "/usr/local/bin/monkeymux", project)
	if err != nil {
		t.Fatalf("cursor prepare: %v", err)
	}
	pluginIdx := slices.Index(cursorLaunch.args, "--plugin-dir")
	if pluginIdx < 0 || pluginIdx+1 >= len(cursorLaunch.args) {
		t.Fatalf("cursor args missing --plugin-dir: %q", cursorLaunch.args)
	}
	mdcBytes, err := os.ReadFile(filepath.Join(cursorLaunch.args[pluginIdx+1], "rules", "monkeymux.mdc"))
	if err != nil {
		t.Fatalf("read cursor rules/monkeymux.mdc: %v", err)
	}
	if !strings.Contains(string(mdcBytes), "alwaysApply: true") || !strings.Contains(string(mdcBytes), "Project instruction.") {
		t.Fatalf("unexpected cursor mdc content:\n%s", string(mdcBytes))
	}

	// Pi: writes hashed file and passes --append-system-prompt.
	piArgs, err := preparePiAgentArgs([]string{"--continue"}, baseEnv, project)
	if err != nil {
		t.Fatalf("pi prepare: %v", err)
	}
	piInstIdx := slices.Index(piArgs, "--append-system-prompt")
	if piInstIdx < 0 || piInstIdx+1 >= len(piArgs) {
		t.Fatalf("pi args missing --append-system-prompt: %q", piArgs)
	}
	piFileBytes, err := os.ReadFile(piArgs[piInstIdx+1])
	if err != nil {
		t.Fatalf("read pi instructions file: %v", err)
	}
	if !strings.Contains(string(piFileBytes), "User instruction.") || !strings.Contains(string(piFileBytes), "Project instruction.") {
		t.Fatalf("unexpected pi file content:\n%s", string(piFileBytes))
	}
}

func TestPrepareWindowsAgentLaunchInjectsCustomInstructions(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", filepath.Join(tmp, "run"))
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	writeCustomInstructionsFixture(t, filepath.Join(home, ".agents", "monkeymux.md"), "Win user rule.")
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), "Win project rule.")
	env := append(testHomeEnv(home), "XDG_RUNTIME_DIR="+filepath.Join(tmp, "run"), "MONKEYMUX_ORCHESTRATOR_MCP=0")

	for _, tool := range []string{"claude", "copilot", "codex", "opencode", "cursor-agent"} {
		args, nextEnv, changed := prepareWindowsAgentLaunch(tool, []string{"hello"}, env, `C:\monkeymux.exe`, project)
		if !changed {
			t.Fatalf("prepareWindowsAgentLaunch(%q) did not inject custom instructions", tool)
		}
		switch tool {
		case "claude":
			if !slices.Contains(args, "--append-system-prompt") {
				t.Fatalf("windows claude args missing --append-system-prompt: %q", args)
			}
		case "codex":
			joined := strings.Join(args, " ")
			if !strings.Contains(joined, "developer_instructions=") {
				t.Fatalf("windows codex args missing developer_instructions: %q", args)
			}
		case "copilot":
			if _, ok := envLookupValueForOS(nextEnv, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS", runtime.GOOS); !ok {
				t.Fatalf("windows copilot env missing COPILOT_CUSTOM_INSTRUCTIONS_DIRS")
			}
		case "opencode":
			if _, ok := envLookupValueForOS(nextEnv, "OPENCODE_CONFIG_CONTENT", runtime.GOOS); !ok {
				t.Fatalf("windows opencode env missing OPENCODE_CONFIG_CONTENT")
			}
		case "cursor-agent":
			if !slices.Contains(args, "--plugin-dir") {
				t.Fatalf("windows cursor-agent args missing --plugin-dir: %q", args)
			}
		}
	}
}

func TestAcpBridgeCustomInstructionsSystemPromptTier1(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	writeCustomInstructionsFixture(t, filepath.Join(home, ".agents", "monkeymux.md"), "User ACP rule.")
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), "Project ACP rule.")
	prevEnv := osEnvironSlice
	osEnvironSlice = func() []string { return testHomeEnv(home) }
	t.Cleanup(func() { osEnvironSlice = prevEnv })

	// ACP v1 provider advertising sessionCapabilities.systemPrompt.
	bridge := &acpBridge{
		cwd:              project,
		initializeResult: json.RawMessage(`{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"systemPrompt":{}}}}`),
	}
	req := json.RawMessage(`{"jsonrpc":"2.0","id":"req-1","method":"session/new","params":{"cwd":` + jsonQuote(project) + `,"mcpServers":[]}}`)
	rewritten := bridge.injectCustomInstructionsForSessionSetup(req, "session/new", `"req-1"`)
	var parsed struct {
		Params struct {
			SystemPrompt struct {
				Mode    string `json:"mode"`
				Content []struct {
					Type string `json:"type"`
					Text string `json:"text"`
				} `json:"content"`
			} `json:"systemPrompt"`
		} `json:"params"`
	}
	if err := json.Unmarshal(rewritten, &parsed); err != nil {
		t.Fatalf("unmarshal rewritten: %v", err)
	}
	if parsed.Params.SystemPrompt.Mode != "append" || len(parsed.Params.SystemPrompt.Content) != 1 {
		t.Fatalf("unexpected systemPrompt: %+v", parsed.Params.SystemPrompt)
	}
	text := parsed.Params.SystemPrompt.Content[0].Text
	if !strings.Contains(text, "User ACP rule.") || !strings.Contains(text, "Project ACP rule.") {
		t.Fatalf("missing instructions in systemPrompt: %q", text)
	}

	// Completing setup records the session so a second session/load does not mutate systemPrompt.
	bridge.mu.Lock()
	bridge.completeCustomInstructionsSetupLocked(`"req-1"`, "sess-1", "", true)
	bridge.mu.Unlock()

	loadReq := json.RawMessage(`{"jsonrpc":"2.0","id":"req-2","method":"session/load","params":{"sessionId":"sess-1","cwd":` + jsonQuote(project) + `,"mcpServers":[]}}`)
	loadRewritten := bridge.injectCustomInstructionsForSessionSetup(loadReq, "session/load", `"req-2"`)
	if string(loadRewritten) != string(loadReq) {
		t.Fatalf("second session/load on already-tracked session should not rewrite systemPrompt: %s", loadRewritten)
	}

	// ACP v2 provider advertising capabilities.session.systemPrompt.
	bridgeV2 := &acpBridge{
		cwd:              project,
		initializeResult: json.RawMessage(`{"protocolVersion":2,"info":{"name":"codex"},"capabilities":{"session":{"systemPrompt":{}}}}`),
	}
	rewrittenV2 := bridgeV2.injectCustomInstructionsForSessionSetup(req, "session/new", `"req-v2"`)
	if !strings.Contains(string(rewrittenV2), "Project ACP rule.") {
		t.Fatalf("v2 provider did not receive systemPrompt: %s", rewrittenV2)
	}
}

func TestAcpBridgeCustomInstructionsAntigravityMetaTier1(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), "Antigravity rule.")
	prevEnv := osEnvironSlice
	osEnvironSlice = func() []string { return testHomeEnv(home) }
	t.Cleanup(func() { osEnvironSlice = prevEnv })

	bridge := &acpBridge{
		cwd:              project,
		initializeResult: json.RawMessage(`{"protocolVersion":1,"agentCapabilities":{"_meta":{"antigravity":{"systemPrompt":{"append":true}}}}}`),
	}
	req := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":` + jsonQuote(project) + `,"_meta":{"existing":true}}}`)
	rewritten := bridge.injectCustomInstructionsForSessionSetup(req, "session/new", "1")
	var parsed struct {
		Params struct {
			Meta struct {
				Existing    bool `json:"existing"`
				Antigravity struct {
					SystemPrompt struct {
						Append string `json:"append"`
					} `json:"systemPrompt"`
				} `json:"antigravity"`
			} `json:"_meta"`
		} `json:"params"`
	}
	if err := json.Unmarshal(rewritten, &parsed); err != nil {
		t.Fatalf("unmarshal antigravity rewritten: %v", err)
	}
	if !parsed.Params.Meta.Existing || !strings.Contains(parsed.Params.Meta.Antigravity.SystemPrompt.Append, "Antigravity rule.") {
		t.Fatalf("unexpected antigravity _meta: %s", rewritten)
	}
}

func TestAcpBridgeCustomInstructionsPromptFallbackAndEchoFilter(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), "Fallback ACP rule.")
	prevEnv := osEnvironSlice
	osEnvironSlice = func() []string { return testHomeEnv(home) }
	t.Cleanup(func() { osEnvironSlice = prevEnv })

	// Provider without systemPrompt capability.
	bridge := &acpBridge{
		cwd:              project,
		initializeResult: json.RawMessage(`{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"list":{}}}}`),
	}
	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":` + jsonQuote(project) + `,"mcpServers":[]}}`)
	rewrittenNew := bridge.injectCustomInstructionsForSessionSetup(newReq, "session/new", "1")
	if string(rewrittenNew) != string(newReq) {
		t.Fatalf("Tier 3 provider must not mutate session/new: %s", rewrittenNew)
	}
	bridge.mu.Lock()
	bridge.completeCustomInstructionsSetupLocked("1", "sess-fb", "", true)
	bridge.mu.Unlock()

	// Slash command must not consume the one-shot prompt injection.
	slashReq := json.RawMessage(`{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"/help"}]}}`)
	slashOut := bridge.injectCustomInstructionsForPrompt(slashReq, parseAcpEnvelope(slashReq), "2")
	if string(slashOut) != string(slashReq) {
		t.Fatalf("slash command should not get custom instructions: %s", slashOut)
	}

	// First real user prompt gets the instructions block prepended.
	promptReq := json.RawMessage(`{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"Hello agent"}]}}`)
	promptOut := bridge.injectCustomInstructionsForPrompt(promptReq, parseAcpEnvelope(promptReq), "3")
	var parsedPrompt struct {
		Params struct {
			Prompt []struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"prompt"`
		} `json:"params"`
	}
	if err := json.Unmarshal(promptOut, &parsedPrompt); err != nil {
		t.Fatalf("unmarshal promptOut: %v", err)
	}
	if len(parsedPrompt.Params.Prompt) != 2 ||
		!strings.HasPrefix(parsedPrompt.Params.Prompt[0].Text, customInstructionsPromptHeader) ||
		!strings.Contains(parsedPrompt.Params.Prompt[0].Text, "Fallback ACP rule.") ||
		parsedPrompt.Params.Prompt[1].Text != "Hello agent" {
		t.Fatalf("unexpected injected prompt blocks: %+v", parsedPrompt.Params.Prompt)
	}

	// If prompt 3 fails, it re-arms for the next prompt.
	bridge.mu.Lock()
	bridge.completeCustomInstructionsPromptLocked("3", acpEnvelope{Error: json.RawMessage(`{"code":-32000,"message":"busy"}`)})
	bridge.mu.Unlock()
	retryReq := json.RawMessage(`{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"Hello again"}]}}`)
	retryOut := bridge.injectCustomInstructionsForPrompt(retryReq, parseAcpEnvelope(retryReq), "4")
	if !strings.Contains(string(retryOut), "Fallback ACP rule.") {
		t.Fatalf("expected re-armed prompt to include instructions: %s", retryOut)
	}

	// Once prompt 4 succeeds, prompt 5 must not inject again.
	bridge.mu.Lock()
	bridge.completeCustomInstructionsPromptLocked("4", acpEnvelope{Result: json.RawMessage(`{"stopReason":"end_turn"}`)})
	bridge.mu.Unlock()
	secondReq := json.RawMessage(`{"jsonrpc":"2.0","id":5,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"Follow up"}]}}`)
	secondOut := bridge.injectCustomInstructionsForPrompt(secondReq, parseAcpEnvelope(secondReq), "5")
	if string(secondOut) != string(secondReq) {
		t.Fatalf("subsequent prompt must not re-inject instructions: %s", secondOut)
	}

	// Provider echo/replay filtering drops standalone instruction chunks and strips concatenated prefixes.
	blockText := parsedPrompt.Params.Prompt[0].Text
	standaloneEcho, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": "sess-fb",
			"update": map[string]any{
				"sessionUpdate": "user_message_chunk",
				"content":       map[string]any{"type": "text", "text": blockText},
			},
		},
	})
	standaloneEnv, _ := parseAcpProviderOutput(standaloneEcho)
	if _, drop := filterCustomInstructionsProviderOutput(standaloneEnv, standaloneEcho); !drop {
		t.Fatalf("expected standalone custom instructions chunk to be dropped")
	}

	concatEcho, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": "sess-fb",
			"update": map[string]any{
				"sessionUpdate": "user_message_chunk",
				"content":       map[string]any{"type": "text", "text": blockText + "\n\nHello agent"},
			},
		},
	})
	concatEnv, _ := parseAcpProviderOutput(concatEcho)
	rewrittenEcho, drop := filterCustomInstructionsProviderOutput(concatEnv, concatEcho)
	if drop || rewrittenEcho == nil {
		t.Fatalf("expected concatenated chunk to be rewritten, got drop=%v rewritten=%s", drop, rewrittenEcho)
	}
	if strings.Contains(string(rewrittenEcho), customInstructionsPromptHeader) || !strings.Contains(string(rewrittenEcho), "Hello agent") {
		t.Fatalf("unexpected rewritten echo: %s", rewrittenEcho)
	}
}

func TestAcpBridgeCustomInstructionsEnvTier2AvoidsDoubleInject(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", filepath.Join(tmp, "run"))
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), "Env ACP rule.")
	env := append(testHomeEnv(home), "XDG_RUNTIME_DIR="+filepath.Join(tmp, "run"))

	nextEnv, ok := withAcpBridgeCustomInstructionsEnv("builtin:copilot-cli", project, env)
	if !ok {
		t.Fatal("expected copilot ACP env injection")
	}
	if _, found := envLookupValueForOS(nextEnv, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS", runtime.GOOS); !found {
		t.Fatal("missing COPILOT_CUSTOM_INSTRUCTIONS_DIRS on copilot ACP env")
	}

	ocEnv, ok := withAcpBridgeCustomInstructionsEnv("builtin:opencode", project, env)
	if !ok {
		t.Fatal("expected opencode ACP env injection")
	}
	if raw, found := envLookupValueForOS(ocEnv, "OPENCODE_CONFIG_CONTENT", runtime.GOOS); !found || !strings.Contains(raw, "monkeymux.md") {
		t.Fatalf("unexpected OPENCODE_CONFIG_CONTENT on opencode ACP env: %q", raw)
	}

	if _, ok := withAcpBridgeCustomInstructionsEnv(anyAgentProviderID, project, env); ok {
		t.Fatal("any-agent must not use bridge env injection")
	}

	bridge := &acpBridge{
		cwd:                project,
		customInstructions: &acpCustomInstructionsBridgeState{deliveredViaEnv: true},
	}
	req := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":` + jsonQuote(project) + `}}`)
	if got := bridge.injectCustomInstructionsForSessionSetup(req, "session/new", "1"); string(got) != string(req) {
		t.Fatalf("bridge with deliveredViaEnv must not rewrite session/new: %s", got)
	}
}

func TestAnyAgentCustomInstructionsDelivery(t *testing.T) {
	claude := &anyTestAgent{
		id:    "claude",
		caps:  `"sessionCapabilities":{"systemPrompt":{}}`,
		setup: `,"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"opus","options":[{"value":"opus","name":"Opus"}]}]`,
	}
	agy := &anyTestAgent{
		id:    "antigravity",
		caps:  `"_meta":{"antigravity":{"systemPrompt":{"append":true}}}`,
		setup: `,"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"pro","options":[{"value":"pro","name":"Pro"}]}]`,
	}
	pi := &anyTestAgent{
		id:    "pi",
		caps:  `"sessionCapabilities":{"list":{}}`,
		setup: `,"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"sonnet","options":[{"value":"sonnet","name":"Sonnet"}]}]`,
	}
	rig := newAnyTestRig(t, t.TempDir(), claude, agy, pi)

	// Router advertises sessionCapabilities.systemPrompt.
	initResp, _ := rig.request("initialize", `{"protocolVersion":1,"clientCapabilities":{}}`)
	if !acpInitializeSupportsSystemPrompt(initResp.Result) {
		t.Fatalf("any-agent initialize must advertise systemPrompt capability: %s", initResp.Result)
	}

	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[],"systemPrompt":{"mode":"append","content":[{"type":"text","text":"Follow MonkeyMux rules."}]}}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil || createdResult.SessionID == "" {
		t.Fatalf("unexpected session/new result: %s", created.Result)
	}
	sessionID := createdResult.SessionID

	// 1. Claude supports systemPrompt directly: receives systemPrompt on session/new and plain user prompt.
	_, _ = rig.request("session/prompt", `{"sessionId":`+jsonQuote(sessionID)+`,"prompt":[{"type":"text","text":"Hi Claude"}]}`)
	claude.mu.Lock()
	claudeNew := slices.Clone(claude.newSessionRaw)
	claude.mu.Unlock()
	if len(claudeNew) == 0 || !strings.Contains(claudeNew[0], "Follow MonkeyMux rules.") {
		t.Fatalf("claude backend did not receive systemPrompt in session/new: %q", claudeNew)
	}
	if got := claude.prompt(0); strings.Contains(got, customInstructionsPromptHeader) || got != "Hi Claude" {
		t.Fatalf("claude prompt should not carry fallback header: %q", got)
	}

	// 2. Switch to Antigravity: receives _meta.antigravity.systemPrompt.append and no top-level systemPrompt.
	_, _ = rig.request("session/set_config_option", `{"sessionId":`+jsonQuote(sessionID)+`,"configId":"any_agent_model","value":"antigravity/pro"}`)
	_, _ = rig.request("session/prompt", `{"sessionId":`+jsonQuote(sessionID)+`,"prompt":[{"type":"text","text":"Hi Agy"}]}`)
	agy.mu.Lock()
	agyNew := slices.Clone(agy.newSessionRaw)
	agy.mu.Unlock()
	if len(agyNew) == 0 ||
		!strings.Contains(agyNew[0], `"antigravity"`) ||
		!strings.Contains(agyNew[0], "Follow MonkeyMux rules.") ||
		strings.Contains(agyNew[0], `"mode":"append"`) {
		t.Fatalf("antigravity backend should receive _meta.antigravity.systemPrompt only: %q", agyNew)
	}

	// 3. Switch to Pi (no systemPrompt cap): session/new has no systemPrompt, first prompt prepends instructions, second does not.
	_, _ = rig.request("session/set_config_option", `{"sessionId":`+jsonQuote(sessionID)+`,"configId":"any_agent_model","value":"pi/sonnet"}`)
	_, _ = rig.request("session/prompt", `{"sessionId":`+jsonQuote(sessionID)+`,"prompt":[{"type":"text","text":"Hi Pi"}]}`)
	_, _ = rig.request("session/prompt", `{"sessionId":`+jsonQuote(sessionID)+`,"prompt":[{"type":"text","text":"Second Pi"}]}`)
	pi.mu.Lock()
	piNew := slices.Clone(pi.newSessionRaw)
	pi.mu.Unlock()
	if len(piNew) == 0 || strings.Contains(piNew[0], `"systemPrompt"`) {
		t.Fatalf("pi backend should not receive unsupported systemPrompt in session/new: %q", piNew)
	}
	if got := pi.prompt(0); !strings.Contains(got, customInstructionsPromptHeader) || !strings.Contains(got, "Follow MonkeyMux rules.") || !strings.Contains(got, "Hi Pi") {
		t.Fatalf("pi first prompt missing fallback custom instructions: %q", got)
	}
	if got := pi.prompt(1); strings.Contains(got, customInstructionsPromptHeader) || got != "Second Pi" {
		t.Fatalf("pi second prompt should not re-inject instructions: %q", got)
	}

	// Stored conversation history must not contain the injected instructions block.
	storedFrames, err := rig.router.store.updates(sessionID)
	if err != nil {
		t.Fatalf("read stored updates: %v", err)
	}
	for _, frame := range storedFrames {
		if strings.Contains(string(frame), customInstructionsPromptHeader) {
			t.Fatalf("stored any-agent transcript leaked custom instructions block: %s", frame)
		}
	}
}

func jsonQuote(value string) string {
	encoded, _ := json.Marshal(value)
	return string(encoded)
}
