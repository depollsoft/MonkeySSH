package main

import (
	"encoding/json"
	"errors"
	"os/exec"
	"strings"
	"testing"
	"time"
)

const (
	pushHeldAsks    = "state=blocked:app=claude-code:kind=question"
	pushHeldWorks   = "state=working:app=claude-code"
	pushHeldDone    = "state=done:app=claude-code"
	pushHeldApprove = "state=blocked:app=claude-code:kind=permission"
)

// pushHeldOtherChat is a chat that covers the terminal.
var pushHeldOtherChat = pushNativeChat{BridgeID: pushTestBridgeID, SessionRef: acpPushSessionIDRef("chat-b")}

// pushHeldTest has a phone that shows a window whose agent works on a prompt.
type pushHeldTest struct {
	*pushTestHarness
	t     *testing.T
	phone pushTestDevice
	// chat is the native chat in the window, whose bridge reports status, or
	// zero for a terminal agent.
	chat   pushNativeChat
	status acpBridgeInfo
	// unread makes reading the status fail.
	unread bool
}

func newPushHeldTest(t *testing.T, native bool) *pushHeldTest {
	t.Helper()
	h := &pushHeldTest{pushTestHarness: newPushTestHarness(t), t: t, phone: newPushTestDevice(t, 1)}
	h.register(t, h.phone)
	registerTestAttachClient(t, h.server, &recordingConn{}, h.phone.id, 80, 24)
	h.addPushStatusWindow("@1", "")
	h.addPushStatusWindow("@2", "")
	previous := pushBridgeStatus
	t.Cleanup(func() { pushBridgeStatus = previous })
	pushBridgeStatus = func(string) (acpBridgeInfo, error) {
		if h.unread {
			return acpBridgeInfo{}, errors.New("no answer")
		}
		return h.status, nil
	}
	if native {
		h.chat = pushNativeChat{BridgeID: pushTestBridgeID, SessionRef: acpPushSessionRef(json.RawMessage(`{"sessionId":"chat-a"}`))}
		h.server.windows[0].nativeAcpBridgeID = pushTestBridgeID
		h.status = acpBridgeInfo{StartedAt: 1}
		h.works(h.chat.SessionRef)
	} else {
		h.report("@1", pushHeldWorks)
	}
	h.look(h.phone)
	h.after(10 * time.Second)
	return h
}

// report is what the program in the window writes.
func (h *pushHeldTest) report(windowID string, reports ...string) {
	for _, report := range reports {
		h.server.handleWindowOutput(windowID, []byte(programStatusOsc(report)))
		h.deliverQueued()
	}
}

// works has the native agent work in the chats, and in no other.
func (h *pushHeldTest) works(sessionRefs ...string) {
	h.status.InFlightTurn = len(sessionRefs)
	h.status.InFlightSessionRefs = append([]string{}, sessionRefs...)
	h.status.WorkingSessionRefs = h.status.InFlightSessionRefs
}

// finishTurn ends the agent's turn.
func (h *pushHeldTest) finishTurn() {
	if h.chat.BridgeID == "" {
		h.report("@1", pushHeldDone)
		return
	}
	h.works()
	h.status.CompletedTurns++
	h.status.CompletedSessionSince, h.status.CompletedSessionRef = h.status.CompletedTurns, h.chat.SessionRef
}

// look has the device show the window, or the chat in it.
func (h *pushHeldTest) look(device pushTestDevice) {
	h.presenceReport(h.t, device, device.id, pushControlRequest{Foreground: true, pushNativeChat: h.chat})
}

func (h *pushHeldTest) lock(device pushTestDevice) {
	h.presenceReport(h.t, device, device.id, pushControlRequest{})
}

func (h *pushHeldTest) disconnectPhone() {
	h.t.Helper()
	h.server.mu.Lock()
	client := h.server.attachClientByIDLocked(h.phone.id)
	h.server.mu.Unlock()
	if client == nil {
		h.t.Fatal("phone was already disconnected")
	}
	h.server.removeAttachClient(client)
}

