package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"maps"
	"math"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	acpBridgeProtocolVersion    = 1
	acpMaxFrameBytes            = 20 * 1024 * 1024
	acpReplayEventOverheadBytes = 128
	acpReplayMaxBytes           = 40 * 1024 * 1024
	acpAckedReplayKeepBytes     = 4 * 1024 * 1024
	acpAdaptiveReplayMaxBytes   = 1 * 1024 * 1024
	// Tiny streaming deltas used to hit a 1,024-event cap long before the
	// memory budget, making ordinary sessions unreplayable after an app restart.
	// Charge every event for its payload plus estimated object overhead so the
	// byte budget remains the effective, bounded retention limit.
	acpReplayMaxEvents        = acpReplayMaxBytes / acpReplayEventOverheadBytes
	acpPendingReplayMaxEvents = 256
	acpPendingReplayMaxBytes  = acpReplayMaxBytes
	acpIdleTimeout            = 24 * time.Hour
	acpProviderDrainTimeout   = 2 * time.Second
	acpStopRetryInterval      = 50 * time.Millisecond
	acpWaitMaxFailures        = 5
	// The live queue only has to absorb output published while the writer
	// drains the retained replay, which it reads from the bridge's own event
	// slice rather than a copy.
	acpClientLiveQueueCapacity = 1024 + 4
	// Detach a client that has exhausted its byte budget, however few
	// frames it has queued. See queueCost for a single large history update.
	// It resumes from its last ACK, so stay well below what replay retains.
	acpClientLiveQueueMaxBytes = 16 * 1024 * 1024
	// While a history load runs, the provider's output is read only as fast as
	// the clients take it: past this many queued frames, or before a frame that
	// would bring the queue past this many bytes, the reader waits. The rest of
	// the queue is for frames that do not come from the provider.
	acpLoadQueueHighWater      = acpClientLiveQueueCapacity / 2
	acpLoadQueueHighWaterBytes = acpClientLiveQueueMaxBytes / 2
	// A client that takes nothing of its full queue for this long, for
	// instance because it still reads a long replay, is detached rather than
	// waited for. Well below the time other devices give a request.
	acpLoadClientStall = 10 * time.Second
	// Provider requests the bridge answered as cancelled, remembered so a
	// late client response is not forwarded as a second answer.
	acpCancelledRequestMemory = 1024
	// Bounds on the frames queued for the provider's stdin. A client write
	// waits for its own frame, so the queue fills only with the -32800
	// answers to provider cancellations, which a provider that never reads
	// its input could otherwise pile up without end.
	acpProviderInputMaxFrames = 1024
	acpProviderInputMaxBytes  = acpMaxFrameBytes + 1024*1024
	acpCancelRequestMethod    = "$/cancel_request"
	acpRequestCancelledCode   = -32800

	acpMcpConnectMethod         = "mcp/connect"
	acpMcpMessageMethod         = "mcp/message"
	acpMcpDisconnectMethod      = "mcp/disconnect"
	acpMcpServerUnavailableCode = -33001
	acpMcpDetachedErrorMessage  = "MCP-over-ACP server unavailable while detached"
)

// Starting the provider and publishing its listener can take longer on a
// cold host than a single socket operation. Leave time for window creation
// within the client's start request.
const acpBridgeStartTimeout = 5 * time.Second

var acpBridgeIDPattern = regexp.MustCompile(`^[a-f0-9]{32}$`)

// acpStopRetryWindow is how long stopping a bridge keeps retrying, counted
// from the first attempt, while its socket refuses connections or fails
// transiently and nothing yet proves the bridge exited. On macOS a live
// listener whose accept queue is full refuses connections exactly like a
// socket whose bridge died, until the bridge runs again and drains the queue.
// Tests change it.
var acpStopRetryWindow = time.Second

// acpRequestTimeout bounds a single request/response round-trip to an ACP
// bridge socket. Tests override it to verify timeout handling without waiting
// half a second per case.
var acpRequestTimeout = 500 * time.Millisecond

var (
	errAcpProviderInputClosed = errors.New("closed")
	errAcpProviderInputFull   = errors.New("ACP provider input queue is full")
	errAcpHostApproveAborted  = errors.New("host auto-approval aborted after permission downgrade")
)

// acpProviderInput is one frame queued for the provider's stdin; done, when
// set, receives the result of writing it. Permission approvals carry permKey
// and permMeta so writeProviderInput can recheck live readOnly/YOLO policy
// immediately before writing to stdin if a downgrade happened while queued.
type acpProviderInput struct {
	data          json.RawMessage
	done          chan<- error
	permKey       string
	permMeta      *acpPendingPermissionMeta
	isHostApprove bool
}

// acpWireMessage is the versioned NDJSON protocol spoken over an SSH exec
// channel. Data is intentionally opaque: MonkeyMux relays it but never logs or
// writes ACP content to disk.
type acpWireMessage struct {
	Version           int             `json:"version,omitempty"`
	Type              string          `json:"type"`
	BridgeID          string          `json:"bridgeId,omitempty"`
	WindowID          string          `json:"windowId,omitempty"`
	ClientID          string          `json:"clientId,omitempty"`
	Sequence          uint64          `json:"sequence,omitempty"`
	Ack               uint64          `json:"ack,omitempty"`
	LastAck           uint64          `json:"lastAck,omitempty"`
	RetainedFrom      uint64          `json:"retainedFrom,omitempty"`
	Data              json.RawMessage `json:"data,omitempty"`
	State             string          `json:"state,omitempty"`
	CanSend           bool            `json:"canSend,omitempty"`
	Error             string          `json:"error,omitempty"`
	Command           string          `json:"command,omitempty"`
	UntilEnded        bool            `json:"untilEnded,omitempty"` // a status request to answer when the chat ends
	Bridge            *acpBridgeInfo  `json:"bridge,omitempty"`
	Bridges           []acpBridgeInfo `json:"bridges,omitempty"`
	childAnnouncement bool            // marks a replay copy after its latest workspace snapshot is sent
	loadUpdate        bool            // history update in a live send queue only
	HistoricalChild   bool            `json:"historicalChild,omitempty"`
	ProviderState     string          `json:"providerState,omitempty"`
	ReplayMode        string          `json:"replayMode,omitempty"`
	ExitCode          *int            `json:"exitCode,omitempty"`
	// Writer lease fields; see acp_writer_lease.go.
	Capabilities []string       `json:"capabilities,omitempty"`
	DeviceLabel  string         `json:"deviceLabel,omitempty"`
	ClientToken  string         `json:"clientToken,omitempty"`
	Takeover     bool           `json:"takeover,omitempty"`
	Writer       *acpWriterInfo `json:"writer,omitempty"`
	// PreviousClientID names, in an attach hello, the client's last
	// connection whose hello it read, so the bridge can report that
	// connection's PreviousAcceptedInputs.
	PreviousClientID string `json:"previousClientId,omitempty"`
	// Input frames the bridge took from a displaced writer, in a lease frame.
	AcceptedInputs *uint64 `json:"acceptedInputs,omitempty"`
	// Input frames the bridge took on the connection the hello's
	// PreviousClientID names, in a hello.
	PreviousAcceptedInputs *uint64 `json:"previousAcceptedInputs,omitempty"`
	// OrchestratorMcp optionally carries the host's per-host workspace
	// orchestrator setting in an attach hello so reconnecting clients sync the
	// host-wide policy even when no terminal session is opened.
	OrchestratorMcp *bool                `json:"orchestratorMcp,omitempty"`
	McpUnverified   bool                 `json:"orchestratorMcpUnverified,omitempty"`
	FailedRevoke    *orchestratorMcpDeny `json:"orchestratorFailedRevoke,omitempty"`
	// Passive marks an output frame sent for its sequence alone, to a client
	// sharing the chat that has nothing to do with the event; see
	// acp_shared_attach.go.
	Passive bool `json:"passive,omitempty"`
	// Sessions lists the sessions a sharing client has open, in its hello
	// and in each "sessions" frame it sends when that changes.
	Sessions []string `json:"sessions,omitempty"`
	// SessionID optionally identifies a single ACP session for commands such
	// as stop-if-idle.
	SessionID string `json:"sessionId,omitempty"`
	// OpenSessions names, in a bridge's hello, the sessions the agent has
	// open. See acp_open_sessions.go.
	OpenSessions []string `json:"openSessions,omitempty"`
	// WholeSessions names, in a replay_end frame, the sessions whose entire
	// conversation came before it. See acp_transcript_whole.go.
	WholeSessions []string `json:"wholeSessions,omitempty"`
	// EarlierSessions names, in a replay_end frame, the sessions of which only
	// the end came before it. The view asks for the rest in "history" frames;
	// see acp_transcript_pages.go.
	EarlierSessions []string `json:"earlierSessions,omitempty"`
	// Existing marks a "started" frame that names a bridge which was already
	// running the session the start asked for; see acp_session_claim.go.
	Existing bool `json:"existing,omitempty"`
	// Unattached asks, in a stop command, that the bridge stop only if no
	// client is attached to it. It answers "in_use" when one is.
	Unattached bool `json:"unattached,omitempty"`
	// entrySequence is the sequence of the transcript entry in a pending frame.
	entrySequence uint64
	// Browser-open interception fields; see acp_browser.go.
	URL   string `json:"url,omitempty"`
	Token string `json:"token,omitempty"`
}

// acpBridgeInfo contains only bounded bridge/session metadata. It excludes the
// launch command, stderr, prompts, responses, and all other ACP payloads.
type acpBridgeInfo struct {
	TaskTracked bool   `json:"taskTracked,omitempty"`
	TaskInput   uint64 `json:"taskInput,omitempty"`

	// DrainingExit keeps a new watcher or an expiring hold from retiring the
	// window early without hiding the provider's actual state from clients.
	DrainingExit bool   `json:"drainingExit,omitempty"`
	ID           string `json:"id"`
	ProviderID   string `json:"providerId,omitempty"`
	SessionID    string `json:"sessionId,omitempty"`
	// OpenSessionIDs lists the sessions the agent has open beside SessionID:
	// the one the bridge was started to load, until it is, and those its
	// clients show. HandoffChild marks the bridge of an agent another agent
	// handed a task to. See acp_session_claim.go.
	RecoveryPending  bool     `json:"recoveryPending,omitempty"`
	RecoveryMode     string   `json:"recoveryMode,omitempty"`
	OpenSessionIDs   []string `json:"openSessionIds,omitempty"`
	HandoffChild     bool     `json:"handoffChild,omitempty"`
	SessionTitle     string   `json:"sessionTitle,omitempty"`
	Cwd              string   `json:"cwd,omitempty"`
	Provider         string   `json:"provider,omitempty"`
	PermissionPolicy string   `json:"permissionPolicy,omitempty"`
	CommandHash      string   `json:"commandHash,omitempty"`
	State            string   `json:"state"`
	ClientCount      int      `json:"clientCount"`
	PendingRequest   int      `json:"pendingRequestCount"`
	InFlightTurn     int      `json:"inFlightTurnCount"`
	ActiveChildren   int      `json:"activeSubagentCount,omitempty"` // child sessions still working
	LastActivity     int64    `json:"lastActivityUnix"`
	StartedAt        int64    `json:"startedAtUnix"`
	NextSequence     uint64   `json:"nextSequence"`
	// InFlightSessionRefs names, by acpPushSessionIDRef, the sessions that
	// InFlightTurn counts a request or a turn for, so a client showing one
	// chat is not kept busy by another on the same bridge. It is null when
	// there are too many to list, and from a bridge that predates it.
	InFlightSessionRefs []string `json:"inFlightSessionRefs"`
	// WorkingSessionRefs names in the same way the sessions whose prompt the
	// agent or its subagents work on. It leaves out a prompt that has ended but
	// is not answered yet, which an ACP v2 agent may do late.
	WorkingSessionRefs []string `json:"workingSessionRefs"`
	// Writer is the client holding the input lease, when one is attached.
	Writer *acpWriterInfo `json:"writer,omitempty"`
	// Push notification signals; see acp_bridge_push.go.
	PermissionRequests uint64 `json:"permissionRequestCount,omitempty"`
	InputRequests      uint64 `json:"inputRequestCount,omitempty"`
	CompletedTurns     uint64 `json:"completedTurnCount,omitempty"`
	PendingPermission  int    `json:"pendingPermissionCount,omitempty"`
	PendingInput       int    `json:"pendingInputCount,omitempty"`
	// OldestPendingPermission and OldestPendingInput are the generations (the
	// kind's counter just after the request) of the oldest pending request of
	// each kind, so a server can tell how long one request has waited while
	// newer ones come and go. Bridges before 0.1.245 leave them out.
	OldestPendingPermission uint64 `json:"oldestPendingPermission,omitempty"`
	OldestPendingInput      uint64 `json:"oldestPendingInput,omitempty"`
	// OldestPendingIDs has the JSON-RPC ids of those two requests, by push
	// kind. An id that an earlier request had too is left out, and bridges
	// before 0.1.337 leave out all.
	OldestPendingIDs      map[string]string `json:"oldestPendingIds,omitempty"`
	CompletedSessionRef   string            `json:"completedSessionRef,omitempty"`
	CompletedSessionSince uint64            `json:"completedSessionSince,omitempty"`
	PermissionSessionRef  string            `json:"permissionSessionRef,omitempty"`
	InputSessionRef       string            `json:"inputSessionRef,omitempty"`
	// LegacyPendingAttention is the combined count an earlier build of this
	// branch reported; read only so a bridge preserved across an upgrade keeps
	// raising its pending requests.
	LegacyPendingAttention int `json:"pendingAttentionCount,omitempty"`
	// PushDelivered records, per "deviceId:kind", the newest pending-request
	// generation a server has pushed. It lives in the bridge so a server that
	// restarts or is replaced does not push the same request again.
	PushDelivered map[string]uint64 `json:"pushDelivered,omitempty"`
}

// acpLaunchConfig is sent once through the detached daemon's private stdin
// pipe. Keeping it out of command-line arguments avoids exposing the approved
// provider command or working directory in process listings.
type acpLaunchConfig struct {
	ProviderID  string `json:"providerId,omitempty"`
	Provider    string `json:"provider"`
	Command     string `json:"command"`
	Cwd         string `json:"cwd"`
	MuxSession  string `json:"muxSession,omitempty"`
	MuxSocket   string `json:"muxSocket,omitempty"`
	MuxWindowID string `json:"muxWindowId,omitempty"`
	// ResumeSessionID is the session the bridge is started to load.
	ResumeSessionID string `json:"resumeSessionId,omitempty"`
}

type acpReplayEvent struct {
	message       acpWireMessage
	bytes         int
	pendingID     string
	clientRequest bool
	route         acpEventRoute
}

type acpBridgeClient struct {
	id       string
	conn     net.Conn
	send     chan acpWireMessage
	done     chan struct{}
	doneOnce sync.Once
	// room is signalled when a frame leaves send; see waitForLoadClients.
	// lastTaken is when that last happened, or when the client last took a
	// part of such a frame, in Unix nanoseconds.
	room      chan struct{}
	lastTaken atomic.Int64
	// sendsQueue is the writer's own: it is through with the replay and sends
	// what is in send.
	sendsQueue bool
	// queuedBytes is the sum of queueCost for frames in send and those
	// being put there. See tryEnqueueAcpClient.
	queuedBytes atomic.Int64
	// primed is written before anything else: the hello, then the markers
	// and pending requests the attach composed. replay is the retained
	// events snapshotted at attach, of which those after replayAfter are
	// written next, followed by primedAfterReplay, before the live send
	// queue is read.
	primed            []acpWireMessage
	primedAfterReplay []acpWireMessage
	replay            []acpReplayEvent
	replayAfter       uint64
	// Writer lease details from the hello, guarded by the bridge's mu.
	label      string
	token      string
	leaseAware bool
	// shared is set for a client that attaches beside others; replayPassive
	// lists the retained events it is sent without their content. See
	// acp_shared_attach.go.
	shared        bool
	replayPassive map[uint64]struct{}
	// sessions lists the sessions a sharing client says it has open, guarded
	// by the bridge's mu.
	sessions []string
	// sharedQueue is set for a sharing client that queues prompts in the
	// bridge, and queueSent maps the queued prompts whose content it has
	// been sent, by session, to their revisions; see acp_shared_queue.go.
	sharedQueue    bool
	queueSent      map[string]map[string]uint64
	backgroundWork bool
	openURLAware   bool
	sessionSetup   bool
	// latePictures is set for a client that asks for pictures itself, and
	// picture is the one it is getting; see acp_late_pictures.go.
	latePictures   bool
	picture        acpKeptPicture
	lastSeen       time.Time
	acceptedInputs uint64
	ackedSequence  uint64
	// inputRefused is set once the provider failed to take an input frame
	// from this connection. Later frames are refused, so acceptedInputs
	// stays the exact prefix of frames the provider took.
	inputRefused bool
	// displaced closes when the client loses the lease; leaseNotice is set
	// before it closes and is what the writer goroutine sends next.
	displaced   chan struct{}
	leaseNotice *acpWireMessage
}

func (c *acpBridgeClient) cancel() {
	c.doneOnce.Do(func() {
		close(c.done)
		_ = c.conn.Close()
	})
}

// A history update can fill its half of the queue in one frame (up to
// acpMaxFrameBytes). Leave the other half for requests and the load reply.
// waitForLoadClients waits for this update to drain before sending another.
func (m *acpWireMessage) queueCost() int64 {
	size := int64(len(m.Data))
	if m.loadUpdate {
		return min(size, acpLoadQueueHighWaterBytes)
	}
	return size
}

// noteTaken records that the writer took message from send.
func (c *acpBridgeClient) noteTaken(message acpWireMessage) {
	c.queuedBytes.Add(-message.queueCost())
	c.noteRoom()
}

func (c *acpBridgeClient) noteRoom() {
	c.lastTaken.Store(time.Now().UnixNano())
	select {
	case c.room <- struct{}{}:
	default:
	}
}

type acpBridge struct {
	id          string
	providerID  string
	provider    string
	commandHash string
	cwd         string
	sessionID   string

	cmd          *exec.Cmd
	stdin        io.WriteCloser
	claudeLaunch claudeAcpLaunch

	mu sync.Mutex
	// providerInput holds the frames queued for stdin, which one writer
	// goroutine writes in order while providerInputWriting is set.
	providerInput        []acpProviderInput
	providerInputBytes   int
	providerInputWriting bool
	state                string
	startedAt            time.Time
	lastActivity         time.Time
	nextSequence         uint64
	childAssociations    []acpChildAssociation
	childIndex           map[string]int
	// rewoundChildren holds the children a rewind removed, whose late updates
	// must not bring them back. rewoundHeard counts what they still send.
	rewoundChildren map[string]acpRewoundChild
	rewoundHeard    uint64
	// rewindRequests holds each session/rewind the agent has not answered.
	rewindRequests      map[string]acpRewindRequest
	rootChildCounts     map[string]int // only roots established by client session setup
	provisionalChildren int
	replay              []acpReplayEvent
	replayBytes         int
	pendingReplayEvents int
	pendingReplayBytes  int
	// cardRuns follows the tool cards sent whole again and again, until
	// keepCardCopies says to keep them; see acp_replay_cards.go.
	cardRuns       map[acpCardCall]acpCardRun
	keepCardCopies bool
	// pendingReplayMaxBytes overrides acpPendingReplayMaxBytes when positive (used by tests).
	pendingReplayMaxBytes int
	// ackedReplayKeepBytes overrides acpAckedReplayKeepBytes when positive (used by tests).
	ackedReplayKeepBytes int
	clients              map[string]*acpBridgeClient
	// expectedClientUntil is when the bridge stops waiting for a client a
	// start was answered with; see expectClient.
	expectedClientUntil time.Time
	writerClientID      string
	writerLastInput     time.Time
	acceptedByClient    map[string]acpAcceptedInputs
	acceptedOrder       []string
	lastWriterLabel     string
	lastWriterToken     string
	leaseEverHeld       bool
	// Shared attach state; see acp_shared_attach.go. directed maps the keys
	// of provider requests one device serves to that device, resourceOwners
	// the terminals and MCP connections to the device that created them,
	// detached the devices whose connection just dropped to when it did, and
	// loadClients the history loads in flight to the one device sent what
	// each replays.
	directed       map[string]*acpDirectedRequest
	resourceOwners map[string]string
	resourceOrder  []string
	detached       map[string]time.Time
	loadClients    map[string]string
	// announcedSteers maps the steers the other devices were shown, and the
	// provider has yet to answer, to the device that sent each.
	announcedSteers map[string]acpAnnouncedSteer
	// notices are the bridge's own messages to its clients, and
	// providerReplies the answers it owes the provider. Both are sent by
	// flushSettled once b.mu is released.
	notices         []acpQueuedNotice
	providerReplies []json.RawMessage
	// exclusiveInputSeq is the sequence at the last input from a client
	// that does not share, once exclusiveInput is set.
	exclusiveInput     bool
	exclusiveInputSeq  uint64
	now                func() time.Time
	leaseLinger        time.Duration
	clientWriteTimeout time.Duration
	pendingRequests    map[string]struct{}
	// pendingPermissions retains metadata for unanswered session/request_permission
	// requests so policy downgrades and claimClientResponseFrom can deny newly
	// prohibited approvals atomically under b.mu.
	pendingPermissions map[string]acpPendingPermissionMeta
	// pendingMcpRequests maps canonical keys of unanswered provider mcp/*
	// requests to their original JSON-RPC id so the bridge can fail them fast
	// with -33001 if the last serving client disappears.
	pendingMcpRequests map[string]json.RawMessage
	// claimedRequests holds provider requests whose answer is being written
	// to the provider, and whether the provider cancelled one meanwhile.
	claimedRequests        map[string]bool
	cancelledRequests      map[string]struct{}
	cancelledOrder         []string
	inFlightTurns          map[string]struct{}
	inFlightSessions       map[string]string // request ID to the session it names
	inFlightPromptSessions map[string]string // session/prompt request ID to session ID
	inFlightSteers         map[string]string // _session/steering request ID to session ID
	inFlightAuthRequests   map[string]struct{}
	privateResponseClients map[string]string
	subagents              map[string]acpSubagentActivity
	background             acpBackgroundTracker
	loadingSessions        map[string]string // request ID to session/load root
	loadClientStall        time.Duration     // acpLoadClientStall unless set
	transcript             acpTranscriptState
	spillClosed            bool
	sessionSetupRequests   map[string]string
	openSessions           map[string]struct{}
	endingSessions         map[string]string // request ID to the session it ends
	endedSetups            map[string]string // setup request ID to its session, ended since
	setTitleRequests       map[string]acpSetTitleRequest
	// configOptionRequests holds the unanswered configuration changes of
	// sharing clients; see settleConfigOptionRequestLocked.
	configOptionRequests map[string]acpConfigOptionRequest
	// queues holds the prompts waiting for each session, queuesChanged the
	// sessions whose queue the clients are yet to be told of, and queueSpent
	// the prompts that left a queue for good; see acp_shared_queue.go.
	queues               map[string]*acpSessionQueue
	queueRev             uint64
	queuesChanged        map[string]struct{}
	queueSpent           map[string]struct{}
	queueSpentOrder      []string
	stagedLoadTitles     map[string]map[string]acpStagedTitle
	sessionTitles        map[string]string
	sessionTitleSeq      map[string]uint64
	sessionTitleOrder    []string
	initializeRequestIDs map[string]struct{}
	initializeResult     json.RawMessage
	// replayReaders counts attach writers still draining a replay snapshot;
	// while any is active, trimming must not rewrite the shared event array.
	replayReaders        int
	providerDone         chan struct{}
	providerDoneOnce     sync.Once
	providerReapMu       sync.Mutex
	providerReapAllowed  bool
	providerReapReady    chan struct{}
	providerOutput       io.ReadCloser
	providerOutputDone   chan struct{}
	beforeClientVisible  func()
	beforePublishVisible func(acpWireMessage)
	push                 acpBridgePushSignals
	socketPath           string
	browserToken         string
	browserShimDir       string
	mcpUi                *mcpUiBridgeState
	handoff              *handoffBridgeState
	// Requests the bridge sent to the provider itself; see acp_bridge_host.go.
	hostNextID                    uint64
	hostWaiters                   map[string]chan acpEnvelope
	hostTurns                     map[string]*acpHostTurn
	hostPromptLocks               map[string]chan struct{}
	hostAutoApprove               bool
	hostAutoApproveBySession      map[string]bool
	hostPermissionPolicy          string
	hostPermissionPolicyBySession map[string]string
	hostSessionScopedPolicy       bool
	// hostReadOnlyAutoApproveReads allows a readOnly bridge whose parent is in
	// YOLO mode to auto-approve verified read/search/think permission requests
	// while still denying all non-read requests.
	hostReadOnlyAutoApproveReads          bool
	hostReadOnlyAutoApproveReadsBySession map[string]bool
	// hostToolCalls tracks bounded per-(session, toolCallId) tool kinds and
	// mutation indicators for fail-closed readOnly permission evaluation.
	// hostEvictedToolCalls retains evicted keys that carried non-read/mutation
	// evidence; if that bounded set overflows, hostEvictedOverflowSessions (and
	// hostEvictedToolCallsOverflow if session count exceeds its cap) fail closed.
	hostToolCalls                map[string]acpHostTrackedToolCall
	hostToolCallOrder            []string
	hostEvictedToolCalls         map[string]struct{}
	hostEvictedToolCallOrder     []string
	hostEvictedOverflowSessions  map[string]bool
	hostEvictedToolCallsOverflow bool
	// hostRelay, on a bridge another bridge drives, is given each frame its
	// provider wrote once this bridge has handled it.
	hostRelay func(acpHostRelayFrame)
	// hostRoutes maps the id of a request this bridge published on behalf
	// of another bridge's provider to what delivers the answer.
	hostRoutes map[string]func(response json.RawMessage)
	// hostChildren holds the sessions this bridge shows for agents of other
	// bridges. Its own provider knows none of them, so a history load does
	// not bring them back; hostChildReplays maps each to the load that
	// already carried it.
	hostChildren     map[string]bool
	hostChildReplays map[string]string
	// handoffLauncher starts the agents this bridge's agent hands tasks
	// to; handoffParent is the bridge whose agent started this one.
	handoffLauncher handoffLauncher
	handoffParent   string
	// resumeSessionID is the session this bridge was started to load, until
	// a session is set up on it; see acp_session_claim.go.
	resumeSessionID       string
	recoveredChat         bool
	recoveryMode          string
	recoveryModeSessionID string        // opted-in restore interrupted between load and mode change
	recoverySetup         chan struct{} // guarded by mu, closed when the first load starts
	recoveryOwner         string        // connection admitted to configure this adapter
	// handoffBusy holds the sessions with a handed-off task still running
	// or a result still owed, which count as working like a subagent does.
	handoffBusy map[string]bool
	// muxSession, muxSocket, and muxWindowID link this bridge to the
	// MonkeyMux workspace that owns it so session setups can inject the
	// MonkeyMux orchestrator MCP server. orchestratorMcp overrides the process
	// environment when set by the hosting server. Guarded by mu.
	muxSession                  string
	muxSocket                   string
	muxWindowID                 string
	orchestratorMcp             *bool
	orchestratorMcpForceDeny    *orchestratorMcpDeny
	orchestratorPolicyRequired  bool
	orchestratorUnverified      bool
	disableChildOrchestratorMcp bool
	sessionOptions              map[string]handoffSessionOptions
	sessionSetups               map[string]*acpStoredSessionSetup
	sessionSetupOrder           []string
	sessionOptionRequests       map[string]acpSessionOptionRequest
	optionsSeq                  uint64
	boolOptionReports           map[acpSessionOptionID]acpBoolOptionReport
	optionsUpdateCh             chan struct{}
	orchestratorWatches         *orchestratorWatchState
	taskTracked                 bool
	taskInput                   uint64
	customInstructions          *acpCustomInstructionsBridgeState
	onSessionChange             func(sessionID string)
	beginStopOnce               sync.Once
	stoppingOpenSessionIDs      []string
	stopOnce                    sync.Once
	done                        chan struct{}
	servedDone                  chan struct{}
	ended                       chan struct{} // guarded by mu; see endLocked
	exitDrain                   *acpExitDrain // guarded by mu
	servedDoneOnce              sync.Once
}

