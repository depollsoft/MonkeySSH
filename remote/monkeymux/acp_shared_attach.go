package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"maps"
	"slices"
	"time"
)

// acpSharedAttachCapability is advertised in every bridge hello. Clients that
// list it in their own hello stay attached together: each receives the output
// and may send input, where one used to hold the input lease and the others
// were turned away. The lease holder is then the primary, the one device that
// serves the provider requests only one device should act on.
const acpSharedAttachCapability = "shared_attach"

const (
	// acpPeerPromptMethod tells the other devices sharing a chat that one of
	// them sent a prompt or a steer.
	acpPeerPromptMethod = "monkeyssh/peer/prompt"
	// acpPeerRequestResolvedMethod tells a device to drop a provider request
	// it may hold, because another device answered it or now serves it.
	acpPeerRequestResolvedMethod = "monkeyssh/peer/request_resolved"
	// acpPeerPromptWithdrawnMethod tells the other devices that a steer they
	// were shown did not join the agent's turn. The device that sent it
	// keeps it to send as a prompt, which is announced when it is.
	acpPeerPromptWithdrawnMethod = "monkeyssh/peer/prompt_withdrawn"
	acpSteeringMethod            = "_session/steering"
)

// acpSharedDetachGrace is how long a shared client whose connection dropped
// keeps the primary role, its unanswered requests and its terminals. A device
// that changes networks is back well inside it; one that left is not, and
// another attached device then becomes primary.
const acpSharedDetachGrace = 15 * time.Second

// acpSharedLoadWait is how long a sharing client's load or prompt waits for
// another device's load of the same session to end. A provider may answer
// two loads, or a load and a prompt, in any order, and their output does not
// say which it belongs to; sent one after the other it does. It stays well
// inside acpWriterStaleAfter, since a client that waits is not heard from.
const acpSharedLoadWait = 20 * time.Second

const (
	// acpAnnouncedSteersMax bounds the unanswered steers whose withdrawal
	// the bridge can still announce.
	acpAnnouncedSteersMax = 64
	// acpInFlightSessionRefsMax bounds the busy sessions a status lists.
	acpInFlightSessionRefsMax = 64
)

// acpAnnouncedSteer is a steer the other devices were shown as sent.
type acpAnnouncedSteer struct {
	device  string
	session string
}

// acpResourceOwnersMax bounds the terminals and MCP connections whose device
// the bridge remembers.
const acpResourceOwnersMax = 512

const (
	acpDeviceLostErrorCode    = -32603
	acpDeviceLostErrorMessage = "The device serving this request disconnected before answering"
)

// acpEventRoute says which shared clients take a sequenced event. The others
// are sent it as a passive frame: the sequence, to commit and acknowledge,
// with nothing to act on. Clients that do not share always get the event.
type acpEventRoute struct {
	// only names the one device that takes the event: the history its own
	// load replays, which the others already show.
	only string
	// except names the one device that does not: the prompt it sent itself.
	except string
	// directed marks a provider request one device serves, named by the
	// bridge's record of the request.
	directed bool
	// handover names the request this event repeats for only, the device
	// that now serves it: the frame it was sent at the request's own place
	// in the sequence was passive.
	handover string
	// answer says which answer to resolves this event announces.
	answer uint64
	// resolves names the request this event tells the other devices was
	// answered. It is published once, by whichever comes first: the answer
	// reaching the provider, or the provider's next request under that ID.
	resolves string
}

// acpDirectedRequest is an unanswered provider request that one device
// serves: a file read or write, a terminal or an MCP call. Permission
// requests and questions go to every device instead.
type acpDirectedRequest struct {
	// owner is the device the request was given to, or empty while none has
	// it.
	owner  string
	method string
	// resource is the terminal or MCP connection the request is about.
	resource string
	// session is the session the request is about, when it names one.
	session string
	// sequence is where owner is sent the request in the event sequence,
	// or zero while a handover to it has yet to be published.
	sequence uint64
	// received is set once owner acknowledged sequence, and so has the
	// request.
	received bool
	// handover is set while owner has yet to be sent the request.
	handover bool
}

type acpQueuedNotice struct {
	data  json.RawMessage
	route acpEventRoute
}

// acpOwedResolution is a device's answer to a request every device was
// given, which the others have yet to be told of.
type acpOwedResolution struct {
	answerer string
	// number tells this answer from the answer to an earlier or a later
	// request under the same ID.
	number uint64
}

const (
	// acpSessionDevicesMaxSessions bounds the sessions whose devices the
	// bridge remembers, and acpSessionDevicesMaxDevices the devices of one.
	acpSessionDevicesMaxSessions = 64
	acpSessionDevicesMaxDevices  = 16
)

// acpSessionDevice is what one device did in a session, each a place in the
// order the bridge counts them in, or zero for what it never did.
type acpSessionDevice struct {
	// opened is when it last set the session up: created, loaded, resumed
	// or forked it.
	opened uint64
	// acted is when it last sent the session a prompt or a steer, or
	// answered a request about it that every device was given.
	acted uint64
}

func (d acpSessionDevice) latest() uint64 {
	return max(d.opened, d.acted)
}

// chatOfLocked names the chat of the device named identity that session
// shows in: session itself, or the nearest session above it that the device
// has open. What a user does about a subagent's session they do in its
// parent's chat.
func (b *acpBridge) chatOfLocked(identity, session string) string {
	current := session
	for depth := 0; depth <= len(b.childAssociations); depth++ {
		if _, open := b.sessionDevices[current][identity]; open {
			return current
		}
		index, ok := b.childIndex[current]
		if !ok {
			break
		}
		current = b.childAssociations[index].Parent
	}
	return b.rootSessionIDLocked(session)
}

