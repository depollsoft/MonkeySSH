package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
	"sync"
	"time"
)

// The bridge normally only relays: a client (the MonkeySSH app) speaks ACP to
// the provider through it. For agent handoff the bridge also speaks ACP
// itself, so one agent's task reaches another while no client is attached.
//
// Everything the bridge sends goes down the same path as a client's frame
// (forwardInput), so its requests count as turns in flight, its prompts are
// in the transcript a later client is sent, and a turn it started raises the
// same notifications as any other.
const (
	// acpHostPromptMethod tells clients that the bridge sent a prompt to a
	// session, so they can show it and treat the turn as running. It takes a
	// place in the replay sequence: a client that comes back is sent only
	// what it missed, and an agent need not echo the prompt.
	acpHostPromptMethod = "monkeyssh/host/prompt"

	acpHostMessageMaxBytes      = 256 * 1024
	acpHostTurnMaxBytes         = 512 * 1024
	acpHostMaxTrackedMessages   = 64
	acpHostMaxEvictedMessageIDs = 256
	acpHostMaxTrackedToolCalls  = 256
)

var (
	// acpHostQuietPeriod is how long a session must have had no turn or
	// session setup in flight before the bridge prompts it, while a client
	// that keeps its own queue is attached. Such a client sends its queued
	// prompt the moment a turn ends; the pause lets that go first.
	acpHostQuietPeriod = 750 * time.Millisecond
	acpHostIdlePoll    = 100 * time.Millisecond
	// acpHostExitGrace is how long a request waits for an answer the
	// provider wrote just before it exited.
	acpHostExitGrace = 500 * time.Millisecond

	errAcpHostProviderGone = errors.New("the agent is no longer running")
)

// acpHostRPCError is the provider's error answer to a bridge request.
type acpHostRPCError struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data,omitempty"`
}

func (e *acpHostRPCError) Error() string { return e.Message }

type acpHostMessage struct {
	messageID string
	text      strings.Builder
}

// acpHostTurn gathers the agent's message while a bridge prompt runs. The
// result of a turn is its last message in first-seen order: text after the
// last tool call, or the message before that when the agent ended on a tool
// call. Updates to an earlier known messageId replace or append in place
// without overtaking newer messages.
type acpHostTurn struct {
	messages       []*acpHostMessage
	byID           map[string]*acpHostMessage
	active         *acpHostMessage
	totalBytes     int
	evictedIDs     map[string]struct{}
	evictedIDOrder []string
	seenTools      map[string]struct{}
	seenToolOrder  []string
	idle           chan acpStateUpdate
}

func (t *acpHostTurn) rotate() {
	t.active = nil
}

func acpNormalizeMessageID(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return ""
	}
	var s string
	if json.Unmarshal(trimmed, &s) == nil {
		return s
	}
	return string(trimmed)
}

func acpUpdateToolCallID(data json.RawMessage) string {
	var envelope struct {
		Params struct {
			Update struct {
				ToolCallID string `json:"toolCallId"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &envelope) != nil {
		return ""
	}
	return envelope.Params.Update.ToolCallID
}

func (t *acpHostTurn) recordToolStart(toolCallID string) bool {
	if toolCallID == "" {
		return false
	}
	if _, seen := t.seenTools[toolCallID]; seen {
		return false
	}
	if t.seenTools == nil {
		t.seenTools = make(map[string]struct{})
	}
	t.seenTools[toolCallID] = struct{}{}
	t.seenToolOrder = append(t.seenToolOrder, toolCallID)
	for len(t.seenToolOrder) > acpHostMaxTrackedToolCalls {
		oldest := t.seenToolOrder[0]
		t.seenToolOrder = t.seenToolOrder[1:]
		delete(t.seenTools, oldest)
	}
	return true
}

func (t *acpHostTurn) isEvictedMessageID(messageID string) bool {
	if messageID == "" || t.evictedIDs == nil {
		return false
	}
	_, evicted := t.evictedIDs[messageID]
	return evicted
}

func (t *acpHostTurn) appendMessage(messageID string) *acpHostMessage {
	msg := &acpHostMessage{messageID: messageID}
	t.messages = append(t.messages, msg)
	if messageID != "" {
		if t.byID == nil {
			t.byID = make(map[string]*acpHostMessage)
		}
		t.byID[messageID] = msg
	}
	t.active = msg
	return msg
}

func (t *acpHostTurn) writeMessageText(msg *acpHostMessage, text string) {
	if text == "" {
		return
	}
	remaining := acpHostMessageMaxBytes - msg.text.Len()
	if remaining <= 0 {
		return
	}
	if len(text) > remaining {
		text = text[:remaining]
	}
	msg.text.WriteString(text)
	t.totalBytes += len(text)
}

func (t *acpHostTurn) replaceMessageText(msg *acpHostMessage, text string) {
	t.totalBytes -= msg.text.Len()
	msg.text.Reset()
	t.writeMessageText(msg, text)
}

func (t *acpHostTurn) trim() {
	for len(t.messages) > 1 && (len(t.messages) > acpHostMaxTrackedMessages || t.totalBytes > acpHostTurnMaxBytes) {
		oldest := t.messages[0]
		t.messages[0] = nil
		t.messages = t.messages[1:]
		t.totalBytes -= oldest.text.Len()
		if t.active == oldest {
			t.active = nil
		}
		if oldest.messageID != "" {
			delete(t.byID, oldest.messageID)
			if t.evictedIDs == nil {
				t.evictedIDs = make(map[string]struct{})
			}
			if _, exists := t.evictedIDs[oldest.messageID]; !exists {
				t.evictedIDs[oldest.messageID] = struct{}{}
				t.evictedIDOrder = append(t.evictedIDOrder, oldest.messageID)
				for len(t.evictedIDOrder) > acpHostMaxEvictedMessageIDs {
					dropped := t.evictedIDOrder[0]
					t.evictedIDOrder = t.evictedIDOrder[1:]
					delete(t.evictedIDs, dropped)
				}
			}
		}
	}
}

func (t *acpHostTurn) observe(kind string, data json.RawMessage) {
	switch kind {
	case "tool_call":
		if toolID := acpUpdateToolCallID(data); toolID != "" {
			t.recordToolStart(toolID)
		}
		t.rotate()
	case "tool_call_update":
		if toolID := acpUpdateToolCallID(data); toolID != "" && t.recordToolStart(toolID) {
			t.rotate()
		}
	case "agent_message_chunk":
		chunk := parseAcpTextChunk(data)
		if chunk == nil {
			return
		}
		messageID := acpNormalizeMessageID(chunk.update["messageId"])
		var target *acpHostMessage
		if messageID != "" {
			if t.isEvictedMessageID(messageID) {
				return
			}
			if existing := t.byID[messageID]; existing != nil {
				target = existing
			} else {
				target = t.appendMessage(messageID)
			}
		} else {
			if t.active == nil || t.active.messageID != "" {
				t.appendMessage("")
			}
			target = t.active
		}
		t.writeMessageText(target, chunk.text.String())
		t.trim()
	case "agent_message":
		t.observeWholeMessage(data)
	}
}

func (t *acpHostTurn) observeWholeMessage(data json.RawMessage) {
	var envelope struct {
		Params struct {
			Update map[string]json.RawMessage `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &envelope) != nil {
		return
	}
	rawContent, hasContent := envelope.Params.Update["content"]
	if !hasContent {
		return
	}
	var assembled strings.Builder
	trimmed := bytes.TrimSpace(rawContent)
	if len(trimmed) > 0 && string(trimmed) != "null" {
		var blocks []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(trimmed, &blocks) != nil {
			return
		}
		for _, block := range blocks {
			if block.Type != "text" || block.Text == "" {
				continue
			}
			remaining := acpHostMessageMaxBytes - assembled.Len()
			if remaining <= 0 {
				break
			}
			if len(block.Text) > remaining {
				assembled.WriteString(block.Text[:remaining])
				break
			}
			assembled.WriteString(block.Text)
		}
	}
	messageID := acpNormalizeMessageID(envelope.Params.Update["messageId"])
	var target *acpHostMessage
	if messageID != "" {
		if t.isEvictedMessageID(messageID) {
			return
		}
		if existing := t.byID[messageID]; existing != nil {
			target = existing
		} else {
			target = t.appendMessage(messageID)
		}
	} else {
		target = t.appendMessage("")
	}
	t.replaceMessageText(target, assembled.String())
	t.trim()
}

func (t *acpHostTurn) observeState(update acpStateUpdate) {
	if update.State != "idle" || t.idle == nil {
		return
	}
	select {
	case t.idle <- update:
	default:
	}
}

func (t *acpHostTurn) message() string {
	for i := len(t.messages) - 1; i >= 0; i-- {
		if text := strings.TrimSpace(t.messages[i].text.String()); text != "" {
			return text
		}
	}
	return ""
}

// acpHostTurnResult is how a bridge prompt ended.
type acpHostTurnResult struct {
	stopReason string
	message    string
}

// hostSend sends a request to the provider as the bridge and returns the
// channel its answer arrives on.
func (b *acpBridge) hostSend(method string, params any) (string, <-chan acpEnvelope, error) {
	b.mu.Lock()
	if b.state != "running" {
		b.mu.Unlock()
		return "", nil, errAcpHostProviderGone
	}
	b.hostNextID++
	encodedID, _ := json.Marshal(fmt.Sprintf("monkeymux-host-%d", b.hostNextID))
	rawID := json.RawMessage(encodedID)
	key := acpRequestKey(rawID)
	waiter := make(chan acpEnvelope, 1)
	if b.hostWaiters == nil {
		b.hostWaiters = map[string]chan acpEnvelope{}
	}
	b.hostWaiters[key] = waiter
	b.mu.Unlock()
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      rawID,
		"method":  method,
		"params":  params,
	})
	if err == nil && len(data) > acpMaxFrameBytes {
		err = errors.New("request exceeds the bridge frame limit")
	}
	if err == nil {
		err = b.forwardInput(data, parseAcpEnvelope(data))
	}
	if err != nil {
		b.hostForget(key)
		return "", nil, err
	}
	return key, waiter, nil
}

