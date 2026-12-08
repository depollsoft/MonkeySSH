package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"sync"
	"sync/atomic"
	"time"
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
	writeSem chan struct{}
	w        io.Writer

	mu        sync.Mutex
	next      int
	pending   map[string]anyPending
	lateIDs   []string
	lateBytes int
	done      chan struct{}
}

// anyMaxLatePending and anyMaxLateBytes bound how many timed-out or cancelled
// requests keep a late-reply callback to record backend state changes without
// leaking memory.
const (
	anyMaxLatePending = 32
	anyMaxLateBytes   = 8 * 1024 * 1024
)

// anyPending is a request waiting for its answer.
type anyPending struct {
	reply chan anyFrame
	// first, when set, takes a successful result on the reading goroutine,
	// before any frame that follows the answer is handed over. late is true
	// when the caller already stopped waiting (cancelled or timed out).
	first func(result json.RawMessage, late bool)
	// onReply, when set, runs synchronously on the reading goroutine for both
	// result and error responses before any later frame is processed.
	onReply func(frame anyFrame)
	// bytes is the payload budget held while this entry stays as a late callback.
	bytes int
}

func newAnyConn(w io.Writer) *anyConn {
	sem := make(chan struct{}, 1)
	sem <- struct{}{}
	return &anyConn{writeSem: sem, w: w, pending: map[string]anyPending{}, done: make(chan struct{})}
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
	<-c.writeSem
	defer func() { c.writeSem <- struct{}{} }()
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

const (
	anyWriteQueued int32 = iota
	anyWriteCancelled
	anyWriteInProgress
	anyWriteSent
)

func (c *anyConn) writeCtx(ctx context.Context, frame map[string]any, state *atomic.Int32) error {
	frame["jsonrpc"] = "2.0"
	data, err := json.Marshal(frame)
	if err != nil {
		return err
	}
	select {
	case <-c.writeSem:
	case <-ctx.Done():
		return ctx.Err()
	}
	defer func() { c.writeSem <- struct{}{} }()
	if !state.CompareAndSwap(anyWriteQueued, anyWriteInProgress) {
		return ctx.Err()
	}
	data = append(data, '\n')
	if _, err := c.w.Write(data); err != nil {
		return err
	}
	state.Store(anyWriteSent)
	return nil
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

var (
	errAnyAgentStopped  = anyError(-32000, "The agent stopped.")
	errAnyLateResponded = anyError(-32800, "The request was cancelled after sending.")
)

// anyCallHandle awaits the response to a request already written by startCall.
type anyCallHandle struct {
	conn  *anyConn
	id    string
	reply chan anyFrame
}

func (h *anyCallHandle) wait() (json.RawMessage, *anyRPCError) {
	select {
	case frame := <-h.reply:
		if frame.Error != nil {
			return nil, frame.Error
		}
		return frame.Result, nil
	case <-h.conn.done:
		select {
		case frame := <-h.reply:
			if frame.Error != nil {
				return nil, frame.Error
			}
			return frame.Result, nil
		default:
		}
		h.conn.mu.Lock()
		delete(h.conn.pending, h.id)
		h.conn.mu.Unlock()
		return nil, errAnyAgentStopped
	}
}

// startCall acquires writeSem, runs beforeWrite (when set), registers a pending
// reply entry, and writes the request frame. When beforeWrite returns a non-nil
// error, nothing is registered or written. When onBlockedWrite is non-nil and
// ctx expires while Write is stalled, onBlockedWrite is called to close the
// stream so writeSem is released. If Write completes during the brief grace
// window after ctx expires, startCall returns the handle alongside
// errAnyLateResponded so the caller keeps tracking the in-flight request.
func (c *anyConn) startCall(
	ctx context.Context,
	method string,
	params any,
	beforeWrite func() *anyRPCError,
	onReply func(frame anyFrame),
	onBlockedWrite func(),
) (*anyCallHandle, *anyRPCError) {
	if ctx.Err() != nil {
		return nil, anyError(-32800, "The request was cancelled before it was sent.")
	}
	select {
	case <-c.writeSem:
	case <-ctx.Done():
		return nil, anyError(-32800, "The request was cancelled before it was sent.")
	case <-c.done:
		return nil, errAnyAgentStopped
	}
	if ctx.Err() != nil {
		c.writeSem <- struct{}{}
		return nil, anyError(-32800, "The request was cancelled before it was sent.")
	}
	if c.closed() {
		c.writeSem <- struct{}{}
		return nil, errAnyAgentStopped
	}
	if beforeWrite != nil {
		if failure := beforeWrite(); failure != nil {
			c.writeSem <- struct{}{}
			return nil, failure
		}
	}
	c.mu.Lock()
	select {
	case <-c.done:
		c.mu.Unlock()
		c.writeSem <- struct{}{}
		return nil, errAnyAgentStopped
	default:
	}
	c.next++
	id := fmt.Sprintf("monkeymux-any-%d", c.next)
	reply := make(chan anyFrame, 1)
	c.pending[id] = anyPending{reply: reply, onReply: onReply}
	c.mu.Unlock()

	forget := func() {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
	}

	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	})
	if err != nil {
		forget()
		c.writeSem <- struct{}{}
		return nil, anyError(-32603, "Failed to encode request.")
	}
	data = append(data, '\n')

	if onBlockedWrite == nil {
		_, err := c.w.Write(data)
		c.writeSem <- struct{}{}
		if err != nil {
			forget()
			return nil, errAnyAgentStopped
		}
		return &anyCallHandle{conn: c, id: id, reply: reply}, nil
	}

	writeDone := make(chan error, 1)
	go func() {
		defer func() { c.writeSem <- struct{}{} }()
		_, err := c.w.Write(data)
		writeDone <- err
	}()

	select {
	case err := <-writeDone:
		if err != nil {
			forget()
			return nil, errAnyAgentStopped
		}
		return &anyCallHandle{conn: c, id: id, reply: reply}, nil
	case <-c.done:
		forget()
		return nil, errAnyAgentStopped
	case <-ctx.Done():
		// Give an unblocked write a brief window to finish before closing the
		// stalled stream, matching callFirstOpts.
		timer := time.NewTimer(100 * time.Millisecond)
		select {
		case err := <-writeDone:
			timer.Stop()
			if err == nil {
				return &anyCallHandle{conn: c, id: id, reply: reply}, errAnyLateResponded
			}
			forget()
			return nil, errAnyAgentStopped
		case <-c.done:
			timer.Stop()
			forget()
			return nil, errAnyAgentStopped
		case <-timer.C:
		}
		select {
		case err := <-writeDone:
			if err == nil {
				return &anyCallHandle{conn: c, id: id, reply: reply}, errAnyLateResponded
			}
			forget()
			return nil, errAnyAgentStopped
		default:
		}
		forget()
		onBlockedWrite()
		return nil, anyError(-32800, "The request was cancelled while sending.")
	}
}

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
	var wrapped func(json.RawMessage, bool)
	if first != nil {
		wrapped = func(result json.RawMessage, _ bool) { first(result) }
	}
	return c.callFirstOpts(ctx, method, params, wrapped, 0, false, nil, nil)
}

