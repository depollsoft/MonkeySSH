package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"time"
	"unicode/utf8"
)

// acpSharedQueueCapability is in the bridge's hello when it keeps each
// session's queue of prompts and sends from it, and in a client's hello when
// it queues prompts there. A prompt sent while a turn runs has to wait. The
// bridge holds it, so every device sharing the chat shows and can change the
// same queue, and the prompt is sent when its turn comes whether or not a
// device is still attached.
const acpSharedQueueCapability = "shared_queue"

const (
	// acpQueueMethod tells a client what is queued for a session it has
	// open, in place of what it was told before. It is sent outside the
	// sequence: a client that missed one is sent the queue again when it
	// attaches and says which chats it has open.
	acpQueueMethod = "monkeyssh/queue"
	// acpQueueReplyMethod answers one client's change to a queue.
	acpQueueReplyMethod = "monkeyssh/queue/reply"
	// acpQueueDoneMethod says how the turn of a prompt the bridge sent from
	// a queue ended. No client sent that prompt, so none is answered by the
	// provider.
	acpQueueDoneMethod = "monkeyssh/queue/done"
)

const (
	// acpQueuePromptsMax is how many prompts wait for one session.
	acpQueuePromptsMax = 16
	// acpQueueSessionMaxBytes bounds one session's queue, so what a client
	// is told of it when it attaches fits in a frame.
	acpQueueSessionMaxBytes = 12 * 1024 * 1024
	acpQueueSessionsMax     = acpDeclaredSessionsMax
	acpQueueIDMaxBytes      = 128
	acpQueueRefMaxBytes     = 64
	// acpQueueSpentMax is how many prompts that left a queue the bridge
	// remembers, so one added again by a client that did not hear it was
	// sent is not sent twice.
	acpQueueSpentMax = 256
)

// acpQueuedPrompt is one prompt waiting in a session's queue.
type acpQueuedPrompt struct {
	// id names the prompt. The client that queued it chose it, and it is
	// unique among every client's.
	id string
	// rev changes whenever the content does, so a client is sent the
	// content once.
	rev    uint64
	prompt []json.RawMessage
	bytes  int
	// heldBy names the device whose user is editing the prompt. The bridge
	// sends nothing from the queue while its first prompt is held.
	heldBy string
	// sending is set once the bridge has chosen the prompt to send. It can
	// no longer be changed, and leaves the queue when the clients have been
	// told it was sent.
	sending bool
}

type acpSessionQueue struct {
	prompts []*acpQueuedPrompt
	bytes   int
	// sending is set while a goroutine sends from the queue.
	sending bool
}

// acpQueueOp is a client's change to a session's queue.
type acpQueueOp struct {
	Op        string            `json:"op"`
	Ref       string            `json:"ref"`
	SessionID string            `json:"sessionId"`
	ID        string            `json:"id"`
	Prompt    []json.RawMessage `json:"prompt"`
	// First puts an added prompt at the front: one a device took to steer
	// with, which the agent declined.
	First bool `json:"first"`
}

// queueOp applies a sharing client's change to a session's queue, answers
// the client, and tells every client that has the chat open.
//
//   - add queues a prompt. Adding one that is queued already changes nothing,
//     and adding one the bridge has sent, or a client cancelled, is refused:
//     a client adds again what it could not confirm was queued.
//   - replace changes a queued prompt and ends its hold.
//   - remove cancels a prompt.
//   - take removes a prompt for the client to steer the running turn with.
//   - promote moves a prompt to the front.
//   - hold keeps a prompt from being sent while the client's user edits it,
//     and release ends that.
func (b *acpBridge) queueOp(client *acpBridgeClient, data json.RawMessage) {
	var op acpQueueOp
	if !client.shared || !client.sharedQueue || json.Unmarshal(data, &op) != nil ||
		len(op.Ref) > acpQueueRefMaxBytes {
		return
	}
	now := b.clock()
	b.mu.Lock()
	if b.clients[client.id] != client {
		b.mu.Unlock()
		return
	}
	reason := b.applyQueueOpLocked(client, op, now)
	reply, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpQueueReplyMethod,
		"params":  acpQueueReply{Ref: op.Ref, OK: reason == "", Reason: reason},
	})
	// Before the queue it changed, so the client knows its change was taken
	// when it reads the queue that shows it.
	stalled := err == nil && op.Ref != "" && !tryEnqueueAcpClient(client, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "output",
		BridgeID: b.id,
		Data:     reply,
	})
	b.startQueueLocked(op.SessionID)
	b.mu.Unlock()
	if stalled {
		// A slow SSH client can reconnect, and is told the queues then.
		b.detachClient(client.id)
	}
	b.flushSettled()
}

