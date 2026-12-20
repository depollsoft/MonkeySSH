package main

import (
	"context"
	"encoding/json"
	"net/http"
	"testing"
	"time"
)

func TestPushWindowCloseClearsNotifiedDevicesOnly(t *testing.T) {
	h := newPushTestHarness(t)
	notified := newPushTestDevice(t, 1)
	quiet := newPushTestDevice(t, 2)
	h.registerEvents(t, notified, nil)
	h.registerEvents(t, quiet, pushTestEvents(pushEventAttention))
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")

	// Only notified wants finished turns; quiet receives nothing for @2.
	h.writeStatus("@2", "state=working:app=claude-code")
	h.writeStatus("@2", "state=done:app=claude-code")
	if got := h.kinds(); got != "finished" {
		t.Fatalf("pushes before close = %q, want finished", got)
	}

	// Closing @3 (which never pushed) sends no clear push.
	if _, err := h.server.closeWindow("@3"); err != nil {
		t.Fatalf("closeWindow(@3) error = %v", err)
	}
	h.server.consumePushWindowCloses()
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "finished" {
		t.Fatalf("pushes after closing quiet window = %q, want finished", got)
	}

	// Closing @2 sends a clear push to notified, with its own collapse key.
	h.clock.now = h.clock.now.Add(10 * time.Second)
	if _, err := h.server.closeWindow("@2"); err != nil {
		t.Fatalf("closeWindow(@2) error = %v", err)
	}
	h.server.consumePushWindowCloses()
	h.notifier.inflight.Wait()

	received := h.endpoint.received()
	if len(received) != 2 {
		t.Fatalf("received %d requests, want 2: %q", len(received), h.kinds())
	}
	clearReq := received[1]
	if clearReq.Kind != pushKindClear {
		t.Fatalf("second request kind = %q, want %q", clearReq.Kind, pushKindClear)
	}
	if clearReq.Ticket != notified.record.Ticket {
		t.Fatalf("clear push went to wrong device ticket")
	}
	if clearReq.Collapse == received[0].Collapse {
		t.Fatalf("clear collapse key %q must differ from update collapse key", clearReq.Collapse)
	}
	var payload struct {
		V         int    `json:"v"`
		HostRef   string `json:"hostRef"`
		Window    string `json:"window"`
		SessionID string `json:"sessionId"`
		Kind      string `json:"kind"`
		TS        int64  `json:"ts"`
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, notified.private, clearReq.Payload), &payload); err != nil {
		t.Fatal(err)
	}
	if payload.V != 1 || payload.HostRef != notified.record.HostRef || payload.Window != "@2" ||
		payload.SessionID != h.server.session || payload.Kind != pushKindClear ||
		payload.TS != h.clock.now.Unix() {
		t.Fatalf("clear payload = %+v, unexpected fields", payload)
	}
}

func TestPushWindowCloseCarriesBridgeIDForNativeWindow(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	bridgeID := "0123456789abcdef0123456789abcdef"
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@4", bridgeID)

	h.server.raisePush("@4", pushKindFinished, pushNativeChat{BridgeID: bridgeID}, 0)
	h.notifier.inflight.Wait()

	h.clock.now = h.clock.now.Add(5 * time.Second)
	h.server.markWindowClosed("@4")
	h.server.consumePushWindowCloses()
	h.notifier.inflight.Wait()

	received := h.endpoint.received()
	if len(received) != 2 || received[1].Kind != pushKindClear {
		t.Fatalf("pushes = %q, want finished,clear", h.kinds())
	}
	var payload struct {
		Window   string `json:"window"`
		BridgeID string `json:"bridgeId"`
		Kind     string `json:"kind"`
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, device.private, received[1].Payload), &payload); err != nil {
		t.Fatal(err)
	}
	if payload.Window != "@4" || payload.BridgeID != bridgeID || payload.Kind != pushKindClear {
		t.Fatalf("native clear payload = %+v", payload)
	}
}

func TestPushWindowCloseDropsPendingAlertsAndDeferredEvents(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")

	// Queue a bell, hold another, and defer one while locally covered.
	h.server.notePushAlert("@2", pushAlertBell)
	h.holdAlert("@2", pushAlertNotice)
	h.notifier.mu.Lock()
	h.notifier.deferred = append(h.notifier.deferred, pushDeferred{
		deviceID: device.id,
		windowID: "@2",
		kind:     pushKindFinished,
		at:       h.clock.now,
	})
	h.notifier.mu.Unlock()

	if _, err := h.server.closeWindow("@2"); err != nil {
		t.Fatalf("closeWindow(@2) error = %v", err)
	}
	h.deliverQueued()
	h.clock.now = h.clock.now.Add(pushAlertHold + time.Second)
	h.releaseHeld()
	h.server.flushPushDeferred()
	h.server.consumePushWindowCloses()
	h.notifier.inflight.Wait()

	if got := h.kinds(); got != "" {
		t.Fatalf("pushes after closing window before delivery = %q, want none", got)
	}
}

