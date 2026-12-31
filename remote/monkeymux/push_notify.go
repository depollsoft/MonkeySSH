package main

// Push notifications for agent events (docs/push-notifications.md).
//
// The app registers each device with push_register. When a native agent
// waits for the user, finishes a turn, or a window rings the bell or posts a
// desktop notification, the server encrypts a small event to every registered
// device that is not already covering it and posts it to the pushNotify
// Firebase Function. Nothing readable about the session leaves the host apart
// from the coarse event kind.

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
)

const (
	pushKindPermission = "permission"
	pushKindInput      = "input"
	pushKindFinished   = "finished"
	pushKindAlert      = "alert"
	pushKindTest       = "test"
	pushKindClear      = "clear"

	defaultPushEndpoint = "https://us-central1-monkeyssh.cloudfunctions.net/pushNotify"
	pushEndpointEnv     = "MONKEYMUX_PUSH_ENDPOINT"
	// pushPresenceHeartbeat is how often an app reports its presence unless it
	// says otherwise. The limits below allow for it; an app that reports less
	// often, to spare its radio, extends them by the difference, but never so
	// far that a deferred event expires (pushDeferWindow) before the claim that
	// deferred it.
	pushPresenceHeartbeat    = 20 * time.Second
	pushMaxPresenceHeartbeat = 90 * time.Second
	pushPresenceTTL          = 45 * time.Second
	// A background ("local") report lapses after one app heartbeat plus slack:
	// iOS suspends a backgrounded app within about 30 seconds and Android can
	// kill it, and a stale claim must not swallow events.
	pushLocalTTL = 25 * time.Second
	// One-off events skipped because the app claimed to alert locally are kept
	// this long and sent if that claim lapses first.
	pushDeferWindow        = 2 * time.Minute
	pushViewGrace          = 30 * time.Second
	pushCoalesceWindow     = 30 * time.Second
	pushHourlyCap          = 20
	pushRequestTimeout     = 10 * time.Second
	pushDefaultBackoff     = 60 * time.Second
	pushMaxBackoff         = time.Hour
	pushMaxConcurrentPosts = 4
	pushBridgePollInterval = 2 * time.Second
	pushResponseBodyLimit  = 4096
	pushEventQueueSize     = 64
	// pushStatusAlertGrace is how long after a finished turn reached a
	// device a bell or desktop notification from that window is taken for
	// the turn's own (see alertRedundantLocked).
	pushStatusAlertGrace = 15 * time.Second
	// pushStatusWait bounds how much longer a window alert is held while a
	// status push for its window is still on its way.
	pushStatusWait = 5 * time.Second
	// pushDrainTimeout bounds how long a closing server waits for its pushes
	// in flight.
	pushDrainTimeout = 2 * time.Second
)

// pushAlertHold is how long a window alert waits before it is pushed: an
// agent that needs the user or finishes often rings first and reports its
// status in the next chunk, and that status is the better notification.
var pushAlertHold = 1500 * time.Millisecond

// pushOrchestratorNotifyTimeout bounds synchronous multi-device delivery for
// push_orchestrator_notify so the server finishes and cancels any remaining
// HTTP requests before orchestratorCallTimeout (15s) expires.
var pushOrchestratorNotifyTimeout = 12 * time.Second

var pushControlCommandSeq atomic.Uint64

// pushAttentionHold is how long a native agent's permission or input request
// must stay pending before it is pushed.
// An attached app answers a request it approves on its own (YOLO) within a
// round trip, so a poll that catches one on its way is not the agent waiting
// on the user.
const pushAttentionHold = 3 * time.Second

// Event categories a registration can ask for (push_register's events).
// Permission and input requests are "attention"; a window alert is "bell"
// when a BEL raised it and "notice" when a desktop notification (OSC 9, 777
// notify, 99) did. Test pushes are always sent.
const (
	pushEventAttention = "attention"
	pushEventFinished  = "finished"
	pushEventBell      = "bell"
	pushEventNotice    = "notice"
)

// pushEventCategories is every category, in the order records store them.
var pushEventCategories = []string{pushEventAttention, pushEventFinished, pushEventBell, pushEventNotice}

// pushAlertCategories says what raised a window alert. A window's pending
// alert can carry both.
type pushAlertCategories uint8

const (
	pushAlertBell pushAlertCategories = 1 << iota
	pushAlertNotice
	// pushAlertAny is an alert whose cause was not recorded.
	pushAlertAny = pushAlertBell | pushAlertNotice
)

// normalizePushEvents keeps the known categories of a push_register events
// list, once each and in canonical order. Nil (no list) stays nil, meaning
// every category.
func normalizePushEvents(events *[]string) *[]string {
	if events == nil {
		return nil
	}
	known := make([]string, 0, len(pushEventCategories))
	for _, category := range pushEventCategories {
		if slices.Contains(*events, category) {
			known = append(known, category)
		}
	}
	return &known
}

// wants reports whether the record asked for category. A record from an app
// that sent no events list wants everything.
func (r pushDeviceRecord) wants(category string) bool {
	return r.Events == nil || slices.Contains(*r.Events, category)
}

// wantedAlerts is the part of an alert's categories the record asked for.
func (r pushDeviceRecord) wantedAlerts(categories pushAlertCategories) pushAlertCategories {
	var wanted pushAlertCategories
	if categories&pushAlertBell != 0 && r.wants(pushEventBell) {
		wanted |= pushAlertBell
	}
	if categories&pushAlertNotice != 0 && r.wants(pushEventNotice) {
		wanted |= pushAlertNotice
	}
	return wanted
}

func (alerts pushAlertCategories) names() []string {
	var alertNames []string
	if alerts&pushAlertBell != 0 {
		alertNames = append(alertNames, pushEventBell)
	}
	if alerts&pushAlertNotice != 0 {
		alertNames = append(alertNames, pushEventNotice)
	}
	return alertNames
}

// wantsEvent reports whether the record asked for an event of kind; alerts
// are the categories an alert carries.
func (r pushDeviceRecord) wantsEvent(kind string, alerts pushAlertCategories) bool {
	switch kind {
	case pushKindPermission, pushKindInput:
		return r.wants(pushEventAttention)
	case pushKindFinished:
		return r.wants(pushEventFinished)
	case pushKindAlert:
		return r.wantedAlerts(alerts) != 0
	default:
		return true
	}
}

// pushRecipients keeps the registrations that want an event, one per device
// (see pushDevicesByID).
func pushRecipients(devices []pushDeviceRecord, kind string, alerts pushAlertCategories, now time.Time) []pushDeviceRecord {
	wanted := make([]pushDeviceRecord, 0, len(devices))
	for _, record := range devices {
		if record.MutedUntilMs <= now.UnixMilli() && record.wantsEvent(kind, alerts) {
			wanted = append(wanted, record)
		}
	}
	return pushDevicesByID(wanted)
}

// pushAlertEvent is a window event queued by the PTY reader: an alert with its
// categories, or, when kind is set, a program status change of that push kind.
type pushAlertEvent struct {
	windowID   string
	categories pushAlertCategories
	kind       string
	// Capture the rules and clock before waiting for the push loop. The
	// reader does no file I/O and leaves all filtering to the consumer.
	rules *[]pushDeviceRecord
	at    time.Time
}

// Results reported by push_test and push_register.
const (
	pushResultSent          = "sent"
	pushResultNotRegistered = "not_registered"
	pushResultBadTicket     = "bad_ticket"
	pushResultUnregistered  = "unregistered"
	pushResultRateLimited   = "rate_limited"
	pushResultCapped        = "capped"
	// The device was sent the same kind for the window a moment ago.
	pushResultFiltered  = "filtered"
	pushResultCoalesced = "coalesced"
	pushResultFailed    = "failed"
	// The function refused the event itself (400, 413, 415, other 4xx);
	// sending it again cannot help.
	pushResultRejected   = "rejected"
	pushResultRegistered = "registered"
	// The ticket offered to push_register was refused by the function; the
	// app must fetch a new one (and, for a dead token, a new token first).
	pushResultStaleTicket       = "stale_ticket"
	pushResultTokenUnregistered = "token_unregistered"
)

// pushBudget separates rate limits so routine events (finished turns, bells)
// can never use up the allowance approval requests depend on.
type pushBudget int

const (
	pushBudgetUrgent pushBudget = iota
	pushBudgetRoutine
	// Tests have their own budget so tapping "Send test" cannot hold back an
	// approval request.
	pushBudgetTest
	// Window-close clears have their own budget so closing windows cannot hold
	// back approval requests or routine events.
	pushBudgetClear
)

func pushBudgetFor(kind string) pushBudget {
	switch kind {
	case pushKindPermission, pushKindInput:
		return pushBudgetUrgent
	case pushKindTest:
		return pushBudgetTest
	case pushKindClear:
		return pushBudgetClear
	default:
		return pushBudgetRoutine
	}
}

// pushRetryDelays are the waits before the second and third attempts after a
// server error or network failure.
var pushRetryDelays = []time.Duration{time.Second, 3 * time.Second}

// pushBridgeStatus reads a native bridge's status; replaced in tests.
var pushBridgeStatus = acpBridgeStatus

// pushRecordBridgeDelivered stores a delivery record in a bridge; replaced in
// tests.
var pushRecordBridgeDelivered = recordAcpBridgePushDelivered

// A bridge can own several forked chats. An empty SessionRef on a native
// event means that the bridge could not attribute it to one conversation.
type pushNativeChat struct {
	BridgeID   string `json:"bridgeId,omitempty"`
	SessionRef string `json:"acpSessionRef,omitempty"`
}

var pushSessionRefPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

type pushViewedTarget struct {
	windowID string
	chat     pushNativeChat
}

// pushControlRequest carries push fields on a control message.
type pushControlRequest struct {
	pushNativeChat
	DeviceID  string `json:"deviceId,omitempty"`
	Ticket    string `json:"ticket,omitempty"`
	PublicKey string `json:"publicKey,omitempty"`
	HostRef   string `json:"hostRef,omitempty"`
	// A targeted push_test identifies the registration without repeating its ticket.
	TicketHash string `json:"ticketHash,omitempty"`
	// Events lists the categories push_register asks for
	// (pushEventCategories); absent means all of them.
	Events *[]string `json:"events,omitempty"`
	// Older helpers see empty Events. ResumeEvents holds the actual choices.
	MutedUntilMs int64     `json:"mutedUntilMs,omitempty"` // initial 0.1.311 previews
	MuteForMs    int64     `json:"muteForMs,omitempty"`
	ResumeEvents *[]string `json:"resumeEvents,omitempty"`
	Foreground   bool      `json:"foreground,omitempty"`
	// Local reports that the app is alive in the background with this attach.
	// Alerts says it raises its own bell alerts for this connection (its
	// window bar is mounted) and Notices its own desktop notifications;
	// without Notices (an older app), Alerts covers both. Bridges lists the
	// native agent bridges whose events it raises itself.
	Local   bool     `json:"local,omitempty"`
	Alerts  bool     `json:"alerts,omitempty"`
	Notices *bool    `json:"notices,omitempty"`
	Bridges []string `json:"bridges,omitempty"`
	// Raised names the events (pushEventName) the app raised a notification for
	// itself, and how many milliseconds ago. They need no push any more, even
	// if its claim lapses because the phone went back to sleep.
	Raised map[string]int64 `json:"raised,omitempty"`
	// HeartbeatSeconds is how often the app would like to repeat this report.
	// The acknowledgement names the heartbeat that is actually allowed.
	HeartbeatSeconds int `json:"heartbeatSeconds,omitempty"`
	// Kind, Message, and Force are used by push_orchestrator_notify.
	Kind    string `json:"kind,omitempty"`
	Message string `json:"message,omitempty"`
	Force   bool   `json:"force,omitempty"`
}

// pushControlResult carries push fields on a control response.
type pushControlResult struct {
	Result string `json:"result,omitempty"`
	// TestTarget acknowledges the exact workspace, device, alias and ticket
	// checked by push_register or push_test_targeted. Absent on legacy tests.
	TestTarget string `json:"testTarget,omitempty"`
	// Events echoes, on push_registered, the categories the registration
	// will receive. Helpers before 0.1.233 ignore the request's events and
	// echo nothing, which tells the app they cannot filter.
	Events            *[]string `json:"events,omitempty"`
	RegisteredDevices int       `json:"registeredDevices,omitempty"`
	DeliveredDevices  int       `json:"deliveredDevices,omitempty"`
	SkippedAttending  int       `json:"skippedAttending,omitempty"`
	SkippedPreference int       `json:"skippedPreference,omitempty"`
	RateLimited       int       `json:"rateLimited,omitempty"`
	HeartbeatSeconds  int       `json:"heartbeatSeconds,omitempty"`
}

// pushPresence is what one device last told this server about itself.
type pushPresence struct {
	clientID     string
	foreground   bool
	local        bool
	localHostRef string
	// localBells and localNotices say the backgrounded app raises a window's
	// bell alerts and desktop notifications itself.
	localBells   bool
	localNotices bool
	// localBridges are the bridges the backgrounded app raises events for.
	localBridges map[string]bool
	reportedAt   time.Time
	// slack extends how long a report stays valid for an app with a long
	// heartbeat.
	slack time.Duration
	// viewed records when a report last saw the device viewing each window.
	viewed map[pushViewedTarget]time.Time
	// turned records when the device last began to show each window or chat
	// because its user opened the app, or a chat in it, or left one.
	turned map[pushViewedTarget]time.Time
	// covered records until when the device showed what a chat then covered. It
	// gives no grace, but an event from before that was seen.
	covered map[pushViewedTarget]time.Time
	// chat is the native chat the device shows, or zero for the terminal, and
	// since is when it began to.
	chat  pushNativeChat
	since time.Time
}

type pushCoalesceKey struct {
	deviceID string
	windowID string
	kind     string
}

type pushBudgetKey struct {
	deviceID string
	budget   pushBudget
}

// pushAttentionKey names one device's view of one kind of pending request on
// one bridge.
type pushAttentionKey struct {
	deviceID string
	bridgeID string
	kind     string
}

// pushPendingKey names one kind of pending request on one bridge.
type pushPendingKey struct {
	bridgeID string
	kind     string
}

