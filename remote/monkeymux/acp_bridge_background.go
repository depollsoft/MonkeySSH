package main

import (
	"encoding/json"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	acpBackgroundWorkCapability       = "background_work"
	acpBackgroundWorkSnapshotMethod   = "monkeyssh/background_work/snapshot"
	acpBackgroundMaxTrackedCalls      = 256
	acpBackgroundMaxLiveItems         = 64
	acpBackgroundMaxSwarmGroupMembers = 16
	acpBackgroundDefaultWatchTimeout  = 10 * time.Minute
	acpBackgroundMaxResultChars       = 4096
	acpBackgroundMaxTailChars         = 512
	acpBackgroundMaxFieldChars        = 512
	acpBackgroundMaxExitedShellIDs    = 16
	acpBackgroundMaxTerminalIDs       = 8
)

var (
	acpBackgroundIDPattern = regexp.MustCompile(
		`(?i)^\s*(?:command )?running in (?:the )?background with id:\s*([A-Za-z0-9_-]+)`,
	)
	acpCopilotBackgroundStartPattern = regexp.MustCompile(
		`(?i)^\s*<command started in background with shellId:\s*([A-Za-z0-9_-]+)>`,
	)
	acpCopilotDetachedBackgroundStartPattern = regexp.MustCompile(
		`(?i)^\s*<command started in detached background with shellId:\s*([A-Za-z0-9_-]+)>`,
	)
	acpCopilotShellStoppedPattern = regexp.MustCompile(
		`(?i)^\s*<(?:command|shell|powershell) with (?:id|shellId):\s*([A-Za-z0-9_-]+)\s+stopped>`,
	)
	acpCopilotShellExitTailPattern = regexp.MustCompile(
		`(?i)<(?:detached command with )?shellId:\s*([A-Za-z0-9_-]+)\s+(?:completed|exited|finished) with (?:(?:exit )?code\s+-?\d+|signal\s+[A-Za-z0-9_-]+)>\s*$`,
	)
	acpCopilotListExitedShellPattern = regexp.MustCompile(
		`(?i)\bshellId:[ \t]*([A-Za-z0-9_-]+)[,\t ][^\n]*\bstatus:[ \t]*(?:completed|exited|stopped|failed|killed)\b`,
	)
	acpWatchStartedPattern = regexp.MustCompile(
		`(?i)^\s*monitor started \(task ([A-Za-z0-9_-]+)`,
	)
	acpTaskRefPattern = regexp.MustCompile(
		`(?i)\b(?:task|job|shell|timer|schedule)(?:\s+(?:id\s*)?[:#]?\s*|\s*[:#]\s*)([A-Za-z0-9_-]+)`,
	)
	acpStrictTaskRefPattern = regexp.MustCompile(
		`(?i)\b(?:task|job|shell|timer|schedule)(?:\s+id\s*[:#=]?\s*|\s*[:#]\s*)([A-Za-z0-9_-]+)`,
	)
	acpIDParenPattern = regexp.MustCompile(
		`(?i)\((?:id|task|job)\s*[:=]?\s*([A-Za-z0-9_-]+)`,
	)
	// Matched by pattern: an index into a lowercased copy can be past the end of
	// the text, because lowercasing changes the length of some characters.
	acpBackgroundOutputFilePattern = regexp.MustCompile(
		`(?i)output is being written to:`,
	)
	acpExpiresInPattern = regexp.MustCompile(
		`(?i)(?:expires|fires|wake\s*up|wakes?\s*up)\s+in\s+(\d+)\s*(ms|s|sec|secs|seconds?|m|min|mins|minutes?|h|hr|hrs|hours?)\b`,
	)
)

type acpBackgroundKey struct {
	sessionID  string
	toolCallID string
}

type acpBackgroundWatchKey struct {
	sessionID   string
	toolCallID  string
	memberIndex int
}

type acpBackgroundStopKey struct {
	sessionID     string
	toolCallID    string
	stoppedTaskID string
}

func (k acpBackgroundWatchKey) callKey() acpBackgroundKey {
	return acpBackgroundKey{sessionID: k.sessionID, toolCallID: k.toolCallID}
}

type acpBackgroundToolView struct {
	toolCallID           string
	name                 string
	title                string
	kind                 string
	status               string
	input                map[string]any
	hasTerminal          bool
	terminalIDs          []string
	terminalOutput       string
	contentText          string
	contentTail          string
	rawOutputText        string
	rawOutputTail        string
	rawOutputMap         map[string]any
	toolResponse         map[string]any
	exited               bool
	hasShellExit         bool
	exitedShellIDs       []string
	listedExitedShellIDs []string
}

type acpBackgroundCommandItem struct {
	SessionID   string `json:"sessionId"`
	ToolCallID  string `json:"toolCallId"`
	Title       string `json:"title"`
	Description string `json:"description,omitempty"`
	Command     string `json:"command,omitempty"`
	TaskID      string `json:"taskId,omitempty"`
	OutputPath  string `json:"outputPath,omitempty"`
}

type acpBackgroundWatchItem struct {
	SessionID          string `json:"sessionId"`
	ToolCallID         string `json:"toolCallId"`
	MemberIndex        int    `json:"memberIndex,omitempty"`
	TaskID             string `json:"taskId"`
	Kind               string `json:"kind"`
	Lifecycle          string `json:"lifecycle,omitempty"`
	Description        string `json:"description,omitempty"`
	ScheduleExpression string `json:"scheduleExpression,omitempty"`
	StartedAtMs        int64  `json:"startedAtMs"`
	ExpiresAtMs        int64  `json:"expiresAtMs,omitempty"`
	Recurring          bool   `json:"recurring,omitempty"`
}

// acpBackgroundTracker retains live background commands, monitors/watches,
// workflows, and scheduled wakeups observed on a running provider process so
// attaching clients restore them immediately across reconnects and device
// switches. All state stays strictly in memory and is cleared when the
// provider exits.
type acpBackgroundTracker struct {
	calls                 map[acpBackgroundKey]*acpBackgroundToolView
	callOrder             []acpBackgroundKey
	commands              map[acpBackgroundKey]acpBackgroundCommandItem
	commandOrder          []acpBackgroundKey
	watches               map[acpBackgroundWatchKey]acpBackgroundWatchItem
	watchOrder            []acpBackgroundWatchKey
	excludedWatches       map[acpBackgroundWatchKey]struct{}
	excludedWatchOrder    []acpBackgroundWatchKey
	stoppedSpawnCalls     map[acpBackgroundKey]struct{}
	stoppedSpawnCallOrder []acpBackgroundKey
	appliedStopCalls      map[acpBackgroundStopKey]struct{}
	appliedStopCallOrder  []acpBackgroundStopKey
	// exitedTerminals holds display terminals (keyed by session and terminal
	// id) that reported an exit, so a call that names its terminal only after
	// the exit still counts as exited.
	exitedTerminals     map[acpBackgroundKey]struct{}
	exitedTerminalOrder []acpBackgroundKey
}

func (b *acpBridge) sessionInAnyLoadLocked(sessionID string) bool {
	if len(b.loadingSessions) == 0 || sessionID == "" {
		return false
	}
	for _, root := range b.loadingSessions {
		if b.sessionInTreeLocked(sessionID, root) {
			return true
		}
	}
	return false
}

func (b *acpBridge) rootSessionIDLocked(sessionID string) string {
	if index, ok := b.childIndex[sessionID]; ok && b.childAssociations[index].root != "" {
		return b.childAssociations[index].root
	}
	if child := b.rewoundChildren[sessionID]; child.root != "" {
		return child.root
	}
	return sessionID
}

func (b *acpBridge) observeBackgroundUpdateLocked(envelope acpEnvelope, now time.Time) bool {
	if envelope.method != "session/update" || len(envelope.Params) == 0 {
		return false
	}
	var params struct {
		SessionID string `json:"sessionId"`
		Update    struct {
			SessionUpdate string          `json:"sessionUpdate"`
			ToolCallID    string          `json:"toolCallId"`
			Name          *string         `json:"name"`
			Title         *string         `json:"title"`
			Kind          *string         `json:"kind"`
			Status        *string         `json:"status"`
			RawInput      json.RawMessage `json:"rawInput"`
			RawOutput     json.RawMessage `json:"rawOutput"`
			Content       json.RawMessage `json:"content"`
			Meta          map[string]any  `json:"_meta"`
			TerminalID    string          `json:"terminalId"`
			ExitStatus    json.RawMessage `json:"exitStatus"`
		} `json:"update"`
	}
	if json.Unmarshal(envelope.Params, &params) != nil {
		return false
	}
	if !validAcpSessionID(params.SessionID) || b.sessionInAnyLoadLocked(params.SessionID) {
		return false
	}
	switch params.Update.SessionUpdate {
	case "terminal_update":
		// An ACP v2 display terminal reports its end with an `exitStatus`
		// object; `null` clears it and an update without one leaves it.
		// Claude Agent ACP reports a background command's end only this way.
		if params.Update.TerminalID == "" {
			return false
		}
		if string(params.Update.ExitStatus) == "null" {
			b.background.forgetTerminalExit(params.SessionID, params.Update.TerminalID)
			return false
		}
		if !acpJSONObject(params.Update.ExitStatus) {
			return false
		}
		return b.background.observeTerminalExit(params.SessionID, params.Update.TerminalID)
	case "tool_call_content_chunk":
		// ACP v2 can attach a call's display terminal as one content item.
		var item map[string]any
		if params.Update.ToolCallID != "" && json.Unmarshal(params.Update.Content, &item) == nil {
			if itemType, _ := item["type"].(string); itemType == "terminal" {
				terminalID, _ := item["terminalId"].(string)
				return b.background.observeTerminalReference(params.SessionID, params.Update.ToolCallID, terminalID)
			}
		}
		return false
	case "tool_call", "tool_call_update":
	default:
		return false
	}
	var content []map[string]any
	if params.Update.ToolCallID == "" ||
		(len(params.Update.Content) > 0 && json.Unmarshal(params.Update.Content, &content) != nil) {
		return false
	}
	originRoot := b.rootSessionIDLocked(params.SessionID)
	return b.background.observeTool(
		params.SessionID,
		params.Update.ToolCallID,
		params.Update.Name,
		params.Update.Title,
		params.Update.Kind,
		params.Update.Status,
		params.Update.RawInput,
		params.Update.RawOutput,
		content,
		params.Update.Meta,
		now,
		func(itemSessionID string) bool {
			return b.rootSessionIDLocked(itemSessionID) == originRoot
		},
	)
}

