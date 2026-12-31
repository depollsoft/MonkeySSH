package main

import (
	"bytes"
	"encoding/json"
	"iter"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

func claudeHookIdentity(hook agentHookPayload, _ *agentIdentity) bool {
	return hook.Event == "SessionStart" && hook.AgentID == ""
}

func claudePrepareLaunch(ctx *agentLaunchContext) ([]string, []string, error) {
	path, err := ctx.writeJSON("monkeymux-claude-hooks.json", map[string]any{
		"hooks": map[string]any{"SessionStart": []any{map[string]any{
			"hooks": []any{map[string]any{"type": "command", "command": ctx.hookCommand, "timeout": 5}},
		}}},
		// MonkeySSH turns finger travel into wheel reports and measures
		// how many rows one report moves, so the client owns the scroll
		// distance. Claude Code ramping the speed during a fast scroll
		// makes a quick drag overshoot by roughly triple.
		"wheelScrollAccelerationEnabled": false,
	})
	if err != nil {
		return nil, nil, err
	}
	// One row per report keeps touch tracking as fine as the client can
	// calibrate. An explicit user speed still calibrates correctly, it
	// just moves in coarser steps, so leave that choice alone.
	env := withDefaultAgentLaunchEnvironment(ctx.env, "CLAUDE_CODE_SCROLL_SPEED", "1")
	var prefix []string
	bundle := ctx.customInstructions()
	if mcpPath, ok, err := ctx.claudeOrchestratorMcpConfigPath(); err != nil {
		return nil, nil, err
	} else if ok {
		// Place --mcp-config before subsequent flags so Commander's variadic
		// --mcp-config option stops before any trailing positional prompt.
		prefix = append(prefix, "--mcp-config", mcpPath)
		bundle = bundle.withTerminalTaskStatus(ctx.env)
	}
	if instArgs := claudeCustomInstructionsArgs(bundle, ctx.args); len(instArgs) > 0 {
		prefix = append(prefix, instArgs...)
	}
	prefix = append(prefix, "--settings", path)
	return prefix, env, nil
}

// claudeConfigDirectory is where Claude keeps its projects and sessions.
func claudeConfigDirectory(home string) string {
	if configured := strings.TrimSpace(os.Getenv("CLAUDE_CONFIG_DIR")); configured != "" {
		return configured
	}
	return filepath.Join(home, ".claude")
}

func claudeSessionExistsInStore(home, id string) bool {
	if childRegularFileExists(filepath.Join(claudeConfigDirectory(home), "projects"), id+".jsonl") {
		return true
	}
	root := filepath.Join(claudeConfigDirectory(home), "sessions")
	entries, _ := os.ReadDir(root)
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		var session struct {
			SessionID string `json:"sessionId"`
		}
		data, err := os.ReadFile(filepath.Join(root, entry.Name()))
		if err == nil && json.Unmarshal(data, &session) == nil && session.SessionID == id {
			return true
		}
	}
	return false
}

func readClaudeSessionCandidates(home string) []agentSessionCandidate {
	if home == "" {
		return nil
	}
	root := filepath.Join(claudeConfigDirectory(home), "projects")
	candidates := readCachedSessionFiles(root, 2, isClaudeProjectSessionPath, func(path string) (string, string) {
		return claudeSessionIDFromProjectFile(path), ""
	})
	return append(candidates, readClaudeSessionRegistry(home)...)
}

func readClaudeSessionRegistry(home string) []agentSessionCandidate {
	paths, _ := filepath.Glob(filepath.Join(claudeConfigDirectory(home), "sessions", "*.json"))
	var candidates []agentSessionCandidate
	for _, path := range paths {
		if candidate := readClaudeSessionRegistryEntry(path); candidate.id != "" {
			candidates = append(candidates, candidate)
		}
	}
	return candidates
}

func readClaudeSessionRegistryEntry(path string) agentSessionCandidate {
	var raw struct {
		PID       int    `json:"pid"`
		SessionID string `json:"sessionId"`
		Cwd       string `json:"cwd"`
		StartedAt int64  `json:"startedAt"`
	}
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &raw) != nil || raw.PID <= 0 || raw.SessionID == "" ||
		strconv.Itoa(raw.PID) != strings.TrimSuffix(filepath.Base(path), ".json") {
		return agentSessionCandidate{}
	}
	created := unixDatabaseTime(strconv.FormatInt(raw.StartedAt, 10))
	return agentSessionCandidate{
		id:       raw.SessionID,
		cwd:      normalizedMetadataPath(raw.Cwd),
		created:  created,
		updated:  created,
		ownerPID: raw.PID,
		registry: true,
	}
}

func claudeFollowRegistryForPID(home string, pid int) agentSessionCandidate {
	return readClaudeSessionRegistryEntry(filepath.Join(claudeConfigDirectory(home), "sessions", strconv.Itoa(pid)+".json"))
}

