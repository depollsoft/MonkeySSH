package main

import (
	"os"
	"sync"
	"time"
)

// supersededCheckInterval is how often a server looks for a newer owner of its
// workspace. Two checks in a row must agree, so an update has at least this
// long to finish restoring the workspace, or to fail and hand it back.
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
		seen := 0
		for range ticker.C {
			if s.isClosed() {
				return
			}
			if !s.supersededByLiveServer() {
				seen = 0
				continue
			}
			if seen++; seen >= 2 {
				s.releaseForeignNativeWindows(hostedAcpBridgeIDs())
			}
		}
	}()
}

// supersededByLiveServer reports whether another running server owns this
// workspace now. Unknown ownership is never enough.
func (s *muxServer) supersededByLiveServer() bool {
	path, err := sessionPIDPath(s.session)
	if err != nil {
		return false
	}
	record, err := readPIDRecord(path)
	if err != nil || record.pid <= 0 || record.pid == os.Getpid() {
		return false
	}
	return pidRecordOwnership(record, s.session) == pidOwnershipLive
}

// releaseForeignNativeWindows closes the placeholders of chats that run in
// another process, without stopping those chats. A server that then has no
// window left exits. While this process hosts any chat it keeps at least that
// chat's window, and a server someone is still connected to is left alone.
func (s *muxServer) releaseForeignNativeWindows(hosted map[string]bool) {
	s.mu.Lock()
	if s.closed || s.pendingWindowStartCount > 0 || s.attachCountLocked() > 0 || len(s.controls) > 0 {
		s.mu.Unlock()
		return
	}
	var foreign []*muxWindow
	kept := 0
	for _, window := range s.windows {
		switch {
		case window.closed:
		case window.nativeAcpBridgeID == "" || window.closing || window.restarting || hosted[window.nativeAcpBridgeID]:
			kept++
		default:
			foreign = append(foreign, window)
		}
	}
	if kept == 0 && len(hosted) > 0 {
		s.mu.Unlock()
		return
	}
	for _, window := range foreign {
		// Closing a native window stops its chat. Without the bridge ID this
		// is an ordinary window whose process happens to be `acp wait`.
		window.nativeAcpBridgeID = ""
	}
	s.mu.Unlock()
	for _, window := range foreign {
		s.forgetPushedWindow(window.id)
		if shouldShutdown, err := s.closeWindowWithHandoff(window.id, true); err == nil && shouldShutdown {
			s.closeIfIdle()
		}
	}
}

// forgetPushedWindow keeps closing windowID from withdrawing notifications the
// user's devices still show for it: the chat goes on in the newer server.
func (s *muxServer) forgetPushedWindow(windowID string) {
	notifier := s.pushNotifier()
	notifier.mu.Lock()
	defer notifier.mu.Unlock()
	for key := range notifier.pushedWindows {
		if key.windowID == windowID {
			delete(notifier.pushedWindows, key)
		}
	}
}
