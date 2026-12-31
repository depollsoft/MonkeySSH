package main

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"maps"
	"net"
	"slices"
	"time"
)

// ACP methods that mean the agent is blocked on the user. Both are part of the
// ACP specification, so these signals are generic across agents.
const (
	acpPermissionRequestMethod       = "session/request_permission"
	acpElicitationMethod             = "elicitation/create"
	acpPromptMethod                  = "session/prompt"
	acpRewindMethod                  = "session/rewind"
	acpPushKindPermission            = "permission"
	acpPushKindInput                 = "input"
	acpMaxObservedMessageSessions    = 64
	acpMaxAskedID                    = 128
	acpMaxObservedMessagesPerSession = 64
)

// acpBridgePushSignals counts the bridge events push notifications care about.
// The counters only grow, so a poller that remembers the last values sees
// every event between two polls even when it misses the moment itself. All
// methods require the bridge mutex.
type acpBridgePushSignals struct {
	permissionRequests uint64
	inputRequests      uint64
	completedTurns     uint64
	// All completions since this generation belong to completedSessionRef.
	completedSessionSince uint64
	completedSessionRef   string
	// attention maps pending provider requests that wait on the user to their
	// kind and generation. Entries whose request is no longer pending are
	// pruned when counted.
	attention map[string]acpAttentionRequest
	// askedIDs holds the ids of all such requests, pending or not.
	askedIDs map[string]struct{}
	// prompts maps in-flight client session/prompt request ids to their
	// session, submission order/sequence, and settlement state.
	prompts         map[string]acpPendingPrompt
	nextPromptOrder uint64
	// activeTurns holds sessions whose async ACP v2 turn is running (acked by
	// session/prompt or reported active by state_update) and will complete on
	// state_update { state: "idle" }.
	activeTurns map[string]acpActiveTurn
	// lastIdleSeq records the bridge sequence of the latest live idle (or
	// unknown) state_update observed per session.
	lastIdleSeq map[string]uint64
	// observedUserMessages records live user_message messageIds observed per
	// session together with the bridge sequence at which they appeared, so a
	// late prompt ack for a message already inserted before idle does not
	// reactivate activeTurns.
	observedUserMessages    map[string]*acpObservedMessages
	observedMessageSessions []string
	// heldTurns holds the sessions whose prompt turn ended while their
	// subagents still worked. Each counts as one completed turn once none of
	// its subagents works and no prompt of the session is in flight.
	heldTurns map[string]struct{}
	// delivered is the server-reported push delivery record; see
	// acpPushDeliveredCommand.
	delivered map[string]uint64
}

// Use a fixed-size reference because a valid ACP session id can be larger
// than the entire encrypted push payload.
func acpPushSessionRef(params json.RawMessage) string {
	return acpPushSessionIDRef(acpSessionID(params))
}

func acpPushSessionIDRef(id string) string {
	if id == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(id))
	return hex.EncodeToString(sum[:])
}

// acpActiveTurn tracks an active foreground turn for a session.
// boundPromptID, when non-empty, names the single unacknowledged prompt that
// initiated this running interval before its acknowledgment arrived.
type acpActiveTurn struct {
	boundPromptID string
	// unprompted marks a turn that the agent began by itself.
	unprompted bool
}

type acpObservedMessages struct {
	seqByID map[string]uint64
	order   []string
}

// acpPendingPrompt tracks an in-flight session/prompt request so out-of-order
// ACP v2 state_update transitions and late acknowledgments keep foreground
// state accurate without settling overlapping prompts early.
type acpPendingPrompt struct {
	sessionID    string
	submittedSeq uint64
	order        uint64
	settled      bool
}

func (p *acpBridgePushSignals) trackClientRequestLocked(method string, id string, params json.RawMessage) {
	p.trackClientRequestAtLocked(method, id, params, 0)
}

func (p *acpBridgePushSignals) trackClientRequestAtLocked(method string, id string, params json.RawMessage, submittedSeq uint64) {
	if method != acpPromptMethod || id == "" {
		return
	}
	if p.prompts == nil {
		p.prompts = map[string]acpPendingPrompt{}
	}
	p.nextPromptOrder++
	p.prompts[id] = acpPendingPrompt{
		sessionID:    acpSessionID(params),
		submittedSeq: submittedSeq,
		order:        p.nextPromptOrder,
	}
}