// pushPendingSighting is when a poll first saw the pending request that
// pushPendingRequests names by generation.
type pushPendingSighting struct {
	generation uint64
	since      time.Time
}

type pushBridgeBaseline struct {
	startedAt int64
	turns     uint64
	// polledAt is when this was read, and previousAt when the baseline before
	// it was: what changed since then happened after previousAt.
	polledAt, previousAt time.Time
	// busy says that a turn runs, in the sessions busyRefs, or in unknown ones
	// if that is nil.
	busy     bool
	busyRefs []string
	// fresh is set while a poll that has read the bridge's status goes on.
	fresh bool
}

// pushDeferred is a one-off event a device's app claimed to raise itself. It
// is sent if that claim lapses within pushDeferWindow.
type pushDeferred struct {
	// held marks a request or a finished turn that came within pushViewGrace
	// after the device looked at its target. It is sent once the grace is over,
	// unless somebody has looked at it since or it is no longer current.
	held     bool
	deviceID string
	windowID string
	chat     pushNativeChat
	kind     string
	alerts   pushAlertCategories
	at       time.Time
	// A native completion happened between the previous successful poll
	// and at. A device may have seen it before the latter poll.
	earliest time.Time
	// An entry admits the host reference for this one-off event. Its mask
	// limits which bells and notices this alias may receive when coalesced.
	eligible pushEligibility
}

// A device can have separate choices for multiple saved aliases. A host
// moving to a new workspace cannot take an older event with it.
type pushAlias struct {
	deviceID, hostRef, sessionKey string
}

func (device pushDeviceRecord) alias() pushAlias {
	return pushAlias{device.DeviceID, device.HostRef, device.SessionKey}
}

// A present key admits a non-alert event even though its category mask is 0.
type pushEligibility map[pushAlias]pushAlertCategories

func pushEligibleAt(devices []pushDeviceRecord, deviceID, kind string, alerts pushAlertCategories, at time.Time) pushEligibility {
	eligible := make(pushEligibility)
	for _, device := range devices {
		if (deviceID == "" || deviceID == device.DeviceID) && device.MutedUntilMs <= at.UnixMilli() &&
			device.wantsEvent(kind, alerts) {
			eligible[device.alias()] = device.wantedAlerts(alerts)
		}
	}
	return eligible
}

func (eligible pushEligibility) include(other pushEligibility) {
	for alias, categories := range other {
		eligible[alias] |= categories
	}
}

// Intersect the original choices with the current workspace registrations.
// Restrict copies so alternate ciphertexts get the same check.
func (eligible pushEligibility) recipients(devices []pushDeviceRecord, kind string, now time.Time) []pushDeviceRecord {
	var records []pushDeviceRecord
	for _, device := range devices {
		alerts, ok := eligible[device.alias()]
		if !ok || device.MutedUntilMs > now.UnixMilli() || !device.wantsEvent(kind, alerts) {
			continue
		}
		if kind == pushKindAlert {
			events := device.wantedAlerts(alerts).names()
			device.Events = &events
		}
		records = append(records, device)
	}
	return records
}

type pushWindowVisit struct {
	selected time.Time // when the window was chosen
	left     time.Time // when a different window was chosen
}

// pushServerView is the server state attendance depends on, captured under
// the server mutex so the notifier never takes it.
type pushServerView struct {
	capturedAt time.Time // attendance and the active window share this instant
	session    string
	activeID   string
	attached   map[string]bool
	// agents names the agent each window runs (see pushAgentName), and
	// titles each window's title (see pushWindowTitleLocked), for the
	// encrypted payload.
	agents map[string]string
	titles map[string]string
	// blocked holds, for each window whose program reports it is waiting on
	// the user (OSC 7501 blocked), the push kind of that request; finished
	// holds the windows whose program reports done or idle.
	blocked  map[string]string
	finished map[string]bool
	visits   map[string]pushWindowVisit
}

// pushJob is one event addressed to one device.
type pushJob struct {
	// A one-shot event can have other eligible saved aliases on the
	// same device and workspace. Keep only sealed payloads in the queue.
	alternates []pushJob
	alerts     pushAlertCategories
	deviceID   string
	hostRef    string
	ticket     string
	kind       string
	collapse   string
	payload    string
	// session and windowID name the window the push is for.
	session  string
	windowID string
	// admittedAt is when coalescing admitted the push (see admitLocked), or
	// zero; a push that never arrives does not hold the next one back.
	admittedAt time.Time
}

// pushDeviceWindowHost records one receipt of a push (or local notification)
// for a device, window, and saved-host reference, so a later clear targets the
// exact hostRef the notification carries even if another saved-host alias
// registers more recently.
type pushDeviceWindowHost struct {
	deviceID string
	windowID string
	hostRef  string
}

// pushClosedWindow is a closed window waiting for its clear pushes to be sent.
type pushClosedWindow struct {
	windowID string
	bridgeID string
	closedAt time.Time
}

type pushClosedWindowInfo struct {
	bridgeID string
	at       time.Time
}

// A newer notice must not revive a bell that its recipient already saw.
// Aliases of the same device can subscribe to different categories.
type pushAlertTarget struct {
	alias    pushAlias
	category pushAlertCategories
}

// pushHeldAlert is a window alert waiting out pushAlertHold.
type pushHeldAlert struct {
	latest     map[pushAlertTarget]time.Time
	windowID   string
	categories pushAlertCategories
	at         time.Time // start of the hold, after dequeue
	eventAt    time.Time // most recent alert in the group, before enqueue
}

func (held *pushHeldAlert) include(eligible pushEligibility, categories pushAlertCategories, at time.Time) {
	held.categories |= categories
	if at.After(held.eventAt) {
		held.eventAt = at
	}
	for alias, wanted := range eligible {
		for _, category := range [...]pushAlertCategories{pushAlertBell, pushAlertNotice} {
			target := pushAlertTarget{alias, category}
			if wanted&category != 0 && at.After(held.latest[target]) {
				held.latest[target] = at
			}
		}
	}
}

func (held *pushHeldAlert) unseenLocked(n *pushNotifier) pushEligibility {
	// As with a terminal still on screen, a bell seen before opening a
	// chat on any device needs no notification on the others.
	var coveredThrough time.Time
	for _, presence := range n.presence {
		at := presence.covered[pushViewedTarget{windowID: held.windowID}]
		if at.After(coveredThrough) {
			coveredThrough = at
		}
	}
	eligible := make(pushEligibility)
	for target, at := range held.latest {
		if at.After(coveredThrough) {
			eligible[target.alias] |= target.category
		}
	}
	return eligible
}

// pushNotifier holds a server's push state. Its mutex is never held while the
// server mutex is taken.
type pushNotifier struct {
	store    pushStore
	endpoint string
	client   *http.Client
	now      func() time.Time
	sleep    func(time.Duration)
	posts    chan struct{}
	// alerts queues windows whose output rang the bell or posted a desktop
	// notification, so the PTY reader never waits on push work.
	alerts chan pushAlertEvent
	// closedNotify wakes the push loop when pendingCloses grows.
	closedNotify chan struct{}

	mu           sync.Mutex
	presence     map[string]*pushPresence
	lastSent     map[pushCoalesceKey]time.Time
	sentTimes    map[pushBudgetKey][]time.Time
	backoffUntil map[pushBudgetKey]time.Time
	bridges      map[string]pushBridgeBaseline
	// delivered holds, per device, the newest pending-request generation that
	// device has been sent. A pending request below it is re-raised later.
	delivered map[pushAttentionKey]uint64
	// pending holds, per bridge and kind, when the request a poll waits on was
	// first seen pending, so it is pushed only once it outlasts
	// pushAttentionHold.
	pending  map[pushPendingKey]pushPendingSighting
	deferred []pushDeferred
	// raisedByApp records when each device last raised an event itself.
	raisedByApp map[pushReceipt]time.Time
	// held are window alerts waiting out pushAlertHold.
	held []pushHeldAlert
	// statusSent records, per device and window, the last program status
	// push that reached the device, so the event's own alert is not pushed
	// as well; statusPosting counts the status pushes per window still on
	// their way.
	statusSent    map[pushDeviceWindow]pushStatusSent
	statusPosting map[string]int
	// pushedWindows records each (device, window, hostRef) that received a push
	// or was covered locally so closing the window sends a silent clear push
	// for those host references using the device's current registration.
	pushedWindows map[pushDeviceWindowHost]time.Time
	// closedWindows records windows closed in this server, so queued events
	// are dropped and an in-flight push that lands afterward triggers a clear.
	closedWindows map[string]pushClosedWindowInfo
	pendingCloses []pushClosedWindow
	// sending counts posts and bridge polls in progress. A replaced server
	// waits for them before it gives up its windows.
	sending int
	// Guarded by mu together with native chat notification admission.
	superseded map[string]bool
	// inflight tracks posts so tests can wait for them, and queued the window
	// events taken in but not yet raised or held.
	inflight sync.WaitGroup
	queued   sync.WaitGroup
	// stopQueue and stopPosts end the counting above once a closing server's
	// drain waits on it (see startPushDrain).
	stopQueue bool
	stopPosts bool
}

func newPushNotifier() *pushNotifier {
	endpoint := strings.TrimSpace(os.Getenv(pushEndpointEnv))
	if endpoint == "" {
		endpoint = defaultPushEndpoint
	}
	notifier := &pushNotifier{
		endpoint:      endpoint,
		client:        &http.Client{Timeout: pushRequestTimeout},
		now:           time.Now,
		posts:         make(chan struct{}, pushMaxConcurrentPosts),
		alerts:        make(chan pushAlertEvent, pushEventQueueSize),
		closedNotify:  make(chan struct{}, 1),
		presence:      map[string]*pushPresence{},
		raisedByApp:   map[pushReceipt]time.Time{},
		lastSent:      map[pushCoalesceKey]time.Time{},
		sentTimes:     map[pushBudgetKey][]time.Time{},
		backoffUntil:  map[pushBudgetKey]time.Time{},
		bridges:       map[string]pushBridgeBaseline{},
		delivered:     map[pushAttentionKey]uint64{},
		pending:       map[pushPendingKey]pushPendingSighting{},
		statusSent:    map[pushDeviceWindow]pushStatusSent{},
		statusPosting: map[string]int{},
		pushedWindows: map[pushDeviceWindowHost]time.Time{},
		closedWindows: map[string]pushClosedWindowInfo{},
	}
	notifier.store.now = func() time.Time { return notifier.now() }
	return notifier
}

func (s *muxServer) pushNotifier() *pushNotifier {
	s.pushOnce.Do(func() {
		if s.push == nil {
			s.push = newPushNotifier()
		}
	})
	return s.push
}

// handlePushControl answers the push_* control operations.
func (s *muxServer) handlePushControl(client *controlClient, request controlMessage) {
	switch request.Type {
	case "push_test", "push_test_targeted":
		go func() { client.send(s.pushControlResponse(request)) }()
		return
	case "push_orchestrator_notify":
		ctx, cancel := context.WithTimeout(context.Background(), pushOrchestratorNotifyTimeout)
		commandKey := "push_orchestrator_notify/" + strings.TrimSpace(request.ID) + "/" +
			strconv.FormatUint(pushControlCommandSeq.Add(1), 10)
		if !client.trackCommand(commandKey, cancel) {
			cancel()
			return
		}
		go func() {
			defer client.untrackCommand(commandKey)
			defer cancel()
			client.send(s.sendOrchestratorPushNotifyContext(ctx, request))
		}()
		return
	}
	client.send(s.pushControlResponse(request))
}

func (s *muxServer) pushControlResponse(request controlMessage) controlResponse {
	push := request.Push
	if push == nil {
		push = &pushControlRequest{}
	}
	fail := func(err error) controlResponse {
		return controlResponse{ID: request.ID, Type: "error", Status: "error", Error: err.Error()}
	}
	notifier := s.pushNotifier()
	deviceID := strings.TrimSpace(push.DeviceID)
	switch request.Type {
	case "push_register":
		record := pushDeviceRecord{
			DeviceID:  deviceID,
			Ticket:    strings.TrimSpace(push.Ticket),
			PublicKey: strings.TrimSpace(push.PublicKey),
			HostRef:   strings.TrimSpace(push.HostRef),
			Events:    normalizePushEvents(push.Events),
		}
		if push.MuteForMs > 0 || push.MutedUntilMs > 0 {
			// Anchor the remaining duration to this machine's clock. The
			// first preview sent only an absolute deadline.
			now := notifier.now().UnixMilli()
			remaining := push.MuteForMs
			if remaining <= 0 {
				remaining = max(0, push.MutedUntilMs-now)
			}
			record.MutedUntilMs = now + min(remaining, (24*time.Hour).Milliseconds())
			if push.ResumeEvents != nil {
				record.Events = normalizePushEvents(push.ResumeEvents)
			}
		}
		// The session is this server's, never the app's claim: the
		// registration only receives this session's events.
		result, err := notifier.register(record, s.session)
		if err != nil {
			return fail(err)
		}
		if result != pushResultRegistered {
			return controlResponse{
				ID:     request.ID,
				Type:   "push_register_rejected",
				Status: "ok",
				Push:   &pushControlResult{Result: result},
			}
		}
		events := pushEventCategories
		if record.Events != nil {
			events = *record.Events
		}
		return controlResponse{
			ID:     request.ID,
			Type:   "push_registered",
			Status: "ok",
			Push: &pushControlResult{
				Result:     result,
				Events:     &events,
				TestTarget: pushTestTarget(s.session, deviceID, record.HostRef, pushTicketHash(record.Ticket)),
			},
		}
	case "push_unregister":
		if !pushDeviceIDPattern.MatchString(deviceID) {
			return fail(errPushInvalidDeviceID)
		}
		hostRef := strings.TrimSpace(push.HostRef)
		if hostRef != "" && !pushHostRefPattern.MatchString(hostRef) {
			return fail(errPushInvalidHostRef)
		}
		if err := notifier.unregister(deviceID, hostRef); err != nil {
			return fail(err)
		}
		return controlResponse{ID: request.ID, Type: "push_unregistered", Status: "ok"}
	case "push_presence":
		if !pushDeviceIDPattern.MatchString(deviceID) {
			return fail(errPushInvalidDeviceID)
		}
		clientID := strings.TrimSpace(request.ClientID)
		view := s.pushView([]string{clientID})
		notifier.recordPresence(deviceID, clientID, push, view)
		response := controlResponse{ID: request.ID, Type: "push_presence_ack", Status: "ok"}
		if push.HeartbeatSeconds > 0 {
			response.Push = &pushControlResult{HeartbeatSeconds: int(push.presenceHeartbeat() / time.Second)}
		}
		return response
	case "push_test", "push_test_targeted":
		if !pushDeviceIDPattern.MatchString(deviceID) {
			return fail(errPushInvalidDeviceID)
		}
		// Old helpers reject the distinct command instead of silently
		// sending through a different registration for the same device.
		reply := &pushControlResult{Result: pushResultNotRegistered}
		if request.Type == "push_test" {
			reply.Result = notifier.sendTest(deviceID, s.session, "", "")
		} else if pushHostRefPattern.MatchString(push.HostRef) && pushTicketHashPattern.MatchString(push.TicketHash) {
			reply.Result = notifier.sendTest(deviceID, s.session, push.HostRef, push.TicketHash)
			// sendTest uses this exact selector for its snapshot lookup.
			// A miss acknowledges the lookup only and never posts a test.
			reply.TestTarget = pushTestTarget(s.session, deviceID, push.HostRef, push.TicketHash)
		}
		return controlResponse{ID: request.ID, Type: "push_test_result", Status: "ok", Push: reply}
	case "push_orchestrator_notify":
		return s.sendOrchestratorPushNotify(request)
	default:
		return fail(errors.New("unsupported push command"))
	}
}