func (b *acpBridge) hostForget(key string) {
	b.mu.Lock()
	delete(b.hostWaiters, key)
	b.mu.Unlock()
}

// hostAwait waits for the answer to a request hostSend sent.
func (b *acpBridge) hostAwait(ctx context.Context, key string, waiter <-chan acpEnvelope) (json.RawMessage, error) {
	answer := func(envelope acpEnvelope) (json.RawMessage, error) {
		if len(envelope.Error) > 0 && string(envelope.Error) != "null" {
			rpcError := &acpHostRPCError{}
			if json.Unmarshal(envelope.Error, rpcError) != nil || rpcError.Message == "" {
				rpcError.Message = "the agent reported an error"
			}
			return nil, rpcError
		}
		return envelope.Result, nil
	}
	select {
	case envelope := <-waiter:
		return answer(envelope)
	case <-ctx.Done():
		b.hostForget(key)
		return nil, ctx.Err()
	case <-b.providerDone:
	case <-b.done:
	}
	// The answer may have been read just before the provider went away.
	grace := time.NewTimer(acpHostExitGrace)
	defer grace.Stop()
	select {
	case envelope := <-waiter:
		return answer(envelope)
	case <-grace.C:
		b.hostForget(key)
		return nil, errAcpHostProviderGone
	}
}

// hostRequest sends a request to the provider as the bridge and waits for
// its answer.
func (b *acpBridge) hostRequest(ctx context.Context, method string, params any) (json.RawMessage, error) {
	key, waiter, err := b.hostSend(method, params)
	if err != nil {
		return nil, err
	}
	return b.hostAwait(ctx, key, waiter)
}

// hostNotify sends a notification to the provider as the bridge.
func (b *acpBridge) hostNotify(method string, params any) error {
	data, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "method": method, "params": params})
	if err != nil {
		return err
	}
	return b.forwardInput(data, parseAcpEnvelope(data))
}

func (b *acpBridge) hostSessionBusyLocked(sessionID string) bool {
	return b.push.promptInFlightLocked(sessionID) ||
		b.hostTurns[sessionID] != nil ||
		b.rewindInFlightLocked(sessionID) ||
		len(b.loadingSessions) > 0 ||
		len(b.sessionSetupRequests) > 0
}

// hostPromptWaitsLocked reports whether a prompt of the bridge's own has to
// wait: sessionID is busy or has a prompt on its way to the agent, or the next
// one of the user's queue is about to go.
func (b *acpBridge) hostPromptWaitsLocked(sessionID string) bool {
	for id, session := range b.inFlightPromptSessions {
		// One that was sent counts until its turn ends, which hostSessionBusyLocked
		// sees. The agent may answer it later than that.
		if _, sent := b.push.prompts[id]; session == sessionID && !sent {
			return true
		}
	}
	return b.hostSessionBusyLocked(sessionID) ||
		b.queuedPromptIsNextLocked(sessionID) && !b.queueSessionBusyLocked(sessionID)
}

// queuedPromptIsNextLocked reports whether the user has a prompt in
// sessionID's queue, which goes before the bridge's own. One that is being
// edited, or that the agent did not take, holds nothing up.
func (b *acpBridge) queuedPromptIsNextLocked(sessionID string) bool {
	queue := b.queues[sessionID]
	return queue != nil && queue.sending && len(queue.prompts) > 0 &&
		!b.identityHoldsLocked(queue.prompts[0].heldBy, b.clock())
}

// clientKeepsQueueLocked reports whether a client is attached that does not
// queue in the bridge. It sends from its own queue the moment a turn ends.
func (b *acpBridge) clientKeepsQueueLocked() bool {
	for _, client := range b.clients {
		if !client.sharedQueue {
			return true
		}
	}
	return false
}

// countWaitingPrompt counts a prompt the bridge has taken but not sent yet as
// work of sessionID, so that an agent that waits for the chat does not find it
// idle. The function it returns ends that, and may be called more than once.
func (b *acpBridge) countWaitingPrompt(sessionID string) func() {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.waitingPrompts == nil {
		b.waitingPrompts = map[string]int{}
	}
	b.waitingPrompts[sessionID]++
	return sync.OnceFunc(func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		if b.waitingPrompts[sessionID]--; b.waitingPrompts[sessionID] == 0 {
			delete(b.waitingPrompts, sessionID)
		}
	})
}

func (b *acpBridge) waitingSessionRefsLocked() []string {
	var refs []string
	for session := range b.waitingPrompts {
		refs = append(refs, acpPushSessionIDRef(session))
	}
	slices.Sort(refs)
	return refs
}