func (h *pushHeldTest) selectWindow(id string) {
	h.server.mu.Lock()
	defer h.server.mu.Unlock()
	h.server.switchActiveWindowLocked(h.server.windowByIDLocked(id), h.clock.Now())
}

// after polls until d has passed.
func (h *pushHeldTest) after(d time.Duration) {
	for ; d > 0; d -= pushBridgePollInterval {
		h.clock.Advance(min(d, pushBridgePollInterval))
		h.server.pollPushBridges()
		h.notifier.inflight.Wait()
	}
}

func (h *pushHeldTest) expect(when string, want string) {
	h.t.Helper()
	if got := h.kinds(); got != want {
		h.t.Fatalf("%s: pushes = %q, want %q", when, got, want)
	}
}

// expectTime checks that the push names @1 and when the event happened, or
// for a chat when the next poll saw it.
func (h *pushHeldTest) expectTime(happened time.Time) {
	h.t.Helper()
	var event struct {
		Window string `json:"window"`
		TS     int64  `json:"ts"`
	}
	if err := json.Unmarshal(openPushPayloadForTest(h.t, h.phone.private, h.endpoint.received()[0].Payload), &event); err != nil {
		h.t.Fatal(err)
	}
	if late := time.Unix(event.TS, 0).Sub(happened); event.Window != "@1" || late < 0 || late > pushBridgePollInterval {
		h.t.Fatalf("payload names %q and a time %v after the event", event.Window, late)
	}
}

// The user sends a prompt and locks the phone. What the agent does next used
// to be lost if it came within the grace.
func TestPushAfterLockWaitsForTheGrace(t *testing.T) {
	for _, test := range []struct {
		name   string
		native bool
		happen func(*pushHeldTest)
		want   string
	}{
		{"terminal agent asks", false, func(h *pushHeldTest) { h.report("@1", pushHeldAsks) }, "input"},
		{"terminal agent wants an approval", false, func(h *pushHeldTest) { h.report("@1", pushHeldApprove) }, "permission"},
		{"terminal agent finishes", false, (*pushHeldTest).finishTurn, "finished"},
		{"chat finishes", true, (*pushHeldTest).finishTurn, "finished"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, test.native)
			h.lock(h.phone)
			h.after(5 * time.Second)
			test.happen(h)
			happened := h.clock.Now()
			h.after(pushViewGrace - 6*time.Second)
			h.expect("within the grace", "")
			h.after(2 * pushBridgePollInterval)
			h.expect("after the grace", test.want)
			h.after(10 * time.Minute)
			h.expect("later", test.want)
			h.expectTime(happened)
		})
	}
}

func TestPushAfterLockLeavesOutWhatWasOnScreen(t *testing.T) {
	for _, test := range []struct {
		name   string
		native bool
		happen func(*pushHeldTest)
	}{
		{"terminal agent asks", false, func(h *pushHeldTest) { h.report("@1", pushHeldAsks) }},
		{"terminal agent finishes", false, (*pushHeldTest).finishTurn},
		{"chat finishes just before the lock", true, (*pushHeldTest).finishTurn},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, test.native)
			test.happen(h)
			h.clock.Advance(time.Second)
			h.lock(h.phone)
			h.after(5 * time.Minute)
			h.expect("seen before the lock", "")
		})
	}
}

// An event that is still in the queue when the phone is locked was on screen.
func TestPushAfterLockGoesByTheTimeOfTheEvent(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.server.handleWindowOutput("@1", []byte(programStatusOsc(pushHeldAsks)))
	h.clock.Advance(50 * time.Millisecond)
	h.lock(h.phone)
	h.clock.Advance(50 * time.Millisecond)
	h.deliverQueued()
	h.after(5 * time.Minute)
	h.expect("asked before the lock", "")
}

// A window can leave the screen after the status arrived but before it
// comes off the push queue, without the app sending another presence report.
func TestPushAfterSwitchGoesByTheTimeOfTheEvent(t *testing.T) {
	for _, then := range []string{"stay", "lock", "disconnect"} {
		t.Run(then, func(t *testing.T) {
			h := newPushHeldTest(t, false)
			h.server.handleWindowOutput("@1", []byte(programStatusOsc(pushHeldAsks)))
			h.clock.Advance(50 * time.Millisecond)
			h.selectWindow("@2")
			h.clock.Advance(50 * time.Millisecond)
			switch then {
			case "lock":
				h.lock(h.phone)
			case "disconnect":
				h.disconnectPhone()
			}
			h.deliverQueued()
			h.after(5 * time.Minute)
			h.expect("asked before the switch", "")
		})
	}
}

