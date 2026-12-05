package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var antigravityWheelProfile = &wheelAccelerationProfile{
	window: 150 * time.Millisecond,
	speed: func(count int) int {
		// Integer square root, bounded by the TUI's maximum speed.
		speed := 1
		for speed < 12 && speed*speed <= count {
			speed++
		}
		return speed
	},
	// agy 1.3+ moves at most a third of its conversation viewport per
	// report (ConversationModel.scrollWheel, still in 1.4.12). The
	// viewport is the pane minus agy's input box and status line, four
	// rows when idle.
	rowCap: func(paneRows int) int {
		return max((paneRows-4)/3, 1)
	},
}

type antigravityHistoryEntry struct {
	conversationID string
	workspace      string
	updatedAt      time.Time
}

func readAntigravityHistoryEntries() []antigravityHistoryEntry {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	file, err := os.Open(filepath.Join(home, ".gemini", "antigravity-cli", "history.jsonl"))
	if err != nil {
		return nil
	}
	defer file.Close()

	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	entries := []antigravityHistoryEntry{}
	for scanner.Scan() {
		var raw struct {
			ConversationID string `json:"conversationId"`
			Workspace      string `json:"workspace"`
			Timestamp      int64  `json:"timestamp"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &raw); err != nil {
			continue
		}
		sessionID := strings.TrimSpace(raw.ConversationID)
		if sessionID == "" {
			continue
		}
		entries = append(entries, antigravityHistoryEntry{
			conversationID: sessionID,
			workspace:      normalizedAgentWorkspacePath(raw.Workspace),
			updatedAt:      unixDatabaseTime(strconv.FormatInt(raw.Timestamp, 10)),
		})
	}
	return entries
}

func readAntigravityConversationCandidates(home string) []agentSessionCandidate {
	root := filepath.Join(home, ".gemini", "antigravity-cli")
	// Read the live database in place, as OpenCode discovery does, so SQLite
	// includes committed WAL rows. Never copy or modify the user's database.
	type summary struct {
		ID         string `json:"conversation_id"`
		Workspaces string `json:"workspace_uris"`
		Parent     string `json:"parent_conversation_id"`
		Depth      int    `json:"nesting_depth"`
	}
	summaries := map[string]summary{}
	db := filepath.Join(root, "conversation_summaries.db")
	if _, err := os.Stat(db); err == nil {
		if sqlite, err := exec.LookPath("sqlite3"); err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), processMetadataTimeout)
			output, err := exec.CommandContext(ctx, sqlite, "-readonly", "-json", db,
				"SELECT conversation_id, workspace_uris, parent_conversation_id, nesting_depth FROM conversation_summaries;").Output()
			cancel()
			var rows []summary
			if err == nil && json.Unmarshal(output, &rows) == nil {
				for _, row := range rows {
					summaries[row.ID] = row
				}
			}
		}
	}
	paths, _ := filepath.Glob(filepath.Join(root, "conversations", "*.db"))
	var candidates []agentSessionCandidate
	for _, path := range paths {
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		id := strings.TrimSuffix(filepath.Base(path), ".db")
		// Without a summary row (sqlite3 missing, query failed, or the row not
		// written yet) nothing proves the conversation is top-level, and a
		// subagent database held open by the pane's tree would otherwise pass
		// as an exact signal. Missing metadata means pending, not top-level.
		row, known := summaries[id]
		if !known || row.Parent != "" || row.Depth > 0 {
			continue
		}
		candidate := agentSessionCandidate{
			id:            id,
			path:          path,
			created:       info.ModTime(),
			updated:       info.ModTime(),
			ownershipPath: filepath.Join(root, "presence", id+".lock"),
		}
		var workspaces []string
		if json.Unmarshal([]byte(row.Workspaces), &workspaces) != nil && row.Workspaces != "" {
			workspaces = []string{row.Workspaces}
		}
		if len(workspaces) == 0 {
			candidates = append(candidates, candidate)
		}
		for _, workspace := range workspaces {
			candidate.cwd = normalizedMetadataPath(normalizedAgentWorkspacePath(workspace))
			candidates = append(candidates, candidate)
		}
	}
	return candidates
}

func readAntigravitySessionCandidates(home string) []agentSessionCandidate {
	if home == "" {
		return nil
	}
	candidates := readAntigravityConversationCandidates(home)
	// history.jsonl contains repeated records. Use the earliest record for each
	// conversation, never its most recent activity as a creation timestamp.
	byID := map[string]agentSessionCandidate{}
	dbs, _ := filepath.Glob(filepath.Join(home, ".gemini", "antigravity-cli", "conversations", "*.db"))
	onDisk := map[string]bool{}
	for _, path := range dbs {
		onDisk[strings.TrimSuffix(filepath.Base(path), ".db")] = true
	}
	for _, entry := range readAntigravityHistoryEntries() {
		if onDisk[entry.conversationID] {
			continue
		}
		prior, ok := byID[entry.conversationID]
		if !ok || entry.updatedAt.Before(prior.created) {
			updated := entry.updatedAt
			if ok && prior.updated.After(updated) {
				updated = prior.updated
			}
			byID[entry.conversationID] = agentSessionCandidate{
				id:      entry.conversationID,
				cwd:     entry.workspace,
				created: entry.updatedAt,
				updated: updated,
			}
		} else if entry.updatedAt.After(prior.updated) {
			prior.updated = entry.updatedAt
			byID[entry.conversationID] = prior
		}
	}
	for _, candidate := range byID {
		candidates = append(candidates, candidate)
	}
	return candidates
}

func antigravityRecentSessions() []recentAgentSession {
	var sessions []recentAgentSession
	for _, entry := range readAntigravityHistoryEntries() {
		sessions = append(sessions, recentAgentSession{entry.conversationID, entry.workspace, entry.updatedAt})
	}
	return sessions
}

func antigravitySessionIDFromOpenPath(home, path string) string {
	root := filepath.Join(home, ".gemini", "antigravity-cli")
	dir, name := filepath.Dir(path), filepath.Base(path)
	if dir == normalizedMetadataPath(filepath.Join(root, "presence")) {
		if id, ok := strings.CutSuffix(name, ".lock"); ok {
			return id
		}
	}
	if dir == normalizedMetadataPath(filepath.Join(root, "conversations")) {
		for _, suffix := range []string{".db", ".db-wal", ".db-shm"} {
			if id, ok := strings.CutSuffix(name, suffix); ok {
				return id
			}
		}
	}
	return ""
}

// antigravityAnnotationTitlePattern finds the title field of an Antigravity
// annotation, a one-message text proto such as `title:"Fix CI"  plan_execute:true`.
var antigravityAnnotationTitlePattern = regexp.MustCompile(`(?:^|\s)title\s*:\s*"((?:\\.|[^"\\])*)"`)

