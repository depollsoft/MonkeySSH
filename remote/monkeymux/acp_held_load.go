package main

import (
	"bufio"
	"cmp"
	"encoding/json"
	"slices"
	"time"
)

// A load has the agent send the whole conversation again, and the view keeps
// only the end of a long one. A view that asks for it lets the bridge hold the
// replay back until the agent has answered. A short replay then goes out as
// ever. Of a long one the bridge sends just the answer, and the view attaches
// again, which brings the end of the conversation, and the rest in pages; see
// acp_transcript_pages.go.
//
// Nothing is lost while a load is held: its frames are in the retained replay
// and the conversation is in the transcript. A notification that the transcript
// has no place for, such as a notice or the state of the account, is put aside
// and sent when the view attaches again. Whatever else is not part of the
// replay ends the hold, and so does a part the transcript cannot keep. The
// frames held so far go out then, and the rest of the load as it comes.

const (
	// acpHeldLoadCapability says in a hello that the bridge can hold a load.
	acpHeldLoadCapability = "held_load"
	// acpHoldNoticeInterval is how often a view hears that a held load goes
	// on, while it does.
	acpHoldNoticeInterval = 2 * time.Second
	// acpHoldAsideMaxBytes bounds what is put aside.
	acpHoldAsideMaxBytes = 256 * 1024
)

// Reasons for which a held load's replay is sent after all, for the view's
// diagnostics.
const (
	acpHoldShort   = "short"
	acpHoldOther   = "other_output"
	acpHoldRequest = "request"
	acpHoldLeftOut = "left_out"
	acpHoldFailed  = "failed"
)

// acpLoadHold keeps the replay of one load from the client that asked for it.
// Guarded by the bridge's mu.
type acpLoadHold struct {
	loadID    string
	sessionID string
	// limit is the size up to which the replay is sent as ever.
	limit int
	// after is the last sequence the client was sent before the load.
	after uint64
	bytes int
	told  time.Time
	aside *acpAside
	// answered is set once the client has the answer without the replay. It
	// attaches again, so what is published until then is not sent.
	answered bool
}

// acpAside has the notifications that a view did not get of a held load, or
// after it, and that no attach brings by itself. They are for its next attach.
// Guarded by the bridge's mu.
type acpAside struct {
	data  []json.RawMessage
	bytes int
	// sentThrough is the last sequence before the attach that sent them, or 0
	// before one did. The view has them once it acknowledges that.
	sentThrough uint64
}

func (a *acpAside) add(data json.RawMessage) bool {
	if a.bytes+len(data) > acpHoldAsideMaxBytes {
		return false
	}
	a.data = append(a.data, data)
	a.bytes += len(data)
	return true
}

// acpPublished says what an event is to a held load.
type acpPublished struct {
	// kept is set for what an attach brings again.
	kept bool
	// responseID is the request the event answers, and failed how.
	responseID string
	failed     bool
}

// acpNotification reports whether message has a JSON-RPC notification.
func acpNotification(message acpWireMessage) bool {
	var parsed struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
	}
	return message.Type == "output" && json.Unmarshal(message.Data, &parsed) == nil &&
		parsed.Method != "" && (len(parsed.ID) == 0 || string(parsed.ID) == "null")
}

// acpClientBacklog is a part of the retained replay that a client's writer
// sends in place of a queued frame. Its events are pinned by replayReaders.
type acpClientBacklog struct {
	events  []acpReplayEvent
	passive map[uint64]struct{}
}

// beginClientRequest runs before a request from client goes to the provider.
// The answer to a request beside a held load has to reach the client, so the
// request ends the hold. limit is what the client asks to be held of a load.
func (b *acpBridge) beginClientRequest(client *acpBridgeClient, envelope acpEnvelope, limit int) {
	if len(envelope.ID) == 0 || len(envelope.Method) == 0 {
		return
	}
	b.mu.Lock()
	client.holdLimit = limit
	kept := client.hold == nil || client.hold.answered || b.releaseHoldLocked(client, acpHoldRequest)
	b.mu.Unlock()
	if !kept {
		b.detachClient(client.id)
	}
}

// holdLoadLocked starts holding load id back from client, if the client asked
// for that and nothing else is on its way that it has to be sent.
func (b *acpBridge) holdLoadLocked(client *acpBridgeClient, id string) {
	if client == nil || client.holdLimit <= 0 || client.hold != nil {
		return
	}
	load := b.transcript.loads[id]
	if load == nil || load.partial || b.loadClients[id] != client.identity() ||
		len(b.inFlightTurns) > 1 || len(b.pendingRequests) > 0 {
		return
	}
	client.hold = &acpLoadHold{
		loadID:    id,
		sessionID: load.sessionID,
		limit:     client.holdLimit,
		after:     b.nextSequence,
		told:      b.clock(),
		aside:     &acpAside{},
	}
}