// A disconnect without a final presence report ends the last visible
// window's visit. Events that follow the disconnect are still wanted.
func TestPushAfterDisconnectGoesByTheTimeOfTheEvent(t *testing.T) {
	for _, before := range []bool{true, false} {
		h := newPushHeldTest(t, false)
		ask := func() { h.server.handleWindowOutput("@1", []byte(programStatusOsc(pushHeldAsks))) }
		if before {
			ask()
		}
		h.clock.Advance(time.Second)
		h.disconnectPhone()
		h.clock.Advance(time.Second)
		want := ""
		if !before {
			ask()
			want = "input"
		}
		h.deliverQueued()
		h.after(time.Minute)
		h.expect("after disconnect", want)
	}
}

// A completed native turn is only discovered by polling the bridge.
func TestPushAfterDisconnectChecksTheChatThatWasOnScreen(t *testing.T) {
	for _, test := range []struct {
		name            string
		otherChat       bool
		afterDisconnect bool
		want            string
	}{
		{"seen before the disconnect", false, false, ""},
		{"a different chat was visible", true, false, "finished"},
		{"completed after the disconnect", false, true, "finished"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, true)
			if test.otherChat {
				h.presenceReport(t, h.phone, h.phone.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
			}
			h.after(5 * time.Second)
			if !test.afterDisconnect {
				h.finishTurn()
			}
			h.clock.Advance(time.Second)
			h.disconnectPhone()
			h.after(5 * time.Second)
			if test.afterDisconnect {
				h.finishTurn()
			}
			h.after(time.Minute)
			h.expect("after the grace", test.want)
		})
	}
}

func TestCreatingAWindowRecordsLeavingOnlyOnActivation(t *testing.T) {
	server := newMuxServer("push-create")
	t.Cleanup(server.close)
	create := func(background bool) *muxWindow {
		t.Helper()
		window, err := server.createWindowWithStarter(createWindowOptions{background: background}, func(*exec.Cmd, int, int) (muxPty, muxProcess, error) {
			return newLifecyclePty(), newLifecycleProcess(), nil
		})
		if err != nil {
			t.Fatal(err)
		}
		return window
	}
	first := create(false)
	create(true)
	server.mu.Lock()
	left := first.pushVisit.left
	server.mu.Unlock()
	if !left.IsZero() {
		t.Fatal("a background window ended the visit")
	}
	next := create(false)
	server.mu.Lock()
	defer server.mu.Unlock()
	if first.pushVisit.left.IsZero() || !first.pushVisit.left.Equal(next.pushVisit.selected) {
		t.Fatalf("left at %v, activated at %v", first.pushVisit.left, next.pushVisit.selected)
	}
}

// Another device can turn to the window while the event is still in the queue.
func TestPushAfterLockCountsALookBeforeTheEventIsHeld(t *testing.T) {
	for _, stays := range []bool{true, false} {
		h := newPushHeldTest(t, false)
		tablet := newPushTestDevice(t, 2)
		registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
		h.lock(h.phone)
		h.after(5 * time.Second)
		h.server.handleWindowOutput("@1", []byte(programStatusOsc(pushHeldAsks)))
		h.clock.Advance(50 * time.Millisecond)
		h.look(tablet)
		h.clock.Advance(50 * time.Millisecond)
		if !stays {
			h.lock(tablet)
		}
		h.deliverQueued()
		h.after(5 * time.Minute)
		h.expect("after the grace", "")
	}
}