// noteSessionDeviceLocked records that the device named identity has session
// open: it set the session up or said it has it, or with acted, its user sent
// to it.
func (b *acpBridge) noteSessionDeviceLocked(identity, session string, acted bool) {
	if acted {
		session = b.chatOfLocked(identity, session)
	}
	if identity == "" || !validAcpSessionID(session) {
		return
	}
	devices := b.sessionDevices[session]
	if devices == nil {
		for len(b.sessionDevices) >= acpSessionDevicesMaxSessions {
			stalest, stalestAt := "", uint64(0)
			for other, known := range b.sessionDevices {
				var at uint64
				for _, device := range known {
					at = max(at, device.latest())
				}
				if stalest == "" || at < stalestAt {
					stalest, stalestAt = other, at
				}
			}
			delete(b.sessionDevices, stalest)
		}
		if b.sessionDevices == nil {
			b.sessionDevices = make(map[string]map[string]acpSessionDevice)
		}
		devices = make(map[string]acpSessionDevice)
		b.sessionDevices[session] = devices
	}
	device, known := devices[identity]
	for !known && len(devices) >= acpSessionDevicesMaxDevices {
		stalest, stalestAt := "", uint64(0)
		for other, marks := range devices {
			if stalest == "" || marks.latest() < stalestAt {
				stalest, stalestAt = other, marks.latest()
			}
		}
		delete(devices, stalest)
	}
	b.sessionMark++
	if acted {
		device.acted = b.sessionMark
	} else {
		device.opened = b.sessionMark
	}
	devices[identity] = device
}

func (b *acpBridge) noteSessionActed(client *acpBridgeClient, session string) {
	b.mu.Lock()
	b.noteSessionDeviceLocked(client.identity(), session, true)
	b.mu.Unlock()
}

// declareSessions records the sessions a sharing client says it has open, in
// place of what the bridge knew: it has each one it lists, and no longer has
// any other. A client says so when it attaches and whenever that changes,
// since it opens a chat whose turn is running, and closes any chat, without
// sending the provider anything.
func (b *acpBridge) declareSessions(client *acpBridgeClient, sessions []string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if client.shared && b.clients[client.id] == client {
		b.declareSessionsLocked(client.identity(), sessions)
	}
}

func (b *acpBridge) declareSessionsLocked(identity string, sessions []string) {
	if len(sessions) > acpSessionDevicesMaxSessions {
		sessions = sessions[:acpSessionDevicesMaxSessions]
	}
	for session, devices := range b.sessionDevices {
		if _, has := devices[identity]; !has || slices.Contains(sessions, session) {
			continue
		}
		delete(devices, identity)
		if len(devices) == 0 {
			delete(b.sessionDevices, session)
		}
	}
	for _, session := range sessions {
		if _, known := b.sessionDevices[session][identity]; !known {
			b.noteSessionDeviceLocked(identity, session, false)
		}
	}
}

// sessionServerLocked names the device that serves a request about session:
// primary, unless another attached device should. One provider can run
// several chats, such as a fork beside the chat it was made from, and a
// device can show its user only a request about a chat it has open: a file
// write sent to any other waits for an approval nobody is asked for.
//
// The device that last acted in the chat is where its user is. When none
// has, primary serves the request if it opened the chat, and otherwise the
// device that opened it last. When no attached device is known to have the
// chat open, primary serves it. So does a primary the bridge knows no chat
// of: it has yet to say what it has open, and may well have this one.
func (b *acpBridge) sessionServerLocked(
	session string,
	primary *acpBridgeClient,
) *acpBridgeClient {
	if !primary.shared || !validAcpSessionID(session) {
		return primary
	}
	identity := primary.identity()
	primaryKnown := false
	var server *acpBridgeClient
	var serverMarks acpSessionDevice
	for open, devices := range b.sessionDevices {
		if _, has := devices[identity]; has {
			primaryKnown = true
		}
		// A request about a subagent's session shows in its parent's chat.
		if !b.sessionInTreeLocked(session, open) {
			continue
		}
		for device, marks := range devices {
			// An attaching primary is not in b.clients yet.
			client := primary
			if device != identity {
				client = b.clientForLocked(device)
			}
			if client == nil || !client.shared {
				continue
			}
			if server == nil || servesBefore(client, marks, server, serverMarks, primary) {
				server, serverMarks = client, marks
			}
		}
	}
	if server == nil || !primaryKnown {
		return primary
	}
	return server
}

// servesBefore reports whether client, having done marks in a chat, serves
// that chat's requests rather than other, having done otherMarks.
func servesBefore(
	client *acpBridgeClient,
	marks acpSessionDevice,
	other *acpBridgeClient,
	otherMarks acpSessionDevice,
	primary *acpBridgeClient,
) bool {
	if marks.acted != otherMarks.acted {
		return marks.acted > otherMarks.acted
	}
	if (client == primary) != (other == primary) {
		return client == primary
	}
	if marks.opened != otherMarks.opened {
		return marks.opened > otherMarks.opened
	}
	return client.id < other.id
}

// pendingRequestSessionLocked names the session the unanswered request key
// is about.
func (b *acpBridge) pendingRequestSessionLocked(key string) string {
	for index := len(b.replay) - 1; index >= 0; index-- {
		if b.replay[index].pendingID == key {
			return acpSessionID(parseAcpEnvelope(b.replay[index].message.Data).Params)
		}
	}
	return ""
}

// identity names the device behind a connection across its reconnects: the
// token of its app process, or the connection itself for a client that sends
// none.
func (c *acpBridgeClient) identity() string {
	if c.token != "" {
		return c.token
	}
	return "client:" + c.id
}

func acpBroadcastRequestMethod(method string) bool {
	return method == acpPermissionRequestMethod || method == acpElicitationMethod
}

// acpRequestResource names the terminal or MCP connection a provider request
// is about, which lives on the device that created it.
func acpRequestResource(method string, params json.RawMessage) string {
	var fields struct {
		TerminalID   string `json:"terminalId"`
		ConnectionID string `json:"connectionId"`
	}
	switch method {
	case "terminal/output", "terminal/wait_for_exit", "terminal/kill", "terminal/release":
		if json.Unmarshal(params, &fields) == nil && fields.TerminalID != "" {
			return "terminal:" + fields.TerminalID
		}
	case acpMcpMessageMethod, acpMcpDisconnectMethod:
		if json.Unmarshal(params, &fields) == nil && fields.ConnectionID != "" {
			return "mcp:" + fields.ConnectionID
		}
	}
	return ""
}

