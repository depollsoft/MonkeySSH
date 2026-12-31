package main

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

func codexGracefulShutdown(window *muxWindow) func(time.Time) {
	process, ok := window.proc.(interface {
		shutdownCodex(*muxWindow, time.Time)
	})
	if !ok {
		return nil
	}
	return func(deadline time.Time) {
		process.shutdownCodex(window, deadline)
	}
}

func codexSessionIDFromOpenPath(_, path string) string {
	return codexSessionIDFromRolloutFile(path)
}

func codexDirectOpenPathIdentity(path string) (string, bool) {
	return codexSessionIDFromRolloutFile(path), false
}

func codexHookIdentity(hook agentHookPayload, _ *agentIdentity) bool {
	// /clear and /fork (Codex 0.155+) start a new thread in the same
	// pane. compact keeps the thread, so it carries nothing new.
	// Subagents report SubagentStart, not SessionStart.
	if hook.Event != "SessionStart" {
		return false
	}
	switch hook.Source {
	case "startup", "resume", "clear", "fork":
		return true
	}
	return false
}

// codexNoDaemonAutoStartConfig keeps Codex 0.157+ from warning "Running
// without the shared background server" in every wrapped window. The hook
// overrides below are -c flags, and any -c flag makes Codex run embedded,
// which the identity hook needs anyway: it reads the pane's environment.
// Codex warns about that only while daemon auto-start is on. `--no-daemon`
// would also silence it, but Codex before 0.156 rejects the flag, while
// older releases ignore an unknown feature key.
const codexNoDaemonAutoStartConfig = "features.daemon_auto_start=false"

// codexIdentityHookTimeoutSec is the hook timeout written into the -c hooks
// override. The trust hash covers it, so both come from this one constant.
const codexIdentityHookTimeoutSec = 5

func codexPrepareLaunch(ctx *agentLaunchContext) ([]string, []string, error) {
	prefix := []string{
		"-c", codexIdentityHookConfig(ctx.hookCommand),
		"-c", codexIdentityHookTrustConfig(ctx.hookCommand),
		"-c", codexNoDaemonAutoStartConfig,
	}
	bundle := ctx.customInstructions()
	if mcpArgs, ok := ctx.codexOrchestratorMcpArgs(); ok {
		prefix = append(prefix, mcpArgs...)
		bundle = bundle.withTerminalTaskStatus(ctx.env)
	}
	if instArgs := codexCustomInstructionsArgs(bundle, ctx.args, ctx.env, ctx.effectiveCwd()); len(instArgs) > 0 {
		prefix = append(prefix, instArgs...)
	}
	return prefix, ctx.env, nil
}

func codexIdentityHookConfig(command string) string {
	// TOML basic strings share these escapes with JSON, but not Go's \xNN.
	escaped := strings.NewReplacer("\\", "\\\\", "\"", "\\\"", "\n", "\\n", "\r", "\\r", "\t", "\\t", "\b", "\\b", "\f", "\\f").Replace(command)
	return `hooks.SessionStart=[{hooks=[{type="command",command="` + escaped + `",timeout=` + strconv.Itoa(codexIdentityHookTimeoutSec) + `}]}]`
}

// codexIdentityHookTrustedHash reproduces Codex's hook trust identity
// (codex-rs/hooks/src/engine/discovery.rs hook_hash and
// config/src/fingerprint.rs version_for_toml): the sha256 of the compact,
// recursively key-sorted JSON of the normalised SessionStart handler. Unset
// fields (matcher, commandWindows, statusMessage, additionalContextLimit) are
// omitted, exactly as Codex omits them before hashing.
func codexIdentityHookTrustedHash(command string, timeoutSec int) string {
	var quoted strings.Builder
	encoder := json.NewEncoder(&quoted)
	encoder.SetEscapeHTML(false) // serde_json never escapes <, > or &.
	if err := encoder.Encode(command); err != nil {
		return ""
	}
	identity := `{"event_name":"session_start","hooks":[{"async":false,"command":` +
		strings.TrimSpace(quoted.String()) + `,"timeout":` + strconv.Itoa(timeoutSec) + `,"type":"command"}]}`
	return fmt.Sprintf("sha256:%x", sha256.Sum256([]byte(identity)))
}

// codexIdentityHookTrustConfig pre-trusts exactly the MonkeyMux identity hook
// for this launch, so Codex neither shows "Hooks need review" nor needs
// --dangerously-bypass-hook-trust (which would also bypass review for every
// other hook). Codex merges hooks.state from the session-flags layer. The
// value is an inline table because Codex's -c key parser splits on every dot
// and the state key itself contains "config.toml".
func codexIdentityHookTrustConfig(command string) string {
	return `hooks.state={"/<session-flags>/config.toml:session_start:0:0"={trusted_hash="` +
		codexIdentityHookTrustedHash(command, codexIdentityHookTimeoutSec) + `"}}`
}

func codexHomeDirectory(home string) string {
	if configured := strings.TrimSpace(os.Getenv("CODEX_HOME")); configured != "" {
		return configured
	}
	return filepath.Join(home, ".codex")
}

