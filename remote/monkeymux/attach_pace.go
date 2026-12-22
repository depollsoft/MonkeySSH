package main

import (
	"time"
	"unicode/utf8"
)

// Attach pacing lets a client that nobody is touching receive its terminal in
// batches. A coding agent redraws its spinner 10 to 30 times a second for as
// long as it works, and each redraw would otherwise wake a phone's radio, CPU
// and display. The client says how long output may wait with paceMs in
// client_visibility: nothing while the user interacts, a fraction of a second
// while they only watch, minutes while the app is in the background.
//
// Most of that output is no news at all: the spinner turned and its counter
// advanced. Such redraws wait twelve times longer than anything new to read, which
// is what lets the radio sleep while an agent thinks (paced_screen.go).
//
// Pacing only ever delays bytes that nothing waits for. Terminal queries,
// writes someone awaits, bells and notices, a full batch and the user's own
// input all release the queue at once, in order, so programs and typing see no
// added latency.
const (
	attachPaceCapability = "output-pace-v1"
	// attachPaceMax bounds how long a client may ask output to wait.
	attachPaceMax = 5 * time.Minute
	// attachPaceFlushBytes releases a batch early once it holds this much. An
	// agent's redraws add up to tens of kilobytes a second, so a smaller limit
	// would cut the wait of a client in the background short.
	attachPaceFlushBytes = 512 * 1024
	// attachPaceInputGrace is how long output flows freely after user input,
	// so an echo never waits for the client's own report that it is back.
	attachPaceInputGrace = 3 * time.Second
	// A frame often spans several reads. A batch waits for output to settle
	// so that it does not leave half a frame on screen until the next one,
	// but never longer than attachPaceSettleMax.
	attachPaceSettle    = 12 * time.Millisecond
	attachPaceSettleMax = 60 * time.Millisecond
	// attachPaceUrgentTail is how long output flows freely after a release
	// that did not wait for it to settle. A bell or a query is often in the
	// middle of a frame, whose rest must not wait for the next batch.
	attachPaceUrgentTail = 100 * time.Millisecond
	// attachPaceAnimationFactor stretches the wait of output that only
	// animates what is already on the client's screen.
	attachPaceAnimationFactor = 12
	// controlActivitySlowPace is the pace from which a client's control
	// connection gets updates that only refresh a window's activity time
	// together, every controlActivitySlowInterval. The app shows a window as
	// running for 15 seconds after its last activity.
	controlActivitySlowPace     = time.Second
	controlActivitySlowInterval = 12 * time.Second
	// controlActivityQuietPace is the pace from which it gets none until the
	// user returns.
	controlActivityQuietPace = 5 * time.Second
	// sharedTickInterval is the wait from which batches go out on ticks that
	// all of a phone's connections share. Its radio stays powered for seconds
	// after each one, so together they cost as much as one of them.
	sharedTickInterval = 10 * time.Second
	// windowTitleUpdateMinInterval limits updates that only retitle a window.
	windowTitleUpdateMinInterval = 2 * time.Second
)

// attachPace is an attach client's pacing state, guarded by queueMu.
type attachPace struct {
	interval time.Duration
	// realtimeUntil suspends pacing after user input.
	realtimeUntil time.Time
	lastWriteAt   time.Time
	// batchDue is when the queued batch first became due; zero while it is not.
	batchDue      time.Time
	lastEnqueueAt time.Time
	// releasing counts the queued writes of a batch that became due: a large
	// batch is several writes, and none of them waits once the first one went.
	releasing int
	// urgent counts queued writes that something waits for.
	urgent int
	// alert is set while the queue holds a bell or a notice.
	alert  bool
	screen pacedScreenState
	wake   chan struct{}
}

func paceFromRequest(paceMs int) time.Duration {
	if paceMs <= 0 {
		return 0
	}
	return min(time.Duration(paceMs)*time.Millisecond, attachPaceMax)
}

// setPace applies how long this client lets output wait. Shortening it
// releases what is queued.
func (c *attachClient) setPace(interval time.Duration) {
	c.queueMu.Lock()
	if c.pace.interval <= 0 {
		// Live output is not compared, so what was last sent is unknown.
		c.pace.screen = pacedScreenState{}
	}
	c.pace.interval = interval
	c.queueMu.Unlock()
	c.wakePacedWriter()
}

// noteUserInput lets output flow freely for a moment.
func (c *attachClient) noteUserInput() {
	c.queueMu.Lock()
	paced := c.pace.interval > 0
	if paced {
		c.pace.realtimeUntil = time.Now().Add(attachPaceInputGrace)
	}
	c.queueMu.Unlock()
	if paced {
		c.wakePacedWriter()
	}
}

func (c *attachClient) noteWritten(now time.Time) {
	c.queueMu.Lock()
	c.pace.lastWriteAt = now
	c.queueMu.Unlock()
}