// acpCreatedResource names the terminal or MCP connection a device created by
// answering request method with result.
func acpCreatedResource(method string, result json.RawMessage) string {
	var fields struct {
		TerminalID   string `json:"terminalId"`
		ConnectionID string `json:"connectionId"`
	}
	if len(result) == 0 || json.Unmarshal(result, &fields) != nil {
		return ""
	}
	switch {
	case method == "terminal/create" && fields.TerminalID != "":
		return "terminal:" + fields.TerminalID
	case method == acpMcpConnectMethod && fields.ConnectionID != "":
		return "mcp:" + fields.ConnectionID
	}
	return ""
}

func (b *acpBridge) detachGraceDuration() time.Duration {
	if b.detachGrace > 0 {
		return b.detachGrace
	}
	return acpSharedDetachGrace
}

func (b *acpBridge) clientForLocked(identity string) *acpBridgeClient {
	if identity == "" {
		return nil
	}
	for _, client := range b.clients {
		if client.identity() == identity {
			return client
		}
	}
	return nil
}

func (b *acpBridge) inGraceLocked(identity string, now time.Time) bool {
	at, detached := b.detached[identity]
	return detached && now.Sub(at) < b.detachGraceDuration()
}

// identityHoldsLocked reports whether a device still has what it was given:
// it is attached, or dropped so recently that it may be back.
func (b *acpBridge) identityHoldsLocked(identity string, now time.Time) bool {
	return identity != "" &&
		(b.clientForLocked(identity) != nil || b.inGraceLocked(identity, now))
}

// primaryReservedLocked names the device the vacant primary role is kept
// for, because it held the role until its connection dropped moments ago.
func (b *acpBridge) primaryReservedLocked(now time.Time) string {
	if b.clients[b.writerClientID] != nil || b.lastWriterToken == "" ||
		!b.inGraceLocked(b.lastWriterToken, now) {
		return ""
	}
	return b.lastWriterToken
}

func (b *acpBridge) sharedAttachedLocked() bool {
	for _, client := range b.clients {
		if client.shared {
			return true
		}
	}
	return false
}

// sharesInputLocked reports whether client may send beside the lease holder.
// A holder that knows nothing of sharing expects to be the only writer.
func (b *acpBridge) sharesInputLocked(client *acpBridgeClient) bool {
	if !client.shared {
		return false
	}
	holder := b.clients[b.writerClientID]
	return holder == nil || holder.shared
}

// passiveForLocked reports whether client is sent an event as a passive
// frame. pendingID is the request the event carries, when it is one.
func (b *acpBridge) passiveForLocked(
	client *acpBridgeClient,
	route acpEventRoute,
	pendingID string,
) bool {
	if !client.shared {
		return false
	}
	identity := client.identity()
	if route.only != "" && route.only != identity {
		return true
	}
	if route.except != "" && route.except == identity {
		return true
	}
	if route.directed {
		request := b.directed[pendingID]
		return request != nil && request.owner != identity
	}
	return false
}

func passiveAcpFrame(message acpWireMessage) acpWireMessage {
	return acpWireMessage{
		Version:  message.Version,
		Type:     message.Type,
		BridgeID: message.BridgeID,
		Sequence: message.Sequence,
		Passive:  true,
	}
}

// replayPassiveLocked lists the retained events after sequence that a shared
// client resuming there is sent as passive frames: what was never meant for
// it, and provider requests answered while it was away.
func (b *acpBridge) replayPassiveLocked(
	client *acpBridgeClient,
	replay []acpReplayEvent,
	after uint64,
) map[uint64]struct{} {
	if !client.shared {
		return nil
	}
	var passive map[uint64]struct{}
	for index := range replay {
		event := &replay[index]
		if event.message.Sequence <= after {
			continue
		}
		skip := b.passiveForLocked(client, event.route, event.pendingID)
		if key := event.route.handover; key != "" && !skip {
			// Answered since, or handed on to another device and back.
			request := b.directed[key]
			_, pending := b.pendingRequests[key]
			skip = !pending || request == nil || request.owner != event.route.only ||
				request.sequence != event.message.Sequence
		} else if event.clientRequest && !skip {
			_, pending := b.pendingRequests[event.pendingID]
			skip = !pending
			if request := b.directed[event.pendingID]; pending && event.route.directed &&
				request != nil && request.sequence != event.message.Sequence {
				// Handed to it later: it is sent the request there, and
				// acting on this copy too would do the work twice.
				skip = true
			}
		}
		if !skip {
			continue
		}
		if passive == nil {
			passive = make(map[uint64]struct{})
		}
		passive[event.message.Sequence] = struct{}{}
	}
	return passive
}

// directRequestLocked records which device serves a provider request: the one
// that has the terminal or MCP connection it is about, or else one that has
// the request's chat open, or else the primary.
func (b *acpBridge) directRequestLocked(key string, envelope acpEnvelope, now time.Time) {
	request := &acpDirectedRequest{
		method:   envelope.method,
		resource: acpRequestResource(envelope.method, envelope.Params),
		session:  acpSessionID(envelope.Params),
	}
	if owner := b.resourceOwners[request.resource]; request.resource != "" &&
		b.identityHoldsLocked(owner, now) {
		request.owner = owner
	} else if primary := b.clients[b.writerClientID]; primary != nil {
		request.owner = b.sessionServerLocked(request.session, primary).identity()
	}
	if b.directed == nil {
		b.directed = make(map[string]*acpDirectedRequest)
	}
	b.directed[key] = request
}

// pendingRequestEventLocked returns the retained frame of an unanswered
// provider request, which the replay buffer pins while it is pending.
func (b *acpBridge) pendingRequestEventLocked(key string) *acpReplayEvent {
	for index := range b.replay {
		if b.replay[index].pendingID == key {
			return &b.replay[index]
		}
	}
	return nil
}