func (b *acpBridge) markServeDone() {
	if b.servedDone == nil {
		return
	}
	b.servedDoneOnce.Do(func() { close(b.servedDone) })
}

func (b *acpBridge) setOnSessionChange(fn func(sessionID string)) string {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.onSessionChange = fn
	return b.sessionID
}

func (b *acpBridge) maxPendingReplayBytes() int {
	if b.pendingReplayMaxBytes > 0 {
		return b.pendingReplayMaxBytes
	}
	return acpPendingReplayMaxBytes
}

func acpCommand(args []string) {
	if len(args) == 0 {
		acpUsageAndExit()
	}
	switch args[0] {
	case "start":
		acpStartCommand(args[1:])
	case "attach", "connect":
		acpAttachCommand(args[1:])
	case "list":
		acpListCommand()
	case "status":
		acpStatusCommand(args[1:])
	case "wait":
		acpWaitCommand(args[1:])
	case "stop":
		acpStopCommand(args[1:])
	case "gc":
		acpGCCommand()
	case "serve":
		acpServeCommand(args[1:])
	case "claude-probe":
		claudeAcpProbe()
	case "open-url":
		acpOpenURLCommand(args[1:])
	default:
		acpUsageAndExit()
	}
}

func acpUsageAndExit() {
	fmt.Fprintln(os.Stderr, "usage: monkeymux acp start --provider LABEL --command COMMAND --cwd DIR [--resume-session ID] | attach <bridge-id> | connect <bridge-id> | list | status <bridge-id> | wait <bridge-id> | stop [--wait | --unattached] <bridge-id> | gc")
	os.Exit(2)
}

func acpStartCommand(args []string) {
	fs := flag.NewFlagSet("acp start", flag.ExitOnError)
	providerID := fs.String("provider-id", "", "stable ACP provider id")
	provider := fs.String("provider", "", "approved provider label")
	command := fs.String("command", "", "approved ACP provider command")
	cwd := fs.String("cwd", "", "provider working directory")
	resumeSession := fs.String("resume-session", "", "session the provider is started to load")
	_ = fs.Parse(args)
	if fs.NArg() != 0 {
		acpUsageAndExit()
	}
	if err := validateAcpLaunch(*provider, *command, *cwd); err != nil {
		fatal(err)
	}
	if err := validateAcpProviderID(*providerID); err != nil {
		fatal(err)
	}
	existing, sessionStarted, err := claimAcpSessionStart(context.Background(), *providerID, *resumeSession, "")
	if err != nil {
		fatal(err)
	}
	if existing != nil {
		printAcpJSON(acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "started",
			BridgeID: existing.ID,
			Existing: true,
		})
		return
	}
	id, err := newAcpBridgeID()
	if err != nil {
		fatal(errors.New("unable to allocate ACP bridge"))
	}
	exe, releaseExecutable, err := daemonExecutable()
	if err != nil {
		fatal(errors.New("unable to start ACP bridge"))
	}
	defer releaseExecutable()
	launch := acpLaunchConfig{
		ProviderID:      *providerID,
		Provider:        *provider,
		Command:         *command,
		Cwd:             *cwd,
		MuxSession:      strings.TrimSpace(os.Getenv(orchestratorWorkspaceEnvVar)),
		MuxSocket:       strings.TrimSpace(os.Getenv(orchestratorSocketEnvVar)),
		MuxWindowID:     strings.TrimSpace(os.Getenv(orchestratorWindowIDEnvVar)),
		ResumeSessionID: *resumeSession,
	}
	buildCommand := func() (*exec.Cmd, io.WriteCloser, error) {
		// #nosec G204 -- exe is the selected MonkeyMux binary, never provider or user input.
		cmd := exec.Command(exe, "acp", "serve", "--id", id) // nosemgrep
		stdin, err := cmd.StdinPipe()
		if err != nil {
			return nil, nil, err
		}
		cmd.Stdout = nil
		cmd.Stderr = nil
		cmd.Env = slices.Clone(os.Environ())
		return cmd, stdin, nil
	}
	var started *exec.Cmd
	for _, attr := range detachedDaemonSysProcAttrs() {
		candidate, stdin, err := buildCommand()
		if err != nil {
			continue
		}
		candidate.SysProcAttr = attr
		if err := candidate.Start(); err == nil {
			if err := json.NewEncoder(stdin).Encode(launch); err == nil {
				_ = stdin.Close()
				started = candidate
				break
			}
			_ = stdin.Close()
			_ = candidate.Process.Kill()
			_ = candidate.Process.Release()
		} else {
			_ = stdin.Close()
		}
	}
	if started == nil {
		fatal(errors.New("unable to start ACP bridge"))
	}
	_ = started.Process.Release()
	deadline := time.Now().Add(acpBridgeStartTimeout)
	for time.Now().Before(deadline) {
		if conn, err := dialAcpBridge(id); err == nil {
			_ = conn.Close()
			sessionStarted()
			printAcpJSON(acpWireMessage{
				Version:  acpBridgeProtocolVersion,
				Type:     "started",
				BridgeID: id,
			})
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	fatal(errors.New("ACP bridge did not start"))
}

func acpAttachCommand(args []string) {
	if len(args) != 1 || !validAcpBridgeID(args[0]) {
		acpUsageAndExit()
	}
	conn, err := dialAcpBridge(args[0])
	if err != nil {
		fatal(errors.New("ACP bridge is not running"))
	}
	defer conn.Close()
	errs := make(chan error, 2)
	go func() {
		_, err := io.Copy(conn, os.Stdin)
		errs <- err
	}()
	go func() {
		_, err := io.Copy(os.Stdout, conn)
		errs <- err
	}()
	if err := <-errs; err != nil && !errors.Is(err, io.EOF) {
		fatal(errors.New("ACP bridge connection failed"))
	}
}

func acpListCommand() {
	ids, err := listAcpBridgeIDs()
	if err != nil {
		fatal(errors.New("unable to list ACP bridges"))
	}
	bridges := make([]acpBridgeInfo, 0, len(ids))
	for _, id := range ids {
		info, err := acpBridgeStatus(id)
		if err == nil {
			bridges = append(bridges, info)
		}
	}
	printAcpJSON(acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "list",
		Bridges: bridges,
	})
}

func acpStatusCommand(args []string) {
	if len(args) != 1 || !validAcpBridgeID(args[0]) {
		acpUsageAndExit()
	}
	info, err := acpBridgeStatus(args[0])
	if err != nil {
		fatal(errors.New("ACP bridge is not running"))
	}
	printAcpJSON(acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "status",
		BridgeID: args[0],
		Bridge:   &info,
	})
}

func acpWaitCommand(args []string) {
	if len(args) != 1 || !validAcpBridgeID(args[0]) {
		acpUsageAndExit()
	}
	id := args[0]
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	if err := waitForAcpBridge(id, acpWaitStatus(), ticker.C, os.Stdout); err != nil {
		fatal(err)
	}
}

func waitForAcpBridge(id string, status func(string) (acpBridgeInfo, error), ticks <-chan time.Time, output io.Writer) error {
	introduced := false
	consecutiveFailures := 0
	for {
		info, err := status(id)
		if err == nil {
			consecutiveFailures = 0
			if !introduced {
				fmt.Fprintf(output, "Native agent window: %s\r\n", info.Provider)
				fmt.Fprint(output, "Open this MonkeyMux window in MonkeySSH for the native interface.\r\n")
				fmt.Fprint(output, "The agent keeps running when this terminal disconnects.\r\n")
				introduced = true
			}
			if acpStateEnded(info.State) && !info.DrainingExit {
				return nil
			}
		} else if isStaleUnixSocketError(err) {
			return nil
		} else if errors.Is(err, os.ErrNotExist) {
			if socket, resolveErr := acpSocketPath(id); resolveErr == nil {
				if _, statErr := os.Stat(socket); errors.Is(statErr, os.ErrNotExist) {
					return nil
				}
			}
		}
		if err != nil {
			var protocolErr *protocolFrameError
			if errors.As(err, &protocolErr) {
				return err
			}
			if !isTransientAcpStatusError(err) {
				consecutiveFailures++
				if consecutiveFailures >= acpWaitMaxFailures {
					return err
				}
			}
		}
		<-ticks
	}
}

func isTransientAcpStatusError(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, os.ErrDeadlineExceeded) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EAGAIN) ||
		errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EINTR) {
		return true
	}
	// Winsock uses different errno values from Go's portable syscall constants.
	if runtime.GOOS == "windows" && (errors.Is(err, syscall.Errno(10054)) || // WSAECONNRESET
		errors.Is(err, syscall.Errno(10035)) || // WSAEWOULDBLOCK
		errors.Is(err, syscall.Errno(10004))) { // WSAEINTR
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && (netErr.Timeout() || netErr.Temporary())
}

// protocolFrameError distinguishes malformed frames from transport failures.
type protocolFrameError struct {
	err error
}

func (e *protocolFrameError) Error() string { return e.err.Error() }
func (e *protocolFrameError) Unwrap() error { return e.err }

func requestAcpBridgeStop(id string) error {
	conn, err := dialAcpBridge(id)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(acpRequestTimeout)); err != nil {
		return err
	}
	return writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "command",
		Command: "stop",
	})
}

type acpBridgeCommandError struct {
	message string
}

func (e *acpBridgeCommandError) Error() string { return e.message }

func requestAcpBridgeStopIfIdle(id string, sessionID string) error {
	return requestIdleStop(id, sessionID, nil)
}

func requestIdleStop(id string, sessionID string, taskInput *uint64) error {
	conn, err := dialAcpBridge(id)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(acpRequestTimeout)); err != nil {
		return err
	}
	msg := acpWireMessage{
		Version:   acpBridgeProtocolVersion,
		Type:      "command",
		Command:   "stop-if-idle",
		SessionID: strings.TrimSpace(sessionID),
	}
	if taskInput != nil {
		// Older bridges must refuse rather than ignore the extra condition.
		msg.Command, msg.Sequence = "stop-settled", *taskInput
	}
	if err := writeAcpWireFrame(conn, msg); err != nil {
		return err
	}
	reply, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil {
		return err
	}
	switch reply.Type {
	case "stopping":
		return nil
	case "error":
		msg := strings.TrimSpace(reply.Error)
		if msg == "" {
			msg = "ACP bridge refused idle stop"
		}
		return &acpBridgeCommandError{message: msg}
	default:
		return fmt.Errorf("unexpected ACP bridge reply %q", reply.Type)
	}
}

func requestAcpBridgeStopIfIdleIfRunning(id string, sessionID string) (string, bool, error) {
	socket, err := acpSocketPath(id)
	if err != nil {
		return "", false, err
	}
	deadline := time.Now().Add(acpStopRetryWindow)
	for {
		err = requestAcpBridgeStopIfIdle(id, sessionID)
		if err == nil {
			return socket, true, nil
		}
		var cmdErr *acpBridgeCommandError
		if errors.As(err, &cmdErr) {
			if cmdErr.message == "unknown ACP bridge command" {
				// Never fall back to a racy status-then-stop sequence on an
				// older bridge that lacks atomic stop-if-idle support.
				return socket, false, errors.New("this native chat is running on an older MonkeyMux bridge; restart it with the updated helper before dropping to a terminal")
			}
			return socket, false, err
		}
		refused := isStaleUnixSocketError(err)
		if refused || acpBridgeSocketGone(socket, err) {
			switch probeAcpBridgeLifetime(socket) {
			case acpBridgeLifetimeFree:
				removeAcpBridgeResidue(socket)
				return socket, false, nil
			case acpBridgeLifetimeAbsent:
				if !refused {
					return socket, false, nil
				}
			case acpBridgeLifetimeHeld:
				err = errAcpBridgeUnreachable
			default:
				err = errAcpBridgeLivenessUnknown
			}
		} else if !isTransientAcpStatusError(err) {
			return socket, false, err
		}
		if !time.Now().Before(deadline) {
			break
		}
		time.Sleep(acpStopRetryInterval)
	}
	if isStaleUnixSocketError(err) {
		_ = os.Remove(socket)
		return socket, false, nil
	}
	return socket, false, err
}

func requestAcpBridgeStopIfIdleAndWait(id string, sessionID string) error {
	socket, running, err := requestAcpBridgeStopIfIdleIfRunning(id, sessionID)
	if err != nil || !running {
		return err
	}
	return waitForAcpBridgeStop(context.Background(), socket, id)
}

const acpAsyncStopCapability = "async_stop"

var errAcpBridgeStopNoAck = errors.New("ACP bridge closed stop connection without acknowledgement")
var errAcpBridgeStopLegacyAck = errors.New("ACP bridge does not advertise async_stop capability")

// acpStopProtocolError wraps a non-transient error reading the bridge's reply
// to a stop command so requestAcpBridgeStopIfRunningWith returns the underlying
// error immediately instead of retrying it as a transient connect failure.
type acpStopProtocolError struct {
	err error
}

func (e *acpStopProtocolError) Error() string { return e.err.Error() }
func (e *acpStopProtocolError) Unwrap() error { return e.err }

func requestAcpBridgeStopWithAck(id string) error {
	conn, err := dialAcpBridge(id)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(acpRequestTimeout)); err != nil {
		return err
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "command",
		Command: "stop",
	}); err != nil {
		return err
	}
	answer, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil {
		if isAcpHangup(err) {
			return errAcpBridgeStopNoAck
		}
		return &acpStopProtocolError{err: err}
	}
	if answer.Version != acpBridgeProtocolVersion {
		return &acpStopProtocolError{err: errors.New("unsupported ACP bridge protocol")}
	}
	if answer.Type != "stopping" {
		if answer.Error != "" {
			return &acpStopProtocolError{err: errors.New(answer.Error)}
		}
		return &acpStopProtocolError{err: errors.New("unexpected ACP bridge stop response")}
	}
	if answer.BridgeID != "" && answer.BridgeID != id {
		return &acpStopProtocolError{err: errors.New("unexpected ACP bridge identity")}
	}
	if !slices.Contains(answer.Capabilities, acpAsyncStopCapability) {
		return errAcpBridgeStopLegacyAck
	}
	return nil
}

// acpExpectClientCommand tells a bridge that a start was answered with it, so
// a client is about to attach.
const acpExpectClientCommand = "expect_client"

// acpExpectedClientGrace is how long a bridge a start was answered with
// counts as in use before the client has attached: the answer travels to the
// app, which then opens the attach.
var acpExpectedClientGrace = 30 * time.Second

// requestAcpBridgeExpectClient tells the bridge a start is about to be
// answered with it, and reports whether the bridge is still there to join.
func requestAcpBridgeExpectClient(id string) bool {
	conn, err := dialAcpBridge(id)
	if err != nil {
		return false
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(acpRequestTimeout)); err != nil {
		return false
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "command",
		Command: acpExpectClientCommand,
	}); err != nil {
		return false
	}
	answer, err := readAcpWireFrame(bufio.NewReader(conn))
	return err == nil && acpBridgeExpectsClient(answer)
}

// acpBridgeExpectsClient reads a bridge's answer to acpExpectClientCommand.
// Only a bridge that says it is stopping cannot be joined. One from before
// the command existed answers with an error, and still runs the session.
func acpBridgeExpectsClient(answer acpWireMessage) bool {
	return answer.Type != "stopping"
}

// requestAcpBridgeStopUnattached asks the bridge to stop unless a client is
// attached to it, and returns errAcpBridgeInUse when one is.
func requestAcpBridgeStopUnattached(id string) error {
	conn, err := dialAcpBridge(id)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(acpRequestTimeout)); err != nil {
		return err
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:    acpBridgeProtocolVersion,
		Type:       "command",
		Command:    "stop",
		Unattached: true,
	}); err != nil {
		return err
	}
	answer, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil {
		return err
	}
	if answer.Type == "in_use" {
		return errAcpBridgeInUse
	}
	return nil
}

// stopAcpBridgeIfUnattached stops the bridge unless a client is attached to
// it, and reports whether it is stopping. The client that started a bridge
// and gave it up asks for this as it closes its own connection, so one that
// is still attached is waited for briefly. A bridge that is left running
// with no client stops by itself once idle.
func stopAcpBridgeIfUnattached(id string) (bool, error) {
	deadline := time.Now().Add(acpStopUnattachedWait)
	for {
		_, _, err := requestAcpBridgeStopIfRunningWith(id, requestAcpBridgeStopUnattached)
		if !errors.Is(err, errAcpBridgeInUse) {
			return err == nil, err
		}
		if !time.Now().Before(deadline) {
			return false, nil
		}
		time.Sleep(acpStopUnattachedRetry)
	}
}

// acpBridgeSocketGone reports whether err, from reaching the bridge listening
// at socket, shows that no bridge runs there: the socket refuses connections
// (a bridge exited without unlinking it) or does not exist. Callers resolve
// socket first, because a path-resolution failure can also wrap
// os.ErrNotExist while the provider is still running.
func acpBridgeSocketGone(socket string, err error) bool {
	if isStaleUnixSocketError(err) {
		return true
	}
	if !errors.Is(err, os.ErrNotExist) {
		return false
	}
	_, statErr := os.Stat(socket)
	return errors.Is(statErr, os.ErrNotExist)
}

var (
	errAcpBridgeUnreachable     = errors.New("ACP bridge is running but unreachable")
	errAcpBridgeLivenessUnknown = errors.New("ACP bridge liveness could not be checked")
	errAcpBridgeStopTimeout     = errors.New("ACP bridge did not stop")
	errAcpBridgeInUse           = errors.New("ACP bridge has a client attached")
)

var (
	acpStopWaitTimeout = 5 * time.Second
	// acpStopUnattachedWait is how long a stop that spares an attached
	// client waits for the asking client's own connection to close.
	acpStopUnattachedWait  = 3 * time.Second
	acpStopUnattachedRetry = 100 * time.Millisecond
)

// isAcpHangup reports whether err is a bridge closing the connection before it
// answered, as one that is stopping can.
func isAcpHangup(err error) bool {
	return errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || isAcpConnectionResetError(err)
}

func isAcpConnectionResetError(err error) bool {
	// macOS returns ENOTCONN on write to a Unix socket whose peer closed while
	// the connection was still in the listen backlog or tearing down.
	if errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, syscall.ENOTCONN) {
		return true
	}
	return runtime.GOOS == "windows" &&
		(errors.Is(err, syscall.Errno(10054)) || // WSAECONNRESET
			errors.Is(err, syscall.Errno(10053))) // WSAECONNABORTED
}

// requestAcpBridgeStopIfRunning asks bridge id to stop and reports whether a
// running bridge took the request, with the bridge's resolved socket path.
//
// A bridge that already exited, for example with an earlier server or a host
// restart, counts as stopped so its native window or app session can still
// close. When its socket refuses connections or is missing, the bridge's
// lifetime lock decides (see acpBridgeLifetime): a free lock means it exited
// and its files are removed; a held one means it is running, so stop keeps
// retrying for acpStopRetryWindow (it may be draining a full accept queue or
// finishing its own shutdown) and then fails. A bridge without a lifetime
// file, which predates them, counts as exited when its socket is missing or
// kept refusing for the whole window. Transient failures, a bridge that hangs
// up because it is just stopping, and a lifetime file that cannot be checked
// are retried in the same window; every other failure is returned.
//
// The socket is looked up in this process's runtime directory. A bridge
// listening in another one (XDG_RUNTIME_DIR changed after it started) looks
// missing here, but then no attach, list or status call can reach it either.
func requestAcpBridgeStopIfRunning(id string) (string, bool, error) {
	return requestAcpBridgeStopIfRunningWith(id, requestAcpBridgeStop)
}

// requestAcpBridgeStopIfRunningWith is requestAcpBridgeStopIfRunning for a
// stop asked with request.
func requestAcpBridgeStopIfRunningWith(id string, request func(string) error) (string, bool, error) {
	socket, err := acpSocketPath(id)
	if err != nil {
		return "", false, err
	}
	deadline := time.Now().Add(acpStopRetryWindow)
	for {
		err = request(id)
		if err == nil {
			return socket, true, nil
		}
		var stopProtoErr *acpStopProtocolError
		if errors.As(err, &stopProtoErr) {
			return socket, false, stopProtoErr.err
		}
		refused := isStaleUnixSocketError(err)
		if refused || acpBridgeSocketGone(socket, err) {
			switch probeAcpBridgeLifetime(socket) {
			case acpBridgeLifetimeFree:
				removeAcpBridgeResidue(socket)
				return socket, false, nil
			case acpBridgeLifetimeAbsent:
				if !refused {
					return socket, false, nil
				}
			case acpBridgeLifetimeHeld:
				err = errAcpBridgeUnreachable
			default:
				// Possibly passing, as when a removed name stays busy on
				// Windows until a probe closes it, so retry like a held lock.
				err = errAcpBridgeLivenessUnknown
			}
		} else if !isTransientAcpStatusError(err) && !isAcpHangup(err) {
			return socket, false, err
		}
		if !time.Now().Before(deadline) {
			break
		}
		time.Sleep(acpStopRetryInterval)
	}
	if isStaleUnixSocketError(err) {
		// Only a bridge without a lifetime file gets here: its socket refused
		// for the whole window and nothing shows that it still runs.
		_ = os.Remove(socket)
		return socket, false, nil
	}
	return socket, false, err
}

// requestAcpBridgeStopBegin asks bridge id to stop and confirms that the
// bridge either accepted shutdown ("stopping") or has already exited, without
// blocking on the provider process group's SIGTERM grace period. When a live
// bridge accepted shutdown, running is true and the caller can track its exit
// asynchronously while retiring the window immediately.
func requestAcpBridgeStopBegin(id string) (string, bool, error) {
	socket, running, err := requestAcpBridgeStopIfRunningWith(id, requestAcpBridgeStopWithAck)
	if errors.Is(err, errAcpBridgeStopNoAck) || errors.Is(err, errAcpBridgeStopLegacyAck) {
		// Either the peer closed the stop connection without a "stopping"
		// frame, or it is a pre-0.1.304 bridge without async_stop semantics
		// (for example preserved across an upgrade). Fall back to waiting for
		// full exit via status and lifetime lock before retiring the window.
		return socket, false, waitForAcpBridgeStop(context.Background(), socket, id)
	}
	return socket, running, err
}

func requestAcpBridgeStopAndWait(id string) error {
	socket, running, err := requestAcpBridgeStopIfRunning(id)
	if err != nil || !running {
		return err
	}
	return waitForAcpBridgeStop(context.Background(), socket, id)
}