func (b *acpBridge) hostPromptSlot(sessionID string) chan struct{} {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.hostPromptLocks == nil {
		b.hostPromptLocks = map[string]chan struct{}{}
	}
	slot := b.hostPromptLocks[sessionID]
	if slot == nil {
		slot = make(chan struct{}, 1)
		b.hostPromptLocks[sessionID] = slot
	}
	return slot
}

func (b *acpBridge) acquireHostPromptSlot(
	ctx context.Context,
	sessionID string,
	beforeSend func() bool,
) (func(), error) {
	slot := b.hostPromptSlot(sessionID)
	if beforeSend != nil && !beforeSend() {
		return nil, errAcpHostPromptAborted
	}
	select {
	case slot <- struct{}{}:
		return func() { <-slot }, nil
	default:
	}
	ticker := time.NewTicker(acpHostIdlePoll)
	defer ticker.Stop()
	for {
		if beforeSend != nil && !beforeSend() {
			return nil, errAcpHostPromptAborted
		}
		select {
		case slot <- struct{}{}:
			return func() { <-slot }, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-b.done:
			return nil, errAcpHostProviderGone
		case <-ticker.C:
		}
	}
}

// waitHostIdle waits until the bridge may prompt sessionID: no prompt of that
// session and no session setup is in flight, no prompt of the user is next in
// its queue, and with a client attached that keeps its own queue that has been
// so for acpHostQuietPeriod.
func (b *acpBridge) waitHostIdle(ctx context.Context, sessionID string) error {
	return b.waitHostIdleWithGate(ctx, sessionID, nil)
}

func (b *acpBridge) waitHostIdleWithGate(
	ctx context.Context,
	sessionID string,
	beforeSend func() bool,
) error {
	var idleSince time.Time
	ticker := time.NewTicker(acpHostIdlePoll)
	defer ticker.Stop()
	for {
		if beforeSend != nil && !beforeSend() {
			return errAcpHostPromptAborted
		}
		b.mu.Lock()
		running := b.state == "running"
		busy := b.hostPromptWaitsLocked(sessionID)
		// The queue also waits for other requests, such as a changed option,
		// and the bridge does not wait longer than the pause for those.
		quiet := b.clientKeepsQueueLocked() || b.queuedPromptIsNextLocked(sessionID)
		b.mu.Unlock()
		switch {
		case !running:
			return errAcpHostProviderGone
		case busy:
			idleSince = time.Time{}
		case !quiet:
			return nil
		case idleSince.IsZero():
			idleSince = time.Now()
		case time.Since(idleSince) >= acpHostQuietPeriod:
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-b.done:
			return errAcpHostProviderGone
		case <-ticker.C:
		}
	}
}

var errAcpHostPromptAborted = errors.New("host prompt aborted before send")

func stricterAcpPermissionPolicy(a, b string) string {
	a = normalizeAcpPermissionPolicy(a)
	b = normalizeAcpPermissionPolicy(b)
	if a == "" {
		return b
	}
	if b == "" {
		return a
	}
	if acpPermissionPolicyRank(b) < acpPermissionPolicyRank(a) {
		return b
	}
	return a
}

func (b *acpBridge) childRetainedPermissionPolicyLocked(sessionID string) string {
	if sessionID == "" {
		return ""
	}
	index, ok := b.childIndex[sessionID]
	if !ok || index < 0 || index >= len(b.childAssociations) {
		return ""
	}
	meta, ok := parseAcpChildMonkeySSHMeta(b.childAssociations[index].Update.Meta)
	if !ok {
		return ""
	}
	return normalizeAcpPermissionPolicy(meta.PermissionPolicy)
}

func parseAcpRequestPermissionPolicy(requestParams json.RawMessage) string {
	if len(requestParams) == 0 {
		return ""
	}
	var params struct {
		Meta json.RawMessage `json:"_meta"`
	}
	if json.Unmarshal(requestParams, &params) != nil || len(params.Meta) == 0 {
		return ""
	}
	meta, ok := parseAcpChildMonkeySSHMeta(params.Meta)
	if !ok {
		return ""
	}
	return normalizeAcpPermissionPolicy(meta.PermissionPolicy)
}

func (b *acpBridge) hostAutoApproveForSessionLocked(sessionID string) bool {
	return b.hostPermissionPolicyForSessionLocked(sessionID) == acpPermissionPolicyYolo
}

func (b *acpBridge) hostPermissionPolicyForSessionLocked(sessionID string) string {
	seen := map[string]bool{}
	resolved := ""
	hasExplicit := false
	for current := sessionID; current != "" && !seen[current]; {
		seen[current] = true
		if policy, ok := b.hostPermissionPolicyBySession[current]; ok && policy != "" {
			resolved = stricterAcpPermissionPolicy(resolved, policy)
			hasExplicit = true
		} else if enabled, ok := b.hostAutoApproveBySession[current]; ok {
			if enabled {
				resolved = stricterAcpPermissionPolicy(resolved, acpPermissionPolicyYolo)
			} else {
				resolved = stricterAcpPermissionPolicy(resolved, acpPermissionPolicyAsk)
			}
			hasExplicit = true
		}
		if childPolicy := b.childRetainedPermissionPolicyLocked(current); childPolicy != "" {
			resolved = stricterAcpPermissionPolicy(resolved, childPolicy)
		}
		// A child a rewind removed keeps to what its parent's chat allows.
		parent := b.childParentLocked(current)
		if parent == "" {
			parent = b.rootSessionIDLocked(current)
		}
		current = parent
	}
	bridgePolicy := normalizeAcpPermissionPolicy(b.hostPermissionPolicy)
	if bridgePolicy == "" && b.hostAutoApprove {
		bridgePolicy = acpPermissionPolicyYolo
	}
	if !hasExplicit || !b.hostSessionScopedPolicy {
		resolved = stricterAcpPermissionPolicy(resolved, bridgePolicy)
	}
	return resolved
}

func (b *acpBridge) hostReadOnlyAutoApproveReadsForSessionLocked(sessionID string) bool {
	seen := map[string]bool{}
	for current := sessionID; current != "" && !seen[current]; {
		seen[current] = true
		if enabled, ok := b.hostReadOnlyAutoApproveReadsBySession[current]; ok {
			return enabled
		}
		parent := b.childParentLocked(current)
		if parent == "" {
			parent = b.rootSessionIDLocked(current)
		}
		current = parent
	}
	return b.hostReadOnlyAutoApproveReads
}

type acpPendingPermissionMeta struct {
	rawID     json.RawMessage
	sessionID string
	params    json.RawMessage
	rawData   json.RawMessage
}

type acpHostTrackedToolCall struct {
	kind               string
	hasNonReadKind     bool
	hasMutationContent bool
}

type acpHostPermissionDecision int

const (
	acpHostPermissionRelay acpHostPermissionDecision = iota
	acpHostPermissionApprove
	acpHostPermissionDeny
)

const (
	acpHostMaxTrackedToolCallMeta     = 512
	acpHostMaxEvictedToolCallMeta     = 1024
	acpHostMaxEvictedOverflowSessions = 256
)

func isAcpReadToolKind(kind string) bool {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "read", "search", "think":
		return true
	default:
		return false
	}
}

func acpContentContainsMutation(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return false
	}
	checkOne := func(item json.RawMessage) bool {
		var obj struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(item, &obj) != nil {
			return true
		}
		switch strings.ToLower(strings.TrimSpace(obj.Type)) {
		case "content", "terminal":
			return false
		default:
			// "diff", "session_reference", or unknown content fails closed.
			return true
		}
	}
	if trimmed[0] == '[' {
		var items []json.RawMessage
		if json.Unmarshal(trimmed, &items) != nil {
			return true
		}
		for _, item := range items {
			if checkOne(item) {
				return true
			}
		}
		return false
	}
	return checkOne(trimmed)
}