// requestSentAfterLocked reports whether the unanswered request key was
// published after sequence. A provider may use an ID again as soon as it has
// an answer, so the newest request under key is the one that counts.
func (b *acpBridge) requestSentAfterLocked(key string, sequence uint64) bool {
	for index := len(b.replay) - 1; index >= 0; index-- {
		if b.replay[index].pendingID == key {
			return b.replay[index].message.Sequence > sequence
		}
	}
	return false
}

// acpRepeatableRequest reports whether doing a provider request a second
// time changes nothing, so it can move to another device whatever the first
// one did with it.
func acpRepeatableRequest(method string) bool {
	return method == "fs/read_text_file"
}

// noteReceivedLocked records that the device named identity has the directed
// requests given to it up to sequence, which it acknowledged.
func (b *acpBridge) noteReceivedLocked(identity string, sequence uint64) {
	for _, request := range b.directed {
		if request.owner == identity && request.sequence != 0 && request.sequence <= sequence {
			request.received = true
		}
	}
}

// giveDirectedLocked settles the directed requests no device has, now that
// primary serves them. One that arrived while there was no primary is handed
// to it, or to the device sessionServerLocked names for the request's chat.
// One that was sent to a device which is gone is answered to the
// provider with an error instead: that device may have acted on it, and a
// second device running the same command would run it twice. An
// acknowledgement is not needed for that, since a device starts on a request
// before it acknowledges it.
//
// Two kinds of request are handed on although a device was sent them, when
// that device never acknowledged them. One is a request that only reads,
// which is safe to do twice. The other is any request, when primary attaches
// to a chat no other client has open: an app the system killed in the
// background never read what was written to it, and the app that replaces it
// takes that over, as a writer taking a free lease takes every pending
// request.
//
// It returns the requests handed to an attaching primary, which has yet to
// see them. Its attach sends it them, and queues a handover for those its
// replay does not reach. Any other device is sent each one again in
// sequence, since the frame it was sent at the request's own place was
// passive.
func (b *acpBridge) giveDirectedLocked(
	primary *acpBridgeClient,
	now time.Time,
	attaching bool,
) []string {
	identity := primary.identity()
	// An attaching client is added to b.clients once its attach is composed.
	alone := attaching && len(b.clients) == 0
	var given []string
	for key, request := range b.directed {
		if _, pending := b.pendingRequests[key]; !pending {
			if _, claimed := b.claimedRequests[key]; !claimed {
				delete(b.directed, key)
			}
			continue
		}
		if request.owner == identity || b.identityHoldsLocked(request.owner, now) {
			continue
		}
		if !primary.shared {
			// It was sent every request as it arrived, and answers them as
			// the writer that takes a lease over always has.
			request.owner = identity
			request.handover = false
			continue
		}
		previous := request.owner
		if previous != "" &&
			(request.received || (!alone && !acpRepeatableRequest(request.method))) {
			b.failLostRequestLocked(key, request)
			continue
		}
		// Another device serves it when it has the request's chat open and
		// primary does not, or its user was in that chat last.
		server := b.sessionServerLocked(request.session, primary)
		request.owner = server.identity()
		request.received = false
		b.signalLoadChangedLocked()
		if previous != "" {
			// Its acknowledgement may be what was lost: should that device
			// come back holding the request, it drops it.
			b.notices = append(b.notices, acpQueuedNotice{
				data:  acpRequestResolvedNotice(json.RawMessage(key)),
				route: acpEventRoute{only: previous},
			})
		}
		if !attaching || server != primary {
			b.queueHandoverLocked(key, request)
			continue
		}
		given = append(given, key)
		// Its attach compares what it resumes past with where the request
		// first appeared, whichever device it was last handed to.
		request.handover = false
		request.sequence = 0
		if event := b.pendingRequestEventLocked(key); event != nil {
			request.sequence = event.message.Sequence
		}
	}
	return given
}

// queueHandoverLocked has flushSettled send request's new owner the request
// in sequence, where a dropped connection cannot lose it and a resume cannot
// deliver it twice.
func (b *acpBridge) queueHandoverLocked(key string, request *acpDirectedRequest) {
	request.sequence = 0
	request.handover = true
	b.handovers = append(b.handovers, key)
}

// requeueEvictedHandoversLocked hands a resuming client again the requests
// it serves whose handover the replay buffer no longer holds. The buffer
// keeps a request's own event while the request is unanswered, but the
// client is sent that one as a passive frame, and would be left with no
// copy while the provider waits.
func (b *acpBridge) requeueEvictedHandoversLocked(
	client *acpBridgeClient,
	replay []acpReplayEvent,
	after uint64,
) {
	identity := client.identity()
	for key, request := range b.directed {
		if request.owner != identity || request.handover || request.sequence <= after {
			continue
		}
		if _, pending := b.pendingRequests[key]; !pending {
			continue
		}
		retained := slices.ContainsFunc(replay, func(event acpReplayEvent) bool {
			return event.message.Sequence == request.sequence
		})
		if !retained {
			b.queueHandoverLocked(key, request)
		}
	}
}

// handoverDueLocked reports whether the handover route describes is still
// owed: the request is unanswered and its device has not changed since.
func (b *acpBridge) handoverDueLocked(route acpEventRoute) bool {
	request := b.directed[route.handover]
	if request == nil || !request.handover || request.owner != route.only {
		return false
	}
	_, pending := b.pendingRequests[route.handover]
	return pending
}

// publishHandover sends the device that now serves a directed request that
// request, as an event of its own.
func (b *acpBridge) publishHandover(key string) {
	b.mu.Lock()
	request := b.directed[key]
	event := b.pendingRequestEventLocked(key)
	if request == nil || event == nil {
		b.mu.Unlock()
		return
	}
	route := acpEventRoute{only: request.owner, handover: key}
	due := b.handoverDueLocked(route)
	data := event.message.Data
	b.mu.Unlock()
	if due {
		// publishRouted checks again under its own lock: the provider may
		// cancel the request first.
		b.publishRouted("output", data, "", nil, route, true)
	}
}

