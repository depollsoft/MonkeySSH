package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"unicode/utf8"
)

const (
	orchestratorMcpSubcommand      = "mcp"
	orchestratorMcpAliasSubcommand = "mcp-orchestrator"
	orchestratorMcpCapability      = "orchestrator-mcp-v1"
	orchestratorMcpServerName      = "monkeymux"

	orchestratorSessionEnvVar     = "MONKEYMUX_SESSION"
	orchestratorSocketEnvVar      = "MONKEYMUX_SOCKET"
	orchestratorWindowIDEnvVar    = "MONKEYMUX_WINDOW_ID"
	orchestratorWindowTokenEnvVar = "MONKEYMUX_WINDOW_TOKEN"
	orchestratorMcpEnableEnvVar   = "MONKEYMUX_ORCHESTRATOR_MCP"
	orchestratorMcpDisabledErrMsg = "MonkeyMux workspace orchestrator is disabled for this session"

	orchestratorMcpMaxLineBytes = 4 * 1024 * 1024
	orchestratorMaxReadLines    = 1000
	orchestratorDefaultLines    = 120
)

var (
	osEnvironSlice = os.Environ

	// orchestratorMcpCommandSpec returns the executable and argv for launching
	// the built-in MonkeyMux orchestrator MCP server. Tests may override it.
	orchestratorMcpCommandSpec = func(socketPath, session, windowID, windowToken string) (string, []string, error) {
		exe, err := os.Executable()
		if err != nil {
			return "", nil, err
		}
		return exe, buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken), nil
	}
)

type windowContentSnapshot struct {
	Lines           []string `json:"lines"`
	TotalLines      int      `json:"totalLines"`
	Truncated       bool     `json:"truncated,omitempty"`
	Width           int      `json:"width"`
	Height          int      `json:"height"`
	CursorRow       int      `json:"cursorRow"`
	CursorCol       int      `json:"cursorCol"`
	AlternateScreen bool     `json:"alternateScreen,omitempty"`
	BracketedPaste  bool     `json:"bracketedPaste,omitempty"`
	WrittenBytes    int64    `json:"writtenBytes"`
}

func newWindowEnvToken() string {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return ""
	}
	return hex.EncodeToString(raw[:])
}

func (s *muxServer) windowIDForToken(token string) string {
	token = strings.TrimSpace(token)
	if token == "" {
		return ""
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, window := range s.windows {
		if !window.closed && window.envToken == token {
			return window.id
		}
	}
	return ""
}

func (s *muxServer) resolveRelativeWindowID(target string) (string, bool) {
	normalized := strings.ToLower(strings.TrimSpace(target))
	switch normalized {
	case "next", "previous", "prev", "last":
	default:
		return "", false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	open := make([]*muxWindow, 0, len(s.windows))
	activePos := -1
	for _, window := range s.windows {
		if window.closed {
			continue
		}
		if window.id == s.activeID {
			activePos = len(open)
		}
		open = append(open, window)
	}
	if len(open) == 0 {
		return "", true
	}
	switch normalized {
	case "next":
		if activePos < 0 {
			return open[0].id, true
		}
		return open[(activePos+1)%len(open)].id, true
	case "previous", "prev":
		if activePos < 0 {
			return open[len(open)-1].id, true
		}
		return open[(activePos-1+len(open))%len(open)].id, true
	case "last":
		if s.lastActiveID != "" {
			if last := s.windowByIDLocked(s.lastActiveID); last != nil && !last.closed {
				return last.id, true
			}
		}
		if activePos >= 0 {
			return open[activePos].id, true
		}
		return open[0].id, true
	}
	return "", false
}

func (s *muxServer) renameWindow(windowID, rawName string) (windowSnapshot, error) {
	name := strings.TrimSpace(safeDisplayText(rawName))
	if name == "" {
		return windowSnapshot{}, errors.New("window name is required")
	}
	if len(name) > maxTitleBytes {
		name = trimUTF8Prefix(name, maxTitleBytes)
	}
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		return windowSnapshot{}, fmt.Errorf("window %q not found", windowID)
	}
	window.name = name
	updated := s.snapshotLocked(window)
	snapshots := s.snapshotsLocked()
	s.mu.Unlock()

	s.broadcast(controlResponse{
		Type:    "window_updated",
		Session: s.session,
		Window:  ptrWindowSnapshot(updated),
	})
	s.broadcast(controlResponse{
		Type:    "window_list",
		Session: s.session,
		Windows: snapshots,
	})
	return updated, nil
}

func (s *muxServer) readWindowContent(
	windowID string,
	maxLines int,
	includeScrollback bool,
) (windowSnapshot, *windowContentSnapshot, error) {
	if maxLines <= 0 {
		maxLines = orchestratorDefaultLines
	}
	if maxLines > orchestratorMaxReadLines {
		maxLines = orchestratorMaxReadLines
	}
	s.refreshProcessMetadata(windowID)
	s.mu.Lock()
	defer s.mu.Unlock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		return windowSnapshot{}, nil, fmt.Errorf("window %q not found", windowID)
	}
	snap := s.snapshotLocked(window)
	if window.nativeAcpBridgeID != "" {
		return snap, nil, nil
	}
	screen := window.screenLocked()
	allLines := screen.PlainTextLines(includeScrollback)
	width, height := screen.Size()
	cursorRow, cursorCol := screen.CursorPosition()
	altScreen := screen.AlternateScreenActive()
	written := screen.Written()
	bracketedPaste := window.privateModes["2004"]

	// Trim trailing empty rows beyond the last non-empty row so screen dumps
	// stay concise while preserving internal blank lines.
	end := len(allLines)
	for end > 0 && allLines[end-1] == "" {
		end--
	}
	trimmed := allLines[:end]
	totalLines := len(trimmed)
	truncated := false
	if len(trimmed) > maxLines {
		trimmed = trimmed[len(trimmed)-maxLines:]
		truncated = true
	}
	copied := make([]string, len(trimmed))
	copy(copied, trimmed)
	content := &windowContentSnapshot{
		Lines:           copied,
		TotalLines:      totalLines,
		Truncated:       truncated,
		Width:           width,
		Height:          height,
		CursorRow:       cursorRow,
		CursorCol:       cursorCol,
		AlternateScreen: altScreen,
		BracketedPaste:  bracketedPaste,
		WrittenBytes:    written,
	}
	return snap, content, nil
}

