package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	customInstructionsDirName               = ".agents"
	customInstructionsFileName              = "monkeymux.md"
	customInstructionsEnableEnvVar          = "MONKEYMUX_CUSTOM_INSTRUCTIONS"
	customInstructionsMaxFileBytes          = 64 * 1024
	customInstructionsMaxTotalBytes         = 128 * 1024
	customInstructionsMaxCLIArgBytesPOSIX   = 96 * 1024
	customInstructionsMaxCLIArgUTF16Windows = 16 * 1024
	customInstructionsCLITruncationNotice   = "\n\n[Truncated by MonkeyMux to fit CLI argument limit.]"

	customInstructionsPromptHeader = "[MonkeySSH: MonkeyMux custom instructions for this workspace, not typed by the user.]"
	customInstructionsPromptFooter = "[End MonkeyMux Custom Instructions]"

	orchestratorWorktreeSystemPrompt = "When you create, enter, switch, or leave a git worktree outside this window's starting directory, call the `monkeymux` MCP `set_worktree` tool with the worktree path (or `action: \"remove\"` / `clear: true` when leaving) so MonkeySSH shows working-tree diffs from the right location."
)

type customInstructionSource struct {
	Scope       string
	Path        string
	DisplayPath string
	Content     string
}

type customInstructionsBundle struct {
	Sources  []customInstructionSource
	Combined string
	// Builtin holds MonkeyMux's built-in instruction suffix (such as
	// set_worktree guidance) so CLI argument bounding reserves space for it
	// rather than truncating it away behind long user instructions.
	Builtin string
}

func (b customInstructionsBundle) HasInstructions() bool {
	return strings.TrimSpace(b.Combined) != ""
}

// Many agents see the tool schema but never act on MCP initialize instructions.
// Deliver this rule through their own instruction channel alongside any files.
const taskStatusGuidance = "When your MonkeyMux workspace provides report_task_status, call it at the start of each assignment and whenever the task changes phase. " +
	"Use in_progress before doing work, watching while waiting for a check or review, and needs_input immediately before asking the user to decide. " +
	"If you verified that the whole assignment is complete and all changes actually merged, with no monitoring or action left for you or the user, " +
	"make your final tool call report_task_status with status settled, complete true, merged true and no_follow_up true. " +
	"An open PR, a queued merge, or an idle turn does not qualify. Only report your own work. " +
	"If the tool is missing, unavailable or denied, continue the task normally."

func (b customInstructionsBundle) withTaskStatus(env []string) customInstructionsBundle {
	if !customInstructionsEnabled(env) || strings.Contains(b.Combined, taskStatusGuidance) {
		return b
	}
	return b.withBuiltinInstruction("# MonkeyMux task status\n\n" + taskStatusGuidance)
}

// Many agents see an MCP tool schema without acting on initialize instructions.
// Deliver this rule through their native instruction channel alongside any
// custom instruction files when MonkeyMux MCP is enabled.
const linkedArtifactOrderingGuidance = "Order artifacts thoughtfully with `pinned` and `placement` (`\"front\"`, `\"back\"`, or `\"keep\"`), because MonkeySSH shows the first few as quick-jump pills. " +
	"Generally put newer artifacts first while keeping the pull request you are actively working on pinned first (`pinned: true`, the default for new open or draft PRs). " +
	"Use good judgment: pass `pinned: false` for secondary or reference PRs, unpin an older PR when focus shifts, use `placement: \"back\"` for background context, and pin or promote a file or issue when that is what the user needs to open first. " +
	"Merging or closing an artifact unpins it automatically."

const linkedArtifactGuidance = "When your MonkeyMux workspace provides `report_artifact`, call it immediately after creating a pull request or issue with its canonical HTTPS URL, title, repository, number, and current status (`draft` or `open`). " +
	"Call `report_artifact` again with the same URL when you observe a status change (`draft`, `open`, `merged`, or `closed`). " +
	"Also report durable local files you create specifically for the user to inspect (such as specs, plans, reports, or generated images) with `kind: \"file\"` and `path`, not routine source edits. " +
	linkedArtifactOrderingGuidance + " " +
	"Do not report incidental links, repeat unchanged reports, or poll solely to refresh artifacts. Call `remove_artifact` if you reported an artifact in error."

func (b customInstructionsBundle) withLinkedArtifacts(env []string) customInstructionsBundle {
	if !customInstructionsEnabled(env) || strings.Contains(b.Combined, linkedArtifactGuidance) {
		return b
	}
	return b.withBuiltinInstruction("# MonkeyMux linked artifacts\n\n" + linkedArtifactGuidance)
}

// Only a terminal launched with a MonkeyMux window token can report artifacts
// for its own window.
func (b customInstructionsBundle) withTerminalLinkedArtifacts(env []string) customInstructionsBundle {
	token, _ := envLookupValue(env, orchestratorWindowTokenEnvVar)
	if strings.TrimSpace(token) == "" {
		return b
	}
	return b.withLinkedArtifacts(env)
}

// Only a terminal launched with a MonkeyMux window token can report task status
// for its own window.
func (b customInstructionsBundle) withTerminalTaskStatus(env []string) customInstructionsBundle {
	token, _ := envLookupValue(env, orchestratorWindowTokenEnvVar)
	if strings.TrimSpace(token) == "" {
		return b
	}
	return b.withTaskStatus(env)
}

func (b customInstructionsBundle) userBody() string {
	parts := make([]string, 0, len(b.Sources))
	for _, s := range b.Sources {
		if s.Scope == "builtin" {
			continue
		}
		if trimmed := strings.TrimSpace(s.Content); trimmed != "" {
			parts = append(parts, trimmed)
		}
	}
	if len(parts) == 0 && b.Builtin == "" {
		return strings.TrimSpace(b.Combined)
	}
	return strings.Join(parts, "\n\n")
}