func claudeForeignOwners(home string) []agentSessionOwner {
	entries := readClaudeSessionRegistry(home)
	owners := make([]agentSessionOwner, 0, len(entries))
	for _, candidate := range entries {
		owners = append(owners, agentSessionOwner{id: candidate.id, pid: candidate.ownerPID})
	}
	return owners
}

// Resolve Claude's directory encoding/relocation fallback before taking s.mu:
// that fallback may read transcript ends. Never mutate the shared store cache.
func claudeFilterCandidatesForCwd(cwd string, candidates []agentSessionCandidate) []agentSessionCandidate {
	matched := make([]agentSessionCandidate, 0, len(candidates))
	for _, candidate := range candidates {
		if candidate.registry {
			matched = append(matched, candidate)
		} else if claudeSessionMatchesWorkingDirectory(candidate.path, cwd) {
			candidate.cwd = cwd
			matched = append(matched, candidate)
		}
	}
	return matched
}

// claudeRecentSessionsProvider walks the project tree once and matches the
// newest files against each directory asked for.
func claudeRecentSessionsProvider() func(string) []recentAgentSession {
	var files []agentSessionCandidate
	loaded := false
	return func(directory string) []recentAgentSession {
		if directory = normalizedMetadataPath(directory); directory == "" {
			return nil
		}
		if !loaded {
			loaded = true
			if home, err := os.UserHomeDir(); err == nil {
				files = readCachedSessionFiles(filepath.Join(claudeConfigDirectory(home), "projects"), 2, isClaudeProjectSessionPath, func(path string) (string, string) {
					return claudeSessionIDFromProjectFile(path), ""
				})
				slices.SortFunc(files, func(a, b agentSessionCandidate) int {
					return b.updated.Compare(a.updated)
				})
				if len(files) > 60 {
					files = files[:60]
				}
			}
		}
		var sessions []recentAgentSession
		for _, file := range files {
			if file.id == "" || !claudeSessionMatchesWorkingDirectory(file.path, directory) {
				continue
			}
			sessions = append(sessions, recentAgentSession{file.id, directory, file.updated})
		}
		return sessions
	}
}

// claudeSessionMatchesWorkingDirectory reports whether a project file belongs
// to a Claude session running in workingDirectory, which the caller has already
// normalized.
//
// The directory the file lives in is the signal to trust. Claude names it by
// encoding the session's working directory, and entering a git worktree *moves*
// the file into the worktree's project directory, so the name follows the
// session. The per-message `cwd` does not: it tracks the agent's shell, so a
// `cd` inside any tool call leaves the newest records naming a subdirectory,
// while a relocated session's opening records still name the directory it
// started in. Matching recorded values alone therefore missed every relocated
// session — no `--resume` after a helper upgrade — and could hand that session
// to an unrelated pane left behind in the original directory.
//
// Recorded directories stay the fallback for a project directory name this
// encoding cannot account for: a Claude release that names them differently
// must not cost every window its resume.
func claudeSessionMatchesWorkingDirectory(path string, workingDirectory string) bool {
	if workingDirectory == "" {
		return false
	}
	projectDir := claudeEncodedProjectDirName(filepath.Base(filepath.Dir(path)))
	if projectDir != "" && projectDir == claudeEncodedProjectDirName(workingDirectory) {
		return true
	}
	ranHere := false
	for dir := range claudeRecordedWorkingDirectories(path) {
		// The project directory encodes a directory this very session recorded,
		// so the name is accounted for and names somewhere else: the session
		// has moved on from workingDirectory. No other record changes that, so
		// this ends the read. A record of workingDirectory must not: a later one
		// can still show the move.
		if projectDir != "" && claudeEncodedProjectDirName(dir) == projectDir {
			return false
		}
		ranHere = ranHere || normalizedMetadataPath(dir) == workingDirectory
	}
	return ranHere
}

// claudeRecordedWorkingDirectories yields the distinct `cwd` values a session
// file records, read from its first and last sessionFileScanChunkBytes. A
// relocated session names its new directory from the move onwards, so the two
// ends together cover both the directory the session opened in and the one it
// is using now, however long the transcript in between grew.
func claudeRecordedWorkingDirectories(path string) iter.Seq[string] {
	return jsonStringFieldValuesFromFileEnds(path, "cwd")
}

// claudeEncodedProjectDirName mirrors how Claude Code names the directory a
// session is stored in: every character outside [A-Za-z0-9] becomes "-", so
// `/work/project` lives in `~/.claude/projects/-work-project`. Encoding an
// already-encoded name is a no-op, so the same function normalizes both sides
// of the comparison even if Claude later preserves more characters.
func claudeEncodedProjectDirName(path string) string {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return ""
	}
	return strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			return r
		}
		return '-'
	}, trimmed)
}