func TestPushAfterLockIsForgottenOnceItNoLongerHolds(t *testing.T) {
	asks := func(h *pushHeldTest) { h.report("@1", pushHeldAsks) }
	for _, test := range []struct {
		name         string
		native       bool
		happen, then func(*pushHeldTest)
		want         string
	}{
		{"question answered", false, asks, func(h *pushHeldTest) { h.report("@1", pushHeldWorks) }, ""},
		{"question rejected", false, asks, func(h *pushHeldTest) { h.report("@1", "state=idle:app=claude-code") }, ""},
		{"another turn began", false, (*pushHeldTest).finishTurn, func(h *pushHeldTest) { h.report("@1", pushHeldWorks) }, ""},
		{"another turn began in the chat", true, (*pushHeldTest).finishTurn, func(h *pushHeldTest) { h.works(h.chat.SessionRef) }, ""},
		{"another turn began in the chat of an older helper", true, (*pushHeldTest).finishTurn, func(h *pushHeldTest) {
			h.works(h.chat.SessionRef)
			h.status.WorkingSessionRefs = nil
		}, ""},
		{"another turn began in a chat of a much older helper", true, (*pushHeldTest).finishTurn, func(h *pushHeldTest) {
			h.status = acpBridgeInfo{StartedAt: 1, CompletedTurns: h.status.CompletedTurns, InFlightTurn: 1}
		}, ""},
		{"too many working sessions, only subagents left", true, (*pushHeldTest).finishTurn, func(h *pushHeldTest) {
			h.status.ActiveChildren = 65
			h.status.WorkingSessionRefs = nil
			h.status.InFlightSessionRefs = []string{}
		}, ""},
		{"another chat of the agent works", true, (*pushHeldTest).finishTurn, func(h *pushHeldTest) { h.works("another") }, "finished"},
		{"another chat of an older helper works", true, (*pushHeldTest).finishTurn, func(h *pushHeldTest) {
			h.works("another")
			h.status.WorkingSessionRefs = nil
		}, "finished"},
		{"window closed", false, asks, func(h *pushHeldTest) {
			h.server.notePushWindowClosed("@1", "")
			h.server.consumePushWindowCloses()
		}, ""},
		{"asked again", false, asks, func(h *pushHeldTest) { h.report("@1", pushHeldWorks, pushHeldAsks) }, "input"},
		{"still asks", false, asks, asks, "input"},
		{"approval after the question", false, asks, func(h *pushHeldTest) { h.report("@1", pushHeldWorks, pushHeldApprove) }, "permission"},
		{"finished after the question", false, asks, func(h *pushHeldTest) { h.report("@1", pushHeldWorks, pushHeldDone) }, "finished"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, test.native)
			h.lock(h.phone)
			h.after(5 * time.Second)
			test.happen(h)
			happened := h.clock.Now()
			h.after(5 * time.Second)
			if test.then(h); h.chat.BridgeID == "" && test.name != "still asks" {
				happened = h.clock.Now()
			}
			h.after(5 * time.Minute)
			if h.expect("after the grace", test.want); test.want != "" {
				h.expectTime(happened)
			}
		})
	}
}

// The poll that ends the grace has to look at the chat before it sends.
func TestPushAfterLockLooksAtTheChatFirst(t *testing.T) {
	for _, test := range []struct {
		name string
		then func(*pushHeldTest)
		want string
	}{
		{"nothing new", func(*pushHeldTest) {}, "finished"},
		{"the next turn has just begun", func(h *pushHeldTest) { h.works(h.chat.SessionRef) }, ""},
		{"no answer, then nothing new", func(h *pushHeldTest) {
			h.unread = true
			h.after(5 * pushBridgePollInterval)
			h.expect("without an answer", "")
			h.unread = false
		}, "finished"},
		{"no answer, then the next turn", func(h *pushHeldTest) {
			h.unread = true
			h.after(5 * pushBridgePollInterval)
			h.expect("without an answer", "")
			h.unread = false
			h.works(h.chat.SessionRef)
		}, ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, true)
			h.lock(h.phone)
			h.after(2 * pushBridgePollInterval)
			h.finishTurn()
			// The last poll within the grace.
			h.after(pushViewGrace - 2*pushBridgePollInterval)
			h.expect("within the grace", "")
			test.then(h)
			h.after(pushBridgePollInterval)
			h.expect("at the end of the grace", test.want)
			h.after(5 * time.Minute)
			h.expect("later", test.want)
		})
	}
}

