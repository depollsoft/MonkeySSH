package main

import (
	"bytes"
	"encoding/json"
	"time"
)

// acpSubagentQuietLimit is how long a child session the provider reported
// running or requires_action can stay silent before the bridge stops counting
// it as active. ACP has no response that ends a child's work, only the next
// subagent_update, so a provider that drops a child without reporting idle or
// unknown would otherwise hold its parent's completed turn forever. Silence is
// not lost observability in ACP: a child running one long tool call sends
// nothing until the call ends, and a single agent tool call rarely runs past
// ten minutes. Thirty minutes covers that several times over, while a stuck
// hold still ends the same evening. Releasing early only falls back to the
// behavior before subagents were tracked: a turn counts when its prompt
// returns.
const acpSubagentQuietLimit = 30 * time.Minute

// acpSubagentFieldMaxBytes bounds the state and stop reason names an
// association keeps for a child.
const acpSubagentFieldMaxBytes = 64

// acpSubagentActivity is a child session the provider last reported running
// or requires_action. Children in any other state are not kept.
type acpSubagentActivity struct {
	// root is the client session the child works under, through any
	// intermediate children.
	root string
	// lastSeen is the latest provider traffic for or from the child.
	lastSeen time.Time
}

// acpSubagentStatePatch reduces the state of a subagent_update to its
// protocol fields, state and stopReason, so an error message, which is agent
// content, is neither retained nor primed to later clients. It returns nil
// when the update leaves the state as it was, and null when the update clears
// it or reports one the bridge cannot read, which leaves the child's activity
// unconfirmed.
func acpSubagentStatePatch(raw json.RawMessage) json.RawMessage {
	if raw == nil {
		return nil
	}
	var snapshot struct {
		State      json.RawMessage `json:"state"`
		StopReason json.RawMessage `json:"stopReason"`
	}
	var reduced struct {
		State      string `json:"state"`
		StopReason string `json:"stopReason,omitempty"`
	}
	if json.Unmarshal(raw, &snapshot) != nil ||
		json.Unmarshal(snapshot.State, &reduced.State) != nil ||
		reduced.State == "" || len(reduced.State) > acpSubagentFieldMaxBytes {
		return json.RawMessage(`null`)
	}
	var stopReason string
	if json.Unmarshal(snapshot.StopReason, &stopReason) == nil && len(stopReason) <= acpSubagentFieldMaxBytes {
		reduced.StopReason = stopReason
	}
	encoded, err := json.Marshal(reduced)
	if err != nil {
		return json.RawMessage(`null`)
	}
	return encoded
}

// acpSubagentCapabilitiesPatch reduces a subagent_update's capabilities to the
// one capability ACP defines for a child, cancel. Like the state it replaces
// the previous value as a whole; nil leaves it as it was.
func acpSubagentCapabilitiesPatch(raw json.RawMessage) json.RawMessage {
	if raw == nil {
		return nil
	}
	var capabilities struct {
		Cancel json.RawMessage `json:"cancel"`
	}
	if json.Unmarshal(raw, &capabilities) == nil && bytes.HasPrefix(capabilities.Cancel, []byte("{")) {
		return json.RawMessage(`{"cancel":{}}`)
	}
	return json.RawMessage(`{}`)
}

// acpRetainedSubagentField is what an association keeps of a reduced patch:
// nothing for a cleared state or for capabilities that permit nothing, which
// is what a client that never saw the child assumes.
func acpRetainedSubagentField(patch json.RawMessage) json.RawMessage {
	if string(patch) == "null" || string(patch) == "{}" {
		return nil
	}
	return patch
}

// acpSubagentStateName is the state an acpSubagentStatePatch result names,
// empty when it is cleared.
func acpSubagentStateName(patch json.RawMessage) string {
	var snapshot struct {
		State string `json:"state"`
	}
	_ = json.Unmarshal(patch, &snapshot)
	return snapshot.State
}

func acpSubagentStateActive(state string) bool {
	return state == "running" || state == "requires_action"
}

