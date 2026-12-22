package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// registerEvents registers device asking for events (nil sends no list).
func (h *pushTestHarness) registerEvents(t *testing.T, device pushTestDevice, events *[]string) {
	t.Helper()
	request := pushTestRegisterRequest(device)
	request.Push.Events = events
	response := h.control(t, request)
	if response.Status != "ok" || response.Type != "push_registered" {
		t.Fatalf("register response = %+v", response)
	}
}

// raiseEveryCategory raises one event of each category, each in its own
// window so none coalesces with another.
func (h *pushTestHarness) raiseEveryCategory() {
	h.server.raisePushAlert("@2", pushAlertBell)
	h.server.raisePushAlert("@3", pushAlertNotice)
	h.server.raisePushEvent("@4", pushKindFinished, pushTestBridgeID)
	h.server.raisePushAttention("@5", pushNativeChat{BridgeID: pushTestBridgeID}, pushKindPermission, 1, acpBridgeInfo{})
	h.server.raisePushAttention("@6", pushNativeChat{BridgeID: pushTestBridgeID}, pushKindInput, 1, acpBridgeInfo{})
	h.notifier.inflight.Wait()
}

// ticketsSent lists, per request, the ticket number of the device it went to.
func (h *pushTestHarness) ticketsSent() string {
	requests := h.endpoint.received()
	tickets := make([]string, 0, len(requests))
	for _, request := range requests {
		tickets = append(tickets, strings.TrimPrefix(request.Ticket, "v1.k1.ticket"))
	}
	// Each push is posted from its own goroutine, so arrival order varies.
	slices.Sort(tickets)
	return strings.Join(tickets, ",")
}

func pushTestEvents(events ...string) *[]string { return &events }

// sortedKinds is kinds in a fixed order: each push is posted from its own
// goroutine, so pushes raised together arrive in any order.
func (h *pushTestHarness) sortedKinds() string {
	kinds := strings.Split(h.kinds(), ",")
	slices.Sort(kinds)
	return strings.Join(kinds, ",")
}

func TestPushMuteResumesUpdatedPreferencesWithoutReconnecting(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	request := pushTestRegisterRequest(device)
	request.Push.Events = pushTestEvents()
	request.Push.ResumeEvents = &pushEventCategories
	// The device clock is seven hours ahead of the host.
	request.Push.MutedUntilMs = h.clock.Now().Add(8 * time.Hour).UnixMilli()
	request.Push.MuteForMs = time.Hour.Milliseconds()
	if result := h.control(t, request); result.Type != "push_registered" {
		t.Fatalf("mute failed: %+v", result)
	}
	h.raiseEveryCategory()
	if got := h.kinds(); got != "" {
		t.Fatalf("muted device received %q", got)
	}
	// Switching presets replaces the saved categories, not the deadline.
	request.Push.ResumeEvents = pushTestEvents(pushEventAttention)
	h.control(t, request)
	path, _ := pushStatePath()
	state, err := readPushStateFile(path)
	if err != nil || len(state.Devices) != 1 ||
		state.Devices[0].MutedUntilMs != h.clock.Now().Add(time.Hour).UnixMilli() {
		t.Fatalf("mute missing from registration file: %v", err)
	}
	h.clock.Advance(time.Hour - time.Millisecond)
	h.raiseEveryCategory()
	if got := h.kinds(); got != "" {
		t.Fatalf("mute ended early: %q", got)
	}
	h.clock.Advance(time.Millisecond)
	h.raiseEveryCategory()
	if got := h.sortedKinds(); got != "input,permission" {
		t.Fatalf("pushes at expiry = %q, want approvals and questions", got)
	}
}

func TestPushMuteOnlyRequiresNewSchemaWhileActive(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	other := newPushTestDevice(t, 2)
	path, _ := pushStatePath()
	check := func(version int, until int64) {
		t.Helper()
		data, err := os.ReadFile(path)
		var state pushStateFile
		if err != nil || json.Unmarshal(data, &state) != nil ||
			state.Version != version || len(state.Devices) == 0 || state.Devices[0].MutedUntilMs != until {
			t.Fatalf("expected version %d and deadline %d, got version %d", version, until, state.Version)
		}
	}
	h.register(t, phone)
	check(3, 0)
	request := pushTestRegisterRequest(phone)
	request.Push.Events = pushTestEvents()
	request.Push.ResumeEvents = pushTestEvents(pushEventAttention)
	request.Push.MuteForMs = (48 * time.Hour).Milliseconds()
	h.control(t, request)
	h.register(t, other)
	check(4, h.clock.Now().Add(24*time.Hour).UnixMilli())
	h.clock.Advance(24 * time.Hour)
	h.register(t, other)
	check(3, 0)
}

