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
}

type acpQueuedNotice struct {
	data  json.RawMessage
	route acpEventRoute
}

// acpDeclaredSessionsMax bounds the open sessions the bridge keeps for one
// client.
const acpDeclaredSessionsMax = 64

// declareSessions records the sessions a sharing client says it has open, in
// place of what it said before. A client says so when it attaches and
// whenever that changes, since it opens a chat whose turn is running, and
// closes any chat, without sending the provider anything.
func (b *acpBridge) declareSessions(client *acpBridgeClient, sessions []string) {
	b.mu.Lock()
	previous := client.sessions
	client.sessions = boundedAcpDeclaredSessions(sessions)
	stalled := false
	if client.sharedQueue && b.clients[client.id] == client {
		// A chat it has just opened may have prompts queued. It is told
		// their content again: a client keeps none for a chat it closed.
		for _, session := range client.sessions {
			if slices.Contains(previous, session) {
				continue
			}
			delete(client.queueSent, session)
			if !b.sendQueueLocked(client, session) {
				stalled = true
				break
			}
		}
	}
	b.mu.Unlock()
	if stalled {
		b.detachClient(client.id)
	}
}

func boundedAcpDeclaredSessions(sessions []string) []string {
	return sessions[:min(len(sessions), acpDeclaredSessionsMax)]
}

// showsSessionLocked reports whether client said it has open the chat that a
// request about session shows in: session itself or a session above it. What
// a user does about a subagent's session they do in its parent's chat.
func (b *acpBridge) showsSessionLocked(client *acpBridgeClient, session string) bool {
	return slices.ContainsFunc(client.sessions, func(open string) bool {
		return b.sessionInTreeLocked(session, open)
	})
}

