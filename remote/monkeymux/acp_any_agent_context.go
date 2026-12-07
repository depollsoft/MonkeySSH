package main

import (
	"cmp"
	"encoding/json"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"
)

// What an agent that joins an any-agent chat is told about the conversation
// it missed. The shape follows t3code's context handoff: what happened since
// the agent last took part (messages, the commands other agents ran, the
// files they changed, their plans), each item whole or left out, within a
// budget that shrinks with the room left in the agent's context, ahead of
// the user's own message. Items left out can be read from a file.

const (
	// anyNoteHeader opens a note the router writes into a prompt.
	anyNoteHeader = "[MonkeySSH: this note is from MonkeySSH, not the user."
	// anyNoticeHeader opens a line the router adds to the conversation. It
	// is sent as an agent message of its own, which MonkeySSH shows as a
	// status line.
	anyNoticeHeader = "[MonkeySSH: this message is from MonkeySSH, not the user.]\n\n"
	// The lines: who answers first, who took over from whom, a change of
	// model, and the point agents start afresh from.
	anyNoticeAnswering = "Now answering: "
	anyNoticeHandedOff = "Handed off: "
	anyNoticeModel     = "Model changed: "
	anyNoticeArrow     = " → "
	anyNoticeFresh     = "New context"

	anyContextBudgetBytes = 64 * 1024
	// anyContextWindowTokens stands in for a context size an agent has not
	// reported.
	anyContextWindowTokens = 128_000
	// anyToolOutputBytes is how much of a command's output a note carries,
	// and anyTranscriptItemBytes how much the file of the whole
	// conversation does.
	anyToolOutputBytes     = 4 * 1024
	anyTranscriptItemBytes = 256 * 1024
	anyListedOmittedItems  = 20
)

// anySlashCommand matches a prompt that opens with an agent's own command.
// An agent runs a command only when it opens the prompt, so such a turn
// carries no note; the next one does.
var anySlashCommand = regexp.MustCompile(`^\s*/([^\s/]+)(?:\s|$)`)

// anyFreshCommands are the commands that start the conversation afresh.
var anyFreshCommands = []string{"clear", "new", "reset"}

type anyItemKind int

const (
	anyItemUser anyItemKind = iota
	anyItemAgent
	anyItemCommand
	anyItemFiles
	anyItemPlan
)

// anyItem is one thing that happened in the conversation, as text.
type anyItem struct {
	kind anyItemKind
	// byline names the agent and model that wrote or did it.
	byline string
	// message is the message id of a user message's chunks.
	message string
	text    strings.Builder
	// A tool call's command or title, state, output and files. stream is
	// output that arrived piece by piece, and exit the command's exit code.
	title, status, output string
	stream                strings.Builder
	exit                  *int
	paths                 []string
	// via is the running agent that received or wrote the item, which
	// therefore need not be told it again.
	via *anyBackend
	// frame is how many updates the session held when the item began.
	frame int
}

// anyItems is the conversation of one session, built from the session
// updates the router sent or stored.
type anyItems struct {
	items []*anyItem
	// frames counts the updates taken, which is how far along the stored
	// session an item or an agent is.
	frames int
	// boundary is the count at the last fresh start. Nothing before it is
	// told to an agent again.
	boundary int
	byline   string
	tools    map[string]*anyItem
	plan     *anyItem
}

type anyToolUpdate struct {
	ID        string            `json:"toolCallId"`
	Title     string            `json:"title"`
	Kind      string            `json:"kind"`
	Status    string            `json:"status"`
	Content   []json.RawMessage `json:"content"`
	Locations []struct {
		Path string `json:"path"`
	} `json:"locations"`
	RawInput  json.RawMessage `json:"rawInput"`
	RawOutput json.RawMessage `json:"rawOutput"`
	// Agents that run commands in their own terminal report the output and
	// the exit code here, as Claude's and Codex's adapters do.
	Meta struct {
		Output *struct {
			Data string `json:"data"`
		} `json:"terminal_output"`
		Exit *struct {
			Code *int `json:"exit_code"`
		} `json:"terminal_exit"`
	} `json:"_meta"`
}

