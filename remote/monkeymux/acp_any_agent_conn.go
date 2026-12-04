package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"sync"
)

// anyFrame is one JSON-RPC message of an ACP stream.
type anyFrame struct {
	ID     json.RawMessage `json:"id,omitempty"`
	Method string          `json:"method,omitempty"`
	Params json.RawMessage `json:"params,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  *anyRPCError    `json:"error,omitempty"`
}

func (f anyFrame) hasID() bool {
	return len(f.ID) > 0 && string(f.ID) != "null"
}

type anyRPCError struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data,omitempty"`
}

func anyError(code int, format string, args ...any) *anyRPCError {
	return &anyRPCError{Code: code, Message: fmt.Sprintf(format, args...)}
}

// anyConn is one end of a newline-delimited JSON-RPC stream: the client the
// any-agent router answers, or an agent it drives.
type anyConn struct {
	writeMu sync.Mutex
	w       io.Writer

	mu      sync.Mutex
	next    int
	pending map[string]anyPending
	done    chan struct{}
}

// anyPending is a request waiting for its answer.
type anyPending struct {
	reply chan anyFrame
	// first, when set, takes a successful result on the reading goroutine,
	// before any frame that follows the answer is handed over.
	first func(result json.RawMessage)
}

func newAnyConn(w io.Writer) *anyConn {
	return &anyConn{w: w, pending: map[string]anyPending{}, done: make(chan struct{})}
}

func (c *anyConn) closed() bool {
	select {
	case <-c.done:
		return true
	default:
		return false
	}
}

func (c *anyConn) writeRaw(data []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if _, err := c.w.Write(data); err != nil {
		return err
	}
	_, err := c.w.Write([]byte{'\n'})
	return err
}

func (c *anyConn) write(frame map[string]any) error {
	frame["jsonrpc"] = "2.0"
	data, err := json.Marshal(frame)
	if err != nil {
		return err
	}
	return c.writeRaw(data)
}

func (c *anyConn) notify(method string, params any) {
	_ = c.write(map[string]any{"method": method, "params": params})
}

func (c *anyConn) respond(id json.RawMessage, result any, failure *anyRPCError) {
	if failure != nil {
		_ = c.write(map[string]any{"id": id, "error": failure})
		return
	}
	if result == nil {
		result = struct{}{}
	}
	_ = c.write(map[string]any{"id": id, "result": result})
}

var errAnyAgentStopped = anyError(-32000, "The agent stopped.")

// call sends a request and waits for its answer, the end of the stream or
// ctx, whichever comes first.
func (c *anyConn) call(ctx context.Context, method string, params any) (json.RawMessage, *anyRPCError) {
	return c.callFirst(ctx, method, params, nil)
}

// callFirst is call with a function that takes the result before the frames
// that follow it are read, for an answer those frames depend on.
func (c *anyConn) callFirst(
	ctx context.Context,
	method string,
	params any,
	first func(result json.RawMessage),
) (json.RawMessage, *anyRPCError) {
	c.mu.Lock()
	select {
	case <-c.done:
		c.mu.Unlock()
		return nil, errAnyAgentStopped
	default:
	}
	c.next++
	id := fmt.Sprintf("monkeymux-any-%d", c.next)
	reply := make(chan anyFrame, 1)
	c.pending[id] = anyPending{reply: reply, first: first}
	c.mu.Unlock()
	forget := func() {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
	}
	if err := c.write(map[string]any{"id": id, "method": method, "params": params}); err != nil {
		forget()
		return nil, errAnyAgentStopped
	}
	select {
	case frame := <-reply:
		if frame.Error != nil {
			return nil, frame.Error
		}
		return frame.Result, nil
	case <-c.done:
		// If the agent wrote its reply and immediately closed stdout, both
		// channels can be ready; prefer the buffered reply over EOF.
		select {
		case frame := <-reply:
			if frame.Error != nil {
				return nil, frame.Error
			}
			return frame.Result, nil
		default:
		}
		forget()
		return nil, errAnyAgentStopped
	case <-ctx.Done():
		forget()
		return nil, anyError(-32000, "The agent did not answer in time.")
	}
}

// read dispatches the stream until it ends. Requests, notifications and
// answers to requests call did not make are handed over in order, on this
// goroutine.
func (c *anyConn) read(
	r io.Reader,
	onRequest func(frame anyFrame, raw []byte),
	onNotify func(frame anyFrame, raw []byte),
	onReply func(frame anyFrame),
) {
	reader := bufio.NewReaderSize(r, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if line = bytes.TrimSpace(line); len(line) > 0 {
			var frame anyFrame
			if json.Unmarshal(line, &frame) == nil {
				switch {
				case frame.Method != "" && frame.hasID():
					onRequest(frame, line)
				case frame.Method != "":
					onNotify(frame, line)
				case frame.hasID():
					// An answer to a request this end did not make itself was
					// passed on for the other side.
					var id string
					var waiting anyPending
					if json.Unmarshal(frame.ID, &id) == nil {
						c.mu.Lock()
						waiting = c.pending[id]
						delete(c.pending, id)
						c.mu.Unlock()
					}
					if waiting.reply != nil {
						if waiting.first != nil && frame.Error == nil {
							waiting.first(frame.Result)
						}
						waiting.reply <- frame
					} else if onReply != nil {
						onReply(frame)
					}
				}
			}
		}
		if err != nil {
			break
		}
	}
	c.mu.Lock()
	close(c.done)
	c.mu.Unlock()
}