func TestPushMutedHostAllowsOnlyItsExplicitTargetedTest(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	register := pushTestRegisterRequest(phone)
	register.Push.Events = pushTestEvents()
	register.Push.ResumeEvents = &pushEventCategories
	register.Push.MuteForMs = time.Minute.Milliseconds()
	registered := h.control(t, register)
	hash := pushTicketHash(phone.record.Ticket)
	target := pushTestTarget(h.server.session, phone.id, phone.record.HostRef, hash)
	if registered.Push == nil || registered.Push.TestTarget != target ||
		registered.Push.Events == nil || !slices.Equal(*registered.Push.Events, pushEventCategories) {
		t.Fatal("muted registration did not acknowledge target and resume choices")
	}

	h.raiseEveryCategory()
	if len(h.endpoint.received()) != 0 {
		t.Fatal("muted host sent a normal event")
	}
	result := h.control(t, controlMessage{Type: "push_test_targeted", Push: &pushControlRequest{
		DeviceID: phone.id, HostRef: phone.record.HostRef, TicketHash: hash,
	}})
	if result.Type != "push_test_result" || result.Push == nil ||
		result.Push.Result != pushResultSent || result.Push.TestTarget != target {
		t.Fatal("muted host did not acknowledge the targeted test")
	}
	h.raiseEveryCategory()
	sent := h.endpoint.received()
	if len(sent) != 1 || h.kinds() != pushKindTest {
		t.Fatalf("only the manual test should arrive during the mute, got %q", h.kinds())
	}
	var event struct{ HostRef string }
	if err := json.Unmarshal(openPushPayloadForTest(t, phone.private, sent[0].Payload), &event); err != nil || event.HostRef != phone.record.HostRef {
		t.Fatal("test went through the wrong saved host")
	}
	h.clock.Advance(time.Minute)
	h.server.raisePushAlert("@2", pushAlertBell)
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "test,alert" {
		t.Fatalf("a new bell should resume at expiry, got %q", got)
	}
}

func TestPushMuteKeepsLocalCoverageAcrossExpiry(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	// Both devices are muted. Only the first is handling alerts locally.
	for _, device := range []pushTestDevice{phone, newPushTestDevice(t, 2)} {
		request := pushTestRegisterRequest(device)
		request.Push.Events = pushTestEvents()
		request.Push.ResumeEvents = &pushEventCategories
		request.Push.MuteForMs = time.Second.Milliseconds()
		if result := h.control(t, request); result.Type != "push_registered" {
			t.Fatalf("mute failed: %+v", result)
		}
	}
	registerTestAttachClient(t, h.server, &recordingConn{}, "phone-client", 80, 24)
	notices := true
	report := func() {
		h.presenceReport(t, phone, "phone-client", pushControlRequest{
			Local: true, Alerts: true, Notices: &notices, Bridges: []string{pushTestBridgeID},
		})
	}
	report()
	h.raiseEveryCategory()
	if got := h.kinds(); got != "" || len(h.notifier.deferred) != 0 {
		t.Fatalf("muted events pushed %q or deferred %d", got, len(h.notifier.deferred))
	}

	// No fresh presence or registration at expiry. The phone still covers
	// both alert categories, finished turns, approvals and questions.
	h.clock.Advance(time.Second)
	h.raiseEveryCategory()
	if got := h.sortedKinds(); got != "alert,alert,finished,input,permission" {
		t.Fatalf("pushes at expiry = %q, want one per event", got)
	}
	if got := h.ticketsSent(); got != "2,2,2,2,2" {
		t.Fatalf("pushes at expiry went to %q, want only the idle device", got)
	}

	// With continuous local coverage, deferred events must age out without
	// a second notification even when the phone eventually disconnects.
	for elapsed := time.Duration(0); elapsed <= pushDeferWindow; elapsed += 20 * time.Second {
		h.clock.Advance(20 * time.Second)
		report()
		h.server.flushPushDeferred()
	}
	h.clock.Advance(pushLocalTTL + time.Second)
	h.server.flushPushDeferred()
	h.notifier.inflight.Wait()
	if got := h.ticketsSent(); got != "2,2,2,2,2" {
		t.Fatalf("locally covered events pushed later: %q", got)
	}
}

func TestPushMutePendingApprovalSurvivesExpiry(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	request := pushTestRegisterRequest(phone)
	request.Push.Events = pushTestEvents()
	request.Push.ResumeEvents = pushTestEvents(pushEventAttention)
	// The initial preview only supplies the absolute deadline.
	request.Push.MutedUntilMs = h.clock.Now().Add(time.Minute).UnixMilli()
	h.control(t, request)
	recheck := func() {
		h.server.raisePushAttention("@2", pushNativeChat{BridgeID: pushTestBridgeID}, pushKindPermission, 1, acpBridgeInfo{})
		h.notifier.inflight.Wait()
	}
	recheck()
	if got := h.kinds(); got != "" {
		t.Fatalf("muted approval escaped: %q", got)
	}
	h.clock.Advance(time.Minute)
	recheck()
	recheck()
	if got := h.kinds(); got != "permission" {
		t.Fatalf("still pending approval = %q, want exactly one push", got)
	}
}

