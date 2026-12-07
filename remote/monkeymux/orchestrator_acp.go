package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"strings"
	"time"
)

const (
	acpOrchestratorTranscriptCommand = "orchestrator_transcript"
	acpOrchestratorPromptCommand     = "orchestrator_prompt"
	acpOrchestratorCancelCommand     = "orchestrator_cancel"

	orchestratorAcpMaxTranscriptEntries = 200
	orchestratorAcpMaxTranscriptChars   = 64 * 1024
	orchestratorAcpMaxPromptWaitSeconds = 60
	orchestratorAcpMaxPromptBytes       = 256 * 1024
)

type acpOrchestratorTranscriptRequest struct {
	MaxEntries int `json:"maxEntries,omitempty"`
	MaxChars   int `json:"maxChars,omitempty"`
}

type acpOrchestratorTranscriptItem struct {
	Role      string `json:"role"`
	Kind      string `json:"kind"`
	SessionID string `json:"sessionId,omitempty"`
	Title     string `json:"title,omitempty"`
	Status    string `json:"status,omitempty"`
	Text      string `json:"text,omitempty"`
}

type acpOrchestratorTranscriptResponse struct {
	Bridge    acpBridgeInfo                   `json:"bridge"`
	Items     []acpOrchestratorTranscriptItem `json:"items,omitempty"`
	Truncated bool                            `json:"truncated,omitempty"`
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
	b.orchestratorMcp = &v
	b.mu.Unlock()
}

func (b *acpBridge) isOrchestratorMcpEnabled() bool {
	b.mu.Lock()
	override := b.orchestratorMcp
	sock := b.muxSocket
	b.mu.Unlock()
	if override != nil {
		return *override
	}
	return isOrchestratorMcpEnabledForSocket(sock, osEnvironSlice())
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
	return b.handoffParent == "" && (b.muxSession != "" || b.muxSocket != "")
}

// injectOrchestratorMcpServer adds the built-in "monkeymux" stdio MCP server
// entry into ACP session setup requests when the bridge belongs to a MonkeyMux
// session and no "monkeymux" entry is already present.
func (b *acpBridge) injectOrchestratorMcpServer(raw json.RawMessage) json.RawMessage {
	if !b.offersOrchestratorMcp() {
		return raw
	}
	var msg map[string]json.RawMessage
	if json.Unmarshal(raw, &msg) != nil {
		return raw
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(msg["params"], &params) != nil || params == nil {
		return raw
	}
	var servers []json.RawMessage
	if rawServers, ok := params["mcpServers"]; ok && len(bytes.TrimSpace(rawServers)) > 0 && string(bytes.TrimSpace(rawServers)) != "null" {
		if json.Unmarshal(rawServers, &servers) != nil {
			return raw
		}
	}
	for _, server := range servers {
		var entry struct {
			Name string `json:"name"`
		}
		if json.Unmarshal(server, &entry) == nil && strings.EqualFold(strings.TrimSpace(entry.Name), orchestratorMcpServerName) {
			return raw
		}
	}
	session, socket, windowID, bridgeID := b.orchestratorContext()
	exe, exeArgs, err := orchestratorMcpCommandSpec(socket, session, windowID, "", bridgeID)
	if err != nil {
		return raw
	}
	entry := map[string]any{
		"name":    orchestratorMcpServerName,
		"command": exe,
		"args":    exeArgs,
		"env":     []any{},
	}
	if b.isAcpV2() {
		entry["type"] = "stdio"
	}
	encodedEntry, err := json.Marshal(entry)
	if err != nil {
		return raw
	}
	servers = append(servers, encodedEntry)
	encodedServers, err := json.Marshal(servers)
	if err != nil {
		return raw
	}
	params["mcpServers"] = encodedServers
	encodedParams, err := json.Marshal(params)
	if err != nil {
		return raw
	}
	msg["params"] = encodedParams
	encoded, err := json.Marshal(msg)
	if err != nil || len(encoded) > acpMaxFrameBytes {
		return raw
	}
	return encoded
}

func (b *acpBridge) handleOrchestratorTranscriptCommand(conn net.Conn, message acpWireMessage) {
	if !b.isOrchestratorMcpEnabled() {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   orchestratorMcpDisabledErrMsg,
		})
		return
	}
	var req acpOrchestratorTranscriptRequest
	if len(message.Data) > 0 {
		_ = json.Unmarshal(message.Data, &req)
	}
	maxEntries := req.MaxEntries
	if maxEntries <= 0 {
		maxEntries = 40
	}
	if maxEntries > orchestratorAcpMaxTranscriptEntries {
		maxEntries = orchestratorAcpMaxTranscriptEntries
	}
	maxChars := req.MaxChars
	if maxChars <= 0 {
		maxChars = 24000
	}
	if maxChars > orchestratorAcpMaxTranscriptChars {
		maxChars = orchestratorAcpMaxTranscriptChars
	}
	resp := b.orchestratorTranscriptSnapshot(maxEntries, maxChars)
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
}

func (b *acpBridge) orchestratorTranscriptSnapshot(maxEntries, maxChars int) acpOrchestratorTranscriptResponse {
	b.mu.Lock()
	info := b.snapshotLocked()
	type trackedItem struct {
		item      acpOrchestratorTranscriptItem
		messageID string
		isDelta   bool
	}
	type msgKey struct {
		role      string
		sessionID string
		messageID string
	}
	tracked := make([]trackedItem, 0, len(b.transcript.entries))
	byMessageID := map[msgKey]int{}
	for _, entry := range b.transcript.entries {
		if b.stagedLoadLocked(entry) != nil {
			continue
		}
		extracted, ok := extractOrchestratorTranscriptItem(entry)
		if !ok {
			continue
		}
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
					continue
				}
			}
		}
		tracked = append(tracked, trackedItem(extracted))
	}
	b.mu.Unlock()

	items := make([]acpOrchestratorTranscriptItem, 0, len(tracked))
	for _, t := range tracked {
		if t.item.Kind == "message" && strings.TrimSpace(t.item.Text) == "" {
			continue
		}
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
				limit := maxChars - 32
				if len(item.Text) > limit {
					item.Text = trimUTF8Suffix(item.Text, limit)
				}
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
		Bridge:    info,
		Items:     kept,
		Truncated: truncated,
	}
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
	if !b.isOrchestratorMcpEnabled() {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   orchestratorMcpDisabledErrMsg,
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
	dispatched := make(chan struct{}, 1)
	done := make(chan promptOutcome, 1)
	go func() {
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go func() {
			select {
			case <-b.done:
				cancel()
			case <-ctx.Done():
			}
		}()
		res, err := b.hostPromptInternal(ctx, sessionID, req.Text, b.isOrchestratorMcpEnabled, func() {
			select {
			case dispatched <- struct{}{}:
			default:
			}
		})
		if errors.Is(err, errAcpHostPromptAborted) {
			err = errors.New(orchestratorMcpDisabledErrMsg)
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
			resp = acpOrchestratorPromptResponse{
				Status:    "running",
				SessionID: sessionID,
			}
		case <-peerClosed:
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
	if !b.isOrchestratorMcpEnabled() {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   orchestratorMcpDisabledErrMsg,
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
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorTranscriptCommand,
		acpOrchestratorTranscriptRequest{MaxEntries: maxEntries, MaxChars: maxChars},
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