func trimUTF8Prefix(value string, maxBytes int) string {
	if maxBytes <= 0 || len(value) <= maxBytes {
		if maxBytes <= 0 {
			return ""
		}
		return value
	}
	end := maxBytes
	for end > 0 && !utf8.RuneStart(value[end]) {
		end--
	}
	return value[:end]
}

func trimUTF8Suffix(value string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(value) <= maxBytes {
		return value
	}
	start := len(value) - maxBytes
	for start < len(value) && !utf8.RuneStart(value[start]) {
		start++
	}
	return value[start:]
}

func envLookupValue(env []string, key string) (string, bool) {
	for i := len(env) - 1; i >= 0; i-- {
		entryKey, entryVal, ok := strings.Cut(env[i], "=")
		if ok && entryKey == key {
			return entryVal, true
		}
	}
	return "", false
}

// orchestratorMcpEnabled reports whether automatic injection of the MonkeyMux
// orchestrator MCP server is enabled. Setting MONKEYMUX_ORCHESTRATOR_MCP=0
// (or false/off/no) disables auto-injection while leaving explicit `monkeymux
// mcp` invocations working.
func orchestratorMcpEnabled(env []string) bool {
	value, ok := envLookupValue(env, orchestratorMcpEnableEnvVar)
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

func parseOrchestratorMcpFlag(raw string) (*bool, error) {
	trimmed := strings.ToLower(strings.TrimSpace(raw))
	if trimmed == "" {
		return nil, nil
	}
	switch trimmed {
	case "on", "1", "true", "yes":
		v := true
		return &v, nil
	case "off", "0", "false", "no":
		v := false
		return &v, nil
	default:
		return nil, fmt.Errorf("invalid --orchestrator-mcp value %q (expected on or off)", raw)
	}
}

func orchestratorMcpFlagValue(enabled bool) string {
	if enabled {
		return "on"
	}
	return "off"
}

func buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken string) []string {
	args := []string{orchestratorMcpSubcommand}
	if socketPath = strings.TrimSpace(socketPath); socketPath != "" {
		args = append(args, "--socket", socketPath)
	}
	if session = strings.TrimSpace(session); session != "" {
		args = append(args, "--session", session)
	}
	if windowID = strings.TrimSpace(windowID); windowID != "" {
		args = append(args, "--window", windowID)
	}
	if windowToken = strings.TrimSpace(windowToken); windowToken != "" {
		args = append(args, "--window-token", windowToken)
	}
	return args
}

// orchestratorMcpArgsFromEnv returns the `monkeymux mcp ...` arguments for an
// agent launching inside a MonkeyMux window. Returns ok=false when outside a
// MonkeyMux session or when disabled via MONKEYMUX_ORCHESTRATOR_MCP=0.
func orchestratorMcpArgsFromEnv(env []string) ([]string, bool) {
	if !orchestratorMcpEnabled(env) {
		return nil, false
	}
	socketPath, _ := envLookupValue(env, orchestratorSocketEnvVar)
	session, _ := envLookupValue(env, orchestratorSessionEnvVar)
	windowID, _ := envLookupValue(env, orchestratorWindowIDEnvVar)
	windowToken, _ := envLookupValue(env, orchestratorWindowTokenEnvVar)
	socketPath = strings.TrimSpace(socketPath)
	session = strings.TrimSpace(session)
	windowID = strings.TrimSpace(windowID)
	windowToken = strings.TrimSpace(windowToken)
	if socketPath == "" && session == "" {
		return nil, false
	}
	return buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken), true
}

// isOrchestratorMcpServer reports whether an ACP mcpServers entry is
// MonkeyMux's built-in orchestrator MCP server, which the MCP UI proxy leaves
// untouched.
func isOrchestratorMcpServer(fields map[string]json.RawMessage) bool {
	if rawType, ok := fields["type"]; ok {
		var serverType string
		if json.Unmarshal(rawType, &serverType) == nil && serverType != "" && serverType != "stdio" {
			return false
		}
	}
	var args []string
	if json.Unmarshal(fields["args"], &args) != nil || len(args) == 0 {
		return false
	}
	return args[0] == orchestratorMcpSubcommand || args[0] == orchestratorMcpAliasSubcommand
}

func quoteTOMLBasicString(value string) string {
	escaped := strings.NewReplacer(
		"\\", "\\\\",
		"\"", "\\\"",
		"\n", "\\n",
		"\r", "\\r",
		"\t", "\\t",
		"\b", "\\b",
		"\f", "\\f",
	).Replace(value)
	return `"` + escaped + `"`
}