func (c *attachClient) wakePacedWriter() {
	select {
	case c.pace.wake <- struct{}{}:
	default:
	}
}

// noteQueuedLocked records a write just queued and reports whether a paced
// writer must look at the queue again.
func (p *attachPace) noteQueuedLocked(write attachWrite, queuedBytes int, now time.Time) bool {
	urgent := !attachWritesCanCoalesce(write)
	if urgent {
		p.urgent++
	}
	if p.interval <= 0 {
		return false
	}
	p.lastEnqueueAt = now
	wasAnimation := p.screen.animates
	if p.screen.noteQueued() {
		p.alert = true
	}
	return urgent || p.alert || queuedBytes >= attachPaceFlushBytes ||
		(wasAnimation && !p.screen.animates)
}

// noteDequeuedLocked records that the writer takes the first of queued writes.
func (p *attachPace) noteDequeuedLocked(write attachWrite, queued int) {
	if !attachWritesCanCoalesce(write) && p.urgent > 0 {
		p.urgent--
	}
	if p.releasing == 0 || p.releasing > queued {
		p.releasing = queued
	}
	p.releasing--
	if queued > 1 {
		return
	}
	if p.alert || !attachWritesCanCoalesce(write) {
		p.realtimeUntil = maxTime(p.realtimeUntil, time.Now().Add(attachPaceUrgentTail))
	}
	// Taken here rather than once written: what is queued meanwhile belongs to
	// the next batch.
	p.batchDue = time.Time{}
	p.alert = false
	p.screen.noteSent()
}

// waitLocked returns how long the queued output still has to wait.
func (p *attachPace) waitLocked(queuedBytes int, now time.Time) time.Duration {
	if p.interval <= 0 || p.releasing > 0 || p.urgent > 0 || p.alert ||
		queuedBytes >= attachPaceFlushBytes ||
		now.Before(p.realtimeUntil) {
		p.batchDue = time.Time{}
		return 0
	}
	wait := p.lastWriteAt.Add(p.interval).Sub(now)
	if p.screen.animates {
		interval := min(p.interval*attachPaceAnimationFactor, attachPaceMax)
		wait = p.lastWriteAt.Add(interval).Sub(now)
		if interval >= sharedTickInterval {
			// Bounded in case the wall clock was set back.
			wait = min(sharedTickAfter(p.lastWriteAt, interval).Sub(now), wait+interval/2)
		}
	}
	if wait > 0 {
		p.batchDue = time.Time{}
		return wait
	}
	if p.batchDue.IsZero() {
		p.batchDue = now
	}
	settled := p.lastEnqueueAt.Add(attachPaceSettle)
	if limit := p.batchDue.Add(attachPaceSettleMax); settled.After(limit) {
		settled = limit
	}
	return max(settled.Sub(now), 0)
}

// sharedTickAfter is the first multiple of interval on the wall clock that is
// at least half of it after t.
func sharedTickAfter(t time.Time, interval time.Duration) time.Time {
	return t.Add(interval / 2).Truncate(interval).Add(interval)
}

func maxTime(a, b time.Time) time.Time {
	if a.After(b) {
		return a
	}
	return b
}

// waitForPacedOutput waits until the queue may have become due.
func (c *attachClient) waitForPacedOutput(wait time.Duration) bool {
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-timer.C:
	case <-c.pace.wake:
	case <-c.done:
		return false
	}
	return true
}

// clientPaceState is the pace a control connection set for an attach client.
// It lives as long as that connection: without it nobody could tell the
// client to hurry again.
type clientPaceState struct {
	owner    *controlClient
	interval time.Duration
}

// setClientPaceLocked applies the pace owner asked for to the attach clients
// with id. Callers hold s.mu.
func (s *muxServer) setClientPaceLocked(id string, interval time.Duration, owner *controlClient) {
	if interval > 0 {
		if s.clientPaces == nil {
			s.clientPaces = map[string]clientPaceState{}
		}
		s.clientPaces[id] = clientPaceState{owner: owner, interval: interval}
	} else {
		delete(s.clientPaces, id)
	}
	for _, client := range s.attachClients {
		if client.id == id {
			client.setPace(interval)
		}
	}
	if owner == nil {
		return
	}
	owner.activityHeld = interval >= controlActivitySlowPace
	owner.activityQuiet = interval >= controlActivityQuietPace
	if !owner.activityHeld {
		s.sendSkippedActivityLocked(owner)
	} else if len(owner.skippedActivity) > 0 {
		s.scheduleSkippedActivityLocked(owner)
	}
}

