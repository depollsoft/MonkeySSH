package main

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"encoding/json"
	"maps"
	"slices"
	"strings"
	"unicode/utf8"
)

// A view gets the end of a conversation as it attaches. Everything before that
// it asks for as it scrolls: a list of the prompts, to reach any of them, and
// pages of the conversation on either side of what it shows.
//
// Positions are transcript serials. What a load replaces or a rewind removes
// ends an epoch, and a page asked for by a position of an earlier one is
// refused, so that a view never puts parts of two conversations together. An
// index then says up to where the view's positions still hold: a rewind leaves
// what comes before it as it was.

const (
	acpHistoryPagesCapability = "history_pages"
	// acpHistoryRewindsCapability says that a view can ask for the end of the
	// conversation as a rewind left it.
	acpHistoryRewindsCapability = "history_rewinds"
	// acpHistoryTailBytes is how much of a conversation comes with the attach,
	// more to reach the start of a turn or of a running tool call.
	acpHistoryTailBytes = 1024 * 1024
	// acpHistoryTailMinBytes is the least of it that a view can ask for.
	acpHistoryTailMinBytes = 64 * 1024
	// acpHistoryPageBytes and acpHistoryPageEntries bound a page. It is sent
	// compressed, to a fifth or less of this.
	acpHistoryPageBytes   = 768 * 1024
	acpHistoryPageEntries = 400
	// acpHistoryPageMaxBytes keeps a page that is a single huge message within
	// one wire frame. The pictures in it hardly compress.
	acpHistoryPageMaxBytes = acpMaxFrameBytes / 2
	acpHistoryPromptRunes  = 160
	// acpHistoryIndexRunes bounds the text of an index. It lists every prompt,
	// and says less of each when there are very many, but enough for the app to
	// tell the messages that MonkeyMux wrote.
	acpHistoryIndexRunes     = 5000 * acpHistoryPromptRunes
	acpHistoryPromptMinRunes = 64
	// acpHistoryIndexPrompts bounds how many it lists, the newest, so that it
	// fits in one wire frame. The ones before are reached by scrolling.
	acpHistoryIndexPrompts = 40000
	acpHistoryAnchorsMax   = 64
)

type acpHistoryRequest struct {
	Ref       uint64 `json:"ref"`
	SessionID string `json:"sessionId"`
	// Op is "index" or "page".
	Op    string `json:"op"`
	Epoch uint64 `json:"epoch"`
	// Anchors name, for an index, entries the view has, oldest first.
	Anchors []acpHistoryAnchor `json:"anchors"`
	// Since asks, for an index, how much of what the view has from that epoch
	// is still the conversation.
	Since *uint64 `json:"since"`
	// Before asks for the page that ends there.
	Before *uint64 `json:"before"`
	// From asks for the page that starts there, and goes no further than Until.
	From  uint64  `json:"from"`
	Until *uint64 `json:"until"`
	// Rewound asks for the page that ends where the last rewind to that cursor
	// took place, without what came since, which the view was sent.
	Rewound string `json:"rewound"`
}

// acpHistoryAnchor names a message or tool call by its ID, or a prompt by its
// text if no other has the same.
type acpHistoryAnchor struct {
	Entity string `json:"entity"`
	ID     string `json:"id"`
	Prompt string `json:"prompt"`
}

type acpHistoryPrompt struct {
	Start uint64 `json:"start"`
	Text  string `json:"text"`
}

type acpHistoryReply struct {
	Epoch uint64 `json:"epoch"`
	// Stale refuses a page of an earlier epoch.
	Stale bool `json:"stale,omitempty"`
	// Anchor is which of the anchors was found, and AnchorStart where.
	Anchor      *int   `json:"anchor,omitempty"`
	AnchorStart uint64 `json:"anchorStart,omitempty"`
	// Complete reports that the conversation starts with what is kept here, and
	// not with something that the agent alone has.
	Complete bool               `json:"complete,omitempty"`
	Prompts  []acpHistoryPrompt `json:"prompts,omitempty"`
	// Kept answers Since: what the view has of before that position stays.
	Kept *uint64 `json:"kept,omitempty"`
	// From and To are the ends of a page, and First that nothing is before it.
	From  uint64 `json:"from,omitempty"`
	To    uint64 `json:"to,omitempty"`
	First bool   `json:"first,omitempty"`
	// Frames are the page's notifications as the agent sent them, and then the
	// cursors that name its messages.
	Frames []json.RawMessage `json:"frames,omitempty"`
	// Parents has, for each subagent heard from in Frames and those above it,
	// the session that started it, which can be on another page.
	Parents map[string]string `json:"parents,omitempty"`
	// Children are all subagents of the conversation, wherever they started. It
	// comes with what a rewind left, so that a view knows which it removed.
	Children []string `json:"children,omitempty"`
}