// The helper only learns of the completion at the next poll. Another
// device can already have seen it by then.
func TestPushAfterLockCountsAChatVisitBetweenPolls(t *testing.T) {
	h := newPushHeldTest(t, true)
	tablet := newPushTestDevice(t, 2)
	registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
	h.lock(h.phone)
	h.after(5 * time.Second)
	h.clock.Advance(100 * time.Millisecond)
	h.finishTurn()
	h.clock.Advance(100 * time.Millisecond)
	h.look(tablet)
	h.clock.Advance(100 * time.Millisecond)
	h.lock(tablet)
	h.after(time.Minute)
	h.expect("seen before the next poll", "")
}

// An ACP v2 agent can answer a prompt long after its turn has ended.
func TestPushAfterLockDoesNotWaitForALateAnswer(t *testing.T) {
	h := newPushHeldTest(t, true)
	h.lock(h.phone)
	h.after(5 * time.Second)
	h.finishTurn()
	h.status.InFlightTurn, h.status.InFlightSessionRefs = 1, []string{h.chat.SessionRef}
	h.after(pushViewGrace)
	h.expect("after the grace", "finished")
}

func TestPushAfterLockIsForgottenOnceSomebodyLooks(t *testing.T) {
	for _, test := range []struct {
		name string
		then func(h *pushHeldTest, tablet pushTestDevice)
		want string
	}{
		{"the phone again", func(h *pushHeldTest, _ pushTestDevice) {
			h.look(h.phone)
			h.clock.Advance(time.Second)
			h.lock(h.phone)
		}, ""},
		{"another device", func(h *pushHeldTest, tablet pushTestDevice) {
			h.look(tablet)
			h.clock.Advance(time.Second)
			h.lock(tablet)
		}, ""},
		{"another device that had shown another window", func(h *pushHeldTest, tablet pushTestDevice) {
			h.selectWindow("@2")
			h.look(tablet)
			h.after(5 * time.Second)
			h.selectWindow("@1")
			h.after(5 * time.Second)
			h.selectWindow("@2")
		}, ""},
		{"another device, which then chooses the window and closes the app", func(h *pushHeldTest, tablet pushTestDevice) {
			h.selectWindow("@2")
			h.look(tablet)
			h.after(5 * time.Second)
			h.selectWindow("@1")
			h.clock.Advance(time.Second)
			h.lock(tablet)
		}, ""},
		{"another device visits and leaves between polls, then locks", func(h *pushHeldTest, tablet pushTestDevice) {
			h.selectWindow("@2")
			h.look(tablet)
			h.clock.Advance(time.Second)
			h.selectWindow("@1")
			h.clock.Advance(time.Second)
			h.selectWindow("@2")
			h.lock(tablet)
		}, ""},
		{"another device visits between polls and opens a chat", func(h *pushHeldTest, tablet pushTestDevice) {
			h.selectWindow("@2")
			h.look(tablet)
			h.clock.Advance(time.Second)
			h.selectWindow("@1")
			h.clock.Advance(time.Second)
			h.presenceReport(h.t, tablet, tablet.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
		}, ""},
		{"nobody, but an agent chooses the window", func(h *pushHeldTest, _ pushTestDevice) {
			h.selectWindow("@2")
			h.after(5 * time.Second)
			h.selectWindow("@1")
		}, "input"},
		{"nobody, but an agent chooses the window before another device opens another one", func(h *pushHeldTest, tablet pushTestDevice) {
			h.selectWindow("@2")
			h.selectWindow("@1")
			h.clock.Advance(time.Second)
			h.selectWindow("@2")
			h.clock.Advance(time.Second)
			h.look(tablet)
		}, "input"},
		{"nobody, but an agent chooses the window behind a chat", func(h *pushHeldTest, tablet pushTestDevice) {
			h.selectWindow("@2")
			h.presenceReport(h.t, tablet, tablet.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
			h.clock.Advance(time.Second)
			h.selectWindow("@1")
			h.clock.Advance(time.Second)
			h.selectWindow("@2")
		}, "input"},
		{"the phone, at another window", func(h *pushHeldTest, _ pushTestDevice) {
			h.selectWindow("@2")
			h.look(h.phone)
		}, "input"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, false)
			tablet := newPushTestDevice(t, 2)
			registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
			h.lock(h.phone)
			h.after(5 * time.Second)
			h.report("@1", pushHeldAsks)
			h.after(5 * time.Second)
			test.then(h, tablet)
			h.after(5 * time.Minute)
			h.expect("after the grace", test.want)
		})
	}
}