func (b *acpBridge) forgetBackgroundWorkLocked() {
	b.background.reset()
}

func (b *acpBridge) primedBackgroundWorkLocked(now time.Time) (acpWireMessage, bool) {
	return b.backgroundWorkSnapshotFrameLocked(now, false)
}

func (b *acpBridge) backgroundWorkSnapshotFrameLocked(now time.Time, includeEmpty bool) (acpWireMessage, bool) {
	commands, watches := b.background.snapshot(now)
	if !includeEmpty && len(commands) == 0 && len(watches) == 0 {
		return acpWireMessage{}, false
	}
	payload, err := json.Marshal(struct {
		Version string `json:"jsonrpc"`
		Method  string `json:"method"`
		Params  struct {
			Commands []acpBackgroundCommandItem `json:"commands"`
			Watches  []acpBackgroundWatchItem   `json:"watches"`
		} `json:"params"`
	}{
		Version: "2.0",
		Method:  acpBackgroundWorkSnapshotMethod,
		Params: struct {
			Commands []acpBackgroundCommandItem `json:"commands"`
			Watches  []acpBackgroundWatchItem   `json:"watches"`
		}{
			Commands: commands,
			Watches:  watches,
		},
	})
	if err != nil {
		return acpWireMessage{}, false
	}
	frame := acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "output",
		BridgeID: b.id,
		Data:     payload,
	}
	if !acpWireFrameFits(frame) {
		return acpWireMessage{}, false
	}
	return frame, true
}

func (t *acpBackgroundTracker) reset() {
	t.calls = nil
	t.callOrder = nil
	t.commands = nil
	t.commandOrder = nil
	t.watches = nil
	t.watchOrder = nil
	t.excludedWatches = nil
	t.excludedWatchOrder = nil
	t.stoppedSpawnCalls = nil
	t.stoppedSpawnCallOrder = nil
	t.appliedStopCalls = nil
	t.appliedStopCallOrder = nil
	t.exitedTerminals = nil
	t.exitedTerminalOrder = nil
}

func (t *acpBackgroundTracker) snapshot(now time.Time) ([]acpBackgroundCommandItem, []acpBackgroundWatchItem) {
	t.pruneExpired(now)
	commands := make([]acpBackgroundCommandItem, 0, len(t.commandOrder))
	for _, key := range t.commandOrder {
		if item, ok := t.commands[key]; ok {
			commands = append(commands, item)
		}
	}
	watches := make([]acpBackgroundWatchItem, 0, len(t.watchOrder))
	for _, key := range t.watchOrder {
		if item, ok := t.watches[key]; ok {
			watches = append(watches, item)
		}
	}
	return commands, watches
}

// acpJSONObject reports whether raw is a JSON object.
func acpJSONObject(raw json.RawMessage) bool {
	var object map[string]json.RawMessage
	return json.Unmarshal(raw, &object) == nil && object != nil
}

// observeTerminalReference records that the tracked call toolCallID of
// sessionID shows the display terminal terminalID, which an ACP v2
// `tool_call_content_chunk` attached to it, and ends its command when that
// terminal already exited.
func (t *acpBackgroundTracker) observeTerminalReference(sessionID, toolCallID, terminalID string) bool {
	view := t.calls[acpBackgroundKey{sessionID: sessionID, toolCallID: toolCallID}]
	if view == nil {
		return false
	}
	view.addTerminal(terminalID)
	if _, exited := t.exitedTerminals[acpBackgroundKey{sessionID: sessionID, toolCallID: terminalID}]; exited {
		return t.observeTerminalExit(sessionID, terminalID)
	}
	return false
}

// showsExitedTerminal reports whether view, a call of sessionID, shows a
// display terminal that already exited.
func (t *acpBackgroundTracker) showsExitedTerminal(sessionID string, view *acpBackgroundToolView) bool {
	ids := view.terminalIDs
	if len(ids) == 0 {
		ids = []string{view.toolCallID}
	}
	for _, id := range ids {
		if _, exited := t.exitedTerminals[acpBackgroundKey{sessionID: sessionID, toolCallID: id}]; exited {
			return true
		}
	}
	return false
}

// recordTerminalExit remembers that the display terminal terminalID of
// sessionID exited, keeping the most recent exits.
func (t *acpBackgroundTracker) recordTerminalExit(sessionID, terminalID string) {
	key := acpBackgroundKey{sessionID: sessionID, toolCallID: terminalID}
	if t.exitedTerminals == nil {
		t.exitedTerminals = make(map[acpBackgroundKey]struct{})
	}
	if _, exists := t.exitedTerminals[key]; exists {
		t.exitedTerminalOrder = slices.DeleteFunc(t.exitedTerminalOrder, func(k acpBackgroundKey) bool { return k == key })
	}
	t.exitedTerminals[key] = struct{}{}
	t.exitedTerminalOrder = append(t.exitedTerminalOrder, key)
	for len(t.exitedTerminalOrder) > acpBackgroundMaxTrackedCalls {
		delete(t.exitedTerminals, t.exitedTerminalOrder[0])
		t.exitedTerminalOrder = t.exitedTerminalOrder[1:]
	}
}

// forgetTerminalExit drops a recorded exit of the display terminal
// terminalID of sessionID, whose exit status was cleared.
func (t *acpBackgroundTracker) forgetTerminalExit(sessionID, terminalID string) {
	key := acpBackgroundKey{sessionID: sessionID, toolCallID: terminalID}
	if _, exists := t.exitedTerminals[key]; exists {
		delete(t.exitedTerminals, key)
		t.exitedTerminalOrder = slices.DeleteFunc(t.exitedTerminalOrder, func(k acpBackgroundKey) bool { return k == key })
	}
}

// observeTerminalExit ends the background commands of sessionID whose call
// shows the display terminal terminalID, which exited. The call keeps the
// exit while it is still running, so the update that completes it later does
// not start the command again. The exit is also remembered for a call that
// names the terminal later.
func (t *acpBackgroundTracker) observeTerminalExit(sessionID, terminalID string) bool {
	t.recordTerminalExit(sessionID, terminalID)
	changed := false
	matched := false
	for _, key := range slices.Clone(t.callOrder) {
		view := t.calls[key]
		if key.sessionID != sessionID || view == nil || !view.showsTerminal(terminalID) {
			continue
		}
		matched = true
		view.exited = true
		if t.removeCommand(key) {
			changed = true
		}
		finished := view.status == "completed" || view.status == "failed" || view.status == "cancelled"
		if finished && !t.hasWatchForCall(key) {
			t.removeCall(key)
		}
	}
	// A command whose call aged out of the tracked calls: its terminal
	// carries the call's id. A call still tracked showed another terminal,
	// so this exit is not its own.
	fallback := acpBackgroundKey{sessionID: sessionID, toolCallID: terminalID}
	if _, tracked := t.calls[fallback]; !matched && !tracked && t.removeCommand(fallback) {
		changed = true
	}
	return changed
}

