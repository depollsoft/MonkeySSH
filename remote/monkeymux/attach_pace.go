package main

import (
	"reflect"
	"time"
)

// Attach pacing lets a client whose terminal nobody can see receive it in
// batches. A coding agent redraws its spinner 10 to 30 times a second for as
// long as it works, and each redraw would otherwise wake a phone's radio and
// CPU for nothing. The client says how long output may wait with paceMs in
// client_visibility: nothing while the terminal is on screen, touched or not,
// a second while another screen covers it, minutes while the app is in the
// background.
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
	// animates what is already on the client's screen, for a pace of at least
	// attachPaceAnimationMin. A shorter one is for output that is on screen at a
	// reduced size, where animations must keep moving.
	attachPaceAnimationFactor = 12
	attachPaceAnimationMin    = time.Second
	// sharedTickInterval is the wait from which batches go out on ticks that
	// all of a phone's connections share. Its radio stays powered for seconds
	// after each one, so together they cost as much as one of them.
	sharedTickInterval = 10 * time.Second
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
	if p.screen.animates && p.interval >= attachPaceAnimationMin {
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
}

// setClientRefreshesLocked says which updates that only refresh a window the
// client's app shows: none while it is away, and with titlesHidden only those
// of the active window. Those of titleHiddenID come now and then (titleHold).
// Callers hold s.mu.
func (s *muxServer) setClientRefreshesLocked(client *controlClient, away, titlesHidden bool, titleHiddenID string) {
	if client == nil {
		return
	}
	client.away = away
	client.titlesHidden = titlesHidden
	if client.titleHold.windowID != titleHiddenID {
		client.titleHold.windowID = titleHiddenID
		client.titleHold.sent = nil
	}
	s.sendSkippedRefreshesLocked(client)
}

// titleHold thins out the updates of a window whose title the client's app
// does not show, although the window is active. Agents change their title up
// to ten times a second. One that differs from what the client has only in its
// title and activity waits while the activity that the client knows is less
// than windowActivityUpdateInterval ago. The latest is always sent then, or the
// app would take a working agent for idle.
type titleHold struct {
	windowID string
	// sent is the window as the client last got it.
	sent *windowSnapshot
	// due is when the activity in sent gets too old, and timer sends the latest
	// update then.
	due   time.Time
	timer *time.Timer
}

// noteSentLocked records a response that was sent to the client.
func (s *muxServer) noteSentLocked(client *controlClient, response controlResponse) {
	hold := &client.titleHold
	if len(response.Windows) > 0 {
		// The client may now have something of the window that sent lacks, so
		// the next update does not wait.
		hold.sent = nil
	}
	if response.Type != "window_updated" || response.Window == nil || response.Window.ID != hold.windowID {
		return
	}
	if window := s.windowByIDLocked(hold.windowID); window != nil {
		// The activity can be older than the update. It is never newer, but a
		// clock that was set back makes it look so.
		age := max(0, time.Since(window.lastActivity))
		hold.sent, hold.due = response.Window, time.Now().Add(windowActivityUpdateInterval-age)
		delete(client.skippedRefreshes, hold.windowID)
	}
}

// holdsTitleLocked is whether a new title of window has to wait for the
// client's titleHold. Callers note it as skipped, and the hold sends the latest
// one when it is due.
func (s *muxServer) holdsTitleLocked(client *controlClient, window *muxWindow) bool {
	hold := &client.titleHold
	if hold.windowID != window.id || hold.sent == nil {
		return false
	}
	wait := time.Until(hold.due)
	if wait <= 0 {
		return false
	}
	next := s.snapshotLocked(window)
	next.PaneTitle = hold.sent.PaneTitle
	next.LastActivityEpochSeconds = hold.sent.LastActivityEpochSeconds
	if !reflect.DeepEqual(next, *hold.sent) {
		return false
	}
	if hold.timer != nil {
		hold.timer.Reset(wait)
		return true
	}
	hold.timer = time.AfterFunc(wait, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if _, connected := s.controls[client]; connected && !s.closed {
			s.sendSkippedRefreshesLocked(client)
		}
	})
	return true
}

