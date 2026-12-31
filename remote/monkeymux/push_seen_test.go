package main

import (
	"sync/atomic"
	"testing"
	"time"
)

// Closing a window chooses the one that takes its place, for whoever has the
// terminal on screen. When a program ends by itself, nobody need be there, and
// the agent still waits for an answer.
func TestPushAfterLockCountsTheWindowChosenByAClose(t *testing.T) {
	closed := func(h *pushHeldTest) {
		if _, err := h.server.closeWindow("@2"); err != nil {
			h.t.Fatal(err)
		}
	}
	for _, test := range []struct {
		name        string
		seen, locks bool
		closeWindow func(*pushHeldTest)
		want        string
	}{
		{"closed on a device that stays", true, false, closed, ""},
		{"closed on a device that locks", true, true, closed, ""},
		{"closed with no terminal on screen", false, false, closed, "input"},
		{"native watcher finishes a requested close", true, false, func(h *pushHeldTest) {
			h.server.mu.Lock()
			h.server.windowByIDLocked("@2").nativeAcpBridgeID = pushTestBridgeID
			h.server.mu.Unlock()
			original := beginStopNativeAcpBridgeForWindow
			defer func() { beginStopNativeAcpBridgeForWindow = original }()
			watcherRan := false
			beginStopNativeAcpBridgeForWindow = func(string) (string, bool, error) {
				if !watcherRan {
					watcherRan = true
					h.server.markWindowClosed("@2")
				}
				return "", false, nil
			}
			closed(h)
			if !watcherRan {
				h.t.Fatal("bridge watcher did not run")
			}
		}, ""},
		{"program ended", true, false, func(h *pushHeldTest) { h.server.markWindowClosed("@2") }, "input"},
		{"restart failed", true, false, func(h *pushHeldTest) { h.server.activateFallbackAfterFailedReplace("@2", true) }, "input"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, false)
			tablet := newPushTestDevice(t, 2)
			registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
			h.lock(h.phone)
			h.selectWindow("@2")
			if test.seen {
				h.look(tablet)
			}
			h.after(5 * time.Second)
			h.report("@1", pushHeldAsks)
			h.after(5 * time.Second)
			test.closeWindow(h)
			h.server.mu.Lock()
			active := h.server.activeID
			h.server.mu.Unlock()
			if active != "@1" {
				t.Fatalf("%q took the window's place, want @1", active)
			}
			if test.locks {
				h.clock.Advance(time.Second)
				h.lock(tablet)
			}
			h.after(5 * time.Minute)
			h.expect("after the grace", test.want)
		})
	}
}

// A status can wait in the queue while the user opens a chat over the terminal
// that showed it.
func TestPushAfterOpeningAChatGoesByTheTimeOfTheEvent(t *testing.T) {
	for _, test := range []struct {
		name             string
		output           string
		before, switched bool
		want             string
	}{
		{"asked before the chat", programStatusOsc(pushHeldAsks), true, false, ""},
		{"asked before a switch and the chat", programStatusOsc(pushHeldAsks), true, true, ""},
		{"asked behind the chat", programStatusOsc(pushHeldAsks), false, false, "input"},
		{"rang before the chat", "\a", true, false, ""},
		{"rang before a switch and the chat while queued", "\a", true, true, ""},
		{"rang behind the chat", "\a", false, false, "alert"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, false)
			ask := func() { h.server.handleWindowOutput("@1", []byte(test.output)) }
			if test.before {
				ask()
				if test.output == "\a" && !test.switched {
					// A bell waits after the queue.
					h.deliverQueued()
				}
			}
			h.clock.Advance(50 * time.Millisecond)
			if test.switched {
				h.selectWindow("@2")
				h.clock.Advance(50 * time.Millisecond)
			}
			h.presenceReport(t, h.phone, h.phone.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
			h.clock.Advance(50 * time.Millisecond)
			if !test.before {
				ask()
			}
			h.deliverQueued()
			h.clock.Advance(pushAlertHold)
			h.server.releaseHeldPushAlerts()
			h.after(5 * time.Minute)
			h.expect("with the chat open", test.want)
		})
	}
}

func TestPushPresenceSnapshotBeforeSwitchDoesNotCoverLaterBell(t *testing.T) {
	h := newPushHeldTest(t, false)
	view := h.server.pushView([]string{h.phone.id})
	h.clock.Advance(50 * time.Millisecond)
	h.selectWindow("@2")
	h.clock.Advance(50 * time.Millisecond)
	h.holdAlert("@1", pushAlertBell)
	h.clock.Advance(50 * time.Millisecond)
	h.notifier.recordPresence(h.phone.id, h.phone.id, &pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat}, view)
	h.clock.Advance(pushAlertHold)
	h.releaseHeld()
	h.expect("unseen bell after the switch", "alert")
}