// codexOrchestratorMcpConfig builds a Codex `-c` TOML override that registers
// the MonkeyMux orchestrator MCP server for this launch without modifying
// ~/.codex/config.toml.
func codexOrchestratorMcpConfig(command string, args []string) string {
	quotedArgs := make([]string, len(args))
	for i, arg := range args {
		quotedArgs[i] = quoteTOMLBasicString(arg)
	}
	return "mcp_servers." + orchestratorMcpServerName + "={command=" +
		quoteTOMLBasicString(command) + ",args=[" + strings.Join(quotedArgs, ",") + "]}"
}

// withOpenCodeOrchestratorMcpEnv merges the MonkeyMux orchestrator MCP server
// into OPENCODE_CONFIG_CONTENT (accepted by both OpenCode V1 and V2) while
// preserving any existing user config and leaving an explicit user entry named
// "monkeymux" untouched.
func withOpenCodeOrchestratorMcpEnv(env []string, command string, args []string) ([]string, error) {
	config := map[string]json.RawMessage{}
	if existing, ok := envLookupValue(env, "OPENCODE_CONFIG_CONTENT"); ok && strings.TrimSpace(existing) != "" {
		if err := json.Unmarshal(normalizeOpenCodeJSONC([]byte(existing)), &config); err != nil || config == nil {
			return nil, fmt.Errorf("invalid OPENCODE_CONFIG_CONTENT")
		}
	}
	mcpMap := map[string]json.RawMessage{}
	if rawMcp, ok := config["mcp"]; ok && len(bytes.TrimSpace(rawMcp)) > 0 && string(bytes.TrimSpace(rawMcp)) != "null" {
		if err := json.Unmarshal(rawMcp, &mcpMap); err != nil || mcpMap == nil {
			return nil, fmt.Errorf("invalid OpenCode mcp config")
		}
	}
	fullCommand := make([]string, 0, 1+len(args))
	fullCommand = append(fullCommand, command)
	fullCommand = append(fullCommand, args...)
	entry, err := json.Marshal(map[string]any{
		"type":    "local",
		"command": fullCommand,
		"enabled": true,
	})
	if err != nil {
		return nil, err
	}
	// If the caller already used OpenCode V2's nested mcp.servers object, add
	// into it; otherwise add directly under mcp (which V1 reads and V2
	// automatically normalizes into mcp.servers).
	if rawServers, hasServers := mcpMap["servers"]; hasServers {
		serversMap := map[string]json.RawMessage{}
		if err := json.Unmarshal(rawServers, &serversMap); err == nil && serversMap != nil {
			if _, exists := serversMap[orchestratorMcpServerName]; !exists {
				serversMap[orchestratorMcpServerName] = entry
				mcpMap["servers"], err = json.Marshal(serversMap)
				if err != nil {
					return nil, err
				}
			}
		}
	} else if _, exists := mcpMap[orchestratorMcpServerName]; !exists {
		mcpMap[orchestratorMcpServerName] = entry
	}
	config["mcp"], err = json.Marshal(mcpMap)
	if err != nil {
		return nil, err
	}
	encoded, err := json.Marshal(config)
	if err != nil {
		return nil, err
	}
	return withAgentLaunchEnvironment(env, "OPENCODE_CONFIG_CONTENT", string(encoded)), nil
}

// prepareWindowsOrchestratorMcpLaunch injects only the portable orchestrator
// MCP configuration for wrapped agent launches on Windows (where Unix identity
// hook scripts are not used).
func prepareWindowsOrchestratorMcpLaunch(
	tool string,
	args []string,
	env []string,
	executable string,
) ([]string, []string, bool) {
	mcpArgs, ok := orchestratorMcpArgsFromEnv(env)
	if !ok || executable == "" {
		return args, env, false
	}
	ctx := &agentLaunchContext{
		tool:       tool,
		executable: executable,
		env:        env,
	}
	switch tool {
	case "claude":
		mcpPath, err := ctx.writeHashedJSON("monkeymux-claude-mcp", map[string]any{
			"mcpServers": map[string]any{
				orchestratorMcpServerName: map[string]any{
					"type":    "stdio",
					"command": executable,
					"args":    mcpArgs,
				},
			},
		})
		if err != nil {
			return args, env, false
		}
		settingsPath, err := ctx.writeJSON("monkeymux-claude-win-settings.json", map[string]any{
			"wheelScrollAccelerationEnabled": false,
		})
		if err != nil {
			return args, env, false
		}
		// Place --settings after --mcp-config so Commander's variadic
		// --mcp-config option never consumes a positional prompt argument.
		return append([]string{"--mcp-config", mcpPath, "--settings", settingsPath}, args...), env, true
	case "copilot":
		mcpPath, err := ctx.writeHashedJSON("monkeymux-copilot-mcp", map[string]any{
			"mcpServers": map[string]any{
				orchestratorMcpServerName: map[string]any{
					"type":    "local",
					"command": executable,
					"args":    mcpArgs,
					"tools":   []string{"*"},
				},
			},
		})
		if err != nil {
			return args, env, false
		}
		return append([]string{"--additional-mcp-config", "@" + mcpPath}, args...), env, true
	case "codex":
		return append([]string{"-c", codexOrchestratorMcpConfig(executable, mcpArgs)}, args...), env, true
	case "opencode":
		merged, err := withOpenCodeOrchestratorMcpEnv(env, executable, mcpArgs)
		if err != nil {
			return args, env, false
		}
		return args, merged, true
	case "cursor-agent":
		directory, err := ctx.runtimeDir()
		if err != nil {
			return args, env, false
		}
		mcpPayload, err := json.Marshal(map[string]any{
			"mcpServers": map[string]any{
				orchestratorMcpServerName: map[string]any{
					"command": executable,
					"args":    mcpArgs,
				},
			},
		})
		if err != nil {
			return args, env, false
		}
		digest := sha256.Sum256(mcpPayload)
		plugin := fmt.Sprintf("monkeymux-cursor-plugin-%x", digest[:8])
		if _, err := ctx.writeJSON(filepath.Join(plugin, ".cursor-plugin", "plugin.json"), map[string]string{"name": "monkeymux-identity", "version": "1.0.0"}); err != nil {
			return args, env, false
		}
		if _, err := writeAgentLaunchFile(directory, filepath.Join(plugin, ".mcp.json"), string(mcpPayload)+"\n"); err != nil {
			return args, env, false
		}
		return append([]string{"--plugin-dir", filepath.Join(directory, plugin)}, args...), env, true
	default:
		return args, env, false
	}
}