func (p *acpBridgePushSignals) forgetClientRequestLocked(id string) {
	prompt, ok := p.prompts[id]
	if !ok {
		return
	}
	delete(p.prompts, id)
	if turn, active := p.activeTurns[prompt.sessionID]; active && turn.boundPromptID == id {
		turn.boundPromptID = ""
		p.activeTurns[prompt.sessionID] = turn
	}
}

func (p *acpBridgePushSignals) observeUserMessageLocked(sessionID string, messageID string, eventSeq uint64) {
	if sessionID == "" || messageID == "" || eventSeq == 0 {
		return
	}
	if p.observedUserMessages == nil {
		p.observedUserMessages = map[string]*acpObservedMessages{}
	}
	observed := p.observedUserMessages[sessionID]
	if observed == nil {
		for len(p.observedMessageSessions) >= acpMaxObservedMessageSessions {
			evicted := p.observedMessageSessions[0]
			p.observedMessageSessions = p.observedMessageSessions[1:]
			delete(p.observedUserMessages, evicted)
			delete(p.lastIdleSeq, evicted)
		}
		observed = &acpObservedMessages{seqByID: map[string]uint64{}}
		p.observedUserMessages[sessionID] = observed
		p.observedMessageSessions = append(p.observedMessageSessions, sessionID)
	}
	if _, exists := observed.seqByID[messageID]; exists {
		return
	}
	for len(observed.order) >= acpMaxObservedMessagesPerSession {
		evicted := observed.order[0]
		observed.order = observed.order[1:]
		delete(observed.seqByID, evicted)
	}
	observed.order = append(observed.order, messageID)
	observed.seqByID[messageID] = eventSeq
}

func (p *acpBridgePushSignals) messageSettledByIdleLocked(sessionID string, messageID string) bool {
	if sessionID == "" || messageID == "" {
		return false
	}
	idleSeq := p.lastIdleSeq[sessionID]
	if idleSeq == 0 {
		return false
	}
	observed := p.observedUserMessages[sessionID]
	if observed == nil {
		return false
	}
	msgSeq, ok := observed.seqByID[messageID]
	return ok && msgSeq <= idleSeq
}

func (p *acpBridgePushSignals) oldestUnsettledPromptLocked(sessionID string, eventSeq uint64, requireBeforeEvent bool) (string, bool) {
	bestID := ""
	var bestOrder uint64
	for id, prompt := range p.prompts {
		if prompt.sessionID != sessionID || prompt.settled {
			continue
		}
		if requireBeforeEvent && eventSeq > 0 && prompt.submittedSeq >= eventSeq {
			continue
		}
		if bestID == "" || prompt.order < bestOrder {
			bestID = id
			bestOrder = prompt.order
		}
	}
	return bestID, bestID != ""
}

// acpAttentionRequest is a provider request that waits on the user.
type acpAttentionRequest struct {
	// id is the request's JSON-RPC id, or empty when an earlier request had it
	// too. The app names what it raised by this id, and such a report can
	// still be on its way when the id comes back.
	id     string
	method string
	// generation is the request's number among requests of its kind: the
	// kind's counter just after the request.
	generation uint64
	sessionRef string
}

// acpPendingAttention counts the pending requests of each kind and names the
// oldest of each by its generation, 0 when none is pending.
type acpPendingAttention struct {
	permission, input             int
	oldestPermission, oldestInput acpAttentionRequest
}

// oldestIDs has the JSON-RPC id of the oldest pending request of each kind,
// unless the id names more than one request.
func (a acpPendingAttention) oldestIDs() map[string]string {
	ids := map[string]string{}
	for kind, request := range map[string]acpAttentionRequest{
		acpPushKindPermission: a.oldestPermission,
		acpPushKindInput:      a.oldestInput,
	} {
		if request.id != "" {
			ids[kind] = request.id
		}
	}
	return ids
}