func TestPushMuteDoesNotCoverUnmutedAlias(t *testing.T) {
	for _, workspace := range []string{"work", "build"} {
		t.Run(workspace, func(t *testing.T) {
			checkMutedAlias(t, workspace)
		})
	}
}

func checkMutedAlias(t *testing.T, workspace string) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	alias := phone
	alias.record.HostRef = "other"
	reportingServer := h.server
	if workspace != h.server.session {
		reportingServer, _ = newPushTestSessionServer(t, h, workspace)
	}
	request := pushTestRegisterRequest(phone)
	request.Push.Events = pushTestEvents()
	request.Push.ResumeEvents = &pushEventCategories
	request.Push.MuteForMs = time.Second.Milliseconds()
	if reply := reportingServer.pushControlResponse(request); reply.Type != "push_registered" {
		t.Fatal(reply.Type)
	}
	h.register(t, alias)
	registerTestAttachClient(t, h.server, &recordingConn{}, "client", 80, 24)
	h.presenceReport(t, phone, "client", pushControlRequest{
		Local: true, HostRef: phone.record.HostRef, Alerts: true, Bridges: []string{pushTestBridgeID},
	})
	h.raiseEveryCategory()
	if got := h.sortedKinds(); got != "alert,alert,finished,input,permission" {
		t.Fatalf("muted local listener suppressed the other alias: %q", got)
	}
	for _, sent := range h.endpoint.received() {
		var event struct{ HostRef string }
		if err := json.Unmarshal(openPushPayloadForTest(t, phone.private, sent.Payload), &event); err != nil || event.HostRef != alias.record.HostRef {
			t.Fatalf("push did not use the unmuted alias: %v", err)
		}
	}
	h.clock.Advance(time.Second)
	h.server.raisePushAlert("@7", pushAlertBell)
	h.server.raisePushEvent("@8", pushKindFinished, pushTestBridgeID)
	h.notifier.inflight.Wait()
	if len(h.endpoint.received()) != 5 {
		t.Fatal("local coverage did not resume at expiry")
	}
}

func TestPushMuteIsScopedAndCanBeRemovedEarly(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.register(t, newPushTestDevice(t, 2))
	request := pushTestRegisterRequest(device)
	request.Push.Events = pushTestEvents()
	request.Push.ResumeEvents = pushTestEvents(pushEventFinished)
	request.Push.MuteForMs = time.Hour.Milliseconds()
	h.control(t, request)
	h.server.raisePushEvent("@2", pushKindFinished, pushTestBridgeID)
	h.notifier.inflight.Wait()
	if got := h.ticketsSent(); got != "2" {
		t.Fatalf("mute affected another device: %q", got)
	}
	h.registerEvents(t, device, request.Push.ResumeEvents)
	h.server.raisePushEvent("@3", pushKindFinished, pushTestBridgeID)
	h.notifier.inflight.Wait()
	if got := h.ticketsSent(); got != "1,2,2" {
		t.Fatalf("pushes after early unmute = %q", got)
	}
}

func TestPushEventsFilterEachCategory(t *testing.T) {
	cases := []struct {
		events []string
		want   string
	}{
		{[]string{pushEventBell}, "alert"},
		{[]string{pushEventNotice}, "alert"},
		{[]string{pushEventFinished}, "finished"},
		{[]string{pushEventAttention}, "permission,input"},
		{[]string{pushEventBell, pushEventAttention}, "alert,permission,input"},
	}
	for _, tc := range cases {
		t.Run(strings.Join(tc.events, "+"), func(t *testing.T) {
			h := newPushTestHarness(t)
			h.registerEvents(t, newPushTestDevice(t, 1), pushTestEvents(tc.events...))
			h.raiseEveryCategory()
			if got := h.sortedKinds(); got != sortKinds(tc.want) {
				t.Fatalf("pushes = %q, want %q", got, tc.want)
			}
		})
	}
	// The bell and notice cases above both send one alert; check each comes
	// from the right window.
	for _, tc := range []struct {
		event  string
		window string
	}{{pushEventBell, "@2"}, {pushEventNotice, "@3"}} {
		t.Run(tc.event+" window", func(t *testing.T) {
			testPushAlertComesFromWindow(t, tc.event, tc.window)
		})
	}
}