type acpQueueReply struct {
	Ref    string `json:"ref"`
	OK     bool   `json:"ok"`
	Reason string `json:"reason,omitempty"`
}

// applyQueueOpLocked changes a queue as op asks, and returns why not when it
// does not: "invalid", "full", "gone" for a prompt that is no longer queued,
// or "held" for one another device is editing.
func (b *acpBridge) applyQueueOpLocked(client *acpBridgeClient, op acpQueueOp, now time.Time) string {
	session, id := op.SessionID, op.ID
	if !validAcpSessionID(session) || id == "" || len(id) > acpQueueIDMaxBytes ||
		!utf8.ValidString(id) {
		return "invalid"
	}
	identity := client.identity()
	queue := b.queues[session]
	index := -1
	if queue != nil {
		index = slices.IndexFunc(queue.prompts, func(queued *acpQueuedPrompt) bool {
			return queued.id == id
		})
	}
	if op.Op == "add" {
		if index >= 0 {
			if op.First && index > 0 && !queue.prompts[0].sending {
				b.moveQueuedFirstLocked(session, queue, index)
			}
			return ""
		}
		if _, spent := b.queueSpent[id]; spent {
			return "gone"
		}
		size := acpPromptBlocksSize(op.Prompt)
		switch {
		case len(op.Prompt) == 0:
			return "invalid"
		case queue == nil && len(b.queues) >= acpQueueSessionsMax:
			return "full"
		case queue != nil && (len(queue.prompts) >= acpQueuePromptsMax ||
			queue.bytes+size > acpQueueSessionMaxBytes):
			return "full"
		case size > acpQueueSessionMaxBytes:
			return "full"
		}
		if queue == nil {
			queue = &acpSessionQueue{}
			if b.queues == nil {
				b.queues = make(map[string]*acpSessionQueue)
			}
			b.queues[session] = queue
		}
		b.queueRev++
		queued := &acpQueuedPrompt{id: id, rev: b.queueRev, prompt: op.Prompt, bytes: size}
		if op.First {
			queue.prompts = slices.Insert(queue.prompts, 0, queued)
		} else {
			queue.prompts = append(queue.prompts, queued)
		}
		queue.bytes += size
		b.resumeTaskLocked()
		// The client has what it sent.
		client.noteQueueSent(session, id, queued.rev)
		b.queueChangedLocked(session)
		return ""
	}
	if index < 0 || queue.prompts[index].sending {
		return "gone"
	}
	queued := queue.prompts[index]
	heldElsewhere := queued.heldBy != "" && queued.heldBy != identity &&
		b.identityHoldsLocked(queued.heldBy, now)
	switch op.Op {
	case "replace":
		size := acpPromptBlocksSize(op.Prompt)
		switch {
		case heldElsewhere:
			return "held"
		case len(op.Prompt) == 0:
			return "invalid"
		case queue.bytes-queued.bytes+size > acpQueueSessionMaxBytes:
			return "full"
		}
		b.queueRev++
		queue.bytes += size - queued.bytes
		queued.rev, queued.prompt, queued.bytes, queued.heldBy = b.queueRev, op.Prompt, size, ""
		client.noteQueueSent(session, id, queued.rev)
	case "remove":
		// A device may cancel what another is editing.
		b.dropQueuedLocked(session, queue, index, true)
	case "take":
		if heldElsewhere {
			return "held"
		}
		// It may be added again, at the front, if the agent declines it.
		b.dropQueuedLocked(session, queue, index, false)
	case "promote":
		// What is being sent stays ahead of it.
		first := 0
		if queue.prompts[0].sending {
			first = 1
		}
		if index > first {
			queue.prompts = slices.Insert(slices.Delete(queue.prompts, index, index+1), first, queued)
			b.queueChangedLocked(session)
		}
		return ""
	case "hold":
		if heldElsewhere {
			return "held"
		}
		if queued.heldBy == identity {
			return ""
		}
		queued.heldBy = identity
	case "release":
		if queued.heldBy != identity {
			return ""
		}
		queued.heldBy = ""
	default:
		return "invalid"
	}
	b.queueChangedLocked(session)
	return ""
}