func TestPushInFlightLandingAfterWindowCloseSendsFollowUpClear(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")

	// Fail the first attempt with 500 so closeWindow runs while the push is
	// waiting to retry and still in flight.
	h.endpoint.mu.Lock()
	h.endpoint.statuses = []int{http.StatusInternalServerError}
	h.endpoint.mu.Unlock()

	retrying := make(chan struct{})
	resume := make(chan struct{})
	h.notifier.sleep = func(time.Duration) {
		close(retrying)
		<-resume
	}

	h.server.raisePush("@2", pushKindFinished, pushNativeChat{}, 0)
	<-retrying

	if _, err := h.server.closeWindow("@2"); err != nil {
		t.Fatalf("closeWindow(@2) error = %v", err)
	}
	h.server.consumePushWindowCloses()
	close(resume)
	h.notifier.inflight.Wait()

	if got := h.kinds(); got != "finished,finished,clear" {
		t.Fatalf("requests = %q, want failed finished, retried finished, and follow-up clear", got)
	}
}

func TestPushLastWindowExitDrainsClearBeforeShutdown(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	h.addPushStatusWindow("@2", "")

	h.writeStatus("@2", "state=working:app=claude-code")
	h.writeStatus("@2", "state=done:app=claude-code")
	if got := h.kinds(); got != "finished" {
		t.Fatalf("pushes before exit = %q, want finished", got)
	}

	h.server.markWindowClosed("@2")
	// Wait for the idle shutdown triggered by markWindowClosed to complete.
	h.server.close()
	if got := h.kinds(); got != "finished,clear" {
		t.Fatalf("pushes after last window exit = %q, want finished,clear", got)
	}
}

func TestPushClearUsesSeparateRateLimitBudget(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	h.addPushStatusWindow("@100", "")

	// Exhaust the clear budget.
	h.notifier.mu.Lock()
	for i := 0; i < pushHourlyCap; i++ {
		if got := h.notifier.admitLocked(pushCoalesceKey{deviceID: device.id, windowID: "@1", kind: pushKindClear}, h.clock.now, false); got != "" {
			h.notifier.mu.Unlock()
			t.Fatalf("clear admit %d = %q, want admitted", i, got)
		}
	}
	if got := h.notifier.admitLocked(pushCoalesceKey{deviceID: device.id, windowID: "@2", kind: pushKindClear}, h.clock.now, false); got != pushResultCapped {
		h.notifier.mu.Unlock()
		t.Fatalf("extra clear admit = %q, want %q", got, pushResultCapped)
	}
	h.notifier.mu.Unlock()

	// Approval requests are still admitted on their own budget.
	h.writeStatus("@100", "state=working:app=claude-code")
	h.writeStatus("@100", "state=blocked:app=claude-code:kind=permission")
	if got := h.kinds(); got != "permission" {
		t.Fatalf("pushes = %q, want permission despite capped clear budget", got)
	}
}

func TestPushWindowCloseClearsOriginalHostRefAcrossAliases(t *testing.T) {
	h := newPushTestHarness(t)
	aliasA := newPushTestDevice(t, 1)
	aliasA.record.HostRef = "hostRefAliasA"
	aliasB := aliasA
	aliasB.record.HostRef = "hostRefAliasB"
	aliasB.record.Ticket = "v1.k1.newer-alias-ticket"
	h.register(t, aliasA)
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")

	// Push goes out under aliasA.
	h.writeStatus("@2", "state=working:app=claude-code")
	h.writeStatus("@2", "state=done:app=claude-code")

	// Before @2 closes, aliasB becomes the device's newest registration.
	h.clock.now = h.clock.now.Add(5 * time.Second)
	h.register(t, aliasB)

	closeTime := h.clock.now.Add(5 * time.Second)
	h.clock.now = closeTime
	if _, err := h.server.closeWindow("@2"); err != nil {
		t.Fatalf("closeWindow(@2) error = %v", err)
	}
	// Advance clock before draining pending closes to verify closeTime is kept.
	h.clock.now = closeTime.Add(30 * time.Second)
	h.server.consumePushWindowCloses()
	h.notifier.inflight.Wait()

	received := h.endpoint.received()
	if len(received) != 2 || received[1].Kind != pushKindClear {
		t.Fatalf("pushes = %q, want finished,clear", h.kinds())
	}
	// Sent with the device's latest ticket, carrying the original hostRef and
	// the recorded close timestamp.
	if received[1].Ticket != aliasB.record.Ticket {
		t.Fatalf("clear ticket = %q, want latest ticket %q", received[1].Ticket, aliasB.record.Ticket)
	}
	var payload struct {
		HostRef string `json:"hostRef"`
		TS      int64  `json:"ts"`
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, aliasA.private, received[1].Payload), &payload); err != nil {
		t.Fatal(err)
	}
	if payload.HostRef != aliasA.record.HostRef {
		t.Fatalf("clear hostRef = %q, want original %q", payload.HostRef, aliasA.record.HostRef)
	}
	if payload.TS != closeTime.Unix() {
		t.Fatalf("clear ts = %d, want close time %d", payload.TS, closeTime.Unix())
	}
}