func waitForAcpBridgeStop(ctx context.Context, socket string, id string) error {
	deadline := time.Now().Add(acpStopWaitTimeout)
	var refusedSince time.Time
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if _, err := acpBridgeStatusContext(ctx, id); err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			refused := isStaleUnixSocketError(err)
			if refused || acpBridgeSocketGone(socket, err) {
				switch probeAcpBridgeLifetime(socket) {
				case acpBridgeLifetimeFree:
					removeAcpBridgeResidue(socket)
					return nil
				case acpBridgeLifetimeAbsent:
					if !refused {
						return nil
					}
					// A bridge without a lifetime file can briefly refuse on
					// macOS while its accept queue is full. Wait out the
					// refusal window before treating the socket as abandoned.
					if refusedSince.IsZero() {
						refusedSince = time.Now()
					} else if time.Since(refusedSince) >= acpStopRetryWindow {
						_ = os.Remove(socket)
						return nil
					}
				case acpBridgeLifetimeHeld, acpBridgeLifetimeUnknown:
					// A held or unreadable lifetime lock means the bridge has
					// not confirmed exit yet; keep waiting until it releases.
					refusedSince = time.Time{}
				}
			} else if isAcpHangup(err) {
				// A stopping bridge can accept a connection and close or reset
				// it before answering. That is stop in progress, not a
				// failure: keep waiting for socket removal and lock release.
				refusedSince = time.Time{}
			} else {
				return err
			}
		} else {
			refusedSince = time.Time{}
		}
		if !time.Now().Before(deadline) {
			break
		}
		timer := time.NewTimer(10 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
	return errAcpBridgeStopTimeout
}

// acpStopCommand is how the app closes the native sessions it owns. A bridge
// that already exited reports stopping like a running one, or the app could
// never drop a session whose provider is gone. With --wait, the command waits
// until the bridge confirms exit (socket gone and lifetime lock released) and
// reports stopped.
func acpStopCommand(args []string) {
	wait := false
	unattached := false
	if len(args) > 0 && args[0] == "--wait" {
		wait = true
		args = args[1:]
	} else if len(args) > 0 && args[0] == "--unattached" {
		unattached = true
		args = args[1:]
	}
	if len(args) != 1 || !validAcpBridgeID(args[0]) {
		acpUsageAndExit()
	}
	if unattached {
		stopping, err := stopAcpBridgeIfUnattached(args[0])
		if err != nil {
			fatal(errors.New("unable to stop ACP bridge"))
		}
		answer := "stopping"
		if !stopping {
			answer = "in_use"
		}
		printAcpJSON(acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     answer,
			BridgeID: args[0],
		})
		return
	}
	if wait {
		if err := requestAcpBridgeStopAndWait(args[0]); err != nil {
			if errors.Is(err, errAcpBridgeStopTimeout) {
				fatal(errAcpBridgeStopTimeout)
			}
			fatal(errors.New("unable to stop ACP bridge"))
		}
		printAcpJSON(acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "stopped",
			BridgeID: args[0],
		})
		return
	}
	if _, _, err := requestAcpBridgeStopIfRunning(args[0]); err != nil {
		fatal(errors.New("unable to stop ACP bridge"))
	}
	printAcpJSON(acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "stopping",
		BridgeID: args[0],
	})
}

func acpGCCommand() {
	runDir, err := runtimeDirectory()
	if err != nil {
		fatal(errors.New("unable to clean ACP bridges"))
	}
	gcAcpArtifacts(runDir)
}

func acpServeCommand(args []string) {
	defer holdRunningBuild()()
	fs := flag.NewFlagSet("acp serve", flag.ExitOnError)
	id := fs.String("id", "", "bridge ID")
	_ = fs.Parse(args)
	if fs.NArg() != 0 || !validAcpBridgeID(*id) {
		acpUsageAndExit()
	}
	line, err := readBoundedAcpLine(bufio.NewReader(os.Stdin))
	if err != nil {
		fatal(errors.New("unable to read ACP bridge configuration"))
	}
	var launch acpLaunchConfig
	if err := json.Unmarshal(line, &launch); err != nil {
		fatal(errors.New("unable to read ACP bridge configuration"))
	}
	if err := validateAcpLaunch(launch.Provider, launch.Command, launch.Cwd); err != nil {
		fatal(err)
	}
	if err := validateAcpProviderID(launch.ProviderID); err != nil {
		fatal(err)
	}
	bridge, err := newAcpBridge(
		*id,
		launch.ProviderID,
		launch.Provider,
		launch.Command,
		launch.Cwd,
	)
	var preflightErr *acpProviderPreflightError
	if errors.As(err, &preflightErr) {
		fatal(preflightErr)
	}
	if err != nil {
		fatal(errors.New("unable to start ACP provider"))
	}
	if launch.MuxSession != "" || launch.MuxSocket != "" {
		bridge.setOrchestratorContext(launch.MuxSession, launch.MuxSocket, launch.MuxWindowID)
	}
	if validAcpSessionID(launch.ResumeSessionID) {
		bridge.resumeSessionID = launch.ResumeSessionID
	}
	if err := serveAcpBridge(bridge); err != nil {
		fatal(errors.New("ACP bridge stopped unexpectedly"))
	}
}

func validateAcpProviderID(providerID string) error {
	if len(providerID) > 128 || strings.ContainsRune(providerID, 0) {
		return errors.New("provider id is invalid")
	}
	return nil
}

func validateAcpLaunch(provider string, command string, cwd string) error {
	if strings.TrimSpace(provider) == "" || len(provider) > 128 {
		return errors.New("provider label is required")
	}
	if strings.TrimSpace(command) == "" || len(command) > 8192 || strings.ContainsRune(command, 0) {
		return errors.New("approved provider command is required")
	}
	if strings.TrimSpace(cwd) == "" || len(cwd) > 4096 || strings.ContainsRune(cwd, 0) {
		return errors.New("working directory is required")
	}
	expanded, err := expandHomePath(cwd)
	if err != nil || !directoryExists(expanded) {
		return errors.New("working directory is unavailable")
	}
	return nil
}

func newAcpBridgeID() (string, error) {
	var value [16]byte
	if _, err := rand.Read(value[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(value[:]), nil
}

func validAcpBridgeID(id string) bool {
	return acpBridgeIDPattern.MatchString(id)
}

// acpProviderPreflightError wraps a user-actionable provider preflight failure
// (for example a locked macOS login keychain) so ACP bridge startup surfaces
// the specific reason instead of a generic start failure.
type acpProviderPreflightError struct {
	err error
}

func (e *acpProviderPreflightError) Error() string {
	if e == nil || e.err == nil {
		return ""
	}
	return e.err.Error()
}

func (e *acpProviderPreflightError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.err
}

func validateAcpProviderEnvironment(ctx context.Context, providerID string) error {
	descriptor, ok := agentDescriptorForProvider(providerID)
	if !ok || descriptor.acpPreflight == nil {
		return nil
	}
	return descriptor.acpPreflight(ctx)
}

// preflightAcpReplacement runs the provider's checks before a window is given
// up for its new agent, while refusing still leaves the window as it is.
func preflightAcpReplacement(ctx context.Context, providerID string) error {
	ctx, cancel := context.WithTimeout(ctx, acpBridgeStartTimeout)
	defer cancel()
	err := validateAcpProviderEnvironment(ctx, providerID)
	var preflightErr *acpProviderPreflightError
	if err == nil || errors.As(err, &preflightErr) {
		return err
	}
	return errors.New("unable to start ACP provider")
}

// newAcpProviderCommand uses ordinary pipes to preserve NDJSON framing.
func newAcpProviderCommand(command string) *exec.Cmd {
	return newRunCommand(command)
}

func newAcpBridge(
	id string,
	providerID string,
	provider string,
	command string,
	cwd string,
) (*acpBridge, error) {
	return newAcpBridgeContext(context.Background(), id, providerID, provider, command, cwd)
}

func newAcpBridgeContext(ctx context.Context, id, providerID, provider, command, cwd string) (*acpBridge, error) {
	expandedCwd, err := expandHomePath(cwd)
	if err != nil {
		return nil, err
	}
	if err := validateAcpProviderEnvironment(ctx, providerID); err != nil {
		return nil, err
	}
	cmd := newAcpProviderCommand(command)
	cmd.Dir = expandedCwd
	cmdEnv := withForwardedAgentSocket(withoutEnvironmentKeys(os.Environ(), retiredSessionEnvVar))
	cmdEnv, customInstructionsViaEnv := withAcpBridgeCustomInstructionsEnv(providerID, expandedCwd, cmdEnv)
	var browserToken, browserShimDir string
	if socketPath, sockErr := acpSocketPath(id); sockErr == nil {
		if token, tokErr := newAcpBrowserToken(); tokErr == nil {
			if shimDir, browserBin, shimErr := prepareAcpBrowserShims(socketPath, token, cmdEnv); shimErr == nil {
				browserToken = token
				browserShimDir = shimDir
				cmdEnv = withAcpBrowserEnvironment(cmdEnv, shimDir, browserBin)
			}
		}
	}
	cleanupBrowserShimOnErr := func() {
		if browserShimDir != "" {
			_ = os.RemoveAll(browserShimDir)
		}
	}
	cmd.Env = cmdEnv
	stdin, err := cmd.StdinPipe()
	if err != nil {
		cleanupBrowserShimOnErr()
		return nil, err
	}
	stdout, stdoutWriter, err := os.Pipe()
	if err != nil {
		_ = stdin.Close()
		cleanupBrowserShimOnErr()
		return nil, err
	}
	stderrSink, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		_ = stdoutWriter.Close()
		cleanupBrowserShimOnErr()
		return nil, err
	}
	cmd.Stdout = stdoutWriter
	// Provider stderr can contain prompts, paths, or tool data and must never
	// enter diagnostics or the ACP protocol stream.
	cmd.Stderr = stderrSink
	claudeLaunch := prepareClaudeAcpLaunch(cmd, providerID)
	if err := cmd.Start(); err != nil {
		claudeLaunch.close()
		_ = stdin.Close()
		_ = stdout.Close()
		_ = stdoutWriter.Close()
		_ = stderrSink.Close()
		cleanupBrowserShimOnErr()
		return nil, err
	}
	// Cmd.Wait closes descriptors created by StdoutPipe, which can discard
	// unread tail frames. Keep ownership of the read end and close only the
	// parent's writer copy so the reader drains to a real child-process EOF.
	_ = stdoutWriter.Close()
	_ = stderrSink.Close()
	now := time.Now()
	hash := sha256.Sum256([]byte(command))
	bridge := &acpBridge{
		id:                     id,
		providerID:             providerID,
		provider:               provider,
		commandHash:            hex.EncodeToString(hash[:]),
		cwd:                    expandedCwd,
		cmd:                    cmd,
		claudeLaunch:           claudeLaunch,
		stdin:                  stdin,
		state:                  "running",
		startedAt:              now,
		lastActivity:           now,
		customInstructions:     &acpCustomInstructionsBridgeState{deliveredViaEnv: customInstructionsViaEnv},
		clients:                map[string]*acpBridgeClient{},
		pendingRequests:        map[string]struct{}{},
		inFlightTurns:          map[string]struct{}{},
		inFlightAuthRequests:   map[string]struct{}{},
		privateResponseClients: map[string]string{},
		sessionSetupRequests:   map[string]string{},
		browserToken:           browserToken,
		browserShimDir:         browserShimDir,
		providerDone:           make(chan struct{}),
		providerReapReady:      make(chan struct{}),
		providerOutput:         stdout,
		providerOutputDone:     make(chan struct{}),
		done:                   make(chan struct{}),
		servedDone:             make(chan struct{}),
	}
	go func() {
		defer stdout.Close()
		defer close(bridge.providerOutputDone)
		bridge.readProviderOutput(stdout)
	}()
	go bridge.waitForProvider()
	return bridge, nil
}

func serveAcpBridge(bridge *acpBridge) error {
	return serveAcpBridgeWithReady(bridge, nil)
}

func serveAcpBridgeWithReady(bridge *acpBridge, ready chan<- struct{}) error {
	// The provider is already running, so even socket setup failures must stop
	// it. The lifetime lock goes only after the provider has stopped and the
	// socket is gone, so a free lock never belongs to a running provider.
	releaseLifetime := func() {}
	releaseHosted := holdHostedAcpBridge(bridge.id)
	defer func() {
		bridge.stop()
		releaseHosted()
		releaseLifetime()
		bridge.markServeDone()
	}()
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		return err
	}
	bridge.setSocketPath(socket)
	if err := os.MkdirAll(filepath.Dir(socket), 0o700); err != nil {
		return err
	}
	releaseLifetime = holdAcpBridgeLifetime(socket)
	_ = os.Remove(socket)
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return err
	}
	_ = os.Chmod(socket, 0o600)
	defer func() {
		_ = listener.Close()
		_ = os.Remove(socket)
	}()
	signals := make(chan os.Signal, 2)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(signals)
	go func() {
		select {
		case <-signals:
			bridge.stop()
		case <-bridge.done:
		}
		_ = listener.Close()
	}()
	if ready != nil {
		close(ready)
	}
	// Native ACP sessions persist like MonkeyMux windows. Idle cleanup runs only
	// through an explicit `monkeymux acp gc`, never from a hidden timer.

	for {
		conn, err := listener.Accept()
		if err != nil {
			select {
			case <-bridge.done:
				return nil
			default:
				return err
			}
		}
		go bridge.handleConnection(conn)
	}
}

// waitForLoadClients holds back the next frame of a conversation being replayed
// while a history load runs and an attached client has yet to take what is
// queued for it. It runs on the reader of the provider's output, without b.mu.
//
// A load replays a whole conversation as fast as the agent can write, tens of
// thousands of frames that can exceed the retained replay. A client that fell
// behind used to be detached, and by the time it was back the bridge no longer
// had the output it missed, so it had to load again, with the same result.
//
// Only session/update frames wait. A request or a response the bridge has read
// goes out at once, into the part of the queue kept free for it. A client that
// takes nothing for acpLoadClientStall is detached, and resumes from its last
// ACK. A device that already shows the conversation gets only the number of such
// an update, see loadOwnerLocked, so the update's size doesn't count for it.
// Outside a load the agent never waits for a client.
func (b *acpBridge) waitForLoadClients(frame json.RawMessage) {
	stall := b.loadClientStall
	if stall <= 0 {
		stall = acpLoadClientStall
	}
	started := time.Now()
	checked := false
	var update struct {
		Method string `json:"method"`
		Params struct {
			SessionID string `json:"sessionId"`
			Update    struct {
				Kind string `json:"sessionUpdate"`
			} `json:"update"`
		} `json:"params"`
	}
	for {
		var behind *acpBridgeClient
		b.mu.Lock()
		if len(b.loadingSessions) > 0 {
			var route acpEventRoute
			if checked && update.Params.Update.Kind != "state_update" {
				route.only = b.loadOwnerLocked(update.Params.SessionID)
			}
			for _, client := range b.clients {
				queued := client.queuedBytes.Load()
				if len(client.send) >= acpLoadQueueHighWater ||
					queued > 0 && queued+int64(len(frame)) > acpLoadQueueHighWaterBytes &&
						!b.passiveForLocked(client, route, "") {
					behind = client
					break
				}
			}
		}
		b.mu.Unlock()
		if behind == nil {
			return
		}
		if !checked {
			_ = json.Unmarshal(frame, &update)
			if update.Method != "session/update" {
				return
			}
			// Look again, now that it is known whom the update goes to.
			checked = true
			continue
		}
		// Every client's time runs from the start of this wait, so that
		// several stalled ones hold the agent no longer than one.
		since := started
		if taken := time.Unix(0, behind.lastTaken.Load()); taken.After(since) {
			since = taken
		}
		left := time.Until(since.Add(stall))
		if left <= 0 {
			b.detachClient(behind.id)
			continue
		}
		timer := time.NewTimer(left)
		select {
		case <-behind.room:
		case <-behind.done:
		case <-behind.displaced:
		case <-timer.C:
			// Look again: it may have taken a part of a large frame.
		}
		timer.Stop()
	}
}

func (b *acpBridge) readProviderOutput(stdout io.Reader) {
	reader := bufio.NewReader(stdout)
	for {
		raw, err := readBoundedAcpLine(reader)
		if len(raw) > 0 {
			if json.Valid(raw) {
				b.waitForLoadClients(raw)
				if !b.publish("output", raw, "", nil) {
					b.failProviderProtocol()
					return
				}
			} else {
				b.failProviderProtocol()
				return
			}
		}
		if err != nil {
			if !errors.Is(err, io.EOF) {
				b.failProviderProtocol()
			}
			return
		}
	}
}

func readBoundedAcpLine(reader *bufio.Reader) ([]byte, error) {
	return readBoundedProtocolLine(reader, acpMaxFrameBytes)
}

func readBoundedProtocolLine(reader *bufio.Reader, limit int) ([]byte, error) {
	var line []byte
	for {
		fragment, err := reader.ReadSlice('\n')
		if len(line)+len(fragment) > limit {
			// Every caller terminates this stream on an oversized frame. Draining
			// to a newline could block forever on a peer that stops sending.
			return nil, &protocolFrameError{errors.New("protocol frame exceeds limit")}
		}
		line = append(line, fragment...)
		if !errors.Is(err, bufio.ErrBufferFull) {
			line = bytes.TrimSpace(line)
			return line, err
		}
	}
}

func (b *acpBridge) waitForProvider() {
	b.awaitProviderReapReady()
	err := b.cmd.Wait()
	b.claudeLaunch.close()
	b.providerDoneOnce.Do(func() { close(b.providerDone) })
	b.waitForProviderOutput()
	exitCode := 0
	if exitErr, ok := err.(*exec.ExitError); ok {
		exitCode = exitErr.ExitCode()
	}
	b.mu.Lock()
	var drain *acpExitDrain
	if b.state != "stopped" {
		drain = b.startDrainLocked("exited")
		b.lastActivity = time.Now()
	}
	b.pendingRequests = map[string]struct{}{}
	b.pendingPermissions = nil
	b.pendingMcpRequests = nil
	b.cancelledRequests = nil
	b.cancelledOrder = nil
	b.inFlightTurns = map[string]struct{}{}
	b.inFlightSessions = nil
	b.inFlightPromptSessions = nil
	b.inFlightSteers = nil
	b.rewindRequests = nil
	b.announcedSteers = nil
	b.inFlightAuthRequests = map[string]struct{}{}
	b.privateResponseClients = map[string]string{}
	b.directed = nil
	b.resourceOwners = nil
	b.resourceOrder = nil
	b.loadClients = nil
	b.push.clearActiveTurnsLocked()
	b.forgetSubagentsLocked()
	b.forgetBackgroundWorkLocked()
	b.releaseAllPendingReplayLocked()
	b.mu.Unlock()
	b.publish("state", nil, "exited", &exitCode)
	b.finishDrain("exited", drain)
}

func (b *acpBridge) awaitProviderReapReady() {
	if b.providerReapReady == nil {
		return
	}
	select {
	case <-b.providerReapReady:
		return
	case <-b.providerOutputDone:
	}

	// Output EOF usually means the wrapper exited. Keep its leader unreaped
	// until every non-zombie group member is gone, reserving the PGID while a
	// concurrent explicit stop may still need to signal surviving descendants.
	pollDelay := 50 * time.Millisecond
	pollTimer := time.NewTimer(pollDelay)
	defer pollTimer.Stop()
	for {
		live, err := acpProviderProcessGroupHasLiveMember(b.cmd)
		if err != nil {
			// If process inspection is unavailable, reaping without any later
			// group signal is safer than guessing at a recycled PGID.
			b.allowProviderReap()
			return
		}
		if !live {
			b.allowProviderReap()
			return
		}
		select {
		case <-b.providerReapReady:
			return
		case <-pollTimer.C:
			if pollDelay < time.Second {
				pollDelay *= 2
				if pollDelay > time.Second {
					pollDelay = time.Second
				}
			}
			pollTimer.Reset(pollDelay)
		}
	}
}

func (b *acpBridge) allowProviderReap() {
	b.providerReapMu.Lock()
	defer b.providerReapMu.Unlock()
	b.allowProviderReapLocked()
}

func (b *acpBridge) allowProviderReapLocked() {
	if b.providerReapAllowed || b.providerReapReady == nil {
		return
	}
	b.providerReapAllowed = true
	close(b.providerReapReady)
}

func (b *acpBridge) stopProviderProcess() {
	b.closeMcpUiProxies()
	if b.providerReapReady == nil {
		stopAcpProvider(b.cmd, b.providerOutputDone)
		return
	}
	b.providerReapMu.Lock()
	defer b.providerReapMu.Unlock()
	if !b.providerReapAllowed {
		stopAcpProvider(b.cmd, b.providerOutputDone)
	}
	b.allowProviderReapLocked()
}

func (b *acpBridge) waitForProviderOutput() {
	if b.providerOutputDone == nil {
		return
	}
	timer := time.NewTimer(acpProviderDrainTimeout)
	defer timer.Stop()
	select {
	case <-b.providerOutputDone:
		return
	case <-timer.C:
	}
	if b.providerOutput != nil {
		_ = b.providerOutput.Close()
	}
	<-b.providerOutputDone
}

const acpMaxChildrenPerRoot = 256

// Keep just the association, in announcement order, so an evicted transcript
// cannot orphan a live child request during a pending-only reattachment. The
// latest live state and capabilities ride along, reduced to their protocol
// fields, so a client that reconnects sees which children still work and
// which it can stop.
type acpChildAssociation struct {
	root             string
	discoveredInLoad string
	// announcedAt is the serial the next transcript entry had when the child
	// was announced, which places it in its parent's conversation. A load
	// that replays the announcement leaves the new place in replayedAt until
	// it succeeds.
	announcedAt uint64
	replayedAt  uint64
	replayedIn  string
	// lossy marks an announcement that said more than is kept here.
	lossy  bool
	Parent string `json:"sessionId"`
	Update struct {
		Kind         string          `json:"sessionUpdate"`
		Child        string          `json:"sessionId"`
		Cwd          json.RawMessage `json:"cwd,omitempty"`
		Directories  json.RawMessage `json:"additionalDirectories,omitempty"`
		Capabilities json.RawMessage `json:"capabilities,omitempty"`
		State        json.RawMessage `json:"state,omitempty"`
		// Display only: a view that reconnects without a load still names
		// the child.
		Title       json.RawMessage `json:"title,omitempty"`
		Description json.RawMessage `json:"description,omitempty"`
		Prompt      json.RawMessage `json:"prompt,omitempty"`
		Model       json.RawMessage `json:"model,omitempty"`
		Meta        json.RawMessage `json:"_meta,omitempty"`
	} `json:"update"`
}

const (
	acpChildTitleMaxBytes       = 4096
	acpChildDescriptionMaxBytes = 16384
	acpChildModelMaxBytes       = 256
	acpChildMetaFieldMaxBytes   = 256
	acpSessionTitleMaxRunes     = 256
	acpMaxTrackedSessionTitles  = 64
	acpMaxSetTitleRequests      = 64
)

type acpSetTitleRequest struct {
	sessionID string
	title     string
}

type acpStagedTitle struct {
	title string
	seq   uint64
}

func sanitizeAcpSessionTitle(text string) string {
	cleaned := strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, text)
	collapsed := []rune(strings.Join(strings.Fields(cleaned), " "))
	if len(collapsed) == 0 {
		return ""
	}
	if len(collapsed) <= acpSessionTitleMaxRunes {
		return string(collapsed)
	}
	return string(collapsed[:acpSessionTitleMaxRunes])
}

func parseAcpSetTitleRequest(raw json.RawMessage) (acpSetTitleRequest, bool) {
	var params struct {
		SessionID string `json:"sessionId"`
		Title     string `json:"title"`
	}
	if json.Unmarshal(raw, &params) != nil || !validAcpSessionID(params.SessionID) {
		return acpSetTitleRequest{}, false
	}
	return acpSetTitleRequest{
		sessionID: params.SessionID,
		title:     sanitizeAcpSessionTitle(params.Title),
	}, true
}

func parseAcpSetTitleResult(raw json.RawMessage, fallback string) string {
	if len(raw) == 0 || string(raw) == "null" {
		return fallback
	}
	var result struct {
		Title *string `json:"title"`
	}
	if json.Unmarshal(raw, &result) != nil || result.Title == nil {
		return fallback
	}
	if stored := sanitizeAcpSessionTitle(*result.Title); stored != "" {
		return stored
	}
	return fallback
}

func parseAcpSessionInfoTitlePatch(raw json.RawMessage) (hasTitle bool, title string) {
	var params struct {
		Update map[string]json.RawMessage `json:"update"`
	}
	if json.Unmarshal(raw, &params) != nil {
		return false, ""
	}
	rawTitle, present := params.Update["title"]
	if !present {
		return false, ""
	}
	if string(bytes.TrimSpace(rawTitle)) == "null" {
		return true, ""
	}
	var text string
	if json.Unmarshal(rawTitle, &text) != nil {
		return false, ""
	}
	return true, sanitizeAcpSessionTitle(text)
}

func (b *acpBridge) setSessionTitleLocked(sessionID, title string, seq uint64) {
	if !validAcpSessionID(sessionID) {
		return
	}
	if prevSeq, ok := b.sessionTitleSeq[sessionID]; ok && seq < prevSeq {
		return
	}
	if b.sessionTitleSeq == nil {
		b.sessionTitleSeq = make(map[string]uint64)
	}
	if _, tracked := b.sessionTitleSeq[sessionID]; !tracked {
		for len(b.sessionTitleOrder) >= acpMaxTrackedSessionTitles {
			evictIndex := 0
			if b.sessionTitleOrder[0] == b.sessionID && len(b.sessionTitleOrder) > 1 {
				evictIndex = 1
			}
			evicted := b.sessionTitleOrder[evictIndex]
			b.sessionTitleOrder = append(b.sessionTitleOrder[:evictIndex], b.sessionTitleOrder[evictIndex+1:]...)
			delete(b.sessionTitles, evicted)
			delete(b.sessionTitleSeq, evicted)
		}
		b.sessionTitleOrder = append(b.sessionTitleOrder, sessionID)
	}
	b.sessionTitleSeq[sessionID] = seq
	if title == "" {
		delete(b.sessionTitles, sessionID)
		return
	}
	if b.sessionTitles == nil {
		b.sessionTitles = make(map[string]string)
	}
	b.sessionTitles[sessionID] = title
}