// --- Key sequence parser for send_keys ---

func parseOrchestratorKeySequence(keys []string) ([][]byte, error) {
	if len(keys) == 0 {
		return nil, errors.New("keys must contain at least one entry")
	}
	if len(keys) > 128 {
		return nil, errors.New("too many keys in one send_keys call (max 128)")
	}
	result := make([][]byte, 0, len(keys))
	for _, raw := range keys {
		if raw == "" {
			continue
		}
		encoded, err := parseSingleOrchestratorKey(raw)
		if err != nil {
			return nil, err
		}
		result = append(result, encoded)
	}
	if len(result) == 0 {
		return nil, errors.New("keys must contain at least one non-empty entry")
	}
	return result, nil
}

func parseSingleOrchestratorKey(key string) ([]byte, error) {
	lower := strings.ToLower(strings.TrimSpace(key))
	switch lower {
	case "enter", "return", "cr":
		return []byte{'\r'}, nil
	case "newline", "lf":
		return []byte{'\n'}, nil
	case "tab":
		return []byte{'\t'}, nil
	case "shift+tab", "shift-tab", "backtab", "btab":
		return []byte("\x1b[Z"), nil
	case "escape", "esc":
		return []byte{0x1b}, nil
	case "backspace", "bspace", "bs":
		return []byte{0x7f}, nil
	case "space":
		return []byte{' '}, nil
	case "up":
		return []byte("\x1b[A"), nil
	case "down":
		return []byte("\x1b[B"), nil
	case "right":
		return []byte("\x1b[C"), nil
	case "left":
		return []byte("\x1b[D"), nil
	case "home":
		return []byte("\x1b[H"), nil
	case "end":
		return []byte("\x1b[F"), nil
	case "insert", "ins":
		return []byte("\x1b[2~"), nil
	case "delete", "del":
		return []byte("\x1b[3~"), nil
	case "pageup", "pgup", "page_up":
		return []byte("\x1b[5~"), nil
	case "pagedown", "pgdn", "page_down":
		return []byte("\x1b[6~"), nil
	case "f1":
		return []byte("\x1bOP"), nil
	case "f2":
		return []byte("\x1bOQ"), nil
	case "f3":
		return []byte("\x1bOR"), nil
	case "f4":
		return []byte("\x1bOS"), nil
	case "f5":
		return []byte("\x1b[15~"), nil
	case "f6":
		return []byte("\x1b[17~"), nil
	case "f7":
		return []byte("\x1b[18~"), nil
	case "f8":
		return []byte("\x1b[19~"), nil
	case "f9":
		return []byte("\x1b[20~"), nil
	case "f10":
		return []byte("\x1b[21~"), nil
	case "f11":
		return []byte("\x1b[23~"), nil
	case "f12":
		return []byte("\x1b[24~"), nil
	}

	if rest, ok := cutKeyModifierPrefix(lower, "ctrl+", "ctrl-", "c-"); ok {
		return parseCtrlKey(rest)
	}
	if rest, ok := cutKeyModifierPrefix(key, "Alt+", "alt+", "ALT+", "Alt-", "alt-", "ALT-", "M-", "m-"); ok {
		if rest == "" {
			return nil, fmt.Errorf("invalid Alt key %q", key)
		}
		if len(rest) == 1 {
			return []byte{0x1b, rest[0]}, nil
		}
		inner, err := parseSingleOrchestratorKey(rest)
		if err != nil {
			return nil, err
		}
		return append([]byte{0x1b}, inner...), nil
	}
	return []byte(key), nil
}

func cutKeyModifierPrefix(value string, prefixes ...string) (string, bool) {
	for _, prefix := range prefixes {
		if rest, ok := strings.CutPrefix(value, prefix); ok {
			return rest, true
		}
	}
	return "", false
}