// sessionServerLocked names the device that serves a request about session:
// primary, unless it does not have the request's chat open and another
// attached device does. One provider can run several chats, such as a fork
// beside the chat it was made from, and a device can show its user only a
// request about a chat it has open: a file write sent to any other waits for
// an approval nobody is asked for. primary is nil while its place is kept
// for a device whose connection dropped, and the result is nil when no
// attached device then has the chat open.
func (b *acpBridge) sessionServerLocked(
	session string,
	primary *acpBridgeClient,
) *acpBridgeClient {
	if primary != nil &&
		(!primary.shared || !validAcpSessionID(session) || b.showsSessionLocked(primary, session)) {
		return primary
	}
	server := primary
	for _, client := range b.clients {
		if client == primary || !client.shared || !b.showsSessionLocked(client, session) {
			continue
		}
		if server == primary || client.lastSeen.After(server.lastSeen) ||
			(client.lastSeen.Equal(server.lastSeen) && client.id < server.id) {
			server = client
		}
	}
	return server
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
	return detached && now.Sub(at) < acpSharedDetachGrace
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
		if event.clientRequest && !skip {
			_, pending := b.pendingRequests[event.pendingID]
			skip = !pending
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
// that has the terminal or MCP connection it is about, or else the device
// sessionServerLocked names. With no such device, the request waits for the
// one the primary's place is kept for, or for the next device to attach.
func (b *acpBridge) directRequestLocked(key string, envelope acpEnvelope, now time.Time) {
	request := &acpDirectedRequest{
		method:   envelope.method,
		resource: acpRequestResource(envelope.method, envelope.Params),
		session:  acpSessionID(envelope.Params),
	}
	if owner := b.resourceOwners[request.resource]; request.resource != "" &&
		b.identityHoldsLocked(owner, now) {
		request.owner = owner
	} else if server := b.sessionServerLocked(
		request.session,
		b.clients[b.writerClientID],
	); server != nil {
		request.owner = server.identity()
	} else {
		request.owner = b.primaryReservedLocked(now)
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

// settleLostRequestsLocked settles the directed requests whose device is
// gone, now that primary serves. The provider is answered with an error for
// each: that device may have acted on the request, and a second device
// running the same command would run it twice.
//
// A primary that is attaching takes a request instead when no device ever
// had it, or when no other client is attached. An app the system killed in
// the background is replaced by a new process, which takes over what the old
// one was asked, as a writer taking a free lease always has. Its replay
// sends it the request, so it takes only what lies past after, where it
// resumes. A client that does not share was sent every request as it
// arrived, and takes them all.
func (b *acpBridge) settleLostRequestsLocked(
	primary *acpBridgeClient,
	now time.Time,
	attaching bool,
	after uint64,
) {
	identity := primary.identity()
	// An attaching client is added to b.clients once its attach is composed.
	alone := attaching && len(b.clients) == 0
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
		takes := !primary.shared
		if !takes && attaching && (alone || request.owner == "") {
			event := b.pendingRequestEventLocked(key)
			takes = event != nil && event.message.Sequence > after
		}
		if !takes {
			b.failLostRequestLocked(key, request)
			continue
		}
		if request.owner != "" && primary.shared {
			// Should that device come back holding the request, it drops it.
			b.notices = append(b.notices, acpQueuedNotice{
				data:  acpRequestResolvedNotice(json.RawMessage(key)),
				route: acpEventRoute{only: request.owner},
			})
		}
		request.owner = identity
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
	if request.owner != "" {
		b.notices = append(b.notices, acpQueuedNotice{
			data:  acpRequestResolvedNotice(json.RawMessage(key)),
			route: acpEventRoute{only: request.owner},
		})
	}
}

func (b *acpBridge) settleDirectedLocked(now time.Time) {
	if primary := b.clients[b.writerClientID]; primary != nil {
		b.settleLostRequestsLocked(primary, now, false, 0)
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
			time.AfterFunc(acpSharedDetachGrace, b.settleAfterGrace)
		default:
			delete(b.detached, identity)
		}
	}
	b.promotePrimaryLocked(now)
	b.settleDirectedLocked(now)
	b.releaseLeftQueueHoldsLocked(now)
}

// expireDetachedLocked ends the places kept for devices that did not come
// back, and fails what they were serving.
func (b *acpBridge) expireDetachedLocked(now time.Time) {
	expired := false
	for identity, at := range b.detached {
		if now.Sub(at) >= acpSharedDetachGrace {
			delete(b.detached, identity)
			expired = true
		}
	}
	if expired {
		b.promotePrimaryLocked(now)
		b.settleDirectedLocked(now)
		b.releaseLeftQueueHoldsLocked(now)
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
	b.releaseLeftQueueHoldsLocked(b.clock())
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
		b.settleLostRequestsLocked(client, now, false, 0)
	}
	b.mu.Unlock()
	b.flushSettled()
}

// observeSharedInput acts on an input frame a shared client sent, before it
// is forwarded. It reports whether the frame answers a request every device
// was given: the others are told of the answer once the provider has it.
func (b *acpBridge) observeSharedInput(client *acpBridgeClient, envelope acpEnvelope) bool {
	if !client.shared || len(envelope.ID) == 0 {
		return false
	}
	if len(envelope.Method) > 0 {
		if envelope.method == acpPromptMethod || envelope.method == acpSteeringMethod {
			b.makePrimary(client)
			// admitPrompt counted it as in flight before the others hear of
			// it. A device told of the prompt may ask at once whether its
			// turn runs, and must not be told the session is idle.
			// Before the prompt reaches the provider, so no reply to it can
			// reach the other devices first.
			session := b.publishPeerPrompt(client, envelope)
			if session != "" && envelope.method == acpSteeringMethod {
				b.noteAnnouncedSteer(acpRequestKey(envelope.ID), client, session)
			}
		}
		return false
	}
	broadcast := b.noteRequestAnswer(client, envelope)
	if broadcast {
		b.makePrimary(client)
	}
	return broadcast
}

// noteRequestAnswer records what a device's answer to a provider request
// says about its terminals and MCP connections. It reports whether the
// request was one every device was given.
func (b *acpBridge) noteRequestAnswer(client *acpBridgeClient, envelope acpEnvelope) bool {
	key := acpRequestKey(envelope.ID)
	b.mu.Lock()
	defer b.mu.Unlock()
	request := b.directed[key]
	if request == nil {
		return true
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
	return false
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
	data := acpPeerPromptNotice(prompt.SessionID, envelope.ID, prompt.Prompt, "")
	if data == nil {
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
	b.reserveInFlightLocked(key, session)
}

func (b *acpBridge) reserveInFlightLocked(key string, session string) {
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

// acpConfigOptionRequest is a change to a session's configuration, such as
// its model, that one device asked for and the agent has not answered.
type acpConfigOptionRequest struct {
	device  string
	session string
	// requested is the change that was asked for, as
	// {"configId":...,"value":...}, or nil when it is too large to pass on.
	requested json.RawMessage
}

const (
	acpSetConfigOptionMethod = "session/set_config_option"
	// acpConfigOptionRequestsMax bounds the unanswered configuration
	// changes whose answer the bridge passes on.
	acpConfigOptionRequestsMax = 64
	// acpConfigOptionRequestedMaxBytes bounds the change an answer the
	// bridge passes on names.
	acpConfigOptionRequestedMaxBytes = 1024
)

// noteConfigOptionRequestLocked remembers which device asked for a change to
// a session's configuration.
func (b *acpBridge) noteConfigOptionRequestLocked(id string, clientID string, envelope acpEnvelope) {
	if envelope.method != acpSetConfigOptionMethod ||
		len(b.configOptionRequests) >= acpConfigOptionRequestsMax {
		return
	}
	client := b.clients[clientID]
	session := acpSessionID(envelope.Params)
	if client == nil || !client.shared || session == "" {
		return
	}
	if b.configOptionRequests == nil {
		b.configOptionRequests = make(map[string]acpConfigOptionRequest)
	}
	request := acpConfigOptionRequest{device: client.identity(), session: session}
	var params struct {
		ConfigID string          `json:"configId"`
		Value    json.RawMessage `json:"value"`
	}
	if json.Unmarshal(envelope.Params, &params) == nil && params.ConfigID != "" && len(params.Value) > 0 {
		requested, err := json.Marshal(map[string]any{"configId": params.ConfigID, "value": params.Value})
		if err == nil && len(requested) <= acpConfigOptionRequestedMaxBytes {
			request.requested = requested
		}
	}
	b.configOptionRequests[id] = request
}

// settleConfigOptionRequestLocked tells the other devices the configuration
// the agent answered a change with, as the update the agent would send. Only
// the device that asked can read the answer, and an agent need not also
// report a change it was asked for: the others would go on showing the old
// model.
//
// The update also names the change that was asked for. An agent that takes a
// change during a turn and applies it when the turn ends answers with the
// old value, and the others can then show the choice as pending, as the
// device that made it does, or drop a pending choice of their own.
func (b *acpBridge) settleConfigOptionRequestLocked(key string, response acpEnvelope) {
	request, asked := b.configOptionRequests[key]
	if !asked {
		return
	}
	delete(b.configOptionRequests, key)
	if len(response.Error) > 0 && string(bytes.TrimSpace(response.Error)) != "null" {
		return
	}
	var result struct {
		ConfigOptions json.RawMessage `json:"configOptions"`
	}
	if json.Unmarshal(response.Result, &result) != nil ||
		!bytes.HasPrefix(bytes.TrimSpace(result.ConfigOptions), []byte("[")) {
		return
	}
	update := map[string]any{
		"sessionUpdate": "config_option_update",
		"configOptions": result.ConfigOptions,
	}
	if request.requested != nil {
		update["_meta"] = map[string]any{
			"monkeyssh": map[string]any{"requestedConfig": request.requested},
		}
	}
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params":  map[string]any{"sessionId": request.session, "update": update},
	})
	if err != nil {
		return
	}
	b.notices = append(b.notices, acpQueuedNotice{
		data:  data,
		route: acpEventRoute{except: request.device},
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
	return acpStatusSessionRefs(sessions)
}

// acpStatusSessionRefs names sessions for a status, or nothing when they are
// too many to list.
func acpStatusSessionRefs(sessions map[string]struct{}) []string {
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

// promptedSessionRefsLocked lists the sessions whose agent works on a prompt,
// and their latest subagents. It lists none during a history load, which sends
// updates as well and is waited for.
func (b *acpBridge) promptedSessionRefsLocked() []string {
	if len(b.loadingSessions) > 0 {
		return nil
	}
	sessions := map[string]struct{}{}
	for session, turn := range b.push.activeTurns {
		if !turn.unprompted {
			sessions[session] = struct{}{}
		}
	}
	for _, prompt := range b.push.prompts {
		if !prompt.settled && prompt.sessionID != "" {
			sessions[prompt.sessionID] = struct{}{}
		}
	}
	refs := make([]string, 0, len(sessions))
	for session := range sessions {
		refs = append(refs, acpPushSessionIDRef(session))
	}
	for _, child := range slices.Backward(b.childAssociations) {
		if _, prompted := sessions[child.root]; prompted && len(refs) < acpInFlightSessionRefsMax {
			refs = append(refs, acpPushSessionIDRef(child.Update.Child))
		}
	}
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

// publishNotice publishes a notification of the bridge's own in sequence, so
// a client that resumes later replays it in order with the output around it.
func (b *acpBridge) publishNotice(data json.RawMessage, route acpEventRoute) {
	if len(data) > 0 {
		b.publishRouted("output", data, "", nil, route, true)
	}
}

// flushSettled sends what was queued while b.mu was held: the notices, then
// the answers the bridge gives the provider for a device that is gone.
// Publishing one can queue more, when it finds a client that stopped
// reading.
//
// A provider whose input queue is full has stopped reading. An answer that
// could not be queued is the only one its request will get, so the provider
// is failed, as it is when it cannot be told a request was cancelled.
func (b *acpBridge) flushSettled() {
	b.flushQueues()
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
		notices, replies := b.notices, b.providerReplies
		b.notices, b.providerReplies = nil, nil
		b.mu.Unlock()
		if len(notices) == 0 && len(replies) == 0 {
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
	}
}

// loadOwnerLocked names the device whose history load is replaying
// sessionID, so the others are not shown a conversation they already have
// a second time. Loads of one session that overlap have no owner, so at
// most one load matches.
func (b *acpBridge) loadOwnerLocked(sessionID string) string {
	if !validAcpSessionID(sessionID) {
		return ""
	}
	for id, root := range b.loadingSessions {
		if owner := b.loadClients[id]; owner != "" && b.sessionInTreeLocked(sessionID, root) {
			return owner
		}
	}
	return ""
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

func (b *acpBridge) sameSessionTreeLocked(first, second string) bool {
	return b.sessionInTreeLocked(first, second) || b.sessionInTreeLocked(second, first)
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