func cleanOrchestratorPushMessage(value string) string {
	fields := strings.FieldsFunc(value, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsControl(r)
	})
	joined := strings.Join(fields, " ")
	if runes := []rune(joined); len(runes) > pushTitleMaxRunes {
		return strings.TrimRightFunc(string(runes[:pushTitleMaxRunes-1]), unicode.IsSpace) + "…"
	}
	return joined
}

func (s *muxServer) sendOrchestratorPushNotify(request controlMessage) controlResponse {
	ctx, cancel := context.WithTimeout(context.Background(), pushOrchestratorNotifyTimeout)
	defer cancel()
	return s.sendOrchestratorPushNotifyContext(ctx, request)
}

func (s *muxServer) sendOrchestratorPushNotifyContext(ctx context.Context, request controlMessage) controlResponse {
	if ctx == nil {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(context.Background(), pushOrchestratorNotifyTimeout)
		defer cancel()
	}
	fail := func(err error) controlResponse {
		return controlResponse{ID: request.ID, Type: "error", Status: "error", Error: err.Error()}
	}
	if err := s.orchestratorAccess(); err != nil {
		return fail(err)
	}
	push := request.Push
	if push == nil {
		push = &pushControlRequest{}
	}
	kind := strings.ToLower(strings.TrimSpace(push.Kind))
	if kind == "" {
		kind = pushKindAlert
	}
	var alerts pushAlertCategories
	switch kind {
	case pushKindAlert:
		alerts = pushAlertNotice
	case pushKindFinished, pushKindInput:
	default:
		return fail(errors.New("notify kind must be \"alert\", \"finished\", or \"input\""))
	}

	windowID := strings.TrimSpace(request.WindowID)
	s.mu.Lock()
	if windowID == "" {
		windowID = s.activeID
	}
	window := s.windowByIDLocked(windowID)
	var agent string
	var fallbackTitle string
	var chat pushNativeChat
	if window != nil && !window.closed {
		agent = pushAgentName(window.agentToolLocked())
		fallbackTitle = pushWindowTitleLocked(window, agent)
		if window.nativeAcpBridgeID != "" {
			chat.BridgeID = window.nativeAcpBridgeID
		}
	}
	sessionName := s.session
	s.mu.Unlock()
	if chat.BridgeID != "" {
		if info, err := pushBridgeStatus(chat.BridgeID); err == nil && info.SessionID != "" {
			chat.SessionRef = acpPushSessionIDRef(info.SessionID)
		}
	}

	title := cleanOrchestratorPushMessage(push.Message)
	if title == "" {
		title = fallbackTitle
	}

	notifier := s.pushNotifier()
	devices, salt := notifier.store.snapshotFor(sessionName)
	uniqueDevices := pushDevicesByID(devices)
	res := &pushControlResult{
		RegisteredDevices: len(uniqueDevices),
	}
	if len(uniqueDevices) == 0 {
		res.Result = pushResultNotRegistered
		return controlResponse{
			ID:      request.ID,
			Type:    "push_orchestrator_notified",
			Status:  "ok",
			Session: sessionName,
			Push:    res,
		}
	}

	now := notifier.now()
	recipients := pushRecipients(devices, kind, alerts, now)
	res.SkippedPreference = len(uniqueDevices) - len(recipients)

	view := s.pushView(notifier.presenceClientIDs())
	admitted := make([]pushDeviceRecord, 0, len(recipients))
	notifier.mu.Lock()
	for _, device := range recipients {
		if !push.Force && windowID != "" && notifier.attendingLocked(device.DeviceID, windowID, chat, view, now) {
			res.SkippedAttending++
			continue
		}
		key := pushCoalesceKey{deviceID: device.DeviceID, windowID: windowID, kind: kind}
		if refused := notifier.admitLocked(key, now, false); refused != "" {
			res.RateLimited++
			continue
		}
		admitted = append(admitted, device)
	}
	notifier.mu.Unlock()

	jobs := make([]pushJob, 0, len(admitted))
	for _, device := range admitted {
		job, err := buildPushJob(
			device,
			salt,
			sessionName,
			windowID,
			chat,
			agent,
			title,
			kind,
			alerts,
			kind == pushKindInput,
			now,
			devices...,
		)
		if err != nil {
			continue
		}
		job.admittedAt = now
		jobs = append(jobs, job)
	}

	if len(jobs) > 0 {
		results := make([]string, len(jobs))
		workerCount := min(len(jobs), pushMaxConcurrentPosts)
		jobIndexes := make(chan int, len(jobs))
		for i := range jobs {
			jobIndexes <- i
		}
		close(jobIndexes)

		var wg sync.WaitGroup
		wg.Add(workerCount)
		for range workerCount {
			go func() {
				defer wg.Done()
				for idx := range jobIndexes {
					results[idx] = notifier.deliverOrchestratorJob(ctx, jobs[idx])
				}
			}()
		}
		wg.Wait()

		for _, result := range results {
			switch result {
			case pushResultSent:
				res.DeliveredDevices++
			case pushResultFiltered:
				res.SkippedPreference++
			case pushResultRateLimited:
				res.RateLimited++
			}
		}
	}

	switch {
	case res.DeliveredDevices > 0:
		res.Result = pushResultSent
	case res.RateLimited > 0:
		res.Result = pushResultRateLimited
	case res.SkippedAttending > 0:
		res.Result = "skipped_attending"
	case res.SkippedPreference > 0:
		res.Result = "skipped_preference"
	default:
		res.Result = pushResultFailed
	}
	return controlResponse{
		ID:      request.ID,
		Type:    "push_orchestrator_notified",
		Status:  "ok",
		Session: sessionName,
		Push:    res,
	}
}

// register stores a registration, or reports that the offered ticket was
// already refused by the function.
func (n *pushNotifier) register(record pushDeviceRecord, session string) (string, error) {
	if err := validatePushRecord(record); err != nil {
		return "", err
	}
	result := pushResultRegistered
	var saltErr error
	err := n.store.mutate(func(state *pushStateFile, now time.Time) bool {
		switch pushRejectionFor(*state, record.DeviceID, record.Ticket) {
		case pushRejectedBadTicket:
			result = pushResultStaleTicket
			return false
		case pushRejectedUnregistered:
			result = pushResultTokenUnregistered
			return false
		}
		salt, err := ensurePushSalt(state)
		if err != nil {
			saltErr = err
			return false
		}
		record.SessionKey = pushSessionKey(salt, session)
		upsertPushRecord(state, record, now)
		return true
	})
	if err == nil {
		err = saltErr
	}
	return result, err
}

// unregister removes one saved host's registration, or every registration
// for the device when hostRef is empty.
func (n *pushNotifier) unregister(deviceID string, hostRef string) error {
	err := n.store.mutate(func(state *pushStateFile, _ time.Time) bool {
		changed := false
		kept := state.Devices[:0]
		for _, record := range state.Devices {
			if record.DeviceID == deviceID && (hostRef == "" || record.HostRef == hostRef) {
				changed = true
				continue
			}
			kept = append(kept, record)
		}
		state.Devices = kept
		return changed
	})
	if err != nil {
		return err
	}
	devices, _ := n.store.snapshot()
	for _, record := range devices {
		if record.DeviceID == deviceID {
			return nil
		}
	}
	n.forgetDevice(deviceID)
	return nil
}

// rejectTicket removes the registrations the function refused for good and
// remembers the ticket so the app is told to replace it.
func (n *pushNotifier) rejectTicket(deviceID string, ticket string, reason string) {
	_ = n.store.mutate(func(state *pushStateFile, now time.Time) bool {
		return rejectPushTicket(state, deviceID, ticket, reason, now)
	})
	devices, _ := n.store.snapshot()
	for _, record := range devices {
		if record.DeviceID == deviceID {
			return
		}
	}
	n.forgetDevice(deviceID)
}

func (n *pushNotifier) forgetDevice(deviceID string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	delete(n.presence, deviceID)
	for key := range n.sentTimes {
		if key.deviceID == deviceID {
			delete(n.sentTimes, key)
		}
	}
	for key := range n.backoffUntil {
		if key.deviceID == deviceID {
			delete(n.backoffUntil, key)
		}
	}
	for key := range n.lastSent {
		if key.deviceID == deviceID {
			delete(n.lastSent, key)
		}
	}
	for key := range n.delivered {
		if key.deviceID == deviceID {
			delete(n.delivered, key)
		}
	}
	for key := range n.statusSent {
		if key.deviceID == deviceID {
			delete(n.statusSent, key)
		}
	}
	for key := range n.pushedWindows {
		if key.deviceID == deviceID {
			delete(n.pushedWindows, key)
		}
	}
}

func (s *muxServer) pushWindowVisitsLocked() map[string]pushWindowVisit {
	visits := make(map[string]pushWindowVisit)
	for _, window := range s.windows {
		if window.pushVisit != (pushWindowVisit{}) {
			visits[window.id] = window.pushVisit
		}
	}
	return visits
}

// pushView captures the state attendance depends on.
func (s *muxServer) pushView(clientIDs []string) pushServerView {
	s.mu.Lock()
	defer s.mu.Unlock()
	view := pushServerView{
		capturedAt: s.pushNotifier().now(),
		session:    s.session,
		activeID:   s.activeID,
		attached:   map[string]bool{},
		agents:     map[string]string{},
		titles:     map[string]string{},
		blocked:    map[string]string{},
		finished:   map[string]bool{},
		visits:     s.pushWindowVisitsLocked(),
	}
	for _, window := range s.windows {
		switch summary := window.programStatusSummaryLocked(); summary.state {
		case "blocked":
			view.blocked[window.id] = programStatusPushKind(programStatusSummary{}, summary)
		case "done", "idle":
			view.finished[window.id] = true
		}
		// The resolved tool, as the window bar shows it: the live command, else
		// what the window retains (its recorded tool, title or name).
		agent := pushAgentName(window.agentToolLocked())
		if agent != "" {
			view.agents[window.id] = agent
		}
		if title := pushWindowTitleLocked(window, agent); title != "" {
			view.titles[window.id] = title
		}
	}
	for _, clientID := range clientIDs {
		if clientID != "" && s.attachClientByIDLocked(clientID) != nil {
			view.attached[clientID] = true
		}
	}
	return view
}

func (r *pushControlRequest) presenceHeartbeat() time.Duration {
	if r.HeartbeatSeconds <= 0 {
		return pushPresenceHeartbeat
	}
	return min(max(time.Duration(r.HeartbeatSeconds)*time.Second, pushPresenceHeartbeat), pushMaxPresenceHeartbeat)
}

// A device can visit a window and switch away between polls. Remember
// those selections before a lock, chat switch or disconnect ends the visit.
func (presence *pushPresence) rememberTerminalVisits(visits map[string]pushWindowVisit, now time.Time) {
	if presence.chat.BridgeID != "" || presence.since.IsZero() {
		return
	}
	for id, visit := range visits {
		target := pushViewedTarget{windowID: id}
		// Only turning to a window counts as a look on another device.
		// For this device the window stayed visible until it was left.
		if at := visit.selected; !at.Before(presence.since) && now.Sub(at) <= pushDeferWindow &&
			at.After(presence.turned[target]) {
			presence.turned[target] = at
		}
		at := visit.left
		if visit.selected.After(at) {
			at = visit.selected
		}
		if at.After(presence.since) && now.Sub(at) <= pushViewGrace &&
			at.After(presence.viewed[target]) {
			presence.viewed[target] = at
		}
	}
}

// A native chat covers the shared terminal. Record only what was visible.
func (p *pushPresence) recordView(windowID string, chat pushNativeChat, at time.Time, turned bool) {
	if chat.BridgeID == "" && windowID == "" {
		return
	}
	target := pushTarget(windowID, chat)
	if at.After(p.viewed[target]) {
		p.viewed[target] = at
	}
	if turned {
		p.turned[target] = at
	}
}

// Losing the connection may leave no final presence report. End the
// disconnecting device's visit at the time captured under the server lock.
func (n *pushNotifier) rememberDetachedVisits(clientID string, view pushServerView, at time.Time) {
	n.mu.Lock()
	defer n.mu.Unlock()
	for _, p := range n.presence {
		if p.clientID != clientID || p.reportedAt.After(at) {
			continue
		}
		if p.foreground && p.freshAt(at) && !p.since.IsZero() {
			p.rememberTerminalVisits(view.visits, at)
			p.recordView(view.activeID, p.chat, at, false)
		}
		// Reusing this ID must not revive the old foreground or local
		// notification claim. The next presence report starts a new visit.
		p.clientID = ""
	}
}

