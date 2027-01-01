package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

const openCodeIdentityPluginSource = `import { openSync, writeSync, closeSync, constants } from "node:fs";
function trackSession(getRoute, getSession) {
    const expectedPid = Number(process.env.MONKEYMUX_AGENT_PID || 0);
    if (expectedPid && expectedPid !== process.pid) return; // nested opencode inside an agent pane
    let last = "";
    const publish = (id) => {
      if (!id || id === last) return;
      const payload = Buffer.from(JSON.stringify({ tool: "opencode", id, source: "route" }), "utf8").toString("base64url");
      const marker = "\u001b]1337;MonkeyMuxAgent=" + payload + "\u0007";
      for (const path of [process.env.MONKEYMUX_PANE_TTY, "/dev/tty"]) {
        if (!path) continue;
        let fd;
        try { fd = openSync(path, constants.O_WRONLY | constants.O_NOCTTY); writeSync(fd, marker); last = id; return; }
        catch {} finally { if (fd !== undefined) { try { closeSync(fd); } catch {} } }
      }
    };
    const check = () => {
      let route; try { route = getRoute(); } catch { return; }
      if (!route || (route.type || route.name) !== "session") return;
      let info = getSession(route.sessionID || route.params.sessionID);
      const seen = new Set();
      while (info && info.parentID && !seen.has(info.id)) { seen.add(info.id); info = getSession(info.parentID); }
      if (info && typeof info.id === "string") publish(info.id);
    };
    const timer = setInterval(check, 250);
    check();
    return () => clearInterval(timer);
}
export default {
  id: "monkeymux-identity",
  async tui(api) {
    const cleanup = trackSession(() => api.route.current, (id) => api.state.session.get(id));
    if (cleanup) { try { api.lifecycle.onDispose(cleanup); } catch {} }
  },
  setup(api) {
    return trackSession(() => api.ui.router.current(), (id) => api.data.session.get(id));
  },
};
`

func resolveOpenCodeExecutable() (string, string, error) {
	return resolveAgentExecutableFromOrder(agentRegistry["opencode"].launch.executableSearchOrder, "opencode")
}