// acpTranscriptEpoch is what began an epoch: a load that replaced the
// conversation of a session, or a rewind that removed the end of it.
type acpTranscriptEpoch struct {
	sessionID string
	// kept is where what is gone begins.
	kept uint64
	// cursorID is what a rewind went back to, and end where it took place.
	// What came later has positions from there on. A rewind to a place that is
	// not kept here has no cursorID: what it left is not known, as after a load.
	cursorID string
	end      uint64
	// sequence is that of the output that came with it.
	sequence uint64
}

// acpTranscriptEpochsMax bounds the epochs a bridge can compare. A view that
// has something from before them starts over.
const acpTranscriptEpochsMax = 256

func (b *acpBridge) beginEpochLocked(epoch acpTranscriptEpoch) {
	b.transcript.epoch++
	epoch.sequence = b.nextSequence
	if len(b.transcript.epochs) >= acpTranscriptEpochsMax {
		b.transcript.epochs = slices.Delete(b.transcript.epochs, 0, 1)
	}
	b.transcript.epochs = append(b.transcript.epochs, epoch)
}

// keptSinceLocked returns up to where positions in the conversation of
// sessionID hold that a view was told in the epoch since, if that is known.
func (b *acpBridge) keptSinceLocked(sessionID string, since uint64) (uint64, bool) {
	known := len(b.transcript.epochs)
	if since > b.transcript.epoch || b.transcript.epoch-since > uint64(known) {
		return 0, false
	}
	kept := b.transcript.serial
	for _, epoch := range b.transcript.epochs[known-int(b.transcript.epoch-since):] {
		if b.sameSessionTreeLocked(epoch.sessionID, sessionID) {
			kept = min(kept, epoch.kept)
		}
	}
	return kept, true
}

// rewoundAtLocked returns where the last rewind of sessionID to cursorID took
// place, unless the conversation was replaced since.
func (b *acpBridge) rewoundAtLocked(sessionID, cursorID string) (uint64, bool) {
	for _, epoch := range slices.Backward(b.transcript.epochs) {
		if epoch.cursorID == "" && b.sameSessionTreeLocked(epoch.sessionID, sessionID) {
			break
		}
		if epoch.sessionID == sessionID && epoch.cursorID == cursorID {
			return epoch.end, true
		}
	}
	return 0, false
}

// replacedAtLocked returns the sequence of the last output that replaced or
// rewound the current conversation, or 0 if none did. Once older epochs may be
// gone, it is at least that of the oldest one here.
func (b *acpBridge) replacedAtLocked() uint64 {
	for _, epoch := range slices.Backward(b.transcript.epochs) {
		if b.sameSessionTreeLocked(epoch.sessionID, b.sessionID) {
			return epoch.sequence
		}
	}
	if len(b.transcript.epochs) >= acpTranscriptEpochsMax {
		return b.transcript.epochs[0].sequence
	}
	return 0
}

// acpHistoryUnits says where the message, tool call or other unit begins that
// each entry belongs to, and lists the units of each session.
type acpHistoryUnits struct {
	starts map[*acpTranscriptEntry]uint64
	units  map[string]map[acpTranscriptUnitKey]acpTranscriptUnit
}

func (u acpHistoryUnits) start(entry *acpTranscriptEntry) uint64 {
	if start, ok := u.starts[entry]; ok {
		return start
	}
	return entry.serial
}

// cursor returns where the message or tool call begins that cursor names.
func (u acpHistoryUnits) cursor(cursor acpTranscriptCursor) (uint64, bool) {
	unit, ok := u.units[cursor.sessionID][acpTranscriptUnitKey{cursor.entity, cursor.entityID}]
	if cursor.after {
		return unit.last, ok
	}
	return unit.first, ok
}

// acpEntryPrompt is what a transcript entry says of a prompt.
type acpEntryPrompt struct {
	text     string
	subagent bool
}