// add takes one session/update notification of session.
func (t *anyItems) add(frame []byte, session string, via *anyBackend) {
	at := t.frames
	t.frames++
	var message struct {
		Params struct {
			SessionID string          `json:"sessionId"`
			Update    json.RawMessage `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(frame, &message) != nil || message.Params.SessionID != session {
		return
	}
	var update struct {
		Kind      string          `json:"sessionUpdate"`
		MessageID string          `json:"messageId"`
		Content   json.RawMessage `json:"content"`
		Entries   []struct {
			Content string `json:"content"`
			Status  string `json:"status"`
		} `json:"entries"`
	}
	if json.Unmarshal(message.Params.Update, &update) != nil {
		return
	}
	switch update.Kind {
	case "user_message_chunk", "agent_message_chunk":
	case "tool_call", "tool_call_update":
		var tool anyToolUpdate
		if json.Unmarshal(message.Params.Update, &tool) == nil && tool.ID != "" {
			t.addTool(tool, via, at)
		}
		return
	case "plan":
		if t.plan == nil {
			t.plan = &anyItem{kind: anyItemPlan, byline: t.byline, via: via, frame: at}
			t.items = append(t.items, t.plan)
		}
		t.plan.text.Reset()
		for _, entry := range update.Entries {
			fmt.Fprintf(&t.plan.text, "- [%s] %s\n", cmp.Or(entry.Status, "pending"), entry.Content)
		}
		return
	default:
		return
	}
	user := update.Kind == "user_message_chunk"
	text := anyBlockText(update.Content)
	if notice, ok := strings.CutPrefix(text, anyNoticeHeader); ok && !user {
		t.notice(notice, at)
		return
	}
	if text == "" {
		return
	}
	var last *anyItem
	if len(t.items) > 0 {
		last = t.items[len(t.items)-1]
	}
	switch {
	case user && (last == nil || last.kind != anyItemUser || last.message != update.MessageID || last.frame < t.boundary):
		last = &anyItem{kind: anyItemUser, message: update.MessageID, via: via, frame: at}
		t.items = append(t.items, last)
		// A plan belongs to the turn it was made in.
		t.plan = nil
	case !user && (last == nil || last.kind != anyItemAgent || last.byline != t.byline || last.frame < t.boundary):
		last = &anyItem{kind: anyItemAgent, byline: t.byline, via: via, frame: at}
		t.items = append(t.items, last)
	case user:
		last.text.WriteString("\n\n")
	}
	last.text.WriteString(text)
}

// removeUserMessage retracts a previously appended user message occupying
// frameCount contiguous frames starting at startFrame, shifting later cursors
// down so in-memory items match the rewritten session log.
func (t *anyItems) removeUserMessage(messageID string, startFrame int, frameCount int) {
	if frameCount <= 0 {
		return
	}
	nextBoundary := t.boundary
	if nextBoundary >= startFrame+frameCount {
		nextBoundary -= frameCount
	} else if nextBoundary > startFrame {
		nextBoundary = startFrame
	}
	kept := t.items[:0]
	for _, item := range t.items {
		if item.kind == anyItemUser && item.message == messageID {
			continue
		}
		if item.frame >= startFrame+frameCount {
			item.frame -= frameCount
		} else if item.frame > startFrame {
			item.frame = startFrame
		}
		if item.kind == anyItemAgent && len(kept) > 0 {
			prev := kept[len(kept)-1]
			if prev.kind == anyItemAgent && prev.byline == item.byline && prev.via == item.via &&
				(prev.frame < nextBoundary) == (item.frame < nextBoundary) {
				prev.text.WriteString(item.text.String())
				continue
			}
		}
		kept = append(kept, item)
	}
	t.items = kept
	t.frames = max(0, t.frames-frameCount)
	t.boundary = nextBoundary
}

// notice takes a line the router wrote into the conversation.
func (t *anyItems) notice(line string, at int) {
	line = strings.TrimSpace(line)
	if line == anyNoticeFresh {
		t.boundary = at
		t.tools = nil
		return
	}
	for _, prefix := range []string{anyNoticeAnswering, anyNoticeHandedOff, anyNoticeModel} {
		if who, ok := strings.CutPrefix(line, prefix); ok {
			if _, after, found := strings.Cut(who, anyNoticeArrow); found {
				who = after
			}
			next := strings.TrimSpace(who)
			if next != t.byline {
				t.tools = nil
				t.byline = next
			}
			return
		}
	}
}

// addTool takes a tool call or a change to one. Only the calls that say what
// an agent did to the machine are kept: commands and changes to files.
func (t *anyItems) addTool(update anyToolUpdate, via *anyBackend, at int) {
	toolKey := t.byline + "\x00" + update.ID
	item := t.tools[toolKey]
	if item == nil {
		var kind anyItemKind
		switch update.Kind {
		case "execute":
			kind = anyItemCommand
		case "edit", "delete", "move":
			kind = anyItemFiles
		default:
			return
		}
		item = &anyItem{kind: kind, byline: t.byline, via: via, frame: at}
		if t.tools == nil {
			t.tools = map[string]*anyItem{}
		}
		t.tools[toolKey] = item
		t.items = append(t.items, item)
	}
	if update.Title != "" {
		item.title = update.Title
	}
	if update.Status != "" {
		item.status = update.Status
	}
	var input struct {
		Command json.RawMessage `json:"command"`
	}
	if json.Unmarshal(update.RawInput, &input) == nil && len(input.Command) > 0 {
		var line string
		var argv []string
		if json.Unmarshal(input.Command, &line) == nil && line != "" {
			item.title = line
		} else if json.Unmarshal(input.Command, &argv) == nil && len(argv) > 0 {
			item.title = strings.Join(argv, " ")
		}
	}
	addPath := func(path string) {
		if path != "" && !slices.Contains(item.paths, path) {
			item.paths = append(item.paths, path)
		}
	}
	for _, location := range update.Locations {
		addPath(location.Path)
	}
	var output []string
	for _, raw := range update.Content {
		var content struct {
			Type    string          `json:"type"`
			Path    string          `json:"path"`
			Content json.RawMessage `json:"content"`
		}
		if json.Unmarshal(raw, &content) != nil {
			continue
		}
		switch content.Type {
		case "diff":
			addPath(content.Path)
		case "content":
			if text := anyBlockText(content.Content); text != "" {
				output = append(output, text)
			}
		}
	}
	// A change to a call's content replaces what it had.
	if len(output) > 0 {
		item.output = strings.Join(output, "\n")
	}
	if update.Meta.Output != nil {
		item.stream.WriteString(update.Meta.Output.Data)
	}
	if update.Meta.Exit != nil && update.Meta.Exit.Code != nil {
		item.exit = update.Meta.Exit.Code
	}
	var raw struct {
		Stdout    string `json:"stdout"`
		Output    string `json:"output"`
		Formatted string `json:"formatted_output"`
		Stderr    string `json:"stderr"`
		ExitCode  *int   `json:"exit_code"`
		ExitCode2 *int   `json:"exitCode"`
	}
	if len(output) == 0 && json.Unmarshal(update.RawOutput, &raw) == nil {
		if text := cmp.Or(raw.Stdout, raw.Output, raw.Formatted); text != "" || raw.Stderr != "" {
			item.output = strings.TrimSpace(text + "\n" + raw.Stderr)
		}
		if code := cmp.Or(raw.ExitCode, raw.ExitCode2); code != nil {
			item.exit = code
		}
	}
}

// who names the item's author and what kind of thing it is.
func (i *anyItem) who() string {
	agent := cmp.Or(i.byline, "Another agent")
	switch i.kind {
	case anyItemUser:
		return "User"
	case anyItemCommand:
		return agent + " ran a command"
	case anyItemFiles:
		return agent + " changed files"
	case anyItemPlan:
		return agent + "'s plan"
	}
	return agent
}

// body is the item as text, with a command's output cut to about output
// bytes.
func (i *anyItem) body(output int) string {
	switch i.kind {
	case anyItemCommand:
		lines := []string{"Command: " + cmp.Or(i.title, "(not reported)"), "Status: " + cmp.Or(i.status, "unknown")}
		if i.exit != nil {
			lines = append(lines, fmt.Sprintf("Exit code: %d", *i.exit))
		}
		if text := strings.TrimSpace(cmp.Or(i.output, i.stream.String())); text != "" {
			lines = append(lines, anyClip(text, output))
		}
		return strings.Join(lines, "\n")
	case anyItemFiles:
		if len(i.paths) == 0 {
			return i.title
		}
		return strings.Join(i.paths, ", ")
	}
	return strings.TrimSpace(i.text.String())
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

// anyNumbered is an item with its number in the conversation.
type anyNumbered struct {
	number int
	item   *anyItem
}

// missed returns what backend has not been told, oldest first.
func (t *anyItems) missed(backend *anyBackend) []anyNumbered {
	var missed []anyNumbered
	from := max(backend.seen, t.boundary)
	for index, item := range t.items {
		if item.frame >= from && item.via != backend && item.body(anyToolOutputBytes) != "" {
			missed = append(missed, anyNumbered{number: index + 1, item: item})
		}
	}
	return missed
}

// advanceSeen returns the furthest frame cursor backend can safely move to
// from deliveredTo (the frame count when its handoff note was built), walking
// past only items belonging to backend so a late item from another agent is
// never skipped.
func (t *anyItems) advanceSeen(backend *anyBackend, deliveredTo int) int {
	cursor := max(backend.seen, deliveredTo)
	for _, item := range t.items {
		if item.frame < cursor {
			continue
		}
		if item.via != backend && item.body(anyToolOutputBytes) != "" {
			return item.frame
		}
	}
	return max(cursor, t.frames)
}

// wroteSince reports whether backend added to the conversation after the
// session held frames updates.
func (t *anyItems) wroteSince(backend *anyBackend, frames int) bool {
	for index := len(t.items) - 1; index >= 0 && t.items[index].frame >= frames; index-- {
		if item := t.items[index]; item.via == backend && item.kind != anyItemUser {
			return true
		}
	}
	return false
}

// anyContextBudget is how many bytes of the earlier conversation an agent is
// told, given the size of its context and how much of it is in use, in
// tokens (zero when it has not said), and the size of the prompt. A byte is
// counted as a token, which keeps the reservation pessimistic, and a share
// of the context is kept free for the work itself.
func anyContextBudget(window, used int64, prompt int) int {
	if window <= 0 {
		window = anyContextWindowTokens
	}
	reserve := min(max(16_000, (window+3)/4), (window+1)/2)
	return int(max(0, min(anyContextBudgetBytes, window-used-int64(prompt)-reserve)))
}

// anyContextNote is the note that tells an agent what it missed, or "" when
// it missed nothing. joined says the agent took part before, and transcript
// is the file the whole conversation can be read from, or "". The second
// result says the note refers to that file.
func anyContextNote(missed []anyNumbered, label string, joined bool, budget int, transcript string) (string, bool) {
	if len(missed) == 0 {
		return "", false
	}
	var opening strings.Builder
	opening.WriteString(anyNoteHeader)
	if joined {
		fmt.Fprintf(&opening, " The user is talking with several coding agents in this one conversation. "+
			"Since your last turn they worked with other agents and have now come back to you (%s).", label)
	} else {
		fmt.Fprintf(&opening, " The user is talking with several coding agents in one conversation "+
			"and has now picked you (%s) to answer.", label)
	}
	opening.WriteString(" Below is what happened while you were not part of it, oldest first: " +
		"what was said, the commands the other agents ran and the files they changed. " +
		"Those changes are already on disk in the working directory. " +
		"It is context, not a new request. Do not answer this note: answer the user's message that follows it.]")
	const closing = "\n\n[End of the earlier conversation. The user's message follows.]"

	entries := make([]string, len(missed))
	clipped := false
	for index, entry := range missed {
		entries[index] = fmt.Sprintf("#%d · %s:\n%s", entry.number, entry.item.who(), entry.item.body(anyToolOutputBytes))
		clipped = clipped || max(len(entry.item.output), entry.item.stream.Len()) > anyToolOutputBytes
	}
	// The line that lists what was left out is reserved at its longest.
	omittedReserve := anyOmittedLine(missed, nil, transcript)
	if opening.Len()+len(closing)+len(omittedReserve) > budget {
		// Try omitting the transcript path if that makes the scaffolding fit.
		if transcript != "" && opening.Len()+len(closing)+len(anyOmittedLine(missed, nil, "")) <= budget {
			transcript = ""
			omittedReserve = anyOmittedLine(missed, nil, "")
		} else {
			return "", false
		}
	}
	left := budget - opening.Len() - len(closing) - len(omittedReserve)
	chosen := make([]bool, len(missed))
	take := func(index int) {
		if index < 0 || chosen[index] || len(entries[index])+2 > left {
			return
		}
		chosen[index] = true
		left -= len(entries[index]) + 2
	}
	last := func(kind anyItemKind) int {
		for index := len(missed) - 1; index >= 0; index-- {
			if missed[index].item.kind == kind {
				return index
			}
		}
		return -1
	}
	// What the user last asked and was last told matter most, then what
	// they first asked, then the newest of the rest.
	take(last(anyItemUser))
	take(last(anyItemAgent))
	take(slices.IndexFunc(missed, func(entry anyNumbered) bool { return entry.item.kind == anyItemUser }))
	for index := len(missed) - 1; index >= 0; index-- {
		take(index)
	}

	var note strings.Builder
	note.WriteString(opening.String())
	omitted := anyOmittedLine(missed, chosen, transcript)
	note.WriteString(omitted)
	if omitted == "" && clipped && transcript != "" {
		fmt.Fprintf(&note, "\n\n[Long command output is cut short. All of it is in %s.]", transcript)
	}
	for index, entry := range entries {
		if chosen[index] {
			note.WriteString("\n\n")
			note.WriteString(entry)
		}
	}
	note.WriteString(closing)
	return note.String(), transcript != "" && (omitted != "" || clipped)
}

// anyOmittedLine says which items a note leaves out and where they can be
// read. With chosen nil it is as long as it can get.
func anyOmittedLine(missed []anyNumbered, chosen []bool, transcript string) string {
	var numbers []string
	for index, entry := range missed {
		if chosen == nil || !chosen[index] {
			numbers = append(numbers, fmt.Sprintf("#%d", entry.number))
		}
	}
	if len(numbers) == 0 {
		return ""
	}
	var line strings.Builder
	fmt.Fprintf(&line, "\n\n[Left out to fit (%d of %d items)", len(numbers), len(missed))
	if transcript == "" {
		line.WriteString(".]")
		return line.String()
	}
	listed := numbers[max(0, len(numbers)-anyListedOmittedItems):]
	fmt.Fprintf(&line, ": %s", strings.Join(listed, ", "))
	if len(listed) < len(numbers) {
		line.WriteString(" and older ones")
	}
	fmt.Fprintf(&line, ". Read one only if the request needs it: the whole conversation is in %s, "+
		"one section per item, headed \"## #N\".]", transcript)
	return line.String()
}

// transcript is the conversation since the last fresh start as a document
// an agent can read parts of.
func (t *anyItems) transcript() string {
	var text strings.Builder
	text.WriteString("# Conversation so far\n\nWritten by MonkeySSH for the agents taking part. " +
		"Each section is one item, oldest first.\n")
	for index, item := range t.items {
		body := item.body(anyTranscriptItemBytes)
		if item.frame < t.boundary || body == "" {
			continue
		}
		fmt.Fprintf(&text, "\n## #%d · %s\n\n%s\n", index+1, item.who(), anyClip(body, anyTranscriptItemBytes))
	}
	return text.String()
}