func (b *acpBridge) observeHostToolCallUpdateLocked(sessionID, kind string, params json.RawMessage) {
	if sessionID == "" || len(params) == 0 {
		return
	}
	var payload struct {
		Update struct {
			ToolCallID json.RawMessage `json:"toolCallId"`
			Kind       string          `json:"kind"`
			Content    json.RawMessage `json:"content"`
		} `json:"update"`
	}
	if json.Unmarshal(params, &payload) != nil {
		return
	}
	toolCallID := acpJSONIdentifier(payload.Update.ToolCallID)
	if toolCallID == "" {
		return
	}
	key := sessionID + "\x00" + toolCallID
	if b.hostToolCalls == nil {
		b.hostToolCalls = map[string]acpHostTrackedToolCall{}
	}
	entry, exists := b.hostToolCalls[key]
	if !exists {
		if _, wasEvictedUnsafe := b.hostEvictedToolCalls[key]; wasEvictedUnsafe {
			entry.hasNonReadKind = true
			entry.hasMutationContent = true
		}
	}
	if toolKind := strings.TrimSpace(payload.Update.Kind); toolKind != "" {
		entry.kind = toolKind
		if !isAcpReadToolKind(toolKind) {
			entry.hasNonReadKind = true
		}
	}
	if acpContentContainsMutation(payload.Update.Content) {
		entry.hasMutationContent = true
	}
	b.hostToolCalls[key] = entry
	if !exists {
		b.hostToolCallOrder = append(b.hostToolCallOrder, key)
		for len(b.hostToolCallOrder) > acpHostMaxTrackedToolCallMeta {
			oldest := b.hostToolCallOrder[0]
			b.hostToolCallOrder = b.hostToolCallOrder[1:]
			evicted := b.hostToolCalls[oldest]
			delete(b.hostToolCalls, oldest)
			if evicted.hasNonReadKind || evicted.hasMutationContent {
				b.recordEvictedUnsafeToolCallLocked(oldest)
			}
		}
	}
}

func (b *acpBridge) recordEvictedUnsafeToolCallLocked(key string) {
	if b.hostEvictedToolCalls == nil {
		b.hostEvictedToolCalls = map[string]struct{}{}
	}
	if _, exists := b.hostEvictedToolCalls[key]; exists {
		return
	}
	b.hostEvictedToolCalls[key] = struct{}{}
	b.hostEvictedToolCallOrder = append(b.hostEvictedToolCallOrder, key)
	for len(b.hostEvictedToolCallOrder) > acpHostMaxEvictedToolCallMeta {
		dropped := b.hostEvictedToolCallOrder[0]
		b.hostEvictedToolCallOrder = b.hostEvictedToolCallOrder[1:]
		delete(b.hostEvictedToolCalls, dropped)
		sessionID, _, _ := strings.Cut(dropped, "\x00")
		if sessionID == "" {
			b.hostEvictedToolCallsOverflow = true
			continue
		}
		if b.hostEvictedOverflowSessions == nil {
			b.hostEvictedOverflowSessions = map[string]bool{}
		}
		if !b.hostEvictedOverflowSessions[sessionID] {
			if len(b.hostEvictedOverflowSessions) >= acpHostMaxEvictedOverflowSessions {
				b.hostEvictedToolCallsOverflow = true
			} else {
				b.hostEvictedOverflowSessions[sessionID] = true
			}
		}
	}
}

func (b *acpBridge) acpIsReadOnlyPermissionRequestLocked(sessionID string, requestParams json.RawMessage) bool {
	if acpIsInteractionPermission(requestParams) {
		return false
	}
	var params struct {
		ToolCall *struct {
			ToolCallID json.RawMessage `json:"toolCallId"`
			Kind       string          `json:"kind"`
			Content    json.RawMessage `json:"content"`
		} `json:"toolCall"`
		Subject *struct {
			Type     string `json:"type"`
			ToolCall *struct {
				ToolCallID json.RawMessage `json:"toolCallId"`
				Kind       string          `json:"kind"`
				Content    json.RawMessage `json:"content"`
			} `json:"toolCall"`
		} `json:"subject"`
	}
	if json.Unmarshal(requestParams, &params) != nil {
		return false
	}
	if params.Subject != nil {
		subjectType := strings.ToLower(strings.TrimSpace(params.Subject.Type))
		if subjectType != "" && subjectType != "tool_call" {
			return false
		}
	}
	var requestKind string
	var hasMutationContent bool
	if params.ToolCall != nil {
		requestKind = strings.TrimSpace(params.ToolCall.Kind)
		if acpContentContainsMutation(params.ToolCall.Content) {
			hasMutationContent = true
		}
	}
	if params.Subject != nil && params.Subject.ToolCall != nil {
		subjKind := strings.TrimSpace(params.Subject.ToolCall.Kind)
		if subjKind != "" {
			if requestKind != "" && !strings.EqualFold(requestKind, subjKind) {
				return false
			}
			if requestKind == "" {
				requestKind = subjKind
			}
		}
		if acpContentContainsMutation(params.Subject.ToolCall.Content) {
			hasMutationContent = true
		}
	}
	if hasMutationContent {
		return false
	}
	if requestKind != "" && !isAcpReadToolKind(requestKind) {
		return false
	}
	if b.hostEvictedToolCallsOverflow || (sessionID != "" && b.hostEvictedOverflowSessions[sessionID]) {
		return false
	}
	toolCallID := acpPermissionToolCallID(requestParams)
	var tracked acpHostTrackedToolCall
	if sessionID != "" && toolCallID != "" {
		key := sessionID + "\x00" + toolCallID
		if _, evictedUnsafe := b.hostEvictedToolCalls[key]; evictedUnsafe {
			return false
		}
		if b.hostToolCalls != nil {
			tracked = b.hostToolCalls[key]
		}
	}
	if tracked.hasNonReadKind || tracked.hasMutationContent {
		return false
	}
	resolvedKind := requestKind
	if resolvedKind == "" {
		resolvedKind = tracked.kind
	}
	return isAcpReadToolKind(resolvedKind)
}

func (b *acpBridge) acpIsSafeReadOnlyInteractionQuestionLocked(sessionID string, requestParams json.RawMessage) bool {
	ids := parseAcpPermissionIdentifiers(requestParams)
	if !ids.anyInteraction || ids.conflicting || ids.canonicalID == "" {
		return false
	}
	var params struct {
		ToolCall *struct {
			Kind    string          `json:"kind"`
			Content json.RawMessage `json:"content"`
		} `json:"toolCall"`
		Subject *struct {
			Type     string `json:"type"`
			ToolCall *struct {
				Kind    string          `json:"kind"`
				Content json.RawMessage `json:"content"`
			} `json:"toolCall"`
		} `json:"subject"`
	}
	if json.Unmarshal(requestParams, &params) != nil {
		return false
	}
	if params.Subject != nil {
		subjectType := strings.ToLower(strings.TrimSpace(params.Subject.Type))
		if subjectType != "" && subjectType != "tool_call" {
			return false
		}
	}
	if params.ToolCall != nil {
		if k := strings.TrimSpace(params.ToolCall.Kind); k != "" && !isAcpReadToolKind(k) {
			return false
		}
		if acpContentContainsMutation(params.ToolCall.Content) {
			return false
		}
	}
	if params.Subject != nil && params.Subject.ToolCall != nil {
		if k := strings.TrimSpace(params.Subject.ToolCall.Kind); k != "" && !isAcpReadToolKind(k) {
			return false
		}
		if acpContentContainsMutation(params.Subject.ToolCall.Content) {
			return false
		}
	}
	if b.hostEvictedToolCallsOverflow || (sessionID != "" && b.hostEvictedOverflowSessions[sessionID]) {
		return false
	}
	if sessionID != "" {
		key := sessionID + "\x00" + ids.canonicalID
		if _, evictedUnsafe := b.hostEvictedToolCalls[key]; evictedUnsafe {
			return false
		}
		if b.hostToolCalls != nil {
			tracked := b.hostToolCalls[key]
			if tracked.hasNonReadKind || tracked.hasMutationContent ||
				(tracked.kind != "" && !isAcpReadToolKind(tracked.kind)) {
				return false
			}
		}
	}
	return true
}