// promptText returns the start of what the user said in a user message entry.
// A message an agent addressed to its subagent is reported as such.
func (e *acpTranscriptEntry) promptText() acpEntryPrompt {
	if e.kind != "user_message" && e.kind != "user_message_chunk" {
		return acpEntryPrompt{}
	}
	if e.said != nil {
		return *e.said
	}
	type block struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	var notification struct {
		Params struct {
			Update struct {
				Content json.RawMessage `json:"content"`
				Meta    map[string]any  `json:"_meta"`
			} `json:"update"`
		} `json:"params"`
	}
	said := acpEntryPrompt{}
	if json.Unmarshal(e.encoded(), &notification) == nil {
		update := notification.Params.Update
		var blocks []block
		if json.Unmarshal(update.Content, &blocks) != nil {
			var one block
			if json.Unmarshal(update.Content, &one) == nil {
				blocks = []block{one}
			}
		}
		for _, block := range blocks {
			if block.Type == "text" && block.Text != "" {
				said.text = acpHistoryPromptText(block.Text)
				break
			}
		}
		said.subagent = acpMetaIsSubagent(update.Meta)
	}
	if e.chunk == nil {
		// A message still arriving in pieces says more later.
		e.said = &said
	}
	return said
}

// acpHistoryPromptText is how a prompt is listed and matched: its first runes,
// with each run of white space as one space.
func acpHistoryPromptText(text string) string {
	// Fields walks all of what it is given, and a prompt can hold a whole file.
	if limit := 16 * acpHistoryPromptRunes; len(text) > limit {
		text = strings.ToValidUTF8(text[:limit], "")
	}
	text = strings.Join(strings.Fields(text), " ")
	if utf8.RuneCountInString(text) <= acpHistoryPromptRunes {
		return text
	}
	return string([]rune(text)[:acpHistoryPromptRunes])
}

func (b *acpBridge) hasSpilledLocked(root string) bool {
	return slices.ContainsFunc(b.transcript.entries, func(entry *acpTranscriptEntry) bool {
		return entry.spilled.file != nil && b.sessionInTreeLocked(entry.sessionID, root)
	})
}

// recentFromLocked returns the sequence that the last acpHistoryTailBytes of
// output start with, or 0 if the bridge has no more than that.
//
// A view that has missed more gets its place back sooner from the end of the
// conversation, and has the rest sent as the user goes there. That needs a
// transcript with nothing missing. This is 0 too while a request waits that a
// device may have acted on: attached as a new one, it would get it again.
func (b *acpBridge) recentFromLocked() uint64 {
	_, whole := b.transcript.whole[b.sessionID]
	_, open := b.openSessions[b.sessionID]
	if b.replayBytes <= acpHistoryTailBytes || !whole || !open || b.loadInTreeLocked(b.sessionID) {
		return 0
	}
	for key := range b.directed {
		if _, pending := b.pendingRequests[key]; pending {
			return 0
		}
	}
	recent := 0
	for index := len(b.replay) - 1; index >= 0; index-- {
		if recent += b.replay[index].bytes; recent > acpHistoryTailBytes {
			return b.replay[index].message.Sequence + 1
		}
	}
	return 0
}

// tailStartsLocked returns where the part of each root session's conversation
// starts that a view which pages gets as it attaches. A session that is sent
// whole, or that a load is replaying, is not named.
//
// The newest message or tool call can be so large that it began before that, in
// what is in a file by now. The view gets its end all the same, and its first
// entry is returned as well.
func (b *acpBridge) tailStartsLocked(
	units acpHistoryUnits,
	rootOf func(string) string,
	tailBytes int,
) (map[string]uint64, map[string]*acpTranscriptEntry) {
	type tail struct {
		bytes int
		// starts is where the earliest unit begins that has a part in the
		// tail, and at where the tail does.
		starts uint64
		at     uint64
		// newest is an entry of the unit that was last heard of.
		newest *acpTranscriptEntry
		done   bool
	}
	tails := map[string]*tail{}
	tailOf := func(root string) *tail {
		if tails[root] == nil {
			tails[root] = &tail{starts: b.transcript.serial, at: b.transcript.serial}
		}
		return tails[root]
	}
	// What a subagent at work goes on with began where it was announced.
	for child := range b.subagents {
		if index, ok := b.childIndex[child]; ok {
			tail := tailOf(rootOf(child))
			tail.starts = min(tail.starts, b.childAssociations[index].announcedAt)
		}
	}
	for index := len(b.transcript.entries) - 1; index >= 0; index-- {
		entry := b.transcript.entries[index]
		if acpSessionStateKind(entry.kind) || b.stagedLoadLocked(entry) != nil {
			continue
		}
		tail := tailOf(rootOf(entry.sessionID))
		if tail.done {
			continue
		}
		start := units.start(entry)
		if tail.newest == nil && acpConversationKind(entry.kind) {
			tail.newest = entry
		}
		if entry.spilled.file != nil {
			tail.done = true
			continue
		}
		tail.bytes += entry.bytes
		tail.starts = min(tail.starts, start)
		tail.at = entry.serial
		if tail.starts < entry.serial || tail.bytes < tailBytes {
			continue
		}
		opensTurn := entry.kind == "user_message" || entry.kind == "user_message_chunk"
		tail.done = tail.bytes >= 2*tailBytes ||
			(opensTurn && !b.childSessionLocked(entry.sessionID))
	}
	starts := map[string]uint64{}
	cut := map[string]*acpTranscriptEntry{}
	for root, tail := range tails {
		if !tail.done || b.loadInTreeLocked(root) {
			continue
		}
		for _, entry := range b.transcript.entries {
			start := units.start(entry)
			if start >= tail.at || acpSessionStateKind(entry.kind) ||
				b.stagedLoadLocked(entry) != nil || rootOf(entry.sessionID) != root {
				continue
			}
			// Otherwise nothing is left out: the conversation starts there.
			starts[root] = tail.at
			if tail.newest == nil || units.start(tail.newest) >= tail.at {
				break
			}
			if start == units.start(tail.newest) {
				cut[root] = entry
				break
			}
		}
	}
	return starts, cut
}