func acpPromptBlocksSize(blocks []json.RawMessage) int {
	size := 0
	for _, block := range blocks {
		size += len(block)
	}
	return size
}

func (b *acpBridge) moveQueuedFirstLocked(session string, queue *acpSessionQueue, index int) {
	queued := queue.prompts[index]
	queue.prompts = slices.Insert(slices.Delete(queue.prompts, index, index+1), 0, queued)
	b.queueChangedLocked(session)
}

// dropQueuedLocked takes the prompt at index out of session's queue. spent
// says it is gone for good: sent or cancelled.
func (b *acpBridge) dropQueuedLocked(session string, queue *acpSessionQueue, index int, spent bool) {
	queued := queue.prompts[index]
	queue.prompts = slices.Delete(queue.prompts, index, index+1)
	queue.bytes -= queued.bytes
	if len(queue.prompts) == 0 && !queue.sending {
		delete(b.queues, session)
	}
	if spent {
		if b.queueSpent == nil {
			b.queueSpent = make(map[string]struct{})
		}
		if _, known := b.queueSpent[queued.id]; !known {
			for len(b.queueSpentOrder) >= acpQueueSpentMax {
				delete(b.queueSpent, b.queueSpentOrder[0])
				b.queueSpentOrder = b.queueSpentOrder[1:]
			}
			b.queueSpentOrder = append(b.queueSpentOrder, queued.id)
			b.queueSpent[queued.id] = struct{}{}
		}
	}
	b.queueChangedLocked(session)
}

// queueChangedLocked notes that session's queue changed. flushQueues tells
// the clients once b.mu is released.
func (b *acpBridge) queueChangedLocked(session string) {
	if b.queuesChanged == nil {
		b.queuesChanged = make(map[string]struct{})
	}
	b.queuesChanged[session] = struct{}{}
}

// releaseLeftQueueHoldsLocked ends the holds of devices that are gone for
// good. A prompt one of them was editing would otherwise never be sent.
func (b *acpBridge) releaseLeftQueueHoldsLocked(now time.Time) {
	for session, queue := range b.queues {
		for _, queued := range queue.prompts {
			if queued.heldBy != "" && !b.identityHoldsLocked(queued.heldBy, now) {
				queued.heldBy = ""
				b.queueChangedLocked(session)
			}
		}
	}
}

// noteQueueSent records that the client has the content of a prompt.
func (c *acpBridgeClient) noteQueueSent(session string, id string, rev uint64) {
	if c.queueSent == nil {
		c.queueSent = make(map[string]map[string]uint64)
	}
	if c.queueSent[session] == nil {
		c.queueSent[session] = make(map[string]uint64)
	}
	c.queueSent[session][id] = rev
}

// flushQueues tells each client of the queues that changed in a chat it has
// open. Each frame is composed and queued for its client under one hold of
// b.mu, so no client reads an earlier state after a later one.
func (b *acpBridge) flushQueues() {
	b.mu.Lock()
	var stalled []*acpBridgeClient
	for session := range b.queuesChanged {
		for _, client := range b.clients {
			if !client.sharedQueue || !slices.Contains(client.sessions, session) {
				continue
			}
			if !b.sendQueueLocked(client, session) && !slices.Contains(stalled, client) {
				stalled = append(stalled, client)
			}
		}
	}
	b.queuesChanged = nil
	b.mu.Unlock()
	for _, client := range stalled {
		// A slow SSH client can reconnect, and is told the queues then.
		b.detachClient(client.id)
	}
}