func (b *acpBridge) hostPermissionDecisionForSessionLocked(sessionID string, requestParams json.RawMessage) acpHostPermissionDecision {
	policy := stricterAcpPermissionPolicy(
		b.hostPermissionPolicyForSessionLocked(sessionID),
		parseAcpRequestPermissionPolicy(requestParams),
	)
	if policy == acpPermissionPolicyReadOnly {
		if b.acpIsSafeReadOnlyInteractionQuestionLocked(sessionID, requestParams) {
			return acpHostPermissionRelay
		}
		if b.acpIsReadOnlyPermissionRequestLocked(sessionID, requestParams) {
			if b.hostReadOnlyAutoApproveReadsForSessionLocked(sessionID) {
				return acpHostPermissionApprove
			}
			return acpHostPermissionRelay
		}
		return acpHostPermissionDeny
	}
	if policy == acpPermissionPolicyYolo {
		return acpHostPermissionApprove
	}
	return acpHostPermissionRelay
}

// hostPrompt sends text to sessionID as a prompt once the session is idle,
// and waits for the turn to end. Attached clients are told about the prompt.
func (b *acpBridge) hostPrompt(ctx context.Context, sessionID string, text string) (acpHostTurnResult, error) {
	return b.hostPromptWhen(ctx, sessionID, text, nil)
}

// hostPromptWhen is hostPrompt with an optional gate run right after the
// session settles idle and immediately before the prompt is sent.
func (b *acpBridge) hostPromptWhen(
	ctx context.Context,
	sessionID string,
	text string,
	beforeSend func() bool,
) (acpHostTurnResult, error) {
	return b.hostPromptInternal(ctx, sessionID, text, beforeSend, nil)
}

func (b *acpBridge) hostPromptInternal(
	ctx context.Context,
	sessionID string,
	text string,
	beforeSend func() bool,
	afterSend func(),
) (acpHostTurnResult, error) {
	return b.hostPromptWithDispatchContext(ctx, ctx, sessionID, text, beforeSend, afterSend)
}

func (b *acpBridge) hostPromptWithDispatchContext(
	dispatchCtx context.Context,
	turnCtx context.Context,
	sessionID string,
	text string,
	beforeSend func() bool,
	afterSend func(),
) (acpHostTurnResult, error) {
	if dispatchCtx == nil {
		dispatchCtx = turnCtx
	}
	releaseSlot, err := b.acquireHostPromptSlot(dispatchCtx, sessionID, beforeSend)
	if err != nil {
		return acpHostTurnResult{}, err
	}
	defer releaseSlot()

	prompt := []map[string]string{{"type": "text", "text": text}}
	turn := &acpHostTurn{idle: make(chan acpStateUpdate, 1)}
	var rawID json.RawMessage
	var key string
	var waiter chan acpEnvelope
	for {
		if err := b.waitHostIdleWithGate(dispatchCtx, sessionID, beforeSend); err != nil {
			return acpHostTurnResult{}, err
		}
		if dispatchCtx.Err() != nil {
			return acpHostTurnResult{}, dispatchCtx.Err()
		}
		if beforeSend != nil && !beforeSend() {
			return acpHostTurnResult{}, errAcpHostPromptAborted
		}
		b.mu.Lock()
		if b.state != "running" {
			b.mu.Unlock()
			return acpHostTurnResult{}, errAcpHostProviderGone
		}
		if b.hostPromptWaitsLocked(sessionID) {
			b.mu.Unlock()
			continue
		}
		b.hostNextID++
		encodedID, _ := json.Marshal(fmt.Sprintf("monkeymux-host-%d", b.hostNextID))
		rawID = json.RawMessage(encodedID)
		key = acpRequestKey(rawID)
		waiter = make(chan acpEnvelope, 1)
		if b.hostWaiters == nil {
			b.hostWaiters = map[string]chan acpEnvelope{}
		}
		b.hostWaiters[key] = waiter
		if b.hostTurns == nil {
			b.hostTurns = map[string]*acpHostTurn{}
		}
		b.hostTurns[sessionID] = turn
		b.mu.Unlock()
		break
	}
	defer func() {
		b.mu.Lock()
		if b.hostTurns[sessionID] == turn {
			delete(b.hostTurns, sessionID)
		}
		b.mu.Unlock()
	}()
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      rawID,
		"method":  acpPromptMethod,
		"params": map[string]any{
			"sessionId": sessionID,
			"prompt":    prompt,
		},
	})
	if err == nil && len(data) > acpMaxFrameBytes {
		err = errors.New("request exceeds the bridge frame limit")
	}
	if err != nil {
		b.hostForget(key)
		return acpHostTurnResult{}, err
	}
	// Tell clients before writing to the provider, so a fast response chunk
	// cannot reach them ahead of the prompt that caused it.
	notice, noticeErr := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpHostPromptMethod,
		"params":  map[string]any{"sessionId": sessionID, "requestId": rawID, "prompt": prompt},
	})
	if noticeErr == nil {
		b.publishNotice(notice, acpEventRoute{})
	}
	if err := b.forwardInput(data, parseAcpEnvelope(data)); err != nil {
		b.hostForget(key)
		// A later client would be sent the notice too.
		b.publishNotice(acpPromptWithdrawnNotice(sessionID, rawID), acpEventRoute{})
		return acpHostTurnResult{}, err
	}
	if afterSend != nil {
		afterSend()
	}
	result, err := b.hostAwait(turnCtx, key, waiter)
	if err != nil {
		b.mu.Lock()
		message := turn.message()
		b.mu.Unlock()
		return acpHostTurnResult{message: message}, err
	}
	var outcome struct {
		StopReason string `json:"stopReason"`
	}
	_ = json.Unmarshal(result, &outcome)
	if outcome.StopReason == "" && b.isAcpV2() {
		update, idleErr := b.hostAwaitIdle(turnCtx, turn.idle)
		b.mu.Lock()
		message := turn.message()
		b.mu.Unlock()
		if idleErr != nil {
			return acpHostTurnResult{message: message}, idleErr
		}
		if update.StopReason == "error" || (len(update.Error) > 0 && string(bytes.TrimSpace(update.Error)) != "null") {
			rpcError := &acpHostRPCError{}
			if json.Unmarshal(update.Error, rpcError) != nil || rpcError.Message == "" {
				rpcError.Message = "the agent reported an error"
			}
			return acpHostTurnResult{stopReason: update.StopReason, message: message}, rpcError
		}
		return acpHostTurnResult{stopReason: update.StopReason, message: message}, nil
	}
	b.mu.Lock()
	message := turn.message()
	b.mu.Unlock()
	return acpHostTurnResult{stopReason: outcome.StopReason, message: message}, nil
}