func TestPushTabletCoversBellDuringRelease(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.lock(h.phone)
	h.after(pushViewGrace + time.Second)
	tablet := newPushTestDevice(t, 2)
	registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
	h.look(tablet)
	h.clock.Advance(time.Second)
	h.holdAlert("@1", pushAlertBell)
	h.clock.Advance(50 * time.Millisecond)
	view := h.server.pushView([]string{tablet.id})
	h.clock.Advance(pushAlertHold)
	// The tablet's report is processed after dequeue, as delivery captures
	// its view, but before the locked phone is admitted for a post.
	var calls atomic.Int32
	h.notifier.now = func() time.Time {
		if calls.Add(1) == 2 {
			h.notifier.recordPresence(tablet.id, tablet.id, &pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat}, view)
		}
		return h.clock.Now()
	}
	h.server.releaseHeldPushAlertsAt(true)
	h.notifier.inflight.Wait()
	if calls.Load() < 2 {
		t.Fatal("report did not arrive during release")
	}
	h.expect("tablet already showed the bell", "")
}

func TestPushHeldBellSeenOnTabletBeforeChatDoesNotReachLockedPhone(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.lock(h.phone)
	h.after(pushViewGrace + time.Second)
	tablet := newPushTestDevice(t, 2)
	registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
	h.look(tablet)
	h.clock.Advance(time.Second)
	h.holdAlert("@1", pushAlertBell)
	h.clock.Advance(50 * time.Millisecond)
	h.presenceReport(t, tablet, tablet.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
	h.clock.Advance(pushAlertHold)
	h.releaseHeld()
	h.expect("bell shown on tablet before chat", "")
	h.clock.Advance(time.Second)
	h.holdAlert("@1", pushAlertBell)
	h.clock.Advance(pushAlertHold)
	h.releaseHeld()
	h.expect("bell behind the tablet chat", "alert")
}

func TestPushHeldAlertTracksEachRecipientsUnseenCategories(t *testing.T) {
	for _, test := range []struct {
		name   string
		events []string
		want   string
	}{
		{"bell already seen", []string{pushEventBell}, "2"},
		{"notice still wanted", []string{pushEventBell, pushEventNotice}, "1,2"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, false)
			h.registerEvents(t, h.phone, &test.events)
			h.registerEvents(t, newPushTestDevice(t, 2), &[]string{pushEventNotice})
			h.holdAlert("@1", pushAlertBell)
			h.clock.Advance(50 * time.Millisecond)
			h.presenceReport(t, h.phone, h.phone.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
			h.clock.Advance(50 * time.Millisecond)
			h.holdAlert("@1", pushAlertNotice)
			h.clock.Advance(pushAlertHold)
			h.releaseHeld()
			h.after(5 * time.Minute)
			if got := h.ticketsSent(); got != test.want {
				t.Fatalf("tickets sent = %q, want %q", got, test.want)
			}
		})
	}
}