func (t *acpBackgroundTracker) observeTool(
	sessionID string,
	toolCallID string,
	name *string,
	title *string,
	kind *string,
	status *string,
	rawInput json.RawMessage,
	rawOutput json.RawMessage,
	content []map[string]any,
	meta map[string]any,
	now time.Time,
	sameScope func(itemSessionID string) bool,
) bool {
	changed := t.pruneExpired(now)
	key := acpBackgroundKey{sessionID: sessionID, toolCallID: toolCallID}
	view := t.calls[key]
	var prevCompletedAfterCompletionKeys map[acpBackgroundWatchKey]struct{}
	if view == nil {
		view = &acpBackgroundToolView{toolCallID: toolCallID}
	} else if view.status == "completed" {
		if prevWatches := view.watches(); len(prevWatches) > 0 {
			prevCompletedAfterCompletionKeys = make(map[acpBackgroundWatchKey]struct{}, len(prevWatches))
			for _, prevWatch := range prevWatches {
				if prevWatch.lifecycle == acpWatchAfterCompletion {
					prevCompletedAfterCompletionKeys[acpBackgroundWatchKey{
						sessionID:   sessionID,
						toolCallID:  toolCallID,
						memberIndex: prevWatch.memberIndex,
					}] = struct{}{}
				}
			}
		}
	}
	view.merge(name, title, kind, status, rawInput, rawOutput, content, meta)
	// The terminal this call names may have exited before the call named it.
	if !view.exited && t.showsExitedTerminal(sessionID, view) {
		view.exited = true
	}

	finished := view.status == "completed" || view.status == "failed" || view.status == "cancelled"

	if cmd, ok := view.backgroundCommand(); view.exited || view.isDisqualifiedCommand() || (finished && view.status != "completed") {
		if t.removeCommand(key) {
			changed = true
		}
	} else if ok && view.status == "completed" {
		if t.putCommand(key, acpBackgroundCommandItem{
			SessionID:   sessionID,
			ToolCallID:  toolCallID,
			Title:       acpBoundedText(view.title, "Background command"),
			Description: acpBoundedOptionalText(cmd.description),
			Command:     acpBoundedOptionalText(cmd.command),
			TaskID:      cmd.taskID,
			OutputPath:  acpBoundedOptionalText(cmd.outputPath),
		}) {
			changed = true
		}
	}

	detectedWatches := view.watches()
	if len(detectedWatches) > 0 {
		activeKeys := make(map[acpBackgroundWatchKey]struct{}, len(detectedWatches))
		for _, watch := range detectedWatches {
			watchKey := acpBackgroundWatchKey{
				sessionID:   sessionID,
				toolCallID:  toolCallID,
				memberIndex: watch.memberIndex,
			}
			existing, hasExisting := t.watches[watchKey]
			_, prevCompletedWatch := prevCompletedAfterCompletionKeys[watchKey]
			if watch.lifecycle == acpWatchAfterCompletion &&
				view.status == "completed" &&
				((prevCompletedWatch && !hasExisting) ||
					t.isExcludedWatch(watchKey) ||
					t.isStoppedSpawnCall(key)) {
				// A spawn call that already created this member or was explicitly
				// stopped does not resurrect stopped workers on duplicate updates.
				continue
			}
			watchActive := false
			switch watch.lifecycle {
			case acpWatchWhileRunning:
				watchActive = view.status == "in_progress" || view.status == "paused"
			case acpWatchAfterCompletion:
				watchActive = view.status == "completed"
			default:
				watchActive = view.status == "completed" || view.status == "in_progress" || view.status == "paused"
			}
			if !watchActive {
				if t.removeWatch(watchKey) {
					changed = true
				}
				continue
			}
			activeKeys[watchKey] = struct{}{}
			startedAt := now.UTC()
			if hasExisting && existing.StartedAtMs > 0 {
				startedAt = time.UnixMilli(existing.StartedAtMs).UTC()
			}
			var expiresAtMs int64
			if !watch.persistent {
				switch {
				case watch.scheduledForMs > 0:
					expiresAtMs = watch.scheduledForMs
				case watch.timeout > 0:
					expiresAtMs = startedAt.Add(watch.timeout).UnixMilli()
				case hasExisting && existing.ExpiresAtMs > 0:
					expiresAtMs = existing.ExpiresAtMs
				default:
					expiresAtMs = startedAt.Add(acpBackgroundDefaultWatchTimeout).UnixMilli()
				}
			}
			if expiresAtMs == 0 || now.UTC().UnixMilli() < expiresAtMs {
				desc := acpBoundedOptionalText(watch.description)
				if desc == "" && hasExisting {
					desc = existing.Description
				}
				expr := acpBoundedOptionalText(watch.scheduleExpression)
				if expr == "" && hasExisting {
					expr = existing.ScheduleExpression
				}
				if t.putWatch(watchKey, acpBackgroundWatchItem{
					SessionID:          sessionID,
					ToolCallID:         toolCallID,
					MemberIndex:        watch.memberIndex,
					TaskID:             watch.taskID,
					Kind:               watch.kind,
					Lifecycle:          watch.lifecycle.wireName(),
					Description:        desc,
					ScheduleExpression: expr,
					StartedAtMs:        startedAt.UnixMilli(),
					ExpiresAtMs:        expiresAtMs,
					Recurring:          watch.recurring,
				}) {
					changed = true
				}
			} else if t.removeWatch(watchKey) {
				changed = true
			}
		}
		if t.removeWatchesForCallExcept(key, activeKeys) {
			changed = true
		}
	} else {
		// Retract any provisional watches if the call failed/cancelled or
		// merged metadata disqualified it (for example durable: true or
		// IsDaemon: true).
		if t.removeWatchesForCallExcept(key, nil) {
			changed = true
		}
	}

	if stopped := view.stoppedTaskID(); stopped != "" {
		stopKey := acpBackgroundStopKey{
			sessionID:     sessionID,
			toolCallID:    toolCallID,
			stoppedTaskID: stopped,
		}
		if !t.isAppliedStopCall(stopKey) {
			t.recordAppliedStopCall(stopKey)
			if t.removeByTaskID(stopped, sameScope) {
				changed = true
			}
		}
	}

	for _, exited := range view.exitedCommandTaskIDs() {
		if t.removeCommandByTaskID(exited, sameScope) {
			changed = true
		}
	}

	_, hasCmd := t.commands[key]
	if !finished || hasCmd || t.hasWatchForCall(key) {
		t.putCall(key, view)
	} else {
		t.removeCall(key)
	}
	return changed
}

func (t *acpBackgroundTracker) pruneExpired(now time.Time) bool {
	if len(t.watches) == 0 {
		return false
	}
	nowMs := now.UTC().UnixMilli()
	kept := t.watchOrder[:0]
	pruned := false
	for _, key := range t.watchOrder {
		item, ok := t.watches[key]
		if !ok {
			continue
		}
		if item.ExpiresAtMs > 0 && nowMs >= item.ExpiresAtMs {
			delete(t.watches, key)
			pruned = true
			continue
		}
		kept = append(kept, key)
	}
	t.watchOrder = kept
	return pruned
}

func (t *acpBackgroundTracker) putCall(key acpBackgroundKey, view *acpBackgroundToolView) {
	if t.calls == nil {
		t.calls = make(map[acpBackgroundKey]*acpBackgroundToolView)
	}
	if _, exists := t.calls[key]; exists {
		t.removeCallOrder(key)
	}
	t.calls[key] = view
	t.callOrder = append(t.callOrder, key)
	for len(t.callOrder) > acpBackgroundMaxTrackedCalls {
		oldest := t.callOrder[0]
		t.callOrder = t.callOrder[1:]
		delete(t.calls, oldest)
	}
}

func (t *acpBackgroundTracker) removeCall(key acpBackgroundKey) {
	if _, exists := t.calls[key]; !exists {
		return
	}
	delete(t.calls, key)
	t.removeCallOrder(key)
}

func (t *acpBackgroundTracker) removeCallOrder(key acpBackgroundKey) {
	for i, k := range t.callOrder {
		if k == key {
			t.callOrder = append(t.callOrder[:i], t.callOrder[i+1:]...)
			return
		}
	}
}

func (t *acpBackgroundTracker) putCommand(key acpBackgroundKey, item acpBackgroundCommandItem) bool {
	if t.commands == nil {
		t.commands = make(map[acpBackgroundKey]acpBackgroundCommandItem)
	}
	if prev, exists := t.commands[key]; exists {
		if prev == item {
			return false
		}
		t.removeCommandOrder(key)
	}
	t.commands[key] = item
	t.commandOrder = append(t.commandOrder, key)
	for len(t.commandOrder) > acpBackgroundMaxLiveItems {
		oldest := t.commandOrder[0]
		t.commandOrder = t.commandOrder[1:]
		delete(t.commands, oldest)
	}
	return true
}

func (t *acpBackgroundTracker) removeCommand(key acpBackgroundKey) bool {
	if _, exists := t.commands[key]; !exists {
		return false
	}
	delete(t.commands, key)
	t.removeCommandOrder(key)
	return true
}

func (t *acpBackgroundTracker) removeCommandOrder(key acpBackgroundKey) {
	for i, k := range t.commandOrder {
		if k == key {
			t.commandOrder = append(t.commandOrder[:i], t.commandOrder[i+1:]...)
			return
		}
	}
}

func (t *acpBackgroundTracker) putWatch(key acpBackgroundWatchKey, item acpBackgroundWatchItem) bool {
	if t.watches == nil {
		t.watches = make(map[acpBackgroundWatchKey]acpBackgroundWatchItem)
	}
	if prev, exists := t.watches[key]; exists {
		if prev == item {
			return false
		}
		t.removeWatchOrder(key)
	}
	t.watches[key] = item
	t.watchOrder = append(t.watchOrder, key)
	for len(t.watchOrder) > acpBackgroundMaxLiveItems {
		oldest := t.watchOrder[0]
		t.watchOrder = t.watchOrder[1:]
		delete(t.watches, oldest)
	}
	return true
}

func (t *acpBackgroundTracker) removeWatch(key acpBackgroundWatchKey) bool {
	if _, exists := t.watches[key]; !exists {
		return false
	}
	delete(t.watches, key)
	t.removeWatchOrder(key)
	return true
}

