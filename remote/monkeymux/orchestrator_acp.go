package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"slices"
	"sort"
	"strings"
	"sync/atomic"
	"time"
)

const (
	acpOrchestratorTranscriptCommand   = "orchestrator_transcript"
	acpOrchestratorPromptCommand       = "orchestrator_prompt"
	acpOrchestratorCancelCommand       = "orchestrator_cancel"
	acpOrchestratorConfigureCommand    = "orchestrator_configure"
	acpOrchestratorInitSessionCommand  = "orchestrator_init_session"
	acpOrchestratorWatchCommand        = "orchestrator_watch"
	acpOrchestratorResolveScopeCommand = "orchestrator_resolve_scope"

	orchestratorAcpMaxTranscriptEntries = 200
	orchestratorAcpMaxTranscriptChars   = 64 * 1024
	orchestratorAcpMaxPromptWaitSeconds = 60
	orchestratorAcpMaxPromptBytes       = 256 * 1024
	orchestratorAcpMaxPendingSummary    = 512
	orchestratorMaxScopesPerBridge      = 64
)

type acpOrchestratorTranscriptRequest struct {
	MaxEntries   int    `json:"maxEntries,omitempty"`
	MaxChars     int    `json:"maxChars,omitempty"`
	SinceSeq     uint64 `json:"sinceSeq,omitempty"`
	SinceSerial  uint64 `json:"sinceSerial,omitempty"`
	HasSince     bool   `json:"hasSince,omitempty"`
	MetadataOnly bool   `json:"metadataOnly,omitempty"`
	SessionScope string `json:"sessionScope,omitempty"`
}

type acpOrchestratorTranscriptItem struct {
	Role      string `json:"role"`
	Kind      string `json:"kind"`
	SessionID string `json:"sessionId,omitempty"`
	Title     string `json:"title,omitempty"`
	Status    string `json:"status,omitempty"`
	Text      string `json:"text,omitempty"`
	Seq       uint64 `json:"seq,omitempty"`
}

type orchestratorAcpPermissionOption struct {
	OptionID string `json:"optionId"`
	Name     string `json:"name,omitempty"`
	Kind     string `json:"kind,omitempty"`
}

type orchestratorAcpElicitationField struct {
	Name        string `json:"name"`
	Type        string `json:"type,omitempty"`
	Title       string `json:"title,omitempty"`
	Description string `json:"description,omitempty"`
	Required    bool   `json:"required,omitempty"`
}

type orchestratorAcpPendingRequest struct {
	RequestID  string                            `json:"requestId"`
	Kind       string                            `json:"kind"` // "permission" or "input"
	SessionID  string                            `json:"sessionId,omitempty"`
	ToolCallID string                            `json:"toolCallId,omitempty"`
	Title      string                            `json:"title,omitempty"`
	ToolKind   string                            `json:"toolKind,omitempty"`
	Summary    string                            `json:"summary,omitempty"`
	Options    []orchestratorAcpPermissionOption `json:"options,omitempty"`
	Message    string                            `json:"message,omitempty"`
	Mode       string                            `json:"mode,omitempty"`
	URL        string                            `json:"url,omitempty"`
	Fields     []orchestratorAcpElicitationField `json:"fields,omitempty"`
}

type orchestratorAcpOptionChoice struct {
	ID    string `json:"id"`
	Name  string `json:"name,omitempty"`
	Group string `json:"group,omitempty"`
}

type orchestratorAcpConfigOptionInfo struct {
	ID           string                        `json:"id"`
	Name         string                        `json:"name,omitempty"`
	Category     string                        `json:"category,omitempty"`
	Kind         string                        `json:"kind"` // "select" or "boolean"
	CurrentValue any                           `json:"currentValue,omitempty"`
	Options      []orchestratorAcpOptionChoice `json:"options,omitempty"`
}

type orchestratorAcpOptionsSnapshot struct {
	Model                  string                            `json:"model,omitempty"`
	AvailableModels        []orchestratorAcpOptionChoice     `json:"availableModels,omitempty"`
	Mode                   string                            `json:"mode,omitempty"`
	AvailableModes         []orchestratorAcpOptionChoice     `json:"availableModes,omitempty"`
	ThoughtLevel           string                            `json:"thoughtLevel,omitempty"`
	AvailableThoughtLevels []orchestratorAcpOptionChoice     `json:"availableThoughtLevels,omitempty"`
	ConfigOptions          []orchestratorAcpConfigOptionInfo `json:"configOptions,omitempty"`
}

type orchestratorAcpSubagentInfo struct {
	SessionID   string `json:"sessionId"`
	ParentID    string `json:"parentSessionId,omitempty"`
	Title       string `json:"title,omitempty"`
	Description string `json:"description,omitempty"`
	State       string `json:"state,omitempty"`
	Active      bool   `json:"active"`
}

type acpOrchestratorTranscriptResponse struct {
	PendingRecoveryMode string                          `json:"pendingRecoveryMode,omitempty"`
	Bridge              acpBridgeInfo                   `json:"bridge"`
	Items               []acpOrchestratorTranscriptItem `json:"items,omitempty"`
	Truncated           bool                            `json:"truncated,omitempty"`
	LastSeq             uint64                          `json:"lastSeq,omitempty"`
	LastSerial          uint64                          `json:"lastSerial,omitempty"`
	PendingRequests     []orchestratorAcpPendingRequest `json:"pendingRequests,omitempty"`
	Options             *orchestratorAcpOptionsSnapshot `json:"options,omitempty"`
	Subagents           []orchestratorAcpSubagentInfo   `json:"subagents,omitempty"`
}

type acpOrchestratorPromptRequest struct {
	SessionID   string `json:"sessionId,omitempty"`
	Text        string `json:"text"`
	WaitSeconds int    `json:"waitSeconds,omitempty"`
}

type acpOrchestratorPromptResponse struct {
	Status     string `json:"status"`
	SessionID  string `json:"sessionId,omitempty"`
	StopReason string `json:"stopReason,omitempty"`
	Message    string `json:"message,omitempty"`
	Error      string `json:"error,omitempty"`
}

type acpOrchestratorCancelRequest struct {
	SessionID string `json:"sessionId,omitempty"`
}

type acpOrchestratorCancelResponse struct {
	Status    string `json:"status"`
	SessionID string `json:"sessionId,omitempty"`
}

func (b *acpBridge) setOrchestratorContext(session, socket, windowID string) {
	b.mu.Lock()
	b.muxSession = strings.TrimSpace(session)
	b.muxSocket = strings.TrimSpace(socket)
	b.muxWindowID = strings.TrimSpace(windowID)
	b.mu.Unlock()
}