func (b *acpBridge) sessionTitleLocked() string {
	if b.sessionID == "" {
		return ""
	}
	return b.sessionTitles[b.sessionID]
}

// acpChildDisplayField keeps a title or description that is a string or
// null within max bytes, and drops anything else.
func acpChildDisplayField(raw json.RawMessage, max int) json.RawMessage {
	if raw == nil || len(raw) > max {
		return nil
	}
	if string(raw) == "null" {
		return raw
	}
	var text string
	if json.Unmarshal(raw, &text) != nil {
		return nil
	}
	return raw
}

// acpChildModelField normalizes top-level subagent model aliases (modelName,
// model, modelId) into the canonical retained model field using Dart's
// precedence and the existing byte bound, while keeping explicit model: null
// clears when no non-blank model alias is present.
func acpChildModelField(modelName, model, modelID json.RawMessage, max int) json.RawMessage {
	for _, raw := range []json.RawMessage{modelName, model, modelID} {
		if raw == nil || len(raw) > max {
			continue
		}
		var text string
		if json.Unmarshal(raw, &text) != nil {
			continue
		}
		if strings.TrimSpace(text) == "" {
			continue
		}
		return raw
	}
	if model != nil && len(model) <= max && string(bytes.TrimSpace(model)) == "null" {
		return json.RawMessage("null")
	}
	return nil
}

// classifySessionUpdate returns the child a session/update announces, or, for
// a display-only transcript notification, its kind and session.
func classifySessionUpdate(envelope acpEnvelope) (child *acpChildAssociation, transcriptKind, sessionID string) {
	if envelope.method != "session/update" || len(envelope.ID) != 0 {
		return nil, "", ""
	}
	var association acpChildAssociation
	if json.Unmarshal(envelope.Params, &association) != nil || !validAcpSessionID(association.Parent) {
		return nil, "", ""
	}
	switch association.Update.Kind {
	case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk",
		"user_message", "agent_message", "agent_thought",
		"tool_call", "tool_call_update", "tool_call_content_chunk",
		"terminal_update", "terminal_output_chunk",
		"plan", "plan_update", "plan_removed", "compaction_update", "compaction_summary_chunk",
		"session_message", "session_message_chunk":
		return nil, association.Update.Kind, association.Parent
	case "cursor_update", "session_rewound":
		// Not kept: they say what a rewind removes from the transcript.
		return nil, association.Update.Kind, association.Parent
	case "available_commands_update", "current_mode_update", "current_model_update",
		"config_option_update", "session_info_update", "usage_update":
		// Session state: the transcript keeps only the latest of each.
		return nil, association.Update.Kind, association.Parent
	case "subagent_update":
	default:
		return nil, "", ""
	}
	if !validAcpSessionID(association.Update.Child) ||
		association.Update.Child == association.Parent {
		return nil, "", ""
	}
	// A malformed or excessive workspace must not widen access on replay.
	if len(association.Update.Cwd) > 8192 {
		association.Update.Cwd = json.RawMessage(`""`)
	}
	if len(association.Update.Directories) > 32768 {
		association.Update.Directories = json.RawMessage(`[]`)
	}
	association.Update.Capabilities = acpSubagentCapabilitiesPatch(association.Update.Capabilities)
	association.Update.State = acpSubagentStatePatch(association.Update.State)
	association.Update.Title = acpChildDisplayField(association.Update.Title, acpChildTitleMaxBytes)
	association.Update.Description = acpChildDisplayField(association.Update.Description, acpChildDescriptionMaxBytes)
	association.Update.Prompt = acpChildDisplayField(association.Update.Prompt, acpChildPromptMaxBytes)
	association.lossy = acpChildUpdateLossy(envelope.Params, &association)
	var modelAliases struct {
		Update struct {
			ModelName json.RawMessage `json:"modelName"`
			ModelID   json.RawMessage `json:"modelId"`
		} `json:"update"`
	}
	_ = json.Unmarshal(envelope.Params, &modelAliases)
	association.Update.Model = acpChildModelField(
		modelAliases.Update.ModelName,
		association.Update.Model,
		modelAliases.Update.ModelID,
		acpChildModelMaxBytes,
	)
	meta, hasMeta, metaClearsModel := parseAcpChildMonkeySSHMetaWithClear(association.Update.Meta)
	if metaClearsModel && association.Update.Model == nil {
		association.Update.Model = json.RawMessage("null")
	}
	if hasMeta {
		if association.Update.Model != nil && meta.Model == "" {
			meta.DefaultModel = ""
		}
		association.Update.Meta = marshalAcpChildMonkeySSHMeta(meta)
	} else {
		association.Update.Meta = nil
	}
	return &association, "", ""
}

type acpChildMonkeySSHMeta struct {
	PermissionPolicy string `json:"permissionPolicy,omitempty"`
	Agent            string `json:"agent,omitempty"`
	AgentID          string `json:"agentId,omitempty"`
	ProviderID       string `json:"providerId,omitempty"`
	Model            string `json:"model,omitempty"`
	DefaultModel     string `json:"defaultModel,omitempty"`
}

func parseAcpChildMonkeySSHMeta(raw json.RawMessage) (acpChildMonkeySSHMeta, bool) {
	m, ok, _ := parseAcpChildMonkeySSHMetaWithClear(raw)
	return m, ok
}

func parseAcpChildMonkeySSHMetaWithClear(raw json.RawMessage) (meta acpChildMonkeySSHMeta, hasMeta bool, clearsModel bool) {
	if len(raw) == 0 || len(raw) > 2048 {
		return acpChildMonkeySSHMeta{}, false, false
	}
	var parsed struct {
		MonkeySSH struct {
			PermissionPolicy string          `json:"permissionPolicy"`
			Agent            string          `json:"agent"`
			AgentID          string          `json:"agentId"`
			ProviderID       string          `json:"providerId"`
			Model            json.RawMessage `json:"model"`
			ModelName        string          `json:"modelName"`
			ModelID          string          `json:"modelId"`
			DefaultModel     string          `json:"defaultModel"`
		} `json:"monkeyssh"`
	}
	if json.Unmarshal(raw, &parsed) != nil {
		return acpChildMonkeySSHMeta{}, false, false
	}
	rawModel := bytes.TrimSpace(parsed.MonkeySSH.Model)
	rawModelIsNull := bytes.Equal(rawModel, []byte("null"))
	var modelText string
	if len(rawModel) > 0 && !rawModelIsNull {
		_ = json.Unmarshal(rawModel, &modelText)
	}
	m := acpChildMonkeySSHMeta{
		PermissionPolicy: parsed.MonkeySSH.PermissionPolicy,
		Agent:            parsed.MonkeySSH.Agent,
		AgentID:          parsed.MonkeySSH.AgentID,
		ProviderID:       parsed.MonkeySSH.ProviderID,
		Model:            modelText,
		DefaultModel:     parsed.MonkeySSH.DefaultModel,
	}
	if m.PermissionPolicy != acpPermissionPolicyAsk && m.PermissionPolicy != acpPermissionPolicyReadOnly {
		m.PermissionPolicy = ""
	}
	clip := func(s string, max int) string {
		s = strings.TrimSpace(s)
		if s == "" || len(s) > max {
			return ""
		}
		return s
	}
	m.Agent = clip(m.Agent, acpChildMetaFieldMaxBytes)
	m.AgentID = clip(m.AgentID, 64)
	m.ProviderID = clip(m.ProviderID, acpChildMetaFieldMaxBytes)
	m.Model = clip(m.Model, acpChildMetaFieldMaxBytes)
	if m.Model == "" {
		m.Model = clip(parsed.MonkeySSH.ModelName, acpChildMetaFieldMaxBytes)
	}
	if m.Model == "" {
		m.Model = clip(parsed.MonkeySSH.ModelID, acpChildMetaFieldMaxBytes)
	}
	clearsModel = rawModelIsNull && m.Model == ""
	m.DefaultModel = clip(m.DefaultModel, acpChildMetaFieldMaxBytes)
	if m.Model != "" || clearsModel {
		m.DefaultModel = ""
	}
	if m == (acpChildMonkeySSHMeta{}) {
		return acpChildMonkeySSHMeta{}, false, clearsModel
	}
	return m, true, clearsModel
}

func marshalAcpChildMonkeySSHMeta(m acpChildMonkeySSHMeta) json.RawMessage {
	if m == (acpChildMonkeySSHMeta{}) {
		return nil
	}
	raw, err := json.Marshal(struct {
		MonkeySSH acpChildMonkeySSHMeta `json:"monkeyssh"`
	}{MonkeySSH: m})
	if err != nil {
		return nil
	}
	return raw
}

// acpChildRetainedMeta retains only bounded MonkeySSH child metadata
// (per-child Ask override, agent identity, and model) so reattaching clients
// and history loads preserve them.
func acpChildRetainedMeta(raw json.RawMessage) json.RawMessage {
	m, ok := parseAcpChildMonkeySSHMeta(raw)
	if !ok {
		return nil
	}
	return marshalAcpChildMonkeySSHMeta(m)
}

func clearAcpChildRetainedMetaModel(raw json.RawMessage) json.RawMessage {
	m, ok := parseAcpChildMonkeySSHMeta(raw)
	if !ok {
		return nil
	}
	m.Model = ""
	m.DefaultModel = ""
	return marshalAcpChildMonkeySSHMeta(m)
}

func acpChildPermissionOnlyMeta(raw json.RawMessage) json.RawMessage {
	m, ok := parseAcpChildMonkeySSHMeta(raw)
	if !ok || m.PermissionPolicy == "" {
		return nil
	}
	return marshalAcpChildMonkeySSHMeta(acpChildMonkeySSHMeta{
		PermissionPolicy: m.PermissionPolicy,
	})
}

func mergeAcpChildRetainedMeta(existing, incoming json.RawMessage) json.RawMessage {
	if len(incoming) == 0 {
		return existing
	}
	next, ok := parseAcpChildMonkeySSHMeta(incoming)
	if !ok {
		return existing
	}
	prev, hasPrev := parseAcpChildMonkeySSHMeta(existing)
	if !hasPrev {
		return marshalAcpChildMonkeySSHMeta(next)
	}
	if next.PermissionPolicy != "" {
		if prev.PermissionPolicy == "" ||
			acpPermissionPolicyRank(next.PermissionPolicy) < acpPermissionPolicyRank(prev.PermissionPolicy) {
			prev.PermissionPolicy = next.PermissionPolicy
		}
	}
	if next.Agent != "" {
		prev.Agent = next.Agent
	}
	if next.AgentID != "" {
		prev.AgentID = next.AgentID
	}
	if next.ProviderID != "" {
		prev.ProviderID = next.ProviderID
	}
	if next.Model != "" {
		prev.Model = next.Model
		prev.DefaultModel = ""
	} else if next.DefaultModel != "" && prev.Model == "" {
		prev.DefaultModel = next.DefaultModel
	}
	return marshalAcpChildMonkeySSHMeta(prev)
}

// A load replays child announcements for the root and its descendants. Their
// workspace fields belong to history, even if a later attachment replays them.
func (b *acpBridge) childLoadIDLocked(parent string) string {
	if len(b.loadingSessions) == 0 {
		return ""
	}
	for depth := 0; depth <= len(b.childAssociations); depth++ {
		bestID := ""
		var bestOrder uint64
		for id, root := range b.loadingSessions {
			if parent != root {
				continue
			}
			var order uint64
			if load := b.transcript.loads[id]; load != nil {
				order = load.order
			}
			if bestID == "" || order > bestOrder || (order == bestOrder && id > bestID) {
				bestID = id
				bestOrder = order
			}
		}
		if bestID != "" {
			return bestID
		}
		index, ok := b.childIndex[parent]
		if !ok {
			return ""
		}
		parent = b.childAssociations[index].Parent
	}
	return ""
}

func (b *acpBridge) childInLoadLocked(parent string) bool {
	return b.childLoadIDLocked(parent) != ""
}

func (b *acpBridge) finishLoadingSessionLocked(id string) {
	if _, ok := b.loadingSessions[id]; !ok {
		return
	}
	delete(b.loadingSessions, id)
	delete(b.loadClients, id)
	for index := range b.childAssociations {
		if b.childAssociations[index].discoveredInLoad == id {
			b.childAssociations[index].discoveredInLoad = ""
		}
	}
}

func (b *acpBridge) confirmChildRootLocked(root string) {
	if !validAcpSessionID(root) {
		return
	}
	if _, ok := b.rootChildCounts[root]; ok {
		return
	}
	if b.rootChildCounts == nil {
		b.rootChildCounts = make(map[string]int)
	}
	b.rootChildCounts[root] = 0
	// A provider can announce children before the setup response names the root.
	if b.provisionalChildren > 0 {
		for _, child := range b.childAssociations {
			if child.root == root {
				b.provisionalChildren--
				b.rootChildCounts[root]++
			}
		}
	}
}

// acpChildAnnouncement is the session/update that announces child.
func acpChildAnnouncement(child acpChildAssociation) json.RawMessage {
	data, _ := json.Marshal(struct {
		Version string              `json:"jsonrpc"`
		Method  string              `json:"method"`
		Params  acpChildAssociation `json:"params"`
	}{"2.0", "session/update", child})
	return data
}

func (b *acpBridge) retainChildLocked(child *acpChildAssociation) bool {
	if child == nil {
		return false
	}
	if index, ok := b.childIndex[child.Update.Child]; ok {
		known := &b.childAssociations[index]
		if known.Parent != child.Parent {
			return false
		}
		if child.discoveredInLoad == "" {
			known.discoveredInLoad = ""
		} else if known.replayedIn != child.discoveredInLoad {
			known.replayedIn, known.replayedAt = child.discoveredInLoad, b.transcript.serial
		}
		if child.Update.Cwd != nil {
			known.Update.Cwd = child.Update.Cwd
		}
		if child.Update.Directories != nil {
			known.Update.Directories = child.Update.Directories
		}
		if child.Update.Capabilities != nil {
			known.Update.Capabilities = acpRetainedSubagentField(child.Update.Capabilities)
		}
		if child.Update.State != nil {
			known.Update.State = acpRetainedSubagentField(child.Update.State)
		}
		// Like the client, an update keeps the title or description it omits.
		if child.Update.Title != nil {
			known.Update.Title = child.Update.Title
		}
		if child.Update.Description != nil {
			known.Update.Description = child.Update.Description
		}
		if child.Update.Prompt != nil {
			known.Update.Prompt = child.Update.Prompt
		}
		if child.Update.Model != nil {
			known.Update.Model = child.Update.Model
			known.Update.Meta = clearAcpChildRetainedMetaModel(known.Update.Meta)
		}
		if child.Update.Meta != nil {
			if incomingMeta, ok := parseAcpChildMonkeySSHMeta(child.Update.Meta); ok &&
				incomingMeta.Model != "" &&
				child.Update.Model == nil {
				known.Update.Model = nil
			}
			known.Update.Meta = mergeAcpChildRetainedMeta(known.Update.Meta, child.Update.Meta)
		}
		return true
	}
	parentRewound := b.heardFromRewoundChildLocked(child.Parent)
	if b.heardFromRewoundChildLocked(child.Update.Child) || parentRewound {
		if child.discoveredInLoad == "" {
			// A subagent of a removed one goes with it.
			parent := b.rewoundChildren[child.Parent]
			b.rememberRewoundChildLocked(child.Update.Child, child.Parent, parent.root)
			return false
		}
		// The agent's own history still has it.
		delete(b.rewoundChildren, child.Update.Child)
		if load := b.transcript.loads[child.discoveredInLoad]; load != nil {
			if load.returned == nil {
				load.returned = make(map[string]bool)
			}
			load.returned[child.Update.Child] = true
		}
	}
	root := child.Parent
	if index, ok := b.childIndex[child.Parent]; ok {
		root = b.childAssociations[index].root
	}
	if _, isRoot := b.rootChildCounts[child.Update.Child]; isRoot || root == child.Update.Child {
		return false
	}
	if count, confirmed := b.rootChildCounts[root]; confirmed {
		if count >= acpMaxChildrenPerRoot {
			return false
		}
		b.rootChildCounts[root]++
	} else {
		// Unconfirmed parent IDs share one bounded allowance until setup completes.
		if b.provisionalChildren >= acpMaxChildrenPerRoot {
			return false
		}
		b.provisionalChildren++
	}
	child.root = root
	child.announcedAt = b.transcript.serial
	if b.childIndex == nil {
		b.childIndex = make(map[string]int)
	}
	b.childIndex[child.Update.Child] = len(b.childAssociations)
	retained := *child
	retained.Update.Capabilities = acpRetainedSubagentField(retained.Update.Capabilities)
	retained.Update.State = acpRetainedSubagentField(retained.Update.State)
	b.childAssociations = append(b.childAssociations, retained)
	b.placeLossLocked(child)
	return true
}

type acpEnvelope struct {
	ID     json.RawMessage `json:"id"`
	Method json.RawMessage `json:"method"`
	Params json.RawMessage `json:"params"`
	Result json.RawMessage `json:"result"`
	Error  json.RawMessage `json:"error"`
	method string
}

// acpRequestKey canonicalizes a JSON-RPC id so equivalent spellings of one
// string match while the string "1" and the number 1 stay distinct. Ids that
// are neither strings nor numbers keep their raw bytes.
func acpRequestKey(raw json.RawMessage) string {
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	var value any
	if decoder.Decode(&value) == nil {
		switch typed := value.(type) {
		case string:
			if encoded, err := json.Marshal(typed); err == nil {
				return string(encoded)
			}
		case json.Number:
			return typed.String()
		}
	}
	return string(raw)
}

// parseAcpProviderOutput parses one provider frame. It returns the request or
// response envelope, or, for a `$/cancel_request` notification, the key of the
// provider request it withdraws.
func parseAcpProviderOutput(raw json.RawMessage) (acpEnvelope, string) {
	var envelope acpEnvelope
	if json.Unmarshal(raw, &envelope) != nil {
		return acpEnvelope{}, ""
	}
	if len(envelope.Method) > 0 {
		_ = json.Unmarshal(envelope.Method, &envelope.method)
	}
	if len(envelope.ID) > 0 && string(envelope.ID) != "null" {
		return envelope, ""
	}
	if envelope.method == "session/update" {
		envelope.ID = nil
		return envelope, ""
	}
	if envelope.method != acpCancelRequestMethod {
		return acpEnvelope{}, ""
	}
	var params struct {
		RequestID json.RawMessage `json:"requestId"`
	}
	if json.Unmarshal(envelope.Params, &params) != nil || len(params.RequestID) == 0 ||
		string(params.RequestID) == "null" {
		return acpEnvelope{}, ""
	}
	return acpEnvelope{}, acpRequestKey(params.RequestID)
}

func parseAcpEnvelope(raw json.RawMessage) acpEnvelope {
	var envelope acpEnvelope
	if json.Unmarshal(raw, &envelope) != nil || len(envelope.ID) == 0 || string(envelope.ID) == "null" {
		return acpEnvelope{}
	}
	if len(envelope.Method) > 0 {
		_ = json.Unmarshal(envelope.Method, &envelope.method)
	}
	return envelope
}

func acpSessionID(raw json.RawMessage) string {
	var session struct {
		SessionID string `json:"sessionId"`
	}
	if json.Unmarshal(raw, &session) != nil || !validAcpSessionID(session.SessionID) {
		return ""
	}
	return session.SessionID
}

// Register requests before writing stdin: a provider can respond before Write
// returns. Only a successful setup response commits the session identity;
// failed writes release all registrations.
func (b *acpBridge) trackClientRequest(envelope acpEnvelope) (string, bool) {
	id, tracked, _ := b.trackClientRequestFromClient("", envelope)
	return id, tracked
}

// The first client can disconnect after a successful history load, before
// restoring the mode. Only retain an explicit request for the original mode
// and chat. An older client or an explicit Ask leaves no retry behind.
func (b *acpBridge) trackRecoveryModeLocked(clientID string, envelope acpEnvelope) {
	if b.recoveryMode == "" {
		return
	}
	session := acpSessionID(envelope.Params)
	if session == "" || session != cmp.Or(b.recoveryModeSessionID, b.resumeSessionID) {
		return
	}
	switch envelope.method {
	case "session/load", "session/resume":
		// Another device loading history cannot cancel the owner's intent.
		if clientID == "" || (clientID != b.recoveryOwner &&
			(len(b.clients) != 1 || b.writerClientID != clientID)) {
			return
		}
		var params struct {
			Meta struct {
				MonkeySSH struct {
					RestoreMode string
				}
			} `json:"_meta"`
		}
		if json.Unmarshal(envelope.Params, &params) == nil &&
			params.Meta.MonkeySSH.RestoreMode == b.recoveryMode {
			b.recoveryModeSessionID = session
			b.recoveryOwner = clientID
			return
		}
	case "session/set_config_option":
		req, ok := parseAcpSessionOptionRequest(envelope.method, envelope.Params)
		if !ok || req.configID != "mode" {
			return
		}
		var value string
		if json.Unmarshal(req.value, &value) == nil && value == b.recoveryMode {
			return
		}
	case "session/set_mode", "session/prompt":
	default:
		return
	}
	b.recoveryMode = ""
	b.recoveryModeSessionID = ""
}

// A joining peer never takes over a live client's pending permission
// change. Only an interrupted, still-Default chat can advertise a retry.
func (b *acpBridge) interruptedRecoveryModeLocked() string {
	if b.clients[b.recoveryOwner] != nil || len(b.clients) > 1 {
		return ""
	}
	return b.pendingRecoveryModeLocked(b.sessionID)
}

// A checkpoint must preserve the original choice even while the owner
// is still connected. This does not authorize another client to apply it.
func (b *acpBridge) pendingRecoveryModeLocked(sessionID string) string {
	if b.recoveryModeSessionID == "" || b.recoveryModeSessionID != sessionID || sessionID != b.sessionID ||
		b.sessionOptions[sessionID].modeSpec().current != "default" {
		return ""
	}
	return recoveryAcpMode(b.providerID, b.hostPermissionPolicyForSessionLocked(b.sessionID), b.recoveryMode)
}

// A peer admitted during a load can still be here when that load fails.
// Check ownership and reserve the request under one lock. Replies to
// permission requests have no method and remain available to every peer.
func (b *acpBridge) trackClientRequestFromClient(clientID string, envelope acpEnvelope) (string, bool, error) {
	if len(envelope.ID) == 0 || len(envelope.Method) == 0 {
		return "", false, nil
	}
	id := acpRequestKey(envelope.ID)
	b.mu.Lock()
	if b.recoveredChat && b.resumeSessionID != "" && clientID != "" &&
		(envelope.method == "session/load" || envelope.method == "session/resume") &&
		(b.recoveryOwner != clientID || b.sessionSetupInFlightLocked(b.resumeSessionID)) {
		b.mu.Unlock()
		return "", false, errAcpSessionStartBusy
	}
	if clientID != "" && isAcpReplayingLoadRequest(envelope.method, envelope.Params) &&
		b.treeRewindingLocked(acpSessionID(envelope.Params)) {
		b.mu.Unlock()
		return "", false, errAcpLoadDuringRewind
	}
	if envelope.method == acpRewindMethod {
		if err := b.admitRewindLocked(id, acpSessionID(envelope.Params)); err != nil {
			b.mu.Unlock()
			return "", false, err
		}
	}
	b.inFlightTurns[id] = struct{}{}
	if session := acpSessionID(envelope.Params); session != "" {
		if b.inFlightSessions == nil {
			b.inFlightSessions = make(map[string]string)
		}
		b.inFlightSessions[id] = session
		b.notePromptInFlightLocked(envelope.method, id, session)
	}
	if isAcpAuthMethod(envelope.method) {
		if b.inFlightAuthRequests == nil {
			b.inFlightAuthRequests = map[string]struct{}{}
		}
		b.inFlightAuthRequests[id] = struct{}{}
	}
	if isAcpPrivateResponseMethod(envelope.method) {
		if b.privateResponseClients == nil {
			b.privateResponseClients = map[string]string{}
		}
		b.privateResponseClients[id] = clientID
	}
	b.push.trackClientRequestAtLocked(envelope.method, id, envelope.Params, b.nextSequence)
	b.noteConfigOptionRequestLocked(id, clientID, envelope)
	if b.recoveryMode != "" {
		b.trackRecoveryModeLocked(clientID, envelope)
	}
	if isAcpSessionSetupMethod(envelope.method) {
		targetSessionID := acpSessionID(envelope.Params)
		b.sessionSetupRequests[id] = targetSessionID
		if b.recoverySetup != nil && targetSessionID == b.resumeSessionID &&
			(envelope.method == "session/load" || envelope.method == "session/resume") {
			close(b.recoverySetup)
			b.recoverySetup = nil
		}
		if b.state == "stopped" {
			b.recordStoppingSessionLocked(targetSessionID)
		}
	}
	if isAcpSessionOptionMethod(envelope.method) {
		if req, ok := parseAcpSessionOptionRequest(envelope.method, envelope.Params); ok && len(b.sessionOptionRequests) < acpSessionOptionRequestsMax {
			if b.sessionOptionRequests == nil {
				b.sessionOptionRequests = make(map[string]acpSessionOptionRequest)
			}
			req.observedSeq = b.sessionSetupObservedSeqLocked(req.sessionID, req.method, req.configID)
			if b.providerID == "builtin:antigravity-acp" && req.method == acpSetConfigOptionMethod {
				req.observedModeSeq = b.sessionSetupObservedSeqLocked(req.sessionID, "session/set_mode", "")
			}
			b.sessionOptionRequests[id] = req
		}
	}
	if envelope.method == "session/set_title" {
		if req, ok := parseAcpSetTitleRequest(envelope.Params); ok && len(b.setTitleRequests) < acpMaxSetTitleRequests {
			if b.setTitleRequests == nil {
				b.setTitleRequests = make(map[string]acpSetTitleRequest)
			}
			b.setTitleRequests[id] = req
		}
	}
	replayingLoad := isAcpReplayingLoadRequest(envelope.method, envelope.Params)
	if replayingLoad {
		session := acpSessionID(envelope.Params)
		// The history a load replays is for the device that asked. Beside
		// another load of the session, or while the agent works on a prompt
		// in it, what arrives cannot be told apart, and every device takes
		// all of it.
		ambiguous := b.shareLoadsLocked(session) || b.promptInFlightLocked(session)
		if b.loadingSessions == nil {
			b.loadingSessions = make(map[string]string)
		}
		b.loadingSessions[id] = session
		clear(b.cardRuns)
		if client := b.clients[clientID]; client != nil && client.shared && !ambiguous {
			if b.loadClients == nil {
				b.loadClients = make(map[string]string)
			}
			b.loadClients[id] = client.identity()
		}
	}
	if envelope.method == acpPromptMethod || envelope.method == acpSteeringMethod {
		b.resumeTaskLocked()
		// The device that sent it must not miss the reply for another's
		// load.
		b.shareLoadsLocked(acpSessionID(envelope.Params))
	}
	if replayingLoad || envelope.method == "session/new" {
		b.startTranscriptLoadLocked(id, envelope.method, envelope.Params)
	}
	if acpEndsSession(envelope.method) {
		b.noteSessionEndRequestedLocked(id, acpSessionID(envelope.Params))
	}
	if envelope.method == "session/prompt" || envelope.method == "_session/steering" {
		b.recordPromptTranscriptLocked(id, envelope.method, envelope.Params)
	}
	if envelope.method == "initialize" {
		if b.initializeRequestIDs == nil {
			b.initializeRequestIDs = map[string]struct{}{}
		}
		b.initializeRequestIDs[id] = struct{}{}
	}
	b.mu.Unlock()
	return id, true, nil
}