func openCodePrepareLaunch(ctx *agentLaunchContext) ([]string, []string, error) {
	directory, err := ctx.runtimeDir()
	if err != nil {
		return nil, nil, err
	}
	plugin, err := writeAgentLaunchFile(directory, "monkeymux-opencode-identity.mjs", openCodeIdentityPluginSource)
	if err != nil {
		return nil, nil, err
	}
	pluginURL := (&url.URL{Scheme: "file", Path: filepath.ToSlash(plugin)}).String()
	config := map[string]json.RawMessage{}
	merged := false
	for _, value := range ctx.env {
		if path, ok := strings.CutPrefix(value, "OPENCODE_TUI_CONFIG="); ok {
			data, err := os.ReadFile(path)
			var existing map[string]json.RawMessage
			if err == nil && json.Unmarshal(data, &existing) == nil && existing != nil {
				config = existing
				merged = true
			} else {
				ctx.addWarning("monkeymux: the MonkeyMux identity plugin replaced OPENCODE_TUI_CONFIG for this launch")
			}
			break
		}
	}
	var plugins []json.RawMessage
	_ = json.Unmarshal(config["plugin"], &plugins)
	found := false
	for _, plugin := range plugins {
		var value string
		if json.Unmarshal(plugin, &value) == nil && value == pluginURL {
			found = true
		}
	}
	if !found {
		plugin, _ := json.Marshal(pluginURL)
		plugins = append(plugins, plugin)
	}
	config["plugin"], _ = json.Marshal(plugins)
	// Same reasoning as the Claude settings: the client already converts
	// finger travel into wheel reports, so TUI-side acceleration always
	// overshoots a fast drag. Acceleration is forced off; the per-report
	// speed only fills in a default so an explicit user choice survives.
	config["scroll_acceleration"], _ = json.Marshal(map[string]any{"enabled": false})
	if _, ok := config["scroll_speed"]; !ok {
		config["scroll_speed"], _ = json.Marshal(1)
	}
	data, err := json.Marshal(config)
	if err != nil {
		return nil, nil, err
	}
	content := string(data) + "\n"
	name := "monkeymux-opencode-tui.json"
	if merged {
		digest := sha256.Sum256([]byte(content))
		name = fmt.Sprintf("monkeymux-opencode-tui-%x.json", digest[:8])
	}
	path, err := writeAgentLaunchFile(directory, name, content)
	if err != nil {
		return nil, nil, err
	}
	env := withAgentLaunchEnvironment(ctx.env, "OPENCODE_TUI_CONFIG", path)
	// V2 loads a package's tui entrypoint and merges an inline client
	// config over cli.json. Keep the V1 config too; each version ignores
	// the other version's environment variable.
	v2Directory := filepath.Join(directory, "monkeymux-opencode-identity")
	if _, err := ctx.writeJSON(filepath.Join("monkeymux-opencode-identity", "package.json"), map[string]any{
		"name": "monkeymux-identity", "version": "1.0.0", "type": "module",
	}); err != nil {
		return nil, nil, err
	}
	if _, err := writeAgentLaunchFile(v2Directory, "tui.js", openCodeIdentityPluginSource); err != nil {
		return nil, nil, err
	}
	v2Config := map[string]json.RawMessage{}
	for _, value := range ctx.env {
		if content, ok := strings.CutPrefix(value, "OPENCODE_CLI_CONFIG_CONTENT="); ok {
			if json.Unmarshal(normalizeOpenCodeJSONC([]byte(content)), &v2Config) != nil || v2Config == nil {
				return nil, nil, fmt.Errorf("invalid OPENCODE_CLI_CONFIG_CONTENT")
			}
			break
		}
	}
	var v2Plugins []json.RawMessage
	pluginConfig, ok := v2Config["plugins"]
	if !ok {
		pluginConfig, err = openCodeGlobalCLIPlugins(ctx.env)
		if err != nil {
			return nil, nil, err
		}
	}
	_ = json.Unmarshal(pluginConfig, &v2Plugins)
	v2URL := (&url.URL{Scheme: "file", Path: filepath.ToSlash(v2Directory)}).String()
	found = false
	for _, plugin := range v2Plugins {
		var value string
		if json.Unmarshal(plugin, &value) == nil && value == v2URL {
			found = true
		}
	}
	if !found {
		plugin, _ := json.Marshal(v2URL)
		v2Plugins = append(v2Plugins, plugin)
	}
	v2Config["plugins"], _ = json.Marshal(v2Plugins)
	scroll := map[string]json.RawMessage{}
	_ = json.Unmarshal(v2Config["scroll"], &scroll)
	if scroll == nil {
		scroll = map[string]json.RawMessage{}
	}
	scroll["acceleration"] = json.RawMessage("false")
	v2Config["scroll"], _ = json.Marshal(scroll)
	v2Content, err := json.Marshal(v2Config)
	if err != nil {
		return nil, nil, err
	}
	env = withAgentLaunchEnvironment(env, "OPENCODE_CLI_CONFIG_CONTENT", string(v2Content))
	bundle := ctx.customInstructions()
	if mcpCmd, mcpArgs, ok := ctx.orchestratorMcpCommand(); ok {
		if mergedEnv, added, err := withOpenCodeOrchestratorMcpEnv(env, mcpCmd, mcpArgs); err == nil && added {
			env = mergedEnv
			bundle = bundle.withTerminalTaskStatus(ctx.env)
		}
	}
	if mergedEnv, err := withOpenCodeCustomInstructionsEnv(env, directory, bundle); err == nil {
		env = mergedEnv
	}
	return nil, env, nil
}