func (b *acpBridge) setOrchestratorMcpEnabled(enabled bool) {
	v := enabled
	b.mu.Lock()
	b.orchestratorMcpForceDeny = nil
	b.orchestratorUnverified = false
	b.orchestratorMcp = &v
	b.mu.Unlock()
}

func (b *acpBridge) setDisableChildOrchestratorMcp(disabled bool) {
	b.mu.Lock()
	b.disableChildOrchestratorMcp = disabled
	b.mu.Unlock()
}

// applyOrchestratorMcpPolicyLocked updates the bridge's effective orchestrator
// MCP policy under b.mu. When the bridge belongs to a MonkeyMux server socket,
// the host-wide policy file is persisted atomically before reporting success;
// on a write failure for a deny, the bridge still fails closed in memory.
func (b *acpBridge) applyOrchestratorMcpPolicyLocked(enabled, unverified bool) error {
	enabled = enabled && !unverified
	if b.muxSocket != "" {
		dir, err := orchestratorPolicyDirForSocket(b.muxSocket)
		var deny *orchestratorMcpDeny
		if !enabled {
			deny = denyOrchestratorMcp(dir)
		}
		if err == nil {
			err = persistOrchestratorPolicy(dir, enabled, unverified)
		}
		if err != nil {
			if !enabled {
				b.orchestratorMcp = nil
				b.orchestratorMcpForceDeny = b.orchestratorMcpForceDeny.including(deny)
			}
			return err
		}
		b.orchestratorMcp = nil
		b.orchestratorPolicyRequired = true
		b.orchestratorMcpForceDeny = nil
		return nil
	}
	b.orchestratorUnverified = unverified
	v := enabled
	b.orchestratorMcpForceDeny = nil
	if !enabled {
		// Standalone attaches update memory only. A pending notification
		// for the grant already on disk must not undo this newer denial.
		dir, _ := runtimeDirectory()
		b.orchestratorMcpForceDeny = denyOrchestratorMcp(dir)
	}
	b.orchestratorMcp = &v
	return nil
}

func (b *acpBridge) handleOrchestratorSetPolicyCommand(conn net.Conn, message acpWireMessage) {
	reload := message.Command == orchestratorReloadPolicyCommand
	if !reload && message.OrchestratorMcp == nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "missing orchestratorMcp flag",
		})
		return
	}
	var enabled bool
	var err error
	b.mu.Lock()
	if reload {
		// Drop any cached grant. A missing policy on reload must not
		// restore the default used by an unconfigured CLI workspace.
		b.orchestratorMcp = nil
		b.orchestratorPolicyRequired = true
		b.orchestratorMcpForceDeny = b.orchestratorMcpForceDeny.including(message.FailedRevoke)
	} else {
		enabled = *message.OrchestratorMcp && !message.McpUnverified
		err = b.applyOrchestratorMcpPolicyLocked(enabled, message.McpUnverified)
	}
	b.mu.Unlock()
	if reload {
		enabled = b.isOrchestratorMcpEnabled()
	}
	if !enabled {
		b.stopOrchestratorWatches()
	}
	if err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   fmt.Sprintf("failed to update orchestrator MCP policy: %v", err),
		})
		return
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     message.Command,
		BridgeID: b.id,
	})
}

func (b *acpBridge) isOrchestratorMcpEnabled() bool {
	return b.orchestratorAccess() == nil
}

func (b *acpBridge) orchestratorAccess() error {
	b.mu.Lock()
	forceDeny := b.orchestratorMcpForceDeny
	override := b.orchestratorMcp
	unverified := b.orchestratorUnverified
	sock := b.muxSocket
	required := b.orchestratorPolicyRequired
	b.mu.Unlock()
	if !orchestratorMcpEnabled(osEnvironSlice()) {
		return errOrchestratorSessionOff
	}
	if override != nil {
		if unverified {
			return errOrchestratorUnverified
		}
		if !*override {
			return errOrchestratorOff
		}
		return nil
	}
	return checkOrchestratorPolicy(sock, forceDeny, !required)
}

func (b *acpBridge) orchestratorContext() (session, socket, windowID, bridgeID string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.muxSession, b.muxSocket, b.muxWindowID, b.id
}

func acpCapabilityFlagEnabled(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || string(trimmed) == "null" || string(trimmed) == "false" {
		return false
	}
	if string(trimmed) == "true" {
		return true
	}
	// ACP capabilities may also be advertised as a non-null JSON object.
	if trimmed[0] == '{' {
		var obj map[string]json.RawMessage
		return json.Unmarshal(trimmed, &obj) == nil
	}
	return false
}

// acpInitializeSupportsStdioMcp matches AcpAgentCapabilities in the app:
// ACP v1 defaults stdio MCP to true unless explicitly disabled, whereas ACP v2
// requires capabilities.session.mcp.stdio to be advertised explicitly.
func acpInitializeSupportsStdioMcp(raw json.RawMessage) bool {
	if len(bytes.TrimSpace(raw)) == 0 {
		return true
	}
	if isAcpV2InitializeResult(raw) {
		var parsed struct {
			Capabilities struct {
				Session struct {
					Mcp map[string]json.RawMessage `json:"mcp"`
				} `json:"session"`
			} `json:"capabilities"`
		}
		if json.Unmarshal(raw, &parsed) != nil || parsed.Capabilities.Session.Mcp == nil {
			return false
		}
		rawStdio, ok := parsed.Capabilities.Session.Mcp["stdio"]
		return ok && acpCapabilityFlagEnabled(rawStdio)
	}
	var parsed struct {
		AgentCapabilities struct {
			McpCapabilities map[string]json.RawMessage `json:"mcpCapabilities"`
		} `json:"agentCapabilities"`
	}
	if json.Unmarshal(raw, &parsed) != nil || parsed.AgentCapabilities.McpCapabilities == nil {
		return true
	}
	rawStdio, ok := parsed.AgentCapabilities.McpCapabilities["stdio"]
	if !ok {
		return true
	}
	return acpCapabilityFlagEnabled(rawStdio)
}

func (b *acpBridge) supportsStdioMcp() bool {
	b.mu.Lock()
	initResult := b.initializeResult
	b.mu.Unlock()
	return acpInitializeSupportsStdioMcp(initResult)
}