// failLostRequestLocked answers a directed request with an error on behalf
// of the device that had it and is gone, and tells that device to drop the
// request should it come back. Its late answer is dropped like one to a
// request the provider cancelled.
func (b *acpBridge) failLostRequestLocked(key string, request *acpDirectedRequest) {
	var response json.RawMessage
	if rawID, isMcp := b.pendingMcpRequests[key]; isMcp {
		response = buildAcpDetachedMcpErrorResponse(rawID)
	} else {
		response, _ = json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      json.RawMessage(key),
			"error": map[string]any{
				"code":    acpDeviceLostErrorCode,
				"message": acpDeviceLostErrorMessage,
			},
		})
	}
	if response == nil {
		return
	}
	delete(b.pendingRequests, key)
	delete(b.pendingMcpRequests, key)
	delete(b.directed, key)
	b.releasePendingReplayLocked(key)
	b.rememberCancelledRequestLocked(key)
	b.providerReplies = append(b.providerReplies, response)
	b.notices = append(b.notices, acpQueuedNotice{
		data:  acpRequestResolvedNotice(json.RawMessage(key)),
		route: acpEventRoute{only: request.owner},
	})
}

func (b *acpBridge) settleDirectedLocked(now time.Time) {
	if primary := b.clients[b.writerClientID]; primary != nil {
		b.giveDirectedLocked(primary, now, false)
	}
}

// promotePrimaryLocked makes the shared client heard from most recently the
// primary when the role is vacant and kept for no one.
func (b *acpBridge) promotePrimaryLocked(now time.Time) {
	if b.clients[b.writerClientID] != nil || b.primaryReservedLocked(now) != "" {
		return
	}
	var next *acpBridgeClient
	for _, client := range b.clients {
		if !client.shared {
			continue
		}
		if next == nil || client.lastSeen.After(next.lastSeen) ||
			(client.lastSeen.Equal(next.lastSeen) && client.id < next.id) {
			next = client
		}
	}
	if next != nil {
		b.setWriterLocked(next, now)
	}
}

// removeClientLocked detaches client. A shared client whose connection
// dropped keeps its place for acpSharedDetachGrace; one that is gone for
// good (it went silent long ago) leaves it at once.
func (b *acpBridge) removeClientLocked(client *acpBridgeClient, now time.Time, keepPlace bool) {
	b.rememberAcceptedInputsLocked(client)
	delete(b.clients, client.id)
	if b.writerClientID == client.id {
		b.writerClientID = ""
	}
	for session, holder := range b.loadReserved {
		if holder == client.id {
			delete(b.loadReserved, session)
			b.signalLoadChangedLocked()
		}
	}
	if client.shared {
		identity := client.identity()
		switch {
		case b.clientForLocked(identity) != nil:
			// Another connection of the same device is attached.
		case keepPlace:
			if b.detached == nil {
				b.detached = make(map[string]time.Time)
			}
			b.detached[identity] = now
			// A timer that fires before the bridge's clock agrees settles
			// nothing; the next frame from any client does.
			time.AfterFunc(b.detachGraceDuration(), b.settleAfterGrace)
		default:
			delete(b.detached, identity)
		}
	}
	b.promotePrimaryLocked(now)
	b.settleDirectedLocked(now)
}

// expireDetachedLocked ends the places kept for devices that did not come
// back, and gives another device what they had.
func (b *acpBridge) expireDetachedLocked(now time.Time) {
	expired := false
	for identity, at := range b.detached {
		if now.Sub(at) >= b.detachGraceDuration() {
			delete(b.detached, identity)
			expired = true
		}
	}
	if expired {
		b.promotePrimaryLocked(now)
		b.settleDirectedLocked(now)
	}
}

func (b *acpBridge) settleAfterGrace() {
	b.mu.Lock()
	b.expireDetachedLocked(b.clock())
	b.mu.Unlock()
	b.flushSettled()
}

// displaceSharedLocked detaches the clients sharing the chat once writer,
// which does not share, holds the lease: they could no longer send. Each is
// told who has the chat, like any writer that lost the lease, and its user
// may take it back. The caller disconnects what is returned after releasing
// b.mu.
func (b *acpBridge) displaceSharedLocked(writer *acpBridgeClient) []*acpBridgeClient {
	var shared []*acpBridgeClient
	for _, client := range b.clients {
		if client.shared && client != writer {
			shared = append(shared, client)
		}
	}
	var disconnect []*acpBridgeClient
	for _, client := range shared {
		if old := b.displaceWriterLocked(client, writer); old != nil {
			disconnect = append(disconnect, old)
		}
	}
	clear(b.detached)
	return disconnect
}

// reapStaleSharedLocked detaches shared clients silent past
// acpWriterStaleAfter while another client is here to notice: they send a
// heartbeat well inside it, so their device is asleep or its connection is
// half-open. It reattaches when it wakes. The caller cancels what is
// returned after releasing b.mu.
func (b *acpBridge) reapStaleSharedLocked(
	now time.Time,
	attaching *acpBridgeClient,
) []*acpBridgeClient {
	live := attaching != nil
	var stale []*acpBridgeClient
	for _, client := range b.clients {
		if client.shared && b.writerStaleLocked(client, now) {
			stale = append(stale, client)
		} else {
			live = true
		}
	}
	if !live {
		return nil
	}
	for _, client := range stale {
		b.removeClientLocked(client, now, false)
	}
	return stale
}

// dropEarlierConnectionsLocked detaches the other connections of the app
// process that client belongs to, which it has replaced. The lease holder is
// left to the lease's own rules.
func (b *acpBridge) dropEarlierConnectionsLocked(
	client *acpBridgeClient,
	now time.Time,
) []*acpBridgeClient {
	if !client.shared {
		return nil
	}
	var earlier []*acpBridgeClient
	for _, other := range b.clients {
		if other.token == client.token && other.id != b.writerClientID {
			earlier = append(earlier, other)
		}
	}
	for _, other := range earlier {
		b.removeClientLocked(other, now, true)
	}
	return earlier
}

