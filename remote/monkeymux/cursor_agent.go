package main

import (
	"cmp"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"
)

const cursorAgentAcpProviderID = "builtin:cursor-agent-acp"

var errCursorAgentKeychainLocked = errors.New("Cursor Agent login keychain is locked")
var acpRuntimeGOOS = runtime.GOOS
var cursorAgentKeychainProbe = func() int {
	command := exec.Command(
		"/usr/bin/security",
		"find-generic-password",
		"-a", "cursor-user",
		"-s", "cursor-access-token",
		"-g",
	)
	command.Env = slices.Clone(os.Environ())
	if err := command.Run(); err != nil {
		if exitError, ok := err.(*exec.ExitError); ok {
			return exitError.ExitCode()
		}
		return -1
	}
	return 0
}

func cursorAgentAcpPreflight() error {
	if acpRuntimeGOOS != "darwin" ||
		strings.TrimSpace(os.Getenv("CURSOR_API_KEY")) != "" ||
		strings.EqualFold(strings.TrimSpace(os.Getenv("AGENT_CLI_CREDENTIAL_STORE")), "file") {
		return nil
	}
	// macOS `security` status 36 is the same lock state Cursor Agent reports.
	// Output is discarded by exec.Cmd; only this fixed numeric status is used.
	if cursorAgentKeychainProbe() == 36 {
		return &acpProviderPreflightError{err: errCursorAgentKeychainLocked}
	}
	return nil
}

func cursorAgentAuthCommand(args []string) {
	if len(args) != 0 {
		usageAndExit()
	}
	var command *exec.Cmd
	if acpRuntimeGOOS == "darwin" {
		command = exec.Command("/usr/bin/security", "unlock-keychain")
	} else {
		command = exec.Command("cursor-agent", "login")
	}
	command.Stdin = os.Stdin
	command.Stdout = os.Stdout
	command.Stderr = os.Stderr
	command.Env = slices.Clone(os.Environ())
	if err := command.Run(); err != nil {
		if exitError, ok := err.(*exec.ExitError); ok {
			os.Exit(exitError.ExitCode())
		}
		fatal(err)
	}
}

func cursorHookIdentity(hook agentHookPayload, identity *agentIdentity) bool {
	if hook.Event != "sessionStart" || (len(hook.Background) != 0 && string(hook.Background) != "false") {
		return false
	}
	if identity.ID == "" {
		identity.ID = hook.ConversationID
	}
	return true
}

func cursorPrepareLaunch(ctx *agentLaunchContext) ([]string, []string, error) {
	directory, err := ctx.runtimeDir()
	if err != nil {
		return nil, nil, err
	}
	plugin := "monkeymux-cursor-plugin"
	mcpCmd, mcpArgs, hasMcp := ctx.orchestratorMcpCommand()
	var mcpPayload []byte
	if hasMcp {
		mcpDoc := map[string]any{
			"mcpServers": map[string]any{
				orchestratorMcpServerName: map[string]any{
					"command": mcpCmd,
					"args":    mcpArgs,
				},
			},
		}
		mcpPayload, err = json.Marshal(mcpDoc)
		if err != nil {
			return nil, nil, err
		}
		digest := sha256.Sum256(mcpPayload)
		plugin = fmt.Sprintf("monkeymux-cursor-plugin-%x", digest[:8])
	}
	hooks := map[string]any{"version": 1, "hooks": map[string]any{"sessionStart": []any{map[string]any{
		"command": ctx.hookCommand, "timeout": 5,
	}}}}
	if _, err := ctx.writeJSON(filepath.Join(plugin, ".cursor-plugin", "plugin.json"), map[string]string{"name": "monkeymux-identity", "version": "1.0.0"}); err != nil {
		return nil, nil, err
	}
	if _, err := ctx.writeJSON(filepath.Join(plugin, "hooks", "hooks.json"), hooks); err != nil {
		return nil, nil, err
	}
	if hasMcp {
		if _, err := writeAgentLaunchFile(directory, filepath.Join(plugin, ".mcp.json"), string(mcpPayload)+"\n"); err != nil {
			return nil, nil, err
		}
	}
	return []string{"--plugin-dir", filepath.Join(directory, plugin)}, ctx.env, nil
}