// testPushAlertComesFromWindow checks that a registration wanting only
// category is sent the alert raised in window.
func testPushAlertComesFromWindow(t *testing.T, category string, window string) {
	t.Helper()
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, pushTestEvents(category))
	h.raiseEveryCategory()
	requests := h.endpoint.received()
	if len(requests) != 1 {
		t.Fatalf("pushes = %d, want 1", len(requests))
	}
	var event struct {
		Window string `json:"window"`
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, device.private, requests[0].Payload), &event); err != nil {
		t.Fatal(err)
	}
	if event.Window != window {
		t.Fatalf("%s alert came from %s, want %s", category, event.Window, window)
	}
}

func TestPushAlertWithBellAndNoticeReachesEitherPreference(t *testing.T) {
	h := newPushTestHarness(t)
	h.registerEvents(t, newPushTestDevice(t, 1), pushTestEvents(pushEventBell))
	h.registerEvents(t, newPushTestDevice(t, 2), pushTestEvents(pushEventNotice))
	h.registerEvents(t, newPushTestDevice(t, 3), pushTestEvents(pushEventAttention))
	// One chunk of output rang the bell and posted a notification.
	h.server.raisePushAlert("@2", pushAlertBell|pushAlertNotice)
	h.notifier.inflight.Wait()
	if got := h.ticketsSent(); got != "1,2" {
		t.Fatalf("alert went to devices %q, want 1,2", got)
	}
}

func TestPushRegistrationWithoutEventsWantsEverything(t *testing.T) {
	h := newPushTestHarness(t)
	h.registerEvents(t, newPushTestDevice(t, 1), nil)
	h.raiseEveryCategory()
	if got := h.sortedKinds(); got != "alert,alert,finished,input,permission" {
		t.Fatalf("pushes = %q, want every category", got)
	}
	path, _ := pushStatePath()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), `"events"`) {
		t.Fatalf("a registration without a list stored one: %s", data)
	}
}