// callFirstOpts sends a request whose write and wait both honor ctx. When
// keepLateFirst is true and ctx ends after the write completed, first stays
// registered (bounded by anyMaxLatePending and anyMaxLateBytes) so a late reply
// still runs it with late=true without sending another response to the caller.
// When onLate is non-nil, it wraps retainLate() so the caller can emit its
// cancellation response under the same ordering lock before any late callback
// publishes updates. If ctx ends while bytes are actively being written,
// onBlockedWrite is called to close the stalled stream.
func (c *anyConn) callFirstOpts(
	ctx context.Context,
	method string,
	params any,
	first func(result json.RawMessage, late bool),
	lateBytes int,
	keepLateFirst bool,
	onLate func(retain func() bool) bool,
	onBlockedWrite func(),
) (json.RawMessage, *anyRPCError) {
	if ctx.Err() != nil {
		return nil, anyError(-32800, "The request was cancelled before it was sent.")
	}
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
	bufferedReply := func() (json.RawMessage, *anyRPCError, bool) {
		select {
		case frame := <-reply:
			if frame.Error != nil {
				return nil, frame.Error, true
			}
			return frame.Result, nil, true
		default:
			return nil, nil, false
		}
	}
	retainLate := func() bool {
		c.mu.Lock()
		defer c.mu.Unlock()
		if _, ok := c.pending[id]; !ok {
			return false
		}
		if !keepLateFirst || first == nil || lateBytes > anyMaxLateBytes {
			delete(c.pending, id)
			return true
		}
		for len(c.lateIDs) > 0 && (len(c.lateIDs) >= anyMaxLatePending || c.lateBytes+lateBytes > anyMaxLateBytes) {
			evict := c.lateIDs[0]
			c.lateIDs = c.lateIDs[1:]
			if entry, exists := c.pending[evict]; exists && entry.reply == nil {
				c.lateBytes -= entry.bytes
				delete(c.pending, evict)
			}
		}
		c.pending[id] = anyPending{first: first, bytes: lateBytes}
		c.lateIDs = append(c.lateIDs, id)
		c.lateBytes += lateBytes
		return true
	}
	abandonAfterSend := func() (json.RawMessage, *anyRPCError) {
		if onLate != nil {
			if onLate(retainLate) {
				return nil, errAnyLateResponded
			}
		} else if retainLate() {
			return nil, anyError(-32000, "The agent did not answer in time.")
		}
		// The reply had already been popped from c.pending before retainLate locked c.mu.
		select {
		case frame := <-reply:
			if frame.Error != nil {
				return nil, frame.Error
			}
			return frame.Result, nil
		case <-c.done:
			if result, failure, ok := bufferedReply(); ok {
				return result, failure
			}
			return nil, errAnyAgentStopped
		}
	}
	payload := map[string]any{"id": id, "method": method, "params": params}
	if onBlockedWrite == nil {
		if err := c.write(payload); err != nil {
			if result, failure, ok := bufferedReply(); ok {
				return result, failure
			}
			forget()
			return nil, errAnyAgentStopped
		}
	} else {
		var writeState atomic.Int32
		writeDone := make(chan error, 1)
		go func() {
			writeDone <- c.writeCtx(ctx, payload, &writeState)
		}()
		select {
		case err := <-writeDone:
			if err != nil {
				if result, failure, ok := bufferedReply(); ok {
					return result, failure
				}
				forget()
				if ctx.Err() != nil {
					return nil, anyError(-32800, "The request was cancelled before it was sent.")
				}
				return nil, errAnyAgentStopped
			}
		case <-ctx.Done():
			if result, failure, ok := bufferedReply(); ok {
				return result, failure
			}
			if writeState.CompareAndSwap(anyWriteQueued, anyWriteCancelled) {
				// Won the CAS before writeCtx started writing; writeCtx will exit
				// without sending any bytes and without touching the stream.
				forget()
				return nil, anyError(-32800, "The request was cancelled before it was sent.")
			}
			if writeState.Load() == anyWriteSent {
				return abandonAfterSend()
			}
			// A fast reader can receive the frame and trigger cancellation
			// before writeCtx returns from Write and updates writeState. Give
			// an unblocked write a brief window to finish before closing the
			// stream as stalled.
			timer := time.NewTimer(100 * time.Millisecond)
			select {
			case err := <-writeDone:
				timer.Stop()
				if result, failure, ok := bufferedReply(); ok {
					return result, failure
				}
				if err == nil {
					return abandonAfterSend()
				}
				forget()
				return nil, errAnyAgentStopped
			case <-c.done:
				timer.Stop()
				if result, failure, ok := bufferedReply(); ok {
					return result, failure
				}
				forget()
				return nil, errAnyAgentStopped
			case <-timer.C:
			}
			if result, failure, ok := bufferedReply(); ok {
				return result, failure
			}
			if writeState.Load() == anyWriteSent {
				return abandonAfterSend()
			}
			forget()
			onBlockedWrite()
			return nil, anyError(-32800, "The request was cancelled while sending.")
		case <-c.done:
			if result, failure, ok := bufferedReply(); ok {
				return result, failure
			}
			forget()
			return nil, errAnyAgentStopped
		}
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
		if result, failure, ok := bufferedReply(); ok {
			return result, failure
		}
		forget()
		return nil, errAnyAgentStopped
	case <-ctx.Done():
		// If the reply already arrived while ctx ended, prefer it over cancelling.
		if result, failure, ok := bufferedReply(); ok {
			return result, failure
		}
		return abandonAfterSend()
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
						if waiting.reply == nil && waiting.bytes > 0 {
							c.lateBytes -= waiting.bytes
						}
						delete(c.pending, id)
						c.mu.Unlock()
					}
					if waiting.reply != nil || waiting.first != nil || waiting.onReply != nil {
						if waiting.first != nil && frame.Error == nil {
							waiting.first(frame.Result, waiting.reply == nil)
						}
						if waiting.onReply != nil {
							waiting.onReply(frame)
						}
						if waiting.reply != nil {
							waiting.reply <- frame
						}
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
	clear(c.pending)
	c.lateIDs = nil
	c.lateBytes = 0
	close(c.done)
	c.mu.Unlock()
}