func (b *acpBridge) hostAwaitIdle(ctx context.Context, idle <-chan acpStateUpdate) (acpStateUpdate, error) {
	select {
	case update := <-idle:
		return update, nil
	case <-ctx.Done():
		return acpStateUpdate{}, ctx.Err()
	case <-b.providerDone:
	case <-b.done:
	}
	grace := time.NewTimer(acpHostExitGrace)
	defer grace.Stop()
	select {
	case update := <-idle:
		return update, nil
	case <-grace.C:
		return acpStateUpdate{}, errAcpHostProviderGone
	}
}

// notifyClients sends every attached client a frame outside the replay
// sequence.
func (b *acpBridge) notifyClients(data json.RawMessage) {
	b.mu.Lock()
	clients := make([]*acpBridgeClient, 0, len(b.clients))
	for _, client := range b.clients {
		clients = append(clients, client)
	}
	b.mu.Unlock()
	for _, client := range clients {
		b.enqueueDirectOutput(client, data)
	}
}

const acpInteractionToolCallPrefix = "interaction_"

func acpJSONString(raw json.RawMessage) string {
	var value string
	if len(raw) == 0 || json.Unmarshal(raw, &value) != nil {
		return ""
	}
	return value
}

func acpJSONIdentifier(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return ""
	}
	if value := acpJSONString(trimmed); value != "" {
		return value
	}
	decoder := json.NewDecoder(bytes.NewReader(trimmed))
	decoder.UseNumber()
	var value any
	if decoder.Decode(&value) == nil {
		if num, ok := value.(json.Number); ok {
			return num.String()
		}
	}
	return ""
}

func acpToolCallObjectID(raw json.RawMessage) (id string, isObject bool, malformed bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return "", false, false
	}
	if trimmed[0] != '{' {
		return "", false, true
	}
	var toolCall struct {
		ToolCallID json.RawMessage `json:"toolCallId"`
	}
	if json.Unmarshal(trimmed, &toolCall) != nil {
		return "", false, true
	}
	return acpJSONIdentifier(toolCall.ToolCallID), true, false
}

type acpPermissionIdentifiers struct {
	canonicalID    string
	conflicting    bool
	anyInteraction bool
}

func parseAcpPermissionIdentifiers(requestParams json.RawMessage) acpPermissionIdentifiers {
	var params struct {
		ToolCall json.RawMessage `json:"toolCall"`
		Subject  json.RawMessage `json:"subject"`
	}
	if json.Unmarshal(requestParams, &params) != nil {
		return acpPermissionIdentifiers{conflicting: true}
	}
	v1ID, hasV1ToolCall, v1Malformed := acpToolCallObjectID(params.ToolCall)
	if v1Malformed {
		return acpPermissionIdentifiers{conflicting: true}
	}

	var subjectType, nestedID, flatID string
	hasSubject := false
	trimmedSubject := bytes.TrimSpace(params.Subject)
	if len(trimmedSubject) > 0 && string(trimmedSubject) != "null" {
		if trimmedSubject[0] != '{' {
			return acpPermissionIdentifiers{conflicting: true}
		}
		var subject struct {
			Type       json.RawMessage `json:"type"`
			ToolCallID json.RawMessage `json:"toolCallId"`
			ToolCall   json.RawMessage `json:"toolCall"`
		}
		if json.Unmarshal(trimmedSubject, &subject) != nil {
			return acpPermissionIdentifiers{conflicting: true}
		}
		hasSubject = true
		subjectType = acpJSONString(subject.Type)
		flatID = acpJSONIdentifier(subject.ToolCallID)
		var nestedMalformed bool
		nestedID, _, nestedMalformed = acpToolCallObjectID(subject.ToolCall)
		if nestedMalformed {
			return acpPermissionIdentifiers{conflicting: true}
		}
	}

	canonicalID := ""
	if hasV1ToolCall {
		canonicalID = v1ID
	} else if hasSubject {
		switch subjectType {
		case "tool_call":
			canonicalID = nestedID
		case "command":
			canonicalID = flatID
		}
	}

	conflicting := (nestedID != "" && flatID != "" && nestedID != flatID) ||
		(v1ID != "" && nestedID != "" && v1ID != nestedID) ||
		(v1ID != "" && flatID != "" && v1ID != flatID)
	anyInteraction := strings.HasPrefix(v1ID, acpInteractionToolCallPrefix) ||
		strings.HasPrefix(nestedID, acpInteractionToolCallPrefix) ||
		strings.HasPrefix(flatID, acpInteractionToolCallPrefix)

	return acpPermissionIdentifiers{
		canonicalID:    canonicalID,
		conflicting:    conflicting,
		anyInteraction: anyInteraction,
	}
}

// acpPermissionToolCallID extracts the toolCallId from a
// session/request_permission params object strictly aligned with Flutter:
// v1 (params.toolCall.toolCallId) and ACP v2 decoded by subject.type
// ("tool_call" -> params.subject.toolCall.toolCallId,
// "command" -> params.subject.toolCallId).
func acpPermissionToolCallID(requestParams json.RawMessage) string {
	return parseAcpPermissionIdentifiers(requestParams).canonicalID
}

// acpIsInteractionPermission reports whether a permission request is an
// interaction_* user-input question or carries conflicting toolCallId fields,
// which must never be auto-approved.
func acpIsInteractionPermission(requestParams json.RawMessage) bool {
	ids := parseAcpPermissionIdentifiers(requestParams)
	return ids.anyInteraction || ids.conflicting
}

// acpIsUserInteractionQuestion reports whether a permission request is a
// well-formed, non-conflicting interaction_* user-input question exempt from
// automatic readOnly denial. Conflicting or malformed identifiers fail closed
// under readOnly.
func acpIsUserInteractionQuestion(requestParams json.RawMessage) bool {
	ids := parseAcpPermissionIdentifiers(requestParams)
	return ids.anyInteraction && !ids.conflicting
}

// acpAllowOnceOption returns the allow-once option of a permission request,
// or nothing when it offers none or is an interaction_* user-input request.
func acpAllowOnceOption(requestParams json.RawMessage) string {
	if acpIsInteractionPermission(requestParams) {
		return ""
	}
	var params struct {
		Options []struct {
			OptionID string `json:"optionId"`
			Kind     string `json:"kind"`
		} `json:"options"`
	}
	if json.Unmarshal(requestParams, &params) != nil {
		return ""
	}
	for _, option := range params.Options {
		if option.Kind == "allow_once" && option.OptionID != "" {
			return option.OptionID
		}
	}
	return ""
}

// acpRejectOnceOption returns the reject-once option of a permission request,
// or nothing when none is offered. Never picks reject_always so a persistent
// provider deny cannot outlive a session's read-only limit.
func acpRejectOnceOption(requestParams json.RawMessage) string {
	var params struct {
		Options []struct {
			OptionID string `json:"optionId"`
			Kind     string `json:"kind"`
		} `json:"options"`
	}
	if json.Unmarshal(requestParams, &params) != nil {
		return ""
	}
	for _, option := range params.Options {
		if option.Kind == "reject_once" && option.OptionID != "" {
			return option.OptionID
		}
	}
	return ""
}