func parseCtrlKey(rest string) ([]byte, error) {
	switch rest {
	case "space", "@":
		return []byte{0x00}, nil
	case "[":
		return []byte{0x1b}, nil
	case `\`:
		return []byte{0x1c}, nil
	case "]":
		return []byte{0x1d}, nil
	case "^":
		return []byte{0x1e}, nil
	case "_":
		return []byte{0x1f}, nil
	case "?":
		return []byte{0x7f}, nil
	}
	if len(rest) == 1 {
		c := rest[0]
		if c >= 'a' && c <= 'z' {
			return []byte{c - 'a' + 1}, nil
		}
	}
	return nil, fmt.Errorf("unsupported control key %q", "Ctrl+"+rest)
}

// --- Stdio MCP server for `monkeymux mcp` ---

type orchestratorMcpTool struct {
	Name        string         `json:"name"`
	Title       string         `json:"title"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
}

type orchestratorToolOutcome struct {
	Text    string
	IsError bool
}

const orchestratorMcpInstructions = "MonkeyMux is the terminal multiplexer and agent workspace running on this machine. " +
	"Use these tools to act as an orchestrator: inspect MonkeyMux sessions and windows, see live agent progress " +
	"(working, blocked on permission/input, done, error, or idle), launch coding agents or shells in new windows, " +
	"switch or rename or close windows, read terminal screens or native ACP transcripts, inject prompts or keys, " +
	"broadcast prompts across windows, and wait for windows to finish or ask for input. " +
	"By default tools target the current MonkeyMux session (omit `session`), and `create_window` opens new windows " +
	"in the background (`background: true`) so you do not disrupt the user's active view unless you set `background: false` " +
	"or call `select_window`. Call `list_windows` first to orient yourself and see which window is yours (`isSelf: true`)."

func orchestratorObjectSchema(required []string, properties map[string]any) map[string]any {
	if required == nil {
		required = []string{}
	}
	return map[string]any{
		"type":                 "object",
		"properties":           properties,
		"required":             required,
		"additionalProperties": false,
	}
}

var orchestratorSessionParamSchema = map[string]any{
	"type":        "string",
	"description": "Optional MonkeyMux session name. Omit to target the current session (or the sole running session).",
}

var orchestratorWindowParamSchema = map[string]any{
	"type": "string",
	"description": "Target window: a window ID (e.g. \"@2\"), numeric index (e.g. \"1\"), window name, " +
		"unique title/agent match, \"active\", or \"self\".",
}

var orchestratorMcpTools = []orchestratorMcpTool{
	{
		Name:  "list_sessions",
		Title: "List MonkeyMux sessions",
		Description: "List all running MonkeyMux sessions on this machine with their window counts, " +
			"attached clients, active window, and which session is current.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"include_agents": map[string]any{
				"type":        "boolean",
				"description": "Also include which supported coding agent CLIs are installed on this machine.",
			},
		}),
	},
	{
		Name:  "create_session",
		Title: "Create a MonkeyMux session",
		Description: "Start a new detached MonkeyMux session on this machine, optionally launching a " +
			"coding agent or command in its initial window.",
		InputSchema: orchestratorObjectSchema([]string{"session"}, map[string]any{
			"session": map[string]any{
				"type":        "string",
				"description": "Name for the new MonkeyMux session.",
			},
			"name": map[string]any{
				"type":        "string",
				"description": "Optional label for the initial window.",
			},
			"cwd": map[string]any{
				"type":        "string",
				"description": "Optional starting working directory (absolute, ~-prefixed, or relative to your current window's directory).",
			},
			"agent": map[string]any{
				"type":        "string",
				"description": "Optional coding agent to launch in the initial window (e.g. \"claude\", \"codex\", \"copilot\", \"opencode\", \"antigravity\", \"cursor-agent\", \"pi\", \"hermes\", \"openclaw\", \"grok\", \"muse\").",
			},
			"agent_args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional extra CLI arguments passed when launching `agent`.",
			},
			"yolo": map[string]any{
				"type":        "boolean",
				"description": "When launching `agent`, include its auto-approve permission flags.",
			},
			"command": map[string]any{
				"type":        "string",
				"description": "Optional shell command to run in the initial window (mutually exclusive with `agent` and `args`).",
			},
			"args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional direct executable argv to run in the initial window (mutually exclusive with `agent` and `command`).",
			},
			"env": map[string]any{
				"type":                 "object",
				"additionalProperties": map[string]any{"type": "string"},
				"description":          "Optional environment variables to set in the initial window.",
			},
			"prompt": map[string]any{
				"type":        "string",
				"description": "Optional initial prompt or command to inject once the initial window starts.",
			},
			"orchestrator_mcp": map[string]any{
				"type":        "boolean",
				"description": "Whether the launched agent receives MonkeyMux orchestrator MCP tools (default true). Set false for a leaf worker.",
			},
		}),
	},
	{
		Name:  "kill_session",
		Title: "Stop a MonkeyMux session",
		Description: "Shut down a running MonkeyMux session and all of its windows. Refuses to stop " +
			"your own current session unless `allow_self: true` is passed.",
		InputSchema: orchestratorObjectSchema([]string{"session"}, map[string]any{
			"session": map[string]any{
				"type":        "string",
				"description": "Name of the MonkeyMux session to stop.",
			},
			"allow_self": map[string]any{
				"type":        "boolean",
				"description": "Set true to allow stopping your own current session.",
			},
		}),
	},
	{
		Name:  "list_available_agents",
		Title: "List available coding agents",
		Description: "List every coding agent CLI MonkeyMux supports, whether it is installed on PATH " +
			"on this machine, its resolved binary path, its autonomous flags, and whether MonkeyMux " +
			"auto-injects orchestrator MCP tools into it.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{}),
	},
	{
		Name:  "list_windows",
		Title: "List windows and agent progress",
		Description: "List all windows in a MonkeyMux session with live progress status (working, " +
			"blocked on permission/input/auth, done, error, idle, or exited), agent identity, working " +
			"directory, notifications, and optional screen/transcript previews.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"session": orchestratorSessionParamSchema,
			"include_preview": map[string]any{
				"type":        "boolean",
				"description": "Include the last few lines of terminal output or latest ACP message for every window.",
			},
			"preview_lines": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"maximum":     20,
				"description": "Number of preview lines per window when `include_preview` is true (default 5).",
			},
		}),
	},
	{
		Name:  "create_window",
		Title: "Create a window or launch an agent",
		Description: "Create a new window in a MonkeyMux session running a shell, command, or coding " +
			"agent. Opens in the background by default so the user's active window is not interrupted. " +
			"Optionally injects an initial `prompt` once the window starts.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"session": orchestratorSessionParamSchema,
			"create_session": map[string]any{
				"type":        "boolean",
				"description": "If true and `session` is not running yet, start it first.",
			},
			"name": map[string]any{
				"type":        "string",
				"description": "Optional window label shown in MonkeyMux and MonkeySSH.",
			},
			"cwd": map[string]any{
				"type":        "string",
				"description": "Optional working directory (absolute, ~-prefixed, or relative to your current window's cwd; defaults to your current window's cwd).",
			},
			"agent": map[string]any{
				"type":        "string",
				"description": "Optional coding agent to launch (e.g. \"claude\", \"codex\", \"copilot\", \"opencode\", \"antigravity\", \"cursor-agent\", \"pi\", \"hermes\", \"openclaw\", \"grok\", \"muse\").",
			},
			"agent_args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional extra CLI flags passed when launching `agent`.",
			},
			"yolo": map[string]any{
				"type":        "boolean",
				"description": "When launching `agent`, pass its auto-approve permission flags.",
			},
			"command": map[string]any{
				"type":        "string",
				"description": "Optional shell command to run (mutually exclusive with `agent` and `args`).",
			},
			"args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional direct executable argv to run (mutually exclusive with `agent` and `command`).",
			},
			"env": map[string]any{
				"type":                 "object",
				"additionalProperties": map[string]any{"type": "string"},
				"description":          "Optional environment variables to set in the new window.",
			},
			"prompt": map[string]any{
				"type":        "string",
				"description": "Optional initial prompt or command to inject after the new window starts up.",
			},
			"background": map[string]any{
				"type":        "boolean",
				"description": "Keep the currently active window selected (default true). Pass false to switch to the new window immediately.",
			},
			"orchestrator_mcp": map[string]any{
				"type":        "boolean",
				"description": "Whether a launched agent receives MonkeyMux orchestrator MCP tools (default true). Set false for a leaf worker.",
			},
		}),
	},
	{
		Name:  "select_window",
		Title: "Switch active window",
		Description: "Switch the active MonkeyMux window across all attached clients (including MonkeySSH). " +
			"Accepts a window ID (\"@2\"), index (\"1\"), name, \"next\", \"previous\", or \"last\".",
		InputSchema: orchestratorObjectSchema([]string{"window"}, map[string]any{
			"session": orchestratorSessionParamSchema,
			"window": map[string]any{
				"type":        "string",
				"description": "Target window ID (\"@2\"), index (\"1\"), name, \"next\", \"previous\", or \"last\".",
			},
		}),
	},
	{
		Name:  "rename_window",
		Title: "Rename a window",
		Description: "Rename a MonkeyMux window. Updates all attached clients immediately. Defaults to " +
			"your own window if `window` is omitted.",
		InputSchema: orchestratorObjectSchema([]string{"name"}, map[string]any{
			"session": orchestratorSessionParamSchema,
			"window":  orchestratorWindowParamSchema,
			"name": map[string]any{
				"type":        "string",
				"description": "New window label.",
			},
		}),
	},
	{
		Name:  "close_window",
		Title: "Close a window",
		Description: "Close a MonkeyMux terminal window or stop a native ACP chat window. Refuses to " +
			"close your own window unless `allow_self: true` is set.",
		InputSchema: orchestratorObjectSchema([]string{"window"}, map[string]any{
			"session": orchestratorSessionParamSchema,
			"window":  orchestratorWindowParamSchema,
			"allow_self": map[string]any{
				"type":        "boolean",
				"description": "Set true to allow closing your own window.",
			},
		}),
	},
	{
		Name:  "read_window",
		Title: "Read window output and status",
		Description: "Read a window's current plain-text terminal screen and scrollback (or a native " +
			"ACP window's live bridge status and recent conversation transcript), together with its " +
			"live progress state, cursor position, and notifications.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"session": orchestratorSessionParamSchema,
			"window":  orchestratorWindowParamSchema,
			"lines": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"maximum":     1000,
				"description": "Maximum tail lines (or ACP transcript items) to return (default 120).",
			},
			"include_scrollback": map[string]any{
				"type":        "boolean",
				"description": "Include main-screen scrollback above the visible terminal grid (default true).",
			},
			"screen_only": map[string]any{
				"type":        "boolean",
				"description": "Return only the currently visible terminal viewport without scrollback.",
			},
			"max_chars": map[string]any{
				"type":        "integer",
				"minimum":     256,
				"maximum":     100000,
				"description": "Maximum characters of screen or transcript text to return (default 24000).",
			},
		}),
	},
	{
		Name:  "send_prompt",
		Title: "Inject a prompt or command",
		Description: "Inject a prompt or command into a terminal window (automatically using bracketed " +
			"paste when the TUI supports it, followed by Enter when `submit` is true) or into a native " +
			"ACP chat window. Optionally wait for progress or a reply.",
		InputSchema: orchestratorObjectSchema([]string{"window", "text"}, map[string]any{
			"session": orchestratorSessionParamSchema,
			"window":  orchestratorWindowParamSchema,
			"text": map[string]any{
				"type":        "string",
				"description": "Prompt text or command to inject.",
			},
			"submit": map[string]any{
				"type":        "boolean",
				"description": "For terminal windows, press Enter after inserting `text` (default true). Native ACP windows always submit.",
			},
			"bracketed_paste": map[string]any{
				"type":        "boolean",
				"description": "Override bracketed-paste framing for terminal windows. Omit to auto-detect from the terminal's mode 2004 state.",
			},
			"wait_seconds": map[string]any{
				"type":        "integer",
				"minimum":     0,
				"maximum":     60,
				"description": "Optional seconds (0..60) to wait for a response or idle/blocked state before returning.",
			},
		}),
	},
	{
		Name:  "send_keys",
		Title: "Send keys or shortcuts",
		Description: "Send named keys, control shortcuts, or literal text to a terminal window (e.g. " +
			"\"Ctrl+C\", \"Escape\", \"Shift+Tab\", \"Up\", \"Down\", \"Enter\", \"y\"). On a native " +
			"ACP window, sending \"Ctrl+C\" or \"Escape\" cancels the active turn.",
		InputSchema: orchestratorObjectSchema([]string{"window", "keys"}, map[string]any{
			"session": orchestratorSessionParamSchema,
			"window":  orchestratorWindowParamSchema,
			"keys": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"minItems":    1,
				"maxItems":    128,
				"description": "Ordered sequence of named keys (\"Enter\", \"Tab\", \"Shift+Tab\", \"Escape\", \"Up\", \"Down\", \"Left\", \"Right\", \"Backspace\", \"Space\", \"Ctrl+C\", \"Ctrl+D\", \"Alt+x\", \"F1\"..\"F12\") or literal text.",
			},
			"delay_ms": map[string]any{
				"type":        "integer",
				"minimum":     0,
				"maximum":     2000,
				"description": "Optional delay in milliseconds between entries in `keys` (default 25).",
			},
		}),
	},
	{
		Name:  "broadcast_prompt",
		Title: "Broadcast a prompt to multiple windows",
		Description: "Send the same prompt or command to multiple windows at once. Pass `[\"*\"]` or " +
			"`[\"all\"]` in `windows` to target every window in the session except your own.",
		InputSchema: orchestratorObjectSchema([]string{"windows", "text"}, map[string]any{
			"session": orchestratorSessionParamSchema,
			"windows": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"minItems":    1,
				"description": "List of window IDs, indices, or names, or [\"*\"] / [\"all\"] for every non-self window.",
			},
			"text": map[string]any{
				"type":        "string",
				"description": "Prompt text or command to send to each target window.",
			},
			"submit": map[string]any{
				"type":        "boolean",
				"description": "Press Enter after inserting `text` on terminal windows (default true).",
			},
			"bracketed_paste": map[string]any{
				"type":        "boolean",
				"description": "Override bracketed-paste framing on terminal windows (omit for auto-detect).",
			},
		}),
	},
	{
		Name:  "wait_for_windows",
		Title: "Wait for windows to reach a state",
		Description: "Monitor one or more windows and return as soon as ANY (default) or ALL of them " +
			"finish working, become idle, block on a permission/question prompt, match a regex pattern, " +
			"produce new output/status changes, or close.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"session": orchestratorSessionParamSchema,
			"windows": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Window IDs, indices, or names to watch. Omit to watch all windows except your own.",
			},
			"mode": map[string]any{
				"type":        "string",
				"enum":        []string{"any", "all"},
				"description": "Return when \"any\" (default) or \"all\" watched windows satisfy `condition`.",
			},
			"condition": map[string]any{
				"type": "string",
				"enum": []string{"idle_or_blocked", "idle", "blocked", "pattern", "changed", "closed"},
				"description": "Condition to wait for: \"idle_or_blocked\" (default: finished/idle/error/blocked/closed), " +
					"\"idle\" (finished/idle without blocking), \"blocked\" (waiting for permission/input/auth or notification), " +
					"\"pattern\" (screen/transcript matches regex `pattern`), \"changed\" (new output or status change), or \"closed\".",
			},
			"pattern": map[string]any{
				"type":        "string",
				"description": "Go regular expression to match against window output/transcript when `condition` is \"pattern\".",
			},
			"quiet_seconds": map[string]any{
				"type":        "number",
				"minimum":     0.5,
				"maximum":     30,
				"description": "Seconds of output silence after activity before a non-OSC-7501 terminal window counts as idle (default 2.0).",
			},
			"timeout_seconds": map[string]any{
				"type":        "number",
				"minimum":     1,
				"maximum":     300,
				"description": "Maximum seconds to wait before returning current window states with `timedOut: true` (default 30).",
			},
			"include_preview": map[string]any{
				"type":        "boolean",
				"description": "Include screen or transcript tail previews in the returned statuses (default true).",
			},
		}),
	},
}