func (n *pushNotifier) recordPresence(
	deviceID string,
	clientID string,
	report *pushControlRequest,
	view pushServerView,
) {
	foreground := report.Foreground
	chat := report.pushNativeChat
	if !foreground || !validAcpBridgeID(chat.BridgeID) || !pushSessionRefPattern.MatchString(chat.SessionRef) {
		chat = pushNativeChat{}
	}
	now := view.capturedAt
	n.mu.Lock()
	defer n.mu.Unlock()
	presence := n.presence[deviceID]
	if presence != nil && presence.reportedAt.After(now) {
		// An older snapshot cannot supersede a newer report.
		return
	}
	if presence == nil {
		presence = &pushPresence{
			viewed: map[pushViewedTarget]time.Time{}, turned: map[pushViewedTarget]time.Time{},
			covered: map[pushViewedTarget]time.Time{},
		}
		n.presence[deviceID] = presence
	}
	viewing := foreground && clientID != "" && view.attached[clientID]
	wasViewing := presence.foreground && n.presentLocked(presence, view, now)
	if wasViewing {
		presence.rememberTerminalVisits(view.visits, now)
		presence.recordView(view.activeID, presence.chat, now, false)
	}
	if viewing {
		turned := !wasViewing || chat != presence.chat
		if turned {
			presence.since = now
		}
		presence.recordView(view.activeID, chat, now, turned)
	}
	// A new chat supersedes the previous conversation or terminal. Do not
	// resurrect that target's grace period when the app backgrounds.
	for target, at := range presence.viewed {
		if now.Sub(at) > pushViewGrace || (viewing && target.chat != chat) {
			delete(presence.viewed, target)
			presence.covered[target] = at
		}
	}
	for _, times := range []map[pushViewedTarget]time.Time{presence.turned, presence.covered} {
		for target, at := range times {
			if now.Sub(at) > pushDeferWindow {
				delete(times, target)
			}
		}
	}
	presence.chat = chat
	presence.clientID = clientID
	presence.foreground = foreground
	presence.local = report.Local && !foreground
	presence.localHostRef = report.HostRef
	presence.localBells = presence.local && report.Alerts
	notices := report.Alerts
	if report.Notices != nil {
		notices = *report.Notices
	}
	presence.localNotices = presence.local && notices
	presence.localBridges = map[string]bool{}
	if presence.local {
		for _, bridgeID := range report.Bridges {
			if validAcpBridgeID(bridgeID) && len(presence.localBridges) < 64 {
				presence.localBridges[bridgeID] = true
			}
		}
	}
	presence.reportedAt = now
	presence.slack = report.presenceHeartbeat() - pushPresenceHeartbeat
	n.recordRaisedLocked(deviceID, report.Raised, now)
}

// pushReceipt is a device's report that its app raised a notification itself.
type pushReceipt struct {
	deviceID, event string
}

// pushEventName names an event as both the app and the helper know it: by its
// kind and the window of an alert, or the bridge of a native chat. The JSON-RPC
// id of a permission or input request follows (requestRaisedLocked).
func pushEventName(kind string, windowID string, bridgeID string) string {
	if kind == pushKindAlert {
		return kind + ":" + windowID
	}
	return kind + ":" + bridgeID
}

// recordRaisedLocked takes in the events a device raised, with how many
// milliseconds ago it did. The app may spell a request's id differently.
func (n *pushNotifier) recordRaisedLocked(deviceID string, events map[string]int64, now time.Time) {
	if len(events) == 0 {
		return
	}
	for receipt, at := range n.raisedByApp {
		if now.Sub(at) > pushDeferWindow {
			delete(n.raisedByApp, receipt)
		}
	}
	for event, ago := range events {
		if parts := strings.SplitN(event, ":", 3); len(parts) == 3 {
			event = parts[0] + ":" + parts[1] + ":" + acpRequestKey(json.RawMessage(parts[2]))
		}
		if len(event) <= 256 && ago <= pushDeferWindow.Milliseconds() && len(n.raisedByApp) < maxPushStatusSent {
			n.raisedByApp[pushReceipt{deviceID, event}] = now.Add(-time.Duration(max(ago, 0)) * time.Millisecond)
		}
	}
	n.deferred = slices.DeleteFunc(n.deferred, func(event pushDeferred) bool {
		return n.wasRaisedLocked(event.deviceID, event.kind, event.windowID, event.chat.BridgeID, event.at)
	})
}

// pushRaisedWindow is how much later than the app an event may get here: an
// alert is held first. A repeat within that time would not be pushed either
// (pushCoalesceWindow).
func pushRaisedWindow() time.Duration {
	return pushAlertHold + pushStatusWait
}

// wasRaisedLocked is whether the device's app itself raised the event that got
// here at.
func (n *pushNotifier) wasRaisedLocked(deviceID string, kind string, windowID string, bridgeID string, at time.Time) bool {
	raised, ok := n.raisedByApp[pushReceipt{deviceID, pushEventName(kind, windowID, bridgeID)}]
	return ok && at.Sub(raised) <= pushRaisedWindow()
}

// requestRaisedLocked is whether the device's app itself raised the request of
// kind that bridgeID knows by requestID.
func (n *pushNotifier) requestRaisedLocked(deviceID string, kind string, bridgeID string, requestID string) bool {
	_, raised := n.raisedByApp[pushReceipt{deviceID, pushEventName(kind, "", bridgeID) + ":" + requestID}]
	return raised && requestID != ""
}

func (presence *pushPresence) freshAt(now time.Time) bool {
	return now.Sub(presence.reportedAt) <= pushPresenceTTL+presence.slack
}

func (n *pushNotifier) presentLocked(presence *pushPresence, view pushServerView, now time.Time) bool {
	return presence.freshAt(now) && view.attached[presence.clientID]
}

// A switch does not send a presence report. For a device that still has
// the terminal open, include switches since the last report.
func (n *pushNotifier) lastViewedLocked(p *pushPresence, target pushViewedTarget, view pushServerView, now time.Time) time.Time {
	at := p.viewed[target]
	if target.windowID != "" && p.chat.BridgeID == "" && p.foreground && n.presentLocked(p, view, now) {
		if left := view.visits[target.windowID].left; left.After(at) && left.After(p.since) {
			return left
		}
	}
	return at
}

// attendingLocked reports whether the device is looking at windowID or did so
// in the last pushViewGrace.
func (n *pushNotifier) attendingLocked(
	deviceID string,
	windowID string,
	chat pushNativeChat,
	view pushServerView,
	now time.Time,
) bool {
	presence := n.presence[deviceID]
	if presence == nil || (chat.BridgeID != "" && chat.SessionRef == "") {
		return false
	}
	if n.viewingLocked(presence, windowID, chat, view, now) {
		return true
	}
	if presence.foreground && n.presentLocked(presence, view, now) {
		if chat.BridgeID != "" || presence.chat.BridgeID != "" {
			// A foreground report identifies the exact chat, even when two
			// conversations share one bridge. Never mask a different chat.
			return false
		}
	}
	at := n.lastViewedLocked(presence, pushTarget(windowID, chat), view, now)
	return !at.IsZero() && now.Sub(at) <= pushViewGrace
}

// pushTarget is what a device shows when it shows chat, or else windowID.
func pushTarget(windowID string, chat pushNativeChat) pushViewedTarget {
	if chat.BridgeID != "" {
		windowID = ""
	}
	return pushViewedTarget{windowID, chat}
}

func (event *pushDeferred) target() pushViewedTarget {
	return pushTarget(event.windowID, event.chat)
}

// viewingLocked reports whether the device looks at windowID, or at chat,
// right now.
func (n *pushNotifier) viewingLocked(
	presence *pushPresence,
	windowID string,
	chat pushNativeChat,
	view pushServerView,
	now time.Time,
) bool {
	if !presence.foreground || !n.presentLocked(presence, view, now) {
		return false
	}
	if chat.BridgeID != "" || presence.chat.BridgeID != "" {
		return presence.chat == chat
	}
	return view.activeID == windowID
}

// unseenLocked reports whether an event for an attending device came after
// the device looked away. at is when it happened, at the earliest.
func (n *pushNotifier) unseenLocked(
	deviceID string,
	windowID string,
	chat pushNativeChat,
	at time.Time,
	view pushServerView,
	now time.Time,
) bool {
	presence := n.presence[deviceID]
	return !n.viewingLocked(presence, windowID, chat, view, now) &&
		n.lastViewedLocked(presence, pushTarget(windowID, chat), view, now).Before(at)
}

// coveredSinceLocked reports whether the device still showed the terminal
// window at at and has opened a chat over it since.
func (n *pushNotifier) coveredSinceLocked(deviceID string, windowID string, at time.Time) bool {
	presence := n.presence[deviceID]
	return presence != nil && !presence.covered[pushViewedTarget{windowID: windowID}].Before(at)
}

// staleLocked reports whether a held event needs no push any more: its device
// has shown its target since, somebody has turned to that on another one, the
// request was answered, or another turn has begun. A window that just stays on
// another screen, or came there before the event because all share the active
// window, does not say that anybody looks.
func (n *pushNotifier) staleLocked(event pushDeferred, view pushServerView, now time.Time) bool {
	target := event.target()
	earliest := cmp.Or(event.earliest, event.at)
	since := func(at time.Time) bool { return !at.IsZero() && !at.Before(earliest) }
	selected := view.visits[target.windowID].selected
	for deviceID, presence := range n.presence {
		if since(presence.turned[target]) {
			return true
		}
		// The choice of a window tells of a look only where the terminal was on
		// screen at that moment. An agent can choose one too.
		if since(selected) && !selected.Before(presence.since) && presence.chat.BridgeID == "" &&
			presence.foreground && n.presentLocked(presence, view, now) {
			return true
		}
		if deviceID == event.deviceID &&
			(since(n.lastViewedLocked(presence, target, view, now)) || n.viewingLocked(presence, event.windowID, event.chat, view, now)) {
			return true
		}
	}
	if event.chat.BridgeID != "" {
		bridge := n.bridges[event.chat.BridgeID]
		return bridge.busy && (bridge.busyRefs == nil || slices.Contains(bridge.busyRefs, event.chat.SessionRef))
	}
	if event.kind == pushKindFinished {
		return !view.finished[event.windowID]
	}
	return view.blocked[event.windowID] != event.kind
}

// coveredLocallyLocked reports whether the app on that device is alive in the
// background with this attach and says it raises this event itself: window
// alerts while its window bar is mounted, and native agent events from a
// bridge it is attached to. For an alert, alerts are the categories the
// device would be told about, and the app must cover each of them. The claim
// lapses after pushLocalTTL.
func (n *pushNotifier) coveredLocallyLocked(
	devices []pushDeviceRecord,
	deviceID string,
	kind string,
	bridgeID string,
	alerts pushAlertCategories,
	view pushServerView,
	now time.Time,
) bool {
	presence := n.presence[deviceID]
	if presence == nil || !presence.local ||
		now.Sub(presence.reportedAt) > pushLocalTTL+presence.slack ||
		!view.attached[presence.clientID] {
		return false
	}
	// Presence is per device and session, but a mute is per saved host.
	// A muted listener cannot cover an unmuted alias of this same session.
	for _, record := range devices {
		if record.DeviceID == deviceID && record.HostRef == presence.localHostRef &&
			record.MutedUntilMs > now.UnixMilli() {
			return false
		}
	}
	if kind == pushKindAlert {
		if alerts == 0 ||
			(alerts&pushAlertBell != 0 && !presence.localBells) ||
			(alerts&pushAlertNotice != 0 && !presence.localNotices) {
			return false
		}
		return true
	}
	return bridgeID != "" && presence.localBridges[bridgeID]
}

// admitLocked applies backoff, coalescing and the hourly cap of the event's
// budget, and records the send when it is admitted.
func (n *pushNotifier) admitLocked(key pushCoalesceKey, now time.Time, coalesce bool) string {
	budget := pushBudgetKey{deviceID: key.deviceID, budget: pushBudgetFor(key.kind)}
	if until, ok := n.backoffUntil[budget]; ok {
		if now.Before(until) {
			return pushResultRateLimited
		}
		delete(n.backoffUntil, budget)
	}
	if coalesce {
		if last, ok := n.lastSent[key]; ok && now.Sub(last) < pushCoalesceWindow {
			return pushResultCoalesced
		}
	}
	recent := n.sentTimes[budget][:0]
	for _, at := range n.sentTimes[budget] {
		if now.Sub(at) < time.Hour {
			recent = append(recent, at)
		}
	}
	n.sentTimes[budget] = recent
	if len(recent) >= pushHourlyCap {
		return pushResultCapped
	}
	n.sentTimes[budget] = append(recent, now)
	if coalesce {
		n.lastSent[key] = now
		for candidate, at := range n.lastSent {
			if now.Sub(at) >= pushCoalesceWindow {
				delete(n.lastSent, candidate)
			}
		}
	}
	return ""
}

// pushDevicesByID keeps one registration per device, preferring the most
// recently updated, so a machine reached through two saved hosts sends each
// event once.
func pushDevicesByID(devices []pushDeviceRecord) []pushDeviceRecord {
	best := map[string]int{}
	order := make([]string, 0, len(devices))
	for index, record := range devices {
		current, ok := best[record.DeviceID]
		if !ok {
			order = append(order, record.DeviceID)
			best[record.DeviceID] = index
			continue
		}
		if record.UpdatedAt > devices[current].UpdatedAt {
			best[record.DeviceID] = index
		}
	}
	unique := make([]pushDeviceRecord, 0, len(order))
	for _, id := range order {
		unique = append(unique, devices[best[id]])
	}
	return unique
}

// notePushAlert queues a window alert from the PTY reader without blocking
// it. Nothing is queued while no device is registered.
func (s *muxServer) notePushAlert(windowID string, categories pushAlertCategories, at time.Time) {
	notifier := s.pushNotifier()
	if categories == 0 || !notifier.store.mayHaveDevices() {
		return
	}
	notifier.enqueue(pushAlertEvent{windowID: windowID, categories: categories, at: at})
}