func (t *acpBackgroundTracker) removeWatchOrder(key acpBackgroundWatchKey) {
	for i, k := range t.watchOrder {
		if k == key {
			t.watchOrder = append(t.watchOrder[:i], t.watchOrder[i+1:]...)
			return
		}
	}
}

func (t *acpBackgroundTracker) removeCommandByTaskID(taskID string, sameScope func(itemSessionID string) bool) bool {
	if len(t.commands) == 0 {
		return false
	}
	removed := false
	kept := t.commandOrder[:0]
	for _, key := range t.commandOrder {
		if item, ok := t.commands[key]; ok && item.TaskID == taskID &&
			(sameScope == nil || sameScope(item.SessionID)) {
			delete(t.commands, key)
			if !t.hasWatchForCall(key) {
				t.removeCall(key)
			}
			removed = true
			continue
		}
		kept = append(kept, key)
	}
	t.commandOrder = kept
	return removed
}

func (t *acpBackgroundTracker) hasWatchForCall(baseKey acpBackgroundKey) bool {
	for key := range t.watches {
		if key.sessionID == baseKey.sessionID && key.toolCallID == baseKey.toolCallID {
			return true
		}
	}
	return false
}

func (t *acpBackgroundTracker) removeWatchesForCallExcept(baseKey acpBackgroundKey, keep map[acpBackgroundWatchKey]struct{}) bool {
	if len(t.watches) == 0 {
		return false
	}
	removed := false
	kept := t.watchOrder[:0]
	for _, key := range t.watchOrder {
		if key.sessionID == baseKey.sessionID && key.toolCallID == baseKey.toolCallID {
			if _, ok := keep[key]; !ok {
				delete(t.watches, key)
				removed = true
				continue
			}
		}
		kept = append(kept, key)
	}
	t.watchOrder = kept
	return removed
}

func (t *acpBackgroundTracker) isExcludedWatch(key acpBackgroundWatchKey) bool {
	_, excluded := t.excludedWatches[key]
	return excluded
}

func (t *acpBackgroundTracker) recordExcludedWatch(key acpBackgroundWatchKey) {
	if t.excludedWatches == nil {
		t.excludedWatches = make(map[acpBackgroundWatchKey]struct{})
	}
	if _, exists := t.excludedWatches[key]; exists {
		for i, k := range t.excludedWatchOrder {
			if k == key {
				t.excludedWatchOrder = append(t.excludedWatchOrder[:i], t.excludedWatchOrder[i+1:]...)
				break
			}
		}
	}
	t.excludedWatches[key] = struct{}{}
	t.excludedWatchOrder = append(t.excludedWatchOrder, key)
	for len(t.excludedWatchOrder) > acpBackgroundMaxTrackedCalls {
		oldest := t.excludedWatchOrder[0]
		t.excludedWatchOrder = t.excludedWatchOrder[1:]
		delete(t.excludedWatches, oldest)
	}
}

func (t *acpBackgroundTracker) isStoppedSpawnCall(key acpBackgroundKey) bool {
	_, stopped := t.stoppedSpawnCalls[key]
	return stopped
}

func (t *acpBackgroundTracker) recordStoppedSpawnCall(key acpBackgroundKey) {
	if t.stoppedSpawnCalls == nil {
		t.stoppedSpawnCalls = make(map[acpBackgroundKey]struct{})
	}
	if _, exists := t.stoppedSpawnCalls[key]; exists {
		for i, k := range t.stoppedSpawnCallOrder {
			if k == key {
				t.stoppedSpawnCallOrder = append(t.stoppedSpawnCallOrder[:i], t.stoppedSpawnCallOrder[i+1:]...)
				break
			}
		}
	}
	t.stoppedSpawnCalls[key] = struct{}{}
	t.stoppedSpawnCallOrder = append(t.stoppedSpawnCallOrder, key)
	for len(t.stoppedSpawnCallOrder) > acpBackgroundMaxTrackedCalls {
		oldest := t.stoppedSpawnCallOrder[0]
		t.stoppedSpawnCallOrder = t.stoppedSpawnCallOrder[1:]
		delete(t.stoppedSpawnCalls, oldest)
	}
}

func (t *acpBackgroundTracker) isAppliedStopCall(key acpBackgroundStopKey) bool {
	_, applied := t.appliedStopCalls[key]
	return applied
}

func (t *acpBackgroundTracker) recordAppliedStopCall(key acpBackgroundStopKey) {
	if t.appliedStopCalls == nil {
		t.appliedStopCalls = make(map[acpBackgroundStopKey]struct{})
	}
	if _, exists := t.appliedStopCalls[key]; exists {
		for i, k := range t.appliedStopCallOrder {
			if k == key {
				t.appliedStopCallOrder = append(t.appliedStopCallOrder[:i], t.appliedStopCallOrder[i+1:]...)
				break
			}
		}
	}
	t.appliedStopCalls[key] = struct{}{}
	t.appliedStopCallOrder = append(t.appliedStopCallOrder, key)
	for len(t.appliedStopCallOrder) > acpBackgroundMaxTrackedCalls {
		oldest := t.appliedStopCallOrder[0]
		t.appliedStopCallOrder = t.appliedStopCallOrder[1:]
		delete(t.appliedStopCalls, oldest)
	}
}

func (t *acpBackgroundTracker) removeByTaskID(taskID string, sameScope func(itemSessionID string) bool) bool {
	removed := t.removeCommandByTaskID(taskID, sameScope)
	if len(t.watches) > 0 {
		var affectedBases []acpBackgroundKey
		kept := t.watchOrder[:0]
		for _, key := range t.watchOrder {
			if item, ok := t.watches[key]; ok && acpMatchesStoppedTaskID(item.TaskID, taskID) &&
				(sameScope == nil || sameScope(item.SessionID)) {
				delete(t.watches, key)
				t.recordExcludedWatch(key)
				affectedBases = append(affectedBases, key.callKey())
				removed = true
				continue
			}
			kept = append(kept, key)
		}
		t.watchOrder = kept
		for _, baseKey := range affectedBases {
			if !t.hasWatchForCall(baseKey) {
				t.recordStoppedSpawnCall(baseKey)
				if _, hasCmd := t.commands[baseKey]; !hasCmd {
					t.removeCall(baseKey)
				}
			}
		}
	}
	return removed
}

func acpMatchesStoppedTaskID(itemTaskID, stoppedTaskID string) bool {
	if itemTaskID == stoppedTaskID {
		return true
	}
	if !strings.HasPrefix(stoppedTaskID, "swarm:") {
		return false
	}
	prefix := stoppedTaskID + "-"
	if !strings.HasPrefix(itemTaskID, prefix) {
		return false
	}
	suffix := itemTaskID[len(prefix):]
	if suffix == "" {
		return false
	}
	for i := 0; i < len(suffix); i++ {
		if suffix[i] < '0' || suffix[i] > '9' {
			return false
		}
	}
	return true
}

func (v *acpBackgroundToolView) merge(
	name *string,
	title *string,
	kind *string,
	status *string,
	rawInput json.RawMessage,
	rawOutput json.RawMessage,
	content []map[string]any,
	meta map[string]any,
) {
	if name != nil {
		v.name = *name
	} else if metaName := acpMetaToolName(meta); metaName != "" {
		v.name = metaName
	}
	if title != nil {
		v.title = *title
	}
	if kind != nil {
		v.kind = *kind
	}
	if status != nil {
		v.status = *status
	}
	if len(rawInput) > 0 {
		var parsed map[string]any
		if json.Unmarshal(rawInput, &parsed) == nil && parsed != nil {
			v.input = acpSlimInputMap(parsed)
		}
	}
	if _, ok := meta["terminal_info"].(map[string]any); ok {
		v.hasTerminal = true
	}
	isListShell := v.isListShellTool()
	if !isListShell {
		v.listedExitedShellIDs = nil
	}
	if content != nil {
		var parts []string
		for _, item := range content {
			if itemType, _ := item["type"].(string); itemType == "terminal" {
				terminalID, _ := item["terminalId"].(string)
				v.addTerminal(terminalID)
			} else if itemType == "content" {
				if inner, ok := item["content"].(map[string]any); ok {
					if innerType, _ := inner["type"].(string); innerType == "text" {
						if text, ok := inner["text"].(string); ok {
							parts = append(parts, text)
						}
					}
				}
			}
		}
		joined := strings.Join(parts, "\n")
		if isListShell {
			v.listedExitedShellIDs = acpAppendListedExitedShellIDs(v.listedExitedShellIDs, joined)
		}
		v.contentText = acpHeadText(joined)
		v.contentTail = acpTailText(joined)
	}
	if trimmed := strings.TrimSpace(string(rawOutput)); trimmed != "" && trimmed != "null" {
		rawText := acpRawOutputText(rawOutput)
		if isListShell {
			v.listedExitedShellIDs = acpAppendListedExitedShellIDs(v.listedExitedShellIDs, rawText)
		}
		v.rawOutputText = acpHeadText(rawText)
		v.rawOutputTail = acpTailText(rawText)
		if obj := acpRawOutputMap(rawOutput); obj != nil {
			v.rawOutputMap = obj
		} else {
			v.rawOutputMap = nil
		}
		if hasExit, shellIDs := acpRawOutputShellExits(rawOutput); hasExit {
			v.hasShellExit = true
			v.exited = true
			v.exitedShellIDs = acpMergeUniqueIDs(v.exitedShellIDs, shellIDs)
		}
	}
	if out, ok := meta["terminal_output"].(map[string]any); ok {
		if chunk, ok := out["data"].(string); ok && len(v.terminalOutput) < acpBackgroundMaxResultChars {
			v.terminalOutput = acpHeadText(v.terminalOutput + chunk)
		}
	} else if delta, ok := meta["terminal_output_delta"].(map[string]any); ok {
		if chunk, ok := delta["data"].(string); ok && len(v.terminalOutput) < acpBackgroundMaxResultChars {
			v.terminalOutput = acpHeadText(v.terminalOutput + chunk)
		}
	}
	if resp := acpMetaToolResponse(meta); resp != nil {
		v.toolResponse = resp
	}
	if _, ok := meta["terminal_exit"].(map[string]any); ok {
		v.exited = true
	}
}