func TestPushWindowCloseClearsLocallyCoveredDevice(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")

	// Device is attached and covering alerts locally (Android background service).
	registerTestAttachClient(t, h.server, &recordingConn{}, "client-1", 80, 24)
	h.presenceLocal(t, device, "client-1")

	// An alert is deferred because the app raised it locally.
	h.raise("@2", pushKindAlert)
	if got := h.kinds(); got != "" {
		t.Fatalf("pushes while locally covered = %q, want none", got)
	}

	// Closing @2 drops the deferred alert and still sends a clear push so the
	// local notification is removed if the SSH connection dropped meanwhile.
	if _, err := h.server.closeWindow("@2"); err != nil {
		t.Fatalf("closeWindow(@2) error = %v", err)
	}
	h.server.consumePushWindowCloses()
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "clear" {
		t.Fatalf("pushes after closing locally covered window = %q, want clear", got)
	}
}

func TestPushInFlightFollowUpClearUsesRecordedCloseTimestamp(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")

	h.endpoint.mu.Lock()
	h.endpoint.statuses = []int{http.StatusInternalServerError}
	h.endpoint.mu.Unlock()

	retrying := make(chan struct{})
	resume := make(chan struct{})
	h.notifier.sleep = func(time.Duration) {
		close(retrying)
		<-resume
	}

	h.server.raisePush("@2", pushKindFinished, pushNativeChat{}, 0)
	<-retrying

	closeTime := h.clock.now.Add(10 * time.Second)
	h.clock.now = closeTime
	if _, err := h.server.closeWindow("@2"); err != nil {
		t.Fatalf("closeWindow(@2) error = %v", err)
	}
	h.server.consumePushWindowCloses()

	// Retry completes later at closeTime + 20s; clear must still carry closeTime.
	h.clock.now = closeTime.Add(20 * time.Second)
	close(resume)
	h.notifier.inflight.Wait()

	received := h.endpoint.received()
	if len(received) != 3 || received[2].Kind != pushKindClear {
		t.Fatalf("requests = %q, want finished,finished,clear", h.kinds())
	}
	var payload struct {
		TS int64 `json:"ts"`
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, device.private, received[2].Payload), &payload); err != nil {
		t.Fatal(err)
	}
	if payload.TS != closeTime.Unix() {
		t.Fatalf("follow-up clear ts = %d, want close time %d", payload.TS, closeTime.Unix())
	}
}

func TestPushInFlightFollowUpClearsUseDistinctCollapseKeysPerAlias(t *testing.T) {
	h := newPushTestHarness(t)
	aliasA := newPushTestDevice(t, 1)
	aliasA.record.HostRef = "hostRefAliasA"
	aliasB := aliasA
	aliasB.record.HostRef = "hostRefAliasB"
	h.register(t, aliasA)
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")

	closeTime := h.clock.now
	h.notifier.sendClearSyncContext(context.Background(), aliasA.id, aliasA.record.HostRef, h.server.session, "@2", "", closeTime)
	h.notifier.sendClearSyncContext(context.Background(), aliasB.id, aliasB.record.HostRef, h.server.session, "@2", "", closeTime)

	received := h.endpoint.received()
	if len(received) != 2 {
		t.Fatalf("received %d requests, want 2", len(received))
	}
	if received[0].Collapse == received[1].Collapse {
		t.Fatalf("follow-up clear collapse keys collided across aliases: %q", received[0].Collapse)
	}
}