func (b *acpBridge) untrackClientRequest(id string) {
	b.mu.Lock()
	delete(b.inFlightTurns, id)
	delete(b.inFlightSessions, id)
	delete(b.inFlightPromptSessions, id)
	delete(b.inFlightSteers, id)
	delete(b.rewindRequests, id)
	delete(b.announcedSteers, id)
	delete(b.inFlightAuthRequests, id)
	delete(b.privateResponseClients, id)
	b.finishSessionSetupRequestLocked(id)
	b.finishSessionEndLocked(id, false)
	delete(b.sessionOptionRequests, id)
	delete(b.setTitleRequests, id)
	delete(b.configOptionRequests, id)
	delete(b.stagedLoadTitles, id)
	b.finishLoadingSessionLocked(id)
	b.forgetTranscriptRequestLocked(id)
	delete(b.initializeRequestIDs, id)
	b.push.forgetClientRequestLocked(id)
	b.settleHeldTurnsLocked(b.clock())
	b.mu.Unlock()
}

func (b *acpBridge) cachedInitializeResponse(envelope acpEnvelope) json.RawMessage {
	if len(envelope.ID) == 0 || envelope.method != "initialize" {
		return nil
	}
	b.mu.Lock()
	result := b.initializeResult
	b.mu.Unlock()
	if len(result) == 0 {
		return nil
	}
	response, err := json.Marshal(map[string]json.RawMessage{
		"jsonrpc": json.RawMessage(`"2.0"`),
		"id":      envelope.ID,
		"result":  result,
	})
	if err != nil {
		return nil
	}
	return response
}

func (b *acpBridge) observeClientMessage(envelope acpEnvelope) {
	if len(envelope.ID) == 0 {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(envelope.Method) == 0 {
		id := acpRequestKey(envelope.ID)
		delete(b.pendingRequests, id)
		delete(b.pendingPermissions, id)
		delete(b.pendingMcpRequests, id)
		delete(b.claimedRequests, id)
		delete(b.directed, id)
		b.releasePendingReplayLocked(id)
	}
	b.lastActivity = time.Now()
}

// acpResponseClaim is what may happen to a client frame on its way to the
// provider.
type acpResponseClaim int

const (
	// acpClaimForward sends the frame to the provider.
	acpClaimForward acpResponseClaim = iota
	// acpClaimCancelled drops an answer to a request the bridge already
	// answered as cancelled.
	acpClaimCancelled
	// acpClaimDuplicate drops a second answer to a request.
	acpClaimDuplicate
)

// claimClientResponse reports whether a client frame may reach the provider.
// A response to a provider request the bridge already answered as cancelled
// is dropped, so the provider never sees two answers. The marker stays until
// the provider reuses the id or the bounded memory evicts it: each attachment
// that resumes from before the cancel replays the request and answers it
// again. Any other response claims its request before the write, so a racing
// provider cancellation cannot also answer it.
func (b *acpBridge) claimClientResponse(envelope acpEnvelope) acpResponseClaim {
	return b.claimClientResponseFrom(nil, envelope)
}

// claimClientResponseFrom is claimClientResponse for an answer client sent.
func (b *acpBridge) claimClientResponseFrom(
	client *acpBridgeClient,
	envelope acpEnvelope,
) acpResponseClaim {
	if len(envelope.ID) == 0 || len(envelope.Method) > 0 {
		return acpClaimForward
	}
	key := acpRequestKey(envelope.ID)
	b.mu.Lock()
	if _, cancelled := b.cancelledRequests[key]; cancelled {
		b.mu.Unlock()
		return acpClaimCancelled
	}
	// A request one device serves takes that device's answer only. Another
	// that had it before answers late, with what it may never have done.
	if request := b.directed[key]; request != nil && client != nil && client.shared &&
		request.owner != client.identity() {
		b.mu.Unlock()
		return acpClaimDuplicate
	}
	// Only one answer per request reaches the provider. A second one comes
	// from a client that saw the request before another client answered it,
	// for example across a lease takeover.
	if _, pending := b.pendingRequests[key]; !pending {
		b.mu.Unlock()
		return acpClaimDuplicate
	}
	if meta, isPerm := b.pendingPermissions[key]; isPerm &&
		acpResponseApprovesPermission(envelope.Result, meta.params) &&
		b.hostPermissionDecisionForSessionLocked(meta.sessionID, meta.params) == acpHostPermissionDeny {
		// Revalidated live policy or tracked tool state now prohibits
		// approving this request under readOnly. Atomically deny it instead
		// of forwarding the late approval.
		delete(b.pendingPermissions, key)
		delete(b.pendingRequests, key)
		delete(b.directed, key)
		delete(b.push.attention, key)
		b.releasePendingReplayLocked(key)
		b.rememberCancelledRequestLocked(key)
		denyResp := buildAcpHostDenyPermissionResponse(acpEnvelope{ID: meta.rawID, Params: meta.params})
		b.mu.Unlock()
		if denyResp != nil {
			b.flushHostPermissionDenials([]json.RawMessage{denyResp}, []json.RawMessage{meta.rawID})
		}
		return acpClaimCancelled
	}
	delete(b.pendingRequests, key)
	if b.claimedRequests == nil {
		b.claimedRequests = map[string]bool{}
	}
	b.claimedRequests[key] = false
	b.mu.Unlock()
	return acpClaimForward
}

// unclaimClientResponse makes a claimed request pending again after its
// answer could not be written to the provider, so a client can retry it. If
// the provider cancelled the request while the answer was on its way, the
// bridge answers it as cancelled instead, as it would have had the cancel
// come first, so no client is shown a request the provider withdrew.
func (b *acpBridge) unclaimClientResponse(envelope acpEnvelope) {
	if len(envelope.ID) == 0 || len(envelope.Method) > 0 {
		return
	}
	key := acpRequestKey(envelope.ID)
	b.mu.Lock()
	cancelled, claimed := b.claimedRequests[key]
	delete(b.claimedRequests, key)
	// Without a claim the provider reused the id for a new request, which
	// is already pending.
	if !claimed || b.state != "running" {
		b.mu.Unlock()
		return
	}
	b.pendingRequests[key] = struct{}{}
	var immediateResponse json.RawMessage
	if cancelled {
		immediateResponse = b.cancelPendingRequestLocked(key)
	} else if len(b.clients) == 0 && b.hostRelay == nil {
		if rawID, isMcp := b.pendingMcpRequests[key]; isMcp {
			delete(b.pendingMcpRequests, key)
			delete(b.pendingRequests, key)
			b.releasePendingReplayLocked(key)
			b.rememberCancelledRequestLocked(key)
			immediateResponse = buildAcpDetachedMcpErrorResponse(rawID)
		}
	}
	b.mu.Unlock()
	if immediateResponse != nil {
		_ = b.queueProviderInput(immediateResponse, nil)
	}
}

// cancelPendingRequestLocked handles a provider `$/cancel_request` for one of
// its own requests that no client has answered. The bridge answers it with
// -32800 on the client's behalf, because the app may be detached for a long
// time, and unpins its replay event so a reconnecting app is never shown a
// withdrawn prompt as live. The cancel notification itself is still published
// in sequence after the request, so a client resuming from before both sees
// the request and then its cancellation, and drops the prompt.
func (b *acpBridge) cancelPendingRequestLocked(key string) json.RawMessage {
	if _, pending := b.pendingRequests[key]; !pending {
		// An answer on its way to the provider is not pending; remember the
		// cancel in case that write fails and the request is restored.
		if _, claimed := b.claimedRequests[key]; claimed {
			b.claimedRequests[key] = true
		}
		return nil
	}
	response, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      json.RawMessage(key),
		"error": map[string]any{
			"code":    acpRequestCancelledCode,
			"message": "Request cancelled",
		},
	})
	if err != nil {
		return nil
	}
	delete(b.pendingRequests, key)
	delete(b.pendingPermissions, key)
	delete(b.pendingMcpRequests, key)
	delete(b.directed, key)
	b.releasePendingReplayLocked(key)
	b.rememberCancelledRequestLocked(key)
	return response
}

func (b *acpBridge) rememberCancelledRequestLocked(key string) {
	if b.cancelledRequests == nil {
		b.cancelledRequests = map[string]struct{}{}
	}
	if _, known := b.cancelledRequests[key]; !known {
		for len(b.cancelledOrder) >= acpCancelledRequestMemory {
			delete(b.cancelledRequests, b.cancelledOrder[0])
			b.cancelledOrder = b.cancelledOrder[1:]
		}
		b.cancelledOrder = append(b.cancelledOrder, key)
	}
	b.cancelledRequests[key] = struct{}{}
}

// failPendingMcpRequestsLocked atomically claims every unanswered provider
// mcp/* request when no serving client remains and no host relay drives the
// bridge, returning the -33001 JSON-RPC responses to send outside b.mu.
func (b *acpBridge) failPendingMcpRequestsLocked() []json.RawMessage {
	if b.state != "running" || len(b.clients) > 0 || b.hostRelay != nil || len(b.pendingMcpRequests) == 0 {
		return nil
	}
	keys := slices.Sorted(maps.Keys(b.pendingMcpRequests))
	responses := make([]json.RawMessage, 0, len(keys))
	for _, key := range keys {
		rawID := b.pendingMcpRequests[key]
		if _, pending := b.pendingRequests[key]; !pending {
			if _, claimed := b.claimedRequests[key]; !claimed {
				delete(b.pendingMcpRequests, key)
			}
			continue
		}
		delete(b.pendingMcpRequests, key)
		delete(b.pendingRequests, key)
		delete(b.directed, key)
		b.releasePendingReplayLocked(key)
		b.rememberCancelledRequestLocked(key)
		if response := buildAcpDetachedMcpErrorResponse(rawID); response != nil {
			responses = append(responses, response)
		}
	}
	return responses
}

// forgetCancelledRequestLocked drops the cancelled marker for key and its
// eviction record. Leaving the record would let a later eviction delete the
// marker of a newer request that reused the id and was cancelled again.
func (b *acpBridge) forgetCancelledRequestLocked(key string) {
	if _, ok := b.cancelledRequests[key]; !ok {
		return
	}
	delete(b.cancelledRequests, key)
	for index, candidate := range b.cancelledOrder {
		if candidate == key {
			b.cancelledOrder = append(b.cancelledOrder[:index], b.cancelledOrder[index+1:]...)
			break
		}
	}
}

func isAcpSessionSetupMethod(method string) bool {
	switch method {
	case "session/new", "session/load", "session/resume", "session/fork":
		return true
	default:
		return false
	}
}

// isAcpReplayingLoadRequest reports whether a client session request replays
// conversation history before its response: v1 session/load always replays,
// and v2 session/resume replays when params.replayFrom is a non-null value.
func isAcpReplayingLoadRequest(method string, params json.RawMessage) bool {
	if method == "session/load" {
		return true
	}
	if method != "session/resume" || len(params) == 0 {
		return false
	}
	var parsed struct {
		ReplayFrom json.RawMessage `json:"replayFrom"`
	}
	if json.Unmarshal(params, &parsed) != nil {
		return false
	}
	trimmed := bytes.TrimSpace(parsed.ReplayFrom)
	return len(trimmed) > 0 && string(trimmed) != "null"
}

// isAcpV2InitializeResult reports whether raw is an ACP v2 initialize
// response, identified by a JSON object under "info" (protocolVersion alone is
// insufficient because some v1-shaped agents report version 2).
func isAcpV2InitializeResult(raw json.RawMessage) bool {
	if len(raw) == 0 {
		return false
	}
	var parsed struct {
		Info json.RawMessage `json:"info"`
	}
	if json.Unmarshal(raw, &parsed) != nil {
		return false
	}
	trimmed := bytes.TrimSpace(parsed.Info)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return false
	}
	var obj map[string]json.RawMessage
	return json.Unmarshal(trimmed, &obj) == nil
}

func (b *acpBridge) isAcpV2Locked() bool {
	return isAcpV2InitializeResult(b.initializeResult)
}

func (b *acpBridge) isAcpV2() bool {
	b.mu.Lock()
	result := b.initializeResult
	b.mu.Unlock()
	return isAcpV2InitializeResult(result)
}

func isAcpMcpOverAcpRequestMethod(method string) bool {
	switch method {
	case acpMcpConnectMethod, acpMcpMessageMethod, acpMcpDisconnectMethod:
		return true
	default:
		return false
	}
}

func buildAcpDetachedMcpErrorResponse(id json.RawMessage) json.RawMessage {
	response, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"error": map[string]any{
			"code":    acpMcpServerUnavailableCode,
			"message": acpMcpDetachedErrorMessage,
		},
	})
	if err != nil {
		return nil
	}
	return response
}

type acpStateUpdate struct {
	SessionID  string
	State      string
	StopReason string
	Error      json.RawMessage
}

func parseAcpStateUpdate(envelope acpEnvelope) (acpStateUpdate, bool) {
	if envelope.method != "session/update" || len(envelope.ID) != 0 {
		return acpStateUpdate{}, false
	}
	var payload struct {
		SessionID string `json:"sessionId"`
		Update    struct {
			Kind       string          `json:"sessionUpdate"`
			State      string          `json:"state"`
			StopReason string          `json:"stopReason"`
			Error      json.RawMessage `json:"error"`
		} `json:"update"`
	}
	if json.Unmarshal(envelope.Params, &payload) != nil ||
		!validAcpSessionID(payload.SessionID) ||
		payload.Update.Kind != "state_update" ||
		payload.Update.State == "" {
		return acpStateUpdate{}, false
	}
	return acpStateUpdate{
		SessionID:  payload.SessionID,
		State:      payload.Update.State,
		StopReason: payload.Update.StopReason,
		Error:      payload.Update.Error,
	}, true
}

func acpResultHasStopReason(raw json.RawMessage) bool {
	if len(raw) == 0 || string(bytes.TrimSpace(raw)) == "null" {
		return false
	}
	var result struct {
		StopReason string `json:"stopReason"`
	}
	return json.Unmarshal(raw, &result) == nil && result.StopReason != ""
}

func acpResultMessageID(raw json.RawMessage) string {
	if len(raw) == 0 || string(bytes.TrimSpace(raw)) == "null" {
		return ""
	}
	var result struct {
		MessageID json.RawMessage `json:"messageId"`
	}
	if json.Unmarshal(raw, &result) != nil {
		return ""
	}
	return acpJSONIdentifier(result.MessageID)
}

func parseAcpUserMessageID(raw json.RawMessage) string {
	var params struct {
		Update struct {
			MessageID json.RawMessage `json:"messageId"`
		} `json:"update"`
	}
	if json.Unmarshal(raw, &params) != nil {
		return ""
	}
	return acpJSONIdentifier(params.Update.MessageID)
}

// Rearm exclusive setup for retries if a load failed or was never written.
// A successful load has already established the session and cleared the
// pending ID. Devices may share the chat while any load is in progress.
func (b *acpBridge) finishSessionSetupRequestLocked(id string) {
	session, ok := b.sessionSetupRequests[id]
	if !ok {
		return
	}
	delete(b.sessionSetupRequests, id)
	delete(b.endedSetups, id)
	if b.recoveredChat && b.recoverySetup == nil && b.sessionID == "" &&
		session != "" && session == b.resumeSessionID && !b.sessionSetupInFlightLocked(session) {
		b.recoverySetup = make(chan struct{})
	}
}

func (b *acpBridge) sessionSetupInFlightLocked(sessionID string) bool {
	if sessionID == "" {
		return false
	}
	for _, requestedSessionID := range b.sessionSetupRequests {
		if requestedSessionID == sessionID {
			return true
		}
	}
	return false
}

func validAcpSessionID(sessionID string) bool {
	return sessionID != "" && len(sessionID) <= 4096 &&
		!strings.ContainsRune(sessionID, 0)
}

func (b *acpBridge) publish(
	eventType string,
	data json.RawMessage,
	state string,
	exitCode *int,
) bool {
	if eventType == "output" {
		envelope, _ := parseAcpProviderOutput(data)
		flushed, rewritten, drop := b.filterCustomInstructionsOutput(envelope, data)
		for _, pending := range flushed {
			if !b.publishRouted("output", pending, "", nil, acpEventRoute{}, false) {
				b.flushSettled()
				return false
			}
		}
		if drop {
			b.flushSettled()
			return true
		}
		if rewritten != nil {
			data = rewritten
		}
	} else {
		for _, pending := range b.flushCustomInstructionsOutput() {
			if !b.publishRouted("output", pending, "", nil, acpEventRoute{}, false) {
				b.flushSettled()
				return false
			}
		}
	}
	published := b.publishRouted(eventType, data, state, exitCode, acpEventRoute{}, false)
	b.flushSettled()
	return published
}

