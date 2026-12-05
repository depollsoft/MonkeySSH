package main

import (
	"encoding/json"
	"reflect"
	"strings"
)

// Some providers echo a prompt back as user_message_chunk updates. The
// transcript keeps each prompt the bridge forwarded where it was sent, as the
// client shows it, and leaves out the echo, which the client suppresses.
// Matching follows the client's AcpTimelineBuilder: an echo is compared with
// the current turn's prompt and the steers sent since, by content, and may
// stream in pieces between other notifications. Getting the attribution
// wrong between two candidates loses nothing, since every prompt is kept.

// acpPromptEchoesMaxBytes bounds the prompts a session waits to see echoed,
// like the client's transcript budget; an adapter may never echo.
const acpPromptEchoesMaxBytes = acpTranscriptTailMaxBytes

type acpEchoBlock struct {
	text   string
	isText bool
	// value is a non-text block, compared whole.
	value any
}

func parseAcpEchoBlock(raw json.RawMessage) (acpEchoBlock, bool) {
	var block struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &block) != nil {
		return acpEchoBlock{}, false
	}
	if block.Type == "text" {
		return acpEchoBlock{text: block.Text, isText: true}, true
	}
	var value any
	if json.Unmarshal(raw, &value) != nil {
		return acpEchoBlock{}, false
	}
	return acpEchoBlock{value: value}, true
}

// acpPromptEcho is one prompt's echo so far.
type acpPromptEcho struct {
	requestID  string
	blocks     []acpEchoBlock
	bytes      int
	index      int
	textOffset int
	remoteID   string
}

func (e *acpPromptEcho) complete() bool { return e.index == len(e.blocks) }

// advance returns the echo after chunk, or nil when chunk does not continue it.
func (e *acpPromptEcho) advance(chunk acpEchoBlock, id string) *acpPromptEcho {
	if e.complete() || (e.remoteID != "" && id != "" && e.remoteID != id) {
		return nil
	}
	block := e.blocks[e.index]
	if block.isText && chunk.isText {
		if (chunk.text == "" && block.text != "") || !strings.HasPrefix(block.text[e.textOffset:], chunk.text) {
			return nil
		}
	} else if block.isText || chunk.isText || !reflect.DeepEqual(block.value, chunk.value) {
		return nil
	}
	next := *e
	if next.remoteID == "" {
		next.remoteID = id
	}
	if block.isText && chunk.isText {
		next.textOffset += len(chunk.text)
		if next.textOffset < len(block.text) {
			return &next
		}
	}
	next.textOffset = 0
	next.index++
	return &next
}

// acpSessionEchoes holds the echoes one session's provider may still send.
type acpSessionEchoes struct {
	expected []*acpPromptEcho
	// ambiguous holds the candidates an echo so far continues equally.
	ambiguous []*acpPromptEcho
	// pending is the turn's prompt while its echo may still arrive in a form
	// content matching misses, such as adjacent text blocks echoed as one
	// chunk. The first user chunk after it is taken for its echo, and so is
	// any later one with the same message ID, until the agent responds.
	pending      string
	suppressing  bool
	suppressedID string
}

func (e *acpSessionEchoes) idle() bool { return len(e.expected) == 0 && e.pending == "" }

func withoutPromptEcho(list []*acpPromptEcho, requestID string) []*acpPromptEcho {
	kept := list[:0]
	for _, echo := range list {
		if echo.requestID != requestID {
			kept = append(kept, echo)
		}
	}
	clear(list[len(kept):])
	return kept
}

// storeSessionEchoesLocked keeps echoes registered while it still expects
// anything, and frees the session's slot once it does not.
func (b *acpBridge) storeSessionEchoesLocked(sessionID string, echoes *acpSessionEchoes) {
	if echoes.idle() {
		delete(b.transcript.echoes, sessionID)
		return
	}
	if b.transcript.echoes == nil {
		b.transcript.echoes = make(map[string]*acpSessionEchoes)
	}
	b.transcript.echoes[sessionID] = echoes
}