// offersOrchestratorMcp reports whether this bridge should automatically expose
// the MonkeyMux orchestrator MCP server to its agent. Delegated child handoff
// bridges stay excluded so hidden subagents do not manipulate workspace windows
// unexpectedly.
func (b *acpBridge) offersOrchestratorMcp() bool {
	if !b.isOrchestratorMcpEnabled() || !b.supportsStdioMcp() {
		return false
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	return !b.disableChildOrchestratorMcp && b.handoffParent == "" && (b.muxSession != "" || b.muxSocket != "")
}

// injectOrchestratorMcpServer adds the built-in "monkeymux" stdio MCP server
// entry into ACP session setup requests when the bridge belongs to a MonkeyMux
// workspace and no "monkeymux" entry is already present.
func (b *acpBridge) injectOrchestratorMcpServer(raw json.RawMessage) json.RawMessage {
	rewritten, _ := b.injectOrchestratorMcpServerForRequest(raw, "", "")
	return rewritten
}

func (b *acpBridge) injectOrchestratorMcpServerForRequest(
	raw json.RawMessage,
	method string,
	requestID string,
) (json.RawMessage, bool) {
	if !b.offersOrchestratorMcp() {
		return raw, false
	}
	var msg map[string]json.RawMessage
	if json.Unmarshal(raw, &msg) != nil {
		return raw, false
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(msg["params"], &params) != nil || params == nil {
		return raw, false
	}
	var servers []json.RawMessage
	if rawServers, ok := params["mcpServers"]; ok && len(bytes.TrimSpace(rawServers)) > 0 && string(bytes.TrimSpace(rawServers)) != "null" {
		if json.Unmarshal(rawServers, &servers) != nil {
			return raw, false
		}
	}
	for _, server := range servers {
		var entry struct {
			Name string `json:"name"`
		}
		if json.Unmarshal(server, &entry) == nil && strings.EqualFold(strings.TrimSpace(entry.Name), orchestratorMcpServerName) {
			return raw, false
		}
	}
	session, socket, windowID, bridgeID := b.orchestratorContext()
	exe, exeArgs, err := orchestratorMcpCommandSpec(socket, session, windowID, "", bridgeID)
	if err != nil {
		return raw, false
	}
	if method == "" {
		_ = json.Unmarshal(msg["method"], &method)
	}
	seedSessionID := ""
	if method == "session/load" || method == "session/resume" {
		if requested := acpSessionID(msg["params"]); validAcpSessionID(requested) {
			seedSessionID = requested
		}
	}
	if requestID != "" || seedSessionID != "" {
		if scopeToken := b.registerOrchestratorScope(requestID, seedSessionID); scopeToken != "" {
			exeArgs = append(slices.Clone(exeArgs), "--session-scope", scopeToken)
		}
	}
	entry := map[string]any{
		"name":    orchestratorMcpServerName,
		"command": exe,
		"args":    exeArgs,
		"env":     []any{},
	}
	// Some adapters give MCP subprocesses a minimal environment. The
	// workspace socket is explicit, but the native bridge socket also
	// needs the same runtime directory as the server.
	if dir, ok := envLookupValue(osEnvironSlice(), "XDG_RUNTIME_DIR"); ok && dir != "" {
		entry["env"] = []map[string]string{{"name": "XDG_RUNTIME_DIR", "value": dir}}
	}
	if b.isAcpV2() {
		entry["type"] = "stdio"
	}
	encodedEntry, err := json.Marshal(entry)
	if err != nil {
		return raw, false
	}
	servers = append(servers, encodedEntry)
	encodedServers, err := json.Marshal(servers)
	if err != nil {
		return raw, false
	}
	params["mcpServers"] = encodedServers
	encodedParams, err := json.Marshal(params)
	if err != nil {
		return raw, false
	}
	msg["params"] = encodedParams
	encoded, err := json.Marshal(msg)
	if err != nil || len(encoded) > acpMaxFrameBytes {
		return raw, false
	}
	return encoded, true
}

func (b *acpBridge) handleOrchestratorTranscriptCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	var req acpOrchestratorTranscriptRequest
	if len(message.Data) > 0 {
		_ = json.Unmarshal(message.Data, &req)
	}
	maxEntries := req.MaxEntries
	if !req.MetadataOnly {
		if maxEntries <= 0 {
			maxEntries = 40
		}
		if maxEntries > orchestratorAcpMaxTranscriptEntries {
			maxEntries = orchestratorAcpMaxTranscriptEntries
		}
	} else {
		maxEntries = 0
	}
	maxChars := req.MaxChars
	if maxChars <= 0 {
		maxChars = 24000
	}
	if maxChars > orchestratorAcpMaxTranscriptChars {
		maxChars = orchestratorAcpMaxTranscriptChars
	}
	resp, err := b.orchestratorTranscriptSnapshotWithOptionsChecked(req, maxEntries, maxChars)
	if err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	data, err := json.Marshal(resp)
	if err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "failed to encode transcript",
		})
		return
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpOrchestratorTranscriptCommand,
		Data:    data,
	})
}

type extractedOrchestratorTranscriptItem struct {
	item      acpOrchestratorTranscriptItem
	messageID string
	isDelta   bool
	seq       uint64
	serial    uint64
}

// truncateOrchestratorTranscriptItem caps both Title and Text against the same
// remaining byte budget so oversized tool-call titles cannot escape max_chars.
func truncateOrchestratorTranscriptItem(item *acpOrchestratorTranscriptItem, limit int) {
	if limit <= 0 {
		item.Title = ""
		item.Text = ""
		return
	}
	if len(item.Title)+len(item.Text) <= limit {
		return
	}
	if item.Text == "" {
		item.Title = trimUTF8Prefix(item.Title, limit)
		return
	}
	if item.Title == "" {
		item.Text = trimUTF8Suffix(item.Text, limit)
		return
	}
	titleBudget := max(limit/3, limit-len(item.Text))
	if titleBudget > limit {
		titleBudget = limit
	}
	if len(item.Title) > titleBudget {
		item.Title = trimUTF8Prefix(item.Title, titleBudget)
	}
	textBudget := limit - len(item.Title)
	if len(item.Text) > textBudget {
		item.Text = trimUTF8Suffix(item.Text, textBudget)
	}
}

func (b *acpBridge) orchestratorTranscriptSnapshot(maxEntries, maxChars int) acpOrchestratorTranscriptResponse {
	return b.orchestratorTranscriptSnapshotWithOptions(acpOrchestratorTranscriptRequest{}, maxEntries, maxChars)
}

func (b *acpBridge) orchestratorTranscriptSnapshotWithOptions(
	req acpOrchestratorTranscriptRequest,
	maxEntries int,
	maxChars int,
) acpOrchestratorTranscriptResponse {
	resp, _ := b.orchestratorTranscriptSnapshotWithOptionsChecked(req, maxEntries, maxChars)
	return resp
}

