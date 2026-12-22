package main

import (
	"bytes"
	"encoding/json"
	"time"
)

// A chat reply arrives as one small update for every few words. Like terminal
// output (attach_pace.go), these updates are sent in batches while the app is
// in the background, so that a long reply does not keep the phone's radio and
// CPU awake. The client sets the pace of its streams with acp_stream_pace.
//
// Only updates that add to a transcript wait. Replies, permission requests and
// every other message go out at once, behind the updates that came first.

// acpStreamPace is a stream's pacing state, guarded by the stream's mu.
type acpStreamPace struct {
	interval time.Duration
	pending  []byte
	// checked is how much of pending is known to be able to wait.
	checked int
	// midLine reports that the last frame ended inside a line, whose rest
	// cannot be classified any more.
	midLine    bool
	lastSentAt time.Time
	timer      *time.Timer
}

// acpStreamPaceFlushBytes releases a batch early once it holds this much,
// well before the client's credit (acpControlStreamWindow) runs out.
const acpStreamPaceFlushBytes = 128 * 1024

// acpPacedFrame is the part of a bridge frame (acpWireMessage) that says
// whether the agent's message in it is a session update, and of which kind.
type acpPacedFrame struct {
	Type string `json:"type"`
	Data struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params struct {
			Update struct {
				Kind string `json:"sessionUpdate"`
			} `json:"update"`
		} `json:"params"`
	} `json:"data"`
}

// acpLineCanWait reports whether a bridge frame only adds to a transcript.
func acpLineCanWait(line []byte) bool {
	var frame acpPacedFrame
	if json.Unmarshal(line, &frame) != nil || frame.Type != "output" ||
		len(frame.Data.ID) > 0 || frame.Data.Method != "session/update" {
		return false
	}
	switch frame.Data.Params.Update.Kind {
	case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk",
		"tool_call_update", "tool_call_content_chunk", "terminal_output_chunk",
		"session_message_chunk", "compaction_summary_chunk", "usage_update":
		return true
	default:
		return false
	}
}

// waitLocked returns how long pending output may still wait.
func (p *acpStreamPace) waitLocked(now time.Time) time.Duration {
	if p.interval <= 0 || p.midLine || len(p.pending) >= acpStreamPaceFlushBytes {
		return 0
	}
	for {
		newline := bytes.IndexByte(p.pending[p.checked:], '\n')
		if newline < 0 {
			break
		}
		if !acpLineCanWait(p.pending[p.checked : p.checked+newline]) {
			return 0
		}
		p.checked += newline + 1
	}
	return p.lastSentAt.Add(p.interval).Sub(now)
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
	s.unacked += len(data)
	s.pace.pending = append(s.pace.pending, data...)
	wait := s.pace.waitLocked(time.Now())
	if wait > 0 {
		if s.pace.timer == nil {
			s.pace.timer = time.AfterFunc(wait, s.flushOutput)
		}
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
	pending := s.pace.pending
	s.pace.pending = nil
	s.pace.checked = 0
	if s.closed || len(pending) == 0 {
		s.mu.Unlock()
		return
	}
	s.pace.midLine = pending[len(pending)-1] != '\n'
	s.pace.lastSentAt = time.Now()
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

func (s *acpControlStream) setPace(interval time.Duration) {
	s.mu.Lock()
	shorter := interval < s.pace.interval
	s.pace.interval = interval
	s.mu.Unlock()
	if shorter {
		s.flushOutput()
	}
}

// paceAcpControlStreams sets how long transcript updates may wait on every
// stream of this client, including those it opens later.
func (c *controlClient) paceAcpControlStreams(request controlMessage) {
	interval := paceFromRequest(request.PaceMs)
	c.acpStreamsMu.Lock()
	c.acpStreamPace = interval
	streams := make([]*acpControlStream, 0, len(c.acpStreams))
	for _, stream := range c.acpStreams {
		streams = append(streams, stream)
	}
	c.acpStreamsMu.Unlock()
	for _, stream := range streams {
		stream.setPace(interval)
	}
}