// addTerminal records that the call shows a terminal, and which one when
// terminalID names it.
func (v *acpBackgroundToolView) addTerminal(terminalID string) {
	v.hasTerminal = true
	if terminalID != "" && !slices.Contains(v.terminalIDs, terminalID) &&
		len(v.terminalIDs) < acpBackgroundMaxTerminalIDs {
		v.terminalIDs = append(v.terminalIDs, terminalID)
	}
}

// showsTerminal reports whether the call shows the display terminal
// terminalID: its content names that terminal, or, when it names none, the
// terminal carries the call's own id, as Claude Agent ACP names them.
func (v *acpBackgroundToolView) showsTerminal(terminalID string) bool {
	if len(v.terminalIDs) == 0 {
		return v.toolCallID == terminalID
	}
	return slices.Contains(v.terminalIDs, terminalID)
}

type acpBackgroundCommandFacts struct {
	taskID      string
	outputPath  string
	description string
	command     string
}

type acpWatchLifecycle uint8

const (
	acpWatchDetached acpWatchLifecycle = iota
	acpWatchWhileRunning
	acpWatchAfterCompletion
)

func (l acpWatchLifecycle) wireName() string {
	switch l {
	case acpWatchWhileRunning:
		return "while_running"
	case acpWatchAfterCompletion:
		return "after_completion"
	default:
		return ""
	}
}

type acpBackgroundWatchFacts struct {
	taskID             string
	kind               string
	description        string
	scheduleExpression string
	timeout            time.Duration
	scheduledForMs     int64
	persistent         bool
	recurring          bool
	lifecycle          acpWatchLifecycle
	memberIndex        int
}

func (v *acpBackgroundToolView) resultTexts() [3]string {
	return [3]string{v.terminalOutput, v.contentText, v.rawOutputText}
}

func (v *acpBackgroundToolView) joinedResultText() string {
	var parts []string
	for _, text := range v.resultTexts() {
		if text != "" {
			parts = append(parts, text)
		}
	}
	return strings.Join(parts, "\n")
}

func (v *acpBackgroundToolView) leadingMatch(re *regexp.Regexp) []string {
	for _, text := range v.resultTexts() {
		if text == "" {
			continue
		}
		if match := re.FindStringSubmatch(text); len(match) > 0 {
			return match
		}
	}
	return nil
}

func (v *acpBackgroundToolView) responseMap() map[string]any {
	if v.toolResponse != nil {
		return v.toolResponse
	}
	if v.rawOutputMap != nil {
		return v.rawOutputMap
	}
	if parsed := acpParseJSONObject(v.rawOutputText); parsed != nil {
		return parsed
	}
	if parsed := acpParseJSONObject(v.contentText); parsed != nil {
		return parsed
	}
	return nil
}

func (v *acpBackgroundToolView) isCommand() bool {
	return v.kind == "execute" || v.hasTerminal || acpMapString(v.input, "command") != ""
}

func (v *acpBackgroundToolView) isDisqualifiedCommand() bool {
	return acpMapBool(v.input, "detach") ||
		len(v.leadingMatch(acpCopilotDetachedBackgroundStartPattern)) > 0
}

func (v *acpBackgroundToolView) backgroundCommand() (acpBackgroundCommandFacts, bool) {
	if !v.isCommand() || v.isDisqualifiedCommand() {
		return acpBackgroundCommandFacts{}, false
	}
	if _, isWatch := v.watch(); isWatch {
		return acpBackgroundCommandFacts{}, false
	}
	mode := strings.ToLower(strings.TrimSpace(acpMapString(v.input, "mode")))
	flagged := acpMapBool(v.input, "run_in_background") ||
		acpMapBool(v.input, "runInBackground") ||
		mode == "async"
	resp := v.responseMap()
	structuredID := acpMapIdentifier(resp, "backgroundTaskId")
	if structuredID == "" && flagged {
		structuredID = acpFirstIdentifier(resp, "shellId", "shell_id", "taskId", "task_id")
	}
	match := v.leadingMatch(acpBackgroundIDPattern)
	if len(match) == 0 && flagged {
		match = v.leadingMatch(acpCopilotBackgroundStartPattern)
	}
	if !flagged && structuredID == "" && len(match) == 0 {
		return acpBackgroundCommandFacts{}, false
	}
	taskID := structuredID
	if taskID == "" && len(match) > 1 {
		taskID = match[1]
	}
	if taskID == "" && flagged {
		taskID = acpFirstIdentifier(v.input, "shellId", "shell_id")
	}
	outputPath := acpExtractOutputPath(v.joinedResultText())
	if outputPath == "" {
		outputPath = acpMapString(v.toolResponse, "outputFile")
	}
	return acpBackgroundCommandFacts{
		taskID:      taskID,
		outputPath:  outputPath,
		description: strings.TrimSpace(acpMapString(v.input, "description")),
		command:     strings.TrimSpace(acpMapString(v.input, "command")),
	}, true
}

func (v *acpBackgroundToolView) watches() []acpBackgroundWatchFacts {
	if members := v.swarmWatches(); len(members) > 0 {
		return members
	}
	if w, ok := v.monitorWatch(); ok {
		return []acpBackgroundWatchFacts{w}
	}
	if w, ok := v.scheduleWakeupWatch(); ok {
		return []acpBackgroundWatchFacts{w}
	}
	if w, ok := v.cronWatch(); ok {
		return []acpBackgroundWatchFacts{w}
	}
	if w, ok := v.workflowWatch(); ok {
		return []acpBackgroundWatchFacts{w}
	}
	return nil
}

func (v *acpBackgroundToolView) watch() (acpBackgroundWatchFacts, bool) {
	items := v.watches()
	if len(items) == 0 {
		return acpBackgroundWatchFacts{}, false
	}
	return items[0], true
}

func (v *acpBackgroundToolView) monitorWatch() (acpBackgroundWatchFacts, bool) {
	norm := strings.ToLower(strings.TrimSpace(v.name))
	if norm == "swarm_wait" {
		id := strings.TrimSpace(v.toolCallID)
		if id == "" {
			return acpBackgroundWatchFacts{}, false
		}
		mentionsOnly := true
		if b, ok := v.input["mentions_only"].(bool); ok && !b {
			mentionsOnly = false
		}
		if b, ok := v.input["mentionsOnly"].(bool); ok && !b {
			mentionsOnly = false
		}
		desc := "Swarm board"
		if !mentionsOnly {
			desc = "Swarm board updates"
		}
		return acpBackgroundWatchFacts{
			taskID:      id,
			kind:        "monitor",
			description: desc,
			persistent:  true,
			lifecycle:   acpWatchWhileRunning,
		}, true
	}
	trimmedTitle := strings.ToLower(strings.TrimSpace(v.title))
	started := v.leadingMatch(acpWatchStartedPattern)
	isMonitorName := norm == "monitor"
	isMonitorTitle := norm == "" && (trimmedTitle == "monitor" || strings.HasPrefix(trimmedTitle, "monitor:"))
	if !isMonitorName && !isMonitorTitle && len(started) == 0 {
		return acpBackgroundWatchFacts{}, false
	}
	text := v.joinedResultText()
	resp := v.responseMap()
	taskID := acpFirstIdentifier(resp, "taskId", "task_id")
	if taskID == "" && len(started) > 1 {
		taskID = started[1]
	}
	if taskID == "" {
		if m := acpTaskRefPattern.FindStringSubmatch(text); len(m) > 1 {
			taskID = m[1]
		}
	}
	if taskID == "" && (isMonitorName || isMonitorTitle) {
		taskID = strings.TrimSpace(v.toolCallID)
	}
	if taskID == "" {
		return acpBackgroundWatchFacts{}, false
	}
	timeoutMs := acpFirstInt64(v.input, "timeout_ms", "timeoutMs")
	if timeoutMs <= 0 {
		timeoutMs = acpFirstInt64(resp, "timeoutMs")
	}
	var timeout time.Duration
	if timeoutMs > 0 {
		timeout = time.Duration(timeoutMs) * time.Millisecond
	} else {
		timeout = acpParseExpiresIn(text)
	}
	desc := strings.TrimSpace(acpMapString(v.input, "description"))
	if desc == "" {
		desc = strings.TrimSpace(acpMapString(v.input, "command"))
	}
	return acpBackgroundWatchFacts{
		taskID:      taskID,
		kind:        "monitor",
		description: desc,
		timeout:     timeout,
		persistent:  acpMapBool(resp, "persistent") || acpMapBool(v.input, "persistent"),
	}, true
}

