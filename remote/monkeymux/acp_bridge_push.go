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
	acpPermissionRequestMethod = "session/request_permission"
	acpElicitationMethod       = "elicitation/create"
	acpPromptMethod            = "session/prompt"
	acpPushKindPermission      = "permission"
	acpPushKindInput           = "input"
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
	// prompts maps in-flight client session/prompt request ids to their
	// session and async v2 turn-settlement state.
	prompts map[string]acpPendingPrompt
	// activeTurns holds sessions whose async ACP v2 turn is running (acked by
	// session/prompt or reported active by state_update) and will complete on
	// state_update { state: "idle" }.
	activeTurns map[string]struct{}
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

// acpPendingPrompt tracks an in-flight session/prompt request so an out-of-order
// ACP v2 prompt acknowledgment arriving after running -> idle cannot reactivate
// a turn that has already settled.
type acpPendingPrompt struct {
	sessionID string
	running   bool
	settled   bool
}

func (p *acpBridgePushSignals) trackClientRequestLocked(method string, id string, params json.RawMessage) {
	if method != acpPromptMethod || id == "" {
		return
	}
	if p.prompts == nil {
		p.prompts = map[string]acpPendingPrompt{}
	}
	p.prompts[id] = acpPendingPrompt{sessionID: acpSessionID(params)}
}

func (p *acpBridgePushSignals) forgetClientRequestLocked(id string) {
	delete(p.prompts, id)
}

// acpAttentionRequest is a provider request that waits on the user.
type acpAttentionRequest struct {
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
	p.attention[id] = acpAttentionRequest{method: method, generation: generation, sessionRef: sessionRef}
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
	if busy != nil && busy(sessionID) {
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
// idle; a pre-insertion error or an ack whose turn already settled through
// running -> idle clears the prompt without (re)activating activeTurns.
func (p *acpBridgePushSignals) observeAsyncPromptAckLocked(id string, succeeded bool) {
	prompt, ok := p.prompts[id]
	if !ok {
		return
	}
	delete(p.prompts, id)
	if !succeeded || prompt.sessionID == "" || prompt.settled {
		return
	}
	if p.activeTurns == nil {
		p.activeTurns = map[string]struct{}{}
	}
	p.activeTurns[prompt.sessionID] = struct{}{}
}

// observeStateUpdateLocked tracks ACP v2 state_update transitions for push
// turn-completion signals. Only a session that was actively running counts a
// completed turn when transitioning to idle, so initial idle snapshots (such
// as on session/resume) do not trigger spurious notifications.
func (p *acpBridgePushSignals) observeStateUpdateLocked(
	sessionID string,
	state string,
	busy func(sessionID string) bool,
) {
	if sessionID == "" {
		return
	}
	switch state {
	case "running", "requires_action":
		if p.activeTurns == nil {
			p.activeTurns = map[string]struct{}{}
		}
		p.activeTurns[sessionID] = struct{}{}
		for id, prompt := range p.prompts {
			if prompt.sessionID == sessionID && !prompt.settled {
				prompt.running = true
				p.prompts[id] = prompt
			}
		}
	case "idle":
		if _, active := p.activeTurns[sessionID]; !active {
			return
		}
		delete(p.activeTurns, sessionID)
		for id, prompt := range p.prompts {
			if prompt.sessionID == sessionID && prompt.running {
				prompt.settled = true
				p.prompts[id] = prompt
			}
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
		delete(p.activeTurns, sessionID)
		for id, prompt := range p.prompts {
			if prompt.sessionID == sessionID && prompt.running {
				prompt.settled = true
				p.prompts[id] = prompt
			}
		}
	}
}

func (p *acpBridgePushSignals) clearActiveTurnsLocked() {
	p.activeTurns = nil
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