// V2 replaces arrays when merging the inline config. Copy the global plugin
// declarations before appending ours so the user's plugins remain enabled.
func openCodeGlobalCLIPlugins(env []string) (json.RawMessage, error) {
	value := func(key string) string {
		for _, entry := range env {
			if v, ok := strings.CutPrefix(entry, key+"="); ok {
				return v
			}
		}
		return ""
	}
	directory := value("OPENCODE_CONFIG_DIR")
	if directory == "" {
		root := value("XDG_CONFIG_HOME")
		if root == "" {
			home := value("HOME")
			if home == "" {
				home, _ = os.UserHomeDir()
			}
			root = filepath.Join(home, ".config")
		}
		directory = filepath.Join(root, "opencode")
	}
	data, err := os.ReadFile(filepath.Join(directory, "cli.json"))
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var config map[string]json.RawMessage
	if err := json.Unmarshal(normalizeOpenCodeJSONC(data), &config); err != nil {
		return nil, fmt.Errorf("read OpenCode cli.json: %w", err)
	}
	return config["plugins"], nil
}

// cli.json accepts comments and trailing commas. Preserve strings while
// removing only those extensions before passing the document to encoding/json.
func normalizeOpenCodeJSONC(data []byte) []byte {
	result := append([]byte(nil), data...)
	quoted, escaped := false, false
	for i := 0; i < len(result); i++ {
		c := result[i]
		if quoted {
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				quoted = false
			}
			continue
		}
		if c == '"' {
			quoted = true
			continue
		}
		if c != '/' || i+1 >= len(result) {
			continue
		}
		switch result[i+1] {
		case '/':
			for i < len(result) && result[i] != '\n' && result[i] != '\r' {
				result[i] = ' '
				i++
			}
		case '*':
			end := i + 2
			for end+1 < len(result) && !(result[end] == '*' && result[end+1] == '/') {
				end++
			}
			if end+1 >= len(result) {
				return data // Leave invalid input for the JSON decoder to reject.
			}
			for ; i <= end+1; i++ {
				result[i] = ' '
			}
			i--
		}
	}
	quoted, escaped = false, false
	for i, c := range result {
		if quoted {
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				quoted = false
			}
		} else if c == '"' {
			quoted = true
		} else if c == ',' {
			j := i + 1
			for j < len(result) && strings.ContainsRune(" \t\r\n", rune(result[j])) {
				j++
			}
			if j < len(result) && (result[j] == ']' || result[j] == '}') {
				result[i] = ' '
			}
		}
	}
	return result
}

// OpenCode persists sessions in a SQLite store keyed by working directory, so
// a session launched fresh (`opencode`, no `--session`) carries no resumable
// ID in its process arguments. Recover only a same-directory row updated during
// the current OpenCode process so an older project session is never injected.
type openCodeSessionEntry struct {
	sessionID string
	directory string
	updatedAt time.Time
	createdAt time.Time
}

// openCodeSessionEntriesReader is overridable in tests so the SQLite-backed
// lookup can be stubbed without a live OpenCode database.
var openCodeSessionEntriesReader = defaultOpenCodeSessionEntries

func readOpenCodeSessionEntries() []openCodeSessionEntry {
	return openCodeSessionEntriesReader()
}

func openCodeSessionDBPath(home string) string {
	dbName := os.Getenv("OPENCODE_DB")
	if dbName == "" {
		dbName = "opencode.db"
	}
	if filepath.IsAbs(dbName) {
		return filepath.Clean(dbName)
	}
	dataHome := os.Getenv("XDG_DATA_HOME")
	if dataHome == "" {
		if home == "" {
			var err error
			home, err = os.UserHomeDir()
			if err != nil || home == "" {
				return ""
			}
		}
		dataHome = filepath.Join(home, ".local", "share")
	}
	return filepath.Join(dataHome, "opencode", dbName)
}