// A broken connection may leave no last presence report between polls.
func TestPushAfterLockRemembersVisitsBeforeDisconnect(t *testing.T) {
	for _, test := range []struct {
		name             string
		chat             pushNativeChat
		beforeDisconnect bool
		want             string
	}{
		{"terminal visit", pushNativeChat{}, true, ""},
		{"behind a chat", pushHeldOtherChat, true, "input"},
		{"after the disconnect", pushNativeChat{}, false, "input"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, false)
			tablet := newPushTestDevice(t, 2)
			client := registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
			h.lock(h.phone)
			h.after(5 * time.Second)
			h.report("@1", pushHeldAsks)
			h.after(5 * time.Second)
			h.selectWindow("@2")
			h.presenceReport(t, tablet, tablet.id, pushControlRequest{Foreground: true, pushNativeChat: test.chat})
			h.clock.Advance(time.Second)
			if !test.beforeDisconnect {
				h.server.removeAttachClient(client)
			}
			h.selectWindow("@1")
			h.clock.Advance(time.Second)
			h.selectWindow("@2")
			if test.beforeDisconnect {
				h.server.removeAttachClient(client)
			}
			h.after(time.Minute)
			h.expect("after the grace", test.want)
		})
	}
}

// A transport can reconnect with the same client ID. Only a fresh
// foreground report means the user has returned to that conversation.
func TestPushAfterLockCountsAVisitOnReattach(t *testing.T) {
	for _, test := range []struct {
		name   string
		native bool
		look   bool
		want   string
	}{
		{"terminal", false, true, ""},
		{"chat", true, true, ""},
		{"transport only", false, false, "finished"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, test.native)
			tablet := newPushTestDevice(t, 2)
			client := registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
			h.look(tablet)
			h.lock(h.phone)
			h.after(time.Second)
			h.server.removeAttachClient(client)
			h.after(5 * time.Second)
			h.finishTurn()
			h.after(5 * time.Second)
			registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
			if test.look {
				h.look(tablet)
			}
			h.after(time.Minute)
			h.expect("after the grace", test.want)
		})
	}
}

// The app switches windows without a report of its own.
func TestPushAfterSwitchingWindows(t *testing.T) {
	for _, back := range []bool{true, false} {
		h := newPushHeldTest(t, false)
		h.look(h.phone)
		h.selectWindow("@2")
		h.after(5 * time.Second)
		h.report("@1", pushHeldAsks)
		h.after(5 * time.Second)
		h.expect("in the grace of the window left", "")
		want := "input"
		if back {
			h.selectWindow("@1")
			h.after(5 * time.Second)
			h.selectWindow("@2")
			want = ""
		}
		h.after(30 * time.Second)
		h.expect("after the grace", want)
	}
}

// The window comes back on screen because the one shown before it has closed.
func TestPushAfterAnotherWindowCloses(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.selectWindow("@2")
	h.after(5 * time.Second)
	h.report("@1", pushHeldAsks)
	h.after(5 * time.Second)
	h.server.mu.Lock()
	h.server.activeID = "@1"
	h.server.mu.Unlock()
	for range 3 {
		h.look(h.phone)
		h.after(15 * time.Second)
	}
	h.selectWindow("@2")
	h.after(5 * time.Minute)
	h.expect("seen on the phone", "")
}