// makePrimary gives client the primary role. The device a prompt, a steer or
// an answer came from is the one its user is at, so the requests that need a
// person, such as approving a file write, should reach it.
func (b *acpBridge) makePrimary(client *acpBridgeClient) {
	now := b.clock()
	b.mu.Lock()
	holder := b.clients[b.writerClientID]
	if current := b.clients[client.id]; current == client && client.shared &&
		holder != client && (holder == nil || holder.shared) {
		b.setWriterLocked(client, now)
		b.giveDirectedLocked(client, now, false)
	}
	b.mu.Unlock()
	b.flushSettled()
}

// observeSharedInput acts on an input frame a shared client sent, before it
// is forwarded. When the frame answers a request every device was given, it
// returns that answer's number, and the others are told of the answer once
// the provider has it. It returns zero for any other frame.
func (b *acpBridge) observeSharedInput(client *acpBridgeClient, envelope acpEnvelope) uint64 {
	if !client.shared || len(envelope.ID) == 0 {
		return 0
	}
	if len(envelope.Method) > 0 {
		if envelope.method == acpPromptMethod || envelope.method == acpSteeringMethod {
			b.noteSessionActed(client, acpSessionID(envelope.Params))
			b.makePrimary(client)
			// Counted as in flight before the others hear of it. A device
			// told of the prompt may ask at once whether its turn runs, and
			// must not be told the session is idle.
			b.reserveInFlight(acpRequestKey(envelope.ID), acpSessionID(envelope.Params))
			// Before the prompt reaches the provider, so no reply to it can
			// reach the other devices first.
			session := b.publishPeerPrompt(client, envelope)
			if session != "" && envelope.method == acpSteeringMethod {
				b.noteAnnouncedSteer(acpRequestKey(envelope.ID), client, session)
			}
		}
		return 0
	}
	answer := b.noteRequestAnswer(client, envelope)
	if answer != 0 {
		b.makePrimary(client)
	}
	return answer
}

// noteRequestAnswer records what a device's answer to a provider request
// says about its terminals and MCP connections. It returns the answer's
// number when the request was one every device was given, and zero
// otherwise.
func (b *acpBridge) noteRequestAnswer(client *acpBridgeClient, envelope acpEnvelope) uint64 {
	key := acpRequestKey(envelope.ID)
	b.mu.Lock()
	defer b.mu.Unlock()
	request := b.directed[key]
	if request == nil {
		// Every device was asked. The others are told once the provider has
		// this answer, and before it can ask again under the same ID.
		if b.owedResolutions == nil {
			b.owedResolutions = make(map[string]acpOwedResolution)
		}
		b.answerCount++
		b.owedResolutions[key] = acpOwedResolution{answerer: client.identity(), number: b.answerCount}
		// Its user is in the chat the request was about.
		b.noteSessionDeviceLocked(client.identity(), b.pendingRequestSessionLocked(key), true)
		return b.answerCount
	}
	if request.resource != "" &&
		(request.method == "terminal/release" || request.method == acpMcpDisconnectMethod) {
		b.forgetResourceLocked(request.resource)
	}
	if resource := acpCreatedResource(request.method, envelope.Result); resource != "" {
		if b.resourceOwners == nil {
			b.resourceOwners = make(map[string]string)
		}
		if _, known := b.resourceOwners[resource]; !known {
			for len(b.resourceOrder) >= acpResourceOwnersMax {
				delete(b.resourceOwners, b.resourceOrder[0])
				b.resourceOrder = b.resourceOrder[1:]
			}
			b.resourceOrder = append(b.resourceOrder, resource)
		}
		b.resourceOwners[resource] = client.identity()
	}
	return 0
}

func (b *acpBridge) forgetResourceLocked(resource string) {
	if _, known := b.resourceOwners[resource]; !known {
		return
	}
	delete(b.resourceOwners, resource)
	if index := slices.Index(b.resourceOrder, resource); index >= 0 {
		b.resourceOrder = slices.Delete(b.resourceOrder, index, index+1)
	}
}

// publishPeerPrompt tells the other devices what client is sending the
// agent, and returns the session it is for, or nothing when it could not be
// announced. The sender shows its own prompt, so its copy is passive.
func (b *acpBridge) publishPeerPrompt(client *acpBridgeClient, envelope acpEnvelope) string {
	var prompt struct {
		SessionID string            `json:"sessionId"`
		Prompt    []json.RawMessage `json:"prompt"`
	}
	if json.Unmarshal(envelope.Params, &prompt) != nil || !validAcpSessionID(prompt.SessionID) {
		return ""
	}
	// Bounded like the transcript's copy of a prompt: a block that does not
	// fit, such as a large image, shows only on the device that sent it
	// until the conversation is next loaded.
	blocks := make([]json.RawMessage, 0, len(prompt.Prompt))
	remaining := acpPromptTranscriptMaxBytes
	for _, block := range prompt.Prompt {
		if len(block) > remaining {
			continue
		}
		remaining -= len(block)
		blocks = append(blocks, block)
	}
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpPeerPromptMethod,
		"params": map[string]any{
			"sessionId": prompt.SessionID,
			"requestId": envelope.ID,
			"prompt":    blocks,
		},
	})
	if err != nil {
		return ""
	}
	b.publishNotice(data, acpEventRoute{except: client.identity()})
	return prompt.SessionID
}

// reserveInFlight counts a prompt or a steer as in flight before it is sent
// on. forwardInputFromClient registers it in full, and takes it back when
// the provider does not get it.
func (b *acpBridge) reserveInFlight(key string, session string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.inFlightTurns[key] = struct{}{}
	if session == "" {
		return
	}
	if b.inFlightSessions == nil {
		b.inFlightSessions = make(map[string]string)
	}
	b.inFlightSessions[key] = session
}

// noteAnnouncedSteer remembers a steer the other devices were just shown,
// until the provider says whether it took it.
func (b *acpBridge) noteAnnouncedSteer(key string, client *acpBridgeClient, session string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.announcedSteers) >= acpAnnouncedSteersMax {
		return
	}
	if b.announcedSteers == nil {
		b.announcedSteers = make(map[string]acpAnnouncedSteer)
	}
	b.announcedSteers[key] = acpAnnouncedSteer{device: client.identity(), session: session}
}