// enqueue queues event for the push loop, counted in queued until it is
// raised or held (see consumePushAlertEvent), so a closing server's drain
// waits for one the loop already took.
func (n *pushNotifier) enqueue(event pushAlertEvent) {
	event.at = cmp.Or(event.at, n.now())
	event.rules = n.store.windowRules.Load()
	if event.rules == nil {
		return
	}
	n.mu.Lock()
	if n.stopQueue {
		// The server closed; its drain is already waiting.
		n.mu.Unlock()
		return
	}
	n.queued.Add(1)
	n.mu.Unlock()
	select {
	case n.alerts <- event:
	default:
		n.queued.Done()
	}
}

// consumePushAlertEvent delivers an event taken from the queue and ends its
// count in queued.
func (s *muxServer) consumePushAlertEvent(event pushAlertEvent) {
	defer s.pushNotifier().queued.Done()
	s.deliverPushAlertEvent(event)
}

// notePushProgramStatus queues the push a window's program status change calls
// for (see programStatusPushKind) without blocking the PTY reader. The status
// changed at at.
func (s *muxServer) notePushProgramStatus(windowID string, kind string, at time.Time) {
	notifier := s.pushNotifier()
	if kind == "" || !notifier.store.mayHaveDevices() {
		return
	}
	notifier.enqueue(pushAlertEvent{windowID: windowID, kind: kind, at: at})
}

// deliverPushAlertEvent raises the push for an event the PTY reader queued. A
// status change is pushed at once; an alert waits out pushAlertHold (see
// releaseHeldPushAlerts) so a status change right after it wins.
func (s *muxServer) deliverPushAlertEvent(event pushAlertEvent) {
	notifier := s.pushNotifier()
	if notifier.isWindowClosed(event.windowID) {
		return
	}
	// A directly delivered event starts its hold here.
	if event.rules == nil {
		event.at = notifier.now()
		event.rules = notifier.store.windowRules.Load()
	}
	if event.rules == nil {
		return
	}
	kind := cmp.Or(event.kind, pushKindAlert)
	eligible := pushEligibleAt(*event.rules, "", kind, event.categories, event.at)
	if len(eligible) == 0 {
		return
	}
	if event.kind != "" {
		s.raiseEligiblePush(event.windowID, event.kind, pushNativeChat{}, 0, event.at, func(*pushNotifier) pushEligibility {
			return eligible
		})
		return
	}
	notifier.mu.Lock()
	defer notifier.mu.Unlock()
	if _, closed := notifier.closedWindows[event.windowID]; closed {
		return
	}
	for index, held := range notifier.held {
		if held.windowID == event.windowID {
			notifier.held[index].include(eligible, event.categories, event.at)
			return
		}
	}
	if len(notifier.held) >= pushEventQueueSize {
		notifier.held = notifier.held[1:]
	}
	held := pushHeldAlert{
		latest:   make(map[pushAlertTarget]time.Time),
		windowID: event.windowID,
		at:       notifier.now(),
	}
	held.include(eligible, event.categories, event.at)
	notifier.held = append(notifier.held, held)
}

// releaseHeldPushAlerts pushes the held alerts whose hold has passed, and
// returns how long until the next one is due, or 0 when none is held. An
// alert whose window still has a status push on its way waits for it (up to
// pushStatusWait more), so it can give way to that status.
func (s *muxServer) releaseHeldPushAlerts() time.Duration {
	return s.releaseHeldPushAlertsAt(false)
}

// releaseHeldPushAlertsAt is releaseHeldPushAlerts; all releases every held
// alert whether or not its hold has passed.
func (s *muxServer) releaseHeldPushAlertsAt(all bool) time.Duration {
	if !all {
		// A status whose grace is over goes out first, so that its window's
		// alert waits for it below.
		s.flushPushDeferred()
	}
	notifier := s.pushNotifier()
	now := notifier.now()
	notifier.mu.Lock()
	due := make([]pushHeldAlert, 0, len(notifier.held))
	kept := notifier.held[:0]
	var next time.Duration
	for _, held := range notifier.held {
		wait := pushAlertHold - now.Sub(held.at)
		if wait <= 0 && notifier.statusPosting[held.windowID] > 0 {
			wait = min(pushAlertHold+pushStatusWait-now.Sub(held.at), 250*time.Millisecond)
		}
		if all || wait <= 0 {
			due = append(due, held)
			continue
		}
		kept = append(kept, held)
		if next == 0 || wait < next {
			next = wait
		}
	}
	notifier.held = kept
	// Counted in flight until raised, so a drain waits for them.
	counted := !notifier.stopPosts
	if counted {
		notifier.inflight.Add(len(due))
	}
	notifier.mu.Unlock()
	for _, held := range due {
		s.raiseEligiblePush(held.windowID, pushKindAlert, pushNativeChat{}, held.categories, held.eventAt, held.unseenLocked)
		if counted {
			notifier.inflight.Done()
		}
	}
	return next
}

// startPushDrain raises the window events still queued or held, which were
// taken in before the server closed, and returns a channel closed once the
// posts in flight finish or pushDrainTimeout passes, so a session that ends
// right after an alert still delivers it before the process exits. It runs
// beside the server's teardown, inside the time an upgrade gives the
// outgoing helper.
func (s *muxServer) startPushDrain() <-chan struct{} {
	notifier := s.pushNotifier()
	drained := make(chan struct{})
	go func() {
		defer close(drained)
		finished := make(chan struct{})
		go func() {
			defer close(finished)
			notifier.mu.Lock()
			notifier.stopQueue = true
			notifier.mu.Unlock()
			for queued := true; queued; {
				select {
				case event := <-notifier.alerts:
					s.consumePushAlertEvent(event)
				default:
					queued = false
				}
			}
			s.consumePushWindowCloses()
			notifier.queued.Wait()
			// A held alert gives way to its window's status still on its way,
			// so let those land first.
			for deadline := time.Now().Add(pushDrainTimeout / 2); time.Now().Before(deadline); {
				notifier.mu.Lock()
				posting := false
				for _, held := range notifier.held {
					posting = posting || notifier.statusPosting[held.windowID] > 0
				}
				notifier.mu.Unlock()
				if !posting {
					break
				}
				time.Sleep(20 * time.Millisecond)
			}
			s.releaseHeldPushAlertsAt(true)
			notifier.mu.Lock()
			notifier.stopPosts = true
			notifier.mu.Unlock()
			notifier.inflight.Wait()
		}()
		select {
		case <-finished:
		case <-time.After(pushDrainTimeout):
		}
	}()
	return drained
}

// pushDeviceWindow names one device's view of one window.
type pushDeviceWindow struct {
	deviceID string
	windowID string
}

// pushStatusSent is what a device's two notification slots for a window last
// got from program status: the request (attention) kind, and when a
// finished turn arrived.
type pushStatusSent struct {
	attention   string
	attentionAt time.Time
	finishedAt  time.Time
	at          time.Time
}

// maxPushStatusSent bounds statusSent; the oldest record goes first.
const maxPushStatusSent = 256

// noteWindowPushedLocked records that a non-clear push or locally covered
// notification for windowID under hostRef reached deviceID, so closing
// windowID later sends a silent clear push for that hostRef.
func (n *pushNotifier) noteWindowPushedLocked(deviceID string, windowID string, hostRef string, now time.Time) {
	key := pushDeviceWindowHost{deviceID: deviceID, windowID: windowID, hostRef: hostRef}
	if _, ok := n.pushedWindows[key]; !ok && len(n.pushedWindows) >= maxPushStatusSent {
		var oldest pushDeviceWindowHost
		var oldestAt time.Time
		for candidate, at := range n.pushedWindows {
			if oldestAt.IsZero() || at.Before(oldestAt) {
				oldest, oldestAt = candidate, at
			}
		}
		delete(n.pushedWindows, oldest)
	}
	n.pushedWindows[key] = now
}

func (n *pushNotifier) noteClosedWindowLocked(windowID string, bridgeID string, now time.Time) {
	if _, ok := n.closedWindows[windowID]; !ok && len(n.closedWindows) >= maxPushStatusSent {
		var oldest string
		var oldestAt time.Time
		for candidate, info := range n.closedWindows {
			if oldestAt.IsZero() || info.at.Before(oldestAt) {
				oldest, oldestAt = candidate, info.at
			}
		}
		delete(n.closedWindows, oldest)
	}
	n.closedWindows[windowID] = pushClosedWindowInfo{bridgeID: bridgeID, at: now}
}

func (n *pushNotifier) isWindowClosed(windowID string) bool {
	if windowID == "" {
		return false
	}
	n.mu.Lock()
	_, closed := n.closedWindows[windowID]
	n.mu.Unlock()
	return closed
}

// notePushWindowClosed drops unsent push work for windowID and queues a silent
// clear push for each device that already received a push for windowID. Safe
// to call while holding s.mu; never takes s.mu.
func (s *muxServer) notePushWindowClosed(windowID string, bridgeID string) {
	if windowID == "" {
		return
	}
	notifier := s.pushNotifier()
	now := notifier.now()
	notifier.mu.Lock()
	notifier.noteClosedWindowLocked(windowID, bridgeID, now)
	keptHeld := notifier.held[:0]
	for _, held := range notifier.held {
		if held.windowID != windowID {
			keptHeld = append(keptHeld, held)
		}
	}
	notifier.held = keptHeld
	keptDeferred := notifier.deferred[:0]
	for _, deferred := range notifier.deferred {
		if deferred.windowID != windowID {
			keptDeferred = append(keptDeferred, deferred)
		}
	}
	notifier.deferred = keptDeferred
	for key := range notifier.statusSent {
		if key.windowID == windowID {
			delete(notifier.statusSent, key)
		}
	}
	for key := range notifier.lastSent {
		if key.windowID == windowID {
			delete(notifier.lastSent, key)
		}
	}
	if bridgeID != "" {
		delete(notifier.bridges, bridgeID)
		for key := range notifier.delivered {
			if key.bridgeID == bridgeID {
				delete(notifier.delivered, key)
			}
		}
		for key := range notifier.pending {
			if key.bridgeID == bridgeID {
				delete(notifier.pending, key)
			}
		}
	}
	hasPushed := false
	for key := range notifier.pushedWindows {
		if key.windowID == windowID {
			hasPushed = true
			break
		}
	}
	if hasPushed && !notifier.stopQueue {
		notifier.pendingCloses = append(notifier.pendingCloses, pushClosedWindow{
			windowID: windowID,
			bridgeID: bridgeID,
			closedAt: now,
		})
		notifier.queued.Add(1)
		select {
		case notifier.closedNotify <- struct{}{}:
		default:
		}
	}
	notifier.mu.Unlock()
}

func (s *muxServer) consumePushWindowCloses() {
	notifier := s.pushNotifier()
	for {
		notifier.mu.Lock()
		if len(notifier.pendingCloses) == 0 {
			notifier.mu.Unlock()
			return
		}
		batch := notifier.pendingCloses
		notifier.pendingCloses = nil
		notifier.mu.Unlock()
		for _, closed := range batch {
			s.deliverPushWindowClosed(closed)
			notifier.queued.Done()
		}
	}
}

func (s *muxServer) deliverPushWindowClosed(closed pushClosedWindow) {
	notifier := s.pushNotifier()
	notifier.mu.Lock()
	pushedRefs := map[string][]string{}
	for key := range notifier.pushedWindows {
		if key.windowID == closed.windowID {
			pushedRefs[key.deviceID] = append(pushedRefs[key.deviceID], key.hostRef)
			delete(notifier.pushedWindows, key)
		}
	}
	notifier.mu.Unlock()
	if len(pushedRefs) == 0 {
		return
	}
	devices, salt := notifier.store.snapshotFor(s.session)
	if len(devices) == 0 {
		return
	}
	now := notifier.now()
	closedAt := closed.closedAt
	if closedAt.IsZero() {
		closedAt = now
	}
	chat := pushNativeChat{BridgeID: closed.bridgeID}
	admitted := make([]pushDeviceRecord, 0, len(pushedRefs))
	notifier.mu.Lock()
	for _, device := range pushDevicesByID(devices) {
		refs := pushedRefs[device.DeviceID]
		if len(refs) == 0 {
			continue
		}
		slices.Sort(refs)
		for _, hostRef := range refs {
			key := pushCoalesceKey{deviceID: device.DeviceID, windowID: closed.windowID, kind: pushKindClear}
			if notifier.admitLocked(key, now, false) != "" {
				break
			}
			record := device
			if hostRef != "" {
				record.HostRef = hostRef
			}
			admitted = append(admitted, record)
		}
	}
	notifier.mu.Unlock()
	for _, device := range admitted {
		job, err := buildPushJob(device, salt, s.session, closed.windowID, chat, "", "", pushKindClear, 0, false, closedAt)
		if err != nil {
			continue
		}
		if device.HostRef != "" {
			// Scope clear collapse keys per hostRef so clears for distinct
			// saved-host aliases never overwrite one another in FCM/APNs.
			job.collapse = pushCollapseKey(salt, device.DeviceID, s.session, closed.windowID+"\n"+device.HostRef, pushKindClear)
		}
		notifier.post(job, nil)
	}
}

// sendClearSync delivers a silent clear push inline on the caller's goroutine
// (used when an in-flight push lands after its window already closed, so the
// caller's inflight wait group and post slot cover the follow-up clear).
func (n *pushNotifier) sendClearSync(
	deviceID string,
	hostRef string,
	session string,
	windowID string,
	bridgeID string,
	closedAt time.Time,
) {
	n.sendClearSyncContext(context.Background(), deviceID, hostRef, session, windowID, bridgeID, closedAt)
}