// A chat covers the terminal. Leaving it shows the terminal again.
func TestPushAfterLockCountsLeavingAChat(t *testing.T) {
	h := newPushHeldTest(t, false)
	tablet := newPushTestDevice(t, 2)
	registerTestAttachClient(t, h.server, &recordingConn{}, tablet.id, 80, 24)
	h.presenceReport(t, tablet, tablet.id, pushControlRequest{Foreground: true, pushNativeChat: pushHeldOtherChat})
	h.lock(h.phone)
	h.after(5 * time.Second)
	h.report("@1", pushHeldAsks)
	h.after(5 * time.Second)
	h.look(tablet)
	h.after(5 * time.Minute)
	h.expect("after the grace", "")
}

// Each device has its own grace. A computer that shows the window all the time
// says nothing about who looks at it: later events reach the phone too.
func TestPushAfterLockIsPerDevice(t *testing.T) {
	for _, follows := range []bool{false, true} {
		h := newPushHeldTest(t, false)
		tablet, computer := newPushTestDevice(t, 2), newPushTestDevice(t, 3)
		h.register(t, tablet)
		h.register(t, computer)
		registerTestAttachClient(t, h.server, &recordingConn{}, computer.id, 80, 24)
		if follows {
			// The computer came to the window because the phone chose it.
			h.selectWindow("@2")
			h.look(computer)
			h.after(5 * time.Second)
			h.selectWindow("@1")
			h.look(h.phone)
			h.after(5 * time.Second)
		} else {
			h.look(computer)
		}
		h.lock(h.phone)
		h.after(5 * time.Second)
		h.report("@1", pushHeldAsks)
		if got := h.ticketsSent(); got != "2" {
			t.Fatalf("follows = %v: pushed to %q at once, want the tablet, which showed nothing", follows, got)
		}
		for range 5 {
			h.look(computer)
			h.after(10 * time.Second)
		}
		if got := h.ticketsSent(); got != "1,2" {
			t.Fatalf("follows = %v: pushed to %q after the grace, want the phone too and the computer never", follows, got)
		}
	}
}

// Choosing a window is what tells a look from a window that follows.
func TestSelectingAWindowRecordsWhen(t *testing.T) {
	server, _, _, _ := newVisibilityTestServer(t)
	first, second := server.windows[0], server.windows[1]
	server.activeID = first.id
	for _, choose := range []func(string) error{server.selectWindow, server.selectWindowWithoutReplay} {
		first.pushVisit, second.pushVisit = pushWindowVisit{}, pushWindowVisit{}
		before := time.Now()
		if err := choose(first.id); err != nil || !first.pushVisit.selected.IsZero() {
			t.Fatalf("choosing the active window: %v, recorded %v", err, first.pushVisit.selected)
		}
		if err := choose(second.id); err != nil || second.pushVisit.selected.Before(before) {
			t.Fatalf("choosing another window: %v, recorded %v", err, second.pushVisit.selected)
		}
		if !first.pushVisit.left.Equal(second.pushVisit.selected) {
			t.Fatalf("left first at %v, selected second at %v", first.pushVisit.left, second.pushVisit.selected)
		}
		if err := choose(first.id); err != nil {
			t.Fatal(err)
		}
	}
}

// The bell of an event does not add a second notification to its push.
func TestPushAfterLockCoversTheBellOfTheEvent(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.lock(h.phone)
	h.after(pushViewGrace - time.Second)
	h.finishTurn()
	h.holdAlert("@1", pushAlertBell)
	h.clock.Advance(pushAlertHold)
	// The end of the grace lets the event go, and the bell waits for it.
	for h.releaseHeld() > 0 {
		h.clock.Advance(250 * time.Millisecond)
	}
	h.after(5 * time.Minute)
	h.expect("after the grace", "finished")
}