// scheduleSkippedActivityLocked sends client's held activity at the next
// shared tick, unless it waits for the user's return.
func (s *muxServer) scheduleSkippedActivityLocked(client *controlClient) {
	if client.activityQuiet || client.activityScheduled {
		return
	}
	client.activityScheduled = true
	now := time.Now()
	due := now.Truncate(controlActivitySlowInterval).Add(controlActivitySlowInterval)
	time.AfterFunc(due.Sub(now), func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		client.activityScheduled = false
		if _, connected := s.controls[client]; connected && !client.activityQuiet && !s.closed {
			s.sendSkippedActivityLocked(client)
		}
	})
}

// releaseClientPacesLocked restores live output for the clients control paced.
func (s *muxServer) releaseClientPacesLocked(control *controlClient) {
	for id, state := range s.clientPaces {
		if state.owner == control {
			s.setClientPaceLocked(id, 0, nil)
		}
	}
}

// broadcastWindowRefreshLocked sends a window_updated that carries nothing but
// a new title or, with activityOnly, newer activity. A client that nobody is
// touching gets the latest activity of all windows together now and then,
// instead of one update for each window every few seconds. A client in the
// background gets both when the user returns.
func (s *muxServer) broadcastWindowRefreshLocked(window *muxWindow, activityOnly bool) {
	held := func(client *controlClient) bool {
		return client.activityQuiet || activityOnly && client.activityHeld
	}
	recipients := false
	for client := range s.controls {
		if client.conn == nil || client.deliveryOnly.Load() {
			continue
		}
		if held(client) {
			if client.skippedActivity == nil {
				client.skippedActivity = map[string]struct{}{}
			}
			client.skippedActivity[window.id] = struct{}{}
			s.scheduleSkippedActivityLocked(client)
			continue
		}
		recipients = true
	}
	if !recipients {
		return
	}
	frame, ok := encodeControlFrame(s.windowUpdatedLocked(window))
	if !ok {
		return
	}
	for client := range s.controls {
		if client.conn != nil && !client.deliveryOnly.Load() && !held(client) {
			client.enqueue(frame)
		}
	}
}

func (s *muxServer) sendSkippedActivityLocked(client *controlClient) {
	skipped := client.skippedActivity
	client.skippedActivity = nil
	for id := range skipped {
		window := s.windowByIDLocked(id)
		if window == nil || window.closed {
			continue
		}
		if frame, ok := encodeControlFrame(s.windowUpdatedLocked(window)); ok {
			client.enqueue(frame)
		}
	}
}

func (s *muxServer) windowUpdatedLocked(window *muxWindow) controlResponse {
	snapshot := s.snapshotLocked(window)
	return controlResponse{
		Type:          "window_updated",
		Session:       s.session,
		ServerID:      s.serverIDLocked(),
		OrderRevision: s.orderRevisionLocked(),
		StateRevision: s.bumpStateRevisionLocked(),
		Window:        &snapshot,
	}
}

// scheduleTitleUpdateLocked sends window's new title once wait has passed,
// unless another update carries it first.
func (s *muxServer) scheduleTitleUpdateLocked(window *muxWindow, wait time.Duration) {
	if window.titleUpdatePending {
		return
	}
	window.titleUpdatePending = true
	time.AfterFunc(wait, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		pending := window.titleUpdatePending
		window.titleUpdatePending = false
		if !pending || s.closed || window.closed || s.windowByIDLocked(window.id) != window {
			return
		}
		window.lastBroadcast = time.Now()
		s.broadcastWindowRefreshLocked(window, false)
	})
}

// steadyTitle replaces a leading spinner glyph with one fixed glyph. Agents
// animate their title several times a second while they work; only the change
// between working and not working is news.
func steadyTitle(title string) string {
	glyph, size := utf8.DecodeRuneInString(title)
	if isTitleSpinnerGlyph(glyph) {
		return "⠋" + title[size:]
	}
	return title
}

func isTitleSpinnerGlyph(glyph rune) bool {
	switch {
	case glyph >= 0x2800 && glyph <= 0x28ff: // Braille dots, blank included
		return true
	case glyph >= 0x25d0 && glyph <= 0x25d7: // ◐◑◒◓ and half circles
		return true
	case glyph >= 0x25dc && glyph <= 0x25e1, // ◜◝◞◟◠◡
		glyph >= 0x25f0 && glyph <= 0x25f7: // ◴◵◶◷ and quadrant squares
		return true
	default:
		return false
	}
}

// isWorkingTitle reports whether the window's title shows a spinner.
func isWorkingTitle(identity windowBroadcastIdentity) bool {
	glyph, _ := utf8.DecodeRuneInString(identity.paneTitle)
	return isTitleSpinnerGlyph(glyph)
}

// withoutTitles is the identity apart from the window's titles.
func (i windowBroadcastIdentity) withoutTitles() windowBroadcastIdentity {
	i.paneTitle = ""
	i.agentSessionTitle = ""
	return i
}