func TestPushEmptyEventsListWantsNothingButTheTest(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, pushTestEvents())
	h.raiseEveryCategory()
	if got := h.kinds(); got != "" {
		t.Fatalf("a registration wanting nothing received %q", got)
	}
	path, _ := pushStatePath()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"events": []`) {
		t.Fatalf("an empty list was not stored as one: %s", data)
	}
	// Send test still reaches the device: it checks the path, not a preference.
	if result := h.notifier.sendTest(device.id, "work", "", ""); result != pushResultSent {
		t.Fatalf("test = %q, want %q", result, pushResultSent)
	}
}

func TestPushRegisteringAgainReplacesTheEvents(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, pushTestEvents(pushEventBell))
	h.server.raisePushAlert("@2", pushAlertNotice)
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "" {
		t.Fatalf("a notice reached a bell-only registration: %q", got)
	}
	// Unknown categories are ignored, not stored.
	h.registerEvents(t, device, pushTestEvents("bogus", pushEventNotice, pushEventNotice))
	if ids := h.registeredIDs(t); len(ids) != 1 {
		t.Fatalf("registrations = %v, want the one replaced", ids)
	}
	path, _ := pushStatePath()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var state pushStateFile
	if err := json.Unmarshal(data, &state); err != nil {
		t.Fatal(err)
	}
	if events := state.Devices[0].Events; events == nil || strings.Join(*events, ",") != pushEventNotice {
		t.Fatalf("stored events = %v, want [notice]", events)
	}
	h.server.raisePushAlert("@3", pushAlertNotice)
	h.server.raisePushAlert("@4", pushAlertBell)
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "alert" {
		t.Fatalf("after re-registering, pushes = %q, want the notice only", got)
	}
}

func TestPushTwoSavedHostsOfOneMachineKeepTheirOwnEvents(t *testing.T) {
	h := newPushTestHarness(t)
	lan := newPushTestDevice(t, 1)
	tailscale := lan
	tailscale.record.HostRef = "hostref-tailscale"
	h.registerEvents(t, lan, pushTestEvents(pushEventNotice))
	h.clock.Advance(time.Second)
	h.registerEvents(t, tailscale, pushTestEvents(pushEventBell))
	// The newer saved host does not want notices; the event goes through the
	// one that does, still once.
	h.server.raisePushAlert("@2", pushAlertNotice)
	h.notifier.inflight.Wait()
	requests := h.endpoint.received()
	if len(requests) != 1 {
		t.Fatalf("pushes = %d, want 1", len(requests))
	}
	var event struct {
		HostRef string `json:"hostRef"`
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, lan.private, requests[0].Payload), &event); err != nil {
		t.Fatal(err)
	}
	if event.HostRef != lan.record.HostRef {
		t.Fatalf("notice named saved host %q, want %q", event.HostRef, lan.record.HostRef)
	}
}

func TestPushNoticesClaimCoversDesktopNotificationsSeparately(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	h.register(t, phone)
	registerTestAttachClient(t, h.server, &recordingConn{}, "phone-client", 80, 24)
	notices := false
	// The app raises bell alerts itself but not desktop notifications (the
	// user turned shell notifications off on this device).
	h.presenceReport(t, phone, "phone-client", pushControlRequest{Local: true, Alerts: true, Notices: &notices})
	h.server.raisePushAlert("@2", pushAlertBell)
	h.server.raisePushAlert("@3", pushAlertNotice)
	h.notifier.inflight.Wait()
	if got := h.ticketsSent(); got != "1" || h.kinds() != "alert" {
		t.Fatalf("pushes = %q, want only the notice", h.kinds())
	}
	// An alert carrying both needs both covered.
	h.server.raisePushAlert("@4", pushAlertBell|pushAlertNotice)
	h.notifier.inflight.Wait()
	if got := h.sortedKinds(); got != "alert,alert" {
		t.Fatalf("a bell+notice alert half covered = %q, want it sent", got)
	}

	notices = true
	h.presenceReport(t, phone, "phone-client", pushControlRequest{Local: true, Notices: &notices})
	h.server.raisePushAlert("@5", pushAlertNotice)
	h.server.raisePushAlert("@6", pushAlertBell)
	h.notifier.inflight.Wait()
	if got := h.sortedKinds(); got != "alert,alert,alert" {
		t.Fatalf("with notices covered, pushes = %q, want the bell only added", got)
	}
}

func TestPushAlertsClaimWithoutNoticesCoversBoth(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	h.register(t, phone)
	registerTestAttachClient(t, h.server, &recordingConn{}, "phone-client", 80, 24)
	// An app from before the notices field.
	h.presenceReport(t, phone, "phone-client", pushControlRequest{Local: true, Alerts: true})
	h.server.raisePushAlert("@2", pushAlertBell)
	h.server.raisePushAlert("@3", pushAlertNotice)
	h.server.raisePushAlert("@4", pushAlertBell|pushAlertNotice)
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "" {
		t.Fatalf("covered alerts sent: %q", got)
	}
}

func TestPushDeferredNoticeIsSentWhenItsClaimLapses(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	h.register(t, phone)
	registerTestAttachClient(t, h.server, &recordingConn{}, "phone-client", 80, 24)
	covered := true
	h.presenceReport(t, phone, "phone-client", pushControlRequest{Local: true, Alerts: true, Notices: &covered})
	h.server.raisePushAlert("@2", pushAlertNotice)
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "" {
		t.Fatalf("covered notice sent at once: %q", got)
	}
	// The app still raises bells, but no longer notices.
	covered = false
	h.presenceReport(t, phone, "phone-client", pushControlRequest{Local: true, Alerts: true, Notices: &covered})
	h.server.flushPushDeferred()
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "alert" {
		t.Fatalf("deferred notice after its claim lapsed = %q, want alert", got)
	}
}

func TestPushVersion2FileKeepsItsRegistrations(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	salt := make([]byte, 32)
	salt[0] = 7
	path, err := pushStatePath()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(path), pushStateDirMode); err != nil {
		t.Fatal(err)
	}
	// A 0.1.230 helper registered this device for the "work" session.
	now := h.clock.Now().Unix()
	v2 := fmt.Sprintf(`{"version":2,"salt":%q,"devices":[{"deviceId":%q,"ticket":%q,"publicKey":%q,"hostRef":%q,"sessionKey":%q,"registeredAt":%d,"updatedAt":%d}]}`,
		base64.RawURLEncoding.EncodeToString(salt), device.id, device.record.Ticket,
		device.record.PublicKey, device.record.HostRef, pushSessionKey(salt, "work"), now, now)
	if err := os.WriteFile(path, []byte(v2), pushStateFileMode); err != nil {
		t.Fatal(err)
	}
	h.raiseEveryCategory()
	if got := h.sortedKinds(); got != "alert,alert,finished,input,permission" {
		t.Fatalf("a version 2 registration received %q, want everything", got)
	}

	// The next write stamps version 3, which helpers that only know version
	// 2 refuse to read or write, and keeps the version 2 record.
	h.registerEvents(t, newPushTestDevice(t, 2), pushTestEvents(pushEventAttention))
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var state pushStateFile
	if err := json.Unmarshal(data, &state); err != nil {
		t.Fatal(err)
	}
	if state.Version != pushStateEventsVersion || len(state.Devices) != 2 || state.Devices[0].Events != nil {
		t.Fatalf("after a write, file = %s", data)
	}
}

func TestPushVersion3KeepsDisabledKinds(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	salt := make([]byte, 32)
	record := device.record
	record.SessionKey = pushSessionKey(salt, "work")
	record.UpdatedAt = h.clock.Now().Unix()
	record.Events = pushTestEvents(pushEventAttention)
	path, err := pushStatePath()
	if err != nil {
		t.Fatal(err)
	}
	if err := writePushStateFile(path, pushStateFile{
		Version: 3,
		Salt:    base64.RawURLEncoding.EncodeToString(salt),
		Devices: []pushDeviceRecord{record},
	}); err != nil {
		t.Fatal(err)
	}
	h.raiseEveryCategory()
	if got := h.sortedKinds(); got != "input,permission" {
		t.Fatalf("version 3 push kinds = %q, want approvals and questions", got)
	}
}

func TestPushRegisteredEchoesTheEventsItWillSend(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	echo := func(events *[]string) string {
		t.Helper()
		request := pushTestRegisterRequest(device)
		request.Push.Events = events
		response := h.control(t, request)
		if response.Type != "push_registered" {
			t.Fatalf("register response = %+v", response)
		}
		if response.Push == nil || response.Push.Result != pushResultRegistered ||
			response.Push.TestTarget != pushTestTarget(h.server.session, device.id, device.record.HostRef, pushTicketHash(device.record.Ticket)) {
			t.Fatal("missing registration or test target")
		}
		data, err := json.Marshal(response.Push.Events)
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
	// The app reads the echo to know this helper can filter.
	if got := echo(nil); got != `["attention","finished","bell","notice"]` {
		t.Fatalf("echo without events = %s", got)
	}
	if got := echo(pushTestEvents(pushEventNotice, "bogus")); got != `["notice"]` {
		t.Fatalf("echo with events = %s", got)
	}
	if got := echo(pushTestEvents()); got != `[]` {
		t.Fatalf("echo with no events = %s", got)
	}
}

func sortKinds(kinds string) string {
	list := strings.Split(kinds, ",")
	slices.Sort(list)
	return strings.Join(list, ",")
}

func TestPushAlertPayloadNamesItsCategory(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 1)
	h.registerEvents(t, device, nil)
	h.server.raisePushAlert("@2", pushAlertBell)
	h.server.raisePushAlert("@3", pushAlertNotice)
	h.server.raisePushAlert("@4", pushAlertBell|pushAlertNotice)
	h.notifier.inflight.Wait()
	got := map[string]string{}
	for _, request := range h.endpoint.received() {
		var event struct {
			Window string   `json:"window"`
			Alert  []string `json:"alert"`
		}
		if err := json.Unmarshal(openPushPayloadForTest(t, device.private, request.Payload), &event); err != nil {
			t.Fatal(err)
		}
		got[event.Window] = strings.Join(event.Alert, ",")
	}
	want := map[string]string{"@2": "bell", "@3": "notice", "@4": "bell,notice"}
	for window, alert := range want {
		if got[window] != alert {
			t.Fatalf("alert categories = %v, want %v", got, want)
		}
	}
}

// Exercise the actual posting queue, not just recipient selection.
func TestPushMuteRechecksBeforeEveryAttempt(t *testing.T) {
	for _, retry := range []bool{false, true} {
		t.Run(fmt.Sprintf("retry=%t", retry), func(t *testing.T) {
			h := newPushTestHarness(t, 503)
			phone := newPushTestDevice(t, 1)
			h.register(t, phone)
			n := h.notifier
			blocked := make(chan struct{})
			resume := make(chan struct{})
			if retry {
				n.sleep = func(time.Duration) {
					select {
					case <-blocked:
						return
					default:
						close(blocked)
						<-resume
					}
				}
			} else {
				n.posts = make(chan struct{}, 1)
				n.posts <- struct{}{}
				close(blocked)
			}

			chat := pushNativeChat{BridgeID: pushTestBridgeID}
			h.server.raisePushAttention("@2", chat, pushKindPermission, 1, acpBridgeInfo{})
			select {
			case <-blocked:
			case <-time.After(5 * time.Second):
				close(resume)
				t.Fatal("retry did not start")
			}
			request := pushTestRegisterRequest(phone)
			request.Push.Events = pushTestEvents()
			request.Push.ResumeEvents = &pushEventCategories
			request.Push.MuteForMs = time.Minute.Milliseconds()
			reply := h.control(t, request)
			close(resume)
			if !retry {
				<-n.posts
			}
			n.inflight.Wait()
			if reply.Type != "push_registered" {
				t.Fatal(reply.Type)
			}
			want := ""
			if retry {
				want = "permission"
			} // Only the initial 503.
			if got := h.kinds(); got != want {
				t.Fatalf("attempts while muted: got %q want %q", got, want)
			}
			h.endpoint.mu.Lock()
			h.endpoint.statuses = nil
			h.endpoint.mu.Unlock()
			result := h.control(t, controlMessage{
				Type: "push_test",
				Push: &pushControlRequest{DeviceID: phone.id},
			})
			if result.Type != "push_test_result" || result.Push == nil || result.Push.Result != pushResultSent {
				t.Fatalf("explicit test while muted = %+v", result)
			}
			h.clock.Advance(time.Minute)
			h.server.raisePushAttention("@2", chat, pushKindPermission, 1, acpBridgeInfo{})
			n.inflight.Wait()
			if got := h.kinds(); !strings.HasSuffix(got, "test,permission") {
				t.Fatalf("approval never retried after expiry: %q", got)
			}
		})
	}
}

func TestPushQueuedCompletionUsesOnlyAnAlreadyEligibleAlias(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	other := phone
	other.record.HostRef = "same-workspace"
	h.register(t, other)
	h.clock.Advance(time.Second)
	h.register(t, phone)
	n := h.notifier
	n.posts = make(chan struct{}, 1)
	n.posts <- struct{}{}
	h.server.raisePushEvent("@2", pushKindFinished, pushTestBridgeID)
	request := pushTestRegisterRequest(phone)
	request.Push.MuteForMs = time.Minute.Milliseconds()
	h.control(t, request)
	late := phone
	late.record.HostRef = "registered-too-late"
	h.clock.Advance(time.Second)
	h.register(t, late)
	<-n.posts
	n.inflight.Wait()
	sent := h.endpoint.received()
	if len(sent) != 1 {
		t.Fatalf("sent %d completions, want 1", len(sent))
	}
	var event struct{ HostRef string }
	if err := json.Unmarshal(openPushPayloadForTest(t, phone.private, sent[0].Payload), &event); err != nil || event.HostRef != other.record.HostRef {
		t.Fatalf("wrong alias after mute: %q", event.HostRef)
	}
}

func TestPushAttentionFailuresStillCoalesce(t *testing.T) {
	h := newPushTestHarness(t, 503, 503, 503)
	h.register(t, newPushTestDevice(t, 1))
	raise := func() {
		h.server.raisePushAttention("@2", pushNativeChat{BridgeID: pushTestBridgeID}, pushKindPermission, 1, acpBridgeInfo{})
		h.notifier.inflight.Wait()
	}
	raise()
	h.clock.Advance(time.Second)
	raise()
	if got := len(h.endpoint.received()); got != 3 {
		t.Fatalf("early retry after relay failure: %d attempts", got)
	}
	h.clock.Advance(pushCoalesceWindow)
	raise()
	if got := len(h.endpoint.received()); got != 4 {
		t.Fatalf("after coalescing expired: %d attempts", got)
	}
}

func TestPushQueuedCombinedAlertPreservesOtherAliasCategory(t *testing.T) {
	h := newPushTestHarness(t)
	bells := newPushTestDevice(t, 1)
	notices := bells
	notices.record.HostRef = "notice-only"
	h.registerEvents(t, notices, pushTestEvents(pushEventNotice))
	h.clock.Advance(time.Second)
	h.registerEvents(t, bells, pushTestEvents(pushEventBell))

	h.notifier.posts = make(chan struct{}, 1)
	h.notifier.posts <- struct{}{}
	h.server.raisePushAlert("@2", pushAlertBell|pushAlertNotice)
	request := pushTestRegisterRequest(bells)
	request.Push.Events = pushTestEvents()
	request.Push.ResumeEvents = pushTestEvents(pushEventBell)
	request.Push.MuteForMs = time.Minute.Milliseconds()
	reply := h.control(t, request)
	<-h.notifier.posts
	h.notifier.inflight.Wait()
	sent := h.endpoint.received()
	if reply.Type != "push_registered" || len(sent) != 1 {
		t.Fatalf("mute result %q, got %d alerts, want one", reply.Type, len(sent))
	}
	var event struct {
		HostRef string
		Alert   []string
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, notices.private, sent[0].Payload), &event); err != nil {
		t.Fatal(err)
	}
	if event.HostRef != notices.record.HostRef || !slices.Equal(event.Alert, []string{pushEventNotice}) {
		t.Fatalf("expected only the surviving alias's notice, got %+v", event)
	}
}

func TestPushDeferredKeepsAliasEligibility(t *testing.T) {
	for _, mode := range []string{"muted completion", "eligible completion", "coalesced alerts"} {
		t.Run(mode, func(t *testing.T) {
			h := newPushTestHarness(t)
			first := newPushTestDevice(t, 1)
			second := first
			second.record.HostRef = "other"
			mute := func(device pushTestDevice, duration time.Duration) {
				request := pushTestRegisterRequest(device)
				request.Push.Events = pushTestEvents()
				request.Push.ResumeEvents = &pushEventCategories
				request.Push.MuteForMs = duration.Milliseconds()
				if h.control(t, request).Type != "push_registered" {
					t.Fatal("mute registration failed")
				}
			}
			if mode == "eligible completion" {
				h.register(t, second)
			} else {
				mute(second, time.Second)
			}
			h.register(t, first)
			registerTestAttachClient(t, h.server, &recordingConn{}, "phone", 80, 24)
			h.presenceReport(t, first, "phone", pushControlRequest{
				Local: true, HostRef: first.record.HostRef, Alerts: true, Bridges: []string{pushTestBridgeID},
			})
			if mode == "coalesced alerts" {
				h.server.raisePushAlert("@2", pushAlertBell)
			} else {
				h.server.raisePushEvent("@2", pushKindFinished, pushTestBridgeID)
			}
			h.clock.Advance(time.Second)
			if mode == "coalesced alerts" {
				h.server.raisePushAlert("@2", pushAlertNotice)
			}
			h.notifier.inflight.Wait()
			if len(h.notifier.deferred) != 1 || len(h.endpoint.received()) != 0 {
				t.Fatal("expected one locally covered event")
			}
			mute(first, time.Minute)
			h.clock.Advance(pushLocalTTL + time.Second)
			h.server.flushPushDeferred()
			h.notifier.inflight.Wait()
			sent := h.endpoint.received()
			if mode == "muted completion" {
				if len(sent) != 0 {
					t.Fatal("completion escaped through a previously muted alias")
				}
				return
			}
			if len(sent) != 1 {
				t.Fatalf("got %d sends, want 1", len(sent))
			}
			var event struct {
				HostRef string
				Alert   []string
			}
			if err := json.Unmarshal(openPushPayloadForTest(t, second.private, sent[0].Payload), &event); err != nil {
				t.Fatal(err)
			}
			if event.HostRef != second.record.HostRef {
				t.Fatalf("wrong alias: %+v", event)
			}
			if mode == "coalesced alerts" && !slices.Equal(event.Alert, []string{pushEventNotice}) {
				t.Fatalf("only the later notice was eligible: %+v", event)
			}
		})
	}
}

func TestPushHoldKeepsMuteAtArrival(t *testing.T) {
	for _, queued := range []bool{false, true} {
		t.Run(fmt.Sprintf("queued=%t", queued), func(t *testing.T) {
			h := newPushTestHarness(t)
			phone := newPushTestDevice(t, 1)
			request := pushTestRegisterRequest(phone)
			request.Push.Events = pushTestEvents()
			request.Push.ResumeEvents = &pushEventCategories
			request.Push.MuteForMs = time.Second.Milliseconds()
			h.control(t, request)
			if queued {
				h.server.notePushAlert("@2", pushAlertBell|pushAlertNotice)
				h.server.notePushProgramStatus("@3", pushKindFinished)
				h.clock.Advance(time.Second)
				h.deliverQueued()
			} else {
				h.holdAlert("@2", pushAlertBell|pushAlertNotice)
			}
			h.clock.Advance(pushAlertHold + time.Millisecond)
			h.releaseHeld()
			if got := h.kinds(); got != "" {
				t.Fatalf("mute expiry replayed %q", got)
			}
			h.holdAlert("@2", pushAlertBell)
			h.clock.Advance(pushAlertHold)
			h.releaseHeld()
			if got := h.kinds(); got != pushKindAlert {
				t.Fatalf("fresh bell after expiry: %q", got)
			}
		})
	}
}

func TestPushHeldCategoriesStayWithEligibleAlias(t *testing.T) {
	h := newPushTestHarness(t)
	first := newPushTestDevice(t, 1)
	second := first
	second.record.HostRef = "other"
	h.register(t, first)
	mute := func(device pushTestDevice, duration time.Duration) {
		request := pushTestRegisterRequest(device)
		request.Push.Events = pushTestEvents()
		request.Push.ResumeEvents = &pushEventCategories
		request.Push.MuteForMs = duration.Milliseconds()
		h.control(t, request)
	}
	mute(second, time.Second)
	h.holdAlert("@2", pushAlertBell)
	h.clock.Advance(time.Second)
	mute(first, time.Minute)
	h.holdAlert("@2", pushAlertNotice)
	h.clock.Advance(pushAlertHold)
	h.releaseHeld()
	sent := h.endpoint.received()
	if len(sent) != 1 {
		t.Fatalf("got %d sends, want the notice", len(sent))
	}
	var event struct {
		HostRef string
		Alert   []string
	}
	if err := json.Unmarshal(openPushPayloadForTest(t, second.private, sent[0].Payload), &event); err != nil {
		t.Fatal(err)
	}
	if event.HostRef != second.record.HostRef || !slices.Equal(event.Alert, []string{pushEventNotice}) {
		t.Fatalf("wrong alias or replayed muted category: %+v", event)
	}
}