func orchestratorMcpCommand(args []string) {
	fs := flag.NewFlagSet(orchestratorMcpSubcommand, flag.ExitOnError)
	socket := fs.String("socket", "", "MonkeyMux session socket path")
	session := fs.String("session", "", "MonkeyMux session name")
	windowID := fs.String("window", "", "Caller window ID")
	windowToken := fs.String("window-token", "", "Caller window identity token")
	_ = fs.Parse(args)
	if fs.NArg() != 0 {
		os.Exit(2)
	}
	client := newOrchestratorClient(
		firstNonEmptyString(strings.TrimSpace(*socket), strings.TrimSpace(os.Getenv(orchestratorSocketEnvVar))),
		firstNonEmptyString(strings.TrimSpace(*session), strings.TrimSpace(os.Getenv(orchestratorSessionEnvVar))),
		firstNonEmptyString(strings.TrimSpace(*windowID), strings.TrimSpace(os.Getenv(orchestratorWindowIDEnvVar))),
		firstNonEmptyString(strings.TrimSpace(*windowToken), strings.TrimSpace(os.Getenv(orchestratorWindowTokenEnvVar))),
	)
	if err := runOrchestratorMcpServer(os.Stdin, os.Stdout, client.callTool); err != nil {
		os.Exit(1)
	}
}

