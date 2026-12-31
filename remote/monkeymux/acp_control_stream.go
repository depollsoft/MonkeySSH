package main

import (
	"errors"
	"net"
	"sync"
	"unicode/utf8"
)

// The app attaches native chats to their bridges over the workspace control
// connection it already holds, instead of opening an SSH channel per chat.
// The server dials the bridge socket and relays its bytes as tagged control
// frames. Each stream has its own flow-control window, so a large replay can
// neither starve window events nor grow the control queue past its limit.
const (
	acpControlStreamCapability = "acp-stream-v1"
	// acpControlStreamWindowBytes bounds the bytes a stream may have sent that
	// the client has not acknowledged.
	acpControlStreamWindowBytes = 512 * 1024
	// acpControlStreamChunkBytes keeps each frame small enough to be written
	// well within clientStallTimeout on a slow link.
	acpControlStreamChunkBytes = 32 * 1024
	// acpControlStreamInputMaxBytes bounds client input waiting for a bridge
	// that has stopped reading.
	acpControlStreamInputMaxBytes = 32 * 1024 * 1024
	acpControlStreamMaxPerClient  = 32
	acpControlStreamIDMaxBytes    = 64
)

var (
	errAcpControlStreamInvalid   = errors.New("invalid ACP stream request")
	errAcpControlStreamDuplicate = errors.New("ACP stream already open")
	errAcpControlStreamLimit     = errors.New("too many ACP streams")
	errAcpControlStreamBridge    = errors.New("ACP bridge is not running")
	errAcpControlStreamOverflow  = errors.New("ACP stream input overflowed")
)

type acpControlStream struct {
	id       string
	bridgeID string
	client   *controlClient

	mu         sync.Mutex
	cond       *sync.Cond
	conn       net.Conn
	closed     bool
	unacked    int
	input      [][]byte
	inputBytes int
	pace       acpStreamPace

	// sendMu is held while output is taken and sent; see flushOutput.
	sendMu sync.Mutex
}

func validAcpControlStreamID(id string) bool {
	if id == "" || len(id) > acpControlStreamIDMaxBytes {
		return false
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (c < '0' || c > '9') &&
			c != '-' && c != '_' {
			return false
		}
	}
	return true
}

// openAcpControlStream reserves the stream id at once, so a duplicate or an
// open past the limit fails in request order, then dials the bridge without
// blocking the control read loop.
func (c *controlClient) openAcpControlStream(request controlMessage) {
	if !validAcpControlStreamID(request.Stream) || !validAcpBridgeID(request.BridgeID) {
		c.sendError(request, errAcpControlStreamInvalid)
		return
	}
	stream := &acpControlStream{id: request.Stream, bridgeID: request.BridgeID, client: c}
	stream.cond = sync.NewCond(&stream.mu)
	c.acpStreamsMu.Lock()
	stream.pace.interval, stream.pace.promptInterval = c.acpStreamPace, c.acpStreamPromptPace
	switch {
	case c.acpStreamsClosed:
		c.acpStreamsMu.Unlock()
		return
	case c.acpStreams[request.Stream] != nil:
		c.acpStreamsMu.Unlock()
		c.sendError(request, errAcpControlStreamDuplicate)
		return
	case len(c.acpStreams) >= acpControlStreamMaxPerClient:
		c.acpStreamsMu.Unlock()
		c.sendError(request, errAcpControlStreamLimit)
		return
	}
	if c.acpStreams == nil {
		c.acpStreams = map[string]*acpControlStream{}
	}
	c.acpStreams[request.Stream] = stream
	c.acpStreamsMu.Unlock()

	go func() {
		conn, err := dialAcpControlStreamBridge(request.BridgeID)
		if err != nil {
			c.removeAcpControlStream(stream)
			stream.close()
			c.sendError(request, errAcpControlStreamBridge)
			return
		}
		stream.mu.Lock()
		if stream.closed {
			stream.mu.Unlock()
			_ = conn.Close()
			return
		}
		stream.conn = conn
		stream.mu.Unlock()
		// The reply goes out before any data frame, because the reader starts
		// only after it is queued.
		c.send(controlResponse{
			ID:     request.ID,
			Type:   "acp_stream_opened",
			Status: "ok",
			Stream: stream.id,
		})
		go stream.writeLoop(conn)
		go stream.readLoop(conn)
	}()
}

// dialAcpControlStreamBridge is replaced in tests.
var dialAcpControlStreamBridge = dialAcpBridge

func (c *controlClient) acpControlStream(id string) *acpControlStream {
	c.acpStreamsMu.Lock()
	defer c.acpStreamsMu.Unlock()
	return c.acpStreams[id]
}