func (b *acpBridge) orchestratorTranscriptSnapshotWithOptionsChecked(
	req acpOrchestratorTranscriptRequest,
	maxEntries int,
	maxChars int,
) (acpOrchestratorTranscriptResponse, error) {
	scopedSessionID := ""
	if strings.TrimSpace(req.SessionScope) != "" {
		sid, ok := b.orchestratorScopeSessionID(req.SessionScope)
		if !ok || sid == "" {
			return acpOrchestratorTranscriptResponse{}, errors.New("unknown or unbound ACP session scope")
		}
		scopedSessionID = sid
	}
	b.mu.Lock()
	info := b.snapshotLocked()
	targetSessionID := cmp.Or(scopedSessionID, info.SessionID)
	if scopedSessionID != "" {
		info.PermissionPolicy = b.hostPermissionPolicyForSessionLocked(scopedSessionID)
	}
	lastSeq := b.nextSequence
	lastSerial := b.transcript.serial
	pendingRequests := b.extractOrchestratorPendingRequestsLocked()
	optionsSnap := b.snapshotOrchestratorOptionsLocked(targetSessionID)
	pendingRecoveryMode := b.pendingRecoveryModeLocked(targetSessionID)
	subagents := b.snapshotOrchestratorSubagentsLocked(b.clock())

	type trackedItem struct {
		item      acpOrchestratorTranscriptItem
		messageID string
		isDelta   bool
		seq       uint64
		serial    uint64
	}
	type msgKey struct {
		role      string
		sessionID string
		messageID string
	}
	var tracked []trackedItem
	if !req.MetadataOnly {
		tracked = make([]trackedItem, 0, len(b.transcript.entries))
		byMessageID := map[msgKey]int{}
		for _, entry := range b.transcript.entries {
			if b.stagedLoadLocked(entry) != nil || entry.spilled.file != nil {
				continue
			}
			extracted, ok := extractOrchestratorTranscriptItem(entry)
			if !ok {
				continue
			}
			extracted.seq = entry.sequence
			extracted.serial = entry.serial
			if extracted.item.Kind == "message" {
				if extracted.messageID != "" {
					key := msgKey{
						role:      extracted.item.Role,
						sessionID: extracted.item.SessionID,
						messageID: extracted.messageID,
					}
					if idx, exists := byMessageID[key]; exists {
						if extracted.isDelta {
							tracked[idx].item.Text += extracted.item.Text
						} else {
							// Whole-message ACP v2 updates replace earlier snapshots
							// for the same messageId in place.
							tracked[idx].item.Text = extracted.item.Text
							tracked[idx].isDelta = false
						}
						if extracted.seq > tracked[idx].seq {
							tracked[idx].seq = extracted.seq
						}
						if extracted.serial > tracked[idx].serial {
							tracked[idx].serial = extracted.serial
						}
						continue
					}
					byMessageID[key] = len(tracked)
					tracked = append(tracked, trackedItem(extracted))
					continue
				}
				// Coalesce consecutive streaming chunks without messageId only when
				// both the prior and new item are untagged deltas of the same role/session.
				if extracted.isDelta {
					if n := len(tracked); n > 0 &&
						tracked[n-1].isDelta &&
						tracked[n-1].messageID == "" &&
						tracked[n-1].item.Kind == "message" &&
						tracked[n-1].item.Role == extracted.item.Role &&
						tracked[n-1].item.SessionID == extracted.item.SessionID {
						tracked[n-1].item.Text += extracted.item.Text
						if extracted.seq > tracked[n-1].seq {
							tracked[n-1].seq = extracted.seq
						}
						if extracted.serial > tracked[n-1].serial {
							tracked[n-1].serial = extracted.serial
						}
						continue
					}
				}
			}
			tracked = append(tracked, trackedItem(extracted))
		}
	}
	b.mu.Unlock()

	if req.MetadataOnly {
		return acpOrchestratorTranscriptResponse{
			PendingRecoveryMode: pendingRecoveryMode,
			Bridge:              info,
			LastSeq:             lastSeq,
			LastSerial:          lastSerial,
			PendingRequests:     pendingRequests,
			Options:             optionsSnap,
			Subagents:           subagents,
		}, nil
	}

	items := make([]acpOrchestratorTranscriptItem, 0, len(tracked))
	for _, t := range tracked {
		if t.item.Kind == "message" && strings.TrimSpace(t.item.Text) == "" {
			continue
		}
		if req.HasSince {
			// Include items either newly added since the previous snapshot
			// (serial >= sinceSerial) or updated by later streamed chunks
			// (seq > sinceSeq).
			if t.seq <= req.SinceSeq && t.serial < req.SinceSerial {
				continue
			}
		}
		t.item.Seq = t.seq
		items = append(items, t.item)
	}

	truncated := false
	if len(items) > maxEntries {
		items = items[len(items)-maxEntries:]
		truncated = true
	}
	totalChars := 0
	kept := make([]acpOrchestratorTranscriptItem, 0, len(items))
	for i := len(items) - 1; i >= 0; i-- {
		item := items[i]
		itemLen := len(item.Text) + len(item.Title) + 32
		if totalChars+itemLen > maxChars {
			if len(kept) == 0 && maxChars > 64 {
				truncateOrchestratorTranscriptItem(&item, maxChars-32)
				kept = append(kept, item)
			}
			truncated = true
			break
		}
		totalChars += itemLen
		kept = append(kept, item)
	}
	// Reverse back into chronological order.
	for i, j := 0, len(kept)-1; i < j; i, j = i+1, j-1 {
		kept[i], kept[j] = kept[j], kept[i]
	}
	return acpOrchestratorTranscriptResponse{
		Bridge:          info,
		Items:           kept,
		Truncated:       truncated,
		LastSeq:         lastSeq,
		LastSerial:      lastSerial,
		PendingRequests: pendingRequests,
		Options:         optionsSnap,
		Subagents:       subagents,
	}, nil
}

func (b *acpBridge) observeSessionOptionsSetupLocked(sessionID string, rawResult json.RawMessage) {
	if sessionID == "" || len(rawResult) == 0 {
		return
	}
	parsed := parseHandoffSessionOptions(rawResult)
	if !parsed.hasAny() {
		return
	}
	if b.sessionOptions == nil {
		b.sessionOptions = map[string]handoffSessionOptions{}
	}
	b.sessionOptions[sessionID] = parsed
	b.bumpOptionsUpdateLocked()
}