// The terminal of a chat's window does not show the chat.
func TestPushAfterOpeningAnotherChatTellsOfTheOne(t *testing.T) {
	h := newPushHeldTest(t, true)
	h.presenceReport(t, h.phone, h.phone.id, pushControlRequest{Foreground: true})
	h.after(4 * time.Second)
	h.finishTurn()
	h.clock.Advance(100 * time.Millisecond)
	h.presenceReport(t, h.phone, h.phone.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
	h.after(5 * time.Minute)
	h.expect("with the other chat open", "finished")
}

// The user can switch windows as soon as the status is out, before the event
// is in the queue.
func TestPushAfterSwitchGoesByTheTimeOfTheStatus(t *testing.T) {
	h := newPushHeldTest(t, false)
	switched := false
	h.notifier.now = func() time.Time {
		if !switched && h.server.mu.TryLock() {
			switched = true
			h.clock.Advance(time.Millisecond)
			h.server.switchActiveWindowLocked(h.server.windowByIDLocked("@2"), h.clock.Now())
			h.server.mu.Unlock()
			h.clock.Advance(time.Millisecond)
		}
		return h.clock.Now()
	}
	h.report("@1", pushHeldAsks)
	if !switched {
		t.Fatal("the window was not switched")
	}
	h.after(5 * time.Minute)
	h.expect("asked before the switch", "")
}

// The turn can end, and the user lock the phone, between a bridge's look at
// its chats and the arrival of its answer.
func TestPushAfterLockGoesByTheTimeOfTheStatusRequest(t *testing.T) {
	h := newPushHeldTest(t, true)
	status := pushBridgeStatus
	pushBridgeStatus = func(id string) (acpBridgeInfo, error) {
		pushBridgeStatus = status
		info, err := status(id)
		h.clock.Advance(100 * time.Millisecond)
		h.finishTurn()
		h.clock.Advance(100 * time.Millisecond)
		h.lock(h.phone)
		h.clock.Advance(100 * time.Millisecond)
		return info, err
	}
	h.after(5 * time.Minute)
	h.expect("finished on screen", "")
}

// Another agent can take its time to answer. By then the grace can be over and
// a chat asked before it can be at work again.
func TestPushAfterLockLooksAtTheChatRightBefore(t *testing.T) {
	h := newPushHeldTest(t, true)
	const slow = "00000000000000000000000000000003"
	h.addPushStatusWindow("@3", slow)
	status, slowly := pushBridgeStatus, false
	pushBridgeStatus = func(id string) (acpBridgeInfo, error) {
		if id != slow {
			return status(id)
		}
		if slowly {
			slowly = false
			h.clock.Advance(400 * time.Millisecond)
			h.works(h.chat.SessionRef)
		}
		return acpBridgeInfo{StartedAt: 1}, nil
	}
	h.after(pushBridgePollInterval)
	h.lock(h.phone)
	h.after(2 * pushBridgePollInterval)
	h.finishTurn()
	h.after(pushViewGrace - 3*pushBridgePollInterval)
	// This poll begins within the grace and ends after it.
	slowly = true
	h.clock.Advance(1800 * time.Millisecond)
	h.server.pollPushBridges()
	h.notifier.inflight.Wait()
	if slowly {
		t.Fatal("the slow agent was not asked")
	}
	h.after(5 * time.Minute)
	h.expect("the next turn runs", "")
}

// Two chats of one window finish while the phone is locked. Only one was on
// screen, so the other is due as soon as the app no longer covers it. One
// notification tells of both.
func TestPushAfterLockTellsOfTwoChatsOnce(t *testing.T) {
	h := newPushHeldTest(t, true)
	seen := h.chat
	h.presenceReport(t, h.phone, h.phone.id, pushControlRequest{Local: true, Bridges: []string{pushTestBridgeID}, HostRef: h.phone.record.HostRef})
	h.after(4 * time.Second)
	for _, chat := range []pushNativeChat{pushHeldOtherChat, seen} {
		h.chat = chat
		h.finishTurn()
		h.after(4 * time.Second)
	}
	h.expect("while the app covers them", "")
	h.lock(h.phone)
	h.after(pushBridgePollInterval)
	h.expect("after the app is gone", "finished")
	h.after(5 * time.Minute)
	h.expect("later", "finished")
}

// Whoever sees that a device is gone has to see what it showed last.
func TestDisconnectRecordsTheVisitBeforeAnybodySeesIt(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.server.mu.Lock()
	client := h.server.attachClientByIDLocked(h.phone.id)
	h.server.mu.Unlock()
	h.notifier.mu.Lock()
	done := make(chan struct{})
	go func() {
		defer close(done)
		h.server.removeAttachClient(client)
	}()
	gone := false
	for start := time.Now(); !gone && time.Since(start) < 200*time.Millisecond; time.Sleep(time.Millisecond) {
		if h.server.mu.TryLock() {
			gone = h.server.attachClientByIDLocked(h.phone.id) == nil
			h.server.mu.Unlock()
		}
	}
	h.notifier.mu.Unlock()
	<-done
	if gone {
		t.Fatal("the phone was gone before its last visit was recorded")
	}
}

// The app can report what it shows before its terminal is attached.
func TestPushPresenceBeforeTheAttachCounts(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.disconnectPhone()
	h.look(h.phone)
	registerTestAttachClient(t, h.server, &recordingConn{}, h.phone.id, 80, 24)
	h.after(pushViewGrace + 4*time.Second)
	h.report("@1", pushHeldAsks)
	h.after(4 * time.Second)
	h.expect("on screen", "")
}

// A subagent that starts after the turn has ended does not take the news back:
// the bridge counts no turn when that one ends.
func TestPushAfterLockStandsWhenASubagentStartsLater(t *testing.T) {
	bridge, _ := subagentTestBridge()
	subagentPrompt(t, bridge, 1, "chat-a")
	subagentPromptResponse(t, bridge, 1)
	subagentPublish(t, bridge, subagentUpdate("chat-a", "child", `{"state":"running"}`))
	working := bridge.snapshot()
	subagentPublish(t, bridge, subagentUpdate("chat-a", "child", `{"state":"idle","stopReason":"end_turn"}`))
	if later := bridge.snapshot(); working.CompletedTurns != 1 || later.CompletedTurns != 1 {
		t.Fatalf("completed turns = %d, then %d, want 1", working.CompletedTurns, later.CompletedTurns)
	}
	h := newPushHeldTest(t, true)
	h.lock(h.phone)
	h.after(5 * time.Second)
	h.finishTurn()
	h.status.ActiveChildren, h.status.WorkingSessionRefs = working.ActiveChildren, working.WorkingSessionRefs
	h.after(time.Minute)
	h.expect("after the grace", "finished")
}
