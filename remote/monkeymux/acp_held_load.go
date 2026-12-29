package main

import (
	"bufio"
	"cmp"
	"encoding/json"
	"slices"
	"sync/atomic"
	"time"
)

// A load has the agent send the whole conversation again, and the view keeps
// only the end of a long one. A view that asks for it lets the bridge hold the
// replay back until the agent has answered. A short replay then goes out as
// ever. Of a long one the bridge sends just the answer, and the view attaches
// again, which brings the end of the conversation, and the rest in pages; see
// acp_transcript_pages.go.
//
// Agents send a conversation in one burst, and some answer only once they have
// started up. So a replay that stops while it is short, or takes long to get
// long, is not held any longer: the view gets it while the agent goes on.
//
// Nothing is lost while a load is held: its frames are in the retained replay
// and the conversation is in the transcript. A notification that the transcript
// has no place for, such as a notice or the state of the account, is put aside
// and sent when the view attaches again. So is the answer when the view asks
// about the account, as the app does by itself around a load. The view knows
// that and does not wait for that answer. Whatever else is not part of the
// replay ends the hold, and so does a part the transcript cannot keep. The
// frames held so far go out then, and the rest of the load as it comes. If
// something is left out only after the answer, the view that attaches again is
// sent the load as after any lost connection.

const (
	// acpHeldLoadCapability says in a hello that the bridge can hold a load.
	acpHeldLoadCapability = "held_load"
	// acpHoldNoticeInterval is how often a view hears that a held load goes
	// on, while it does.
	acpHoldNoticeInterval = 2 * time.Second
	// acpHoldAsideMaxBytes bounds what is put aside.
	acpHoldAsideMaxBytes = 256 * 1024
	// acpHoldQuiet is the pause after which a replay within the limit is
	// taken to be all there is, and acpHoldPatience how long it may take to
	// pass the limit. Both count from what the agent sent of the
	// conversation, not from the request.
	acpHoldQuiet    = 250 * time.Millisecond
	acpHoldPatience = 1500 * time.Millisecond
	// acpHeldReplaysMaxBytes bounds what the bridges of a process retain
	// together because of held loads. One of them retains up to
	// acpReplayMaxBytes. A load that would exceed it is sent as ever.
	acpHeldReplaysMaxBytes = 48 * 1024 * 1024
	// acpAsideLife is how long a view that has the answer to a held load may
	// take to attach again. After that it resumes as after any lost
	// connection, and is sent the whole load.
	acpAsideLife = 2 * time.Minute
	// acpReplayModeHeld is the replayMode in the hello of such a view.
	acpReplayModeHeld = "held"
)

// acpHeldReplays counts the retained bytes that acpHeldReplaysMaxBytes bounds.
var acpHeldReplays atomic.Int64

// Reasons for which a held load's replay is sent after all, for the view's
// diagnostics.
const (
	acpHoldShort   = "short"
	acpHoldOther   = "other_output"
	acpHoldRequest = "request"
	acpHoldLeftOut = "left_out"
	acpHoldFailed  = "failed"
	acpHoldSlow    = "slow"
	acpHoldMemory  = "memory"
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
	// began is when the agent first sent a part of the conversation, and last
	// when it last did.
	began, last time.Time
	aside       *acpAside
	// answered is set once the client has the answer without the replay. It
	// attaches again, so what is published until then is not sent.
	answered bool
}

// acpAside has the notifications and the answers about the account that a view
// did not get during a held load, or after it, and that no attach brings by
// itself. They are for its next attach.
// Guarded by the bridge's mu.
type acpAside struct {
	sessionID string
	data      []json.RawMessage
	bytes     int
	// lost is set once one of them did not fit.
	lost bool
	// retained is the load's share of heldReplays.
	retained    int
	heldReplays *atomic.Int64
	expiry      *time.Timer
	// sentThrough is the last sequence before the attach that sent them, or 0
	// before one did. The view has them once it acknowledges that.
	sentThrough uint64
}

func (a *acpAside) add(data json.RawMessage) bool {
	if a.bytes+len(data) > acpHoldAsideMaxBytes {
		a.lost = true
		return false
	}
	a.data = append(a.data, data)
	a.bytes += len(data)
	return true
}

// acpPublished says what an event is to a held load.
type acpPublished struct {
	// kept is set for what an attach brings again, and said for what the user
	// or the agent said or did.
	kept, said bool
	// responseID is the request the event answers, and failed how.
	responseID string
	failed     bool
	// accountOf is the identity of the view that asked about the account, if
	// this is the answer.
	accountOf string
}

// isAcpAccountQuestion reports whether method asks for the state of the
// account. It changes nothing, and the answer has no place in a conversation.
func isAcpAccountQuestion(method string) bool {
	return method == "auth/status" || method == "quota/status"
}