// sendQueueLocked queues for client what waits for session, and reports
// false when the client has stopped reading.
func (b *acpBridge) sendQueueLocked(client *acpBridgeClient, session string) bool {
	frame, ok := b.queueFrameLocked(client, session)
	return !ok || tryEnqueueAcpClient(client, frame)
}

// queueFrameLocked composes what client is told waits for session. A prompt
// carries its content the first time the client is told of it, and again
// when that changes. A session with nothing queued is told so too: the
// client may show prompts that have since been sent.
func (b *acpBridge) queueFrameLocked(client *acpBridgeClient, session string) (acpWireMessage, bool) {
	type queuedPrompt struct {
		ID     string            `json:"id"`
		Rev    uint64            `json:"rev"`
		Prompt []json.RawMessage `json:"prompt,omitempty"`
		// Held marks a prompt another device's user is editing.
		Held bool `json:"held,omitempty"`
	}
	identity := client.identity()
	var queued []*acpQueuedPrompt
	if queue := b.queues[session]; queue != nil {
		queued = queue.prompts
	}
	known := client.queueSent[session]
	sent := make(map[string]uint64, len(queued))
	prompts := make([]queuedPrompt, 0, len(queued))
	for _, prompt := range queued {
		entry := queuedPrompt{
			ID:   prompt.id,
			Rev:  prompt.rev,
			Held: prompt.heldBy != "" && prompt.heldBy != identity,
		}
		if known[prompt.id] != prompt.rev {
			entry.Prompt = prompt.prompt
		}
		sent[prompt.id] = prompt.rev
		prompts = append(prompts, entry)
	}
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpQueueMethod,
		"params":  map[string]any{"sessionId": session, "prompts": prompts},
	})
	if err != nil {
		return acpWireMessage{}, false
	}
	if client.queueSent == nil {
		client.queueSent = make(map[string]map[string]uint64)
	}
	if len(sent) == 0 {
		delete(client.queueSent, session)
	} else {
		client.queueSent[session] = sent
	}
	return acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "output",
		BridgeID: b.id,
		Data:     data,
	}, true
}

// primedQueuesLocked composes the queues of every chat client said it has
// open when it attached.
func (b *acpBridge) primedQueuesLocked(client *acpBridgeClient) []acpWireMessage {
	if !client.sharedQueue {
		return nil
	}
	frames := make([]acpWireMessage, 0, len(client.sessions))
	for _, session := range client.sessions {
		if frame, ok := b.queueFrameLocked(client, session); ok {
			frames = append(frames, frame)
		}
	}
	return frames
}

// startQueueLocked starts sending from session's queue, unless something
// already is, nothing waits, or the provider can be sent nothing more.
func (b *acpBridge) startQueueLocked(session string) {
	queue := b.queues[session]
	if queue == nil || queue.sending || len(queue.prompts) == 0 || b.state != "running" ||
		b.stdin == nil {
		return
	}
	queue.sending = true
	go b.runQueue(session)
}

// runQueue sends session's queued prompts one at a time, each once the
// session is idle, until none is left or the provider is gone.
func (b *acpBridge) runQueue(session string) {
	for {
		queued, turn, ok := b.awaitQueuedPrompt(session)
		if !ok {
			return
		}
		if !b.sendQueuedPrompt(session, queued, turn) {
			b.mu.Lock()
			if queue := b.queues[session]; queue != nil {
				queue.sending = false
				if len(queue.prompts) == 0 {
					delete(b.queues, session)
				}
			}
			b.mu.Unlock()
			return
		}
	}
}

// queueSessionBusyLocked reports whether session cannot take a prompt now: a
// prompt of it or a session setup is in flight.
func (b *acpBridge) queueSessionBusyLocked(session string) bool {
	b.releaseStaleRewindsLocked()
	if b.promptInFlightLocked(session) || len(b.loadingSessions) > 0 ||
		len(b.sessionSetupRequests) > 0 {
		return true
	}
	// A prompt is counted here from before the provider is sent it.
	for _, inFlight := range b.inFlightSessions {
		if inFlight == session {
			return true
		}
	}
	return false
}