// settleAnnouncedSteerLocked acts on the provider's answer to a steer the
// other devices were shown. Unless the steer joined the running turn, the
// device that sent it takes it back to send as a prompt later, and the
// others are told to take it out of the conversation: they would otherwise
// show it twice once that prompt is announced.
func (b *acpBridge) settleAnnouncedSteerLocked(key string, response acpEnvelope) {
	steer, announced := b.announcedSteers[key]
	if !announced {
		return
	}
	delete(b.announcedSteers, key)
	var result struct {
		Outcome string `json:"outcome"`
	}
	failed := len(response.Error) > 0 && string(bytes.TrimSpace(response.Error)) != "null"
	if !failed && json.Unmarshal(response.Result, &result) == nil && result.Outcome == "injected" {
		return
	}
	b.notices = append(b.notices, acpQueuedNotice{
		data:  acpPromptWithdrawnNotice(steer.session, json.RawMessage(key)),
		route: acpEventRoute{except: steer.device},
	})
}

func acpPromptWithdrawnNotice(session string, id json.RawMessage) json.RawMessage {
	data, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpPeerPromptWithdrawnMethod,
		"params":  map[string]any{"sessionId": session, "requestId": id},
	})
	return data
}

// withdrawPeerPrompt tells the other devices that a prompt or a steer they
// were shown was not written to the provider, so they take it out of the
// conversation. Its sender is told the input failed, and a prompt it sends
// again is announced again.
func (b *acpBridge) withdrawPeerPrompt(client *acpBridgeClient, envelope acpEnvelope) {
	if !client.shared || len(envelope.ID) == 0 ||
		(envelope.method != acpPromptMethod && envelope.method != acpSteeringMethod) {
		return
	}
	// publishPeerPrompt announced it only if it names a session.
	if session := acpSessionID(envelope.Params); session != "" {
		b.publishNotice(
			acpPromptWithdrawnNotice(session, envelope.ID),
			acpEventRoute{except: client.identity()},
		)
	}
}

// inFlightSessionRefsLocked lists the sessions a client request or a turn is
// in flight for, or nothing when they are too many to list.
func (b *acpBridge) inFlightSessionRefsLocked() []string {
	sessions := make(map[string]struct{}, len(b.inFlightSessions)+len(b.push.activeTurns))
	for _, session := range b.inFlightSessions {
		sessions[session] = struct{}{}
	}
	for session := range b.push.activeTurns {
		sessions[session] = struct{}{}
	}
	if len(sessions) > acpInFlightSessionRefsMax {
		return nil
	}
	refs := make([]string, 0, len(sessions))
	for session := range maps.Keys(sessions) {
		refs = append(refs, acpPushSessionIDRef(session))
	}
	slices.Sort(refs)
	return refs
}

func acpRequestResolvedNotice(id json.RawMessage) json.RawMessage {
	data, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpPeerRequestResolvedMethod,
		"params":  map[string]any{"requestId": id},
	})
	return data
}

// publishOwedResolution tells the other devices that a request they were
// all given has its answer, unless they were told already. answer is that
// answer's number, or zero for whichever answer to key is owed.
func (b *acpBridge) publishOwedResolution(key string, answer uint64) {
	b.mu.Lock()
	owed, known := b.owedResolutions[key]
	b.mu.Unlock()
	if !known || (answer != 0 && owed.number != answer) {
		return
	}
	// publishRouted looks again under its own lock, so two callers cannot
	// both announce it. It compares the number too: by then the provider may
	// have asked again under key and another device answered, and that
	// answer's notice leaves out a different device.
	b.publishNotice(
		acpRequestResolvedNotice(json.RawMessage(key)),
		acpEventRoute{except: owed.answerer, resolves: key, answer: owed.number},
	)
}

// forgetOwedResolution takes back a resolution whose answer the provider did
// not get: the request is pending again, on every device.
func (b *acpBridge) forgetOwedResolution(key string, answer uint64) {
	b.mu.Lock()
	if b.owedResolutions[key].number == answer {
		delete(b.owedResolutions, key)
	}
	b.mu.Unlock()
}

// publishNotice publishes a notification of the bridge's own in sequence, so
// a client that resumes later replays it in order with the output around it.
func (b *acpBridge) publishNotice(data json.RawMessage, route acpEventRoute) {
	if len(data) > 0 {
		b.publishRouted("output", data, "", nil, route, true)
	}
}

// flushSettled sends what was queued while b.mu was held: the notices, the
// answers the bridge gives the provider for a device that is gone, then the
// requests handed to another device. Publishing one can queue more, when it
// finds a client that stopped reading.
//
// The notices go first. One of them tells the device that is gone to drop
// its request, and the provider may ask again under that request's ID as
// soon as it has the answer: told afterwards, the device would drop the new
// request instead.
//
// A provider whose input queue is full has stopped reading. An answer that
// could not be queued is the only one its request will get, so the provider
// is failed, as it is when it cannot be told a request was cancelled.
func (b *acpBridge) flushSettled() {
	if b.flushSettledQueues() {
		return
	}
	b.mu.Lock()
	running := b.state == "running"
	b.mu.Unlock()
	if running {
		b.failProviderProtocol()
	}
}

// flushSettledQueues does the work of flushSettled, and reports false when
// the provider's input queue had no room for an answer.
func (b *acpBridge) flushSettledQueues() bool {
	queued := true
	for {
		b.mu.Lock()
		notices, replies, handovers := b.notices, b.providerReplies, b.handovers
		b.notices, b.providerReplies, b.handovers = nil, nil, nil
		b.mu.Unlock()
		if len(notices) == 0 && len(replies) == 0 && len(handovers) == 0 {
			return queued
		}
		for _, notice := range notices {
			b.publishNotice(notice.data, notice.route)
		}
		for _, reply := range replies {
			if errors.Is(b.queueProviderInput(reply, nil), errAcpProviderInputFull) {
				queued = false
			}
		}
		for _, key := range handovers {
			b.publishHandover(key)
		}
	}
}

