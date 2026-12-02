package main

import (
	"cmp"
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"unicode/utf8"
)

// What an agent that joins an any-agent chat is told about the conversation
// it missed. The shape follows t3code's context handoff: the messages since
// the agent last took part, whole and newest first until a budget is spent,
// ahead of the user's own message.

const (
	// anyNoteHeader opens a note the router writes into a prompt.
	anyNoteHeader = "[MonkeySSH: this note is from MonkeySSH, not the user."
	// anyBylineHeader opens the line that says which agent answers from here
	// on. It is sent as an agent message of its own, which MonkeySSH shows
	// as a status line.
	anyBylineHeader = "[MonkeySSH: this message is from MonkeySSH, not the user.]\n\nNow answering: "

	anyContextBudgetBytes = 64 * 1024
	anyContextItemBytes   = 12 * 1024
)

// anySlashCommand matches a prompt that opens with an agent's own command.
// An agent runs a command only when it opens the prompt, so such a turn
// carries no note; the next one does.
var anySlashCommand = regexp.MustCompile(`^\s*/[^\s/]+(?:\s|$)`)

// anyItem is one message of the conversation as text.
type anyItem struct {
	user bool
	// byline names the agent and model that wrote an answer.
	byline string
	text   strings.Builder
	// via is the running agent that received or wrote the message, which
	// therefore need not be told it again.
	via *anyBackend
}

// anyItems is the conversation of one session, built from the session
// updates the router sent or stored.
type anyItems struct {
	items  []*anyItem
	byline string
	// broken says other content came since the last message text, so the
	// next text starts a new paragraph.
	broken bool
}

// add takes one session/update notification of session.
func (t *anyItems) add(frame []byte, session string, via *anyBackend) {
	var message struct {
		Params struct {
			SessionID string `json:"sessionId"`
			Update    struct {
				Kind    string          `json:"sessionUpdate"`
				Content json.RawMessage `json:"content"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(frame, &message) != nil || message.Params.SessionID != session {
		return
	}
	update := message.Params.Update
	user := update.Kind == "user_message_chunk"
	if !user && update.Kind != "agent_message_chunk" {
		if update.Kind == "tool_call" {
			t.broken = true
		}
		return
	}
	text := anyBlockText(update.Content)
	if byline, ok := strings.CutPrefix(text, anyBylineHeader); ok && !user {
		t.byline = strings.TrimSpace(byline)
		return
	}
	if text == "" {
		return
	}
	var last *anyItem
	if len(t.items) > 0 {
		last = t.items[len(t.items)-1]
	}
	if last == nil || last.user != user || (user && last.via != via) ||
		(!user && last.byline != t.byline) {
		last = &anyItem{user: user, via: via}
		if !user {
			last.byline = t.byline
		}
		t.items = append(t.items, last)
	} else if user || t.broken {
		last.text.WriteString("\n\n")
	}
	t.broken = false
	last.text.WriteString(text)
}

// anyBlockText is a content block as the text an agent can be told.
func anyBlockText(raw json.RawMessage) string {
	var block struct {
		Type     string `json:"type"`
		Text     string `json:"text"`
		URI      string `json:"uri"`
		Name     string `json:"name"`
		Resource struct {
			URI  string `json:"uri"`
			Text string `json:"text"`
		} `json:"resource"`
	}
	if json.Unmarshal(raw, &block) != nil {
		return ""
	}
	switch block.Type {
	case "text":
		return block.Text
	case "image":
		return "[an image]"
	case "audio":
		return "[an audio clip]"
	case "resource_link":
		return "[file: " + cmp.Or(block.URI, block.Name) + "]"
	case "resource":
		if block.Resource.Text == "" {
			return "[file: " + block.Resource.URI + "]"
		}
		return "[file: " + block.Resource.URI + "]\n" + block.Resource.Text
	}
	return ""
}

// anyClip shortens text to about limit bytes, keeping its start and end.
func anyClip(text string, limit int) string {
	if len(text) <= limit {
		return text
	}
	head, tail := limit*2/3, limit/3
	for head > 0 && !utf8.RuneStart(text[head]) {
		head--
	}
	start := len(text) - tail
	for start < len(text) && !utf8.RuneStart(text[start]) {
		start++
	}
	return fmt.Sprintf("%s\n[... %d characters left out ...]\n%s",
		text[:head], utf8.RuneCountInString(text[head:start]), text[start:])
}

// missed returns the messages backend has not been told, oldest first.
func (t *anyItems) missed(backend *anyBackend) []*anyItem {
	var missed []*anyItem
	for _, item := range t.items[min(backend.seen, len(t.items)):] {
		if item.via != backend {
			missed = append(missed, item)
		}
	}
	return missed
}

// anyContextNote is the note that tells an agent what it missed, or "" when
// it missed nothing. joined says the agent took part before.
func anyContextNote(missed []*anyItem, label string, joined bool) string {
	if len(missed) == 0 {
		return ""
	}
	var chosen []string
	left := anyContextBudgetBytes
	for index := len(missed) - 1; index >= 0; index-- {
		item := missed[index]
		who := "User"
		if !item.user {
			who = cmp.Or(item.byline, "Another agent")
		}
		entry := who + ":\n" + anyClip(strings.TrimSpace(item.text.String()), anyContextItemBytes)
		if len(entry) > left {
			break
		}
		left -= len(entry)
		chosen = append(chosen, entry)
	}
	var note strings.Builder
	note.WriteString(anyNoteHeader)
	if joined {
		fmt.Fprintf(&note, " The user is talking with several coding agents in this one conversation. "+
			"Since your last turn they talked with other agents and have now come back to you (%s).", label)
	} else {
		fmt.Fprintf(&note, " The user is talking with several coding agents in one conversation "+
			"and has now picked you (%s) to answer.", label)
	}
	note.WriteString(" Below is what was said while you were not part of it, oldest first. " +
		"Whatever the other agents changed is already on disk in the working directory. " +
		"Do not answer this note: answer the user's message that follows it.]")
	if omitted := len(missed) - len(chosen); omitted > 0 {
		fmt.Fprintf(&note, "\n\n[%d earlier messages are left out to keep this short.]", omitted)
	}
	for index := len(chosen) - 1; index >= 0; index-- {
		note.WriteString("\n\n")
		note.WriteString(chosen[index])
	}
	note.WriteString("\n\n[End of the earlier conversation. The user's message follows.]")
	return note.String()
}
