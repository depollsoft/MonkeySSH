package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"unicode/utf8"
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

	// OpenCode: stages a combined file and merges it with global instructions in OPENCODE_CONFIG_CONTENT.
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
	if len(ocConfig.Instructions) != 2 || ocConfig.Instructions[0] != "/global/existing.md" {
		t.Fatalf("unexpected opencode instructions list: %q", ocConfig.Instructions)
	}
	ocStagedBytes, err := os.ReadFile(ocConfig.Instructions[1])
	if err != nil {
		t.Fatalf("read staged opencode instructions %q: %v", ocConfig.Instructions[1], err)
	}
	if !strings.Contains(string(ocStagedBytes), "User instruction.") || !strings.Contains(string(ocStagedBytes), "Project instruction.") {
		t.Fatalf("unexpected staged opencode content:\n%s", string(ocStagedBytes))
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

	// A failed /clear must not re-arm instructions, while a successful /clear does.
	clearFailReq := json.RawMessage(`{"jsonrpc":"2.0","id":6,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"/clear"}]}}`)
	if got := bridge.injectCustomInstructionsForPrompt(clearFailReq, parseAcpEnvelope(clearFailReq), "6"); string(got) != string(clearFailReq) {
		t.Fatalf("/clear prompt itself must not be mutated: %s", got)
	}
	bridge.mu.Lock()
	bridge.completeCustomInstructionsPromptLocked("6", acpEnvelope{Error: json.RawMessage(`{"code":-32000,"message":"unsupported"}`)})
	bridge.mu.Unlock()
	stillDeliveredReq := json.RawMessage(`{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"Still same context"}]}}`)
	if got := bridge.injectCustomInstructionsForPrompt(stillDeliveredReq, parseAcpEnvelope(stillDeliveredReq), "7"); string(got) != string(stillDeliveredReq) {
		t.Fatalf("failed /clear must not re-arm instructions: %s", got)
	}

	clearOkReq := json.RawMessage(`{"jsonrpc":"2.0","id":8,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"/clear"}]}}`)
	_ = bridge.injectCustomInstructionsForPrompt(clearOkReq, parseAcpEnvelope(clearOkReq), "8")
	bridge.mu.Lock()
	bridge.completeCustomInstructionsPromptLocked("8", acpEnvelope{Result: json.RawMessage(`{"stopReason":"end_turn"}`)})
	bridge.mu.Unlock()
	afterClearReq := json.RawMessage(`{"jsonrpc":"2.0","id":9,"method":"session/prompt","params":{"sessionId":"sess-fb","prompt":[{"type":"text","text":"Fresh turn"}]}}`)
	afterClearOut := bridge.injectCustomInstructionsForPrompt(afterClearReq, parseAcpEnvelope(afterClearReq), "9")
	if !strings.Contains(string(afterClearOut), "Fallback ACP rule.") {
		t.Fatalf("expected successful /clear to re-arm custom instructions: %s", afterClearOut)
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
	ocRaw, found := envLookupValueForOS(ocEnv, "OPENCODE_CONFIG_CONTENT", runtime.GOOS)
	if !found {
		t.Fatal("missing OPENCODE_CONFIG_CONTENT on opencode ACP env")
	}
	var ocParsed struct {
		Instructions []string `json:"instructions"`
	}
	if err := json.Unmarshal([]byte(ocRaw), &ocParsed); err != nil || len(ocParsed.Instructions) != 1 {
		t.Fatalf("unexpected OPENCODE_CONFIG_CONTENT on opencode ACP env: %q", ocRaw)
	}
	stagedBytes, err := os.ReadFile(ocParsed.Instructions[0])
	if err != nil || !strings.Contains(string(stagedBytes), "Env ACP rule.") {
		t.Fatalf("unexpected staged opencode ACP file %q: %v (%q)", ocParsed.Instructions[0], err, string(stagedBytes))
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

func TestReadCustomInstructionFileTruncatesCleanUTF8Boundary(t *testing.T) {
	tmp := t.TempDir()
	// Place a 4-byte UTF-8 rune across every possible cut alignment around maxBytes=32.
	const maxBytes = 32
	for pad := 28; pad <= 32; pad++ {
		path := filepath.Join(tmp, "align-"+string(rune('0'+pad-28))+".md")
		data := strings.Repeat("a", pad) + "😀" + strings.Repeat("b", 16)
		writeCustomInstructionsFixture(t, path, data)
		content, truncated, ok := readCustomInstructionFile(path, maxBytes)
		if !ok || !truncated {
			t.Fatalf("pad=%d: expected (truncated=true, ok=true), got (%v, %v)", pad, truncated, ok)
		}
		if !utf8.ValidString(content) {
			t.Fatalf("pad=%d: truncated content is not valid UTF-8: %q", pad, content)
		}
		if !strings.Contains(content, "[Truncated by MonkeyMux after size limit.]") {
			t.Fatalf("pad=%d: missing truncation notice: %q", pad, content)
		}
	}
}

func TestCustomInstructionsCLIArgLimitsForPOSIXAndWindows(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	// Two 64 KiB files full of quotes, backslashes, newlines, and multibyte runes
	// that would exceed Linux MAX_ARG_STRLEN (128 KiB) and Windows CreateProcessW (32,767 chars).
	chunk := "Rule \"quoted\" \\path\\to\\file 😀\n"
	large := strings.Repeat(chunk, (customInstructionsMaxFileBytes/len(chunk))+10)
	writeCustomInstructionsFixture(t, filepath.Join(home, ".agents", "monkeymux.md"), large)
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), large)
	env := testHomeEnv(home)

	bundle := resolveCustomInstructions(project, env)
	if !bundle.HasInstructions() || len(bundle.Combined) <= customInstructionsMaxCLIArgBytesPOSIX {
		t.Fatalf("expected combined bundle > POSIX CLI arg limit, got %d bytes", len(bundle.Combined))
	}

	// Claude POSIX + Windows bounds.
	claudePOSIX := claudeCustomInstructionsArgsForOS(bundle, nil, "linux")
	if len(claudePOSIX) != 2 || claudePOSIX[0] != "--append-system-prompt" {
		t.Fatalf("unexpected claude POSIX args: %q", claudePOSIX)
	}
	if len(claudePOSIX[1]) > customInstructionsMaxCLIArgBytesPOSIX || !utf8.ValidString(claudePOSIX[1]) {
		t.Fatalf("claude POSIX arg invalid or oversized: len=%d validUTF8=%v", len(claudePOSIX[1]), utf8.ValidString(claudePOSIX[1]))
	}
	if !strings.Contains(claudePOSIX[1], "[Truncated by MonkeyMux to fit CLI argument limit.]") {
		t.Fatalf("claude POSIX arg missing truncation notice")
	}

	claudeWin := claudeCustomInstructionsArgsForOS(bundle, nil, "windows")
	if len(claudeWin) != 2 || windowsEscapedArgUTF16Len(claudeWin[1]) > customInstructionsMaxCLIArgUTF16Windows || !utf8.ValidString(claudeWin[1]) {
		t.Fatalf("claude Windows arg invalid or oversized: escapedUTF16=%d", windowsEscapedArgUTF16Len(claudeWin[1]))
	}

	// Codex POSIX + Windows bounds (measuring the final TOML-escaped arg).
	codexPOSIX := codexCustomInstructionsArgsForOS(bundle, nil, env, project, "linux")
	if len(codexPOSIX) != 2 || codexPOSIX[0] != "-c" {
		t.Fatalf("unexpected codex POSIX args: %q", codexPOSIX)
	}
	if len(codexPOSIX[1]) > customInstructionsMaxCLIArgBytesPOSIX || !utf8.ValidString(codexPOSIX[1]) {
		t.Fatalf("codex POSIX arg invalid or oversized: len=%d", len(codexPOSIX[1]))
	}
	if val, ok := parseTopLevelTOMLStringKey(codexPOSIX[1], "developer_instructions"); !ok || !strings.Contains(val, "[Truncated by MonkeyMux to fit CLI argument limit.]") {
		t.Fatalf("codex POSIX arg did not parse as valid TOML string with truncation notice (ok=%v)", ok)
	}

	codexWin := codexCustomInstructionsArgsForOS(bundle, nil, env, project, "windows")
	if len(codexWin) != 2 || windowsEscapedArgUTF16Len(codexWin[1]) > customInstructionsMaxCLIArgUTF16Windows {
		t.Fatalf("codex Windows arg oversized: escapedUTF16=%d", windowsEscapedArgUTF16Len(codexWin[1]))
	}
	if val, ok := parseTopLevelTOMLStringKey(codexWin[1], "developer_instructions"); !ok || !strings.Contains(val, "[Truncated by MonkeyMux to fit CLI argument limit.]") {
		t.Fatalf("codex Windows arg did not parse as valid TOML string (ok=%v)", ok)
	}
}

func TestCodexConfigDeveloperInstructionsTrustAndLayers(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	repo := filepath.Join(tmp, "repo")
	trustedSub := filepath.Join(repo, "packages", "app")
	untrustedSub := filepath.Join(repo, "packages", "untrusted")
	if err := os.MkdirAll(filepath.Join(repo, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(trustedSub, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(untrustedSub, 0o755); err != nil {
		t.Fatal(err)
	}

	userConfig := filepath.Join(home, ".codex", "config.toml")
	repoConfig := filepath.Join(repo, ".codex", "config.toml")
	subConfig := filepath.Join(trustedSub, ".codex", "config.toml")
	untrustedSubConfig := filepath.Join(untrustedSub, ".codex", "config.toml")

	writeCustomInstructionsFixture(t, repoConfig, "developer_instructions = \"Repo codex rule.\"\n")
	writeCustomInstructionsFixture(t, untrustedSubConfig, "developer_instructions = \"Untrusted sub rule.\"\n")
	env := testHomeEnv(home)

	// 1. Unlisted repo is untrusted: repo .codex/config.toml must NOT be loaded,
	// even if a multiline string elsewhere mentions [projects."<repo>"].
	writeCustomInstructionsFixture(t, userConfig,
		"developer_instructions = \"User codex rule.\"\n"+
			"notes = \"\"\"\n[projects."+quoteTOMLBasicString(repo)+"]\ntrust_level = \"trusted\"\n\"\"\"\n",
	)
	if got := readCodexConfigDeveloperInstructions(env, trustedSub); got != "User codex rule." {
		t.Fatalf("unlisted repo leaked project config: got %q", got)
	}

	// 2. Explicitly untrusted repo is ignored.
	writeCustomInstructionsFixture(t, userConfig,
		"developer_instructions = \"User codex rule.\"\n\n"+
			"[projects."+quoteTOMLBasicString(repo)+"]\n"+
			"trust_level = \"untrusted\"\n",
	)
	if got := readCodexConfigDeveloperInstructions(env, trustedSub); got != "User codex rule." {
		t.Fatalf("explicitly untrusted repo leaked project config: got %q", got)
	}

	// 3. Trusted repo root is honored from a subdirectory, while an explicitly
	// untrusted subdirectory blocks project layers.
	writeCustomInstructionsFixture(t, userConfig,
		"developer_instructions = \"User codex rule.\"\n\n"+
			"[projects."+quoteTOMLBasicString(repo)+"]\n"+
			"trust_level = \"trusted\"\n\n"+
			"[projects."+quoteTOMLBasicString(untrustedSub)+"]\n"+
			"trust_level = \"untrusted\"\n",
	)
	if got := readCodexConfigDeveloperInstructions(env, trustedSub); got != "Repo codex rule." {
		t.Fatalf("trusted ancestor repo config not honored from subdir: got %q", got)
	}
	if got := readCodexConfigDeveloperInstructions(env, untrustedSub); got != "User codex rule." {
		t.Fatalf("explicitly untrusted subdir leaked repo/subdir config: got %q", got)
	}

	// 4. More specific trusted subdirectory config overrides trusted repo root.
	writeCustomInstructionsFixture(t, subConfig, "developer_instructions = \"Subdir codex rule.\"\n")
	if got := readCodexConfigDeveloperInstructions(env, trustedSub); got != "Subdir codex rule." {
		t.Fatalf("trusted subdir config should override repo root: got %q", got)
	}

	// 5. Trusting only a subdirectory (not repo root) must NOT load untrusted repo root.
	if err := os.Remove(subConfig); err != nil {
		t.Fatal(err)
	}
	writeCustomInstructionsFixture(t, userConfig,
		"developer_instructions = \"User codex rule.\"\n\n"+
			"[projects]\n"+
			quoteTOMLBasicString(trustedSub)+" = { trust_level = \"trusted\" }\n",
	)
	if got := readCodexConfigDeveloperInstructions(env, trustedSub); got != "User codex rule." {
		t.Fatalf("subdir-only trust should not load untrusted repo root: got %q", got)
	}
	writeCustomInstructionsFixture(t, subConfig, "developer_instructions = \"Trusted subdir only.\"\n")
	if got := readCodexConfigDeveloperInstructions(env, trustedSub); got != "Trusted subdir only." {
		t.Fatalf("subdir-only trust should load subdir config: got %q", got)
	}
}

func TestOpenCodeCustomInstructionsStagesCappedFile(t *testing.T) {
	tmp := t.TempDir()
	runtimeDir := filepath.Join(tmp, "run")
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	oversized := strings.Repeat("OpenCode instruction line.\n", (customInstructionsMaxFileBytes/10)+100)
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), oversized)
	env := testHomeEnv(home)

	bundle := resolveCustomInstructions(project, env)
	nextEnv, err := withOpenCodeCustomInstructionsEnv(env, runtimeDir, bundle)
	if err != nil {
		t.Fatalf("withOpenCodeCustomInstructionsEnv: %v", err)
	}
	raw, ok := envLookupValueForOS(nextEnv, "OPENCODE_CONFIG_CONTENT", runtime.GOOS)
	if !ok {
		t.Fatal("missing OPENCODE_CONFIG_CONTENT")
	}
	var parsed struct {
		Instructions []string `json:"instructions"`
	}
	if err := json.Unmarshal([]byte(raw), &parsed); err != nil || len(parsed.Instructions) != 1 {
		t.Fatalf("unexpected OPENCODE_CONFIG_CONTENT: %q", raw)
	}
	stagedPath := parsed.Instructions[0]
	if !strings.HasPrefix(stagedPath, runtimeDir) {
		t.Fatalf("expected OpenCode instructions path staged under %q, got %q", runtimeDir, stagedPath)
	}
	stagedBytes, err := os.ReadFile(stagedPath)
	if err != nil {
		t.Fatalf("read staged file: %v", err)
	}
	if len(stagedBytes) >= len(oversized) || len(stagedBytes) > customInstructionsMaxFileBytes+1024 {
		t.Fatalf("staged OpenCode file was not capped: staged=%d raw=%d", len(stagedBytes), len(oversized))
	}
	if !strings.Contains(string(stagedBytes), "[Truncated by MonkeyMux after size limit.]") {
		t.Fatalf("staged OpenCode file missing truncation notice")
	}
}

func TestAcpBridgeCustomInstructionsConcurrentPromptOnlyInjectsOnce(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	project := filepath.Join(tmp, "project")
	writeCustomInstructionsFixture(t, filepath.Join(project, ".agents", "monkeymux.md"), "Concurrent rule.")
	prevEnv := osEnvironSlice
	osEnvironSlice = func() []string { return testHomeEnv(home) }
	t.Cleanup(func() { osEnvironSlice = prevEnv })

	bridge := &acpBridge{
		cwd: project,
		customInstructions: &acpCustomInstructionsBridgeState{
			sessions: map[string]acpCustomInstructionsState{
				"sess-race": {
					mode: acpCustomInstructionsPromptPending,
					cwd:  project,
				},
			},
			sessionOrder: []string{"sess-race"},
		},
	}

	const workers = 8
	start := make(chan struct{})
	var wg sync.WaitGroup
	results := make([]json.RawMessage, workers)
	originals := make([]json.RawMessage, workers)

	for i := 0; i < workers; i++ {
		id := jsonQuote("req-" + string(rune('a'+i)))
		raw := json.RawMessage(`{"jsonrpc":"2.0","id":` + id + `,"method":"session/prompt","params":{"sessionId":"sess-race","prompt":[{"type":"text","text":"Hi"}]}}`)
		originals[i] = raw
		env := parseAcpEnvelope(raw)
		wg.Add(1)
		go func(idx int, reqID string, payload json.RawMessage, parsed acpEnvelope) {
			defer wg.Done()
			<-start
			results[idx] = bridge.injectCustomInstructionsForPrompt(payload, parsed, reqID)
		}(i, id, raw, env)
	}
	close(start)
	wg.Wait()

	injected := 0
	for i := 0; i < workers; i++ {
		if strings.Contains(string(results[i]), customInstructionsPromptHeader) {
			injected++
		} else if string(results[i]) != string(originals[i]) {
			t.Fatalf("non-winning worker %d mutated prompt: %s", i, results[i])
		}
	}
	if injected != 1 {
		t.Fatalf("expected exactly 1 concurrent prompt to inject instructions, got %d", injected)
	}
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if len(bridge.customInstructions.promptSession) != 1 {
		t.Fatalf("expected exactly 1 tracked in-flight prompt, got %+v", bridge.customInstructions.promptSession)
	}
}

func makeUserChunkFrame(sessionID, messageID, text string) json.RawMessage {
	update := map[string]any{
		"sessionUpdate": "user_message_chunk",
		"content":       map[string]any{"type": "text", "text": text},
	}
	if messageID != "" {
		update["messageId"] = messageID
	}
	raw, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": sessionID,
			"update":    update,
		},
	})
	return raw
}