// sendEventLocked queues the event just published for client, or leaves it on
// the host as part of a load the client has held. It reports false if the
// client fell behind.
func (b *acpBridge) sendEventLocked(
	client *acpBridgeClient,
	frame acpWireMessage,
	route acpEventRoute,
	published acpPublished,
) bool {
	hold := client.hold
	switch {
	case hold == nil:
		return tryEnqueueAcpClient(client, frame)
	case hold.answered:
		return true
	case published.responseID == hold.loadID:
		if published.failed {
			return b.releaseHoldLocked(client, acpHoldFailed)
		}
		if hold.bytes <= hold.limit {
			return b.releaseHoldLocked(client, acpHoldShort)
		}
		// Only now is it certain that the transcript has all of it.
		if !slices.Contains(b.wholeSessionsLocked(), hold.sessionID) {
			return b.releaseHoldLocked(client, acpHoldLeftOut)
		}
		hold.answered = true
		if b.asides == nil {
			b.asides = make(map[string]*acpAside)
		}
		b.asides[client.identity()] = hold.aside
		frame.Sequence = 0
		frame.Held = hold.bytes
		return tryEnqueueAcpClient(client, frame)
	case frame.Passive, published.kept && route.only == client.identity():
	case !published.kept && acpNotification(frame) && hold.aside.add(frame.Data):
	default:
		return b.releaseHoldLocked(client, acpHoldOther)
	}
	if load := b.transcript.loads[hold.loadID]; load == nil || load.lossy || load.partial {
		return b.releaseHoldLocked(client, acpHoldLeftOut)
	}
	hold.bytes += len(frame.Data)
	now := b.clock()
	if now.Sub(hold.told) < acpHoldNoticeInterval {
		return true
	}
	hold.told = now
	return tryEnqueueAcpClient(client, b.holdNotice(hold, ""))
}

func (b *acpBridge) holdNotice(hold *acpLoadHold, state string) acpWireMessage {
	return acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "hold",
		BridgeID: b.id,
		State:    state,
		Held:     hold.bytes,
	}
}

// releaseHoldLocked sends client what was held of its load, up to the last
// published event, and nothing is held from then on. It reports false if the
// bridge no longer has all of it. The client then resumes from its last ACK,
// as one that fell behind does, and is told what is missing.
func (b *acpBridge) releaseHoldLocked(client *acpBridgeClient, reason string) bool {
	hold := client.hold
	client.hold = nil
	if client.writerDone || replayHasGap(b.replay, hold.after, b.nextSequence) {
		return false
	}
	first, _ := slices.BinarySearchFunc(b.replay, hold.after+1, func(event acpReplayEvent, sequence uint64) int {
		return cmp.Compare(event.message.Sequence, sequence)
	})
	events := b.replay[first:]
	if !tryEnqueueAcpClient(client, b.holdNotice(hold, reason)) {
		return false
	}
	if len(events) == 0 {
		return true
	}
	if !tryEnqueueAcpClient(client, acpWireMessage{backlog: &acpClientBacklog{
		events:  events,
		passive: b.replayPassiveLocked(client, events, hold.after),
	}}) {
		return false
	}
	client.backlogs++
	b.replayReaders++
	return true
}

// writeBacklog writes a released hold's events. It reports false once the
// client is cancelled or its connection failed.
func (b *acpBridge) writeBacklog(client *acpBridgeClient, bw *bufio.Writer, backlog *acpClientBacklog) bool {
	for index := range backlog.events {
		select {
		case <-client.done:
			return false
		case <-client.displaced:
			_ = bw.Flush()
			writeLeaseNotice(client)
			return false
		default:
		}
		message := backlog.events[index].message
		if _, passive := backlog.passive[message.Sequence]; passive {
			message = passiveAcpFrame(message)
		}
		if err := writeAcpWireFrame(bw, message); err != nil {
			b.detachClient(client.id)
			return false
		}
		// The client takes frames, though none from its queue.
		client.noteRoom()
	}
	b.mu.Lock()
	client.backlogs--
	b.replayReaders--
	b.mu.Unlock()
	return true
}

// endClientWriter gives up the events that a stopped writer still had to send.
func (b *acpBridge) endClientWriter(client *acpBridgeClient) {
	b.mu.Lock()
	b.replayReaders -= client.backlogs
	client.backlogs = 0
	client.writerDone = true
	b.mu.Unlock()
}

// putAsideLocked keeps a notification for the views that have the answer to a
// held load and may not be back yet.
func (b *acpBridge) putAsideLocked(message acpWireMessage, route acpEventRoute, published acpPublished) {
	if len(b.asides) == 0 || published.kept || !acpNotification(message) {
		return
	}
	for identity, aside := range b.asides {
		if route.only == "" || route.only == identity {
			aside.add(message.Data)
		}
	}
}

// primedAsideLocked returns what was put aside for client, which attaches and
// gets the transcript if takesTranscript is set. Any other attach resumes from
// the retained replay, which has it.
func (b *acpBridge) primedAsideLocked(client *acpBridgeClient, takesTranscript bool) []acpWireMessage {
	aside := b.asides[client.identity()]
	if aside == nil {
		return nil
	}
	if !takesTranscript {
		delete(b.asides, client.identity())
		return nil
	}
	aside.sentThrough = b.nextSequence
	messages := make([]acpWireMessage, len(aside.data))
	for index, data := range aside.data {
		messages[index] = acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "output",
			BridgeID: b.id,
			Data:     data,
		}
	}
	return messages
}

// dropAsideLocked forgets what was put aside for client once it has that, and
// reports whether it did, which is when the client is back after a held load.
func (b *acpBridge) dropAsideLocked(client *acpBridgeClient) bool {
	aside := b.asides[client.identity()]
	if aside == nil || aside.sentThrough == 0 || client.ackedSequence < aside.sentThrough {
		return false
	}
	delete(b.asides, client.identity())
	return true
}