// publishRouted publishes one event in sequence. route says which of the
// clients sharing the chat take it. A notice is the bridge's own message to
// them and no part of the provider's protocol, so nothing about the provider
// is read from it.
func (b *acpBridge) publishRouted(
	eventType string,
	data json.RawMessage,
	state string,
	exitCode *int,
	route acpEventRoute,
	notice bool,
) bool {
	pendingID := ""
	providerResponseID := ""
	cancelledID := ""
	hostApprove := false
	var envelope acpEnvelope
	if eventType == "output" && !notice {
		envelope, cancelledID = parseAcpProviderOutput(data)
		if len(envelope.ID) > 0 {
			if len(envelope.Method) > 0 {
				pendingID = acpRequestKey(envelope.ID)
			} else {
				providerResponseID = acpRequestKey(envelope.ID)
			}
		}
	}
	// The event must fit the wire once wrapped and encoded, or every client,
	// and every resume from an earlier ACK, would fail on it. Checked before
	// it takes a sequence; the caller fails the provider instead.
	if !acpWireFrameFits(acpWireMessage{
		Version:         acpBridgeProtocolVersion,
		Type:            eventType,
		BridgeID:        b.id,
		Sequence:        math.MaxUint64,
		HistoricalChild: envelope.method == "session/update",
		Data:            data,
		State:           state,
		ExitCode:        exitCode,
	}) {
		return false
	}
	child, transcriptKind, transcriptSession := classifySessionUpdate(envelope)
	unkeptSession := ""
	switch {
	case eventType != "output" || notice || child != nil || transcriptKind != "":
	case envelope.method != "":
		unkeptSession = acpUnkeptUpdateSession(envelope)
	default:
		unkeptSession = acpUnkeptEventSession(data)
	}
	stateUpdate, isStateUpdate := parseAcpStateUpdate(envelope)
	card := parseAcpCardCopy(transcriptKind, envelope.Params, data)
	messageBytes := len(data) + acpReplayEventOverheadBytes
	if providerResponseID != "" && len(envelope.Error) == 0 {
		// A load is about to end: what it could not replay goes first.
		b.replayHostChildrenForLoad(providerResponseID)
	}
	b.mu.Lock()
	// Reconcile before consuming the request. The original client, peer
	// notices, host waiters and retained setup must see the same result.
	if req, ok := b.sessionOptionRequests[providerResponseID]; ok && len(envelope.Error) == 0 {
		if result, carried := b.reconcileConfigModeLocked(req, envelope.Result); carried {
			var reply map[string]json.RawMessage
			if json.Unmarshal(data, &reply) != nil {
				b.mu.Unlock()
				return false
			}
			reply["result"] = result
			rewritten, err := json.Marshal(reply)
			if err != nil || !acpWireFrameFits(acpWireMessage{
				Version: acpBridgeProtocolVersion, Type: eventType, BridgeID: b.id,
				Sequence: math.MaxUint64, Data: rewritten, State: state, ExitCode: exitCode,
			}) {
				b.mu.Unlock()
				return false
			}
			data = rewritten
			messageBytes = len(data) + acpReplayEventOverheadBytes
			envelope.Result = result
			req.carriedMode = true
			b.sessionOptionRequests[providerResponseID] = req
		}
	}
	if pendingID != "" && isAcpMcpOverAcpRequestMethod(envelope.method) && len(b.clients) == 0 && b.hostRelay == nil {
		// No client is attached to serve MCP-over-ACP requests; fail fast so
		// the agent degrades gracefully instead of blocking indefinitely.
		delete(b.claimedRequests, pendingID)
		delete(b.pendingMcpRequests, pendingID)
		b.forgetCancelledRequestLocked(pendingID)
		b.lastActivity = time.Now()
		b.mu.Unlock()
		if response := buildAcpDetachedMcpErrorResponse(envelope.ID); response != nil {
			if errors.Is(b.queueProviderInput(response, nil), errAcpProviderInputFull) {
				return false
			}
		}
		return true
	}
	if pendingID != "" && envelope.method == acpPermissionRequestMethod &&
		b.hostPermissionDecisionForSessionLocked(acpSessionID(envelope.Params), envelope.Params) == acpHostPermissionDeny {
		// Auto-deny synchronously before recording pending state or publishing
		// to clients so no racing client can approve the request first and no
		// phantom permission prompt or push notification is raised.
		if len(b.subagents) > 0 {
			if sessionID := acpSessionID(envelope.Params); !b.childInLoadLocked(sessionID) {
				b.touchSubagentLocked(sessionID, b.clock())
			}
		}
		delete(b.pendingRequests, pendingID)
		delete(b.pendingPermissions, pendingID)
		delete(b.claimedRequests, pendingID)
		delete(b.directed, pendingID)
		b.forgetCancelledRequestLocked(pendingID)
		b.lastActivity = time.Now()
		b.mu.Unlock()
		if response := buildAcpHostDenyPermissionResponse(envelope); response != nil {
			if errors.Is(b.queueProviderInput(response, nil), errAcpProviderInputFull) {
				return false
			}
		}
		return true
	}
	loadID := ""
	if child != nil {
		loadID = b.childLoadIDLocked(child.Parent)
	}
	historicalChild := loadID != ""
	if historicalChild {
		child.discoveredInLoad = loadID
		child.Update.Cwd = nil
		child.Update.Directories = nil
		// A replayed state or capability describes a past run.
		child.Update.Capabilities = nil
		child.Update.State = nil
		// A known child keeps its retained title, description, and runtime
		// metadata across a later load, so a failed load cannot overwrite them.
		// Only the load that first discovered the child may apply follow-up
		// label/runtime patches; a known child's Ask override still merges.
		if index, known := b.childIndex[child.Update.Child]; known && b.childAssociations[index].discoveredInLoad != loadID {
			child.lossy = child.lossy || acpChildReplayTellsMore(&b.childAssociations[index], child)
			child.Update.Title = nil
			child.Update.Description = nil
			child.Update.Prompt = nil
			child.Update.Model = nil
			child.Update.Meta = acpChildPermissionOnlyMeta(child.Update.Meta)
		}
	}
	retainedChild := b.retainChildLocked(child)
	if child != nil && !retainedChild {
		if _, removed := b.rewoundChildren[child.Update.Child]; removed {
			data = markAcpChildRemoved(data)
			messageBytes = len(data) + acpReplayEventOverheadBytes
		} else {
			b.noteUnkeptOutputLocked(child.Parent)
		}
	}
	if child != nil && child.lossy {
		b.noteUnkeptOutputLocked(child.Parent)
	}
	if pendingID != "" &&
		(b.pendingReplayEvents >= acpPendingReplayMaxEvents ||
			b.pendingReplayBytes+messageBytes > b.maxPendingReplayBytes()) {
		b.mu.Unlock()
		return false
	}
	now := b.clock()
	var staleClients []*acpBridgeClient
	if len(b.subagents) > 0 && len(envelope.Method) > 0 {
		// Traffic for a working child shows it is still observed. History a
		// load replays for it shows nothing about now.
		if sessionID := acpSessionID(envelope.Params); !b.childInLoadLocked(sessionID) {
			b.touchSubagentLocked(sessionID, now)
		}
	}
	if retainedChild && !historicalChild {
		b.observeSubagentLocked(child, now)
	}
	var bgSnapshotFrame acpWireMessage
	hasBgSnapshot := false
	if eventType == "output" && b.observeBackgroundUpdateLocked(envelope, now) && b.state == "running" {
		bgSnapshotFrame, hasBgSnapshot = b.backgroundWorkSnapshotFrameLocked(now, true)
	}
	var sessionSetupFrame acpWireMessage
	hasSessionSetup := false
	if pendingID != "" {
		b.pendingRequests[pendingID] = struct{}{}
		if isAcpMcpOverAcpRequestMethod(envelope.method) {
			if b.pendingMcpRequests == nil {
				b.pendingMcpRequests = map[string]json.RawMessage{}
			}
			b.pendingMcpRequests[pendingID] = slices.Clone(envelope.ID)
		} else {
			delete(b.pendingMcpRequests, pendingID)
		}
		// A reused id is a new request; an answer still on its way was for
		// the old one and must not touch this one if its write fails.
		delete(b.claimedRequests, pendingID)
		b.push.observeProviderRequestLocked(envelope.method, pendingID, envelope.Params)
		// A subagent asks in its parent's chat, which is the chat a client
		// shows and the one a notification is about.
		if request, waits := b.push.attention[pendingID]; waits {
			b.resumeTaskLocked()
			if session := acpSessionID(envelope.Params); b.childSessionLocked(session) {
				request.sessionRef = acpPushSessionIDRef(b.rootSessionIDLocked(session))
				b.push.attention[pendingID] = request
			}
		}
		if envelope.method == acpPermissionRequestMethod {
			if b.pendingPermissions == nil {
				b.pendingPermissions = map[string]acpPendingPermissionMeta{}
			}
			b.pendingPermissions[pendingID] = acpPendingPermissionMeta{
				rawID:     slices.Clone(envelope.ID),
				sessionID: acpSessionID(envelope.Params),
				params:    slices.Clone(envelope.Params),
				rawData:   slices.Clone(data),
			}
			if b.hostPermissionDecisionForSessionLocked(acpSessionID(envelope.Params), envelope.Params) == acpHostPermissionApprove {
				hostApprove = true
			}
		} else {
			delete(b.pendingPermissions, pendingID)
		}
		// A reused id names a new request; only an older one was cancelled.
		b.forgetCancelledRequestLocked(pendingID)
		if acpBroadcastRequestMethod(envelope.method) {
			// Every device may answer; the first answer is the one sent on.
			delete(b.directed, pendingID)
		} else {
			// One device serves it, and not one that has gone silent while
			// another is here.
			staleClients = b.reapStaleSharedLocked(now, nil)
			b.directRequestLocked(pendingID, envelope, now)
			route.directed = true
		}
	}
	// A state update says whether the agent is working now, which every
	// device follows; a device that missed one would wait on a turn that
	// ended.
	if envelope.method == "session/update" && len(b.loadClients) > 0 && !isStateUpdate {
		route.only = b.loadOwnerLocked(acpSessionID(envelope.Params))
	}
	var cancelResponse json.RawMessage
	if cancelledID != "" {
		cancelResponse = b.cancelPendingRequestLocked(cancelledID)
		if isAcpHostRelayKey(cancelledID) {
			// The request came from another bridge's provider, which that
			// bridge has answered; this provider never sent it.
			delete(b.hostRoutes, cancelledID)
			cancelResponse = nil
		}
	}
	var hostRelay func(acpHostRelayFrame)
	if eventType == "output" && !notice {
		hostRelay = b.hostRelay
	}
	// A load replays the tool call that started a handed-off agent; that
	// agent's part of the conversation belongs right after it.
	hostReplayLoad := ""
	if len(b.hostChildren) > 0 && (transcriptKind == "tool_call" || transcriptKind == "tool_call_update") {
		for id, root := range b.loadingSessions {
			if b.sessionInTreeLocked(transcriptSession, root) {
				hostReplayLoad = id
				break
			}
		}
	}
	loadedSession, loadFinished := "", false
	if providerResponseID != "" && len(b.hostChildren) > 0 {
		loadedSession, loadFinished = b.loadingSessions[providerResponseID]
	}
	var failedMcpUiEntries []*mcpUiServerEntry
	var hostWaiter chan acpEnvelope
	var onSessionChange func(string)
	var changedSessionID string
	privateClientID, isPrivateResponse := "", false
	if providerResponseID != "" {
		if hostWaiter = b.hostWaiters[providerResponseID]; hostWaiter != nil {
			delete(b.hostWaiters, providerResponseID)
		}
		delete(b.inFlightTurns, providerResponseID)
		delete(b.inFlightSessions, providerResponseID)
		delete(b.inFlightPromptSessions, providerResponseID)
		delete(b.inFlightSteers, providerResponseID)
		delete(b.rewindRequests, providerResponseID)
		b.settleAnnouncedSteerLocked(providerResponseID, envelope)
		b.settleConfigOptionRequestLocked(providerResponseID, envelope)
		delete(b.inFlightAuthRequests, providerResponseID)
		privateClientID, isPrivateResponse = b.privateResponseClients[providerResponseID]
		if isPrivateResponse {
			delete(b.privateResponseClients, providerResponseID)
		}
		b.finishTranscriptRequestLocked(providerResponseID, envelope)
		b.finishSessionEndLocked(providerResponseID, len(envelope.Error) == 0)
		b.completeCustomInstructionsPromptLocked(providerResponseID, envelope)
		b.finishLoadingSessionLocked(providerResponseID)
		if b.isAcpV2Locked() && !acpResultHasStopReason(envelope.Result) {
			b.push.observeAsyncPromptAckLocked(
				providerResponseID,
				len(envelope.Error) == 0 || string(bytes.TrimSpace(envelope.Error)) == "null",
				acpResultMessageID(envelope.Result),
			)
		} else {
			b.push.observeProviderResponseLocked(providerResponseID, func(sessionID string) bool {
				return b.subagentsBusyLocked(sessionID, now)
			})
		}
		if _, ok := b.initializeRequestIDs[providerResponseID]; ok {
			if len(envelope.Error) == 0 && len(envelope.Result) > 0 && string(envelope.Result) != "null" {
				b.initializeResult = envelope.Result
			}
			delete(b.initializeRequestIDs, providerResponseID)
		}
		if req, ok := b.setTitleRequests[providerResponseID]; ok {
			if len(envelope.Error) == 0 {
				b.setSessionTitleLocked(req.sessionID, parseAcpSetTitleResult(envelope.Result, req.title), b.nextSequence+1)
			}
			delete(b.setTitleRequests, providerResponseID)
		}
		if requestedSessionID, ok := b.sessionSetupRequests[providerResponseID]; ok {
			resultSessionID := ""
			succeeded := len(envelope.Error) == 0
			if succeeded && len(envelope.Result) > 0 {
				resultSessionID = acpSessionID(envelope.Result)
				b.confirmChildRootLocked(requestedSessionID)
				b.confirmChildRootLocked(resultSessionID)
				effectiveSessionID := resultSessionID
				if effectiveSessionID == "" && validAcpSessionID(requestedSessionID) {
					effectiveSessionID = requestedSessionID
				}
				if effectiveSessionID != "" {
					if b.state == "stopped" {
						// Preserve both the previous primary session and the
						// late session across teardown so reopening either
						// still waits for this provider to exit.
						b.recordStoppingSessionLocked(b.sessionID)
						b.recordStoppingSessionLocked(effectiveSessionID)
					}
					if effectiveSessionID != b.sessionID {
						b.resumeTaskLocked()
						onSessionChange = b.onSessionChange
						changedSessionID = effectiveSessionID
					}
					b.sessionID = effectiveSessionID
					b.noteSessionOpenLocked(providerResponseID, effectiveSessionID)
					b.observeSessionOptionsSetupLocked(effectiveSessionID, envelope.Result)
					if b.recoveryModeSessionID != "" && (b.recoveryModeSessionID != effectiveSessionID ||
						b.sessionOptions[effectiveSessionID].modeSpec().current != "default") {
						b.recoveryMode = ""
						b.recoveryModeSessionID = ""
					}
					if frame, ok := b.recordSessionSetupLocked(effectiveSessionID, envelope.Result); ok && b.state == "running" {
						sessionSetupFrame = frame
						hasSessionSetup = true
					}
				}
				if b.sessionID != "" {
					b.resumeSessionID = ""
				}
			}
			b.completeHandoffSetupLocked(providerResponseID, resultSessionID, requestedSessionID, succeeded)
			b.completeOrchestratorSetupLocked(providerResponseID, resultSessionID, requestedSessionID, succeeded)
			b.completeCustomInstructionsSetupLocked(providerResponseID, resultSessionID, requestedSessionID, succeeded)
			failedMcpUiEntries = b.completeMcpUiSessionSetupLocked(
				providerResponseID,
				resultSessionID,
				requestedSessionID,
				succeeded,
			)
			b.finishSessionSetupRequestLocked(providerResponseID)
		}
		if optReq, ok := b.sessionOptionRequests[providerResponseID]; ok {
			if b.recoveryModeSessionID != "" && optReq.sessionID == b.recoveryModeSessionID &&
				(optReq.configID == "mode" || optReq.method == "session/set_mode") {
				// A refusal must not be retried as a new permission grant.
				b.recoveryMode = ""
				b.recoveryModeSessionID = ""
			}
			if len(envelope.Error) == 0 {
				if frame, ok := b.applySessionOptionResponseLocked(optReq, envelope.Result); ok && b.state == "running" {
					sessionSetupFrame = frame
					hasSessionSetup = true
				}
			}
			delete(b.sessionOptionRequests, providerResponseID)
		}
		if staged, ok := b.stagedLoadTitles[providerResponseID]; ok {
			if len(envelope.Error) == 0 {
				for sessionID, patch := range staged {
					b.setSessionTitleLocked(sessionID, patch.title, patch.seq)
				}
			}
			delete(b.stagedLoadTitles, providerResponseID)
		}
	}
	if isPrivateResponse {
		b.lastActivity = time.Now()
		privateMessage := acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     eventType,
			BridgeID: b.id,
			Data:     data,
		}
		var detachedClient *acpBridgeClient
		var detachedMcpResponses []json.RawMessage
		if privateClientID != "" {
			if client, ok := b.clients[privateClientID]; ok {
				if !tryEnqueueAcpClient(client, privateMessage) {
					b.removeClientLocked(client, now, true)
					detachedClient = client
					if len(b.clients) == 0 {
						detachedMcpResponses = b.failPendingMcpRequestsLocked()
					}
				}
			}
		}
		b.mu.Unlock()
		if onSessionChange != nil {
			onSessionChange(changedSessionID)
		}
		if hostWaiter != nil {
			hostWaiter <- envelope
		}
		if detachedClient != nil {
			detachedClient.cancel()
		}
		for _, response := range detachedMcpResponses {
			_ = b.queueProviderInput(response, nil)
		}
		return true
	}
	b.nextSequence++
	message := acpWireMessage{
		Version:           acpBridgeProtocolVersion,
		Type:              eventType,
		BridgeID:          b.id,
		Sequence:          b.nextSequence,
		HistoricalChild:   historicalChild,
		childAnnouncement: retainedChild,
		Data:              data,
		State:             state,
		ExitCode:          exitCode,
	}
	if d := b.exitDrain; d != nil && eventType == "state" && state == b.state {
		d.sequence = message.Sequence
	}
	b.supersedeCardCopyLocked(message, card, route)
	b.appendReplayLocked(message, pendingID, route)
	if isStateUpdate && !b.childInLoadLocked(stateUpdate.SessionID) {
		if !b.childSessionLocked(stateUpdate.SessionID) {
			b.push.observeStateUpdateLocked(
				stateUpdate.SessionID,
				stateUpdate.State,
				message.Sequence,
				b.sessionSetupInFlightLocked(stateUpdate.SessionID),
				func(sessionID string) bool {
					return b.subagentsBusyLocked(sessionID, now)
				},
			)
		}
		if turn := b.hostTurns[stateUpdate.SessionID]; turn != nil {
			turn.observeState(stateUpdate)
		}
	}
	b.noteUnkeptOutputLocked(unkeptSession)
	var toolUpdateDenials []json.RawMessage
	var toolUpdateResolvedIDs []json.RawMessage
	if transcriptKind != "" {
		if (transcriptKind == "user_message" || transcriptKind == "user_message_chunk") &&
			!b.childInLoadLocked(transcriptSession) {
			if !b.childSessionLocked(transcriptSession) {
				if messageID := parseAcpUserMessageID(envelope.Params); messageID != "" {
					b.push.observeUserMessageLocked(transcriptSession, messageID, message.Sequence)
				}
			}
		}
		if transcriptKind == "session_info_update" {
			if hasTitle, title := parseAcpSessionInfoTitlePatch(envelope.Params); hasTitle {
				if loadID := b.childLoadIDLocked(transcriptSession); loadID != "" {
					if b.stagedLoadTitles == nil {
						b.stagedLoadTitles = make(map[string]map[string]acpStagedTitle)
					}
					staged := b.stagedLoadTitles[loadID]
					if staged == nil {
						staged = make(map[string]acpStagedTitle)
						b.stagedLoadTitles[loadID] = staged
					}
					if _, exists := staged[transcriptSession]; exists || len(staged) < acpMaxTrackedSessionTitles {
						staged[transcriptSession] = acpStagedTitle{title: title, seq: message.Sequence}
					}
				} else {
					b.setSessionTitleLocked(transcriptSession, title, message.Sequence)
				}
			}
		}
		if !b.childInLoadLocked(transcriptSession) {
			switch transcriptKind {
			case "current_model_update", "current_mode_update", "config_option_update":
				b.observeSessionOptionsUpdateLocked(transcriptSession, transcriptKind, envelope.Params)
				if b.recoveryModeSessionID != "" && b.recoveryModeSessionID == transcriptSession &&
					b.sessionOptions[transcriptSession].modeSpec().current == b.recoveryMode {
					b.recoveryMode = ""
					b.recoveryModeSessionID = ""
				}
				if frame, ok := b.observeSessionSetupUpdateLocked(transcriptSession, transcriptKind, envelope.Params); ok {
					sessionSetupFrame = frame
					hasSessionSetup = true
				}
			case "available_commands_update":
				if frame, ok := b.observeSessionSetupUpdateLocked(transcriptSession, transcriptKind, envelope.Params); ok {
					sessionSetupFrame = frame
					hasSessionSetup = true
				}
			}
		}
		b.appendTranscriptLocked(transcriptKind, transcriptSession, message.Sequence, data)
		if eventType == "output" && !notice &&
			(transcriptKind == "tool_call" || transcriptKind == "tool_call_update" || transcriptKind == "tool_call_content_chunk") {
			b.observeHostToolCallUpdateLocked(transcriptSession, transcriptKind, envelope.Params)
			toolUpdateDenials, toolUpdateResolvedIDs = b.denyProhibitedPendingPermissionsLocked()
		}
		if turn := b.hostTurns[transcriptSession]; turn != nil {
			turn.observe(transcriptKind, data)
		}
	}
	b.lastActivity = time.Now()
	if b.beforePublishVisible != nil {
		b.beforePublishVisible(message)
	}
	message.loadUpdate = len(b.loadingSessions) > 0 && envelope.method == "session/update"
	detached := make([]*acpBridgeClient, 0)
	for _, client := range b.clients {
		frame := message
		if b.passiveForLocked(client, route, pendingID) {
			frame = passiveAcpFrame(message)
		}
		if !tryEnqueueAcpClient(client, frame) ||
			(hasBgSnapshot && client.backgroundWork && !tryEnqueueAcpClient(client, bgSnapshotFrame)) ||
			(hasSessionSetup && client.sessionSetup && !tryEnqueueAcpClient(client, sessionSetupFrame)) {
			detached = append(detached, client)
		}
	}
	// Once every client has the event: detaching one can hand its requests
	// to another, outside the sequence.
	for _, client := range detached {
		b.removeClientLocked(client, now, true)
	}
	detached = append(detached, staleClients...)
	var detachedMcpResponses []json.RawMessage
	if len(detached) > 0 && len(b.clients) == 0 {
		detachedMcpResponses = b.failPendingMcpRequestsLocked()
	}
	b.mu.Unlock()
	if onSessionChange != nil {
		onSessionChange(changedSessionID)
	}
	for _, entry := range failedMcpUiEntries {
		entry.close()
	}
	if hostWaiter != nil {
		hostWaiter <- envelope
	}
	if hostRelay != nil {
		hostRelay(acpHostRelayFrame{envelope: envelope, data: data, cancelled: cancelledID, approving: hostApprove})
	}
	if hostReplayLoad != "" {
		if child := b.handoffChildStartedBy(transcriptSession, data); child != "" {
			b.replayHostChild(hostReplayLoad, child)
		}
	}
	if loadFinished {
		b.handoffLoadFinished(loadedSession)
	}
	if hostApprove {
		// Answering writes to the provider, which must never block the
		// reader of its output.
		go b.hostApprovePermission(envelope)
	}
	for _, client := range detached {
		client.cancel()
	}
	for _, response := range detachedMcpResponses {
		if errors.Is(b.queueProviderInput(response, nil), errAcpProviderInputFull) {
			return false
		}
	}
	if len(toolUpdateDenials) > 0 && !b.flushHostPermissionDenials(toolUpdateDenials, toolUpdateResolvedIDs) {
		return false
	}
	if cancelResponse != nil {
		// Never block the provider-output reader on provider stdin: a provider
		// blocked writing output while its input pipe is full would deadlock.
		// A provider that keeps cancelling without reading fills the queue
		// and fails.
		if errors.Is(b.queueProviderInput(cancelResponse, nil), errAcpProviderInputFull) {
			return false
		}
	}
	return true
}

// tryEnqueueAcpClient queues message for the client's writer. It reports false,
// with nothing queued, when the client is gone or too far behind. The size of
// one frame never counts against it: only what already waits does.
func tryEnqueueAcpClient(client *acpBridgeClient, message acpWireMessage) bool {
	select {
	case <-client.done:
		return false
	default:
	}
	// Counted first: the writer may take the frame, and take its bytes off
	// again, before the send below has returned.
	size := message.queueCost()
	if client.queuedBytes.Add(size)-size < acpClientLiveQueueMaxBytes {
		select {
		case <-client.done:
		case client.send <- message:
			return true
		default:
		}
	}
	client.queuedBytes.Add(-size)
	return false
}

func (b *acpBridge) failProviderProtocol() {
	b.mu.Lock()
	var drain *acpExitDrain
	if b.state == "running" {
		drain = b.startDrainLocked("protocol_error")
		b.lastActivity = time.Now()
	}
	b.mu.Unlock()
	b.publish("state", nil, "protocol_error", nil)
	b.finishDrain("protocol_error", drain)
	b.closeProviderInput()
	b.stopProviderProcess()
}

func (b *acpBridge) appendReplayLocked(
	message acpWireMessage,
	pendingID string,
	route acpEventRoute,
) {
	size := len(message.Data) + acpReplayEventOverheadBytes
	b.replay = append(b.replay, acpReplayEvent{
		message:       message,
		bytes:         size,
		pendingID:     pendingID,
		clientRequest: pendingID != "",
		route:         route,
	})
	b.replayBytes += size
	if pendingID != "" {
		b.pendingReplayEvents++
		b.pendingReplayBytes += size
	}
	b.trimReplayLocked()
}

func (b *acpBridge) trimReplayLocked() {
	if len(b.replay) <= acpReplayMaxEvents &&
		(b.replayBytes <= acpReplayMaxBytes || len(b.replay) <= 1) {
		return
	}
	// An attach writer still draining a snapshot of the array reads it
	// without the lock, so evicted slots are left intact and compaction goes
	// to a fresh array until it finishes.
	shared := b.replayReaders > 0
	for len(b.replay) > acpReplayMaxEvents ||
		(b.replayBytes > acpReplayMaxBytes && len(b.replay) > 1) {
		if b.replay[0].pendingID != "" {
			break
		}
		b.replayBytes -= b.replay[0].bytes
		if !shared {
			b.replay[0] = acpReplayEvent{}
		}
		b.replay = b.replay[1:]
	}
	if len(b.replay) <= acpReplayMaxEvents &&
		(b.replayBytes <= acpReplayMaxBytes || len(b.replay) <= 1) {
		return
	}
	remainingEvents := len(b.replay)
	retained := b.replay
	if shared {
		retained = make([]acpReplayEvent, len(b.replay))
	}
	kept := 0
	for _, event := range b.replay {
		// Leave room for streaming appends before another pinned compaction.
		overLimit := remainingEvents > acpReplayMaxEvents*7/8 ||
			(b.replayBytes > acpReplayMaxBytes*7/8 && remainingEvents > 1)
		// Unresolved provider requests must survive detachment verbatim.
		if overLimit && event.pendingID == "" {
			remainingEvents--
			b.replayBytes -= event.bytes
			continue
		}
		retained[kept] = event
		kept++
	}
	// Reuse the event array without retaining evicted payloads in its tail.
	clear(retained[kept:])
	b.replay = retained[:kept]
}

func (b *acpBridge) releasePendingReplayLocked(id string) {
	for index := range b.replay {
		if b.replay[index].pendingID == id {
			b.pendingReplayEvents--
			b.pendingReplayBytes -= b.replay[index].bytes
			b.replay[index].pendingID = ""
		}
	}
	b.trimReplayLocked()
}

func (b *acpBridge) releaseAllPendingReplayLocked() {
	for index := range b.replay {
		if b.replay[index].pendingID == "" {
			continue
		}
		b.replay[index].pendingID = ""
	}
	b.pendingReplayEvents = 0
	b.pendingReplayBytes = 0
	b.trimReplayLocked()
}

func (b *acpBridge) handleConnection(conn net.Conn) {
	defer conn.Close()
	if err := conn.SetReadDeadline(time.Now().Add(socketTimeout)); err != nil {
		return
	}
	reader := bufio.NewReader(conn)
	first, err := readAcpWireFrame(reader)
	if err != nil {
		return
	}
	if err := conn.SetReadDeadline(time.Time{}); err != nil {
		return
	}
	if first.Type == "command" {
		b.handleCommand(conn, first)
		return
	}
	if first.Type == mcpProxyHelloFrameType {
		b.handleMcpProxyConnection(conn, reader, first)
		return
	}
	if first.Type == handoffHelloFrameType {
		b.handleHandoffConnection(conn, reader, first)
		return
	}
	if first.Type == acpOpenURLFrameType {
		b.handleOpenURLConnection(conn, first)
		return
	}
	if first.Type != "hello" || first.Version != acpBridgeProtocolVersion ||
		(first.BridgeID != "" && first.BridgeID != b.id) {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "unsupported ACP bridge protocol",
		})
		return
	}
	b.handleAttach(conn, reader, first)
}

func (b *acpBridge) handleCommand(conn net.Conn, message acpWireMessage) {
	switch message.Command {
	case "status":
		if message.UntilEnded {
			b.waitEnded(conn, acpStatusHold)
		}
		info := b.snapshot()
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "status",
			Bridge:  &info,
		})
	case "gc":
		if b.shouldIdleShutdown(time.Now()) {
			b.stop()
		}
	case acpPushDeliveredCommand:
		b.handlePushDeliveredCommand(conn, message)
	case acpOrchestratorTranscriptCommand:
		b.handleOrchestratorTranscriptCommand(conn, message)
	case acpOrchestratorPromptCommand:
		b.handleOrchestratorPromptCommand(conn, message)
	case acpOrchestratorCancelCommand:
		b.handleOrchestratorCancelCommand(conn, message)
	case acpOrchestratorConfigureCommand:
		b.handleOrchestratorConfigureCommand(conn, message)
	case acpOrchestratorInitSessionCommand:
		b.handleOrchestratorInitSessionCommand(conn, message)
	case acpOrchestratorWatchCommand:
		b.handleOrchestratorWatchCommand(conn, message)
	case acpOrchestratorSessionScopeCommand:
		b.handleOrchestratorSessionScopeCommand(conn, message)
	case acpOrchestratorResolveScopeCommand:
		b.handleOrchestratorResolveScopeCommand(conn, message)
	case orchestratorSetPolicyCommand, orchestratorReloadPolicyCommand:
		b.handleOrchestratorSetPolicyCommand(conn, message)
	case acpExpectClientCommand:
		answer := "stopping"
		if b.expectClient() {
			answer = "expecting"
		}
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     answer,
			BridgeID: b.id,
		})
	case "stop":
		if message.Unattached && !b.claimUnattachedStop() {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version:  acpBridgeProtocolVersion,
				Type:     "in_use",
				BridgeID: b.id,
			})
			return
		}
		// Mark stopped, close provider stdin, and detach clients before
		// acknowledging so callers that do not wait for the provider's
		// SIGTERM grace period immediately observe a stopped bridge.
		b.beginStop()
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version:      acpBridgeProtocolVersion,
			Type:         "stopping",
			BridgeID:     b.id,
			Capabilities: []string{acpAsyncStopCapability},
		})
		_ = conn.Close()
		b.stop()
	case "task-context":
		b.handleTaskContext(conn, message)
	case "stop-settled":
		b.handleIdleStop(conn, message.SessionID, &message.Sequence)
	case "stop-if-idle":
		b.handleIdleStop(conn, message.SessionID, nil)
	default:
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "unknown ACP bridge command",
		})
	}
}