func (n *pushNotifier) sendClearSyncContext(
	ctx context.Context,
	deviceID string,
	hostRef string,
	session string,
	windowID string,
	bridgeID string,
	closedAt time.Time,
) {
	if deviceID == "" || session == "" || windowID == "" {
		return
	}
	if ctx != nil && ctx.Err() != nil {
		return
	}
	devices, salt := n.store.snapshotFor(session)
	var target *pushDeviceRecord
	for _, device := range pushDevicesByID(devices) {
		if device.DeviceID == deviceID {
			copyDevice := device
			if hostRef != "" {
				copyDevice.HostRef = hostRef
			}
			target = &copyDevice
			break
		}
	}
	if target == nil {
		return
	}
	now := n.now()
	if closedAt.IsZero() {
		closedAt = now
	}
	n.mu.Lock()
	refused := n.admitLocked(pushCoalesceKey{deviceID: deviceID, windowID: windowID, kind: pushKindClear}, now, false)
	n.mu.Unlock()
	if refused != "" {
		return
	}
	job, err := buildPushJob(*target, salt, session, windowID, pushNativeChat{BridgeID: bridgeID}, "", "", pushKindClear, 0, false, closedAt)
	if err != nil {
		return
	}
	if target.HostRef != "" {
		// Scope clear collapse keys per hostRef so concurrent follow-up clears
		// for distinct saved-host aliases never overwrite one another.
		job.collapse = pushCollapseKey(salt, target.DeviceID, session, windowID+"\n"+target.HostRef, pushKindClear)
	}
	n.deliverWithRetriesContext(ctx, job, pushRetryDelays)
}

// noteStatusSentLocked records that a status push of kind for windowID
// reached deviceID.
func (n *pushNotifier) noteStatusSentLocked(deviceID string, windowID string, kind string, now time.Time) {
	key := pushDeviceWindow{deviceID: deviceID, windowID: windowID}
	if _, ok := n.statusSent[key]; !ok && len(n.statusSent) >= maxPushStatusSent {
		var oldest pushDeviceWindow
		var oldestAt time.Time
		for candidate, sent := range n.statusSent {
			if oldestAt.IsZero() || sent.at.Before(oldestAt) {
				oldest, oldestAt = candidate, sent.at
			}
		}
		delete(n.statusSent, oldest)
	}
	sent := n.statusSent[key]
	if kind == pushKindFinished {
		sent.finishedAt = now
	} else {
		sent.attention, sent.attentionAt = kind, now
	}
	sent.at = now
	n.statusSent[key] = sent
}

// forgetStatusLocked drops what deviceID's slot for kind was last sent for
// windowID, unless a push of that kind reached it after since: a status of
// that kind the device will not hear of means an alert for the window is all
// it hears, so an earlier status no longer stands for it.
func (n *pushNotifier) forgetStatusLocked(deviceID string, windowID string, kind string, since time.Time) {
	key := pushDeviceWindow{deviceID: deviceID, windowID: windowID}
	sent, ok := n.statusSent[key]
	if !ok {
		return
	}
	switch kind {
	case pushKindFinished:
		if !sent.finishedAt.After(since) {
			sent.finishedAt = time.Time{}
		}
	case pushKindPermission, pushKindInput:
		if !sent.attentionAt.After(since) {
			sent.attention, sent.attentionAt = "", time.Time{}
		}
	default:
		return
	}
	n.statusSent[key] = sent
}

// alertRedundantLocked reports whether a window alert would only repeat a
// status that reached device for the window and still holds: the program
// waits on a request of the kind the device's request slot shows, or a turn
// finished under pushStatusAlertGrace ago and the program still reports done
// or idle. Anything else (a status the device turned off or never got, a
// program that works again or exited) leaves the alert as all the device
// hears.
func (n *pushNotifier) alertRedundantLocked(
	device pushDeviceRecord,
	windowID string,
	view pushServerView,
	now time.Time,
) bool {
	sent, ok := n.statusSent[pushDeviceWindow{deviceID: device.DeviceID, windowID: windowID}]
	if !ok {
		return false
	}
	if kind := view.blocked[windowID]; kind != "" {
		return sent.attention == kind
	}
	return view.finished[windowID] && !sent.finishedAt.IsZero() &&
		now.Sub(sent.finishedAt) < pushStatusAlertGrace
}

// programStatusPushKind is the push a terminal program's OSC 7501 status
// change calls for, or "" for none. A program that stops working with done or
// idle finished its turn; one that newly blocks needs the user, for a
// permission or, for any other kind, an answer. Neither the message nor the
// title is sent: a push carries only its kind.
func programStatusPushKind(before, after programStatusSummary) string {
	if after.state == "blocked" {
		if before.state == "blocked" && before.kind == after.kind {
			return ""
		}
		if after.kind == "permission" {
			return pushKindPermission
		}
		return pushKindInput
	}
	if before.state == "working" && (after.state == "done" || after.state == "idle") {
		return pushKindFinished
	}
	return ""
}

// programStatusPushKinds is the push each status change within one PTY read
// calls for, from before through the recorded steps to after, so the read
// boundaries do not decide which turns and requests are pushed.
func programStatusPushKinds(
	before programStatusSummary,
	steps []programStatusSummary,
	after programStatusSummary,
) []string {
	var kinds []string
	previous := before
	for _, next := range steps {
		if kind := programStatusPushKind(previous, next); kind != "" {
			kinds = append(kinds, kind)
		}
		previous = next
	}
	if kind := programStatusPushKind(previous, after); kind != "" {
		kinds = append(kinds, kind)
	}
	return kinds
}

// raisePushAlert sends a window alert raised by categories.
func (s *muxServer) raisePushAlert(windowID string, categories pushAlertCategories) {
	if categories == 0 {
		return
	}
	s.raisePush(windowID, pushKindAlert, pushNativeChat{}, categories)
}

func (s *muxServer) raisePush(windowID string, kind string, chat pushNativeChat, alerts pushAlertCategories) {
	s.raiseEligiblePush(windowID, kind, chat, alerts, s.pushNotifier().now(), nil)
}

// raiseEligiblePush sends an event that happened at at, or later, to the
// devices that are not watching.
func (s *muxServer) raiseEligiblePush(windowID string, kind string, chat pushNativeChat, alerts pushAlertCategories, at time.Time, eligibleLocked func(*pushNotifier) pushEligibility) {
	notifier := s.pushNotifier()
	devices, allDevices, salt := notifier.store.deliverySnapshot(s.session)
	if len(devices) == 0 || windowID == "" {
		return
	}
	view := s.pushView(notifier.presenceClientIDs())
	now := notifier.now()

	notifier.mu.Lock()
	// Check which held bells were seen under the same lock that admits
	// each post. A presence report can arrive while taking the snapshots.
	if eligibleLocked != nil {
		devices = eligibleLocked(notifier).recipients(devices, kind, now)
	}
	if _, closed := notifier.closedWindows[windowID]; closed || notifier.superseded[chat.BridgeID] {
		notifier.mu.Unlock()
		return
	}
	if kind == pushKindAlert {
		for deviceID := range notifier.presence {
			if notifier.attendingLocked(deviceID, windowID, chat, view, now) {
				notifier.mu.Unlock()
				return
			}
		}
	}
	admitted := make([]pushDeviceRecord, 0, len(devices))
	for _, device := range pushRecipients(devices, kind, alerts, now) {
		held := kind != pushKindAlert && notifier.attendingLocked(device.DeviceID, windowID, chat, view, now)
		if (held && !notifier.unseenLocked(device.DeviceID, windowID, chat, at, view, now)) ||
			(chat.BridgeID == "" && notifier.coveredSinceLocked(device.DeviceID, windowID, at)) ||
			(kind == pushKindAlert && notifier.alertRedundantLocked(device, windowID, view, now)) {
			continue
		}
		if notifier.wasRaisedLocked(device.DeviceID, kind, windowID, chat.BridgeID, now) {
			notifier.noteWindowPushedLocked(device.DeviceID, windowID, device.HostRef, now)
			continue
		}
		wanted := device.wantedAlerts(alerts)
		covered := notifier.coveredLocallyLocked(allDevices, device.DeviceID, kind, chat.BridgeID, wanted, view, now)
		if covered {
			notifier.noteWindowPushedLocked(device.DeviceID, windowID, device.HostRef, now)
		}
		if covered || held {
			happened := now
			if held && chat.BridgeID == "" {
				// A chat's turn ended between at and now.
				happened = at
			}
			notifier.deferLocked(pushDeferred{
				held:     held,
				deviceID: device.DeviceID,
				windowID: windowID,
				chat:     chat,
				kind:     kind,
				alerts:   alerts,
				at:       happened,
				earliest: at,
			}, devices)
			continue
		}
		key := pushCoalesceKey{deviceID: device.DeviceID, windowID: windowID, kind: kind}
		switch notifier.admitLocked(key, now, true) {
		case "":
		case pushResultCoalesced:
			// The same kind reached it a moment ago and still stands.
			continue
		default:
			// Its budget refused it, so the device will not hear of it.
			notifier.forgetStatusLocked(device.DeviceID, windowID, kind, now)
			continue
		}
		admitted = append(admitted, device)
	}
	notifier.mu.Unlock()

	for _, device := range admitted {
		request := kind == pushKindAlert && view.blocked[windowID] != ""
		job, err := buildPushJob(device, salt, view.session, windowID, chat, view.agents[windowID], view.titles[windowID], kind, alerts, request, now, devices...)
		if err != nil {
			continue
		}
		job.admittedAt = now
		notifier.post(job, nil)
	}
}

// raisePushAttention sends a pending permission or input request on bridgeID
// (shown in windowID) to every device that has not been sent this generation
// of it yet. A device that is watching, covered locally, backed off or capped
// is not marked, so the next poll tries again while the request is pending.
// info is the bridge's status, whose own delivery record outlives this server.
func (s *muxServer) raisePushAttention(
	windowID string,
	chat pushNativeChat,
	kind string,
	generation uint64,
	info acpBridgeInfo,
) {
	notifier := s.pushNotifier()
	devices, allDevices, salt := notifier.store.deliverySnapshot(s.session)
	if len(devices) == 0 || windowID == "" || generation == 0 {
		return
	}
	view := s.pushView(notifier.presenceClientIDs())
	now := notifier.now()

	type admittedDevice struct {
		record   pushDeviceRecord
		key      pushAttentionKey
		previous uint64
	}
	notifier.mu.Lock()
	if _, closed := notifier.closedWindows[windowID]; closed || notifier.superseded[chat.BridgeID] {
		notifier.mu.Unlock()
		return
	}
	// An earlier server may have delivered the approval before this phone
	// muted the host or changed its preferences. Keep every registered alias
	// for the clear, but apply today's preferences to any new notification.
	for _, device := range devices {
		key := pushAttentionKey{deviceID: device.DeviceID, bridgeID: chat.BridgeID, kind: kind}
		previous := max(notifier.delivered[key], info.PushDelivered[acpPushDeliveredKey(device.DeviceID, kind)])
		if previous >= generation {
			notifier.noteWindowPushedLocked(device.DeviceID, windowID, device.HostRef, now)
			notifier.delivered[key] = previous
		}
	}
	admitted := make([]admittedDevice, 0, len(devices))
	var raised []pushAttentionKey
	for _, device := range pushRecipients(devices, kind, 0, now) {
		key := pushAttentionKey{deviceID: device.DeviceID, bridgeID: chat.BridgeID, kind: kind}
		previous := max(notifier.delivered[key], info.PushDelivered[acpPushDeliveredKey(device.DeviceID, kind)])
		if previous >= generation {
			continue
		}
		if notifier.requestRaisedLocked(device.DeviceID, kind, chat.BridgeID, info.OldestPendingIDs[kind]) {
			notifier.noteWindowPushedLocked(device.DeviceID, windowID, device.HostRef, now)
			notifier.delivered[key] = generation
			raised = append(raised, key)
			continue
		}
		if notifier.attendingLocked(device.DeviceID, windowID, chat, view, now) {
			continue
		}
		if notifier.coveredLocallyLocked(allDevices, device.DeviceID, kind, chat.BridgeID, 0, view, now) {
			notifier.noteWindowPushedLocked(device.DeviceID, windowID, device.HostRef, now)
			continue
		}
		coalesceKey := pushCoalesceKey{deviceID: device.DeviceID, windowID: windowID, kind: kind}
		if notifier.admitLocked(coalesceKey, now, true) != "" {
			continue
		}
		notifier.delivered[key] = generation
		admitted = append(admitted, admittedDevice{device, key, previous})
	}
	notifier.mu.Unlock()

	for _, key := range raised {
		_ = pushRecordBridgeDelivered(chat.BridgeID, key.deviceID, kind, generation)
	}
	for _, entry := range admitted {
		job, err := buildPushJob(entry.record, salt, view.session, windowID, chat, view.agents[windowID], view.titles[windowID], kind, 0, false, now)
		if err != nil {
			continue
		}
		key, previous := entry.key, entry.previous
		// Recorded in the bridge before sending, so a successor server does not
		// push it again even if this one exits mid-delivery.
		_ = pushRecordBridgeDelivered(chat.BridgeID, key.deviceID, kind, generation)
		notifier.post(job, func(result string) {
			switch result {
			case pushResultSent, pushResultRejected:
				// Delivered, or the function refused the event itself:
				// sending it again cannot help.
				return
			}
			// Not delivered: throttled, failed, or the registration was
			// refused (bad ticket, dead token). Let a later poll raise it
			// again, which reaches the app once it registers afresh.
			notifier.mu.Lock()
			// Release only a filtered attempt. Ordinary network failures
			// must retain the normal coalescing interval between polls.
			if result == pushResultFiltered {
				sent := pushCoalesceKey{deviceID: key.deviceID, windowID: windowID, kind: kind}
				if notifier.lastSent[sent].Equal(now) {
					delete(notifier.lastSent, sent)
				}
			}
			current := notifier.delivered[key]
			if current == generation {
				notifier.delivered[key] = previous
			}
			notifier.mu.Unlock()
			// A refused registration also clears this device's memory, so the
			// bridge's record must be rolled back even when ours is gone.
			if current == generation || result == pushResultBadTicket ||
				result == pushResultUnregistered {
				_ = pushRecordBridgeDelivered(chat.BridgeID, key.deviceID, kind, previous)
			}
		})
	}
}

func (n *pushNotifier) presenceClientIDs() []string {
	n.mu.Lock()
	defer n.mu.Unlock()
	clientIDs := make([]string, 0, len(n.presence))
	for _, presence := range n.presence {
		clientIDs = append(clientIDs, presence.clientID)
	}
	return clientIDs
}