func (b *acpBridge) observeSessionOptionsUpdateLocked(sessionID, kind string, params json.RawMessage) {
	if sessionID == "" {
		sessionID = b.sessionID
	}
	if sessionID == "" {
		return
	}
	var notification struct {
		Update struct {
			CurrentModelID string            `json:"currentModelId"`
			ModelID        string            `json:"modelId"`
			CurrentModeID  string            `json:"currentModeId"`
			ModeID         string            `json:"modeId"`
			ConfigOptions  []json.RawMessage `json:"configOptions"`
		} `json:"update"`
	}
	if json.Unmarshal(params, &notification) != nil {
		return
	}
	if b.sessionOptions == nil {
		b.sessionOptions = map[string]handoffSessionOptions{}
	}
	opts := b.sessionOptions[sessionID]
	if b.providerID == "builtin:antigravity-acp" {
		defer b.noteAntigravityDowngradeLocked(sessionID, opts.modeSpec().current)
	}
	changed := false
	switch kind {
	case "current_model_update":
		reported := strings.TrimSpace(cmp.Or(notification.Update.CurrentModelID, notification.Update.ModelID))
		if reported != "" {
			opts.hasLegacyModels = true
			opts.legacyModel = reported
			if spec := opts.modelSpec(); spec.optionID != "" {
				opts.setSelectCurrent(spec.optionID, reported)
			}
			changed = true
		}
	case "current_mode_update":
		reported := strings.TrimSpace(cmp.Or(notification.Update.CurrentModeID, notification.Update.ModeID))
		if reported != "" {
			opts.hasLegacyModes = true
			opts.legacyMode = reported
			if spec := opts.modeSpec(); spec.optionID != "" {
				opts.setSelectCurrent(spec.optionID, reported)
			}
			changed = true
		}
	case "config_option_update":
		if len(notification.Update.ConfigOptions) > 0 {
			opts.mergeConfigOptions(notification.Update.ConfigOptions)
			b.noteBoolOptionReportsLocked(sessionID, notification.Update.ConfigOptions)
			changed = true
		}
	}
	if changed {
		b.sessionOptions[sessionID] = opts
		b.bumpOptionsUpdateLocked()
	}
}

type acpSessionOptionID struct {
	sessionID string
	optionID  string
}

// acpBoolOptionReport is the value an agent last reported for a boolean option
// without being asked. seq is the bridge's optionsSeq from that report on.
type acpBoolOptionReport struct {
	value bool
	seq   uint64
}

func (b *acpBridge) noteBoolOptionReportsLocked(sessionID string, options []json.RawMessage) {
	for _, raw := range options {
		optionID, _, value, isBool, ok := handoffConfigOptionCurrent(raw)
		if !ok || !isBool {
			continue
		}
		if b.boolOptionReports == nil {
			b.boolOptionReports = map[acpSessionOptionID]acpBoolOptionReport{}
		}
		b.boolOptionReports[acpSessionOptionID{sessionID, optionID}] = acpBoolOptionReport{value, b.optionsSeq + 1}
	}
}

func (b *acpBridge) bumpOptionsUpdateLocked() {
	b.optionsSeq++
	if b.optionsUpdateCh != nil {
		close(b.optionsUpdateCh)
		b.optionsUpdateCh = nil
	}
}

func toOrchestratorOptionChoices(options []handoffModelOption) []orchestratorAcpOptionChoice {
	if len(options) == 0 {
		return nil
	}
	out := make([]orchestratorAcpOptionChoice, 0, len(options))
	for _, opt := range options {
		out = append(out, orchestratorAcpOptionChoice{
			ID:    opt.id,
			Name:  opt.name,
			Group: opt.groupName,
		})
	}
	return out
}

func (b *acpBridge) snapshotOrchestratorOptionsLocked(sessionID string) *orchestratorAcpOptionsSnapshot {
	if len(b.sessionOptions) == 0 {
		return nil
	}
	targetSessionID := strings.TrimSpace(sessionID)
	if targetSessionID == "" {
		targetSessionID = b.sessionID
	}
	if targetSessionID == "" {
		return nil
	}
	opts, ok := b.sessionOptions[targetSessionID]
	if !ok || !opts.hasAny() {
		return nil
	}
	modelSpec := opts.modelSpec()
	modeSpec := opts.modeSpec()
	thoughtSpec := opts.thoughtLevelSpec()
	snap := &orchestratorAcpOptionsSnapshot{
		Model:                  modelSpec.current,
		AvailableModels:        toOrchestratorOptionChoices(modelSpec.options),
		Mode:                   modeSpec.current,
		AvailableModes:         toOrchestratorOptionChoices(modeSpec.options),
		ThoughtLevel:           thoughtSpec.current,
		AvailableThoughtLevels: toOrchestratorOptionChoices(thoughtSpec.options),
	}
	if len(opts.configOptions) > 0 {
		snap.ConfigOptions = make([]orchestratorAcpConfigOptionInfo, 0, len(opts.configOptions))
		for _, opt := range opts.configOptions {
			entry := orchestratorAcpConfigOptionInfo{
				ID:       opt.id,
				Name:     opt.name,
				Category: opt.category,
				Kind:     opt.kind,
				Options:  toOrchestratorOptionChoices(opt.options),
			}
			if opt.kind == "boolean" && opt.hasBool {
				entry.CurrentValue = opt.currentBool
			} else if opt.currentStr != "" {
				entry.CurrentValue = opt.currentStr
			}
			snap.ConfigOptions = append(snap.ConfigOptions, entry)
		}
	}
	return snap
}

func (b *acpBridge) snapshotOrchestratorSubagentsLocked(now time.Time) []orchestratorAcpSubagentInfo {
	if len(b.childAssociations) == 0 && len(b.subagents) == 0 {
		return nil
	}
	seen := map[string]struct{}{}
	out := make([]orchestratorAcpSubagentInfo, 0, len(b.childAssociations))
	for _, rawChild := range b.childAssociations {
		child := b.primedChildLocked(rawChild, now)
		id := child.Update.Child
		if id == "" {
			continue
		}
		seen[id] = struct{}{}
		state := acpSubagentStateName(child.Update.State)
		activity, tracked := b.subagents[id]
		active := tracked && b.subagentActiveLocked(activity, now)
		var title, desc string
		if len(child.Update.Title) > 0 {
			_ = json.Unmarshal(child.Update.Title, &title)
		}
		if len(child.Update.Description) > 0 {
			_ = json.Unmarshal(child.Update.Description, &desc)
		}
		out = append(out, orchestratorAcpSubagentInfo{
			SessionID:   id,
			ParentID:    child.Parent,
			Title:       strings.TrimSpace(title),
			Description: strings.TrimSpace(desc),
			State:       state,
			Active:      active,
		})
	}
	for id, activity := range b.subagents {
		if _, exists := seen[id]; exists {
			continue
		}
		active := b.subagentActiveLocked(activity, now)
		state := "unknown"
		if active {
			state = "running"
		}
		out = append(out, orchestratorAcpSubagentInfo{
			SessionID: id,
			ParentID:  activity.root,
			State:     state,
			Active:    active,
		})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Active != out[j].Active {
			return out[i].Active
		}
		return out[i].SessionID < out[j].SessionID
	})
	return out
}