func (b customInstructionsBundle) withBuiltinInstruction(text string) customInstructionsBundle {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return b
	}
	source := customInstructionSource{
		Scope:       "builtin",
		DisplayPath: "monkeymux",
		Content:     trimmed,
	}
	sources := append(slices.Clone(b.Sources), source)
	combined := trimmed
	if strings.TrimSpace(b.Combined) != "" {
		combined = strings.TrimSpace(b.Combined) + "\n\n" + trimmed
	}
	builtin := trimmed
	if strings.TrimSpace(b.Builtin) != "" {
		builtin = strings.TrimSpace(b.Builtin) + "\n\n" + trimmed
	}
	return customInstructionsBundle{
		Sources:  sources,
		Combined: combined,
		Builtin:  builtin,
	}
}

// customInstructionsEnabled reports whether automatic loading of
// `.agents/monkeymux.md` is enabled. Setting MONKEYMUX_CUSTOM_INSTRUCTIONS=0
// (or false/off/no) disables loading for a run.
func customInstructionsEnabled(env []string) bool {
	return customInstructionsEnabledForOS(env, runtime.GOOS)
}

func customInstructionsEnabledForOS(env []string, goos string) bool {
	value, ok := envLookupValueForOS(env, customInstructionsEnableEnvVar, goos)
	if !ok {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "0", "false", "off", "no":
		return false
	default:
		return true
	}
}

