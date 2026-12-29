package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"time"
)

// A handed-off agent has no window of its own. The calling chat's bridge
// shows it to clients as a subagent of the calling session, with the frames
// an ACP agent uses for subagents it runs itself:
//
//   - a subagent_update names it (the agent and the task summary) and
//     carries its state: running, requires_action, idle. It is published
//     when the task is handed off, under a session id this bridge makes up,
//     so the agent shows before it has started;
//   - what its provider streams (messages, thoughts, tool calls, plans, its
//     own subagents) is published under that session id;
//   - a request it makes of the user (a permission, a question) is published
//     under an id of this bridge's, and the answer is carried back;
//   - a client's session/cancel for it stops the task.
//
// A client therefore needs to know nothing about handoff to show one, stop
// one or answer one, and a client that attaches later gets it all from the
// replay like any other part of the conversation. A client that rebuilds
// the conversation with a history load gets it too: the calling agent's
// provider cannot replay another agent's work, so the bridge publishes what
// its transcript holds of it into the load (acp_bridge_host.go).

// handoffRelayedUpdates are the session updates of a handed-off agent that
// belong in the calling chat. Its session state (modes, models, commands,
// usage) is not the calling chat's.
var handoffRelayedUpdates = map[string]bool{
	"agent_message_chunk":      true,
	"agent_thought_chunk":      true,
	"agent_message":            true,
	"agent_thought":            true,
	"tool_call":                true,
	"tool_call_update":         true,
	"tool_call_content_chunk":  true,
	"terminal_update":          true,
	"terminal_output_chunk":    true,
	"plan":                     true,
	"plan_update":              true,
	"plan_removed":             true,
	"subagent_update":          true,
	"session_message":          true,
	"session_message_chunk":    true,
	"compaction_update":        true,
	"compaction_summary_chunk": true,
}

// handoffIdleAgentLife is how long a handed-off agent that finished its turn
// is kept for a follow-up before its process is stopped.
var handoffIdleAgentLife = 30 * time.Minute

// handoffRelayedRequest is a request of a handed-off agent's provider that
// waits for a client's answer under an id of the calling bridge.
type handoffRelayedRequest struct {
	childID    json.RawMessage
	childKey   string
	permission bool
	// withdrawn is set when it was taken back, which can be before clients
	// were sent it.
	withdrawn bool
}

func handoffRelaysUpdate(params json.RawMessage) bool {
	var notification struct {
		Update struct {
			Kind string `json:"sessionUpdate"`
		} `json:"update"`
	}
	return json.Unmarshal(params, &notification) == nil && handoffRelayedUpdates[notification.Update.Kind]
}

// handoffRefuseRequest answers a request nobody can be asked about.
func handoffRefuseRequest(child *acpBridge, id json.RawMessage, permission bool) {
	if permission {
		child.hostAnswer(id, "result", map[string]any{"outcome": map[string]string{"outcome": "cancelled"}})
		return
	}
	child.hostAnswer(id, "error", map[string]any{"code": acpRequestCancelledCode, "message": "Request cancelled"})
}

// announce publishes the state of a task's agent as it is now: running,
// waiting for the user, or idle. A running agent is named again each time,
// so a follow-up turn shows under the same subagent. Announcements of one
// task are published in the order they were worked out, and one that says
// nothing new is left out unless repeat is set.
func (s *handoffBridgeState) announce(b *acpBridge, task *handoffTask, repeat bool) {
	s.announceContext(context.Background(), b, task, repeat)
}

