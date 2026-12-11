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
	customInstructionsDirName       = ".agents"
	customInstructionsFileName      = "monkeymux.md"
	customInstructionsEnableEnvVar  = "MONKEYMUX_CUSTOM_INSTRUCTIONS"
	customInstructionsMaxFileBytes  = 64 * 1024
	customInstructionsMaxTotalBytes = 128 * 1024

	customInstructionsPromptHeader = "[MonkeySSH: MonkeyMux custom instructions for this workspace, not typed by the user.]"
	customInstructionsPromptFooter = "[End MonkeyMux Custom Instructions]"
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
}

func (b customInstructionsBundle) HasInstructions() bool {
	return len(b.Sources) > 0 && strings.TrimSpace(b.Combined) != ""
}

func (b customInstructionsBundle) FilePaths() []string {
	paths := make([]string, 0, len(b.Sources))
	for _, source := range b.Sources {
		if source.Path != "" {
			paths = append(paths, source.Path)
		}
	}
	return paths
}

// customInstructionsEnabled reports whether automatic loading of
// `.agents/monkeymux.md` is enabled. Setting MONKEYMUX_CUSTOM_INSTRUCTIONS=0
// (or false/off/no) disables loading for a run.
func customInstructionsEnabled(env []string) bool {
	value, ok := envLookupValue(env, customInstructionsEnableEnvVar)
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
	if len(raw) > maxBytes {
		raw = raw[:maxBytes]
		truncated = true
	}
	text := string(raw)
	if truncated {
		text = trimUTF8Prefix(text, len(text))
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
		case strings.HasPrefix(arg, "-C="):
			dir = strings.TrimPrefix(arg, "-C=")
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

// claudeCustomInstructionsArgs returns CLI flags appending MonkeyMux custom
// instructions to Claude Code's default system prompt.
func claudeCustomInstructionsArgs(bundle customInstructionsBundle, args []string) []string {
	if !bundle.HasInstructions() || isAgentNonInteractiveSubcommand("claude", args) {
		return nil
	}
	return []string{"--append-system-prompt", bundle.Combined}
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

// readCodexConfigDeveloperInstructions reads an existing top-level
// `developer_instructions` string from Codex's config.toml layers so injecting
// MonkeyMux instructions appends to it rather than overwriting it.
func readCodexConfigDeveloperInstructions(env []string, cwd string) string {
	homeDir := resolveCustomInstructionsHomeDir(env)
	codexHome := ""
	if configured, ok := envLookupValue(env, "CODEX_HOME"); ok && strings.TrimSpace(configured) != "" {
		codexHome = strings.TrimSpace(configured)
	} else if homeDir != "" {
		codexHome = filepath.Join(homeDir, ".codex")
	}
	candidates := make([]string, 0, 2)
	if codexHome != "" {
		candidates = append(candidates, filepath.Join(codexHome, "config.toml"))
	}
	if trimmed := strings.TrimSpace(cwd); trimmed != "" {
		projectConfig := filepath.Join(trimmed, ".codex", "config.toml")
		if len(candidates) == 0 || filepath.Clean(projectConfig) != filepath.Clean(candidates[0]) {
			candidates = append(candidates, projectConfig)
		}
	}
	// Later layers (project .codex/config.toml) override earlier ones in Codex.
	effective := ""
	for _, path := range candidates {
		if data, err := os.ReadFile(path); err == nil {
			if value, ok := parseTopLevelTOMLStringKey(string(data), "developer_instructions"); ok {
				effective = value
			}
		}
	}
	return strings.TrimSpace(effective)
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
		eq := strings.IndexByte(line, '=')
		if eq < 0 {
			continue
		}
		k := strings.TrimSpace(line[:eq])
		rawEqOffset := strings.IndexByte(text[lineStart:lineEnd], '=')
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
			if k == key {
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
		body = strings.TrimPrefix(body, "\n")
		closeIdx := strings.Index(body, `"""`)
		if closeIdx < 0 {
			return "", pos, false
		}
		unescaped, ok := unescapeTOMLBasicString(body[:closeIdx])
		if !ok {
			return "", pos, false
		}
		consumed := 3 + (len(rest[3:]) - len(body)) + closeIdx + 3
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
	if !bundle.HasInstructions() ||
		isAgentNonInteractiveSubcommand("codex", args) ||
		codexArgsOverrideDeveloperInstructions(args) {
		return nil
	}
	combined := bundle.Combined
	if existing := readCodexConfigDeveloperInstructions(env, cwd); existing != "" {
		combined = existing + "\n\n" + combined
	}
	return []string{"-c", "developer_instructions=" + quoteTOMLBasicString(combined)}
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

// withOpenCodeCustomInstructionsEnv merges MonkeyMux custom instruction file
// paths into OPENCODE_CONFIG_CONTENT's `instructions` array while preserving
// any existing instructions from OPENCODE_CONFIG_CONTENT or global config.
func withOpenCodeCustomInstructionsEnv(env []string, bundle customInstructionsBundle) ([]string, error) {
	if !bundle.HasInstructions() {
		return env, nil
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
	for _, path := range bundle.FilePaths() {
		if !slices.Contains(instructions, path) {
			instructions = append(instructions, path)
		}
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