// awaitQueuedPrompt waits until session's first queued prompt may be sent,
// marks it as being sent, and takes the session's turn for it, so a prompt
// the bridge sends for a handoff waits for this one as this one waits for
// that. It reports false, and leaves the queue to be started again, when
// nothing waits or the provider is gone.
//
// A client that does not queue here keeps its own queue, and sends from it
// the moment a turn ends. While one is attached the bridge waits
// acpHostQuietPeriod after the session goes idle, to let that prompt go
// first.
func (b *acpBridge) awaitQueuedPrompt(session string) (*acpQueuedPrompt, *acpHostTurn, bool) {
	var idleSince time.Time
	ticker := time.NewTicker(acpHostIdlePoll)
	defer ticker.Stop()
	for {
		now := b.clock()
		b.mu.Lock()
		queue := b.queues[session]
		if queue == nil || len(queue.prompts) == 0 || b.state != "running" {
			if queue != nil {
				queue.sending = false
				if len(queue.prompts) == 0 {
					delete(b.queues, session)
				}
			}
			b.mu.Unlock()
			return nil, nil, false
		}
		first := queue.prompts[0]
		if first.heldBy != "" && !b.identityHoldsLocked(first.heldBy, now) {
			first.heldBy = ""
			b.queueChangedLocked(session)
		}
		quiet := false
		for _, client := range b.clients {
			quiet = quiet || !client.sharedQueue
		}
		switch {
		case first.heldBy != "" || b.hostTurns[session] != nil ||
			b.queueSessionBusyLocked(session):
			idleSince = time.Time{}
		case quiet && idleSince.IsZero():
			idleSince = time.Now()
		case quiet && time.Since(idleSince) < acpHostQuietPeriod:
		default:
			first.sending = true
			turn := &acpHostTurn{idle: make(chan acpStateUpdate, 1)}
			if b.hostTurns == nil {
				b.hostTurns = map[string]*acpHostTurn{}
			}
			b.hostTurns[session] = turn
			b.mu.Unlock()
			return first, turn, true
		}
		changed := len(b.queuesChanged) > 0
		b.mu.Unlock()
		if changed {
			b.flushSettled()
		}
		select {
		case <-b.done:
			return nil, nil, false
		case <-b.providerDone:
			return nil, nil, false
		case <-ticker.C:
		}
	}
}

