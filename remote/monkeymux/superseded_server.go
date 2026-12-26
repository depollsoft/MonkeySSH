package main

import (
	"os"
	"sync"
	"time"
)

// supersededCheckInterval is how often a server looks for a newer owner of its
// workspace. Nothing happens before two checks in a row agree, so an update has
// at least this long to finish restoring the workspace, or to fail and hand it
// back.
const supersededCheckInterval = 30 * time.Second

// hostedAcpBridges counts the native chats served from this process by bridge
// ID. Every bridge registers in serveAcpBridgeWithReady, whichever feature
// started it, so a chat that runs here can never look like someone else's.
var hostedAcpBridges = struct {
	sync.Mutex
	ids map[string]int
}{ids: map[string]int{}}

func holdHostedAcpBridge(id string) func() {
	hostedAcpBridges.Lock()
	hostedAcpBridges.ids[id]++
	hostedAcpBridges.Unlock()
	return func() {
		hostedAcpBridges.Lock()
		defer hostedAcpBridges.Unlock()
		if hostedAcpBridges.ids[id]--; hostedAcpBridges.ids[id] <= 0 {
			delete(hostedAcpBridges.ids, id)
		}
	}
}

func hostedAcpBridgeIDs() map[string]bool {
	hostedAcpBridges.Lock()
	defer hostedAcpBridges.Unlock()
	ids := make(map[string]bool, len(hostedAcpBridges.ids))
	for id := range hostedAcpBridges.ids {
		ids[id] = true
	}
	return ids
}

// startSupersededCheck ends the parts of an outgoing server that an update left
// without a purpose. The outgoing server stays because native chats run inside
// it, but it also keeps a placeholder window, with its own `acp wait` process,
// for every chat that runs in a still older server. Without this check each
// update during a long chat left one more idle server behind.
func (s *muxServer) startSupersededCheck() {
	go func() {
		ticker := time.NewTicker(supersededCheckInterval)
		defer ticker.Stop()
		s.runSupersededChecks(ticker.C, s.newerServerPID)
	}()
}

// Two checks of the same newer server stop chat notifications. Later checks
// release placeholders. If another upgrade changes the PID, confirm the new
// owner again before cleanup, but leave notifications to it until no newer
// server owns the workspace.
func (s *muxServer) runSupersededChecks(ticks <-chan time.Time, newerServer func() int) {
	last := 0
	confirmed := false
	for range ticks {
		if s.isClosed() {
			return
		}
		pid := newerServer()
		if pid == 0 || pid != last {
			last = pid
			confirmed = false
			if pid == 0 {
				s.pushNotifier().setSuperseded(false)
			}
			continue
		}
		if !confirmed {
			confirmed = true
			s.pushNotifier().setSuperseded(true)
			continue
		}
		s.releaseForeignNativeWindows(hostedAcpBridgeIDs)
	}
}

// newerServerPID returns the process ID of another running server that owns
// this workspace now, or 0. Unknown ownership is never enough.
func (s *muxServer) newerServerPID() int {
	path, err := sessionPIDPath(s.session)
	if err != nil {
		return 0
	}
	record, err := readPIDRecord(path)
	if err != nil || record.pid <= 0 || record.pid == os.Getpid() ||
		pidRecordOwnership(record, s.session) != pidOwnershipLive {
		return 0
	}
	return record.pid
}

// releaseForeignNativeWindows closes the placeholders of chats that run in
// another process, without stopping those chats. A server that then has no
// window left exits. While this process hosts any chat it keeps at least that
// chat's window. Every step looks again for connections and hosted chats, so
// one that arrives halfway stops the rest until a later check. So does a
// notification still being sent, which an exit would cut off.
func (s *muxServer) releaseForeignNativeWindows(hosted func() map[string]bool) {
	for {
		id, teardown := s.nextForeignNativeWindow(hosted)
		if teardown != nil {
			teardown()
		}
		if id == "" {
			return
		}
		if _, err := s.closeWindowWithHandoff(id, true); err != nil {
			return
		}
	}
}

// nextForeignNativeWindow detaches the next placeholder from its chat and
// returns its window ID. With no window left it commits the exit instead.
func (s *muxServer) nextForeignNativeWindow(hosted func() map[string]bool) (string, func()) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.pendingWindowStartCount > 0 || s.attachCountLocked() > 0 || len(s.controls) > 0 {
		return "", nil
	}
	notifier := s.pushNotifier()
	notifier.mu.Lock()
	defer notifier.mu.Unlock()
	if notifier.sending > 0 {
		return "", nil
	}
	hostedIDs := hosted()
	var foreign *muxWindow
	kept := 0
	for _, window := range s.windows {
		switch {
		case window.closed:
		case window.nativeAcpBridgeID == "" || window.closing || window.restarting || hostedIDs[window.nativeAcpBridgeID]:
			kept++
		case foreign == nil:
			foreign = window
		}
	}
	if kept == 0 && len(hostedIDs) > 0 {
		return "", nil
	}
	if foreign == nil {
		return "", s.beginIdleShutdownLocked()
	}
	// Closing a native window stops its chat. Without the bridge ID this is an
	// ordinary window whose process happens to be `acp wait`.
	foreign.nativeAcpBridgeID = ""
	// Closing a window also withdraws its notifications from the user's
	// devices. The chat goes on, so they stay.
	for key := range notifier.pushedWindows {
		if key.windowID == foreign.id {
			delete(notifier.pushedWindows, key)
		}
	}
	return foreign.id, nil
}