func (p *acpBridgePushSignals) observeProviderRequestLocked(method string, id string, params json.RawMessage) {
	var generation uint64
	switch method {
	case acpPermissionRequestMethod:
		p.permissionRequests++
		generation = p.permissionRequests
	case acpElicitationMethod:
		p.inputRequests++
		generation = p.inputRequests
	default:
		return
	}
	if p.attention == nil {
		p.attention = map[string]acpAttentionRequest{}
	}
	sessionRef := acpPushSessionRef(params)
	if sessionRef == "" && method == acpElicitationMethod {
		// A request-scoped elicitation can name its in-flight prompt instead.
		var scope struct {
			RequestID json.RawMessage `json:"requestId"`
		}
		if json.Unmarshal(params, &scope) == nil && len(scope.RequestID) > 0 {
			sessionRef = acpPushSessionIDRef(p.prompts[acpRequestKey(scope.RequestID)].sessionID)
		}
	}
	unique := id
	if _, used := p.askedIDs[id]; used || len(id) > acpMaxAskedID {
		unique = ""
	} else {
		if p.askedIDs == nil {
			p.askedIDs = map[string]struct{}{}
		}
		p.askedIDs[id] = struct{}{}
	}
	p.attention[id] = acpAttentionRequest{id: unique, method: method, generation: generation, sessionRef: sessionRef}
}

// observeProviderResponseLocked ends the prompt turn id. busy, when set,
// reports whether a session's subagents still work; a turn whose session has
// one is held rather than counted, since the agent is not yet waiting on the
// user. A turn held earlier for the same session counts together with this
// one.
func (p *acpBridgePushSignals) observeProviderResponseLocked(id string, busy func(sessionID string) bool) {
	prompt, ok := p.prompts[id]
	if !ok {
		return
	}
	delete(p.prompts, id)
	sessionID := prompt.sessionID
	if turn, active := p.activeTurns[sessionID]; active && turn.boundPromptID == id {
		delete(p.activeTurns, sessionID)
	}
	if prompt.settled {
		return
	}
	if (busy != nil && busy(sessionID)) || p.promptInFlightLocked(sessionID) {
		if p.heldTurns == nil {
			p.heldTurns = map[string]struct{}{}
		}
		p.heldTurns[sessionID] = struct{}{}
		return
	}
	delete(p.heldTurns, sessionID)
	p.completeTurnLocked(sessionID)
}

// observeAsyncPromptAckLocked handles the immediate insertion response to an
// async ACP v2 session/prompt request. A successful ack transitions the
// session into activeTurns so completion counts when state_update reports
// idle; a pre-insertion error, a prompt settled before its ack, or a messageId
// already inserted before an idle transition clears the prompt without
// (re)activating activeTurns.
func (p *acpBridgePushSignals) observeAsyncPromptAckLocked(id string, succeeded bool, messageID string) {
	prompt, ok := p.prompts[id]
	if !ok {
		return
	}
	delete(p.prompts, id)
	sessionID := prompt.sessionID
	if turn, active := p.activeTurns[sessionID]; active && turn.boundPromptID == id {
		turn.boundPromptID = ""
		p.activeTurns[sessionID] = turn
	}
	if !succeeded || sessionID == "" || prompt.settled {
		return
	}
	if p.messageSettledByIdleLocked(sessionID, messageID) {
		return
	}
	if p.activeTurns == nil {
		p.activeTurns = map[string]acpActiveTurn{}
	}
	turn := p.activeTurns[sessionID]
	turn.unprompted = false
	p.activeTurns[sessionID] = turn
}