func (s *handoffBridgeState) announceContext(ctx context.Context, b *acpBridge, task *handoffTask, repeat bool) {
	task.announcing.Lock()
	defer task.announcing.Unlock()
	s.mu.Lock()
	if task.forgotten {
		s.mu.Unlock()
		return
	}
	reported := map[string]string{"state": "idle", "stopReason": "end_turn"}
	switch {
	case task.status == handoffTaskRunning && len(task.relayed) > 0:
		reported = map[string]string{"state": "requires_action"}
	case task.status == handoffTaskRunning:
		reported = map[string]string{"state": "running"}
	case task.status == handoffTaskCancelled:
		reported["stopReason"] = "cancelled"
	}
	turn := task.turn
	model := task.currentModelLabelLocked()
	agentLabel := strings.TrimSpace(task.agent.Label)
	agentID := strings.TrimSpace(task.agent.ID)
	providerID := strings.TrimSpace(task.agent.ProviderID)
	s.mu.Unlock()
	said := fmt.Sprintf("%d %s %s %s", turn, reported["state"], reported["stopReason"], model)
	if said == task.announced && !repeat {
		return
	}
	task.announced = said
	update := map[string]any{
		"sessionUpdate": "subagent_update",
		"sessionId":     task.shown,
		"state":         reported,
	}
	if reported["state"] == "running" {
		update["title"] = handoffSubagentTitle(task.agent.Label, task.title)
		update["capabilities"] = map[string]any{"cancel": map[string]any{}}
	}
	if task.cwdOverride && task.cwd != "" {
		update["cwd"] = task.cwd
	}
	msshMeta := map[string]any{}
	if agentLabel != "" {
		msshMeta["agent"] = agentLabel
	}
	if agentID != "" {
		msshMeta["agentId"] = agentID
	}
	if providerID != "" {
		msshMeta["providerId"] = providerID
	}
	if model != "" {
		msshMeta["model"] = model
	}
	if task.readOnlyOverride {
		msshMeta["permissionPolicy"] = acpPermissionPolicyReadOnly
	} else if task.requireApprovalOverride {
		msshMeta["permissionPolicy"] = acpPermissionPolicyAsk
	}
	if len(msshMeta) > 0 {
		update["_meta"] = map[string]any{
			"monkeyssh": msshMeta,
		}
	}
	b.addHostChild(task.shown)
	b.hostPublishUpdateContext(ctx, task.session, update)
}

// handoffSubagentTitle formats the title shown for a handed-off agent's
// subagent row, combining the agent label and the task summary so clients
// display what the subagent is doing alongside which agent is running it.
func handoffSubagentTitle(agentLabel string, taskTitle string) string {
	agentLabel = strings.TrimSpace(agentLabel)
	taskTitle = strings.TrimSpace(taskTitle)
	if agentLabel == "" {
		return taskTitle
	}
	if taskTitle == "" || strings.EqualFold(taskTitle, agentLabel) {
		return agentLabel
	}
	if stripped, ok := stripHandoffAgentPrefix(agentLabel, taskTitle); ok {
		if stripped == "" {
			return agentLabel
		}
		taskTitle = stripped
	}
	return agentLabel + " · " + taskTitle
}

// stripHandoffAgentPrefix removes a leading "<agentLabel><sep>" prefix from
// taskTitle when sep is an explicit delimiter, avoiding duplicate labels like
// "Codex · Codex: Review calc.py" without altering ordinary words such as
// "Pi calculation" or "Codex-ACP setup".
func stripHandoffAgentPrefix(agentLabel string, taskTitle string) (string, bool) {
	agentRunes := []rune(agentLabel)
	taskRunes := []rune(taskTitle)
	if len(taskRunes) <= len(agentRunes) ||
		!strings.EqualFold(string(taskRunes[:len(agentRunes)]), agentLabel) {
		return taskTitle, false
	}
	rest := string(taskRunes[len(agentRunes):])
	trimmed := strings.TrimLeft(rest, " \t")
	for _, sep := range []string{":", "·"} {
		if after, ok := strings.CutPrefix(trimmed, sep); ok {
			return strings.TrimSpace(after), true
		}
	}
	for _, sep := range []string{" - ", " — ", " – "} {
		if after, ok := strings.CutPrefix(rest, sep); ok {
			return strings.TrimSpace(after), true
		}
	}
	return taskTitle, false
}

// reannounce repeats the state of session's tasks. A client takes a state
// only from a live update, and one that crossed a history load was read as
// history.
func (s *handoffBridgeState) reannounce(b *acpBridge, session string) {
	s.mu.Lock()
	tasks := s.tasksOfLocked(session)
	s.mu.Unlock()
	for _, task := range tasks {
		s.announce(b, task, true)
	}
}

// handoffLoadFinished runs once the response to a history load of session
// has been published.
func (b *acpBridge) handoffLoadFinished(session string) {
	b.mu.Lock()
	state := b.handoff
	b.mu.Unlock()
	if state != nil {
		go state.reannounce(b, session)
	}
}

// handoffTaskResult matches the answers that name a task: the one that
// started it, and the ones that read it.
var handoffTaskResult = regexp.MustCompile(`(?:Started task|Task) (t[0-9]+)(?: with |: | \()`)