// loadOwnerLocked names the device whose history load is replaying
// sessionID, so the others are not shown a conversation they already have
// a second time. Notifications do not say which load they answer; a provider
// works through its requests in order, so they belong to the oldest one
// still unanswered.
func (b *acpBridge) loadOwnerLocked(sessionID string) string {
	if len(b.loadingSessions) == 0 || !validAcpSessionID(sessionID) {
		return ""
	}
	oldest := ""
	var oldestOrder uint64
	for id, root := range b.loadingSessions {
		if !b.sessionInTreeLocked(sessionID, root) {
			continue
		}
		var order uint64
		if load := b.transcript.loads[id]; load != nil {
			order = load.order
		}
		if oldest == "" || order < oldestOrder || (order == oldestOrder && id < oldest) {
			oldest, oldestOrder = id, order
		}
	}
	return b.loadClients[oldest]
}

// promptInFlightLocked reports whether the agent is working on a prompt in
// sessionID, whose output every device shows as it arrives.
func (b *acpBridge) promptInFlightLocked(sessionID string) bool {
	if _, active := b.push.activeTurns[sessionID]; active {
		return true
	}
	for _, prompt := range b.push.prompts {
		if prompt.sessionID == sessionID && !prompt.settled {
			return true
		}
	}
	return false
}

func (b *acpBridge) sharedLoadWaitDuration() time.Duration {
	if b.sharedLoadWait > 0 {
		return b.sharedLoadWait
	}
	return acpSharedLoadWait
}

func (b *acpBridge) sameSessionTreeLocked(first, second string) bool {
	return b.sessionInTreeLocked(first, second) || b.sessionInTreeLocked(second, first)
}

// signalLoadChangedLocked wakes the frames admitSharedInput holds: a load
// ended, or the provider asked a client something.
func (b *acpBridge) signalLoadChangedLocked() {
	if b.loadChanged != nil {
		close(b.loadChanged)
		b.loadChanged = nil
	}
}

// shareLoadsLocked sends every device what the loads in flight of
// sessionID's tree replay from here on, and reports whether there are any.
func (b *acpBridge) shareLoadsLocked(sessionID string) bool {
	found := false
	for id, root := range b.loadingSessions {
		if b.sameSessionTreeLocked(sessionID, root) {
			delete(b.loadClients, id)
			found = true
		}
	}
	return found
}

// loadBusyLocked reports whether another device is loading sessionID, or is
// about to.
func (b *acpBridge) loadBusyLocked(sessionID string, client *acpBridgeClient) bool {
	for id, root := range b.loadingSessions {
		if b.loadDevices[id] != client.identity() && b.sameSessionTreeLocked(sessionID, root) {
			return true
		}
	}
	for reserved, holder := range b.loadReserved {
		if holder != client.id && b.sameSessionTreeLocked(sessionID, reserved) {
			return true
		}
	}
	return false
}

// acpSerializedInput names the session a load, a prompt or a steer in data
// is for, and reports whether it is a load.
func acpSerializedInput(data json.RawMessage) (session string, load bool) {
	// Most frames are answers and notifications; only these are parsed twice.
	named := bytes.Contains(data, []byte(`"session/`)) ||
		bytes.Contains(data, []byte(acpSteeringMethod))
	if len(data) == 0 || len(data) > acpMaxFrameBytes || !named || !json.Valid(data) {
		return "", false
	}
	envelope := parseAcpEnvelope(data)
	if len(envelope.ID) == 0 {
		return "", false
	}
	switch {
	case isAcpReplayingLoadRequest(envelope.method, envelope.Params):
		load = true
	case envelope.method != acpPromptMethod && envelope.method != acpSteeringMethod:
		return "", false
	}
	if session = acpSessionID(envelope.Params); !validAcpSessionID(session) {
		return "", false
	}
	return session, load
}

// answerOwedLocked reports whether the provider waits on a request client
// may be the one to answer.
func (b *acpBridge) answerOwedLocked(client *acpBridgeClient) bool {
	for key := range b.pendingRequests {
		request := b.directed[key]
		if request == nil || request.owner == "" || request.owner == client.identity() {
			return true
		}
	}
	return false
}

// admitSharedInput holds a sharing client's load, prompt or steer while
// another device loads the same session, so the provider is sent one after
// the other, and reserves the session for a load until the bridge has
// registered it. It reports false when the client was detached meanwhile,
// and its frame is not taken. The client's later frames wait behind this
// one, its answers among them, so the frame goes on at once when the
// provider asks the client something: the load may need that answer to end.
// It goes on after acpSharedLoadWait too. Every device is then sent what the
// overlap produces.
func (b *acpBridge) admitSharedInput(client *acpBridgeClient, data json.RawMessage) bool {
	if !client.shared {
		return true
	}
	session, load := acpSerializedInput(data)
	if session == "" {
		return true
	}
	deadline := time.NewTimer(b.sharedLoadWaitDuration())
	defer deadline.Stop()
	for {
		b.mu.Lock()
		if b.clients[client.id] != client {
			b.mu.Unlock()
			return false
		}
		busy := b.loadBusyLocked(session, client)
		if busy && b.answerOwedLocked(client) {
			b.mu.Unlock()
			return true
		}
		if !busy {
			if load {
				if b.loadReserved == nil {
					b.loadReserved = make(map[string]string)
				}
				b.loadReserved[session] = client.id
				client.reservedLoad = session
			}
			b.mu.Unlock()
			return true
		}
		if b.loadChanged == nil {
			b.loadChanged = make(chan struct{})
		}
		changed := b.loadChanged
		b.mu.Unlock()
		select {
		case <-changed:
		case <-client.done:
			return false
		case <-deadline.C:
			return true
		}
	}
}

// releaseLoadReservation ends the reservation a client's last frame made,
// if the load it was for did not register: the frame was refused or was not
// sent on.
func (b *acpBridge) releaseLoadReservation(client *acpBridgeClient) {
	session := client.reservedLoad
	if session == "" {
		return
	}
	client.reservedLoad = ""
	b.mu.Lock()
	if b.loadReserved[session] == client.id {
		delete(b.loadReserved, session)
		b.signalLoadChangedLocked()
	}
	b.mu.Unlock()
}