func resolveCustomInstructionsHomeDir(env []string) string {
	if runtime.GOOS == "windows" {
		if value, ok := envLookupValueCaseInsensitive(env, "USERPROFILE"); ok && strings.TrimSpace(value) != "" {
			return filepath.Clean(strings.TrimSpace(value))
		}
		if value, ok := envLookupValueCaseInsensitive(env, "HOME"); ok && strings.TrimSpace(value) != "" {
			return filepath.Clean(strings.TrimSpace(value))
		}
	} else {
		if value, ok := envLookupValue(env, "HOME"); ok && strings.TrimSpace(value) != "" {
			return filepath.Clean(strings.TrimSpace(value))
		}
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	return filepath.Clean(home)
}

func envLookupValueCaseInsensitive(env []string, key string) (string, bool) {
	for i := len(env) - 1; i >= 0; i-- {
		entryKey, entryVal, ok := strings.Cut(env[i], "=")
		if ok && strings.EqualFold(entryKey, key) {
			return entryVal, true
		}
	}
	return "", false
}

// customInstructionProjectDirs returns the directories to check for project
// instructions in order from broadest to most specific. When cwd lies inside a
// Git repository or worktree (detected by a `.git` file or directory), it
// walks from the repository root down to cwd; otherwise it checks only cwd.
func customInstructionProjectDirs(cwd string) []string {
	trimmed := strings.TrimSpace(cwd)
	if trimmed == "" {
		return nil
	}
	abs, err := filepath.Abs(trimmed)
	if err != nil {
		abs = filepath.Clean(trimmed)
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		abs = filepath.Clean(resolved)
	}
	var chain []string
	current := abs
	gitRootIdx := -1
	for {
		chain = append(chain, current)
		if _, err := os.Stat(filepath.Join(current, ".git")); err == nil {
			gitRootIdx = len(chain) - 1
			break
		}
		parent := filepath.Dir(current)
		if parent == current {
			break
		}
		current = parent
	}
	if gitRootIdx < 0 {
		return []string{abs}
	}
	dirs := make([]string, 0, gitRootIdx+1)
	for i := gitRootIdx; i >= 0; i-- {
		dirs = append(dirs, chain[i])
	}
	return dirs
}

func readCustomInstructionFile(path string, maxBytes int) (content string, truncated bool, ok bool) {
	if maxBytes <= 0 {
		return "", false, false
	}
	file, err := os.Open(path)
	if err != nil {
		return "", false, false
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return "", false, false
	}
	raw, err := io.ReadAll(io.LimitReader(file, int64(maxBytes)+1))
	if err != nil || len(raw) == 0 {
		return "", false, false
	}
	if bytes.IndexByte(raw, 0) >= 0 {
		return "", false, false
	}
	text := string(raw)
	if len(raw) > maxBytes {
		text = trimUTF8Prefix(text, maxBytes)
		truncated = true
	}
	text = strings.TrimPrefix(text, "\uFEFF")
	text = strings.ReplaceAll(text, "\r\n", "\n")
	text = strings.ReplaceAll(text, "\r", "\n")
	text = strings.TrimSpace(text)
	if text == "" {
		return "", false, false
	}
	if truncated {
		text += "\n\n[Truncated by MonkeyMux after size limit.]"
	}
	return text, truncated, true
}

func resolveCustomInstructions(cwd string, env []string) customInstructionsBundle {
	if !customInstructionsEnabled(env) {
		return customInstructionsBundle{}
	}
	var seenInfos []os.FileInfo
	seenPaths := map[string]struct{}{}
	isDuplicate := func(path string, info os.FileInfo) bool {
		if info != nil {
			for _, existing := range seenInfos {
				if os.SameFile(existing, info) {
					return true
				}
			}
		}
		canonical := filepath.Clean(path)
		if resolved, err := filepath.EvalSymlinks(canonical); err == nil {
			canonical = resolved
		}
		if runtime.GOOS == "windows" {
			canonical = strings.ToLower(canonical)
		}
		if _, exists := seenPaths[canonical]; exists {
			return true
		}
		seenPaths[canonical] = struct{}{}
		if info != nil {
			seenInfos = append(seenInfos, info)
		}
		return false
	}

	remainingBudget := customInstructionsMaxTotalBytes
	var sources []customInstructionSource
	addFile := func(scope, path, displayPath string) {
		if remainingBudget <= 0 || path == "" {
			return
		}
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() {
			return
		}
		if isDuplicate(path, info) {
			return
		}
		limit := min(customInstructionsMaxFileBytes, remainingBudget)
		content, _, ok := readCustomInstructionFile(path, limit)
		if !ok {
			return
		}
		remainingBudget -= len(content)
		sources = append(sources, customInstructionSource{
			Scope:       scope,
			Path:        path,
			DisplayPath: displayPath,
			Content:     content,
		})
	}

	homeDir := resolveCustomInstructionsHomeDir(env)
	if homeDir != "" {
		userPath := filepath.Join(homeDir, customInstructionsDirName, customInstructionsFileName)
		addFile("user", userPath, "~/.agents/monkeymux.md")
	}

	effectiveCwd := strings.TrimSpace(cwd)
	if effectiveCwd != "" {
		if expanded, err := expandHomePathWithEnv(effectiveCwd, homeDir); err == nil && expanded != "" {
			effectiveCwd = expanded
		}
	} else if wd, err := os.Getwd(); err == nil {
		effectiveCwd = wd
	}

	projectDirs := customInstructionProjectDirs(effectiveCwd)
	projectRoot := ""
	if len(projectDirs) > 0 {
		projectRoot = projectDirs[0]
	}
	for _, dir := range projectDirs {
		projectPath := filepath.Join(dir, customInstructionsDirName, customInstructionsFileName)
		displayPath := ".agents/monkeymux.md"
		if projectRoot != "" && dir != projectRoot {
			if rel, err := filepath.Rel(projectRoot, projectPath); err == nil && rel != "" && !strings.HasPrefix(rel, "..") {
				displayPath = filepath.ToSlash(rel)
			}
		}
		addFile("project", projectPath, displayPath)
	}

	if len(sources) == 0 {
		return customInstructionsBundle{}
	}
	return customInstructionsBundle{
		Sources:  sources,
		Combined: formatCustomInstructionsBundle(sources),
	}
}

func expandHomePathWithEnv(raw, homeDir string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	if trimmed == "~" && homeDir != "" {
		return homeDir, nil
	}
	if strings.HasPrefix(trimmed, "~/") || strings.HasPrefix(trimmed, `~\`) {
		if homeDir != "" {
			return filepath.Join(homeDir, trimmed[2:]), nil
		}
	}
	return expandHomePath(trimmed)
}

func formatCustomInstructionsBundle(sources []customInstructionSource) string {
	var sb strings.Builder
	sb.WriteString("# MonkeyMux Custom Instructions\n")
	for _, source := range sources {
		sb.WriteString("\n## ")
		if source.Scope == "user" {
			sb.WriteString("User instructions")
		} else {
			sb.WriteString("Project instructions")
		}
		if source.DisplayPath != "" {
			sb.WriteString(" (")
			sb.WriteString(source.DisplayPath)
			sb.WriteString(")")
		}
		sb.WriteString("\n\n")
		sb.WriteString(source.Content)
		sb.WriteByte('\n')
	}
	return strings.TrimSpace(sb.String())
}

// formatCustomInstructionsPromptBlock wraps instructions for ACP agents that
// do not advertise a native systemPrompt capability so the bridge can prepend
// them to the first prompt and strip them cleanly from echoes or replays.
func formatCustomInstructionsPromptBlock(instructions string) string {
	trimmed := strings.TrimSpace(instructions)
	if trimmed == "" {
		return ""
	}
	// Neutralize any literal closing sentinel in user markdown so replay
	// stripping always ends at our own footer.
	safe := strings.ReplaceAll(trimmed, customInstructionsPromptFooter, "[End MonkeyMux Custom Instructions (quoted)]")
	return customInstructionsPromptHeader + "\n\n" + safe + "\n\n" + customInstructionsPromptFooter
}

// stripCustomInstructionsPromptBlock removes a leading MonkeyMux custom
// instructions prompt block from text. It returns the remaining text and
// whether a block was stripped.
func stripCustomInstructionsPromptBlock(text string) (string, bool) {
	if !strings.HasPrefix(text, customInstructionsPromptHeader) {
		return text, false
	}
	afterHeader := text[len(customInstructionsPromptHeader):]
	if afterHeader != "" && !strings.HasPrefix(afterHeader, "\n") && !strings.HasPrefix(afterHeader, "\r\n") {
		return text, false
	}
	footerIdx := strings.Index(afterHeader, customInstructionsPromptFooter)
	if footerIdx < 0 {
		return text, false
	}
	afterFooter := afterHeader[footerIdx+len(customInstructionsPromptFooter):]
	if afterFooter == "" {
		return "", true
	}
	if strings.HasPrefix(afterFooter, "\r\n\r\n") {
		return afterFooter[4:], true
	}
	if strings.HasPrefix(afterFooter, "\n\n") {
		return afterFooter[2:], true
	}
	if strings.HasPrefix(afterFooter, "\r\n") {
		return afterFooter[2:], true
	}
	if strings.HasPrefix(afterFooter, "\n") {
		return afterFooter[1:], true
	}
	return text, false
}

// effectiveAgentLaunchCwd resolves the working directory an agent launch will
// run in, honoring explicit -C / --cd flags when provided.
func effectiveAgentLaunchCwd(tool string, args []string, fallbackCwd string) string {
	base := strings.TrimSpace(fallbackCwd)
	if base == "" {
		if wd, err := os.Getwd(); err == nil {
			base = wd
		}
	}
	if tool != "codex" && tool != "copilot" {
		return base
	}
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			break
		}
		var dir string
		switch {
		case (arg == "-C" || arg == "--cd") && i+1 < len(args):
			dir = args[i+1]
			i++
		case strings.HasPrefix(arg, "--cd="):
			dir = strings.TrimPrefix(arg, "--cd=")
		case strings.HasPrefix(arg, "-C"):
			dir = strings.TrimPrefix(strings.TrimPrefix(arg, "-C"), "=")
		}
		if dir = strings.TrimSpace(dir); dir != "" {
			if filepath.IsAbs(dir) {
				return filepath.Clean(dir)
			}
			if base != "" {
				return filepath.Clean(filepath.Join(base, dir))
			}
			return filepath.Clean(dir)
		}
	}
	return base
}

func isAgentNonInteractiveSubcommand(tool string, args []string) bool {
	if len(args) == 0 {
		return false
	}
	first := strings.TrimSpace(args[0])
	if first == "" || strings.HasPrefix(first, "-") {
		return false
	}
	switch tool {
	case "claude":
		switch first {
		case "auth", "config", "doctor", "install", "login", "logout", "mcp", "migrate-installer", "plugin", "plugins", "setup-token", "update", "upgrade":
			return true
		}
	case "codex":
		switch first {
		case "app-server", "cloud", "completion", "debug", "doctor", "features", "help", "login", "logout", "mcp", "migrate-nfs-db", "plugin", "sandbox":
			return true
		}
	case "pi":
		switch first {
		case "auth", "config", "help", "install", "list", "mcp", "remove", "uninstall", "update":
			return true
		}
	}
	return false
}

// windowsEscapedArgUTF16Len returns the UTF-16 code-unit length of s after
// Windows CreateProcessW argument escaping (matching syscall.EscapeArg).
func windowsEscapedArgUTF16Len(s string) int {
	if len(s) == 0 {
		return 2
	}
	needsQuote := false
	for i := 0; i < len(s); i++ {
		if s[i] == ' ' || s[i] == '\t' || s[i] == '"' {
			needsQuote = true
			break
		}
	}
	units := 0
	if needsQuote {
		units += 2 // surrounding quotes
	}
	slashes := 0
	for _, r := range s {
		switch r {
		case '\\':
			slashes++
			units++
		case '"':
			// Each preceding backslash doubles plus one backslash before the quote.
			units += slashes + 2
			slashes = 0
		default:
			slashes = 0
			if r > 0xFFFF {
				units += 2
			} else {
				units++
			}
		}
	}
	if needsQuote {
		// Trailing backslashes double before the closing quote.
		units += slashes
	}
	return units
}

func customInstructionsCLIArgFits(arg, goos string) bool {
	if goos == "windows" {
		return windowsEscapedArgUTF16Len(arg) <= customInstructionsMaxCLIArgUTF16Windows
	}
	return len(arg) <= customInstructionsMaxCLIArgBytesPOSIX
}

// boundCustomInstructionsCLIArg encodes raw with encode and, if the encoded
// CLI argument exceeds the platform limit (Linux MAX_ARG_STRLEN or Windows
// CreateProcessW), truncates raw on a UTF-8 boundary and appends a truncation
// note so the final encoded argument stays within bounds.
func boundCustomInstructionsCLIArg(raw, goos string, encode func(string) string) string {
	if encoded := encode(raw); customInstructionsCLIArgFits(encoded, goos) {
		return encoded
	}
	lo, hi := 0, len(raw)
	best := encode(strings.TrimSpace(customInstructionsCLITruncationNotice))
	for lo <= hi {
		mid := lo + (hi-lo)/2
		prefix := trimUTF8Prefix(raw, mid)
		candidate := prefix + customInstructionsCLITruncationNotice
		if prefix == "" {
			candidate = strings.TrimSpace(customInstructionsCLITruncationNotice)
		}
		encoded := encode(candidate)
		if customInstructionsCLIArgFits(encoded, goos) {
			best = encoded
			if trimmed := strings.TrimRight(prefix, " \t\r\n"); trimmed != "" {
				if trimmedEncoded := encode(trimmed + customInstructionsCLITruncationNotice); customInstructionsCLIArgFits(trimmedEncoded, goos) {
					best = trimmedEncoded
				}
			}
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return best
}

// boundCustomInstructionsCLIArgWithSuffix bounds body + reservedSuffix so that
// when truncation is needed, body is trimmed while reservedSuffix stays intact.
func boundCustomInstructionsCLIArgWithSuffix(body, reservedSuffix, goos string, encode func(string) string) string {
	reservedSuffix = strings.TrimSpace(reservedSuffix)
	if reservedSuffix == "" {
		return boundCustomInstructionsCLIArg(body, goos, encode)
	}
	join := func(prefix string) string {
		if strings.TrimSpace(prefix) == "" {
			return reservedSuffix
		}
		return prefix + "\n\n" + reservedSuffix
	}
	full := join(body)
	if encoded := encode(full); customInstructionsCLIArgFits(encoded, goos) {
		return encoded
	}
	// If even the suffix alone does not fit, fall back to bounding it directly.
	if !customInstructionsCLIArgFits(encode(reservedSuffix), goos) {
		return boundCustomInstructionsCLIArg(full, goos, encode)
	}
	noticeAndSuffix := strings.TrimSpace(customInstructionsCLITruncationNotice) + "\n\n" + reservedSuffix
	best := encode(reservedSuffix)
	if candidate := encode(noticeAndSuffix); customInstructionsCLIArgFits(candidate, goos) {
		best = candidate
	}
	lo, hi := 0, len(body)
	for lo <= hi {
		mid := lo + (hi-lo)/2
		prefix := trimUTF8Prefix(body, mid)
		var candidate string
		if prefix == "" {
			candidate = noticeAndSuffix
		} else {
			candidate = prefix + customInstructionsCLITruncationNotice + "\n\n" + reservedSuffix
		}
		encoded := encode(candidate)
		if customInstructionsCLIArgFits(encoded, goos) {
			best = encoded
			if trimmed := strings.TrimRight(prefix, " \t\r\n"); trimmed != "" {
				if trimmedEncoded := encode(trimmed + customInstructionsCLITruncationNotice + "\n\n" + reservedSuffix); customInstructionsCLIArgFits(trimmedEncoded, goos) {
					best = trimmedEncoded
				}
			}
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return best
}

// claudeCustomInstructionsArgs returns CLI flags appending MonkeyMux custom
// instructions to Claude Code's default system prompt.
func claudeCustomInstructionsArgs(bundle customInstructionsBundle, args []string) []string {
	return claudeCustomInstructionsArgsForOS(bundle, args, runtime.GOOS)
}

func claudeCustomInstructionsArgsForOS(bundle customInstructionsBundle, args []string, goos string) []string {
	if !bundle.HasInstructions() || isAgentNonInteractiveSubcommand("claude", args) {
		return nil
	}
	bounded := boundCustomInstructionsCLIArgWithSuffix(bundle.userBody(), bundle.Builtin, goos, func(v string) string {
		return v
	})
	return []string{"--append-system-prompt", bounded}
}

// codexArgsOverrideDeveloperInstructions reports whether args already specify
// a `-c developer_instructions=...` override.
func codexArgsOverrideDeveloperInstructions(args []string) bool {
	isDevKey := func(raw string) bool {
		key, _, ok := strings.Cut(raw, "=")
		return ok && strings.TrimSpace(key) == "developer_instructions"
	}
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			break
		}
		if (arg == "-c" || arg == "--config") && i+1 < len(args) {
			if isDevKey(args[i+1]) {
				return true
			}
			i++
			continue
		}
		if val, ok := strings.CutPrefix(arg, "--config="); ok && isDevKey(val) {
			return true
		}
		if val, ok := strings.CutPrefix(arg, "-c="); ok && isDevKey(val) {
			return true
		}
	}
	return false
}

func canonicalCodexProjectPath(rawPath, homeDir, goos string) string {
	trimmed := strings.TrimSpace(rawPath)
	if trimmed == "" {
		return ""
	}
	if goos == "windows" {
		trimmed = strings.TrimPrefix(trimmed, `\\?\`)
	}
	if expanded, err := expandHomePathWithEnv(trimmed, homeDir); err == nil && expanded != "" {
		trimmed = expanded
	}
	cleaned := filepath.Clean(trimmed)
	if resolved, err := filepath.EvalSymlinks(cleaned); err == nil {
		cleaned = filepath.Clean(resolved)
	}
	if goos == "windows" {
		cleaned = strings.ToLower(cleaned)
	}
	return cleaned
}

// readCodexConfigDeveloperInstructions reads an existing top-level
// `developer_instructions` string from Codex's config.toml layers so injecting
// MonkeyMux instructions appends to it rather than overwriting it. Project
// `.codex/config.toml` layers are only read when `$CODEX_HOME/config.toml`
// explicitly trusts the directory (or an ancestor inside the same Git repo).
func readCodexConfigDeveloperInstructions(env []string, cwd string) string {
	return readCodexConfigDeveloperInstructionsForOS(env, cwd, runtime.GOOS)
}

func readCodexConfigDeveloperInstructionsForOS(env []string, cwd, goos string) string {
	homeDir := resolveCustomInstructionsHomeDir(env)
	codexHome := ""
	if configured, ok := envLookupValueForOS(env, "CODEX_HOME", goos); ok && strings.TrimSpace(configured) != "" {
		codexHome = strings.TrimSpace(configured)
		if expanded, err := expandHomePathWithEnv(codexHome, homeDir); err == nil && expanded != "" {
			codexHome = expanded
		}
	} else if homeDir != "" {
		codexHome = filepath.Join(homeDir, ".codex")
	}

	effective := ""
	userConfigPath := ""
	projectTrust := map[string]string{}
	if codexHome != "" {
		userConfigPath = filepath.Join(codexHome, "config.toml")
		if data, err := os.ReadFile(userConfigPath); err == nil {
			devInst, hasDevInst, trustMap := parseCodexConfigTOML(string(data))
			if hasDevInst {
				effective = devInst
			}
			for rawPath, level := range trustMap {
				canon := canonicalCodexProjectPath(rawPath, homeDir, goos)
				if canon != "" {
					projectTrust[canon] = strings.ToLower(strings.TrimSpace(level))
				}
			}
		}
	}

	effectiveCwd := strings.TrimSpace(cwd)
	if effectiveCwd != "" {
		if expanded, err := expandHomePathWithEnv(effectiveCwd, homeDir); err == nil && expanded != "" {
			effectiveCwd = expanded
		}
	}
	projectDirs := customInstructionProjectDirs(effectiveCwd)
	if len(projectDirs) == 0 || len(projectTrust) == 0 {
		return strings.TrimSpace(effective)
	}

	// Resolve trust from most specific (cwd) up to the repo root; only read
	// project `.codex/config.toml` layers at and below the matched trusted
	// directory so untrusted repos or parents are never promoted into `-c`.
	trustedStartIdx := -1
	for i := len(projectDirs) - 1; i >= 0; i-- {
		canonDir := canonicalCodexProjectPath(projectDirs[i], homeDir, goos)
		if level, ok := projectTrust[canonDir]; ok {
			if level == "trusted" {
				trustedStartIdx = i
			}
			break
		}
	}
	if trustedStartIdx < 0 {
		return strings.TrimSpace(effective)
	}

	userConfigCanon := ""
	if userConfigPath != "" {
		userConfigCanon = canonicalCodexProjectPath(userConfigPath, homeDir, goos)
	}
	for _, dir := range projectDirs[trustedStartIdx:] {
		projectConfig := filepath.Join(dir, ".codex", "config.toml")
		if userConfigCanon != "" && canonicalCodexProjectPath(projectConfig, homeDir, goos) == userConfigCanon {
			continue
		}
		if data, err := os.ReadFile(projectConfig); err == nil {
			if value, ok := parseTopLevelTOMLStringKey(string(data), "developer_instructions"); ok {
				effective = value
			}
		}
	}
	return strings.TrimSpace(effective)
}

// parseCodexConfigTOML extracts the top-level `developer_instructions` string
// and `[projects."..."]` `trust_level` entries from a Codex config.toml file,
// skipping multiline strings so brackets inside string literals never switch
// sections.
func parseCodexConfigTOML(source string) (developerInstructions string, hasDeveloperInstructions bool, projectTrust map[string]string) {
	projectTrust = map[string]string{}
	text := strings.ReplaceAll(source, "\r\n", "\n")
	const (
		sectionTop = iota
		sectionProjects
		sectionProjectEntry
		sectionOther
	)
	section := sectionTop
	currentProject := ""

	i := 0
	for i < len(text) {
		lineStart := i
		nl := strings.IndexByte(text[i:], '\n')
		lineEnd := len(text)
		if nl >= 0 {
			lineEnd = i + nl
			i = lineEnd + 1
		} else {
			i = len(text)
		}
		trimmed := strings.TrimSpace(text[lineStart:lineEnd])
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		if strings.HasPrefix(trimmed, "[") {
			if strings.HasPrefix(trimmed, "[[") {
				section = sectionOther
				currentProject = ""
				continue
			}
			segs, ok := parseTOMLTableHeader(trimmed)
			if !ok || len(segs) == 0 {
				section = sectionOther
				currentProject = ""
				continue
			}
			switch {
			case len(segs) == 1 && segs[0] == "projects":
				section = sectionProjects
				currentProject = ""
			case len(segs) == 2 && segs[0] == "projects":
				section = sectionProjectEntry
				currentProject = segs[1]
			default:
				section = sectionOther
				currentProject = ""
			}
			continue
		}

		keySegs, eqRel, ok := parseTOMLKeyPrefix(text[lineStart:lineEnd])
		if !ok || len(keySegs) == 0 {
			continue
		}
		valPos := lineStart + eqRel + 1
		for valPos < len(text) && (text[valPos] == ' ' || text[valPos] == '\t') {
			valPos++
		}
		if valPos >= len(text) {
			continue
		}

		// Always parse string values (including multiline strings) so closing
		// delimiters advance the cursor past any embedded `[...]` lines.
		if text[valPos] == '"' || text[valPos] == '\'' {
			value, endPos, strOK := parseTOMLStringValue(text, valPos)
			if !strOK {
				continue
			}
			if endPos > i {
				if nextNL := strings.IndexByte(text[endPos:], '\n'); nextNL >= 0 {
					i = endPos + nextNL + 1
				} else {
					i = len(text)
				}
			}
			switch section {
			case sectionTop:
				if len(keySegs) == 1 && keySegs[0] == "developer_instructions" {
					developerInstructions = value
					hasDeveloperInstructions = true
				} else if len(keySegs) == 3 && keySegs[0] == "projects" && keySegs[2] == "trust_level" {
					projectTrust[keySegs[1]] = value
				}
			case sectionProjectEntry:
				if len(keySegs) == 1 && keySegs[0] == "trust_level" && currentProject != "" {
					projectTrust[currentProject] = value
				}
			case sectionProjects:
				if len(keySegs) == 2 && keySegs[1] == "trust_level" {
					projectTrust[keySegs[0]] = value
				}
			}
			continue
		}

		// Handle inline tables under `[projects]` such as:
		// "/path/to/repo" = { trust_level = "trusted" }
		if section == sectionProjects && len(keySegs) == 1 && text[valPos] == '{' {
			if level, ok := parseTOMLInlineTableStringKey(text[valPos:lineEnd], "trust_level"); ok {
				projectTrust[keySegs[0]] = level
			}
		}
	}
	return developerInstructions, hasDeveloperInstructions, projectTrust
}

// parseTOMLTableHeader parses a standard `[a."b".c]` TOML table header,
// ignoring trailing `# comments`.
func parseTOMLTableHeader(trimmed string) ([]string, bool) {
	if !strings.HasPrefix(trimmed, "[") {
		return nil, false
	}
	segs, pos, ok := parseTOMLDottedKey(trimmed, 1, ']')
	if !ok || pos >= len(trimmed) || trimmed[pos] != ']' {
		return nil, false
	}
	rest := strings.TrimSpace(trimmed[pos+1:])
	if rest != "" && !strings.HasPrefix(rest, "#") {
		return nil, false
	}
	return segs, true
}

// parseTOMLKeyPrefix parses the dotted key before `=` on a TOML key-value line
// and returns the key segments along with the byte offset of `=` in line.
func parseTOMLKeyPrefix(line string) ([]string, int, bool) {
	pos := 0
	for pos < len(line) && (line[pos] == ' ' || line[pos] == '\t') {
		pos++
	}
	segs, endPos, ok := parseTOMLDottedKey(line, pos, '=')
	if !ok || endPos >= len(line) || line[endPos] != '=' {
		return nil, 0, false
	}
	return segs, endPos, true
}

func parseTOMLDottedKey(s string, pos int, stop byte) ([]string, int, bool) {
	var segs []string
	for {
		for pos < len(s) && (s[pos] == ' ' || s[pos] == '\t') {
			pos++
		}
		if pos >= len(s) {
			return nil, pos, false
		}
		var seg string
		switch s[pos] {
		case '"', '\'':
			val, nextPos, ok := parseTOMLStringValue(s, pos)
			if !ok {
				return nil, pos, false
			}
			seg = val
			pos = nextPos
		default:
			start := pos
			for pos < len(s) {
				c := s[pos]
				if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' {
					pos++
					continue
				}
				break
			}
			if pos == start {
				return nil, pos, false
			}
			seg = s[start:pos]
		}
		segs = append(segs, seg)
		for pos < len(s) && (s[pos] == ' ' || s[pos] == '\t') {
			pos++
		}
		if pos < len(s) && s[pos] == '.' {
			pos++
			continue
		}
		if pos < len(s) && s[pos] == stop {
			return segs, pos, true
		}
		return nil, pos, false
	}
}

func parseTOMLInlineTableStringKey(raw, key string) (string, bool) {
	if !strings.HasPrefix(raw, "{") {
		return "", false
	}
	pos := 1
	for pos < len(raw) {
		for pos < len(raw) && (raw[pos] == ' ' || raw[pos] == '\t' || raw[pos] == ',') {
			pos++
		}
		if pos >= len(raw) || raw[pos] == '}' {
			break
		}
		segs, eqPos, ok := parseTOMLDottedKey(raw, pos, '=')
		if !ok {
			return "", false
		}
		pos = eqPos + 1
		for pos < len(raw) && (raw[pos] == ' ' || raw[pos] == '\t') {
			pos++
		}
		if pos >= len(raw) {
			return "", false
		}
		if raw[pos] == '"' || raw[pos] == '\'' {
			val, endPos, ok := parseTOMLStringValue(raw, pos)
			if !ok {
				return "", false
			}
			if len(segs) == 1 && segs[0] == key {
				return val, true
			}
			pos = endPos
		} else {
			for pos < len(raw) && raw[pos] != ',' && raw[pos] != '}' {
				pos++
			}
		}
	}
	return "", false
}

// parseTopLevelTOMLStringKey extracts a top-level string value (basic,
// literal, or multiline) for key from TOML content, stopping at the first
// `[table]` header.
func parseTopLevelTOMLStringKey(source, key string) (string, bool) {
	text := strings.ReplaceAll(source, "\r\n", "\n")
	i := 0
	for i < len(text) {
		lineStart := i
		nl := strings.IndexByte(text[i:], '\n')
		lineEnd := len(text)
		if nl >= 0 {
			lineEnd = i + nl
			i = lineEnd + 1
		} else {
			i = len(text)
		}
		line := strings.TrimSpace(text[lineStart:lineEnd])
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") {
			break
		}
		keySegs, rawEqOffset, ok := parseTOMLKeyPrefix(text[lineStart:lineEnd])
		if !ok {
			continue
		}
		valPos := lineStart + rawEqOffset + 1
		for valPos < len(text) && (text[valPos] == ' ' || text[valPos] == '\t') {
			valPos++
		}
		value, endPos, ok := parseTOMLStringValue(text, valPos)
		if ok {
			if endPos > i {
				// Advance past multiline string ending line.
				if nextNL := strings.IndexByte(text[endPos:], '\n'); nextNL >= 0 {
					i = endPos + nextNL + 1
				} else {
					i = len(text)
				}
			}
			if len(keySegs) == 1 && keySegs[0] == key {
				return value, true
			}
		}
	}
	return "", false
}

func parseTOMLStringValue(text string, pos int) (value string, end int, ok bool) {
	if pos >= len(text) {
		return "", pos, false
	}
	rest := text[pos:]
	switch {
	case strings.HasPrefix(rest, `"""`):
		body := rest[3:]
		trimmedLF := 0
		if strings.HasPrefix(body, "\n") {
			body = body[1:]
			trimmedLF = 1
		}
		closeIdx, ok := findTOMLMultilineBasicStringEnd(body)
		if !ok {
			return "", pos, false
		}
		unescaped, ok := unescapeTOMLBasicString(body[:closeIdx])
		if !ok {
			return "", pos, false
		}
		consumed := 3 + trimmedLF + closeIdx + 3
		return unescaped, pos + consumed, true
	case strings.HasPrefix(rest, `'''`):
		body := rest[3:]
		body = strings.TrimPrefix(body, "\n")
		closeIdx := strings.Index(body, `'''`)
		if closeIdx < 0 {
			return "", pos, false
		}
		consumed := 3 + (len(rest[3:]) - len(body)) + closeIdx + 3
		return body[:closeIdx], pos + consumed, true
	case rest[0] == '"':
		for j := 1; j < len(rest); j++ {
			if rest[j] == '\\' {
				j++
				continue
			}
			if rest[j] == '\n' {
				return "", pos, false
			}
			if rest[j] == '"' {
				unescaped, ok := unescapeTOMLBasicString(rest[1:j])
				if !ok {
					return "", pos, false
				}
				return unescaped, pos + j + 1, true
			}
		}
		return "", pos, false
	case rest[0] == '\'':
		for j := 1; j < len(rest); j++ {
			if rest[j] == '\n' {
				return "", pos, false
			}
			if rest[j] == '\'' {
				return rest[1:j], pos + j + 1, true
			}
		}
		return "", pos, false
	default:
		return "", pos, false
	}
}

// findTOMLMultilineBasicStringEnd returns the index in body where the content
// ends before the closing `"""` delimiter, skipping backslash-escaped
// characters and honoring TOML's allowance of 1 or 2 quotes immediately before
// the closing delimiter.
func findTOMLMultilineBasicStringEnd(body string) (int, bool) {
	for j := 0; j < len(body); {
		if body[j] == '\\' {
			if j+1 >= len(body) {
				return 0, false
			}
			j += 2
			continue
		}
		if body[j] == '"' {
			q := j
			for q < len(body) && body[q] == '"' {
				q++
			}
			count := q - j
			if count < 3 {
				j = q
				continue
			}
			if count > 5 {
				return 0, false
			}
			return q - 3, true
		}
		j++
	}
	return 0, false
}

func unescapeTOMLBasicString(raw string) (string, bool) {
	var sb strings.Builder
	sb.Grow(len(raw))
	for i := 0; i < len(raw); i++ {
		if raw[i] != '\\' {
			sb.WriteByte(raw[i])
			continue
		}
		if i+1 >= len(raw) {
			return "", false
		}
		i++
		switch raw[i] {
		case '"', '\\':
			sb.WriteByte(raw[i])
		case 'b':
			sb.WriteByte('\b')
		case 'f':
			sb.WriteByte('\f')
		case 'n':
			sb.WriteByte('\n')
		case 'r':
			sb.WriteByte('\r')
		case 't':
			sb.WriteByte('\t')
		case 'u':
			if i+4 >= len(raw) {
				return "", false
			}
			code, err := strconv.ParseUint(raw[i+1:i+5], 16, 32)
			if err != nil || !utf8.ValidRune(rune(code)) {
				return "", false
			}
			sb.WriteRune(rune(code))
			i += 4
		case 'U':
			if i+8 >= len(raw) {
				return "", false
			}
			code, err := strconv.ParseUint(raw[i+1:i+9], 16, 32)
			if err != nil || !utf8.ValidRune(rune(code)) {
				return "", false
			}
			sb.WriteRune(rune(code))
			i += 8
		case ' ', '\t', '\n':
			// Line-ending backslash trims following whitespace/newlines in
			// multiline basic strings.
			for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\n') {
				i++
			}
			i--
		default:
			return "", false
		}
	}
	return sb.String(), true
}

