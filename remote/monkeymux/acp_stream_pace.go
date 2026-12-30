package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"slices"
	"time"
)

// A chat reply arrives as one small update for every few words. Like terminal
// output (attach_pace.go), these updates are sent in batches while the app is
// in the background, so that a long reply does not keep the phone's radio and
// CPU awake. The client sets the pace of its streams with acp_stream_pace.
//
// Only updates that add to a transcript wait. Replies, permission requests and
// every other message go out at once, behind the updates that came first.
//
// While the agent works on a prompt they may wait longer: its end goes out at
// once, and the app does nothing with the rest before it is opened again. What
// an agent does without a prompt has no such end. The app takes a pause in its
// output for one, so that has to arrive as promptly as before.

// acpStreamPace is a stream's pacing state, guarded by the stream's mu.
type acpStreamPace struct {
	interval time.Duration
	// promptInterval is the pace of what an agent does for a prompt, or zero
	// from an older app.
	promptInterval time.Duration
	// prompted names the sessions with a prompt in progress, as the bridge said
	// when it was last asked. Any message that cannot wait may be the end of
	// one, so it empties the list and counts epoch up.
	prompted []string
	epoch    int
	asking   bool
	pending  []byte
	// prompt is set while everything that is pending belongs to a prompt.
	prompt bool
	// checked is how much of pending is known to be able to wait. held is the
	// lines in it, for an app that sets promptInterval.
	checked int
	held    []acpHeldLine
	// midLine reports that the last frame ended inside a line, whose rest
	// cannot be classified any more.
	midLine    bool
	lastSentAt time.Time
	timer      *time.Timer
}

// acpHeldLine is a line of the pending output, from its start on, and when it
// came in.
type acpHeldLine struct {
	start int
	since time.Time
}

// acpHeldLineMinAge is the least that the app is told about.
const acpHeldLineMinAge = time.Second

// acpStreamPaceFlushBytes releases a batch early once it holds this much,
// well before the client's credit (acpControlStreamWindow) runs out.
const acpStreamPaceFlushBytes = 128 * 1024

// acpStreamPromptFlushBytes does the same for output that waits for the end of
// a prompt. When the app comes back, a slow link has to carry what waits before
// the chat is current: about 2 seconds for this much at 256 kbit/s.
const acpStreamPromptFlushBytes = 96 * 1024

// acpPacedFrame is the part of a bridge frame (acpWireMessage) that says
// whether the agent's message in it is a session update, and of which kind.
type acpPacedFrame struct {
	Type string `json:"type"`
	Data struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params struct {
			SessionID string `json:"sessionId"`
			Update    struct {
				Kind string `json:"sessionUpdate"`
			} `json:"update"`
		} `json:"params"`
	} `json:"data"`
}

// acpLineCanWait reports whether a bridge frame only adds to a transcript, and
// whether it belongs to a prompt of one of the sessions in prompted.
func acpLineCanWait(line []byte, prompted []string) (wait, prompt bool) {
	var frame acpPacedFrame
	if json.Unmarshal(line, &frame) != nil || frame.Type != "output" ||
		len(frame.Data.ID) > 0 || frame.Data.Method != "session/update" {
		return false, false
	}
	params := &frame.Data.Params
	prompt = len(prompted) > 0 && slices.Contains(prompted, acpPushSessionIDRef(params.SessionID))
	switch params.Update.Kind {
	case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk",
		"tool_call_update", "tool_call_content_chunk", "terminal_output_chunk",
		"session_message_chunk", "compaction_summary_chunk", "usage_update":
		return true, prompt
	case "tool_call":
		// Without a prompt, a tool that runs is what tells the app that the
		// agent has not finished.
		return prompt, prompt
	default:
		return false, false
	}
}

// waitLocked returns how long pending output may still wait.
func (p *acpStreamPace) waitLocked(now time.Time) time.Duration {
	if p.interval <= 0 {
		return 0
	}
	if p.midLine || len(p.pending) >= acpStreamPaceFlushBytes {
		// The line that this cuts can be the end of a prompt.
		p.forgetPrompts()
		return 0
	}
	if p.checked == 0 {
		p.prompt = p.promptInterval > p.interval
	}
	for {
		newline := bytes.IndexByte(p.pending[p.checked:], '\n')
		if newline < 0 {
			break
		}
		wait, prompt := acpLineCanWait(p.pending[p.checked:p.checked+newline], p.prompted)
		if !wait {
			p.forgetPrompts()
			return 0
		}
		p.prompt = p.prompt && prompt
		if p.promptInterval > 0 {
			p.held = append(p.held, acpHeldLine{p.checked, now})
		}
		p.checked += newline + 1
	}
	if p.prompt && len(p.pending) >= acpStreamPromptFlushBytes {
		return 0
	}
	if !p.prompt || p.checked < len(p.pending) {
		return p.lastSentAt.Add(p.interval).Sub(now)
	}
	// The last moment in time at which the terminal's output can go out as well
	// (sharedTickAfter). There always is one. The other bound is for a wall
	// clock that was set back.
	latest := p.lastSentAt.Add(p.promptInterval)
	return min(latest.Truncate(p.promptInterval).Sub(now), latest.Sub(now))
}