func (v *acpBackgroundToolView) scheduleWakeupWatch() (acpBackgroundWatchFacts, bool) {
	norm := strings.ToLower(strings.TrimSpace(v.name))
	isClaudeWakeup := norm == "schedulewakeup" || norm == "schedule_wakeup"
	isGenericSchedule := norm == "schedule"
	if !isClaudeWakeup && !isGenericSchedule {
		return acpBackgroundWatchFacts{}, false
	}
	if isGenericSchedule && (acpMapBool(v.input, "IsDaemon") || acpMapBool(v.input, "isDaemon")) {
		return acpBackgroundWatchFacts{}, false
	}
	resp := v.responseMap()
	cronExpr := strings.TrimSpace(acpFirstString(v.input, "CronExpression", "cronExpression", "cron"))
	if cronExpr == "" {
		cronExpr = strings.TrimSpace(acpMapString(resp, "cron"))
	}
	if isGenericSchedule && cronExpr != "" {
		return acpBackgroundWatchFacts{}, false
	}
	delaySec := acpFirstInt64(v.input, "delaySeconds", "delay_seconds", "DurationSeconds", "durationSeconds")
	if delaySec <= 0 {
		delaySec = acpFirstInt64(resp, "delaySeconds", "delay_seconds")
	}
	scheduledForMs := acpFirstInt64(resp, "scheduledFor", "scheduled_for")
	text := v.joinedResultText()
	var timeout time.Duration
	if delaySec > 0 {
		timeout = time.Duration(delaySec) * time.Second
	} else {
		timeout = acpParseExpiresIn(text)
	}
	if isGenericSchedule && timeout <= 0 && scheduledForMs <= 0 {
		return acpBackgroundWatchFacts{}, false
	}
	structuredTaskID := acpFirstIdentifier(resp, "taskId", "task_id", "TaskId", "id")
	explicitTaskID := structuredTaskID
	if explicitTaskID == "" {
		if m := acpIDParenPattern.FindStringSubmatch(text); len(m) > 1 {
			explicitTaskID = m[1]
		}
	}
	if explicitTaskID == "" {
		pattern := acpTaskRefPattern
		if isGenericSchedule {
			pattern = acpStrictTaskRefPattern
		}
		if m := pattern.FindStringSubmatch(text); len(m) > 1 {
			explicitTaskID = m[1]
		}
	}
	taskID := explicitTaskID
	if taskID == "" {
		taskID = strings.TrimSpace(v.toolCallID)
	}
	if taskID == "" {
		return acpBackgroundWatchFacts{}, false
	}
	desc := strings.TrimSpace(acpFirstString(v.input, "reason", "description", "Prompt", "prompt"))
	lifecycle := acpWatchDetached
	if isGenericSchedule && explicitTaskID == "" && scheduledForMs <= 0 {
		lifecycle = acpWatchWhileRunning
	}
	return acpBackgroundWatchFacts{
		taskID:         taskID,
		kind:           "schedule",
		description:    desc,
		timeout:        timeout,
		scheduledForMs: scheduledForMs,
		lifecycle:      lifecycle,
	}, true
}

func (v *acpBackgroundToolView) swarmWatches() []acpBackgroundWatchFacts {
	if strings.ToLower(strings.TrimSpace(v.name)) != "swarm" {
		return nil
	}
	action := strings.ToLower(strings.TrimSpace(acpFirstString(v.input, "action", "Action")))
	if action != "add" {
		return nil
	}
	workerName := strings.TrimSpace(acpMapString(v.input, "name"))
	if workerName == "" {
		return nil
	}
	tasksCount := acpFirstInt64(v.input, "tasksCount")
	copies := acpFirstInt64(v.input, "n")
	groupCount := int64(1)
	if tasksCount > 1 {
		groupCount = tasksCount
	} else if copies > 1 {
		groupCount = copies
	}
	lowerName := strings.ToLower(workerName)
	if groupCount <= 1 {
		return []acpBackgroundWatchFacts{{
			taskID:      "swarm:" + lowerName,
			kind:        "swarm",
			description: workerName,
			persistent:  true,
			lifecycle:   acpWatchAfterCompletion,
		}}
	}
	if groupCount > acpBackgroundMaxSwarmGroupMembers {
		groupCount = acpBackgroundMaxSwarmGroupMembers
	}
	members := make([]acpBackgroundWatchFacts, 0, groupCount)
	for i := int64(1); i <= groupCount; i++ {
		suffix := strconv.FormatInt(i, 10)
		members = append(members, acpBackgroundWatchFacts{
			taskID:      "swarm:" + lowerName + "-" + suffix,
			kind:        "swarm",
			description: workerName + "-" + suffix,
			persistent:  true,
			lifecycle:   acpWatchAfterCompletion,
			memberIndex: int(i),
		})
	}
	return members
}

func (v *acpBackgroundToolView) cronWatch() (acpBackgroundWatchFacts, bool) {
	norm := strings.ToLower(strings.TrimSpace(v.name))
	isCronCreate := norm == "croncreate" || norm == "cron_create"
	isScheduleCron := norm == "schedule" && strings.TrimSpace(acpFirstString(v.input, "CronExpression", "cronExpression")) != ""
	if !isCronCreate && !isScheduleCron {
		return acpBackgroundWatchFacts{}, false
	}
	resp := v.responseMap()
	if acpMapBool(v.input, "durable") || acpMapBool(resp, "durable") ||
		acpMapBool(v.input, "IsDaemon") || acpMapBool(v.input, "isDaemon") {
		return acpBackgroundWatchFacts{}, false
	}
	cronExpr := strings.TrimSpace(acpFirstString(v.input, "cron", "CronExpression", "cronExpression"))
	if cronExpr == "" {
		cronExpr = strings.TrimSpace(acpMapString(resp, "cron"))
	}
	text := v.joinedResultText()
	structuredTaskID := acpFirstIdentifier(resp, "id", "jobId", "job_id", "taskId", "task_id", "TaskId")
	explicitTaskID := structuredTaskID
	if explicitTaskID == "" {
		if m := acpIDParenPattern.FindStringSubmatch(text); len(m) > 1 {
			explicitTaskID = m[1]
		}
	}
	if explicitTaskID == "" {
		pattern := acpTaskRefPattern
		if isScheduleCron {
			pattern = acpStrictTaskRefPattern
		}
		if m := pattern.FindStringSubmatch(text); len(m) > 1 {
			explicitTaskID = m[1]
		}
	}
	taskID := explicitTaskID
	if taskID == "" {
		taskID = strings.TrimSpace(v.toolCallID)
	}
	if taskID == "" {
		return acpBackgroundWatchFacts{}, false
	}
	recurring := true
	if !isScheduleCron {
		if b, ok := v.input["recurring"].(bool); ok && !b {
			recurring = false
		}
		if b, ok := resp["recurring"].(bool); ok && !b {
			recurring = false
		}
	}
	var timeout time.Duration
	if !recurring {
		timeout = acpParseExpiresIn(text)
	}
	desc := strings.TrimSpace(acpFirstString(v.input, "prompt", "Prompt", "description"))
	lifecycle := acpWatchDetached
	if isScheduleCron && explicitTaskID == "" {
		lifecycle = acpWatchWhileRunning
	}
	return acpBackgroundWatchFacts{
		taskID:             taskID,
		kind:               "cron",
		description:        desc,
		scheduleExpression: cronExpr,
		timeout:            timeout,
		persistent:         recurring || timeout == 0,
		recurring:          recurring,
		lifecycle:          lifecycle,
	}, true
}

func (v *acpBackgroundToolView) workflowWatch() (acpBackgroundWatchFacts, bool) {
	norm := strings.ToLower(strings.TrimSpace(v.name))
	isRunWorkflow := norm == "run_workflow"
	resp := v.responseMap()
	workflowName := strings.TrimSpace(acpFirstString(v.input, "workflow_name", "workflowName"))
	if workflowName == "" {
		workflowName = strings.TrimSpace(acpFirstString(resp, "workflowName", "workflow_name"))
	}
	if norm != "workflow" && !isRunWorkflow && workflowName == "" {
		return acpBackgroundWatchFacts{}, false
	}
	text := v.joinedResultText()
	explicitTaskID := ""
	if !isRunWorkflow {
		explicitTaskID = acpFirstIdentifier(resp, "taskId", "task_id")
		if explicitTaskID == "" {
			if m := acpTaskRefPattern.FindStringSubmatch(text); len(m) > 1 {
				explicitTaskID = m[1]
			}
		}
	}
	taskID := explicitTaskID
	if taskID == "" {
		taskID = strings.TrimSpace(v.toolCallID)
	}
	if taskID == "" {
		return acpBackgroundWatchFacts{}, false
	}
	desc := strings.TrimSpace(acpFirstString(v.input, "Description", "description"))
	if desc == "" {
		desc = workflowName
	}
	if desc == "" {
		desc = acpPathBasename(acpMapString(v.input, "ScriptPath"))
	}
	if desc == "" {
		desc = strings.TrimSpace(v.title)
	}
	lifecycle := acpWatchDetached
	if isRunWorkflow {
		lifecycle = acpWatchWhileRunning
	}
	return acpBackgroundWatchFacts{
		taskID:      taskID,
		kind:        "workflow",
		description: desc,
		persistent:  true,
		lifecycle:   lifecycle,
	}, true
}