// defaultOpenCodeSessionEntries reads the most recent top-level OpenCode
// sessions from its SQLite store. OpenCode keeps recent writes in a WAL file,
// so the lookup shells out to sqlite3 (which the app already requires for
// OpenCode session discovery) instead of parsing the database file directly.
func defaultOpenCodeSessionEntries() []openCodeSessionEntry {
	home, err := os.UserHomeDir()
	if err != nil && os.Getenv("XDG_DATA_HOME") == "" && !filepath.IsAbs(os.Getenv("OPENCODE_DB")) {
		return nil
	}
	dbPath := openCodeSessionDBPath(home)
	if dbPath == "" {
		return nil
	}
	if _, err := os.Stat(dbPath); err != nil {
		return nil
	}
	sqlitePath, err := exec.LookPath("sqlite3")
	if err != nil {
		return nil
	}
	const separator = "\x1f"
	ctx, cancel := context.WithTimeout(context.Background(), processMetadataTimeout)
	defer cancel()
	queryTable := func(table string) ([]byte, error) {
		withCreated := "SELECT id, directory, time_updated, time_created FROM " + table +
			" WHERE parent_id IS NULL AND time_archived IS NULL " +
			"ORDER BY time_updated DESC LIMIT 200;"
		output, err := exec.CommandContext(
			ctx, sqlitePath, "-readonly", "-separator", separator, dbPath, withCreated,
		).Output()
		if err == nil || ctx.Err() != nil {
			return output, err
		}
		withoutCreated := "SELECT id, directory, time_updated, '' FROM " + table +
			" WHERE parent_id IS NULL AND time_archived IS NULL " +
			"ORDER BY time_updated DESC LIMIT 200;"
		return exec.CommandContext(
			ctx, sqlitePath, "-readonly", "-separator", separator, dbPath, withoutCreated,
		).Output()
	}
	output, err := queryTable("session_v2")
	if err != nil && ctx.Err() == nil {
		output, err = queryTable("session")
	}
	if err != nil || ctx.Err() != nil {
		return nil
	}
	entries := []openCodeSessionEntry{}
	for _, line := range strings.Split(string(output), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		parts := strings.SplitN(line, separator, 4)
		sessionID := strings.TrimSpace(parts[0])
		if sessionID == "" {
			continue
		}
		directory := ""
		if len(parts) > 1 {
			directory = normalizedMetadataPath(parts[1])
		}
		updatedAt := time.Time{}
		if len(parts) > 2 {
			updatedAt = unixDatabaseTime(parts[2])
		}
		createdAt := time.Time{}
		if len(parts) > 3 {
			createdAt = unixDatabaseTime(parts[3])
		}
		entries = append(entries, openCodeSessionEntry{
			sessionID: sessionID,
			directory: directory,
			updatedAt: updatedAt,
			createdAt: createdAt,
		})
	}
	return entries
}

func readOpenCodeSessionCandidates(_ string) []agentSessionCandidate {
	entries := readOpenCodeSessionEntries()
	candidates := make([]agentSessionCandidate, 0, len(entries))
	for _, entry := range entries {
		candidates = append(candidates, agentSessionCandidate{
			id:      entry.sessionID,
			cwd:     entry.directory,
			created: entry.createdAt,
			updated: entry.updatedAt,
		})
	}
	return candidates
}

func openCodeRecentSessions() []recentAgentSession {
	entries := readOpenCodeSessionEntries()
	sessions := make([]recentAgentSession, 0, len(entries))
	for _, entry := range entries {
		sessions = append(sessions, recentAgentSession{entry.sessionID, entry.directory, entry.updatedAt})
	}
	return sessions
}

func openCodeSessionIDFromOpenPath(home, path string) string {
	db := normalizedMetadataPath(openCodeSessionDBPath(home))
	if db != "" && (path == db || path == db+"-wal" || path == db+"-shm") {
		return foreignOwnershipAnySession
	}
	return ""
}