// sessionRootsLocked returns a lookup of the root session above each session.
func (b *acpBridge) sessionRootsLocked() func(sessionID string) string {
	roots := map[string]string{}
	return func(sessionID string) string {
		if root, known := roots[sessionID]; known {
			return root
		}
		root := sessionID
		for range len(b.childAssociations) + len(b.rewoundChildren) {
			parent := b.childParentLocked(root)
			if parent == "" {
				break
			}
			root = parent
		}
		roots[sessionID] = root
		return root
	}
}

// acpTranscriptTake is what a view gets of a transcript entry as it attaches.
type acpTranscriptTake int

const (
	acpTakeNothing acpTranscriptTake = iota
	acpTakeEntry
	// acpTakeNote has a note stand in for the content of the entry.
	acpTakeNote
)

// acpTranscriptView says what a view gets of the transcript as it attaches.
type acpTranscriptView struct {
	takes func(*acpTranscriptEntry) acpTranscriptTake
	has   func(acpTranscriptCursor) bool
}

// pagedTailLocked returns what a view that pages gets as it attaches, and the
// root sessions whose conversation starts before that. The cursors before that
// come with the pages of the messages that they name. The view can ask for
// fewer than acpHistoryTailBytes.
func (b *acpBridge) pagedTailLocked(tailBytes int) (acpTranscriptView, []string) {
	if tailBytes <= 0 {
		tailBytes = acpHistoryTailBytes
	}
	tailBytes = min(max(tailBytes, acpHistoryTailMinBytes), acpHistoryTailBytes)
	units := b.placeConversationsLocked(func(string) bool { return true })
	rootOf := b.sessionRootsLocked()
	starts, cut := b.tailStartsLocked(units, rootOf, tailBytes)
	if len(starts) == 0 {
		return acpWholeTail, nil
	}
	type latest struct{ kind, sessionID string }
	newest := map[latest]*acpTranscriptEntry{}
	for _, entry := range b.transcript.entries {
		if !acpConversationKind(entry.kind) && b.stagedLoadLocked(entry) == nil {
			newest[latest{entry.kind, entry.sessionID}] = entry
		}
	}
	earlier := make([]string, 0, len(starts))
	for root := range starts {
		earlier = append(earlier, root)
	}
	slices.Sort(earlier)
	takes := func(entry *acpTranscriptEntry) acpTranscriptTake {
		// The current plan and session state hold however old they are.
		if newest[latest{entry.kind, entry.sessionID}] == entry {
			return acpTakeEntry
		}
		root, start := rootOf(entry.sessionID), units.start(entry)
		switch first := cut[root]; {
		case first == entry:
			return acpTakeNote
		case start >= starts[root], first != nil && start == units.start(first):
			return acpTakeEntry
		}
		return acpTakeNothing
	}
	has := func(cursor acpTranscriptCursor) bool {
		start, cuts := starts[cursor.sessionID]
		at, placed := units.cursor(cursor)
		if first := cut[cursor.sessionID]; first != nil && at == units.start(first) {
			return true
		}
		return !cuts || !placed || at >= start
	}
	return acpTranscriptView{takes, has}, earlier
}

var acpWholeTail = acpTranscriptView{
	takes: func(*acpTranscriptEntry) acpTranscriptTake { return acpTakeEntry },
	has:   func(acpTranscriptCursor) bool { return true },
}