// observeStateUpdateLocked tracks ACP v2 state_update transitions for push
// turn-completion signals. Running binds at most the oldest unsettled pending
// prompt when transitioning from idle so overlapping queued prompts are not
// settled early. An idle arriving without running settles only the oldest
// unsettled prompt submitted strictly before this notification (ignoring
// initial idle snapshots before submission or during session setup).
func (p *acpBridgePushSignals) observeStateUpdateLocked(
	sessionID string,
	state string,
	eventSeq uint64,
	setupInFlight bool,
	busy func(sessionID string) bool,
) {
	if sessionID == "" {
		return
	}
	switch state {
	case "running", "requires_action":
		if p.activeTurns == nil {
			p.activeTurns = map[string]acpActiveTurn{}
		}
		if _, active := p.activeTurns[sessionID]; !active {
			boundID, _ := p.oldestUnsettledPromptLocked(sessionID, eventSeq, true)
			p.activeTurns[sessionID] = acpActiveTurn{boundPromptID: boundID, unprompted: boundID == ""}
		}
	case "idle":
		if eventSeq > 0 {
			if p.lastIdleSeq == nil {
				p.lastIdleSeq = map[string]uint64{}
			}
			if eventSeq > p.lastIdleSeq[sessionID] {
				p.lastIdleSeq[sessionID] = eventSeq
			}
		}
		turn, active := p.activeTurns[sessionID]
		if active {
			delete(p.activeTurns, sessionID)
			if turn.boundPromptID != "" {
				if prompt, ok := p.prompts[turn.boundPromptID]; ok {
					prompt.settled = true
					p.prompts[turn.boundPromptID] = prompt
				}
			}
		} else {
			if setupInFlight {
				return
			}
			settledID, ok := p.oldestUnsettledPromptLocked(sessionID, eventSeq, true)
			if !ok {
				return
			}
			prompt := p.prompts[settledID]
			prompt.settled = true
			p.prompts[settledID] = prompt
		}
		if busy != nil && busy(sessionID) {
			if p.heldTurns == nil {
				p.heldTurns = map[string]struct{}{}
			}
			p.heldTurns[sessionID] = struct{}{}
			return
		}
		delete(p.heldTurns, sessionID)
		p.completeTurnLocked(sessionID)
	case "unknown":
		if eventSeq > 0 {
			if p.lastIdleSeq == nil {
				p.lastIdleSeq = map[string]uint64{}
			}
			if eventSeq > p.lastIdleSeq[sessionID] {
				p.lastIdleSeq[sessionID] = eventSeq
			}
		}
		if turn, active := p.activeTurns[sessionID]; active {
			delete(p.activeTurns, sessionID)
			if turn.boundPromptID != "" {
				if prompt, ok := p.prompts[turn.boundPromptID]; ok {
					prompt.settled = true
					p.prompts[turn.boundPromptID] = prompt
				}
			}
		}
	}
}

func (p *acpBridgePushSignals) hasActiveTurnExcludingLocked(sessionID, excludePromptID string) bool {
	if sessionID == "" {
		return false
	}
	if _, active := p.activeTurns[sessionID]; active {
		return true
	}
	for id, prompt := range p.prompts {
		if id != excludePromptID && prompt.sessionID == sessionID && !prompt.settled {
			return true
		}
	}
	return false
}

func (p *acpBridgePushSignals) clearActiveTurnsLocked() {
	p.activeTurns = nil
	p.prompts = nil
	p.lastIdleSeq = nil
	p.observedUserMessages = nil
	p.observedMessageSessions = nil
}

func (p *acpBridgePushSignals) completeTurnLocked(sessionID string) {
	sessionRef := acpPushSessionIDRef(sessionID)
	p.completedTurns++
	if p.completedTurns == 1 || sessionRef != p.completedSessionRef {
		p.completedSessionSince = p.completedTurns
		p.completedSessionRef = sessionRef
	}
}

// settleHeldTurnsLocked counts each held turn whose session no longer works:
// busy reports that its subagents still do, and a prompt of the session in
// flight keeps the hold for that prompt's own end. A nil busy means nothing
// works any more, as when the provider exited, and counts every held turn.
func (p *acpBridgePushSignals) settleHeldTurnsLocked(busy func(sessionID string) bool) {
	if len(p.heldTurns) == 0 {
		return
	}
	for _, sessionID := range slices.Sorted(maps.Keys(p.heldTurns)) {
		if busy != nil && (busy(sessionID) || p.promptInFlightLocked(sessionID)) {
			continue
		}
		delete(p.heldTurns, sessionID)
		p.completeTurnLocked(sessionID)
	}
}