func (v *acpBackgroundToolView) stoppedTaskID() string {
	if v.status != "completed" {
		return ""
	}
	norm := strings.ToLower(strings.TrimSpace(v.name))
	normTitle := strings.ToLower(strings.TrimSpace(v.title))
	hasCommand := acpMapString(v.input, "command") != ""
	action := strings.ToLower(strings.TrimSpace(acpFirstString(v.input, "Action", "action")))
	if norm == "swarm" && action == "kill" {
		if target := strings.TrimSpace(acpMapString(v.input, "name")); target != "" {
			return "swarm:" + strings.ToLower(target)
		}
		return ""
	}
	if norm == "post_message" && acpMapBool(v.input, "postDone") {
		return "swarm:monitor"
	}
	stopTool := norm == "taskstop" ||
		norm == "killshell" ||
		norm == "killbash" ||
		norm == "stop_bash" ||
		norm == "stopbash" ||
		norm == "stop_powershell" ||
		norm == "stoppowershell" ||
		norm == "crondelete" ||
		norm == "cron_delete" ||
		(norm == "manage_task" && action == "kill") ||
		(norm == "" && !hasCommand &&
			(normTitle == "stopping shell session" ||
				normTitle == "stopping powershell session" ||
				normTitle == "stop_bash" ||
				normTitle == "stop_powershell"))
	var stoppedMatch []string
	if stopTool {
		stoppedMatch = v.leadingMatch(acpCopilotShellStoppedPattern)
	}
	resp := v.responseMap()
	id := acpFirstIdentifier(resp, "task_id", "taskId", "TaskId", "shell_id", "shellId", "job_id", "jobId", "id")
	if id == "" && len(stoppedMatch) > 1 {
		id = stoppedMatch[1]
	}
	if id == "" && stopTool {
		id = acpFirstIdentifier(v.input, "task_id", "taskId", "TaskId", "shell_id", "shellId", "job_id", "jobId", "id")
	}
	if id == "" {
		return ""
	}
	msg := strings.ToLower(acpMapString(resp, "message"))
	if stopTool || strings.Contains(msg, "stopped") || strings.Contains(msg, "kill") {
		return id
	}
	return ""
}

func (v *acpBackgroundToolView) exitedCommandTaskIDs() []string {
	var ids []string
	seen := make(map[string]struct{})
	add := func(candidate string) {
		candidate = strings.TrimSpace(candidate)
		if candidate == "" {
			return
		}
		if _, dup := seen[candidate]; dup {
			return
		}
		seen[candidate] = struct{}{}
		ids = append(ids, candidate)
	}

	resp := v.responseMap()
	if v.status != "cancelled" {
		for _, shellID := range v.exitedShellIDs {
			add(shellID)
		}
		if v.hasShellExit && len(ids) == 0 {
			fallback := acpFirstIdentifier(resp, "shellId", "shell_id")
			if fallback == "" {
				fallback = acpFirstIdentifier(v.input, "shellId", "shell_id")
			}
			add(fallback)
		}
	}

	norm := strings.ToLower(strings.TrimSpace(v.name))
	normTitle := strings.ToLower(strings.TrimSpace(v.title))
	hasCommand := acpMapString(v.input, "command") != ""
	isReadShellTool := norm == "read_bash" ||
		norm == "readbash" ||
		norm == "read_powershell" ||
		norm == "readpowershell" ||
		(norm == "" && !hasCommand && (normTitle == "read_bash" ||
			normTitle == "read_powershell" ||
			normTitle == "reading shell output" ||
			normTitle == "reading powershell output"))
	if isReadShellTool && (v.status == "completed" || v.status == "failed") {
		expectedShellID := acpFirstIdentifier(v.input, "shellId", "shell_id")
		if expectedShellID == "" {
			expectedShellID = acpFirstIdentifier(resp, "shellId", "shell_id")
		}
		for _, tail := range [3]string{v.contentTail, v.rawOutputTail, acpTailText(v.terminalOutput)} {
			if tail == "" {
				continue
			}
			if m := acpCopilotShellExitTailPattern.FindStringSubmatch(tail); len(m) > 1 {
				if expectedShellID == "" || m[1] == expectedShellID {
					add(m[1])
				}
			}
		}
	}

	if !hasCommand && v.status == "failed" {
		shellID := acpFirstIdentifier(v.input, "shellId", "shell_id")
		if shellID == "" {
			shellID = acpFirstIdentifier(resp, "shellId", "shell_id")
		}
		if shellID != "" {
			msg := acpMapString(resp, "message")
			if msg == "" {
				msg = v.joinedResultText()
			}
			lower := strings.ToLower(msg)
			if strings.Contains(lower, "unknown shell id") ||
				strings.Contains(lower, "not found") ||
				strings.Contains(lower, "no active shell sessions") ||
				strings.Contains(lower, "already exited") ||
				strings.Contains(lower, "already stopped") {
				add(shellID)
			}
		}
	}

	if v.status == "completed" && v.isListShellTool() {
		for _, shellID := range v.listedExitedShellIDs {
			add(shellID)
		}
		for _, m := range acpCopilotListExitedShellPattern.FindAllStringSubmatch(v.joinedResultText(), -1) {
			if len(m) > 1 {
				add(m[1])
			}
		}
	}

	return ids
}

func (v *acpBackgroundToolView) isListShellTool() bool {
	if acpMapString(v.input, "command") != "" {
		return false
	}
	norm := strings.ToLower(strings.TrimSpace(v.name))
	if norm == "list_bash" || norm == "list_powershell" {
		return true
	}
	if norm != "" {
		return false
	}
	normTitle := strings.ToLower(strings.TrimSpace(v.title))
	return normTitle == "list_bash" ||
		normTitle == "list_powershell" ||
		normTitle == "listing shell sessions" ||
		normTitle == "listing powershell sessions"
}

