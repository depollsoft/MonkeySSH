package main

import (
	"fmt"
	"os"
	"slices"
	"time"
)

// While the app is in the background nobody sees the terminal, but a working
// agent redraws it all the time. Those redraws add up to hundreds of kilobytes
// a minute, which the phone receives for nothing or, once it suspends the app,
// has to work through before it shows anything new.
//
// The queue of such a client stays one stream of output in order. Only a
// stretch at its end that does nothing but draw is replaced by a catch-up
// (vtscreen_catchup.go), and again as more is drawn. Whatever releases the
// queue finds it complete, so nothing else has to know: not the client's
// return, nor typing, a bell or a window switch.
const (
	// awayOutputPace is the shortest pace of an app in the background.
	awayOutputPace = time.Minute
	// awayOutputMinBytes is what a queue holds before a stretch is replaced:
	// as much as a window switch may send, so a short absence costs nothing.
	awayOutputMinBytes = windowReplayLimitBytes
	// awayOutputStepBytes is how much more is drawn before the next catch-up.
	awayOutputStepBytes = 8 * 1024
	// awayOutputMaxLines ends a stretch long before the lines that scrolled
	// off leave the model's scrollback, which keeps vtScrollbackLimit.
	awayOutputMaxLines = vtScrollbackLimit / 2
	// awayOutputDisableEnv set to 0 in the server's environment sends every
	// redraw.
	awayOutputDisableEnv = "MONKEYMUX_SHORTEN_AWAY_OUTPUT"
)

// awayStretch is the output at the end of a client's queue that a catch-up can
// stand in for. It is part of attachPace and guarded by queueMu.
type awayStretch struct {
	// mark is the screen the client has once it read the queue up to from,
	// or nil without a stretch.
	mark *vtMark
	from int
	// bytes is the size of the stretch, and caughtUp that of the last
	// catch-up made for it.
	bytes, caughtUp int
}

// noteDequeued follows the writer taking the first queued write.
func (a *awayStretch) noteDequeued() {
	if a.from == 0 {
		*a = awayStretch{}
	} else {
		a.from--
	}
}

// shortenAwayOutputLocked runs once the clients have been queued a read of
// window's output, written bytes of it each. Everything the screen model has
// read is then in their queues, but for the start of a sequence that the read
// ends in. Callers hold s.mu.
func (s *muxServer) shortenAwayOutputLocked(window *muxWindow, written int) {
	for _, client := range s.attachClients {
		if !s.keepsAwayOutput && !s.shortenClientLocked(client, window, written) {
			// For good: every redraw is better than a wrong screen or none.
			s.keepsAwayOutput = true
			fmt.Fprintln(os.Stderr, "monkeymux: a catch-up failed its check, so apps in the background get every redraw from now on")
		}
	}
}

// shortenClientLocked does it for one client, and reports false if that went
// wrong. The queue is then as it was: a mistake here must cost no more than
// the redraws it would have saved.
func (s *muxServer) shortenClientLocked(client *attachClient, window *muxWindow, written int) (ok bool) {
	client.queueMu.Lock()
	defer client.queueMu.Unlock()
	defer func() {
		if recover() != nil || !ok {
			client.pace.stretch, ok = awayStretch{}, false
		}
	}()
	// The queue of a closed client is emptied without its stretch.
	if client.queueClosed || client.pace.interval < awayOutputPace || s.activeID != window.id || window.redrawForwardingPaused {
		return true
	}
	client.pace.stretch.bytes += written
	screen := window.screenLocked()
	width, height := screen.Size()
	if len(window.secondaryQueryCarry) > 0 ||
		!client.clipViewport && (client.width != width || client.height != height) {
		return true
	}
	return client.shortenLocked(screen)
}

// shortenLocked replaces the end of the queue by a catch-up when that is worth
// it, and reports false for a catch-up that does not end on the screen it was
// made from. Callers hold queueMu.
func (c *attachClient) shortenLocked(screen *terminalScreen) bool {
	stretch := &c.pace.stretch
	bytes := 0
	extends := stretch.from <= len(c.queue) && screen.Follows(stretch.mark)
	if extends {
		for _, write := range c.queue[stretch.from:] {
			bytes += len(write.data)
			// Someone waits for the others.
			extends = extends && attachWritesCanCoalesce(write)
		}
	}
	// Anything else that was queued meanwhile, such as a replay, stays.
	if !extends || bytes != stretch.bytes {
		c.startStretchLocked(screen)
		return true
	}
	full := screen.ScrolledSince(stretch.mark) >= awayOutputMaxLines
	if !full && (c.queuedBytes < awayOutputMinBytes || bytes < 2*stretch.caughtUp+awayOutputStepBytes) ||
		!screen.Paintable() {
		return true
	}
	catchUp, ok := screen.CatchUp(stretch.mark)
	if ok && len(catchUp) < bytes {
		if !screen.Reaches(stretch.mark, catchUp) {
			return false
		}
		dropped := c.queue[stretch.from:]
		for _, write := range dropped {
			c.queuedBytes -= write.reservedBytes
		}
		clear(dropped)
		c.queue = append(c.queue[:stretch.from], attachWrite{data: catchUp, reservedBytes: len(catchUp)})
		c.queuedBytes += len(catchUp)
		stretch.bytes = len(catchUp)
	}
	stretch.caughtUp = len(catchUp)
	if !ok || full {
		c.startStretchLocked(screen)
	}
	return true
}

// startStretchLocked keeps the queue as it is and starts a stretch behind it.
func (c *attachClient) startStretchLocked(screen *terminalScreen) {
	// The last stretch kept its output apart from what was queued before it.
	if at := c.pace.stretch.from; at > 0 && at < len(c.queue) {
		last, next := &c.queue[at-1], c.queue[at]
		if attachWritesCanCoalesce(*last) && attachWritesCanCoalesce(next) &&
			len(last.data)+len(next.data) <= attachWriteChunkBytes {
			last.data = append(last.data, next.data...)
			last.reservedBytes += next.reservedBytes
			c.queue = slices.Delete(c.queue, at, at+1)
		}
	}
	c.pace.stretch = awayStretch{}
	if mark := screen.Mark(); mark != nil {
		c.pace.stretch = awayStretch{mark: mark, from: len(c.queue)}
	}
}