// antigravityConversationTitle labels an Antigravity conversation the way
// agy's conversation picker does: the title agy generates (or the user sets)
// in annotations/<id>.pbtxt, else the conversation's first prompt. agy writes
// the annotation after the first turn and rewrites it in place, so the
// annotation is rechecked on every call while the shared, append-only prompt
// history is read incrementally.
type antigravityConversationTitle struct {
	sessionID   string
	modTime     time.Time
	size        int64
	annotation  string
	history     jsonlTail
	firstPrompt string
}

func (state *antigravityConversationTitle) readTitle(home, sessionID, _, _ string, _ time.Time) string {
	if home == "" {
		return ""
	}
	return state.title(home, sessionID)
}

func (state *antigravityConversationTitle) title(home, sessionID string) string {
	if !agentIdentityUUIDPattern.MatchString(sessionID) {
		*state = antigravityConversationTitle{}
		return ""
	}
	if state.sessionID != sessionID {
		*state = antigravityConversationTitle{sessionID: sessionID}
	}
	root := filepath.Join(home, ".gemini", "antigravity-cli")
	if label := state.annotationTitle(filepath.Join(root, "annotations", sessionID+".pbtxt")); label != "" {
		return label
	}
	state.history.read(filepath.Join(root, "history.jsonl"), func() {
		state.firstPrompt = ""
	}, func(line []byte, truncated bool) {
		if truncated || state.firstPrompt != "" || !bytes.Contains(line, []byte(sessionID)) {
			return
		}
		var entry struct {
			Display        string `json:"display"`
			ConversationID string `json:"conversationId"`
		}
		if json.Unmarshal(line, &entry) != nil || entry.ConversationID != sessionID {
			return
		}
		// Slash commands such as /model are not what the conversation is about.
		if display := strings.TrimSpace(entry.Display); display != "" && !strings.HasPrefix(display, "/") {
			state.firstPrompt = summarizePiSessionTitle(display)
		}
	})
	return state.firstPrompt
}

func (state *antigravityConversationTitle) annotationTitle(path string) string {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		state.modTime, state.size, state.annotation = time.Time{}, 0, ""
		return ""
	}
	if info.ModTime().Equal(state.modTime) && info.Size() == state.size {
		return state.annotation
	}
	file, err := os.Open(path)
	if err != nil {
		return state.annotation
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, copilotWorkspaceLimitBytes))
	if err != nil {
		return state.annotation
	}
	state.modTime, state.size = info.ModTime(), info.Size()
	state.annotation = summarizePiSessionTitle(antigravityAnnotationTitle(data))
	return state.annotation
}

func antigravityAnnotationTitle(data []byte) string {
	match := antigravityAnnotationTitlePattern.FindSubmatch(data)
	if match == nil {
		return ""
	}
	if title, err := strconv.Unquote(`"` + string(match[1]) + `"`); err == nil {
		return title
	}
	return string(match[1])
}