func (b *acpBridge) handleAttach(
	conn net.Conn,
	reader *bufio.Reader,
	hello acpWireMessage,
) {
	clientID, err := newAcpBridgeID()
	if err != nil {
		return
	}
	lease := acpLeaseRequestFromHello(hello)
	now := b.clock()
	client := &acpBridgeClient{
		id:             clientID,
		conn:           conn,
		send:           make(chan acpWireMessage, acpClientLiveQueueCapacity),
		done:           make(chan struct{}),
		room:           make(chan struct{}, 1),
		label:          lease.label,
		token:          lease.token,
		leaseAware:     lease.aware,
		shared:         lease.shared,
		sharedQueue:    lease.shared && slices.Contains(hello.Capabilities, acpSharedQueueCapability),
		backgroundWork: slices.Contains(hello.Capabilities, acpBackgroundWorkCapability),
		openURLAware:   slices.Contains(hello.Capabilities, acpOpenURLCapability),
		sessionSetup:   slices.Contains(hello.Capabilities, acpSessionSetupCapability),
		latePictures:   slices.Contains(hello.Capabilities, acpLatePicturesCapability),
		lastSeen:       now,
		displaced:      make(chan struct{}),
	}
	b.mu.Lock()
	// A recovered provider accepts settings from one device before the
	// first load. Join as soon as that load starts, so another device can
	// answer any permissions the load itself raises.
	setupBusy := false
	if b.recoverySetup != nil && client.shared {
		deadline := time.Now().Add(5 * time.Second)
		for b.recoverySetup != nil && b.state == "running" && b.sharesInputLocked(client) &&
			!b.wouldClaimWriterOnAttachLocked(client, lease, now) {
			owner := b.clients[b.writerClientID]
			if owner == nil || time.Now().After(deadline) {
				// A slow setup stays with its owner. Return the usual
				// read-only lease response within the handshake deadline.
				setupBusy = true
				break
			}
			ready := b.recoverySetup
			b.mu.Unlock()
			select {
			case <-ready:
			case <-owner.done:
			case <-time.After(time.Until(deadline)):
			}
			b.mu.Lock()
			now = b.clock()
			client.lastSeen = now
		}
	}
	// A connection accepted before stop may not send its hello until afterward.
	// Pair registration with stop's state transition under the same lock.
	if b.state == "stopped" {
		b.mu.Unlock()
		return
	}
	// A device that went silent does not stand between this one and the
	// chat, or keep what it was serving.
	disconnect := b.reapStaleSharedLocked(now, client)
	var displaced *acpBridgeClient
	freshAttachRequired := b.resumeNeedsFreshAttachLocked(hello, lease)
	wouldSend := !setupBusy && !freshAttachRequired &&
		(b.wouldClaimWriterOnAttachLocked(client, lease, now) || b.sharesInputLocked(client))
	if wouldSend && hello.OrchestratorMcp != nil {
		if err := b.applyOrchestratorMcpPolicyLocked(*hello.OrchestratorMcp, hello.McpUnverified); err != nil {
			var detachedMcpResponses []json.RawMessage
			if len(disconnect) > 0 && len(b.clients) == 0 {
				detachedMcpResponses = b.failPendingMcpRequestsLocked()
			}
			b.mu.Unlock()
			if !*hello.OrchestratorMcp {
				b.stopOrchestratorWatches()
			}
			for _, old := range disconnect {
				old.cancel()
			}
			for _, response := range detachedMcpResponses {
				_ = b.queueProviderInput(response, nil)
			}
			b.flushSettled()
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   fmt.Sprintf("failed to update orchestrator MCP policy: %v", err),
			})
			return
		}
	}
	if !setupBusy && !freshAttachRequired {
		displaced = b.claimWriterOnAttachLocked(client, lease, now)
	}
	canSend := b.writerClientID == clientID ||
		(!setupBusy && !freshAttachRequired && b.sharesInputLocked(client))
	b.lastActivity = time.Now()
	if !canSend && lease.aware {
		snapshot := b.snapshotLocked()
		probe := acpWireMessage{
			Version:      acpBridgeProtocolVersion,
			Type:         "hello",
			BridgeID:     b.id,
			ClientID:     clientID,
			Bridge:       &snapshot,
			Capabilities: b.capabilities(),
			Writer:       b.lastWriterInfoLocked(now),
			// Read after any displacement above, which records the
			// same process's old connection.
			PreviousAcceptedInputs: b.previousAcceptedInputsLocked(lease),
		}
		linger := b.leaseLingerDuration()
		var detachedMcpResponses []json.RawMessage
		if len(disconnect) > 0 && len(b.clients) == 0 {
			// The device that went silent was the last one attached, and
			// this one is not staying.
			detachedMcpResponses = b.failPendingMcpRequestsLocked()
		}
		b.mu.Unlock()
		for _, old := range disconnect {
			old.cancel()
		}
		for _, response := range detachedMcpResponses {
			_ = b.queueProviderInput(response, nil)
		}
		b.flushSettled()
		answerLeaseProbe(conn, reader, probe, linger)
		return
	}
	if displaced != nil {
		if old := b.displaceWriterLocked(displaced, client); old != nil {
			disconnect = append(disconnect, old)
		}
	}
	switch {
	case client.shared:
		disconnect = append(disconnect, b.dropEarlierConnectionsLocked(client, now)...)
		client.sessions = boundedAcpDeclaredSessions(hello.Sessions)
		if b.writerClientID == clientID {
			if len(b.clients) == 0 {
				// The only device here serves everything at once; nothing
				// waits for one that left.
				clear(b.detached)
			}
			b.settleLostRequestsLocked(client, now, true, hello.LastAck)
		}
	case b.writerClientID == clientID:
		// It expects to be the only writer.
		disconnect = append(disconnect, b.displaceSharedLocked(client)...)
		b.settleLostRequestsLocked(client, now, true, hello.LastAck)
	}
	replay := b.replay
	retainedFrom := b.nextSequence + 1
	if len(replay) > 0 {
		retainedFrom = replay[0].message.Sequence
	}
	snapshot := b.snapshotLocked()
	snapshot.ClientCount++
	replayIncomplete := hello.LastAck+1 < retainedFrom ||
		replayHasGap(replay, hello.LastAck, b.nextSequence)
	replayMode := replayModeForAttach(
		hello,
		b.replayBytes,
		replayIncomplete,
		replayContainsClientRequest(replay),
	)
	pendingOnly := replayMode == "pending"
	takesTranscript := pendingOnly && slices.Contains(hello.Capabilities, "transcript_tail")
	primed := []acpWireMessage{{
		Version:      acpBridgeProtocolVersion,
		Type:         "hello",
		BridgeID:     b.id,
		ClientID:     clientID,
		CanSend:      canSend,
		Bridge:       &snapshot,
		ReplayMode:   replayMode,
		Capabilities: b.capabilities(),
		OpenSessions: b.openSessionsLocked(),
		// Read after the displacement above, which records the same
		// process's old connection.
		PreviousAcceptedInputs: b.previousAcceptedInputsLocked(lease),
	}}
	if !takesTranscript && (pendingOnly || replayIncomplete || hello.LastAck < b.nextSequence ||
		b.childLiveStateRetainedLocked()) {
		// Unsequenced association snapshots precede the pending RPCs and live
		// output. Repeating an association repeats the child's latest title
		// and description, and carries the latest live state and
		// capabilities, which a client that reconnects lost with the
		// connection, so they go out even to a client that missed nothing.
		// A client that takes the transcript finds them in it instead.
		now := b.clock()
		for _, child := range b.childAssociations {
			if !pendingOnly {
				// It was told when the child started, which can be long.
				child.Update.Prompt = nil
			}
			primed = append(primed, acpWireMessage{Version: acpBridgeProtocolVersion,
				Type: "output", BridgeID: b.id,
				Data: acpChildAnnouncement(b.primedChildLocked(child, now))})
		}
	}
	if b.state == "running" && client.backgroundWork {
		if bgFrame, ok := b.primedBackgroundWorkLocked(now); ok {
			primed = append(primed, bgFrame)
		}
	}
	if pendingOnly {
		// A busy or already-loaded agent may not replay its durable history.
		// Send the conversation since the last load that replayed it through
		// the same atomic baseline as pending requests. Older clients keep
		// pending-only replay.
		var wholeSessions, earlierSessions []string
		if takesTranscript {
			tail := acpWholeTail
			if slices.Contains(hello.Capabilities, acpHistoryPagesCapability) {
				tail, earlierSessions = b.pagedTailLocked()
			}
			primed = b.appendTranscriptTailLocked(primed, tail)
			primed = b.appendLiveChildrenLocked(primed)
			wholeSessions = slices.DeleteFunc(b.wholeSessionsLocked(), func(sessionID string) bool {
				return slices.Contains(earlierSessions, sessionID) || b.hasSpilledLocked(sessionID)
			})
		}
		// Send the authoritative setup snapshot after transcript_tail so
		// earlier retained selector updates cannot overwrite newer values
		// applied via set_config_option / set_model / set_mode responses.
		if b.state == "running" && client.sessionSetup {
			primed = b.appendPrimedSessionSetupsLocked(primed)
		}
		// Preserve unresolved provider requests independently of the tail budget.
		for _, event := range replay {
			if event.pendingID == "" || event.message.Type != "output" {
				continue
			}
			// A claimed answer may still be on its way to the provider, with
			// the replay pin not yet released; that request is not pending.
			if _, pending := b.pendingRequests[event.pendingID]; !pending {
				continue
			}
			// Another device serves it.
			if b.passiveForLocked(client, event.route, event.pendingID) {
				continue
			}
			primed = append(primed, acpWireMessage{
				Version:  acpBridgeProtocolVersion,
				Type:     "pending",
				BridgeID: b.id,
				Data:     event.message.Data,
			})
		}
		// The client commits and ACKs the high-water baseline only after this
		// marker. A disconnect before it causes a new pending-only attach, so no
		// unresolved request can disappear between hello and delivery.
		primed = append(primed, acpWireMessage{
			Version:    acpBridgeProtocolVersion,
			Type:       "replay_end",
			BridgeID:   b.id,
			ReplayMode: "pending",
			// What the view has now needs no session/load.
			WholeSessions:   wholeSessions,
			EarlierSessions: earlierSessions,
		})
	} else {
		if replayIncomplete {
			primed = append(primed, acpWireMessage{
				Version:      acpBridgeProtocolVersion,
				Type:         "overflow",
				BridgeID:     b.id,
				RetainedFrom: retainedFrom,
			})
		}
	}
	client.primed = primed
	if !pendingOnly {
		// The writer reads the retained events straight from this snapshot:
		// publish appends only beyond its length, and trimReplayLocked leaves
		// its array untouched while replayReaders counts it, so nothing is
		// copied under the lock however large the backlog is. Events
		// published from here on reach the client through send, after it.
		client.replay = replay
		client.replayAfter = hello.LastAck
		client.replayPassive = b.replayPassiveLocked(client, replay, hello.LastAck)
		if b.state == "running" && client.sessionSetup {
			client.primedAfterReplay = b.appendPrimedSessionSetupsLocked(nil)
		}
		if replay != nil {
			// writeClientReplay releases the hold only for a non-nil
			// snapshot; an attach before any provider output has nothing
			// to drain and must not pin the replay for the bridge lifetime.
			b.replayReaders++
		}
	}
	if b.beforeClientVisible != nil {
		b.beforeClientVisible()
	}
	if b.recoverySetup != nil && b.writerClientID == clientID {
		b.recoveryOwner = clientID
	}
	b.clients[clientID] = client
	delete(b.detached, client.identity())
	// A device whose place was given up above is editing nothing now. The
	// client is told the queues of the chats its hello named.
	b.releaseLeftQueueHoldsLocked(now)
	client.primed = append(client.primed, b.primedQueuesLocked(client)...)
	b.mu.Unlock()
	if canSend && hello.OrchestratorMcp != nil && !*hello.OrchestratorMcp {
		b.stopOrchestratorWatches()
	}
	for _, old := range disconnect {
		old.cancel()
	}
	b.flushSettled()
	go b.writeClient(client)

	for {
		message, err := readAcpWireFrame(reader)
		if err != nil {
			b.detachClient(clientID)
			return
		}
		b.touchClient(clientID)

		if message.Version != acpBridgeProtocolVersion {
			b.enqueue(client, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   "unsupported ACP bridge protocol",
			})
			continue
		}
		switch message.Type {
		case "ack":
			b.recordAck(clientID, message.Ack)
		case "input":
			if b.clientInputRefused(clientID) {
				b.enqueue(client, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   "ACP provider is unavailable",
				})
				continue
			}
			if !b.clientCanSend(clientID) {
				if len(message.Data) > 0 && len(message.Data) <= acpMaxFrameBytes &&
					json.Valid(message.Data) &&
					b.handleMcpUiReadOnlyClientRequest(client, parseAcpEnvelope(message.Data)) {
					continue
				}
				b.enqueue(client, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   "ACP bridge is attached by another writer",
				})
				continue
			}
			if len(message.Data) == 0 || len(message.Data) > acpMaxFrameBytes ||
				!json.Valid(message.Data) {
				b.enqueue(client, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   "invalid ACP input frame",
				})
				continue
			}
			if b.handleHandoffClientMessage(client, message.Data) ||
				b.handleHandoffChildInput(message.Data) {
				continue
			}
			envelope := parseAcpEnvelope(message.Data)
			if b.handleMcpUiClientRequest(client, message.Data, envelope) {
				continue
			}
			b.observeInitializeMcpUiCapability(envelope)
			if response := b.cachedInitializeResponse(envelope); len(response) > 0 {
				b.publish("output", response, "", nil)
				continue
			}
			switch b.claimClientResponseFrom(client, envelope) {
			case acpClaimCancelled:
				// The provider already received -32800 for this request.
				b.observeClientMessage(envelope)
				continue
			case acpClaimDuplicate:
				// Another client answered first. Leave the request's replay
				// copy alone: if that answer cannot be written, the request
				// becomes pending again and must still be replayable.
				b.noteActivity()
				continue
			case acpClaimForward:
			}
			if err := b.admitPrompt(envelope); err != nil {
				b.refuseClientRequest(client, envelope.ID, err)
				continue
			}
			broadcastAnswer := b.observeSharedInput(client, envelope)
			if err := b.forwardInputFromClient(clientID, message.Data, envelope); err != nil {
				b.withdrawPeerPrompt(client, envelope)
				b.refuseClientInput(client)
				b.enqueue(client, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   "ACP provider is unavailable",
				})
				continue
			}
			b.observeHandoffClientInput(message.Data)
			if broadcastAnswer {
				// The other devices were asked too, and need not answer.
				b.publishNotice(
					acpRequestResolvedNotice(json.RawMessage(acpRequestKey(envelope.ID))),
					acpEventRoute{except: client.identity()},
				)
			}
		case "sessions":
			if client.shared {
				b.declareSessions(client, message.Sessions)
			}
		case "queue":
			b.queueOp(client, message.Data)
		case "history":
			b.historyOp(client, message.Data)
		case "status":
			info := b.snapshot()
			b.enqueue(client, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "status",
				Bridge:  &info,
			})
		default:
			b.enqueue(client, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   "unknown ACP bridge message",
			})
		}
	}
}

// forwardInput sends one input frame on to the provider, tracking its request
// and rewriting a session setup's MCP servers on the way. A frame the provider
// did not take leaves nothing behind.
func (b *acpBridge) forwardInput(data json.RawMessage, envelope acpEnvelope) error {
	return b.forwardInputFromClient("", data, envelope)
}

func (b *acpBridge) forwardHostApproveInput(data json.RawMessage, envelope acpEnvelope) error {
	return b.forwardInputInternal("", data, envelope, true)
}

func (b *acpBridge) forwardInputFromClient(
	clientID string,
	data json.RawMessage,
	envelope acpEnvelope,
) error {
	return b.forwardInputInternal(clientID, data, envelope, false)
}

func (b *acpBridge) forwardInputInternal(
	clientID string,
	data json.RawMessage,
	envelope acpEnvelope,
	isHostApprove bool,
) error {
	if route := b.takeHostRoute(envelope); route != nil {
		// The answer belongs to another bridge's provider.
		route(data)
		b.observeClientMessage(envelope)
		return nil
	}
	providerData := data
	var rollbackMcpServers func()
	requestID, trackedRequest, admissionErr := b.trackClientRequestFromClient(clientID, envelope)
	for giveUp := time.Now().Add(acpRewindLoadWait); errors.Is(admissionErr, errAcpLoadDuringRewind) &&
		time.Now().Before(giveUp); {
		time.Sleep(acpHostIdlePoll)
		requestID, trackedRequest, admissionErr = b.trackClientRequestFromClient(clientID, envelope)
	}
	if admissionErr != nil {
		b.mu.Lock()
		client := b.clients[clientID]
		b.mu.Unlock()
		if client != nil {
			b.refuseClientRequest(client, envelope.ID, admissionErr)
		}
		return nil
	}
	if isAcpSessionSetupMethod(envelope.method) {
		setup, addedOrchestrator := b.injectOrchestratorMcpServerForRequest(
			b.rewriteHandoffMcpServers(data, requestID), envelope.method, requestID,
		)
		providerData, rollbackMcpServers = b.rewriteSessionMcpServers(setup, envelope.method, requestID)
		providerData = b.injectCustomInstructionsForSessionSetup(providerData, envelope.method, requestID, addedOrchestrator)
		if b.claudeLaunch.chromeEnabled() {
			providerData = withClaudeChrome(providerData)
		}
	} else if envelope.method == acpPromptMethod {
		providerData = b.injectCustomInstructionsForPrompt(data, envelope, requestID)
	}
	var permKey string
	var permMeta *acpPendingPermissionMeta
	if len(envelope.ID) > 0 && len(envelope.Method) == 0 {
		key := acpRequestKey(envelope.ID)
		b.mu.Lock()
		if meta, ok := b.pendingPermissions[key]; ok && acpResponseApprovesPermission(envelope.Result, meta.params) {
			copied := meta
			permKey = key
			permMeta = &copied
		}
		b.mu.Unlock()
	}
	if err := b.writeProviderEntry(acpProviderInput{
		data:          providerData,
		permKey:       permKey,
		permMeta:      permMeta,
		isHostApprove: isHostApprove,
	}); err != nil {
		if errors.Is(err, errAcpHostApproveAborted) {
			return nil
		}
		if rollbackMcpServers != nil {
			rollbackMcpServers()
		}
		if trackedRequest {
			b.untrackClientRequest(requestID)
		}
		b.forgetHandoffSetup(requestID)
		b.forgetOrchestratorSetup(requestID)
		b.forgetCustomInstructionsRequest(requestID)
		b.unclaimClientResponse(envelope)
		return err
	}
	b.observeClientMessage(envelope)
	if len(envelope.ID) == 0 && bytes.Contains(data, []byte(acpCancelRequestMethod)) {
		if cancelledID := parseAcpCancelRequestID(data); cancelledID != "" {
			b.mu.Lock()
			delete(b.inFlightAuthRequests, cancelledID)
			b.mu.Unlock()
		}
	}
	return nil
}

// refuseClientRequest answers a request the provider was never sent.
func (b *acpBridge) refuseClientRequest(client *acpBridgeClient, id json.RawMessage, reason error) {
	refusal, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": id,
		"error": map[string]any{"code": -32603, "message": reason.Error()},
	})
	b.publishNotice(refusal, acpEventRoute{only: client.identity()})
}

func parseAcpCancelRequestID(raw json.RawMessage) string {
	var frame struct {
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if json.Unmarshal(raw, &frame) != nil || frame.Method != acpCancelRequestMethod {
		return ""
	}
	var params struct {
		RequestID json.RawMessage `json:"requestId"`
	}
	if json.Unmarshal(frame.Params, &params) != nil || len(params.RequestID) == 0 ||
		string(params.RequestID) == "null" {
		return ""
	}
	return acpRequestKey(params.RequestID)
}

func replayModeForAttach(
	hello acpWireMessage,
	replayBytes int,
	replayIncomplete bool,
	containsClientRequest bool,
) string {
	if hello.LastAck != 0 {
		return ""
	}
	if hello.ReplayMode == "pending" {
		return "pending"
	}
	if hello.ReplayMode != "adaptive" {
		return ""
	}
	// Replaying the buffer from its start shows provider output only: no user
	// prompts, and one more copy of the conversation per earlier load. The
	// transcript tail has neither problem, so a client that takes it gets it.
	if slices.Contains(hello.Capabilities, "transcript_tail") {
		return "pending"
	}
	if replayBytes > acpAdaptiveReplayMaxBytes || replayIncomplete || containsClientRequest {
		return "pending"
	}
	return "direct"
}

func replayContainsClientRequest(replay []acpReplayEvent) bool {
	for _, event := range replay {
		if event.clientRequest {
			return true
		}
	}
	return false
}

func replayHasGap(replay []acpReplayEvent, after uint64, highWater uint64) bool {
	if after >= highWater {
		return false
	}
	expected := after + 1
	for _, event := range replay {
		if event.message.Sequence <= after {
			continue
		}
		if event.message.Sequence != expected {
			return true
		}
		expected++
	}
	return expected != highWater+1
}

// acpDeadlineWriter gives up once its peer stalls for timeout, so it cannot
// block a bridge writer goroutine indefinitely; see writeWhileTaken. The
// deadline is cleared once a write returns: an idle connection has none.
type acpDeadlineWriter struct {
	conn    net.Conn
	timeout time.Duration
	// client, when set, is told when a part of its queue got through.
	client *acpBridgeClient
}

func (w acpDeadlineWriter) Write(p []byte) (int, error) {
	total := 0
	var err error
	for total < len(p) && err == nil {
		var written int
		written, err = writeWhileTaken(w.conn, p[total:min(total+attachWriteChunkBytes, len(p))], w.timeout)
		total += written
		if written > 0 && w.client != nil && w.client.sendsQueue {
			w.client.lastTaken.Store(time.Now().UnixNano())
		}
	}
	_ = w.conn.SetWriteDeadline(time.Time{})
	return total, err
}

func (b *acpBridge) clientWriteTimeoutDuration() time.Duration {
	if b.clientWriteTimeout > 0 {
		return b.clientWriteTimeout
	}
	return clientStallTimeout
}

func (b *acpBridge) writeClient(client *acpBridgeClient) {
	bw := bufio.NewWriterSize(
		acpDeadlineWriter{conn: client.conn, timeout: b.clientWriteTimeoutDuration(), client: client},
		32*1024,
	)
	if !b.writeClientReplay(client, bw) {
		return
	}
	client.sendsQueue = true
	for {
		// Prefer cancellation when both it and a queued message are ready. This
		// avoids retaining a writer goroutine for a disconnected idle client.
		// A lost lease likewise wins over queued output.
		select {
		case <-client.done:
			return
		case <-client.displaced:
			writeLeaseNotice(client)
			return
		default:
		}
		var message acpWireMessage
		select {
		case <-client.done:
			return
		case <-client.displaced:
			writeLeaseNotice(client)
			return
		case message = <-client.send:
			client.noteTaken(message)
		}
		if err := writeAcpWireFrame(bw, message); err != nil {
			b.detachClient(client.id)
			return
		}
		// Coalesce immediately available streaming frames for non-lease clients;
		// lease-aware writers flush per frame so a takeover immediately preempts
		// queued frames instead of delivering frames already buffered in bw.
		displaced := false
		if !client.leaseAware {
			for bw.Buffered() < 32*1024 {
				select {
				case <-client.done:
					return
				case <-client.displaced:
					displaced = true
				default:
				}
				if displaced {
					break
				}
				select {
				case <-client.done:
					return
				case <-client.displaced:
					displaced = true
				case next := <-client.send:
					client.noteTaken(next)
					if err := writeAcpWireFrame(bw, next); err != nil {
						b.detachClient(client.id)
						return
					}
					continue
				default:
				}
				break
			}
		}
		if err := bw.Flush(); err != nil {
			b.detachClient(client.id)
			return
		}
		if displaced {
			writeLeaseNotice(client)
			return
		}
	}
}

// writeClientReplay writes the attach's primed messages and the retained
// replay snapshot, releasing the snapshot's hold on the event array when done.
// It reports false once the client is cancelled or its connection failed.
func (b *acpBridge) writeClientReplay(client *acpBridgeClient, bw *bufio.Writer) bool {
	replay := client.replay
	client.replay = nil
	if replay != nil {
		defer func() {
			b.mu.Lock()
			b.replayReaders--
			b.mu.Unlock()
		}()
	}
	write := func(message acpWireMessage) bool {
		message = client.withPicturesLate(message)
		select {
		case <-client.done:
			return false
		case <-client.displaced:
			_ = bw.Flush()
			writeLeaseNotice(client)
			return false
		default:
		}
		if err := writeAcpWireFrame(bw, message); err != nil {
			b.detachClient(client.id)
			return false
		}
		return true
	}
	for _, message := range client.primed {
		if !write(message) {
			return false
		}
	}
	client.primed = nil
	for index := range replay {
		if replay[index].message.Sequence <= client.replayAfter {
			continue
		}
		message := replay[index].message
		if _, passive := client.replayPassive[message.Sequence]; passive {
			message = passiveAcpFrame(message)
		}
		if message.childAnnouncement {
			// Its current policy was primed before replay. A past directory
			// patch cannot authorize requests interleaved with replay frames.
			message.HistoricalChild = true
		}
		if !write(message) {
			return false
		}
	}
	for _, message := range client.primedAfterReplay {
		if !write(message) {
			return false
		}
	}
	client.primedAfterReplay = nil
	if err := bw.Flush(); err != nil {
		b.detachClient(client.id)
		return false
	}
	return true
}

func (b *acpBridge) enqueue(client *acpBridgeClient, message acpWireMessage) {
	b.mu.Lock()
	current, attached := b.clients[client.id]
	b.mu.Unlock()
	if !attached || current != client {
		return
	}
	if !tryEnqueueAcpClient(client, message) {
		// A slow SSH client can reconnect and resume from its last ACK.
		b.detachClient(client.id)
	}
}

func (b *acpBridge) detachClient(clientID string) {
	b.mu.Lock()
	client, ok := b.clients[clientID]
	var detachedMcpResponses []json.RawMessage
	if ok {
		b.removeClientLocked(client, b.clock(), true)
		b.lastActivity = time.Now()
		if len(b.clients) == 0 {
			detachedMcpResponses = b.failPendingMcpRequestsLocked()
		}
	}
	b.mu.Unlock()
	if ok {
		client.cancel()
	}
	for _, response := range detachedMcpResponses {
		_ = b.queueProviderInput(response, nil)
	}
	b.flushSettled()
}

func (b *acpBridge) clientCanSend(clientID string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	client, attached := b.clients[clientID]
	if !attached {
		return false
	}
	now := b.clock()
	// A free lease goes to the first client that writes, unless clients
	// sharing the chat are here: one of them is, or is about to be, primary.
	if b.writerClientID == "" && !client.shared && !b.sharedAttachedLocked() {
		b.setWriterLocked(client, now)
	}
	if b.writerClientID != clientID && !b.sharesInputLocked(client) {
		return false
	}
	if b.writerClientID == clientID {
		b.writerLastInput = now
	}
	if !client.shared {
		b.exclusiveInput, b.exclusiveInputSeq = true, b.nextSequence
	}
	client.acceptedInputs++
	return true
}

// clientInputRefused reports whether clientID's connection already failed to
// pass an input frame to the provider.
func (b *acpBridge) clientInputRefused(clientID string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	client := b.clients[clientID]
	return client != nil && client.inputRefused
}

// refuseClientInput takes back the count of the input frame the provider just
// failed to take and refuses the connection's later frames. The client treats
// the failure as fatal for this connection anyway; refusing what follows keeps
// acceptedInputs an exact prefix, so a lease notice can never report a frame
// that failed as delivered.
func (b *acpBridge) refuseClientInput(client *acpBridgeClient) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if client.acceptedInputs > 0 {
		client.acceptedInputs--
	}
	client.inputRefused = true
}