func (b *acpBridge) extractOrchestratorPendingRequestsLocked() []orchestratorAcpPendingRequest {
	if len(b.pendingRequests) == 0 {
		return nil
	}
	out := make([]orchestratorAcpPendingRequest, 0, len(b.pendingRequests))
	for _, event := range b.replay {
		if event.pendingID == "" || event.message.Type != "output" {
			continue
		}
		if _, pending := b.pendingRequests[event.pendingID]; !pending {
			continue
		}
		if parsed, ok := parseOrchestratorPendingRequest(event.pendingID, event.message.Data); ok {
			out = append(out, parsed)
		}
	}
	return out
}

func parseOrchestratorPendingRequest(requestID string, raw json.RawMessage) (orchestratorAcpPendingRequest, bool) {
	envelope := parseAcpEnvelope(raw)
	switch envelope.method {
	case acpPermissionRequestMethod:
		var params struct {
			SessionID string `json:"sessionId"`
			ToolCall  struct {
				ToolCallID string          `json:"toolCallId"`
				Title      string          `json:"title"`
				Kind       string          `json:"kind"`
				RawInput   json.RawMessage `json:"rawInput"`
			} `json:"toolCall"`
			Options []struct {
				OptionID string `json:"optionId"`
				Name     string `json:"name"`
				Kind     string `json:"kind"`
			} `json:"options"`
		}
		if json.Unmarshal(envelope.Params, &params) != nil {
			return orchestratorAcpPendingRequest{
				RequestID: requestID,
				Kind:      "permission",
			}, true
		}
		opts := make([]orchestratorAcpPermissionOption, 0, len(params.Options))
		for _, opt := range params.Options {
			opts = append(opts, orchestratorAcpPermissionOption{
				OptionID: strings.TrimSpace(opt.OptionID),
				Name:     strings.TrimSpace(opt.Name),
				Kind:     strings.TrimSpace(opt.Kind),
			})
		}
		return orchestratorAcpPendingRequest{
			RequestID:  requestID,
			Kind:       "permission",
			SessionID:  strings.TrimSpace(params.SessionID),
			ToolCallID: strings.TrimSpace(params.ToolCall.ToolCallID),
			Title:      trimUTF8Prefix(strings.TrimSpace(params.ToolCall.Title), 256),
			ToolKind:   strings.TrimSpace(params.ToolCall.Kind),
			Summary:    summarizeAcpRawInput(params.ToolCall.RawInput),
			Options:    opts,
		}, true
	case acpElicitationMethod:
		var params struct {
			SessionID       string `json:"sessionId"`
			Message         string `json:"message"`
			Mode            string `json:"mode"`
			URL             string `json:"url"`
			RequestedSchema struct {
				Required   []string `json:"required"`
				Properties map[string]struct {
					Type        string `json:"type"`
					Title       string `json:"title"`
					Description string `json:"description"`
				} `json:"properties"`
			} `json:"requestedSchema"`
		}
		if json.Unmarshal(envelope.Params, &params) != nil {
			return orchestratorAcpPendingRequest{
				RequestID: requestID,
				Kind:      "input",
			}, true
		}
		fields := make([]orchestratorAcpElicitationField, 0, len(params.RequestedSchema.Properties))
		for name, prop := range params.RequestedSchema.Properties {
			fields = append(fields, orchestratorAcpElicitationField{
				Name:        name,
				Type:        prop.Type,
				Title:       trimUTF8Prefix(strings.TrimSpace(prop.Title), 128),
				Description: trimUTF8Prefix(strings.TrimSpace(prop.Description), 256),
				Required:    slices.Contains(params.RequestedSchema.Required, name),
			})
		}
		sort.Slice(fields, func(i, j int) bool { return fields[i].Name < fields[j].Name })
		return orchestratorAcpPendingRequest{
			RequestID: requestID,
			Kind:      "input",
			SessionID: strings.TrimSpace(params.SessionID),
			Message:   trimUTF8Prefix(strings.TrimSpace(params.Message), orchestratorAcpMaxPendingSummary),
			Mode:      strings.TrimSpace(params.Mode),
			URL:       trimUTF8Prefix(strings.TrimSpace(params.URL), 256),
			Fields:    fields,
		}, true
	default:
		return orchestratorAcpPendingRequest{}, false
	}
}

func summarizeAcpRawInput(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return ""
	}
	var obj map[string]any
	if json.Unmarshal(trimmed, &obj) == nil {
		for _, key := range []string{"command", "cmd", "path", "file_path", "filePath", "url", "query", "description"} {
			if val, ok := obj[key].(string); ok && strings.TrimSpace(val) != "" {
				return trimUTF8Prefix(fmt.Sprintf("%s: %s", key, strings.TrimSpace(val)), orchestratorAcpMaxPendingSummary)
			}
		}
	}
	compact := strings.Join(strings.Fields(string(trimmed)), " ")
	if compact == "{}" || compact == "[]" {
		return ""
	}
	return trimUTF8Prefix(compact, orchestratorAcpMaxPendingSummary)
}