func (c *controlClient) removeAcpControlStream(stream *acpControlStream) bool {
	c.acpStreamsMu.Lock()
	defer c.acpStreamsMu.Unlock()
	if c.acpStreams[stream.id] != stream {
		return false
	}
	delete(c.acpStreams, stream.id)
	return true
}

func (c *controlClient) writeAcpControlStream(request controlMessage) {
	stream := c.acpControlStream(request.Stream)
	if stream == nil || request.Data == "" {
		return
	}
	if !stream.queueInput([]byte(request.Data)) {
		stream.fail(errAcpControlStreamOverflow)
	}
}

func (c *controlClient) ackAcpControlStream(request controlMessage) {
	stream := c.acpControlStream(request.Stream)
	if stream == nil || request.Bytes <= 0 {
		return
	}
	stream.mu.Lock()
	stream.unacked -= request.Bytes
	if stream.unacked < 0 {
		stream.unacked = 0
	}
	stream.cond.Broadcast()
	stream.mu.Unlock()
}

// closeAcpControlStream is the client's own close, so no closed frame follows.
func (c *controlClient) closeAcpControlStream(request controlMessage) {
	stream := c.acpControlStream(request.Stream)
	if stream == nil {
		return
	}
	c.removeAcpControlStream(stream)
	stream.close()
}

// closeAcpControlStreams ends every stream when the control connection goes.
func (c *controlClient) closeAcpControlStreams() {
	c.acpStreamsMu.Lock()
	streams := make([]*acpControlStream, 0, len(c.acpStreams))
	for _, stream := range c.acpStreams {
		streams = append(streams, stream)
	}
	c.acpStreams = nil
	c.acpStreamsClosed = true
	c.acpStreamsMu.Unlock()
	for _, stream := range streams {
		stream.close()
	}
}

func (s *acpControlStream) queueInput(data []byte) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return true
	}
	if s.inputBytes+len(data) > acpControlStreamInputMaxBytes {
		return false
	}
	s.input = append(s.input, data)
	s.inputBytes += len(data)
	s.cond.Broadcast()
	return true
}

func (s *acpControlStream) writeLoop(conn net.Conn) {
	for {
		s.mu.Lock()
		for !s.closed && len(s.input) == 0 {
			s.cond.Wait()
		}
		if s.closed {
			s.mu.Unlock()
			return
		}
		data := s.input[0]
		s.input[0] = nil
		s.input = s.input[1:]
		s.inputBytes -= len(data)
		s.mu.Unlock()
		// A bridge that stops reading blocks only this stream; closing the
		// stream closes conn and ends the write.
		if err := writeConnection(conn, data); err != nil {
			s.fail(err)
			return
		}
	}
}

func (s *acpControlStream) readLoop(conn net.Conn) {
	buffer := make([]byte, acpControlStreamChunkBytes)
	carried := 0
	for {
		s.mu.Lock()
		for !s.closed && s.unacked >= acpControlStreamWindowBytes {
			s.cond.Wait()
		}
		closed := s.closed
		s.mu.Unlock()
		if closed {
			return
		}
		n, err := conn.Read(buffer[carried:])
		total := carried + n
		cut := total
		if err == nil {
			cut = utf8CompletePrefix(buffer[:total])
		}
		if cut > 0 {
			s.relayOutput(buffer[:cut])
		}
		carried = copy(buffer, buffer[cut:total])
		if err != nil {
			s.fail(nil)
			return
		}
	}
}

// fail ends a stream the client did not close and tells the client. Both
// relay loops can fail at once, and either may close the stream first, so the
// one call that removes it is the one that reports it.
func (s *acpControlStream) fail(err error) {
	s.flushOutput()
	removed := s.client.removeAcpControlStream(s)
	s.close()
	if !removed {
		return
	}
	response := controlResponse{Type: "acp_stream_closed", Stream: s.id}
	if err != nil {
		response.Error = err.Error()
	}
	s.client.send(response)
}

// close reports whether this call closed the stream.
func (s *acpControlStream) close() bool {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return false
	}
	s.closed = true
	conn := s.conn
	s.input = nil
	s.inputBytes = 0
	s.pace.stopTimerLocked()
	s.pace.emptyLocked()
	s.cond.Broadcast()
	s.mu.Unlock()
	if conn != nil {
		_ = conn.Close()
	}
	return true
}

// utf8CompletePrefix returns how much of data ends on a rune boundary, so a
// chunk never splits an encoded character. Invalid bytes count as complete;
// JSON encoding replaces them either way.
func utf8CompletePrefix(data []byte) int {
	end := len(data)
	for i := end - 1; i >= 0 && i >= end-utf8.UTFMax; i-- {
		if !utf8.RuneStart(data[i]) {
			continue
		}
		if !utf8.FullRune(data[i:end]) {
			return i
		}
		return end
	}
	return end
}