// acpKindSays reports whether a session update of this kind is a part of the
// conversation itself.
func acpKindSays(kind string) bool {
	switch kind {
	case "user_message", "user_message_chunk", "agent_message", "agent_message_chunk",
		"agent_thought", "agent_thought_chunk", "tool_call", "tool_call_update":
		return true
	}
	return false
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
// request ends the hold, unless it can wait for the client's next attach. limit
// is what the client asks to be held of a load.
func (b *acpBridge) beginClientRequest(client *acpBridgeClient, envelope acpEnvelope, limit int) {
	if len(envelope.ID) == 0 || len(envelope.Method) == 0 {
		return
	}
	b.mu.Lock()
	client.holdLimit = limit
	kept := client.hold == nil || client.hold.answered || isAcpAccountQuestion(envelope.method) ||
		b.releaseHoldLocked(client, acpHoldRequest)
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
		len(b.pendingRequests) > 0 {
		return
	}
	for request := range b.inFlightTurns {
		if request != id && b.accountQuestions[request] != client.identity() {
			return
		}
	}
	client.hold = &acpLoadHold{
		loadID:    id,
		sessionID: load.sessionID,
		limit:     client.holdLimit,
		after:     b.nextSequence,
		told:      b.clock(),
		aside: &acpAside{
			sessionID:   load.sessionID,
			heldReplays: cmp.Or(b.heldReplays, &acpHeldReplays),
		},
	}
}

// retain counts what the bridge retains now. It reports false if that is too
// much for the process.
func (a *acpAside) retain(bytes int) bool {
	more := bytes - a.retained
	if more <= 0 {
		return true
	}
	a.retained = bytes
	return a.heldReplays.Add(int64(more)) <= acpHeldReplaysMaxBytes
}

// letGo gives back what retain counted.
func (a *acpAside) letGo() {
	a.heldReplays.Add(-int64(a.retained))
	a.retained = 0
}

// dropHoldLocked forgets the hold of a client that goes away.
func (c *acpBridgeClient) dropHoldLocked() {
	if c.hold != nil && !c.hold.answered {
		c.hold.aside.letGo()
	}
	c.hold = nil
}

// watchHold ends hold once the agent pauses while its replay is within the
// limit. It looks again until then.
func (b *acpBridge) watchHold(client *acpBridgeClient, hold *acpLoadHold) {
	b.mu.Lock()
	kept := true
	if b.clients[client.id] == client && client.hold == hold && hold.bytes <= hold.limit {
		quiet := cmp.Or(b.holdQuiet, acpHoldQuiet)
		if left := quiet - b.clock().Sub(hold.last); left > 0 {
			time.AfterFunc(left, func() { b.watchHold(client, hold) })
		} else {
			kept = b.releaseHoldLocked(client, acpHoldSlow)
		}
	}
	b.mu.Unlock()
	if !kept {
		b.detachClient(client.id)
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
		b.keepAsideLocked(client.identity(), hold.aside)
		frame.Sequence = 0
		frame.Held = hold.bytes
		return tryEnqueueAcpClient(client, frame)
	case frame.Passive, published.kept && route.only == client.identity():
	case !published.kept && acpNotification(frame) && hold.aside.add(frame.Data):
	case published.accountOf == client.identity() && !published.failed && hold.aside.add(frame.Data):
	default:
		return b.releaseHoldLocked(client, acpHoldOther)
	}
	if load := b.transcript.loads[hold.loadID]; load == nil || load.lossy || load.partial {
		return b.releaseHoldLocked(client, acpHoldLeftOut)
	}
	hold.bytes += len(frame.Data)
	if !hold.aside.retain(b.replayBytes) {
		return b.releaseHoldLocked(client, acpHoldMemory)
	}
	now := b.clock()
	if published.said {
		hold.last = now
		if hold.began.IsZero() {
			hold.began = now
			time.AfterFunc(cmp.Or(b.holdQuiet, acpHoldQuiet), func() { b.watchHold(client, hold) })
		}
		if hold.bytes <= hold.limit && now.Sub(hold.began) >= acpHoldPatience {
			return b.releaseHoldLocked(client, acpHoldSlow)
		}
	}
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
	hold.aside.letGo()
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

// keepAsideLocked keeps aside until the view that identity names is back.
func (b *acpBridge) keepAsideLocked(identity string, aside *acpAside) {
	b.forgetAsideLocked(identity)
	if b.asides == nil {
		b.asides = make(map[string]*acpAside)
	}
	b.asides[identity] = aside
	aside.expiry = time.AfterFunc(cmp.Or(b.asideLife, acpAsideLife), func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		if b.asides[identity] == aside {
			b.forgetAsideLocked(identity)
		}
	})
}

func (b *acpBridge) forgetAsideLocked(identity string) {
	if aside := b.asides[identity]; aside != nil {
		aside.expiry.Stop()
		aside.letGo()
		delete(b.asides, identity)
	}
}

// dropHoldsLocked forgets every held load of a bridge that ends.
func (b *acpBridge) dropHoldsLocked() {
	for _, client := range b.clients {
		client.dropHoldLocked()
	}
	for identity := range b.asides {
		b.forgetAsideLocked(identity)
	}
}

// bringsHeldEndLocked reports whether client, which has the answer to a held
// load, is to get the end of the conversation. That needs all the rest of what
// it missed in the transcript or put aside. Otherwise the client resumes from
// lastAck, if the bridge still has everything since.
func (b *acpBridge) bringsHeldEndLocked(client *acpBridgeClient, lastAck uint64, replayIncomplete bool) bool {
	aside := b.asides[client.identity()]
	return lastAck == 0 || replayIncomplete ||
		aside != nil && !aside.lost && slices.Contains(b.wholeSessionsLocked(), aside.sessionID)
}

// putAsideLocked keeps a notification for the views that have the answer to a
// held load and may not be back yet, and what one of them asked about the
// account for that view.
func (b *acpBridge) putAsideLocked(message acpWireMessage, route acpEventRoute, published acpPublished) {
	if aside := b.asides[published.accountOf]; aside != nil {
		if published.failed {
			aside.lost = true
		} else {
			aside.add(message.Data)
		}
		return
	}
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
		b.forgetAsideLocked(client.identity())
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
	b.forgetAsideLocked(client.identity())
	return true
}