func codexCustomInstructionsArgs(bundle customInstructionsBundle, args, env []string, cwd string) []string {
	return codexCustomInstructionsArgsForOS(bundle, args, env, cwd, runtime.GOOS)
}

func codexCustomInstructionsArgsForOS(bundle customInstructionsBundle, args, env []string, cwd, goos string) []string {
	if !bundle.HasInstructions() ||
		isAgentNonInteractiveSubcommand("codex", args) ||
		codexArgsOverrideDeveloperInstructions(args) {
		return nil
	}
	body := bundle.userBody()
	if existing := readCodexConfigDeveloperInstructionsForOS(env, cwd, goos); existing != "" {
		if body != "" {
			body = existing + "\n\n" + body
		} else {
			body = existing
		}
	}
	encoded := boundCustomInstructionsCLIArgWithSuffix(body, bundle.Builtin, goos, func(v string) string {
		return "developer_instructions=" + quoteTOMLBasicString(v)
	})
	return []string{"-c", encoded}
}

// withCopilotCustomInstructionsEnv stages a hashed directory containing
// `.claude/rules/monkeymux.md` and appends it to
// COPILOT_CUSTOM_INSTRUCTIONS_DIRS so both terminal `copilot` and native
// `copilot --acp` load MonkeyMux custom instructions without touching any
// repo files or shadowing AGENTS.md / copilot-instructions.md.
func withCopilotCustomInstructionsEnv(env []string, runtimeDir string, bundle customInstructionsBundle) ([]string, error) {
	if !bundle.HasInstructions() {
		return env, nil
	}
	content := bundle.Combined + "\n"
	digest := sha256.Sum256([]byte(content))
	dirName := fmt.Sprintf("monkeymux-copilot-instructions-%x", digest[:8])
	relFile := filepath.Join(dirName, ".claude", "rules", customInstructionsFileName)
	if _, err := writeAgentLaunchFile(runtimeDir, relFile, content); err != nil {
		return nil, err
	}
	stagedDir := filepath.Join(runtimeDir, dirName)
	existing, _ := envLookupValueForOS(env, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS", runtime.GOOS)
	parts := make([]string, 0, 4)
	for _, raw := range strings.Split(existing, ",") {
		if trimmed := strings.TrimSpace(raw); trimmed != "" {
			parts = append(parts, trimmed)
		}
	}
	if !slices.Contains(parts, stagedDir) {
		parts = append(parts, stagedDir)
	}
	return withAgentLaunchEnvironment(env, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS", strings.Join(parts, ",")), nil
}

func envLookupValueForOS(env []string, key, goos string) (string, bool) {
	if goos == "windows" {
		return envLookupValueCaseInsensitive(env, key)
	}
	return envLookupValue(env, key)
}

func openCodeGlobalInstructions(env []string) ([]string, error) {
	value := func(key string) string {
		v, _ := envLookupValueForOS(env, key, runtime.GOOS)
		return strings.TrimSpace(v)
	}
	directory := value("OPENCODE_CONFIG_DIR")
	if directory == "" {
		root := value("XDG_CONFIG_HOME")
		if root == "" {
			home := resolveCustomInstructionsHomeDir(env)
			if home == "" {
				return nil, nil
			}
			root = filepath.Join(home, ".config")
		}
		directory = filepath.Join(root, "opencode")
	}
	for _, name := range []string{"opencode.json", "opencode.jsonc"} {
		data, err := os.ReadFile(filepath.Join(directory, name))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		var config map[string]json.RawMessage
		if err := json.Unmarshal(normalizeOpenCodeJSONC(data), &config); err != nil || config == nil {
			return nil, nil
		}
		if raw, ok := config["instructions"]; ok && len(bytes.TrimSpace(raw)) > 0 {
			var list []string
			if json.Unmarshal(raw, &list) == nil {
				return list, nil
			}
		}
		return nil, nil
	}
	return nil, nil
}

// withOpenCodeCustomInstructionsEnv stages the combined, size-capped
// MonkeyMux instructions under runtimeDir and merges the staged path into
// OPENCODE_CONFIG_CONTENT's `instructions` array while preserving any existing
// instructions from OPENCODE_CONFIG_CONTENT or global config.
func withOpenCodeCustomInstructionsEnv(env []string, runtimeDir string, bundle customInstructionsBundle) ([]string, error) {
	if !bundle.HasInstructions() {
		return env, nil
	}
	content := bundle.Combined + "\n"
	digest := sha256.Sum256([]byte(content))
	name := fmt.Sprintf("monkeymux-opencode-instructions-%x.md", digest[:8])
	stagedPath, err := writeAgentLaunchFile(runtimeDir, name, content)
	if err != nil {
		return nil, err
	}
	config := map[string]json.RawMessage{}
	if existing, ok := envLookupValueForOS(env, "OPENCODE_CONFIG_CONTENT", runtime.GOOS); ok && strings.TrimSpace(existing) != "" {
		if err := json.Unmarshal(normalizeOpenCodeJSONC([]byte(existing)), &config); err != nil || config == nil {
			return nil, fmt.Errorf("invalid OPENCODE_CONFIG_CONTENT")
		}
	}
	var instructions []string
	if rawInstructions, ok := config["instructions"]; ok && len(bytes.TrimSpace(rawInstructions)) > 0 && string(bytes.TrimSpace(rawInstructions)) != "null" {
		if err := json.Unmarshal(rawInstructions, &instructions); err != nil {
			return nil, fmt.Errorf("invalid OpenCode instructions config")
		}
	} else {
		if globalInstructions, err := openCodeGlobalInstructions(env); err == nil {
			instructions = append(instructions, globalInstructions...)
		}
	}
	if !slices.Contains(instructions, stagedPath) {
		instructions = append(instructions, stagedPath)
	}
	encodedInstructions, err := json.Marshal(instructions)
	if err != nil {
		return nil, err
	}
	config["instructions"] = encodedInstructions
	encoded, err := json.Marshal(config)
	if err != nil {
		return nil, err
	}
	return withAgentLaunchEnvironment(env, "OPENCODE_CONFIG_CONTENT", string(encoded)), nil
}

func cursorCustomInstructionsRuleContent(bundle customInstructionsBundle) string {
	if !bundle.HasInstructions() {
		return ""
	}
	return "---\ndescription: MonkeyMux custom instructions\nalwaysApply: true\n---\n\n" + bundle.Combined + "\n"
}

func piCustomInstructionsArgs(runtimeDir string, bundle customInstructionsBundle, args []string) ([]string, error) {
	if !bundle.HasInstructions() || isAgentNonInteractiveSubcommand("pi", args) {
		return nil, nil
	}
	content := bundle.Combined + "\n"
	digest := sha256.Sum256([]byte(content))
	name := fmt.Sprintf("monkeymux-pi-instructions-%x.md", digest[:8])
	path, err := writeAgentLaunchFile(runtimeDir, name, content)
	if err != nil {
		return nil, err
	}
	return []string{"--append-system-prompt", path}, nil
}