// expectPromptEchoLocked starts waiting for the echo of a forwarded prompt.
// A prompt starts a turn, and echoes of earlier turns are no longer expected;
// a steer joins the turn's.
func (b *acpBridge) expectPromptEchoLocked(sessionID, requestID string, steer bool, blocks []json.RawMessage) {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil {
		if len(b.transcript.echoes) >= acpTranscriptSessionsMax {
			return
		}
		echoes = &acpSessionEchoes{}
	}
	if !steer {
		*echoes = acpSessionEchoes{pending: requestID}
	}
	echo := &acpPromptEcho{requestID: requestID}
	for _, raw := range blocks {
		block, ok := parseAcpEchoBlock(raw)
		if !ok {
			echo.blocks = nil
			break
		}
		echo.blocks = append(echo.blocks, block)
		echo.bytes += len(raw)
	}
	if len(echo.blocks) > 0 {
		bytes := echo.bytes
		for _, expected := range echoes.expected {
			bytes += expected.bytes
		}
		for len(echoes.expected) > 0 && bytes > acpPromptEchoesMaxBytes {
			oldest := echoes.expected[0].requestID
			bytes -= echoes.expected[0].bytes
			echoes.expected = withoutPromptEcho(echoes.expected, oldest)
			echoes.ambiguous = withoutPromptEcho(echoes.ambiguous, oldest)
		}
		echoes.expected = append(echoes.expected, echo)
	}
	b.storeSessionEchoesLocked(sessionID, echoes)
}

// forgetPromptEchoLocked stops waiting for a request's echo, as the client
// does once the provider declines a steer or rejects a prompt.
func (b *acpBridge) forgetPromptEchoLocked(sessionID, requestID string) {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil {
		return
	}
	echoes.expected = withoutPromptEcho(echoes.expected, requestID)
	echoes.ambiguous = withoutPromptEcho(echoes.ambiguous, requestID)
	if echoes.pending == requestID {
		echoes.pending, echoes.suppressing, echoes.suppressedID = "", false, ""
	}
	b.storeSessionEchoesLocked(sessionID, echoes)
}

// clearPendingPromptEchoLocked ends the fallback for the turn's prompt once
// the agent responds in sessionID, as the client does on agent output or a
// tool call.
func (b *acpBridge) clearPendingPromptEchoLocked(sessionID string) {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil || echoes.pending == "" {
		return
	}
	b.clearPendingEchoLocked(echoes)
	b.storeSessionEchoesLocked(sessionID, echoes)
}

func (b *acpBridge) clearPendingEchoLocked(echoes *acpSessionEchoes) {
	pending := echoes.pending
	echoes.pending, echoes.suppressing, echoes.suppressedID = "", false, ""
	for _, echo := range echoes.ambiguous {
		if echo.requestID == pending {
			return
		}
	}
	echoes.expected = withoutPromptEcho(echoes.expected, pending)
}