// post delivers job in the background and reports the result to done.
func (n *pushNotifier) post(job pushJob, done func(string)) {
	status := job.windowID != "" && job.kind != pushKindAlert && job.kind != pushKindTest && job.kind != pushKindClear
	if status {
		n.mu.Lock()
		n.statusPosting[job.windowID]++
		n.mu.Unlock()
	}
	// Once a closing server's drain waits on inflight, a later post is not
	// counted: WaitGroup.Add must not race its Wait.
	n.mu.Lock()
	n.sending++
	counted := !n.stopPosts
	if counted {
		n.inflight.Add(1)
	}
	n.mu.Unlock()
	go func() {
		if counted {
			defer n.inflight.Done()
		}
		defer n.doneSending()
		if status {
			defer func() {
				n.mu.Lock()
				if n.statusPosting[job.windowID]--; n.statusPosting[job.windowID] <= 0 {
					delete(n.statusPosting, job.windowID)
				}
				n.mu.Unlock()
			}()
		}
		n.posts <- struct{}{}
		defer func() { <-n.posts }()
		result := n.deliver(job)
		if done != nil {
			done(result)
		}
	}()
}

func (n *pushNotifier) doneSending() {
	n.mu.Lock()
	n.sending--
	n.mu.Unlock()
}

var pushTicketHashPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

// pushTestTarget binds the acknowledgment to this server's workspace.
// Only the digest travels back to the app, never the ticket or session name.
func pushTestTarget(session, deviceID, hostRef, ticketHash string) string {
	return pushTicketHash("push-test-v1\n" + session + "\n" + deviceID + "\n" + hostRef + "\n" + ticketHash)
}

// sendTest posts a test event to one device and waits for the outcome.
func (n *pushNotifier) sendTest(deviceID, session, hostRef, ticketHash string) string {
	devices, salt := n.store.snapshotFor(session)
	// Older clients name just the device. Newer clients test one saved
	// host, even when aliases share this workspace. Match in the same
	// snapshot that supplies the delivery job, before spending any budget.
	targeted := hostRef != "" || ticketHash != ""
	if !targeted {
		devices = pushDevicesByID(devices)
	}
	var device *pushDeviceRecord
	for _, candidate := range devices {
		if candidate.DeviceID != deviceID {
			continue
		}
		if targeted && (candidate.HostRef != hostRef || pushTicketHash(candidate.Ticket) != ticketHash) {
			continue
		}
		device = &candidate
		break
	}
	if device == nil {
		return pushResultNotRegistered
	}
	now := n.now()
	n.mu.Lock()
	refused := n.admitLocked(pushCoalesceKey{deviceID: deviceID, kind: pushKindTest}, now, false)
	n.mu.Unlock()
	if refused != "" {
		return refused
	}
	// A test opens the host, not a window, so the payload names neither.
	job, err := buildPushJob(*device, salt, "", "", pushNativeChat{}, "", "", pushKindTest, 0, false, now)
	if err != nil {
		return pushResultFailed
	}
	job.collapse = pushCollapseKey(salt, deviceID, session, "test", pushKindTest)
	// The app is waiting on the answer, so a test gets one attempt.
	return n.deliverWithRetries(job, nil)
}

// pushAgentName is a window's detected agent (the command name MonkeyMux
// tracks, such as "claude" or "cursor-agent") when it is a short lowercase
// id, so the app can name the agent in the notification it shows. It travels
// only inside the encrypted payload.
func pushAgentName(tool string) string {
	if len(tool) == 0 || len(tool) > 32 {
		return ""
	}
	for index := 0; index < len(tool); index++ {
		c := tool[index]
		if (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' {
			return ""
		}
	}
	return tool
}

// pushTitleMaxRunes caps the window title a push carries.
const pushTitleMaxRunes = 64

// pushGenericTitles are non-shell window titles that say nothing about the
// window (shells are checked through isShellCommandName).
var pushGenericTitles = map[string]bool{
	"login": true, "monkeymux": true, "shell": true, "terminal": true, "tmux": true,
}

var (
	pushHostTitlePattern = regexp.MustCompile(
		`^[a-z0-9][a-z0-9-]*(\.[a-z0-9][a-z0-9-]*)+$`,
	)
	pushStatusTitlePattern = regexp.MustCompile(
		`^(idle|ready|running|thinking|waiting|working)( \(.*\))?$`,
	)
	// A shell's default title, `user@host` with an optional `: folder`.
	pushUserHostTitlePattern = regexp.MustCompile(`^[^\s@]+@[^\s:]+(:.*)?$`)
)

// pushWindowTitleLocked is the window's title as a notification names it,
// close to what the window bar shows: the agent's session title, else the
// title the program set, else the window's name, else its folder. A title
// that says nothing the notification does not already (a shell, the agent's
// own name, a host name, a path, a shell's `user@host`, a bare status word)
// is skipped. It travels only inside the encrypted payload.
func pushWindowTitleLocked(window *muxWindow, agent string) string {
	for _, candidate := range []string{
		window.agentSessionTitle,
		window.paneTitle,
		window.name,
	} {
		if title := pushTitleCandidate(candidate, agent); title != "" {
			return title
		}
	}
	return pushFolderTitle(window.cwd, agent)
}

// pushTitleCandidate cleans a title for a notification, or returns "" when it
// says nothing: control characters and runs of space collapse, and leading
// decoration such as a spinner or status glyph goes. A path or a shell's
// `user@host` title is left out.
func pushTitleCandidate(value string, agent string) string {
	fields := strings.FieldsFunc(value, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsControl(r)
	})
	joined := strings.Join(fields, " ")
	if strings.HasPrefix(joined, "/") || strings.HasPrefix(joined, "~") ||
		pushUserHostTitlePattern.MatchString(joined) {
		return ""
	}
	title := strings.TrimLeftFunc(joined, func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsDigit(r)
	})
	lowered := strings.ToLower(title)
	if lowered == "" ||
		pushGenericTitles[lowered] ||
		(!strings.ContainsAny(lowered, " /\\") && isShellCommandName(lowered)) ||
		pushHostTitlePattern.MatchString(lowered) ||
		pushStatusTitlePattern.MatchString(lowered) {
		return ""
	}
	if agentPushTitleSuppressed(agent, lowered) {
		return ""
	}
	if runes := []rune(title); len(runes) > pushTitleMaxRunes {
		title = strings.TrimRightFunc(
			string(runes[:pushTitleMaxRunes-1]), unicode.IsSpace,
		) + "…"
	}
	return title
}

// pushFolderTitle names a window by its working folder, unless that is the
// home folder or the root, which say nothing.
func pushFolderTitle(cwd string, agent string) string {
	cwd = strings.TrimSpace(cwd)
	if cwd == "" {
		return ""
	}
	clean := filepath.Clean(cwd)
	if home, err := os.UserHomeDir(); err == nil && clean == filepath.Clean(home) {
		return ""
	}
	base := filepath.Base(clean)
	if base == "." || base == string(filepath.Separator) || base == "~" {
		return ""
	}
	return pushTitleCandidate(base, agent)
}

func buildPushJob(
	device pushDeviceRecord,
	salt []byte,
	session string,
	windowID string,
	chat pushNativeChat,
	agent string,
	title string,
	kind string,
	alerts pushAlertCategories,
	request bool,
	now time.Time,
	aliases ...pushDeviceRecord,
) (pushJob, error) {
	publicKey, err := parsePushPublicKey(device.PublicKey)
	if err != nil {
		return pushJob{}, err
	}
	// Each saved alias chooses independently from the original event.
	// Narrow only the categories sealed into this alias's payload.
	sourceAlerts := alerts
	alerts = device.wantedAlerts(sourceAlerts)
	plaintext, err := json.Marshal(struct {
		V       int    `json:"v"`
		HostRef string `json:"hostRef"`
		Window  string `json:"window"`
		pushNativeChat
		SessionID string   `json:"sessionId"`
		Kind      string   `json:"kind"`
		Agent     string   `json:"agent,omitempty"`
		Title     string   `json:"title,omitempty"`
		Alert     []string `json:"alert,omitempty"`
		// Request marks an alert raised while the window's program waits on
		// the user, which the app shows in the window's request slot.
		Request bool  `json:"request,omitempty"`
		TS      int64 `json:"ts"`
	}{1, device.HostRef, windowID, chat, session, kind, agent, title, alerts.names(), request, now.Unix()})
	if err != nil {
		return pushJob{}, err
	}
	payload, err := encryptPushPayload(publicKey, plaintext)
	if err != nil {
		return pushJob{}, err
	}
	job := pushJob{
		alerts:   alerts,
		deviceID: device.DeviceID,
		hostRef:  device.HostRef,
		ticket:   device.Ticket,
		kind:     kind,
		collapse: pushCollapseKey(salt, device.DeviceID, session, windowID, kind),
		payload:  payload,
		session:  session,
		windowID: windowID,
	}
	if kind == pushKindAlert || kind == pushKindFinished {
		for _, alias := range aliases {
			if alias.DeviceID != device.DeviceID || alias.HostRef == device.HostRef ||
				alias.SessionKey != device.SessionKey || alias.MutedUntilMs > now.UnixMilli() ||
				!alias.wantsEvent(kind, sourceAlerts) {
				continue
			}
			// The reference is inside the ciphertext. Never relabel a
			// sealed message or send it through a newly acquired alias.
			alternate, err := buildPushJob(alias, salt, session, windowID, chat, agent, title,
				kind, sourceAlerts, request, now)
			if err == nil {
				job.alternates = append(job.alternates, alternate)
			}
		}
	}
	return job, nil
}

// deliver posts a job with retries and applies the function's answer.
func (n *pushNotifier) deliver(job pushJob) string {
	result := n.deliverWithRetries(job, pushRetryDelays)
	if result != pushResultSent && !job.admittedAt.IsZero() {
		// It never arrived, so the next event of its kind is not coalesced
		// into it, and an earlier status of its kind no longer stands for it.
		key := pushCoalesceKey{deviceID: job.deviceID, windowID: job.windowID, kind: job.kind}
		n.mu.Lock()
		if last, ok := n.lastSent[key]; ok && last.Equal(job.admittedAt) {
			delete(n.lastSent, key)
		}
		n.forgetStatusLocked(job.deviceID, job.windowID, job.kind, job.admittedAt)
		n.mu.Unlock()
	}
	return result
}

func (n *pushNotifier) deliverOrchestratorJob(ctx context.Context, job pushJob) string {
	if ctx.Err() != nil {
		return pushResultFailed
	}
	if n.posts != nil {
		select {
		case n.posts <- struct{}{}:
			defer func() { <-n.posts }()
		case <-ctx.Done():
			return pushResultFailed
		}
	}
	return n.deliverWithRetriesContext(ctx, job, nil)
}

func (n *pushNotifier) deliverWithRetries(job pushJob, retryDelays []time.Duration) string {
	return n.deliverWithRetriesContext(context.Background(), job, retryDelays)
}

func (n *pushNotifier) deliverWithRetriesContext(ctx context.Context, job pushJob, retryDelays []time.Duration) string {
	if ctx == nil {
		ctx = context.Background()
	}
	if ctx.Err() != nil {
		return pushResultFailed
	}
	for attempt := 0; ; attempt++ {
		if ctx.Err() != nil {
			return pushResultFailed
		}
		target, ok := n.store.attemptTarget(job)
		if !ok {
			// A skipped approval has not been delivered. Its generation
			// can be polled again after the mute ends if still pending.
			return pushResultFiltered
		}
		body, err := json.Marshal(map[string]string{
			"ticket":   target.ticket,
			"kind":     target.kind,
			"collapse": target.collapse,
			"payload":  target.payload,
		})
		if err != nil || ctx.Err() != nil {
			return pushResultFailed
		}
		status, retryAfter, err := n.postOnceContext(ctx, body)
		switch {
		case err == nil && status == http.StatusAccepted:
			if job.windowID != "" && job.kind != pushKindTest && job.kind != pushKindClear {
				now := n.now()
				var closedInfo *pushClosedWindowInfo
				n.mu.Lock()
				if info, closed := n.closedWindows[job.windowID]; closed {
					copyInfo := info
					closedInfo = &copyInfo
				} else {
					n.noteWindowPushedLocked(job.deviceID, job.windowID, target.hostRef, now)
					switch job.kind {
					case pushKindPermission, pushKindInput, pushKindFinished:
						n.noteStatusSentLocked(job.deviceID, job.windowID, job.kind, now)
					}
				}
				n.mu.Unlock()
				if closedInfo != nil {
					n.sendClearSyncContext(ctx, job.deviceID, target.hostRef, job.session, job.windowID, closedInfo.bridgeID, closedInfo.at)
				}
			}
			return pushResultSent
		case err == nil && status == http.StatusUnauthorized:
			n.rejectTicket(job.deviceID, target.ticket, pushRejectedBadTicket)
			return pushResultBadTicket
		case err == nil && status == http.StatusGone:
			n.rejectTicket(job.deviceID, target.ticket, pushRejectedUnregistered)
			return pushResultUnregistered
		case err == nil && status == http.StatusTooManyRequests:
			n.backOff(job.deviceID, pushBudgetFor(job.kind), retryAfter)
			return pushResultRateLimited
		case err == nil && status < http.StatusInternalServerError:
			return pushResultRejected
		}
		if attempt >= len(retryDelays) {
			return pushResultFailed
		}
		if !n.waitRetry(ctx, retryDelays[attempt]) {
			return pushResultFailed
		}
	}
}

func (n *pushNotifier) waitRetry(ctx context.Context, d time.Duration) bool {
	if ctx.Err() != nil {
		return false
	}
	if n.sleep != nil {
		n.sleep(d)
		return ctx.Err() == nil
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-timer.C:
		return true
	case <-ctx.Done():
		return false
	}
}

func (n *pushNotifier) postOnce(body []byte) (int, time.Duration, error) {
	return n.postOnceContext(context.Background(), body)
}

func (n *pushNotifier) postOnceContext(ctx context.Context, body []byte) (int, time.Duration, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return 0, 0, err
	}
	reqCtx, cancel := context.WithTimeout(ctx, pushRequestTimeout)
	defer cancel()
	request, err := http.NewRequestWithContext(reqCtx, http.MethodPost, n.endpoint, bytes.NewReader(body))
	if err != nil {
		return 0, 0, err
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("User-Agent", "monkeymux/"+monkeyMuxVersion)
	response, err := n.client.Do(request)
	if err != nil {
		return 0, 0, err
	}
	defer response.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, pushResponseBodyLimit))
	var retryAfter time.Duration
	if seconds, err := strconv.Atoi(strings.TrimSpace(response.Header.Get("Retry-After"))); err == nil && seconds > 0 {
		retryAfter = time.Duration(seconds) * time.Second
	}
	return response.StatusCode, retryAfter, nil
}