func extractAcpEntryMessageID(entry *acpTranscriptEntry) string {
	if entry == nil {
		return ""
	}
	if entry.chunk != nil {
		return acpNormalizeMessageID(entry.chunk.update["messageId"])
	}
	var envelope struct {
		Params struct {
			Update map[string]json.RawMessage `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(entry.data, &envelope) != nil {
		return ""
	}
	return acpNormalizeMessageID(envelope.Params.Update["messageId"])
}

func extractOrchestratorTranscriptItem(entry *acpTranscriptEntry) (extractedOrchestratorTranscriptItem, bool) {
	if entry == nil {
		return extractedOrchestratorTranscriptItem{}, false
	}
	if entry.prompt {
		text := firstNonEmptyString(extractAcpEntryText(entry), extractAcpPromptText(entry.data))
		if strings.TrimSpace(text) == "" {
			return extractedOrchestratorTranscriptItem{}, false
		}
		return extractedOrchestratorTranscriptItem{
			item: acpOrchestratorTranscriptItem{
				Role:      "user",
				Kind:      "message",
				SessionID: entry.sessionID,
				Text:      text,
			},
			isDelta: false,
		}, true
	}
	switch entry.kind {
	case "user_message_chunk", "user_message":
		text := extractAcpEntryText(entry)
		messageID := extractAcpEntryMessageID(entry)
		isDelta := entry.kind == "user_message_chunk"
		if isDelta && text == "" {
			return extractedOrchestratorTranscriptItem{}, false
		}
		if !isDelta && strings.TrimSpace(text) == "" && messageID == "" {
			return extractedOrchestratorTranscriptItem{}, false
		}
		return extractedOrchestratorTranscriptItem{
			item: acpOrchestratorTranscriptItem{
				Role:      "user",
				Kind:      "message",
				SessionID: entry.sessionID,
				Text:      text,
			},
			messageID: messageID,
			isDelta:   isDelta,
		}, true
	case "agent_message_chunk", "agent_message":
		text := extractAcpEntryText(entry)
		messageID := extractAcpEntryMessageID(entry)
		isDelta := entry.kind == "agent_message_chunk"
		if isDelta && text == "" {
			return extractedOrchestratorTranscriptItem{}, false
		}
		if !isDelta && strings.TrimSpace(text) == "" && messageID == "" {
			return extractedOrchestratorTranscriptItem{}, false
		}
		return extractedOrchestratorTranscriptItem{
			item: acpOrchestratorTranscriptItem{
				Role:      "assistant",
				Kind:      "message",
				SessionID: entry.sessionID,
				Text:      text,
			},
			messageID: messageID,
			isDelta:   isDelta,
		}, true
	case "tool_call", "tool_call_update":
		var envelope struct {
			Params struct {
				Update struct {
					Title  string `json:"title"`
					Kind   string `json:"kind"`
					Status string `json:"status"`
				} `json:"update"`
			} `json:"params"`
		}
		if json.Unmarshal(entry.data, &envelope) != nil {
			return extractedOrchestratorTranscriptItem{}, false
		}
		title := strings.TrimSpace(envelope.Params.Update.Title)
		status := strings.TrimSpace(envelope.Params.Update.Status)
		if title == "" && status == "" {
			return extractedOrchestratorTranscriptItem{}, false
		}
		if title == "" {
			title = strings.TrimSpace(envelope.Params.Update.Kind)
		}
		return extractedOrchestratorTranscriptItem{
			item: acpOrchestratorTranscriptItem{
				Role:      "tool",
				Kind:      entry.kind,
				SessionID: entry.sessionID,
				Title:     title,
				Status:    status,
			},
		}, true
	case "plan":
		var envelope struct {
			Params struct {
				Update struct {
					Entries []struct {
						Content string `json:"content"`
						Status  string `json:"status"`
					} `json:"entries"`
				} `json:"update"`
			} `json:"params"`
		}
		if json.Unmarshal(entry.data, &envelope) != nil || len(envelope.Params.Update.Entries) == 0 {
			return extractedOrchestratorTranscriptItem{}, false
		}
		var b strings.Builder
		for i, planEntry := range envelope.Params.Update.Entries {
			if i > 0 {
				b.WriteByte('\n')
			}
			status := strings.TrimSpace(planEntry.Status)
			if status == "" {
				status = "pending"
			}
			b.WriteString("[")
			b.WriteString(status)
			b.WriteString("] ")
			b.WriteString(strings.TrimSpace(planEntry.Content))
		}
		return extractedOrchestratorTranscriptItem{
			item: acpOrchestratorTranscriptItem{
				Role:      "assistant",
				Kind:      "plan",
				SessionID: entry.sessionID,
				Text:      b.String(),
			},
		}, true
	default:
		return extractedOrchestratorTranscriptItem{}, false
	}
}

func extractAcpPromptText(raw json.RawMessage) string {
	var envelope struct {
		Params struct {
			Prompt []struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"prompt"`
		} `json:"params"`
	}
	if json.Unmarshal(raw, &envelope) != nil {
		return ""
	}
	parts := make([]string, 0, len(envelope.Params.Prompt))
	for _, block := range envelope.Params.Prompt {
		if block.Type == "text" && block.Text != "" {
			parts = append(parts, block.Text)
		}
	}
	return strings.Join(parts, "\n\n")
}