// sendQueuedPrompt sends the first prompt of session's queue to the provider
// as the bridge, waits for its turn to end, and tells the clients how it
// did. It reports false when the provider did not get the prompt, which is
// then first in the queue again. turn is the session's turn, taken for it.
func (b *acpBridge) sendQueuedPrompt(session string, queued *acpQueuedPrompt, turn *acpHostTurn) bool {
	b.mu.Lock()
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
	defer func() {
		b.mu.Lock()
		if b.hostTurns[session] == turn {
			delete(b.hostTurns, session)
		}
		b.mu.Unlock()
	}()
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      rawID,
		"method":  acpPromptMethod,
		"params":  map[string]any{"sessionId": session, "prompt": queued.prompt},
	})
	if err == nil && len(data) > acpMaxFrameBytes {
		err = errors.New("request exceeds the bridge frame limit")
	}
	if err != nil {
		// It can never be sent.
		b.hostForget(key)
		b.finishQueued(session, queued)
		b.flushSettled()
		return true
	}
	// Counted as in flight before the clients hear of it, and they hear
	// before the provider does, so no reply to it reaches them first. They
	// are told it was sent before they are told it left the queue, so it
	// moves from one to the other.
	b.reserveInFlight(key, session)
	b.publishNotice(acpPeerPromptNotice(session, rawID, queued.prompt, queued.id), acpEventRoute{})
	b.finishQueued(session, queued)
	b.flushSettled()
	if err := b.forwardInput(data, parseAcpEnvelope(data)); err != nil {
		// forwardInput no longer counts it as in flight.
		b.hostForget(key)
		b.publishNotice(acpPromptWithdrawnNotice(session, rawID), acpEventRoute{})
		b.requeueFirst(session, queued)
		b.flushSettled()
		return false
	}
	done := map[string]any{"sessionId": session, "id": queued.id, "requestId": rawID}
	result, err := b.hostAwait(context.Background(), key, waiter)
	if err == nil && !acpResultHasStopReason(result) && b.isAcpV2() {
		var update acpStateUpdate
		if update, err = b.hostAwaitIdle(context.Background(), turn.idle); err == nil {
			result, _ = json.Marshal(map[string]string{"stopReason": update.StopReason})
			if update.StopReason == "error" ||
				(len(update.Error) > 0 && string(bytes.TrimSpace(update.Error)) != "null") {
				rpcError := &acpHostRPCError{}
				if json.Unmarshal(update.Error, rpcError) != nil || rpcError.Message == "" {
					rpcError.Message = "the agent reported an error"
				}
				err = rpcError
			}
		}
	}
	var rpcError *acpHostRPCError
	switch {
	case err == nil:
		done["result"] = result
	case errors.As(err, &rpcError):
		done["error"] = rpcError
	default:
		// The provider went away with the turn running.
		done["error"] = &acpHostRPCError{Code: -32000, Message: errAcpHostProviderGone.Error()}
	}
	b.mu.Lock()
	// A steer another prompt carried may still run.
	if b.queueSessionBusyLocked(session) {
		done["busy"] = true
	}
	b.mu.Unlock()
	if notice, marshalErr := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpQueueDoneMethod,
		"params":  done,
	}); marshalErr == nil {
		b.publishNotice(notice, acpEventRoute{})
	}
	return err == nil || rpcError != nil
}

// finishQueued takes a prompt the bridge sent out of session's queue.
func (b *acpBridge) finishQueued(session string, queued *acpQueuedPrompt) {
	b.mu.Lock()
	defer b.mu.Unlock()
	queue := b.queues[session]
	if queue == nil {
		return
	}
	if index := slices.Index(queue.prompts, queued); index >= 0 {
		b.dropQueuedLocked(session, queue, index, true)
	}
}

// requeueFirst puts a prompt the provider did not get back at the front of
// session's queue.
func (b *acpBridge) requeueFirst(session string, queued *acpQueuedPrompt) {
	b.mu.Lock()
	defer b.mu.Unlock()
	queued.sending = false
	queue := b.queues[session]
	if queue == nil {
		queue = &acpSessionQueue{sending: true}
		if b.queues == nil {
			b.queues = make(map[string]*acpSessionQueue)
		}
		b.queues[session] = queue
	}
	queue.prompts = slices.Insert(queue.prompts, 0, queued)
	queue.bytes += queued.bytes
	delete(b.queueSpent, queued.id)
	if index := slices.Index(b.queueSpentOrder, queued.id); index >= 0 {
		b.queueSpentOrder = slices.Delete(b.queueSpentOrder, index, index+1)
	}
	b.queueChangedLocked(session)
}

// acpPeerPromptNotice announces a prompt sent to session. queueID names the
// queued prompt it was, for one the bridge sent from a queue.
func acpPeerPromptNotice(
	session string,
	requestID json.RawMessage,
	prompt []json.RawMessage,
	queueID string,
) json.RawMessage {
	// Bounded like the transcript's copy of a prompt: a block that does not
	// fit, such as a large image, shows only where the prompt was written
	// until the conversation is next loaded.
	blocks := make([]json.RawMessage, 0, len(prompt))
	remaining := acpPromptTranscriptMaxBytes
	for _, block := range prompt {
		if len(block) > remaining {
			continue
		}
		remaining -= len(block)
		blocks = append(blocks, block)
	}
	params := map[string]any{
		"sessionId": session,
		"requestId": requestID,
		"prompt":    blocks,
	}
	if queueID != "" {
		params["queueId"] = queueID
	}
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpPeerPromptMethod,
		"params":  params,
	})
	if err != nil {
		return nil
	}
	return data
}