// skipsRefreshLocked is whether the client's app would not show a refresh of
// the window with id.
func (s *muxServer) skipsRefreshLocked(client *controlClient, id string) bool {
	return client.away || client.titlesHidden && id != s.activeID
}

// skipRefreshLocked notes that the client lacks the latest update of a window.
func (c *controlClient) skipRefreshLocked(id string) {
	if c.skippedRefreshes == nil {
		c.skippedRefreshes = map[string]struct{}{}
	}
	c.skippedRefreshes[id] = struct{}{}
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
// a new title or newer activity. A client whose app does not show the window
// gets the latest one when it does.
func (s *muxServer) broadcastWindowRefreshLocked(window *muxWindow) {
	var recipients []*controlClient
	for client := range s.controls {
		if client.conn == nil || client.deliveryOnly.Load() {
			continue
		}
		if s.skipsRefreshLocked(client, window.id) || s.holdsTitleLocked(client, window) {
			client.skipRefreshLocked(window.id)
			continue
		}
		recipients = append(recipients, client)
	}
	if len(recipients) == 0 {
		return
	}
	update := s.windowUpdatedLocked(window)
	frame, ok := encodeControlFrame(update)
	if !ok {
		return
	}
	for _, client := range recipients {
		client.enqueue(frame)
		s.noteSentLocked(client, update)
	}
}

// broadcastChangeSinceLocked sends window if it changed since before was read.
// An agent's title often changes meanwhile. That alone still waits for a
// client's titleHold.
func (s *muxServer) broadcastChangeSinceLocked(window *muxWindow, before windowBroadcastIdentity) {
	after := window.broadcastIdentityLocked()
	if after == before {
		return
	}
	window.lastBroadcast = time.Now()
	update := s.windowUpdatedLocked(window)
	before.paneTitle = after.paneTitle
	if after == before {
		update.titleOnlyWindow = window
	}
	s.broadcastLocked(update)
}

func (s *muxServer) sendSkippedRefreshesLocked(client *controlClient) {
	for id := range client.skippedRefreshes {
		if s.skipsRefreshLocked(client, id) {
			continue
		}
		window := s.windowByIDLocked(id)
		if window != nil && !window.closed && s.holdsTitleLocked(client, window) {
			continue
		}
		delete(client.skippedRefreshes, id)
		if window == nil || window.closed {
			continue
		}
		update := s.windowUpdatedLocked(window)
		if frame, ok := encodeControlFrame(update); ok {
			client.enqueue(frame)
			s.noteSentLocked(client, update)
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

// scheduleActivityUpdateLocked sends window's latest activity once wait has
// passed, unless another update carries it first.
func (s *muxServer) scheduleActivityUpdateLocked(window *muxWindow, wait time.Duration) {
	window.activityUnsent = true
	if window.activityUpdateScheduled {
		return
	}
	window.activityUpdateScheduled = true
	time.AfterFunc(wait, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		window.activityUpdateScheduled = false
		if !window.activityUnsent || s.closed || window.closed || s.windowByIDLocked(window.id) != window {
			return
		}
		// Another update went out meanwhile, and output followed it.
		now := time.Now()
		if wait := windowActivityUpdateInterval - now.Sub(window.lastBroadcast); wait > 0 {
			s.scheduleActivityUpdateLocked(window, wait)
			return
		}
		window.activityUnsent = false
		window.lastBroadcast = now
		s.broadcastWindowRefreshLocked(window)
	})
}

// withoutTitles is the identity apart from the window's titles.
func (i windowBroadcastIdentity) withoutTitles() windowBroadcastIdentity {
	i.paneTitle = ""
	i.agentSessionTitle = ""
	return i
}