// runOrchestratorMcpServer speaks MCP over newline-delimited JSON-RPC on
// stdin/stdout until input closes. Tool calls run concurrently and respect
// notifications/cancelled.
func runOrchestratorMcpServer(
	in io.Reader,
	out io.Writer,
	call func(ctx context.Context, tool string, args json.RawMessage) orchestratorToolOutcome,
) error {
	var writeMu sync.Mutex
	write := func(id json.RawMessage, key string, value any) {
		data, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, key: value})
		if err != nil {
			return
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		_, _ = out.Write(append(data, '\n'))
	}
	fail := func(id json.RawMessage, code int, message string) {
		write(id, "error", map[string]any{"code": code, "message": message})
	}

	ctx, cancelAll := context.WithCancel(context.Background())
	defer cancelAll()
	var callsMu sync.Mutex
	calls := map[string]context.CancelFunc{}
	var running sync.WaitGroup
	defer running.Wait()
	defer cancelAll()

	reader := bufio.NewReaderSize(in, 64*1024)
	for {
		line, err := readOrchestratorMcpLine(reader)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		var message struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		if json.Unmarshal(line, &message) != nil {
			fail(json.RawMessage(`null`), -32700, "parse error")
			continue
		}
		hasID := len(message.ID) > 0 && string(message.ID) != "null"
		switch message.Method {
		case "initialize":
			var params struct {
				ProtocolVersion string `json:"protocolVersion"`
			}
			_ = json.Unmarshal(message.Params, &params)
			version := handoffMcpProtocolVersions[0]
			if slices.Contains(handoffMcpProtocolVersions, params.ProtocolVersion) {
				version = params.ProtocolVersion
			}
			write(message.ID, "result", map[string]any{
				"protocolVersion": version,
				"capabilities":    map[string]any{"tools": map[string]any{}},
				"serverInfo": map[string]any{
					"name":    orchestratorMcpServerName,
					"title":   "MonkeyMux orchestrator",
					"version": monkeyMuxVersion,
				},
				"instructions": orchestratorMcpInstructions,
			})
		case "notifications/initialized":
			// Standard MCP client ready notification; no reply.
		case "ping":
			if hasID {
				write(message.ID, "result", map[string]any{})
			}
		case "tools/list":
			if hasID {
				write(message.ID, "result", map[string]any{"tools": orchestratorMcpTools})
			}
		case "tools/call":
			var params struct {
				Name      string          `json:"name"`
				Arguments json.RawMessage `json:"arguments"`
			}
			if json.Unmarshal(message.Params, &params) != nil ||
				!slices.ContainsFunc(orchestratorMcpTools, func(tool orchestratorMcpTool) bool {
					return tool.Name == params.Name
				}) {
				if hasID {
					fail(message.ID, -32602, "unknown tool")
				}
				continue
			}
			if !hasID {
				continue
			}
			key := string(message.ID)
			callCtx, cancel := context.WithCancel(ctx)
			callsMu.Lock()
			calls[key] = cancel
			callsMu.Unlock()
			running.Add(1)
			go func() {
				defer running.Done()
				outcome := call(callCtx, params.Name, params.Arguments)
				cancelled := callCtx.Err() != nil
				callsMu.Lock()
				delete(calls, key)
				callsMu.Unlock()
				cancel()
				if cancelled {
					return
				}
				write(message.ID, "result", map[string]any{
					"content": []map[string]any{{"type": "text", "text": outcome.Text}},
					"isError": outcome.IsError,
				})
			}()
		case "notifications/cancelled":
			var params struct {
				RequestID json.RawMessage `json:"requestId"`
			}
			if json.Unmarshal(message.Params, &params) == nil {
				callsMu.Lock()
				cancel := calls[string(params.RequestID)]
				callsMu.Unlock()
				if cancel != nil {
					cancel()
				}
			}
		default:
			if hasID {
				fail(message.ID, -32601, "method not found")
			}
		}
	}
}

func readOrchestratorMcpLine(reader *bufio.Reader) ([]byte, error) {
	var line []byte
	for {
		chunk, err := reader.ReadSlice('\n')
		line = append(line, chunk...)
		if len(line) > orchestratorMcpMaxLineBytes {
			return nil, errors.New("MCP message exceeds limit")
		}
		if err == nil {
			return line, nil
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) && len(line) > 0 {
			return line, nil
		}
		return nil, err
	}
}