func acpAppendListedExitedShellIDs(existing []string, text string) []string {
	if text == "" {
		return existing
	}
	matches := acpCopilotListExitedShellPattern.FindAllStringSubmatch(text, -1)
	if len(matches) == 0 {
		return existing
	}
	seen := make(map[string]struct{}, len(existing)+len(matches))
	for _, id := range existing {
		seen[id] = struct{}{}
	}
	merged := existing
	for _, m := range matches {
		if len(m) <= 1 {
			continue
		}
		id := strings.TrimSpace(m[1])
		if id == "" {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		merged = append(merged, id)
	}
	return merged
}

// acpProtocolToolMetaKeys are reserved ACP protocol _meta keys that carry
// transport/UI payloads rather than provider-specific metadata namespaces.
// Keep aligned with acpProtocolToolMetaKeys in lib/domain/models/acp_tool_meta.dart.
var acpProtocolToolMetaKeys = map[string]struct{}{
	"ui":                    {},
	"terminal_info":         {},
	"terminal_exit":         {},
	"terminal_output":       {},
	"terminal_output_delta": {},
}

// acpMetaScopes returns top-level meta followed by every non-empty nested
// provider-namespace object in deterministic sorted-key order, skipping
// reserved ACP protocol maps.
func acpMetaScopes(meta map[string]any) []map[string]any {
	if len(meta) == 0 {
		return nil
	}
	var namespaces []string
	for key, value := range meta {
		if _, reserved := acpProtocolToolMetaKeys[key]; reserved {
			continue
		}
		if nested, ok := value.(map[string]any); ok && len(nested) > 0 {
			namespaces = append(namespaces, key)
		}
	}
	slices.Sort(namespaces)
	scopes := make([]map[string]any, 0, 1+len(namespaces))
	scopes = append(scopes, meta)
	for _, namespace := range namespaces {
		scopes = append(scopes, meta[namespace].(map[string]any))
	}
	return scopes
}

func acpMetaToolName(meta map[string]any) string {
	for _, scope := range acpMetaScopes(meta) {
		for _, key := range []string{"toolName", "tool_name"} {
			if text, ok := scope[key].(string); ok {
				if trimmed := strings.TrimSpace(text); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}

func acpMetaToolResponse(meta map[string]any) map[string]any {
	for _, scope := range acpMetaScopes(meta) {
		for _, key := range []string{"toolResponse", "tool_response"} {
			value, ok := scope[key]
			if !ok || value == nil {
				continue
			}
			if resp, ok := value.(map[string]any); ok && resp != nil {
				return acpSlimResponseMap(resp)
			}
			return nil
		}
	}
	return nil
}

// acpMaxParentToolCallIdBytes matches acpMaxParentToolCallIdBytes in
// lib/domain/models/acp_tool_meta.dart.
const acpMaxParentToolCallIdBytes = 256

// acpMetaIsSubagent reports whether an ACP update's _meta marks a subagent
// turn (either via an explicit boolean subagent: true flag or a valid bounded
// parent tool-call/use ID string, at top level or under any non-protocol
// provider namespace).
func acpMetaIsSubagent(meta map[string]any) bool {
	parentKeys := []string{
		"parentToolCallId",
		"parentToolUseId",
		"parent_tool_call_id",
		"parent_tool_use_id",
	}
	for _, scope := range acpMetaScopes(meta) {
		for _, key := range parentKeys {
			text, ok := scope[key].(string)
			if !ok {
				continue
			}
			trimmed := strings.TrimSpace(text)
			if trimmed != "" && len(trimmed) <= acpMaxParentToolCallIdBytes {
				return true
			}
		}
		if flag, ok := scope["subagent"].(bool); ok && flag {
			return true
		}
	}
	return false
}

func acpSlimResponseMap(resp map[string]any) map[string]any {
	slim := make(map[string]any)
	structured, _ := resp["structuredContent"].(map[string]any)
	for _, key := range []string{
		"backgroundTaskId", "outputFile", "taskId", "task_id", "TaskId",
		"id", "jobId", "job_id", "shellId", "shell_id",
		"timeoutMs", "delaySeconds", "delay_seconds",
		"scheduledFor", "scheduled_for", "persistent", "recurring",
		"durable", "cron", "workflowName", "workflow_name", "message",
	} {
		if value, ok := acpSlimValue(resp[key]); ok {
			slim[key] = value
		} else if structured != nil {
			if value, ok := acpSlimValue(structured[key]); ok {
				slim[key] = value
			}
		}
	}
	return slim
}

func acpRawOutputShellExits(raw json.RawMessage) (bool, []string) {
	var obj map[string]any
	if json.Unmarshal(raw, &obj) != nil || obj == nil {
		return false, nil
	}
	contents, ok := obj["contents"].([]any)
	if !ok || len(contents) == 0 {
		return false, nil
	}
	hasExit := false
	var shellIDs []string
	for _, item := range contents {
		entry, ok := item.(map[string]any)
		if !ok {
			continue
		}
		if strings.ToLower(strings.TrimSpace(acpMapString(entry, "type"))) != "shell_exit" {
			continue
		}
		hasExit = true
		id := acpFirstIdentifier(entry, "shellId", "shell_id")
		if id != "" && len(shellIDs) < acpBackgroundMaxExitedShellIDs && !slices.Contains(shellIDs, id) {
			shellIDs = append(shellIDs, id)
		}
	}
	return hasExit, shellIDs
}

func acpMergeUniqueIDs(existing, added []string) []string {
	if len(added) == 0 {
		return existing
	}
	merged := append([]string(nil), existing...)
	for _, id := range added {
		if id == "" || len(merged) >= acpBackgroundMaxExitedShellIDs || slices.Contains(merged, id) {
			continue
		}
		merged = append(merged, id)
	}
	return merged
}

func acpRawOutputMap(raw json.RawMessage) map[string]any {
	var obj map[string]any
	if json.Unmarshal(raw, &obj) != nil || obj == nil {
		return nil
	}
	slim := acpSlimResponseMap(obj)
	if len(slim) == 0 {
		return nil
	}
	return slim
}

func acpSlimInputMap(input map[string]any) map[string]any {
	slim := make(map[string]any)
	for _, key := range []string{
		"run_in_background", "runInBackground", "mode", "detach",
		"description", "command", "timeout_ms", "timeoutMs", "persistent",
		"task_id", "taskId", "TaskId", "shell_id", "shellId",
		"id", "job_id", "jobId",
		"delaySeconds", "delay_seconds", "DurationSeconds", "durationSeconds",
		"reason", "prompt", "Prompt",
		"cron", "CronExpression", "cronExpression", "recurring", "durable",
		"IsDaemon", "isDaemon", "TimerCondition", "timerCondition",
		"workflow_name", "workflowName", "Description", "ScriptPath",
		"Action", "action", "name", "n", "mentions_only", "mentionsOnly",
	} {
		value, ok := acpSlimValue(input[key])
		if !ok {
			switch key {
			case "description", "Description", "command", "reason", "prompt", "Prompt":
				// Clients are shown the start of these, however long they are.
				if text, isText := input[key].(string); isText {
					value, ok = acpBoundedOptionalText(text), true
				}
			}
		}
		if ok {
			slim[key] = value
		}
	}
	if tasks, ok := input["tasks"].([]any); ok && len(tasks) > 0 {
		slim["tasksCount"] = float64(len(tasks))
	}
	if text, ok := input["text"].(string); ok && strings.HasPrefix(strings.ToLower(strings.TrimLeft(text, " \t\r\n")), "[done]") {
		slim["postDone"] = true
	}
	return slim
}

func acpPathBasename(path string) string {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return ""
	}
	slash := strings.LastIndexByte(trimmed, '/')
	backslash := strings.LastIndexByte(trimmed, '\\')
	cut := slash
	if backslash > cut {
		cut = backslash
	}
	if cut >= 0 {
		trimmed = trimmed[cut+1:]
	}
	return strings.TrimSpace(trimmed)
}

func acpSlimValue(value any) (any, bool) {
	switch typed := value.(type) {
	case string:
		if len(typed) <= 1024 {
			return typed, true
		}
	case bool, float64:
		return typed, true
	}
	return nil, false
}

func acpRawOutputText(raw json.RawMessage) string {
	var text string
	if json.Unmarshal(raw, &text) == nil {
		return text
	}
	var items []map[string]any
	if json.Unmarshal(raw, &items) == nil {
		var parts []string
		for _, item := range items {
			if itemType, _ := item["type"].(string); itemType == "text" {
				if t, ok := item["text"].(string); ok {
					parts = append(parts, t)
				}
			}
		}
		return strings.Join(parts, "\n")
	}
	var obj map[string]any
	if json.Unmarshal(raw, &obj) == nil && obj != nil {
		if content := acpMapString(obj, "content"); content != "" {
			return content
		}
		if detailed := acpMapString(obj, "detailedContent"); detailed != "" {
			return detailed
		}
	}
	return ""
}

func acpParseJSONObject(text string) map[string]any {
	trimmed := strings.TrimSpace(text)
	if !strings.HasPrefix(trimmed, "{") || len(trimmed) > acpBackgroundMaxResultChars {
		return nil
	}
	var obj map[string]any
	if json.Unmarshal([]byte(trimmed), &obj) != nil {
		return nil
	}
	return obj
}

func acpHeadText(text string) string {
	if len(text) <= acpBackgroundMaxResultChars {
		return text
	}
	return text[:acpBackgroundMaxResultChars]
}

func acpTailText(text string) string {
	if len(text) <= acpBackgroundMaxTailChars {
		return text
	}
	start := len(text) - acpBackgroundMaxTailChars
	for start < len(text) && !utf8.RuneStart(text[start]) {
		start++
	}
	return text[start:]
}

func acpBoundedOptionalText(text string) string {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return ""
	}
	runes := []rune(trimmed)
	if len(runes) > acpBackgroundMaxFieldChars {
		return string(runes[:acpBackgroundMaxFieldChars-1]) + "…"
	}
	return trimmed
}

func acpBoundedText(text, fallback string) string {
	if bounded := acpBoundedOptionalText(text); bounded != "" {
		return bounded
	}
	return fallback
}

func acpExtractOutputPath(text string) string {
	marker := acpBackgroundOutputFilePattern.FindStringIndex(text)
	if marker == nil {
		return ""
	}
	rest := strings.TrimLeft(text[marker[1]:], " \t")
	if nl := strings.IndexByte(rest, '\n'); nl >= 0 {
		rest = rest[:nl]
	}
	if sentence := strings.Index(rest, ". "); sentence >= 0 {
		rest = rest[:sentence]
	}
	rest = strings.TrimSpace(rest)
	rest = strings.TrimSuffix(rest, ".")
	return rest
}

func acpParseExpiresIn(text string) time.Duration {
	m := acpExpiresInPattern.FindStringSubmatch(text)
	if len(m) < 3 {
		return 0
	}
	n, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil || n <= 0 {
		return 0
	}
	unit := strings.ToLower(m[2])
	switch {
	case unit == "ms":
		return time.Duration(n) * time.Millisecond
	case strings.HasPrefix(unit, "s"):
		return time.Duration(n) * time.Second
	case strings.HasPrefix(unit, "m"):
		return time.Duration(n) * time.Minute
	default:
		return time.Duration(n) * time.Hour
	}
}

func acpMapString(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	s, _ := m[key].(string)
	return s
}

func acpFirstString(m map[string]any, keys ...string) string {
	for _, key := range keys {
		if s := acpMapString(m, key); strings.TrimSpace(s) != "" {
			return s
		}
	}
	return ""
}

func acpMapIdentifier(m map[string]any, key string) string {
	s := strings.TrimSpace(acpMapString(m, key))
	if s == "" || len(s) > 4096 || strings.ContainsRune(s, 0) {
		return ""
	}
	return s
}

func acpFirstIdentifier(m map[string]any, keys ...string) string {
	for _, key := range keys {
		if id := acpMapIdentifier(m, key); id != "" {
			return id
		}
	}
	return ""
}

func acpMapBool(m map[string]any, key string) bool {
	if m == nil {
		return false
	}
	b, _ := m[key].(bool)
	return b
}

func acpFirstInt64(m map[string]any, keys ...string) int64 {
	if m == nil {
		return 0
	}
	for _, key := range keys {
		if f, ok := m[key].(float64); ok && f > 0 {
			return int64(f + 0.5)
		}
	}
	return 0
}
