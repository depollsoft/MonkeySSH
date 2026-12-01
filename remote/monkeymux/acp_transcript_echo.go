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
}

// expectPromptEchoLocked starts waiting for the echo of a forwarded prompt.
// A prompt starts a turn, and echoes of earlier turns are no longer expected;
// a steer joins the turn's.
func (b *acpBridge) expectPromptEchoLocked(sessionID, requestID string, steer bool, blocks []json.RawMessage) {
	echo := &acpPromptEcho{requestID: requestID}
	for _, raw := range blocks {
		block, ok := parseAcpEchoBlock(raw)
		if !ok {
			return
		}
		echo.blocks = append(echo.blocks, block)
		echo.bytes += len(raw)
	}
	if len(echo.blocks) == 0 {
		return
	}
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil {
		if len(b.transcript.echoes) >= acpTranscriptSessionsMax {
			return
		}
		if b.transcript.echoes == nil {
			b.transcript.echoes = make(map[string]*acpSessionEchoes)
		}
		echoes = &acpSessionEchoes{}
		b.transcript.echoes[sessionID] = echoes
	}
	if !steer {
		echoes.expected = nil
		echoes.ambiguous = nil
	}
	bytes := echo.bytes
	for _, expected := range echoes.expected {
		bytes += expected.bytes
	}
	for len(echoes.expected) > 0 && bytes > acpPromptEchoesMaxBytes {
		bytes -= echoes.expected[0].bytes
		b.forgetPromptEchoLocked(sessionID, echoes.expected[0].requestID)
	}
	echoes.expected = append(echoes.expected, echo)
}

// forgetPromptEchoLocked stops waiting for a request's echo, as the client
// does once the provider declines a steer.
func (b *acpBridge) forgetPromptEchoLocked(sessionID, requestID string) {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil {
		return
	}
	without := func(list []*acpPromptEcho) []*acpPromptEcho {
		kept := list[:0]
		for _, echo := range list {
			if echo.requestID != requestID {
				kept = append(kept, echo)
			}
		}
		return kept
	}
	echoes.expected = without(echoes.expected)
	echoes.ambiguous = without(echoes.ambiguous)
	if len(echoes.expected) == 0 {
		delete(b.transcript.echoes, sessionID)
	}
}

// consumePromptEchoLocked reports whether a user_message_chunk the provider
// sent for sessionID echoes a forwarded prompt, advancing that echo.
func (b *acpBridge) consumePromptEchoLocked(sessionID string, data json.RawMessage) bool {
	echoes := b.transcript.echoes[sessionID]
	if echoes == nil || len(echoes.expected) == 0 {
		return false
	}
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
	chunk, ok := parseAcpEchoBlock(update.Content)
	if !ok {
		return false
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
		for index, expected := range echoes.expected {
			if expected.requestID == echo.requestID {
				echoes.expected[index] = echo
			}
		}
		echoes.ambiguous = nil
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
	fresh := matching(echoes.expected)
	if len(fresh) == 0 {
		return false
	}
	record(fresh)
	return true
}
