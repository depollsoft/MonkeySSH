package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// piSessionTitleMaxRunes matches the label length MonkeySSH's session
// picker shows for a Pi session.
const piSessionTitleMaxRunes = 80

// acpBridgeStatusForMetadata is replaced in tests.
var acpBridgeStatusForMetadata = acpBridgeStatus

// piSessionTitleScan reads the label a Pi window shows in client window lists:
// the session's latest explicit name, else its first user prompt. Pi's own
// session picker, pi-acp's session/list, and MonkeySSH's session picker all
// label a Pi session this way, so the window keeps the name the session was
// opened under instead of reading "Pi".
//
// Pi only appends records, so each call reads just the bytes written since the
// previous one. A shorter file or a different path starts over.
type piSessionTitleScan struct {
	tail        jsonlTail
	sawHeader   bool
	valid       bool
	name        string
	firstPrompt string
}

func (scan *piSessionTitleScan) title(path string) string {
	title, _ := scan.titleWithErr(path)
	return title
}

func (scan *piSessionTitleScan) titleWithErr(path string) (string, error) {
	err := scan.tail.readLimit(path, piSessionMetadataRecordLimitBytes, true, func() {
		scan.sawHeader, scan.valid, scan.name, scan.firstPrompt = false, false, "", ""
	}, scan.observe)
	return scan.label(), err
}

func (scan *piSessionTitleScan) observe(line []byte, truncated bool) {
	if !scan.sawHeader {
		scan.sawHeader = true
		var header struct {
			Type string `json:"type"`
		}
		scan.valid = !truncated && json.Unmarshal(line, &header) == nil && header.Type == "session"
		return
	}
	// Oversized records are image or tool payloads. Most records are neither
	// a name nor the first prompt, so skip parsing them.
	if !scan.valid || truncated {
		return
	}
	wantsPrompt := scan.firstPrompt == "" && bytes.Contains(line, []byte(`"user"`))
	if !wantsPrompt && !bytes.Contains(line, []byte("session_info")) {
		return
	}
	var record struct {
		Type    string `json:"type"`
		Name    string `json:"name"`
		Message *struct {
			Role    string          `json:"role"`
			Content json.RawMessage `json:"content"`
		} `json:"message"`
	}
	if json.Unmarshal(line, &record) != nil {
		return
	}
	switch record.Type {
	case "session_info":
		// The latest record wins, and an empty name clears it (see
		// piLatestSessionName).
		scan.name = strings.TrimSpace(record.Name)
	case "message":
		if wantsPrompt && record.Message != nil && record.Message.Role == "user" {
			scan.firstPrompt = piUserMessageText(record.Message.Content)
		}
	}
}

func (scan *piSessionTitleScan) label() string {
	if !scan.valid {
		return ""
	}
	if scan.name != "" {
		return summarizePiSessionTitle(scan.name)
	}
	return summarizePiSessionTitle(scan.firstPrompt)
}

// piSessionTitleReader implements agentSessionTitleReader for both terminal Pi
// windows (given an explicit sessionPath) and native Pi ACP windows (finding
// the session file from sessionID and cwd).
type piSessionTitleReader struct {
	scan        piSessionTitleScan
	sessionID   string
	cwd         string
	resolved    string
	pathChecked time.Time
	lastTitle   string
}

func (reader *piSessionTitleReader) readTitle(_, sessionID, sessionPath, cwd string, now time.Time) string {
	if sessionPath != "" {
		path := ""
		if filepath.IsAbs(sessionPath) && strings.HasSuffix(strings.ToLower(sessionPath), ".jsonl") {
			path = filepath.Clean(sessionPath)
		}
		return reader.scan.title(path)
	}
	if reader.sessionID != sessionID || reader.cwd != cwd {
		reader.sessionID = sessionID
		reader.cwd = cwd
		reader.resolved = ""
		reader.pathChecked = time.Time{}
		reader.lastTitle = ""
	}
	lookedUp := false
	if reader.resolved == "" && (reader.pathChecked.IsZero() || now.Sub(reader.pathChecked) >= nativeAgentSessionLookupInterval) {
		reader.pathChecked = now
		reader.resolved = piSessionFileForSession(cwd, sessionID)
		lookedUp = true
	}
	if reader.resolved == "" {
		if lookedUp {
			reader.lastTitle = ""
		}
		return reader.lastTitle
	}
	title, err := reader.scan.titleWithErr(reader.resolved)
	if err == nil {
		reader.lastTitle = title
		return title
	}
	if errors.Is(err, os.ErrNotExist) {
		reader.resolved = ""
		if !lookedUp {
			reader.pathChecked = now
			reader.resolved = piSessionFileForSession(cwd, sessionID)
			if reader.resolved != "" {
				if movedTitle, movedErr := reader.scan.titleWithErr(reader.resolved); movedErr == nil {
					reader.lastTitle = movedTitle
					return movedTitle
				}
			}
		}
		// Keep the last title until the next scheduled lookup confirms the
		// session file did not merely disappear transiently during a move.
		return reader.lastTitle
	}
	return title
}

// piUserMessageText joins the text parts of a Pi user message the way the
// session picker does. Images and other parts are not part of the label.
func piUserMessageText(content json.RawMessage) string {
	var text string
	if json.Unmarshal(content, &text) == nil {
		return text
	}
	var parts []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(content, &parts) != nil {
		return ""
	}
	texts := make([]string, 0, len(parts))
	for _, part := range parts {
		if part.Type == "text" {
			texts = append(texts, part.Text)
		}
	}
	return strings.Join(texts, " ")
}

func summarizePiSessionTitle(text string) string {
	collapsed := []rune(strings.Join(strings.Fields(text), " "))
	if len(collapsed) <= piSessionTitleMaxRunes {
		return string(collapsed)
	}
	return string(collapsed[:piSessionTitleMaxRunes-3]) + "..."
}

func piSessionFileForSession(cwd, sessionID string) string {
	sessionID = strings.TrimSpace(sessionID)
	if !safePiSessionIDPattern.MatchString(sessionID) {
		return ""
	}
	root := piSessionRootForWorkingDirectory(cwd)
	if root == "" {
		return ""
	}
	directories := []string{root}
	if bucket := piEncodedSessionDirName(cwd); bucket != "" {
		directories = append(directories, filepath.Join(root, bucket))
	}
	suffix := "_" + sessionID + ".jsonl"
	match := ""
	for _, directory := range directories {
		entries, err := os.ReadDir(directory)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if entry.IsDir() || !strings.HasSuffix(entry.Name(), suffix) {
				continue
			}
			if match != "" {
				return ""
			}
			match = filepath.Join(directory, entry.Name())
		}
	}
	return match
}

// nativePiSessionPath finds the session file behind a native Pi window. Its
// ACP bridge reports pi-acp's session id, which is Pi's own session id, and Pi
// names that session's file `<timestamp>_<id>.jsonl`. By default the file sits
// in the bucket for the session's cwd; a configured session directory holds it
// directly. Both places are searched and the id must match exactly one file.
func nativePiSessionPath(bridgeID string) string {
	path, _ := nativePiSessionMetadata(bridgeID)
	return path
}

func nativePiSessionMetadata(bridgeID string) (path, title string) {
	if !validAcpBridgeID(bridgeID) {
		return "", ""
	}
	info, err := acpBridgeStatusForMetadata(bridgeID)
	if err != nil {
		return "", ""
	}
	title = summarizePiSessionTitle(info.SessionTitle)
	return piSessionFileForSession(info.Cwd, info.SessionID), title
}