// takeLocked empties the pending output. The app times what it receives, such
// as how long a tool ran, so every line says for how long it waited.
func (p *acpStreamPace) takeLocked(now time.Time) []byte {
	pending, held := p.pending, p.held
	p.emptyLocked()
	if len(held) == 0 || now.Sub(held[0].since) < acpHeldLineMinAge {
		return pending
	}
	out, sent := make([]byte, 0, len(pending)+len(held)*len(`"heldMs":100000,`)), 0
	for _, line := range held {
		if age := now.Sub(line.since); age >= acpHeldLineMinAge && pending[line.start] == '{' {
			out = append(out, pending[sent:line.start+1]...)
			out = fmt.Appendf(out, `"heldMs":%d,`, age.Milliseconds())
			sent = line.start + 1
		}
	}
	return append(out, pending[sent:]...)
}

// emptyLocked forgets the pending output and what is known about it.
func (p *acpStreamPace) emptyLocked() {
	p.pending, p.held, p.checked = nil, nil, 0
}

func (p *acpStreamPace) forgetPrompts() {
	p.prompted = nil
	p.epoch++
}

func (p *acpStreamPace) stopTimerLocked() {
	if p.timer != nil {
		p.timer.Stop()
		p.timer = nil
	}
}

// relayOutput sends bridge output to the client, now or with the next batch.
func (s *acpControlStream) relayOutput(data []byte) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.unacked += len(data)
	s.pace.pending = append(s.pace.pending, data...)
	wait := s.pace.waitLocked(time.Now())
	if wait > 0 {
		// The update that came last can be one that may not wait as long.
		s.pace.stopTimerLocked()
		s.pace.timer = time.AfterFunc(wait, s.flushOutput)
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()
	s.flushOutput()
}

// flushOutput sends everything that waits. sendMu keeps batches in order
// without holding mu while the client's queue is full.
func (s *acpControlStream) flushOutput() {
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	s.mu.Lock()
	s.pace.stopTimerLocked()
	if s.closed || len(s.pace.pending) == 0 {
		s.mu.Unlock()
		return
	}
	now, read := time.Now(), len(s.pace.pending)
	pending := s.pace.takeLocked(now)
	s.unacked += len(pending) - read
	s.pace.midLine = pending[len(pending)-1] != '\n'
	s.pace.lastSentAt = now
	s.askForPromptsLocked()
	s.mu.Unlock()
	for len(pending) > 0 {
		cut := len(pending)
		if cut > acpControlStreamChunkBytes {
			cut = utf8CompletePrefix(pending[:acpControlStreamChunkBytes])
		}
		s.client.send(controlResponse{
			Type:   "acp_stream_data",
			Stream: s.id,
			Data:   string(pending[:cut]),
			Bytes:  cut,
		})
		pending = pending[cut:]
	}
}

// acpControlStreamPrompts is replaced in tests.
var acpControlStreamPrompts = func(bridgeID string) []string {
	info, err := acpBridgeStatus(bridgeID)
	if err != nil {
		return nil
	}
	return info.PromptedSessionRefs
}

// askForPromptsLocked asks the bridge which sessions work on a prompt, once
// with each batch. An answer from before the last message that cannot wait is
// too old.
func (s *acpControlStream) askForPromptsLocked() {
	if s.pace.promptInterval <= s.pace.interval || s.pace.asking {
		return
	}
	s.pace.asking = true
	epoch := s.pace.epoch
	go func() {
		prompted := acpControlStreamPrompts(s.bridgeID)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.pace.asking = false
		if epoch == s.pace.epoch {
			s.pace.prompted = prompted
		}
	}()
}

func (s *acpControlStream) setPace(interval, promptInterval time.Duration) {
	s.mu.Lock()
	shorter := interval < s.pace.interval || promptInterval < s.pace.promptInterval
	s.pace.interval, s.pace.promptInterval = interval, promptInterval
	s.pace.forgetPrompts()
	s.askForPromptsLocked()
	s.mu.Unlock()
	if shorter {
		s.flushOutput()
	}
}

// paceAcpControlStreams sets how long transcript updates may wait on every
// stream of this client, including those it opens later.
func (c *controlClient) paceAcpControlStreams(request controlMessage) {
	interval, promptInterval := paceFromRequest(request.PaceMs), paceFromRequest(request.PromptPaceMs)
	c.acpStreamsMu.Lock()
	c.acpStreamPace, c.acpStreamPromptPace = interval, promptInterval
	streams := make([]*acpControlStream, 0, len(c.acpStreams))
	for _, stream := range c.acpStreams {
		streams = append(streams, stream)
	}
	c.acpStreamsMu.Unlock()
	for _, stream := range streams {
		stream.setPace(interval, promptInterval)
	}
}