func claudeSessionIDFromProjectFile(path string) string {
	if !isClaudeProjectSessionPath(path) {
		return ""
	}
	name := strings.TrimSuffix(filepath.Base(path), ".jsonl")
	if agentIdentityUUIDPattern.MatchString(name) {
		return name
	}
	if sessionID := jsonStringFieldFromFile(path, "sessionId"); agentIdentityUUIDPattern.MatchString(sessionID) {
		return sessionID
	}
	return ""
}

func isClaudeProjectSessionPath(path string) bool {
	normalized := filepath.ToSlash(path)
	configured := filepath.ToSlash(filepath.Join(claudeConfigDirectory(""), "projects")) + "/"
	if !strings.Contains(normalized, "/.claude/projects/") && !strings.HasPrefix(normalized, configured) {
		return false
	}
	return strings.HasSuffix(normalized, ".jsonl")
}

// claudeSessionTitleScan labels a Claude Code session the way the client's
// terminal probe does: an explicit /rename title, else Claude's generated
// title (which its /resume picker shows), else the latest prompt, else the
// first prompt.
type claudeSessionTitleScan struct {
	tail        jsonlTail
	pathChecked time.Time
	customTitle string
	aiTitle     string
	lastPrompt  string
	firstPrompt string
}

func claudeDirectOpenPathIdentity(path string) (string, bool) {
	return claudeSessionIDFromProjectFile(path), false
}

func (scan *claudeSessionTitleScan) readTitle(home, sessionID, _, _ string, now time.Time) string {
	if home == "" {
		return ""
	}
	return scan.title(home, sessionID, now)
}

func (scan *claudeSessionTitleScan) title(home, sessionID string, now time.Time) string {
	// Claude writes a new session's file only after its first prompt, so a
	// miss is retried. A session's file never moves once it exists.
	path := scan.tail.path
	if path == "" && (scan.pathChecked.IsZero() || now.Sub(scan.pathChecked) >= nativeAgentSessionLookupInterval) {
		scan.pathChecked = now
		path = claudeSessionFile(home, sessionID)
	}
	scan.tail.read(path, func() {
		scan.customTitle, scan.aiTitle, scan.lastPrompt, scan.firstPrompt = "", "", "", ""
	}, scan.observe)
	return summarizePiSessionTitle(firstNonEmptyString(
		scan.customTitle, scan.aiTitle, scan.lastPrompt, scan.firstPrompt,
	))
}

func (scan *claudeSessionTitleScan) observe(line []byte, truncated bool) {
	if truncated {
		return
	}
	wantsPrompt := scan.firstPrompt == "" && bytes.Contains(line, []byte(`"user"`))
	if !wantsPrompt &&
		!bytes.Contains(line, []byte(`"customTitle"`)) &&
		!bytes.Contains(line, []byte(`"aiTitle"`)) &&
		!bytes.Contains(line, []byte(`"lastPrompt"`)) {
		return
	}
	var record struct {
		Type        string  `json:"type"`
		CustomTitle *string `json:"customTitle"`
		AITitle     *string `json:"aiTitle"`
		LastPrompt  *string `json:"lastPrompt"`
		IsMeta      bool    `json:"isMeta"`
		Message     *struct {
			Role    string          `json:"role"`
			Content json.RawMessage `json:"content"`
		} `json:"message"`
	}
	if json.Unmarshal(line, &record) != nil {
		return
	}
	// The latest record of each kind wins.
	if record.CustomTitle != nil {
		scan.customTitle = strings.TrimSpace(*record.CustomTitle)
	}
	if record.AITitle != nil {
		scan.aiTitle = strings.TrimSpace(*record.AITitle)
	}
	if record.LastPrompt != nil {
		scan.lastPrompt = strings.TrimSpace(*record.LastPrompt)
	}
	if wantsPrompt && record.Type == "user" && !record.IsMeta &&
		record.Message != nil && record.Message.Role == "user" {
		text := strings.TrimSpace(piUserMessageText(record.Message.Content))
		// Slash commands and harness-injected tags are not what the user
		// asked; tool results carry no text parts.
		if text != "" && !strings.HasPrefix(text, "/") && !strings.HasPrefix(text, "<") {
			scan.firstPrompt = text
		}
	}
}

// claudeSessionFile finds `<id>.jsonl` in Claude's projects: first in the
// directory for the session's usual project, then in any project directory.
func claudeSessionFile(home, sessionID string) string {
	if !safePiSessionIDPattern.MatchString(sessionID) {
		return ""
	}
	root := filepath.Join(claudeConfigDirectory(home), "projects")
	entries, err := os.ReadDir(root)
	if err != nil {
		return ""
	}
	name := sessionID + ".jsonl"
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		candidate := filepath.Join(root, entry.Name(), name)
		if info, err := os.Stat(candidate); err == nil && info.Mode().IsRegular() {
			return candidate
		}
	}
	return ""
}