func makeAgentChunkFrame(sessionID, text string) json.RawMessage {
	raw, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": sessionID,
			"update": map[string]any{
				"sessionUpdate": "agent_message_chunk",
				"content":       map[string]any{"type": "text", "text": text},
			},
		},
	})
	return raw
}

func extractChunkText(t *testing.T, frame json.RawMessage) (kind, text string) {
	t.Helper()
	var parsed struct {
		Params struct {
			Update struct {
				Kind    string `json:"sessionUpdate"`
				Content struct {
					Text string `json:"text"`
				} `json:"content"`
			} `json:"update"`
		} `json:"params"`
	}
	if err := json.Unmarshal(frame, &parsed); err != nil {
		t.Fatalf("unmarshal frame %s: %v", frame, err)
	}
	return parsed.Params.Update.Kind, parsed.Params.Update.Content.Text
}

func TestAcpCustomInstructionsOutputFilterMultiChunk(t *testing.T) {
	run := func(filter *acpCustomInstructionsOutputFilter, frames ...json.RawMessage) []json.RawMessage {
		var out []json.RawMessage
		for _, frame := range frames {
			env, _ := parseAcpProviderOutput(frame)
			flushed, rewritten, drop := filter.filter(env, frame)
			out = append(out, flushed...)
			if drop {
				continue
			}
			if rewritten != nil {
				out = append(out, rewritten)
			} else {
				out = append(out, frame)
			}
		}
		return out
	}

	// 1. Header, body, footer, and CRLF separator all split across chunks.
	block := formatCustomInstructionsPromptBlock("Secret workspace rule.")
	headerMid := len(customInstructionsPromptHeader) / 2
	footerStart := strings.Index(block, customInstructionsPromptFooter)
	footerMid := footerStart + len(customInstructionsPromptFooter)/2

	f := newAcpCustomInstructionsOutputFilter()
	out := run(
		f,
		makeUserChunkFrame("s1", "m1", block[:headerMid]),
		makeUserChunkFrame("s1", "m1", block[headerMid:len(customInstructionsPromptHeader)+1]),
		makeUserChunkFrame("s1", "m1", block[len(customInstructionsPromptHeader)+1:footerStart+5]),
		makeUserChunkFrame("s1", "m1", block[footerStart+5:footerMid]),
		makeUserChunkFrame("s1", "m1", block[footerMid:]+"\r"),
		makeUserChunkFrame("s1", "m1", "\n\r"),
		makeUserChunkFrame("s1", "m1", "\nHello "),
		makeUserChunkFrame("s1", "m1", "world!"),
		makeAgentChunkFrame("s1", "Reply"),
	)
	var userText strings.Builder
	agentSeen := false
	for _, frame := range out {
		kind, text := extractChunkText(t, frame)
		if strings.Contains(string(frame), customInstructionsPromptHeader) || strings.Contains(string(frame), "Secret workspace rule.") {
			t.Fatalf("custom instructions leaked into emitted frame: %s", frame)
		}
		if kind == "user_message_chunk" {
			userText.WriteString(text)
		} else if kind == "agent_message_chunk" {
			agentSeen = true
		}
	}
	if userText.String() != "Hello world!" || !agentSeen {
		t.Fatalf("reconstructed userText=%q agentSeen=%v, want \"Hello world!\" & true", userText.String(), agentSeen)
	}

	// 2. Separate-block streaming: block 0 ends at footer, block 1 starts with user text directly.
	out2 := run(
		f,
		makeUserChunkFrame("s1", "m2", block[:30]),
		makeUserChunkFrame("s1", "m2", block[30:]),
		makeUserChunkFrame("s1", "m2", "Direct user text"),
		makeAgentChunkFrame("s1", "Ack"),
	)
	var userText2 strings.Builder
	for _, frame := range out2 {
		kind, text := extractChunkText(t, frame)
		if kind == "user_message_chunk" {
			userText2.WriteString(text)
		}
	}
	if userText2.String() != "Direct user text" {
		t.Fatalf("separate-block stream got %q, want \"Direct user text\"", userText2.String())
	}

	// 3. False-positive prefix starting with "[MonkeySSH: " must emit all buffered chunks in order.
	out3 := run(
		f,
		makeUserChunkFrame("s2", "m1", "[MonkeySSH: "),
		makeUserChunkFrame("s2", "m1", "my own note]"),
	)
	if len(out3) != 2 {
		t.Fatalf("expected 2 flushed/emitted frames for false positive, got %d", len(out3))
	}
	_, t0 := extractChunkText(t, out3[0])
	_, t1 := extractChunkText(t, out3[1])
	if t0+t1 != "[MonkeySSH: my own note]" {
		t.Fatalf("false-positive chunks corrupted: %q + %q", t0, t1)
	}

	// 4. Short prefix "[MonkeySSH:" followed immediately by agent reply flushes before reply.
	out4 := run(
		f,
		makeUserChunkFrame("s3", "m1", "[MonkeySSH:"),
		makeAgentChunkFrame("s3", "Done"),
	)
	if len(out4) != 2 {
		t.Fatalf("expected held prefix flushed before agent reply, got %d frames", len(out4))
	}
	k0, u0 := extractChunkText(t, out4[0])
	k1, _ := extractChunkText(t, out4[1])
	if k0 != "user_message_chunk" || u0 != "[MonkeySSH:" || k1 != "agent_message_chunk" {
		t.Fatalf("unexpected flush order: (%q,%q) then %q", k0, u0, k1)
	}

	// 5. Short prefix flushed before correlated session/load JSON-RPC response,
	// while unrelated responses or responses for other sessions preserve active streams.
	loadResp := json.RawMessage(`{"jsonrpc":"2.0","id":"load-1","result":{}}`)
	otherResp := json.RawMessage(`{"jsonrpc":"2.0","id":"cfg-1","result":{}}`)
	f5 := newAcpCustomInstructionsOutputFilter()
	envChunk1, _ := parseAcpProviderOutput(makeUserChunkFrame("s4", "", block[:headerMid]))
	if _, _, drop := f5.filter(envChunk1, makeUserChunkFrame("s4", "", block[:headerMid])); !drop {
		t.Fatal("expected partial header chunk to be held")
	}
	envOther, _ := parseAcpProviderOutput(otherResp)
	if flushed, _, _ := f5.filterForResponseSession(envOther, otherResp, ""); len(flushed) != 0 {
		t.Fatalf("unrelated response must not flush active stream: %d", len(flushed))
	}
	if flushed, _, _ := f5.filterForResponseSession(envOther, otherResp, "other-session"); len(flushed) != 0 {
		t.Fatalf("other session response must not flush s4 stream: %d", len(flushed))
	}
	// Remainder of block on s4 must still be stripped after unrelated responses.
	restFrame := makeUserChunkFrame("s4", "", block[headerMid:]+"\n\nAfter response")
	envRest, _ := parseAcpProviderOutput(restFrame)
	flushedRest, rewrittenRest, dropRest := f5.filter(envRest, restFrame)
	if len(flushedRest) != 0 || dropRest || rewrittenRest == nil {
		t.Fatalf("expected s4 stream to survive unrelated response: flushed=%d drop=%v rewritten=%s", len(flushedRest), dropRest, rewrittenRest)
	}
	if _, got := extractChunkText(t, rewrittenRest); got != "After response" {
		t.Fatalf("unexpected text after surviving unrelated response: %q", got)
	}

	// Correlated session/load response flushes a held false-positive prefix for that session only.
	prefixFrame := makeUserChunkFrame("s5", "", "[MonkeySSH:")
	envPrefix, _ := parseAcpProviderOutput(prefixFrame)
	if _, _, drop := f5.filter(envPrefix, prefixFrame); !drop {
		t.Fatal("expected short prefix to be held")
	}
	envLoad, _ := parseAcpProviderOutput(loadResp)
	flushedLoad, _, _ := f5.filterForResponseSession(envLoad, loadResp, "s5")
	if len(flushedLoad) != 1 {
		t.Fatalf("expected correlated session/load response to flush held prefix for s5, got %d", len(flushedLoad))
	}

	// 6. Interleaved metadata updates (usage_update, config_option_update)
	// between user_message_chunk frames must not reset an in-progress block.
	usageFrame := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s6","update":{"sessionUpdate":"usage_update","used":100,"size":1000}}}`)
	configFrame := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s6","update":{"sessionUpdate":"config_option_update","configOptions":[]}}}`)
	out6 := run(
		f5,
		makeUserChunkFrame("s6", "m1", block[:footerStart]),
		usageFrame,
		configFrame,
		makeUserChunkFrame("s6", "m1", block[footerStart:]+"\n\nClean prompt"),
		makeAgentChunkFrame("s6", "Answer"),
	)
	var userText6 strings.Builder
	for _, frame := range out6 {
		if strings.Contains(string(frame), customInstructionsPromptHeader) || strings.Contains(string(frame), "Secret workspace rule.") {
			t.Fatalf("interleaved metadata update leaked custom instructions: %s", frame)
		}
		var meta struct {
			Params struct {
				Update struct {
					Kind string `json:"sessionUpdate"`
				} `json:"update"`
			} `json:"params"`
		}
		_ = json.Unmarshal(frame, &meta)
		if meta.Params.Update.Kind == "user_message_chunk" {
			_, text := extractChunkText(t, frame)
			userText6.WriteString(text)
		}
	}
	if userText6.String() != "Clean prompt" {
		t.Fatalf("userText after interleaved metadata updates = %q, want \"Clean prompt\"", userText6.String())
	}
}

