package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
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
	// acpHostPromptMethod tells attached clients that the bridge sent a
	// prompt to a session, so they can show it and treat the turn as
	// running. It is outside the replay sequence: a client that attaches
	// later learns the same from the bridge status and the transcript.
	acpHostPromptMethod = "monkeyssh/host/prompt"

	acpHostMessageMaxBytes = 256 * 1024
)

var (
	// acpHostQuietPeriod is how long a session with a client attached must
	// have had no turn or session setup in flight before the bridge prompts
	// it. A client sends its own queued prompt the moment a turn ends; the
	// pause lets that go first.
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

// acpHostTurn gathers the agent's message while a bridge prompt runs. The
// result of a turn is its last message: text after the last tool call, or
// the message before that when the agent ended on a tool call.
type acpHostTurn struct {
	current   strings.Builder
	previous  string
	messageID string
}

func (t *acpHostTurn) rotate() {
	if strings.TrimSpace(t.current.String()) != "" {
		t.previous = t.current.String()
	}
	t.current.Reset()
}

func (t *acpHostTurn) observe(kind string, data json.RawMessage) {
	switch kind {
	case "tool_call":
		t.rotate()
	case "agent_message_chunk":
		chunk := parseAcpTextChunk(data)
		if chunk == nil {
			return
		}
		messageID := string(chunk.update["messageId"])
		if messageID != t.messageID {
			t.rotate()
			t.messageID = messageID
		}
		if t.current.Len() < acpHostMessageMaxBytes {
			t.current.WriteString(chunk.text.String())
		}
	}
}

func (t *acpHostTurn) message() string {
	if text := strings.TrimSpace(t.current.String()); text != "" {
		return text
	}
	return strings.TrimSpace(t.previous)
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

// waitHostIdle waits until the bridge may prompt sessionID: no prompt of that
// session and no session setup is in flight, and with a client attached that
// has been so for acpHostQuietPeriod.
func (b *acpBridge) waitHostIdle(ctx context.Context, sessionID string) error {
	var idleSince time.Time
	ticker := time.NewTicker(acpHostIdlePoll)
	defer ticker.Stop()
	for {
		b.mu.Lock()
		running := b.state == "running"
		busy := b.push.promptInFlightLocked(sessionID) ||
			len(b.loadingSessions) > 0 || len(b.sessionSetupRequests) > 0
		attached := len(b.clients) > 0
		b.mu.Unlock()
		switch {
		case !running:
			return errAcpHostProviderGone
		case busy:
			idleSince = time.Time{}
		case !attached:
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

// hostPrompt sends text to sessionID as a prompt once the session is idle,
// and waits for the turn to end. Attached clients are told about the prompt.
func (b *acpBridge) hostPrompt(ctx context.Context, sessionID string, text string) (acpHostTurnResult, error) {
	if err := b.waitHostIdle(ctx, sessionID); err != nil {
		return acpHostTurnResult{}, err
	}
	prompt := []map[string]string{{"type": "text", "text": text}}
	turn := &acpHostTurn{}
	b.mu.Lock()
	if b.hostTurns == nil {
		b.hostTurns = map[string]*acpHostTurn{}
	}
	b.hostTurns[sessionID] = turn
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		if b.hostTurns[sessionID] == turn {
			delete(b.hostTurns, sessionID)
		}
		b.mu.Unlock()
	}()
	key, waiter, err := b.hostSend(acpPromptMethod, map[string]any{
		"sessionId": sessionID,
		"prompt":    prompt,
	})
	if err != nil {
		return acpHostTurnResult{}, err
	}
	if notice, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpHostPromptMethod,
		"params":  map[string]any{"sessionId": sessionID, "prompt": prompt},
	}); err == nil {
		b.notifyClients(notice)
	}
	result, err := b.hostAwait(ctx, key, waiter)
	b.mu.Lock()
	message := turn.message()
	b.mu.Unlock()
	if err != nil {
		return acpHostTurnResult{message: message}, err
	}
	var outcome struct {
		StopReason string `json:"stopReason"`
	}
	_ = json.Unmarshal(result, &outcome)
	return acpHostTurnResult{stopReason: outcome.StopReason, message: message}, nil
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

// hostBlockedOn reports what the provider waits on the user for: "permission",
// "input" or nothing.
func (b *acpBridge) hostBlockedOn() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	attention := b.push.pendingAttentionLocked(b.pendingRequests)
	switch {
	case attention.permission > 0:
		return "permission"
	case attention.input > 0:
		return "input"
	}
	return ""
}

// hostApprovePermission answers a permission request the way the app does
// for a session that approves on its own: with the request's allow-once
// option. A request without one is left for the user. The app may answer the
// same request; the bridge forwards whichever answer claims it first.
func (b *acpBridge) hostApprovePermission(request acpEnvelope) {
	var params struct {
		Options []struct {
			OptionID string `json:"optionId"`
			Kind     string `json:"kind"`
		} `json:"options"`
	}
	if json.Unmarshal(request.Params, &params) != nil {
		return
	}
	for _, option := range params.Options {
		if option.Kind != "allow_once" || option.OptionID == "" {
			continue
		}
		response, err := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      request.ID,
			"result": map[string]any{
				"outcome": map[string]string{"outcome": "selected", "optionId": option.OptionID},
			},
		})
		if err != nil {
			return
		}
		envelope := parseAcpEnvelope(response)
		if b.claimClientResponse(envelope) == acpClaimForward {
			_ = b.forwardInput(response, envelope)
		}
		return
	}
}
