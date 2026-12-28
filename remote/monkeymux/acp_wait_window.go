package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"runtime"
	"slices"
	"sync/atomic"
	"time"
)

// acpBridgeHostInterrupted reports that this server was told to end and is about
// to close. Its chats stop then too, which must not look as if each had ended by
// itself.
var acpBridgeHostInterrupted atomic.Bool

// acpWaitInterruptGrace is how long the window of an ended chat stays. When the
// system stops, it signals every process, and an agent or an older server that
// hosts the chat can end before this server has seen its own signal.
var acpWaitInterruptGrace = 100 * time.Millisecond

// acpWaitWindow is the terminal and the process of a native chat window. The
// window needs neither for real: it shows three lines and closes when the chat
// ends. So the server runs the window's `acp wait` itself, instead of a helper
// process in a pseudo terminal for every chat. The chat may still run in
// another, older server, so it is watched over its socket either way.
type acpWaitWindow struct {
	*io.PipeReader
	output *io.PipeWriter
	ctx    context.Context
	end    context.CancelFunc
	grace  time.Duration
}

// acpWaitWindowBridgeID returns the bridge whose window runs only `acp wait`,
// or "".
func acpWaitWindowBridgeID(options createWindowOptions) string {
	id := options.nativeAcpBridgeID
	if !validAcpBridgeID(id) || len(options.args) != 4 ||
		!slices.Equal(options.args[1:], []string{"acp", "wait", id}) {
		return ""
	}
	return id
}

func newAcpWaitWindow() *acpWaitWindow {
	w := &acpWaitWindow{grace: acpWaitInterruptGrace}
	w.PipeReader, w.output = io.Pipe()
	w.ctx, w.end = context.WithCancel(context.Background())
	return w
}

// run shows the window's text and closes the window's terminal when the chat
// has ended. Text is handed straight to the window's reader, so all of it has
// arrived by then.
func (w *acpWaitWindow) run(id string) {
	defer w.Close()
	ticker := time.NewTicker(acpWaitPollInterval)
	defer ticker.Stop()
	status := acpWaitStatus(w.ctx)
	err := waitForAcpBridge(id, func(id string) (acpBridgeInfo, error) {
		info, err := status(id)
		if w.ctx.Err() != nil {
			// Nobody waits any more. Any ended state returns from the loop.
			return acpBridgeInfo{State: "stopped"}, nil
		}
		return info, err
	}, ticker.C, w.output)
	if err != nil {
		fmt.Fprintf(w.output, "monkeymux: %v\r\n", err)
	}
	select {
	case <-w.ctx.Done():
	case <-time.After(w.grace):
	}
	if acpBridgeHostInterrupted.Load() {
		// The server closes the window in a moment. Until then the chat
		// belongs to the workspace that is saved for the next start.
		<-w.ctx.Done()
	}
}

// Write takes what is typed into the window. Ctrl+C ends the wait, and with it
// the window, as it did for a helper process. On Windows it never reached that
// process, because the server starts in a process group of its own.
func (w *acpWaitWindow) Write(data []byte) (int, error) {
	if w.ctx.Err() != nil {
		return 0, io.ErrClosedPipe
	}
	if runtime.GOOS != "windows" && bytes.IndexByte(data, 0x03) >= 0 {
		_ = w.Close()
	}
	return len(data), nil
}

func (w *acpWaitWindow) Close() error {
	w.end()
	return w.output.Close()
}

func (w *acpWaitWindow) Resize(int, int) error { return nil }

// Pid is 0: there is no process to inspect, signal or kill.
func (w *acpWaitWindow) Pid() int { return 0 }

func (w *acpWaitWindow) Wait() error {
	<-w.ctx.Done()
	return nil
}

func (w *acpWaitWindow) Hangup() { _ = w.Close() }
func (w *acpWaitWindow) Kill()   { _ = w.Close() }