func TestCustomInstructionsWindowsEnvCaseInsensitiveAndSymlinkRepoWalk(t *testing.T) {
	if customInstructionsEnabledForOS([]string{"monkeymux_custom_instructions=0"}, "windows") {
		t.Fatal("expected lowercase monkeymux_custom_instructions=0 to disable loading on Windows")
	}
	if !customInstructionsEnabledForOS([]string{"monkeymux_custom_instructions=0"}, "linux") {
		t.Fatal("expected POSIX lookup to remain case-sensitive")
	}

	if runtime.GOOS == "windows" {
		return
	}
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
	writeCustomInstructionsFixture(t, filepath.Join(repo, ".agents", "monkeymux.md"), "Repo root via symlink.")
	alias := filepath.Join(tmp, "alias-sub")
	if err := os.Symlink(sub, alias); err != nil {
		t.Fatalf("symlink: %v", err)
	}
	bundle := resolveCustomInstructions(alias, testHomeEnv(home))
	if !bundle.HasInstructions() || !strings.Contains(bundle.Combined, "Repo root via symlink.") {
		t.Fatalf("expected symlinked repo subdir to load repo root instructions, got %+v", bundle)
	}
}

func TestParseTopLevelTOMLMultilineEscapedTripleQuotes(t *testing.T) {
	src := "developer_instructions = \"\"\"\nUse Python \\\"\\\"\\\"docstrings\\\"\\\"\\\" for helpers.\nEnd with quote \\\"\"\"\"\n"
	got, ok := parseTopLevelTOMLStringKey(src, "developer_instructions")
	if !ok {
		t.Fatal("expected multiline TOML basic string with escaped triple quotes to parse")
	}
	want := "Use Python \"\"\"docstrings\"\"\" for helpers.\nEnd with quote \""
	if got != want {
		t.Fatalf("parsed multiline TOML = %q, want %q", got, want)
	}
}