// consumePromptEchoLocked reports whether a user_message_chunk the provider
// sent for sessionID echoes a forwarded prompt, advancing that echo.
func (b *acpBridge) consumePromptEchoLocked(sessionID string, data json.RawMessage) bool {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil {
		return false
	}
	defer b.storeSessionEchoesLocked(sessionID, echoes)
	var notification struct {
		Params struct {
			Update struct {
				MessageID string          `json:"messageId"`
				Content   json.RawMessage `json:"content"`
				Meta      struct {
					ClaudeCode struct {
						ParentToolUseID json.RawMessage `json:"parentToolUseId"`
					} `json:"claudeCode"`
				} `json:"_meta"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &notification) != nil {
		return false
	}
	update := notification.Params.Update
	if len(update.Meta.ClaudeCode.ParentToolUseID) > 0 && string(update.Meta.ClaudeCode.ParentToolUseID) != "null" {
		// A subagent's prompt, not the user's.
		return false
	}
	shouldSuppress := func(remoteID string) bool {
		if echoes.pending == "" {
			return false
		}
		if !echoes.suppressing {
			echoes.suppressing = true
			echoes.suppressedID = remoteID
			return true
		}
		if echoes.suppressedID == remoteID {
			return true
		}
		b.clearPendingEchoLocked(echoes)
		return false
	}
	chunk, ok := parseAcpEchoBlock(update.Content)
	if !ok {
		return shouldSuppress(update.MessageID)
	}
	matching := func(candidates []*acpPromptEcho) []*acpPromptEcho {
		var matches []*acpPromptEcho
		for _, candidate := range candidates {
			if next := candidate.advance(chunk, update.MessageID); next != nil {
				matches = append(matches, next)
			}
		}
		return matches
	}
	commit := func(echo *acpPromptEcho) {
		echoes.ambiguous = nil
		if echo.complete() {
			echoes.expected = withoutPromptEcho(echoes.expected, echo.requestID)
		} else {
			for index, expected := range echoes.expected {
				if expected.requestID == echo.requestID {
					echoes.expected[index] = echo
				}
			}
		}
		if echo.requestID == echoes.pending {
			shouldSuppress(echo.remoteID)
		}
	}
	record := func(matches []*acpPromptEcho) {
		allComplete := true
		for _, match := range matches {
			allComplete = allComplete && match.complete()
		}
		if len(matches) == 1 || allComplete {
			commit(matches[0])
		} else {
			echoes.ambiguous = matches
		}
	}
	if len(echoes.ambiguous) > 0 {
		if continued := matching(echoes.ambiguous); len(continued) > 0 {
			record(continued)
			return true
		}
		// This chunk starts another message. Prefer the candidate that had
		// reached the end of its prompt or of a content block.
		previous := echoes.ambiguous
		chosen := previous[0]
		found := false
		for _, candidate := range previous {
			if candidate.complete() {
				chosen, found = candidate, true
				break
			}
		}
		if !found {
			for _, candidate := range previous {
				if candidate.textOffset == 0 {
					chosen = candidate
					break
				}
			}
		}
		commit(chosen)
	}
	if fresh := matching(echoes.expected); len(fresh) > 0 {
		record(fresh)
		return true
	}
	return shouldSuppress(update.MessageID)
}

type acpUserMessageUpdate struct {
	messageID  string
	hasContent bool
	blocks     []acpEchoBlock
	blocksOK   bool
	isSubagent bool
}

func parseAcpUserMessageUpdate(data json.RawMessage) (acpUserMessageUpdate, bool) {
	var notification struct {
		Params struct {
			Update struct {
				MessageID json.RawMessage `json:"messageId"`
				Content   json.RawMessage `json:"content"`
				Meta      struct {
					ClaudeCode struct {
						ParentToolUseID json.RawMessage `json:"parentToolUseId"`
					} `json:"claudeCode"`
				} `json:"_meta"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &notification) != nil {
		return acpUserMessageUpdate{}, false
	}
	update := notification.Params.Update
	msg := acpUserMessageUpdate{
		messageID: acpNormalizeMessageID(update.MessageID),
		isSubagent: len(update.Meta.ClaudeCode.ParentToolUseID) > 0 &&
			strings.TrimSpace(string(update.Meta.ClaudeCode.ParentToolUseID)) != "null",
	}
	trimmedContent := strings.TrimSpace(string(update.Content))
	if trimmedContent != "" {
		msg.hasContent = true
		if trimmedContent != "null" {
			var rawBlocks []json.RawMessage
			if json.Unmarshal(update.Content, &rawBlocks) == nil {
				blocks := make([]acpEchoBlock, 0, len(rawBlocks))
				ok := true
				for _, raw := range rawBlocks {
					block, parsed := parseAcpEchoBlock(raw)
					if !parsed {
						ok = false
						break
					}
					blocks = append(blocks, block)
				}
				if ok {
					msg.blocks = blocks
					msg.blocksOK = true
				}
			}
		}
	}
	return msg, true
}

// bindPromptEchoRemoteIDLocked records a provider-assigned messageId from a
// session/prompt acknowledgment onto the pending prompt echo so a later echo
// can also match by ID.
func (b *acpBridge) bindPromptEchoRemoteIDLocked(sessionID, requestID, remoteID string) {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil || remoteID == "" {
		return
	}
	for _, echo := range echoes.expected {
		if echo.requestID == requestID && echo.remoteID == "" {
			echo.remoteID = remoteID
		}
	}
	if echoes.pending == requestID && echoes.suppressedID == "" {
		echoes.suppressedID = remoteID
	}
}

// matchUserMessageEchoLocked matches a v2 whole user_message notification
// against pending prompt echoes for sessionID and returns the matched prompt's
// request ID.
func (b *acpBridge) matchUserMessageEchoLocked(sessionID string, msg acpUserMessageUpdate) (string, bool) {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil || msg.isSubagent {
		return "", false
	}
	defer b.storeSessionEchoesLocked(sessionID, echoes)

	consume := func(requestID string) (string, bool) {
		echoes.expected = withoutPromptEcho(echoes.expected, requestID)
		echoes.ambiguous = withoutPromptEcho(echoes.ambiguous, requestID)
		if echoes.pending == requestID {
			echoes.pending, echoes.suppressing, echoes.suppressedID = "", false, ""
		}
		return requestID, true
	}

	for _, candidate := range echoes.expected {
		if candidate.remoteID != "" && msg.messageID != "" && candidate.remoteID == msg.messageID {
			return consume(candidate.requestID)
		}
	}
	if msg.hasContent && msg.blocksOK && len(msg.blocks) > 0 {
		for _, candidate := range echoes.expected {
			if candidate.remoteID != "" && msg.messageID != "" && candidate.remoteID != msg.messageID {
				continue
			}
			cur := candidate
			for _, block := range msg.blocks {
				cur = cur.advance(block, msg.messageID)
				if cur == nil {
					break
				}
			}
			if cur != nil && cur.complete() {
				return consume(candidate.requestID)
			}
		}
	}
	if echoes.pending != "" {
		if !echoes.suppressing || (msg.messageID != "" && echoes.suppressedID == msg.messageID) {
			return consume(echoes.pending)
		}
		b.clearPendingEchoLocked(echoes)
	}
	return "", false
}