// A held event that will not be sent does not take the place of a bell.
func TestPushAfterLockLeavesTheBellOfAnUnsentEvent(t *testing.T) {
	for _, test := range []struct {
		name string
		then func(*pushHeldTest)
	}{
		{"kind turned off", func(h *pushHeldTest) {
			h.registerEvents(t, h.phone, pushTestEvents(pushEventAttention, pushEventBell))
		}},
		{"no budget left", func(h *pushHeldTest) {
			h.notifier.mu.Lock()
			defer h.notifier.mu.Unlock()
			// The push of an earlier question does not stand for this one.
			h.notifier.statusSent[pushDeviceWindow{h.phone.id, "@1"}] = pushStatusSent{
				attention: pushKindInput, attentionAt: h.clock.Now().Add(-time.Hour),
			}
			h.notifier.backoffUntil[pushBudgetKey{h.phone.id, pushBudgetFor(pushKindInput)}] = h.clock.Now().Add(time.Hour)
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newPushHeldTest(t, false)
			h.lock(h.phone)
			h.after(pushViewGrace - time.Second)
			if test.name == "no budget left" {
				h.report("@1", pushHeldAsks)
			} else {
				h.finishTurn()
			}
			test.then(h)
			h.holdAlert("@1", pushAlertBell)
			h.clock.Advance(pushAlertHold)
			h.releaseHeld()
			h.after(time.Minute)
			h.expect("after the grace", "alert")
		})
	}
}

// A status can wait in the queue. Its push tells when the agent asked.
func TestPushAfterLockTellsWhenTheAgentAsked(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.lock(h.phone)
	h.after(5 * time.Second)
	h.server.handleWindowOutput("@1", []byte(programStatusOsc(pushHeldAsks)))
	happened := h.clock.Now()
	h.clock.Advance(3 * pushBridgePollInterval)
	h.deliverQueued()
	h.after(pushViewGrace)
	h.expect("after the grace", "input")
	h.expectTime(happened)
}

func TestPushAfterLockFollowsTheSettings(t *testing.T) {
	for _, test := range []struct {
		name   string
		change func(*pushHeldTest)
	}{
		{"kind turned off", func(h *pushHeldTest) { h.registerEvents(h.t, h.phone, pushTestEvents(pushKindFinished)) }},
		{"host muted", func(h *pushHeldTest) {
			request := pushTestRegisterRequest(h.phone)
			request.Push.MuteForMs = time.Hour.Milliseconds()
			if response := h.control(h.t, request); response.Status != "ok" {
				h.t.Fatalf("register response = %+v", response)
			}
		}},
	} {
		for _, before := range []bool{true, false} {
			name := test.name + " during the grace"
			if before {
				name = test.name + " before"
			}
			t.Run(name, func(t *testing.T) {
				h := newPushHeldTest(t, false)
				if before {
					test.change(h)
				}
				h.lock(h.phone)
				h.after(5 * time.Second)
				h.report("@1", pushHeldAsks)
				h.after(5 * time.Second)
				if !before {
					test.change(h)
				}
				h.after(5 * time.Minute)
				h.expect("after the grace", "")
			})
		}
	}
}

// A held push is lost when the server is replaced, never sent by both.
func TestPushAfterLockIsNotRepeatedByAnotherServer(t *testing.T) {
	h := newPushHeldTest(t, false)
	h.lock(h.phone)
	h.after(5 * time.Second)
	h.report("@1", pushHeldAsks)
	next, notifier := newPushTestSessionServer(t, h.pushTestHarness, "work")
	h.server.mu.Lock()
	windows := h.server.windows
	h.server.mu.Unlock()
	next.mu.Lock()
	next.windows = windows
	next.mu.Unlock()
	for range 60 {
		h.clock.Advance(pushBridgePollInterval)
		next.pollPushBridges()
		notifier.inflight.Wait()
	}
	h.expect("from the next server", "")
}

// The app may be alive in the background and raise the event itself.
func TestPushAfterLockLeavesTheEventToTheApp(t *testing.T) {
	h := newPushHeldTest(t, true)
	local := pushControlRequest{Local: true, Bridges: []string{pushTestBridgeID}, HostRef: h.phone.record.HostRef}
	h.presenceReport(t, h.phone, h.phone.id, local)
	h.after(5 * time.Second)
	h.finishTurn()
	h.after(5 * time.Second)
	local.Raised = map[string]int64{"finished:" + pushTestBridgeID: 4000}
	h.presenceReport(t, h.phone, h.phone.id, local)
	h.after(5 * time.Minute)
	if got := h.kinds(); strings.Contains(got, pushKindFinished) {
		t.Fatalf("pushed %q though the app raised it", got)
	}
}