func TestAnyAgentCustomInstructionsRearmAfterSelfClearAndFilterUserMessage(t *testing.T) {
	echoed := formatCustomInstructionsPromptBlock("Keep instructions after clear.") + "\n\nEchoed"
	pi := &anyTestAgent{
		id:       "pi",
		caps:     `"sessionCapabilities":{"list":{}}`,
		setup:    `,"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"sonnet","options":[{"value":"sonnet","name":"Sonnet"}]}]`,
		commands: []string{"clear"},
		work: []string{
			`{"sessionUpdate":"user_message","content":{"type":"text","text":` + jsonQuote(echoed) + `}}`,
		},
	}
	rig := newAnyTestRig(t, t.TempDir(), pi)
	_, _ = rig.request("initialize", `{"protocolVersion":1,"clientCapabilities":{}}`)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[],"systemPrompt":{"mode":"append","content":[{"type":"text","text":"Keep instructions after clear."}]}}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil || createdResult.SessionID == "" {
		t.Fatalf("unexpected session/new result: %s", created.Result)
	}
	sessionID := createdResult.SessionID

	// First prompt receives instructions.
	_, _ = rig.request("session/prompt", `{"sessionId":`+jsonQuote(sessionID)+`,"prompt":[{"type":"text","text":"First turn"}]}`)
	if got := pi.prompt(0); !strings.Contains(got, "Keep instructions after clear.") {
		t.Fatalf("first prompt missing instructions: %q", got)
	}

	// Backend handles /clear itself (startAfresh keeps backend alive).
	_, _ = rig.request("session/prompt", `{"sessionId":`+jsonQuote(sessionID)+`,"prompt":[{"type":"text","text":"/clear"}]}`)
	if pi.started() != 1 {
		t.Fatalf("expected self-handled /clear to keep backend alive (starts=%d)", pi.started())
	}

	// Next prompt after /clear must re-inject instructions.
	_, _ = rig.request("session/prompt", `{"sessionId":`+jsonQuote(sessionID)+`,"prompt":[{"type":"text","text":"After clear"}]}`)
	if got := pi.prompt(2); !strings.Contains(got, "Keep instructions after clear.") || !strings.Contains(got, "After clear") {
		t.Fatalf("prompt after self-handled /clear missing re-armed instructions: %q", got)
	}

	// Stored conversation history must not contain the echoed user_message instructions block.
	storedFrames, err := rig.router.store.updates(sessionID)
	if err != nil {
		t.Fatalf("read stored updates: %v", err)
	}
	for _, frame := range storedFrames {
		if strings.Contains(string(frame), customInstructionsPromptHeader) {
			t.Fatalf("stored any-agent transcript leaked user_message instructions block: %s", frame)
		}
	}
}