// acpResponseApprovesPermission reports whether a JSON-RPC result for
// session/request_permission approves the request (or fails to parse cleanly
// as a cancellation or rejection).
func acpResponseApprovesPermission(result json.RawMessage, requestParams json.RawMessage) bool {
	if len(bytes.TrimSpace(result)) == 0 {
		return false
	}
	var res struct {
		Outcome struct {
			Outcome  string `json:"outcome"`
			OptionID string `json:"optionId"`
		} `json:"outcome"`
	}
	if json.Unmarshal(result, &res) != nil {
		return true
	}
	if strings.EqualFold(strings.TrimSpace(res.Outcome.Outcome), "cancelled") {
		return false
	}
	if strings.EqualFold(strings.TrimSpace(res.Outcome.Outcome), "selected") {
		var params struct {
			Options []struct {
				OptionID string `json:"optionId"`
				Kind     string `json:"kind"`
			} `json:"options"`
		}
		if json.Unmarshal(requestParams, &params) == nil {
			for _, opt := range params.Options {
				if opt.OptionID == res.Outcome.OptionID {
					kind := strings.ToLower(strings.TrimSpace(opt.Kind))
					return kind != "reject_once" && kind != "reject_always"
				}
			}
		}
		return true
	}
	return true
}

// denyProhibitedPendingPermissionsLocked atomically denies every still-pending
// permission request that is now prohibited under the bridge's live readOnly
// policy and tracked tool-call state. Callers must flush the returned payloads
// via flushHostPermissionDenials after releasing b.mu.
func (b *acpBridge) denyProhibitedPendingPermissionsLocked() (responses []json.RawMessage, resolvedIDs []json.RawMessage) {
	if b.state != "running" || len(b.pendingPermissions) == 0 {
		return nil, nil
	}
	keys := slices.Sorted(maps.Keys(b.pendingPermissions))
	for _, key := range keys {
		meta := b.pendingPermissions[key]
		if _, pending := b.pendingRequests[key]; !pending {
			if _, claimed := b.claimedRequests[key]; !claimed {
				delete(b.pendingPermissions, key)
			}
			continue
		}
		if b.hostPermissionDecisionForSessionLocked(meta.sessionID, meta.params) != acpHostPermissionDeny {
			continue
		}
		delete(b.pendingPermissions, key)
		delete(b.pendingRequests, key)
		delete(b.directed, key)
		delete(b.push.attention, key)
		b.releasePendingReplayLocked(key)
		b.rememberCancelledRequestLocked(key)
		if response := buildAcpHostDenyPermissionResponse(acpEnvelope{ID: meta.rawID, Params: meta.params}); response != nil {
			responses = append(responses, response)
			resolvedIDs = append(resolvedIDs, meta.rawID)
		}
	}
	return responses, resolvedIDs
}

func (b *acpBridge) flushHostPermissionDenials(responses, resolvedIDs []json.RawMessage) bool {
	for _, id := range resolvedIDs {
		b.publishNotice(acpRequestResolvedNotice(id), acpEventRoute{})
	}
	for _, response := range responses {
		if errors.Is(b.queueProviderInput(response, nil), errAcpProviderInputFull) {
			return false
		}
	}
	return true
}

// hostApprovePermission answers a permission request the way the app does
// for a session that approves on its own: with the request's allow-once
// option. Before claiming the request, it revalidates the live permission
// policy and tracked tool state atomically under b.mu so a concurrent
// downgrade to ask or readOnly cannot be bypassed by an already-scheduled
// host approval.
func (b *acpBridge) hostApprovePermission(request acpEnvelope) {
	option := acpAllowOnceOption(request.Params)
	if option == "" {
		return
	}
	key := acpRequestKey(request.ID)
	b.mu.Lock()
	if _, cancelled := b.cancelledRequests[key]; cancelled {
		b.mu.Unlock()
		return
	}
	if _, pending := b.pendingRequests[key]; !pending {
		b.mu.Unlock()
		return
	}
	meta, hasPerm := b.pendingPermissions[key]
	if !hasPerm {
		meta = acpPendingPermissionMeta{
			rawID:     slices.Clone(request.ID),
			sessionID: acpSessionID(request.Params),
			params:    slices.Clone(request.Params),
		}
	}
	switch b.hostPermissionDecisionForSessionLocked(meta.sessionID, meta.params) {
	case acpHostPermissionApprove:
		delete(b.pendingRequests, key)
		if b.claimedRequests == nil {
			b.claimedRequests = map[string]bool{}
		}
		b.claimedRequests[key] = false
		b.mu.Unlock()
		response, err := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      request.ID,
			"result": map[string]any{
				"outcome": map[string]string{"outcome": "selected", "optionId": option},
			},
		})
		if err != nil {
			b.unclaimClientResponse(acpEnvelope{ID: request.ID})
			return
		}
		_ = b.forwardHostApproveInput(response, parseAcpEnvelope(response))
	case acpHostPermissionDeny:
		delete(b.pendingPermissions, key)
		delete(b.pendingRequests, key)
		delete(b.directed, key)
		delete(b.push.attention, key)
		b.releasePendingReplayLocked(key)
		b.rememberCancelledRequestLocked(key)
		denyResp := buildAcpHostDenyPermissionResponse(acpEnvelope{ID: meta.rawID, Params: meta.params})
		b.mu.Unlock()
		if denyResp != nil {
			b.flushHostPermissionDenials([]json.RawMessage{denyResp}, []json.RawMessage{meta.rawID})
		}
	default:
		// Policy downgraded away from YOLO before the scheduled approval ran;
		// leave the request pending for the user and re-relay it to any parent
		// host relay that skipped the original frame while approving was true.
		reRelay := b.hostRelay
		reRelayData := slices.Clone(meta.rawData)
		b.mu.Unlock()
		if reRelay != nil && len(reRelayData) > 0 {
			reRelay(acpHostRelayFrame{
				envelope: parseAcpEnvelope(reRelayData),
				data:     reRelayData,
			})
		}
	}
}

// buildAcpHostDenyPermissionResponse builds the JSON-RPC response rejecting a
// permission request under a readOnly policy, picking reject_once when offered
// or cancelling otherwise.
func buildAcpHostDenyPermissionResponse(request acpEnvelope) json.RawMessage {
	outcome := map[string]string{"outcome": "cancelled"}
	if option := acpRejectOnceOption(request.Params); option != "" {
		outcome = map[string]string{"outcome": "selected", "optionId": option}
	}
	response, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      request.ID,
		"result":  map[string]any{"outcome": outcome},
	})
	if err != nil {
		return nil
	}
	return response
}

// hostAnswer answers one of the provider's own requests as the bridge, with
// a result or an error. Like a client's answer, it reaches the provider only
// if no other answer claimed the request first.
func (b *acpBridge) hostAnswer(id json.RawMessage, field string, value any) {
	if response, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, field: value}); err == nil {
		b.hostAnswerRaw(response)
	}
}

// hostAnswerRaw is hostAnswer for an answer that is already encoded.
func (b *acpBridge) hostAnswerRaw(response json.RawMessage) {
	envelope := parseAcpEnvelope(response)
	if b.claimClientResponse(envelope) == acpClaimForward {
		_ = b.forwardInput(response, envelope)
	}
}