// historyOp answers a view's request for the list of prompts or for a page.
func (b *acpBridge) historyOp(client *acpBridgeClient, data json.RawMessage) {
	var request acpHistoryRequest
	if json.Unmarshal(data, &request) != nil || !validAcpSessionID(request.SessionID) {
		return
	}
	reply := acpHistoryReply{}
	switch request.Op {
	case "index":
		b.mu.Lock()
		reply = b.historyIndexLocked(request)
		b.mu.Unlock()
	case "page":
		reply = b.historyPage(request)
	default:
		return
	}
	body, err := gzipAcpHistory(reply)
	if err != nil {
		return
	}
	answer, err := json.Marshal(struct {
		Ref  uint64 `json:"ref"`
		Body []byte `json:"body"`
	}{request.Ref, body})
	if err != nil {
		return
	}
	b.enqueue(client, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "history",
		BridgeID: b.id,
		Data:     answer,
	})
}

func gzipAcpHistory(reply acpHistoryReply) ([]byte, error) {
	var packed bytes.Buffer
	writer := gzip.NewWriter(&packed)
	encoder := json.NewEncoder(writer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(reply); err != nil {
		return nil, err
	}
	if err := writer.Close(); err != nil {
		return nil, err
	}
	return packed.Bytes(), nil
}

// historyPromptsLocked lists the prompts of a root session, oldest first.
func (b *acpBridge) historyPromptsLocked(sessionID string, units acpHistoryUnits) []acpHistoryPrompt {
	var prompts []acpHistoryPrompt
	// Whether the entry before was a user message without an ID, which the
	// next such one goes on with.
	open := false
	for _, entry := range b.transcript.entries {
		if entry.sessionID != sessionID || !acpConversationKind(entry.kind) ||
			b.stagedLoadLocked(entry) != nil {
			continue
		}
		if entry.kind != "user_message" && entry.kind != "user_message_chunk" {
			open = false
			continue
		}
		said := entry.promptText()
		if said.subagent {
			open = false
			continue
		}
		start := units.start(entry)
		named := acpTranscriptUnitOf(entry).id != ""
		last := len(prompts) - 1
		if last >= 0 && ((open && !named) || prompts[last].Start == start) {
			if prompts[last].Text == "" {
				prompts[last].Text = said.text
			}
			continue
		}
		open = !named
		prompts = append(prompts, acpHistoryPrompt{Start: start, Text: said.text})
	}
	return prompts
}

// viewMayLackLocked reports whether a view that has the unit of sessionID which
// begins at start can lack something said after that. It does if it got only the
// end of the unit as it attached, see tailStartsLocked, and pages that end where
// the unit begins would leave that out.
func (b *acpBridge) viewMayLackLocked(sessionID string, start uint64, units acpHistoryUnits) bool {
	others := false
	for _, entry := range b.transcript.entries {
		if entry.serial < start || !acpConversationKind(entry.kind) || b.stagedLoadLocked(entry) != nil {
			continue
		}
		if entry.sessionID == sessionID && units.start(entry) == start {
			if entry.spilled.file == nil {
				return others
			}
		} else if !others {
			others = b.sessionInTreeLocked(entry.sessionID, sessionID)
		}
	}
	return false
}

func (b *acpBridge) historyIndexLocked(request acpHistoryRequest) acpHistoryReply {
	units := b.placeConversationsLocked(func(sessionID string) bool {
		return sessionID == request.SessionID
	})
	prompts := b.historyPromptsLocked(request.SessionID, units)
	_, whole := b.transcript.whole[request.SessionID]
	reply := acpHistoryReply{Epoch: b.transcript.epoch, Complete: whole}
	if request.Since != nil {
		if kept, known := b.keptSinceLocked(request.SessionID, *request.Since); known {
			reply.Kept = &kept
		}
	}
	for index, anchor := range request.Anchors[:min(len(request.Anchors), acpHistoryAnchorsMax)] {
		start, found := uint64(0), false
		if anchor.ID != "" {
			unit, known := units.units[request.SessionID][acpTranscriptUnitKey{anchor.Entity, anchor.ID}]
			// One that goes on in another place is not in one place.
			start, found = unit.first, known && unit.first == unit.last && !unit.recurs &&
				!b.viewMayLackLocked(request.SessionID, unit.first, units)
		} else if text := acpHistoryPromptText(anchor.Prompt); text != "" {
			for _, prompt := range prompts {
				if prompt.Text != text {
					continue
				}
				if found {
					found = false
					break
				}
				start, found = prompt.Start, true
			}
		}
		if found {
			reply.Anchor, reply.AnchorStart = &index, start
			break
		}
	}
	reply.Prompts = acpHistoryListedPrompts(prompts)
	return reply
}

// acpHistoryListedPrompts returns what an index has room for of prompts.
func acpHistoryListedPrompts(prompts []acpHistoryPrompt) []acpHistoryPrompt {
	prompts = prompts[max(0, len(prompts)-acpHistoryIndexPrompts):]
	if count := len(prompts); count*acpHistoryPromptRunes > acpHistoryIndexRunes {
		limit := max(acpHistoryIndexRunes/count, acpHistoryPromptMinRunes)
		for index := range prompts {
			if text := []rune(prompts[index].Text); len(text) > limit {
				prompts[index].Text = string(text[:limit])
			}
		}
	}
	return prompts
}

// acpHistorySpan is the size of one unit and of what belongs to it.
type acpHistorySpan struct {
	start   uint64
	bytes   int
	entries int
	prompt  bool
}

func (b *acpBridge) historyPage(request acpHistoryRequest) acpHistoryReply {
	b.mu.Lock()
	// What came from there on is left out.
	end := b.transcript.serial
	fresh := request.Epoch == b.transcript.epoch
	if request.Rewound != "" {
		end, fresh = b.rewoundAtLocked(request.SessionID, request.Rewound)
		request.Before = &end
	}
	if !fresh {
		defer b.mu.Unlock()
		return acpHistoryReply{Epoch: b.transcript.epoch, Stale: true}
	}
	inTree := map[string]bool{}
	belongs := func(sessionID string) bool {
		known, ok := inTree[sessionID]
		if !ok {
			known = b.sessionInTreeLocked(sessionID, request.SessionID)
			inTree[sessionID] = known
		}
		return known
	}
	units := b.placeConversationsLocked(belongs)
	prompts := map[uint64]bool{}
	for _, prompt := range b.historyPromptsLocked(request.SessionID, units) {
		prompts[prompt.Start] = true
	}
	included := func(entry *acpTranscriptEntry) bool {
		if entry.serial >= end {
			return false
		}
		_, placed := units.starts[entry]
		return placed || (entry.kind == "plan" && entry.sessionID != request.SessionID &&
			belongs(entry.sessionID) && b.stagedLoadLocked(entry) == nil)
	}
	var spans []acpHistorySpan
	at := map[uint64]int{}
	for _, entry := range b.transcript.entries {
		if !included(entry) {
			continue
		}
		start := units.start(entry)
		index, known := at[start]
		if !known {
			index = len(spans)
			at[start] = index
			spans = append(spans, acpHistorySpan{start: start, prompt: prompts[start]})
		}
		spans[index].bytes += entry.bytes + entry.spilled.length
		spans[index].entries++
	}
	slices.SortFunc(spans, func(x, y acpHistorySpan) int {
		if x.start < y.start {
			return -1
		}
		return 1
	})
	first, last := acpHistoryPageSpans(spans, request)
	_, whole := b.transcript.whole[request.SessionID]
	reply := acpHistoryReply{Epoch: b.transcript.epoch, First: first == 0, Complete: whole}
	if request.Rewound != "" {
		for _, child := range b.childAssociations {
			if belongs(child.Update.Child) {
				reply.Children = append(reply.Children, child.Update.Child)
			}
		}
	}
	if first == last {
		reply.From, reply.To = request.From, request.From
		if request.Before != nil {
			reply.From, reply.To = *request.Before, *request.Before
		}
		b.mu.Unlock()
		return reply
	}
	reply.From = spans[first].start
	reply.To = b.transcript.serial
	if last < len(spans) {
		reply.To = spans[last].start
	}
	if request.Before != nil {
		reply.To = *request.Before
	}

	// The data of entries in a file is read without the lock.
	type frame struct {
		kind    string
		data    json.RawMessage
		spilled acpSpilledData
	}
	var frames []frame
	heard := func(sessionID string) {
		for sessionID != request.SessionID && reply.Parents[sessionID] == "" {
			parent := b.childParentLocked(sessionID)
			if parent == "" {
				return
			}
			if reply.Parents == nil {
				reply.Parents = map[string]string{}
			}
			reply.Parents[sessionID] = parent
			sessionID = parent
		}
	}
	children := b.historyChildrenLocked(belongs, reply, request.Before == nil && last == len(spans))
	announce := func(until uint64) {
		for len(children) > 0 && children[0].announcedAt <= until {
			heard(children[0].Update.Child)
			frames = append(frames, frame{kind: "subagent_update", data: acpChildAnnouncement(children[0])})
			children = children[1:]
		}
	}
	for _, entry := range b.transcript.entries {
		if !included(entry) {
			continue
		}
		if start := units.start(entry); start < reply.From || start >= reply.To {
			continue
		}
		announce(entry.serial)
		heard(entry.sessionID)
		if file := entry.spilled.file; file != nil {
			file.refs++
			frames = append(frames, frame{kind: entry.kind, spilled: entry.spilled})
			continue
		}
		frames = append(frames, frame{kind: entry.kind, data: entry.encoded()})
	}
	announce(b.transcript.serial)
	for _, cursor := range b.transcript.cursors {
		at, placed := units.cursor(cursor)
		if !placed || cursor.stale || cursor.sessionID != request.SessionID ||
			at < reply.From || at >= reply.To {
			continue
		}
		if data, ok := acpTranscriptCursorFrame(cursor); ok {
			frames = append(frames, frame{kind: "cursor_update", data: data})
		}
	}
	b.mu.Unlock()

	// Where not all of it fits, the newest counts: a later update of a tool
	// call replaces what the ones before it said.
	left := acpHistoryPageMaxBytes
	fits := make([]bool, len(frames))
	for index := len(frames) - 1; index >= 0; index-- {
		if size := len(frames[index].data) + frames[index].spilled.length; size <= left {
			fits[index], left = true, left-size
		}
	}
	reply.Frames = make([]json.RawMessage, 0, len(frames))
	noted := map[string]bool{}
	standIns := 0
	for index, frame := range frames {
		if frame.spilled.file != nil {
			frame.data, _ = frame.spilled.read()
		}
		if !fits[index] {
			// One note is enough for a message that comes in pieces.
			if strings.HasSuffix(frame.kind, "_chunk") && noted[frame.kind] {
				continue
			}
			noted[frame.kind] = true
			frame.data = acpHistoryStandIn(frame.data)
			// The first has what a tool call is, and later updates replace the
			// rest.
			if standIns += len(frame.data); standIns > acpHistoryStandInsMaxBytes {
				continue
			}
		}
		if frame.data != nil {
			reply.Frames = append(reply.Frames, frame.data)
		}
	}
	b.mu.Lock()
	for _, frame := range frames {
		b.releaseSpillLocked(frame.spilled.file)
	}
	b.mu.Unlock()
	return reply
}

const (
	acpHistoryLeftOutNote = "[Part of this is too large to show here.]"
	// acpHistoryStandInMaxBytes bounds what is left of an update without its
	// content, and acpHistoryStandInFieldMaxBytes each field that stays.
	acpHistoryStandInMaxBytes = 16 * 1024
	// acpHistoryStandInsMaxBytes bounds all of them in a page.
	acpHistoryStandInsMaxBytes     = 1024 * 1024
	acpHistoryStandInFieldMaxBytes = 4 * 1024
)

// acpHistoryStandIn returns the update in data with a note in place of its
// content, for a page it does not fit in, or nil if it is large without that.
func acpHistoryStandIn(data json.RawMessage) json.RawMessage {
	var notification, params, update map[string]json.RawMessage
	if json.Unmarshal(data, &notification) != nil ||
		json.Unmarshal(notification["params"], &params) != nil ||
		json.Unmarshal(params["update"], &update) != nil {
		return nil
	}
	var kind string
	if json.Unmarshal(update["sessionUpdate"], &kind) != nil {
		return nil
	}
	encode := func(value any) json.RawMessage {
		encoded, err := json.Marshal(value)
		if err != nil {
			return nil
		}
		return encoded
	}
	text := map[string]any{"type": "text", "text": "\n\n" + acpHistoryLeftOutNote + "\n\n"}
	output := base64.StdEncoding.EncodeToString([]byte("\r\n" + acpHistoryLeftOutNote + "\r\n"))
	switch kind {
	case "tool_call", "tool_call_update":
		// Each has a note of its own, which a later update replaces with the
		// field.
		if len(update["content"]) > acpHistoryStandInFieldMaxBytes {
			update["content"] = encode([]any{map[string]any{"type": "content", "content": text}})
		}
		for _, name := range []string{"rawInput", "rawOutput"} {
			if len(update[name]) > acpHistoryStandInFieldMaxBytes {
				update[name] = encode(acpHistoryLeftOutNote)
			}
		}
		if len(update["_meta"]) > acpHistoryStandInFieldMaxBytes {
			update["_meta"] = acpHistoryStandInMeta(update["_meta"])
		}
	case "tool_call_content_chunk":
		update["content"] = encode(map[string]any{"type": "content", "content": text})
	case "terminal_update":
		if _, has := update["output"]; has {
			update["output"] = encode(map[string]any{"data": output})
		}
	case "terminal_output_chunk":
		update["data"] = encode(output)
	default:
		if strings.HasSuffix(kind, "_chunk") {
			update["content"] = encode(text)
		} else if _, has := update["content"]; has {
			update["content"] = encode([]any{text})
		}
	}
	maps.DeleteFunc(update, func(_ string, value json.RawMessage) bool {
		return len(value) > acpHistoryStandInFieldMaxBytes
	})
	params["update"] = encode(update)
	notification["params"] = encode(params)
	if encoded := encode(notification); len(encoded) <= acpHistoryStandInMaxBytes {
		return encoded
	}
	return nil
}

// acpHistoryStandInMeta returns what is small in the metadata of a tool call. An
// agent can send the output of a command there, which leaves a note.
func acpHistoryStandInMeta(meta json.RawMessage) json.RawMessage {
	var fields map[string]json.RawMessage
	if json.Unmarshal(meta, &fields) != nil {
		return nil
	}
	large := func(_ string, value json.RawMessage) bool {
		return len(value) > acpHistoryStandInFieldMaxBytes
	}
	outputs := map[string]json.RawMessage{}
	for _, name := range []string{"terminal_output", "terminal_output_delta"} {
		var output map[string]json.RawMessage
		if !large(name, fields[name]) || json.Unmarshal(fields[name], &output) != nil {
			continue
		}
		if large("data", output["data"]) {
			output["data"], _ = json.Marshal("\r\n" + acpHistoryLeftOutNote + "\r\n")
		}
		maps.DeleteFunc(output, large)
		outputs[name], _ = json.Marshal(output)
	}
	maps.DeleteFunc(fields, large)
	maps.Copy(fields, outputs)
	left, err := json.Marshal(fields)
	if err != nil || large("", left) {
		// Many small fields: the notes count.
		left, _ = json.Marshal(outputs)
	}
	return left
}

// acpHistoryPageSpans picks the spans of a page. It starts at a prompt if one
// is near enough, and ends before one.
func acpHistoryPageSpans(spans []acpHistorySpan, request acpHistoryRequest) (first, last int) {
	size, entries := 0, 0
	full := func(span acpHistorySpan) bool {
		return size > 0 && (size+span.bytes > acpHistoryPageBytes || entries+span.entries > acpHistoryPageEntries)
	}
	half := func() bool {
		return size >= acpHistoryPageBytes/2 || entries >= acpHistoryPageEntries/2
	}
	add := func(span acpHistorySpan) {
		size += span.bytes
		entries += span.entries
	}
	indexOf := func(start uint64) int {
		index, _ := slices.BinarySearchFunc(spans, start, func(span acpHistorySpan, at uint64) int {
			switch {
			case span.start < at:
				return -1
			case span.start > at:
				return 1
			}
			return 0
		})
		return index
	}
	if request.Before != nil {
		last = indexOf(*request.Before)
		for first = last; first > 0 && !full(spans[first-1]); {
			first--
			add(spans[first])
			if spans[first].prompt && half() {
				break
			}
		}
		return first, last
	}
	end := len(spans)
	if request.Until != nil {
		end = indexOf(*request.Until)
	}
	first = min(indexOf(request.From), end)
	for last = first; last < end && !full(spans[last]); last++ {
		if spans[last].prompt && half() {
			break
		}
		add(spans[last])
	}
	return first, last
}

// historyChildrenLocked returns the subagents that started within a page, as
// they are remembered and without what they do now.
func (b *acpBridge) historyChildrenLocked(
	belongs func(string) bool,
	page acpHistoryReply,
	newest bool,
) []acpChildAssociation {
	var children []acpChildAssociation
	for _, child := range b.childAssociations {
		if !belongs(child.Parent) || (!page.First && child.announcedAt < page.From) ||
			(!newest && child.announcedAt >= page.To) {
			continue
		}
		child.Update.State = nil
		child.Update.Capabilities = nil
		children = append(children, child)
	}
	slices.SortStableFunc(children, func(x, y acpChildAssociation) int {
		switch {
		case x.announcedAt < y.announcedAt:
			return -1
		case x.announcedAt > y.announcedAt:
			return 1
		}
		return 0
	})
	return children
}