func extractAcpEntryText(entry *acpTranscriptEntry) string {
	if entry.chunk != nil {
		return entry.chunk.text.String()
	}
	if chunk := parseAcpTextChunk(entry.data); chunk != nil {
		return chunk.text.String()
	}
	var envelope struct {
		Params struct {
			Update struct {
				Content json.RawMessage `json:"content"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(entry.data, &envelope) != nil {
		return ""
	}
	trimmed := bytes.TrimSpace(envelope.Params.Update.Content)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return ""
	}
	if trimmed[0] == '[' {
		var blocks []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(trimmed, &blocks) == nil {
			parts := make([]string, 0, len(blocks))
			for _, block := range blocks {
				if block.Type == "text" && block.Text != "" {
					parts = append(parts, block.Text)
				}
			}
			return strings.Join(parts, "\n")
		}
	}
	var single struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(trimmed, &single) == nil && single.Type == "text" {
		return single.Text
	}
	return ""
}

func (b *acpBridge) handleOrchestratorPromptCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	var req acpOrchestratorPromptRequest
	if len(message.Data) == 0 || json.Unmarshal(message.Data, &req) != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid orchestrator prompt request",
		})
		return
	}
	if strings.TrimSpace(req.Text) == "" || len(req.Text) > orchestratorAcpMaxPromptBytes {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "prompt text is required",
		})
		return
	}
	b.mu.Lock()
	running := b.state == "running"
	sessionID := strings.TrimSpace(req.SessionID)
	if sessionID == "" {
		sessionID = b.sessionID
	}
	b.mu.Unlock()
	if !running {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   errAcpHostProviderGone.Error(),
		})
		return
	}
	if sessionID == "" {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "ACP bridge has no active session yet",
		})
		return
	}

	waitSeconds := req.WaitSeconds
	if waitSeconds < 0 {
		waitSeconds = 0
	}
	if waitSeconds > orchestratorAcpMaxPromptWaitSeconds {
		waitSeconds = orchestratorAcpMaxPromptWaitSeconds
	}

	type promptOutcome struct {
		res acpHostTurnResult
		err error
	}
	dispatched := make(chan struct{})
	var dispatchedFlag atomic.Bool
	var peerCancelled atomic.Bool
	dispatchCtx, cancelDispatch := context.WithCancel(context.Background())
	turnCtx, cancelTurn := context.WithCancel(context.Background())
	done := make(chan promptOutcome, 1)
	go func() {
		defer cancelDispatch()
		defer cancelTurn()
		go func() {
			select {
			case <-b.done:
				cancelDispatch()
				cancelTurn()
			case <-turnCtx.Done():
			}
		}()
		var accessErr error
		beforeSend := func() bool {
			accessErr = b.orchestratorAccess()
			return !peerCancelled.Load() && accessErr == nil
		}
		res, err := b.hostPromptWithDispatchContext(dispatchCtx, turnCtx, sessionID, req.Text, beforeSend, func() {
			if dispatchedFlag.CompareAndSwap(false, true) {
				close(dispatched)
			}
		})
		if errors.Is(err, errAcpHostPromptAborted) && !peerCancelled.Load() && accessErr != nil {
			err = accessErr
		}
		done <- promptOutcome{res: res, err: err}
	}()

	var resp acpOrchestratorPromptResponse
	if waitSeconds == 0 {
		timer := time.NewTimer(250 * time.Millisecond)
		defer timer.Stop()
		select {
		case outcome := <-done:
			if outcome.err != nil {
				resp = acpOrchestratorPromptResponse{
					Status:     "error",
					SessionID:  sessionID,
					StopReason: outcome.res.stopReason,
					Message:    outcome.res.message,
					Error:      outcome.err.Error(),
				}
			} else {
				resp = acpOrchestratorPromptResponse{
					Status:     "completed",
					SessionID:  sessionID,
					StopReason: outcome.res.stopReason,
					Message:    outcome.res.message,
				}
			}
		case <-dispatched:
			resp = acpOrchestratorPromptResponse{
				Status:    "sent",
				SessionID: sessionID,
			}
		case <-timer.C:
			resp = acpOrchestratorPromptResponse{
				Status:    "queued",
				SessionID: sessionID,
			}
		case <-b.done:
			resp = acpOrchestratorPromptResponse{
				Status:    "error",
				SessionID: sessionID,
				Error:     errAcpHostProviderGone.Error(),
			}
		}
	} else {
		peerClosed := make(chan struct{})
		go func() {
			var one [1]byte
			_, _ = conn.Read(one[:])
			close(peerClosed)
		}()
		timer := time.NewTimer(time.Duration(waitSeconds) * time.Second)
		defer timer.Stop()
		select {
		case outcome := <-done:
			if outcome.err != nil {
				resp = acpOrchestratorPromptResponse{
					Status:     "error",
					SessionID:  sessionID,
					StopReason: outcome.res.stopReason,
					Message:    outcome.res.message,
					Error:      outcome.err.Error(),
				}
			} else {
				resp = acpOrchestratorPromptResponse{
					Status:     "completed",
					SessionID:  sessionID,
					StopReason: outcome.res.stopReason,
					Message:    outcome.res.message,
				}
			}
		case <-timer.C:
			status := "queued"
			if dispatchedFlag.Load() {
				status = "running"
			}
			resp = acpOrchestratorPromptResponse{
				Status:    status,
				SessionID: sessionID,
			}
		case <-peerClosed:
			// Cancel pending dispatch if the prompt has not started yet, while
			// leaving any already-dispatched turn untouched.
			peerCancelled.Store(true)
			cancelDispatch()
			return
		}
	}

	data, err := json.Marshal(resp)
	if err != nil {
		return
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpOrchestratorPromptCommand,
		Data:    data,
	})
}

func (b *acpBridge) handleOrchestratorCancelCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	var req acpOrchestratorCancelRequest
	if len(message.Data) > 0 {
		_ = json.Unmarshal(message.Data, &req)
	}
	b.mu.Lock()
	running := b.state == "running"
	sessionID := strings.TrimSpace(req.SessionID)
	if sessionID == "" {
		sessionID = b.sessionID
	}
	b.mu.Unlock()
	if !running {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   errAcpHostProviderGone.Error(),
		})
		return
	}
	if sessionID == "" {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "ACP bridge has no active session yet",
		})
		return
	}
	if err := b.hostNotify("session/cancel", map[string]any{"sessionId": sessionID}); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	data, _ := json.Marshal(acpOrchestratorCancelResponse{
		Status:    "cancelled",
		SessionID: sessionID,
	})
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpOrchestratorCancelCommand,
		Data:    data,
	})
}

func acpBridgeOrchestratorCall(
	ctx context.Context,
	bridgeID string,
	command string,
	payload any,
	timeout time.Duration,
) (json.RawMessage, error) {
	if !validAcpBridgeID(bridgeID) {
		return nil, errors.New("invalid ACP bridge id")
	}
	conn, err := dialAcpBridgeContext(ctx, bridgeID)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	var deadline time.Time
	if timeout > 0 {
		deadline = time.Now().Add(timeout)
	}
	if ctxDeadline, ok := ctx.Deadline(); ok && (deadline.IsZero() || ctxDeadline.Before(deadline)) {
		deadline = ctxDeadline
	}
	if !deadline.IsZero() {
		_ = conn.SetDeadline(deadline)
	}
	var raw json.RawMessage
	if payload != nil {
		raw, err = json.Marshal(payload)
		if err != nil {
			return nil, err
		}
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "command",
		Command: command,
		Data:    raw,
	}); err != nil {
		return nil, err
	}
	reply, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil {
		return nil, err
	}
	if reply.Type == "error" {
		return nil, errors.New(reply.Error)
	}
	return reply.Data, nil
}

func acpBridgeTranscript(
	ctx context.Context,
	bridgeID string,
	maxEntries int,
	maxChars int,
) (acpOrchestratorTranscriptResponse, error) {
	return acpBridgeTranscriptWithRequest(ctx, bridgeID, acpOrchestratorTranscriptRequest{
		MaxEntries: maxEntries,
		MaxChars:   maxChars,
	})
}

func acpBridgeTranscriptWithRequest(
	ctx context.Context,
	bridgeID string,
	req acpOrchestratorTranscriptRequest,
) (acpOrchestratorTranscriptResponse, error) {
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorTranscriptCommand,
		req,
		5*time.Second,
	)
	if err != nil {
		return acpOrchestratorTranscriptResponse{}, err
	}
	var resp acpOrchestratorTranscriptResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return acpOrchestratorTranscriptResponse{}, err
	}
	return resp, nil
}

func acpBridgePrompt(
	ctx context.Context,
	bridgeID string,
	sessionID string,
	text string,
	waitSeconds int,
) (acpOrchestratorPromptResponse, error) {
	timeout := time.Duration(waitSeconds+10) * time.Second
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorPromptCommand,
		acpOrchestratorPromptRequest{
			SessionID:   sessionID,
			Text:        text,
			WaitSeconds: waitSeconds,
		},
		timeout,
	)
	if err != nil {
		return acpOrchestratorPromptResponse{}, err
	}
	var resp acpOrchestratorPromptResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return acpOrchestratorPromptResponse{}, err
	}
	if resp.Status == "error" {
		return resp, errors.New(firstNonEmptyString(resp.Error, "ACP prompt failed"))
	}
	return resp, nil
}

func acpBridgeCancel(ctx context.Context, bridgeID, sessionID string) (acpOrchestratorCancelResponse, error) {
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorCancelCommand,
		acpOrchestratorCancelRequest{SessionID: sessionID},
		5*time.Second,
	)
	if err != nil {
		return acpOrchestratorCancelResponse{}, err
	}
	var resp acpOrchestratorCancelResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return acpOrchestratorCancelResponse{}, err
	}
	return resp, nil
}