func codexSessionsDirectory(home string) string {
	if configured := strings.TrimSpace(os.Getenv("CODEX_HOME")); configured != "" {
		return filepath.Join(configured, "sessions")
	}
	if home == "" {
		var err error
		home, err = os.UserHomeDir()
		if err != nil || home == "" {
			return ""
		}
	}
	return filepath.Join(home, ".codex", "sessions")
}

const (
	codexRecentSessionsLimit      = 30
	codexRecentSessionsInspectCap = 60
)

var decodeCodexRolloutFile = defaultDecodeCodexRolloutFile

func defaultDecodeCodexRolloutFile(path string) (string, string) {
	return codexSessionIDFromRolloutFile(path), normalizedMetadataPath(codexRolloutWorkingDirectory(path))
}

func readCodexSessionCandidates(home string) []agentSessionCandidate {
	root := codexSessionsDirectory(home)
	if root == "" {
		return nil
	}
	return readCachedSessionFiles(root, 0, isCodexRolloutPath, func(path string) (string, string) {
		return decodeCodexRolloutFile(path)
	})
}

func codexRecentSessions() []recentAgentSession {
	home, _ := os.UserHomeDir()
	root := codexSessionsDirectory(home)
	if root == "" {
		return nil
	}
	type rolloutFile struct {
		path string
		info os.FileInfo
	}
	var files []rolloutFile
	_ = filepath.WalkDir(root, func(path string, entry os.DirEntry, err error) error {
		if err != nil || entry == nil || entry.IsDir() || !isCodexRolloutPath(path) {
			return nil
		}
		info, statErr := os.Stat(path)
		if statErr != nil || !info.Mode().IsRegular() {
			return nil
		}
		files = append(files, rolloutFile{path: path, info: info})
		return nil
	})
	slices.SortFunc(files, func(a, b rolloutFile) int {
		return cmp.Or(b.info.ModTime().Compare(a.info.ModTime()), cmp.Compare(a.path, b.path))
	})
	agentSessionFileCache.Lock()
	cached := agentSessionFileCache.roots[root]
	agentSessionFileCache.Unlock()
	sessions := make([]recentAgentSession, 0, min(len(files), codexRecentSessionsLimit))
	inspected := 0
	for _, file := range files {
		if len(sessions) >= codexRecentSessionsLimit || inspected >= codexRecentSessionsInspectCap {
			break
		}
		inspected++
		var id, cwd string
		if meta, ok := cached[file.path]; ok &&
			os.SameFile(meta.info, file.info) &&
			meta.info.Size() == file.info.Size() &&
			meta.info.ModTime().Equal(file.info.ModTime()) {
			id, cwd = meta.id, meta.cwd
		} else {
			id, cwd = decodeCodexRolloutFile(file.path)
		}
		if id != "" {
			sessions = append(sessions, recentAgentSession{id, cwd, file.info.ModTime()})
		}
	}
	return sessions
}

func codexRolloutWorkingDirectory(path string) string {
	if !isCodexRolloutPath(path) {
		return ""
	}
	return jsonStringFieldFromFile(path, "cwd")
}

func codexSessionIDFromRolloutFile(path string) string {
	if !isCodexRolloutPath(path) {
		return ""
	}
	if sessionID := codexSessionIDFromRolloutName(filepath.Base(path)); sessionID != "" {
		return sessionID
	}
	if sessionID := jsonStringFieldFromFile(path, "id"); sessionID != "" {
		return sessionID
	}
	return ""
}

func isCodexRolloutPath(path string) bool {
	name := filepath.Base(path)
	if !strings.HasPrefix(name, "rollout-") || !strings.HasSuffix(name, ".jsonl") {
		return false
	}
	normalized := filepath.ToSlash(path)
	if strings.Contains(normalized, "/.codex/sessions/") {
		return true
	}
	if sessionsDir := codexSessionsDirectory(""); sessionsDir != "" {
		within := func(base, target string) bool {
			if base == "" || target == "" {
				return false
			}
			rel, err := filepath.Rel(base, target)
			return err == nil && rel != "." && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
		}
		if within(sessionsDir, path) {
			return true
		}
		resolvedDir := normalizedWorkingDirectory(filepath.Dir(path))
		if resolvedDir != "" && within(normalizedWorkingDirectory(sessionsDir), filepath.Join(resolvedDir, name)) {
			return true
		}
	}
	return false
}

func codexSessionIDFromRolloutName(name string) string {
	match := codexSessionIDPattern.FindStringSubmatch(name)
	if len(match) > 1 {
		return match[1]
	}
	return ""
}

// codexSessionTitleScan labels a Codex session by its thread name from
// session_index.jsonl, as the client's terminal probe does, else by its first
// prompt.
type codexSessionTitleScan struct {
	index        jsonlTail
	rollout      jsonlTail
	rolloutPath  string
	searchedAt   time.Time
	sessionID    string
	threadName   string
	firstMessage string
}