func (b *acpBridge) ackedReplayKeepLimit() int {
	if b.ackedReplayKeepBytes > 0 {
		return b.ackedReplayKeepBytes
	}
	return acpAckedReplayKeepBytes
}

// trimAckedReplayLocked evicts already-acknowledged leading replay events once
// the buffer grows past the recent-resume keep window, so long chats do not
// pin 40 MiB of host RAM while every connected client is caught up.
func (b *acpBridge) trimAckedReplayLocked() {
	keepBytes := b.ackedReplayKeepLimit()
	if b.replayReaders > 0 || b.replayBytes <= keepBytes || len(b.replay) <= 1 || len(b.clients) == 0 {
		return
	}
	var minAck uint64
	for _, client := range b.clients {
		if client.ackedSequence == 0 {
			return
		}
		if minAck == 0 || client.ackedSequence < minAck {
			minAck = client.ackedSequence
		}
	}
	if minAck == 0 {
		return
	}
	evicted := false
	for b.replayBytes > keepBytes && len(b.replay) > 1 {
		head := b.replay[0]
		if head.pendingID != "" || head.message.Sequence == 0 || head.message.Sequence > minAck {
			break
		}
		b.replayBytes -= head.bytes
		b.replay[0] = acpReplayEvent{}
		b.replay = b.replay[1:]
		evicted = true
	}
	if evicted && cap(b.replay) > 64 && len(b.replay)*4 < cap(b.replay) {
		compacted := make([]acpReplayEvent, len(b.replay))
		copy(compacted, b.replay)
		b.replay = compacted
	}
}

func (b *acpBridge) recordAck(clientID string, sequence uint64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if client, ok := b.clients[clientID]; ok && sequence <= b.nextSequence {
		b.lastActivity = time.Now()
		if sequence > client.ackedSequence {
			client.ackedSequence = sequence
			if d := b.exitDrain; d != nil && d.sequence != 0 && sequence >= d.sequence {
				select {
				case d.wake <- struct{}{}:
				default:
				}
			}
			b.trimAckedReplayLocked()
		}
	}
}

// writeProvider writes one frame to the provider's stdin, in order behind any
// queued frame, and returns the result.
func (b *acpBridge) writeProvider(data json.RawMessage) error {
	return b.writeProviderEntry(acpProviderInput{data: data})
}

func (b *acpBridge) writeProviderEntry(entry acpProviderInput) error {
	done := make(chan error, 1)
	entry.done = done
	if err := b.queueProviderInputEntry(entry); err != nil {
		return err
	}
	return <-done
}

// queueProviderInput queues data for the provider's stdin and starts the
// writer if it is idle. done, when set, receives the write's result.
func (b *acpBridge) queueProviderInput(data json.RawMessage, done chan<- error) error {
	return b.queueProviderInputEntry(acpProviderInput{data: data, done: done})
}

func (b *acpBridge) queueProviderInputEntry(entry acpProviderInput) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.stdin == nil {
		return errAcpProviderInputClosed
	}
	if len(b.providerInput) >= acpProviderInputMaxFrames ||
		b.providerInputBytes+len(entry.data)+1 > acpProviderInputMaxBytes {
		return errAcpProviderInputFull
	}
	b.providerInput = append(b.providerInput, entry)
	b.providerInputBytes += len(entry.data) + 1
	if !b.providerInputWriting {
		b.providerInputWriting = true
		go b.writeProviderInput()
	}
	return nil
}

// writeProviderInput is the provider's single stdin writer. It writes the
// queued frames in order and exits once the queue is empty.
func (b *acpBridge) writeProviderInput() {
	for {
		b.mu.Lock()
		if len(b.providerInput) == 0 {
			b.providerInputWriting = false
			b.mu.Unlock()
			return
		}
		frame := b.providerInput[0]
		b.providerInput[0] = acpProviderInput{}
		b.providerInput = b.providerInput[1:]
		b.providerInputBytes -= len(frame.data) + 1
		stdin := b.stdin
		var resolvedNoticeID json.RawMessage
		var reRelay func(acpHostRelayFrame)
		var reRelayData json.RawMessage
		abortedHostApprove := false
		if frame.permMeta != nil {
			decision := b.hostPermissionDecisionForSessionLocked(frame.permMeta.sessionID, frame.permMeta.params)
			if decision == acpHostPermissionDeny {
				// Policy downgraded to readOnly (or a tool_call_update marked
				// the call unsafe) while this approval sat queued. Replace it
				// with a host denial before writing to stdin.
				delete(b.pendingPermissions, frame.permKey)
				delete(b.claimedRequests, frame.permKey)
				b.rememberCancelledRequestLocked(frame.permKey)
				if denyResp := buildAcpHostDenyPermissionResponse(acpEnvelope{
					ID:     frame.permMeta.rawID,
					Params: frame.permMeta.params,
				}); denyResp != nil {
					frame.data = denyResp
					resolvedNoticeID = frame.permMeta.rawID
				} else {
					frame.data = nil
				}
			} else if frame.isHostApprove && decision != acpHostPermissionApprove {
				// Policy downgraded from YOLO while this host auto-approval sat
				// queued. Restore the request to pending for the user and
				// re-relay to any parent host relay that skipped it while
				// approving was true.
				delete(b.claimedRequests, frame.permKey)
				if _, cancelled := b.cancelledRequests[frame.permKey]; !cancelled && b.state == "running" {
					b.pendingRequests[frame.permKey] = struct{}{}
					if b.pendingPermissions == nil {
						b.pendingPermissions = map[string]acpPendingPermissionMeta{}
					}
					b.pendingPermissions[frame.permKey] = *frame.permMeta
					reRelay = b.hostRelay
					reRelayData = slices.Clone(frame.permMeta.rawData)
				}
				abortedHostApprove = true
				frame.data = nil
			}
		}
		b.mu.Unlock()
		if resolvedNoticeID != nil {
			b.publishNotice(acpRequestResolvedNotice(resolvedNoticeID), acpEventRoute{})
		}
		if reRelay != nil && len(reRelayData) > 0 {
			// Dispatch asynchronously so relayRequest (which can call
			// handoffRefuseRequest back into this bridge's providerInput
			// queue) can never deadlock the sole stdin writer goroutine.
			go reRelay(acpHostRelayFrame{
				envelope: parseAcpEnvelope(reRelayData),
				data:     reRelayData,
			})
		}
		var err error
		switch {
		case abortedHostApprove:
			err = errAcpHostApproveAborted
		case len(frame.data) == 0:
			err = nil
		case stdin == nil:
			err = errAcpProviderInputClosed
		default:
			if _, err = stdin.Write(frame.data); err == nil {
				_, err = stdin.Write([]byte{'\n'})
			}
		}
		if frame.done != nil {
			frame.done <- err
		}
	}
}

func (b *acpBridge) snapshot() acpBridgeInfo {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.snapshotLocked()
}

func (b *acpBridge) snapshotLocked() acpBridgeInfo {
	now := b.clock()
	// A held turn also ends when its last working child goes quiet.
	b.settleHeldTurnsLocked(now)
	b.releaseStaleRewindsLocked()
	info := acpBridgeInfo{
		TaskTracked:      b.taskTracked,
		TaskInput:        b.taskInput,
		ID:               b.id,
		ProviderID:       b.providerID,
		SessionID:        b.sessionID,
		OpenSessionIDs:   b.openSessionIDsLocked(),
		RecoveryPending:  b.recoveredChat && b.resumeSessionID != "" && b.sessionID == "",
		HandoffChild:     b.handoffParent != "",
		SessionTitle:     b.sessionTitleLocked(),
		Cwd:              b.cwd,
		Provider:         b.provider,
		PermissionPolicy: b.hostPermissionPolicyForSessionLocked(b.sessionID),
		CommandHash:      b.commandHash,
		State:            b.state,
		DrainingExit:     b.exitDrain != nil,
		ClientCount:      len(b.clients),
		PendingRequest:   len(b.pendingRequests),
		InFlightTurn:     len(b.inFlightTurns) + len(b.push.activeTurns),
		LastActivity:     b.lastActivity.Unix(),
		StartedAt:        b.startedAt.Unix(),
		NextSequence:     b.nextSequence,
		Writer:           b.writerInfoLocked(now),
		ActiveChildren:   b.activeSubagentCountLocked(now),

		InFlightSessionRefs: b.inFlightSessionRefsLocked(),
		WorkingSessionRefs:  b.push.workingSessionRefsLocked(),

		PermissionRequests: b.push.permissionRequests,
		InputRequests:      b.push.inputRequests,
		CompletedTurns:     b.push.completedTurns,
	}
	pending := b.push.pendingAttentionLocked(b.pendingRequests)
	info.PendingPermission, info.PendingInput = pending.permission, pending.input
	info.OldestPendingPermission, info.OldestPendingInput = pending.oldestPermission.generation, pending.oldestInput.generation
	info.OldestPendingIDs = pending.oldestIDs()
	info.PermissionSessionRef, info.InputSessionRef = pending.oldestPermission.sessionRef, pending.oldestInput.sessionRef
	info.CompletedSessionRef, info.CompletedSessionSince = b.push.completedSessionRef, b.push.completedSessionSince
	info.PushDelivered = b.push.deliveredSnapshotLocked()
	if info.RecoveryPending {
		info.RecoveryMode = recoveryAcpMode(b.providerID, info.PermissionPolicy, b.recoveryMode)
	} else {
		info.RecoveryMode = b.interruptedRecoveryModeLocked()
	}
	return info
}

func (b *acpBridge) shouldIdleShutdown(now time.Time) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.releaseStaleRewindsLocked()
	return len(b.clients) == 0 && len(b.pendingRequests) == 0 &&
		len(b.inFlightTurns) == 0 && len(b.push.activeTurns) == 0 && b.activeSubagentCountLocked(now) == 0 &&
		now.Sub(b.lastActivity) >= acpIdleTimeout
}

func (b *acpBridge) hasKnownSessionLocked(sessionID string) bool {
	if sessionID == "" {
		return true
	}
	if b.sessionID == sessionID {
		return true
	}
	if b.sessionSetups != nil && b.sessionSetups[sessionID] != nil {
		return true
	}
	if b.sessionTitles != nil && b.sessionTitles[sessionID] != "" {
		return true
	}
	if b.sessionOptions != nil {
		if _, ok := b.sessionOptions[sessionID]; ok {
			return true
		}
	}
	return b.sessionID == "" && len(b.sessionSetups) == 0 && len(b.sessionTitles) == 0
}

func (b *acpBridge) busyReasonLocked(now time.Time) string {
	b.settleHeldTurnsLocked(now)
	b.releaseStaleRewindsLocked()
	if len(b.inFlightTurns) > 0 || len(b.push.activeTurns) > 0 {
		return "native ACP chat is still responding"
	}
	for _, queue := range b.queues {
		if queue != nil && len(queue.prompts) > 0 {
			return "native ACP chat has queued messages waiting to send"
		}
	}
	pending := b.push.pendingAttentionLocked(b.pendingRequests)
	if pending.permission > 0 || pending.input > 0 {
		return "native ACP chat has pending approvals or input requests"
	}
	if len(b.pendingRequests) > 0 ||
		len(b.claimedRequests) > 0 ||
		len(b.inFlightAuthRequests) > 0 ||
		len(b.sessionSetupRequests) > 0 {
		return "native ACP chat has requests in progress"
	}
	if len(b.providerInput) > 0 || b.providerInputWriting {
		return "native ACP chat is sending input"
	}
	if b.activeSubagentCountLocked(now) > 0 {
		return "native ACP chat has active subagents running"
	}
	return ""
}

func (b *acpBridge) handleIdleStop(conn net.Conn, requestedSessionID string, taskInput *uint64) {
	b.mu.Lock()
	// Native chats can be visible while the shared terminal is hidden.
	// Check attachment under the same lock as the stop decision.
	if taskInput != nil && (!b.taskTracked || b.taskInput != *taskInput || requestedSessionID != b.sessionID ||
		b.hasOrExpectsClientLocked() || len(b.openSessions) > 1 || b.taskPendingLocked()) {
		b.mu.Unlock()
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion, Type: "error", Error: "conversation is no longer settled",
		})
		return
	}
	if b.state != "running" {
		b.mu.Unlock()
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "stopping",
			BridgeID: b.id,
		})
		return
	}
	if trimmed := strings.TrimSpace(requestedSessionID); trimmed != "" && !b.hasKnownSessionLocked(trimmed) {
		b.mu.Unlock()
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "selected ACP session does not belong to this native window",
		})
		return
	}
	if reason := b.busyReasonLocked(b.clock()); reason != "" {
		b.mu.Unlock()
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   reason,
		})
		return
	}
	// Mark stopped and detach stdin before releasing b.mu so no concurrent
	// client or orchestrator prompt can queue new provider input between the
	// idle check and shutdown.
	b.snapshotStoppingSessionsLocked()
	b.endLocked("stopped")
	b.lastActivity = time.Now()
	stdin := b.stdin
	b.stdin = nil
	b.mu.Unlock()
	if stdin != nil {
		_ = stdin.Close()
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "stopping",
		BridgeID: b.id,
	})
	b.stop()
}

func (b *acpBridge) hasOrExpectsClientLocked() bool {
	return len(b.clients) > 0 || b.clock().Before(b.expectedClientUntil)
}

// claimUnattachedStop reports whether no client is attached or about to be,
// and if so marks the bridge stopped at once: a client that attaches before
// stop has run finds a bridge that is stopping, not an agent about to be
// taken from it, and a start is no longer answered with this bridge.
func (b *acpBridge) claimUnattachedStop() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.hasOrExpectsClientLocked() {
		return false
	}
	b.snapshotStoppingSessionsLocked()
	b.endLocked("stopped")
	return true
}

// expectClient notes that a start is being answered with this bridge, whose
// client has yet to attach, and reports whether the bridge still runs. Until
// that client could have attached, a stop that spares an attached client
// spares the bridge too.
func (b *acpBridge) expectClient() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.state != "running" {
		return false
	}
	b.expectedClientUntil = b.clock().Add(acpExpectedClientGrace)
	return true
}

// beginStop performs the non-blocking half of shutdown: marking the bridge
// stopped, recording its open sessions for claimAcpSessionStart, detaching
// clients, stopping orchestrator watches, and closing provider stdin.
func (b *acpBridge) beginStop() {
	b.beginStopOnce.Do(func() {
		b.mu.Lock()
		b.snapshotStoppingSessionsLocked()
		b.endLocked("stopped")
		b.lastActivity = time.Now()
		clients := make([]*acpBridgeClient, 0, len(b.clients))
		for _, client := range b.clients {
			clients = append(clients, client)
		}
		b.clients = map[string]*acpBridgeClient{}
		b.mu.Unlock()
		b.closeProviderInput()
		// Re-snapshot after closing provider input so any already-admitted
		// request that registered a session setup target before stdin closed
		// is present in stopping status before shutdown is acknowledged.
		b.mu.Lock()
		b.snapshotStoppingSessionsLocked()
		b.mu.Unlock()
		b.stopOrchestratorWatches()
		for _, client := range clients {
			client.cancel()
		}
	})
}

func (b *acpBridge) stop() {
	b.beginStop()
	b.stopOnce.Do(func() {
		b.stopProviderProcess()
		b.cleanupBrowserShims()
		b.closeSpills()
		close(b.done)
	})
}

// closeProviderInput closes stdin, which interrupts a blocked write, and fails
// every frame still queued behind it.
func (b *acpBridge) closeProviderInput() {
	b.mu.Lock()
	stdin := b.stdin
	b.stdin = nil
	queued := b.providerInput
	b.providerInput = nil
	b.providerInputBytes = 0
	b.mu.Unlock()
	if stdin != nil {
		_ = stdin.Close()
	}
	for _, frame := range queued {
		if frame.done != nil {
			frame.done <- errAcpProviderInputClosed
		}
	}
}

func acpSocketPath(id string) (string, error) {
	if !validAcpBridgeID(id) {
		return "", errors.New("invalid bridge ID")
	}
	dir, err := runtimeDirectory()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "monkeymux-acp-"+id+".sock"), nil
}

func dialAcpBridge(id string) (net.Conn, error) {
	return dialAcpBridgeContext(context.Background(), id)
}

func dialAcpBridgeContext(ctx context.Context, id string) (net.Conn, error) {
	path, err := acpSocketPath(id)
	if err != nil {
		return nil, err
	}
	dialer := net.Dialer{Timeout: acpRequestTimeout}
	return dialer.DialContext(ctx, "unix", path)
}

func acpBridgeStatusContext(ctx context.Context, id string) (acpBridgeInfo, error) {
	conn, err := dialAcpBridgeContext(ctx, id)
	if err != nil {
		return acpBridgeInfo{}, err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	timeout := acpRequestTimeout
	if deadline, ok := ctx.Deadline(); ok {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return acpBridgeInfo{}, context.DeadlineExceeded
		}
		if remaining < timeout {
			timeout = remaining
		}
	}
	return acpBridgeStatusFromConnWithTimeout(conn, timeout)
}

func listAcpBridgeIDs() ([]string, error) {
	dir, err := runtimeDirectory()
	if err != nil {
		return nil, err
	}
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	ids := make([]string, 0)
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasPrefix(name, "monkeymux-acp-") ||
			!strings.HasSuffix(name, ".sock") {
			continue
		}
		id := strings.TrimSuffix(strings.TrimPrefix(name, "monkeymux-acp-"), ".sock")
		if validAcpBridgeID(id) {
			ids = append(ids, id)
		}
	}
	slices.Sort(ids)
	return ids, nil
}

func acpBridgeStatus(id string) (acpBridgeInfo, error) {
	conn, err := dialAcpBridge(id)
	if err != nil {
		return acpBridgeInfo{}, err
	}
	defer conn.Close()
	return acpBridgeStatusFromConn(conn)
}

func acpBridgeStatusFromConn(conn net.Conn) (acpBridgeInfo, error) {
	return acpBridgeStatusFromConnWithTimeout(conn, acpRequestTimeout)
}

func acpBridgeStatusFromConnWithTimeout(conn net.Conn, timeout time.Duration) (acpBridgeInfo, error) {
	return acpBridgeRequestStatus(conn, timeout, false)
}

func acpBridgeRequestStatus(conn net.Conn, timeout time.Duration, untilEnded bool) (acpBridgeInfo, error) {
	if err := conn.SetDeadline(time.Now().Add(timeout)); err != nil {
		return acpBridgeInfo{}, err
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:    acpBridgeProtocolVersion,
		Type:       "command",
		Command:    "status",
		UntilEnded: untilEnded,
	}); err != nil {
		return acpBridgeInfo{}, err
	}
	message, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil {
		return acpBridgeInfo{}, fmt.Errorf("invalid status response: %w", err)
	}
	if message.Type != "status" || message.Version != acpBridgeProtocolVersion || message.Bridge == nil {
		return acpBridgeInfo{}, &protocolFrameError{errors.New("invalid status response")}
	}
	return *message.Bridge, nil
}

func gcAcpArtifacts(runDir string) {
	gcAcpArtifactsWithSocketIdentity(runDir, socketFileIdentity)
}

func gcAcpArtifactsWithSocketIdentity(runDir string, identify func(string) (socketIdentity, error)) {
	entries, err := os.ReadDir(runDir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		name := entry.Name()
		rest, ok := strings.CutPrefix(name, "monkeymux-acp-")
		if !ok {
			continue
		}
		if id, ok := strings.CutSuffix(rest, acpBridgeLifetimeSuffix); ok {
			// A lifetime file nobody holds, without its socket, is what a
			// bridge that crashed left once its socket went. One beside a
			// socket is judged with that socket below.
			socket := filepath.Join(runDir, "monkeymux-acp-"+id+".sock")
			if _, err := os.Lstat(socket); validAcpBridgeID(id) &&
				errors.Is(err, os.ErrNotExist) &&
				probeAcpBridgeLifetime(socket) == acpBridgeLifetimeFree {
				_ = os.Remove(filepath.Join(runDir, name))
			}
			continue
		}
		if id, ok := strings.CutSuffix(rest, acpBrowserDirSuffix); ok {
			dirPath := filepath.Join(runDir, name)
			socket := filepath.Join(runDir, "monkeymux-acp-"+id+".sock")
			if _, err := os.Lstat(socket); validAcpBridgeID(id) && errors.Is(err, os.ErrNotExist) {
				switch probeAcpBridgeLifetime(socket) {
				case acpBridgeLifetimeFree:
					_ = os.RemoveAll(dirPath)
				case acpBridgeLifetimeAbsent:
					if info, statErr := os.Stat(dirPath); statErr == nil &&
						time.Since(info.ModTime()) >= time.Minute {
						_ = os.RemoveAll(dirPath)
					}
				}
			}
			continue
		}
		id, ok := strings.CutSuffix(rest, ".sock")
		if !ok {
			continue
		}
		path := filepath.Join(runDir, name)
		if !validAcpBridgeID(id) {
			_ = os.Remove(path)
			continue
		}
		identity, _ := identify(path)
		conn, err := dialAcpBridge(id)
		if err != nil {
			if !isStaleUnixSocketError(err) {
				continue
			}
			switch probeAcpBridgeLifetime(path) {
			case acpBridgeLifetimeFree:
				removeSocketPathIfUnchanged(path, identity)
				_ = os.Remove(acpBridgeLifetimePath(path))
				_ = os.RemoveAll(acpBridgeBrowserDirForSocket(path))
			case acpBridgeLifetimeAbsent:
				removeSocketPathIfUnchanged(path, identity)
				_ = os.RemoveAll(acpBridgeBrowserDirForSocket(path))
			}
			// A held lifetime lock is a live bridge whose accept queue is
			// full; an unknown one proves nothing. Keep the socket either way.
			continue
		}
		_ = conn.SetDeadline(time.Now().Add(acpRequestTimeout))
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "command",
			Command: "gc",
		})
		_ = conn.Close()
	}
}

func readAcpWireFrame(reader *bufio.Reader) (acpWireMessage, error) {
	line, err := readBoundedAcpLine(reader)
	if err != nil {
		return acpWireMessage{}, err
	}
	if len(line) == 0 {
		return acpWireMessage{}, &protocolFrameError{errors.New("empty ACP bridge frame")}
	}
	var message acpWireMessage
	if err := json.Unmarshal(line, &message); err != nil {
		return acpWireMessage{}, &protocolFrameError{err}
	}
	return message, nil
}

// marshalAcpWireFrame encodes message as compact NDJSON without HTML-escaping
// `<`, `>`, or `&`, matching the control-channel encoder and avoiding 6x bloat
// on code, diffs, and markup streamed through the bridge.
func marshalAcpWireFrame(message acpWireMessage) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(message); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// acpWireFrameFits reports whether message stays within the wire limit once
// written. With HTML escaping disabled, only U+2028 and U+2029 double in size,
// so data under a quarter of the limit always fits and only larger frames are
// encoded to check.
func acpWireFrameFits(message acpWireMessage) bool {
	if len(message.Data) < acpMaxFrameBytes/4 {
		return true
	}
	data, err := marshalAcpWireFrame(message)
	return err == nil && len(data) <= acpMaxFrameBytes
}

func writeAcpWireFrame(writer io.Writer, message acpWireMessage) error {
	data, err := marshalAcpWireFrame(message)
	if err != nil {
		return err
	}
	if len(data) > acpMaxFrameBytes {
		return errors.New("ACP bridge frame exceeds limit")
	}
	_, err = writer.Write(data)
	return err
}

func printAcpJSON(message acpWireMessage) {
	_ = writeAcpWireFrame(os.Stdout, message)
}