func (n *pushNotifier) backOff(deviceID string, budget pushBudget, retryAfter time.Duration) {
	if retryAfter <= 0 {
		retryAfter = pushDefaultBackoff
	}
	if retryAfter > pushMaxBackoff {
		retryAfter = pushMaxBackoff
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	n.backoffUntil[pushBudgetKey{deviceID: deviceID, budget: budget}] = n.now().Add(retryAfter)
}

// pushAlertOutputCategories reports whether a window's output carried a bell
// or a desktop notification: OSC 9 text, OSC 777;notify, or an OSC 99
// notification that is not a query or a close request. Shell-integration OSC
// 777 marks (precmd, preexec) and progress reports do not count.
func pushAlertOutputCategories(bell bool, completedOscs [][]byte) pushAlertCategories {
	var categories pushAlertCategories
	if bell {
		categories |= pushAlertBell
	}
	if isPushNoticeOutput(completedOscs) {
		categories |= pushAlertNotice
	}
	return categories
}

// isPushNoticeOutput reports whether completedOscs hold a desktop
// notification.
func isPushNoticeOutput(completedOscs [][]byte) bool {
	for _, payload := range completedOscs {
		if !isForwardableOscNotification(payload) {
			continue
		}
		code, rest, _ := strings.Cut(string(payload), ";")
		switch code {
		case "777":
			if sub, _, _ := strings.Cut(rest, ";"); sub == "notify" {
				return true
			}
		case "99":
			metadata, _, _ := strings.Cut(rest, ";")
			if !strings.Contains(metadata, "p=?") && !strings.Contains(metadata, "p=close") {
				return true
			}
		default:
			return true
		}
	}
	return false
}

// startPushLoop runs the notifier off the PTY readers: it delivers queued
// window alerts and polls native agent bridges while any device is
// registered.
func (s *muxServer) startPushLoop() {
	notifier := s.pushNotifier()
	go func() {
		ticker := time.NewTicker(pushBridgePollInterval)
		defer ticker.Stop()
		// hold fires when the earliest held alert is due; nil while none is.
		var hold <-chan time.Time
		for {
			select {
			case alert := <-notifier.alerts:
				s.consumePushAlertEvent(alert)
				if hold == nil && alert.kind == "" {
					hold = time.After(pushAlertHold)
				}
			case <-notifier.closedNotify:
				s.consumePushWindowCloses()
			case <-hold:
				hold = nil
				if next := s.releaseHeldPushAlerts(); next > 0 {
					hold = time.After(next)
				}
			case <-ticker.C:
				if s.isClosed() {
					return
				}
				s.pollPushBridges()
			}
		}
	}()
}

// Ownership changes and new chat deliveries take the same lock. Already
// admitted jobs keep their retries. A returning server needs a fresh baseline.
func (n *pushNotifier) setSuperseded(bridges map[string]bool) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.superseded = bridges
	for id := range bridges {
		delete(n.bridges, id)
	}
	for key := range n.pending {
		if bridges[key.bridgeID] {
			delete(n.pending, key)
		}
	}
	n.deferred = slices.DeleteFunc(n.deferred, func(event pushDeferred) bool {
		return bridges[event.chat.BridgeID]
	})
}

func (n *pushNotifier) isSuperseded(bridgeID string) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.superseded[bridgeID]
}

func (s *muxServer) pollPushBridges() {
	notifier := s.pushNotifier()
	if devices, _ := notifier.store.snapshotFor(s.session); len(devices) == 0 {
		notifier.mu.Lock()
		clear(notifier.bridges)
		clear(notifier.delivered)
		clear(notifier.pending)
		notifier.deferred = nil
		notifier.mu.Unlock()
		return
	}
	notifier.mu.Lock()
	notifier.sending++
	defer notifier.doneSending()
	notifier.mu.Unlock()
	type target struct{ windowID, bridgeID string }
	s.mu.Lock()
	targets := make([]target, 0)
	for _, window := range s.windows {
		if !window.closed && validAcpBridgeID(window.nativeAcpBridgeID) {
			targets = append(targets, target{window.id, window.nativeAcpBridgeID})
		}
	}
	s.mu.Unlock()
	live := map[string]bool{}
	for _, target := range targets {
		live[target.bridgeID] = true
		if notifier.isSuperseded(target.bridgeID) {
			continue
		}
		// A turn can end between the bridge's look at its chats and its answer.
		asked := notifier.now()
		info, err := pushBridgeStatus(target.bridgeID)
		if err != nil {
			// Keep the baseline: events while the status read failed are
			// still seen on the next successful poll.
			continue
		}
		if finished, sessionRef := notifier.observeBridge(target.bridgeID, info, asked); finished {
			notifier.mu.Lock()
			at := notifier.bridges[target.bridgeID].previousAt
			notifier.mu.Unlock()
			s.raiseEligiblePush(target.windowID, pushKindFinished, pushNativeChat{target.bridgeID, sessionRef}, 0, at, nil)
		}
		pendingPermission, pendingInput := pushPendingRequests(info)
		if notifier.pendingHeld(target.bridgeID, pushKindPermission, pendingPermission) {
			s.raisePushAttention(target.windowID, pushNativeChat{target.bridgeID, info.PermissionSessionRef}, pushKindPermission, pendingPermission, info)
		}
		if notifier.pendingHeld(target.bridgeID, pushKindInput, pendingInput) {
			s.raisePushAttention(target.windowID, pushNativeChat{target.bridgeID, info.InputSessionRef}, pushKindInput, pendingInput, info)
		}
		// Now, while the status is new: the next bridge may answer late.
		s.flushPushDeferred()
		notifier.mu.Lock()
		if bridge, ok := notifier.bridges[target.bridgeID]; ok {
			bridge.fresh = false
			notifier.bridges[target.bridgeID] = bridge
		}
		notifier.mu.Unlock()
	}
	notifier.mu.Lock()
	for bridgeID := range notifier.bridges {
		if !live[bridgeID] {
			delete(notifier.bridges, bridgeID)
		}
	}
	for key := range notifier.delivered {
		if !live[key.bridgeID] {
			delete(notifier.delivered, key)
		}
	}
	for key := range notifier.pending {
		if !live[key.bridgeID] {
			delete(notifier.pending, key)
		}
	}
	notifier.mu.Unlock()
	s.flushPushDeferred()
}

// pendingHeld reports whether request, the pending request of kind on
// bridgeID that pushPendingRequests names (0 when none is pending), has been
// seen pending for pushAttentionHold. Another request starts the wait again,
// so a stream of requests an attached app approves on its own is never taken
// for one the user has to answer.
func (n *pushNotifier) pendingHeld(bridgeID string, kind string, request uint64) bool {
	key := pushPendingKey{bridgeID: bridgeID, kind: kind}
	now := n.now()
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.superseded[bridgeID] {
		return false
	}
	if request == 0 {
		delete(n.pending, key)
		return false
	}
	sighting, seen := n.pending[key]
	if !seen || sighting.generation != request {
		n.pending[key] = pushPendingSighting{generation: request, since: now}
		return false
	}
	return now.Sub(sighting.since) >= pushAttentionHold
}

// observeBridge compares a bridge's completed-turn counter with the last poll
// and reports whether a turn finished. The first sighting only sets the
// baseline; a restarted bridge also forgets which requests were delivered.
func (n *pushNotifier) observeBridge(bridgeID string, info acpBridgeInfo, asked time.Time) (bool, string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.superseded[bridgeID] {
		return false, ""
	}
	previous, known := n.bridges[bridgeID]
	next := pushBridgeBaseline{
		startedAt: info.StartedAt, turns: info.CompletedTurns, polledAt: asked, previousAt: previous.polledAt,
		busy: len(info.WorkingSessionRefs) > 0, busyRefs: info.WorkingSessionRefs, fresh: true,
	}
	if info.WorkingSessionRefs == nil {
		// Too many to list, or a bridge before 0.1.387.
		next.busy, next.busyRefs = info.InFlightTurn > 0, info.InFlightSessionRefs
		// A request can have returned while its subagents still work.
		// Their parents need not be among the requests still in flight.
		if info.ActiveChildren > 0 {
			next.busy, next.busyRefs = true, nil
		}
	}
	n.bridges[bridgeID] = next
	if known && previous.startedAt != next.startedAt {
		for key := range n.delivered {
			if key.bridgeID == bridgeID {
				delete(n.delivered, key)
			}
		}
		for key := range n.pending {
			if key.bridgeID == bridgeID {
				delete(n.pending, key)
			}
		}
		return false, ""
	}
	if !known || next.turns <= previous.turns {
		return false, ""
	}
	// The poll combines every completion it missed into one notification.
	// Leave its session unknown if those completions span different chats.
	if info.CompletedSessionSince == 0 || info.CompletedSessionSince > previous.turns+1 {
		return true, ""
	}
	return true, info.CompletedSessionRef
}

// pushPendingRequests names, per kind, the pending request a poll waits on
// and then pushes, by generation, or 0 when none of that kind is pending.
// That is the bridge's oldest pending request, so newer ones answered beside
// it neither restart the wait nor push it again. A bridge before 0.1.245 does
// not report it, so its kind's counter stands in, and a newer request of the
// kind restarts the wait. A bridge preserved across an upgrade from an earlier
// build of this branch reports only a combined count; then any kind it has
// ever asked for is treated as possibly pending.
func pushPendingRequests(info acpBridgeInfo) (permission uint64, input uint64) {
	pendingPermission, pendingInput := info.PendingPermission > 0, info.PendingInput > 0
	if !pendingPermission && !pendingInput && info.LegacyPendingAttention > 0 {
		pendingPermission, pendingInput = info.PermissionRequests > 0, info.InputRequests > 0
	}
	if pendingPermission {
		permission = cmp.Or(info.OldestPendingPermission, info.PermissionRequests)
	}
	if pendingInput {
		input = cmp.Or(info.OldestPendingInput, info.InputRequests)
	}
	return permission, input
}

func (n *pushNotifier) deferLocked(event pushDeferred, devices []pushDeviceRecord) {
	event.eligible = pushEligibleAt(devices, event.deviceID, event.kind, event.alerts, event.at)
	for index, existing := range n.deferred {
		if existing.deviceID == event.deviceID && existing.windowID == event.windowID &&
			existing.kind == event.kind {
			existing.eligible.include(event.eligible)
			n.deferred[index].alerts |= event.alerts
			if existing.held || event.held {
				n.deferred[index].at, n.deferred[index].held = event.at, true
				n.deferred[index].earliest = event.earliest
			}
			if existing.chat != event.chat {
				n.deferred[index].chat = pushNativeChat{BridgeID: cmp.Or(existing.chat.BridgeID, event.chat.BridgeID)}
			}
			return
		}
	}
	if len(n.deferred) >= pushEventQueueSize {
		n.deferred = n.deferred[1:]
	}
	n.deferred = append(n.deferred, event)
}

// flushPushDeferred sends deferred one-off events whose local coverage lapsed
// within pushDeferWindow, and forgets the rest once that window passes. Held
// events wait for the end of the grace and are forgotten when stale, which only
// a poll can tell for a chat.
func (s *muxServer) flushPushDeferred() {
	notifier := s.pushNotifier()
	notifier.mu.Lock()
	if len(notifier.deferred) == 0 {
		notifier.mu.Unlock()
		return
	}
	notifier.mu.Unlock()
	devices, allDevices, salt := notifier.store.deliverySnapshot(s.session)
	view := s.pushView(notifier.presenceClientIDs())
	now := notifier.now()
	notifier.mu.Lock()
	type admittedEvent struct {
		event   pushDeferred
		record  pushDeviceRecord
		aliases []pushDeviceRecord
	}
	admitted := make([]admittedEvent, 0)
	kept := notifier.deferred[:0]
	for _, event := range notifier.deferred {
		if now.Sub(event.at) > pushDeferWindow {
			continue
		}
		if _, closed := notifier.closedWindows[event.windowID]; closed {
			continue
		}
		eligible := event.eligible.recipients(devices, event.kind, now)
		if len(eligible) == 0 {
			continue
		}
		record := pushDevicesByID(eligible)[0]
		if event.held && event.chat.BridgeID != "" && !notifier.bridges[event.chat.BridgeID].fresh {
			kept = append(kept, event)
			continue
		}
		if event.held && notifier.staleLocked(event, view, now) {
			continue
		}
		wanted := record.wantedAlerts(event.alerts)
		if notifier.coveredLocallyLocked(allDevices, event.deviceID, event.kind, event.chat.BridgeID, wanted, view, now) {
			kept = append(kept, event)
			continue
		}
		if notifier.attendingLocked(event.deviceID, event.windowID, event.chat, view, now) {
			if event.held {
				kept = append(kept, event)
			}
			continue
		}
		if event.kind == pushKindAlert && notifier.alertRedundantLocked(record, event.windowID, view, now) {
			continue
		}
		key := pushCoalesceKey{deviceID: event.deviceID, windowID: event.windowID, kind: event.kind}
		switch notifier.admitLocked(key, now, true) {
		case "":
		case pushResultCoalesced:
			continue
		default:
			notifier.forgetStatusLocked(event.deviceID, event.windowID, event.kind, now)
			continue
		}
		admitted = append(admitted, admittedEvent{event, record, eligible})
	}
	notifier.deferred = kept
	notifier.mu.Unlock()

	for _, entry := range admitted {
		job, err := buildPushJob(
			entry.record,
			salt,
			view.session,
			entry.event.windowID,
			entry.event.chat,
			view.agents[entry.event.windowID],
			view.titles[entry.event.windowID],
			entry.event.kind,
			entry.event.alerts,
			entry.event.kind == pushKindAlert && view.blocked[entry.event.windowID] != "",
			entry.event.at,
			entry.aliases...,
		)
		if err != nil {
			continue
		}
		job.admittedAt = now
		notifier.post(job, nil)
	}
}