func (scan *codexSessionTitleScan) readTitle(home, sessionID, _, _ string, now time.Time) string {
	if home == "" && strings.TrimSpace(os.Getenv("CODEX_HOME")) == "" {
		return ""
	}
	return scan.title(codexHomeDirectory(home), sessionID, now)
}

func (scan *codexSessionTitleScan) title(codexHome, sessionID string, now time.Time) string {
	if scan.sessionID != sessionID {
		*scan = codexSessionTitleScan{sessionID: sessionID}
	}
	scan.index.read(filepath.Join(codexHome, "session_index.jsonl"), func() {
		scan.threadName = ""
	}, scan.observeIndex)
	if scan.threadName == "" {
		// The rollout path never changes once found; a new session's file
		// may not exist until its first turn, so a miss is retried.
		if scan.rolloutPath == "" && now.Sub(scan.searchedAt) >= nativeAgentSessionLookupInterval {
			scan.searchedAt = now
			scan.rolloutPath = codexRolloutFile(codexHome, sessionID)
		}
		if scan.firstMessage == "" && scan.rolloutPath != "" {
			scan.rollout.read(scan.rolloutPath, func() { scan.firstMessage = "" }, scan.observeRollout)
		}
	}
	return summarizePiSessionTitle(firstNonEmptyString(scan.threadName, scan.firstMessage))
}

func (scan *codexSessionTitleScan) observeIndex(line []byte, truncated bool) {
	if truncated || !bytes.Contains(line, []byte(scan.sessionID)) {
		return
	}
	var entry struct {
		ID         string `json:"id"`
		ThreadName string `json:"thread_name"`
	}
	if json.Unmarshal(line, &entry) == nil && entry.ID == scan.sessionID {
		// The index is appended to on every rename; the latest entry wins.
		scan.threadName = strings.TrimSpace(entry.ThreadName)
	}
}

func (scan *codexSessionTitleScan) observeRollout(line []byte, truncated bool) {
	if truncated || scan.firstMessage != "" || !bytes.Contains(line, []byte(`"user`)) {
		return
	}
	var record struct {
		Type    string `json:"type"`
		Payload struct {
			Type    string `json:"type"`
			Message string `json:"message"`
			Role    string `json:"role"`
			Content []struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"content"`
		} `json:"payload"`
	}
	if json.Unmarshal(line, &record) != nil {
		return
	}
	switch {
	case record.Type == "event_msg" && record.Payload.Type == "user_message":
		// Codex before 0.160 logged each prompt as an event.
		scan.firstMessage = strings.TrimSpace(record.Payload.Message)
	case record.Type == "response_item" && record.Payload.Type == "message" && record.Payload.Role == "user":
		// Codex sends AGENTS.md, the environment, and skills as user
		// messages ahead of the prompt.
		for _, part := range record.Payload.Content {
			text := strings.TrimSpace(part.Text)
			if part.Type != "input_text" || text == "" || isCodexInjectedContext(text) {
				continue
			}
			scan.firstMessage = text
			return
		}
	}
}

// codexInjectedContextPrefixes open the user-role text Codex adds itself:
// instructions, environment, plugins, skills, review results, and the
// wrappers around an attached image. A prompt that merely starts with markup
// is still the user's.
var codexInjectedContextPrefixes = []string{
	"# AGENTS.md instructions",
	"<environment_context>",
	"<user_instructions>",
	"<recommended_plugins>",
	"<skill>",
	"<user_action>",
	"<user_shell_command>",
	"<turn_aborted>",
	"<subagent_notification>",
	"<image ",
	"<image>",
	"</image>",
}

func isCodexInjectedContext(text string) bool {
	for _, prefix := range codexInjectedContextPrefixes {
		if strings.HasPrefix(text, prefix) {
			return true
		}
	}
	return false
}

// codexRolloutFile finds `rollout-*-<id>.jsonl` under sessions/YYYY/MM/DD,
// newest day first, since a live native session is usually recent.
func codexRolloutFile(codexHome, sessionID string) string {
	if !safePiSessionIDPattern.MatchString(sessionID) {
		return ""
	}
	suffix := "-" + sessionID + ".jsonl"
	var search func(directory string, depth int) string
	search = func(directory string, depth int) string {
		entries, err := os.ReadDir(directory)
		if err != nil {
			return ""
		}
		if depth == 3 {
			for _, entry := range entries {
				name := entry.Name()
				if !entry.IsDir() && strings.HasPrefix(name, "rollout-") && strings.HasSuffix(name, suffix) {
					return filepath.Join(directory, name)
				}
			}
			return ""
		}
		slices.SortFunc(entries, func(a, b os.DirEntry) int { return cmp.Compare(b.Name(), a.Name()) })
		for _, entry := range entries {
			if !entry.IsDir() {
				continue
			}
			if match := search(filepath.Join(directory, entry.Name()), depth+1); match != "" {
				return match
			}
		}
		return ""
	}
	return search(filepath.Join(codexHome, "sessions"), 0)
}
