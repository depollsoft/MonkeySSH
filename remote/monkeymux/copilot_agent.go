package main

import (
	"bufio"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Copilot CLI moves three rows per plain wheel report and one row when
// Alt (SGR bit 8) is set. Setting Alt on touch-marked SGR reports gives
// touch drags one-row tracking while leaving desktop mouse wheels at
// Copilot's three-row step.
var copilotWheelProfile = &wheelAccelerationProfile{
	touchWheelModifier: 8,
}

func copilotHookIdentity(hook agentHookPayload, identity *agentIdentity) bool {
	if hook.Source != "startup" && hook.Source != "resume" && hook.Source != "new" {
		return false
	}
	identity.ID, identity.File = hook.CopilotSessionID, ""
	return true
}

func copilotPrepareLaunch(ctx *agentLaunchContext) ([]string, []string, error) {
	directory, err := ctx.runtimeDir()
	if err != nil {
		return nil, nil, err
	}
	const plugin = "monkeymux-copilot-plugin"
	hooks := map[string]any{"hooks": map[string]any{"sessionStart": []any{map[string]any{
		"type": "command", "bash": ctx.hookCommand, "powershell": "exit 0", "timeoutSec": 5,
	}}}}
	if _, err := ctx.writeJSON(filepath.Join(plugin, "plugin.json"), map[string]string{"name": "monkeymux-identity", "version": "1.0.0"}); err != nil {
		return nil, nil, err
	}
	if _, err := ctx.writeJSON(filepath.Join(plugin, "hooks", "hooks.json"), hooks); err != nil {
		return nil, nil, err
	}
	prefix := []string{"--plugin-dir", filepath.Join(directory, plugin)}
	if mcpCmd, mcpArgs, ok := ctx.orchestratorMcpCommand(); ok {
		mcpPath, err := ctx.writeHashedJSON("monkeymux-copilot-mcp", map[string]any{
			"mcpServers": map[string]any{
				orchestratorMcpServerName: map[string]any{
					"type":    "local",
					"command": mcpCmd,
					"args":    mcpArgs,
					"tools":   []string{"*"},
				},
			},
		})
		if err != nil {
			return nil, nil, err
		}
		prefix = append(prefix, "--additional-mcp-config", "@"+mcpPath)
	}
	return prefix, ctx.env, nil
}

func copilotSessionExistsInStore(home, id string) bool {
	info, err := os.Stat(filepath.Join(home, ".copilot", "session-state", id))
	return err == nil && info.IsDir()
}

func readCopilotSessionCandidates(home string) []agentSessionCandidate {
	if home == "" {
		return nil
	}
	dirs, _ := filepath.Glob(filepath.Join(home, ".copilot", "session-state", "*"))
	var candidates []agentSessionCandidate
	for _, dir := range dirs {
		info, err := os.Stat(dir)
		if err != nil || !info.IsDir() {
			continue
		}
		eventsPath := filepath.Join(dir, "events.jsonl")
		updated := time.Time{}
		if eventInfo, err := os.Stat(eventsPath); err == nil {
			updated = eventInfo.ModTime()
		}
		candidate := agentSessionCandidate{
			id:      filepath.Base(dir),
			path:    eventsPath,
			cwd:     copilotSessionWorkingDirectory(eventsPath),
			updated: updated,
		}
		// A directory alone confirms a wrapper-assigned ID. PID locks work
		// even before workspace.yaml/events.jsonl have been flushed.
		candidates = append(candidates, candidate)
		locks, _ := filepath.Glob(filepath.Join(dir, "inuse.*.lock"))
		for _, lock := range locks {
			pid := pidFromCopilotLockPath(lock)
			if pid <= 0 {
				continue
			}
			owned := candidate
			owned.ownerPID, owned.created = pid, copilotLockModTime(lock)
			candidates = append(candidates, owned)
		}
	}
	return candidates
}

func copilotForeignOwners(home string) []agentSessionOwner {
	locks, _ := filepath.Glob(filepath.Join(home, ".copilot", "session-state", "*", "inuse.*.lock"))
	owners := make([]agentSessionOwner, 0, len(locks))
	for _, lock := range locks {
		owners = append(owners, agentSessionOwner{
			id:  filepath.Base(filepath.Dir(lock)),
			pid: pidFromCopilotLockPath(lock),
		})
	}
	return owners
}

// copilotRecentSessions lists on-disk copilot sessions with the working
// directory recorded in each session's events log and its last update time.
// It supplements authoritative inuse-lock discovery only with sessions updated
// during the window's current process lifetime.
func copilotRecentSessions() []recentAgentSession {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	var sessions []recentAgentSession
	for _, candidate := range readCopilotSessionCandidates(home) {
		if candidate.ownerPID != 0 || candidate.cwd == "" {
			continue
		}
		sessions = append(sessions, recentAgentSession{candidate.id, candidate.cwd, candidate.updated})
	}
	return sessions
}

// copilotLockModTime reports when a copilot inuse lock was last written, used to
// prefer the freshest session dir when several map to the same pane.
func copilotLockModTime(lock string) time.Time {
	if info, err := os.Stat(lock); err == nil {
		return info.ModTime()
	}
	return time.Time{}
}

func pidFromCopilotLockPath(path string) int {
	name := filepath.Base(path)
	if !strings.HasPrefix(name, "inuse.") || !strings.HasSuffix(name, ".lock") {
		return 0
	}
	pidText := strings.TrimSuffix(strings.TrimPrefix(name, "inuse."), ".lock")
	pid, err := strconv.Atoi(pidText)
	if err != nil {
		return 0
	}
	return pid
}

// copilotSessionWorkingDirectory returns the normalized working directory a
// copilot session started in, read from the session.start event at the head of
// its events log.
func copilotSessionWorkingDirectory(eventsPath string) string {
	file, err := os.Open(eventsPath)
	if err != nil {
		return ""
	}
	defer file.Close()
	reader := bufio.NewReader(file)
	// The cwd is recorded on the session.start event, which heads the log; scan
	// a few lines defensively in case an unrelated event ever comes first.
	for scanned := 0; scanned < 8; scanned++ {
		line, err := reader.ReadString('\n')
		if strings.TrimSpace(line) != "" {
			var raw struct {
				Data struct {
					Context struct {
						Cwd string `json:"cwd"`
					} `json:"context"`
				} `json:"data"`
			}
			if json.Unmarshal([]byte(line), &raw) == nil {
				if cwd := normalizedWorkingDirectory(raw.Data.Context.Cwd); cwd != "" {
					return cwd
				}
			}
		}
		if err != nil {
			break
		}
	}
	return ""
}

// copilotWorkspaceTitle labels a Copilot CLI session by the summary (else the
// name) in its workspace.yaml, as the client's terminal probe does. The file
// is small and rewritten in place, so it is reread whenever it changes.
type copilotWorkspaceTitle struct {
	modTime time.Time
	size    int64
	label   string
}

func (state *copilotWorkspaceTitle) readTitle(home, sessionID, _, _ string, _ time.Time) string {
	if home == "" {
		return ""
	}
	return state.title(home, sessionID)
}

func (state *copilotWorkspaceTitle) title(home, sessionID string) string {
	if !safePiSessionIDPattern.MatchString(sessionID) {
		return ""
	}
	path := filepath.Join(home, ".copilot", "session-state", sessionID, "workspace.yaml")
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		*state = copilotWorkspaceTitle{}
		return ""
	}
	if info.ModTime().Equal(state.modTime) && info.Size() == state.size {
		return state.label
	}
	file, err := os.Open(path)
	if err != nil {
		return state.label
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, copilotWorkspaceLimitBytes))
	if err != nil {
		return state.label
	}
	state.modTime, state.size = info.ModTime(), info.Size()
	state.label = summarizePiSessionTitle(copilotWorkspaceLabel(data))
	return state.label
}

func copilotWorkspaceLabel(data []byte) string {
	for _, line := range strings.Split(string(data), "\n") {
		trimmed := strings.TrimSpace(line)
		for _, key := range []string{"summary:", "name:"} {
			if value, ok := strings.CutPrefix(trimmed, key); ok {
				return unquoteYAMLScalar(strings.TrimSpace(value))
			}
		}
	}
	return ""
}

func unquoteYAMLScalar(value string) string {
	if len(value) >= 2 {
		switch {
		case value[0] == '"' && value[len(value)-1] == '"':
			var decoded string
			if json.Unmarshal([]byte(value), &decoded) == nil {
				return decoded
			}
			return value[1 : len(value)-1]
		case value[0] == '\'' && value[len(value)-1] == '\'':
			return strings.ReplaceAll(value[1:len(value)-1], "''", "'")
		}
	}
	return value
}