// hostPublish puts a frame the bridge wrote itself into the provider's
// output, so it takes a sequence, is replayed to a client that attaches
// later and is read like anything the provider said.
func (b *acpBridge) hostPublish(frame any) bool {
	data, err := json.Marshal(frame)
	return err == nil && b.hostPublishRaw(data)
}

// hostPublishRaw is hostPublish for a frame that is already encoded.
func (b *acpBridge) hostPublishRaw(data json.RawMessage) bool {
	b.mu.Lock()
	running := b.state == "running"
	b.mu.Unlock()
	return running && b.publish("output", data, "", nil)
}

// hostPublishUpdate publishes a live session/update for sessionID.
func (b *acpBridge) hostPublishUpdate(sessionID string, update map[string]any) bool {
	return b.hostPublishUpdateContext(context.Background(), sessionID, update)
}

// hostPublishUpdateContext publishes a live session/update for sessionID,
// stopping its history-load wait if ctx ends first.
func (b *acpBridge) hostPublishUpdateContext(ctx context.Context, sessionID string, update map[string]any) bool {
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params":  map[string]any{"sessionId": sessionID, "update": update},
	})
	return err == nil && b.hostPublishLiveContext(ctx, data)
}

// acpHostRelayFrame is one frame a driven bridge's provider wrote.
type acpHostRelayFrame struct {
	envelope acpEnvelope
	data     json.RawMessage
	// cancelled is the key of a request of its own the provider withdrew.
	cancelled string
	// approving is set for a permission request the bridge answers itself.
	approving bool
}

// acpHostRelayIDPrefix starts the id of every request a bridge publishes for
// another bridge's provider.
const acpHostRelayIDPrefix = "monkeymux-relay-"

func isAcpHostRelayKey(key string) bool {
	return strings.HasPrefix(key, `"`+acpHostRelayIDPrefix)
}

// addHostRoute has the answer to the request key go to deliver instead of
// this bridge's provider.
func (b *acpBridge) addHostRoute(key string, deliver func(response json.RawMessage)) {
	b.mu.Lock()
	if b.hostRoutes == nil {
		b.hostRoutes = map[string]func(json.RawMessage){}
	}
	b.hostRoutes[key] = deliver
	b.mu.Unlock()
}

func (b *acpBridge) dropHostRoute(key string) {
	b.mu.Lock()
	delete(b.hostRoutes, key)
	b.mu.Unlock()
}

// takeHostRoute returns where a response goes when it is not for this
// bridge's provider.
func (b *acpBridge) takeHostRoute(envelope acpEnvelope) func(json.RawMessage) {
	if len(envelope.ID) == 0 || len(envelope.Method) > 0 {
		return nil
	}
	key := acpRequestKey(envelope.ID)
	if !isAcpHostRelayKey(key) {
		return nil
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	route := b.hostRoutes[key]
	delete(b.hostRoutes, key)
	if route == nil {
		// The request was withdrawn; its answer has nowhere to go.
		return func(json.RawMessage) {}
	}
	return route
}

// addHostChild records a session this bridge shows for another bridge's
// agent.
func (b *acpBridge) addHostChild(session string) {
	b.mu.Lock()
	if b.hostChildren == nil {
		b.hostChildren = map[string]bool{}
	}
	b.hostChildren[session] = true
	b.mu.Unlock()
}

// hostPublishLive publishes a frame about a host child's present: its state,
// what it streams, what it asks. During a history load a client reads
// everything as the past, so the frame waits for the load to end.
func (b *acpBridge) hostPublishLive(data json.RawMessage) bool {
	return b.hostPublishLiveContext(context.Background(), data)
}

// hostPublishLiveContext is hostPublishLive bounded by ctx in addition to
// acpHostLoadWait so timed-out handoff turns do not stall waiting for an active
// parent history load.
func (b *acpBridge) hostPublishLiveContext(ctx context.Context, data json.RawMessage) bool {
	if ctx == nil {
		ctx = context.Background()
	}
	deadline := time.Now().Add(acpHostLoadWait)
	for {
		b.mu.Lock()
		loading := len(b.loadingSessions) > 0 && b.state == "running"
		b.mu.Unlock()
		if !loading || time.Now().After(deadline) {
			return b.hostPublishRaw(data)
		}
		select {
		case <-ctx.Done():
			return b.hostPublishRaw(data)
		case <-b.done:
			return false
		case <-time.After(acpHostIdlePoll):
		}
	}
}

// acpHostLoadWait bounds how long a live frame waits for a history load.
var acpHostLoadWait = 30 * time.Second

// hostChildFramesLocked returns the frames that show a host child and its
// descendants again: their announcements, then what the transcript holds of
// their conversation.
func (b *acpBridge) hostChildFramesLocked(child string) []json.RawMessage {
	var frames []json.RawMessage
	for _, association := range b.childAssociations {
		if !b.sessionInTreeLocked(association.Update.Child, child) {
			continue
		}
		update := map[string]any{"sessionUpdate": "subagent_update", "sessionId": association.Update.Child}
		if association.Update.Cwd != nil {
			update["cwd"] = association.Update.Cwd
		}
		if association.Update.Title != nil {
			update["title"] = association.Update.Title
		}
		if association.Update.Description != nil {
			update["description"] = association.Update.Description
		}
		if association.Update.Model != nil {
			update["model"] = association.Update.Model
		}
		if association.Update.Meta != nil {
			update["_meta"] = association.Update.Meta
		}
		frame, err := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"method":  "session/update",
			"params":  map[string]any{"sessionId": association.Parent, "update": update},
		})
		if err == nil {
			frames = append(frames, frame)
		}
	}
	for _, entry := range b.transcript.entries {
		if entry.prompt || acpSessionStateKind(entry.kind) || b.stagedLoadLocked(entry) != nil ||
			!b.sessionInTreeLocked(entry.sessionID, child) {
			continue
		}
		if data := b.entryDataLocked(entry); data != nil {
			frames = append(frames, data)
		}
	}
	return frames
}

// replayHostChild publishes a host child's part of the conversation into the
// history load loadID, once per load.
func (b *acpBridge) replayHostChild(loadID string, child string) {
	b.mu.Lock()
	if !b.hostChildren[child] || b.hostChildReplays[child] == loadID {
		b.mu.Unlock()
		return
	}
	if b.hostChildReplays == nil {
		b.hostChildReplays = map[string]string{}
	}
	b.hostChildReplays[child] = loadID
	frames := b.hostChildFramesLocked(child)
	b.mu.Unlock()
	for _, frame := range frames {
		b.waitForLoadClients(frame)
		b.publish("output", frame, "", nil)
	}
}

// replayHostChildrenForLoad runs before the response to a client request is
// published. If the request is a history load, the host children of its
// session that the load has not carried yet are published first, so they are
// part of the history the client rebuilds.
func (b *acpBridge) replayHostChildrenForLoad(requestID string) {
	b.mu.Lock()
	root, loading := b.loadingSessions[requestID]
	var children []string
	if loading {
		for _, association := range b.childAssociations {
			child := association.Update.Child
			if b.hostChildren[child] && b.hostChildReplays[child] != requestID &&
				b.sessionInTreeLocked(child, root) {
				children = append(children, child)
			}
		}
	}
	b.mu.Unlock()
	if !loading {
		return
	}
	for _, child := range children {
		b.replayHostChild(requestID, child)
	}
	b.mu.Lock()
	for child, load := range b.hostChildReplays {
		if load == requestID {
			delete(b.hostChildReplays, child)
		}
	}
	b.mu.Unlock()
}