func cursorSessionExistsInStore(home, id string) bool {
	return childRegularFileExists(filepath.Join(home, ".cursor", "chats"), filepath.Join(id, "meta.json"))
}

// Cursor persists chats under ~/.cursor/chats/<workspaceHash>/<chatId>/meta.json.
// A fresh `cursor-agent` launch carries no resumable id in its process args.
// Current Cursor Agent writes hasConversation=false even for the chat id owned
// by a live newly-started TUI, so only isSubagent filters out non-root chats.
func readCursorSessionCandidates(home string) []agentSessionCandidate {
	if home == "" {
		return nil
	}
	dirs, _ := filepath.Glob(filepath.Join(home, ".cursor", "chats", "*", "*"))
	var candidates []agentSessionCandidate
	for _, dir := range dirs {
		info, err := os.Stat(dir)
		if err != nil || !info.IsDir() {
			continue
		}
		path := filepath.Join(dir, "meta.json")
		data, err := os.ReadFile(path)
		if os.IsNotExist(err) {
			// Directory creation can precede metadata. It can confirm an
			// assigned ID, but provides no timing/cwd fallback evidence.
			candidates = append(candidates, agentSessionCandidate{id: filepath.Base(dir), path: path})
			continue
		}
		var raw struct {
			Cwd         string `json:"cwd"`
			CreatedAtMs int64  `json:"createdAtMs"`
			UpdatedAtMs int64  `json:"updatedAtMs"`
			IsSubagent  bool   `json:"isSubagent"`
		}
		if err != nil || json.Unmarshal(data, &raw) != nil || raw.IsSubagent {
			continue
		}
		created := time.Time{}
		if raw.CreatedAtMs > 0 {
			created = time.UnixMilli(raw.CreatedAtMs)
		}
		updatedMs := raw.UpdatedAtMs
		if updatedMs == 0 {
			updatedMs = raw.CreatedAtMs
		}
		updated := time.Time{}
		if updatedMs > 0 {
			updated = time.UnixMilli(updatedMs)
		}
		candidates = append(candidates, agentSessionCandidate{
			id:      filepath.Base(dir),
			path:    path,
			cwd:     normalizedMetadataPath(normalizedAgentWorkspacePath(raw.Cwd)),
			created: created,
			updated: updated,
		})
	}
	return candidates
}

func cursorRecentSessions() []recentAgentSession {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	candidates := readCursorSessionCandidates(home)
	sessions := make([]recentAgentSession, 0, len(candidates))
	for _, candidate := range candidates {
		if candidate.id == "" || candidate.updated.IsZero() {
			continue
		}
		sessions = append(sessions, recentAgentSession{candidate.id, candidate.cwd, candidate.updated})
	}
	return sessions
}

func cursorPeriodicSessionFallback(workspace string, processStarted time.Time) string {
	normalizedWorkspace := normalizedMetadataPath(normalizedAgentWorkspacePath(workspace))
	if normalizedWorkspace == "" {
		return ""
	}
	sessions := cursorRecentSessions()
	slices.SortStableFunc(sessions, func(a, b recentAgentSession) int {
		return cmp.Compare(a.updatedAt.UnixNano(), b.updatedAt.UnixNano())
	})
	for i := len(sessions) - 1; i >= 0; i-- {
		if sessions[i].directory == normalizedWorkspace &&
			sessionUpdatedDuringProcess(sessions[i].updatedAt, processStarted) &&
			!agentSessionOwnedElsewhere("cursor-agent", sessions[i].id, nil) {
			return sessions[i].id
		}
	}
	return ""
}

func cursorSessionIDFromOpenPath(home, path string) string {
	root := normalizedMetadataPath(filepath.Join(home, ".cursor", "chats"))
	rel, err := filepath.Rel(root, path)
	parts := strings.Split(filepath.ToSlash(rel), "/")
	if err == nil && len(parts) >= 3 && parts[0] != ".." {
		return parts[1]
	}
	return ""
}