// workingSessionRefsLocked lists the sessions with a turn that has not counted
// as completed yet, or nothing when they are too many to list.
func (p *acpBridgePushSignals) workingSessionRefsLocked() []string {
	sessions := maps.Clone(p.heldTurns)
	if sessions == nil {
		sessions = map[string]struct{}{}
	}
	for session := range p.activeTurns {
		sessions[session] = struct{}{}
	}
	for _, prompt := range p.prompts {
		if !prompt.settled {
			sessions[prompt.sessionID] = struct{}{}
		}
	}
	return acpStatusSessionRefs(sessions)
}

func (p *acpBridgePushSignals) promptInFlightLocked(sessionID string) bool {
	if _, active := p.activeTurns[sessionID]; active {
		return true
	}
	for _, prompt := range p.prompts {
		if prompt.sessionID == sessionID && !prompt.settled {
			return true
		}
	}
	return false
}

// pendingAttentionLocked counts permission and input requests that are still
// pending and forgets the ones that were answered or cancelled.
func (p *acpBridgePushSignals) pendingAttentionLocked(pending map[string]struct{}) acpPendingAttention {
	var counts acpPendingAttention
	oldest := func(current, request acpAttentionRequest) acpAttentionRequest {
		if current.generation == 0 || request.generation < current.generation {
			return request
		}
		return current
	}
	for id, request := range p.attention {
		if _, ok := pending[id]; !ok {
			delete(p.attention, id)
			continue
		}
		if request.method == acpPermissionRequestMethod {
			counts.permission++
			counts.oldestPermission = oldest(counts.oldestPermission, request)
		} else {
			counts.input++
			counts.oldestInput = oldest(counts.oldestInput, request)
		}
	}
	return counts
}

// acpPushDeliveredCommand records which pending request a server pushed to a
// device, so its successor does not push it again.
const acpPushDeliveredCommand = "push_delivered"

// acpPushDeliveredLimit bounds the per-bridge delivered map.
const acpPushDeliveredLimit = 128

type acpPushDeliveredRecord struct {
	DeviceID   string `json:"deviceId"`
	Kind       string `json:"kind"`
	Generation uint64 `json:"generation"`
}

func acpPushDeliveredKey(deviceID string, kind string) string {
	return deviceID + ":" + kind
}

func (p *acpBridgePushSignals) recordDeliveredLocked(record acpPushDeliveredRecord) {
	if p.delivered == nil {
		p.delivered = map[string]uint64{}
	}
	key := acpPushDeliveredKey(record.DeviceID, record.Kind)
	if _, known := p.delivered[key]; !known && len(p.delivered) >= acpPushDeliveredLimit {
		return
	}
	p.delivered[key] = record.Generation
}

func (p *acpBridgePushSignals) deliveredSnapshotLocked() map[string]uint64 {
	if len(p.delivered) == 0 {
		return nil
	}
	snapshot := make(map[string]uint64, len(p.delivered))
	for key, generation := range p.delivered {
		snapshot[key] = generation
	}
	return snapshot
}

func (b *acpBridge) handlePushDeliveredCommand(conn net.Conn, message acpWireMessage) {
	var record acpPushDeliveredRecord
	if json.Unmarshal(message.Data, &record) != nil ||
		!pushDeviceIDPattern.MatchString(record.DeviceID) ||
		(record.Kind != acpPushKindPermission && record.Kind != acpPushKindInput) {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid push delivery record",
		})
		return
	}
	b.mu.Lock()
	b.push.recordDeliveredLocked(record)
	b.mu.Unlock()
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpPushDeliveredCommand,
	})
}

// recordAcpBridgePushDelivered tells a bridge which generation of a pending
// request was pushed to a device.
func recordAcpBridgePushDelivered(bridgeID string, deviceID string, kind string, generation uint64) error {
	conn, err := dialAcpBridge(bridgeID)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(acpRequestTimeout)); err != nil {
		return err
	}
	data, err := json.Marshal(acpPushDeliveredRecord{DeviceID: deviceID, Kind: kind, Generation: generation})
	if err != nil {
		return err
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "command",
		Command: acpPushDeliveredCommand,
		Data:    data,
	}); err != nil {
		return err
	}
	_, err = readAcpWireFrame(bufio.NewReader(conn))
	return err
}