// observeSubagentLocked applies the state a live, retained subagent_update
// for child reports. An update without a state keeps the previous one. Only
// running and requires_action are active: idle, unknown, a cleared state and
// any state the bridge does not know leave nothing to wait for.
func (b *acpBridge) observeSubagentLocked(child *acpChildAssociation, now time.Time) {
	id := child.Update.Child
	if child.Update.State == nil {
		b.touchSubagentLocked(id, now)
		return
	}
	if !acpSubagentStateActive(acpSubagentStateName(child.Update.State)) {
		if _, active := b.subagents[id]; active {
			delete(b.subagents, id)
			b.settleHeldTurnsLocked(now)
		}
		return
	}
	root := child.Parent
	if index, ok := b.childIndex[id]; ok && b.childAssociations[index].root != "" {
		root = b.childAssociations[index].root
	}
	if b.subagents == nil {
		b.subagents = map[string]acpSubagentActivity{}
	}
	b.subagents[id] = acpSubagentActivity{root: root, lastSeen: now}
}

// touchSubagentLocked records traffic for or from the child sessionID.
func (b *acpBridge) touchSubagentLocked(sessionID string, now time.Time) {
	if activity, ok := b.subagents[sessionID]; ok {
		activity.lastSeen = now
		b.subagents[sessionID] = activity
	}
}

func (b *acpBridge) subagentActiveLocked(activity acpSubagentActivity, now time.Time) bool {
	return now.Sub(activity.lastSeen) < acpSubagentQuietLimit
}

// subagentsBusyLocked reports whether a child under the client session root
// still works.
func (b *acpBridge) subagentsBusyLocked(root string, now time.Time) bool {
	if root == "" {
		return false
	}
	if b.handoffBusy[root] {
		return true
	}
	for _, activity := range b.subagents {
		if activity.root == root && b.subagentActiveLocked(activity, now) {
			return true
		}
	}
	return false
}

// activeSubagentCountLocked counts the children that still work, across every
// session on the bridge.
func (b *acpBridge) activeSubagentCountLocked(now time.Time) int {
	count := 0
	for _, activity := range b.subagents {
		if b.subagentActiveLocked(activity, now) {
			count++
		}
	}
	// A handed-off task that ended still has its result to hand over.
	return max(count, min(len(b.handoffBusy), 1))
}

// settleHeldTurnsLocked counts each turn held for subagents whose session no
// longer has one that works.
func (b *acpBridge) settleHeldTurnsLocked(now time.Time) {
	b.push.settleHeldTurnsLocked(func(sessionID string) bool {
		return b.subagentsBusyLocked(sessionID, now)
	})
}

// forgetSubagentsLocked drops every child state when the provider exits: no
// child of a stopped provider still works or can be stopped, so a client that
// attaches later sees none, and each held turn counts.
func (b *acpBridge) forgetSubagentsLocked() {
	b.subagents = nil
	for index := range b.childAssociations {
		b.childAssociations[index].Update.Capabilities = nil
		b.childAssociations[index].Update.State = nil
	}
	b.push.settleHeldTurnsLocked(nil)
}

// acpSubagentUnknownState is the state an attach snapshot reports for a child
// the bridge stopped counting as active.
var acpSubagentUnknownState = json.RawMessage(`{"state":"unknown"}`)

// primedChildLocked returns child as an attach snapshot reports it. A child
// whose last live state is running or requires_action but that the bridge no
// longer counts as active (silent past acpSubagentQuietLimit) is reported as
// unknown, so a reconnecting client does not show it working again. Its
// routing fields and capabilities are kept.
func (b *acpBridge) primedChildLocked(child acpChildAssociation, now time.Time) acpChildAssociation {
	if !acpSubagentStateActive(acpSubagentStateName(child.Update.State)) {
		return child
	}
	if activity, ok := b.subagents[child.Update.Child]; ok && b.subagentActiveLocked(activity, now) {
		return child
	}
	child.Update.State = acpSubagentUnknownState
	return child
}

// childLiveStateRetainedLocked reports whether a child keeps a live state or
// capabilities that an attaching client should get.
func (b *acpBridge) childLiveStateRetainedLocked() bool {
	for _, child := range b.childAssociations {
		if child.Update.State != nil || child.Update.Capabilities != nil {
			return true
		}
	}
	return false
}