// handoffChildStartedBy returns the session shown for the task that a tool
// call of session reports, when frame is such a tool call.
func (b *acpBridge) handoffChildStartedBy(session string, frame json.RawMessage) string {
	b.mu.Lock()
	state := b.handoff
	b.mu.Unlock()
	if state == nil {
		return ""
	}
	match := handoffTaskResult.FindSubmatch(frame)
	if match == nil {
		return ""
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	if task := state.findLocked(session, string(match[1])); task != nil {
		return task.shown
	}
	return ""
}

// handoffShownSession names the session clients see a task's agent under.
// It exists from the moment the task is handed off, before the agent has
// started and opened a session of its own.
func handoffShownSession(bridgeID string, taskID string) string {
	return fmt.Sprintf("handoff-%s-%s", bridgeID[:min(len(bridgeID), 8)], taskID)
}

// handoffShowAs rewrites a frame of the agent's own session to the session
// clients see it under.
func handoffShowAs(data json.RawMessage, own string, shown string) json.RawMessage {
	if own == "" || !bytes.Contains(data, []byte(own)) {
		return data
	}
	var envelope, params map[string]json.RawMessage
	if json.Unmarshal(data, &envelope) != nil || json.Unmarshal(envelope["params"], &params) != nil {
		return data
	}
	replacement, _ := json.Marshal(shown)
	isOwn := func(raw json.RawMessage) bool {
		var id string
		return json.Unmarshal(raw, &id) == nil && id == own
	}
	if isOwn(params["sessionId"]) {
		params["sessionId"] = replacement
	}
	var update map[string]json.RawMessage
	if bytes.Contains(params["update"], []byte(own)) && json.Unmarshal(params["update"], &update) == nil {
		for _, field := range []string{"senderSessionId", "recipientSessionId"} {
			if isOwn(update[field]) {
				update[field] = replacement
			}
		}
		params["update"], _ = json.Marshal(update)
	}
	envelope["params"], _ = json.Marshal(params)
	rewritten, err := json.Marshal(envelope)
	if err != nil {
		return data
	}
	return rewritten
}

// showPrompt puts what the calling agent wrote to a task's agent at the
// start of that agent's turn, as the message it answers.
func (s *handoffBridgeState) showPrompt(b *acpBridge, task *handoffTask, text string) {
	s.showPromptContext(context.Background(), b, task, text)
}

func (s *handoffBridgeState) showPromptContext(ctx context.Context, b *acpBridge, task *handoffTask, text string) {
	b.hostPublishUpdateContext(ctx, task.shown, map[string]any{
		"sessionUpdate": "user_message_chunk",
		"content":       map[string]string{"type": "text", "text": text},
	})
}

// relay handles one frame a task's provider wrote.
func (s *handoffBridgeState) relay(b *acpBridge, task *handoffTask, frame acpHostRelayFrame) {
	switch {
	case frame.cancelled != "":
		s.withdrawRequests(b, task, frame.cancelled, false)
	case len(frame.envelope.ID) > 0 && len(frame.envelope.Method) > 0:
		s.relayRequest(b, task, frame)
	case frame.envelope.method == "session/update":
		modelChanged := s.observeHandoffSessionUpdate(task, frame.envelope.Params)
		if handoffRelaysUpdate(frame.envelope.Params) {
			s.mu.Lock()
			own, forgotten := task.childSession, task.forgotten
			s.mu.Unlock()
			if !forgotten {
				b.hostPublishLive(handoffShowAs(frame.data, own, task.shown))
			}
		}
		if modelChanged {
			go s.announce(b, task, false)
		}
	}
}

func (s *handoffBridgeState) relayRequest(b *acpBridge, task *handoffTask, frame acpHostRelayFrame) {
	method := frame.envelope.method
	permission := method == acpPermissionRequestMethod
	if permission && frame.approving && acpAllowOnceOption(frame.envelope.Params) != "" {
		return
	}
	s.mu.Lock()
	own, forgotten := task.childSession, task.forgotten
	effectivePolicy := task.effectivePermissionPolicyLocked()
	s.mu.Unlock()
	var fields map[string]json.RawMessage
	if forgotten || (!permission && method != acpElicitationMethod) ||
		json.Unmarshal(handoffShowAs(frame.data, own, task.shown), &fields) != nil {
		handoffRefuseRequest(task.child, frame.envelope.ID, permission)
		return
	}
	if permission && (effectivePolicy == acpPermissionPolicyReadOnly || task.requireApprovalOverride) {
		// Stamp the child permission limit onto the relayed permission request
		// so attached clients enforce it even when the parent is YOLO.
		var params map[string]json.RawMessage
		if json.Unmarshal(fields["params"], &params) == nil {
			var meta map[string]json.RawMessage
			if len(params["_meta"]) > 0 {
				_ = json.Unmarshal(params["_meta"], &meta)
			}
			if meta == nil {
				meta = map[string]json.RawMessage{}
			}
			var mssh map[string]any
			if len(meta["monkeyssh"]) > 0 {
				_ = json.Unmarshal(meta["monkeyssh"], &mssh)
			}
			if mssh == nil {
				mssh = map[string]any{}
			}
			if effectivePolicy == acpPermissionPolicyReadOnly {
				mssh["permissionPolicy"] = acpPermissionPolicyReadOnly
			} else {
				mssh["permissionPolicy"] = acpPermissionPolicyAsk
			}
			meta["monkeyssh"], _ = json.Marshal(mssh)
			params["_meta"], _ = json.Marshal(meta)
			fields["params"], _ = json.Marshal(params)
		}
	}
	if !permission {
		// A question tied to the agent's prompt request names a request no
		// client knows; tie it to the session instead.
		var params map[string]json.RawMessage
		if json.Unmarshal(fields["params"], &params) == nil && acpSessionID(fields["params"]) == "" {
			delete(params, "requestId")
			params["sessionId"], _ = json.Marshal(task.shown)
			fields["params"], _ = json.Marshal(params)
		}
	}
	s.mu.Lock()
	if task.forgotten {
		s.mu.Unlock()
		handoffRefuseRequest(task.child, frame.envelope.ID, permission)
		return
	}
	s.nextRelay++
	rawID, _ := json.Marshal(fmt.Sprintf("%s%d", acpHostRelayIDPrefix, s.nextRelay))
	key := acpRequestKey(rawID)
	request := &handoffRelayedRequest{
		childID:    frame.envelope.ID,
		childKey:   acpRequestKey(frame.envelope.ID),
		permission: permission,
	}
	task.relayed[key] = request
	s.mu.Unlock()
	fields["id"] = rawID
	data, err := json.Marshal(fields)
	b.addHostRoute(key, func(response json.RawMessage) { s.answerRelayed(b, task, key, response) })
	published := err == nil && b.hostPublishLive(data)
	s.mu.Lock()
	withdrawn := request.withdrawn
	if !published {
		delete(task.relayed, key)
	}
	s.mu.Unlock()
	if withdrawn {
		// Its provider has its answer. Clients may have been told that the
		// request is gone before they got it.
		b.withdrawHostRequest(key)
		return
	}
	if !published {
		b.dropHostRoute(key)
		handoffRefuseRequest(task.child, frame.envelope.ID, permission)
		return
	}
	s.announce(b, task, false)
}

// withdrawHostRequest tells clients that a request the bridge published
// under key needs no answer any more.
func (b *acpBridge) withdrawHostRequest(key string) {
	b.dropHostRoute(key)
	b.hostPublish(map[string]any{
		"jsonrpc": "2.0",
		"method":  acpCancelRequestMethod,
		"params":  map[string]any{"requestId": json.RawMessage(key)},
	})
}

// answerRelayed carries a client's answer back to the provider that asked.
func (s *handoffBridgeState) answerRelayed(b *acpBridge, task *handoffTask, key string, response json.RawMessage) {
	s.mu.Lock()
	request, ok := task.relayed[key]
	delete(task.relayed, key)
	s.mu.Unlock()
	if !ok {
		return
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(response, &fields) != nil {
		return
	}
	fields["id"] = request.childID
	if data, err := json.Marshal(fields); err == nil {
		task.child.hostAnswerRaw(data)
	}
	// The caller is the calling chat's client; it does not wait for this.
	go s.announce(b, task, false)
}

// withdrawRequests takes back the task's requests that still wait for a
// client: the one its provider withdrew (childKey), or all of them. With
// answer the provider is told they were cancelled, which a provider that
// withdrew its own request already knows.
func (s *handoffBridgeState) withdrawRequests(b *acpBridge, task *handoffTask, childKey string, answer bool) {
	type withdrawn struct {
		key     string
		request *handoffRelayedRequest
	}
	var requests []withdrawn
	s.mu.Lock()
	for key, request := range task.relayed {
		if childKey == "" || request.childKey == childKey {
			request.withdrawn = true
			requests = append(requests, withdrawn{key, request})
			delete(task.relayed, key)
		}
	}
	s.mu.Unlock()
	for _, entry := range requests {
		if answer {
			handoffRefuseRequest(task.child, entry.request.childID, entry.request.permission)
		}
		b.withdrawHostRequest(entry.key)
	}
	if len(requests) > 0 {
		go s.announce(b, task, false)
	}
}

// handleHandoffChildInput takes a client's frame that is addressed to a
// handed-off agent, which this bridge's provider knows nothing about. The
// one thing a client may ask of such an agent is to stop.
func (b *acpBridge) handleHandoffChildInput(raw json.RawMessage) bool {
	b.mu.Lock()
	state := b.handoff
	b.mu.Unlock()
	// Every client frame passes here, so one scan rules out nearly all.
	if state == nil || !bytes.Contains(raw, []byte(handoffShownSession(b.id, ""))) {
		return false
	}
	state.mu.Lock()
	var candidates []*handoffTask
	for _, task := range state.tasks {
		if bytes.Contains(raw, []byte(task.shown)) {
			candidates = append(candidates, task)
		}
	}
	state.mu.Unlock()
	if len(candidates) == 0 {
		return false
	}
	var message struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if json.Unmarshal(raw, &message) != nil || message.Method == "" {
		return false
	}
	session := acpSessionID(message.Params)
	for _, task := range candidates {
		if task.shown != session {
			continue
		}
		request := len(message.ID) > 0 && string(message.ID) != "null"
		switch {
		case message.Method == "session/cancel" && !request:
			// The user stopped it; the calling agent is told, since it
			// may be waiting for this result.
			state.stopTask(b, task, false)
		case request:
			b.hostPublish(map[string]any{
				"jsonrpc": "2.0",
				"id":      message.ID,
				"error": map[string]any{
					"code":    -32602,
					"message": "This agent works for another agent and only takes its messages.",
				},
			})
		}
		b.noteActivity()
		return true
	}
	return false
}

// syncBusy records whether session still has a task running or a result on
// its way, which holds the session's finished turn like a working subagent.
func (s *handoffBridgeState) syncBusy(b *acpBridge, session string) {
	if session == "" {
		return
	}
	s.busyMu.Lock()
	defer s.busyMu.Unlock()
	s.mu.Lock()
	busy := s.wakers[session] || s.launching[session] > 0
	for _, task := range s.tasksOfLocked(session) {
		if task.status == handoffTaskRunning || (!task.delivered && !task.quiet) {
			busy = true
		}
	}
	s.mu.Unlock()
	b.mu.Lock()
	defer b.mu.Unlock()
	switch {
	case busy:
		if b.handoffBusy == nil {
			b.handoffBusy = map[string]bool{}
		}
		b.handoffBusy[session] = true
	case b.handoffBusy[session]:
		delete(b.handoffBusy, session)
		b.settleHeldTurnsLocked(b.clock())
	}
}

// closeTask stops a task's agent. The task keeps its result.
func (s *handoffBridgeState) closeTask(task *handoffTask) {
	s.mu.Lock()
	closed := task.closed
	task.closed = true
	s.mu.Unlock()
	if !closed {
		task.child.stop()
	}
}

// closeAll stops every agent this bridge started, when the bridge stops.
func (s *handoffBridgeState) closeAll() {
	s.mu.Lock()
	s.closed = true
	tasks := append([]*handoffTask(nil), s.tasks...)
	s.mu.Unlock()
	for _, task := range tasks {
		s.closeTask(task)
	}
}

// reapplyChildAskOverrides ensures any active downgraded handoff child keeps
// hostAutoApproveBySession[task.shown] = false and its restricted policy on
// parent bridge b.
func (s *handoffBridgeState) reapplyChildAskOverrides(b *acpBridge) {
	type childOverride struct {
		shown  string
		policy string
	}
	s.mu.Lock()
	var overrides []childOverride
	for _, task := range s.tasks {
		if task.closed {
			continue
		}
		if task.readOnlyOverride {
			overrides = append(overrides, childOverride{shown: task.shown, policy: acpPermissionPolicyReadOnly})
		} else if task.requireApprovalOverride {
			overrides = append(overrides, childOverride{shown: task.shown, policy: acpPermissionPolicyAsk})
		}
	}
	s.mu.Unlock()
	if len(overrides) == 0 {
		return
	}
	b.mu.Lock()
	if b.hostAutoApproveBySession == nil {
		b.hostAutoApproveBySession = map[string]bool{}
	}
	if b.hostPermissionPolicyBySession == nil {
		b.hostPermissionPolicyBySession = map[string]string{}
	}
	for _, item := range overrides {
		b.hostAutoApproveBySession[item.shown] = false
		b.hostPermissionPolicyBySession[item.shown] = item.policy
	}
	b.mu.Unlock()
}

// syncChildPermissions updates live child handoff tasks to follow the parent
// session's current permission policy. Children with an explicit Read-only or
// Ask override stay capped at that limit. Children whose process or provider
// was granted broader permissions than newPolicy are stopped so they cannot
// keep approving actions or be reused by task_send.
func (s *handoffBridgeState) syncChildPermissions(b *acpBridge, session string, newPolicy string) {
	s.policySyncMu.Lock()
	defer s.policySyncMu.Unlock()
	s.mu.Lock()
	s.policyGen++
	gen := s.policyGen
	s.mu.Unlock()
	s.syncChildPermissionsAtGen(b, session, newPolicy, gen)
}

// syncChildPermissionsAtGen runs under s.policySyncMu and rejects stale
// generations both when computing actions and before applying each child
// bridge update.
func (s *handoffBridgeState) syncChildPermissionsAtGen(b *acpBridge, session string, newPolicy string, gen uint64) {
	newPolicy = normalizeAcpPermissionPolicy(newPolicy)
	if newPolicy == "" {
		newPolicy = acpPermissionPolicyAsk
	}

	// For bridge-wide updates (session == ""), preserve any stricter
	// per-session host policy on b so scoped forks (e.g. an Ask fork) are
	// never upgraded by a bridge-wide YOLO configure.
	var scopedHostPolicies map[string]string
	if session == "" && b != nil {
		b.mu.Lock()
		if len(b.hostPermissionPolicyBySession) > 0 || len(b.hostAutoApproveBySession) > 0 {
			scopedHostPolicies = make(map[string]string, len(b.hostPermissionPolicyBySession)+len(b.hostAutoApproveBySession))
			for sid, policy := range b.hostPermissionPolicyBySession {
				if p := normalizeAcpPermissionPolicy(policy); p != "" {
					scopedHostPolicies[sid] = p
				}
			}
			for sid, auto := range b.hostAutoApproveBySession {
				if _, ok := scopedHostPolicies[sid]; ok {
					continue
				}
				if auto {
					scopedHostPolicies[sid] = acpPermissionPolicyYolo
				} else {
					scopedHostPolicies[sid] = acpPermissionPolicyAsk
				}
			}
		}
		b.mu.Unlock()
	}

	s.mu.Lock()
	if gen > 0 && s.policyGen != gen {
		s.mu.Unlock()
		return
	}
	type childAction struct {
		task                    *handoffTask
		policy                  string
		autoApprove             bool
		readOnlyAutoApproveRead bool
		clearParentOverride     bool
		stop                    bool
		stopText                string
	}
	var actions []childAction
	for _, task := range s.tasks {
		if task.closed || (session != "" && task.session != session) {
			continue
		}
		taskPolicy := newPolicy
		if session == "" {
			if cfg := s.sessionConfigs[task.session]; cfg != nil {
				taskPolicy = stricterAcpPermissionPolicy(taskPolicy, cfg.effectivePermissionPolicy())
			}
			if scopedPolicy := scopedHostPolicies[task.session]; scopedPolicy != "" {
				taskPolicy = stricterAcpPermissionPolicy(taskPolicy, scopedPolicy)
			}
		}
		taskRank := acpPermissionPolicyRank(taskPolicy)
		taskAutoApprove := taskPolicy == acpPermissionPolicyYolo

		if task.readOnlyOverride {
			actions = append(actions, childAction{
				task:                    task,
				policy:                  acpPermissionPolicyReadOnly,
				autoApprove:             false,
				readOnlyAutoApproveRead: taskAutoApprove && !task.requireApprovalOverride,
			})
			continue
		}
		if task.requireApprovalOverride {
			if taskRank < acpPermissionPolicyRank(acpPermissionPolicyAsk) {
				task.permissionPolicy = taskPolicy
				actions = append(actions, childAction{
					task:     task,
					policy:   taskPolicy,
					stop:     true,
					stopText: "The user lowered the permission level, which ends the agents that started with broader permissions.",
				})
			}
			continue
		}
		appliedRank := max(acpPermissionPolicyRank(task.launchedPolicy), acpPermissionPolicyRank(task.maxAppliedPolicy))
		if task.launchedAutoApprove && appliedRank < acpPermissionPolicyRank(acpPermissionPolicyYolo) {
			appliedRank = acpPermissionPolicyRank(acpPermissionPolicyYolo)
		}
		if taskRank < appliedRank {
			cause := "The user lowered the permission level, which ends the agents that started with broader permissions."
			if task.launchedAutoApprove || appliedRank >= acpPermissionPolicyRank(acpPermissionPolicyYolo) {
				cause = "The user turned off automatic approval, which ends the agents that started with it."
			}
			task.permissionPolicy = taskPolicy
			actions = append(actions, childAction{task: task, policy: taskPolicy, stop: true, stopText: cause})
		} else {
			task.permissionPolicy = taskPolicy
			actions = append(actions, childAction{
				task:                    task,
				policy:                  taskPolicy,
				autoApprove:             taskAutoApprove,
				readOnlyAutoApproveRead: false,
				clearParentOverride:     taskPolicy != acpPermissionPolicyReadOnly,
			})
		}
	}
	s.mu.Unlock()

	for _, action := range actions {
		if gen > 0 {
			s.mu.Lock()
			stale := s.policyGen != gen
			s.mu.Unlock()
			if stale {
				return
			}
		}
		task := action.task
		task.child.mu.Lock()
		task.child.hostAutoApprove = !action.stop && action.autoApprove
		task.child.hostAutoApproveBySession = nil
		task.child.hostPermissionPolicy = action.policy
		task.child.hostPermissionPolicyBySession = nil
		task.child.hostReadOnlyAutoApproveReads = !action.stop && action.readOnlyAutoApproveRead
		task.child.hostReadOnlyAutoApproveReadsBySession = nil
		denials, resolvedIDs := task.child.denyProhibitedPendingPermissionsLocked()
		task.child.mu.Unlock()
		task.child.flushHostPermissionDenials(denials, resolvedIDs)
		if action.clearParentOverride {
			b.mu.Lock()
			delete(b.hostAutoApproveBySession, task.shown)
			delete(b.hostPermissionPolicyBySession, task.shown)
			if index, ok := b.childIndex[task.shown]; ok && index < len(b.childAssociations) {
				if meta, ok := parseAcpChildMonkeySSHMeta(b.childAssociations[index].Update.Meta); ok && meta.PermissionPolicy != "" {
					meta.PermissionPolicy = ""
					b.childAssociations[index].Update.Meta = marshalAcpChildMonkeySSHMeta(meta)
				}
			}
			b.mu.Unlock()
		}
		if action.stop {
			s.mu.Lock()
			task.stopCause = action.stopText
			s.mu.Unlock()
			s.stopTask(b, task, false)
			s.closeTask(task)
		}
	}
	s.reapplyChildAskOverrides(b)
}

// downgradeSessionPermissions clears auto-approval on existing child bridges
// for session (or all sessions when session is empty) and stops any child
// whose process was launched with permissive CLI flags so it cannot keep
// approving actions or be reused by task_send.
func (s *handoffBridgeState) downgradeSessionPermissions(b *acpBridge, session string) {
	s.syncChildPermissions(b, session, acpPermissionPolicyAsk)
}

// closeWhenIdle stops a task's agent if the turn that just ended is still
// its last after handoffIdleAgentLife.
func (s *handoffBridgeState) closeWhenIdle(task *handoffTask, turn int) {
	timer := time.NewTimer(handoffIdleAgentLife)
	defer timer.Stop()
	select {
	case <-timer.C:
	case <-s.ctx.Done():
		return
	}
	s.mu.Lock()
	idle := task.turn == turn && task.status != handoffTaskRunning && !task.closed
	if idle {
		// Marked under the lock, so a follow-up cannot start in between.
		task.closed = true
	}
	s.mu.Unlock()
	if idle {
		task.child.stop()
	}
}
