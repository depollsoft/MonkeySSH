package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"iter"
	"net"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode"
	"unicode/utf16"
	"unicode/utf8"

	"golang.org/x/term"
)

// muxPty is the terminal endpoint of a running window's child process. On POSIX
// systems it wraps the pty master file; on Windows it wraps a ConPTY.
type muxPty interface {
	Read(p []byte) (int, error)
	Write(p []byte) (int, error)
	Close() error
	// Resize sets the pseudo terminal size in character cells.
	Resize(cols int, rows int) error
}

// pixelSizedPty is a pty that can report a pixel size along with its grid
// (the ws_xpixel and ws_ypixel of TIOCSWINSZ). Programs such as Copilot CLI
// read it to size inline images. ConPTY has no pixel size.
type pixelSizedPty interface {
	ResizePixels(cols int, rows int, widthPx int, heightPx int) error
}

// maxCellPixelSize bounds the cell size a client may report. Real terminals
// draw cells tens of pixels wide; anything larger is a bad reading.
const maxCellPixelSize = 1024

// validCellPixelSize reports whether width x height is a usable cell size.
func validCellPixelSize(width int, height int) bool {
	return width > 0 && height > 0 &&
		width <= maxCellPixelSize && height <= maxCellPixelSize
}

// muxProcess is the child process attached to a window's pty.
type muxProcess interface {
	// Pid returns the process identifier, or 0 when it is unavailable.
	Pid() int
	// Wait blocks until the process exits.
	Wait() error
	// Hangup asks the process (group) to terminate, as if the controlling
	// terminal went away (SIGHUP on POSIX).
	Hangup()
	// Kill terminates the process group immediately. The caller must own the
	// process exclusively and must not call Wait until Kill returns.
	Kill()
}

const (
	monkeyMuxVersion                  = "0.1.415"
	defaultColumns                    = 80
	defaultRows                       = 24
	maxTitleBytes                     = 160
	controlMaxFrameBytes              = 1024 * 1024
	piSessionMetadataRecordLimitBytes = 1024 * 1024
	piSessionHeaderScanLimitBytes     = 1024 * 1024
	piSessionActivityMatchTolerance   = 15 * time.Second
	agentSessionStartTolerance        = 2 * time.Second
	oscBufferLimitBytes               = 4096
	processMetadataInterval           = 500 * time.Millisecond
	processCommandRecheckInterval     = 5 * time.Second
	detachedProcessMetadataInterval   = 5 * time.Second
	agentSessionTitleRefreshInterval  = 2 * time.Second
	runCommandOutputMaxBytes          = 8 * 1024 * 1024
	runCommandStreamChunkMaxBytes     = 64 * 1024
	runCommandTimeout                 = 20 * time.Second
	maxRunCommandTimeout              = 120 * time.Second
	runCommandOptionsCapability       = "run-command-options-v1"
	runCommandStreamCapability        = "run-command-stream-v1"
	runCommandWindowsRawCmdCapability = "run-command-windows-raw-cmd-v1"
	windowRestartCapability           = "window-restart"
	windowPromoteDemoteCapability     = "window-promote-demote-v1"
	socketTimeout                     = 2 * time.Second
	attachWriteTimeout                = time.Second
	attachTransitionTimeout           = 3 * time.Second
	terminalResponseMaxOutstanding    = 64
	// terminalResponseMaxUndelivered bounds the replies owed to queries a
	// reporting client has read but its terminal has not been written yet.
	terminalResponseMaxUndelivered   = 4096
	attachWriteChunkBytes            = 32 * 1024
	terminalResponseFocusGrace       = 2 * time.Second
	focusInputCarryDelay             = 75 * time.Millisecond
	bracketedPasteStartCarryDelay    = 20 * time.Millisecond
	foregroundRedrawResizeDelay      = 40 * time.Millisecond
	foregroundRedrawForwardingPause  = foregroundRedrawResizeDelay + 80*time.Millisecond
	foregroundRedrawBufferLimitBytes = 512 * 1024
	// windowActivityUpdateInterval paces updates that only refresh a window's
	// activity time. The app shows a window as running until 15 seconds after
	// it, so the last one of a busy spell is always sent.
	windowActivityUpdateInterval      = 5 * time.Second
	windowHistoryLimitBytes           = 128 * 1024
	windowFullReplayHistoryLimitBytes = 512 * 1024
	windowReplayLimitBytes            = 32 * 1024
	csiBufferLimitBytes               = 64
	pendingTerminalQueryLimitBytes    = 512
	terminalResponseCarryLimitBytes   = 64 * 1024
	themeHintLimitBytes               = 1024
	capabilityHintLimitBytes          = 1024
	restoreFileMode                   = 0o600
	restoreSchemaVersion              = 1
	attachWriteQueueLimitBytes        = 16 * 1024 * 1024
	// ensureServer serializes attach/create for a session and retries dials so a
	// transient socket blip cannot steal the path from a live server and replace
	// a multi-window workspace with a fresh single auto-connect window.
	ensureServerDialAttempts  = 8
	ensureServerDialInterval  = 50 * time.Millisecond
	ensureServerLockTimeout   = 5 * time.Second
	ensureServerLockRetryWait = 50 * time.Millisecond
	// How often a contended session lock re-checks whether its holder died, and
	// how many times a freed lock may be claimed before the wait deadline wins.
	sessionLockStaleCheckInterval = 250 * time.Millisecond
	ensureServerLockClearRetries  = 8
	// How long a reclaim waits for another helper's takeover guard. A live
	// reclaim holds it for microseconds, so a short wait almost always ends
	// with the guard free and the file either gone or live.
	takeoverGuardWaitAttempts = 20
	takeoverGuardWaitInterval = 5 * time.Millisecond
	// How long removing a session file waits out another helper's read of it.
	// A read holds the file open for microseconds; see removePIDFileIfUnchanged.
	pidFileRemoveRetryAttempts = 50
	pidFileRemoveRetryInterval = 2 * time.Millisecond
	// How long a session file that cannot be parsed at all must sit untouched
	// before it is treated as abandoned. Kept well under the lock timeout so a
	// waiter can still reclaim it, and well over the gap between creating a
	// lock file and writing the pid into it.
	abandonedPIDFileAge = 2 * time.Second
	// How far a process may appear to have started after the session file that
	// names it before the two are treated as different processes. Only a few
	// seconds of skew is plausible between a file timestamp and an operating
	// system's start time, and a small window means a pid would have to be
	// recycled almost immediately to be mistaken for its previous holder.
	pidRecordStartSlack = 5 * time.Second
	// How many times ownership is re-resolved when a reclaim loses a race with
	// another helper installing its own record.
	pidRecordResolveAttempts = 3
	// Cap on how much of a session file is read before it is called invalid.
	pidFileReadLimitBytes = 4096
	// How long an upgrade snapshot must sit unused before gc reclaims it.
	abandonedRestoreFileAge = time.Hour
	// How long an upgrade waits for the outgoing helper to leave its pid
	// behind. Dial failure is not enough: the old process can still be in
	// close() and later unlink the replacement's freshly rebound socket.
	serverExitWaitTimeout = windowWatcherShutdownTimeout + time.Second
	// A forced stop gets a separate, short exit confirmation. Keep the first
	// wait long enough for the outgoing helper's graceful window teardown.
	serverForcedExitWaitTimeout = time.Second
	// How often a live server checks that its socket path still names the
	// inode it is accepting on. An upgrade that unlinked by path leaves the
	// replacement listening on an orphaned inode; republishing heals that.
	socketRepublishInterval = 250 * time.Millisecond
	sessionPIDFileMode      = 0o600
	sessionLockFileMode     = 0o600
	// Per-window Kitty image retention, used to survive history eviction across
	// reattaches and to back placeholder cells the foreground app re-emits.
	// Sized for genuinely image-heavy windows (e.g. an agent CLI rendering many
	// screenshots); the byte cap is the binding limit and is per window, so peak
	// server memory is this times the number of image-heavy windows.
	maxRetainedKittyImages       = 128
	maxRetainedKittyImageNumbers = maxRetainedKittyImages
	maxRetainedKittyImageBytes   = 64 * 1024 * 1024
	// Initial attach/window-switch replay must stay small enough for a phone to
	// parse before SSH/terminal readiness deadlines. Long agent sessions can
	// retain dozens of screenshots; eagerly replaying the former 8 MiB budget
	// made the whole connection appear timed out. Replay only the newest likely-
	// visible roots here. Placeholder-driven missing-image requests repair other
	// visible images after the terminal is already connected.
	maxReplayedKittyImages     = 4
	maxReplayedKittyImageBytes = 2 * 1024 * 1024
	// On-demand repair and multipart capture retain the larger budget so an
	// ordinary screenshot above 2 MiB is not dropped or permanently blank; only
	// the synchronous initial replay is constrained to the attach-safe budget.
	maxKittyImageRepairBytes     = 8 * 1024 * 1024
	maxKittyGraphicsPendingBytes = maxKittyImageRepairBytes
	// maxNotificationOscPayloadBytes bounds a single captured OSC payload.
	// Client notification fields cap at 1 KiB each, so this comfortably
	// holds title, body, and Kitty metadata while keeping per-window
	// pending state small.
	maxNotificationOscPayloadBytes = 2048
	// maxNotificationOscComplete bounds terminated payloads retained per
	// observe call so long-lived scanners stay bounded.
	maxNotificationOscComplete = 16
	// maxPendingWindowOscNotifications bounds unacknowledged background
	// desktop notifications retained per window; oldest is dropped first.
	maxPendingWindowOscNotifications = 8
)

const terminalParserResetSequence = "\x1b\\"

const terminalCharacterSetResetSequence = "\x0f\x1b(B\x1b)B"

// MonkeySSH-private DEC mode: parse a redraw normally but repaint only on reset.
const terminalSynchronizedOutputBegin = "\x1b[?9002h"

const terminalSynchronizedOutputEnd = "\x1b[?9002l"

const terminalScreenClearSequence = "\x1b[H\x1b[2J\x1b[3J"

const terminalAllScreensClearSequence = terminalScreenClearSequence + "\x1b[?1049h" + terminalScreenClearSequence + "\x1b[?1049l" + terminalScreenClearSequence

// monkeyMuxReplayWindowOSC tags each window replay, before its prefix, with
// the window it paints as "window=<server instance>:<window id>". The app
// keeps the tag its terminal last received and deletes its physical image
// placements only when a replay names another window: a reopen of a window
// whose program owns the screen keeps the images the program placed, and a
// change to another window, wherever it was started, drops the old one's.
// Other terminals ignore the unknown OSC.
const monkeyMuxReplayWindowOSC = "7502"

// monkeyMuxServerInstance tells this server's window ids from those of a
// server started later, which reuses them for other windows.
var monkeyMuxServerInstance = newMonkeyMuxServerInstance()

func newMonkeyMuxServerInstance() string {
	var b [6]byte
	if _, err := rand.Read(b[:]); err != nil {
		return strconv.FormatInt(time.Now().UnixNano(), 36)
	}
	return hex.EncodeToString(b[:])
}

func windowReplayTag(window *muxWindow) string {
	return "\x1b]" + monkeyMuxReplayWindowOSC + ";window=" + monkeyMuxServerInstance + ":" + window.id + "\x1b\\"
}

// stripWindowReplayTags drops every replay tag from captured history: a tag
// replayed later would name the old server's window, and a ConPTY replay
// starts with a synchronized-output mode before its tag.
func stripWindowReplayTags(history []byte) []byte {
	tag := []byte("\x1b]" + monkeyMuxReplayWindowOSC + ";")
	if !bytes.Contains(history, tag) {
		return history
	}
	out := make([]byte, 0, len(history))
	for {
		start := bytes.Index(history, tag)
		if start < 0 {
			return append(out, history...)
		}
		end := bytes.Index(history[start:], []byte("\x1b\\"))
		if end < 0 {
			return append(out, history...)
		}
		out = append(out, history[:start]...)
		history = history[start+end+2:]
	}
}

// processMetadataTimeout bounds each external probe for process and agent
// session metadata (ps, lsof, sqlite3). A probe that runs out reads as
// nothing found. Tests raise it: their probes run on loaded machines and
// under the race detector, where a cold process launch can take longer.
var processMetadataTimeout = 500 * time.Millisecond

const activeWindowReplayPrefix = terminalParserResetSequence + "\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1004l\x1b[?1007l\x1b[?2004l\x1b[?5522l\x1b[?2031l\x1b[?67l\x1b[?5l\x1b[?12l\x1b[?1047l\x1b[?1049l\x1b[?1l\x1b[?6l\x1b[?7h\x1b[?2027h\x1b[4l\x1b>\x1b[r" + terminalCharacterSetResetSequence + "\x1b[0m" + terminalAllScreensClearSequence

var (
	preReplayPrivateModes = []string{
		"1047",
		"1049",
		"6",
		"7",
		"2027",
		"1",
		"1000",
		"1002",
		"1003",
		"1006",
		"1004",
		"1007",
		"2004",
		"5522",
		"2031",
		"67",
		"5",
		"12",
	}
	postReplayPrivateModes = []string{
		"7",
		"2027",
		"1",
		"1000",
		"1002",
		"1003",
		"1006",
		"1004",
		"1007",
		"2004",
		"5522",
		"2031",
		"67",
		"5",
		"12",
	}
	// alternateScreenReplayPrivateModes are replayed as a group ahead of
	// every other mode: entering the alternate screen with 1049 saves the
	// cursor, origin mode included, which must be the state the main screen
	// frame staged (RenderMainScreen) rather than the mode the window has now.
	alternateScreenReplayPrivateModes = []string{"1047", "1049"}
	groupedReplayPrivateModes         = [][]string{
		{"1000", "1002", "1003"},
	}
	// conPtySwallowedThemeQueryKeys are the theme-query keys whose queries
	// ConPTY consumes inside conhost instead of forwarding out of the pty.
	conPtySwallowedThemeQueryKeys = []string{"10", "11"}
	trackedPrivateModes           = map[string]struct{}{
		"1":    {},
		"6":    {},
		"7":    {},
		"1000": {},
		"1002": {},
		"1003": {},
		"1004": {},
		"1006": {},
		"1007": {},
		"1047": {},
		"1049": {},
		"2004": {},
		"2027": {},
		"2031": {},
		"67":   {},
		"5":    {},
		"12":   {},
		"5522": {},
	}
)

var capabilities = []string{
	"attach",
	"attach-command",
	"control-json-v1",
	"direct-pass-through",
	"posix-pty",
	"window-list",
	"window-create",
	"window-select",
	"window-close",
	"active-context",
	"inject-input",
	"inject-input-bracketed-paste",
	"run-command",
	"client-scoped-run-command",
	"focus-hint",
	"theme-hint",
	"terminal-capability-hint",
	"shutdown",
	"attach-update-policy",
	"attach-state",
	"multi-client-attach",
	"tmux-prefix-keys",
	"client-scoped-resize",
	"client-focus",
	"client-viewport-clipping",
	"image-replay-ack",
	"upgrade-restore-v1",
	"acp-bridge-v1",
	"acp-bridge-replay-v1",
	"acp-bridge-control-start-v1",
	"acp-window-v1",
	"view-acp-window",
	"native-acp-upgrade-handoff-v1",
	"push-v1",
	"client-visibility",
	attachPaceCapability,
	"active-window-replay",
	attachOutputDeliveryCapability,
	acpControlStreamCapability,
	runCommandOptionsCapability,
	runCommandStreamCapability,
	runCommandWindowsRawCmdCapability,
	orchestratorMcpCapability,
	windowRestartCapability,
	windowLayoutCapability,
	windowPromoteDemoteCapability,
	windowArtifactsCapability,
}

var (
	errRunCommandCanceled           = errors.New("command canceled")
	errRunCommandClientClosed       = errors.New("control client closed")
	errRunCommandOutputLimit        = errors.New("command output limit exceeded")
	errRunCommandTimeout            = errors.New("command timed out")
	errServerClosed                 = errors.New("server is closed")
	errSessionAlreadyExists         = errors.New("workspace already exists")
	errServerUpdateNoSnapshot       = errors.New("MonkeyMux update could not snapshot the running workspace; the existing helper was kept")
	errServerUpdateNativeAcpHandoff = errors.New("MonkeyMux update could not preserve the running native agent windows; the existing helper was kept")
	errServerUpdateStillAlive       = errors.New("MonkeyMux update could not stop the running workspace; the existing helper was kept")
)

var stopNativeAcpBridgeForWindow = requestAcpBridgeStopAndWait
var beginStopNativeAcpBridgeForWindow = requestAcpBridgeStopBegin

var nativeAcpWindowArguments = func(bridgeID string) ([]string, error) {
	exe, err := helperExecutable()
	if err != nil {
		return nil, err
	}
	return []string{exe, "acp", "wait", bridgeID}, nil
}

var simulateForegroundResize = func(window *muxWindow, width int, height int) {
	if window == nil || window.pty == nil || width <= 0 || height <= 0 {
		return
	}
	generation := window.resizeGeneration.Add(1)
	temporaryWidth, temporaryHeight, ok := foregroundRedrawTemporarySize(
		width,
		height,
	)
	if ok {
		window.resizePtyIfCurrent(
			generation,
			temporaryWidth,
			temporaryHeight,
		)
		// Leave the PTY at a temporary size long enough for TUIs that ignore
		// same-size SIGWINCH events to observe a real resize before restoring.
		time.AfterFunc(foregroundRedrawResizeDelay, func() {
			window.resizePtyIfCurrent(generation, width, height)
		})
		return
	}
	window.resizePtyIfCurrent(generation, width, height)
}

// deliverForegroundGeometry gives a window's foreground app this geometry and
// makes sure it notices.
//
// A genuine size change is its own redraw notification, so it is applied
// directly. Manufacturing a temporary size on top of it would make the app lay
// out and emit an entire frame for a geometry that never existed, which the
// client paints before the real one replaces it. Only when the size is already
// current is there nothing for the app to notice, and the synthetic size is
// then the sole way left to ask for a repaint.
var deliverForegroundGeometry = func(
	window *muxWindow,
	width int,
	height int,
) {
	if window == nil || window.pty == nil || width <= 0 || height <= 0 {
		return
	}
	if !window.ptySizeIs(width, height) {
		window.resizePty(width, height)
		window.recordScreenGeometryLocked(width, height)
		return
	}
	simulateForegroundResize(window, width, height)
}

func foregroundRedrawTemporarySize(width int, height int) (int, int, bool) {
	if width <= 0 || height <= 0 {
		return 0, 0, false
	}
	if prefersVerticalForegroundRedrawResize {
		if height > 1 {
			return width, height - 1, true
		}
		if width > 1 {
			return width - 1, height, true
		}
		return 2, 1, true
	}
	if width > 1 {
		return width - 1, height, true
	}
	if height > 1 {
		return width, height - 1, true
	}
	return 2, 1, true
}

func shouldSimulateForegroundRedraw(
	forceRedraw bool,
	syntheticRedraw bool,
	dimensionsChanged bool,
	supportsExplicitResizeSignal bool,
) bool {
	return syntheticRedraw ||
		(forceRedraw && !dimensionsChanged && !supportsExplicitResizeSignal)
}

func (w *muxWindow) resizePty(width int, height int) {
	if w == nil || w.pty == nil || width <= 0 || height <= 0 {
		return
	}
	w.resizeGeneration.Add(1)
	w.ptyResizeMu.Lock()
	if err := w.resizePtyGridLocked(width, height); err == nil {
		w.ptyWidth = width
		w.ptyHeight = height
	}
	w.ptyResizeMu.Unlock()
}

// resizePtyGridLocked sizes the pty to width x height cells and, when the
// window knows its cell size, the pixels those cells cover. ptyResizeMu must
// be held.
func (w *muxWindow) resizePtyGridLocked(width int, height int) error {
	if validCellPixelSize(w.cellWidthPx, w.cellHeightPx) {
		if sized, ok := w.pty.(pixelSizedPty); ok {
			return sized.ResizePixels(
				width,
				height,
				width*w.cellWidthPx,
				height*w.cellHeightPx,
			)
		}
	}
	return w.pty.Resize(width, height)
}

// setCellPixelSize records the cell size the pty reports from its next
// resize on. It reports whether the size changed.
func (w *muxWindow) setCellPixelSize(width int, height int) bool {
	if w == nil {
		return false
	}
	w.ptyResizeMu.Lock()
	defer w.ptyResizeMu.Unlock()
	if w.cellWidthPx == width && w.cellHeightPx == height {
		return false
	}
	w.cellWidthPx, w.cellHeightPx = width, height
	return true
}

// reportCellPixelSize gives the pty's current grid again with the window's
// cell size, so the foreground program sees the new pixel size. It leaves the
// resize generation alone: a redraw dance in flight still restores its size.
func (w *muxWindow) reportCellPixelSize() {
	if w == nil || w.pty == nil {
		return
	}
	w.ptyResizeMu.Lock()
	defer w.ptyResizeMu.Unlock()
	if w.closedPty == w.pty || w.ptyWidth <= 0 || w.ptyHeight <= 0 {
		return
	}
	_ = w.resizePtyGridLocked(w.ptyWidth, w.ptyHeight)
}

// ptySizeIs reports whether the PTY already holds this geometry, so callers can
// tell a genuine resize (which notifies the foreground app by itself) apart
// from a repeat that the app would ignore.
func (w *muxWindow) ptySizeIs(width int, height int) bool {
	if w == nil {
		return false
	}
	w.ptyResizeMu.Lock()
	defer w.ptyResizeMu.Unlock()
	return w.ptyWidth == width && w.ptyHeight == height
}

func (w *muxWindow) resizePtyIfCurrent(
	generation uint64,
	width int,
	height int,
) {
	if w == nil || w.pty == nil || width <= 0 || height <= 0 {
		return
	}
	w.ptyResizeMu.Lock()
	defer w.ptyResizeMu.Unlock()
	if w.resizeGeneration.Load() != generation {
		return
	}
	if err := w.resizePtyGridLocked(width, height); err == nil {
		w.ptyWidth = width
		w.ptyHeight = height
	}
}

// closePty closes ptyFile once. The Windows exit drain closes the pseudo
// console while the window is still registered and retirement closes it
// again, so a second close of the same handle is a no-op.
func (w *muxWindow) closePty(ptyFile muxPty) error {
	if w == nil || ptyFile == nil {
		return nil
	}
	w.resizeGeneration.Add(1)
	w.ptyResizeMu.Lock()
	defer w.ptyResizeMu.Unlock()
	if w.closedPty == ptyFile {
		return nil
	}
	w.closedPty = ptyFile
	return ptyFile.Close()
}

// restoreRedrawFollowUpDelays are the delays after a restored foreground-redraw
// window first becomes visible at which we re-issue a forced redraw. A window
// restored from an upgrade snapshot relaunches its foreground process (for an
// agent, something like `claude --resume`), and that process can take a while
// to start listening for SIGWINCH. The immediate synthetic resize can therefore
// land before the process is ready, leaving the pane blank until the user
// manually resizes. Re-issuing the redraw a few times catches the process once
// it is up without waiting on a human.
var restoreRedrawFollowUpDelays = []time.Duration{
	250 * time.Millisecond,
	750 * time.Millisecond,
	1750 * time.Millisecond,
}

// scheduleRestoreRedraw runs a restore redraw follow-up after the given delay.
// It is a package variable so tests can invoke the action synchronously.
var scheduleRestoreRedraw = func(delay time.Duration, action func()) {
	time.AfterFunc(delay, action)
}

const (
	serverUpdatePolicyPrompt = "prompt"
	serverUpdatePolicyNever  = "never"
	serverUpdatePolicyAlways = "always"
	serverUpdatePolicyForce  = "force"
)

var (
	leadingCdCommandPattern     = regexp.MustCompile(`^cd\s+(?:"[^"]*"|'[^']*'|\S+)\s*&&\s*`)
	leadingEnvPattern           = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*=(?:"(?:[^"\\]|\\.)*"|'[^']*'|\S+)\s+`)
	restoreFileNamePattern      = regexp.MustCompile(`^monkeymux-restore-[a-f0-9]{24}-[0-9]+\.json$`)
	initialEnvFileNamePattern   = regexp.MustCompile(`^monkeymux-env-[a-f0-9]{24}-[0-9]+\.json$`)
	codexSessionIDPattern       = regexp.MustCompile(`(?i)([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})`)
	piSessionDirArgumentPattern = regexp.MustCompile(`(?:^|\s)--session-dir(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))`)
	safePiSessionIDPattern      = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$`)
)

type controlMessage struct {
	TaskReport *taskReport `json:"taskReport,omitempty"`
	TaskInput  uint64      `json:"taskInput,omitempty"`

	Role           string   `json:"role,omitempty"`
	ID             string   `json:"id,omitempty"`
	Type           string   `json:"type,omitempty"`
	Session        string   `json:"session,omitempty"`
	ClientID       string   `json:"clientId,omitempty"`
	WindowID       string   `json:"windowId,omitempty"`
	WindowIndex    *int     `json:"windowIndex,omitempty"`
	Name           string   `json:"name,omitempty"`
	Cwd            string   `json:"cwd,omitempty"`
	Command        string   `json:"command,omitempty"`
	RestoreCommand string   `json:"restoreCommand,omitempty"`
	KeepRecovery   bool     `json:"keepRecovery,omitempty"`
	ProviderID     string   `json:"providerId,omitempty"`
	Provider       string   `json:"provider,omitempty"`
	Args           []string `json:"args,omitempty"`
	Data           string   `json:"data,omitempty"`
	BracketedPaste bool     `json:"bracketedPaste,omitempty"`
	// CapabilityHint carries the attaching client's static terminal capability
	// replies (see capabilityHintResponseMap) so the daemon can answer device
	// attribute/XTVERSION probes for windows the client is not showing.
	CapabilityHint string `json:"capabilityHint,omitempty"`
	Width          int    `json:"width,omitempty"`
	Height         int    `json:"height,omitempty"`
	PixelWidth     int    `json:"pixelWidth,omitempty"`
	PixelHeight    int    `json:"pixelHeight,omitempty"`
	// CellWidth and CellHeight are the client terminal's cell size in pixels,
	// read from its tty, in an attach hello, a resize or a cell_size request.
	// Zero means unknown.
	CellWidth  int `json:"cellWidth,omitempty"`
	CellHeight int `json:"cellHeight,omitempty"`
	// CellToken names one attach connection, in its hello and in its
	// cell_size requests, because a reconnect can reuse a client id while the
	// old attach is still registered.
	CellToken    string `json:"cellToken,omitempty"`
	Redraw       bool   `json:"redraw,omitempty"`
	NoPrefix     bool   `json:"noPrefix,omitempty"`
	ClipViewport bool   `json:"clipViewport,omitempty"`
	// SuppressReplay selects a native ACP placeholder without redrawing it into
	// the attached terminal because the app replaces that viewport natively.
	SuppressReplay bool `json:"suppressReplay,omitempty"`
	// HaveImageSignatures maps a Kitty protocol image id (as a string) to the
	// FNV-1a-32 signature of the base64-decoded payload the client already
	// holds. Sent with select_window so the replay can skip re-transmitting
	// images the client can render from its own cache.
	HaveImageSignatures map[string]uint32 `json:"haveImageSignatures,omitempty"`
	// Cached lets list_windows answer at once with the process metadata the
	// server already has (foreground command, agent, session, version). The
	// refresh runs after the reply and reports what changed as window_updated,
	// so only a client that stays connected may ask for it.
	Cached bool `json:"cached,omitempty"`
	// ImageIDs lists Kitty protocol image ids (as strings) the client is missing
	// for the active window: it has drawn placeholder cells that reference them
	// but never received (or has evicted) their bytes. Sent with request_images
	// so the server can replay exactly those retained transmissions.
	ImageIDs []string `json:"imageIds,omitempty"`
	// Push carries the push_* operation fields (push_notify.go).
	Push *pushControlRequest `json:"push,omitempty"`
	// Hidden is client_visibility's state: true while the client's view of
	// the attached terminal is hidden.
	Hidden bool `json:"hidden,omitempty"`
	// A chat pauses parsing. Unlike a background terminal, it cannot reply.
	ParsingPaused bool `json:"parsingPaused,omitempty"`
	// PaceMs lets the client's output wait up to this long: terminal output in
	// client_visibility (attach_pace.go), chat updates in acp_stream_pace
	// (acp_stream_pace.go). Zero, or an older app, streams it live.
	PaceMs int `json:"paceMs,omitempty"`
	// Away, in client_visibility, tells that the whole app is off screen, and
	// TitlesHidden that it shows no window's title but the active one's.
	Away         bool `json:"away,omitempty"`
	TitlesHidden bool `json:"titlesHidden,omitempty"`
	// AttachToken names one attach connection, in its hello and in the
	// attach_delivered reports its client sends over a control connection of
	// its own; Delivered is how many bytes of that attach's output the
	// client's terminal has been written (attach-output-delivery).
	AttachToken string `json:"attachToken,omitempty"`
	Delivered   uint64 `json:"delivered,omitempty"`
	// Stream names one ACP bridge stream relayed over this control connection
	// (acp-stream-v1); BridgeID is the bridge it opens and Bytes is how much
	// of its output an acp_stream_ack acknowledges.
	Stream   string `json:"stream,omitempty"`
	BridgeID string `json:"bridgeId,omitempty"`
	Bytes    int    `json:"bytes,omitempty"`

	// Stdin, TimeoutMs, and KeepPartialOutput configure run_command
	// (run-command-options-v1). StreamOutput and StdoutOnly enable incremental
	// command_chunk frames (run-command-stream-v1).
	Stdin             string `json:"stdin,omitempty"`
	TimeoutMs         int    `json:"timeoutMs,omitempty"`
	KeepPartialOutput bool   `json:"keepPartialOutput,omitempty"`
	StreamOutput      bool   `json:"streamOutput,omitempty"`
	StdoutOnly        bool   `json:"stdoutOnly,omitempty"`

	// Background keeps the currently active window selected when creating a
	// new window. Env adds or overrides environment entries on create_window.
	Background bool     `json:"background,omitempty"`
	Env        []string `json:"env,omitempty"`

	// Read-window, atomic terminal submission, and orchestrator fields.
	Lines         int    `json:"lines,omitempty"`
	ScreenOnly    bool   `json:"screenOnly,omitempty"`
	Submit        bool   `json:"submit,omitempty"`
	SubmitDelayMs int    `json:"submitDelayMs,omitempty"`
	WindowToken   string `json:"windowToken,omitempty"`
	// Orchestrator marks requests sent by `monkeymux mcp`; OrchestratorMcp
	// explicitly turns workspace orchestrator MCP on or off host-wide;
	// WindowOrchestratorMcp opts a single spawned native ACP window out of
	// receiving the orchestrator MCP server without changing host policy.
	// The launch builder must confirm that no session-store overrides apply.
	NativeAcpDefaultStore bool                 `json:"nativeAcpDefaultStore,omitempty"`
	Orchestrator          bool                 `json:"orchestrator,omitempty"`
	OrchestratorMcp       *bool                `json:"orchestratorMcp,omitempty"`
	WindowOrchestratorMcp *bool                `json:"windowOrchestratorMcp,omitempty"`
	McpUnverified         bool                 `json:"orchestratorMcpUnverified,omitempty"`
	FailedRevoke          *orchestratorMcpDeny `json:"orchestratorFailedRevoke,omitempty"`

	// StartInYoloMode applies YOLO flags when restarting a terminal agent
	// window (window-restart). PermissionPolicy sets the initial ACP bridge
	// permission policy ("readOnly", "ask", "autoAcceptEdits", or "yolo").
	// ReplaceBridgeID swaps an existing native ACP bridge window in place
	// without dropping the workspace window count.
	StartInYoloMode          bool   `json:"startInYoloMode,omitempty"`
	StartInReadOnlyMode      bool   `json:"startInReadOnlyMode,omitempty"`
	PermissionPolicy         string `json:"permissionPolicy,omitempty"`
	ReadOnlyAutoApproveReads bool   `json:"readOnlyAutoApproveReads,omitempty"`
	ReplaceBridgeID          string `json:"replaceBridgeId,omitempty"`
	// ResumeSessionID names the session a start_acp_bridge is for, so two
	// clients do not each start an agent for it; see acp_session_claim.go.
	ResumeSessionID string `json:"resumeSessionId,omitempty"`

	// Pinned and BeforeWindowID configure pin_window and move_window
	// (window-layout-v1).
	Pinned         *bool            `json:"pinned,omitempty"`
	BeforeWindowID nullableWindowID `json:"beforeWindowId,omitzero"`

	// AgentTool and AgentSessionID optionally override or clarify the target
	// CLI agent and session ID on demote_acp_window_to_terminal
	// (window-promote-demote-v1).
	AgentTool      string `json:"agentTool,omitempty"`
	AgentSessionID string `json:"agentSessionId,omitempty"`

	// Artifact, ArtifactURL, ArtifactPath, ArtifactPinned, and
	// ArtifactPlacement configure report_artifact and remove_artifact
	// (window-artifacts-v1).
	Artifact          *windowLinkedArtifact `json:"artifact,omitempty"`
	ArtifactURL       string                `json:"artifactUrl,omitempty"`
	ArtifactPath      string                `json:"artifactPath,omitempty"`
	ArtifactPinned    *bool                 `json:"artifactPinned,omitempty"`
	ArtifactPlacement string                `json:"artifactPlacement,omitempty"`

	// WorktreePath, WorktreeAction, and SessionScope report, update, remove,
	// or clear active git worktrees for a window via set_window_worktree.
	WorktreePath   string `json:"worktreePath,omitempty"`
	WorktreeAction string `json:"worktreeAction,omitempty"`
	SessionScope   string `json:"sessionScope,omitempty"`
}

type controlResponse struct {
	TaskInput uint64 `json:"taskInput,omitempty"`

	ID                 string                 `json:"id,omitempty"`
	Type               string                 `json:"type"`
	Status             string                 `json:"status,omitempty"`
	Error              string                 `json:"error,omitempty"`
	Version            string                 `json:"version,omitempty"`
	Session            string                 `json:"session,omitempty"`
	ServerID           string                 `json:"serverId,omitempty"`
	Capabilities       []string               `json:"capabilities,omitempty"`
	OrderRevision      uint64                 `json:"orderRevision,omitempty"`
	StateRevision      uint64                 `json:"stateRevision,omitempty"`
	AppliedRequestID   string                 `json:"appliedRequestId,omitempty"`
	Windows            []windowSnapshot       `json:"windows,omitempty"`
	Window             *windowSnapshot        `json:"window,omitempty"`
	WindowContent      *windowContentSnapshot `json:"windowContent,omitempty"`
	CallerWindowID     string                 `json:"callerWindowId,omitempty"`
	CurrentPath        string                 `json:"currentPath,omitempty"`
	WorktreePath       string                 `json:"worktreePath,omitempty"`
	WorktreePaths      []string               `json:"worktreePaths,omitempty"`
	CurrentCommand     string                 `json:"currentCommand,omitempty"`
	Data               string                 `json:"data,omitempty"`
	ExitCode           int                    `json:"exitCode,omitempty"`
	TimedOut           bool                   `json:"timedOut,omitempty"`
	HasAttach          bool                   `json:"hasForegroundClient,omitempty"`
	AttachCount        int                    `json:"foregroundClientCount,omitempty"`
	UnrestoredWindows  int                    `json:"unrestoredWindowCount,omitempty"`
	ImageIDs           []string               `json:"imageIds,omitempty"`
	ImagesAcknowledged bool                   `json:"imagesAcknowledged,omitempty"`
	FocusChanged       bool                   `json:"focusChanged,omitempty"`
	Restore            *serverRestore         `json:"restore,omitempty"`

	// Push carries push_test results (push_notify.go).
	Push *pushControlResult `json:"push,omitempty"`

	// Stream and Bytes tag acp_stream_data frames (acp_control_stream.go).
	Stream string `json:"stream,omitempty"`
	Bytes  int    `json:"bytes,omitempty"`

	// AgentTool and AgentSessionID carry the freshly verified CLI agent identity
	// handed off by promote_window_to_acp (window-promote-demote-v1).
	AgentTool      string `json:"agentTool,omitempty"`
	AgentSessionID string `json:"agentSessionId,omitempty"`

	// Artifact and ArtifactRemoved report report_artifact / remove_artifact
	// results (window-artifacts-v1).
	Artifact        *windowLinkedArtifact `json:"artifact,omitempty"`
	ArtifactRemoved bool                  `json:"artifactRemoved,omitempty"`
}

type windowSnapshot struct {
	TaskStatus                string   `json:"taskStatus,omitempty"`
	SettledAt                 int64    `json:"settledAtEpochSeconds,omitempty"`
	ID                        string   `json:"id"`
	Index                     int      `json:"index"`
	Name                      string   `json:"name"`
	Active                    bool     `json:"active"`
	Pinned                    bool     `json:"pinned,omitempty"`
	CurrentCommand            string   `json:"currentCommand,omitempty"`
	CurrentPath               string   `json:"currentPath,omitempty"`
	WorktreePath              string   `json:"worktreePath,omitempty"`
	WorktreePaths             []string `json:"worktreePaths,omitempty"`
	PanePid                   int      `json:"panePid,omitempty"`
	Flags                     string   `json:"flags,omitempty"`
	BellSeq                   uint64   `json:"bellSeq,omitempty"`
	PaneTitle                 string   `json:"paneTitle,omitempty"`
	AgentTool                 string   `json:"agentTool,omitempty"`
	AgentToolConfirmed        bool     `json:"agentToolConfirmed,omitempty"`
	AgentYolo                 bool     `json:"agentYolo,omitempty"`
	AgentReadOnly             bool     `json:"agentReadOnly,omitempty"`
	AgentModelProvider        string   `json:"agentModelProvider,omitempty"`
	AgentSessionID            string   `json:"agentSessionId,omitempty"`
	AgentSessionDir           string   `json:"agentSessionDir,omitempty"`
	AgentSessionPath          string   `json:"agentSessionPath,omitempty"`
	AgentSessionIdentityExact bool     `json:"agentSessionIdentityExact,omitempty"`
	AgentSessionTitle         string   `json:"agentSessionTitle,omitempty"`
	AgentVersion              string   `json:"agentVersion,omitempty"`
	AgentResumable            *bool    `json:"agentResumable,omitempty"`
	NativeAcpBridgeID         string   `json:"nativeAcpBridgeId,omitempty"`
	// NativeAcpPreviousBridgeIDs lists the bridges this window's chat ran on
	// before it was restarted or moved, newest last, so a notification that
	// names one of them still opens this window.
	NativeAcpPreviousBridgeIDs []string                  `json:"nativeAcpPreviousBridgeIds,omitempty"`
	NativeAcpProviderID        string                    `json:"nativeAcpProviderId,omitempty"`
	NativeAcpDefaultStore      bool                      `json:"nativeAcpDefaultStore,omitempty"`
	NativeAcpSessionID         string                    `json:"nativeAcpSessionId,omitempty"`
	NativeAcpPermissionPolicy  string                    `json:"nativeAcpPermissionPolicy,omitempty"`
	LastActivityEpochSeconds   int64                     `json:"lastActivityEpochSeconds,omitempty"`
	TerminalReportsMouseWheel  bool                      `json:"terminalReportsMouseWheel,omitempty"`
	TerminalMouseReportSgr     bool                      `json:"terminalMouseReportSgr,omitempty"`
	TerminalBracketedPaste     bool                      `json:"terminalBracketedPasteMode,omitempty"`
	PrivateModes               map[string]bool           `json:"privateModes,omitempty"`
	TerminalProgress           *terminalProgressSnapshot `json:"terminalProgress,omitempty"`
	// ProgramStatus is the window's most urgent OSC 7501 record, absent when
	// no program has reported one.
	ProgramStatus *programStatusSnapshot `json:"programStatus,omitempty"`
	// ProgramStatusReporter reports that the window's program speaks OSC
	// 7501, so clients show what it reports (or nothing) instead of guessing
	// its state from output timing.
	ProgramStatusReporter bool `json:"programStatusReporter,omitempty"`
	// Notifications holds unacknowledged desktop notification escapes
	// captured from this window while it ran in the background, oldest
	// first. Absent for plain shells and older clients ignore it.
	Notifications []pendingWindowOscNotification `json:"notifications,omitempty"`
	// LinkedArtifacts holds durable external artifacts (such as pull requests)
	// reported for this window via MonkeyMux MCP.
	LinkedArtifacts []windowLinkedArtifact `json:"linkedArtifacts,omitempty"`
}

type terminalProgressSnapshot struct {
	State      int  `json:"state"`
	Percentage *int `json:"percentage,omitempty"`
}

// pendingWindowOscNotification is a desktop notification escape captured
// from a background window's output, awaiting client delivery.
type pendingWindowOscNotification struct {
	Seq     uint64 `json:"seq"`
	Payload string `json:"payload"`
}

// pendingWindowOscNotificationFromPayload builds a pending notification
// from raw OSC payload bytes, encoding them so arbitrary terminal bytes
// survive JSON transport intact.
func pendingWindowOscNotificationFromPayload(seq uint64, payload []byte) pendingWindowOscNotification {
	return pendingWindowOscNotification{
		Seq:     seq,
		Payload: base64.StdEncoding.EncodeToString(payload),
	}
}

// copyPendingWindowOscNotifications copies pending notifications for
// snapshot serialization, keeping nil empty so the field stays absent.
func copyPendingWindowOscNotifications(in []pendingWindowOscNotification) []pendingWindowOscNotification {
	if len(in) == 0 {
		return nil
	}
	out := make([]pendingWindowOscNotification, len(in))
	copy(out, in)
	return out
}

type serverRestore struct {
	Recovery        bool                 `json:"recovery,omitempty"`
	SchemaVersion   int                  `json:"schemaVersion"`
	Windows         []restoreWindowState `json:"windows,omitempty"`
	StartInYoloMode bool                 `json:"startInYoloMode,omitempty"`
}

type restoreWindowState struct {
	NativeTask windowTask `json:"nativeTask,omitzero"`

	ID                        string   `json:"id,omitempty"`
	Index                     int      `json:"index,omitempty"`
	Name                      string   `json:"name,omitempty"`
	Pinned                    bool     `json:"pinned,omitempty"`
	Cwd                       string   `json:"cwd,omitempty"`
	WorktreePath              string   `json:"worktreePath,omitempty"`
	WorktreePaths             []string `json:"worktreePaths,omitempty"`
	CurrentCommand            string   `json:"currentCommand,omitempty"`
	PanePid                   int      `json:"panePid,omitempty"`
	PaneTitle                 string   `json:"paneTitle,omitempty"`
	AgentTool                 string   `json:"agentTool,omitempty"`
	AgentToolConfirmed        bool     `json:"agentToolConfirmed,omitempty"`
	AgentReadOnly             bool     `json:"agentReadOnly,omitempty"`
	AgentSessionID            string   `json:"agentSessionId,omitempty"`
	AgentSessionDir           string   `json:"agentSessionDir,omitempty"`
	AgentSessionPath          string   `json:"agentSessionPath,omitempty"`
	AgentSessionIdentityExact bool     `json:"agentSessionIdentityExact,omitempty"`
	AgentSessionAssigned      bool     `json:"agentSessionAssigned,omitempty"`
	// CommandLine is the agent's foreground command line when the agent has no
	// launch entry to restart it from; see enrichRestoreWithAgentCommandLines.
	CommandLine []string `json:"commandLine,omitempty"`
	// LaunchCommand and RestoreCommand are the commands the app created the
	// window with; see launchedCommandForRestore.
	LaunchCommand              string                    `json:"launchCommand,omitempty"`
	RestoreCommand             string                    `json:"restoreCommand,omitempty"`
	NativeAcpBridgeID          string                    `json:"nativeAcpBridgeId,omitempty"`
	NativeAcpPreviousBridgeIDs []string                  `json:"nativeAcpPreviousBridgeIds,omitempty"`
	NativeAcpProviderID        string                    `json:"nativeAcpProviderId,omitempty"`
	NativeAcpDefaultStore      bool                      `json:"nativeAcpDefaultStore,omitempty"`
	NativeAcpSessionID         string                    `json:"nativeAcpSessionId,omitempty"`
	NativeAcpPermissionPolicy  string                    `json:"nativeAcpPermissionPolicy,omitempty"`
	NativeAcpMode              string                    `json:"nativeAcpMode,omitempty"`
	OrchestratorMcpDisabled    bool                      `json:"orchestratorMcpDisabled,omitempty"`
	LastActivityEpochSeconds   int64                     `json:"lastActivityEpochSeconds,omitempty"`
	HistoryBase64              string                    `json:"historyBase64,omitempty"`
	HistoryStartsAtGround      bool                      `json:"historyStartsAtGround,omitempty"`
	CursorVisible              bool                      `json:"cursorVisible,omitempty"`
	CursorVisibilityKnown      bool                      `json:"cursorVisibilityKnown,omitempty"`
	PrivateModes               map[string]bool           `json:"privateModes,omitempty"`
	InsertModeEnabled          bool                      `json:"insertModeEnabled,omitempty"`
	InsertModeKnown            bool                      `json:"insertModeKnown,omitempty"`
	ApplicationKeypadEnabled   bool                      `json:"applicationKeypadEnabled,omitempty"`
	ApplicationKeypadKnown     bool                      `json:"applicationKeypadKnown,omitempty"`
	TerminalProgress           *terminalProgressSnapshot `json:"terminalProgress,omitempty"`
	LinkedArtifacts            []windowLinkedArtifact    `json:"linkedArtifacts,omitempty"`
	// ProgramResume is the command the window's program reported through
	// OSC 7577; see programResumeForRestore.
	ProgramResume *programResumeState `json:"programResume,omitempty"`
	Active        bool                `json:"active,omitempty"`
	// HistoryGraphemeClusterOff records that grapheme clustering (mode
	// 2027) was reset where HistoryBase64 starts.
	HistoryGraphemeClusterOff bool `json:"historyGraphemeClusterOff,omitempty"`
}

type muxServer struct {
	nextTerminalTaskInput uint64 // guarded by mu

	recovery        *recoveryWriter
	discardRecovery bool
	// unrestored holds the saved windows Restore could not bring back.
	unrestored           []recoveryWindow
	agentSessionBindings agentSessionBindingState

	session         string
	width           int
	height          int
	publishedWidth  int
	publishedHeight int
	// cellWidthPx and cellHeightPx are the primary attach client's cell size in
	// pixels. Like the grid, they stay after that client detaches. Guarded by mu.
	cellWidthPx  int
	cellHeightPx int

	// detachedReplyClients holds removed attach clients whose input worker
	// may still be writing received replies to windows; see
	// terminalOwesRepliesLocked. Guarded by mu.
	detachedReplyClients map[*attachClient]struct{}

	// kittyClipboardWriteWindow is the window whose OSC 5522 write is open on
	// the attached clients.
	kittyClipboardWriteWindow string

	mu                               sync.Mutex
	resizeMu                         sync.Mutex
	attachTransitionMu               sync.Mutex
	windows                          []*muxWindow
	serverID                         string
	orderRevision                    uint64
	stateRevision                    uint64
	activeID                         string
	lastActiveID                     string
	nextID                           int
	listener                         net.Listener
	socketPath                       string
	socketIdentity                   socketIdentity
	attachConn                       net.Conn
	attachMu                         sync.Mutex
	attachClients                    map[net.Conn]*attachClient
	nextAttachSequence               uint64
	nextFocusSequence                uint64
	pendingFocusRefreshConn          net.Conn
	attachViewportTransitionWindowID string
	// attachTransitionTimeout overrides the package default when positive (used by tests).
	attachTransitionTimeout time.Duration
	pendingResizeWidth      int
	pendingResizeHeight     int
	pendingResizeRedraw     bool
	// keyboardModesUsed records that a window switched the terminal's
	// keyboard encoding, so replays restore each window's own encoding.
	keyboardModesUsed bool
	// A non-nil override marks an explicitly configured server. A server
	// with a socket reads the shared policy and fails closed if it disappears.
	// A failed revoke also blocks the old grant still on disk.
	orchestratorMcpOverride  *bool
	orchestratorMcpForceDeny *orchestratorMcpDeny
	orchestratorWriteMu      sync.Mutex
	// pendingResizeSyntheticRedraw preserves, across a viewport-transition
	// deferral, whether a deferred forced redraw needs the synthetic one-cell
	// resize dance (e.g. a theme change, whose SIGWINCH at an unchanged size
	// would not otherwise repaint). Without it, refreshPendingViewportResize
	// would replay the deferred redraw with syntheticRedraw=false and silently
	// drop the repaint. Reset wherever pendingResizeRedraw is.
	pendingResizeSyntheticRedraw bool
	// pendingResizeThemeWindowID pins a deferred synthetic theme redraw to the
	// window that received the theme hint, so that when refreshPendingViewportResize
	// replays it a concurrent window switch cannot make the dance repaint a
	// different window. Empty when the deferred redraw is not a pinned theme
	// redraw. Reset wherever pendingResizeSyntheticRedraw is.
	pendingResizeThemeWindowID string
	controls                   map[*controlClient]struct{}
	drainingControls           map[*controlClient]struct{} // unsubscribed at EOF, still writing replies
	themeHint                  []byte
	// capabilityHint holds the attached client's replies to static terminal
	// capability queries (device attributes, XTVERSION, DSR), keyed by query.
	// It lets the daemon answer those probes for windows no terminal is
	// currently showing — the upgrade-restore case, where relaunched agents
	// would otherwise time out and pick a less capable rendering mode.
	capabilityHint []byte
	closed         bool
	closeDone      chan struct{}
	// Mirror closed for commands such as ping and cancel that need no
	// server lock, even when another window is slow.
	stopControlRequests atomic.Bool

	// Single-flight background process metadata refresh state so attach,
	// control connect, and window switches never stall on synchronous ps/lsof.
	metadataRefreshMu      sync.Mutex
	metadataRefreshRunning bool
	metadataRefreshPending bool
	themeWork              serverThemeWorkQueue

	// restoreRedrawPending tracks windows recreated from a restore snapshot
	// whose freshly-launched foreground process (an agent that was just
	// relaunched, for example) may not have been ready to repaint when it first
	// became visible. Such a window can miss the single synthetic resize that
	// drives its redraw and stay blank until the user manually resizes. The
	// first time each of these windows becomes the active/attached window we
	// schedule follow-up redraws and clear it from this set.
	restoreRedrawPending map[string]bool

	// windowWatchers tracks the per-window reader and process-exit goroutines
	// so close can wait for them. Without it those goroutines outlive the
	// server and keep mutating its state (markWindowClosed) after shutdown,
	// which races whatever runs next in the same process.
	windowWatchers sync.WaitGroup
	// pendingWindowStarts owns admitted launches until watcher registration or
	// rejected-process cleanup finishes. Add is guarded by s.mu and !s.closed.
	pendingWindowStarts sync.WaitGroup
	// pendingWindowStartCount counts admitted launches not yet registered or
	// rejected, under s.mu, so an idle shutdown never kills one in flight.
	pendingWindowStartCount int
	// idleShutdownDeferred records that the last window closed while a start
	// was pending; that start failing re-runs the idle shutdown decision.
	idleShutdownDeferred bool
	// nextWindowOrder assigns strictly increasing stable ordering tokens to
	// windows so overlapping in-place restarts always restore each replacement
	// to its original relative slot regardless of completion order.
	nextWindowOrder uint64
	// replacingBridges tracks native ACP bridge IDs whose in-place replacement
	// is currently running, guarded by mu. Keeping this independent of window
	// membership prevents a second replacement request from racing after the
	// old window has been retired.
	replacingBridges map[string]struct{}
	// inProcessBridges maps in-process native ACP bridge IDs started by this
	// server to their serveAcpBridge completion channels, guarded by mu.
	inProcessBridges    map[string]<-chan struct{}
	inProcessBridgeRefs map[string]*acpBridge
	// closingBridges tracks background native ACP bridge teardowns initiated by
	// closeWindow so close() waits for their providers to exit before returning.
	// Add is guarded by s.mu and !s.closed.
	closingBridges sync.WaitGroup
	// closingTerminals tracks grace periods for terminals already removed
	// from windows. Like closingBridges, Add requires s.mu and !s.closed.
	closingTerminals sync.WaitGroup
	// socketRepublishers tracks the path-healing goroutine so close cannot
	// return while it still owns a replacement listener with unlink disabled.
	socketRepublishers sync.WaitGroup
	// metadataRefreshes tracks the single-flight background process-metadata
	// refresh goroutine so close waits for it before returning. Add is guarded
	// by s.mu and !s.closed && s.listener != nil.
	metadataRefreshes sync.WaitGroup
	// beforeInstallRepublishedSocket is a test seam for the narrow interval
	// after a replacement is bound but before it is installed under s.mu.
	beforeInstallRepublishedSocket func()
	// push holds push notification state, created on first use.
	push     *pushNotifier
	pushOnce sync.Once
	// hiddenClientIDs names the attach clients whose view is hidden, each
	// with the control connection that said so (terminal_visibility.go).
	// Guarded by mu.
	hiddenClientIDs map[string]hiddenClientState
	// clientPaces holds the output pace set for attach clients by id
	// (attach_pace.go). Guarded by mu.
	clientPaces map[string]clientPaceState
}

type muxWindow struct {
	task                      windowTask
	taskInput                 uint64
	agentSessionWatch         *agentSessionWatch
	inputMu                   sync.Mutex
	replies                   windowReplyQueue
	injectInput               windowInjectInputQueue
	wheelGovernor             wheelGovernor       // guarded by s.mu; draining also requires inputMu
	processWheelProfile       processWheelProfile // guards itself, so resolution can finish off s.mu
	nativePaste               nativeConsolePasteFilter
	nativeResponse            nativeConsoleResponseFilter
	id                        string
	envToken                  string
	index                     int
	order                     uint64
	pinned                    bool
	name                      string
	cwd                       string
	worktreePaths             []string
	worktreeOwnerKey          sessionMetadataKey
	worktreeRev               uint64
	command                   string
	launchCommand             string
	restoreCommand            string
	agentTool                 string
	agentToolConfirmed        bool
	agentYolo                 bool
	agentReadOnly             bool
	agentPolicyProbed         bool
	agentPolicyTool           string
	agentPolicyPid            int
	agentPolicyStarted        time.Time
	agentPolicyImage          string
	agentModelProvider        string
	agentSessionID            string
	agentSessionDir           string
	agentSessionPath          string
	agentSessionAssigned      bool
	agentIdentityServer       *muxServer
	agentSessionIdentityExact bool
	agentSessionTitle         string
	agentVersion              string
	agentVersionTool          string
	agentVersionPid           int
	agentVersionStarted       time.Time
	agentVersionImage         string
	agentVersionProbed        bool
	agentSessionPersisted     bool
	agentSessionPersistedKey  string
	nativeAgentTitle          nativeAgentSessionTitle
	nativeAcpBridgeID         string
	// nativeAcpPreviousBridgeIDs is immutable once the window is created.
	nativeAcpPreviousBridgeIDs []string
	nativeAcpProviderID        string
	nativeAcpDefaultStore      bool
	nativeAcpSessionID         string
	nativeAcpPermissionPolicy  string
	nativeAcpMode              string
	orchestratorMcpDisabled    bool
	linkedArtifacts            []windowLinkedArtifact
	foregroundPid              int
	// interactiveShell marks a window started as the user's shell rather than
	// with a command.
	interactiveShell bool
	// directProcess marks a window whose process is the program itself,
	// started from args rather than through a shell.
	directProcess bool
	// inPlaceRedrawPid is the foreground process group that last moved the
	// cursor back up to redraw what it had drawn.
	inPlaceRedrawPid           int
	lastInPlaceRedrawPgrpCheck time.Time
	// foregroundCommandPid is the process group foregroundCommand was read
	// for.
	foregroundCommandPid         int
	foregroundCommand            string
	foregroundAgent              foregroundAgent
	lastForegroundCommandRefresh time.Time
	lastProcessStartRefresh      time.Time
	paneTitle                    string
	pty                          muxPty
	ptyResizeMu                  sync.Mutex
	// closedPty is the handle closePty already closed; guarded by ptyResizeMu.
	closedPty muxPty
	ptyWidth  int
	ptyHeight int
	// cellWidthPx and cellHeightPx are the cell size in pixels the pty reports
	// with its grid, or zero to report no pixel size. Guarded by ptyResizeMu.
	cellWidthPx                 int
	cellHeightPx                int
	resizeGeneration            atomic.Uint64
	proc                        muxProcess
	history                     []byte
	screen                      *terminalScreen // authoritative pane picture; see screenLocked
	screenWidth                 int             // geometry the app is laid out for, guarded by s.mu
	screenHeight                int
	oscBuffer                   []byte
	attachOscBuffer             []byte
	csiBuffer                   []byte
	terminalOutputState         terminalOutputParserState
	terminalOutputBytes         int
	terminalOutputUtf8Remaining int
	// terminalOutputOscPayload carries the in-progress OSC payload across
	// output chunks for background notification forwarding.
	terminalOutputOscPayload []byte
	// terminalOutputOscOverflow reports that the in-progress OSC payload
	// exceeded its bound and is being discarded until its terminator.
	terminalOutputOscOverflow bool
	// attachUtf8Remaining is the continuation bytes a character split across
	// the forwarded output's reads still owes, so that
	// stripLocallyAnsweredThemeQueriesLocked does not take a 0x9b or 0x9d
	// among them for CSI or OSC.
	attachUtf8Remaining int
	// notificationOscSeq counts background desktop notifications captured
	// from this window. It never resets so clients can tell new arrivals
	// from replays of already-seen state.
	notificationOscSeq uint64
	// notificationOscs holds unacknowledged background desktop
	// notifications, oldest first. Bounded; selecting the window clears it.
	notificationOscs           []pendingWindowOscNotification
	historyStartTerminalOutput terminalOutputParserSnapshot
	// historyGraphemeClusterOff records that grapheme clustering (mode 2027)
	// was reset where the history restored from a snapshot starts, for the
	// screen model built from it.
	historyGraphemeClusterOff  bool
	terminalOutputForwarding   bool
	kittyClipboard             kittyClipboardWindowState
	lastActivity               time.Time
	pushVisit                  pushWindowVisit
	outputGeneration           uint64
	lastProcessMetadataRefresh time.Time
	metadataRefreshInFlight    bool
	lastBroadcast              time.Time
	activityUnsent             bool
	activityUpdateScheduled    bool
	cursorVisible              bool
	cursorVisibilityKnown      bool
	// kittyKeyboard holds the kitty keyboard state of the main [0] and
	// alternate [1] screens, which the protocol keeps independent.
	kittyKeyboard     [2]kittyKeyboardModes
	modifyOtherKeys   int
	keyboardModesUsed bool
	// programStatus holds the window's OSC 7501 records by id; the root
	// record's id is "". programStatusClock orders their updates, and
	// programStatusQueries counts feature-detection queries owed a reply.
	programStatus         map[string]*programStatusRecord
	programStatusClock    uint64
	programStatusQueries  int
	programStatusReporter *programStatusReporter
	// programStatusSteps collects, while handleWindowOutput applies a PTY
	// read (programStatusStepping), the summary after each OSC 7501 report
	// or prompt mark that changes its state or kind, so a read carrying
	// several reports raises the push each change calls for.
	programStatusSteps    []programStatusSummary
	programStatusStepping bool
	// programResumeToken signs the window's OSC 7577 reports; it is empty
	// when the protocol is off. programResume holds what each owning process
	// last reported as its command, and programResumeClock orders the
	// reports. programResumeTimes and programResumeTimeFloor keep older
	// reports from being replayed; see noteProgramResumeTimeLocked.
	programResumeToken     string
	programResume          map[int]programResumeRecord
	programResumeClock     uint64
	programResumeTimes     map[int]programResumeTime
	programResumeTimeFloor int64
	// win32InputMode mirrors DEC private mode 9001, which ConPTY (conhost)
	// enables at startup on Windows to request that terminal input — including
	// escape-sequence replies — be delivered as win32-input-mode key events.
	// ConPTY's input parser drops raw OSC/DCS sequences, so synthetic replies
	// written into the window pty must be re-encoded while this mode is on.
	win32InputMode bool
	// splitSequence holds an escape sequence cut off at the end of a ConPTY
	// window's read until the rest arrives, and splitSequenceBehindQuery
	// that its read left a query to the terminal; see deliverWindowOutput.
	// outputMu orders delivering it against later reads.
	outputMu                 sync.Mutex
	splitSequence            []byte
	splitSequenceGeneration  uint64
	splitSequenceBehindQuery bool
	// leftQueryToTerminal records that the window's latest output held a
	// query MonkeyMux did not answer itself.
	leftQueryToTerminal bool
	// cursorQueryBarrier marks output that continues a read in which a query
	// came before it, so its cursor queries are not answered ahead of that
	// query's reply. handleWindowOutput clears it.
	cursorQueryBarrier                   bool
	privateModes                         map[string]bool
	terminalProgress                     *terminalProgressSnapshot
	insertModeEnabled                    bool
	insertModeKnown                      bool
	applicationKeypadEnabled             bool
	applicationKeypadKnown               bool
	focusModeEnabled                     bool
	focusModeProcessID                   int
	mouseTrackingProcessID               int
	themeRefreshModeProcessID            int
	alert                                bool
	bellSeq                              uint64
	closed                               bool
	closing                              bool
	selectReplacementOnClose             bool // explicit close racing the native bridge watcher
	restarting                           bool
	exitedDuringRestart                  bool
	createdAt                            time.Time
	redrawForwardingPaused               bool
	redrawForwardingGeneration           int
	redrawForwardingReplay               []byte
	redrawForwardingFallbackScreen       *terminalScreen
	redrawForwardingBuffer               []byte
	redrawForwardingFailoverBuffer       []byte
	redrawForwardingSecondaryBuffer      []byte
	redrawForwardingStartParser          terminalOutputParserSnapshot
	redrawForwardingQueryBuffer          []byte
	redrawForwardingPrimaryConn          net.Conn
	redrawForwardingPrimaryNeedsFailover bool
	redrawForwardingOverflowed           bool
	redrawForwardingReplacesScreen       bool
	redrawForwardingHasVisible           bool
	// redrawForwardingAnsweredCursor records that MonkeyMux answered a cursor
	// position query from the screen model during the current pause.
	redrawForwardingAnsweredCursor bool
	// redrawForwardingStartKittySeq snapshots kittyImageStoreSeq when the
	// current redraw pause began so a screen-model fallback can still include
	// store-only images uploaded during the pause whose a=p arrives after it.
	redrawForwardingStartKittySeq uint64
	// redrawForwardingClientHas retains the client's cached Kitty image tokens
	// from select_window so a screen-model fallback skips re-transmitting images
	// the client already holds.
	redrawForwardingClientHas map[string]uint32
	// redrawForwardingClipboard holds the OSC 5522 packets forwarded during
	// the pause apart from the redraw; see forwardKittyClipboardLocked.
	redrawForwardingClipboard kittyClipboardDelivery
	// pendingTerminalQueries holds capability/status queries (device attributes,
	// DSR, XTVERSION) the child emitted while no terminal was showing this window
	// — e.g. an agent (Copilot CLI) relaunched during an upgrade restore, which
	// queries the terminal at startup before the client reattaches. They are
	// stored in history too, but foreground-redraw windows never replay history,
	// so without re-delivering them on attach the terminal never answers and the
	// agent times out into a less rich rendering mode. pendingTerminalQueryCarry
	// holds a query sequence split across pty reads until the rest arrives.
	pendingTerminalQueries         []byte
	pendingTerminalQueriesInFlight []byte
	pendingTerminalQueryCarry      []byte
	// capabilityAnswerBytes counts the replies synthesized from the client's
	// capability hint since a terminal last showed this window. It bounds how
	// much a window running unwatched can push into its own child's stdin: an
	// agent needs one short reply, while output being replayed into a
	// background window (ANSI art, a terminal recording) can carry an unbounded
	// stream of device attribute queries. Reset once the window is forwarded to
	// a terminal again.
	capabilityAnswerBytes        int
	secondaryQueryCarry          []byte
	secondaryQueryPrimary        net.Conn
	queryUtf8Remaining           int
	lastForwardedTerminalQueries []byte
	// Kitty graphics image transmissions retained for replay on reattach.
	// Placeholder-protocol clients (e.g. Copilot CLI) transmit an image once
	// and thereafter only re-emit placeholder cells, so the one-time image
	// bytes must survive independently of the rolling visible history (which
	// evicts them once enough newer output arrives) or reattached placeholders
	// render blank. Keyed by protocol image id; kittyImageOrder preserves root
	// transmission order so replay reproduces image-number mapping semantics.
	kittyImages          map[string][]byte
	kittyImageAnimations map[string][]byte
	kittyImageNumberToID map[string]string
	kittyImageNumberSeq  map[string]uint64
	kittyImageOrder      []string
	// kittyImageSeq records mutation recency independently of root order so local
	// replay selection and the machine-wide budget favor recently animated
	// images. Protected by the server lock, like the maps above.
	kittyImageSeq map[string]uint64
	// kittyImageToken holds the FNV-1a-32 signature of each retained image's
	// base64-decoded transmission payload, keyed by protocol image id. A client
	// reports the signatures of the images it still holds on a window switch so
	// the replay can omit re-sending — and the client re-parsing — several
	// megabytes of image data it already has. Kept in sync with kittyImages.
	kittyImageToken map[string]uint32
	// kittyImageEnd is where each retained root's transmission ended, as an
	// offset in what the screen model has read, which tells a replay that
	// makes a command again the image that command sent (vtKittyCommand).
	kittyImageEnd            map[string]int64
	kittyGraphicsPending     []byte
	kittyGraphicsPendingScan int
	kittyGraphicsPendingTerm int
	// visibility holds visibility-report state (terminal_visibility.go).
	visibility windowVisibility
	// Kitty virtual and relative placements replayed after the images (see
	// kitty_placements.go), and the screen they were last reconciled with.
	kittyPlacements    []kittyRetainedPlacement
	kittyPlacementsAlt bool
	// The alternate-screen modes as of the last graphics observed, which
	// place each command of the next chunk on the screen it ran on.
	kittyScreenMode1047 bool
	kittyScreenMode1049 bool
	kittyTracking       kittyPlacementTracking
}

type terminalOutputParserState int

const (
	terminalOutputParserGround terminalOutputParserState = iota
	terminalOutputParserEscape
	terminalOutputParserEscapeIntermediate
	terminalOutputParserCsi
	terminalOutputParserOsc
	terminalOutputParserOscEscape
	terminalOutputParserString
	terminalOutputParserStringEscape
)

type terminalOutputParserSnapshot struct {
	state         terminalOutputParserState
	bytes         int
	utf8Remaining int
	// oscPayload accumulates the payload of the OSC sequence currently
	// being scanned (excluding introducer and terminator) so background
	// desktop-notification escapes can be forwarded with their source
	// window. Reset on OSC entry; bounded by
	// maxNotificationOscPayloadBytes with overlong sequences dropped.
	oscPayload []byte
	// oscOverflow reports that the current OSC payload exceeded its bound
	// and is being discarded until its terminator.
	oscOverflow bool
	// oscComplete holds terminated OSC payloads completed by the latest
	// observe call. The caller drains it; it is capped so long-lived
	// scanner structs cannot accumulate unbounded state.
	oscComplete [][]byte
}

type windowBroadcastIdentity struct {
	taskStatus                string
	name                      string
	cwd                       string
	worktreePathsKey          string
	command                   string
	paneTitle                 string
	agentTool                 string
	agentToolConfirmed        bool
	agentModelProvider        string
	agentSessionID            string
	agentSessionDir           string
	agentSessionPath          string
	agentSessionIdentityExact bool
	agentSessionTitle         string
	agentVersion              string
	agentResumable            bool
	nativeAcpBridgeID         string
	nativeAcpProviderID       string
	nativeAcpSessionID        string
	panePid                   int
	alert                     bool
	progressActive            bool
	progressState             int
	progressPercentage        int
	progressHasPercentage     bool
	programStatus             programStatusSummary
	programStatusReporter     bool
}

type controlClient struct {
	conn net.Conn

	// out holds encoded frames for writeLoop, so a subscriber that stops
	// reading never stalls a sender; a window's output reader broadcasts.
	outMu      sync.Mutex
	out        []controlFrame
	outBytes   int
	writing    bool
	outClosed  bool
	finishOnce sync.Once
	finished   chan struct{}

	// A peer can close its input and keep reading replies. Add is guarded
	// by the server lock and !s.closed, like muxServer.closingTerminals.
	closingTerminals sync.WaitGroup
	// Overlapping closes can share a worktree. No close reply should
	// allow its removal while another job is exiting. Guarded by s.mu.
	cleaningTerminals int
	closeReplies      []*terminalCloseReply
	closeBatchUntil   time.Time

	commandsMu   sync.Mutex
	commands     map[string]context.CancelFunc
	closed       bool
	deliveryOnly atomic.Bool

	acpStreamsMu     sync.Mutex
	acpStreams       map[string]*acpControlStream
	acpStreamsClosed bool
	acpStreamPace    time.Duration

	// Updates that only refresh a window are withheld while the client's app
	// does not show it; see attach_pace.go. Guarded by the server's mu.
	away             bool
	titlesHidden     bool
	skippedRefreshes map[string]struct{}
}

// controlFrame is one encoded control message. windowID marks a replaceable
// window_updated: a newer snapshot of the same window supersedes it.
type controlFrame struct {
	data     []byte
	windowID string
}

type attachFocusResult struct {
	focused        bool
	primaryChanged bool
}

type attachWrite struct {
	data             []byte
	reservedBytes    int
	complete         chan error
	responseWindowID string
	responseCount    int
	gate             *attachWriteGate
}

type attachWriteGate struct {
	done    chan struct{}
	deliver atomic.Bool
}

type attachInputAction struct {
	pasteContinuation bool
	userInput         bool
	bracketedPaste    bool
	// kittyClipboardReply marks an OSC 5522 reply for windowID, routed by its
	// id rather than by the terminal-response tracking.
	kittyClipboardReply bool
	windowID            string
	data                []byte
}

type attachInputRouting struct {
	claimsFocus bool
	actions     []attachInputAction
}

func (r *attachInputRouting) addResponse(windowID string, data []byte) {
	if len(data) == 0 {
		return
	}
	copied := append([]byte(nil), data...)
	r.actions = append(
		r.actions,
		attachInputAction{windowID: windowID, data: copied},
	)
}

func (r *attachInputRouting) addUserInput(data []byte, bracketedPaste bool) {
	if len(data) == 0 {
		return
	}
	copied := append([]byte(nil), data...)
	r.actions = append(
		r.actions,
		attachInputAction{
			userInput:      true,
			bracketedPaste: bracketedPaste,
			data:           copied,
		},
	)
}

type attachClient struct {
	conn         net.Conn
	id           string
	width        int
	height       int
	cellWidth    int
	cellHeight   int
	cellToken    string
	clipViewport bool
	// capabilityHint holds this client's replies to static terminal capability
	// queries. It is per client because the answer describes *this* terminal:
	// a client that sends no hint (an older helper, or a plain terminal running
	// `monkeymux attach`) must not have a previous client's identity advertised
	// on its behalf.
	capabilityHint                        []byte
	sequence                              uint64
	focusSequence                         atomic.Uint64
	prefixEnabled                         bool
	prefixPending                         bool
	confirmCloseID                        string
	pasteWindowID                         string // guarded by inputMu, shared by fragments of one paste
	inputMu                               sync.Mutex
	activityMu                            sync.Mutex
	terminalResponseUntil                 time.Time
	terminalResponseCarry                 []byte
	terminalResponseContinuation          byte
	terminalResponseContinuationEscape    bool
	terminalResponseContinuationUtf8      int
	terminalResponsePasteStartCarry       []byte
	terminalResponseWindows               []string
	terminalResponseActiveWindow          string
	terminalResponseCarryGeneration       uint64
	inputUtf8Remaining                    int
	inputBracketedPasteStartCarry         []byte
	inputBracketedPasteCarryGeneration    uint64
	inputBracketedPasteCarryFocusSequence uint64
	inputBracketedPasteActive             bool
	inputBracketedPasteEndCarry           []byte
	focusInputCarry                       []byte
	focusInputGeneration                  uint64
	focusSequenceSnapshot                 func() uint64
	focusClaim                            func(uint64)
	inputPassthrough                      func([]byte)
	inputDispatchMu                       sync.Mutex
	kittyClipboardInput                   kittyClipboardInputState
	inputQueueMu                          sync.Mutex
	inputQueue                            []attachInputAction
	inputQueueReady                       chan struct{}
	inputQueuedBytes                      int
	inputQueueClosed                      bool
	replayMu                              sync.Mutex
	replayedWindowID                      string
	replayedOutputGeneration              uint64

	// deliveryToken is set for a client that reports the output its terminal
	// has been written (attach-output-delivery). Its writer then records, in
	// undeliveredQueries, the output offset just past each query it sends,
	// and the replies the query is owed do not expire, or count as missing,
	// until a report covers that offset: the client reads ahead of its
	// terminal, so the socket taking a query says nothing about when the
	// terminal sees it. undeliveredResponses sums their replies.
	deliveryToken        string
	outputOffset         uint64
	undeliveredQueries   []undeliveredQuery
	undeliveredResponses int

	// replyTrackMu guards a per-window count of the replies this client still
	// owes to queries: written to it but still queued, sent and awaited until
	// awaitedRepliesUntil, or received but not yet written to the window. It
	// serves owesTerminalReplies, whose callers hold s.mu and so cannot take
	// activityMu. It is a leaf lock.
	replyTrackMu        sync.Mutex
	queuedQueryWrites   map[string]int
	awaitedReplies      map[string]int
	awaitedRepliesUntil time.Time
	awaitedRepliesHeld  bool
	routedReplies       map[string]int

	// consumedKeyReleases holds keys whose kitty press MonkeyMux consumed as a
	// prefix or command, so their release reports are not sent to the window.
	consumedKeyReleases []rune
	// keyCarry holds an enhanced key sequence cut off at the end of a read;
	// keyCarryGeneration invalidates the timer that flushes a stale one.
	keyCarry           []byte
	keyCarryGeneration uint64

	queue       []attachWrite
	queueReady  chan struct{}
	done        chan struct{}
	closeOnce   sync.Once
	queueMu     sync.Mutex
	queuedBytes int
	queueClosed bool
	pace        attachPace
}

func main() {
	if len(os.Args) < 2 {
		linkForwardedAgent()
		attachCommand(nil)
		return
	}

	if commandRepointsForwardedAgent(os.Args[1]) {
		linkForwardedAgent()
	}
	switch os.Args[1] {
	case "attach", "attach-workspace", "a", "at":
		attachCommand(os.Args[2:])
	case "new-workspace", "new":
		newSessionCommand(os.Args[2:])
	case "list-workspaces", "workspaces", "ls":
		listSessionsCommand(os.Args[2:])
	case "kill-workspace":
		killSessionCommand(os.Args[2:])
	case "recovery-info":
		if len(os.Args) != 3 || validateSessionName(os.Args[2]) != nil {
			usageAndExit()
		}
		_ = json.NewEncoder(os.Stdout).Encode(availableRecovery(os.Args[2]))
	case "control":
		controlCommand(os.Args[2:])
	case "serve":
		configureAgentSearchPath(true)
		serveCommand(os.Args[2:])
	case "prune-builds":
		pruneInstalledBuilds()
	case "gc":
		gcCommand()
	case "acp":
		acpCommand(os.Args[2:])
	case "mcp-proxy":
		mcpProxyCommand(os.Args[2:])
	case orchestratorMcpSubcommand, orchestratorMcpAliasSubcommand:
		orchestratorMcpCommand(os.Args[2:])
	case "set-orchestrator-mcp":
		setOrchestratorMcpCommand(os.Args[2:])
	case handoffSubcommand:
		handoffMcpCommand(os.Args[2:])
	case "pi-agent":
		piAgentCommand(os.Args[2:])
	case "agent-launch":
		configureAgentSearchPath(false)
		runAgentLaunchWrapper(os.Args[2:])
	case "program-resume-exec":
		programResumeExecCommand(os.Args[2:])
	case "agent-identity-hook":
		agentIdentityHookCommand(os.Args[2:])
	case "wait-codex-session":
		if len(os.Args) == 3 {
			waitForCodexSession(os.Args[2])
		}
	case "cursor-agent-auth":
		cursorAgentAuthCommand(os.Args[2:])
	case "mac-info", "mac-select", "mac-install", "mac-launcher", "downgrade":
		if err := macManagementCommand(os.Args[1:]); err != nil {
			fatal(err)
		}
	case "version", "--version", "-v":
		fmt.Println(monkeyMuxVersion)
	case "help", "--help", "-h":
		printUsage(os.Stdout)
	default:
		usageAndExit()
	}
}

// commandRepointsForwardedAgent reports whether command runs as a client of a
// connection, whose SSH_AUTH_SOCK is that connection's forwarded agent. The
// server and the helpers that run inside windows are left out: their
// environment is a window's or the server's, not a live connection's.
func commandRepointsForwardedAgent(command string) bool {
	switch command {
	case "attach", "attach-workspace", "a", "at", "new-workspace", "new", "control", "acp":
		return true
	default:
		return false
	}
}

func printUsage(writer io.Writer) {
	fmt.Fprintln(writer, "MonkeyMux - persistent terminal windows for MonkeySSH")
	fmt.Fprintln(writer)
	fmt.Fprintln(writer, "Usage:")
	fmt.Fprintln(writer, "  monkeymux                              attach or choose a workspace")
	fmt.Fprintln(writer, "  monkeymux attach [--existing] [-t NAME] [NAME]")
	fmt.Fprintln(writer, "  monkeymux new-workspace [-d] [-s NAME] [COMMAND...]")
	fmt.Fprintln(writer, "  monkeymux list-workspaces")
	fmt.Fprintln(writer, "  monkeymux kill-workspace -t NAME")
	fmt.Fprintln(writer, "  monkeymux acp start|attach|list|status|stop|gc")
	fmt.Fprintln(writer, "  monkeymux mcp [--workspace NAME] [--socket PATH] [--window ID]")
	fmt.Fprintln(writer, "  monkeymux agent-identity-hook --tool TOOL")
	if runtime.GOOS == "darwin" {
		fmt.Fprintln(writer, "  monkeymux downgrade --list | VERSION [SHA256]  switch the signed Mac default")
	}
	fmt.Fprintln(writer, "  monkeymux version")
	fmt.Fprintln(writer)
	fmt.Fprintln(writer, "Inside a workspace (prefix Ctrl-B):")
	fmt.Fprintln(writer, "  c       create window       n / p   next / previous window")
	fmt.Fprintln(writer, "  0..9    select window       l       last window")
	fmt.Fprintln(writer, "  &       close window        d       detach this client")
	fmt.Fprintln(writer, "  Ctrl-B  send a literal Ctrl-B")
}

func usageAndExit() {
	printUsage(os.Stderr)
	os.Exit(2)
}

func attachCommand(args []string) {
	fs := flag.NewFlagSet("attach", flag.ExitOnError)
	cwd := fs.String("cwd", "", "initial working directory")
	name := fs.String("name", "", "initial window name")
	command := fs.String("command", "", "initial command")
	restoreYolo := fs.Bool("restore-yolo", false, "restore agent windows in YOLO mode")
	themeHintBase64 := fs.String("theme-hint-base64", "", "base64-encoded terminal theme reports")
	capabilityHintBase64 := fs.String("capability-hint-base64", "", "base64-encoded terminal capability reports")
	updatePolicy := fs.String("update-policy", serverUpdatePolicyPrompt, "running server update policy: prompt, never, always, or force")
	clientID := fs.String("client-id", "", "stable foreground client identifier")
	clipViewport := fs.Bool("clip-viewport", false, "clip a shared terminal grid to this client's viewport")
	existingOnly := fs.Bool("existing", false, "fail instead of creating a missing workspace")
	recovery := fs.String("recovery", "", "restore- or fresh- followed by the recovery-info token")
	widthFlag := fs.Int("width", 0, "terminal columns when stdout has no PTY")
	heightFlag := fs.Int("height", 0, "terminal rows when stdout has no PTY")
	noPrefix := fs.Bool("no-prefix", false, "disable Ctrl-B window commands")
	quiet := fs.Bool("quiet", false, "suppress attach and detach messages")
	orchestratorMcpFlag := fs.String("orchestrator-mcp", "", "workspace orchestrator MCP mode: on or off")
	target := fs.String("t", "", "target workspace")
	_ = fs.Parse(args)
	if fs.NArg() > 1 || (*target != "" && fs.NArg() != 0) {
		usageAndExit()
	}
	orchestratorMcpOverride, err := parseOrchestratorMcpFlag(*orchestratorMcpFlag)
	if err != nil {
		fatal(err)
	}
	policy, err := normalizeServerUpdatePolicy(*updatePolicy)
	if err != nil {
		fatal(err)
	}
	themeHint, err := decodeHintBase64(*themeHintBase64, themeHintLimitBytes, "theme")
	if err != nil {
		fatal(err)
	}
	capabilityHint, err := decodeHintBase64(*capabilityHintBase64, capabilityHintLimitBytes, "capability")
	if err != nil {
		fatal(err)
	}
	interactiveRecovery := !*existingOnly && !*quiet && *recovery == "" && term.IsTerminal(int(os.Stdin.Fd()))
	session := strings.TrimSpace(*target)
	if fs.NArg() == 1 {
		session = strings.TrimSpace(fs.Arg(0))
	}
	if session == "" {
		session, err = defaultAttachSession(os.Stdin, os.Stderr, interactiveRecovery)
		if err != nil {
			fatal(err)
		}
	}
	if err := validateSessionName(session); err != nil {
		fatal(err)
	}
	if *existingOnly && *recovery != "" {
		fatal(errors.New("--existing cannot be combined with --recovery"))
	}
	if interactiveRecovery {
		if offer := availableRecovery(session); offer != nil {
			*recovery, err = promptForRecovery(os.Stdin, os.Stderr, session, *offer)
			if err != nil {
				fatal(err)
			}
		}
	}
	resolvedClientID := strings.TrimSpace(*clientID)
	if resolvedClientID == "" {
		resolvedClientID = fmt.Sprintf(
			"cli-%d-%d",
			os.Getpid(),
			time.Now().UnixNano(),
		)
	}
	width, height := terminalSize()
	if *widthFlag > 0 {
		width = *widthFlag
	}
	if *heightFlag > 0 {
		height = *heightFlag
	}
	cellWidth, cellHeight := terminalCellPixelSize()
	if _, err := ensureServerWithCreateOnly(
		session,
		createWindowOptions{
			cwd:             *cwd,
			name:            *name,
			command:         *command,
			themeHint:       themeHint,
			capabilityHint:  capabilityHint,
			cellWidth:       cellWidth,
			cellHeight:      cellHeight,
			orchestratorMcp: orchestratorMcpOverride,
			mcpUnverified:   strings.EqualFold(strings.TrimSpace(*orchestratorMcpFlag), "unverified"),
		},
		policy,
		*restoreYolo,
		width,
		height,
		*existingOnly,
		false,
		recovery,
	); err != nil {
		fatal(err)
	}
	if strings.HasPrefix(*recovery, "restore-") {
		if status, err := queryRunningServerStatus(session); err == nil && status.unrestored > 0 {
			reportUnrestoredWindows(os.Stdin, os.Stderr, status.unrestored, interactiveRecovery)
		}
	}

	// Reading ahead of the terminal needs a server that waits for delivery
	// before it times a reply; an older one gets the plain copy it expects.
	reporter := openAttachDeliveryReporter(session)
	conn, err := dialSession(session)
	if err != nil {
		fatal(err)
	}
	defer conn.Close()
	outputLimit := 1
	var outputDelivered func(uint64)
	attachToken := ""
	if reporter != nil {
		defer reporter.close()
		outputLimit = attachOutputBufferLimitBytes
		outputDelivered = reporter.report
		attachToken = reporter.token
	}

	cellWidth, cellHeight = terminalCellPixelSize()
	cellToken := newCellSizeToken()
	hello := controlMessage{
		Role:            "attach",
		Session:         session,
		ClientID:        resolvedClientID,
		Width:           width,
		Height:          height,
		CellWidth:       cellWidth,
		CellHeight:      cellHeight,
		CellToken:       cellToken,
		Data:            string(themeHint),
		CapabilityHint:  string(capabilityHint),
		NoPrefix:        *noPrefix,
		ClipViewport:    *clipViewport,
		AttachToken:     attachToken,
		OrchestratorMcp: orchestratorMcpOverride,
		McpUnverified:   strings.EqualFold(strings.TrimSpace(*orchestratorMcpFlag), "unverified"),
	}
	if !*quiet {
		fmt.Fprintf(
			os.Stderr,
			"monkeymux: attached to %s (prefix Ctrl-B; run `monkeymux help` for keys)\r\n",
			session,
		)
	}
	if err := json.NewEncoder(conn).Encode(hello); err != nil {
		fatal(err)
	}
	if reporter != nil {
		go func() {
			select {
			case <-reporter.failed:
				// Without reports the server would wait for them forever, so
				// hang up, but only this side: a session that is ending has
				// closed the attach already, which may not be seen yet, and
				// one that is not drops the client on this EOF and closes it.
				// Either way the relay still reads everything the session
				// sent, up to its own EOF.
				closeAttachInput(conn)
			case <-reporter.done:
			}
		}()
	}

	restoreRawTerminal := makeTerminalRaw()
	terminalRestored := false
	restoreTerminal := func() {
		if terminalRestored {
			return
		}
		terminalRestored = true
		restoreRawTerminal()
	}
	defer restoreTerminal()

	explicitSize := *widthFlag > 0 && *heightFlag > 0
	// The server writes the replay only after registering this attach, so the
	// first output means a resize or cell_size for this client will not be
	// dropped.
	registered := make(chan struct{})
	stopResize := forwardResizeSignals(
		session,
		resolvedClientID,
		width,
		height,
		explicitSize,
		registered,
	)
	defer stopResize()
	if explicitSize {
		stopCellSize := forwardCellSizeSignals(
			session,
			resolvedClientID,
			cellToken,
			cellWidth,
			cellHeight,
			registered,
		)
		defer stopCellSize()
	}

	// The attach lives for as long as the server keeps the connection open. The
	// input relay (client stdin -> server) is best-effort: a stdin EOF must not
	// end the attach. On POSIX the PTY stdin never EOFs during a live session,
	// but Windows OpenSSH delivers an immediate EOF on exec+PTY channels, and
	// tearing down on that first-finished copy would drop the terminal the
	// instant it opened. Driving the lifetime from the server->stdout copy ends
	// the attach only when the server closes the session or the local output
	// stream can no longer be written (the SSH channel went away).
	go func() {
		_, _ = io.Copy(conn, os.Stdin)
	}()

	modes := newAttachModeTracker(os.Stdout)
	attachOut := notifyFirstWrite(attachOutputWriter(modes), registered)
	copyErr := relayAttachOutput(attachOut, conn, outputLimit, outputDelivered)
	// Flush any partial sequence the output filter buffered so trailing bytes are
	// not dropped when the session ends mid-sequence (no-op unless the writer
	// buffers, e.g. the Windows win32-input-mode request stripper).
	if flusher, ok := attachOut.(interface{ Flush() error }); ok {
		_ = flusher.Flush()
	}
	if reset := modes.resetSequence(); len(reset) > 0 {
		_, _ = os.Stdout.Write(reset)
	}
	restoreTerminal()
	if copyErr != nil && !errors.Is(copyErr, io.EOF) {
		fatal(copyErr)
	}
	if !*quiet {
		if _, err := queryRunningServerStatus(session); err == nil {
			fmt.Fprintf(os.Stderr, "\r\nmonkeymux: detached from %s\r\n", session)
		} else {
			fmt.Fprintf(os.Stderr, "\r\nmonkeymux: workspace %s ended\r\n", session)
		}
	}
}

// newCellSizeToken returns a random name for one attach connection, or ""
// if the system has no randomness, which falls back to the client id.
func newCellSizeToken() string {
	token := make([]byte, 16)
	if _, err := rand.Read(token); err != nil {
		return ""
	}
	return hex.EncodeToString(token)
}

// firstWriteNotifier closes a channel at its first write and keeps the
// wrapped writer's Flush.
type firstWriteNotifier struct {
	io.Writer
	once  sync.Once
	first chan struct{}
}

func notifyFirstWrite(writer io.Writer, first chan struct{}) io.Writer {
	return &firstWriteNotifier{Writer: writer, first: first}
}

func (w *firstWriteNotifier) Write(data []byte) (int, error) {
	if len(data) > 0 {
		w.once.Do(func() { close(w.first) })
	}
	return w.Writer.Write(data)
}

func (w *firstWriteNotifier) Flush() error {
	if flusher, ok := w.Writer.(interface{ Flush() error }); ok {
		return flusher.Flush()
	}
	return nil
}

type runningSessionInfo struct {
	name             string
	windows          []windowSnapshot
	savedWindowCount int
	attachCount      int
	lastActive       int64
}

func newSessionCommand(args []string) {
	fs := flag.NewFlagSet("new-workspace", flag.ExitOnError)
	session := fs.String("s", "main", "workspace name")
	cwd := fs.String("c", "", "initial working directory")
	name := fs.String("n", "", "initial window name")
	detached := fs.Bool("d", false, "start without attaching")
	attachExisting := fs.Bool("A", false, "attach if the workspace already exists")
	noPrefix := fs.Bool("no-prefix", false, "disable Ctrl-B window commands")
	quiet := fs.Bool("quiet", false, "suppress attach and detach messages")
	_ = fs.Parse(args)

	target := strings.TrimSpace(*session)
	if err := validateSessionName(target); err != nil {
		fatal(err)
	}
	_, runningErr := queryRunningServerStatus(target)
	if runningErr == nil && !*attachExisting {
		fatal(fmt.Errorf(
			"workspace %q already exists; use new-workspace -A or attach",
			target,
		))
	}

	width, height := terminalSize()
	cellWidth, cellHeight := terminalCellPixelSize()
	if err := ensureServer(
		target,
		createWindowOptions{
			cwd:        *cwd,
			name:       *name,
			args:       append([]string(nil), fs.Args()...),
			cellWidth:  cellWidth,
			cellHeight: cellHeight,
		},
		serverUpdatePolicyPrompt,
		false,
		width,
		height,
		false,
	); err != nil {
		fatal(err)
	}
	if *detached {
		if !*quiet {
			fmt.Fprintf(os.Stdout, "monkeymux: workspace %s started\r\n", target)
		}
		return
	}

	// Whether to update the helper was settled above; attaching must not ask
	// again.
	attachArgs := []string{"--update-policy", serverUpdatePolicyNever}
	if *noPrefix {
		attachArgs = append(attachArgs, "--no-prefix")
	}
	if *quiet {
		attachArgs = append(attachArgs, "--quiet")
	}
	attachArgs = append(attachArgs, target)
	attachCommand(attachArgs)
}

func listSessionsCommand(args []string) {
	fs := flag.NewFlagSet("list-workspaces", flag.ExitOnError)
	_ = fs.Parse(args)
	if fs.NArg() != 0 {
		usageAndExit()
	}
	sessions, err := listRunningSessions()
	if err != nil {
		fatal(err)
	}
	if len(sessions) == 0 {
		fmt.Fprintln(os.Stdout, "no MonkeyMux workspaces")
		return
	}
	slices.SortFunc(sessions, func(a, b runningSessionInfo) int {
		return cmp.Compare(a.name, b.name)
	})
	for _, session := range sessions {
		active := ""
		for _, window := range session.windows {
			if window.Active {
				active = firstNonEmptyString(
					window.PaneTitle,
					window.Name,
					window.CurrentCommand,
				)
				break
			}
		}
		clientLabel := "clients"
		if session.attachCount == 1 {
			clientLabel = "client"
		}
		fmt.Fprintf(
			os.Stdout,
			"%s: %d windows (%d %s)",
			safeDisplayText(session.name),
			len(session.windows),
			session.attachCount,
			clientLabel,
		)
		if active != "" {
			fmt.Fprintf(os.Stdout, " [active: %s]", safeDisplayText(active))
		}
		fmt.Fprintln(os.Stdout)
	}
}

func killSessionCommand(args []string) {
	fs := flag.NewFlagSet("kill-workspace", flag.ExitOnError)
	target := fs.String("t", "", "target workspace")
	_ = fs.Parse(args)
	if fs.NArg() != 0 {
		usageAndExit()
	}
	session := strings.TrimSpace(*target)
	if session == "" {
		sessions, err := listRunningSessions()
		if err != nil {
			fatal(err)
		}
		if len(sessions) != 1 {
			fatal(errors.New("specify a workspace with -t"))
		}
		session = sessions[0].name
	}
	if err := validateSessionName(session); err != nil {
		fatal(err)
	}
	if _, err := queryRunningServerStatus(session); err != nil {
		fatal(fmt.Errorf("workspace %q is not running", session))
	}
	if err := requestServerShutdown(session); err != nil {
		fatal(err)
	}
	if !waitForServerExit(session, serverExitWaitTimeout) {
		fatal(fmt.Errorf("workspace %q did not stop", session))
	}
	fmt.Fprintf(os.Stdout, "monkeymux: workspace %s stopped\r\n", safeDisplayText(session))
}

func defaultAttachSession(reader io.Reader, writer io.Writer, offerRecovery bool) (string, error) {
	sessions, err := listRunningSessions()
	if err != nil {
		return "", err
	}
	saved := len(sessions) == 0 && offerRecovery
	if saved {
		sessions = savedSessions()
	}
	if len(sessions) == 0 {
		return "main", nil
	}
	if len(sessions) == 1 {
		return sessions[0].name, nil
	}
	slices.SortFunc(sessions, func(a, b runningSessionInfo) int {
		return cmp.Or(cmp.Compare(b.lastActive, a.lastActive), cmp.Compare(a.name, b.name))
	})
	if file, ok := reader.(*os.File); ok && !term.IsTerminal(int(file.Fd())) {
		return "", errors.New("multiple workspaces are running; specify one with -t")
	}

	if saved {
		fmt.Fprintln(writer, "Saved MonkeyMux workspaces:")
	} else {
		fmt.Fprintln(writer, "MonkeyMux workspaces:")
	}
	for index, session := range sessions {
		if saved {
			fmt.Fprintf(writer, "  %d. %s  %d windows\r\n", index+1, safeDisplayText(session.name), session.savedWindowCount)
			continue
		}
		fmt.Fprintf(
			writer,
			"  %d. %s  %d windows, %d clients\r\n",
			index+1,
			safeDisplayText(session.name),
			len(session.windows),
			session.attachCount,
		)
	}
	fmt.Fprintf(writer, "Attach [1], or enter a new workspace name: ")
	line, err := bufio.NewReader(reader).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	selection := strings.TrimSpace(line)
	if selection == "" {
		return sessions[0].name, nil
	}
	if index, parseErr := strconv.Atoi(selection); parseErr == nil {
		if index < 1 || index > len(sessions) {
			return "", fmt.Errorf("workspace selection %d is out of range", index)
		}
		return sessions[index-1].name, nil
	}
	if err := validateSessionName(selection); err != nil {
		return "", err
	}
	return selection, nil
}

func listRunningSessions() ([]runningSessionInfo, error) {
	runDir, err := runtimeDirectory()
	if err != nil {
		return nil, err
	}
	entries, err := os.ReadDir(runDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	sessions := make([]runningSessionInfo, 0)
	for _, entry := range entries {
		if entry.IsDir() ||
			!isWorkspaceSocketName(entry.Name()) {
			continue
		}
		session, err := querySessionAtSocket(filepath.Join(runDir, entry.Name()))
		if err != nil || strings.TrimSpace(session.name) == "" {
			continue
		}
		sessions = append(sessions, session)
	}
	return sessions, nil
}

// isWorkspaceSocketName tells workspace sockets from the native chat bridges
// beside them, which do not answer workspace requests.
func isWorkspaceSocketName(name string) bool {
	return strings.HasPrefix(name, "monkeymux-") && !strings.HasPrefix(name, "monkeymux-acp-") &&
		strings.HasSuffix(name, ".sock")
}

func querySessionAtSocket(path string) (runningSessionInfo, error) {
	return querySessionAtSocketWithin(path, socketTimeout)
}

func querySessionAtSocketWithin(path string, timeout time.Duration) (runningSessionInfo, error) {
	conn, err := net.DialTimeout("unix", path, 150*time.Millisecond)
	if err != nil {
		return runningSessionInfo{}, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(timeout))
	if err := json.NewEncoder(conn).Encode(controlMessage{Role: "control"}); err != nil {
		return runningSessionInfo{}, err
	}

	decoder := json.NewDecoder(conn)
	info := runningSessionInfo{}
	// Track receipt rather than content: a server with no windows omits the
	// "windows" field, so waiting for a non-nil slice would stall until the
	// socket deadline.
	sawWindows := false
	for info.name == "" || !sawWindows {
		var response controlResponse
		if err := decoder.Decode(&response); err != nil {
			return runningSessionInfo{}, err
		}
		switch response.Type {
		case "hello":
			info.name = response.Session
			info.attachCount = response.AttachCount
		case "window_list":
			sawWindows = true
			info.windows = response.Windows
			for _, window := range response.Windows {
				if window.LastActivityEpochSeconds > info.lastActive {
					info.lastActive = window.LastActivityEpochSeconds
				}
			}
		}
	}
	return info, nil
}

func validateSessionName(value string) error {
	if strings.TrimSpace(value) == "" {
		return errors.New("workspace name cannot be empty")
	}
	if len(value) > 128 {
		return errors.New("workspace name is too long")
	}
	for _, character := range value {
		if character < 0x20 || character == 0x7f {
			return errors.New("workspace name cannot contain control characters")
		}
	}
	return nil
}

func safeDisplayText(value string) string {
	return strings.Map(func(character rune) rune {
		if character < 0x20 || character == 0x7f {
			return -1
		}
		return character
	}, value)
}

func controlCommand(args []string) {
	fs := flag.NewFlagSet("control", flag.ExitOnError)
	jsonMode := fs.Bool("json", false, "use newline-delimited JSON")
	_ = fs.String("cwd", "", "ignored; only attach starts workspaces")
	_ = fs.Parse(args)
	if fs.NArg() != 1 || !*jsonMode {
		usageAndExit()
	}
	session := fs.Arg(0)

	conn, err := dialSession(session)
	if err != nil {
		fatal(fmt.Errorf("monkeymux workspace %q is not running; attach before opening control", session))
	}
	defer conn.Close()

	hello := controlMessage{Role: "control", Session: session}
	if err := json.NewEncoder(conn).Encode(hello); err != nil {
		fatal(err)
	}

	errs := make(chan error, 2)
	go func() {
		_, err := io.Copy(os.Stdout, conn)
		errs <- err
	}()
	go func() {
		_, err := io.Copy(conn, os.Stdin)
		errs <- err
	}()

	if err := <-errs; err != nil && !errors.Is(err, io.EOF) {
		fatal(err)
	}
}

func serveCommand(args []string) {
	defer holdRunningBuild()()
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	session := fs.String("session", "", "workspace name")
	// Accepted so the flag set does not reject it; the session name itself
	// remains authoritative. It exists to identify this process's session in
	// its command line.
	_ = fs.String("session-token", "", "workspace identity token")
	cwd := fs.String("cwd", "", "initial working directory")
	name := fs.String("name", "", "initial window name")
	command := fs.String("command", "", "initial command")
	restoreFile := fs.String("restore-file", "", "window restore snapshot")
	envFile := fs.String("env-file", "", "initial window environment file")
	argsBase64 := fs.String("args-base64", "", "base64-encoded initial argv")
	width := fs.Int("width", defaultColumns, "initial terminal columns")
	height := fs.Int("height", defaultRows, "initial terminal rows")
	cellWidth := fs.Int("cell-width", 0, "initial terminal cell pixel width")
	cellHeight := fs.Int("cell-height", 0, "initial terminal cell pixel height")
	themeHintBase64 := fs.String("theme-hint-base64", "", "base64-encoded terminal theme reports")
	capabilityHintBase64 := fs.String("capability-hint-base64", "", "base64-encoded terminal capability reports")
	orchestratorMcpFlag := fs.String("orchestrator-mcp", "", "workspace orchestrator MCP mode: on or off")
	_ = fs.Parse(args)
	if strings.TrimSpace(*session) == "" {
		usageAndExit()
	}
	orchestratorMcpOverride, err := parseOrchestratorMcpFlag(*orchestratorMcpFlag)
	if err != nil {
		fatal(err)
	}
	themeHint, err := decodeHintBase64(*themeHintBase64, themeHintLimitBytes, "theme")
	if err != nil {
		fatal(err)
	}
	capabilityHint, err := decodeHintBase64(*capabilityHintBase64, capabilityHintLimitBytes, "capability")
	if err != nil {
		fatal(err)
	}
	restore, err := readRestoreFile(*restoreFile)
	if err != nil {
		fatal(err)
	}
	initialEnv, err := readInitialEnvFile(*envFile)
	if err != nil {
		fatal(err)
	}
	initialArgs, err := decodeArgsBase64(*argsBase64)
	if err != nil {
		fatal(err)
	}
	if err := serveSession(*session, createWindowOptions{
		cwd:             *cwd,
		name:            *name,
		command:         *command,
		args:            initialArgs,
		env:             initialEnv,
		themeHint:       themeHint,
		capabilityHint:  capabilityHint,
		cellWidth:       *cellWidth,
		cellHeight:      *cellHeight,
		orchestratorMcp: orchestratorMcpOverride,
		mcpUnverified:   strings.EqualFold(strings.TrimSpace(*orchestratorMcpFlag), "unverified"),
	}, restore, *width, *height); err != nil {
		fatal(err)
	}
}

// decodeHintBase64 decodes a base64 attach hint (theme or capability) bounded
// by [limit]; [label] names the hint in errors.
func decodeHintBase64(encoded string, limit int, label string) ([]byte, error) {
	encoded = strings.TrimSpace(encoded)
	if encoded == "" {
		return nil, nil
	}
	decoded, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil, fmt.Errorf("invalid %s hint: %w", label, err)
	}
	if len(decoded) > limit {
		return nil, fmt.Errorf("%s hint is too large", label)
	}
	return decoded, nil
}

// hintDataFromString keeps a raw attach hint when it is non-empty and within
// [limit] bytes.
func hintDataFromString(data string, limit int) []byte {
	data = strings.TrimSpace(data)
	if data == "" || len(data) > limit {
		return nil
	}
	return []byte(data)
}

func decodeArgsBase64(encoded string) ([]string, error) {
	encoded = strings.TrimSpace(encoded)
	if encoded == "" {
		return nil, nil
	}
	decoded, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil, fmt.Errorf("invalid initial argv: %w", err)
	}
	if len(decoded) > 1024*1024 {
		return nil, errors.New("initial argv is too large")
	}
	var args []string
	if err := json.Unmarshal(decoded, &args); err != nil {
		return nil, fmt.Errorf("invalid initial argv: %w", err)
	}
	if len(args) > 4096 {
		return nil, errors.New("initial argv has too many arguments")
	}
	return args, nil
}

func gcCommand() {
	runDir, err := runtimeDirectory()
	if err != nil {
		fatal(err)
	}
	entries, err := os.ReadDir(runDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return
		}
		fatal(err)
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasPrefix(entry.Name(), "monkeymux-") {
			continue
		}
		path := filepath.Join(runDir, entry.Name())
		// Only sockets are probed by dialling. The sibling .pid and .lock files
		// are never dialable, so probing them here would delete the bookkeeping
		// of a perfectly healthy server, and restore snapshots are deleted by
		// the helper that wrote them unless it died mid-upgrade.
		switch filepath.Ext(entry.Name()) {
		case ".pid", ".lock":
			clearStalePIDFile(path, "")
			continue
		case ".json":
			// Upgrade snapshots left behind by a helper that died mid-restart.
			// Snapshots still being handed to a starting server are kept,
			// otherwise gc would make that server come up empty.
			if strings.HasPrefix(entry.Name(), "monkeymux-restore-") {
				removeAbandonedFile(path, abandonedRestoreFileAge)
			}
			continue
		case ".staging":
			// Residue of a helper that died while installing a lock file.
			removeAbandonedFile(path, abandonedPIDFileAge)
			continue
		case ".takeover":
			// Residue of a helper that died while reclaiming a session file.
			clearAbandonedTakeoverGuard(path)
			continue
		case ".sock":
			// gcAcpArtifacts below judges ACP bridge sockets, which a refused
			// dial alone does not prove abandoned.
			if strings.HasPrefix(entry.Name(), "monkeymux-acp-") {
				continue
			}
		default:
			continue
		}
		identity, _ := socketFileIdentity(path)
		conn, err := net.DialTimeout("unix", path, 150*time.Millisecond)
		if err == nil {
			_ = conn.Close()
			continue
		}
		if isStaleUnixSocketError(err) {
			removeSocketPathIfUnchanged(path, identity)
		}
	}
	gcAcpArtifacts(runDir)
}

// removeAbandonedFile deletes [path] once it has not been modified for [age].
func removeAbandonedFile(path string, age time.Duration) {
	info, err := os.Stat(path)
	if err != nil || time.Since(info.ModTime()) < age {
		return
	}
	_ = os.Remove(path)
}

type ensureServerReplacement struct {
	restore        *serverRestore
	oldPID         pidRecord
	legacyHandoff  bool
	keepOldProcess bool
}

func ensureServer(
	session string,
	initialWindow createWindowOptions,
	updatePolicy string,
	startInYoloMode bool,
	width int,
	height int,
	existingOnly bool,
) error {
	_, err := ensureServerWithCreateOnly(
		session,
		initialWindow,
		updatePolicy,
		startInYoloMode,
		width,
		height,
		existingOnly,
		false,
		nil,
	)
	return err
}

func ensureServerCreateOnly(
	session string,
	initialWindow createWindowOptions,
	width int,
	height int,
) (bool, error) {
	return ensureServerWithCreateOnly(
		session,
		initialWindow,
		serverUpdatePolicyNever,
		false,
		width,
		height,
		false,
		true,
		nil,
	)
}

func ensureServerWithCreateOnly(
	session string,
	initialWindow createWindowOptions,
	updatePolicy string,
	startInYoloMode bool,
	width int,
	height int,
	existingOnly bool,
	createOnly bool,
	recoveryChoice *string,
) (bool, error) {
	unlock, err := acquireSessionLock(session)
	if err != nil {
		return false, err
	}
	defer unlock()

	var replacement *ensureServerReplacement
	status, statusErr := queryRunningServerStatusWithRetry(session)
	switch {
	case statusErr == nil:
		if createOnly {
			return false, errSessionAlreadyExists
		}
		outcome, err := prepareRunningServerReplacement(
			session,
			status,
			updatePolicy,
			startInYoloMode,
		)
		if err != nil || outcome == nil {
			return false, err
		}
		replacement = outcome
	case existingOnly:
		return false, fmt.Errorf("MonkeyMux workspace %q is not running", session)
	default:
		owner, ownership := sessionServerOwner(session)
		if ownership != pidOwnershipGone {
			// A previous serve still owns the windows but the socket path is not
			// answering. Stealing the path would orphan those windows forever and
			// surface a brand-new one-window workspace to MonkeySSH.
			if recovered, recoverErr := queryRunningServerStatusWithRetry(session); recoverErr == nil {
				if createOnly {
					return false, errSessionAlreadyExists
				}
				outcome, err := prepareRunningServerReplacement(
					session,
					recovered,
					updatePolicy,
					startInYoloMode,
				)
				if err != nil || outcome == nil {
					return false, err
				}
				replacement = outcome
			} else {
				return false, fmt.Errorf(
					"MonkeyMux workspace %q is running (%s) but not accepting connections",
					session,
					describeSessionOwner(owner, ownership),
				)
			}
		}
	}

	socket, err := socketPath(session)
	if err != nil {
		return false, err
	}
	// Final ownership check immediately before unlinking the path. On Windows
	// AF_UNIX, removing a live socket steals the name while the old process and
	// all of its ConPTY windows keep running unreachable.
	if current, err := queryRunningServerStatus(session); err == nil {
		if createOnly {
			return false, errSessionAlreadyExists
		}
		var currentPID pidRecord
		if updatePolicy == serverUpdatePolicyForce && replacement != nil {
			currentPID, _ = sessionServerOwner(session)
		}
		keep, err := keepRespondingServerBeforeReplacement(current, currentPID, replacement, updatePolicy)
		if err != nil {
			return false, err
		}
		if keep {
			return false, nil
		}
	}
	if replacement != nil && replacement.legacyHandoff {
		// Helpers predating shutdown keep accepting until their path is
		// explicitly removed. The replacement's republish loop repairs the path
		// if that outgoing helper later unlinks it during close.
		_ = os.Remove(socket)
	} else {
		removeAbandonedSessionSocket(socket)
	}

	exe, releaseExecutable, err := daemonExecutable()
	if err != nil {
		return false, err
	}
	defer releaseExecutable()
	serveArgs := []string{
		"serve",
		// A whitespace-free identity for the session, so another helper can
		// tell from this command line which session is served no matter what
		// the name contains. It precedes the name deliberately: the name is
		// user supplied, and a name containing its own --session-token would
		// otherwise shadow this one. See processImageServesSession.
		"--session-token", sessionToken(session),
		"--session", session,
	}
	if width > 0 && height > 0 {
		serveArgs = append(serveArgs, "--width", strconv.Itoa(width), "--height", strconv.Itoa(height))
	}
	if validCellPixelSize(initialWindow.cellWidth, initialWindow.cellHeight) {
		serveArgs = append(
			serveArgs,
			"--cell-width", strconv.Itoa(initialWindow.cellWidth),
			"--cell-height", strconv.Itoa(initialWindow.cellHeight),
		)
	}
	var restore *serverRestore
	var previousPID pidRecord
	if replacement != nil {
		restore = replacement.restore
		if !replacement.keepOldProcess {
			previousPID = replacement.oldPID
		}
	} else if recoveryChoice != nil {
		// Every attach checks under the lock, even after a failed or empty
		// probe. Explicit new-workspace requests bypass recovery.
		restore, err = resolveRecovery(session, *recoveryChoice)
		if err != nil {
			return false, err
		}
	}
	if restore != nil && len(restore.Windows) > 0 {
		path, err := writeRestoreFile(session, restore)
		if err != nil {
			return false, fmt.Errorf(
				"monkeymux: could not write restore snapshot for workspace %q: %w",
				session,
				err,
			)
		}
		defer os.Remove(path)
		serveArgs = append(serveArgs, "--restore-file", path)
	}
	// When restoring an existing workspace, ignore the attach-time launch
	// command/name/cwd so auto-connect cannot collapse the session to one
	// fresh agent window.
	if restore == nil || len(restore.Windows) == 0 {
		if strings.TrimSpace(initialWindow.cwd) != "" {
			serveArgs = append(serveArgs, "--cwd", initialWindow.cwd)
		}
		if strings.TrimSpace(initialWindow.name) != "" {
			serveArgs = append(serveArgs, "--name", initialWindow.name)
		}
		if strings.TrimSpace(initialWindow.command) != "" {
			serveArgs = append(serveArgs, "--command", initialWindow.command)
		}
		if len(initialWindow.args) > 0 {
			encodedArgs, err := json.Marshal(initialWindow.args)
			if err != nil {
				return false, err
			}
			serveArgs = append(
				serveArgs,
				"--args-base64",
				base64.StdEncoding.EncodeToString(encodedArgs),
			)
		}
		if len(initialWindow.env) > 0 {
			envPath, err := writeInitialEnvFile(session, initialWindow.env)
			if err != nil {
				return false, fmt.Errorf(
					"monkeymux: could not write initial environment for workspace %q: %w",
					session,
					err,
				)
			}
			defer os.Remove(envPath)
			serveArgs = append(serveArgs, "--env-file", envPath)
		}
	}
	if len(initialWindow.themeHint) > 0 {
		serveArgs = append(serveArgs, "--theme-hint-base64", base64.StdEncoding.EncodeToString(initialWindow.themeHint))
	}
	if len(initialWindow.capabilityHint) > 0 {
		serveArgs = append(
			serveArgs,
			"--capability-hint-base64",
			base64.StdEncoding.EncodeToString(initialWindow.capabilityHint),
		)
	}
	if initialWindow.orchestratorMcp != nil {
		serveArgs = append(
			serveArgs,
			"--orchestrator-mcp",
			orchestratorMcpFlagValue(*initialWindow.orchestratorMcp, initialWindow.mcpUnverified),
		)
	}
	daemonEnv := withoutWorkspaceIdentity(os.Environ())
	buildServeCmd := func() *exec.Cmd {
		c := exec.Command(exe, serveArgs...)
		c.Stdin = nil
		c.Stdout = nil
		c.Stderr = nil
		c.Env = daemonEnv
		return c
	}
	// Detach the server so it outlives the launching shell (the POSIX analog is
	// setsid). detachedDaemonSysProcAttrs returns the strategies to try in
	// order; on Windows the first requests a job-object breakaway that some
	// hosts disallow, so a fresh command is started for each fallback attempt.
	var cmd *exec.Cmd
	var startErr error
	for _, attr := range detachedDaemonSysProcAttrs() {
		candidate := buildServeCmd()
		candidate.SysProcAttr = attr
		if err := candidate.Start(); err != nil {
			startErr = err
			continue
		}
		cmd = candidate
		startErr = nil
		break
	}
	if startErr != nil {
		return false, startErr
	}
	startedPID := 0
	if cmd.Process != nil {
		startedPID = cmd.Process.Pid
	}
	_ = cmd.Process.Release()

	deadline := time.Now().Add(socketTimeout)
	for time.Now().Before(deadline) {
		status, err := queryRunningServerStatus(session)
		if err == nil && status.version == monkeyMuxVersion {
			// Only signal a process still proven to be the previous server.
			// The old pid may have been recycled while it shut down — possibly
			// onto the replacement that just answered this dial.
			if previousPID.pid != startedPID &&
				previousPID.confirmedOwner(session) {
				terminateProcessID(previousPID.pid, confirmedServerProcess(previousPID, session))
			}
			return true, nil
		}
		time.Sleep(50 * time.Millisecond)
	}
	return false, fmt.Errorf("monkeymux server did not start for workspace %q", session)
}

// prepareRunningServerReplacement decides whether a running helper should be
// replaced. A nil outcome means the caller should keep using the existing
// server. A non-nil outcome means the caller may start a replacement server
// using the captured restore snapshot.
func prepareRunningServerReplacement(
	session string,
	status runningServerStatus,
	updatePolicy string,
	startInYoloMode bool,
) (*ensureServerReplacement, error) {
	// A stale client may pass always or force. Neither permits replacing
	// a newer server. A deliberate Mac downgrade only changes new launches.
	if helperNewer(status.version, monkeyMuxVersion) {
		return nil, nil
	}
	if status.version == monkeyMuxVersion && updatePolicy != serverUpdatePolicyForce {
		return nil, nil
	}
	if !shouldUpdateRunningServer(
		os.Stdin,
		os.Stderr,
		session,
		status,
		updatePolicy,
	) {
		return nil, nil
	}
	restore := collectServerRestore(session, status)
	if restore != nil {
		restore.StartInYoloMode = startInYoloMode
	}
	// Never replace a live multi-window server with an empty/auto-connect
	// session just because the snapshot failed. That is how Windows hosts
	// "lose all windows" after a helper upgrade or reconnect race.
	if restore == nil || len(restore.Windows) == 0 {
		fmt.Fprintf(
			os.Stderr,
			"monkeymux: could not snapshot workspace %q; keeping helper %s\r\n",
			session,
			status.displayVersion(),
		)
		return nil, errServerUpdateNoSnapshot
	}
	oldPID, _ := sessionServerOwner(session)
	if restoreHasNativeAcpWindows(restore) {
		// Native ACP bridges live inside the outgoing helper. Keep that process
		// as a private bridge host, but close its terminal windows now that their
		// restore state is captured. The replacement recreates every window and
		// points native placeholders at the same live bridge sockets.
		if err := requestNativeAcpUpgradeHandoff(session, restore); err != nil {
			fmt.Fprintf(
				os.Stderr,
				"monkeymux: could not preserve native agent windows for workspace %q; keeping helper %s\r\n",
				session,
				status.displayVersion(),
			)
			return nil, fmt.Errorf("%w: %v", errServerUpdateNativeAcpHandoff, err)
		}
		fmt.Fprintf(
			os.Stderr,
			"monkeymux: handing live native agent windows from helper %s to helper %s\r\n",
			status.displayVersion(),
			monkeyMuxVersion,
		)
		return &ensureServerReplacement{
			restore:        restore,
			oldPID:         oldPID,
			legacyHandoff:  true,
			keepOldProcess: true,
		}, nil
	}
	if status.supportsCapability("shutdown") {
		// Capture pane identities while their ancestry still leads to the old
		// server. Shutdown can orphan them, and bare pids can be recycled before
		// escalation. An unconfirmed server never authorizes process signals.
		stillOwner := confirmedServerProcess(oldPID, session)
		var panes []replacementPaneGroup
		if stillOwner() {
			panes = captureReplacementPaneGroups(restore, oldPID.pid)
			if !stillOwner() {
				panes = nil
			}
		}
		// Keep the last durable checkpoint until the replacement publishes
		// its own. The transfer snapshot only lives in the runtime directory.
		if err := requestServerShutdownWithRecovery(session, true); err != nil {
			// An unresponsive helper may never acknowledge shutdown. Preserve
			// the error while still attempting identity-checked forced recovery.
			fmt.Fprintf(os.Stderr, "monkeymux: shutdown request failed: %v; waiting for helper exit\r\n", err)
		}
		forced, err := stopServerForReplacement(
			func(timeout time.Duration) bool {
				return waitForServerProcessExit(session, oldPID, timeout)
			},
			func() bool {
				return terminateConfirmedServer(
					func() pidOwnership { return pidRecordOwnership(oldPID, session) },
					func() bool { return terminateProcessID(oldPID.pid, stillOwner) },
				)
			},
			func() { reapReplacementPaneGroups(panes) },
		)
		if err != nil {
			fmt.Fprintf(
				os.Stderr,
				"monkeymux: running workspace did not exit after forced stop; continuing with helper %s\r\n",
				status.displayVersion(),
			)
			return nil, err
		}
		if forced {
			fmt.Fprintf(
				os.Stderr,
				"monkeymux: force-stopped unresponsive helper %s; starting helper %s\r\n",
				status.displayVersion(),
				monkeyMuxVersion,
			)
		}
	} else {
		fmt.Fprintf(
			os.Stderr,
			"monkeymux: abandoning helper %s socket and starting helper %s\r\n",
			status.displayVersion(),
			monkeyMuxVersion,
		)
	}
	return &ensureServerReplacement{
		restore:       restore,
		oldPID:        oldPID,
		legacyHandoff: !status.supportsCapability("shutdown"),
	}, nil
}

// keepRespondingServerBeforeReplacement guards the last socket ownership check.
// After a forced shutdown, a different known pid means another attach replaced
// the server; keep it regardless of version. The same (or unknown) pid must fail
// closed with the still-alive error, never unlink a responding Windows socket.
// Legacy and native ACP handoffs intentionally retain the outgoing process, so
// they may take over its socket even when both helpers have the same version.
func keepRespondingServerBeforeReplacement(
	current runningServerStatus,
	currentPID pidRecord,
	replacement *ensureServerReplacement,
	updatePolicy string,
) (bool, error) {
	if replacement == nil || helperNewer(current.version, monkeyMuxVersion) {
		return true, nil
	}
	if updatePolicy != serverUpdatePolicyForce {
		return current.version == monkeyMuxVersion, nil
	}
	if currentPID.pid > 0 && replacement.oldPID.pid > 0 && currentPID.pid != replacement.oldPID.pid {
		return true, nil
	}
	if replacement.legacyHandoff || replacement.keepOldProcess {
		return false, nil
	}
	return false, errServerUpdateStillAlive
}

// Keep the original start identity through every escalation. A reused PID,
// an exec into another program, or an unavailable ownership probe stops signals.
func confirmedServerProcess(owner pidRecord, session string) func() bool {
	return confirmedServerProcessWithQueries(
		func() processSnapshot { return inspectReplacementProcess(owner.pid) },
		func() pidOwnership { return pidRecordOwnership(owner, session) },
	)
}

func confirmedServerProcessWithQueries(inspect func() processSnapshot, ownership func() pidOwnership) func() bool {
	original := inspect()
	return func() bool {
		if !original.known || !original.running || original.started.IsZero() || ownership() != pidOwnershipLive {
			return false
		}
		current := inspect()
		return current.known && current.running && current.started.Equal(original.started)
	}
}

// A failed signal can mean the owner exited after the first check. Only proof
// that it is gone authorizes orphan cleanup; live and unknown remain blocked.
func terminateConfirmedServer(ownership func() pidOwnership, terminate func() bool) bool {
	switch ownership() {
	case pidOwnershipGone:
		return true
	case pidOwnershipLive:
		return terminate() || (allowExitAfterFailedTermination && ownership() == pidOwnershipGone)
	default:
		return false
	}
}

// stopServerForReplacement escalates only after the full graceful wait. The
// caller supplies identity-checked signals; keeping the exit observer separate
// lets tests cover hung helpers without killing a real server. Reap captured
// panes only when termination succeeds or the old owner is proven gone, since
// unknown ownership must leave the running helper and its panes untouched.
func stopServerForReplacement(
	confirmExit func(time.Duration) bool,
	terminate func() bool,
	reap func(),
) (bool, error) {
	if confirmExit(serverExitWaitTimeout) {
		return false, nil
	}
	if !terminate() {
		return false, errServerUpdateStillAlive
	}
	reap()
	if !confirmExit(serverForcedExitWaitTimeout) {
		return true, errServerUpdateStillAlive
	}
	return true, nil
}

func queryRunningServerStatusWithRetry(
	session string,
) (runningServerStatus, error) {
	var lastErr error
	for attempt := 0; attempt < ensureServerDialAttempts; attempt++ {
		status, err := queryRunningServerStatus(session)
		if err == nil {
			return status, nil
		}
		lastErr = err
		// Fast path for cold start: if the socket path does not exist and no
		// live server owns the session PID, do not waste 350 ms retrying.
		if attempt == 0 && errors.Is(err, os.ErrNotExist) {
			if _, ownership := sessionServerOwner(session); ownership == pidOwnershipGone {
				break
			}
		}
		if attempt+1 < ensureServerDialAttempts {
			time.Sleep(ensureServerDialInterval)
		}
	}
	if lastErr == nil {
		lastErr = errors.New("monkeymux server did not respond")
	}
	return runningServerStatus{}, lastErr
}

func sessionMetadataPath(session string, suffix string) (string, error) {
	socket, err := socketPath(session)
	if err != nil {
		return "", err
	}
	return strings.TrimSuffix(socket, ".sock") + suffix, nil
}

func sessionPIDPath(session string) (string, error) {
	return sessionMetadataPath(session, ".pid")
}

func sessionLockPath(session string) (string, error) {
	return sessionMetadataPath(session, ".lock")
}

func acquireSessionLock(session string) (func(), error) {
	path, err := sessionLockPath(session)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	deadline := time.Now().Add(ensureServerLockTimeout)
	var nextStaleCheck time.Time
	for clears := 0; ; {
		record, acquired, err := installSessionLockFile(path)
		if errors.Is(err, os.ErrNotExist) && time.Now().Before(deadline) {
			// A concurrent cleanup may remove the per-user runtime directory
			// after the initial MkdirAll. Recreate it and retry the same lock
			// generation instead of failing an otherwise valid contender.
			if mkdirErr := os.MkdirAll(filepath.Dir(path), 0o700); mkdirErr != nil {
				return nil, mkdirErr
			}
			continue
		}
		if err != nil {
			return nil, err
		}
		if acquired {
			var unlockOnce sync.Once
			return func() {
				// An unlock callback owns exactly one acquisition. Making it
				// idempotent prevents a stale second invocation from deleting a
				// later same-process holder, whose lock necessarily has the same pid.
				unlockOnce.Do(func() {
					_ = removePIDFileIfUnchanged(path, record)
				})
			}, nil
		}
		// Validating the holder can cost a process lookup, so throttle it
		// rather than repeating it on every retry. The holder of a lock is an
		// ordinary helper process rather than this session's server, so no
		// session is expected in its command line.
		if now := time.Now(); !now.Before(nextStaleCheck) {
			nextStaleCheck = now.Add(sessionLockStaleCheckInterval)
			if clearStalePIDFile(path, "") && clears < ensureServerLockClearRetries {
				// Claim the freed name immediately: the deadline may already
				// have passed, and failing now would report a timeout for a
				// lock nobody holds any more.
				clears++
				continue
			}
		}
		if time.Now().After(deadline) {
			return nil, fmt.Errorf(
				"timeout waiting for MonkeyMux workspace %q lock",
				session,
			)
		}
		time.Sleep(ensureServerLockRetryWait)
	}
}

// sessionLockStagingSequence makes each lock installation attempt use a
// distinct staging file, even when several run concurrently in one process.
var sessionLockStagingSequence atomic.Uint64

// installSessionLockFile publishes a lock file that already names its holder.
// The file is written under a private name and hard linked into place, because
// link fails when the target exists just as an exclusive create does, but never
// exposes an empty file: a lock that was visible before its pid was written
// could be mistaken by another helper for the residue of a crash and reclaimed
// while its holder was still inside the critical section. Filesystems without
// hard links fall back to an exclusive create.
func installSessionLockFile(path string) (pidRecord, bool, error) {
	sequence := sessionLockStagingSequence.Add(1)
	// Keep the file as a bare pid so older helpers sharing this runtime
	// directory can parse it.
	contents := []byte(strconv.Itoa(os.Getpid()) + "\n")
	// The staging name is unique per attempt, not merely per process: two
	// goroutines in one helper can contend for the same session, and sharing a
	// staging path would make them delete or fail to open each other's file.
	staging := fmt.Sprintf(
		"%s.%d.%d.staging",
		path,
		os.Getpid(),
		sequence,
	)
	if err := os.WriteFile(staging, contents, sessionLockFileMode); err != nil {
		return pidRecord{}, false, err
	}
	defer os.Remove(staging)

	switch err := os.Link(staging, path); {
	case err == nil:
		record, readErr := readPIDRecord(path)
		if readErr != nil {
			_ = os.Remove(path)
			return pidRecord{}, false, readErr
		}
		return record, true, nil
	case errors.Is(err, os.ErrExist):
		return pidRecord{}, false, nil
	}

	file, err := os.OpenFile(
		path,
		os.O_CREATE|os.O_EXCL|os.O_WRONLY,
		sessionLockFileMode,
	)
	if err != nil {
		if errors.Is(err, os.ErrExist) {
			return pidRecord{}, false, nil
		}
		return pidRecord{}, false, err
	}
	_, writeErr := file.Write(contents)
	closeErr := file.Close()
	if writeErr != nil || closeErr != nil {
		_ = os.Remove(path)
		return pidRecord{}, false, errors.Join(writeErr, closeErr)
	}
	record, readErr := readPIDRecord(path)
	if readErr != nil {
		_ = os.Remove(path)
		return pidRecord{}, false, readErr
	}
	return record, true, nil
}

func writeSessionPIDFile(session string, pid int) error {
	if pid <= 0 {
		return nil
	}
	path, err := sessionPIDPath(session)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	return os.WriteFile(
		path,
		[]byte(strconv.Itoa(pid)+"\n"),
		sessionPIDFileMode,
	)
}

func removeSessionPIDFile(session string) {
	path, err := sessionPIDPath(session)
	if err != nil {
		return
	}
	current, err := readPIDFile(path)
	if err != nil || current != os.Getpid() {
		return
	}
	_ = os.Remove(path)
}

// A record is only
// discarded once its process is confirmed gone: a file left behind by a server
// that died without cleaning up (SIGKILL, crash, host reboot) names a pid the
// operating system later recycles for an unrelated process, and trusting that
// pid makes ensureServer believe the session is served forever, so MonkeyMux
// can never start again and every attach falls back to a plain login shell.
// sessionServerOwner resolves who owns session's server, reclaiming the record
// when its process is confirmed gone. A file left behind by a server that died
// without cleaning up (SIGKILL, crash, host reboot) names a pid the operating
// system later recycles for an unrelated process, and trusting that pid makes
// ensureServer believe the session is served forever, so MonkeyMux can never
// start again and every attach falls back to a plain login shell. Ownership is
// therefore proven rather than assumed, in both directions.
func sessionServerOwner(session string) (pidRecord, pidOwnership) {
	path, err := sessionPIDPath(session)
	if err != nil {
		return pidRecord{}, pidOwnershipUnknown
	}
	// A reclaim that loses a race against another helper is retried against
	// whatever that helper installed rather than reported as "no owner".
	for attempt := 0; attempt < pidRecordResolveAttempts; attempt++ {
		record, err := readPIDRecord(path)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				return pidRecord{}, pidOwnershipGone
			}
			if clearAbandonedPIDFile(path) {
				return pidRecord{}, pidOwnershipGone
			}
			// Unreadable but too young to abandon: a transient read error must
			// not hand the session to a second server while the first one
			// still owns the windows.
			return pidRecord{}, pidOwnershipUnknown
		}
		ownership := pidRecordOwnership(record, session)
		if ownership != pidOwnershipGone {
			return record, ownership
		}
		if reclaimPIDFileIfUnchanged(path, record) {
			return pidRecord{}, pidOwnershipGone
		}
	}
	return pidRecord{}, pidOwnershipUnknown
}

// describeSessionOwner renders the owner for an error message. An owner that
// could not be resolved has no pid worth quoting.
func describeSessionOwner(owner pidRecord, ownership pidOwnership) string {
	if owner.pid <= 0 {
		return "owner unknown"
	}
	if ownership == pidOwnershipUnknown {
		return fmt.Sprintf("pid %d, unconfirmed", owner.pid)
	}
	return fmt.Sprintf("pid %d", owner.pid)
}

// pidRecord identifies the process that owns a session file. writtenAt is the
// file's modification time, which bounds when the recorded process must have
// started: the writer always starts before it writes, so a process that
// started later cannot be the writer.
type pidRecord struct {
	pid       int
	writtenAt time.Time
}

// pidOwnership is the confidence with which a session file's owner could be
// resolved. Ownership is never inferred from a failed lookup: reclaiming a
// session needs proof that the owner is gone, and terminating or deferring to
// one needs proof that it is alive.
type pidOwnership int

const (
	pidOwnershipGone pidOwnership = iota
	pidOwnershipUnknown
	pidOwnershipLive
)

// processSnapshot is what a platform could learn about a pid. When known is
// false nothing could be determined and no ownership decision may be based on
// it. started and image are zero when only part of the answer was available,
// and arguments reports whether image is the full command line or only the
// executable, which is all some platforms expose.
type processSnapshot struct {
	known     bool
	running   bool
	arguments bool
	started   time.Time
	image     string
}

func (r pidRecord) confirmedOwner(session string) bool {
	return r.pid > 0 && pidRecordOwnership(r, session) == pidOwnershipLive
}

// pidRecordOwnership resolves whether the process named by a session file is
// still that file's owner. session is the session the file belongs to when the
// owner is expected to be a server for it; the empty string asks only whether
// the process is a MonkeyMux helper at all, which is all that can be said
// about the holder of a session lock.
func pidRecordOwnership(record pidRecord, session string) pidOwnership {
	if record.pid <= 0 || !processIDAlive(record.pid) {
		return pidOwnershipGone
	}
	snapshot := inspectProcess(record.pid)
	if !snapshot.known {
		return pidOwnershipUnknown
	}
	if !snapshot.running {
		// Exited, or a zombie still waiting to be reaped by its parent.
		return pidOwnershipGone
	}
	if snapshot.image == "" {
		return pidOwnershipUnknown
	}
	if !processImageIsMonkeyMux(snapshot.image) {
		return pidOwnershipGone
	}
	if session != "" && snapshot.arguments &&
		processImageServesSession(snapshot.image, session) {
		// The command line names this session, which identifies the process
		// itself rather than merely its kind. Nothing else is needed, and in
		// particular no clock is consulted, so a host whose wall clock moved
		// can never mistake a live server for a recycled pid.
		return pidOwnershipLive
	}
	if processStartedAfterRecord(snapshot, record) {
		// A MonkeyMux process that did not identify itself as this session's
		// server, and that started after the record was written, cannot be the
		// process that wrote it: it inherited a recycled pid.
		return pidOwnershipGone
	}
	if session == "" || !snapshot.arguments {
		// Only the kind of process could be checked: the caller asked about a
		// lock, whose holder is an ordinary helper rather than a server, or
		// this platform does not expose command lines.
		return pidOwnershipLive
	}
	return pidOwnershipUnknown
}

// processStartedAfterRecord reports whether a process demonstrably started
// after a session file was written. The writer always starts before it writes,
// so this can only be true of a different process.
func processStartedAfterRecord(snapshot processSnapshot, record pidRecord) bool {
	if snapshot.started.IsZero() || record.writtenAt.IsZero() {
		return false
	}
	return snapshot.started.After(record.writtenAt.Add(pidRecordStartSlack))
}

// processImageIsMonkeyMux matches on the executable the process is running,
// not on its whole command line, so an editor or a grep that merely mentions
// the helper is not mistaken for one.
func processImageIsMonkeyMux(image string) bool {
	_, _, _, ok := parseHelperCommandLine(image)
	return ok
}

// parseHelperCommandLine splits a MonkeyMux command line into its executable,
// subcommand and remaining arguments, reporting whether it is one at all.
//
// A command line reaches this function already flattened into a single string,
// so an install path containing spaces (a home directory such as
// "/Users/Jane Doe") is indistinguishable from several arguments. The
// executable is therefore allowed to span leading words, up to the first one
// that looks like a flag. Failing to recognise a helper here is not harmless:
// it is read as proof that a live server is gone, and its windows would be
// orphaned by the replacement that follows.
func parseHelperCommandLine(
	image string,
) (executable string, subcommand string, arguments []string, ok bool) {
	fields := strings.Fields(image)
	for k := 1; k <= len(fields); k++ {
		if k > 1 && strings.HasPrefix(fields[k-1], "-") {
			// The executable cannot extend across a flag.
			break
		}
		candidate := strings.Join(fields[:k], " ")
		if !isMonkeyMuxExecutable(candidate) {
			continue
		}
		if k < len(fields) {
			return candidate, fields[k], fields[k+1:], true
		}
		return candidate, "", nil, true
	}
	return "", "", nil, false
}

func isMonkeyMuxExecutable(path string) bool {
	base := strings.TrimSuffix(strings.ToLower(filepath.Base(path)), ".exe")
	if base == "" || base == "." || base == string(filepath.Separator) {
		return false
	}
	if base == "monkeymux" {
		return true
	}
	// Tolerate a helper installed under another name by comparing with this
	// process, which is that same binary.
	exe, err := os.Executable()
	if err != nil {
		return false
	}
	self := strings.TrimSuffix(strings.ToLower(filepath.Base(exe)), ".exe")
	return self != "" && base == self
}

// processImageServesSession reports whether a command line is that of a
// MonkeyMux server for exactly this session. The helper installs under
// ~/.monkeyssh, so searching the command line for the name would match the
// install path for a session called "MonkeySSH"; and once a command line is
// flattened to a single string, argument boundaries are gone, so a name
// containing spaces or flag-like words cannot be recovered from it reliably.
// The server therefore also carries a whitespace-free token for its session,
// which is matched first. Servers predating that token fall back to the
// --session value, which is exact for every name that does not itself look
// like a flag.
func processImageServesSession(image string, session string) bool {
	session = strings.TrimSpace(session)
	if session == "" {
		return false
	}
	_, subcommand, arguments, ok := parseHelperCommandLine(image)
	if !ok || subcommand != "serve" {
		return false
	}
	if token, ok := flagArgumentValue(arguments, "session-token"); ok {
		return token == sessionToken(session)
	}
	value, ok := flagArgumentValue(arguments, "session")
	return ok && value == session
}

// flagArgumentValue returns the value of a flag in a command line that has
// already been flattened to a single string. A value is read up to the next
// flag-like argument, which recovers names containing spaces.
func flagArgumentValue(arguments []string, flag string) (string, bool) {
	for i, argument := range arguments {
		name, inline, hasInline := strings.Cut(argument, "=")
		if name != "--"+flag && name != "-"+flag {
			continue
		}
		if hasInline {
			return inline, inline != ""
		}
		value := arguments[i+1:]
		for end, word := range value {
			if strings.HasPrefix(word, "-") {
				value = value[:end]
				break
			}
		}
		joined := strings.Join(value, " ")
		return joined, joined != ""
	}
	return "", false
}

// clearStalePIDFile removes a session file whose owner is confirmed gone and
// reports whether it did. session may be empty; see pidRecordOwnership.
func clearStalePIDFile(path string, session string) bool {
	record, err := readPIDRecord(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false
		}
		return clearAbandonedPIDFile(path)
	}
	if pidRecordOwnership(record, session) != pidOwnershipGone {
		return false
	}
	return reclaimPIDFileIfUnchanged(path, record)
}

// sessionFileTakeoverGuardPath names the file that serialises reclaiming the
// session file at path.
func sessionFileTakeoverGuardPath(path string) string {
	return path + ".takeover"
}

// reclaimSessionFile runs remove, which unlinks path only while it still holds
// the residue it was validated against, under the takeover guard for path, and
// reports whether the file was removed.
//
// The re-check inside remove and the unlink are two steps by name, so on their
// own two helpers that both judged the same residue stale can interleave: the
// first unlinks it and installs its own live file, and the second, whose
// re-check passed a moment earlier, unlinks that live file and installs a
// second holder for the same session. Under the guard only one helper reclaims
// at a time, so the other's re-check sees the live file and declines. A helper
// that finds the guard taken reports no removal and retries later, by which
// time the file is either gone or live.
//
// The guard is itself a pid-bearing lock file, so one left by a helper that
// died mid-reclaim is cleared as soon as its holder is gone, and one whose
// holder cannot be resolved is cleared once it has outlived any live reclaim,
// which takes microseconds. A taken guard is waited for briefly rather than
// reported at once: callers that resolve an owner retry only a few times
// back to back, and would otherwise report an unresolved owner for a file
// that a moment later is plainly gone or live.
func reclaimSessionFile(path string, remove func() bool) bool {
	guard := sessionFileTakeoverGuardPath(path)
	for attempt := 0; ; attempt++ {
		record, acquired, err := installSessionLockFile(guard)
		if err != nil {
			return false
		}
		if acquired {
			defer func() { _ = removePIDFileIfUnchanged(guard, record) }()
			return remove()
		}
		if attempt == 0 {
			clearAbandonedTakeoverGuard(guard)
		}
		if attempt >= takeoverGuardWaitAttempts {
			return false
		}
		time.Sleep(takeoverGuardWaitInterval)
	}
}

// reclaimPIDFileIfUnchanged is removePIDFileIfUnchanged for a file another
// helper wrote: the removal is serialised by the file's takeover guard.
func reclaimPIDFileIfUnchanged(path string, record pidRecord) bool {
	return reclaimSessionFile(path, func() bool {
		return removePIDFileIfUnchanged(path, record)
	})
}

// clearAbandonedTakeoverGuard removes a takeover guard whose holder is gone,
// or which is old enough that no live reclaim can still be holding it. This
// is the one removal that has no guard of its own; the window it leaves is a
// reclaim racing the residue of a dead helper, never a live holder's file.
func clearAbandonedTakeoverGuard(guard string) {
	record, err := readPIDRecord(guard)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return
		}
		if info, statErr := os.Stat(guard); statErr == nil &&
			time.Since(info.ModTime()) >= abandonedPIDFileAge {
			_ = removeUnparseablePIDFileIfUnchanged(guard, info.ModTime())
		}
		return
	}
	if time.Since(record.writtenAt) >= abandonedPIDFileAge ||
		pidRecordOwnership(record, "") == pidOwnershipGone {
		_ = removePIDFileIfUnchanged(guard, record)
	}
}

// removePIDFileIfUnchanged deletes path only while it still holds the record
// that was validated. Resolving an owner can take a process lookup, and in that
// window another helper may have reclaimed the file and become its live owner;
// unlinking by name alone would delete that helper's file and let two helpers
// hold the same session at once. The re-read and the unlink are still two
// steps, so a holder uses this on its own file, and anything reclaiming
// another helper's file goes through reclaimPIDFileIfUnchanged.
//
// On Windows a helper reading the file, to check its holder, has it open
// without delete sharing (os.Open does not ask for it), and the unlink fails
// with a sharing violation for as long as that read lasts. Giving up there
// would leave a holder's own lock installed under its live pid, blocking every
// other helper for the session until it exits, so the removal is retried
// while the read finishes.
func removePIDFileIfUnchanged(path string, record pidRecord) bool {
	for attempt := 0; ; attempt++ {
		current, err := readPIDRecord(path)
		if err != nil ||
			current.pid != record.pid ||
			!current.writtenAt.Equal(record.writtenAt) {
			return false
		}
		err = os.Remove(path)
		if err == nil {
			return true
		}
		if !isFileInUseError(err) || attempt >= pidFileRemoveRetryAttempts {
			return false
		}
		waitForFileInUse()
	}
}

// waitForFileInUse pauses before retrying a removal that another handle
// blocked; tests replace it to observe the retry.
var waitForFileInUse = func() {
	time.Sleep(pidFileRemoveRetryInterval)
}

// clearAbandonedPIDFile removes a session file that cannot be parsed at all,
// once it is old enough that no helper can still be writing it. Lock files are
// installed already populated, so an unparseable one is the residue of a
// crash; leaving it would block the session forever. The content is re-checked
// immediately before unlinking for the same reason as
// removePIDFileIfUnchanged: a helper that has since installed a valid record
// must not have its file deleted.
func clearAbandonedPIDFile(path string) bool {
	info, err := os.Stat(path)
	if err != nil || time.Since(info.ModTime()) < abandonedPIDFileAge {
		return false
	}
	modTime := info.ModTime()
	return reclaimSessionFile(path, func() bool {
		return removeUnparseablePIDFileIfUnchanged(path, modTime)
	})
}

// removeUnparseablePIDFileIfUnchanged deletes path while it is still the
// unparseable file of the given modification time.
func removeUnparseablePIDFileIfUnchanged(path string, modTime time.Time) bool {
	if _, err := readPIDRecord(path); err == nil {
		return false
	}
	current, err := os.Stat(path)
	if err != nil || !current.ModTime().Equal(modTime) {
		return false
	}
	return os.Remove(path) == nil
}

func readPIDFile(path string) (int, error) {
	record, err := readPIDRecord(path)
	if err != nil {
		return 0, err
	}
	return record.pid, nil
}

// readPIDRecord parses a session file. The format is a bare pid so that older
// helpers sharing the same host still read these files correctly; everything
// needed to validate ownership is derived from the running process and the
// file's own modification time instead. Content and timestamp are taken from
// one open file so they always describe the same generation of the file.
func readPIDRecord(path string) (pidRecord, error) {
	file, err := os.Open(path)
	if err != nil {
		return pidRecord{}, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, pidFileReadLimitBytes))
	if err != nil {
		return pidRecord{}, err
	}
	info, err := file.Stat()
	if err != nil {
		return pidRecord{}, err
	}
	normalized := strings.ReplaceAll(string(data), "\r\n", "\n")
	line, _, _ := strings.Cut(normalized, "\n")
	text := strings.TrimSpace(line)
	if text == "" {
		return pidRecord{}, errors.New("empty pid file")
	}
	pid, err := strconv.Atoi(text)
	if err != nil || pid <= 0 {
		return pidRecord{}, fmt.Errorf("invalid pid file %q", path)
	}
	return pidRecord{pid: pid, writtenAt: info.ModTime()}, nil
}

func collectServerRestore(session string, status runningServerStatus) *serverRestore {
	var restore *serverRestore
	if status.supportsCapability("upgrade-restore-v1") {
		if snapshot, err := requestServerRestore(session); err == nil && len(snapshot.Windows) > 0 {
			restore = snapshot
		}
	}
	if restore == nil {
		windows, err := queryServerWindows(session)
		if err != nil || len(windows) == 0 {
			return nil
		}
		restore = restoreFromWindowSnapshots(windows)
		enrichRestoreWithCapturedShellHistory(session, restore)
	}
	if restore != nil && restoreNeedsWindowActivity(restore) {
		if windows, err := queryServerWindows(session); err == nil {
			enrichRestoreWithWindowActivity(restore, windows)
		}
	}
	enrichRestoreWithAgentSessionIDs(restore)
	enrichRestoreWithAgentCommandLines(restore)
	return restore
}

// processCommandLineForRestore reads a process's command line; tests replace
// it.
var processCommandLineForRestore = processCommandLine

// enrichRestoreWithAgentCommandLines records how each agent without a launch
// entry, such as Hermes or OpenClaw, was started, while its process still
// runs under the outgoing helper. Restarting one by its name alone could pick
// the wrong profile or interface; its own command line keeps every flag,
// --profile included, so the restore can start it again as it was.
func enrichRestoreWithAgentCommandLines(restore *serverRestore) {
	if restore == nil {
		return
	}
	for i := range restore.Windows {
		window := &restore.Windows[i]
		if isNativeAcpRestoreWindow(*window) {
			continue
		}
		tool := agentToolCandidateForRestore(*window)
		if tool == "" || agentToolRelaunchable(tool) || len(window.CommandLine) > 0 || window.PanePid <= 0 {
			continue
		}
		argv := processCommandLineForRestore(window.PanePid)
		if processTitleOnly(argv) {
			continue
		}
		// The window's foreground process must still be that agent.
		if !commandLineRunsAgent(argv, tool) || commandLineRelaunchCommand(tool, argv) == "" {
			continue
		}
		window.CommandLine = argv
		if strings.TrimSpace(window.AgentTool) == "" {
			window.AgentTool = tool
		}
		window.AgentToolConfirmed = true
	}
}

// commandLineRunsAgent reports whether argv starts the agent tool itself: as
// its executable, or as the script a runtime runs, as in `python3 .../hermes`.
// An argument that only names the agent, as in `vim hermes`, does not count.
func commandLineRunsAgent(argv []string, tool string) bool {
	if len(argv) == 0 {
		return false
	}
	if agentToolFromExecutablePath(argv[0]) == tool {
		return true
	}
	// A versioned interpreter, such as python3.12, is still that runtime.
	runtime := strings.TrimRight(executableName(argv[0]), "0123456789.")
	if !isGenericRuntimeCommandName(runtime) {
		return false
	}
	for _, arg := range argv[1:] {
		if !strings.HasPrefix(arg, "-") {
			return agentToolFromExecutablePath(arg) == tool
		}
	}
	return false
}

// processTitleOnly reports whether argv holds no arguments to restart a
// process from: nothing at all, or what a process that renamed itself leaves
// where its arguments were, one word with no directory followed only by the
// blanked rest. OpenClaw renames its Node process to "openclaw" so; starting
// that word again would drop the interface and profile it was started with.
func processTitleOnly(argv []string) bool {
	if len(argv) == 0 {
		return true
	}
	if strings.ContainsAny(argv[0], `/\`) {
		return false
	}
	for _, arg := range argv[1:] {
		if arg != "" {
			return false
		}
	}
	return true
}

// commandLineRelaunchCommand starts an agent without a launch entry again from
// the command line it was started with. Hermes then continues the session it
// last used in the window's workspace, or starts afresh when there is none;
// a command line that already names a session to resume is kept as it is.
func commandLineRelaunchCommand(tool string, argv []string) string {
	quoted := make([]string, 0, len(argv))
	for _, arg := range argv {
		argument, ok := shellArgument(arg)
		if !ok {
			return ""
		}
		quoted = append(quoted, argument)
	}
	launch := strings.Join(quoted, " ")
	spec := agentRegistry[tool].launch
	if spec.relaunchContinueArg != "" && (spec.argvResumes == nil || !spec.argvResumes(argv)) {
		return resumeCommandWithFreshFallback(launch+" "+spec.relaunchContinueArg, launch)
	}
	return launch
}

// launchedCommandForRestore returns the command that starts a window's program
// again from the commands the app created the window with, or "" when the
// window has none or its foreground program is no longer the one launched:
// the user quit it and ran something else, or it exited to the shell. Where
// a launched window can outlive its program, the foreground command decides,
// not the window's agent metadata, which an agent that failed at launch
// leaves on the recovery shell it falls back to. Elsewhere the window closes
// with its program, so it is still running, while the process table may not
// name it: Windows shows a Node or Python agent as its runtime. The
// app's restore command continues the program's latest session; the launch
// command, which is also the fallback when nothing is left to continue,
// starts it afresh. Either keeps every flag the app launched it with.
func launchedCommandForRestore(window restoreWindowState) string {
	launch := strings.TrimSpace(window.LaunchCommand)
	if launch == "" {
		return ""
	}
	if launchedWindowOutlivesProgram {
		current := cleanProcessCommandName(window.CurrentCommand)
		if tool := agentToolFromCommandText(launch); tool != "" {
			if tool != agentToolFromCommandName(current) {
				return ""
			}
		} else if program := commandNameFromShellCommand(launch); program == "" || program != current {
			return ""
		}
	}
	if restore := strings.TrimSpace(window.RestoreCommand); restore != "" {
		return resumeCommandWithFreshFallback(restore, launch)
	}
	return launch
}

func restoreNeedsWindowActivity(restore *serverRestore) bool {
	if restore == nil {
		return false
	}
	for _, window := range restore.Windows {
		sessions := agentRegistry[agentToolCandidateForRestore(window)].sessions
		if sessions != nil && sessions.needsWindowActivity &&
			strings.TrimSpace(window.AgentSessionPath) == "" &&
			window.LastActivityEpochSeconds <= 0 {
			return true
		}
	}
	return false
}

func enrichRestoreWithWindowActivity(
	restore *serverRestore,
	windows []windowSnapshot,
) {
	if restore == nil || len(windows) == 0 {
		return
	}
	byID := make(map[string]int64, len(windows))
	byIndex := make(map[int]int64, len(windows))
	for _, window := range windows {
		if window.LastActivityEpochSeconds <= 0 {
			continue
		}
		if id := strings.TrimSpace(window.ID); id != "" {
			byID[id] = window.LastActivityEpochSeconds
		}
		byIndex[window.Index] = window.LastActivityEpochSeconds
	}
	for i := range restore.Windows {
		if restore.Windows[i].LastActivityEpochSeconds > 0 {
			continue
		}
		if id := strings.TrimSpace(restore.Windows[i].ID); id != "" {
			if activity := byID[id]; activity > 0 {
				restore.Windows[i].LastActivityEpochSeconds = activity
			}
			continue
		}
		if activity := byIndex[restore.Windows[i].Index]; activity > 0 {
			restore.Windows[i].LastActivityEpochSeconds = activity
		}
	}
}

func dialControlClient(
	session string,
) (net.Conn, *json.Encoder, *json.Decoder, controlResponse, error) {
	conn, err := dialSession(session)
	if err != nil {
		return nil, nil, nil, controlResponse{}, err
	}
	_ = conn.SetDeadline(time.Now().Add(socketTimeout))
	enc, dec, hello, err := handshakeControlClient(conn, session)
	if err != nil {
		_ = conn.Close()
		return nil, nil, nil, controlResponse{}, err
	}
	return conn, enc, dec, hello, nil
}

func handshakeControlClient(
	conn net.Conn,
	session string,
) (*json.Encoder, *json.Decoder, controlResponse, error) {
	enc := json.NewEncoder(conn)
	dec := json.NewDecoder(conn)
	if err := enc.Encode(controlMessage{Role: "control", Session: session}); err != nil {
		return nil, nil, controlResponse{}, err
	}
	hello, err := readControlHello(dec)
	if err != nil {
		return nil, nil, controlResponse{}, err
	}
	return enc, dec, hello, nil
}

func sendControlRequest(
	enc *json.Encoder,
	dec *json.Decoder,
	request controlMessage,
	defaultErr string,
) (controlResponse, error) {
	if request.ID == "" {
		request.ID = strconv.FormatInt(time.Now().UnixNano(), 10)
	}
	if err := enc.Encode(request); err != nil {
		return controlResponse{}, err
	}
	for {
		var response controlResponse
		if err := dec.Decode(&response); err != nil {
			return controlResponse{}, err
		}
		if response.ID != request.ID {
			continue
		}
		if response.Status == "error" || response.Type == "error" {
			return controlResponse{}, errors.New(firstNonEmptyString(response.Error, defaultErr))
		}
		return response, nil
	}
}

func requestServerRestore(session string) (*serverRestore, error) {
	conn, enc, dec, _, err := dialControlClient(session)
	if err != nil {
		return nil, err
	}
	defer conn.Close()

	response, err := sendControlRequest(enc, dec, controlMessage{
		Type:    "upgrade_snapshot",
		Session: session,
	}, "")
	if err != nil {
		return nil, err
	}
	if response.Restore == nil || len(response.Restore.Windows) == 0 {
		return nil, errors.New("empty restore snapshot")
	}
	return response.Restore, nil
}

func queryServerWindows(session string) ([]windowSnapshot, error) {
	conn, enc, dec, _, err := dialControlClient(session)
	if err != nil {
		return nil, err
	}
	defer conn.Close()

	requestID := strconv.FormatInt(time.Now().UnixNano(), 10)
	if err := enc.Encode(controlMessage{
		ID:      requestID,
		Type:    "list_windows",
		Session: session,
	}); err != nil {
		return nil, err
	}
	for {
		var response controlResponse
		if err := dec.Decode(&response); err != nil {
			return nil, err
		}
		if response.Type == "window_list" && (response.ID == requestID || response.ID == "") {
			return response.Windows, nil
		}
		if response.ID == requestID && (response.Status == "error" || response.Type == "error") {
			return nil, errors.New(response.Error)
		}
	}
}

func readControlHello(dec *json.Decoder) (controlResponse, error) {
	for {
		var response controlResponse
		if err := dec.Decode(&response); err != nil {
			return controlResponse{}, err
		}
		if response.Type == "hello" {
			return response, nil
		}
	}
}

func restoreFromWindowSnapshots(windows []windowSnapshot) *serverRestore {
	restore := &serverRestore{
		SchemaVersion: restoreSchemaVersion,
		Windows:       make([]restoreWindowState, 0, len(windows)),
	}
	for _, window := range windows {
		restore.Windows = append(restore.Windows, restoreWindowState{
			ID:                         window.ID,
			Index:                      window.Index,
			Name:                       window.Name,
			Pinned:                     window.Pinned,
			Cwd:                        window.CurrentPath,
			WorktreePath:               primaryWorktreePath(normalizeWorktreePaths(window.WorktreePaths, window.WorktreePath)),
			WorktreePaths:              normalizeWorktreePaths(window.WorktreePaths, window.WorktreePath),
			CurrentCommand:             window.CurrentCommand,
			PanePid:                    window.PanePid,
			PaneTitle:                  window.PaneTitle,
			AgentTool:                  window.AgentTool,
			AgentToolConfirmed:         window.AgentToolConfirmed,
			AgentSessionID:             window.AgentSessionID,
			AgentSessionDir:            window.AgentSessionDir,
			AgentSessionPath:           window.AgentSessionPath,
			AgentSessionIdentityExact:  window.AgentSessionIdentityExact,
			NativeAcpBridgeID:          window.NativeAcpBridgeID,
			NativeAcpPreviousBridgeIDs: window.NativeAcpPreviousBridgeIDs,
			NativeAcpProviderID:        window.NativeAcpProviderID,
			NativeAcpSessionID:         window.NativeAcpSessionID,
			NativeAcpDefaultStore:      window.NativeAcpDefaultStore,
			LastActivityEpochSeconds:   window.LastActivityEpochSeconds,
			PrivateModes:               privateModesFromWindowSnapshot(window),
			TerminalProgress:           copyTerminalProgressSnapshot(window.TerminalProgress),
			Active:                     window.Active,
		})
	}
	return restore
}

func privateModesFromWindowSnapshot(window windowSnapshot) map[string]bool {
	if modes := copyPrivateModes(window.PrivateModes); len(modes) > 0 {
		return modes
	}
	modes := map[string]bool{}
	if window.TerminalReportsMouseWheel {
		if window.TerminalMouseReportSgr {
			modes["1002"] = true
		} else {
			modes["1000"] = true
		}
	}
	if window.TerminalMouseReportSgr {
		modes["1006"] = true
	}
	if window.TerminalBracketedPaste {
		modes["2004"] = true
	}
	if len(modes) == 0 {
		return nil
	}
	return modes
}

func enrichRestoreWithCapturedShellHistory(session string, restore *serverRestore) {
	if restore == nil || !restoreNeedsShellHistory(restore) {
		return
	}
	histories := captureShellWindowHistories(session, restore)
	for i := range restore.Windows {
		if !isShellRestoreWindow(restore.Windows[i]) ||
			restore.Windows[i].HistoryBase64 != "" {
			continue
		}
		history := histories[restore.Windows[i].ID]
		if len(history) == 0 {
			continue
		}
		restore.Windows[i].HistoryBase64 = base64.StdEncoding.EncodeToString(history)
	}
}

func restoreHasNativeAcpWindows(restore *serverRestore) bool {
	if restore == nil {
		return false
	}
	for _, window := range restore.Windows {
		if window.NativeAcpBridgeID != "" && window.NativeAcpProviderID != "" {
			return true
		}
	}
	return false
}

func restoreNeedsShellHistory(restore *serverRestore) bool {
	for _, window := range restore.Windows {
		if isShellRestoreWindow(window) && window.HistoryBase64 == "" {
			return true
		}
	}
	return false
}

func captureShellWindowHistories(
	session string,
	restore *serverRestore,
) map[string][]byte {
	targets := map[string]restoreWindowState{}
	activeID := ""
	for _, window := range restore.Windows {
		if window.Active {
			activeID = window.ID
		}
		if isShellRestoreWindow(window) && window.ID != "" {
			targets[window.ID] = window
		}
	}
	if len(targets) == 0 {
		return nil
	}

	controlConn, controlEnc, controlDec, _, err := dialControlClient(session)
	if err != nil {
		return nil
	}
	defer controlConn.Close()
	attachConn, err := dialSession(session)
	if err != nil {
		return nil
	}
	defer attachConn.Close()
	_ = attachConn.SetDeadline(time.Now().Add(socketTimeout))

	if err := json.NewEncoder(attachConn).Encode(controlMessage{
		Role:    "attach",
		Session: session,
		Width:   defaultColumns,
		Height:  defaultRows,
	}); err != nil {
		return nil
	}

	histories := map[string][]byte{}
	if _, ok := targets[activeID]; ok {
		if history := readAttachReplayHistory(attachConn); len(history) > 0 {
			histories[activeID] = history
		}
	}
	for _, window := range restore.Windows {
		if _, ok := targets[window.ID]; !ok || window.ID == activeID {
			continue
		}
		if err := requestSelectWindow(controlEnc, controlDec, session, window.ID); err != nil {
			continue
		}
		if history := readAttachReplayHistory(attachConn); len(history) > 0 {
			histories[window.ID] = history
		}
	}
	if activeID != "" {
		_ = requestSelectWindow(controlEnc, controlDec, session, activeID)
	}
	return histories
}

func requestSelectWindow(
	enc *json.Encoder,
	dec *json.Decoder,
	session string,
	windowID string,
) error {
	_, err := sendControlRequest(enc, dec, controlMessage{
		Type:     "select_window",
		Session:  session,
		WindowID: windowID,
	}, "")
	return err
}

func readAttachReplayHistory(conn net.Conn) []byte {
	var output bytes.Buffer
	buf := make([]byte, 32*1024)
	deadline := time.Now().Add(150 * time.Millisecond)
	_ = conn.SetReadDeadline(deadline)
	for output.Len() < windowHistoryLimitBytes {
		n, err := conn.Read(buf)
		if n > 0 {
			remaining := windowHistoryLimitBytes - output.Len()
			if n > remaining {
				n = remaining
			}
			_, _ = output.Write(buf[:n])
			deadline = time.Now().Add(50 * time.Millisecond)
			_ = conn.SetReadDeadline(deadline)
		}
		if err != nil {
			break
		}
	}
	return normalizeCapturedReplayHistory(output.Bytes())
}

func normalizeCapturedReplayHistory(history []byte) []byte {
	if len(history) == 0 {
		return nil
	}
	history = stripWindowReplayTags(history)
	if bytes.HasPrefix(history, []byte(activeWindowReplayPrefix)) {
		history = history[len(activeWindowReplayPrefix):]
	}
	if len(history) > windowHistoryLimitBytes {
		history = history[len(history)-windowHistoryLimitBytes:]
	}
	return append([]byte(nil), history...)
}

type restoreOverrideCache struct {
	windowsConsolePIDs map[int][]int
	executables        map[int]string
	commandLines       map[int][]string
}

func (c *restoreOverrideCache) consoleProcessList(panePID int, query func(int) []int) []int {
	if c == nil {
		return query(panePID)
	}
	if c.windowsConsolePIDs == nil {
		c.windowsConsolePIDs = map[int][]int{}
	}
	if pids, ok := c.windowsConsolePIDs[panePID]; ok {
		return pids
	}
	pids := query(panePID)
	c.windowsConsolePIDs[panePID] = pids
	return pids
}

func (c *restoreOverrideCache) processExecutable(pid int, query func(int) string) string {
	if c == nil {
		return query(pid)
	}
	if c.executables == nil {
		c.executables = map[int]string{}
	}
	if exe, ok := c.executables[pid]; ok {
		return exe
	}
	exe := query(pid)
	c.executables[pid] = exe
	return exe
}

func (c *restoreOverrideCache) processCommandLine(pid int, query func(int) []string) []string {
	if c == nil {
		return query(pid)
	}
	if c.commandLines == nil {
		c.commandLines = map[int][]string{}
	}
	if argv, ok := c.commandLines[pid]; ok {
		return argv
	}
	argv := query(pid)
	c.commandLines[pid] = argv
	return argv
}

func enrichRestoreWithAgentSessionIDs(restore *serverRestore) {
	if restore == nil {
		return
	}
	defer protectLiveAgentSessionInference(restore)()
	defer protectProvisionalAgentSessionBindings(restore)()
	defer protectExactAgentSessionBindings(restore)()
	overrideCache := &restoreOverrideCache{}
	panePids := map[int]struct{}{}
	paneWorkingDirectories := map[int]string{}
	customTools := map[string]bool{}
	candidateTools := map[string]bool{}
	for _, window := range restore.Windows {
		if isNativeAcpRestoreWindow(window) {
			continue
		}
		candidateTool := agentToolCandidateForRestore(window)
		if candidateTool != "" && window.PanePid > 0 {
			panePids[window.PanePid] = struct{}{}
			paneWorkingDirectories[window.PanePid] = window.Cwd
		}
		if sessions := agentRegistry[candidateTool].sessions; sessions != nil && sessions.customRestoreDiscovery != nil {
			customTools[candidateTool] = true
			continue
		}
		if candidateTool != "" {
			candidateTools[candidateTool] = true
		}
	}
	processes := map[int]processInfo{}
	if len(panePids) > 0 {
		processes = processTableForMetadata()
	}
	for _, tool := range agentTools {
		if customTools[tool] {
			agentRegistry[tool].sessions.customRestoreDiscovery(restore, processes, panePids, overrideCache)
		}
	}
	// Confirm live agent processes running inside a shell pane (e.g. a user-typed
	// agent on Windows or a Unix agent whose foreground is a subshell) before
	// running session discovery, while leaving exited agents with stale titles
	// and background jobs in a shell pane unconfirmed so agentToolForRestore
	// downgrades them to plain shells.
	if len(processes) > 0 {
		shellOverrideWindows := map[int]restoreWindowState{}
		for _, window := range restore.Windows {
			if isNativeAcpRestoreWindow(window) || window.PanePid <= 0 {
				continue
			}
			if restoreWindowHasKnownShellCommand(window) {
				shellOverrideWindows[window.PanePid] = window
			}
		}
		for tool := range candidateTools {
			live := uniqueShallowestProcessesByPaneMatching(
				processes,
				panePids,
				func(panePid int, process processInfo, command string) bool {
					if agentToolFromCommandName(command) != tool {
						return false
					}
					if window, needsOverride := shellOverrideWindows[panePid]; needsOverride {
						return restoreProcessConfirmsAgentOverride(window, processes, process, tool, overrideCache)
					}
					return true
				},
			)
			for i := range restore.Windows {
				window := &restore.Windows[i]
				if isNativeAcpRestoreWindow(*window) || window.PanePid <= 0 || agentToolCandidateForRestore(*window) != tool {
					continue
				}
				if _, ok := live[window.PanePid]; ok {
					if strings.TrimSpace(window.AgentTool) == "" {
						window.AgentTool = tool
					}
					window.AgentToolConfirmed = true
				}
			}
		}
	}
	tools := map[string]bool{}
	for _, window := range restore.Windows {
		if isNativeAcpRestoreWindow(window) {
			continue
		}
		if tool := agentToolForRestore(window); tool != "" && !customTools[tool] {
			tools[tool] = true
		}
	}
	discovered := map[string]map[int]string{}
	if len(processes) > 0 {
		for tool := range tools {
			discovered[tool] = discoverRestoreAgentSessionIDs(tool, processes, panePids, restore, paneWorkingDirectories)
		}
	}
	for i := range restore.Windows {
		if isNativeAcpRestoreWindow(restore.Windows[i]) {
			continue
		}
		tool := agentToolForRestore(restore.Windows[i])
		if tool == "" || customTools[tool] {
			// Custom discovery already assigned validated identities and
			// cleared stale carried ones. Do not fall through to ID-only generic
			// discovery and lose the exact path.
			continue
		}
		// A carried ID describes what MonkeyMux tried to resume, not proof that
		// the resume succeeded. If the command fell back to a fresh agent, its
		// live argv/open file/store has no matching identity, so clear the stale
		// ID instead of forcing that old conversation again on the next upgrade.
		// Discovery already considered argv and reserved its IDs; retrying argv
		// here could restore a duplicate identity it deliberately skipped.
		restore.Windows[i].AgentSessionID = discovered[tool][restore.Windows[i].PanePid]
	}
}

func normalizedAgentWorkspacePath(value string) string {
	workspace := strings.TrimSpace(value)
	if workspace == "" {
		return ""
	}
	if strings.HasPrefix(strings.ToLower(workspace), "file://") {
		if path := pathFromOsc7(workspace); path != "" {
			workspace = path
		}
	}
	if expanded, err := expandHomePath(workspace); err == nil {
		workspace = expanded
	}
	return filepath.Clean(workspace)
}

var processStartedAtForMetadata = processStartTime

var processTableForMetadata = readProcessTable

// uniqueAssignments binds each window to its single candidate when no other
// window also matched that candidate.
func uniqueAssignments[T any](matchesByWindow map[int][]T, id func(T) string) map[int]T {
	claimants := map[string]int{}
	for _, matches := range matchesByWindow {
		for _, candidate := range matches {
			claimants[id(candidate)]++
		}
	}
	assignments := map[int]T{}
	for index, matches := range matchesByWindow {
		if len(matches) == 1 && claimants[id(matches[0])] == 1 {
			assignments[index] = matches[0]
		}
	}
	return assignments
}

func processDepthFromAncestor(processes map[int]processInfo, pid int, ancestor int) int {
	seen := map[int]struct{}{}
	depth := 0
	for current := pid; current > 0; depth++ {
		if current == ancestor {
			return depth
		}
		if _, ok := seen[current]; ok {
			return -1
		}
		seen[current] = struct{}{}
		process, ok := processes[current]
		if !ok {
			return -1
		}
		current = process.ppid
	}
	return -1
}

// readBoundedLine consumes exactly one JSONL record without retaining more than
// limit bytes. Oversized message/image records are drained through their newline
// so later metadata remains readable.
func readBoundedLine(reader *bufio.Reader, limit int) ([]byte, bool, int, error) {
	return readBoundedLineInto(reader, limit, nil)
}

// readBoundedLineInto is readBoundedLine reusing scratch's storage, so a scan
// over many records allocates only when a record outgrows every earlier one.
// The returned line aliases scratch and is valid until the next call.
func readBoundedLineInto(reader *bufio.Reader, limit int, scratch []byte) ([]byte, bool, int, error) {
	line := scratch[:0]
	truncated := false
	bytesRead := 0
	for {
		fragment, err := reader.ReadSlice('\n')
		bytesRead += len(fragment)
		if remaining := limit - len(line); remaining > 0 {
			if len(fragment) > remaining {
				line = append(line, fragment[:remaining]...)
				truncated = true
			} else {
				line = append(line, fragment...)
			}
		} else if len(fragment) > 0 {
			truncated = true
		}
		switch {
		case err == nil:
			return bytes.TrimSuffix(line, []byte{'\n'}), truncated, bytesRead, nil
		case errors.Is(err, bufio.ErrBufferFull):
			continue
		case errors.Is(err, io.EOF) && bytesRead > 0:
			return line, truncated, bytesRead, nil
		default:
			return nil, truncated, bytesRead, err
		}
	}
}

func isNativeAcpRestoreWindow(window restoreWindowState) bool {
	return validAcpBridgeID(window.NativeAcpBridgeID) &&
		validateAcpProviderID(window.NativeAcpProviderID) == nil
}

func restoreWindowHasKnownShellCommand(window restoreWindowState) bool {
	return strings.TrimSpace(window.CurrentCommand) != "" &&
		isShellCommandName(window.CurrentCommand) &&
		!window.AgentToolConfirmed
}

func agentToolCandidateForRestore(window restoreWindowState) string {
	// Explicit metadata is authoritative, including confirmed plain shells.
	// Do not replace a retired tool with one guessed from a window's label.
	if tool := strings.TrimSpace(window.AgentTool); tool != "" || window.AgentToolConfirmed {
		return agentToolFromCommandName(tool)
	}
	return firstNonEmptyString(
		agentToolFromCommandName(window.CurrentCommand),
		agentToolFromTerminalTitle(window.PaneTitle),
		agentToolFromCommandName(window.Name),
	)
}

func agentToolForRestore(window restoreWindowState) string {
	tool := agentToolCandidateForRestore(window)
	if tool != "" &&
		strings.TrimSpace(window.CurrentCommand) != "" &&
		isShellCommandName(window.CurrentCommand) &&
		!window.AgentToolConfirmed {
		return ""
	}
	if !agentToolRelaunchable(tool) &&
		len(window.CommandLine) == 0 &&
		launchedCommandForRestore(window) == "" {
		return ""
	}
	return tool
}

// agentToolRestoredAsShell reports whether restore recognized an agent in this
// window that it cannot relaunch. The new shell is then confirmed as a shell,
// so a window still named after the agent is not mistaken for it again.
func agentToolRestoredAsShell(window restoreWindowState) bool {
	tool := agentToolCandidateForRestore(window)
	return tool != "" &&
		!agentToolRelaunchable(tool) &&
		len(window.CommandLine) == 0 &&
		launchedCommandForRestore(window) == ""
}

type processInfo struct {
	pid   int
	ppid  int
	pgid  int
	tpgid int
	comm  string
	args  string
}

type processTableCache struct {
	mu        sync.Mutex
	loadedAt  time.Time
	processes map[int]processInfo
}

var commandProcessTableCache processTableCache

var processOpenFilePathsForMetadata = defaultProcessOpenFilePathsForMetadata

var processWorkingDirectoryForMetadata = defaultProcessWorkingDirectoryForMetadata

func cachedProcessTable(now time.Time) map[int]processInfo {
	return processTableSnapshot(now, false)
}

func refreshCachedProcessTable(now time.Time) map[int]processInfo {
	return processTableSnapshot(now, true)
}

func processTableSnapshot(now time.Time, force bool) map[int]processInfo {
	commandProcessTableCache.mu.Lock()
	defer commandProcessTableCache.mu.Unlock()
	if !force && !commandProcessTableCache.loadedAt.IsZero() &&
		now.Sub(commandProcessTableCache.loadedAt) < processMetadataInterval {
		return commandProcessTableCache.processes
	}
	started := time.Now()
	processes := processTableForCommandNames()
	commandProcessTableCache.processes = processes
	commandProcessTableCache.loadedAt = now
	if processes == nil {
		commandProcessTableCache.loadedAt = now.Add(time.Since(started))
	}
	return processes
}

// normalizedWorkingDirectory canonicalizes a working directory so a
// window's cwd and a session's recorded cwd compare equal despite ~ expansion
// or symlinks (for example /tmp vs /private/tmp on macOS).
func normalizedWorkingDirectory(path string) string {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return ""
	}
	if expanded, err := expandHomePath(trimmed); err == nil {
		trimmed = expanded
	}
	cleaned := filepath.Clean(trimmed)
	if resolved, err := filepath.EvalSymlinks(cleaned); err == nil {
		return resolved
	}
	return cleaned
}

func agentProcessesByPane(
	processes map[int]processInfo,
	panePids map[int]struct{},
	tool string,
) map[int]processInfo {
	return uniqueShallowestProcessesByPane(processes, panePids, func(_ int, command string) bool {
		return agentToolFromCommandName(command) == tool
	})
}

func uniqueShallowestProcessesByPane(
	processes map[int]processInfo,
	panePids map[int]struct{},
	match func(panePid int, command string) bool,
) map[int]processInfo {
	return uniqueShallowestProcessesByPaneMatching(
		processes,
		panePids,
		func(panePid int, _ processInfo, command string) bool {
			return match(panePid, command)
		},
	)
}

func uniqueShallowestProcessesByPaneMatching(
	processes map[int]processInfo,
	panePids map[int]struct{},
	match func(panePid int, process processInfo, command string) bool,
) map[int]processInfo {
	selected := map[int]processInfo{}
	minimumDepth := map[int]int{}
	minimumDepthCount := map[int]int{}
	for _, process := range processes {
		panePid := ancestorPanePID(processes, process.pid, panePids)
		if panePid <= 0 {
			continue
		}
		command := commandNameFromProcessFields(process.comm, process.args)
		if !match(panePid, process, command) {
			continue
		}
		depth := processDepthFromAncestor(processes, process.pid, panePid)
		if depth < 0 {
			continue
		}
		priorDepth, exists := minimumDepth[panePid]
		if !exists || depth < priorDepth {
			minimumDepth[panePid] = depth
			minimumDepthCount[panePid] = 1
			selected[panePid] = process
			continue
		}
		if depth == priorDepth {
			minimumDepthCount[panePid]++
		}
	}
	for panePid, count := range minimumDepthCount {
		if count != 1 {
			delete(selected, panePid)
		}
	}
	return selected
}

func agentWorkingDirectoryForMetadata(
	processPID int,
	panePID int,
	paneWorkingDirectories map[int]string,
) string {
	if workingDirectory := normalizedMetadataPath(
		processWorkingDirectoryForMetadata(processPID),
	); workingDirectory != "" {
		return workingDirectory
	}
	return normalizedMetadataPath(paneWorkingDirectories[panePID])
}

// discoverRestoreAgentSessionIDs maps each pane running tool to the session it
// owns: an exact identity (hook, registry, lock, open file, argv) first, then
// a same-directory store entry updated during the pane's process lifetime that
// no other pane owns. Exact identities captured in restore are reserved first.
// paneWorkingDirectories supplies a pane's last known directory when the live
// process cwd is unavailable.
func discoverRestoreAgentSessionIDs(
	tool string,
	processes map[int]processInfo,
	panePids map[int]struct{},
	restore *serverRestore,
	paneWorkingDirectories map[int]string,
) map[int]string {
	recentSessions := recentSessionsProvider(tool)
	if recentSessions == nil {
		return nil
	}
	sessions := map[int]string{}
	used := map[string]bool{}
	lastActivity := map[int]time.Time{}
	if restore != nil {
		for _, window := range restore.Windows {
			if window.PanePid > 0 && window.LastActivityEpochSeconds > 0 {
				lastActivity[window.PanePid] = time.Unix(window.LastActivityEpochSeconds, 0)
			}
			if agentToolCandidateForRestore(window) == tool && window.AgentSessionIdentityExact && window.AgentSessionID != "" {
				if window.PanePid > 0 {
					sessions[window.PanePid] = window.AgentSessionID
				}
				used[window.AgentSessionID] = true
			}
		}
	}
	unresolved := []agentSessionFallback{}
	liveProcesses := agentProcessesByPane(processes, panePids, tool)
	paneIDs := make([]int, 0, len(liveProcesses))
	for panePid := range liveProcesses {
		paneIDs = append(paneIDs, panePid)
	}
	slices.Sort(paneIDs)
	for _, panePid := range paneIDs {
		if sessions[panePid] != "" {
			continue
		}
		process := liveProcesses[panePid]
		workingDirectory := agentWorkingDirectoryForMetadata(
			process.pid, panePid, paneWorkingDirectories,
		)
		sessionID := exactAgentSessionForProcess(tool, workingDirectory, process, processes).agentSessionID
		if sessionID != "" {
			if !used[sessionID] {
				sessions[panePid] = sessionID
				used[sessionID] = true
			}
			// Conflicting direct evidence must not give two panes the same ID,
			// nor justify guessing a different session for the duplicate owner.
			continue
		}
		unresolved = append(unresolved, agentSessionFallback{
			key: panePid, workingDirectory: workingDirectory,
			windowPids:     agentProcessTree(processes, process.pid),
			processStarted: processStartedAtForMetadata(process.pid),
			lastActivity:   lastActivity[panePid],
		})
	}
	assignRecentAgentSessions(tool, sessions, used, unresolved, recentSessions)
	return sessions
}

// recentSessionsProvider returns tool's same-directory session lookup for the
// store fallback, or nil for a tool without one. Each lookup reads its store
// once, on first use, so a restore with many unresolved panes walks the session
// tree a single time.
func recentSessionsProvider(tool string) func(string) []recentAgentSession {
	sessions := agentRegistry[tool].sessions
	if sessions == nil || sessions.recentSessionsProvider == nil {
		return nil
	}
	return sessions.recentSessionsProvider()
}

// storedSessionsByDirectory returns a lookup over a session store that loads
// the store once, on first use, and returns the entries recorded for a
// directory. normalize canonicalizes the pane directory the way load did.
func storedSessionsByDirectory(
	normalize func(string) string,
	load func() []recentAgentSession,
) func(string) []recentAgentSession {
	var entries []recentAgentSession
	loaded := false
	return func(directory string) []recentAgentSession {
		if directory = normalize(directory); directory == "" {
			return nil
		}
		if !loaded {
			entries, loaded = load(), true
		}
		var sessions []recentAgentSession
		for _, entry := range entries {
			if entry.directory == directory {
				sessions = append(sessions, entry)
			}
		}
		return sessions
	}
}

// ── Shared agent session-file helpers ────────────────────────────────────────

type recentAgentSession struct {
	id        string
	directory string
	updatedAt time.Time
}

type agentSessionFallback struct {
	key              int // Pane PID, as used by sessions.
	workingDirectory string
	processStarted   time.Time
	lastActivity     time.Time // The pane's last terminal activity, if known.
	windowPids       map[int]struct{}
}

// assignRecentAgentSessions reserves exact owners before applying the store
// fallback. A candidate must be unowned and updated during the pane's process
// lifetime; a lone unresolved pane in a directory takes the newest one. Panes
// sharing a directory are told apart only by their last terminal activity:
// each is bound when exactly one candidate was updated within that activity's
// tolerance and no sibling matched the same candidate. Mutable activity times
// cannot otherwise distinguish them, so such panes stay unbound.
func assignRecentAgentSessions(
	tool string,
	sessions map[int]string,
	used map[string]bool,
	unresolved []agentSessionFallback,
	candidatesForDirectory func(string) []recentAgentSession,
) {
	counts := map[string]int{}
	for _, window := range unresolved {
		counts[window.workingDirectory]++
	}
	shared := map[int][]recentAgentSession{}
	for _, window := range unresolved {
		if window.workingDirectory == "" || window.processStarted.IsZero() {
			continue
		}
		candidates := candidatesForDirectory(window.workingDirectory)
		slices.SortStableFunc(candidates, func(a, b recentAgentSession) int {
			return b.updatedAt.Compare(a.updatedAt)
		})
		matches := []recentAgentSession{}
		for _, candidate := range candidates {
			if candidate.id == "" || used[candidate.id] ||
				!sessionUpdatedDuringProcess(candidate.updatedAt, window.processStarted) ||
				agentSessionOwnedElsewhere(tool, candidate.id, window.windowPids) {
				continue
			}
			if counts[window.workingDirectory] == 1 {
				sessions[window.key] = candidate.id
				used[candidate.id] = true
				break
			}
			matches = append(matches, candidate)
		}
		if len(matches) > 1 && !window.lastActivity.IsZero() {
			matches = slices.DeleteFunc(matches, func(candidate recentAgentSession) bool {
				return !withinActivityTolerance(candidate.updatedAt, window.lastActivity)
			})
		}
		if counts[window.workingDirectory] > 1 {
			shared[window.key] = matches
		}
	}
	for key, candidate := range uniqueAssignments(shared, func(session recentAgentSession) string { return session.id }) {
		sessions[key] = candidate.id
		used[candidate.id] = true
	}
}

// withinActivityTolerance reports whether a session update and a pane's last
// terminal activity are close enough to have been the same exchange.
func withinActivityTolerance(updatedAt time.Time, activity time.Time) bool {
	delta := updatedAt.Sub(activity)
	if delta < 0 {
		delta = -delta
	}
	return delta <= piSessionActivityMatchTolerance
}

// sessionUpdatedDuringProcess is the common safety boundary for cwd/history
// fallback. A store record from before the foreground process started cannot
// describe a fresh agent launched by that process.
func sessionUpdatedDuringProcess(updatedAt time.Time, processStarted time.Time) bool {
	return !updatedAt.IsZero() &&
		!processStarted.IsZero() &&
		!updatedAt.Before(processStarted.Add(-agentSessionStartTolerance))
}

func unixDatabaseTime(value string) time.Time {
	raw, err := strconv.ParseInt(strings.TrimSpace(value), 10, 64)
	if err != nil || raw <= 0 {
		return time.Time{}
	}
	switch {
	case raw >= 100_000_000_000_000_000:
		return time.Unix(0, raw)
	case raw >= 100_000_000_000_000:
		return time.UnixMicro(raw)
	case raw >= 100_000_000_000:
		return time.UnixMilli(raw)
	default:
		return time.Unix(raw, 0)
	}
}

const jsonStringFieldScanMaxLines = 256

func jsonStringFieldFromFile(path string, field string) string {
	file, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer file.Close()
	reader := bufio.NewReaderSize(io.LimitReader(file, sessionFileScanChunkBytes), 64*1024)
	var scratch []byte
	for lines := 0; lines < jsonStringFieldScanMaxLines; lines++ {
		line, _, _, readErr := readBoundedLineInto(reader, sessionFileScanChunkBytes, scratch)
		if readErr != nil {
			break
		}
		scratch = line
		if value := jsonStringFieldFromLine(string(line), field); value != "" {
			return value
		}
	}
	return ""
}

// sessionFileScanChunkBytes bounds how much of each end of a session file is
// read when collecting a field's values. Agent transcripts grow into megabytes
// of tool output that says nothing about which pane owns the session.
const sessionFileScanChunkBytes = 256 * 1024

// jsonStringFieldValuesFromFileEnds yields the distinct values of field found
// in the first and last sessionFileScanChunkBytes of a JSONL file, in the order
// encountered. It reads as it goes, so a caller that breaks off saves the rest
// of the read. A single oversized record (a large tool result) can cut a chunk's
// scan short; callers treat the values as evidence collected, never as proof
// that no other value exists.
func jsonStringFieldValuesFromFileEnds(path string, field string) iter.Seq[string] {
	return func(yield func(string) bool) {
		file, err := os.Open(path)
		if err != nil {
			return
		}
		defer file.Close()
		info, err := file.Stat()
		if err != nil {
			return
		}
		seen := map[string]bool{}
		// scan reports whether the caller wants more values.
		scan := func(reader io.Reader, skipPartialRecord bool) bool {
			scanner := bufio.NewScanner(reader)
			scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
			if skipPartialRecord && !scanner.Scan() {
				return true
			}
			for scanner.Scan() {
				value := jsonStringFieldFromLine(scanner.Text(), field)
				if value == "" || seen[value] {
					continue
				}
				seen[value] = true
				if !yield(value) {
					return false
				}
			}
			return true
		}
		if !scan(io.LimitReader(file, sessionFileScanChunkBytes), false) {
			return
		}
		// Scan the tail whenever the head did not cover the whole file.
		if info.Size() > sessionFileScanChunkBytes {
			if _, err := file.Seek(info.Size()-sessionFileScanChunkBytes, io.SeekStart); err == nil {
				scan(file, true)
			}
		}
	}
}

func jsonStringFieldFromLine(line string, field string) string {
	var parsed any
	if err := json.Unmarshal([]byte(line), &parsed); err != nil {
		return ""
	}
	return jsonStringField(parsed, field)
}

func jsonStringField(value any, field string) string {
	switch typed := value.(type) {
	case map[string]any:
		if raw, ok := typed[field]; ok {
			if text, ok := raw.(string); ok {
				return strings.TrimSpace(text)
			}
		}
		for _, child := range typed {
			if text := jsonStringField(child, field); text != "" {
				return text
			}
		}
	case []any:
		for _, child := range typed {
			if text := jsonStringField(child, field); text != "" {
				return text
			}
		}
	}
	return ""
}

func lsofFieldN(args ...string) []string {
	ctx, cancel := context.WithTimeout(context.Background(), processMetadataTimeout)
	defer cancel()
	output, err := exec.CommandContext(ctx, "lsof", args...).Output()
	if err != nil || ctx.Err() != nil {
		return nil
	}
	var paths []string
	for _, line := range strings.Split(string(output), "\n") {
		if path, ok := strings.CutPrefix(line, "n"); ok && path != "" {
			paths = append(paths, path)
		}
	}
	return paths
}

func defaultProcessOpenFilePathsForMetadata(pid int) []string {
	return lsofFieldN("-nP", "-p", strconv.Itoa(pid), "-Fn")
}

func defaultProcessWorkingDirectoryForMetadata(pid int) string {
	if runtime.GOOS == "linux" {
		if target, err := os.Readlink(filepath.Join("/proc", strconv.Itoa(pid), "cwd")); err == nil {
			return target
		}
	}
	if paths := lsofFieldN("-nP", "-a", "-p", strconv.Itoa(pid), "-d", "cwd", "-Fn"); len(paths) > 0 {
		return paths[0]
	}
	return ""
}

func normalizedMetadataPath(path string) string {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return ""
	}
	return filepath.Clean(trimmed)
}

func ancestorPanePID(
	processes map[int]processInfo,
	pid int,
	panePids map[int]struct{},
) int {
	seen := map[int]struct{}{}
	for current := pid; current > 0; {
		if _, ok := panePids[current]; ok {
			return current
		}
		if _, ok := seen[current]; ok {
			return 0
		}
		seen[current] = struct{}{}
		process, ok := processes[current]
		if !ok {
			return 0
		}
		current = process.ppid
	}
	return 0
}

func serveSession(
	session string,
	initialWindow createWindowOptions,
	restore *serverRestore,
	width int,
	height int,
) error {
	socket, err := socketPath(session)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(socket), 0o700); err != nil {
		return err
	}
	// Refuse to steal a socket for a fresh direct `serve` invocation. A
	// cold recovery also starts a new session. Only a live upgrade is an
	// already-approved replacement: the outgoing native
	// bridge host can republish its old socket during process startup, so remove
	// that race winner and retry the bind instead of silently attaching the old
	// bridge-only workspace.
	replacing := restore != nil && !restore.Recovery && len(restore.Windows) > 0
	if _, err := queryRunningServerStatus(session); err == nil && !replacing {
		return fmt.Errorf("MonkeyMux workspace %q is already running", session)
	}
	var listener net.Listener
	for attempt := 0; attempt < 5; attempt++ {
		_ = os.Remove(socket)
		listener, err = net.Listen("unix", socket)
		if err == nil || !replacing {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err != nil {
		return err
	}
	disableUnixListenerUnlink(listener)
	identity, _ := socketFileIdentity(socket)
	if err := writeSessionPIDFile(session, os.Getpid()); err != nil {
		_ = listener.Close()
		removeSocketPathIfUnchanged(socket, identity)
		return err
	}
	defer func() {
		_ = listener.Close()
		removeSocketPathIfUnchanged(socket, identity)
		removeSessionPIDFile(session)
	}()
	_ = os.Chmod(socket, 0o600)

	server := newMuxServerWithSize(session, width, height)
	if validCellPixelSize(initialWindow.cellWidth, initialWindow.cellHeight) {
		server.cellWidthPx = initialWindow.cellWidth
		server.cellHeightPx = initialWindow.cellHeight
	}
	server.themeHint = append([]byte(nil), initialWindow.themeHint...)
	server.capabilityHint = append([]byte(nil), initialWindow.capabilityHint...)
	server.listener = listener
	server.socketPath = socket
	server.socketIdentity = identity
	if initialWindow.orchestratorMcp != nil {
		if err := server.setOrchestratorPolicy(*initialWindow.orchestratorMcp, initialWindow.mcpUnverified); err != nil {
			return err
		}
		// Clear the server-level policy flag before creating the initial
		// window so starting a server with `--orchestrator-mcp off` does not
		// bake a permanent per-window MONKEYMUX_ORCHESTRATOR_MCP=0 opt-out
		// into the initial shell's environment; live host toggles then reach
		// agents launched later from that shell.
		initialWindow.orchestratorMcp = nil
	}
	if replacing {
		server.adoptUnrestoredWindows()
	}
	if err := server.restoreOrCreateInitialWindow(restore, initialWindow); err != nil {
		return err
	}
	defer server.close()
	server.startRecoveryWriter()

	signals := make(chan os.Signal, 2)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(signals)
	go func() {
		<-signals
		server.close()
	}()
	server.startSocketRepublisher()
	server.startAgentSessionTitleRefresher()
	server.startPushLoop()
	server.startSupersededCheck()

	for {
		conn, err := server.acceptConnection()
		if err != nil {
			if server.isClosed() || errors.Is(err, net.ErrClosed) {
				return nil
			}
			return err
		}
		go server.handleConnection(conn)
	}
}

func newMuxServerWithSize(session string, width int, height int) *muxServer {
	if width <= 0 {
		width = defaultColumns
	}
	if height <= 0 {
		height = defaultRows
	}
	return &muxServer{
		session:         session,
		width:           width,
		height:          height,
		publishedWidth:  width,
		publishedHeight: height,
		serverID:        newServerInstanceID(),
		orderRevision:   1,
		stateRevision:   1,
		attachClients:   map[net.Conn]*attachClient{},
		controls:        map[*controlClient]struct{}{},
	}
}

func (s *muxServer) isOrchestratorMcpEnabled() bool {
	return s.orchestratorAccess() == nil
}

func (s *muxServer) orchestratorAccess() error {
	s.mu.Lock()
	sock := s.socketPath
	override := s.orchestratorMcpOverride
	forceDeny := s.orchestratorMcpForceDeny
	s.mu.Unlock()
	// Only unconfigured command-line sessions have an environment default.
	if sock != "" {
		return checkOrchestratorPolicy(sock, forceDeny, override == nil && orchestratorMcpEnabled(osEnvironSlice()))
	}
	if override != nil && !*override {
		return errOrchestratorOff
	}
	if override == nil && !orchestratorMcpEnabled(osEnvironSlice()) {
		return errOrchestratorSessionOff
	}
	return nil
}

func (s *muxServer) setOrchestratorMcpEnabled(enabled bool) error {
	return s.setOrchestratorPolicy(enabled, false)
}

func (s *muxServer) setOrchestratorPolicy(enabled, unverified bool) error {
	s.orchestratorWriteMu.Lock()
	defer s.orchestratorWriteMu.Unlock()
	enabled = enabled && !unverified
	s.mu.Lock()
	sock := s.socketPath
	s.mu.Unlock()
	if sock != "" {
		dir, err := orchestratorPolicyDirForSocket(sock)
		var deny *orchestratorMcpDeny
		if !enabled {
			deny = denyOrchestratorMcp(dir)
		}
		if err == nil {
			err = persistOrchestratorPolicy(dir, enabled, unverified)
		}
		if err != nil {
			if !enabled {
				v := false
				s.mu.Lock()
				s.orchestratorMcpForceDeny = s.orchestratorMcpForceDeny.including(deny)
				s.orchestratorMcpOverride = &v
				s.mu.Unlock()
			}
			return err
		}
	}
	v := enabled
	s.mu.Lock()
	s.orchestratorMcpForceDeny = nil
	s.orchestratorMcpOverride = &v
	s.mu.Unlock()
	return nil
}

func readInitialEnvFile(path string) ([]string, error) {
	if strings.TrimSpace(path) == "" {
		return nil, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var env []string
	if err := json.Unmarshal(data, &env); err != nil {
		return nil, fmt.Errorf("invalid initial environment file: %w", err)
	}
	if isManagedInitialEnvFile(path) {
		_ = os.Remove(path)
	}
	return env, nil
}

func isManagedInitialEnvFile(path string) bool {
	absPath, err := filepath.Abs(path)
	if err != nil || !initialEnvFileNamePattern.MatchString(filepath.Base(absPath)) {
		return false
	}
	runDir, err := runtimeDirectory()
	if err != nil {
		return false
	}
	absRunDir, err := filepath.Abs(runDir)
	if err != nil {
		return false
	}
	return filepath.Dir(absPath) == absRunDir
}

func writeInitialEnvFile(session string, env []string) (string, error) {
	runDir, err := runtimeDirectory()
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(runDir, 0o700); err != nil {
		return "", err
	}
	data, err := json.Marshal(env)
	if err != nil {
		return "", err
	}
	for suffix := time.Now().UnixNano(); ; suffix++ {
		path := filepath.Join(
			runDir,
			fmt.Sprintf(
				"monkeymux-env-%s-%d.json",
				sessionToken(session),
				suffix,
			),
		)
		file, openErr := os.OpenFile(
			path,
			os.O_CREATE|os.O_EXCL|os.O_WRONLY,
			restoreFileMode,
		)
		if errors.Is(openErr, os.ErrExist) {
			continue
		}
		if openErr != nil {
			return "", openErr
		}
		if _, err := file.Write(data); err != nil {
			_ = file.Close()
			_ = os.Remove(path)
			return "", err
		}
		if err := file.Close(); err != nil {
			_ = os.Remove(path)
			return "", err
		}
		return path, nil
	}
}

func withoutWorkspaceIdentity(env []string) []string {
	return withoutEnvironmentKeys(env,
		retiredSessionEnvVar,
		orchestratorWorkspaceEnvVar,
		orchestratorSocketEnvVar,
		orchestratorWindowIDEnvVar,
		orchestratorWindowTokenEnvVar,
	)
}

func withoutEnvironmentKeys(env []string, keys ...string) []string {
	if len(env) == 0 || len(keys) == 0 {
		return slices.Clone(env)
	}
	out := make([]string, 0, len(env))
	for _, entry := range env {
		if slices.ContainsFunc(keys, func(key string) bool {
			return envEntryMatchesKey(entry, key, runtime.GOOS == "windows")
		}) {
			continue
		}
		out = append(out, entry)
	}
	return out
}

func readRestoreFile(path string) (*serverRestore, error) {
	if strings.TrimSpace(path) == "" {
		return nil, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var restore serverRestore
	if err := json.Unmarshal(data, &restore); err != nil {
		return nil, err
	}
	if restore.SchemaVersion != restoreSchemaVersion {
		return nil, fmt.Errorf("unsupported MonkeyMux restore schema %d", restore.SchemaVersion)
	}
	if isManagedRestoreFile(path) {
		_ = os.Remove(path)
	}
	return &restore, nil
}

func isManagedRestoreFile(path string) bool {
	absPath, err := filepath.Abs(path)
	if err != nil || !restoreFileNamePattern.MatchString(filepath.Base(absPath)) {
		return false
	}
	runDir, err := runtimeDirectory()
	if err != nil {
		return false
	}
	absRunDir, err := filepath.Abs(runDir)
	if err != nil {
		return false
	}
	return filepath.Dir(absPath) == absRunDir
}

func writeRestoreFile(session string, restore *serverRestore) (string, error) {
	runDir, err := runtimeDirectory()
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(runDir, 0o700); err != nil {
		return "", err
	}
	data, err := json.Marshal(restore)
	if err != nil {
		return "", err
	}
	// Windows clocks can return the same UnixNano value for consecutive calls.
	// Create exclusively and advance the numeric suffix on collision so one
	// in-flight upgrade can never overwrite another snapshot.
	for suffix := time.Now().UnixNano(); ; suffix++ {
		path := filepath.Join(
			runDir,
			fmt.Sprintf(
				"monkeymux-restore-%s-%d.json",
				sessionToken(session),
				suffix,
			),
		)
		file, openErr := os.OpenFile(
			path,
			os.O_CREATE|os.O_EXCL|os.O_WRONLY,
			restoreFileMode,
		)
		if errors.Is(openErr, os.ErrExist) {
			continue
		}
		if openErr != nil {
			return "", openErr
		}
		_, writeErr := file.Write(data)
		closeErr := file.Close()
		if writeErr != nil || closeErr != nil {
			_ = os.Remove(path)
			return "", errors.Join(writeErr, closeErr)
		}
		return path, nil
	}
}

// sessionToken is a stable, whitespace-free identifier for a session name. It
// names restore snapshots and is passed to the server so its command line can
// identify the session it serves without depending on how argument boundaries
// survive being rendered as one string.
func sessionToken(session string) string {
	sum := sha256.Sum256([]byte(session))
	return hex.EncodeToString(sum[:])[:24]
}

func (s *muxServer) restoreOrCreateInitialWindow(
	restore *serverRestore,
	initialWindow createWindowOptions,
) error {
	if restore == nil || len(restore.Windows) == 0 {
		_, err := s.createWindow(initialWindow)
		return err
	}

	reservedIDs, maxReservedID := reserveRestoreWindowIDs(restore.Windows)
	if maxReservedID > 0 {
		s.mu.Lock()
		if maxReservedID > s.nextID {
			s.nextID = maxReservedID
		}
		s.mu.Unlock()
	}

	var activeID string
	var firstID string
	var pendingRedraw []string
	restored := 0
	// All native starts share one budget. Leave room for the login PATH
	// probe, the terminal windows and the first control handshake.
	budget := socketTimeout / 3
	if runtime.GOOS == "windows" {
		// Windows has no login PATH probe before recovery. Use that time
		// for one PowerShell user and profile PATH lookup.
		budget += socketTimeout / 3
	}
	recoveryCtx, cancel := context.WithTimeout(context.Background(), budget)
	defer cancel()
	var native nativeRecovery
	for i, state := range restore.Windows {
		var recovered *recoveredNativeChat
		if restore.Recovery && state.NativeAcpProviderID != "" {
			chat, err := s.recoverNativeChat(recoveryCtx, state, &native)
			if err != nil {
				s.keepUnrestoredWindow(state, reservedIDs[:i])
				continue
			}
			recovered = chat
			if chat.acpBridge != nil {
				state.NativeTask = windowTask{}
				// Only the new bridge will own this window. The old id lets a
				// reconnecting device recognize its detached conversation.
				state.NativeAcpPreviousBridgeIDs = previousNativeAcpBridgeIDs(state.NativeAcpPreviousBridgeIDs, state.NativeAcpBridgeID, "")
				state.NativeAcpBridgeID = chat.id
			}
		}
		state.NativeTask = state.restoredNativeTask(recoveryCtx)
		options := createWindowOptionsForRestore(state, restore.StartInYoloMode)
		options.windowID = reservedIDs[i]
		if recovered != nil && len(options.args) == 0 {
			s.abandonRecoveredChat(recovered)
			s.keepUnrestoredWindow(state, reservedIDs[:i])
			continue
		}
		window, err := s.createWindow(options)
		if err != nil && options.programResume != nil {
			// The reported command could not start; restore the usual way
			// instead of losing the window.
			state.ProgramResume = nil
			options = createWindowOptionsForRestore(state, restore.StartInYoloMode)
			options.windowID = reservedIDs[i]
			window, err = s.createWindow(options)
		}
		if err != nil {
			if recovered != nil {
				s.abandonRecoveredChat(recovered)
			}
			if restore.Recovery {
				s.keepUnrestoredWindow(state, reservedIDs[:i])
			}
			continue
		}
		// A reattached bridge already knows its workspace and window. Like
		// one kept by an upgrade, it reports session changes in its status.
		if recovered != nil && recovered.acpBridge != nil {
			recovered.setOrchestratorContext(s.session, s.socketPath, window.id)
			if current := recovered.setOnSessionChange(func(id string) {
				s.updateNativeAcpSessionID(window.id, recovered.id, id)
			}); current != "" {
				state.NativeAcpSessionID = current
			}
		}
		if options.nativeAcpBridgeID != "" {
			s.seedNativeAcpSessionID(window.id, options.nativeAcpBridgeID, state.NativeAcpSessionID)
		}
		if recovered != nil {
			recovered.release()
		}
		if lifecycle := agentRegistry[options.agentTool].lifecycle; lifecycle != nil && lifecycle.postRestoreWatch != nil {
			lifecycle.postRestoreWatch(s, window, options)
		}
		if firstID == "" {
			firstID = window.id
		}
		if state.Active {
			activeID = window.id
		}
		if s.windowUsesForegroundRedraw(window.id) {
			pendingRedraw = append(pendingRedraw, window.id)
		}
		restored++
	}
	if restored == 0 {
		_, err := s.createWindow(initialWindow)
		return err
	}
	s.markRestoreRedrawPending(pendingRedraw)
	if activeID == "" {
		activeID = firstID
	}
	if activeID != "" {
		_ = s.selectWindow(activeID)
	}
	return nil
}

func (s *muxServer) windowUsesForegroundRedraw(windowID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	window := s.windowByIDLocked(windowID)
	return window != nil && !window.closed && window.usesForegroundRedrawReplayLocked()
}

func (s *muxServer) markRestoreRedrawPending(windowIDs []string) {
	if len(windowIDs) == 0 {
		return
	}
	s.mu.Lock()
	if s.restoreRedrawPending == nil {
		s.restoreRedrawPending = make(map[string]bool, len(windowIDs))
	}
	for _, id := range windowIDs {
		s.restoreRedrawPending[id] = true
	}
	s.mu.Unlock()
}

// takeRestoreRedrawPending reports whether the window still needs post-restore
// redraw follow-ups and, if so, clears it so the follow-ups run only once.
func (s *muxServer) takeRestoreRedrawPending(windowID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.restoreRedrawPending[windowID] {
		return false
	}
	delete(s.restoreRedrawPending, windowID)
	return true
}

// scheduleRestoreRedrawFollowUps re-issues a forced foreground redraw for a
// freshly restored window a few times after it first becomes visible, so an
// agent that was still starting up when it first appeared is repainted without
// the user having to resize the terminal.
func (s *muxServer) scheduleRestoreRedrawFollowUps(windowID string) {
	s.mu.Lock()
	hasAttach := s.attachCountLocked() > 0
	s.mu.Unlock()
	if !hasAttach || !s.takeRestoreRedrawPending(windowID) {
		return
	}
	for _, delay := range restoreRedrawFollowUpDelays {
		scheduleRestoreRedraw(delay, func() {
			s.forceForegroundRedraw(windowID)
		})
	}
}

// forceForegroundRedraw makes [windowID] fully repaint through the synthetic
// width-1 redraw dance, whose intermediate one-cell frame is hidden from attach
// clients by the synchronized-redraw transaction. It repaints a restored window
// and a window that received a theme hint: a theme switch changes colors
// without changing the PTY size, so a real same-size SIGWINCH would not make
// the TUI re-emit explicitly-colored cells (e.g. Copilot CLI's header/footer
// bars). It is pinned to [windowID] and is a no-op if that window is no longer
// active (a concurrent switch will refresh the new window separately), is not a
// foreground-redraw window (plain shell), or when no client is attached.
func (s *muxServer) forceForegroundRedraw(windowID string) {
	if windowID == "" {
		return
	}
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	s.mu.Lock()
	if s.attachCountLocked() == 0 || s.activeID != windowID {
		s.mu.Unlock()
		return
	}
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed || !window.supportsForegroundRedrawLocked() {
		s.mu.Unlock()
		return
	}
	width, height := s.primaryAttachSizeLocked()
	s.mu.Unlock()
	if width <= 0 || height <= 0 {
		return
	}
	s.resizeWithRedraw(width, height, true, true, windowID)
}

func createWindowOptionsForRestore(
	state restoreWindowState,
	startInYoloMode bool,
) createWindowOptions {
	var restoreOrchestratorMcp *bool
	if state.OrchestratorMcpDisabled {
		disabled := false
		restoreOrchestratorMcp = &disabled
	}
	if isNativeAcpRestoreWindow(state) {
		args, _ := nativeAcpWindowArguments(state.NativeAcpBridgeID)
		agentTool := nativeAgentToolForProvider(state.NativeAcpProviderID)
		return createWindowOptions{
			name:                       firstNonEmptyString(state.Name, state.PaneTitle, "Native agent"),
			pinned:                     state.Pinned,
			cwd:                        state.Cwd,
			worktreePaths:              normalizeWorktreePaths(state.WorktreePaths, state.WorktreePath),
			args:                       args,
			paneTitle:                  firstNonEmptyString(state.PaneTitle, state.Name),
			agentTool:                  agentTool,
			agentToolConfirmed:         agentTool != "",
			nativeAcpBridgeID:          state.NativeAcpBridgeID,
			nativeTask:                 state.NativeTask,
			nativeAcpPreviousBridgeIDs: state.NativeAcpPreviousBridgeIDs,
			nativeAcpProviderID:        state.NativeAcpProviderID,
			nativeAcpDefaultStore:      state.NativeAcpDefaultStore,
			nativeAcpPermissionPolicy:  normalizeAcpPermissionPolicy(state.NativeAcpPermissionPolicy),
			nativeAcpMode:              recoveryAcpMode(state.NativeAcpProviderID, state.NativeAcpPermissionPolicy, state.NativeAcpMode),
			orchestratorMcp:            restoreOrchestratorMcp,
			cursorVisible:              state.CursorVisible,
			cursorVisibilityKnown:      state.CursorVisibilityKnown,
			privateModes:               privateModesForRestore(state.PrivateModes),
			terminalProgress:           copyTerminalProgressSnapshot(state.TerminalProgress),
			linkedArtifacts:            sanitizeRestoredLinkedArtifacts(state.LinkedArtifacts),
		}
	}
	agentTool := agentToolForRestore(state)
	if agentTool == "" {
		state.AgentSessionID = ""
		state.AgentSessionDir = ""
		state.AgentSessionPath = ""
		state.AgentSessionIdentityExact = false
	}
	agentReadOnly := state.AgentReadOnly && agentTool != ""
	effectiveYolo := startInYoloMode && !agentReadOnly
	command := ""
	var env []string
	if agentTool != "" {
		// Relaunch the executable that was actually running when it is an
		// alias of the tool (e.g. opencode2, codex-cli, claude-code) rather
		// than the canonical launcher. Non-wrapped tools with multiple CLI
		// aliases (such as antigravity) also fall back to the installed
		// executable from executableSearchOrder when no alias was captured.
		executable := ""
		launchSpec := agentRegistry[agentTool].launch
		if name := cleanProcessCommandName(state.CurrentCommand); name != "" &&
			name != agentTool &&
			name != launchSpec.executable &&
			agentToolFromCommandName(name) == agentTool {
			executable = name
		}
		if executable == "" && !launchSpec.wrappedLaunch && len(launchSpec.executableSearchOrder) > 1 {
			if resolved, _, err := resolveAgentExecutableFromOrder(launchSpec.executableSearchOrder, launchSpec.executable); err == nil &&
				resolved != "" &&
				resolved != launchSpec.executable {
				executable = resolved
			}
		}
		launch := ""
		if launchSpec.customLaunchCommand != nil {
			launch = launchSpec.customLaunchCommand(state, effectiveYolo)
		} else {
			launch = agentLaunchCommandWithReadOnly(agentTool, effectiveYolo, agentReadOnly, executable)
		}
		if !agentToolRelaunchable(agentTool) {
			if len(state.CommandLine) > 0 {
				launch = commandLineRelaunchCommand(agentTool, state.CommandLine)
			} else {
				launch = launchedCommandForRestore(state)
			}
			state.AgentSessionID = ""
		} else {
			env = agentLaunchEnvironment(agentTool, effectiveYolo)
		}
		command = launch
		if sessionID := strings.TrimSpace(state.AgentSessionID); sessionID != "" {
			if launchSpec.customResumeCommand != nil {
				resume := launchSpec.customResumeCommand(state, sessionID, effectiveYolo)
				command = resumeCommandWithFreshFallback(resume, launch)
			} else {
				resume := agentResumeCommandWithReadOnly(agentTool, sessionID, effectiveYolo, agentReadOnly, executable)
				resume = monkeyMuxAgentLaunchCommand(resume)
				if lifecycle := agentRegistry[agentTool].lifecycle; lifecycle != nil && lifecycle.wrapRestoreResume != nil {
					// Wrap the CLI before adding a shell sequence, so the identity
					// hook remains active when any restore wrapper completes.
					resume = lifecycle.wrapRestoreResume(sessionID, resume)
				}
				command = resumeCommandWithFreshFallback(
					resume,
					monkeyMuxAgentLaunchCommand(launch),
				)
			}
		}
		if strings.TrimSpace(command) == "" {
			env = nil
		}
	} else {
		// A program the helper does not know as an agent starts again from the
		// command the app launched it with.
		command = launchedCommandForRestore(state)
	}
	history := []byte(nil)
	if isShellRestoreWindow(state) {
		history = decodeRestoreHistory(state.HistoryBase64)
		if !state.HistoryStartsAtGround {
			history = sanitizeLegacyRestoreHistory(history)
		}
		history = terminalHistoryAtGroundBoundaries(
			history,
			terminalOutputParserSnapshot{},
		)
		history = stripTerminalProgressFromRestoreHistory(history)
	}
	agentToolConfirmed := state.AgentToolConfirmed ||
		strings.TrimSpace(state.AgentTool) != "" ||
		agentToolRestoredAsShell(state)
	// CLI and shell restoration starts a new process. Its old task progress is
	// stale until the new process reports its own OSC 9;4 state. The native ACP
	// branch above preserves progress because its agent process keeps running.
	// A command the program reported itself replaces the one worked out
	// above; it runs in the directory the program named, if it named one.
	resume := programResumeForRestore(state, agentTool)
	if agentReadOnly && resume != nil {
		// Never let a program-reported resume argv strip read-only flags or
		// re-enable YOLO permissions on a read-only terminal window.
		launchSpec := agentRegistry[agentTool].launch
		if isCommandLineYoloForAgent(agentTool, "", resume.Argv, nil) ||
			(launchSpec.readOnlyFlags != "" && !isCommandLineReadOnlyForAgent(agentTool, "", resume.Argv, nil)) {
			resume = nil
		}
	}
	if resume != nil {
		command = ""
		env = nil
		state.Cwd = resume.Cwd
		if state.Cwd == "" {
			state.Cwd, _ = os.UserHomeDir()
		}
		// The resumed program starts with the terminal in its default modes,
		// not the ones the old process left.
		state.CursorVisibilityKnown = false
		state.PrivateModes = nil
	}
	return createWindowOptions{
		nativeAcpPreviousBridgeIDs: state.NativeAcpPreviousBridgeIDs,
		name:                       firstNonEmptyString(state.Name, state.PaneTitle, state.CurrentCommand, "shell"),
		pinned:                     state.Pinned,
		cwd:                        state.Cwd,
		worktreePaths:              normalizeWorktreePaths(state.WorktreePaths, state.WorktreePath),
		command:                    command,
		env:                        env,
		programResume:              resume,
		launchCommand:              state.LaunchCommand,
		restoreCommand:             state.RestoreCommand,
		history:                    history,
		historyGraphemeClusterOff:  len(history) > 0 && state.HistoryGraphemeClusterOff,
		paneTitle:                  firstNonEmptyString(state.PaneTitle, state.Name),
		agentTool:                  agentTool,
		agentToolConfirmed:         agentToolConfirmed,
		agentYolo:                  effectiveYolo && agentTool != "",
		agentReadOnly:              agentReadOnly,
		agentSessionID:             state.AgentSessionID,
		agentSessionDir:            state.AgentSessionDir,
		agentSessionPath:           state.AgentSessionPath,
		agentSessionIdentityExact:  state.AgentSessionIdentityExact,
		orchestratorMcp:            restoreOrchestratorMcp,
		cursorVisible:              state.CursorVisible,
		cursorVisibilityKnown:      state.CursorVisibilityKnown,
		privateModes:               privateModesForRestore(state.PrivateModes),
		linkedArtifacts:            sanitizeRestoredLinkedArtifacts(state.LinkedArtifacts),
	}
}

func decodeRestoreHistory(encoded string) []byte {
	if strings.TrimSpace(encoded) == "" {
		return nil
	}
	history, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil
	}
	if len(history) > windowHistoryLimitBytes {
		return append([]byte(nil), history[len(history)-windowHistoryLimitBytes:]...)
	}
	return history
}

func isShellRestoreWindow(state restoreWindowState) bool {
	agentTool := agentToolForRestore(state)
	if agentTool != "" {
		return false
	}
	command := cleanProcessCommandName(state.CurrentCommand)
	return command == "" || isShellCommandName(command)
}

type createWindowOptions struct {
	nativeTask                 windowTask
	windowID                   string
	name                       string
	pinned                     bool
	cwd                        string
	worktreePaths              []string
	command                    string
	args                       []string
	env                        []string
	launchCommand              string
	restoreCommand             string
	history                    []byte
	historyGraphemeClusterOff  bool
	paneTitle                  string
	agentTool                  string
	agentToolConfirmed         bool
	agentYolo                  bool
	agentReadOnly              bool
	agentSessionID             string
	agentSessionDir            string
	agentSessionPath           string
	agentSessionIdentityExact  bool
	cellWidth                  int
	cellHeight                 int
	nativeAcpBridgeID          string
	nativeAcpPreviousBridgeIDs []string
	nativeAcpProviderID        string
	nativeAcpDefaultStore      bool
	nativeAcpPermissionPolicy  string
	nativeAcpMode              string
	orchestratorMcp            *bool
	mcpUnverified              bool
	cursorVisible              bool
	cursorVisibilityKnown      bool
	privateModes               map[string]bool
	terminalProgress           *terminalProgressSnapshot
	linkedArtifacts            []windowLinkedArtifact
	themeHint                  []byte
	capabilityHint             []byte
	// programResume starts the window with a command reported through
	// OSC 7577 instead of command.
	programResume *programResumeState
	// background creates the window without switching the active window when
	// another window is already active.
	background bool
	// replaceOrder and activateOnlyIfNoActive let in-place restarts keep the
	// replaced window's stable relative slot across overlapping restarts
	// without stealing focus if the user switched to another window while the
	// restart was in flight.
	replaceOrder           uint64
	activateOnlyIfNoActive bool
}

// maxPreviousNativeAcpBridgeIDs bounds how many earlier bridges a window
// remembers. A notification older than that many restarts is not followed.
const maxPreviousNativeAcpBridgeIDs = 8

// previousNativeAcpBridgeIDs returns previous with retired appended, newest
// last, without current, duplicates or invalid ids.
func previousNativeAcpBridgeIDs(previous []string, retired string, current string) []string {
	var ids []string
	for _, id := range append(slices.Clone(previous), retired) {
		if id == current || !validAcpBridgeID(id) {
			continue
		}
		if index := slices.Index(ids, id); index >= 0 {
			ids = slices.Delete(ids, index, index+1)
		}
		ids = append(ids, id)
	}
	if len(ids) > maxPreviousNativeAcpBridgeIDs {
		ids = ids[len(ids)-maxPreviousNativeAcpBridgeIDs:]
	}
	return ids
}

func newWindowAgentTool(
	options createWindowOptions,
	name string,
) (tool string, confirmed bool) {
	if strings.TrimSpace(options.nativeAcpProviderID) != "" || strings.TrimSpace(options.nativeAcpBridgeID) != "" {
		tool = nativeAgentToolForProvider(options.nativeAcpProviderID)
		return tool, tool != ""
	}
	if options.agentToolConfirmed {
		return options.agentTool, true
	}
	commandTool := agentToolFromCommandText(options.command)
	tool = firstNonEmptyString(
		options.agentTool,
		commandTool,
		agentToolFromCommandName(name),
	)
	confirmed = strings.TrimSpace(options.agentTool) != "" || commandTool != ""
	return tool, confirmed
}

func (s *muxServer) createWindow(options createWindowOptions) (*muxWindow, error) {
	return s.createWindowWithStarter(options, s.startWindowWithCellSize)
}

// startWindowWithCellSize starts a window whose pty already reports the pixel
// size of its grid, so a program that reads it once at launch sees it.
func (s *muxServer) startWindowWithCellSize(
	cmd *exec.Cmd,
	cols int,
	rows int,
) (muxPty, muxProcess, error) {
	s.mu.Lock()
	cellWidth, cellHeight := s.cellWidthPx, s.cellHeightPx
	s.mu.Unlock()
	if !validCellPixelSize(cellWidth, cellHeight) {
		return startWindow(cmd, cols, rows)
	}
	return startWindowSized(cmd, cols, rows, cols*cellWidth, rows*cellHeight)
}

// createWindowWithStarter lets lifecycle tests gate startup without global hooks.
func (s *muxServer) createWindowWithStarter(
	options createWindowOptions,
	start func(*exec.Cmd, int, int) (muxPty, muxProcess, error),
) (*muxWindow, error) {
	options.command = monkeyMuxAgentLaunchCommand(options.command)
	var replay []byte
	var snapshots []windowSnapshot
	var addedSnapshot *windowSnapshot
	var serverID string
	var orderRevision uint64
	var stateRevision uint64
	var foregroundProcessGroup int
	var refreshPendingFocus bool
	var refreshPendingResize bool
	cwd := resolveStartupDirectory(options.cwd)

	shell := defaultShellPath()
	cmd := shellCommand(shell)
	name := filepath.Base(shell)
	resumedDirectly := false
	var resumeInput []byte
	if len(options.args) > 0 {
		cmd = exec.Command(options.args[0], options.args[1:]...)
		name = filepath.Base(options.args[0])
	} else if options.programResume != nil {
		options.command = ""
		// The reported directory was validated as it is; resolving it again
		// as typed text would trim it or settle for an ancestor.
		resumeDirectory := cwd
		if reported := options.programResume.Cwd; reported != "" {
			resumeDirectory = reported
			if directoryExists(reported) {
				cwd = reported
			}
		}
		var err error
		cmd, resumedDirectly, resumeInput, err = programResumeCommand(
			shell,
			*options.programResume,
			resumeDirectory,
		)
		if err != nil {
			return nil, err
		}
		name = filepath.Base(options.programResume.Argv[0])
	} else if strings.TrimSpace(options.command) != "" {
		cmd = shellCommandForScript(shell, strings.TrimSpace(options.command))
	}
	if strings.TrimSpace(options.name) != "" {
		name = strings.TrimSpace(options.name)
	} else if strings.TrimSpace(options.command) != "" {
		name = firstShellWord(options.command)
	}
	agentTool, agentToolConfirmed := newWindowAgentTool(options, name)
	agentYolo := options.agentYolo ||
		(agentTool != "" && isCommandLineYoloForAgent(agentTool, options.command, options.args, options.env))
	agentReadOnly := !agentYolo && (options.agentReadOnly ||
		(agentTool != "" && isCommandLineReadOnlyForAgent(agentTool, options.command, options.args, options.env)))
	// Keep agent windows open when the agent exits abnormally right after
	// launching, so a fast startup failure (for example a locked macOS login
	// keychain that makes cursor-agent print an error and exit immediately)
	// stays on screen instead of the window closing before it can be read.
	if len(options.args) == 0 &&
		strings.TrimSpace(options.command) != "" &&
		agentTool != "" {
		cmd = shellCommandForScript(
			shell,
			holdAgentWindowCommand(shell, strings.TrimSpace(options.command)),
		)
	}
	paneTitle := firstNonEmptyString(options.paneTitle, name)
	cursorVisible := true
	if options.cursorVisibilityKnown {
		cursorVisible = options.cursorVisible
	}
	if cwd != "" {
		cmd.Dir = cwd
	}
	resumeToken := ""
	if programResumeEnabled() {
		resumeToken = newProgramResumeToken()
	}
	windowEnvToken := newWindowEnvToken()
	env := withProgramResumeToken(
		withForwardedAgentSocket(terminalEnvironment(os.Environ())),
		resumeToken,
	)
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, errServerClosed
	}
	sessionName := s.session
	serverSocketPath := s.socketPath
	s.pendingWindowStarts.Add(1)
	s.pendingWindowStartCount++
	cols, rows := s.publishedWidth, s.publishedHeight
	s.mu.Unlock()

	for _, entry := range options.env {
		if key, value, ok := strings.Cut(entry, "="); ok && key != "" {
			env = withAgentLaunchEnvironment(env, key, value)
		}
	}
	// Clear both inherited and caller-supplied identity before setting this
	// window's own values. This also drops the retired session variable.
	env = withoutWorkspaceIdentity(env)
	// Only write MONKEYMUX_ORCHESTRATOR_MCP into a window's environment for an
	// explicit per-window override (such as leaf workers opting out with
	// orchestrator_mcp=false). Ordinary windows consult the host policy file
	// dynamically at agent launch time, so live host toggles reach existing
	// shells without restarting windows.
	orchestratorMcpDisabled := (options.orchestratorMcp != nil && !*options.orchestratorMcp) ||
		!orchestratorMcpEnabled(options.env)
	if orchestratorMcpDisabled {
		env = withAgentLaunchEnvironment(env, orchestratorMcpEnableEnvVar, "0")
	}
	if sessionName != "" {
		env = withAgentLaunchEnvironment(env, orchestratorWorkspaceEnvVar, sessionName)
	}
	if serverSocketPath != "" {
		env = withAgentLaunchEnvironment(env, orchestratorSocketEnvVar, serverSocketPath)
	}
	if windowEnvToken != "" {
		env = withAgentLaunchEnvironment(env, orchestratorWindowTokenEnvVar, windowEnvToken)
	}
	cmd.Env = env

	sessionWatch, finishSessionWatch := s.prepareAgentSessionWatch(agentTool, cwd, options)
	defer finishSessionWatch()
	windowPty, proc, err := start(cmd, cols, rows)
	if err != nil {
		s.mu.Lock()
		s.pendingWindowStartCount--
		var teardown func()
		if s.idleShutdownDeferred {
			teardown = s.beginIdleShutdownLocked()
		}
		s.mu.Unlock()
		s.pendingWindowStarts.Done()
		if teardown != nil {
			go teardown()
		}
		return nil, err
	}

	initialWorktreePaths := normalizeWorktreePaths(options.worktreePaths, "")
	var initialWorktreeOwnerKey sessionMetadataKey
	deferSyncPersistableWorktree := false
	if options.nativeAcpBridgeID == "" {
		if key, ok := makeWindowSessionKey(agentTool, options.agentSessionID); ok {
			if key.isPersistable() {
				// Defer hydration/seeding for persistable sessions until after
				// the window is registered in s.windows so concurrent updates
				// from other windows never miss the newly created window.
				deferSyncPersistableWorktree = true
			} else {
				initialWorktreeOwnerKey = key
			}
		}
	}

	s.attachMu.Lock()
	s.mu.Lock()
	s.pendingWindowStartCount--
	if s.closed {
		// close() sets s.closed and snapshots s.windows under this same lock,
		// so a window registered from here on would never be torn down and its
		// watchers would join the group after close already waited. Tear the
		// freshly started process down instead of publishing it.
		s.mu.Unlock()
		s.attachMu.Unlock()
		go func() {
			defer s.pendingWindowStarts.Done()
			cleanupRejectedWindow(windowPty, proc)
		}()
		return nil, errServerClosed
	}
	// Registering the watchers here, rather than beside the `go` statements
	// below, keeps the count paired with the s.closed transition: once close()
	// observes s.closed it knows no further watchers can be added, so its Wait
	// cannot race an Add.
	s.windowWatchers.Add(2)
	s.pendingWindowStarts.Done() // Transfer ownership to the watchers under s.mu.
	s.idleShutdownDeferred = false
	windowID := ""
	if num, ok := parseWindowIDNumber(options.windowID); ok &&
		s.windowByIDLocked(fmt.Sprintf("@%d", num)) == nil {
		windowID = fmt.Sprintf("@%d", num)
		if num > s.nextID {
			s.nextID = num
		}
	} else {
		s.nextID++
		windowID = fmt.Sprintf("@%d", s.nextID)
	}
	s.ensureWindowOrdersLocked()
	windowOrder := options.replaceOrder
	if windowOrder == 0 {
		s.nextWindowOrder++
		windowOrder = s.nextWindowOrder
	} else if windowOrder > s.nextWindowOrder {
		s.nextWindowOrder = windowOrder
	}
	window := &muxWindow{
		agentSessionWatch:          sessionWatch,
		id:                         windowID,
		envToken:                   windowEnvToken,
		index:                      len(s.windows),
		order:                      windowOrder,
		pinned:                     options.pinned,
		task:                       options.nativeTask,
		taskInput:                  options.nativeTask.Input,
		name:                       name,
		cwd:                        cwd,
		worktreePaths:              initialWorktreePaths,
		worktreeOwnerKey:           initialWorktreeOwnerKey,
		command:                    filepath.Base(cmd.Path),
		launchCommand:              options.launchCommand,
		restoreCommand:             options.restoreCommand,
		agentTool:                  agentTool,
		agentToolConfirmed:         agentToolConfirmed,
		agentYolo:                  agentYolo,
		agentReadOnly:              agentReadOnly,
		agentSessionID:             options.agentSessionID,
		agentSessionDir:            options.agentSessionDir,
		agentSessionPath:           options.agentSessionPath,
		agentSessionIdentityExact:  options.agentSessionIdentityExact,
		nativeAcpBridgeID:          options.nativeAcpBridgeID,
		nativeAcpPreviousBridgeIDs: previousNativeAcpBridgeIDs(options.nativeAcpPreviousBridgeIDs, "", options.nativeAcpBridgeID),
		nativeAcpProviderID:        options.nativeAcpProviderID,
		nativeAcpDefaultStore:      options.nativeAcpDefaultStore,
		nativeAcpPermissionPolicy:  normalizeAcpPermissionPolicy(options.nativeAcpPermissionPolicy),
		nativeAcpMode:              options.nativeAcpMode,
		orchestratorMcpDisabled:    orchestratorMcpDisabled,
		linkedArtifacts:            copyWindowLinkedArtifacts(options.linkedArtifacts),
		foregroundPid:              proc.Pid(),
		foregroundCommand:          filepath.Base(cmd.Path),
		foregroundCommandPid:       proc.Pid(),
		// A shell window's resume starts the shell itself, with the program
		// as its first job (resumeInput).
		interactiveShell: len(options.args) == 0 && strings.TrimSpace(options.command) == "" &&
			(options.programResume == nil || len(resumeInput) > 0),
		directProcess:             len(options.args) > 0 || resumedDirectly,
		programResumeToken:        resumeToken,
		paneTitle:                 paneTitle,
		pty:                       windowPty,
		ptyWidth:                  cols,
		ptyHeight:                 rows,
		screenWidth:               cols,
		screenHeight:              rows,
		proc:                      proc,
		history:                   append([]byte(nil), options.history...),
		historyGraphemeClusterOff: options.historyGraphemeClusterOff,
		createdAt:                 time.Now(),
		lastActivity:              time.Now(),
		cursorVisible:             cursorVisible,
		cursorVisibilityKnown:     options.cursorVisibilityKnown,
		privateModes:              copyPrivateModes(options.privateModes),
		terminalProgress:          copyTerminalProgressSnapshot(options.terminalProgress),
	}
	if len(resumeInput) > 0 {
		_, _ = windowPty.Write(resumeInput)
	}
	if resume := options.programResume; resume != nil && resumedDirectly {
		// The window's process is the resumed program, which owns the command
		// until it reports, clears or exits, so a second upgrade before its
		// first report still brings it back. Where a helper starts the
		// program instead, the helper reports for it.
		window.programResumeClock = 1
		window.programResume = map[int]programResumeRecord{proc.Pid(): {
			argv:     append([]string(nil), resume.Argv...),
			cwd:      resume.Cwd,
			accepted: 1,
		}}
	}
	if options.replaceOrder != 0 {
		pos := len(s.windows)
		for i, candidate := range s.windows {
			if candidate.order > window.order {
				pos = i
				break
			}
		}
		s.windows = append(s.windows, nil)
		copy(s.windows[pos+1:], s.windows[pos:])
		s.windows[pos] = window
	} else {
		s.windows = append(s.windows, window)
	}
	s.normalizeWindowPartitionLocked()
	if s.recovery != nil {
		// A new window here means this server is serving the workspace again.
		s.recovery.handoff = nil
		s.recovery.beforeInterrupt = nil
	}
	// The pty started with the cell size known then; a client may have
	// reported another one while the program was starting.
	if window.setCellPixelSize(s.cellWidthPx, s.cellHeightPx) {
		window.reportCellPixelSize()
	}
	shouldActivate := !(options.background || options.activateOnlyIfNoActive) || s.activeID == ""
	if shouldActivate {
		s.switchActiveWindowLocked(window, time.Now())
	} else {
		s.refreshWindowVisibilityLocked()
	}
	// Seed the Kitty image cache from any restored history so an image shown
	// before a server restart can still be replayed on the next reattach.
	if window.observeKittyGraphicsLocked(window.history) {
		s.enforceGlobalKittyImageBudgetLocked()
	}
	var imageFollowUp []byte
	if shouldActivate {
		s.clearAlertsLocked(window.id)
		replay, imageFollowUp = s.replayBytesWithImageFollowUpLocked(window, nil)
		foregroundProcessGroup = window.foregroundProcessGroupLocked()
	}
	serverID = s.serverIDLocked()
	orderRevision = s.bumpOrderRevisionLocked()
	stateRevision = s.stateRevisionLocked()
	snapshots = s.snapshotsLocked()
	addedSnapshot = snapshotByID(snapshots, window.id)
	if shouldActivate {
		refreshPendingFocus =
			s.pendingFocusRefreshConn != nil &&
				s.pendingFocusRefreshConn == s.attachConn
		refreshPendingResize =
			s.pendingResizeWidth > 0 && s.pendingResizeHeight > 0
	}
	s.mu.Unlock()

	// attachMu has been held since before activation, as in
	// selectWindowWithSkip, so a concurrent selection cannot publish another
	// window's screen between this activation and its replay.
	redrew := false
	if shouldActivate {
		redrew = s.broadcastAttachReplayAndResizeLocked(replay, imageFollowUp, window)
	}
	s.attachMu.Unlock()
	if shouldActivate && (refreshPendingFocus || refreshPendingResize) {
		s.refreshPendingClientViewport(refreshPendingFocus, refreshPendingResize)
	}
	if redrew {
		signalForegroundResize(foregroundProcessGroup)
	}
	// The watcher count was registered under s.mu above, alongside the s.closed
	// check, so it is deliberately not incremented here.
	readerDone := make(chan struct{})
	go func() {
		defer s.windowWatchers.Done()
		defer close(readerDone)
		s.readWindow(window)
	}()
	go func() {
		defer s.windowWatchers.Done()
		if err := proc.Wait(); err != nil {
			s.noteInterruptedWindow(window, err)
		}
		// Output the child wrote before exiting may still be buffered in the
		// terminal. Keep the window registered until its reader has drained it.
		drainExitedWindowOutput(window, readerDone)
		s.markWindowClosedForWindow(window, window.id)
	}()
	s.broadcast(controlResponse{
		Type:          "window_added",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        addedSnapshot,
	})
	s.broadcast(controlResponse{
		Type:          "window_list",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snapshots,
	})
	if shouldActivate {
		s.broadcast(controlResponse{
			Type:          "active_window_changed",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Windows:       snapshots,
		})
	}
	if deferSyncPersistableWorktree {
		s.syncWindowSessionWorktree(window.id)
	}
	return window, nil
}

// cleanupRejectedWindow exclusively owns a started but unpublished window.
// There is no useful work to preserve, so force termination immediately rather
// than leaving a hangup-ignoring child alive. No Wait may run before Kill: on
// Unix the unreaped leader reserves its PID/PGID throughout group signaling.
// Keep terminal close and Wait off the rejection path, too.
func cleanupRejectedWindow(windowPty muxPty, proc muxProcess) {
	proc.Kill()
	_ = windowPty.Close()
	_ = proc.Wait()
}

// windowReplyQueue carries replies the daemon answers itself (theme and
// capability answers) from a window's output reader to its input. The reader
// must never wait for inputMu: a paste can hold it while blocked on a child
// that is itself blocked writing output only that reader drains. Queued
// replies are written in order, ahead of any input written after them, by the
// next input write or by a drainer goroutine (at most one waits for inputMu).
type windowReplyQueue struct {
	mu           sync.Mutex
	pending      [][]byte
	pendingBytes int
	drainQueued  bool
}

const windowReplyQueueLimitBytes = 64 * 1024

func (s *muxServer) queueWindowReply(window *muxWindow, data []byte) {
	q := &window.replies
	q.mu.Lock()
	if q.pendingBytes+len(data) > windowReplyQueueLimitBytes {
		q.mu.Unlock()
		return
	}
	q.pending = append(q.pending, data)
	q.pendingBytes += len(data)
	startDrain := !q.drainQueued
	q.drainQueued = true
	q.mu.Unlock()
	if startDrain {
		go s.drainWindowReplies(window)
	}
}

func (s *muxServer) drainWindowReplies(window *muxWindow) {
	window.inputMu.Lock()
	defer window.inputMu.Unlock()
	window.replies.mu.Lock()
	window.replies.drainQueued = false
	window.replies.mu.Unlock()
	_ = s.writeQueuedWindowRepliesLocked(window)
}

// writeQueuedWindowRepliesLocked requires window.inputMu.
func (s *muxServer) writeQueuedWindowRepliesLocked(window *muxWindow) error {
	replies := window.replies.take()
	for _, reply := range replies {
		if _, err := s.writeWindowDataLocked(window, reply, false, true); err != nil {
			return err
		}
	}
	return nil
}

// take removes every queued reply; retiring a window uses it to cancel them.
func (q *windowReplyQueue) take() [][]byte {
	q.mu.Lock()
	defer q.mu.Unlock()
	replies := q.pending
	q.pending, q.pendingBytes = nil, 0
	return replies
}

// windowInjectInputQueue serializes control-plane inject_input writes per
// window off the handleControl read loop, so a pane whose child stops reading
// stdin cannot stall ping, window switching, resize, or multiplexed ACP
// streams on the same control connection.
type windowInjectedInput struct {
	data           []byte
	bracketedPaste bool
	submit         bool
	submitDelay    time.Duration
	orchestrator   bool
	onDone         func(error)
}

type windowInjectInputQueue struct {
	mu           sync.Mutex
	pending      []windowInjectedInput
	pendingBytes int
	drainRunning bool
	closed       bool
}

var (
	windowInjectInputQueueLimit = attachWriteQueueLimitBytes
	errWindowInputQueueFull     = errors.New("window input queue is full")
	errThemeWorkQueueFull       = errors.New("theme update queue is full")
)

const serverThemeWorkQueueLimit = 256

// serverThemeWorkQueue serializes focus_changed and theme_changed theme-hint
// deliveries off the handleControl read loop so back-to-back light/dark
// transitions preserve FIFO order without stalling control-plane traffic.
type serverThemeWorkQueue struct {
	mu      sync.Mutex
	queue   []func()
	running bool
	closed  bool
}

func (q *serverThemeWorkQueue) enqueue(fn func()) error {
	q.mu.Lock()
	if q.closed {
		q.mu.Unlock()
		return os.ErrClosed
	}
	if len(q.queue) >= serverThemeWorkQueueLimit {
		q.mu.Unlock()
		return errThemeWorkQueueFull
	}
	q.queue = append(q.queue, fn)
	if q.running {
		q.mu.Unlock()
		return nil
	}
	q.running = true
	q.mu.Unlock()
	go q.drain()
	return nil
}

func (q *serverThemeWorkQueue) drain() {
	for {
		q.mu.Lock()
		if q.closed || len(q.queue) == 0 {
			q.queue = nil
			q.running = false
			q.mu.Unlock()
			return
		}
		fn := q.queue[0]
		q.queue[0] = nil
		q.queue = q.queue[1:]
		if len(q.queue) == 0 {
			q.queue = nil
		}
		q.mu.Unlock()
		fn()
	}
}

func (q *serverThemeWorkQueue) close() {
	q.mu.Lock()
	q.closed = true
	q.queue = nil
	q.mu.Unlock()
}

func (q *windowInjectInputQueue) close(err error) {
	q.mu.Lock()
	q.closed = true
	pending := q.pending
	q.pending = nil
	q.pendingBytes = 0
	q.mu.Unlock()
	for _, item := range pending {
		if item.onDone != nil {
			item.onDone(err)
		}
	}
}

func (s *muxServer) enqueueWindowInjectedInput(
	windowID string,
	data []byte,
	bracketedPaste bool,
	onDone func(error),
) error {
	return s.enqueueWindowInjectedInputWithSubmit(windowID, data, bracketedPaste, false, 0, false, onDone)
}

func (s *muxServer) enqueueWindowInjectedInputWithSubmit(
	windowID string,
	data []byte,
	bracketedPaste bool,
	submit bool,
	submitDelay time.Duration,
	orchestrator bool,
	onDone func(error),
) error {
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		return fmt.Errorf("window %q not found", windowID)
	}
	s.mu.Unlock()

	limit := windowInjectInputQueueLimit
	if limit <= 0 {
		limit = attachWriteQueueLimitBytes
	}
	q := &window.injectInput
	q.mu.Lock()
	if q.closed {
		q.mu.Unlock()
		return fmt.Errorf("window %q not found", windowID)
	}
	if len(data) > limit || q.pendingBytes+len(data) > limit {
		q.mu.Unlock()
		return errWindowInputQueueFull
	}
	copied := append([]byte(nil), data...)
	q.pending = append(q.pending, windowInjectedInput{
		data:           copied,
		bracketedPaste: bracketedPaste,
		submit:         submit,
		submitDelay:    submitDelay,
		orchestrator:   orchestrator,
		onDone:         onDone,
	})
	q.pendingBytes += len(copied)
	startDrain := !q.drainRunning
	q.drainRunning = true
	q.mu.Unlock()
	if startDrain {
		go s.drainWindowInjectedInput(window)
	}
	return nil
}

func (s *muxServer) drainWindowInjectedInput(window *muxWindow) {
	q := &window.injectInput
	for {
		q.mu.Lock()
		if len(q.pending) == 0 {
			q.drainRunning = false
			q.mu.Unlock()
			return
		}
		item := q.pending[0]
		q.pending[0] = windowInjectedInput{}
		q.pending = q.pending[1:]
		if len(q.pending) == 0 {
			q.pending = nil
		}
		q.pendingBytes -= len(item.data)
		q.mu.Unlock()
		var err error
		if item.orchestrator {
			err = s.orchestratorAccess()
		}
		if err == nil && len(item.data) > 0 {
			err = s.writeWindowInput(window.id, item.data, item.bracketedPaste)
		}
		if err == nil && item.submit {
			if item.submitDelay > 0 {
				time.Sleep(item.submitDelay)
			}
			if item.orchestrator {
				err = s.orchestratorAccess()
			}
			if err == nil {
				err = s.writeWindowInput(window.id, []byte("\r"), false)
			}
		}
		if item.onDone != nil {
			item.onDone(err)
		}
	}
}

func (s *muxServer) readWindow(window *muxWindow) {
	buf := make([]byte, 32*1024)
	for {
		n, err := window.pty.Read(buf)
		if n > 0 {
			s.scheduleProcessMetadataRefresh(window)
			s.deliverWindowOutput(window, buf[:n])
		}
		if err != nil {
			s.flushSplitSequence(window, 0, true)
			return
		}
	}
}

// conPtySplitSequenceDelay bounds how long an escape sequence cut off at the
// end of a ConPTY window's read waits for the rest.
const conPtySplitSequenceDelay = 25 * time.Millisecond

// win32InputModeEnable is how ConPTY turns on win32-input-mode when it starts.
const win32InputModeEnable = "[?9001h"

// deliverWindowOutput hands a read of the window's pty to handleWindowOutput.
//
// MonkeyMux answers a ConPTY window's cursor position queries itself (see
// conPtyCursorQueriesLocked), but only from output it can scan whole: a query,
// or the absolute cursor move before it, cut off at the end of a read would
// otherwise send the query to the terminal, whose answer can come after
// ConPTY stopped waiting. So an escape sequence cut off at the end of a
// ConPTY window's read is held until the next read completes it, or briefly
// if none does, along with whether its read left a query to the terminal.
func (s *muxServer) deliverWindowOutput(window *muxWindow, chunk []byte) {
	window.outputMu.Lock()
	defer window.outputMu.Unlock()
	data := chunk
	behindQuery := false
	if len(window.splitSequence) > 0 {
		data = append(window.splitSequence, chunk...)
		behindQuery = window.splitSequenceBehindQuery
		window.splitSequence = nil
		window.splitSequenceBehindQuery = false
	}
	window.splitSequenceGeneration++
	s.mu.Lock()
	conPty := window.win32InputMode
	s.mu.Unlock()
	// On Windows every window is a ConPTY one, including before ConPTY's
	// output turns win32-input-mode on, which a read can also cut off.
	conPty = conPty || runtime.GOOS == "windows" ||
		bytes.Contains(data, []byte(win32InputModeEnable))
	hold := 0
	if conPty {
		hold = incompleteEscapeSuffixLength(data)
	}
	held := data[len(data)-hold:]
	data = data[:len(data)-hold]
	if len(data) > 0 {
		s.handleWindowOutputContinuing(window, data, behindQuery)
		s.mu.Lock()
		// A query before an earlier held sequence still orders this one.
		behindQuery = behindQuery || window.leftQueryToTerminal
		s.mu.Unlock()
	}
	if hold > 0 {
		// Only a query the terminal still answers orders what follows.
		window.splitSequence = append([]byte(nil), held...)
		window.splitSequenceBehindQuery = behindQuery
		generation := window.splitSequenceGeneration
		time.AfterFunc(conPtySplitSequenceDelay, func() {
			s.flushSplitSequence(window, generation, false)
		})
	}
}

// flushSplitSequence delivers a held sequence that nothing completed: with
// force, or when generation is still the latest delivery.
func (s *muxServer) flushSplitSequence(window *muxWindow, generation uint64, force bool) {
	window.outputMu.Lock()
	defer window.outputMu.Unlock()
	if len(window.splitSequence) == 0 ||
		(!force && window.splitSequenceGeneration != generation) {
		return
	}
	data := window.splitSequence
	behindQuery := window.splitSequenceBehindQuery
	window.splitSequence = nil
	window.splitSequenceBehindQuery = false
	window.splitSequenceGeneration++
	s.handleWindowOutputContinuing(window, data, behindQuery)
}

// handleWindowOutputContinuing handles chunk, which with behindQuery
// continues a read that held a query ahead of it.
func (s *muxServer) handleWindowOutputContinuing(window *muxWindow, chunk []byte, behindQuery bool) {
	if behindQuery {
		s.mu.Lock()
		window.cursorQueryBarrier = true
		s.mu.Unlock()
	}
	s.handleWindowOutputForWindow(window, window.id, chunk)
}

// incompleteEscapeSuffixLength returns the length of a CSI sequence, or a
// lone ESC, that data ends inside of, or 0.
func incompleteEscapeSuffixLength(data []byte) int {
	start := bytes.LastIndexByte(data, 0x1b)
	if start < 0 || len(data)-start > csiBufferLimitBytes {
		return 0
	}
	tail := data[start+1:]
	if len(tail) == 0 {
		return 1
	}
	if tail[0] != '[' {
		return 0
	}
	for _, b := range tail[1:] {
		// Parameter and intermediate bytes; a final byte completes it.
		if b < 0x20 || b > 0x3f {
			return 0
		}
	}
	return len(data) - start
}

// outputHasTerminalQuery reports whether data, whose first leadingUtf8Prefix
// bytes continue a character from earlier output, holds a query for the
// terminal.
func outputHasTerminalQuery(data []byte, leadingUtf8Prefix int) bool {
	for i := 0; i < len(data); {
		end, isQuery, incomplete, recognized :=
			terminalQuerySequenceAtWithUtf8Prefix(data, i, leadingUtf8Prefix)
		if incomplete {
			return false
		}
		if !recognized {
			i++
			continue
		}
		if isQuery {
			return true
		}
		i = end
	}
	return false
}

// scheduleProcessMetadataRefresh runs a due metadata refresh off the output
// reader: a process-table query and session discovery can take hundreds of
// milliseconds, and the reader must keep draining the pane meanwhile. At most
// one refresh per window is in flight, and the shared process-table cache
// serves concurrent refreshes from one query. refreshProcessMetadata re-checks
// the window's process identity before committing what it found.
func (s *muxServer) scheduleProcessMetadataRefresh(window *muxWindow) {
	s.mu.Lock()
	minInterval := processMetadataInterval
	if len(s.attachClients) == 0 && len(s.controls) == 0 {
		minInterval = detachedProcessMetadataInterval
	}
	if s.closed || window.closed || window.pty == nil || window.metadataRefreshInFlight ||
		(!window.lastProcessMetadataRefresh.IsZero() &&
			time.Since(window.lastProcessMetadataRefresh) < minInterval) {
		s.mu.Unlock()
		return
	}
	window.metadataRefreshInFlight = true
	// Registered under s.mu while open, like the other window watchers, so
	// close waits for the refresh instead of racing its commit.
	s.windowWatchers.Add(1)
	s.mu.Unlock()
	go func() {
		defer s.windowWatchers.Done()
		s.refreshProcessMetadataAndBroadcast(window)
	}()
}

func (s *muxServer) refreshProcessMetadataAndBroadcast(window *muxWindow) {
	s.mu.Lock()
	before := window.broadcastIdentityLocked()
	s.mu.Unlock()
	s.refreshProcessMetadata(window.id)
	s.mu.Lock()
	window.metadataRefreshInFlight = false
	if !s.closed && s.windowByIDLocked(window.id) == window && !window.closed &&
		window.broadcastIdentityLocked() != before {
		snap := s.snapshotLocked(window)
		serverID := s.serverIDLocked()
		orderRevision := s.orderRevisionLocked()
		stateRevision := s.bumpStateRevisionLocked()
		window.lastBroadcast = time.Now()
		s.broadcastLocked(controlResponse{
			Type:          "window_updated",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Window:        &snap,
		})
	}
	s.mu.Unlock()
}

func (s *muxServer) handleWindowOutput(windowID string, chunk []byte) {
	s.handleWindowOutputForWindow(nil, windowID, chunk)
}

func (s *muxServer) handleWindowOutputForWindow(target *muxWindow, windowID string, chunk []byte) {
	var attach net.Conn
	var forwarded []byte
	var failoverForwarded []byte
	var secondaryForwarded []byte
	var terminalQueries []byte
	var themeHint []byte
	var themeHintData []byte
	var capabilityHintData []byte
	var shouldWrite bool
	var refreshPendingFocus bool
	var refreshPendingResize bool
	var shouldBroadcastUpdate bool
	var refreshOnly bool
	var maxAttachSequence uint64
	var outputGeneration uint64
	now := time.Now()

	for {
		s.mu.Lock()
		window := s.windowByIDLocked(windowID)
		waitForAttachTransition :=
			s.attachViewportTransitionWindowID == windowID &&
				window != nil &&
				(target == nil || window == target) &&
				!window.closed &&
				terminalViewportTransitionSafe(window)
		s.mu.Unlock()
		if !waitForAttachTransition {
			break
		}
		time.Sleep(time.Millisecond)
	}

	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || (target != nil && window != target) || window.closed {
		s.mu.Unlock()
		return
	}
	expectedWindow := window
	before := window.broadcastIdentityLocked()
	window.programStatusSteps = window.programStatusSteps[:0]
	window.programStatusStepping = true
	window.terminalOutputForwarding =
		s.activeID == windowID && s.attachCountLocked() > 0
	// A primary may have paused before the resize handoff completes.
	// Use the same parser for this read's cursor and query decisions.
	var owner *attachClient
	if window.terminalOutputForwarding {
		owner = s.terminalOwnerLocked(s.primaryAttachClientLocked())
	}
	paused := owner != nil && s.hiddenClientIDs[owner.id].paused
	window.visibility.potentiallyVisible = s.windowPotentiallyVisibleLocked(window)
	window.kittyClipboard.route = s.kittyClipboardRouteLocked(window)
	wasNotificationOscSeq := window.notificationOscSeq
	// PTY output may contain real work even during a resize redraw pause.
	// Replaying retained bytes bypasses this path and must not count as activity.
	window.lastActivity = now
	// Found before the chunk moves the output parser state they depend on.
	var cursorQueries [][2]int
	heldByRedraw := window.terminalOutputForwarding && window.redrawForwardingPaused
	behindQuery := window.cursorQueryBarrier
	window.cursorQueryBarrier = false
	chunkUtf8Prefix := leadingUtf8ContinuationPrefix(chunk, window.queryUtf8Remaining)
	// ConPTY turns win32-input-mode on as it starts, possibly in the read
	// that holds its first query.
	conPtyFrom := -1
	if window.win32InputMode {
		conPtyFrom = 0
	} else if i := bytes.Index(chunk, []byte(win32InputModeEnable)); i >= 0 {
		conPtyFrom = i
	}
	if conPtyFrom >= 0 && !behindQuery {
		cursorQueries = window.conPtyCursorQueriesLocked(
			chunk,
			!s.terminalOwesRepliesLocked(windowID),
		)
		// A query before the mode was turned on is left to the terminal, and
		// so is every one after it.
		if len(cursorQueries) > 0 && cursorQueries[0][0] < conPtyFrom {
			cursorQueries = nil
		}
	} else if conPtyFrom < 0 && (heldByRedraw || paused) && !s.terminalOwesRepliesLocked(windowID) {
		cursorQueries = window.heldCursorQueriesLocked(chunk)
	}
	// Modes are observed before metadata so a `CSI ? 9001 h` arriving in the
	// same chunk as a colour query is already reflected when the query is
	// answered below (and when the answer is encoded in writeWindow).
	window.observeTerminalModesLocked(chunk)
	if window.keyboardModesUsed {
		s.keyboardModesUsed = true
	}
	queryKeys := s.observeAgentIdentityMetadataLocked(window, chunk)
	stateBeforeChunk := window.terminalOutputState
	terminalBell, completedOscs := window.observeTerminalOutputStateLocked(chunk)
	graphics := containsGraphics(stateBeforeChunk, chunk, window.terminalOutputState)
	window.programStatusStepping = false
	pushAlert := pushAlertOutputCategories(terminalBell, completedOscs)
	if len(queryKeys) > 0 && len(s.themeHint) > 0 {
		themeHint = append([]byte(nil), s.themeHint...)
		themeHintData = themeHintResponsesForKeys(themeHint, queryKeys)
	}
	window.snapshotKittyScreenLocked(chunk)
	cursorReports, answered := window.appendHistoryReportingCursorLocked(
		chunk,
		cursorQueries,
	)
	cursorQueries = cursorQueries[:answered]
	if answered > 0 && heldByRedraw {
		window.redrawForwardingAnsweredCursor = true
	}
	window.outputGeneration++
	outputGeneration = window.outputGeneration
	if window.observeKittyGraphicsLocked(chunk) {
		s.enforceGlobalKittyImageBudgetLocked()
	}
	window.releaseKittyScreenSnapshotLocked()
	if s.activeID == windowID {
		attach = s.attachConn
		shouldWrite = s.attachCountLocked() > 0
		maxAttachSequence = s.nextAttachSequence
	}
	// A chat needs bell and notice metadata even when a different client
	// can parse the active terminal's output. Visible clients still get the
	// original bytes and ignore the bar's copy for their selected window.
	if (terminalBell || len(completedOscs) > 0) && s.shouldForwardWindowAlertsLocked(window) {
		if terminalBell {
			window.alert = true
			window.bellSeq++
		}
		for _, payload := range completedOscs {
			if !isForwardableOscNotification(payload) {
				continue
			}
			window.notificationOscSeq++
			window.notificationOscs = append(
				window.notificationOscs,
				pendingWindowOscNotificationFromPayload(window.notificationOscSeq, payload),
			)
			for len(window.notificationOscs) > maxPendingWindowOscNotifications {
				window.notificationOscs = window.notificationOscs[1:]
			}
		}
	}
	forwarded = window.stripLocallyAnsweredThemeQueriesLocked(
		withoutByteRanges(chunk, cursorQueries),
		themeHint,
	)
	// When shouldWrite is true and no carry is pending, secondaryAttachOutputForLocked
	// scans forwarded with the same query detector below and reports whether a
	// query remains, avoiding a duplicate byte-by-byte pass over every chunk.
	computedLeftQuery := false
	if !shouldWrite || len(window.secondaryQueryCarry) > 0 || len(window.pendingTerminalQueryCarry) > 0 {
		// What is left after every local answer goes to the terminal.
		window.leftQueryToTerminal = outputHasTerminalQuery(forwarded, chunkUtf8Prefix)
		computedLeftQuery = true
	}
	programStatusReplies := window.takeProgramStatusRepliesLocked()
	visibilityReplies := window.takeVisibilityRepliesLocked()
	kittyClipboardReplies, clipboardDelivery :=
		s.settleKittyClipboardOutputLocked(window, now)
	if !shouldWrite {
		// No terminal is showing this window, so its capability queries will not
		// be forwarded and answered. Buffer them so they can be delivered — and
		// answered — once a terminal attaches or the window is selected.
		if len(window.secondaryQueryCarry) > 0 {
			forwarded = append(
				append([]byte(nil), window.secondaryQueryCarry...),
				forwarded...,
			)
			window.secondaryQueryCarry = nil
			window.secondaryQueryPrimary = nil
		}
		capabilityHintData = window.appendPendingTerminalQueriesLocked(
			forwarded,
			s.capabilityHintLocked(),
			s.themeHint,
		)
	} else {
		// A terminal is showing this window again, so it answers the child's
		// queries directly. Reset the synthetic-answer budget for the next time
		// the window goes back to running unwatched.
		window.capabilityAnswerBytes = 0
		if len(window.pendingTerminalQueryCarry) > 0 {
			forwarded = append(
				append([]byte(nil), window.pendingTerminalQueryCarry...),
				forwarded...,
			)
			window.pendingTerminalQueryCarry = nil
		}
	}
	after := window.broadcastIdentityLocked()
	// A native agent window's turns and requests are pushed from its bridge.
	var statusPushes []string
	var pushAt time.Time
	if !validAcpBridgeID(window.nativeAcpBridgeID) {
		statusPushes = programStatusPushKinds(
			before.programStatus,
			window.programStatusSteps,
			after.programStatus,
		)
	}
	if pushAlert != 0 || len(statusPushes) > 0 {
		// Before the lock is released and another window can be shown.
		pushAt = s.pushNotifier().now()
	}
	sinceBroadcast := now.Sub(window.lastBroadcast)
	switch {
	case before != after ||
		(terminalBell && window.alert) ||
		window.notificationOscSeq != wasNotificationOscSeq ||
		window.lastBroadcast.IsZero() ||
		sinceBroadcast >= windowActivityUpdateInterval:
		shouldBroadcastUpdate = true
		refreshOnly = before.withoutTitles() == after.withoutTitles() &&
			!(terminalBell && window.alert) &&
			window.notificationOscSeq == wasNotificationOscSeq &&
			!window.lastBroadcast.IsZero()
		window.lastBroadcast = now
	default:
		s.scheduleActivityUpdateLocked(window, windowActivityUpdateInterval-sinceBroadcast)
	}
	if shouldWrite {
		if owner != nil {
			attach = owner.conn
		}
		hadQueryCarry := len(window.secondaryQueryCarry) > 0
		var queryCarry []byte
		if hadQueryCarry {
			queryCarry = append([]byte(nil), window.secondaryQueryCarry...)
		}
		queryPrimaryMissing := false
		// A prefix observed while every parser was paused has no owner.
		// The first parser to resume needs the whole sequence, just like
		// a replacement for a disconnected primary.
		if hadQueryCarry {
			if previous := s.attachClients[window.secondaryQueryPrimary]; previous != nil && !s.hiddenClientIDs[previous.id].paused {
				attach = window.secondaryQueryPrimary
			} else {
				queryPrimaryMissing = true
			}
		}
		buildSecondary := paused || s.attachCountLocked() > 1 || window.redrawForwardingPaused || len(clipboardDelivery.packets) > 0
		var hasQuery bool
		secondaryForwarded, hasQuery = window.secondaryAttachOutputForLocked(forwarded, buildSecondary)
		if !computedLeftQuery {
			window.leftQueryToTerminal = hasQuery
		}
		if len(window.lastForwardedTerminalQueries) > 0 {
			terminalQueries = append(
				terminalQueries,
				window.lastForwardedTerminalQueries...,
			)
		}
		failoverForwarded = forwarded
		if hadQueryCarry {
			failoverForwarded = append(queryCarry, forwarded...)
		}
		if queryPrimaryMissing && !window.redrawForwardingPaused {
			forwarded = append(queryCarry, forwarded...)
		} else if queryPrimaryMissing {
			window.redrawForwardingPrimaryConn = attach
			window.redrawForwardingPrimaryNeedsFailover = true
		} else if window.redrawForwardingPaused &&
			hadQueryCarry &&
			window.redrawForwardingPrimaryConn != attach {
			window.redrawForwardingPrimaryConn = attach
		}
		if len(window.secondaryQueryCarry) > 0 {
			if !hadQueryCarry || queryPrimaryMissing {
				window.secondaryQueryPrimary = attach
			}
		} else {
			window.secondaryQueryPrimary = nil
		}
		if paused {
			// Every parser is paused. Keep the same bounded query backlog
			// used on detach until one resumes, without stopping normal output.
			s.storePendingTerminalQueriesLocked(window, terminalQueries)
			terminalQueries = nil
			forwarded, failoverForwarded = secondaryForwarded, secondaryForwarded
			window.secondaryQueryPrimary = nil
		}
		if window.redrawForwardingPaused {
			held := &window.redrawForwardingClipboard
			held.packets = append(held.packets, clipboardDelivery.packets...)
			held.tags = append(held.tags, clipboardDelivery.tags...)
			clipboardDelivery = kittyClipboardDelivery{}
		}
		if len(forwarded) > 0 && window.redrawForwardingPaused {
			window.redrawForwardingBuffer = append(
				window.redrawForwardingBuffer,
				forwarded...,
			)
			window.redrawForwardingFailoverBuffer = append(
				window.redrawForwardingFailoverBuffer,
				failoverForwarded...,
			)
			window.redrawForwardingSecondaryBuffer = append(
				window.redrawForwardingSecondaryBuffer,
				secondaryForwarded...,
			)
			if len(terminalQueries) > 0 &&
				len(window.redrawForwardingQueryBuffer)+len(terminalQueries) <= pendingTerminalQueryLimitBytes {
				window.redrawForwardingQueryBuffer = append(
					window.redrawForwardingQueryBuffer,
					terminalQueries...,
				)
			}
			window.capRedrawForwardingBuffersLocked()
			shouldWrite = false
			forwarded = nil
			secondaryForwarded = nil
			terminalQueries = nil
		}
	}
	// Queue the replies before forwarding this chunk, so they precede any
	// answer the terminal sends for a later query in it. Programs send OSC 7501
	// feature detection ahead of a device-attributes query and treat that
	// query's answer arriving first as "unsupported". The cursor reports go
	// first: they answer the chunk's leading queries.
	if len(cursorReports) > 0 {
		s.queueWindowReply(window, cursorReports)
	}
	if len(programStatusReplies) > 0 {
		s.queueWindowReply(window, programStatusReplies)
	}
	if len(visibilityReplies) > 0 {
		s.queueWindowReply(window, visibilityReplies)
	}
	if len(kittyClipboardReplies) > 0 {
		s.queueWindowReply(window, kittyClipboardReplies)
	}
	if len(themeHintData) > 0 {
		s.queueWindowReply(window, themeHintData)
	}
	// Answers to capability probes the child emitted while no terminal was
	// showing this window. Delivering them now (rather than only replaying the
	// queries on the next attach/switch) is what lets a restored agent see a
	// timely reply and keep its richer rendering mode.
	if len(capabilityHintData) > 0 {
		s.queueWindowReply(window, capabilityHintData)
	}
	if shouldWrite && len(forwarded) > 0 {
		s.notePacedOutputLocked(window, pushAlert != 0 || len(clipboardDelivery.packets) > 0 ||
			containsClipboardOsc(completedOscs) ||
			// An image changes no text, and its sender may wait for an answer.
			graphics)
	}
	s.mu.Unlock()
	if pushAlert != 0 {
		s.notePushAlert(windowID, pushAlert, pushAt)
	}
	for _, kind := range statusPushes {
		s.notePushProgramStatus(windowID, kind, pushAt)
	}

	if shouldWrite {
		s.writeAttachOutputIfActiveForWindow(
			expectedWindow,
			windowID,
			attach,
			forwarded,
			failoverForwarded,
			secondaryForwarded,
			terminalQueries,
			clipboardDelivery,
			maxAttachSequence,
			outputGeneration,
		)
	} else {
		s.settleKittyClipboardDelivery(windowID, clipboardDelivery.tags, nil)
	}
	s.mu.Lock()
	window = s.windowByIDLocked(windowID)
	if window == expectedWindow && window != nil && !window.closed {
		window.terminalOutputForwarding = false
		refreshPendingFocus =
			s.pendingFocusRefreshConn != nil &&
				s.pendingFocusRefreshConn == s.attachConn &&
				len(window.secondaryQueryCarry) == 0 &&
				window.queryUtf8Remaining == 0 &&
				window.terminalOutputIsGroundLocked() &&
				!window.redrawForwardingPaused
		refreshPendingResize =
			s.pendingResizeWidth > 0 &&
				s.pendingResizeHeight > 0 &&
				terminalViewportTransitionSafe(window)
		if shouldBroadcastUpdate && !s.closed {
			window.lastBroadcast = time.Now()
			window.activityUnsent = false
			if refreshOnly {
				s.broadcastWindowRefreshLocked(window)
			} else {
				s.broadcastLocked(s.windowUpdatedLocked(window))
			}
		}
	}
	s.mu.Unlock()

	if refreshPendingFocus || refreshPendingResize {
		s.refreshPendingClientViewport(refreshPendingFocus, refreshPendingResize)
	}
}

// wrapSynchronizedTerminalOutput builds the resume write for one attach client.
// prefix (the reattach replay, which clears the client) and the buffered
// foreground-redraw bytes are bracketed together by MonkeySSH-private DEC mode
// 9002 so the client applies the clear and the repaint as a single atomic
// paint: it never shows the cleared screen on its own while the redraw is
// still in flight over SSH, and never paints the synthetic width-1 dance frame
// captured mid-redraw. The begin and end markers are written together in this
// one buffer (never via a separate timer), so the close can never land
// mid-sequence and mode 9002 can never be left open. When there is no buffered
// redraw there is no intermediate frame to hide, so the replay is returned
// unwrapped.
func wrapSynchronizedTerminalOutput(prefix []byte, data []byte) []byte {
	if len(data) == 0 {
		if len(prefix) == 0 {
			return nil
		}
		return append([]byte(nil), prefix...)
	}
	output := make(
		[]byte,
		0,
		len(terminalSynchronizedOutputBegin)+len(prefix)+len(data)+
			len(terminalSynchronizedOutputEnd),
	)
	output = append(output, terminalSynchronizedOutputBegin...)
	output = append(output, prefix...)
	output = append(output, data...)
	output = append(output, terminalSynchronizedOutputEnd...)
	return output
}

// incompleteTrailingSequenceStart returns where the escape sequence or UTF-8
// character that data ends inside of begins, or -1 if data ends between them.
// The first startUtf8Remaining bytes may continue an earlier character.
func incompleteTrailingSequenceStart(data []byte, startUtf8Remaining int) int {
	parser := terminalOutputParserSnapshot{utf8Remaining: startUtf8Remaining}
	start := 0
	for i := 0; i < len(data); i++ {
		if parser.utf8Remaining == 0 {
			switch parser.state {
			case terminalOutputParserGround, terminalOutputParserString:
				// Text and image data can be megabytes long, and printable
				// ASCII never changes these states.
				for i < len(data) && data[i] >= 0x20 && data[i] <= 0x7e {
					i++
				}
				if i == len(data) {
					continue
				}
				if data[i] == '\a' && parser.state == terminalOutputParserString {
					introducer := data[start]
					if introducer == '\x1b' {
						introducer = data[start+1]
					}
					switch introducer {
					case 'X', '^', 0x98, 0x9e:
						// SOS and PM go on through a bell.
					default:
						// A bell ends a DCS or APC in the app's terminal.
						parser.reset()
						continue
					}
				}
			case terminalOutputParserOscEscape, terminalOutputParserStringEscape:
				// The app's terminal ends a string at any ESC, and starts a
				// new sequence there unless the ESC begins its terminator.
				if data[i] != '\\' {
					parser.reset()
					parser.state = terminalOutputParserEscape
					start = i - 1
				}
			}
		}
		if parser.isGround() {
			start = i
		}
		parser.observe(data[i : i+1])
		// ESC can abort an unfinished CSI or restart an escape. Track the
		// new introducer so a bell inside PM or SOS stays part of the string.
		if data[i] == '\x1b' && parser.state == terminalOutputParserEscape {
			start = i
		}
	}
	if parser.isGround() {
		return -1
	}
	return start
}

// wrapSynchronizedTerminalOutputBeforeIncompleteSequence wraps prefix and the
// complete head of data in a synchronized transaction. An escape sequence or
// UTF-8 character that data ends inside of follows ESC[?9002l, which would
// otherwise cut it in two and show the rest of it as text.
func wrapSynchronizedTerminalOutputBeforeIncompleteSequence(
	prefix []byte,
	data []byte,
	startUtf8Remaining int,
) []byte {
	splitAt := incompleteTrailingSequenceStart(data, startUtf8Remaining)
	if splitAt < 0 {
		return wrapSynchronizedTerminalOutput(prefix, data)
	}
	return append(wrapSynchronizedTerminalOutput(prefix, data[:splitAt]), data[splitAt:]...)
}

func (s *muxServer) retireWindowLocked(window *muxWindow) {
	window.closed = true
	window.replies.take()
	window.injectInput.close(fmt.Errorf("window %q not found", window.id))
	window.wheelGovernor.reset(nil)
	window.alert = false
	window.releaseRedrawForwardingStateLocked()
	window.clearKittyGraphicsPendingLocked()
	window.clearKittyImagesLocked()
	window.forgetKittyClipboardRequestsLocked()
	window.history = nil
	window.screen = nil
	window.oscBuffer = nil
	window.attachOscBuffer = nil
	window.attachUtf8Remaining = 0
	window.csiBuffer = nil
	window.pendingTerminalQueries = nil
	window.pendingTerminalQueriesInFlight = nil
	window.pendingTerminalQueryCarry = nil
	window.secondaryQueryCarry = nil
	window.secondaryQueryPrimary = nil
	window.lastForwardedTerminalQueries = nil
	for _, client := range s.attachClients {
		if client != nil {
			client.clearOutputReplayForWindow(window.id)
		}
	}
	for i, candidate := range s.windows {
		if candidate == window {
			copy(s.windows[i:], s.windows[i+1:])
			s.windows[len(s.windows)-1] = nil
			s.windows = s.windows[:len(s.windows)-1]
			break
		}
	}
}

func (s *muxServer) markWindowClosed(windowID string) {
	s.markWindowClosedForWindow(nil, windowID)
}

func (s *muxServer) markWindowClosedForWindow(target *muxWindow, windowID string) {
	var replay []byte
	var imageFollowUp []byte
	var activeChanged bool
	var foregroundProcessGroup int
	var redrawWindow *muxWindow
	var redrew bool
	var windowPty muxPty
	var nativeAcpBridgeID string
	var inProcessBridgeDone <-chan struct{}
	var trackClosingBridge bool
	var resetViewportParser bool

	s.attachMu.Lock()
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || (target != nil && window != target) || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return
	}
	if window.restarting {
		window.exitedDuringRestart = true
		windowPty = window.pty
		s.mu.Unlock()
		s.attachMu.Unlock()
		if windowPty != nil {
			_ = window.closePty(windowPty)
		}
		return
	}
	s.retireWindowLocked(window)
	if s.recovery != nil && len(s.windows) == 0 {
		// A native bridge watcher can finish the last close before the
		// control handler. An interrupted exit still has beforeInterrupt.
		s.recovery.handoff = nil
	}
	if s.lastActiveID == windowID {
		s.lastActiveID = ""
	}
	// Capture the pty and close it after releasing s.mu (see below): on Windows
	// muxPty.Close() calls ClosePseudoConsole, which blocks until the output
	// pipe is drained by readWindow -> handleWindowOutput, and that reader needs
	// s.mu. Closing under the lock would deadlock the whole server.
	windowPty = window.pty
	nativeAcpBridgeID = window.nativeAcpBridgeID
	if nativeAcpBridgeID != "" && !s.closed {
		inProcessBridgeDone = s.inProcessBridges[nativeAcpBridgeID]
		s.closingBridges.Add(1)
		trackClosingBridge = true
	}
	s.reindexWindowsLocked()
	if s.activeID == windowID {
		resetViewportParser =
			s.pendingFocusRefreshConn != nil ||
				(s.pendingResizeWidth > 0 && s.pendingResizeHeight > 0)
		s.activeID = ""
		s.pendingFocusRefreshConn = nil
		if candidate := s.replacementWindowForClosedLocked(nil); candidate != nil {
			s.activeID = candidate.id
			if window.selectReplacementOnClose {
				candidate.pushVisit.selected = s.pushNotifier().now()
			}
			s.clearVisibleTerminalAlertsLocked(candidate)
			s.pendingResizeWidth = 0
			s.pendingResizeHeight = 0
			s.pendingResizeRedraw = false
			s.pendingResizeSyntheticRedraw = false
			s.pendingResizeThemeWindowID = ""
			if resetViewportParser {
				s.enqueueAttachViewportResizeAfterResetLocked(
					s.width,
					s.height,
				)
			} else {
				s.enqueueAttachViewportResizeLocked(s.width, s.height)
			}
			s.publishedWidth = s.width
			s.publishedHeight = s.height
			s.resizeActiveLocked(s.width, s.height)
			replay, imageFollowUp =
				s.replayBytesWithImageFollowUpLocked(candidate, nil)
			foregroundProcessGroup = candidate.foregroundProcessGroupLocked()
			redrawWindow = candidate
			activeChanged = true
		}
	}
	s.refreshWindowVisibilityLocked()
	serverID := s.serverIDLocked()
	orderRevision := s.bumpOrderRevisionLocked()
	stateRevision := s.stateRevisionLocked()
	snapshots := s.snapshotsLocked()
	s.notePushWindowClosed(windowID, nativeAcpBridgeID)
	// Commit an idle shutdown under the same lock that retired the last
	// window, so a start admitted before this point keeps the server and one
	// admitted after it is rejected.
	teardown := s.beginIdleShutdownLocked()
	s.mu.Unlock()
	if activeChanged {
		redrew = s.broadcastAttachReplayAndResizeLocked(
			replay,
			imageFollowUp,
			redrawWindow,
		)
	}
	s.attachMu.Unlock()
	if trackClosingBridge {
		defer s.closingBridges.Done()
	}

	// Now that s.mu/s.attachMu are released, tear down the pty. On Windows this
	// blocks until readWindow drains the final ConPTY output (which needs s.mu),
	// so it must happen after unlocking.
	if windowPty != nil {
		_ = window.closePty(windowPty)
	}
	if nativeAcpBridgeID != "" {
		// Mark the bridge stopped before broadcasting window_removed so a
		// client that reopens the session on that event cannot be handed this
		// retiring bridge while its provider is still running.
		_, _, _ = beginStopNativeAcpBridgeForWindow(nativeAcpBridgeID)
	}

	s.broadcast(controlResponse{
		Type:          "window_removed",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        &windowSnapshot{ID: windowID},
	})
	s.broadcast(controlResponse{
		Type:          "window_list",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snapshots,
	})
	if activeChanged {
		s.broadcast(controlResponse{
			Type:          "active_window_changed",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Windows:       snapshots,
		})
		if redrew {
			signalForegroundResize(foregroundProcessGroup)
		}
	}
	if nativeAcpBridgeID != "" {
		_ = stopNativeAcpBridgeForWindow(nativeAcpBridgeID)
		if inProcessBridgeDone != nil {
			<-inProcessBridgeDone
		}
	}
	if teardown != nil {
		go teardown()
	}
}

func (s *muxServer) handleConnection(conn net.Conn) {
	_ = conn.SetReadDeadline(time.Now().Add(socketTimeout))
	reader := bufio.NewReader(conn)
	line, err := readBoundedProtocolLine(reader, controlMaxFrameBytes)
	if err != nil {
		_ = conn.Close()
		return
	}
	_ = conn.SetReadDeadline(time.Time{})
	var hello controlMessage
	if err := json.Unmarshal(line, &hello); err != nil {
		_ = conn.Close()
		return
	}
	switch hello.Role {
	case "attach":
		s.handleAttach(conn, reader, hello)
	case "control":
		s.handleControl(conn, reader)
	default:
		_ = conn.Close()
	}
}

func newAttachClient(conn net.Conn, hello controlMessage) *attachClient {
	clientID := strings.TrimSpace(hello.ClientID)
	if clientID == "" {
		clientID = fmt.Sprintf("client-%d-%d", os.Getpid(), time.Now().UnixNano())
	}
	client := &attachClient{
		conn:            conn,
		id:              clientID,
		width:           hello.Width,
		height:          hello.Height,
		clipViewport:    hello.ClipViewport,
		prefixEnabled:   !hello.NoPrefix,
		capabilityHint:  hintDataFromString(hello.CapabilityHint, capabilityHintLimitBytes),
		deliveryToken:   strings.TrimSpace(hello.AttachToken),
		queueReady:      make(chan struct{}, 1),
		pace:            attachPace{wake: make(chan struct{}, 1)},
		inputQueueReady: make(chan struct{}, 1),
		done:            make(chan struct{}),
	}
	if validCellPixelSize(hello.CellWidth, hello.CellHeight) {
		client.cellWidth, client.cellHeight = hello.CellWidth, hello.CellHeight
	}
	client.cellToken = strings.TrimSpace(hello.CellToken)
	go client.writeLoop()
	return client
}

func (c *attachClient) writeLoop() {
	defer c.failQueuedWrites(io.ErrClosedPipe)
	for {
		write, ok := c.nextQueuedWrite()
		if !ok {
			return
		}
		if write.gate != nil {
			select {
			case <-write.gate.done:
				if !write.gate.deliver.Load() {
					c.finishQueuedWrite(write, nil)
					continue
				}
			case <-c.done:
				c.finishQueuedWrite(write, io.ErrClosedPipe)
				return
			}
		}
		if write.responseWindowID != "" && write.responseCount > 0 {
			c.expectTerminalResponsesUntilDelivered(
				write.responseWindowID,
				write.responseCount,
				c.outputOffset+uint64(len(write.data)),
			)
			select {
			case <-c.done:
				c.finishQueuedWrite(write, io.ErrClosedPipe)
				return
			default:
			}
		}
		err := writeAttachConnection(c.conn, write.data)
		_ = c.conn.SetWriteDeadline(time.Time{})
		c.noteWritten(time.Now())
		c.finishQueuedWrite(write, err)
		if err != nil {
			c.close()
			return
		}
		c.outputOffset += uint64(len(write.data))
	}
}

func (c *attachClient) nextQueuedWrite() (attachWrite, bool) {
	for {
		c.queueMu.Lock()
		if len(c.queue) > 0 {
			if wait := c.pace.waitLocked(c.queuedBytes, time.Now()); wait > 0 && !c.queueClosed {
				c.queueMu.Unlock()
				if !c.waitForPacedOutput(wait) {
					return attachWrite{}, false
				}
				continue
			}
			write := c.queue[0]
			c.pace.noteDequeuedLocked(write, len(c.queue))
			if len(c.queue) == 1 {
				c.queue = nil
			} else {
				c.queue[0] = attachWrite{}
				c.queue = c.queue[1:]
			}
			c.queueMu.Unlock()
			return write, true
		}
		if c.queueClosed {
			c.queueMu.Unlock()
			return attachWrite{}, false
		}
		c.queueMu.Unlock()
		select {
		case <-c.queueReady:
		case <-c.done:
			return attachWrite{}, false
		}
	}
}

func (c *attachClient) finishQueuedWrite(write attachWrite, err error) {
	c.queueMu.Lock()
	c.queuedBytes -= write.reservedBytes
	c.queueMu.Unlock()
	// writeLoop registered a sent write's replies as awaited before sending
	// it, so they stay counted.
	c.trackQueryWrite(write, -1)
	if write.complete != nil {
		write.complete <- err
		close(write.complete)
	}
}

func (c *attachClient) failQueuedWrites(err error) {
	for {
		c.queueMu.Lock()
		if len(c.queue) == 0 {
			c.queue = nil
			c.queueMu.Unlock()
			return
		}

		write := c.queue[0]
		c.queue[0] = attachWrite{}
		c.queue = c.queue[1:]
		c.queuedBytes -= write.reservedBytes
		c.queueMu.Unlock()
		c.trackQueryWrite(write, -1)
		if write.complete != nil {
			write.complete <- err
			close(write.complete)
		}
	}
}

func (c *attachClient) enqueueInputActions(actions []attachInputAction) bool {
	if len(actions) == 0 {
		return true
	}
	addedBytes := 0
	userInput := false
	for _, action := range actions {
		addedBytes += len(action.data)
		userInput = userInput || action.userInput
	}
	if userInput {
		c.noteUserInput()
	}
	c.inputQueueMu.Lock()
	if c.inputQueueClosed ||
		c.inputQueuedBytes+addedBytes > attachWriteQueueLimitBytes {
		c.inputQueueMu.Unlock()
		c.releaseReplies(actions)
		c.close()
		return false
	}
	queueWasEmpty := len(c.inputQueue) == 0
	c.inputQueuedBytes += addedBytes
	c.inputQueue = append(c.inputQueue, actions...)
	c.inputQueueMu.Unlock()
	if queueWasEmpty {
		select {
		case c.inputQueueReady <- struct{}{}:
		default:
		}
	}
	return true
}

func (c *attachClient) nextInputAction() (attachInputAction, bool) {
	for {
		c.inputQueueMu.Lock()
		if len(c.inputQueue) > 0 {
			action := c.inputQueue[0]
			c.inputQueue[0] = attachInputAction{}
			c.inputQueue = c.inputQueue[1:]
			c.inputQueuedBytes -= len(action.data)
			c.inputQueueMu.Unlock()
			return action, true
		}
		if c.inputQueueClosed {
			c.inputQueueMu.Unlock()
			return attachInputAction{}, false
		}
		c.inputQueueMu.Unlock()
		select {
		case <-c.inputQueueReady:
		case <-c.done:
			return attachInputAction{}, false
		}
	}
}

// discardInputActions drops the actions left when the input worker stops, so
// replies it will never write stop counting as owed.
func (c *attachClient) discardInputActions() {
	c.inputQueueMu.Lock()
	left := c.inputQueue
	c.inputQueue = nil
	c.inputQueuedBytes = 0
	c.inputQueueMu.Unlock()
	c.releaseReplies(left)
}

func writeConnection(conn net.Conn, data []byte) error {
	for len(data) > 0 {
		written, err := conn.Write(data)
		if err != nil {
			return err
		}
		if written <= 0 {
			return io.ErrUnexpectedEOF
		}
		data = data[written:]
	}
	return nil
}

// clientStallTimeout is how long the app may need for the next 32 KB from a chat
// or from the control connection before it is disconnected.
//
// Both end in a pipe to sshd, so what blocks a write is the phone's link, and
// the writer sees little of its progress: on Linux a blocked unix socket is
// writable again only once three quarters of its buffer, about 160 KB, have
// drained. That takes 10 seconds at 128 kbit/s, and a phone that changes
// networks pauses for seconds more. A chat that is cut off while it opens
// starts over from nothing.
const clientStallTimeout = 30 * time.Second

// writeWhileTaken writes data in pieces and gives up once the peer needs longer
// than stall for one of them. A peer that is only slow is not cut off: every
// piece starts the time again, and one in 30 seconds is less than 9 kbit/s.
//
// A write that ran into its deadline is never continued. It does not say when
// its last part got through, so the peer may have stopped long ago. On Windows
// it reports that nothing was sent although the peer still gets all of it.
func writeWhileTaken(conn net.Conn, data []byte, stall time.Duration) (int, error) {
	total := 0
	for total < len(data) {
		if err := conn.SetWriteDeadline(time.Now().Add(stall)); err != nil {
			return total, err
		}
		end := min(total+attachWriteChunkBytes, len(data))
		written, err := conn.Write(data[total:end])
		total += written
		if err != nil {
			return total, err
		}
		if written <= 0 {
			return total, io.ErrUnexpectedEOF
		}
	}
	return total, nil
}

func writeAttachConnection(conn net.Conn, data []byte) error {
	return writeAttachConnectionWithTimeout(conn, data, attachWriteTimeout)
}

func writeAttachConnectionWithTimeout(conn net.Conn, data []byte, timeout time.Duration) error {
	for len(data) > 0 {
		chunkSize := min(len(data), attachWriteChunkBytes)
		_ = conn.SetWriteDeadline(time.Now().Add(timeout))
		if err := writeConnection(conn, data[:chunkSize]); err != nil {
			return err
		}
		data = data[chunkSize:]
	}
	return nil
}

func (c *attachClient) enqueue(data []byte, wait bool) (<-chan error, bool) {
	return c.enqueueWrite(data, wait, "", 0, nil)
}

// enqueueOptional queues data the client can live without, such as the image
// follow-up behind a replay: it is skipped unless the write queue still keeps
// half its limit free afterwards, and it never closes the client. Live output
// must keep that headroom, and a skipped follow-up is recovered by the
// client's placeholder-driven image request.
func (c *attachClient) enqueueOptional(data []byte) bool {
	if c == nil || len(data) == 0 {
		return false
	}
	c.queueMu.Lock()
	fits := !c.queueClosed &&
		c.queuedBytes+len(data) <= attachWriteQueueLimitBytes/2
	c.queueMu.Unlock()
	if !fits {
		return false
	}
	_, queued := c.enqueue(data, false)
	return queued
}

func (c *attachClient) enqueueWrite(
	data []byte,
	wait bool,
	responseWindowID string,
	responseCount int,
	gate *attachWriteGate,
) (<-chan error, bool) {
	if len(data) == 0 {
		return nil, true
	}
	if len(data) > attachWriteQueueLimitBytes {
		c.close()
		return nil, false
	}
	write := attachWrite{
		data:             append([]byte(nil), data...),
		reservedBytes:    len(data),
		responseWindowID: responseWindowID,
		responseCount:    responseCount,
		gate:             gate,
	}
	if wait {
		write.complete = make(chan error, 1)
	}
	c.queueMu.Lock()
	queueClosed := c.queueClosed
	if queueClosed ||
		c.queuedBytes+write.reservedBytes > attachWriteQueueLimitBytes {
		c.queueMu.Unlock()
		if !queueClosed {
			c.close()
		}
		return nil, false
	}
	c.queuedBytes += write.reservedBytes
	queueWasEmpty := len(c.queue) == 0
	if attachWritesCanCoalesce(write) && len(c.queue) > 0 {
		last := &c.queue[len(c.queue)-1]
		if attachWritesCanCoalesce(*last) &&
			len(last.data)+len(write.data) <= attachWriteChunkBytes {
			last.data = append(last.data, write.data...)
			last.reservedBytes += write.reservedBytes
			wake := c.pace.noteQueuedLocked(write, c.queuedBytes, time.Now())
			c.queueMu.Unlock()
			if wake {
				c.wakePacedWriter()
			}
			return nil, true
		}
	}
	// Counted before the writer can take it, so its release cannot come first.
	c.trackQueryWrite(write, 1)
	c.queue = append(c.queue, write)
	wake := c.pace.noteQueuedLocked(write, c.queuedBytes, time.Now())
	c.queueMu.Unlock()
	if wake {
		c.wakePacedWriter()
	}
	if queueWasEmpty {
		select {
		case c.queueReady <- struct{}{}:
		default:
		}
	}
	return write.complete, true
}

// enqueueMutuallyExclusiveWrites atomically queues a gated failover write and
// its mutually exclusive gated secondary write while reserving only
// max(len(failover), len(secondary)) bytes in c.queuedBytes, because at most
// one of the two gates will ever deliver its payload.
func (c *attachClient) enqueueMutuallyExclusiveWrites(
	failover []byte,
	responseWindowID string,
	responseCount int,
	failoverGate *attachWriteGate,
	secondary []byte,
	secondaryGate *attachWriteGate,
) (<-chan error, bool, bool) {
	if len(secondary) == 0 {
		completion, queued := c.enqueueWrite(
			failover,
			true,
			responseWindowID,
			responseCount,
			failoverGate,
		)
		return completion, queued, false
	}
	if len(failover) == 0 {
		_, queued := c.enqueueWrite(secondary, false, "", 0, secondaryGate)
		return nil, true, queued
	}
	reservedTotal := max(len(failover), len(secondary))
	if reservedTotal > attachWriteQueueLimitBytes {
		c.close()
		return nil, false, false
	}
	// Callers (deliverWithQueryFallback) pass immutable slices that are never
	// mutated afterwards, and gated writes never coalesce, so share the slice
	// headers across viewers rather than duplicating multi-MiB payloads per
	// secondary connection.
	failoverWrite := attachWrite{
		data:             failover,
		reservedBytes:    reservedTotal - len(secondary),
		complete:         make(chan error, 1),
		responseWindowID: responseWindowID,
		responseCount:    responseCount,
		gate:             failoverGate,
	}
	secondaryWrite := attachWrite{
		data:          secondary,
		reservedBytes: len(secondary),
		gate:          secondaryGate,
	}
	c.queueMu.Lock()
	queueClosed := c.queueClosed
	if queueClosed ||
		c.queuedBytes+reservedTotal > attachWriteQueueLimitBytes {
		c.queueMu.Unlock()
		if !queueClosed {
			c.close()
		}
		return nil, false, false
	}
	c.queuedBytes += reservedTotal
	queueWasEmpty := len(c.queue) == 0
	c.trackQueryWrite(failoverWrite, 1)
	c.queue = append(c.queue, failoverWrite, secondaryWrite)
	now := time.Now()
	c.pace.noteQueuedLocked(failoverWrite, c.queuedBytes, now)
	c.pace.noteQueuedLocked(secondaryWrite, c.queuedBytes, now)
	c.queueMu.Unlock()
	c.wakePacedWriter()
	if queueWasEmpty {
		select {
		case c.queueReady <- struct{}{}:
		default:
		}
	}
	return failoverWrite.complete, true, true
}

func attachWritesCanCoalesce(write attachWrite) bool {
	return write.complete == nil &&
		write.responseWindowID == "" &&
		write.responseCount == 0 &&
		write.gate == nil
}

func (c *attachClient) waitForWrite(completion <-chan error) bool {
	if completion == nil {
		return true
	}
	err, ok := <-completion
	return ok && err == nil
}

// closeAfterQueuedWrites lets output already queued reach the terminal before
// closing, waiting no later than deadline.
func (c *attachClient) closeAfterQueuedWrites(deadline time.Time) {
	flushed := make(chan error, 1)
	c.queueMu.Lock()
	queued := !c.queueClosed
	if queued {
		last := attachWrite{complete: flushed}
		c.queue = append(c.queue, last)
		c.pace.noteQueuedLocked(last, c.queuedBytes, time.Now())
	}
	c.queueMu.Unlock()
	if queued {
		c.wakePacedWriter()
		select {
		case c.queueReady <- struct{}{}:
		default:
		}
		timer := time.NewTimer(time.Until(deadline))
		select {
		case <-flushed:
		case <-c.done:
		case <-timer.C:
		}
		timer.Stop()
	}
	c.close()
}

func (c *attachClient) close() {
	c.closeOnce.Do(func() {
		c.queueMu.Lock()
		c.queueClosed = true
		c.queueMu.Unlock()
		c.inputQueueMu.Lock()
		c.inputQueueClosed = true
		c.inputQueueMu.Unlock()
		close(c.done)
		_ = c.conn.Close()
	})
}

func (c *attachClient) markOutputReplay(windowID string, generation uint64) {
	c.replayMu.Lock()
	c.replayedWindowID = windowID
	c.replayedOutputGeneration = generation
	c.replayMu.Unlock()
}

func (c *attachClient) clearOutputReplay() {
	c.replayMu.Lock()
	c.replayedWindowID = ""
	c.replayedOutputGeneration = 0
	c.replayMu.Unlock()
}

func (c *attachClient) clearOutputReplayForWindow(windowID string) {
	if windowID == "" {
		return
	}
	c.replayMu.Lock()
	if c.replayedWindowID == windowID {
		c.replayedWindowID = ""
		c.replayedOutputGeneration = 0
	}
	c.replayMu.Unlock()
}

func (c *attachClient) suppressesReplayedOutput(
	windowID string,
	generation uint64,
) bool {
	if generation == 0 {
		return false
	}
	c.replayMu.Lock()
	defer c.replayMu.Unlock()
	if c.replayedWindowID != windowID {
		return false
	}
	if generation <= c.replayedOutputGeneration {
		return true
	}
	c.replayedWindowID = ""
	c.replayedOutputGeneration = 0
	return false
}

// owesTerminalReplies reports whether this client still owes windowID a reply
// to a query; see replyTrackMu.
func (c *attachClient) owesTerminalReplies(windowID string, now time.Time) bool {
	c.replyTrackMu.Lock()
	defer c.replyTrackMu.Unlock()
	if c.routedReplies[windowID] > 0 {
		return true
	}
	if c.isClosed() {
		// Nothing more can reach it, so only received replies are still owed.
		return false
	}
	return c.queuedQueryWrites[windowID] > 0 ||
		(c.awaitedReplies[windowID] > 0 &&
			(c.awaitedRepliesHeld || now.Before(c.awaitedRepliesUntil)))
}

// holdsReceivedReplies reports whether the client's input worker still has
// received replies to write.
func (c *attachClient) holdsReceivedReplies() bool {
	c.replyTrackMu.Lock()
	defer c.replyTrackMu.Unlock()
	return len(c.routedReplies) > 0
}

// deliversReplies reports whether the client can still write a reply to a
// window: it is open, or its input worker holds received replies.
func (c *attachClient) deliversReplies() bool {
	c.replyTrackMu.Lock()
	defer c.replyTrackMu.Unlock()
	return !c.isClosed() || len(c.routedReplies) > 0
}

// undeliveredQuery is a query a reporting client has read but not yet
// written to its terminal: where it ends in the output, and how many replies
// it is owed.
type undeliveredQuery struct {
	end       uint64
	responses int
}

func (c *attachClient) isClosed() bool {
	select {
	case <-c.done:
		return true
	default:
		return false
	}
}

// trackRepliesLocked copies the awaited replies into the reply track and
// counts routed, the replies just received, until they reach their window. It
// ends every activityMu section that changes the awaited replies, so a reply
// moves from awaited to received in one step. Requires activityMu.
func (c *attachClient) trackRepliesLocked(routed []attachInputAction) {
	c.replyTrackMu.Lock()
	defer c.replyTrackMu.Unlock()
	clear(c.awaitedReplies)
	if c.terminalResponseActiveWindow != "" {
		c.awaitedReplies = addReplyCount(
			c.awaitedReplies,
			c.terminalResponseActiveWindow,
			1,
		)
	}
	for _, windowID := range c.terminalResponseWindows {
		c.awaitedReplies = addReplyCount(c.awaitedReplies, windowID, 1)
	}
	c.awaitedRepliesUntil = c.terminalResponseUntil
	// Bracketed paste input renews the client's wait before it checks the
	// deadline, so a paste in progress keeps the replies owed, as does a query
	// the client's terminal has not been written yet.
	c.awaitedRepliesHeld = c.inputBracketedPasteActive ||
		len(c.undeliveredQueries) > 0
	for _, action := range routed {
		if !action.userInput && action.windowID != "" {
			c.routedReplies = addReplyCount(c.routedReplies, action.windowID, 1)
		}
	}
}

// trackQueryWrite counts a queued write that carries queries, from the moment
// it is queued until the writer has sent or dropped it.
func (c *attachClient) trackQueryWrite(write attachWrite, delta int) {
	if write.responseWindowID == "" || write.responseCount <= 0 {
		return
	}
	c.replyTrackMu.Lock()
	c.queuedQueryWrites = addReplyCount(
		c.queuedQueryWrites,
		write.responseWindowID,
		delta,
	)
	c.replyTrackMu.Unlock()
}

// releaseReplies records that the replies among actions were written to their
// windows, or will never be.
func (c *attachClient) releaseReplies(actions []attachInputAction) {
	c.replyTrackMu.Lock()
	defer c.replyTrackMu.Unlock()
	for _, action := range actions {
		if !action.userInput && action.windowID != "" {
			c.routedReplies = addReplyCount(c.routedReplies, action.windowID, -1)
		}
	}
}

func addReplyCount(counts map[string]int, windowID string, delta int) map[string]int {
	if counts == nil {
		counts = map[string]int{}
	}
	if counts[windowID]+delta <= 0 {
		delete(counts, windowID)
	} else {
		counts[windowID] += delta
	}
	return counts
}

// expectTerminalResponsesUntilDelivered expects count replies for windowID to
// a query that ends at output offset deliveredAt. For a client that reports
// delivery, the replies stay expected past the usual grace until a report
// covers that offset; zero, or a client that does not report, starts the
// grace now.
func (c *attachClient) expectTerminalResponsesUntilDelivered(
	windowID string,
	count int,
	deliveredAt uint64,
) {
	if c == nil || windowID == "" {
		return
	}
	c.inputDispatchMu.Lock()
	defer c.inputDispatchMu.Unlock()
	if count < 1 {
		count = 1
	}
	now := time.Now()
	var expiredInput []byte
	var expiredFocusSequence uint64
	var claim func(uint64)
	var passthrough func([]byte)
	inputLocked := false
	c.activityMu.Lock()
	if c.terminalResponsesExpiredLocked(now) {
		if len(c.terminalResponseCarry) > 0 ||
			len(c.terminalResponsePasteStartCarry) > 0 {
			c.inputMu.Lock()
			inputLocked = true
			expiredInput = append(
				expiredInput,
				c.terminalResponseCarry...,
			)
			expiredInput = append(
				expiredInput,
				c.terminalResponsePasteStartCarry...,
			)
			if c.focusSequenceSnapshot != nil {
				expiredFocusSequence = c.focusSequenceSnapshot()
			}
			claim = c.focusClaim
			passthrough = c.inputPassthrough
		}
		c.resetTerminalResponseStateLocked()
	}
	deferred := c.deliveryToken != "" && deliveredAt > 0
	tooMany := count > terminalResponseMaxOutstanding-c.deliveredResponsesLocked()
	if deferred {
		// Replies to a query the terminal does not have yet cannot be missing;
		// they are checked against the outstanding limit once it is delivered.
		tooMany = count > terminalResponseMaxUndelivered-c.undeliveredResponses
	}
	if tooMany {
		c.activityMu.Unlock()
		if inputLocked {
			c.inputMu.Unlock()
		}
		c.close()
		return
	}
	c.terminalResponseUntil = now.Add(terminalResponseFocusGrace)
	for range count {
		c.terminalResponseWindows = append(
			c.terminalResponseWindows,
			windowID,
		)
	}
	if deferred {
		c.undeliveredQueries = append(
			c.undeliveredQueries,
			undeliveredQuery{end: deliveredAt, responses: count},
		)
		c.undeliveredResponses += count
	}
	if len(c.terminalResponseCarry) > 0 ||
		len(c.terminalResponsePasteStartCarry) > 0 {
		c.scheduleTerminalResponseCarryLocked()
	}
	c.trackRepliesLocked(nil)
	c.activityMu.Unlock()
	if !inputLocked {
		return
	}
	defer c.inputMu.Unlock()
	select {
	case <-c.done:
		return
	default:
	}
	if claim != nil {
		claim(expiredFocusSequence)
	}
	if passthrough != nil {
		passthrough(expiredInput)
	}
}

func (c *attachClient) routeInput(data []byte) attachInputRouting {
	result := attachInputRouting{}
	if len(data) == 0 {
		return result
	}
	if c == nil {
		result.addUserInput(data, false)
		result.claimsFocus = true
		return result
	}
	c.activityMu.Lock()
	defer c.activityMu.Unlock()
	previousInputUtf8Remaining := c.inputUtf8Remaining
	leadingInputUtf8Prefix := leadingUtf8ContinuationPrefix(
		data,
		previousInputUtf8Remaining,
	)
	c.inputUtf8Remaining = nextQueryUtf8Remaining(
		data,
		previousInputUtf8Remaining,
		leadingInputUtf8Prefix,
	)
	c.routeInputLocked(data, leadingInputUtf8Prefix, &result)
	c.trackRepliesLocked(result.actions)
	return result
}

func (c *attachClient) routeInputLocked(
	data []byte,
	leadingInputUtf8Prefix int,
	result *attachInputRouting,
) {
	if len(data) == 0 {
		return
	}
	if len(c.inputBracketedPasteStartCarry) > 0 {
		combined := make(
			[]byte,
			0,
			len(c.inputBracketedPasteStartCarry)+len(data),
		)
		combined = append(combined, c.inputBracketedPasteStartCarry...)
		combined = append(combined, data...)
		c.inputBracketedPasteCarryGeneration++
		c.inputBracketedPasteCarryFocusSequence = 0
		paste := bracketedPasteStart(combined, 0)
		if paste.index == 0 {
			c.inputBracketedPasteStartCarry = nil
			pastePayloadLength := c.beginBracketedPasteLocked(
				combined[paste.length:],
			)
			pasteEnd := paste.length + pastePayloadLength
			if c.hasExpectedTerminalResponseLocked() {
				c.renewTerminalResponseDeadlineLocked()
			}
			c.routeBracketedPasteInputLocked(combined[:pasteEnd], result)
			c.routePostPasteInputLocked(combined[pasteEnd:], result)
			return
		}
		if suffixLength := bracketedPasteStartSuffixLength(
			combined,
			0,
		); suffixLength == len(combined) {
			c.storeBracketedPasteStartCarryLocked(combined)
			return
		}
		c.inputBracketedPasteStartCarry = nil
		c.routeInputLocked(combined, 0, result)
		return
	}
	if c.inputBracketedPasteActive {
		pasteLength := c.continueBracketedPasteLocked(
			data,
			leadingInputUtf8Prefix,
		)
		if c.hasExpectedTerminalResponseLocked() ||
			len(c.terminalResponseCarry) > 0 ||
			c.terminalResponseContinuation != 0 {
			c.renewTerminalResponseDeadlineLocked()
		}
		c.routeBracketedPasteInputLocked(data[:pasteLength], result)
		result.actions[len(result.actions)-1].pasteContinuation = true
		c.routePostPasteInputLocked(data[pasteLength:], result)
		return
	}
	now := time.Now()
	if c.terminalResponsesExpiredLocked(now) {
		combined := make(
			[]byte,
			0,
			len(c.terminalResponseCarry)+
				len(c.terminalResponsePasteStartCarry)+
				len(data),
		)
		combined = append(combined, c.terminalResponseCarry...)
		freshStart := len(combined)
		combined = append(combined, c.terminalResponsePasteStartCarry...)
		combined = append(combined, data...)
		userStart := 0
		paste := bracketedPasteStart(combined, 0)
		if paste.index >= 0 {
			userStart = min(paste.index, freshStart)
		} else if suffixLength := bracketedPasteStartSuffixLength(
			combined,
			0,
		); suffixLength > 0 {
			userStart = min(len(combined)-suffixLength, freshStart)
		}
		windowID := c.currentTerminalResponseWindowLocked()
		if userStart > 0 && windowID != "" {
			result.addResponse(windowID, combined[:userStart])
		}
		c.resetTerminalResponseStateLocked()
		userInput := combined[userStart:]
		if paste = bracketedPasteStart(userInput, 0); paste.index >= 0 {
			c.routeUserInputWithPasteLocked(
				userInput,
				paste.index,
				paste.length,
				result,
			)
			return
		}
		c.routeUserInputLocked(userInput, result)
		return
	}
	if !c.hasExpectedTerminalResponseLocked() &&
		len(c.terminalResponseCarry) == 0 &&
		c.terminalResponseContinuation == 0 &&
		len(c.terminalResponsePasteStartCarry) == 0 {
		if paste := bracketedPasteStart(
			data,
			leadingInputUtf8Prefix,
		); paste.index >= 0 {
			c.routeUserInputWithPasteLocked(
				data,
				paste.index,
				paste.length,
				result,
			)
			return
		}
		c.routeUserInputLockedWithUtf8Prefix(
			data,
			leadingInputUtf8Prefix,
			false,
			true,
			result,
		)
		return
	}

	responseInput := data
	combined := responseInput
	responseLeadingUtf8Prefix := leadingInputUtf8Prefix
	if c.terminalResponseContinuation != 0 {
		if len(c.terminalResponsePasteStartCarry) > 0 {
			responseInput = make(
				[]byte,
				0,
				len(c.terminalResponsePasteStartCarry)+len(data),
			)
			responseInput = append(
				responseInput,
				c.terminalResponsePasteStartCarry...,
			)
			responseInput = append(responseInput, data...)
			c.terminalResponsePasteStartCarry = nil
			responseLeadingUtf8Prefix = 0
		}
		paste := bracketedPasteStart(
			responseInput,
			responseLeadingUtf8Prefix,
		)
		if paste.index >= 0 {
			prefix := responseInput[:paste.index]
			windowID := c.currentTerminalResponseWindowLocked()
			if len(prefix) > 0 {
				remaining, complete, trailingEscape, utf8Remaining :=
					consumeTerminalResponseContinuation(
						prefix,
						c.terminalResponseContinuation,
						c.terminalResponseContinuationEscape,
						c.terminalResponseContinuationUtf8,
					)
				consumed := len(prefix) - len(remaining)
				if consumed > 0 {
					result.addResponse(windowID, prefix[:consumed])
				}
				if complete {
					c.finishTerminalResponseLocked()
					c.terminalResponseContinuation = 0
					c.terminalResponseContinuationEscape = false
					c.terminalResponseContinuationUtf8 = 0
					c.routeInputLocked(
						responseInput[consumed:],
						0,
						result,
					)
					return
				}
				c.terminalResponseContinuationEscape = trailingEscape
				c.terminalResponseContinuationUtf8 = utf8Remaining
			}
			c.routeUserInputWithPasteLocked(
				responseInput[paste.index:],
				0,
				paste.length,
				result,
			)
			return
		}
		suffixLength := bracketedPasteStartSuffixLength(
			responseInput,
			responseLeadingUtf8Prefix,
		)
		processable := responseInput[:len(responseInput)-suffixLength]
		if len(processable) == 0 {
			c.terminalResponsePasteStartCarry = append(
				c.terminalResponsePasteStartCarry[:0],
				responseInput...,
			)
			c.renewTerminalResponseDeadlineLocked()
			return
		}
		remaining, complete, trailingEscape, utf8Remaining :=
			consumeTerminalResponseContinuation(
				processable,
				c.terminalResponseContinuation,
				c.terminalResponseContinuationEscape,
				c.terminalResponseContinuationUtf8,
			)
		c.terminalResponseContinuationEscape = trailingEscape
		c.terminalResponseContinuationUtf8 = utf8Remaining
		windowID := c.currentTerminalResponseWindowLocked()
		if !complete {
			if len(processable) > 0 {
				result.addResponse(windowID, processable)
			}
			c.terminalResponsePasteStartCarry = append(
				c.terminalResponsePasteStartCarry[:0],
				responseInput[len(processable):]...,
			)
			c.renewTerminalResponseDeadlineLocked()
			return
		}
		consumed := len(processable) - len(remaining)
		if consumed > 0 {
			result.addResponse(windowID, processable[:consumed])
		}
		c.finishTerminalResponseLocked()
		if c.hasExpectedTerminalResponseLocked() {
			c.renewTerminalResponseDeadlineLocked()
		}
		c.terminalResponseContinuation = 0
		c.terminalResponseContinuationEscape = false
		c.terminalResponseContinuationUtf8 = 0
		c.terminalResponsePasteStartCarry = nil
		combined = responseInput[consumed:]
		if len(combined) == 0 {
			return
		}
		responseInput = combined
		responseLeadingUtf8Prefix = 0
	}
	currentInputStart := 0
	if len(c.terminalResponseCarry) > 0 {
		responseLeadingUtf8Prefix = 0
		currentInputStart = len(c.terminalResponseCarry)
		combined = make(
			[]byte,
			0,
			len(c.terminalResponseCarry)+len(responseInput),
		)
		combined = append(combined, c.terminalResponseCarry...)
		combined = append(combined, responseInput...)
		c.terminalResponseCarry = nil
		c.terminalResponseCarryGeneration++
	}
	paste := bracketedPasteStart(combined, responseLeadingUtf8Prefix)
	scanInput := combined
	if paste.index >= 0 {
		scanInput = combined[:paste.index]
	}
	responseEnds, incompleteStart, continuation, passthroughStart :=
		scanTerminalResponseInput(scanInput, responseLeadingUtf8Prefix)
	responseStart := 0
	for _, responseEnd := range responseEnds {
		if !c.hasExpectedTerminalResponseLocked() {
			passthroughStart = responseStart
			incompleteStart = -1
			break
		}
		windowID := c.currentTerminalResponseWindowLocked()
		result.addResponse(windowID, combined[responseStart:responseEnd])
		c.finishTerminalResponseSequenceLocked(
			windowID,
			combined[responseStart:responseEnd],
		)
		if c.hasExpectedTerminalResponseLocked() {
			c.renewTerminalResponseDeadlineLocked()
		}
		responseStart = responseEnd
	}
	if incompleteStart >= 0 {
		if !c.hasExpectedTerminalResponseLocked() {
			userInput := combined[responseStart:]
			if paste.index >= 0 {
				pasteOffset := paste.index - responseStart
				c.routeUserInputWithPasteLocked(
					userInput,
					pasteOffset,
					paste.length,
					result,
				)
				return
			}
			c.routeUserInputLocked(userInput, result)
			return
		}
		incomplete := scanInput[incompleteStart:]
		if paste.index >= 0 {
			// A buffered reply has not reached the querying process yet, so it
			// can be safely abandoned while preserving the expectation for a
			// fresh complete reply after the paste. A streamed reply has already
			// reached the process; keep that continuation alive and skip only
			// the paste bytes from its stream.
			if currentInputStart == 0 &&
				len(incomplete) > terminalResponseCarryLimitBytes &&
				continuation != 0 {
				windowID := c.currentTerminalResponseWindowLocked()
				c.terminalResponseContinuation = continuation
				c.terminalResponseContinuationEscape =
					incomplete[len(incomplete)-1] == '\x1b'
				c.terminalResponseContinuationUtf8 =
					trailingUtf8ContinuationCount(incomplete)
				result.addResponse(windowID, incomplete)
			}
			userStart := paste.index
			if currentInputStart > 0 {
				if responseStart <= currentInputStart {
					userStart = min(currentInputStart, paste.index)
				}
			}
			userInput := combined[userStart:]
			c.routeUserInputWithPasteLocked(
				userInput,
				paste.index-userStart,
				paste.length,
				result,
			)
			return
		}
		c.renewTerminalResponseDeadlineLocked()
		if len(incomplete) <= terminalResponseCarryLimitBytes {
			c.storeTerminalResponseCarryLocked(incomplete)
		} else if continuation != 0 {
			suffixLength := bracketedPasteStartSuffixLength(
				incomplete,
				0,
			)
			streamable := incomplete[:len(incomplete)-suffixLength]
			windowID := c.currentTerminalResponseWindowLocked()
			c.terminalResponseContinuation = continuation
			c.terminalResponseContinuationEscape =
				len(streamable) > 0 &&
					streamable[len(streamable)-1] == '\x1b'
			c.terminalResponseContinuationUtf8 =
				trailingUtf8ContinuationCount(streamable)
			if len(streamable) > 0 {
				result.addResponse(windowID, streamable)
			}
			c.terminalResponsePasteStartCarry = append(
				c.terminalResponsePasteStartCarry[:0],
				incomplete[len(streamable):]...,
			)
			c.renewTerminalResponseDeadlineLocked()
		}
		return
	}
	if paste.index >= 0 {
		userStart := paste.index
		if passthroughStart < len(scanInput) {
			userStart = passthroughStart
		}
		userInput := combined[userStart:]
		pasteOffset := paste.index - userStart
		c.routeUserInputWithPasteLocked(
			userInput,
			pasteOffset,
			paste.length,
			result,
		)
		return
	}
	if passthroughStart >= len(scanInput) {
		return
	}
	userLeadingUtf8Prefix := 0
	if passthroughStart == 0 && currentInputStart == 0 {
		userLeadingUtf8Prefix = responseLeadingUtf8Prefix
	}
	c.routeUserInputLockedWithUtf8Prefix(
		combined[passthroughStart:],
		userLeadingUtf8Prefix,
		false,
		true,
		result,
	)
}

func (c *attachClient) routeUserInputWithPasteLocked(
	userInput []byte,
	pasteOffset int,
	pasteStartLength int,
	result *attachInputRouting,
) {
	payloadStart := pasteOffset + pasteStartLength
	pastePayloadLength := c.beginBracketedPasteLocked(
		userInput[payloadStart:],
	)
	pasteEnd := payloadStart + pastePayloadLength
	if c.hasExpectedTerminalResponseLocked() {
		c.renewTerminalResponseDeadlineLocked()
	}
	c.routeUserInputWithoutPasteCarryLocked(
		userInput[:pasteOffset],
		result,
	)
	c.routeBracketedPasteInputLocked(userInput[pasteOffset:pasteEnd], result)
	c.routePostPasteInputLocked(userInput[pasteEnd:], result)
}

func (c *attachClient) routePostPasteInputLocked(
	data []byte,
	result *attachInputRouting,
) {
	if len(data) == 0 {
		return
	}
	// MonkeySSH appends one separator space outside CSI 201~ so multiple
	// uploaded paths remain distinct shell arguments. Preserve it before
	// checking whether the remaining bytes resume a pending machine reply.
	if data[0] == ' ' &&
		(c.hasExpectedTerminalResponseLocked() ||
			c.terminalResponseContinuation != 0) {
		c.routeUserInputLocked(data[:1], result)
		data = data[1:]
		if len(data) == 0 {
			return
		}
	}
	c.routeInputLocked(data, 0, result)
}

func (c *attachClient) routeUserInputLocked(
	data []byte,
	result *attachInputRouting,
) {
	c.routeUserInputLockedWithUtf8Prefix(data, 0, false, true, result)
}

func (c *attachClient) routeUserInputWithoutPasteCarryLocked(
	data []byte,
	result *attachInputRouting,
) {
	c.routeUserInputLockedWithUtf8Prefix(data, 0, false, false, result)
}

func (c *attachClient) routeBracketedPasteInputLocked(
	data []byte,
	result *attachInputRouting,
) {
	c.routeUserInputLockedWithUtf8Prefix(data, 0, true, false, result)
}

func (c *attachClient) routeUserInputLockedWithUtf8Prefix(
	data []byte,
	leadingUtf8Prefix int,
	bracketedPaste bool,
	holdPasteStart bool,
	result *attachInputRouting,
) {
	if len(data) == 0 {
		return
	}
	if holdPasteStart {
		if suffixLength := bracketedPasteStartSuffixLength(
			data,
			leadingUtf8Prefix,
		); suffixLength > 0 {
			c.storeBracketedPasteStartCarryLocked(
				data[len(data)-suffixLength:],
			)
			data = data[:len(data)-suffixLength]
		} else {
			c.inputBracketedPasteStartCarry = nil
			c.inputBracketedPasteCarryGeneration++
			c.inputBracketedPasteCarryFocusSequence = 0
		}
	}
	if len(data) == 0 {
		return
	}
	result.addUserInput(data, bracketedPaste)
	c.focusInputGeneration++
	focusGeneration := c.focusInputGeneration
	combinedFocusInput := data
	if len(c.focusInputCarry) > 0 {
		combinedFocusInput = make(
			[]byte,
			0,
			len(c.focusInputCarry)+len(data),
		)
		combinedFocusInput = append(combinedFocusInput, c.focusInputCarry...)
		combinedFocusInput = append(combinedFocusInput, data...)
		c.focusInputCarry = nil
	}
	filteredInput, focusCarry := stripFocusOutInput(combinedFocusInput)
	c.focusInputCarry = append(c.focusInputCarry[:0], focusCarry...)
	if len(c.focusInputCarry) > 0 {
		focusSequence := uint64(0)
		if c.focusSequenceSnapshot != nil {
			focusSequence = c.focusSequenceSnapshot()
		}
		time.AfterFunc(focusInputCarryDelay, func() {
			c.resolveAmbiguousFocusInput(focusGeneration, focusSequence)
		})
	}
	result.claimsFocus = result.claimsFocus || len(filteredInput) > 0
}

func (c *attachClient) storeBracketedPasteStartCarryLocked(data []byte) {
	c.inputBracketedPasteStartCarry = append(
		c.inputBracketedPasteStartCarry[:0],
		data...,
	)
	c.inputBracketedPasteCarryGeneration++
	if c.focusSequenceSnapshot != nil {
		c.inputBracketedPasteCarryFocusSequence = c.focusSequenceSnapshot()
	} else {
		c.inputBracketedPasteCarryFocusSequence = 0
	}
	generation := c.inputBracketedPasteCarryGeneration
	time.AfterFunc(bracketedPasteStartCarryDelay, func() {
		c.resolveAmbiguousBracketedPasteStart(generation)
	})
}

func (c *attachClient) resolveAmbiguousBracketedPasteStart(generation uint64) {
	c.inputDispatchMu.Lock()
	defer c.inputDispatchMu.Unlock()
	c.activityMu.Lock()
	if c.inputBracketedPasteCarryGeneration != generation ||
		len(c.inputBracketedPasteStartCarry) == 0 {
		c.activityMu.Unlock()
		return
	}
	if c.inputBracketedPasteActive {
		c.inputBracketedPasteCarryGeneration++
		nextGeneration := c.inputBracketedPasteCarryGeneration
		time.AfterFunc(bracketedPasteStartCarryDelay, func() {
			c.resolveAmbiguousBracketedPasteStart(nextGeneration)
		})
		c.activityMu.Unlock()
		return
	}
	c.inputMu.Lock()
	data := append([]byte(nil), c.inputBracketedPasteStartCarry...)
	c.inputBracketedPasteStartCarry = nil
	c.inputBracketedPasteCarryGeneration++
	focusSequence := c.inputBracketedPasteCarryFocusSequence
	c.inputBracketedPasteCarryFocusSequence = 0
	claim := c.focusClaim
	passthrough := c.inputPassthrough
	c.activityMu.Unlock()
	c.inputMu.Unlock()
	select {
	case <-c.done:
		return
	default:
	}
	if claim != nil {
		claim(focusSequence)
	}
	if passthrough != nil {
		passthrough(data)
	}
}

func (c *attachClient) hasExpectedTerminalResponseLocked() bool {
	return c.terminalResponseActiveWindow != "" ||
		len(c.terminalResponseWindows) > 0
}

// terminalResponsesExpiredLocked reports whether the replies this client owes
// have run past their grace, so input is the user's again. Never while a query
// it sent has not reached the terminal: the reply cannot have come yet.
func (c *attachClient) terminalResponsesExpiredLocked(now time.Time) bool {
	return !c.terminalResponseUntil.IsZero() &&
		now.After(c.terminalResponseUntil) &&
		len(c.undeliveredQueries) == 0
}

// deliveredResponsesLocked counts the expected replies to queries the
// terminal has been written. A reply can come before the report that its
// query was delivered, hence the floor.
func (c *attachClient) deliveredResponsesLocked() int {
	outstanding := len(c.terminalResponseWindows)
	if c.terminalResponseActiveWindow != "" {
		outstanding++
	}
	return max(outstanding-c.undeliveredResponses, 0)
}

// markOutputDelivered records that the client's terminal has been written the
// first offset bytes of its attach output. The queries that ends deliver get
// their reply grace from now, and count toward the outstanding limit.
func (c *attachClient) markOutputDelivered(offset uint64) {
	c.activityMu.Lock()
	delivered := 0
	for delivered < len(c.undeliveredQueries) &&
		c.undeliveredQueries[delivered].end <= offset {
		c.undeliveredResponses -= c.undeliveredQueries[delivered].responses
		delivered++
	}
	if delivered == 0 {
		c.activityMu.Unlock()
		return
	}
	c.undeliveredQueries = c.undeliveredQueries[delivered:]
	if len(c.undeliveredQueries) == 0 {
		c.undeliveredQueries = nil
	}
	if c.deliveredResponsesLocked() > terminalResponseMaxOutstanding {
		// As desynchronized as a client that does not report would be when
		// writing the query that took it past the limit.
		c.activityMu.Unlock()
		c.close()
		return
	}
	if c.hasExpectedTerminalResponseLocked() {
		c.renewTerminalResponseDeadlineLocked()
	}
	c.trackRepliesLocked(nil)
	c.activityMu.Unlock()
}

func (c *attachClient) resetTerminalResponseStateLocked() {
	c.terminalResponseCarry = nil
	c.terminalResponseCarryGeneration++
	c.terminalResponseContinuation = 0
	c.terminalResponseContinuationEscape = false
	c.terminalResponseContinuationUtf8 = 0
	c.terminalResponsePasteStartCarry = nil
	c.terminalResponseWindows = nil
	c.terminalResponseActiveWindow = ""
	c.terminalResponseUntil = time.Time{}
}

func (c *attachClient) renewTerminalResponseDeadlineLocked() {
	c.terminalResponseUntil = time.Now().Add(terminalResponseFocusGrace)
	if len(c.terminalResponseCarry) > 0 ||
		len(c.terminalResponsePasteStartCarry) > 0 {
		c.scheduleTerminalResponseCarryLocked()
	}
}

func (c *attachClient) storeTerminalResponseCarryLocked(
	data []byte,
) {
	c.terminalResponseCarry = append(c.terminalResponseCarry[:0], data...)
	c.scheduleTerminalResponseCarryLocked()
}

func (c *attachClient) scheduleTerminalResponseCarryLocked() {
	c.terminalResponseCarryGeneration++
	generation := c.terminalResponseCarryGeneration
	focusSequence := uint64(0)
	if c.focusSequenceSnapshot != nil {
		focusSequence = c.focusSequenceSnapshot()
	}
	delay := time.Until(c.terminalResponseUntil)
	if delay < 0 {
		delay = 0
	}
	time.AfterFunc(delay, func() {
		c.resolveAmbiguousTerminalResponseInput(generation, focusSequence)
	})
}

func (c *attachClient) resolveAmbiguousTerminalResponseInput(
	generation uint64,
	focusSequence uint64,
) {
	c.inputDispatchMu.Lock()
	defer c.inputDispatchMu.Unlock()
	c.activityMu.Lock()
	if c.terminalResponseCarryGeneration != generation ||
		(len(c.terminalResponseCarry) == 0 &&
			len(c.terminalResponsePasteStartCarry) == 0) {
		c.activityMu.Unlock()
		return
	}
	if c.inputBracketedPasteActive {
		c.renewTerminalResponseDeadlineLocked()
		c.trackRepliesLocked(nil)
		c.activityMu.Unlock()
		return
	}
	c.inputMu.Lock()
	data := make(
		[]byte,
		0,
		len(c.terminalResponseCarry)+
			len(c.terminalResponsePasteStartCarry),
	)
	data = append(data, c.terminalResponseCarry...)
	data = append(data, c.terminalResponsePasteStartCarry...)
	c.terminalResponseCarry = nil
	c.terminalResponsePasteStartCarry = nil
	c.terminalResponseCarryGeneration++
	if c.terminalResponsesExpiredLocked(time.Now()) {
		c.resetTerminalResponseStateLocked()
	}
	c.trackRepliesLocked(nil)
	claim := c.focusClaim
	passthrough := c.inputPassthrough
	c.activityMu.Unlock()
	defer c.inputMu.Unlock()

	select {
	case <-c.done:
		return
	default:
	}
	if claim != nil {
		claim(focusSequence)
	}
	if passthrough != nil {
		passthrough(data)
	}
}

func (c *attachClient) currentTerminalResponseWindowLocked() string {
	if c.terminalResponseActiveWindow != "" {
		return c.terminalResponseActiveWindow
	}
	if len(c.terminalResponseWindows) == 0 {
		return ""
	}
	c.terminalResponseActiveWindow = c.terminalResponseWindows[0]
	c.terminalResponseWindows = c.terminalResponseWindows[1:]
	return c.terminalResponseActiveWindow
}

func (c *attachClient) finishTerminalResponseLocked() {
	c.terminalResponseActiveWindow = ""
	if len(c.terminalResponseWindows) == 0 {
		c.terminalResponseUntil = time.Time{}
	}
}

func (c *attachClient) finishTerminalResponseSequenceLocked(
	windowID string,
	sequence []byte,
) {
	c.finishTerminalResponseLocked()
	remaining := terminalResponseSequenceExpectationCount(sequence) - 1
	for remaining > 0 &&
		len(c.terminalResponseWindows) > 0 &&
		c.terminalResponseWindows[0] == windowID {
		c.terminalResponseWindows = c.terminalResponseWindows[1:]
		remaining--
	}
	if len(c.terminalResponseWindows) == 0 {
		c.terminalResponseUntil = time.Time{}
	}
}

func (c *attachClient) resolveAmbiguousFocusInput(
	generation uint64,
	focusSequence uint64,
) {
	c.activityMu.Lock()
	if c.focusInputGeneration != generation || len(c.focusInputCarry) == 0 {
		c.activityMu.Unlock()
		return
	}
	c.focusInputCarry = nil
	c.focusInputGeneration++
	claim := c.focusClaim
	c.activityMu.Unlock()
	if claim != nil {
		claim(focusSequence)
	}
}

func (s *muxServer) primaryAttachSizeLocked() (int, int) {
	width := s.width
	height := s.height
	client := s.primaryAttachClientLocked()
	if client == nil {
		return width, height
	}
	if client.width > 0 {
		width = client.width
	}
	if client.height > 0 {
		height = client.height
	}
	return width, height
}

// refreshCellPixelSizeLocked adopts the primary attach client's cell size
// and gives it to every window, so each pty reports it from its next resize.
// A client that reports none leaves the last known size. It reports whether
// the size changed. s.mu must be held.
func (s *muxServer) refreshCellPixelSizeLocked() bool {
	width, height := s.cellWidthPx, s.cellHeightPx
	if client := s.primaryAttachClientLocked(); client != nil &&
		validCellPixelSize(client.cellWidth, client.cellHeight) {
		width, height = client.cellWidth, client.cellHeight
	}
	if width == s.cellWidthPx && height == s.cellHeightPx {
		return false
	}
	s.cellWidthPx, s.cellHeightPx = width, height
	for _, window := range s.windows {
		window.setCellPixelSize(width, height)
	}
	return true
}

// applyCellPixelSizeLocked adopts the primary client's cell size and, when it
// changed, reports it to the active window's program at the grid its pty
// already has. Background windows report it at their next resize. s.mu must
// be held.
func (s *muxServer) applyCellPixelSizeLocked() {
	if !s.refreshCellPixelSizeLocked() {
		return
	}
	window := s.windowByIDLocked(s.activeID)
	if window == nil || window.closed {
		return
	}
	window.reportCellPixelSize()
}

// attachClientByCellTokenLocked finds the attach connection whose hello
// carried token. s.mu must be held.
func (s *muxServer) attachClientByCellTokenLocked(token string) *attachClient {
	token = strings.TrimSpace(token)
	if token == "" {
		return nil
	}
	for _, client := range s.attachClients {
		if client.cellToken == token {
			return client
		}
	}
	return nil
}

// recordAttachClientCellSize records a client's cell size for the resize that
// follows it.
func (s *muxServer) recordAttachClientCellSize(
	clientID string,
	width int,
	height int,
) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if client := s.attachClientByIDLocked(clientID); client != nil {
		client.cellWidth, client.cellHeight = width, height
	}
}

// updateAttachClientCellSize records a client's cell size and, for the
// primary client, reports it to the active window. A token names the exact
// attach connection; without one the newest attach with clientID is used.
func (s *muxServer) updateAttachClientCellSize(
	clientID string,
	token string,
	width int,
	height int,
) {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	client := s.attachClientByCellTokenLocked(token)
	if client == nil && strings.TrimSpace(token) == "" {
		client = s.attachClientByIDLocked(clientID)
	}
	if client == nil {
		return
	}
	client.cellWidth, client.cellHeight = width, height
	if s.attachConn == client.conn {
		s.applyCellPixelSizeLocked()
	}
}

func (s *muxServer) hasViewportClippingClientLocked() bool {
	for _, client := range s.attachClients {
		if client.clipViewport {
			return true
		}
	}
	return false
}

func terminalViewportTransitionSafe(window *muxWindow) bool {
	return window == nil ||
		window.closed ||
		(!window.terminalOutputForwarding &&
			!window.redrawForwardingPaused &&
			len(window.secondaryQueryCarry) == 0 &&
			window.queryUtf8Remaining == 0 &&
			window.terminalOutputIsGroundLocked())
}

func (s *muxServer) primaryAttachClientLocked() *attachClient {
	return s.attachClients[s.attachConn]
}

// attachClientByDeliveryToken finds the attach connection whose hello carried
// token.
func (s *muxServer) attachClientByDeliveryToken(token string) *attachClient {
	token = strings.TrimSpace(token)
	if token == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, client := range s.attachClients {
		if client.deliveryToken == token {
			return client
		}
	}
	return nil
}

func (s *muxServer) attachClientByIDLocked(clientID string) *attachClient {
	normalizedID := strings.TrimSpace(clientID)
	if normalizedID == "" {
		return s.primaryAttachClientLocked()
	}
	var matched *attachClient
	for _, client := range s.attachClients {
		if client.id != normalizedID {
			continue
		}
		if matched == nil || client.sequence > matched.sequence {
			matched = client
		}
	}
	return matched
}

func compareAttachClientFocus(first, second *attachClient) int {
	return cmp.Or(
		cmp.Compare(second.focusSequence.Load(), first.focusSequence.Load()),
		cmp.Compare(second.sequence, first.sequence),
	)
}

func moreRecentlyFocusedAttachClient(
	first *attachClient,
	second *attachClient,
) bool {
	return compareAttachClientFocus(first, second) < 0
}

func (s *muxServer) isAttachConnectionLocked(conn net.Conn) bool {
	if conn == nil {
		return false
	}
	_, ok := s.attachClients[conn]
	return ok
}

// capabilityHintLocked returns the static terminal replies to answer a window's
// capability probes with. The primary attached client's hint wins, including
// when it has none: a client that did not declare its capabilities (an older
// helper, or a plain terminal running `monkeymux attach`) must not have another
// client's terminal identity advertised on its behalf. The session-level hint
// is only used while no attach client is registered — the upgrade-restore
// window this whole mechanism exists for.
func (s *muxServer) capabilityHintLocked() []byte {
	if client, ok := s.attachClients[s.attachConn]; ok && client != nil {
		return client.capabilityHint
	}
	return s.capabilityHint
}

func (s *muxServer) attachCountLocked() int {
	return len(s.attachClients)
}

func (s *muxServer) promoteAttachClient(client *attachClient) {
	s.focusAttachClient(client, 0, 0, true)
}

func (s *muxServer) focusSequenceSnapshot() uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.nextFocusSequence
}

// focusAttachClientIfUnchanged focuses [client] only when no other focus
// change happened since [expectedFocusSequence] was snapshotted.
func (s *muxServer) focusAttachClientIfUnchanged(
	client *attachClient,
	expectedFocusSequence uint64,
) bool {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	return s.focusAttachClientLocked(
		client,
		0,
		0,
		true,
		&expectedFocusSequence,
	).focused
}

func (s *muxServer) focusAttachClientByID(
	clientID string,
	width int,
	height int,
	forceRedraw bool,
) bool {
	return s.focusAttachClientByIDWithResult(
		clientID,
		width,
		height,
		forceRedraw,
	).focused
}

func (s *muxServer) focusAttachClientByIDWithResult(
	clientID string,
	width int,
	height int,
	forceRedraw bool,
) attachFocusResult {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	s.mu.Lock()
	client := s.attachClientByIDLocked(clientID)
	s.mu.Unlock()
	return s.focusAttachClientLocked(client, width, height, forceRedraw, nil)
}

func (s *muxServer) focusAttachClient(
	client *attachClient,
	width int,
	height int,
	forceRedraw bool,
) bool {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	return s.focusAttachClientLocked(
		client,
		width,
		height,
		forceRedraw,
		nil,
	).focused
}

// focusAttachClientLocked makes [client] the primary attach client. A non-nil
// [expectedFocusSequence] turns the focus into a no-op when another focus
// change happened since that sequence was snapshotted.
func (s *muxServer) focusAttachClientLocked(
	client *attachClient,
	width int,
	height int,
	forceRedraw bool,
	expectedFocusSequence *uint64,
) attachFocusResult {
	if client == nil {
		return attachFocusResult{}
	}
	s.mu.Lock()
	if expectedFocusSequence != nil &&
		s.nextFocusSequence != *expectedFocusSequence {
		s.mu.Unlock()
		return attachFocusResult{}
	}
	registered := s.attachClients[client.conn]
	if registered == nil {
		s.mu.Unlock()
		return attachFocusResult{}
	}
	if width > 0 {
		registered.width = width
	}
	if height > 0 {
		registered.height = height
	}
	if s.terminalOwnerLocked(registered) != registered {
		s.mu.Unlock()
		return attachFocusResult{focused: true}
	}
	primaryChanged := s.attachConn != registered.conn
	if primaryChanged {
		s.pendingFocusRefreshConn = nil
	}
	s.nextFocusSequence++
	registered.focusSequence.Store(s.nextFocusSequence)
	s.attachConn = registered.conn
	s.applyCellPixelSizeLocked()
	targetWidth, targetHeight := s.primaryAttachSizeLocked()
	sizeChanged :=
		targetWidth != s.publishedWidth ||
			targetHeight != s.publishedHeight
	s.mu.Unlock()
	s.applyFocusedClientViewport(
		registered,
		targetWidth,
		targetHeight,
		sizeChanged,
		primaryChanged && forceRedraw,
	)
	return attachFocusResult{
		focused:        true,
		primaryChanged: primaryChanged,
	}
}

func (s *muxServer) applyFocusedClientViewport(
	client *attachClient,
	width int,
	height int,
	sizeChanged bool,
	refreshOnHandoff bool,
) {
	if refreshOnHandoff {
		s.replayFocusedWindowToClient(client, width, height)
		return
	}
	if sizeChanged {
		s.resizeWithRedraw(width, height, false, false, "")
	}
}

func (s *muxServer) refreshPendingFocusedClient() {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	s.mu.Lock()
	conn := s.pendingFocusRefreshConn
	if conn == nil {
		s.mu.Unlock()
		return
	}
	s.pendingFocusRefreshConn = nil
	client := s.attachClients[conn]
	if client == nil || s.attachConn != conn {
		s.mu.Unlock()
		return
	}
	width, height := s.primaryAttachSizeLocked()
	s.mu.Unlock()
	s.replayFocusedWindowToClient(client, width, height)
}

func (s *muxServer) refreshPendingClientViewport(
	refreshFocus bool,
	refreshResize bool,
) {
	if refreshFocus {
		s.refreshPendingFocusedClient()
	}
	if refreshResize {
		s.refreshPendingViewportResize()
	}
}

func (s *muxServer) removeAttachClient(client *attachClient) {
	if client == nil {
		return
	}
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	var width int
	var height int
	var sizeChanged bool
	var primaryRemoved bool
	s.mu.Lock()
	if _, ok := s.attachClients[client.conn]; !ok {
		s.mu.Unlock()
		client.close()
		return
	}
	delete(s.attachClients, client.conn)
	if client.id != "" && s.pushNotifier().store.mayHaveDevices() && s.attachClientByIDLocked(client.id) == nil {
		// Under s.mu, so that no pushView sees the device gone before this.
		view := pushServerView{activeID: s.activeID, visits: s.pushWindowVisitsLocked()}
		s.pushNotifier().rememberDetachedVisits(client.id, view, s.pushNotifier().now())
	}
	s.forgetClientVisibilityLocked(client.id)
	s.refreshWindowVisibilityLocked()
	// Its read loop has ended, so the replies it holds can only go down; its
	// input worker forgets it once they have.
	if client.holdsReceivedReplies() {
		if s.detachedReplyClients == nil {
			s.detachedReplyClients = map[*attachClient]struct{}{}
		}
		s.detachedReplyClients[client] = struct{}{}
	}
	if s.pendingFocusRefreshConn == client.conn {
		s.pendingFocusRefreshConn = nil
	}
	if s.attachConn == client.conn {
		primaryRemoved = true
		s.attachConn = nil
		replacement := s.terminalOwnerLocked(nil)
		if replacement != nil {
			s.attachConn = replacement.conn
			s.applyCellPixelSizeLocked()
		}
	}
	width, height = s.primaryAttachSizeLocked()
	if primaryRemoved {
		s.pendingResizeWidth = 0
		s.pendingResizeHeight = 0
		s.pendingResizeRedraw = false
		s.pendingResizeSyntheticRedraw = false
		s.pendingResizeThemeWindowID = ""
		if s.attachConn == nil {
			width = s.publishedWidth
			height = s.publishedHeight
		}
		s.width = width
		s.height = height
	}
	sizeChanged =
		width != s.publishedWidth ||
			height != s.publishedHeight
	s.mu.Unlock()
	client.close()
	if sizeChanged {
		s.resizeWithRedraw(width, height, false, false, "")
	}
}

func (s *muxServer) handleAttach(conn net.Conn, reader *bufio.Reader, hello controlMessage) {
	if hello.OrchestratorMcp != nil {
		if err := s.setOrchestratorPolicy(*hello.OrchestratorMcp, hello.McpUnverified); err != nil {
			_ = conn.Close()
			return
		}
	}
	var foregroundProcessGroup int
	var redrawWindow *muxWindow
	var activeWindowID string
	var themeHintData []byte
	var themeHintWindowID string
	var sendFocusTransition bool
	client := newAttachClient(conn, hello)
	client.focusSequenceSnapshot = s.focusSequenceSnapshot
	client.focusClaim = func(expectedFocusSequence uint64) {
		s.focusAttachClientIfUnchanged(client, expectedFocusSequence)
	}
	client.inputPassthrough = func(data []byte) {
		client.enqueueInputActions([]attachInputAction{{
			userInput: true,
			data:      append([]byte(nil), data...),
		}})
	}
	go s.runAttachInputActions(client)
	transitionTimeout := s.attachTransitionTimeout
	if transitionTimeout <= 0 {
		transitionTimeout = attachTransitionTimeout
	}
	transitionDeadline := time.Now().Add(transitionTimeout)
	s.attachTransitionMu.Lock()
	attachTransitionLocked := true
	defer func() {
		if attachTransitionLocked {
			s.attachTransitionMu.Unlock()
		}
	}()
	transitionWindowID := ""
	for {
		s.mu.Lock()
		if s.closed || !time.Now().Before(transitionDeadline) {
			s.attachViewportTransitionWindowID = ""
			s.mu.Unlock()
			client.close()
			return
		}
		transitionWindowID = s.activeID
		s.attachViewportTransitionWindowID = transitionWindowID
		window := s.windowByIDLocked(transitionWindowID)
		transitionSafe := terminalViewportTransitionSafe(window)
		s.mu.Unlock()
		if !transitionSafe {
			time.Sleep(time.Millisecond)
			continue
		}

		s.resizeMu.Lock()
		s.attachMu.Lock()
		s.mu.Lock()
		window = s.windowByIDLocked(s.activeID)
		if !s.closed && time.Now().Before(transitionDeadline) &&
			s.activeID == transitionWindowID &&
			terminalViewportTransitionSafe(window) {
			break
		}
		s.mu.Unlock()
		s.attachMu.Unlock()
		s.resizeMu.Unlock()
		time.Sleep(time.Millisecond)
	}
	if s.attachClients == nil {
		s.attachClients = map[net.Conn]*attachClient{}
	}
	s.nextAttachSequence++
	client.sequence = s.nextAttachSequence
	s.nextFocusSequence++
	client.focusSequence.Store(s.nextFocusSequence)
	s.attachClients[conn] = client
	if state, ok := s.clientPaces[client.id]; ok {
		client.setPace(state.interval)
	}
	s.attachConn = s.terminalOwnerLocked(client).conn
	s.applyCellPixelSizeLocked()
	s.refreshWindowVisibilityLocked()
	if themeHint := hintDataFromString(hello.Data, themeHintLimitBytes); len(themeHint) > 0 {
		s.themeHint = append(s.themeHint[:0], themeHint...)
	}
	if hint := hintDataFromString(hello.CapabilityHint, capabilityHintLimitBytes); len(hint) > 0 {
		s.capabilityHint = append(s.capabilityHint[:0], hint...)
	}
	width, height := s.primaryAttachSizeLocked()
	window := s.windowByIDLocked(s.activeID)
	if width > 0 && height > 0 {
		s.pendingFocusRefreshConn = nil
		s.pendingResizeWidth = 0
		s.pendingResizeHeight = 0
		s.pendingResizeRedraw = false
		s.pendingResizeSyntheticRedraw = false
		s.pendingResizeThemeWindowID = ""
		s.width = width
		s.height = height
		s.enqueueAttachViewportResizeLocked(width, height)
		s.publishedWidth = width
		s.publishedHeight = height
		s.resizeActiveLocked(width, height)
	} else {
		s.pendingFocusRefreshConn = nil
	}
	replay, imageFollowUp := s.activeReplayWithImageFollowUpLocked()
	var completion <-chan error
	var queued bool
	if window != nil {
		foregroundProcessGroup = window.foregroundProcessGroupLocked()
		redrawWindow = window
		activeWindowID = window.id
		client.markOutputReplay(activeWindowID, window.outputGeneration)
		if len(s.themeHint) > 0 {
			themeHintData = window.themeHintRefreshDataLocked(s.themeHint)
			themeHintWindowID = window.id
			sendFocusTransition = window.themeHintFocusTransitionLocked()
		}
	}
	completion, queued = client.enqueue(replay, true)
	if !queued {
		client.clearOutputReplay()
	} else if len(imageFollowUp) > 0 {
		// Queued behind the replay, and never waited on: the readiness handshake
		// below only blocks on the replay's own completion.
		client.enqueueOptional(imageFollowUp)
	}
	s.attachViewportTransitionWindowID = ""
	s.mu.Unlock()
	s.attachMu.Unlock()
	s.resizeMu.Unlock()
	s.attachTransitionMu.Unlock()
	attachTransitionLocked = false
	if queued {
		queued = client.waitForWrite(completion)
	}
	s.attachMu.Lock()
	redrew := false
	if queued {
		redrew = s.simulateForegroundResizeIfAttached(conn, redrawWindow)
	}
	s.flushPendingTerminalQueriesLocked(conn, activeWindowID)
	s.attachMu.Unlock()
	if len(themeHintData) > 0 {
		_ = s.writeWindow(themeHintWindowID, themeHintData)
	}
	if sendFocusTransition {
		s.sendFocusTransition(themeHintWindowID)
	}
	s.broadcastWindowListCached("active_window_changed")
	if redrew {
		signalForegroundResize(foregroundProcessGroup)
	}
	s.scheduleRestoreRedrawFollowUps(activeWindowID)

	defer func() {
		s.removeAttachClient(client)
	}()

	buf := make([]byte, 32*1024)
	for {
		n, err := reader.Read(buf)
		if n > 0 {
			client.inputDispatchMu.Lock()
			input, clipboardReplies := client.splitKittyClipboardRepliesLocked(buf[:n], time.Now())
			routing := client.routeInput(input)
			if len(clipboardReplies) > 0 {
				routing.actions = append(clipboardReplies, routing.actions...)
			}
			if routing.claimsFocus {
				s.promoteAttachClient(client)
			}
			enqueued := client.enqueueInputActions(routing.actions)
			client.inputDispatchMu.Unlock()
			if !enqueued {
				return
			}
		}
		if err != nil {
			return
		}
	}
}

func (s *muxServer) runAttachInputActions(client *attachClient) {
	defer func() {
		client.discardInputActions()
		s.mu.Lock()
		delete(s.detachedReplyClients, client)
		s.failKittyClipboardRequestsLocked(client)
		s.mu.Unlock()
	}()
	for {
		action, ok := client.nextInputAction()
		if !ok {
			return
		}
		if action.kittyClipboardReply {
			if reply := s.takeKittyClipboardReply(client, action.windowID, action.data); reply != nil {
				_ = s.writeWindow(action.windowID, reply)
			}
			continue
		}
		if action.userInput {
			if s.handleAttachInputSerialized(client, action) {
				client.close()
				return
			}
			continue
		}
		reply := action
		if action.windowID == "" {
			s.mu.Lock()
			action.windowID = s.activeID
			s.mu.Unlock()
		}
		_ = s.writeWindow(action.windowID, action.data)
		client.releaseReplies([]attachInputAction{reply})
	}
}

func (s *muxServer) handleControl(conn net.Conn, reader *bufio.Reader) {
	client := newControlClient(conn)
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		_ = conn.Close()
		return
	}
	s.controls[client] = struct{}{}
	attachCount := len(s.attachClients)
	unrestored := len(s.unrestoredWindowsLocked())
	serverID := s.serverIDLocked()
	orderRevision := s.orderRevisionLocked()
	stateRevision := s.stateRevisionLocked()
	initialWindows := s.snapshotsLocked()
	// Enqueue hello and the initial window_list while still holding s.mu so
	// neither a concurrent broadcast nor the background metadata refresh below
	// can queue a newer window_updated ahead of this cached list.
	client.send(controlResponse{
		Type:          "hello",
		Status:        "ok",
		Version:       monkeyMuxVersion,
		Session:       s.session,
		ServerID:      serverID,
		Capabilities:  capabilities,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		AttachCount:   attachCount,

		UnrestoredWindows: unrestored,
	})
	client.send(controlResponse{
		Type:          "window_list",
		Status:        "ok",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       initialWindows,
	})
	if s.listener != nil {
		s.triggerBackgroundMetadataRefreshLocked()
	}
	s.mu.Unlock()
	var windowOps chan controlMessage
	var pendingWindowOps atomic.Int32
	var worker sync.WaitGroup
	defer func() {
		// Release subscriptions and cancel commands immediately, even if a
		// pending launch is blocked. A half-closed peer can still read replies.
		client.close()
		s.removeControl(client)
		if windowOps != nil {
			close(windowOps)
			worker.Wait()
		}
		client.closingTerminals.Wait()
		client.closeOutput()
		<-client.finished
		s.mu.Lock()
		delete(s.drainingControls, client)
		s.mu.Unlock()
	}()

	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 0, 64*1024), controlMaxFrameBytes)
	for scanner.Scan() {
		var request controlMessage
		if err := json.Unmarshal(scanner.Bytes(), &request); err != nil {
			client.send(controlResponse{
				Type:   "error",
				Status: "error",
				Error:  err.Error(),
			})
			continue
		}
		// Starting a PTY may wait on the filesystem or on activation.
		// Serialize launches and subsequent window edits on this connection
		// without delaying pings, clipboard commands or ACP stream traffic.
		if request.Type == "create_window" && windowOps == nil {
			windowOps = make(chan controlMessage, 16)
			worker.Go(func() {
				for op := range windowOps {
					s.handleControlRequest(client, op)
					pendingWindowOps.Add(-1)
				}
			})
		}
		// Once the queue drains, ordinary edits run inline as before.
		if request.Type == "create_window" || pendingWindowOps.Load() > 0 {
			switch request.Type {
			case "create_window", "select_window", "close_window", "kill_window",
				"rename_window", "set_window_worktree", "inject_input", "replay_active_window", "pin_window", "move_window":
				pendingWindowOps.Add(1)
				select {
				case windowOps <- request:
				default:
					pendingWindowOps.Add(-1)
					client.sendError(request, errors.New("window operation queue is full"))
				}
				continue
			}
		}
		s.handleControlRequest(client, request)
	}
}

func (s *muxServer) handleControlRequest(client *controlClient, request controlMessage) {
	if s.stopControlRequests.Load() {
		return
	}
	if request.Orchestrator {
		if err := s.orchestratorAccess(); err != nil {
			client.sendError(request, err)
			return
		}
	}
	switch request.Type {
	case "ping":
		client.send(controlResponse{ID: request.ID, Type: "pong", Status: "ok"})
	case orchestratorReloadPolicyCommand:
		// Real servers consult the file on every request. Drop any cached
		// fallback grant without reading the file under the server lock.
		disabled := false
		s.orchestratorWriteMu.Lock()
		s.mu.Lock()
		s.orchestratorMcpForceDeny = s.orchestratorMcpForceDeny.including(request.FailedRevoke)
		s.orchestratorMcpOverride = &disabled
		s.mu.Unlock()
		s.orchestratorWriteMu.Unlock()
		client.send(controlResponse{
			ID:      request.ID,
			Type:    "orchestrator_mcp_updated",
			Status:  "ok",
			Session: s.session,
		})
	case orchestratorSetPolicyCommand:
		if request.OrchestratorMcp == nil {
			client.sendError(request, errors.New("missing orchestratorMcp flag"))
			return
		}
		if err := s.setOrchestratorPolicy(*request.OrchestratorMcp, request.McpUnverified); err != nil {
			client.sendError(request, fmt.Errorf("failed to persist orchestrator policy: %w", err))
			return
		}
		client.send(controlResponse{
			ID:      request.ID,
			Type:    "orchestrator_mcp_updated",
			Status:  "ok",
			Session: s.session,
		})
	case "orchestrator_status":
		var input uint64
		if request.Orchestrator && request.WindowToken != "" {
			input = s.terminalTaskInput(request.WindowToken)
		}
		client.send(controlResponse{
			TaskInput: input,
			ID:        request.ID,
			Type:      "orchestrator_status",
			Status:    "ok",
			Session:   s.session,
		})
	case "list_windows":
		cached := request.Cached && client != nil && client.conn != nil
		respond := func() {
			if !cached {
				s.refreshAllProcessMetadataAndBroadcastChanges()
			}
			callerID := ""
			if request.WindowToken != "" {
				callerID = s.windowIDForToken(request.WindowToken)
			}
			s.mu.Lock()
			windows := s.snapshotsLocked()
			serverID := s.serverIDLocked()
			rev := s.orderRevisionLocked()
			stateRev := s.stateRevisionLocked()
			client.send(controlResponse{
				ID:             request.ID,
				Type:           "window_list",
				Status:         "ok",
				Session:        s.session,
				ServerID:       serverID,
				OrderRevision:  rev,
				StateRevision:  stateRev,
				Windows:        windows,
				CallerWindowID: callerID,
			})
			if cached && !s.closed {
				s.triggerBackgroundMetadataRefreshLocked()
			}
			s.mu.Unlock()
		}
		if client != nil && client.conn != nil && !cached {
			go respond()
		} else {
			respond()
		}
	case "upgrade_snapshot":
		client.send(controlResponse{
			ID:      request.ID,
			Type:    "upgrade_snapshot",
			Status:  "ok",
			Session: s.session,
			Restore: s.restoreSnapshot(),
		})
	case "create_window":
		if !request.Background {
			s.focusAttachClientByID(request.ClientID, 0, 0, false)
		}
		options := createWindowOptions{
			name:            request.Name,
			cwd:             request.Cwd,
			command:         request.Command,
			args:            request.Args,
			env:             request.Env,
			agentYolo:       request.StartInYoloMode,
			agentReadOnly:   request.StartInReadOnlyMode,
			background:      request.Background,
			orchestratorMcp: request.OrchestratorMcp,
		}
		if len(request.Args) == 0 {
			options.launchCommand = strings.TrimSpace(request.Command)
			options.restoreCommand = strings.TrimSpace(request.RestoreCommand)
		}
		window, err := s.createWindow(options)
		if err != nil {
			client.sendError(request, err)
			return
		}
		s.mu.Lock()
		snap := s.snapshotLocked(window)
		serverID := s.serverIDLocked()
		rev := s.orderRevisionLocked()
		stateRev := s.stateRevisionLocked()
		s.mu.Unlock()
		client.send(controlResponse{
			ID:            request.ID,
			Type:          "window_created",
			Status:        "ok",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: rev,
			StateRevision: stateRev,
			Window:        ptrWindowSnapshot(snap),
		})
		// The window has been published. Send any process, session and
		// version changes later via window_updated.
		s.scheduleProcessMetadataRefresh(window)
	case "report_task_status", "resume_task":
		s.handleTaskStatus(client, request)
	case "rename_window":
		id := request.WindowID
		if id == "" && request.WindowIndex != nil {
			id = s.windowIDForIndex(*request.WindowIndex)
		}
		if id == "" {
			id = s.activeWindowID()
		}
		window, err := s.renameWindow(id, request.Name)
		if err != nil {
			client.sendError(request, err)
			return
		}
		client.send(controlResponse{
			ID:      request.ID,
			Type:    "window_renamed",
			Status:  "ok",
			Session: s.session,
			Window:  ptrWindowSnapshot(window),
		})
	case "set_window_worktree":
		id := request.WindowID
		if id == "" && request.WindowIndex != nil {
			id = s.windowIDForIndex(*request.WindowIndex)
		}
		if id == "" {
			id = s.activeWindowID()
		}
		reportedPaths, window, serverID, orderRevision, stateRevision, err := s.setWindowWorktree(
			id,
			request.WorktreeAction,
			request.WorktreePath,
			request.SessionScope,
		)
		if err != nil {
			client.sendError(request, err)
			return
		}
		client.send(controlResponse{
			ID:            request.ID,
			Type:          "window_worktree_updated",
			Status:        "ok",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			WorktreePath:  primaryWorktreePath(reportedPaths),
			WorktreePaths: reportedPaths,
			Window:        ptrWindowSnapshot(window),
		})
	case "read_window":
		respond := func() {
			id := request.WindowID
			if id == "" && request.WindowIndex != nil {
				id = s.windowIDForIndex(*request.WindowIndex)
			}
			if id == "" {
				id = s.activeWindowID()
			}
			includeScrollback := !request.ScreenOnly
			snapshot, content, err := s.readWindowContent(id, request.Lines, includeScrollback)
			if err != nil {
				client.sendError(request, err)
				return
			}
			resp := boundReadWindowControlResponse(controlResponse{
				ID:            request.ID,
				Type:          "window_content",
				Status:        "ok",
				Session:       s.session,
				Window:        ptrWindowSnapshot(snapshot),
				WindowContent: content,
			}, controlMaxFrameBytes-4096)
			client.send(resp)
		}
		if client != nil && client.conn != nil {
			go respond()
		} else {
			respond()
		}
	case "pin_window":
		s.handlePinWindowRequest(client, request)
	case "move_window":
		s.handleMoveWindowRequest(client, request)
	case "report_artifact":
		snapshot, artifact, _, err := s.reportWindowArtifact(request)
		if err != nil {
			client.sendError(request, err)
			return
		}
		artifactCopy := artifact
		client.send(controlResponse{
			ID:       request.ID,
			Type:     "artifact_reported",
			Status:   "ok",
			Session:  s.session,
			Window:   ptrWindowSnapshot(snapshot),
			Artifact: &artifactCopy,
		})
	case "remove_artifact":
		snapshot, removed, err := s.removeWindowArtifact(request)
		if err != nil {
			client.sendError(request, err)
			return
		}
		client.send(controlResponse{
			ID:              request.ID,
			Type:            "artifact_removed",
			Status:          "ok",
			Session:         s.session,
			Window:          ptrWindowSnapshot(snapshot),
			ArtifactRemoved: removed,
		})
	case "view_acp_window":
		if !s.viewAcpWindow(request.BridgeID) {
			client.sendError(request, errors.New("native agent window not found"))
			return
		}
		client.send(controlResponse{ID: request.ID, Type: "acp_window_viewed", Status: "ok"})
	case "select_window":
		s.focusAttachClientByID(request.ClientID, 0, 0, false)
		id := request.WindowID
		if id == "" && request.WindowIndex != nil {
			id = s.windowIDForIndex(*request.WindowIndex)
		}
		if resolved, ok := s.resolveRelativeWindowID(id); ok {
			id = resolved
		}
		if id == "" {
			client.sendError(request, errors.New("missing target window"))
			return
		}
		clientImages := request.HaveImageSignatures
		if !s.canUseClientImageSignatures(request.ClientID) {
			clientImages = nil
		}
		var err error
		if request.SuppressReplay {
			err = s.selectWindowWithoutReplay(id)
		} else {
			err = s.selectWindowWithSkip(id, clientImages)
		}
		if err != nil {
			client.sendError(request, err)
			return
		}
		client.send(controlResponse{ID: request.ID, Type: "window_selected", Status: "ok"})
	case "replay_active_window":
		// The app asks for this when its terminal missed output, for example
		// while a native chat covered it. The window is resolved when the
		// replay is built, so a switch processed first is the one replayed.
		s.focusAttachClientByID(request.ClientID, 0, 0, false)
		clientImages := request.HaveImageSignatures
		if !s.canUseClientImageSignatures(request.ClientID) {
			clientImages = nil
		}
		if err := s.selectWindowWithSkip("", clientImages); err != nil {
			client.sendError(request, err)
			return
		}
		client.send(controlResponse{ID: request.ID, Type: "window_replayed", Status: "ok"})
	case "request_images":
		served := s.replayRequestedImages(request.ClientID, request.ImageIDs)
		client.send(controlResponse{
			ID:                 request.ID,
			Type:               "images_replayed",
			Status:             "ok",
			ImageIDs:           served,
			ImagesAcknowledged: true,
		})
	case "close_window", "kill_window":
		id := request.WindowID
		if id == "" && request.WindowIndex != nil {
			id = s.windowIDForIndex(*request.WindowIndex)
		}
		if id == "" {
			client.sendError(request, errors.New("missing target window"))
			return
		}
		s.mu.Lock()
		target := s.windowByIDLocked(id)
		terminal := target != nil && target.nativeAcpBridgeID == ""
		s.mu.Unlock()
		if terminal {
			s.focusAttachClientByID(request.ClientID, 0, 0, false)
		}
		// A new selection on this connection need not wait for a closed
		// job, but the close reply can trigger removal of its worktree.
		reply := terminalCloseReply{client: client, id: request.ID}
		var afterExit *terminalCloseReply
		if terminal && request.Type == "close_window" && request.ClientID != "" &&
			!request.Orchestrator && !request.KeepRecovery {
			afterExit = &reply
		} else {
			client.closingTerminals.Wait()
		}
		shouldShutdown, err := s.closeWindowAndHangup(id, request.KeepRecovery, nil, afterExit)
		if err != nil {
			client.sendError(request, err)
			return
		}
		if !reply.pending {
			reply.send()
		}
		if shouldShutdown {
			go s.closeIfIdle()
		}
	case "restart_window":
		client.restartWindowAsync(s, request)
	case "promote_window_to_acp":
		client.promoteWindowToAcpAsync(s, request)
	case "demote_acp_window_to_terminal":
		client.demoteAcpWindowToTerminalAsync(s, request)
	case attachDeliveredRequest:
		// A client reports after every write to its terminal, so this is not
		// answered: the reply would only be read and dropped. Mark it
		// delivery-only so window_updated broadcasts skip this connection.
		if client != nil {
			client.deliveryOnly.Store(true)
		}
		if attach := s.attachClientByDeliveryToken(request.AttachToken); attach != nil {
			attach.markOutputDelivered(request.Delivered)
		}
	case "resize":
		if request.Width <= 0 || request.Height <= 0 {
			client.sendError(request, errors.New("invalid terminal size"))
			return
		}
		if validCellPixelSize(request.CellWidth, request.CellHeight) {
			// Recorded before the resize, which applies it with the grid.
			s.recordAttachClientCellSize(request.ClientID, request.CellWidth, request.CellHeight)
		}
		s.resizeForClient(
			request.ClientID,
			request.Width,
			request.Height,
			request.Redraw,
		)
		client.send(controlResponse{ID: request.ID, Type: "resized", Status: "ok"})
	case "resize_window":
		if request.Width < 20 || request.Width > 500 || request.Height < 5 || request.Height > 250 {
			client.sendError(request, errors.New("terminal size out of range (cols 20..500, rows 5..250)"))
			return
		}
		snap, err := s.resizeOrchestratorWindow(request.WindowID, request.Width, request.Height)
		if err != nil {
			client.sendError(request, err)
			return
		}
		client.send(controlResponse{
			ID:      request.ID,
			Type:    "window_resized",
			Status:  "ok",
			Session: s.session,
			Window:  snap,
		})
	case "cell_size":
		if !validCellPixelSize(request.CellWidth, request.CellHeight) {
			client.sendError(request, errors.New("invalid cell size"))
			return
		}
		s.updateAttachClientCellSize(
			request.ClientID,
			request.CellToken,
			request.CellWidth,
			request.CellHeight,
		)
		client.send(controlResponse{ID: request.ID, Type: "cell_size", Status: "ok"})
	case "focus_client":
		if strings.TrimSpace(request.ClientID) == "" {
			client.sendError(request, errors.New("missing client id"))
			return
		}
		if request.Width <= 0 || request.Height <= 0 {
			client.sendError(request, errors.New("invalid terminal size"))
			return
		}
		if validCellPixelSize(request.CellWidth, request.CellHeight) {
			s.recordAttachClientCellSize(
				request.ClientID,
				request.CellWidth,
				request.CellHeight,
			)
		}
		result := s.focusAttachClientByIDWithResult(
			request.ClientID,
			request.Width,
			request.Height,
			request.Redraw,
		)
		if !result.focused {
			client.sendError(request, errors.New("foreground client is not attached"))
			return
		}
		client.send(controlResponse{
			ID:           request.ID,
			Type:         "client_focused",
			Status:       "ok",
			FocusChanged: result.primaryChanged,
		})
	case "query_active_context":
		respond := func() {
			s.refreshProcessMetadata("")
			s.mu.Lock()
			window := s.windowByIDLocked(s.activeID)
			if window == nil || window.closed {
				s.mu.Unlock()
				client.sendError(request, errors.New("no active window"))
				return
			}
			currentPath := window.cwd
			worktreePaths := slices.Clone(window.worktreePaths)
			worktreePath := primaryWorktreePath(worktreePaths)
			currentCommand := window.currentCommandLocked()
			s.mu.Unlock()
			client.send(controlResponse{
				ID:             request.ID,
				Type:           "active_context",
				Status:         "ok",
				Session:        s.session,
				CurrentPath:    currentPath,
				WorktreePath:   worktreePath,
				WorktreePaths:  worktreePaths,
				CurrentCommand: currentCommand,
			})
		}
		if client != nil && client.conn != nil {
			go respond()
		} else {
			respond()
		}
	case "query_attach_state":
		// The MonkeySSH mux bar may only appear for the SSH connection whose
		// own attach client owns the session, so this answer is always scoped
		// to an exact client ID. A query without one reports no attach rather
		// than leaking another connection's attach state.
		hasAttach := s.hasAttachClientByID(request.ClientID)
		client.send(controlResponse{
			ID:          request.ID,
			Type:        "attach_state",
			Status:      "ok",
			Session:     s.session,
			HasAttach:   hasAttach,
			AttachCount: s.attachCount(),
		})
	case "run_command":
		if strings.TrimSpace(request.Command) == "" {
			client.sendError(request, errors.New("missing command"))
			return
		}
		client.runShellCommandAsync(s, request)
	case "start_acp_bridge":
		client.startAcpBridgeAsync(s, request)
	case "acp_stream_open":
		client.openAcpControlStream(request)
	case "acp_stream_write":
		client.writeAcpControlStream(request)
	case "acp_stream_ack":
		client.ackAcpControlStream(request)
	case "acp_stream_pace":
		client.paceAcpControlStreams(request)
	case "acp_stream_close":
		client.closeAcpControlStream(request)
	case "inject_input":
		s.focusAttachClientByID(request.ClientID, 0, 0, false)
		id := request.WindowID
		if id == "" {
			id = s.activeWindowID()
		}
		submitDelay := time.Duration(min(max(request.SubmitDelayMs, 0), 5000)) * time.Millisecond
		if client != nil && client.conn != nil {
			if err := s.enqueueWindowInjectedInputWithSubmit(
				id,
				[]byte(request.Data),
				request.BracketedPaste,
				request.Submit,
				submitDelay,
				request.Orchestrator,
				func(err error) {
					if err != nil {
						client.sendError(request, err)
						return
					}
					client.send(controlResponse{ID: request.ID, Type: "input_injected", Status: "ok"})
				},
			); err != nil {
				client.sendError(request, err)
			}
			return
		}
		done := make(chan error, 1)
		if err := s.enqueueWindowInjectedInputWithSubmit(
			id,
			[]byte(request.Data),
			request.BracketedPaste,
			request.Submit,
			submitDelay,
			request.Orchestrator,
			func(err error) { done <- err },
		); err != nil {
			client.sendError(request, err)
			return
		}
		if err := <-done; err != nil {
			client.sendError(request, err)
			return
		}
		client.send(controlResponse{ID: request.ID, Type: "input_injected", Status: "ok"})
	case "client_visibility":
		if strings.TrimSpace(request.ClientID) == "" {
			client.sendError(request, errors.New("missing client id"))
			return
		}
		s.mu.Lock()
		s.setClientPaceLocked(request.ClientID, paceFromRequest(request.PaceMs), client)
		s.setClientRefreshesLocked(client, request.Away, request.TitlesHidden)
		s.mu.Unlock()
		s.setClientVisibility(request, client)
		client.send(controlResponse{ID: request.ID, Type: "client_visibility", Status: "ok"})
	case "focus_changed":
		s.focusAttachClientByID(request.ClientID, request.Width, request.Height, false)
		respond := func() {
			s.sendThemeHint(request.Data)
			client.send(controlResponse{ID: request.ID, Type: "focus_hint_sent", Status: "ok"})
		}
		if client != nil && client.conn != nil {
			if err := s.themeWork.enqueue(respond); err != nil {
				client.sendError(request, err)
			}
		} else {
			respond()
		}
	case "theme_changed":
		respond := func() {
			themeWindowID, _ := s.sendThemeHintToActiveWindow(request.Data)
			if request.Redraw {
				// A theme switch changes colors without changing the PTY size, and
				// a same-size SIGWINCH alone will not make a TUI re-emit its
				// explicitly-colored regions (e.g. Copilot CLI's header/footer
				// bars), so force a full repaint of the window that received the
				// hint after it has been delivered.
				s.forceForegroundRedraw(themeWindowID)
			}
			client.send(controlResponse{ID: request.ID, Type: "theme_hint_ack", Status: "ok"})
		}
		if client != nil && client.conn != nil {
			if err := s.themeWork.enqueue(respond); err != nil {
				client.sendError(request, err)
			}
		} else {
			respond()
		}
	case "shutdown":
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			return
		}
		s.discardRecovery = !request.KeepRecovery
		// Stop admitting commands before the peer can see the reply,
		// even if pending closes keep its output connection open.
		teardown := s.beginShutdownLocked(false)
		s.mu.Unlock()
		client.send(controlResponse{ID: request.ID, Type: "shutdown", Status: "ok"})
		go teardown()
	case "push_register", "push_unregister", "push_presence", "push_test", "push_test_targeted", "push_orchestrator_notify":
		s.handlePushControl(client, request)
	default:
		client.sendError(request, fmt.Errorf("unsupported command %q", request.Type))
	}
}

func (s *muxServer) removeControl(client *controlClient) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.controls, client)
	if !s.closed && client.conn != nil {
		if s.drainingControls == nil {
			s.drainingControls = make(map[*controlClient]struct{})
		}
		s.drainingControls[client] = struct{}{}
	}
	s.releaseClientVisibilityLocked(client)
	s.releaseClientPacesLocked(client)
}

func (s *muxServer) hasAttachClientByID(clientID string) bool {
	normalizedID := strings.TrimSpace(clientID)
	if normalizedID == "" {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.attachClientByIDLocked(normalizedID) != nil
}

func (s *muxServer) attachCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.attachCountLocked()
}

func (s *muxServer) canUseClientImageSignatures(clientID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.attachCountLocked() != 1 {
		return false
	}
	normalizedID := strings.TrimSpace(clientID)
	if normalizedID == "" {
		return true
	}
	for _, client := range s.attachClients {
		return client.id == normalizedID
	}
	return false
}

func newControlClient(conn net.Conn) *controlClient {
	return &controlClient{
		conn:     conn,
		commands: map[string]context.CancelFunc{},
		finished: make(chan struct{}),
	}
}

// controlOutgoingLimitBytes bounds what a control client may have queued. A
// subscriber that falls this far behind is disconnected. Replaceable window
// updates do not accumulate, so only a client that stopped reading gets here.
const controlOutgoingLimitBytes = 32 * 1024 * 1024

func (c *controlClient) send(response controlResponse) {
	if c.conn == nil {
		return
	}
	if frame, ok := encodeControlFrame(response); ok {
		c.enqueue(frame)
	}
}

func encodeControlFrame(response controlResponse) (controlFrame, bool) {
	if response.Type == "acp_stream_data" || response.Type == "command_chunk" {
		// Relayed agent and command output can contain markup or JSON.
		// Disabling HTML escaping avoids expanding <, > and & into six bytes.
		var buffer bytes.Buffer
		encoder := json.NewEncoder(&buffer)
		encoder.SetEscapeHTML(false)
		if err := encoder.Encode(response); err != nil {
			return controlFrame{}, false
		}
		return controlFrame{data: buffer.Bytes()}, true
	}
	data, err := json.Marshal(response)
	if err != nil {
		return controlFrame{}, false
	}
	frame := controlFrame{data: append(data, '\n')}
	if response.Type == "window_updated" && response.Window != nil {
		frame.windowID = response.Window.ID
	}
	return frame, true
}

// enqueue never blocks on the connection. Frames are written in order, except
// that a newer window_updated replaces a queued one for the same window and
// takes its place at the back, behind everything sent before it.
func (c *controlClient) enqueue(frame controlFrame) {
	c.outMu.Lock()
	if c.outClosed {
		c.outMu.Unlock()
		return
	}
	if frame.windowID != "" {
		for i, queued := range c.out {
			if queued.windowID == frame.windowID {
				c.outBytes -= len(queued.data)
				c.out = append(c.out[:i], c.out[i+1:]...)
				break
			}
		}
	}
	if c.outBytes > 0 && c.outBytes+len(frame.data) > controlOutgoingLimitBytes {
		c.out, c.outBytes, c.outClosed = nil, 0, true
		c.outMu.Unlock()
		// Closing also fails a write blocked on the stalled peer.
		c.finishOutput()
		return
	}
	c.out = append(c.out, frame)
	c.outBytes += len(frame.data)
	start := !c.writing
	c.writing = true
	c.outMu.Unlock()
	if start {
		go c.writeLoop()
	}
}

func (c *controlClient) writeLoop() {
	for {
		c.outMu.Lock()
		if len(c.out) == 0 {
			c.writing = false
			closing := c.outClosed
			c.outMu.Unlock()
			if closing {
				c.finishOutput()
			}
			return
		}
		frame := c.out[0]
		c.out[0] = controlFrame{}
		c.out = c.out[1:]
		c.outBytes -= len(frame.data)
		c.outMu.Unlock()
		if _, err := writeWhileTaken(c.conn, frame.data, clientStallTimeout); err != nil {
			c.outMu.Lock()
			c.out, c.outBytes, c.outClosed, c.writing = nil, 0, true, false
			c.outMu.Unlock()
			c.finishOutput()
			return
		}
	}
}

// closeOutput closes the connection once the frames already queued are written.
func (c *controlClient) closeOutput() {
	if c.conn == nil {
		return
	}
	c.outMu.Lock()
	c.outClosed = true
	writing := c.writing
	c.outMu.Unlock()
	if !writing {
		c.finishOutput()
	}
}

func (c *controlClient) finishOutput() {
	c.finishOnce.Do(func() {
		_ = c.conn.Close()
		close(c.finished)
	})
}

func (c *controlClient) sendError(request controlMessage, err error) {
	c.send(controlResponse{
		ID:     request.ID,
		Type:   "error",
		Status: "error",
		Error:  err.Error(),
	})
}

func (c *controlClient) trackCommand(key string, cancel context.CancelFunc) bool {
	c.commandsMu.Lock()
	defer c.commandsMu.Unlock()
	if c.closed {
		return false
	}
	c.commands[key] = cancel
	return true
}

func (c *controlClient) untrackCommand(key string) {
	c.commandsMu.Lock()
	defer c.commandsMu.Unlock()
	delete(c.commands, key)
}

func (c *controlClient) close() {
	c.commandsMu.Lock()
	if c.closed {
		c.commandsMu.Unlock()
		return
	}
	c.closed = true
	cancels := make([]context.CancelFunc, 0, len(c.commands))
	for _, cancel := range c.commands {
		cancels = append(cancels, cancel)
	}
	c.commands = map[string]context.CancelFunc{}
	c.commandsMu.Unlock()

	for _, cancel := range cancels {
		cancel()
	}
	c.closeAcpControlStreams()
}

// startAcpBridgeInProcess starts a provider behind a bridge served from this
// process. configure sets the bridge up before any client can reach it.
func startAcpBridgeInProcess(
	ctx context.Context,
	providerID string,
	provider string,
	command string,
	cwd string,
	configure func(*acpBridge),
) (*acpBridge, error) {
	return startAcpBridgeWithAbort(ctx, providerID, provider, command, cwd, configure, (*acpBridge).stop)
}

func startAcpBridgeWithAbort(
	ctx context.Context,
	providerID, provider, command, cwd string,
	configure, abort func(*acpBridge),
) (*acpBridge, error) {
	if err := validateAcpLaunch(provider, command, cwd); err != nil {
		return nil, err
	}
	if err := validateAcpProviderID(providerID); err != nil {
		return nil, err
	}
	id, err := newAcpBridgeID()
	if err != nil {
		return nil, errors.New("unable to allocate ACP bridge")
	}
	bridge, err := newAcpBridgeContext(ctx, id, providerID, provider, command, cwd)
	var preflightErr *acpProviderPreflightError
	if errors.As(err, &preflightErr) {
		return nil, preflightErr
	}
	if err != nil {
		return nil, errors.New("unable to start ACP provider")
	}
	if configure != nil {
		configure(bridge)
	}
	// We own the listener. Wait for it to bind instead of racing it with
	// repeated connections to a socket that may not exist yet.
	ready := make(chan struct{})
	serveDone := make(chan error, 1)
	go func() { serveDone <- serveAcpBridgeWithReady(bridge, ready) }()

	select {
	case err := <-serveDone:
		if err == nil {
			err = errors.New("ACP bridge stopped before startup")
		}
		return nil, err
	case <-ready:
		if ctx.Err() == nil {
			return bridge, nil
		}
	case <-ctx.Done():
	}
	abort(bridge)
	return nil, errors.New("ACP bridge did not start")
}

func applyInitialAcpBridgePermissionPolicy(
	bridge *acpBridge,
	rawPolicy string,
	startInYoloMode bool,
	readOnlyAutoApproveReads bool,
) {
	policy := normalizeAcpPermissionPolicy(rawPolicy)
	if policy == "" && startInYoloMode {
		policy = acpPermissionPolicyYolo
	}
	if policy == "" {
		return
	}
	bridge.mu.Lock()
	bridge.hostPermissionPolicy = policy
	bridge.hostAutoApprove = policy == acpPermissionPolicyYolo
	bridge.hostReadOnlyAutoApproveReads = policy == acpPermissionPolicyReadOnly && readOnlyAutoApproveReads
	bridge.mu.Unlock()
}

// offerAgentHandoff lets a bridge's agent hand tasks to other agents. Each
// gets a bridge of its own and no window: clients see it as a subagent of the
// chat that started it, and it stops with that chat's bridge.
func offerAgentHandoff(bridge *acpBridge) {
	bridge.handoffLauncher = func(
		ctx context.Context,
		parent *acpBridge,
		agent handoffAgent,
		cwd string,
		autoApprove bool,
	) (*acpBridge, error) {
		return startAcpBridgeInProcess(ctx, agent.ProviderID, agent.Label, agent.Command, cwd,
			func(child *acpBridge) {
				child.handoffParent = parent.id
				child.hostAutoApprove = autoApprove
				if autoApprove {
					child.hostPermissionPolicy = acpPermissionPolicyYolo
				} else {
					child.hostPermissionPolicy = acpPermissionPolicyAsk
				}
			})
	}
}

func (c *controlClient) startAcpBridgeAsync(s *muxServer, request controlMessage) {
	if !request.Orchestrator && request.OrchestratorMcp != nil {
		if err := s.setOrchestratorPolicy(*request.OrchestratorMcp, request.McpUnverified); err != nil {
			c.sendError(request, fmt.Errorf("failed to persist orchestrator policy: %w", err))
			return
		}
	}
	commandKey := fmt.Sprintf("%s/acp/%d", request.ID, time.Now().UnixNano())
	ctx, cancel := context.WithCancel(context.Background())
	if !c.trackCommand(commandKey, cancel) {
		cancel()
		c.sendError(request, errRunCommandClientClosed)
		return
	}
	go func() {
		defer c.untrackCommand(commandKey)
		defer cancel()
		if handled, err := c.replaceAcpBridgeWindow(ctx, s, request); handled {
			if err != nil {
				c.sendError(request, err)
			}
			return
		}
		if err := validateAcpLaunch(request.Provider, request.Command, request.Cwd); err != nil {
			c.sendError(request, err)
			return
		}
		if err := validateAcpProviderID(request.ProviderID); err != nil {
			c.sendError(request, err)
			return
		}
		sessionID := strings.TrimSpace(request.ResumeSessionID)
		existing, started, err := claimAcpSessionStart(ctx, request.ProviderID, sessionID, "")
		if err != nil {
			c.sendError(request, err)
			return
		}
		defer started()
		if existing != nil {
			if err := c.sendAcpBridgeStarted(s, request, existing.ID, s.nativeAcpWindowID(existing.ID), true); err != nil {
				c.sendError(request, err)
			}
			return
		}
		s.mu.Lock()
		muxSession := s.session
		muxSocket := s.socketPath
		s.mu.Unlock()
		startCtx, startCancel := context.WithTimeout(ctx, acpBridgeStartTimeout)
		defer startCancel()
		bridge, err := startAcpBridgeInProcess(
			startCtx,
			request.ProviderID,
			request.Provider,
			request.Command,
			request.Cwd,
			func(bridge *acpBridge) {
				acpBridgeForChat(sessionID)(bridge)
				bridge.setOrchestratorContext(muxSession, muxSocket, "")
				applyInitialAcpBridgePermissionPolicy(bridge, request.PermissionPolicy, request.StartInYoloMode, request.ReadOnlyAutoApproveReads)
				if request.WindowOrchestratorMcp != nil && !*request.WindowOrchestratorMcp {
					bridge.setDisableChildOrchestratorMcp(true)
				}
			},
		)
		if err != nil {
			c.sendError(request, err)
			return
		}
		bridgeID := bridge.id
		s.trackInProcessAcpBridge(bridge)
		windowArgs, err := nativeAcpWindowArguments(bridgeID)
		if err != nil {
			_ = stopNativeAcpBridgeForWindow(bridgeID)
			c.sendError(request, errors.New("unable to create native agent window"))
			return
		}
		windowName := strings.TrimSpace(request.Name)
		if windowName == "" {
			windowName = request.Provider
		}
		var windowOrchestratorMcp *bool
		if request.WindowOrchestratorMcp != nil && !*request.WindowOrchestratorMcp {
			disabled := false
			windowOrchestratorMcp = &disabled
		}
		window, err := s.createWindow(createWindowOptions{
			name:                  windowName,
			cwd:                   request.Cwd,
			args:                  windowArgs,
			background:            request.Background,
			nativeAcpBridgeID:     bridgeID,
			nativeAcpProviderID:   request.ProviderID,
			nativeAcpDefaultStore: request.NativeAcpDefaultStore,
			orchestratorMcp:       windowOrchestratorMcp,
		})
		if err != nil {
			_ = stopNativeAcpBridgeForWindow(bridgeID)
			c.sendError(request, errors.New("unable to create native agent window"))
			return
		}
		bridge.setOrchestratorContext(muxSession, muxSocket, window.id)
		if initialSessionID := bridge.setOnSessionChange(func(sessionID string) {
			s.updateNativeAcpSessionID(window.id, bridgeID, sessionID)
		}); initialSessionID != "" {
			s.seedNativeAcpSessionID(window.id, bridgeID, initialSessionID)
		}
		if err := c.sendAcpBridgeStarted(s, request, bridgeID, window.id, false); err != nil {
			c.sendError(request, err)
		}
	}()
}

// seedNativeAcpSessionID records an already-established ACP bridge session ID
// when attaching a session-change callback, without overwriting a newer session
// ID reported concurrently by that callback.
func (s *muxServer) seedNativeAcpSessionID(windowID, bridgeID, sessionID string) {
	s.setNativeAcpSessionID(windowID, bridgeID, sessionID, false)
}

// updateNativeAcpSessionID records a native ACP window's active session ID and
// broadcasts a window_updated frame so attached clients can proactively load
// newly initialized native windows even before a session title arrives.
func (s *muxServer) updateNativeAcpSessionID(windowID, bridgeID, sessionID string) {
	s.setNativeAcpSessionID(windowID, bridgeID, sessionID, true)
}

// setNativeAcpSessionIDLocked transitions w.nativeAcpSessionID under s.mu.
// Switching away from an already-bound session clears session-scoped linked
// artifacts so the previous conversation's links never leak into the new
// session regardless of whether onSessionChange or a metadata refresh observes
// the transition first.
func (w *muxWindow) setNativeAcpSessionIDLocked(sessionID string) bool {
	sessionID = strings.TrimSpace(sessionID)
	if sessionID == "" || w.nativeAcpSessionID == sessionID {
		return false
	}
	if w.nativeAcpSessionID != "" {
		w.nativeAcpMode = ""
		w.nativeAcpPermissionPolicy = ""
		w.linkedArtifacts = nil
	} else if len(w.linkedArtifacts) > 0 {
		// Bind unstamped links (including handoffs) to the first session.
		// A restored window can also carry links stamped for another chat,
		// which must be discarded.
		filtered := w.linkedArtifacts[:0]
		for _, artifact := range w.linkedArtifacts {
			stamped := strings.TrimSpace(artifact.SessionID)
			if stamped == "" || stamped == sessionID {
				artifact.SessionID = sessionID
				filtered = append(filtered, artifact)
			}
		}
		if len(filtered) == 0 {
			w.linkedArtifacts = nil
		} else {
			reindexWindowLinkedArtifacts(filtered)
			w.linkedArtifacts = filtered
		}
	}
	w.nativeAcpSessionID = sessionID
	return true
}

func (s *muxServer) setNativeAcpSessionID(windowID, bridgeID, sessionID string, overwrite bool) {
	sessionID = strings.TrimSpace(sessionID)
	if sessionID == "" || windowID == "" || bridgeID == "" {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed ||
		window.nativeAcpBridgeID != bridgeID ||
		window.nativeAcpSessionID == sessionID ||
		(!overwrite && window.nativeAcpSessionID != "") {
		s.mu.Unlock()
		return
	}
	if window.nativeAcpSessionID != "" {
		window.task = windowTask{}
		window.agentSessionTitle = ""
	}
	window.setNativeAcpSessionIDLocked(sessionID)
	key, hasKey := makeWindowSessionKey(window.nativeAcpProviderID, sessionID)
	if hasKey && window.worktreeOwnerKey != (sessionMetadataKey{}) && window.worktreeOwnerKey != key {
		// Clear the previous session's live worktrees immediately before
		// publishing the new session ID so hydration failures never leave
		// stale paths visible under the new session.
		window.worktreePaths = nil
		window.worktreeOwnerKey = sessionMetadataKey{}
		window.worktreeRev = 0
	}
	s.broadcastWindowUpdatedLocked(window)
	s.mu.Unlock()

	if hasKey {
		s.syncWindowSessionWorktree(windowID)
	}
}

// acpBridgeForChat sets up the bridge of a chat's agent before any client
// can reach it. sessionID is the session the agent is started to load, if
// any.
func acpBridgeForChat(sessionID string) func(*acpBridge) {
	return func(bridge *acpBridge) {
		if validAcpSessionID(sessionID) {
			bridge.resumeSessionID = sessionID
		}
		offerAgentHandoff(bridge)
	}
}

// sendAcpBridgeStarted answers a start_acp_bridge with the bridge that now
// runs the chat. existing says it was running the session already.
func (c *controlClient) sendAcpBridgeStarted(
	s *muxServer,
	request controlMessage,
	bridgeID string,
	windowID string,
	existing bool,
) error {
	frame, err := json.Marshal(acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "started",
		BridgeID: bridgeID,
		WindowID: windowID,
		Existing: existing,
	})
	if err != nil {
		return errors.New("unable to encode ACP bridge response")
	}
	c.send(controlResponse{
		ID:      request.ID,
		Type:    "acp_bridge_started",
		Status:  "ok",
		Session: s.session,
		Data:    string(frame),
	})
	return nil
}

// nativeAcpWindowID names the window that shows bridgeID, if this server has
// one.
func (s *muxServer) nativeAcpWindowID(bridgeID string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, window := range s.windows {
		if !window.closed && window.nativeAcpBridgeID == bridgeID {
			return window.id
		}
	}
	return ""
}

type runCommandOptions struct {
	cwd               string // Explicit directory for a provider probe during recovery.
	stdin             string
	timeout           time.Duration
	keepPartialOutput bool
	stream            bool
	stdoutOnly        bool
	onChunk           func(stream string, data string)
}

func resolveRunCommandTimeout(timeoutMs int) time.Duration {
	if timeoutMs <= 0 {
		return runCommandTimeout
	}
	timeout := time.Duration(timeoutMs) * time.Millisecond
	if timeout > maxRunCommandTimeout {
		return maxRunCommandTimeout
	}
	return timeout
}

func (c *controlClient) runShellCommandAsync(s *muxServer, request controlMessage) {
	commandKey := fmt.Sprintf("%s/%d", request.ID, time.Now().UnixNano())
	opts := runCommandOptions{
		stdin:             request.Stdin,
		timeout:           resolveRunCommandTimeout(request.TimeoutMs),
		keepPartialOutput: request.KeepPartialOutput,
		stream:            request.StreamOutput,
		stdoutOnly:        request.StdoutOnly,
	}
	if request.StreamOutput {
		opts.onChunk = func(stream string, data string) {
			if data == "" {
				return
			}
			c.send(controlResponse{
				ID:      request.ID,
				Type:    "command_chunk",
				Status:  "ok",
				Session: s.session,
				Data:    data,
				Stream:  stream,
			})
		}
	}
	go func() {
		output, exitCode, timedOut, err := c.runShellCommandWithOptions(s, commandKey, request.Command, opts)
		if err != nil {
			c.sendError(request, err)
			return
		}
		c.send(controlResponse{
			ID:       request.ID,
			Type:     "command_output",
			Status:   "ok",
			Session:  s.session,
			Data:     output,
			ExitCode: exitCode,
			TimedOut: timedOut,
		})
	}()
}

func (c *controlClient) runShellCommand(
	s *muxServer,
	commandKey string,
	command string,
) (string, int, error) {
	output, exitCode, _, err := c.runShellCommandWithOptions(
		s,
		commandKey,
		command,
		runCommandOptions{timeout: runCommandTimeout},
	)
	return output, exitCode, err
}

func (c *controlClient) runShellCommandWithOptions(
	s *muxServer,
	commandKey string,
	command string,
	opts runCommandOptions,
) (string, int, bool, error) {
	timeout := opts.timeout
	if timeout <= 0 {
		timeout = runCommandTimeout
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	if !c.trackCommand(commandKey, cancel) {
		cancel()
		return "", 0, false, errRunCommandClientClosed
	}
	defer c.untrackCommand(commandKey)
	defer cancel()
	return s.runShellCommandContextWithOptions(ctx, command, opts)
}

func (s *muxServer) broadcast(response controlResponse) {
	s.mu.Lock()
	s.broadcastLocked(response)
	s.mu.Unlock()
}

func (s *muxServer) broadcastLocked(response controlResponse) {
	hasRecipients := false
	for client := range s.controls {
		if client.conn != nil && !client.deliveryOnly.Load() {
			hasRecipients = true
			break
		}
	}
	if !hasRecipients {
		return
	}
	frame, ok := encodeControlFrame(response)
	if !ok {
		return
	}
	for client := range s.controls {
		if client.conn != nil && !client.deliveryOnly.Load() {
			client.enqueue(frame)
		}
	}
}

// broadcastWindowListCached snapshots and enqueues the current window list
// atomically under s.mu before triggering a single-flight background metadata
// refresh, ensuring no newer window_updated can be queued ahead of it.
func (s *muxServer) broadcastWindowListCached(eventType string) {
	s.mu.Lock()
	serverID := s.serverIDLocked()
	orderRevision := s.orderRevisionLocked()
	stateRevision := s.stateRevisionLocked()
	snaps := s.snapshotsLocked()
	s.broadcastLocked(controlResponse{
		Type:          eventType,
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snaps,
	})
	if !s.closed && s.listener != nil {
		s.triggerBackgroundMetadataRefreshLocked()
	}
	s.mu.Unlock()
}

func (s *muxServer) snapshots() []windowSnapshot {
	s.refreshAllProcessMetadata()
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshotsLocked()
}

func (s *muxServer) triggerBackgroundMetadataRefreshLocked() {
	s.metadataRefreshMu.Lock()
	if s.metadataRefreshRunning {
		s.metadataRefreshPending = true
		s.metadataRefreshMu.Unlock()
		return
	}
	s.metadataRefreshRunning = true
	s.metadataRefreshMu.Unlock()

	s.metadataRefreshes.Add(1)
	go func() {
		defer s.metadataRefreshes.Done()
		for {
			s.refreshAllProcessMetadataAndBroadcastChanges()
			s.metadataRefreshMu.Lock()
			if !s.metadataRefreshPending {
				s.metadataRefreshRunning = false
				s.metadataRefreshMu.Unlock()
				return
			}
			s.metadataRefreshPending = false
			s.metadataRefreshMu.Unlock()
		}
	}()
}

func (s *muxServer) refreshAllProcessMetadataAndBroadcastChanges() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	windows := append([]*muxWindow(nil), s.windows...)
	s.mu.Unlock()
	for _, window := range windows {
		s.refreshWindowProcessMetadataAndBroadcast(window)
	}
}

func (s *muxServer) refreshWindowProcessMetadataAndBroadcast(window *muxWindow) {
	s.mu.Lock()
	if s.closed || window == nil || window.closed {
		s.mu.Unlock()
		return
	}
	before := window.broadcastIdentityLocked()
	s.mu.Unlock()

	s.refreshProcessMetadata(window.id)

	s.mu.Lock()
	if !s.closed && s.windowByIDLocked(window.id) == window && !window.closed &&
		window.broadcastIdentityLocked() != before {
		snap := s.snapshotLocked(window)
		serverID := s.serverIDLocked()
		orderRevision := s.orderRevisionLocked()
		stateRevision := s.bumpStateRevisionLocked()
		window.lastBroadcast = time.Now()
		s.broadcastLocked(controlResponse{
			Type:          "window_updated",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Window:        &snap,
		})
	}
	s.mu.Unlock()
}

func (s *muxServer) snapshotsLocked() []windowSnapshot {
	windows := make([]windowSnapshot, 0, len(s.windows))
	for _, window := range s.windows {
		if window.closed {
			continue
		}
		windows = append(windows, s.snapshotLocked(window))
	}
	return windows
}

func (s *muxServer) restoreSnapshot() *serverRestore {
	s.refreshAllProcessMetadata()
	restore, resumes := s.restoreSnapshotWithResumeCandidates()
	// Choosing between several owners reads the process table, so it happens
	// off the server lock.
	for index, candidates := range resumes {
		restore.Windows[index].ProgramResume = chooseProgramResume(candidates)
	}
	return restore
}

// restoreSnapshotWithResumeCandidates returns the restore snapshot and, by
// window position in it, the OSC 7577 commands of each window's live owners.
func (s *muxServer) restoreSnapshotWithResumeCandidates() (
	*serverRestore,
	map[int][]programResumeCandidate,
) {
	s.mu.Lock()
	defer s.mu.Unlock()

	resumes := map[int][]programResumeCandidate{}
	restore := &serverRestore{
		SchemaVersion: restoreSchemaVersion,
		Windows:       make([]restoreWindowState, 0, len(s.windows)),
	}
	for _, window := range s.windows {
		if window.closed {
			continue
		}
		state := s.restoreWindowStateLocked(window)
		if candidates := window.programResumeCandidatesLocked(); len(candidates) > 0 {
			resumes[len(restore.Windows)] = candidates
		}
		restore.Windows = append(restore.Windows, state)
	}
	return restore, resumes
}

func (s *muxServer) snapshot(window *muxWindow) windowSnapshot {
	s.refreshProcessMetadata(window.id)
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshotLocked(window)
}

func (s *muxServer) snapshotLocked(window *muxWindow) windowSnapshot {
	flags := ""
	if window.alert {
		flags = "#"
	}
	return windowSnapshot{
		ID:                         window.id,
		Index:                      window.index,
		Name:                       window.name,
		Active:                     s.activeID == window.id,
		Pinned:                     window.pinned,
		TaskStatus:                 window.task.Status,
		SettledAt:                  window.task.SettledAt,
		Notifications:              copyPendingWindowOscNotifications(window.notificationOscs),
		CurrentCommand:             window.currentCommandLocked(),
		CurrentPath:                window.cwd,
		WorktreePath:               primaryWorktreePath(window.worktreePaths),
		WorktreePaths:              slices.Clone(window.worktreePaths),
		PanePid:                    window.metadataProcessIDLocked(),
		Flags:                      flags,
		BellSeq:                    window.bellSeq,
		PaneTitle:                  window.paneTitle,
		AgentTool:                  window.agentToolLocked(),
		AgentToolConfirmed:         window.agentToolConfirmedLocked(),
		AgentYolo:                  window.agentYolo,
		AgentReadOnly:              window.agentReadOnly,
		AgentModelProvider:         window.agentModelProvider,
		AgentSessionID:             window.agentSessionID,
		AgentSessionDir:            window.agentSessionDir,
		AgentSessionPath:           window.agentSessionPath,
		AgentSessionIdentityExact:  window.agentSessionIdentityExact,
		AgentSessionTitle:          window.agentSessionTitle,
		AgentVersion:               window.agentVersion,
		AgentResumable:             window.agentResumableSnapshotLocked(),
		NativeAcpBridgeID:          window.nativeAcpBridgeID,
		NativeAcpPreviousBridgeIDs: slices.Clone(window.nativeAcpPreviousBridgeIDs),
		NativeAcpProviderID:        window.nativeAcpProviderID,
		NativeAcpSessionID:         window.nativeAcpSessionID,
		NativeAcpDefaultStore:      window.nativeAcpDefaultStore,
		LastActivityEpochSeconds:   window.lastActivity.Unix(),
		TerminalReportsMouseWheel:  window.reportsMouseWheelLocked(),
		TerminalMouseReportSgr:     window.mouseTrackingActiveLocked() && window.privateModes["1006"],
		TerminalBracketedPaste:     window.privateModes["2004"],
		PrivateModes:               copyPrivateModes(window.privateModes),
		TerminalProgress:           copyTerminalProgressSnapshot(window.terminalProgress),
		ProgramStatus:              window.programStatusSummaryLocked().snapshot(),
		ProgramStatusReporter:      window.programStatusReporter != nil,
		LinkedArtifacts:            copyWindowLinkedArtifacts(window.linkedArtifacts),
	}
}

func (s *muxServer) runShellCommandContext(
	ctx context.Context,
	command string,
) (string, int, error) {
	output, exitCode, _, err := s.runShellCommandContextWithOptions(
		ctx,
		command,
		runCommandOptions{},
	)
	return output, exitCode, err
}

func (s *muxServer) runShellCommandContextWithOptions(
	ctx context.Context,
	command string,
	opts runCommandOptions,
) (string, int, bool, error) {
	cwd := opts.cwd
	if cwd == "" {
		s.mu.Lock()
		if window := s.windowByIDLocked(s.activeID); window != nil {
			cwd = window.cwd
		}
		s.mu.Unlock()
	}

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	output := newBoundedCommandOutput(runCommandOutputMaxBytes, cancel, !opts.stream)
	cmd := newRunCommand(command)
	cmd.WaitDelay = 250 * time.Millisecond
	if cwd != "" {
		cmd.Dir = cwd
	}
	cmd.Env = slices.Clone(os.Environ())
	if opts.stdin != "" {
		cmd.Stdin = strings.NewReader(opts.stdin)
	}
	var stdoutWriter *streamingCommandWriter
	var stderrWriter *streamingCommandWriter
	if opts.stream && opts.onChunk != nil {
		stdoutWriter = newStreamingCommandWriter(output, "stdout", opts.onChunk)
		cmd.Stdout = stdoutWriter
		if opts.stdoutOnly {
			cmd.Stderr = io.Discard
		} else {
			stderrWriter = newStreamingCommandWriter(output, "stderr", opts.onChunk)
			cmd.Stderr = stderrWriter
		}
	} else {
		cmd.Stdout = output
		if opts.stdoutOnly {
			cmd.Stderr = io.Discard
		} else {
			cmd.Stderr = output
		}
	}
	if err := cmd.Start(); err != nil {
		return "", 0, false, err
	}

	waitCh := make(chan error, 1)
	go func() {
		waitCh <- cmd.Wait()
	}()

	var err error
	select {
	case err = <-waitCh:
	case <-ctx.Done():
		killCommandProcessGroup(cmd)
		err = <-waitCh
	}
	if stdoutWriter != nil {
		stdoutWriter.Flush()
	}
	if stderrWriter != nil {
		stderrWriter.Flush()
	}

	if output.exceeded() {
		return output.String(), 0, false, errRunCommandOutputLimit
	}
	if ctx.Err() == context.DeadlineExceeded {
		if opts.keepPartialOutput {
			return output.String(), 0, true, nil
		}
		return output.String(), 0, false, errRunCommandTimeout
	}
	if ctx.Err() == context.Canceled {
		return output.String(), 0, false, errRunCommandCanceled
	}
	exitCode := 0
	// ErrWaitDelay means that the command succeeded and left a background
	// process holding its output.
	if err != nil && !errors.Is(err, exec.ErrWaitDelay) {
		if exitErr, ok := err.(*exec.ExitError); ok {
			exitCode = exitErr.ExitCode()
		} else {
			return "", 0, false, err
		}
	}
	return output.String(), exitCode, false, nil
}

type boundedCommandOutput struct {
	mu        sync.Mutex
	buffer    bytes.Buffer
	retain    bool
	written   int
	limit     int
	cancel    context.CancelFunc
	overLimit bool
}

func newBoundedCommandOutput(
	limit int,
	cancel context.CancelFunc,
	retain bool,
) *boundedCommandOutput {
	return &boundedCommandOutput{limit: limit, cancel: cancel, retain: retain}
}

func (o *boundedCommandOutput) reserve(p []byte) []byte {
	o.mu.Lock()
	remaining := o.limit - o.written
	acceptedLen := 0
	if remaining > 0 {
		acceptedLen = min(remaining, len(p))
		o.written += acceptedLen
		if o.retain {
			_, _ = o.buffer.Write(p[:acceptedLen])
		}
	}
	exceededNow := len(p) > acceptedLen && !o.overLimit
	if len(p) > acceptedLen {
		o.overLimit = true
	}
	cancel := o.cancel
	o.mu.Unlock()

	if exceededNow && cancel != nil {
		cancel()
	}
	return p[:acceptedLen]
}

func (o *boundedCommandOutput) Write(p []byte) (int, error) {
	o.reserve(p)
	return len(p), nil
}

func (o *boundedCommandOutput) String() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.buffer.String()
}

type streamingCommandWriter struct {
	mu      sync.Mutex
	output  *boundedCommandOutput
	stream  string
	onChunk func(stream string, data string)
	pending []byte
}

func newStreamingCommandWriter(
	output *boundedCommandOutput,
	stream string,
	onChunk func(stream string, data string),
) *streamingCommandWriter {
	return &streamingCommandWriter{
		output:  output,
		stream:  stream,
		onChunk: onChunk,
	}
}

func (w *streamingCommandWriter) Write(p []byte) (int, error) {
	accepted := w.output.reserve(p)
	if len(accepted) == 0 {
		return len(p), nil
	}
	var chunks []string
	w.mu.Lock()
	w.pending = append(w.pending, accepted...)
	cut := completeUTF8PrefixLength(w.pending)
	if cut > 0 {
		chunks = splitUTF8Chunks(w.pending[:cut], runCommandStreamChunkMaxBytes)
		remaining := len(w.pending) - cut
		copy(w.pending, w.pending[cut:])
		w.pending = w.pending[:remaining]
	}
	w.mu.Unlock()
	for _, chunk := range chunks {
		w.onChunk(w.stream, chunk)
	}
	return len(p), nil
}

func (w *streamingCommandWriter) Flush() {
	w.mu.Lock()
	if len(w.pending) == 0 {
		w.mu.Unlock()
		return
	}
	chunks := splitUTF8Chunks(w.pending, runCommandStreamChunkMaxBytes)
	w.pending = w.pending[:0]
	w.mu.Unlock()
	for _, chunk := range chunks {
		w.onChunk(w.stream, chunk)
	}
}

func completeUTF8PrefixLength(data []byte) int {
	n := len(data)
	// Walk back past at most 3 trailing bytes to check for a truncated multi-byte
	// UTF-8 sequence so streaming chunks never split a valid rune across frames.
	for back := 1; back <= 3 && back <= n; back++ {
		start := n - back
		if utf8.RuneStart(data[start]) {
			if !utf8.FullRune(data[start:]) {
				return start
			}
			return n
		}
	}
	return n
}

func splitUTF8Chunks(data []byte, maxBytes int) []string {
	var chunks []string
	for len(data) > 0 {
		if len(data) <= maxBytes {
			chunks = append(chunks, string(data))
			break
		}
		cut := maxBytes
		for cut > 0 && !utf8.RuneStart(data[cut]) {
			cut--
		}
		if cut == 0 {
			cut = maxBytes
		}
		chunks = append(chunks, string(data[:cut]))
		data = data[cut:]
	}
	return chunks
}

func (o *boundedCommandOutput) exceeded() bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.overLimit
}

// viewAcpWindow acknowledges a native chat without selecting its terminal
// placeholder. Match the bridge under the lock so a close or a reindex cannot
// clear another window's alerts.
func (s *muxServer) viewAcpWindow(bridgeID string) bool {
	if !validAcpBridgeID(bridgeID) {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, window := range s.windows {
		if window.closed || window.nativeAcpBridgeID != bridgeID {
			continue
		}
		s.acknowledgeWindowAlertsLocked(window)
		return true
	}
	return false
}

func (s *muxServer) acknowledgeWindowAlertsLocked(window *muxWindow) {
	if window.alert || len(window.notificationOscs) != 0 {
		window.alert = false
		window.notificationOscs = nil
		snapshot := s.snapshotLocked(window)
		s.broadcastLocked(controlResponse{
			Type:          "window_updated",
			Session:       s.session,
			ServerID:      s.serverIDLocked(),
			OrderRevision: s.orderRevisionLocked(),
			StateRevision: s.bumpStateRevisionLocked(),
			Window:        &snapshot,
		})
	}
}

// Record both sides of the switch at the same instant. A status from
// the previous window may still be waiting in the push queue.
func (s *muxServer) switchActiveWindowLocked(window *muxWindow, now time.Time) {
	if s.activeID == window.id {
		return
	}
	if s.activeID != "" {
		if previous := s.windowByIDLocked(s.activeID); previous != nil {
			previous.pushVisit.left = now
		}
		s.lastActiveID = s.activeID
	}
	s.activeID = window.id
	window.pushVisit.selected = now
	s.refreshWindowVisibilityLocked()
}

func (s *muxServer) selectWindow(windowID string) error {
	return s.selectWindowWithSkip(windowID, nil)
}

// selectWindowWithoutReplay updates server/window focus without writing the
// placeholder's terminal snapshot. Native ACP clients replace the terminal
// viewport, so replaying and redrawing that hidden pseudo-pane only delays the
// handoff and can apply backpressure behind a large prior terminal frame.
func (s *muxServer) selectWindowWithoutReplay(windowID string) error {
	s.attachMu.Lock()
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return fmt.Errorf("window %q not found", windowID)
	}
	s.switchActiveWindowLocked(window, time.Now())
	window.alert = false
	window.notificationOscs = nil
	s.bumpStateRevisionLocked()
	s.mu.Unlock()
	s.attachMu.Unlock()
	s.broadcastWindowListCached("active_window_changed")
	return nil
}

// replayRequestedImages re-sends specific retained Kitty image transmissions to
// the attach connection. The client calls this after a switch/redraw when it
// finds placeholder cells referencing images it never received (they fell
// outside the bounded switch replay). The bytes are the store-only (a=t)
// transmissions, so they only repopulate the client's image cache — the
// placeholder cells already on screen then resolve on the next repaint without
// drawing or moving the cursor. Only the active window is served: the attach
// connection is viewing it, and requested ids are scoped to what it just drew.
//
// The request carries no window id and resolves against whichever window is
// active when the server processes it. This is deliberate and safe if a window
// switch races the request: the ids are looked up in the now-active window's
// retained cache, so ids it does not hold are simply skipped (a no-op), and the
// client resets its per-visit request set on every window change and re-requests
// whatever the new window is still missing. The worst case is a redundant or
// skipped transmission, never a wrong-window image persisting on screen.
// Served ids are returned only after the attach write completes, which applies
// backpressure between the client's bounded repair batches.
func (s *muxServer) replayRequestedImages(
	clientID string,
	ids []string,
) []string {
	if len(ids) == 0 {
		return nil
	}
	var client *attachClient
	var payload []byte
	s.attachMu.Lock()
	s.mu.Lock()
	window := s.windowByIDLocked(s.activeID)
	if window == nil || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return nil
	}
	if normalizedID := strings.TrimSpace(clientID); normalizedID != "" {
		client = s.attachClientByIDLocked(normalizedID)
	} else {
		client = s.attachClients[s.attachConn]
	}
	if client == nil {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return nil
	}
	payload, ids = window.kittyImageTransmissionsForLocked(ids)
	s.mu.Unlock()
	if len(payload) == 0 {
		s.attachMu.Unlock()
		return nil
	}
	completion, queued := client.enqueue(payload, true)
	s.attachMu.Unlock()
	if !queued || !client.waitForWrite(completion) {
		return nil
	}
	return ids
}

// selectWindowWithSkip activates a window and streams its reattach replay,
// omitting retained Kitty images the client reports already holding in
// clientHas (nil replays every retained image). An empty windowID replays
// the window that is active when the locks are taken.
func (s *muxServer) selectWindowWithSkip(
	windowID string,
	clientHas map[string]uint32,
) error {
	var replay []byte
	var imageFollowUp []byte
	var foregroundProcessGroup int
	var redrawWindow *muxWindow
	var primary net.Conn
	s.attachMu.Lock()
	s.mu.Lock()
	replayOnly := windowID == ""
	if replayOnly {
		windowID = s.activeID
	}
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return fmt.Errorf("window %q not found", windowID)
	}
	resetViewportParser :=
		s.pendingFocusRefreshConn != nil ||
			(s.pendingResizeWidth > 0 && s.pendingResizeHeight > 0)
	s.switchActiveWindowLocked(window, time.Now())
	if replayOnly {
		s.clearVisibleTerminalAlertsLocked(window)
	} else {
		window.alert = false
		window.notificationOscs = nil
	}
	s.bumpStateRevisionLocked()
	s.pendingFocusRefreshConn = nil
	s.pendingResizeWidth = 0
	s.pendingResizeHeight = 0
	s.pendingResizeRedraw = false
	s.pendingResizeSyntheticRedraw = false
	s.pendingResizeThemeWindowID = ""
	if resetViewportParser {
		s.enqueueAttachViewportResizeAfterResetLocked(s.width, s.height)
	} else {
		s.enqueueAttachViewportResizeLocked(s.width, s.height)
	}
	s.publishedWidth = s.width
	s.publishedHeight = s.height
	targetWidth := s.width
	targetHeight := s.height
	if s.attachCountLocked() > 1 {
		clientHas = nil
	}
	primary = s.attachConn
	window.redrawForwardingClientHas = clientHas
	replay, imageFollowUp = s.replayBytesWithImageFollowUpLocked(window, clientHas)
	foregroundProcessGroup = window.foregroundProcessGroupLocked()
	redrawWindow = window
	s.mu.Unlock()
	// The redraw below owns delivering this geometry to the PTY. Resizing here
	// first would leave it already at the target, forcing that redraw to
	// manufacture a temporary size and making the foreground app render a whole
	// extra frame for a geometry that never existed.
	redrew := s.broadcastAttachReplayAndResizeLocked(
		replay,
		imageFollowUp,
		redrawWindow,
	)
	if !redrew {
		s.mu.Lock()
		s.resizeWindowLocked(window, targetWidth, targetHeight)
		s.mu.Unlock()
	}
	s.flushPendingTerminalQueriesLocked(primary, windowID)
	s.attachMu.Unlock()
	s.broadcastWindowListCached("active_window_changed")
	if redrew {
		signalForegroundResize(foregroundProcessGroup)
	}
	s.scheduleRestoreRedrawFollowUps(windowID)
	return nil
}

func (s *muxServer) trackInProcessAcpBridge(bridge *acpBridge) {
	if bridge == nil || bridge.id == "" || bridge.servedDone == nil {
		return
	}
	done := bridge.servedDone
	s.mu.Lock()
	if s.inProcessBridges == nil {
		s.inProcessBridges = map[string]<-chan struct{}{}
	}
	if s.inProcessBridgeRefs == nil {
		s.inProcessBridgeRefs = map[string]*acpBridge{}
	}
	s.inProcessBridges[bridge.id] = done
	s.inProcessBridgeRefs[bridge.id] = bridge
	s.mu.Unlock()
	go func(id string, ch <-chan struct{}) {
		<-ch
		s.mu.Lock()
		if s.inProcessBridges[id] == ch {
			delete(s.inProcessBridges, id)
			delete(s.inProcessBridgeRefs, id)
		}
		s.mu.Unlock()
	}(bridge.id, done)
}

func (s *muxServer) inProcessBridgeRef(bridgeID string) *acpBridge {
	if bridgeID == "" {
		return nil
	}
	s.mu.Lock()
	bridge := s.inProcessBridgeRefs[bridgeID]
	s.mu.Unlock()
	return bridge
}

func (s *muxServer) closeWindow(windowID string) (bool, error) {
	return s.closeWindowWithHandoff(windowID, false)
}

func (s *muxServer) closeWindowWithHandoff(windowID string, handoff bool) (bool, error) {
	return s.closeWindowIfCurrent(windowID, handoff, nil)
}

func (s *muxServer) closeWindowIfCurrent(windowID string, handoff bool, expiry *taskExpiry) (bool, error) {
	return s.closeWindowAndHangup(windowID, handoff, expiry, nil)
}

type terminalCloseReply struct {
	client  *controlClient
	id      string
	pending bool
}

func (r *terminalCloseReply) send() {
	r.client.send(controlResponse{ID: r.id, Type: "window_closed", Status: "ok"})
}

// Bound both the replies retained and the time the first one waits.
// Staggered closes must not keep extending a batch until the app times out.
const maxPendingTerminalCloses = 16

func (c *controlClient) closeBatchFull(now time.Time) bool {
	return len(c.closeReplies) >= maxPendingTerminalCloses || !now.Before(c.closeBatchUntil)
}

func (s *muxServer) terminalCleanedUp(client *controlClient) {
	s.mu.Lock()
	defer s.mu.Unlock()
	client.cleaningTerminals--
	if client.cleaningTerminals != 0 {
		return
	}
	for _, reply := range client.closeReplies {
		reply.send()
	}
	client.closeReplies = nil
	client.closingTerminals.Done()
	s.closingTerminals.Done()
}

func (s *muxServer) closeWindowAndHangup(windowID string, handoff bool, expiry *taskExpiry, afterExit *terminalCloseReply) (bool, error) {
	var replay []byte
	var imageFollowUp []byte
	var activeChanged bool
	var foregroundProcessGroup int
	var redrawWindow *muxWindow
	var redrew bool
	var shouldShutdown bool
	var process muxProcess
	var windowPty muxPty
	var nativeAcpBridgeID string
	var nativeAcpBridgeSocket string
	var nativeAcpBridgeStopping bool
	var nativeAcpBridgeStopped bool
	var inProcessBridgeDone <-chan struct{}
	var trackBackgroundBridgeStop bool
	var snapshots []windowSnapshot
	var resetViewportParser bool
	var targetWidth int
	var targetHeight int

	// Native windows retain their window/concurrency identity until the bridge
	// confirms it accepted shutdown (or has already exited). Mark the stop in
	// flight without closing the window so a failed request remains visible and
	// retryable, and let the provider's SIGTERM grace period finish in the
	// background rather than stalling the close response. Never wait for bridge
	// I/O while holding s.mu or attachMu.
	s.mu.Lock()
	initialWindow := s.windowByIDLocked(windowID)
	if initialWindow == nil || initialWindow.closed || initialWindow.closing {
		s.mu.Unlock()
		return false, fmt.Errorf("window %q not found", windowID)
	}
	if expiry != nil && !expiry.matchesLocked(s, initialWindow) {
		s.mu.Unlock()
		return false, nil
	}
	nativeAcpBridgeID = initialWindow.nativeAcpBridgeID
	if nativeAcpBridgeID != "" {
		initialWindow.closing = true
		initialWindow.selectReplacementOnClose = expiry == nil
	}
	s.mu.Unlock()

	if nativeAcpBridgeID != "" {
		var err error
		if expiry != nil {
			nativeAcpBridgeSocket, nativeAcpBridgeStopping, err = stopSettledChat(nativeAcpBridgeID, expiry.task)
		} else {
			nativeAcpBridgeSocket, nativeAcpBridgeStopping, err = beginStopNativeAcpBridgeForWindow(nativeAcpBridgeID)
		}
		if err != nil {
			s.mu.Lock()
			if current := s.windowByIDLocked(windowID); current != nil && !current.closed {
				current.closing = false
				current.selectReplacementOnClose = false
			}
			s.mu.Unlock()
			return false, fmt.Errorf("stop native ACP bridge: %w", err)
		}
		nativeAcpBridgeStopped = true
	}

	s.attachMu.Lock()
	s.mu.Lock()
	if nativeAcpBridgeStopping && !s.closed {
		inProcessBridgeDone = s.inProcessBridges[nativeAcpBridgeID]
		s.closingBridges.Add(1)
		trackBackgroundBridgeStop = true
	}
	startBackgroundBridgeWait := func() {
		if !trackBackgroundBridgeStop {
			return
		}
		go func(id string, socket string, done <-chan struct{}) {
			defer s.closingBridges.Done()
			if done != nil {
				<-done
				return
			}
			_ = waitForAcpBridgeStop(context.Background(), socket, id)
		}(nativeAcpBridgeID, nativeAcpBridgeSocket, inProcessBridgeDone)
	}
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		shouldShutdown = len(s.snapshotsLocked()) == 0
		s.mu.Unlock()
		s.attachMu.Unlock()
		startBackgroundBridgeWait()
		if nativeAcpBridgeStopped {
			// The bridge's `acp wait` watcher committed and broadcast the close
			// while shutdown was being confirmed. Treat the requested close as
			// successful rather than reporting a spurious not-found error.
			return shouldShutdown, nil
		}
		return false, fmt.Errorf("window %q not found", windowID)
	}
	// Terminal input may have arrived while we waited for attachMu.
	if expiry != nil && nativeAcpBridgeID == "" && !expiry.matchesLocked(s, window) {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return false, nil
	}
	// A native upgrade leaves the old process hosting the chat bridges.
	// Freeze its complete layout before the first terminal is removed.
	if r := s.recovery; handoff && r != nil && r.handoff == nil {
		r.handoff = s.recoveryWindowsLocked()
	}
	openCount := 0
	for _, candidate := range s.windows {
		if !candidate.closed {
			openCount++
		}
	}
	if afterExit != nil && afterExit.client.cleaningTerminals > 0 && nativeAcpBridgeID == "" &&
		(openCount <= 1 || window.proc == nil || afterExit.client.closeBatchFull(time.Now())) {
		// Publishing an empty list can disconnect the app. Leave this
		// window visible to shutdown while earlier replies finish, then
		// recheck the ID through the ordinary synchronous close path.
		s.mu.Unlock()
		s.attachMu.Unlock()
		afterExit.client.closingTerminals.Wait()
		return s.closeWindowIfCurrent(windowID, handoff, expiry)
	}
	if s.activeID == windowID {
		resetViewportParser =
			s.pendingFocusRefreshConn != nil ||
				(s.pendingResizeWidth > 0 && s.pendingResizeHeight > 0)
		replacement := s.replacementWindowForClosedLocked(window)
		if replacement != nil {
			s.activeID = replacement.id
			// An explicit close chooses the next window. When a task
			// expires automatically, nobody need be there.
			if expiry == nil {
				replacement.pushVisit.selected = s.pushNotifier().now()
			}
			s.pendingFocusRefreshConn = nil
			s.clearVisibleTerminalAlertsLocked(replacement)
			s.pendingResizeWidth = 0
			s.pendingResizeHeight = 0
			s.pendingResizeRedraw = false
			s.pendingResizeSyntheticRedraw = false
			s.pendingResizeThemeWindowID = ""
			if resetViewportParser {
				s.enqueueAttachViewportResizeAfterResetLocked(
					s.width,
					s.height,
				)
			} else {
				s.enqueueAttachViewportResizeLocked(s.width, s.height)
			}
			s.publishedWidth = s.width
			s.publishedHeight = s.height
			targetWidth = s.width
			targetHeight = s.height
			replay, imageFollowUp =
				s.replayBytesWithImageFollowUpLocked(replacement, nil)
			foregroundProcessGroup = replacement.foregroundProcessGroupLocked()
			redrawWindow = replacement
			activeChanged = true
		} else {
			s.activeID = ""
			s.pendingFocusRefreshConn = nil
		}
	}
	// The PTY is the only way to find a separate foreground job group.
	var foregroundGroups map[*muxWindow]int
	if runtime.GOOS != "windows" && window.proc != nil {
		foregroundGroups = shutdownForegroundGroups([]*muxWindow{window})
	}
	s.retireWindowLocked(window)
	if s.recovery != nil {
		// Explicitly closing a window supersedes a recent process exit.
		s.recovery.beforeInterrupt = nil
		if !handoff && len(s.windows) == 0 {
			s.recovery.handoff = nil
		}
	}
	if s.lastActiveID == windowID {
		s.lastActiveID = ""
	}
	process = window.proc
	windowPty = window.pty
	s.reindexWindowsLocked()
	s.refreshWindowVisibilityLocked()
	serverID := s.serverIDLocked()
	orderRevision := s.bumpOrderRevisionLocked()
	stateRevision := s.stateRevisionLocked()
	snapshots = s.snapshotsLocked()
	shouldShutdown = openCount <= 1 || len(snapshots) == 0
	if afterExit != nil && foregroundGroups != nil && nativeAcpBridgeID == "" &&
		!shouldShutdown && !s.closed {
		afterExit.pending = true
		client := afterExit.client
		if client.cleaningTerminals == 0 {
			client.closeBatchUntil = time.Now().Add(windowHangupGrace)
			client.closingTerminals.Add(1)
			s.closingTerminals.Add(1)
		}
		client.cleaningTerminals++
		client.closeReplies = append(client.closeReplies, afterExit)
	}
	s.mu.Unlock()
	if activeChanged {
		// The redraw owns delivering the geometry so the replacement window's
		// foreground app repaints once, at the final size.
		redrew = s.broadcastAttachReplayAndResizeLocked(
			replay,
			imageFollowUp,
			redrawWindow,
		)
		if !redrew {
			s.mu.Lock()
			s.resizeWindowLocked(redrawWindow, targetWidth, targetHeight)
			s.mu.Unlock()
		}
	}
	s.attachMu.Unlock()
	s.notePushWindowClosed(windowID, nativeAcpBridgeID)

	s.broadcast(controlResponse{
		Type:          "window_removed",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        &windowSnapshot{ID: windowID},
	})
	s.broadcast(controlResponse{
		Type:          "window_list",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snapshots,
	})
	if activeChanged {
		s.broadcast(controlResponse{
			Type:          "active_window_changed",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Windows:       snapshots,
		})
		if redrew {
			signalForegroundResize(foregroundProcessGroup)
		}
	}
	if process != nil {
		process.Hangup()
	}
	if windowPty != nil {
		_ = window.closePty(windowPty)
	}
	if afterExit != nil && afterExit.pending {
		go func() {
			killSurvivingWindowProcesses([]*muxWindow{window}, foregroundGroups, windowHangupGrace)
			s.terminalCleanedUp(afterExit.client)
		}()
	} else if foregroundGroups != nil {
		killSurvivingWindowProcesses([]*muxWindow{window}, foregroundGroups, windowHangupGrace)
	}
	startBackgroundBridgeWait()
	return shouldShutdown, nil
}

// An automatic fallback or replay only acknowledges a visible terminal.
// A native placeholder still needs an explicit chat view or selection.
func (s *muxServer) clearVisibleTerminalAlertsLocked(w *muxWindow) {
	if w.nativeAcpBridgeID == "" && s.windowPotentiallyVisibleLocked(w) {
		w.alert = false
		w.notificationOscs = nil
	}
}

// Keep a shared terminal on screen whenever one remains. For an explicit
// close, start at the next window and wrap. After a process exit or failed
// replacement the old window is already gone, so start at the first.
func (s *muxServer) replacementWindowForClosedLocked(closing *muxWindow) *muxWindow {
	start := 0
	if closing != nil {
		start = slices.Index(s.windows, closing) + 1
	}
	var placeholder *muxWindow
	for i := range s.windows {
		candidate := s.windows[(start+i)%len(s.windows)]
		if candidate.closed || candidate == closing {
			continue
		}
		if candidate.nativeAcpBridgeID == "" {
			return candidate
		}
		if placeholder == nil {
			placeholder = candidate
		}
	}
	return placeholder
}

func (s *muxServer) resizeForClient(
	clientID string,
	width int,
	height int,
	forceRedraw bool,
) {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	s.mu.Lock()
	if len(s.attachClients) == 0 {
		s.mu.Unlock()
		if strings.TrimSpace(clientID) == "" {
			s.resizeWithRedraw(width, height, forceRedraw, false, "")
		}
		return
	}

	client := s.attachClientByIDLocked(clientID)
	if client == nil {
		s.mu.Unlock()
		return
	}
	client.width = width
	client.height = height
	isPrimary := s.attachConn == client.conn
	targetWidth, targetHeight := s.primaryAttachSizeLocked()
	s.mu.Unlock()
	if isPrimary {
		s.resizeWithRedraw(targetWidth, targetHeight, forceRedraw, false, "")
	}
}

func (s *muxServer) resizeWithRedraw(
	width int,
	height int,
	forceRedraw bool,
	syntheticRedraw bool,
	pinnedWindowID string,
) {
	var attach net.Conn
	var modeReplay []byte
	var foregroundProcessGroup int
	var shouldSignal bool

	s.mu.Lock()
	serializeViewport := s.hasViewportClippingClientLocked()
	s.mu.Unlock()
	if serializeViewport {
		s.attachMu.Lock()
		defer s.attachMu.Unlock()
	}

	s.mu.Lock()
	// A pinned caller (a theme redraw) targets one specific window. If a
	// concurrent window switch changed the active window since the caller
	// resolved it, skip: the hint went to the old window and the switch will
	// drive its own theme refresh for the new one, so dancing here would repaint
	// the wrong window.
	if pinnedWindowID != "" && s.activeID != pinnedWindowID {
		s.mu.Unlock()
		return
	}
	window := s.windowByIDLocked(s.activeID)
	if serializeViewport && !terminalViewportTransitionSafe(window) {
		s.width = width
		s.height = height
		s.pendingResizeWidth = width
		s.pendingResizeHeight = height
		s.pendingResizeRedraw = s.pendingResizeRedraw || forceRedraw
		s.pendingResizeSyntheticRedraw =
			s.pendingResizeSyntheticRedraw || (forceRedraw && syntheticRedraw)
		if forceRedraw && syntheticRedraw && pinnedWindowID != "" {
			// Preserve the pin so the replayed dance still targets the window
			// that received the theme hint, not whatever is active at replay.
			s.pendingResizeThemeWindowID = pinnedWindowID
		}
		s.mu.Unlock()
		return
	}
	hadPendingResize :=
		s.pendingResizeWidth > 0 && s.pendingResizeHeight > 0
	s.pendingResizeWidth = 0
	s.pendingResizeHeight = 0
	s.pendingResizeRedraw = false
	s.pendingResizeSyntheticRedraw = false
	s.pendingResizeThemeWindowID = ""
	dimensionsChanged :=
		s.width != width ||
			s.height != height ||
			s.publishedWidth != width ||
			s.publishedHeight != height
	sizeChanged := dimensionsChanged || hadPendingResize
	s.width = width
	s.height = height
	// Publish the canonical grid on every resize, not only when the server
	// believes it changed. Clipping clients size their terminal buffer solely
	// from this sequence, so a single missed or dropped publish would otherwise
	// leave a client rendering the wrong grid for the rest of the session with
	// no way to ask for a correction.
	if serializeViewport {
		s.enqueueAttachViewportResizeLocked(width, height)
	}
	s.publishedWidth = width
	s.publishedHeight = height
	s.resizeWindowLocked(window, width, height)
	if window != nil &&
		!window.closed &&
		(window.usesForegroundRedrawReplayLocked() ||
			(syntheticRedraw && window.supportsForegroundRedrawLocked())) &&
		(forceRedraw || sizeChanged) {
		// Genuine viewport changes rely on the real PTY resize and forward their
		// reflow immediately. Restore/theme redraws always need the synthetic
		// width-1 dance, while a same-size settle redraw only needs it on
		// platforms such as Windows that cannot explicitly signal a foreground
		// resize after ResizePseudoConsole ignores an unchanged size.
		//
		// The intermediate frame is hidden from attach clients by the
		// synchronized redraw transaction in resumePausedAttachForwarding.
		if shouldSimulateForegroundRedraw(
			forceRedraw,
			syntheticRedraw,
			dimensionsChanged,
			supportsExplicitForegroundResizeSignal,
		) {
			s.pauseAttachForwardingForRedrawLocked(window, width, height)
			simulateForegroundResize(window, width, height)
		}
		attach = s.attachConn
		modeReplay = window.modeReplayForAttachedTerminalLocked()
		foregroundProcessGroup = window.foregroundProcessGroupLocked()
		shouldSignal = true
	}
	s.mu.Unlock()
	if serializeViewport {
		if attach != nil {
			s.writeAllAttachesLocked(modeReplay)
		}
	} else {
		s.writeAttach(modeReplay)
	}
	if shouldSignal {
		signalForegroundResize(foregroundProcessGroup)
	}
}

func (s *muxServer) refreshPendingViewportResize() {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	s.mu.Lock()
	width := s.pendingResizeWidth
	height := s.pendingResizeHeight
	forceRedraw := s.pendingResizeRedraw
	syntheticRedraw := s.pendingResizeSyntheticRedraw
	themeWindowID := s.pendingResizeThemeWindowID
	s.mu.Unlock()
	if width <= 0 || height <= 0 {
		return
	}
	s.resizeWithRedraw(width, height, forceRedraw, syntheticRedraw, themeWindowID)
}

func (s *muxServer) resizeActiveLocked(width int, height int) {
	window := s.windowByIDLocked(s.activeID)
	s.resizeWindowLocked(window, width, height)
}

func (s *muxServer) resizeOrchestratorWindow(
	windowID string,
	width int,
	height int,
) (*windowSnapshot, error) {
	s.resizeMu.Lock()
	defer s.resizeMu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()

	targetID := strings.TrimSpace(windowID)
	hasClients := len(s.attachClients) > 0
	if hasClients {
		if targetID == "" || targetID == s.activeID {
			return nil, errors.New("cannot resize the active window while an interactive client is attached; resize a detached workspace or background window instead")
		}
		window := s.windowByIDLocked(targetID)
		if window == nil || window.closed {
			return nil, fmt.Errorf("window %q not found", targetID)
		}
		if window.nativeAcpBridgeID != "" {
			return nil, fmt.Errorf("window %q is a native ACP chat and has no terminal grid to resize", targetID)
		}
		s.resizeWindowLocked(window, width, height)
		snap := s.snapshotLocked(window)
		return &snap, nil
	}

	if targetID != "" {
		window := s.windowByIDLocked(targetID)
		if window == nil || window.closed {
			return nil, fmt.Errorf("window %q not found", targetID)
		}
		if window.nativeAcpBridgeID != "" {
			return nil, fmt.Errorf("window %q is a native ACP chat and has no terminal grid to resize", targetID)
		}
		if targetID == s.activeID {
			s.width = width
			s.height = height
			s.publishedWidth = width
			s.publishedHeight = height
		}
		s.resizeWindowLocked(window, width, height)
		snap := s.snapshotLocked(window)
		return &snap, nil
	}

	s.width = width
	s.height = height
	s.publishedWidth = width
	s.publishedHeight = height
	var activeSnap *windowSnapshot
	for _, window := range s.windows {
		if window == nil || window.closed || window.nativeAcpBridgeID != "" {
			continue
		}
		s.resizeWindowLocked(window, width, height)
		if window.id == s.activeID {
			snap := s.snapshotLocked(window)
			activeSnap = &snap
		}
	}
	return activeSnap, nil
}

func (s *muxServer) resizeWindowLocked(window *muxWindow, width int, height int) {
	s.refreshCellPixelSizeLocked()
	if window == nil || window.closed || window.pty == nil {
		return
	}
	if window.retainsConPtyNormalScreenLocked() && window.ptySizeIs(width, height) {
		return
	}
	window.resizePty(width, height)
	window.recordScreenGeometryLocked(width, height)
}

// recordScreenGeometryLocked adopts a geometry for the screen model once the
// PTY confirmed it, so a rejected resize never lays the model out for a size
// the foreground app never saw.
func (w *muxWindow) recordScreenGeometryLocked(width int, height int) {
	if w == nil || !w.ptySizeIs(width, height) {
		return
	}
	w.screenWidth, w.screenHeight = width, height
}

// writeAttachReplayAndResizeLocked delivers the replay, then the Kitty image
// follow-up as a second write behind it, so the images the replay left out
// never enlarge the payload a client parses before it is ready. The follow-up
// only reaches a client the replay itself was queued to.
func (s *muxServer) writeAttachReplayAndResizeLocked(
	conn net.Conn,
	replay []byte,
	imageFollowUp []byte,
	window *muxWindow,
) bool {
	if s.writeAttachLocked(conn, replay) {
		s.writeAttachOptionalLocked(conn, imageFollowUp)
	}
	return s.simulateForegroundResizeIfAttached(conn, window)
}

func (s *muxServer) broadcastAttachReplayAndResizeLocked(
	replay []byte,
	imageFollowUp []byte,
	window *muxWindow,
) bool {
	if s.deferAttachReplayForRedrawLocked(replay, imageFollowUp, window) {
		return true
	}
	s.writeAllAttachesLocked(replay)
	s.writeAllAttachesOptionalLocked(imageFollowUp)
	return s.simulateForegroundResizeIfAnyAttached(window)
}

func (s *muxServer) deferAttachReplayForRedrawLocked(
	replay []byte,
	imageFollowUp []byte,
	window *muxWindow,
) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.attachCountLocked() == 0 ||
		window == nil ||
		window.closed ||
		!window.usesForegroundRedrawReplayLocked() {
		return false
	}
	if _, _, ok := foregroundRedrawTemporarySize(
		s.publishedWidth,
		s.publishedHeight,
	); !ok {
		return false
	}
	// Foreground-redraw panes repaint in response to the synthetic resize. Keep
	// the reset replay with that repaint so attach clients never paint the
	// intermediate cleared/stale frame.
	s.pauseAttachForwardingForRedrawLocked(
		window,
		s.publishedWidth,
		s.publishedHeight,
	)
	window.redrawForwardingReplay = append(
		window.redrawForwardingReplay[:0],
		replay...,
	)
	// Nothing is written yet, so there is no synchronous payload for the image
	// follow-up to grow: it rides behind the replay in the same deferred buffer
	// and reaches the client with the repaint. When that repaint is replaced by
	// a frame rendered from the screen model, this buffer is dropped with it and
	// the rendered frame carries its own placeholder images instead.
	if len(imageFollowUp) > 0 &&
		len(window.redrawForwardingReplay)+len(imageFollowUp) <=
			attachWriteQueueLimitBytes/2 {
		// The deferred replay and the repaint go out as one write, so keep the
		// same headroom enqueueOptional would; a skipped follow-up is recovered
		// by the client's placeholder-driven image request.
		window.redrawForwardingReplay = append(
			window.redrawForwardingReplay,
			imageFollowUp...,
		)
	}
	deliverForegroundGeometry(window, s.publishedWidth, s.publishedHeight)
	return true
}

func (s *muxServer) simulateForegroundResizeLocked(window *muxWindow) bool {
	if window == nil || window.closed || window.retainsConPtyNormalScreenLocked() {
		return false
	}
	s.pauseAttachForwardingForRedrawLocked(
		window,
		s.publishedWidth,
		s.publishedHeight,
	)
	deliverForegroundGeometry(window, s.publishedWidth, s.publishedHeight)
	return true
}

func (s *muxServer) simulateForegroundResizeIfAttached(
	conn net.Conn,
	window *muxWindow,
) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.isAttachConnectionLocked(conn) && s.simulateForegroundResizeLocked(window)
}

func (s *muxServer) simulateForegroundResizeIfAnyAttached(window *muxWindow) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.attachCountLocked() > 0 && s.simulateForegroundResizeLocked(window)
}

func (s *muxServer) pauseAttachForwardingForRedrawLocked(
	window *muxWindow,
	width int,
	height int,
) {
	if window == nil ||
		window.closed ||
		s.attachCountLocked() == 0 ||
		!window.supportsForegroundRedrawLocked() {
		return
	}
	if _, _, ok := foregroundRedrawTemporarySize(width, height); !ok {
		return
	}
	preservedQueries := append(
		[]byte(nil),
		window.redrawForwardingQueryBuffer...,
	)
	preservedPrimary := window.redrawForwardingPrimaryConn
	window.redrawForwardingBuffer = append(
		window.redrawForwardingBuffer[:0],
		preservedQueries...,
	)
	window.redrawForwardingFailoverBuffer = append(
		window.redrawForwardingFailoverBuffer[:0],
		preservedQueries...,
	)
	window.redrawForwardingSecondaryBuffer = nil
	window.redrawForwardingStartParser = terminalOutputParserSnapshot{
		state:         window.terminalOutputState,
		bytes:         window.terminalOutputBytes,
		utf8Remaining: window.terminalOutputUtf8Remaining,
	}
	window.redrawForwardingQueryBuffer = append(
		window.redrawForwardingQueryBuffer[:0],
		preservedQueries...,
	)
	if len(preservedQueries) > 0 &&
		s.isAttachConnectionLocked(preservedPrimary) {
		window.redrawForwardingPrimaryConn = preservedPrimary
	} else {
		window.redrawForwardingPrimaryConn = s.attachConn
	}
	window.redrawForwardingPrimaryNeedsFailover =
		len(preservedQueries) > 0 &&
			!s.isAttachConnectionLocked(preservedPrimary)
	window.redrawForwardingOverflowed = false
	window.redrawForwardingReplacesScreen = false
	window.redrawForwardingHasVisible = false
	// Snapshot the pre-resize screen for every redraw pause, not just
	// deferred window-switch replays: restore and theme redraws start the
	// same transaction directly and hit the same coalesced-SIGWINCH failure.
	// The clone is the whole snapshot; the frame bytes are rendered from it
	// only if the resume actually needs the fallback, which the common
	// (child repainted) case never does. Only a screen with visible content
	// is worth retaining: a snapshot taken in the instant after the child
	// cleared but before it repainted would hand the user exactly the
	// emptiness this fallback exists to avoid. A frame that paints only a
	// background color counts as visible: it is the picture the user saw.
	// A pause restarted while another is in flight likewise keeps the
	// original snapshot when the first (empty) redraw already cleared the
	// screen.
	//
	// After MonkeyMux answered a cursor query from the model during the pause
	// being restarted, the restart drops held bytes that answer depended on,
	// so the snapshot must be the model as it is now, even an empty one: the
	// program has been told its cursor.
	if screen := window.screenLocked(); screen.HasVisibleContent() ||
		window.redrawForwardingAnsweredCursor {
		window.redrawForwardingFallbackScreen = screen.Clone()
	} else if !window.redrawForwardingPaused {
		window.redrawForwardingFallbackScreen = nil
	}
	if !window.redrawForwardingPaused {
		window.redrawForwardingStartKittySeq = kittyImageStoreSeq.Load()
	}
	window.redrawForwardingPaused = true
	window.redrawForwardingGeneration += 1
	windowID := window.id
	generation := window.redrawForwardingGeneration
	time.AfterFunc(foregroundRedrawForwardingPause, func() {
		s.resumePausedAttachForwarding(windowID, generation)
	})
}

func trimForegroundRedrawBuffer(data []byte, preservedPrefix []byte) []byte {
	if len(data) <= foregroundRedrawBufferLimitBytes {
		return data
	}
	body := data
	prefix := []byte(nil)
	if len(preservedPrefix) > 0 && bytes.HasPrefix(body, preservedPrefix) {
		prefix = preservedPrefix
		body = body[len(preservedPrefix):]
	}
	if len(body) <= foregroundRedrawBufferLimitBytes {
		return data
	}
	start := len(body) - foregroundRedrawBufferLimitBytes
	start = advanceReplayStartToTerminalGround(
		body,
		start,
		terminalOutputParserSnapshot{},
	)
	if start >= len(body) {
		return append([]byte(nil), prefix...)
	}
	// Prefer a natural terminal/text boundary near the size cut so the reset
	// replay is followed by a complete control sequence or line.
	scanEnd := start + 2048
	if scanEnd > len(body) {
		scanEnd = len(body)
	}
	for index := start; index < scanEnd; index++ {
		switch body[index] {
		case '\x1b', '\n', '\r':
			start = index
			index = scanEnd
		}
	}
	result := make([]byte, 0, len(prefix)+len(body)-start)
	result = append(result, prefix...)
	result = append(result, body[start:]...)
	return result
}

func (s *muxServer) resumePausedAttachForwarding(
	windowID string,
	generation int,
) {
	var replay []byte
	var buffered []byte
	var failoverBuffered []byte
	var secondaryBuffered []byte
	var queryData []byte
	var primary net.Conn
	var primaryNeedsFailover bool
	var clients []*attachClient
	var refreshPendingFocus bool
	var refreshPendingResize bool
	s.attachMu.Lock()
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil ||
		window.closed ||
		!window.redrawForwardingPaused ||
		window.redrawForwardingGeneration != generation {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return
	}
	replay = window.redrawForwardingReplay
	clipboard := window.redrawForwardingClipboard
	buffered = window.redrawForwardingBuffer
	failoverBuffered = window.redrawForwardingFailoverBuffer
	secondaryBuffered = window.redrawForwardingSecondaryBuffer
	queryData = window.redrawForwardingQueryBuffer
	primary = window.redrawForwardingPrimaryConn
	if !s.isAttachConnectionLocked(primary) {
		primary = s.attachConn
		primaryNeedsFailover = true
	}
	primaryNeedsFailover =
		primaryNeedsFailover || window.redrawForwardingPrimaryNeedsFailover
	// Inspect the complete redraw before bounding it: its initial clear may
	// be outside the retained tail of a long transcript repaint.
	replacesScreen := window.redrawForwardingReplacesScreen ||
		terminalOutputReplacesScreen(secondaryBuffered, window.redrawForwardingStartParser)
	// A long normal-buffer agent such as Pi can repaint its entire transcript
	// on SIGWINCH. The reset replay already establishes a clean terminal frame,
	// so retain only a parser-safe tail of that redraw instead of sending many
	// megabytes to a mobile client. Preserve terminal-query prefixes verbatim.
	visibleRedraw := window.redrawForwardingHasVisible ||
		terminalOutputHasVisibleContent(secondaryBuffered)
	endedAtGround := window.terminalOutputIsGroundLocked()
	startUtf8Remaining := window.redrawForwardingStartParser.utf8Remaining
	uploadedKittyDuringPause := false
	for _, id := range window.kittyImageOrder {
		if window.kittyImageSeq[id] > window.redrawForwardingStartKittySeq {
			uploadedKittyDuringPause = true
			break
		}
	}
	// Account for the prepended replay when deciding whether an in-progress
	// Kitty upload fits safely inside the client write queue (keeping
	// foregroundRedrawBufferLimitBytes of headroom below attachWriteQueueLimitBytes).
	kittyRedrawFitsQueue := func() bool {
		const maxAllowed = attachWriteQueueLimitBytes - foregroundRedrawBufferLimitBytes
		return len(replay)+len(buffered) <= maxAllowed &&
			len(replay)+len(failoverBuffered) <= maxAllowed &&
			len(replay)+len(secondaryBuffered) <= maxAllowed
	}
	pendingKitty := len(window.kittyGraphicsPending) > 0 && kittyRedrawFitsQueue()
	hasRedrawContent := visibleRedraw || pendingKitty || uploadedKittyDuringPause
	paintedFromScreen := false
	if len(replay) > 0 && endedAtGround {
		// If a chunked Kitty transmission is still in flight when the redraw
		// pause ends, replacing buffered with a screen-model frame or trimming
		// its head discards the opening m=1 chunks so later chunks arrive
		// orphaned and the image never displays. Keep the upload intact while
		// the combined replay and redraw stay safely within the client queue.
		oversized := !pendingKitty &&
			(window.redrawForwardingOverflowed ||
				len(buffered) > foregroundRedrawBufferLimitBytes ||
				len(failoverBuffered) > foregroundRedrawBufferLimitBytes ||
				len(secondaryBuffered) > foregroundRedrawBufferLimitBytes)
		// Only elide images from a shared fallback frame using the selecting
		// client's cache when that unchanged primary is the sole recipient; if
		// another attachment joined or primary failed over during the pause,
		// keep the shared fallback frame cache-independent.
		fallbackClientHas := window.redrawForwardingClientHas
		if len(s.attachClients) > 1 ||
			window.redrawForwardingPrimaryNeedsFailover ||
			s.attachConn != window.redrawForwardingPrimaryConn {
			fallbackClientHas = nil
		}
		if oversized &&
			(window.screenLocked().HasVisibleContent() || uploadedKittyDuringPause) {
			// Cutting the head off a long repaint loses the top of the frame.
			// The screen model has already absorbed the whole redraw, so paint
			// its picture (along with any store-only Kitty uploads completed
			// during this pause) instead of a bounded tail of the bytes.
			frame := s.foregroundHistoryFallbackReplayForClientLocked(
				window,
				window.screenLocked(),
				fallbackClientHas,
			)
			replay = nil
			buffered = append(append([]byte(nil), frame...), queryData...)
			failoverBuffered = append(append([]byte(nil), frame...), queryData...)
			secondaryBuffered = append([]byte(nil), frame...)
			paintedFromScreen = true
		} else if !pendingKitty {
			buffered = trimForegroundRedrawBuffer(buffered, queryData)
			failoverBuffered = trimForegroundRedrawBuffer(failoverBuffered, queryData)
			secondaryBuffered = trimForegroundRedrawBuffer(secondaryBuffered, nil)
		}
	}
	fallbackClientHas := window.redrawForwardingClientHas
	if len(s.attachClients) > 1 ||
		window.redrawForwardingPrimaryNeedsFailover ||
		s.attachConn != window.redrawForwardingPrimaryConn {
		fallbackClientHas = nil
	}
	// A cursor report MonkeyMux gave during the pause came from the screen
	// model, and the program has placed its output by it. A redraw that
	// paints nothing would be replaced by the fallback snapshot below, which
	// predates the bytes the report depended on, so paint the model as it is
	// now, whose cursor is the one reported. A visible redraw is applied over
	// the snapshot and reaches the same cursor.
	if !paintedFromScreen && window.redrawForwardingAnsweredCursor &&
		window.terminalOutputIsGroundLocked() && !hasRedrawContent {
		frame := s.foregroundHistoryFallbackReplayForClientLocked(
			window,
			window.screenLocked(),
			fallbackClientHas,
		)
		replay = nil
		buffered = append(append([]byte(nil), frame...), queryData...)
		failoverBuffered = append(append([]byte(nil), frame...), queryData...)
		secondaryBuffered = append([]byte(nil), frame...)
		paintedFromScreen = true
	}
	// Substituting the fallback discards the buffered redraw, so it is only
	// safe once that redraw has ended on a sequence boundary. Resuming mid
	// escape sequence would drop the head of a sequence whose tail is still to
	// come and corrupt the client, so leave those redraws to forward normally.
	if !paintedFromScreen && window.terminalOutputIsGroundLocked() &&
		(!hasRedrawContent || !replacesScreen) {
		// Some TUIs coalesce the temporary and restored SIGWINCH notifications
		// and emit either nothing or an incremental update. The normal
		// foreground replay clears the client, so the update needs its base
		// frame restored first. Paint the retained history and any delta inside
		// one synchronized transaction so the user sees a complete frame.
		// The pause retained the screen only when it had something to paint,
		// so an escape-only snapshot (a clear the child had just emitted) never
		// substitutes for the redraw.
		var fallbackReplay []byte
		if window.redrawForwardingFallbackScreen != nil {
			fallbackReplay = s.foregroundHistoryFallbackReplayForClientLocked(
				window,
				window.redrawForwardingFallbackScreen,
				fallbackClientHas,
			)
		}
		if len(fallbackReplay) > 0 {
			if hasRedrawContent {
				// A normal TUI update (for example a spinner tick) can arrive
				// while the child coalesces both resize notifications. It relies
				// on the pre-resize frame. Restore that frame before applying the
				// delta instead of accepting any visible text as a full repaint.
				replay = nil
				if window.redrawForwardingStartParser.isGround() {
					buffered = append(append([]byte(nil), fallbackReplay...), buffered...)
					failoverBuffered = append(append([]byte(nil), fallbackReplay...), failoverBuffered...)
					secondaryBuffered = append(append([]byte(nil), fallbackReplay...), secondaryBuffered...)
				} else {
					// Finish the sequence that began in the retained history before
					// appending replay's parser reset. Otherwise its continuation can
					// become text or a control command in the restored frame.
					// The secondary buffer holds the child's output without the
					// query bytes routed to the primary, so it is the continuation
					// to finish the frame with; the queries are re-attached to the
					// primary and failover deliveries exactly as the other branches
					// do, so the response wait still has something to wait for.
					screen := window.redrawForwardingFallbackScreen.Clone()
					screen.Write(secondaryBuffered)
					frame := s.foregroundHistoryFallbackReplayForClientLocked(window, screen, fallbackClientHas)
					buffered = append(append([]byte(nil), frame...), queryData...)
					failoverBuffered = append(append([]byte(nil), frame...), queryData...)
					secondaryBuffered = append([]byte(nil), frame...)
				}
			} else {
				replay = nil
				buffered = append(
					append([]byte(nil), fallbackReplay...),
					queryData...,
				)
				failoverBuffered = append(
					append([]byte(nil), fallbackReplay...),
					queryData...,
				)
				secondaryBuffered = append([]byte(nil), fallbackReplay...)
			}
		}
	}
	// The clipboard packets were held apart from the redraw, so they reach
	// the client that takes the primary output whatever replaced or trimmed
	// the redraw. They go first, where the pause began.
	if len(clipboard.packets) > 0 {
		buffered = append(append([]byte(nil), clipboard.packets...), buffered...)
		failoverBuffered = append(append([]byte(nil), clipboard.packets...), failoverBuffered...)
	}
	window.releaseRedrawForwardingStateLocked()
	refreshPendingFocus = s.pendingFocusRefreshConn != nil &&
		s.pendingFocusRefreshConn == s.attachConn &&
		len(window.secondaryQueryCarry) == 0 &&
		window.queryUtf8Remaining == 0 &&
		window.terminalOutputIsGroundLocked()
	refreshPendingResize =
		s.pendingResizeWidth > 0 &&
			s.pendingResizeHeight > 0 &&
			terminalViewportTransitionSafe(window)
	// A client may have opened a chat while the redraw was buffered.
	// It still gets the frame, but cannot answer queries or clipboard requests.
	var pausedClients []*attachClient
	if s.activeID == windowID {
		clients = make([]*attachClient, 0, len(s.attachClients))
		for _, client := range s.attachClients {
			if (len(queryData) > 0 || len(clipboard.packets) > 0) && s.hiddenClientIDs[client.id].paused {
				pausedClients = append(pausedClients, client)
				continue
			}
			clients = append(clients, client)
		}
	}
	s.mu.Unlock()
	formatOutput := func(prefix []byte, data []byte) []byte {
		if !endedAtGround {
			return wrapSynchronizedTerminalOutputBeforeIncompleteSequence(
				prefix,
				data,
				startUtf8Remaining,
			)
		}
		return wrapSynchronizedTerminalOutput(prefix, data)
	}
	primaryOutput := formatOutput(replay, buffered)
	failoverOutput := formatOutput(replay, failoverBuffered)
	secondaryOutput := formatOutput(replay, secondaryBuffered)
	for _, client := range pausedClients {
		client.enqueue(secondaryOutput, false)
	}
	var primaryClient *attachClient
	for _, client := range clients {
		if client.conn == primary {
			primaryClient = client
			break
		}
	}
	initialOutput := primaryOutput
	if primaryNeedsFailover {
		initialOutput = failoverOutput
	}
	slices.SortFunc(clients, compareAttachClientFocus)
	s.deliverWithQueryFallback(
		windowID,
		primaryClient,
		initialOutput,
		clients,
		queryData,
		clipboard.tags,
		func(*attachClient) ([]byte, []byte) {
			return failoverOutput, secondaryOutput
		},
	)
	if refreshPendingFocus || refreshPendingResize {
		go s.refreshPendingClientViewport(
			refreshPendingFocus,
			refreshPendingResize,
		)
	}
}

func (w *muxWindow) foregroundProcessGroupLocked() int {
	pgrp := foregroundProcessGroupForWindow(w)
	if pgrp <= 0 {
		return 0
	}
	w.foregroundPid = pgrp
	if w.mouseTrackingProcessID > 0 && w.mouseTrackingProcessID != pgrp {
		w.wheelGovernor.reset(nil)
	}
	return pgrp
}

func (w *muxWindow) modeReplayForAttachedTerminalLocked() []byte {
	if w == nil || w.closed {
		return nil
	}
	modes := terminalModePostReplaySequence(w)
	cursor := cursorVisibilityReplaySequence(w.cursorVisibleForReplayLocked())
	replay := make([]byte, 0, len(modes)+len(cursor))
	replay = append(replay, modes...)
	replay = append(replay, cursor...)
	return replay
}

// activeReplayWithImageFollowUpLocked returns the active window's reattach
// replay plus the separate store-only Kitty transmissions to enqueue behind it.
func (s *muxServer) activeReplayWithImageFollowUpLocked() ([]byte, []byte) {
	window := s.windowByIDLocked(s.activeID)
	if window == nil || window.closed {
		return nil, nil
	}
	return s.replayBytesWithImageFollowUpLocked(window, nil)
}

// replayBytesWithImageFollowUpLocked returns the reattach replay plus the
// store-only Kitty transmissions that belong *after* it, as a separate write.
//
// The synchronous replay is deliberately capped at maxReplayedKittyImages /
// maxReplayedKittyImageBytes so a phone can parse it before SSH and terminal
// readiness deadlines, and the replay bytes here are exactly what they were
// before the follow-up existed. That cap left every other image a
// foreground-redraw app repaints blank until the client noticed the orphaned
// placeholder cells and asked for them back, which costs a request debounce
// plus a round trip. The follow-up carries precisely the images the window's
// placeholder cells still reference and the replay did not already transmit,
// bounded by the repair budget the replay has not spent, so the image bytes in
// flight right after an attach or switch stay within maxKittyImageRepairBytes.
func (s *muxServer) replayBytesWithImageFollowUpLocked(
	window *muxWindow,
	clientHas map[string]uint32,
) ([]byte, []byte) {
	replay, followUp := s.replayBytesWithImagesLocked(window, clientHas)
	// Kept virtual and relative placements go last, after every image they
	// show and the frame whose placeholder cells position them.
	return replay, append(followUp, window.kittyPlacementReplayLocked()...)
}

func (s *muxServer) replayBytesWithImagesLocked(
	window *muxWindow,
	clientHas map[string]uint32,
) ([]byte, []byte) {
	history, historyStart := window.historyTailWithParserLocked()
	if window.retainsConPtyNormalScreenLocked() {
		// Keep the full bounded screen history: differential updates may leave
		// the composer untouched beyond the short shell scrollback limit.
		start := advanceReplayStartToTerminalGround(history, 0, historyStart)
		mode := window.graphemeModeBeforeHistoryLocked(
			window.screenLocked().Written() - int64(len(history)-start),
		)
		history = stripTerminalQueriesFromReplay(history[start:])
		history = window.withheldAttachOscSuffixTrimmedLocked(history)
		images, replayed := window.kittyImageReplaySelectionLocked(clientHas)
		var replayHistory []byte
		if window.screenLocked().KittyPlacedImages() {
			// Its output places its images again, as a shell's does.
			replayHistory = append(replayHistory, kittyVisiblePlacementsDelete...)
		}
		replayHistory = append(append(append(replayHistory, images...), mode...), history...)
		return wrapSynchronizedTerminalOutput(
				nil,
				buildWindowReplay(window, nil, replayHistory, s.keyboardModesUsed),
			),
			// The raw history tail is bounded, so a transmission it once
			// carried can have been evicted while its placeholder cells
			// survive; ids the tail still transmits are excluded by scanning.
			window.kittyPlaceholderImageFollowUpLocked(
				replayed,
				history,
				clientHas,
				maxKittyImageRepairBytes-len(images),
			)
	}
	if window.usesForegroundRedrawReplayLocked() {
		// The foreground app redraws its own cells on reattach (driven by a
		// resize), so we must not replay the visible history or it would draw
		// twice. We do, however, replay any retained Kitty graphics image
		// transmissions: placeholder-protocol clients (e.g. Copilot CLI)
		// transmit an image once and then only re-emit the placeholder cells,
		// so without restoring the image bytes the redrawn placeholders would
		// have nothing to composite and render blank. The retained transmissions
		// survive eviction from the rolling visible history and are store-only
		// (a=T downgraded to a=t) so they produce no visible output themselves.
		images, replayed := window.kittyImageReplaySelectionLocked(clientHas)
		// The images the main screen behind an alternate-screen application
		// places again have to reach it before its frame, inside the replay,
		// so they share what the replay may carry.
		mainScreen, mainImages := window.mainScreenReplayLocked(
			maxReplayedKittyImageBytes - len(images),
		)
		return buildWindowReplay(window, mainScreen, images, s.keyboardModesUsed),
			window.kittyPlaceholderImageFollowUpLocked(
				replayed,
				nil,
				clientHas,
				maxKittyImageRepairBytes-len(images)-mainImages,
			)
	}
	history, images := window.shellReplayHistoryLocked(history, historyStart, clientHas)
	history = stripTerminalQueriesFromReplay(history)
	history = window.withheldAttachOscSuffixTrimmedLocked(history)
	// The replayed tail is cut to windowReplayLimitBytes, which can drop a
	// transmission whose placeholder cells are still inside the tail. Ids the
	// tail still transmits are excluded, so this is a no-op for the ordinary
	// shell window that replays its images intact.
	return buildWindowReplay(window, nil, history, s.keyboardModesUsed),
		window.kittyPlaceholderImageFollowUpLocked(
			nil,
			history,
			clientHas,
			maxKittyImageRepairBytes-images,
		)
}

// shellReplayHistoryLocked returns the output a shell window's replay
// paints from retained, the output the window keeps, which began in the
// parser state retainedState, and how many bytes it adds for images. It is
// the end of the output (trimReplayHistoryForAttachWithParser), unless that
// end cuts off a command that placed an image (KittyCutCommand), such as a
// transmission whose first chunks it leaves out. The replay then starts
// with that command, at the column it ran at: from the output while the
// output holds all of it, else made again from the retained image if that
// fits in maxReplayedKittyImageBytes. The image lands on the first row the
// replay paints, and the cursor moves past it as before, so the output that
// followed it stays below it. The images that display commands in the
// replay show without the replay sending them go first, within the same
// budget, and the client's data of those it cannot send is deleted, so
// that their commands fail rather than show another window's image. Before
// all of it, the client's own placements go (kittyVisiblePlacementsDelete),
// once the window has placed any.
func (w *muxWindow) shellReplayHistoryLocked(
	retained []byte,
	retainedState terminalOutputParserSnapshot,
	clientHas map[string]uint32,
) ([]byte, int) {
	tail := trimReplayHistoryForAttachWithParser(retained, retainedState)
	from := len(retained) - len(tail)
	screen := w.screenLocked()
	end := screen.Written()
	// The model read retained last, so an offset in what it read is this
	// far into retained.
	at := func(offset int64) int { return len(retained) - int(end-offset) }
	cut := end - int64(min(len(retained), windowReplayLimitBytes))
	var restore []byte
	images := 0
	// One at a column the model lost stays out rather than land elsewhere.
	if command, ok := screen.KittyCutCommand(cut, end-int64(len(tail))); ok && command.col >= 0 {
		column := appendVTCSICount(nil, command.col+1, 'G')
		if start := at(command.start); start >= 0 {
			images = from - start
			restore = column
			from = start
		} else if root := w.kittyCommandRootLocked(command); len(root) > 0 &&
			len(root) <= maxReplayedKittyImageBytes {
			images = len(root)
			restore = append(append(root, column...), command.place...)
			from = at(command.end)
		}
	}
	history := append(restore, retained[from:]...)
	// What the display commands in it show must be this window's image:
	// sent first, or else gone, so that the command fails.
	needed := w.kittyShownImagesLocked(history, clientHas, end-int64(len(retained)-from))
	var roots []string
	for _, image := range needed {
		if image.root != "" {
			roots = append(roots, image.root)
		}
	}
	shown, served := w.kittyImageTransmissionsOntoLocked(
		roots,
		maxReplayedKittyImages,
		maxReplayedKittyImageBytes-images,
		false,
	)
	var replay []byte
	if screen.KittyPlacedImages() {
		replay = append(replay, kittyVisiblePlacementsDelete...)
	}
	for _, image := range needed {
		if image.root == "" || !slices.Contains(served, image.root) {
			replay = image.appendDataDelete(replay)
		}
	}
	replay = append(replay, shown...)
	replay = append(replay, w.graphemeModeBeforeHistoryLocked(end-int64(len(retained)-from))...)
	return append(replay, history...), images + len(shown)
}

// graphemeModeBeforeHistoryLocked returns what a replay of the window's
// retained output from offset at of what the screen model read (Written)
// needs before that output so the client reads it in the grapheme
// clustering mode (2027) in force there, or nil when that is the mode
// terminalModePreReplaySequence leaves, the window's current one. Output a
// later switch followed would otherwise be laid out at the other mode's
// widths. terminalModePostReplaySequence sets the current mode again after.
func (w *muxWindow) graphemeModeBeforeHistoryLocked(at int64) []byte {
	current := true
	if enabled, ok := w.privateModes["2027"]; ok {
		current = enabled
	}
	if on := w.screenLocked().GraphemeClusterAt(at); on != current {
		return appendVTGraphemeMode(nil, on)
	}
	return nil
}

// kittyVisiblePlacementsDelete deletes the placements on the screen shown,
// keeping the images (a=d,d=a). A client reopened on a shell window, or a
// ConPTY one showing its normal screen, keeps its placements through the
// replay prefix's ED 2, and the replayed output places its images again:
// one sent by number or with no id gets a new id each time, and a display
// command without a placement id adds a placement, so the client's copy
// would stay beside the new one, pushed up the screen by the output. The
// replay places again every image within its reach
// (shellReplayHistoryLocked); one beyond it is left out, as it is when the
// app changes windows. The prefix's ED 3 has already taken the placements
// in the scrollback.
const kittyVisiblePlacementsDelete = "\x1b_Ga=d,d=a,q=2\x1b\\"

// kittyCommandRootLocked returns the retained image that a transmission
// which placed one sent, to send again store-only, or nil. Only the image
// whose transmission ended where the command did will do: the window may
// have sent another under its id or number since, on the alternate screen,
// whose store the client keeps apart, or too large to keep.
func (w *muxWindow) kittyCommandRootLocked(command vtKittyCommand) []byte {
	if !command.transmits {
		return nil
	}
	for id, end := range w.kittyImageEnd {
		if end != command.end || w.kittyImages[id] == nil {
			continue
		}
		root := append([]byte(nil), w.kittyImageRootReplayOnLocked(id, false)...)
		root = append(root, w.kittyImageNumberReplayLocked(id)...)
		return append(root, w.kittyImageAnimations[id]...)
	}
	return nil
}

// kittyAlternateScreenAt returns whether the client shows the alternate
// screen at an offset of history, a shell window's, which it replays from
// its main screen: also what a program cut off from the start of history
// wrote to its alternate screen. Setting mode 1047 or 1049 enters it, and
// resetting either leaves it, as RIS does. Ask for offsets in increasing
// order.
func kittyAlternateScreenAt(history []byte) func(offset int) bool {
	changes := kittyScreenModeChanges(history)
	for index := 0; ; {
		at := bytes.Index(history[index:], []byte("\x1bc"))
		if at < 0 {
			break
		}
		index += at + 2
		// RIS, at its final byte.
		changes = append(changes, kittyScreenModeChange{offset: index - 1})
	}
	slices.SortStableFunc(changes, func(a, b kittyScreenModeChange) int { return a.offset - b.offset })
	alternate, next := false, 0
	return func(offset int) bool {
		for ; next < len(changes) && changes[next].offset < offset; next++ {
			alternate = changes[next].set
		}
		return alternate
	}
}

// clientHolds reports whether clientHas, the images a client reports holding,
// has the image id with the signature token.
func clientHolds(clientHas map[string]uint32, id string, token uint32) bool {
	held, ok := clientHas[id]
	return ok && held == token
}

// kittyShownImageRootLocked returns the retained main-screen image to send
// for image, which a display command at the cursor or relative to a parent
// shows: for an id, the one kept under it; for a number, the one it named
// before replayedFrom, where the replayed output began in what the model
// read, since a later one may be another image. It is "" when none will do.
func (w *muxWindow) kittyShownImageRootLocked(image kittyShownImage, replayedFrom int64) string {
	root := image.id
	if root == "" {
		root = w.kittyImageNumberToID[image.number]
		if end, ok := w.kittyImageEnd[root]; !ok || end > replayedFrom {
			return ""
		}
	}
	if w.kittyImages[root] == nil || w.kittyTracking.rootAlt[root] {
		return ""
	}
	return root
}

// kittyShownImage is an image a display command in a replay shows without
// the replay sending it first: named by its id, or by its number (I=).
type kittyShownImage struct {
	id, number string
	// root is the retained image to send for it, "" when none will do.
	root string
}

// appendDataDelete deletes the client's data of the image, with its
// placements (a=d,d=I or d=N), so that a display command naming it fails
// rather than show an image another window sent under that id or number.
func (image kittyShownImage) appendDataDelete(out []byte) []byte {
	if image.id != "" {
		out = append(out, "\x1b_Ga=d,d=I,i="...)
		out = append(out, image.id...)
	} else {
		out = append(out, "\x1b_Ga=d,d=N,I="...)
		out = append(out, image.number...)
	}
	return append(out, ",q=2\x1b\\"...)
}

// kittyShownImagesLocked returns the images that display commands (a=p) in
// history show without history sending them first, which the client may
// not hold: another window may have sent a different image under the same
// id or number since. One clientHas reports the client holding is left
// out. Each comes with the retained image to send before history when a
// placement at the cursor or relative to a parent shows it
// (kittyShownImageRootLocked), whatever other commands show it and in
// whatever order. An image only virtual placements show gets none: the
// follow-up sends it and places them again
// (replayBytesWithImageFollowUpLocked). Only the commands that run on the
// main screen count (kittyAlternateScreenAt).
func (w *muxWindow) kittyShownImagesLocked(
	history []byte,
	clientHas map[string]uint32,
	replayedFrom int64,
) []kittyShownImage {
	events, _ := scanKittyTransmissions(history)
	alternate := kittyAlternateScreenAt(history)
	var sent []string
	var shown []kittyShownImage
	// shownAt is where each image is in shown: any later command showing it
	// counts too, whatever its kind.
	shownAt := map[string]int{}
	for _, event := range events {
		if alternate(event.offset) {
			continue
		}
		image := kittyShownImage{
			id:     kittyIDValue(event.control["i"]),
			number: kittyIDValue(event.control["I"]),
		}
		key := "i" + image.id
		if image.id == "" {
			key = "I" + image.number
		}
		at, known := shownAt[key]
		switch {
		case image.id == "" && image.number == "" || slices.Contains(sent, key):
		case !event.placement:
			if len(event.buf) > 0 && !event.animation {
				sent = append(sent, key)
			}
		case event.control["a"] != "p":
		case image.id != "" && clientHolds(clientHas, image.id, w.kittyImageToken[image.id]):
			sent = append(sent, key)
		case kittyNonZero(event.control["U"]):
			// The follow-up places a virtual placement again, after its image.
			if !known {
				shownAt[key] = len(shown)
				shown = append(shown, image)
			}
		case known && shown[at].root != "":
		default:
			image.root = w.kittyShownImageRootLocked(image, replayedFrom)
			if known {
				shown[at].root = image.root
			} else {
				shownAt[key] = len(shown)
				shown = append(shown, image)
			}
		}
	}
	return shown
}

// releaseRedrawForwardingStateLocked drops every buffer a redraw pause retains
// and marks the pause finished.
func (w *muxWindow) releaseRedrawForwardingStateLocked() {
	if w == nil {
		return
	}
	w.redrawForwardingPaused = false
	w.redrawForwardingReplay = nil
	w.redrawForwardingFallbackScreen = nil
	w.redrawForwardingBuffer = nil
	w.redrawForwardingFailoverBuffer = nil
	w.redrawForwardingSecondaryBuffer = nil
	w.redrawForwardingStartParser = terminalOutputParserSnapshot{}
	w.redrawForwardingQueryBuffer = nil
	w.redrawForwardingAnsweredCursor = false
	w.redrawForwardingStartKittySeq = 0
	w.redrawForwardingClientHas = nil
	w.redrawForwardingClipboard = kittyClipboardDelivery{}
	w.redrawForwardingPrimaryConn = nil
	w.redrawForwardingPrimaryNeedsFailover = false
	w.redrawForwardingOverflowed = false
	w.redrawForwardingReplacesScreen = false
	w.redrawForwardingHasVisible = false
}

const foregroundRedrawPauseHardLimitBytes = 2 * foregroundRedrawBufferLimitBytes

// capRedrawForwardingBuffersLocked bounds memory retained during a redraw
// pause when a pane floods output without an in-flight chunked Kitty upload.
// Before trimming, it preserves screen-replacement and visibility signals and
// marks redrawForwardingOverflowed so resumePausedAttachForwarding still falls
// back to the screen model.
func (w *muxWindow) capRedrawForwardingBuffersLocked() {
	if len(w.kittyGraphicsPending) > 0 {
		maxAllowed := attachWriteQueueLimitBytes - foregroundRedrawBufferLimitBytes - len(w.redrawForwardingReplay)
		if maxAllowed > foregroundRedrawPauseHardLimitBytes &&
			len(w.redrawForwardingBuffer) <= maxAllowed &&
			len(w.redrawForwardingFailoverBuffer) <= maxAllowed &&
			len(w.redrawForwardingSecondaryBuffer) <= maxAllowed {
			return
		}
	}
	if len(w.redrawForwardingBuffer) <= foregroundRedrawPauseHardLimitBytes &&
		len(w.redrawForwardingFailoverBuffer) <= foregroundRedrawPauseHardLimitBytes &&
		len(w.redrawForwardingSecondaryBuffer) <= foregroundRedrawPauseHardLimitBytes {
		return
	}
	if !w.redrawForwardingReplacesScreen &&
		terminalOutputReplacesScreen(w.redrawForwardingSecondaryBuffer, w.redrawForwardingStartParser) {
		w.redrawForwardingReplacesScreen = true
	}
	if !w.redrawForwardingHasVisible &&
		terminalOutputHasVisibleContent(w.redrawForwardingSecondaryBuffer) {
		w.redrawForwardingHasVisible = true
	}
	w.redrawForwardingOverflowed = true
	w.redrawForwardingBuffer = trimForegroundRedrawBuffer(w.redrawForwardingBuffer, w.redrawForwardingQueryBuffer)
	w.redrawForwardingFailoverBuffer = trimForegroundRedrawBuffer(w.redrawForwardingFailoverBuffer, w.redrawForwardingQueryBuffer)
	w.redrawForwardingSecondaryBuffer = trimForegroundRedrawBuffer(w.redrawForwardingSecondaryBuffer, nil)
	w.redrawForwardingStartParser = terminalOutputParserSnapshot{}
}

// foregroundHistoryFallbackReplayForClientLocked renders screen, the snapshot
// taken when the redraw pause began or the model as it is now, into a full
// replay. The frame is the screen's, but the surrounding mode, cursor, and
// retained-image state is read now, so state the window learned *during* the
// pause (a mode change, a new image upload) is carried into the fallback
// instead of being dropped with the discarded redraw.
func (s *muxServer) foregroundHistoryFallbackReplayForClientLocked(
	window *muxWindow,
	screen *terminalScreen,
	clientHas map[string]uint32,
) []byte {
	if window == nil || screen == nil {
		return nil
	}
	images, replayed := window.kittyImageReplaySelectionLocked(clientHas)
	// The frame is rendered from the screen model, which drops the APC image
	// transmissions, so every image its placeholder cells reference must travel
	// with it — not just the few most recently mutated ones — and so must the
	// images its direct placements show. Reserve the repair budget for visible
	// frame images first before spending any leftover headroom on unplaced
	// store-only uploads completed during an active redraw pause.
	frameImages, served := window.kittyFrameImageReplayLocked(
		replayed,
		clientHas,
		maxKittyImageRepairBytes-len(images),
		screen.KittyPlacementImageIDs(),
	)
	images = append(images, frameImages...)
	// A direct placement whose image did not fit is left out rather than
	// placed where the client may hold another window's image of that id.
	// The client's own copies of the rest go first, before the images.
	carried := kittyCarriedImages(replayed, served)
	if window.redrawForwardingPaused && screen == window.screenLocked() {
		var unplacedPauseIDs []string
		for _, id := range window.kittyImageOrder {
			if window.kittyImageSeq[id] > window.redrawForwardingStartKittySeq &&
				!carried(id) {
				unplacedPauseIDs = append(unplacedPauseIDs, id)
			}
		}
		if len(unplacedPauseIDs) > 0 && len(images) < maxKittyImageRepairBytes {
			pauseImages, _ := window.kittyFrameImageReplayLocked(
				replayed,
				clientHas,
				maxKittyImageRepairBytes-len(images),
				unplacedPauseIDs,
			)
			images = append(images, pauseImages...)
		}
	}
	var deletes []byte
	if !screen.AlternateScreenActive() {
		deletes = screen.KittyMainPlacementDeletes(carried)
	}
	frame := window.withheldAttachOscSuffixTrimmedLocked(screen.RenderFrameReplacing(carried))
	mainScreen, _ := window.mainScreenReplayLocked(maxKittyImageRepairBytes - len(images))
	placements := window.kittyPlacementReplayLocked()
	replayHistory := make([]byte, 0, len(deletes)+len(images)+len(frame)+len(placements))
	replayHistory = append(replayHistory, deletes...)
	replayHistory = append(replayHistory, images...)
	replayHistory = append(replayHistory, frame...)
	replayHistory = append(replayHistory, placements...)
	return buildWindowReplay(window, mainScreen, replayHistory, s.keyboardModesUsed)
}

// kittyCarriedImages reports whether a replay carries an image: one of the
// recency selection, replayed, or one of served.
func kittyCarriedImages(replayed map[string]struct{}, served []string) func(string) bool {
	return func(imageID string) bool {
		if _, ok := replayed[imageID]; ok {
			return true
		}
		return slices.Contains(served, imageID)
	}
}

// mainScreenReplayLocked paints the main screen an alternate-screen
// application hides, for buildWindowReplay to send before it enters the
// alternate screen again, and returns it with how many of its bytes are
// image data; it is nil while the main screen shows. Each screen keeps its
// own images on the client, so the images its direct placements show are
// sent store-only while it is the screen shown, as many as fit in budget,
// after deleting the client's own copies of their placements, as the
// fallback frame does (KittyMainPlacementDeletes); a placement whose image
// does not fit is left out. So is one whose image the
// window last transmitted on the alternate screen: the client keeps that data
// apart from the main screen's, and the main screen's store may hold another
// window's image under the same id, which a placement made again would show.
// Sending an image replaces every placement it had there, so the screen's
// kept placements follow.
func (w *muxWindow) mainScreenReplayLocked(budget int) ([]byte, int) {
	if !w.alternateScreenModeActiveLocked() {
		return nil, 0
	}
	screen := w.screenLocked()
	if !screen.AlternateScreenActive() {
		return nil, 0
	}
	want := screen.KittyPlacementImageIDsOn(false)
	var ids []string
	for _, id := range w.kittyImageOrder {
		if !slices.Contains(want, id) {
			continue
		}
		if alt, ok := w.kittyTracking.rootAlt[id]; ok && !alt {
			ids = append(ids, id)
		}
	}
	images, sent := w.kittyImageTransmissionsOntoLocked(ids, 0, budget, false)
	carried := kittyCarriedImages(nil, sent)
	out := screen.KittyMainPlacementDeletes(carried)
	out = append(out, images...)
	out = append(out, screen.RenderMainScreenReplacing(carried)...)
	if len(images) > 0 {
		out = append(out, w.kittyPlacementReplayOnLocked(false)...)
	}
	return out, len(images)
}

// buildWindowReplay is the replay that paints window on a client: history on
// the screen it shows, after mainScreen (mainScreenReplayLocked) when that is
// the alternate screen.
func buildWindowReplay(
	window *muxWindow,
	mainScreen []byte,
	history []byte,
	restoreKeyboardModes bool,
) []byte {
	// The replay prefix leaves the terminal on the main screen, where the
	// keyboard restore has to start.
	var keyboardModes []byte
	if restoreKeyboardModes {
		keyboardModes = window.keyboardModeReplayLocked()
	}
	title := terminalTitleReplaySequence(window)
	// The prefix cleared both screens. Behind an alternate-screen application
	// the main screen is repainted before the alternate screen is entered
	// again: the redraw or frame that follows paints only the alternate
	// screen, and the application's exit would otherwise return to a blank
	// main screen and lose the shell output and scrollback the model kept.
	preModes := terminalModePreReplaySequence(window)
	preHistoryClear := terminalPreHistoryClearSequence(window)
	postModes := terminalModePostReplaySequence(window)
	postParser := []byte(terminalParserResetSequence)
	postCharset := window.screenLocked().CharsetSequence()
	cursor := cursorVisibilityReplaySequence(window.cursorVisibleForReplayLocked())
	tag := windowReplayTag(window)
	replay := make(
		[]byte,
		0,
		len(tag)+len(activeWindowReplayPrefix)+len(keyboardModes)+len(title)+len(mainScreen)+
			len(preModes)+len(preHistoryClear)+len(history)+
			len(postParser)+len(postModes)+len(postCharset)+len(cursor),
	)
	replay = append(replay, tag...)
	replay = append(replay, activeWindowReplayPrefix...)
	replay = append(replay, keyboardModes...)
	replay = append(replay, title...)
	replay = append(replay, mainScreen...)
	replay = append(replay, preModes...)
	replay = append(replay, preHistoryClear...)
	replay = append(replay, history...)
	replay = append(replay, postParser...)
	replay = append(replay, postModes...)
	replay = append(replay, postCharset...)
	replay = append(replay, cursor...)
	return replay
}

// Explicit theme/restore redraws still repaint normal-screen console agents.
// Switching back to their retained screen does not require that repaint.
func (w *muxWindow) supportsForegroundRedrawLocked() bool {
	return w != nil && (w.alternateScreenModeActiveLocked() || w.foregroundAppOwnsScreenLocked())
}

// noteForegroundCommandLocked records the program the foreground process
// group runs. The same group running a different program has exec'd into it,
// so redraws seen before belong to the program it replaced: a shell that
// redrew its prompt and then exec'd a job that only prints lines must keep
// the raw replay.
func (w *muxWindow) noteForegroundCommandLocked(pgrp int, command string) {
	if pgrp > 0 && pgrp == w.foregroundCommandPid && pgrp == w.inPlaceRedrawPid &&
		shellProcessName(command) != shellProcessName(w.foregroundCommand) {
		w.inPlaceRedrawPid = 0
		w.lastInPlaceRedrawPgrpCheck = time.Time{}
	}
	w.foregroundCommand = command
	w.foregroundCommandPid = pgrp
	// exec can replace one agent with another without changing the group.
	if w.task.processGroup > 0 && pgrp > 0 && !w.task.belongsToTerminalLocked(w, pgrp) {
		w.task = windowTask{}
		w.taskInput = 0
	}
}

// foregroundAppOwnsScreenLocked reports whether a program other than the
// window's shell owns its normal screen: a recognized agent, or any other
// foreground program that has redrawn in place, moving the cursor back up
// over what it drew, as Hermes's prompt_toolkit UI, OpenClaw and other
// inline TUIs do. A tail of such a program's bytes replayed onto a cleared
// client paints only its latest deltas, so it is restored like an agent:
// asked to redraw, over a frame painted from the screen model. Output from a
// shell, or from a job that only prints lines, reads the same from any point,
// and its raw tail also carries the hyperlinks, command marks and images the
// model does not keep.
func (w *muxWindow) foregroundAppOwnsScreenLocked() bool {
	if w.agentToolLocked() != "" {
		return true
	}
	command := strings.TrimSpace(w.foregroundCommand)
	if command == "" || isShellCommandName(command) {
		return false
	}
	// The shell the window was started with, whatever $SHELL names it, owns
	// the screen while it is in the foreground itself.
	if w.interactiveShell && w.foregroundPid > 0 && w.foregroundPid == w.processID() &&
		shellProcessName(command) == shellProcessName(w.command) {
		return false
	}
	return w.foregroundPid > 0 && w.inPlaceRedrawPid == w.foregroundPid
}

func (w *muxWindow) usesForegroundRedrawReplayLocked() bool {
	if w == nil {
		return false
	}
	// ConPTY already maintains the normal screen and its retained VT output
	// can restore that screen without asking the application to repaint its
	// transcript. A temporary resize on every return makes normal-buffer TUIs
	// reflow/reinsert history, visibly scrolling the restored window again.
	return w.alternateScreenModeActiveLocked() ||
		(!w.retainsConPtyNormalScreenLocked() && w.foregroundAppOwnsScreenLocked())
}

func (w *muxWindow) retainsConPtyNormalScreenLocked() bool {
	return w != nil && w.win32InputMode && !w.alternateScreenModeActiveLocked()
}

func (w *muxWindow) alternateScreenModeActiveLocked() bool {
	return w.privateModes["1047"] || w.privateModes["1049"]
}

func (w *muxWindow) reportsMouseWheelLocked() bool {
	return w.mouseTrackingActiveLocked()
}

// reportsMouseWheelRawLocked reports whether any mouse-tracking mode is enabled
// in the window's tracked state, ignoring which process enabled it.
func (w *muxWindow) reportsMouseWheelRawLocked() bool {
	if w == nil {
		return false
	}
	return w.privateModes["1000"] ||
		w.privateModes["1002"] ||
		w.privateModes["1003"]
}

// mouseTrackingActiveLocked reports whether mouse-tracking should be considered
// active for the window's *current* foreground process. A TUI that enables
// mouse tracking and then exits (or is killed, e.g. when the app crashes
// mid-session) leaves the mode set in our tracked state, but the shell that
// returns to the foreground does not want mouse reports. Gating on the
// foreground PID — mirroring focus/theme mode handling — stops a plain shell
// prompt from being told it reports mouse wheel, which would otherwise turn
// touch-scrolls into SGR mouse-report spew.
func (w *muxWindow) mouseTrackingActiveLocked() bool {
	if !w.reportsMouseWheelRawLocked() {
		return false
	}
	activePid := w.activeForegroundPidLocked()
	return w.mouseTrackingProcessID <= 0 ||
		activePid <= 0 ||
		w.mouseTrackingProcessID == activePid
}

func copyPrivateModes(privateModes map[string]bool) map[string]bool {
	if len(privateModes) == 0 {
		return nil
	}
	copied := make(map[string]bool, len(privateModes))
	for mode, enabled := range privateModes {
		if _, ok := trackedPrivateModes[mode]; ok {
			copied[mode] = enabled
		}
	}
	if len(copied) == 0 {
		return nil
	}
	return copied
}

// privateModesForRestore keeps display-only state needed to replay retained
// shell history, but drops every process-owned input/query mode. A restore
// starts a fresh process, which re-enables the modes it needs. Carrying DEC 2031
// forward caused theme refreshes to write CSI ?997 replies into the replacement
// shell, where they appeared as literal ^[[?997;1n text; stale mouse, focus,
// paste, cursor-key, and alternate-scroll modes can corrupt input similarly.
func privateModesForRestore(privateModes map[string]bool) map[string]bool {
	copied := copyPrivateModes(privateModes)
	if copied == nil {
		return nil
	}
	for _, mode := range []string{
		"1", "1000", "1002", "1003", "1004", "1006", "1007", "2004", "2031",
		"67", "5522",
	} {
		delete(copied, mode)
	}
	if len(copied) == 0 {
		return nil
	}
	return copied
}

func terminalTitleReplaySequence(window *muxWindow) []byte {
	title := ""
	if window != nil {
		title = firstNonEmptyString(window.paneTitle, window.name)
	}
	title = sanitizeTerminalTitle(title)
	return []byte("\x1b]0;" + title + "\x07\x1b]1;" + title + "\x07\x1b]2;" + title + "\x07")
}

func sanitizeTerminalTitle(value string) string {
	return strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, strings.TrimSpace(value))
}

func terminalModePreReplaySequence(window *muxWindow) []byte {
	if window == nil {
		return nil
	}
	return terminalModeReplaySequence(window, preReplayPrivateModes, true)
}

func terminalPreHistoryClearSequence(window *muxWindow) []byte {
	if window == nil || !window.alternateScreenModeActiveLocked() {
		return nil
	}
	return []byte(terminalScreenClearSequence)
}

func terminalModePostReplaySequence(window *muxWindow) []byte {
	if window == nil {
		return nil
	}
	return terminalModeReplaySequence(window, postReplayPrivateModes, true)
}

func terminalModeReplaySequence(
	window *muxWindow,
	privateModes []string,
	includeApplicationKeypad bool,
) []byte {
	replay := appendGroupedPrivateModeReplay(
		nil,
		window,
		privateModes,
		alternateScreenReplayPrivateModes,
	)
	for _, mode := range privateModes {
		if groupedReplayPrivateMode(mode) {
			continue
		}
		enabled, ok := window.privateModes[mode]
		if mode == "6" && ok && window.screen != nil {
			// DECRC restores origin mode without a DECSET, so the model knows
			// whether it is on and the tracked flag may not. Only a window
			// that set the mode can have it restored.
			enabled = window.screen.originMode
		}
		if !ok {
			continue
		}
		if mode == "1004" && enabled && !window.focusModeActiveLocked() {
			continue
		}
		replay = appendPrivateModeReplay(replay, mode, enabled)
	}
	for _, group := range groupedReplayPrivateModes {
		replay = appendGroupedPrivateModeReplay(replay, window, privateModes, group)
	}
	if window.insertModeKnown {
		if window.insertModeEnabled {
			replay = append(replay, "\x1b[4h"...)
		} else {
			replay = append(replay, "\x1b[4l"...)
		}
	}
	if includeApplicationKeypad && window.applicationKeypadKnown {
		if window.applicationKeypadEnabled {
			replay = append(replay, "\x1b="...)
		} else {
			replay = append(replay, "\x1b>"...)
		}
	}
	return replay
}

func appendGroupedPrivateModeReplay(
	replay []byte,
	window *muxWindow,
	privateModes []string,
	group []string,
) []byte {
	for _, mode := range group {
		if !slices.Contains(privateModes, mode) {
			continue
		}
		if enabled, ok := window.privateModes[mode]; ok && !enabled {
			replay = appendPrivateModeReplay(replay, mode, false)
		}
	}
	for _, mode := range group {
		if !slices.Contains(privateModes, mode) {
			continue
		}
		if enabled, ok := window.privateModes[mode]; ok && enabled {
			// Don't re-enable mouse tracking on replay if the process that
			// turned it on is no longer in the foreground; the prefix already
			// disabled it, so the reattached client ends up in the effective
			// (off) state instead of spewing mouse reports at a shell prompt.
			if isMouseWheelMode(mode) && !window.mouseTrackingActiveLocked() {
				continue
			}
			replay = appendPrivateModeReplay(replay, mode, true)
		}
	}
	return replay
}

func isMouseWheelMode(mode string) bool {
	return mode == "1000" || mode == "1002" || mode == "1003"
}

func appendPrivateModeReplay(replay []byte, mode string, enabled bool) []byte {
	final := byte('l')
	if enabled {
		final = 'h'
	}
	replay = append(replay, "\x1b[?"...)
	replay = append(replay, mode...)
	replay = append(replay, final)
	return replay
}

func groupedReplayPrivateMode(mode string) bool {
	if slices.Contains(alternateScreenReplayPrivateModes, mode) {
		return true
	}
	for _, group := range groupedReplayPrivateModes {
		if slices.Contains(group, mode) {
			return true
		}
	}
	return false
}

func (s *muxServer) writeAttach(data []byte) {
	if len(data) == 0 {
		return
	}
	s.attachMu.Lock()
	s.writeAllAttachesLocked(data)
	s.attachMu.Unlock()
}

func (s *muxServer) writeAttachLocked(conn net.Conn, data []byte) bool {
	if conn == nil || len(data) == 0 {
		return false
	}
	s.mu.Lock()
	client := s.attachClients[conn]
	s.mu.Unlock()
	if client == nil {
		return false
	}
	_, queued := client.enqueue(data, false)
	return queued
}

func (s *muxServer) writeAllAttachesLocked(data []byte) {
	if len(data) == 0 {
		return
	}
	for _, client := range s.attachClientsSnapshotLocked() {
		_, _ = client.enqueue(data, false)
	}
}

// writeAttachOptionalLocked is writeAttachLocked for data the client can live
// without: skipped when the queue lacks headroom, never closing the client.
func (s *muxServer) writeAttachOptionalLocked(conn net.Conn, data []byte) bool {
	if conn == nil || len(data) == 0 {
		return false
	}
	s.mu.Lock()
	client := s.attachClients[conn]
	s.mu.Unlock()
	return client.enqueueOptional(data)
}

func (s *muxServer) writeAllAttachesOptionalLocked(data []byte) {
	if len(data) == 0 {
		return
	}
	for _, client := range s.attachClientsSnapshotLocked() {
		client.enqueueOptional(data)
	}
}

func (s *muxServer) attachClientsSnapshotLocked() []*attachClient {
	s.mu.Lock()
	clients := make([]*attachClient, 0, len(s.attachClients))
	for _, client := range s.attachClients {
		clients = append(clients, client)
	}
	s.mu.Unlock()
	return clients
}

func terminalViewportResizeSequence(
	width int,
	height int,
	resetParser bool,
) []byte {
	if width <= 0 || height <= 0 {
		return nil
	}
	sequence := fmt.Sprintf("\x1b[?8;%d;%dt", height, width)
	if resetParser {
		sequence = terminalParserResetSequence + sequence
	}
	return []byte(sequence)
}

// enqueueAttachViewportResizeLocked keeps clipping-aware clients on the shared
// PTY grid while each client retains its own viewport dimensions for focus.
// The caller holds attachMu and mu and invokes this before resizing the PTY, so
// the sequence is queued before the corresponding redraw output.
func (s *muxServer) enqueueAttachViewportResizeLocked(width int, height int) {
	s.enqueueAttachViewportTransitionLocked(width, height, false)
}

func (s *muxServer) enqueueAttachViewportResizeAfterResetLocked(
	width int,
	height int,
) {
	s.enqueueAttachViewportTransitionLocked(width, height, true)
}

func (s *muxServer) enqueueAttachViewportTransitionLocked(
	width int,
	height int,
	resetParser bool,
) {
	sequence := terminalViewportResizeSequence(width, height, resetParser)
	if len(sequence) == 0 {
		return
	}
	for _, client := range s.attachClients {
		if !client.clipViewport {
			continue
		}
		_, _ = client.enqueue(sequence, false)
	}
}

func (s *muxServer) writeAttachOutputIfActive(
	windowID string,
	primary net.Conn,
	primaryData []byte,
	failoverPrimaryData []byte,
	secondaryData []byte,
	queryData []byte,
	clipboard kittyClipboardDelivery,
	maxAttachSequence uint64,
	outputGeneration uint64,
) {
	s.writeAttachOutputIfActiveForWindow(
		nil,
		windowID,
		primary,
		primaryData,
		failoverPrimaryData,
		secondaryData,
		queryData,
		clipboard,
		maxAttachSequence,
		outputGeneration,
	)
}

func (s *muxServer) writeAttachOutputIfActiveForWindow(
	expected *muxWindow,
	windowID string,
	primary net.Conn,
	primaryData []byte,
	failoverPrimaryData []byte,
	secondaryData []byte,
	queryData []byte,
	clipboard kittyClipboardDelivery,
	maxAttachSequence uint64,
	outputGeneration uint64,
) {
	if len(primaryData) == 0 {
		s.settleKittyClipboardDelivery(windowID, clipboard.tags, nil)
		return
	}
	s.attachMu.Lock()

	s.mu.Lock()
	if s.activeID != windowID || (expected != nil && (expected.closed || s.windowByIDLocked(windowID) != expected)) {
		s.mu.Unlock()
		s.attachMu.Unlock()
		s.settleKittyClipboardDelivery(windowID, clipboard.tags, nil)
		return
	}
	clients := make([]*attachClient, 0, len(s.attachClients))
	allClients := make([]*attachClient, 0, len(s.attachClients))
	for _, client := range s.attachClients {
		if (len(queryData) > 0 || len(clipboard.packets) > 0) && s.hiddenClientIDs[client.id].paused {
			if client.sequence <= maxAttachSequence && len(secondaryData) > 0 &&
				!client.suppressesReplayedOutput(windowID, outputGeneration) {
				client.enqueue(secondaryData, false)
			}
			continue
		}
		allClients = append(allClients, client)
		if client.sequence <= maxAttachSequence {
			clients = append(clients, client)
		}
	}
	currentPrimary := s.attachConn
	s.mu.Unlock()

	var primaryClient *attachClient
	for _, client := range clients {
		if client.conn == primary {
			primaryClient = client
			break
		}
	}
	// A replay never carries clipboard packets, so output it already covered
	// still delivers them, whole sequences that are safe after it.
	replayed := queryData
	if len(clipboard.packets) > 0 {
		replayed = append(append([]byte(nil), clipboard.packets...), queryData...)
	}
	data := primaryData
	if primaryClient != nil &&
		primaryClient.suppressesReplayedOutput(windowID, outputGeneration) {
		data = replayed
	}
	// Every client can answer a query, but only the ones attached before this
	// output was produced are missing it.
	fallbacks := clients
	if len(queryData) > 0 {
		fallbacks = allClients
	}
	slices.SortFunc(fallbacks, func(a, b *attachClient) int {
		if aCurrent, bCurrent := a.conn == currentPrimary, b.conn == currentPrimary; aCurrent != bCurrent {
			if aCurrent {
				return -1
			}
			return 1
		}
		return compareAttachClientFocus(a, b)
	})
	s.deliverWithQueryFallback(
		windowID,
		primaryClient,
		data,
		fallbacks,
		queryData,
		clipboard.tags,
		func(client *attachClient) ([]byte, []byte) {
			if client.sequence > maxAttachSequence ||
				client.suppressesReplayedOutput(windowID, outputGeneration) {
				return replayed, nil
			}
			return failoverPrimaryData, secondaryData
		},
	)
}

// deliverWithQueryFallback hands one window's output to the attached clients
// so that the terminal queries in queryData are answered by exactly one of
// them. primaryClient (nil once it is gone) gets primaryData; when it is
// absent or its write fails, the first client in fallbacks (in preference
// order; primaryClient itself is skipped) whose failover write succeeds takes
// over, and every other client gets its secondary output. fallbackData picks
// both per client; an empty failover means the client already holds the
// output and counts as delivered without a write. The OSC 5522 requests
// named by clipboardTags, whose packets only the primary and failover
// output carry, are handed to each client before its write can start, and
// belong to the one that takes the output.
//
// With queries pending, the primary's write is awaited before any fallback
// is released: the conditional query writes are queued behind gates while
// attachMu is still held, which fixes their order ahead of later output,
// and the gates are flipped once the primary's outcome is known. Called with
// s.attachMu held; it is released before returning.
func (s *muxServer) deliverWithQueryFallback(
	windowID string,
	primaryClient *attachClient,
	primaryData []byte,
	fallbacks []*attachClient,
	queryData []byte,
	clipboardTags []string,
	fallbackData func(client *attachClient) (failover []byte, secondary []byte),
) {
	if len(queryData) > 0 {
		type queryFallback struct {
			client              *attachClient
			queryCompletion     <-chan error
			queryGate           *attachWriteGate
			secondaryOutputGate *attachWriteGate
		}
		responseCount := terminalQueryResponseCount(queryData)
		var primaryCompletion <-chan error
		primaryQueued := false
		if primaryClient != nil {
			s.handKittyClipboardRequests(windowID, clipboardTags, primaryClient)
			primaryCompletion, primaryQueued =
				primaryClient.enqueueWrite(
					primaryData,
					true,
					windowID,
					responseCount,
					nil,
				)
		}
		gated := make([]queryFallback, 0, len(fallbacks))
		for _, client := range fallbacks {
			if client == primaryClient {
				continue
			}
			failover, secondary := fallbackData(client)
			queryGate := &attachWriteGate{done: make(chan struct{})}
			var secondaryGate *attachWriteGate
			if len(secondary) > 0 {
				secondaryGate = &attachWriteGate{done: make(chan struct{})}
			}
			queryCompletion, queued, secondaryQueued :=
				client.enqueueMutuallyExclusiveWrites(
					failover,
					windowID,
					responseCount,
					queryGate,
					secondary,
					secondaryGate,
				)
			if !queued {
				continue
			}
			fallback := queryFallback{
				client:          client,
				queryCompletion: queryCompletion,
				queryGate:       queryGate,
			}
			if secondaryQueued {
				fallback.secondaryOutputGate = secondaryGate
			}
			gated = append(gated, fallback)
		}
		s.attachMu.Unlock()
		primaryDelivered := primaryQueued &&
			primaryClient.waitForWrite(primaryCompletion)
		var delivered *attachClient
		if primaryDelivered {
			delivered = primaryClient
		}
		for _, fallback := range gated {
			tryFallback := !primaryDelivered
			if tryFallback {
				s.handKittyClipboardRequests(windowID, clipboardTags, fallback.client)
			}
			fallback.queryGate.deliver.Store(tryFallback)
			close(fallback.queryGate.done)
			if tryFallback &&
				fallback.client.waitForWrite(fallback.queryCompletion) {
				primaryDelivered = true
				delivered = fallback.client
			}
			if fallback.secondaryOutputGate != nil {
				fallback.secondaryOutputGate.deliver.Store(!tryFallback)
				close(fallback.secondaryOutputGate.done)
			}
		}
		s.settleKittyClipboardDelivery(windowID, clipboardTags, delivered)
		if !primaryDelivered {
			s.redeliverTerminalQueries(
				windowID,
				queryData,
				nil,
				nil,
			)
		}
		return
	}
	var deliveredPrimary *attachClient
	if primaryClient != nil {
		s.handKittyClipboardRequests(windowID, clipboardTags, primaryClient)
		if _, queued := primaryClient.enqueue(primaryData, false); queued {
			deliveredPrimary = primaryClient
		}
	}
	for _, client := range fallbacks {
		if deliveredPrimary != nil {
			break
		}
		if client == primaryClient {
			continue
		}
		failover, _ := fallbackData(client)
		s.handKittyClipboardRequests(windowID, clipboardTags, client)
		if _, queued := client.enqueue(failover, false); queued {
			deliveredPrimary = client
		}
	}
	for _, client := range fallbacks {
		if client == deliveredPrimary {
			continue
		}
		if _, secondary := fallbackData(client); len(secondary) > 0 {
			_, _ = client.enqueue(secondary, false)
		}
	}
	s.attachMu.Unlock()
	s.settleKittyClipboardDelivery(windowID, clipboardTags, deliveredPrimary)
}

func (s *muxServer) enqueuePrimaryAttachLocked(
	preferred net.Conn,
	data []byte,
	tracked bool,
	windowID string,
) (*attachClient, <-chan error, bool) {
	if len(data) == 0 {
		return nil, nil, true
	}
	s.mu.Lock()
	clients := make([]*attachClient, 0, len(s.attachClients))
	currentPrimary := s.attachConn
	for _, client := range s.attachClients {
		if !s.hiddenClientIDs[client.id].paused {
			clients = append(clients, client)
		}
	}
	s.mu.Unlock()
	slices.SortFunc(clients, func(a, b *attachClient) int {
		if aPreferred, bPreferred := a.conn == preferred, b.conn == preferred; aPreferred != bPreferred {
			if aPreferred {
				return -1
			}
			return 1
		}
		if aCurrent, bCurrent := a.conn == currentPrimary, b.conn == currentPrimary; aCurrent != bCurrent {
			if aCurrent {
				return -1
			}
			return 1
		}
		return compareAttachClientFocus(a, b)
	})
	responseCount := terminalQueryResponseCount(data)
	for _, client := range clients {
		completion, queued := client.enqueueWrite(
			data,
			tracked,
			windowID,
			responseCount,
			nil,
		)
		if !queued {
			continue
		}
		return client, completion, true
	}
	return nil, nil, false
}

func (s *muxServer) watchTerminalQueryWrite(
	windowID string,
	client *attachClient,
	completion <-chan error,
	queries []byte,
	onSuccess func(),
	onDeferred func(),
) {
	if client == nil || completion == nil {
		if onSuccess != nil {
			onSuccess()
		}
		return
	}
	go func() {
		writeErr, ok := <-completion
		if !ok {
			writeErr = io.ErrClosedPipe
		}
		if writeErr == nil {
			if onSuccess != nil {
				onSuccess()
			}
			return
		}
		s.redeliverTerminalQueries(
			windowID,
			queries,
			onSuccess,
			onDeferred,
		)
	}()
}

func (s *muxServer) redeliverTerminalQueries(
	windowID string,
	queries []byte,
	onSuccess func(),
	onDeferred func(),
) {
	if len(queries) == 0 {
		return
	}
	s.attachMu.Lock()
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return
	}
	if s.activeID != windowID || s.attachCountLocked() == 0 {
		if onDeferred == nil {
			s.storePendingTerminalQueriesLocked(window, queries)
		}
		s.mu.Unlock()
		s.attachMu.Unlock()
		if onDeferred != nil {
			onDeferred()
		}
		return
	}
	preferred := s.attachConn
	s.mu.Unlock()
	client, completion, queued := s.enqueuePrimaryAttachLocked(
		preferred,
		queries,
		true,
		windowID,
	)
	if !queued {
		if onDeferred == nil {
			s.mu.Lock()
			window = s.windowByIDLocked(windowID)
			if window != nil && !window.closed {
				s.storePendingTerminalQueriesLocked(window, queries)
			}
			s.mu.Unlock()
		}
		s.attachMu.Unlock()
		if onDeferred != nil {
			onDeferred()
		}
		return
	}
	s.attachMu.Unlock()
	if client == nil {
		if onSuccess != nil {
			onSuccess()
		}
		return
	}
	s.watchTerminalQueryWrite(
		windowID,
		client,
		completion,
		queries,
		onSuccess,
		onDeferred,
	)
}

func (s *muxServer) storePendingTerminalQueriesLocked(
	window *muxWindow,
	queries []byte,
) {
	if window == nil ||
		len(queries) == 0 ||
		bytes.Contains(window.pendingTerminalQueries, queries) ||
		len(window.pendingTerminalQueries)+len(queries) >
			pendingTerminalQueryLimitBytes {
		return
	}
	window.pendingTerminalQueries = append(
		window.pendingTerminalQueries,
		queries...,
	)
}

// flushPendingTerminalQueriesLocked delivers to the freshly attached terminal any
// capability/status queries the active window's child emitted while no terminal
// was showing it. An agent (e.g. Copilot CLI) relaunched during an upgrade
// restore queries the terminal at startup, before the client reattaches; those
// queries land in history but foreground-redraw windows do not replay history, so
// the terminal would otherwise never answer and the agent falls back to a less
// rich rendering mode. Re-emitting just the queries makes the terminal answer
// them, and the answers route back to the active window's child via the normal
// attach-input path. Must be called with attachMu held.
//
// Colour-scheme queries are dropped rather than replayed, because their reply is
// the one that cannot be delivered late: it reaches the window pty as input, so
// if the process that asked has exited by then its shell echoes the reply as
// literal `^[[?997;1n` text at the prompt. A live agent loses nothing — the
// daemon answers this query from the cached theme hint the moment it is emitted,
// and a window that opted into colour-scheme updates (DEC 2031) is sent a fresh
// mode report by the attach theme-hint path anyway.
func (s *muxServer) flushPendingTerminalQueriesLocked(conn net.Conn, windowID string) {
	if conn == nil {
		return
	}
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	var pending []byte
	if window != nil && !window.closed &&
		s.activeID == windowID && s.attachConn == conn {
		// This terminal is now showing the window, so it answers the child's
		// queries itself from here on. Clear the synthetic-answer budget so a
		// window that spent it while unwatched can be answered again the next
		// time it goes back to running in the background — even if it produced
		// no output while it was visible.
		window.capabilityAnswerBytes = 0
	}
	if window != nil && !window.closed &&
		s.activeID == windowID && s.attachConn == conn &&
		len(window.pendingTerminalQueriesInFlight) == 0 &&
		len(window.pendingTerminalQueries) > 0 {
		pending = dropColorSchemeQueries(window.pendingTerminalQueries)
		window.pendingTerminalQueries = nil
		window.pendingTerminalQueriesInFlight = append(
			window.pendingTerminalQueriesInFlight[:0],
			pending...,
		)
	}
	s.mu.Unlock()
	if len(pending) == 0 {
		return
	}
	client, completion, queued := s.enqueuePrimaryAttachLocked(
		conn,
		pending,
		true,
		windowID,
	)
	if !queued {
		s.restorePendingTerminalQueries(windowID, pending)
		return
	}
	if client != nil {
		s.watchTerminalQueryWrite(
			windowID,
			client,
			completion,
			pending,
			func() {
				s.clearPendingTerminalQueriesInFlight(windowID, pending)
			},
			func() {
				s.restorePendingTerminalQueries(windowID, pending)
			},
		)
		return
	}
	s.clearPendingTerminalQueriesInFlight(windowID, pending)
}

// dropColorSchemeQueries returns pending without the colour-scheme queries,
// preserving the emission order of the queries that remain.
func dropColorSchemeQueries(pending []byte) []byte {
	remaining := make([]byte, 0, len(pending))
	for index := 0; index < len(pending); {
		sequenceEnd, _, incomplete, recognized := terminalQuerySequenceAt(
			pending,
			index,
		)
		if incomplete {
			remaining = append(remaining, pending[index:]...)
			break
		}
		if !recognized {
			remaining = append(remaining, pending[index])
			index++
			continue
		}
		if !isTerminalColorSchemeQuery(pending[index:sequenceEnd]) {
			remaining = append(remaining, pending[index:sequenceEnd]...)
		}
		index = sequenceEnd
	}
	return remaining
}

func (s *muxServer) clearPendingTerminalQueriesInFlight(
	windowID string,
	pending []byte,
) {
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window != nil &&
		bytes.Equal(window.pendingTerminalQueriesInFlight, pending) {
		window.pendingTerminalQueriesInFlight = nil
	}
	s.mu.Unlock()
}

func (s *muxServer) restorePendingTerminalQueries(
	windowID string,
	pending []byte,
) {
	s.mu.Lock()
	defer s.mu.Unlock()
	window := s.windowByIDLocked(windowID)
	if window == nil ||
		!bytes.Equal(window.pendingTerminalQueriesInFlight, pending) {
		return
	}
	window.pendingTerminalQueriesInFlight = nil
	if len(pending)+len(window.pendingTerminalQueries) >
		pendingTerminalQueryLimitBytes {
		return
	}
	restored := make([]byte, 0, len(pending)+len(window.pendingTerminalQueries))
	restored = append(restored, pending...)
	restored = append(restored, window.pendingTerminalQueries...)
	window.pendingTerminalQueries = restored
}

func (s *muxServer) handleAttachInputSerialized(client *attachClient, action attachInputAction) bool {
	client.inputMu.Lock()
	defer client.inputMu.Unlock()
	if action.bracketedPaste {
		// Resolve the target after earlier queued keys have selected their
		// window. A retired ID fails the write without falling back to focus.
		if !action.pasteContinuation {
			if s.flushAttachKeyCarry(client) {
				return true
			}
			s.mu.Lock()
			client.pasteWindowID = s.activeID
			s.mu.Unlock()
		}
		_ = s.writeWindowInput(client.pasteWindowID, action.data, true)
		return false
	}
	return s.handleAttachInput(client, action.data)
}

func (s *muxServer) handleAttachInput(client *attachClient, data []byte) bool {
	return s.handleAttachKeys(client, data, true)
}

// handleAttachKeys routes attach input, running prefix commands. With
// allowCarry, an enhanced key sequence cut off at the end of data is held
// until the next input completes it, because the prefix is only recognized in
// a whole sequence.
func (s *muxServer) handleAttachKeys(
	client *attachClient,
	data []byte,
	allowCarry bool,
) bool {
	if client == nil || len(data) == 0 {
		return false
	}
	if !client.prefixEnabled {
		s.writeActiveFromAttach(data)
		return false
	}
	freshInput := len(client.keyCarry) == 0
	if !freshInput {
		data = append(client.takeKeyCarry(), data...)
	}
	inputLength := len(data)

	pending := make([]byte, 0, len(data))
	flush := func() {
		if len(pending) == 0 {
			return
		}
		s.writeActiveFromAttach(pending)
		pending = pending[:0]
	}
	for len(data) > 0 {
		// A read holding only ESC or ESC [ was already held for the
		// bracketed-paste marker before it reached here, so it is not held
		// again.
		if allowCarry && isIncompleteAttachKeyEvent(data) &&
			(len(data) > 2 || !freshInput || len(data) < inputLength) {
			flush()
			s.holdAttachKeyCarry(client, data)
			return false
		}
		key := data[:1]
		value, valueOK := data[0], true
		event, length, isEvent := parseAttachKeyEvent(data)
		if isEvent {
			key = data[:length]
		}
		data = data[len(key):]
		if isEvent {
			if event.release && client.takeConsumedKeyRelease(event.code) {
				continue
			}
			// Releases and bare modifier keys belong to the window and must not
			// stand in for the key a pending prefix or close prompt waits for.
			if event.release || event.isModifierOrLockKey() {
				pending = append(pending, key...)
				continue
			}
			value, valueOK = event.legacyByte()
		}
		if client.confirmCloseID != "" {
			windowID := client.confirmCloseID
			client.confirmCloseID = ""
			client.noteConsumedKey(event, isEvent)
			if valueOK && (value == 'y' || value == 'Y') {
				shouldShutdown, err := s.closeWindow(windowID)
				if err != nil {
					s.ringAttachBell(client)
					s.replayActiveWindowToClient(client)
				} else if shouldShutdown {
					go s.closeIfIdle()
				}
			} else {
				s.replayActiveWindowToClient(client)
			}
			continue
		}
		if client.prefixPending {
			client.prefixPending = false
			// Ctrl-B Ctrl-B passes the key press on, so its release follows it.
			if !valueOK || value != 0x02 {
				client.noteConsumedKey(event, isEvent)
			}
			flush()
			if !valueOK {
				s.ringAttachBell(client)
				continue
			}
			if s.handleAttachPrefixCommand(client, value, key) {
				return true
			}
			continue
		}
		if valueOK && value == 0x02 {
			flush()
			client.prefixPending = true
			client.noteConsumedKey(event, isEvent)
			continue
		}
		pending = append(pending, key...)
	}
	flush()
	return false
}

func (c *attachClient) takeKeyCarry() []byte {
	carry := c.keyCarry
	c.keyCarry = nil
	c.keyCarryGeneration++
	return carry
}

func (s *muxServer) holdAttachKeyCarry(client *attachClient, data []byte) {
	client.keyCarry = append([]byte(nil), data...)
	client.keyCarryGeneration++
	generation := client.keyCarryGeneration
	time.AfterFunc(bracketedPasteStartCarryDelay, func() {
		client.inputMu.Lock()
		defer client.inputMu.Unlock()
		if client.keyCarryGeneration != generation {
			return
		}
		select {
		case <-client.done:
			return
		default:
		}
		if s.flushAttachKeyCarry(client) {
			client.close()
		}
	})
}

// flushAttachKeyCarry routes a held partial key as ordinary input once nothing
// completed it. It reports whether that input detached the client.
func (s *muxServer) flushAttachKeyCarry(client *attachClient) bool {
	if len(client.keyCarry) == 0 {
		return false
	}
	return s.handleAttachKeys(client, client.takeKeyCarry(), false)
}

// noteConsumedKey remembers a consumed kitty key press so its release report,
// sent only when the window enabled kitty event types, is dropped as well.
func (c *attachClient) noteConsumedKey(event attachKeyEvent, isEvent bool) {
	if !isEvent {
		return
	}
	const limit = 8
	if len(c.consumedKeyReleases) == limit {
		c.consumedKeyReleases = c.consumedKeyReleases[1:]
	}
	c.consumedKeyReleases = append(c.consumedKeyReleases, event.code)
}

func (c *attachClient) takeConsumedKeyRelease(code rune) bool {
	for i, consumed := range c.consumedKeyReleases {
		if consumed == code {
			c.consumedKeyReleases = append(
				c.consumedKeyReleases[:i],
				c.consumedKeyReleases[i+1:]...,
			)
			return true
		}
	}
	return false
}

// handleAttachPrefixCommand runs the command for the key after the prefix.
// literal is that key as the terminal encoded it, which Ctrl-B Ctrl-B sends on
// to the window unchanged.
func (s *muxServer) handleAttachPrefixCommand(
	client *attachClient,
	command byte,
	literal []byte,
) bool {
	var err error
	switch command {
	case 0x02:
		s.writeActiveFromAttach(literal)
	case 'c':
		err = s.createWindowFromActiveDirectory()
	case 'n':
		err = s.selectRelativeWindow(1)
	case 'p':
		err = s.selectRelativeWindow(-1)
	case 'l':
		err = s.selectLastWindow()
	case '&':
		err = s.requestCloseActiveWindow(client)
	case 'd':
		client.close()
		return true
	default:
		if command >= '0' && command <= '9' {
			err = s.selectWindowByIndex(int(command - '0'))
		} else {
			err = fmt.Errorf("unsupported prefix command")
		}
	}
	if err != nil {
		s.ringAttachBell(client)
	}
	return false
}

func (s *muxServer) createWindowFromActiveDirectory() error {
	s.mu.Lock()
	window := s.windowByIDLocked(s.activeID)
	cwd := ""
	if window != nil && !window.closed {
		cwd = window.cwd
	}
	s.mu.Unlock()
	_, err := s.createWindow(createWindowOptions{cwd: cwd})
	return err
}

func (s *muxServer) selectRelativeWindow(offset int) error {
	s.mu.Lock()
	open := make([]string, 0, len(s.windows))
	activeIndex := -1
	for _, window := range s.windows {
		if window.closed {
			continue
		}
		if window.id == s.activeID {
			activeIndex = len(open)
		}
		open = append(open, window.id)
	}
	s.mu.Unlock()
	if len(open) == 0 || activeIndex < 0 {
		return errors.New("no active window")
	}
	target := (activeIndex + offset) % len(open)
	if target < 0 {
		target += len(open)
	}
	return s.selectWindow(open[target])
}

func (s *muxServer) selectWindowByIndex(index int) error {
	id := s.windowIDForIndex(index)
	if id == "" {
		return fmt.Errorf("window index %d not found", index)
	}
	return s.selectWindow(id)
}

func (s *muxServer) selectLastWindow() error {
	s.mu.Lock()
	id := s.lastActiveID
	window := s.windowByIDLocked(id)
	if window == nil || window.closed {
		id = ""
	}
	s.mu.Unlock()
	if id == "" {
		return errors.New("no last window")
	}
	return s.selectWindow(id)
}

func (s *muxServer) requestCloseActiveWindow(client *attachClient) error {
	id := s.activeWindowID()
	if id == "" {
		return errors.New("no active window")
	}
	client.confirmCloseID = id
	s.attachMu.Lock()
	s.writeAttachLocked(
		client.conn,
		[]byte("\r\n[monkeymux] close current window? (y/n) "),
	)
	s.attachMu.Unlock()
	return nil
}

func (s *muxServer) replayActiveWindowToClient(client *attachClient) {
	if client == nil {
		return
	}
	var replay []byte
	var imageFollowUp []byte
	var window *muxWindow
	var foregroundProcessGroup int
	var windowID string
	s.attachMu.Lock()
	s.mu.Lock()
	window = s.windowByIDLocked(s.activeID)
	if window != nil && !window.closed {
		windowID = window.id
		replay, imageFollowUp = s.replayBytesWithImageFollowUpLocked(window, nil)
		foregroundProcessGroup = window.foregroundProcessGroupLocked()
	}
	s.mu.Unlock()
	if window == nil {
		s.attachMu.Unlock()
		return
	}
	redrew := s.writeAttachReplayAndResizeLocked(
		client.conn,
		replay,
		imageFollowUp,
		window,
	)
	s.flushPendingTerminalQueriesLocked(client.conn, windowID)
	s.attachMu.Unlock()
	if redrew {
		signalForegroundResize(foregroundProcessGroup)
	}
}

func (s *muxServer) replayFocusedWindowToClient(
	client *attachClient,
	width int,
	height int,
) bool {
	if client == nil {
		return false
	}
	var foregroundProcessGroup int
	var windowID string
	var window *muxWindow
	var replay []byte
	s.attachMu.Lock()
	s.mu.Lock()
	if s.attachConn != client.conn ||
		s.attachClients[client.conn] != client {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return false
	}
	window = s.windowByIDLocked(s.activeID)
	if !terminalViewportTransitionSafe(window) {
		s.width = width
		s.height = height
		s.pendingFocusRefreshConn = client.conn
		s.mu.Unlock()
		s.attachMu.Unlock()
		return false
	}
	s.pendingFocusRefreshConn = nil
	s.pendingResizeWidth = 0
	s.pendingResizeHeight = 0
	s.pendingResizeRedraw = false
	s.pendingResizeSyntheticRedraw = false
	s.pendingResizeThemeWindowID = ""
	s.width = width
	s.height = height
	s.enqueueAttachViewportResizeLocked(width, height)
	s.publishedWidth = width
	s.publishedHeight = height
	if window == nil || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return false
	}
	s.resizeActiveLocked(width, height)
	windowID = window.id
	replay, imageFollowUp := s.replayBytesWithImageFollowUpLocked(window, nil)
	foregroundProcessGroup = window.foregroundProcessGroupLocked()
	client.markOutputReplay(windowID, window.outputGeneration)
	_, queued := client.enqueue(replay, false)
	if queued && len(imageFollowUp) > 0 {
		client.enqueueOptional(imageFollowUp)
	}
	s.mu.Unlock()
	if !queued {
		client.clearOutputReplay()
		s.attachMu.Unlock()
		return false
	}
	redrew := s.simulateForegroundResizeIfAttached(client.conn, window)
	s.flushPendingTerminalQueriesLocked(client.conn, windowID)
	s.attachMu.Unlock()
	if redrew {
		signalForegroundResize(foregroundProcessGroup)
	}
	return true
}

func (s *muxServer) ringAttachBell(client *attachClient) {
	if client == nil {
		return
	}
	s.attachMu.Lock()
	s.writeAttachLocked(client.conn, []byte{'\a'})
	s.attachMu.Unlock()
}

func (s *muxServer) writeActiveFromAttach(data []byte) {
	s.writeActiveFromAttachInput(data, false)
}

func (s *muxServer) writeActiveFromAttachInput(
	data []byte,
	bracketedPaste bool,
) {
	if len(data) == 0 {
		return
	}
	s.mu.Lock()
	windowID := s.activeID
	window := s.windowByIDLocked(windowID)
	stripFocusReports := window == nil || !window.focusModeActiveLocked()
	s.mu.Unlock()
	if stripFocusReports && !bracketedPaste {
		data = stripFocusReportsFromAttachInput(data)
		if len(data) == 0 {
			return
		}
	}
	_ = s.writeWindowInput(windowID, data, bracketedPaste)
}

func (s *muxServer) sendThemeHint(data string) bool {
	_, ok := s.sendThemeHintToActiveWindow(data)
	return ok
}

// sendThemeHintToActiveWindow delivers the theme hint to the active window and
// returns the id of that window (empty only when there is no usable active
// window). Callers that follow up with a forced repaint use the returned id to
// pin the redraw to the same window, so a concurrent window switch cannot leave
// the hint on one window while the synthetic resize repaints another. The bool
// reports whether hint bytes / a focus nudge were actually delivered; the window
// id is returned even when nothing was pushed so the caller can still repaint
// the intended window.
func (s *muxServer) sendThemeHintToActiveWindow(data string) (string, bool) {
	s.refreshProcessMetadata("")
	themeHint := hintDataFromString(data, themeHintLimitBytes)
	var themeHintData []byte
	s.mu.Lock()
	if len(themeHint) > 0 {
		s.themeHint = append(s.themeHint[:0], themeHint...)
	}
	window := s.windowByIDLocked(s.activeID)
	if window == nil || window.closed {
		s.mu.Unlock()
		return "", false
	}
	windowID := window.id
	sendFocusTransition := window.themeHintFocusTransitionLocked()
	if len(themeHint) > 0 {
		themeHintData = window.themeHintRefreshDataLocked(themeHint)
	}
	if len(themeHintData) == 0 && !sendFocusTransition {
		s.mu.Unlock()
		return windowID, false
	}
	s.mu.Unlock()

	if len(themeHintData) > 0 {
		if err := s.writeWindow(windowID, themeHintData); err != nil {
			return windowID, false
		}
	}
	if sendFocusTransition {
		s.sendFocusTransition(windowID)
	}
	return windowID, true
}

func (s *muxServer) sendFocusTransition(windowID string) {
	go func() {
		_ = s.writeWindowInput(windowID, []byte("\x1b[O"), false)
		time.Sleep(50 * time.Millisecond)
		_ = s.writeWindowInput(windowID, []byte("\x1b[I"), false)
	}()
}

// Terminal replies have their own stream state, independent of user input and
// focus events, which can arrive while a large reply is still being streamed.
func (s *muxServer) writeWindow(windowID string, data []byte) error {
	return s.writeWindowData(windowID, data, false, true)
}

func (s *muxServer) writeWindowInput(
	windowID string,
	data []byte,
	bracketedPaste bool,
) error {
	return s.writeWindowData(windowID, data, bracketedPaste, false)
}

func (s *muxServer) writeWindowData(windowID string, data []byte, bracketedPaste, response bool) error {
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		return fmt.Errorf("window %q not found", windowID)
	}
	s.mu.Unlock()
	window.inputMu.Lock()
	var scheduleFlush func()
	defer func() {
		window.inputMu.Unlock()
		if scheduleFlush != nil {
			scheduleFlush()
		}
	}()
	// Replies the output reader queued before this write go first.
	if err := s.writeQueuedWindowRepliesLocked(window); err != nil {
		return err
	}
	var err error
	scheduleFlush, err = s.writeWindowDataLocked(window, data, bracketedPaste, response)
	return err
}

// writeWindowDataLocked requires window.inputMu. The returned function, if
// any, must run after inputMu is released.
func (s *muxServer) writeWindowDataLocked(
	window *muxWindow,
	data []byte,
	bracketedPaste bool,
	response bool,
) (func(), error) {
	var scheduleFlush func()
	s.mu.Lock()
	if s.windowByIDLocked(window.id) != window || window.closed {
		s.mu.Unlock()
		return nil, fmt.Errorf("window %q not found", window.id)
	}
	var profile *wheelAccelerationProfile
	if response || bracketedPaste {
		profile = window.wheelAccelerationProfileLocked()
	} else {
		var present bool
		if profile, present = s.awaitWheelProfileLocked(window, data); !present {
			s.mu.Unlock()
			return nil, fmt.Errorf("window %q not found", window.id)
		}
	}
	win32InputMode := window.win32InputMode
	if window.wheelGovernor.profile != profile {
		window.wheelGovernor.reset(profile)
	}
	window.wheelGovernor.paneRows = window.screenHeight
	window.wheelGovernor.utf8Mouse = window.privateModes["1005"]
	if !response {
		if window.nativeAcpBridgeID == "" && (window.task.Status != "" || window.taskInput != 0) &&
			(bracketedPaste || window.task.inputResumes(data, window.wheelGovernor.utf8Mouse)) {
			s.resumeTaskLocked(window)
		}
		if bracketedPaste {
			// A paste must reach the pty untouched; treat it as opaque so the
			// governor neither rewrites wheel-shaped bytes in the payload nor
			// lets a pending flush split it.
			data = window.wheelGovernor.takeOpaque(data)
		} else {
			data = window.wheelGovernor.process(data, wheelGovernorNow())
		}
		scheduleFlush = s.prepareWheelFlushLocked(window)
	}
	s.mu.Unlock()
	if len(data) == 0 {
		return scheduleFlush, nil
	}
	// Native console readers receive encoded protocol bytes as typed keys.
	// Query the console mode rather than inferring the reader from an app name.
	// Ordinary keys need no probe: both reader types use the same encoding.
	// Keep an already-started native paste on the same path until its closing
	// marker arrives. A split paste needs one mode query, not one per packet.
	responseFilter := window.nativeResponse
	var filteredResponse []byte
	var hasResponse bool
	if win32InputMode && response {
		filteredResponse, hasResponse = responseFilter.filter(data)
	}
	nativeConsoleInput := win32InputMode && ((bracketedPaste &&
		(window.nativePaste.inPaste || len(window.nativePaste.carry) > 0)) ||
		(response && window.nativeResponse.kind != 0))
	if win32InputMode && !nativeConsoleInput && (bracketedPaste || hasResponse) {
		if console, ok := window.pty.(interface{ virtualTerminalInputEnabled() (bool, error) }); ok {
			vtInput, err := console.virtualTerminalInputEnabled()
			nativeConsoleInput = err == nil && !vtInput
		}
	}
	if win32InputMode && response {
		if !nativeConsoleInput {
			responseFilter.kind, responseFilter.escape = 0, false
		}
		window.nativeResponse = responseFilter
	}
	if nativeConsoleInput {
		if bracketedPaste {
			data = window.nativePaste.encode(data)
		} else {
			data = filteredResponse
			data = encodeTerminalInputForWin32InputMode(data)
		}
	} else if win32InputMode {
		// ConPTY's input parser cannot disambiguate a bare ESC and drops raw
		// OSC/DCS sequences, so a standalone Escape keystroke and synthetic
		// replies (theme hints, clipboard responses, relayed query answers)
		// must be re-encoded as win32-input-mode key events to survive the
		// trip through conhost to the child process.
		if bracketedPaste {
			data = encodeBracketedPasteInputForWin32InputMode(data)
		} else {
			data = encodeTerminalInputForWin32InputMode(data)
		}
		data = encodeTerminalResponsesForWin32InputMode(data)
	}
	_, err := window.pty.Write(data)
	return scheduleFlush, err
}

// terminalOscOrDcsSequencePattern matches complete OSC (`ESC ] ... BEL|ST`) and
// DCS (`ESC P ... ST`) sequences. CSI sequences and plain text are left alone:
// ConPTY's input parser passes those through unmodified.
var terminalOscOrDcsSequencePattern = regexp.MustCompile(
	`\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|P[^\x1b]*\x1b\\)`,
)

// encodeTerminalResponsesForWin32InputMode re-encodes any OSC/DCS sequences in
// data as win32-input-mode key events (`CSI Vk;Sc;Uc;Kd;Cs;Rc _`), the format
// ConPTY expects for terminal input while DEC private mode 9001 is enabled.
// All other bytes pass through untouched.
func encodeTerminalResponsesForWin32InputMode(data []byte) []byte {
	if !bytes.Contains(data, []byte("\x1b]")) && !bytes.Contains(data, []byte("\x1bP")) {
		return data
	}
	var output bytes.Buffer
	cursor := 0
	for _, match := range terminalOscOrDcsSequencePattern.FindAllIndex(data, -1) {
		output.Write(data[cursor:match[0]])
		writeWin32InputModeKeyEvents(&output, data[match[0]:match[1]])
		cursor = match[1]
	}
	output.Write(data[cursor:])
	return output.Bytes()
}

func writeWin32InputModeKeyEvents(output *bytes.Buffer, sequence []byte) {
	for _, codeUnit := range utf16.Encode([]rune(string(sequence))) {
		// Only the Unicode char, key-down, and repeat-count fields are set,
		// mirroring how Windows Terminal forwards characters that have no
		// associated virtual key.
		fmt.Fprintf(output, "\x1b[0;0;%d;1;0;1_", codeUnit)
	}
}

// win32InputModeEscapeKeyEvents are the win32-input-mode key-down and key-up
// events for the Escape key: `CSI Vk;Sc;Uc;Kd;Cs;Rc _` with VK_ESCAPE (27), the
// Escape scan code (1) and U+001B, matching what Windows Terminal sends for a
// physical Escape.
const win32InputModeEscapeKeyEvents = "\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_"

const win32InputModeEscapeCharacterEvent = "\x1b[0;0;27;1;0;1_"

// encodeTerminalInputForWin32InputMode re-encodes a standalone Escape keystroke
// as win32-input-mode key events.
//
// ConPTY's input parser cannot tell a bare ESC from the first byte of an escape
// sequence, so it holds the byte back until enough input arrives to disambiguate
// it. A lone Escape therefore only reaches the window's child once the next key
// is pressed, which reads as "Escape stopped working" (TUIs never leave their
// mode, and Ctrl+C is the only way out). An explicit key event has no such
// ambiguity.
func encodeTerminalInputForWin32InputMode(data []byte) []byte {
	if len(data) != 1 || data[0] != 0x1b {
		return data
	}
	return []byte(win32InputModeEscapeKeyEvents)
}

// ConPTY can pass Win32 key reports through to a VT reader. If only the ESC
// of CSI 200~ is a key report, Codex sees the literal trailing '~' and waits
// for a literal CSI 201~ that never arrives. Encode the entire opener (which
// the attach router reassembles) so the reader decodes reports through the
// end of the paste. A split closer still works: its ESC is a character event
// and the remaining bytes are ordinary text, just like escapes in the body.
func encodeBracketedPasteInputForWin32InputMode(data []byte) []byte {
	var output bytes.Buffer
	for {
		index := bytes.IndexByte(data, '\x1b')
		if index < 0 {
			if output.Len() == 0 {
				return data
			}
			output.Write(data)
			return output.Bytes()
		}
		output.Write(data[:index])
		data = data[index:]
		switch {
		case bytes.HasPrefix(data, bracketedPasteStart7Bit):
			writeWin32InputModeKeyEvents(&output, bracketedPasteStart7Bit)
			data = data[len(bracketedPasteStart7Bit):]
		case bytes.HasPrefix(data, bracketedPasteEnd7Bit):
			writeWin32InputModeKeyEvents(&output, bracketedPasteEnd7Bit)
			data = data[len(bracketedPasteEnd7Bit):]
		default:
			output.WriteString(win32InputModeEscapeCharacterEvent)
			data = data[1:]
		}
	}
}

// win32InputModeRequests are the DEC private mode 9001 (win32-input-mode)
// enable/disable sequences a foreground child emits to negotiate rich keyboard
// input with its terminal.
var win32InputModeRequests = [][]byte{
	[]byte("\x1b[?9001h"),
	[]byte("\x1b[?9001l"),
}

// win32InputModeRequestStripper removes win32-input-mode (DEC private mode 9001)
// requests from a stream of window output before it reaches os.Stdout.
//
// On Windows the `monkeymux attach` process runs inside the SSH server's own
// ConPTY (conhost). That conhost watches the attach process's output for a
// `CSI ? 9001 h` and, on seeing one, switches its input delivery to
// win32-input-mode — decomposing the client's raw VT input (e.g. an arrow key's
// `ESC [ A`) into individual character key events. Those char events survive the
// relay to the window's own ConPTY as a bare ESC followed by literal `[A`, which
// PSReadLine and other line editors treat as an Escape keypress plus typed text
// instead of a cursor key (so Up/Down stop recalling history). The window's
// child still negotiates win32-input-mode directly with its own ConPTY, so
// hiding the request from the outer conhost is safe and keeps arrow keys intact.
type win32InputModeRequestStripper struct {
	dst   io.Writer
	carry []byte
}

func newWin32InputModeRequestStripper(dst io.Writer) *win32InputModeRequestStripper {
	return &win32InputModeRequestStripper{dst: dst}
}

func (s *win32InputModeRequestStripper) Write(p []byte) (int, error) {
	out, carry := stripWin32InputModeRequests(s.carry, p)
	s.carry = carry
	if len(out) > 0 {
		if _, err := s.dst.Write(out); err != nil {
			return 0, err
		}
	}
	return len(p), nil
}

// Flush writes any buffered partial sequence to the destination. It must be
// called once the source stream ends so a trailing run that looked like the
// start of a win32-input-mode request (but was never completed) is not dropped.
func (s *win32InputModeRequestStripper) Flush() error {
	if len(s.carry) == 0 {
		return nil
	}
	carry := s.carry
	s.carry = nil
	_, err := s.dst.Write(carry)
	return err
}

// stripWin32InputModeRequests removes any complete win32-input-mode requests from
// prev+data and returns the bytes to emit plus a carry holding a trailing partial
// that could still complete into a request on the next write. A trailing byte run
// is only carried when it is a strict prefix of a request sequence, so ordinary
// escape sequences are never delayed by more than the bytes they share with the
// `ESC [ ? 9 0 0 1` prefix.
func stripWin32InputModeRequests(prev, data []byte) (out, carry []byte) {
	buf := data
	if len(prev) > 0 {
		buf = append(append(make([]byte, 0, len(prev)+len(data)), prev...), data...)
	}
	out = make([]byte, 0, len(buf))
	i := 0
	for i < len(buf) {
		next := bytes.IndexByte(buf[i:], '\x1b')
		if next < 0 {
			out = append(out, buf[i:]...)
			return out, nil
		}
		escape := i + next
		out = append(out, buf[i:escape]...)
		rest := buf[escape:]
		if stripped, ok := matchWin32InputModeRequest(rest); ok {
			i = escape + stripped
			continue
		}
		if isWin32InputModeRequestPrefix(rest) {
			carry = append(make([]byte, 0, len(rest)), rest...)
			return out, carry
		}
		out = append(out, '\x1b')
		i = escape + 1
	}
	return out, nil
}

// matchWin32InputModeRequest reports whether rest begins with a complete
// win32-input-mode request and, if so, its length.
func matchWin32InputModeRequest(rest []byte) (length int, ok bool) {
	for _, request := range win32InputModeRequests {
		if bytes.HasPrefix(rest, request) {
			return len(request), true
		}
	}
	return 0, false
}

// isWin32InputModeRequestPrefix reports whether rest is a non-empty strict prefix
// of a win32-input-mode request (so it might complete into one on the next
// write).
func isWin32InputModeRequestPrefix(rest []byte) bool {
	for _, request := range win32InputModeRequests {
		if len(rest) < len(request) && bytes.HasPrefix(request, rest) {
			return true
		}
	}
	return false
}

func (s *muxServer) activeWindowID() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.activeID
}

func (s *muxServer) windowIDForIndex(index int) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, window := range s.windows {
		if !window.closed && window.index == index {
			return window.id
		}
	}
	return ""
}

func (s *muxServer) windowByIDLocked(windowID string) *muxWindow {
	for _, window := range s.windows {
		if window.id == windowID {
			return window
		}
	}
	return nil
}

// screenLocked returns the window's screen model, creating it on first use and
// keeping its geometry in step with the window's real size. The synthetic
// width-1 resize dance changes only the PTY, never this geometry, so a delta
// the app emits during the dance cannot truncate the model. Callers hold the
// server lock.
func (w *muxWindow) screenLocked() *terminalScreen {
	width, height := w.screenWidth, w.screenHeight
	if width <= 0 || height <= 0 {
		width, height = defaultColumns, defaultRows
	}
	if w.screen == nil {
		w.screen = newTerminalScreen(width, height)
		// A window that already holds retained output (restored from a
		// snapshot, or created before the model existed) is bootstrapped from
		// that history, skipping any control sequence eviction left open.
		// It starts in the grapheme clustering mode in force where that
		// history does, as a replay of it does (graphemeModeBeforeHistoryLocked).
		if len(w.history) > 0 {
			w.screen.StartGraphemeCluster(!w.historyGraphemeClusterOff)
			start := advanceReplayStartToTerminalGround(
				w.history,
				0,
				w.historyStartTerminalOutput,
			)
			if start < len(w.history) {
				w.screen.Write(w.history[start:])
				// Earlier output says nothing about today's foreground.
				w.screen.TakeRedrewInPlace()
			}
		}
	} else {
		w.screen.Resize(width, height)
	}
	return w.screen
}

// appendHistoryReportingCursorLocked records chunk into the window's byte
// history and screen model and returns the screen model's answers to the cursor
// position queries at cursorQueries (ascending byte ranges of chunk), each as
// of its own position, and how many of the queries they answer. The first query
// the model cannot answer as the client would, and every one after it, is left
// unanswered so a local answer never overtakes the client's.
func (w *muxWindow) appendHistoryReportingCursorLocked(
	chunk []byte,
	cursorQueries [][2]int,
) ([]byte, int) {
	if len(chunk) == 0 {
		return nil, 0
	}
	screen := w.screenLocked()
	var reports []byte
	answered := 0
	written := 0
	for _, query := range cursorQueries {
		screen.Write(chunk[written:query[0]])
		written = query[0]
		// The query scanner does not know every string or sequence the model
		// is inside, so a query that does not start between sequences is
		// not one, and removing it would change how what is left parses.
		if !screen.AtGround() {
			break
		}
		screen.Write(chunk[query[0]:query[1]])
		written = query[1]
		report, ok := screen.CursorPositionReport()
		if !ok {
			break
		}
		if string(chunk[query[0]:query[1]]) == extendedCursorPositionQuery {
			report = extendedCursorPositionReport(report)
		}
		reports = append(reports, report...)
		answered++
	}
	screen.Write(chunk[written:])
	if screen.TakeRedrewInPlace() {
		// Ask for the foreground group now when we don't have a recent reading:
		// the cached one lags a program that just started by up to the metadata
		// refresh interval, but steady-state TUI redraws at 60 FPS should not
		// issue a TIOCGPGRP ioctl under s.mu on every frame.
		if w.inPlaceRedrawPid <= 0 || w.lastInPlaceRedrawPgrpCheck.IsZero() ||
			time.Since(w.lastInPlaceRedrawPgrpCheck) >= processMetadataInterval {
			pgrp := w.foregroundProcessGroupLocked()
			if pgrp <= 0 {
				pgrp = w.foregroundPid
			}
			if pgrp > 0 {
				w.inPlaceRedrawPid = pgrp
				w.lastInPlaceRedrawPgrpCheck = time.Now()
			}
		}
	}
	limit := w.historyLimitLocked()
	if len(chunk) >= limit {
		parser := w.historyStartTerminalOutput
		parser.observe(w.history)
		parser.observe(chunk[:len(chunk)-limit])
		w.historyStartTerminalOutput = parser
		w.history = append(
			w.history[:0],
			chunk[len(chunk)-limit:]...,
		)
		return reports, answered
	}
	// Grow the underlying buffer to 2x the limit so trims are amortized:
	// each byte gets shifted at most once before falling out of history.
	if cap(w.history) < 2*limit {
		grown := make([]byte, len(w.history), 2*limit)
		copy(grown, w.history)
		w.history = grown
	}
	w.history = append(w.history, chunk...)
	if len(w.history) > 2*limit {
		start := len(w.history) - limit
		w.historyStartTerminalOutput.observe(w.history[:start])
		// copy() handles the overlap correctly because src is after dst.
		n := copy(w.history, w.history[start:])
		w.history = w.history[:n]
	}
	return reports, answered
}

func (w *muxWindow) historyTailWithParserLocked() (
	[]byte,
	terminalOutputParserSnapshot,
) {
	limit := w.historyLimitLocked()
	if len(w.history) <= limit {
		return w.history, w.historyStartTerminalOutput
	}
	start := len(w.history) - limit
	start = advanceToUtf8Boundary(w.history, start)
	parser := w.historyStartTerminalOutput
	parser.observe(w.history[:start])
	return w.history[start:], parser
}

func (w *muxWindow) historyLimitLocked() int {
	if w.usesForegroundRedrawReplayLocked() || w.retainsConPtyNormalScreenLocked() {
		return windowFullReplayHistoryLimitBytes
	}
	return windowHistoryLimitBytes
}

func trimReplayHistoryForAttachWithParser(
	history []byte,
	historyStart terminalOutputParserSnapshot,
) []byte {
	if len(history) <= windowReplayLimitBytes && historyStart.isGround() {
		return history
	}
	start := 0
	if len(history) > windowReplayLimitBytes {
		start = len(history) - windowReplayLimitBytes
	}
	start = advanceReplayStartToTerminalGround(history, start, historyStart)
	if start >= len(history) {
		return nil
	}
	scanEnd := start + 2048
	if scanEnd > len(history) {
		scanEnd = len(history)
	}
	for i := start; i < scanEnd; i++ {
		switch history[i] {
		case '\x1b', '\n', '\r':
			return history[i:]
		}
	}
	start = advanceToUtf8Boundary(history, start)
	return history[start:]
}

// advanceReplayStartToTerminalGround moves a size-based replay cut past any
// escape sequence it bisects. In particular, starting inside a Kitty APC would
// render its base64 payload as text and scroll the image away from its anchor.
func advanceReplayStartToTerminalGround(
	data []byte,
	start int,
	scanner terminalOutputParserSnapshot,
) int {
	if start >= len(data) {
		return len(data)
	}
	scanner.observe(data[:start])
	for start < len(data) && !scanner.isGround() {
		scanner.observe(data[start : start+1])
		start++
	}
	return advanceToUtf8Boundary(data, start)
}

func terminalHistoryAtGroundBoundaries(
	data []byte,
	startState terminalOutputParserSnapshot,
) []byte {
	start := advanceReplayStartToTerminalGround(data, 0, startState)
	if start >= len(data) {
		return nil
	}
	data = data[start:]
	scanner := terminalOutputParserSnapshot{}
	lastGround := 0
	for i := range data {
		scanner.observe(data[i : i+1])
		if scanner.isGround() {
			lastGround = i + 1
		}
	}
	return data[:lastGround]
}

// sanitizeLegacyRestoreHistory discards a payload-like prefix from snapshots
// written before parser-boundary state was recorded. Ordinary short shell text
// is preserved, while a retained Kitty base64 tail is resumed at the first
// trustworthy terminal boundary.
func sanitizeLegacyRestoreHistory(data []byte) []byte {
	boundary := -1
	resume := -1
	for i, value := range data {
		switch value {
		case '\n', '\r':
			boundary = i
		case '\a':
			boundary = i
			resume = i + 1
		case '\x1b':
			boundary = i
			if i+1 < len(data) && data[i+1] == '\\' {
				resume = i + 2
			}
		}
		if boundary >= 0 {
			break
		}
	}
	prefixEnd := len(data)
	if boundary >= 0 {
		prefixEnd = boundary
	}
	if resume < 0 && !looksLikeKittyPayload(data[:prefixEnd]) {
		return data
	}
	if boundary < 0 {
		return nil
	}
	if resume >= 0 {
		return data[resume:]
	}
	return data[boundary:]
}

func looksLikeKittyPayload(data []byte) bool {
	if len(data) < 256 {
		return false
	}
	for _, value := range data {
		if base64DecodeValue[value] < 0 && value != '=' {
			return false
		}
	}
	return true
}

// advanceToUtf8Boundary moves start forward past any UTF-8 continuation bytes
// (0b10xxxxxx) so the returned slice begins on a valid UTF-8 starter. This
// prevents replay payloads from beginning in the middle of a multi-byte
// character, which would force strict UTF-8 decoders (such as Dart's
// default Utf8Decoder) to throw and drop the chunk that contained the next
// redraw frame.
func advanceToUtf8Boundary(data []byte, start int) int {
	if start < 0 {
		start = 0
	}
	limit := start + 4
	if limit > len(data) {
		limit = len(data)
	}
	for start < limit && data[start]&0xC0 == 0x80 {
		start++
	}
	return start
}

func stripFocusReportsFromAttachInput(data []byte) []byte {
	if len(data) < 3 || !bytes.Contains(data, []byte("\x1b[")) {
		return data
	}
	var output []byte
	copyStart := 0
	for i := 0; i+2 < len(data); i++ {
		if data[i] != '\x1b' || data[i+1] != '[' ||
			(data[i+2] != 'I' && data[i+2] != 'O') {
			continue
		}
		if output == nil {
			output = make([]byte, 0, len(data)-3)
		}
		output = append(output, data[copyStart:i]...)
		copyStart = i + 3
		i += 2
	}
	if output == nil {
		return data
	}
	output = append(output, data[copyStart:]...)
	return output
}

func (w *muxWindow) observeTerminalOutputStateLocked(data []byte) (bool, [][]byte) {
	parser := terminalOutputParserSnapshot{
		state:         w.terminalOutputState,
		bytes:         w.terminalOutputBytes,
		utf8Remaining: w.terminalOutputUtf8Remaining,
		oscPayload:    w.terminalOutputOscPayload,
		oscOverflow:   w.terminalOutputOscOverflow,
	}
	bell := parser.observe(data)
	w.terminalOutputState = parser.state
	w.terminalOutputBytes = parser.bytes
	w.terminalOutputUtf8Remaining = parser.utf8Remaining
	w.terminalOutputOscPayload = parser.oscPayload
	w.terminalOutputOscOverflow = parser.oscOverflow
	return bell, parser.oscComplete
}

func (p *terminalOutputParserSnapshot) observe(data []byte) (bell bool) {
	for _, value := range data {
		if p.utf8Remaining > 0 {
			if value&0xc0 == 0x80 {
				p.utf8Remaining--
				p.appendOscPayload(value)
				continue
			}
			p.utf8Remaining = 0
		}
		if remaining := utf8ContinuationCount(value); remaining > 0 {
			p.utf8Remaining = remaining
			p.appendOscPayload(value)
			continue
		}
		if value == 0x18 || value == 0x1a {
			p.reset()
			p.oscPayload = p.oscPayload[:0]
			p.oscOverflow = false
			continue
		}
		p.observeOscPayload(value)
		if value == '\a' && p.state <= terminalOutputParserCsi {
			bell = true
		}
		switch p.state {
		case terminalOutputParserGround:
			switch value {
			case '\x1b':
				p.state = terminalOutputParserEscape
			case 0x90, 0x98, 0x9e, 0x9f:
				p.state = terminalOutputParserString
			case 0x9b:
				p.state = terminalOutputParserCsi
			case 0x9d:
				p.state = terminalOutputParserOsc
				p.startOscPayload()
			}
		case terminalOutputParserEscape:
			switch {
			case value == '\x1b':
				p.state = terminalOutputParserEscape
			case value == '[':
				p.state = terminalOutputParserCsi
			case value == ']':
				p.state = terminalOutputParserOsc
				p.startOscPayload()
			case value == 'P' || value == 'X' || value == '^' || value == '_':
				p.state = terminalOutputParserString
			case value >= 0x20 && value <= 0x2f:
				p.state = terminalOutputParserEscapeIntermediate
			default:
				p.reset()
			}
		case terminalOutputParserEscapeIntermediate:
			switch {
			case value == '\x1b':
				p.state = terminalOutputParserEscape
			case value >= 0x20 && value <= 0x2f:
			case value >= 0x30 && value <= 0x7e:
				p.reset()
			default:
				p.reset()
			}
		case terminalOutputParserCsi:
			switch {
			case value == '\x1b':
				p.state = terminalOutputParserEscape
			case value >= 0x40 && value <= 0x7e:
				p.reset()
			}
		case terminalOutputParserOsc:
			switch value {
			case '\a', 0x9c:
				p.reset()
			case '\x1b':
				p.state = terminalOutputParserOscEscape
			}
		case terminalOutputParserOscEscape:
			switch value {
			case '\\', '\a', 0x9c:
				p.reset()
			case '\x1b':
				p.state = terminalOutputParserOscEscape
			default:
				p.state = terminalOutputParserOsc
			}
		case terminalOutputParserString:
			switch value {
			case 0x9c:
				p.reset()
			case '\x1b':
				p.state = terminalOutputParserStringEscape
			}
		case terminalOutputParserStringEscape:
			switch value {
			case '\\', 0x9c:
				p.reset()
			case '\x1b':
				p.state = terminalOutputParserStringEscape
			default:
				p.state = terminalOutputParserString
			}
		}
		if p.state != terminalOutputParserGround {
			p.bytes++
			if p.bytes > maxKittyGraphicsPendingBytes {
				p.reset()
			}
		}
	}
	return bell
}

// startOscPayload begins accumulating a new OSC payload, discarding any
// partial state from an aborted sequence.
func (p *terminalOutputParserSnapshot) startOscPayload() {
	p.oscPayload = p.oscPayload[:0]
	p.oscOverflow = false
}

// observeOscPayload tracks the payload of the OSC sequence being scanned,
// if any. Terminator conditions mirror the state machine above: BEL and ST
// terminate from either OSC state, and ESC \ terminates from the escaped
// state. ESC itself is never payload content. Callers route UTF-8
// continuation bytes through appendOscPayload so a 0x9c continuation never
// ends the capture early, matching the machine which consumes continuations
// without transitioning.
func (p *terminalOutputParserSnapshot) observeOscPayload(value byte) {
	if p.state != terminalOutputParserOsc &&
		p.state != terminalOutputParserOscEscape {
		return
	}
	if value == '\x1b' {
		return
	}
	if value == '\a' || value == 0x9c ||
		(p.state == terminalOutputParserOscEscape && value == '\\') {
		if !p.oscOverflow && len(p.oscComplete) < maxNotificationOscComplete {
			completed := make([]byte, len(p.oscPayload))
			copy(completed, p.oscPayload)
			p.oscComplete = append(p.oscComplete, completed)
		}
		p.oscPayload = p.oscPayload[:0]
		p.oscOverflow = false
		return
	}
	p.appendOscPayload(value)
}

// appendOscPayload accumulates one content byte, dropping the sequence on
// overflow. Bytes outside an OSC sequence are ignored.
func (p *terminalOutputParserSnapshot) appendOscPayload(value byte) {
	if p.state != terminalOutputParserOsc &&
		p.state != terminalOutputParserOscEscape {
		return
	}
	if p.oscOverflow {
		return
	}
	if len(p.oscPayload) >= maxNotificationOscPayloadBytes {
		p.oscOverflow = true
		p.oscPayload = p.oscPayload[:0]
		return
	}
	p.oscPayload = append(p.oscPayload, value)
}

// terminalOutputReplacesScreen identifies redraws that replace the previous
// screen. A cursor move, line erase, or scrollback-only erase is not enough:
// incremental renderers still depend on cells outside that update. Parse in
// terminal ground state so strings and UTF-8 cannot masquerade as controls.
func terminalOutputReplacesScreen(data []byte, parser terminalOutputParserSnapshot) bool {
	for index := 0; index < len(data); {
		if parser.isGround() {
			if bytes.HasPrefix(data[index:], []byte("\x1bc")) {
				return true
			}
			if end, params, final, ok := controlSequenceAt(data, index); ok {
				// ED 0/1 depend on the cursor and origin mode. Only ED 2 is
				// an unconditional screen erase; ED 3 erases scrollback.
				if final == 'J' && params == "2" {
					return true
				}
				// Alternate-screen mode changes select a different buffer even
				// without an erase. The old buffer is not a base for its output.
				if (final == 'h' || final == 'l') && strings.HasPrefix(params, "?") {
					for _, mode := range strings.Split(params[1:], ";") {
						switch mode {
						case "47", "1047", "1049":
							return true
						}
					}
				}
				parser.observe(data[index:end])
				index = end
				continue
			}
		}
		parser.observe(data[index : index+1])
		index++
	}
	return false
}

func terminalOutputHasVisibleContent(data []byte) bool {
	parser := terminalOutputParserSnapshot{}
	rendition := terminalRenditionSnapshot{}
	for index := 0; index < len(data); {
		if parser.state != terminalOutputParserGround ||
			parser.utf8Remaining > 0 {
			parser.observe(data[index : index+1])
			index++
			continue
		}
		end, control, kitty := kittyGraphicsControlAt(data, index)
		if kitty && end > 0 {
			action := parseKittyControl(control)["a"]
			if action == "T" || action == "p" || action == "a" || action == "c" {
				return true
			}
			parser.observe(data[index:end])
			index = end
			continue
		}
		if kitty {
			// The APC is truncated, or terminated in a way the Kitty scanner
			// does not model (a CAN/SUB cancellation). Hand the bytes to the
			// byte-wise parser, which does track those, instead of giving up on
			// the rest of the buffer: text after a cancelled APC still paints.
			parser.observe(data[index : index+1])
			index++
			continue
		}
		if csiEnd, params, final, ok := controlSequenceAt(data, index); ok {
			if final == 'm' {
				rendition.observeSelectGraphicRendition(params)
			}
			parser.observe(data[index:csiEnd])
			index = csiEnd
			continue
		}
		value := data[index]
		if value < 0x20 || value == 0x7f || (value >= 0x80 && value < 0xa0) {
			parser.observe(data[index : index+1])
			index++
			continue
		}
		r, size := utf8.DecodeRune(data[index:])
		if r == utf8.RuneError && size == 1 {
			parser.observe(data[index : index+1])
			index++
			continue
		}
		if !unicode.IsSpace(r) || rendition.paintsWhitespace() {
			return true
		}
		parser.observe(data[index : index+size])
		index += size
	}
	return false
}

// terminalRenditionSnapshot tracks the subset of SGR state that makes a run of
// spaces paint visible cells. Whitespace is only invisible under the default
// rendition: with a non-default background, reverse video, an underline, a
// strike-through, or an overline the same spaces are a real frame, so the
// emptiness check must not discard them and restore stale history instead.
type terminalRenditionSnapshot struct {
	background bool
	reverse    bool
	underline  bool
	strike     bool
	overline   bool
}

func (r terminalRenditionSnapshot) paintsWhitespace() bool {
	return r.background || r.reverse || r.underline || r.strike || r.overline
}

func (r *terminalRenditionSnapshot) observeSelectGraphicRendition(
	params string,
) {
	if params != "" && params[0] >= 0x3c && params[0] <= 0x3f {
		// Private forms such as CSI > 4 ; 2 m (modifyOtherKeys) are not SGR.
		return
	}
	fields := strings.Split(params, ";")
	for index := 0; index < len(fields); index++ {
		field := fields[index]
		base := field
		sub := ""
		if colon := strings.IndexByte(field, ':'); colon >= 0 {
			base = field[:colon]
			sub = field[colon+1:]
		}
		code := 0
		if base != "" {
			parsed, err := strconv.Atoi(base)
			if err != nil {
				continue
			}
			code = parsed
		}
		switch {
		case code == 0:
			*r = terminalRenditionSnapshot{}
		case code == 4:
			r.underline = sub != "0"
		case code == 7:
			r.reverse = true
		case code == 9:
			r.strike = true
		case code == 21:
			r.underline = true
		case code == 24:
			r.underline = false
		case code == 27:
			r.reverse = false
		case code == 29:
			r.strike = false
		case code == 38 || code == 48:
			if code == 48 {
				r.background = true
			}
			if sub != "" {
				// Colon sub-parameter form keeps the color in this field.
				break
			}
			if index+1 < len(fields) {
				switch fields[index+1] {
				case "5":
					index += 2
				case "2":
					index += 4
				}
			}
		case code >= 40 && code <= 47:
			r.background = true
		case code == 49:
			r.background = false
		case code == 53:
			r.overline = true
		case code == 55:
			r.overline = false
		case code >= 100 && code <= 107:
			r.background = true
		}
	}
}

// controlSequenceAt reports the extent, parameter bytes, and final byte of a
// complete CSI sequence starting at start. It returns ok=false when the bytes
// are not a CSI introducer or the sequence is truncated, leaving those bytes to
// the byte-wise parser.
func controlSequenceAt(
	data []byte,
	start int,
) (end int, params string, final byte, ok bool) {
	from := 0
	switch {
	case start+1 < len(data) &&
		data[start] == '\x1b' &&
		data[start+1] == '[':
		from = start + 2
	case data[start] == 0x9b:
		from = start + 1
	default:
		return 0, "", 0, false
	}
	for index := from; index < len(data); index++ {
		value := data[index]
		if value >= 0x40 && value <= 0x7e {
			return index + 1, string(data[from:index]), value, true
		}
		if value < 0x20 || value > 0x3f {
			return 0, "", 0, false
		}
	}
	return 0, "", 0, false
}

func kittyGraphicsControlAt(
	data []byte,
	start int,
) (end int, control string, recognized bool) {
	if start+2 < len(data) &&
		data[start] == '\x1b' &&
		data[start+1] == '_' &&
		data[start+2] == 'G' {
		return kittyGraphicsControlExtent(data, start, start+3)
	}
	if start+1 >= len(data) || data[start] != 0x9f || data[start+1] != 'G' {
		return 0, "", false
	}
	return kittyGraphicsControlExtent(data, start, start+2)
}

// kittyGraphicsControlExtent finds the ST that closes a Kitty APC sequence whose
// payload begins at from, accepting both the 7-bit "ESC \" and 8-bit 0x9c
// terminators, and returns the control (pre-payload) portion.
func kittyGraphicsControlExtent(
	data []byte,
	start int,
	from int,
) (end int, control string, recognized bool) {
	to := -1
	for index := from; index < len(data); index++ {
		if data[index] == 0x18 || data[index] == 0x1a {
			// CAN/SUB cancel the APC. Report it as unresolved so the caller
			// hands the bytes to the byte-wise parser, which models the
			// cancellation; scanning on to a later ST would swallow the visible
			// text that follows the cancelled sequence.
			return -1, "", true
		}
		switch {
		case data[index] == 0x9c:
			end = index + 1
			to = index
		case index+1 < len(data) &&
			data[index] == '\x1b' &&
			data[index+1] == '\\':
			end = index + 2
			to = index
		}
		if end > 0 {
			break
		}
	}
	if end == 0 {
		return -1, "", true
	}
	if semi := bytes.IndexByte(data[from:to], ';'); semi >= 0 {
		to = from + semi
	}
	return end, string(data[from:to]), true
}

func (p *terminalOutputParserSnapshot) reset() {
	p.state = terminalOutputParserGround
	p.bytes = 0
}

func (p terminalOutputParserSnapshot) isGround() bool {
	return p.state == terminalOutputParserGround && p.utf8Remaining == 0
}

func (w *muxWindow) terminalOutputIsGroundLocked() bool {
	return terminalOutputParserSnapshot{
		state:         w.terminalOutputState,
		utf8Remaining: w.terminalOutputUtf8Remaining,
	}.isGround()
}

func (w *muxWindow) stripLocallyAnsweredThemeQueriesLocked(chunk []byte, hint []byte) []byte {
	utf8Remaining := w.attachUtf8Remaining
	if w.kittyClipboard.discarding {
		// What follows the dropped packet starts afresh.
		utf8Remaining = 0
	}
	chunk = w.skipDiscardedKittyClipboardOscLocked(chunk)
	if len(chunk) == 0 && len(w.attachOscBuffer) == 0 {
		w.attachUtf8Remaining = utf8Remaining
		return chunk
	}
	data := chunk
	leadingUtf8Prefix := leadingUtf8ContinuationPrefix(chunk, utf8Remaining)
	if len(w.attachOscBuffer) > 0 {
		combined := make([]byte, 0, len(w.attachOscBuffer)+len(chunk))
		combined = append(combined, w.attachOscBuffer...)
		combined = append(combined, chunk...)
		data = combined
		leadingUtf8Prefix = 0
		w.attachOscBuffer = nil
	}
	w.attachUtf8Remaining = nextQueryUtf8Remaining(data, utf8Remaining, leadingUtf8Prefix)

	var responses map[string][]byte
	answerable := func(queryKeys []string) bool {
		if len(queryKeys) == 0 || len(hint) == 0 {
			return false
		}
		if responses == nil {
			responses = themeHintResponseMap(hint)
			if len(responses) == 0 {
				return false
			}
		}
		for _, key := range queryKeys {
			if len(responses[key]) == 0 {
				return false
			}
		}
		return true
	}

	var output []byte
	copyStart := 0
	for i := 0; i < len(data); {
		csiParams := -1
		payloadStart := -1
		switch {
		case data[i] == 0x9b || data[i] == 0x9d:
			// The C1 forms of CSI and OSC, unless the byte continues a
			// character.
			if i >= leadingUtf8Prefix && !isUtf8ContinuationAt(data, i) {
				if data[i] == 0x9b {
					csiParams = i + 1
				} else {
					payloadStart = i + 1
				}
			}
		case data[i] == '\x1b' && i+1 < len(data) && data[i+1] == '[':
			csiParams = i + 2
		case data[i] == '\x1b' && i+1 < len(data) && data[i+1] == ']':
			payloadStart = i + 2
		}
		if csiParams >= 0 {
			// Visibility reports belong to MonkeyMux (terminal_visibility.go):
			// the mode, its query and its DECRQM never reach the terminal,
			// in either CSI form.
			end := csiSequenceEnd(data, csiParams)
			if end < 0 {
				if visibilityCsiMayFollow(data[i:]) &&
					w.storeAttachPartialOscLocked(data[i:]) {
					if output == nil {
						return data[:i]
					}
					output = append(output, data[copyStart:i]...)
					return output
				}
				i++
				continue
			}
			if replacement, ok := visibilityCsiReplacement(data[i : end+1]); ok {
				if output == nil {
					output = make([]byte, 0, len(data))
				}
				output = append(output, data[copyStart:i]...)
				output = append(output, replacement...)
				copyStart = end + 1
				i = end + 1
				continue
			}
			i++
			continue
		}
		if payloadStart < 0 {
			if data[i] == '\x1b' && i+1 >= len(data) && w.storeAttachPartialOscLocked(data[i:]) {
				if output == nil {
					return data[:i]
				}
				output = append(output, data[copyStart:i]...)
				return output
			}
			i++
			continue
		}
		if resume, cancelled := kittyClipboardOscCancelled(data[payloadStart:]); cancelled {
			// The terminal abandons the packet there and goes on with what
			// follows as ordinary output.
			if output == nil {
				output = make([]byte, 0, len(data))
			}
			output = append(output, data[copyStart:i]...)
			copyStart = payloadStart + resume
			i = copyStart
			continue
		}
		payloadEnd, terminatorLength, ok := findOscTerminator(data[payloadStart:])
		if !ok {
			if w.storeAttachPartialOscLocked(data[i:]) ||
				w.discardKittyClipboardOscLocked(data[payloadStart:]) {
				if output == nil {
					return data[:i]
				}
				output = append(output, data[copyStart:i]...)
				return output
			}
			break
		}
		sequenceEnd := payloadStart + payloadEnd + terminatorLength
		payload := data[payloadStart : payloadStart+payloadEnd]
		if isKittyClipboardOscPayload(payload) {
			if output == nil {
				output = make([]byte, 0, len(data))
			}
			output = append(output, data[copyStart:i]...)
			output = append(output, w.forwardKittyClipboardLocked(
				payload,
				data[payloadStart+payloadEnd:sequenceEnd],
			)...)
			copyStart = sequenceEnd
			i = sequenceEnd
			continue
		}
		privatePiIdentity := bytes.HasPrefix(payload, []byte("1337;MonkeyMuxPi=")) ||
			bytes.HasPrefix(payload, []byte("1337;"+monkeyMuxAgentIdentityOSCPrefix))
		queryKeys := themeQueryKeysFromOscPayload(string(payload))
		// MonkeyMux answers exactly the OSC 7501 queries it removes here, so
		// none is answered twice.
		programStatusQuery := isProgramStatusQueryPayload(payload)
		if !privatePiIdentity && !programStatusQuery && !answerable(queryKeys) {
			i = sequenceEnd
			continue
		}
		if programStatusQuery {
			w.programStatusQueries++
		}
		if output == nil {
			output = make([]byte, 0, len(data)-(sequenceEnd-i))
		}
		output = append(output, data[copyStart:i]...)
		copyStart = sequenceEnd
		i = sequenceEnd
	}
	if output == nil {
		return data
	}
	output = append(output, data[copyStart:]...)
	return output
}

func (w *muxWindow) storeAttachPartialOscLocked(data []byte) bool {
	if len(data) > attachPartialOscLimitBytes(data) {
		w.attachOscBuffer = nil
		return false
	}
	w.attachOscBuffer = append(w.attachOscBuffer[:0], data...)
	return true
}

// withheldAttachOscSuffixTrimmedLocked removes from a replay the partial OSC
// that stripLocallyAnsweredThemeQueriesLocked is still holding back from the
// live stream, so the replay ends exactly where the live stream did.
//
// The buffer exists so a colour query split across two PTY reads can still be
// recognised (and stripped) when its tail arrives, which means its leading
// bytes are withheld from the forwarded output until then. appendHistoryLocked
// records the whole chunk regardless, so a replay built straight from history
// would hand the client bytes the live stream is about to send again. A
// duplicated `ESC` is not cosmetic: `ESC ESC ] 8 ; ...` makes the terminal
// consume both escapes and print the rest of the hyperlink introducer as
// literal text.
//
// Trimming the replay rather than dropping the buffer keeps this correct for
// every client. A replay is built per client, so releasing window-global state
// when one client reattaches would strand the clients that never saw it, and a
// replay whose history was trimmed away entirely (which
// trimReplayHistoryForAttachWithParser does when it finds no terminal ground
// state — the very case that fills this buffer) would strand all of them.
func (w *muxWindow) withheldAttachOscSuffixTrimmedLocked(
	history []byte,
) []byte {
	if w == nil || len(w.attachOscBuffer) == 0 {
		return history
	}
	if !bytes.HasSuffix(history, w.attachOscBuffer) {
		return history
	}
	return history[:len(history)-len(w.attachOscBuffer)]
}

func stripTerminalQueriesFromReplay(data []byte) []byte {
	if len(data) == 0 {
		return data
	}

	var output []byte
	copyStart := 0
	// Keyboard-mode changes after the last full reset rebuild the window's
	// state from scratch and are kept; earlier ones are replaced by the
	// replay's own restore, which that reset would otherwise erase.
	lastReset := bytes.LastIndex(data, []byte("\x1bc"))
	for i := 0; i < len(data); {
		sequenceEnd, isQuery, incomplete, recognized :=
			terminalQuerySequenceAt(data, i)
		if incomplete {
			break
		}
		if !recognized {
			i++
			continue
		}
		if replacement, ok := visibilityCsiReplacement(data[i:sequenceEnd]); ok {
			if output == nil {
				output = make([]byte, 0, len(data))
			}
			output = append(output, data[copyStart:i]...)
			output = append(output, replacement...)
			copyStart = sequenceEnd
			i = sequenceEnd
			continue
		}
		shouldStrip := isQuery ||
			isReplayUnsafeOscNotificationSequence(data[i:sequenceEnd]) ||
			isKittyClipboardOscSequence(data[i:sequenceEnd]) ||
			((lastReset < 0 || i < lastReset) &&
				isKeyboardModeSequence(data[i:sequenceEnd]))
		if !shouldStrip {
			if silenced := silencedKittyReplayCommand(
				data[i:sequenceEnd],
			); silenced != nil {
				if output == nil {
					output = make([]byte, 0, len(data)+4)
				}
				output = append(output, data[copyStart:i]...)
				output = append(output, silenced...)
				copyStart = sequenceEnd
			}
			i = sequenceEnd
			continue
		}
		if output == nil {
			output = make([]byte, 0, len(data)-(sequenceEnd-i))
		}
		output = append(output, data[copyStart:i]...)
		copyStart = sequenceEnd
		i = sequenceEnd
	}
	if output == nil {
		return data
	}
	output = append(output, data[copyStart:]...)
	return output
}

func terminalQueryResponseCount(data []byte) int {
	count := 0
	for index := 0; index < len(data); {
		sequenceEnd, isQuery, incomplete, recognized :=
			terminalQuerySequenceAt(data, index)
		if incomplete {
			break
		}
		if !recognized {
			index++
			continue
		}
		if isQuery {
			count += terminalQuerySequenceResponseCount(
				data[index:sequenceEnd],
			)
		}
		index = sequenceEnd
	}
	return count
}

// dcsCapabilityCount counts the ";"-separated capability names in an XTGETTCAP
// query or reply payload after its prefix.
func dcsCapabilityCount(fields []byte) int {
	count := 0
	for _, capability := range bytes.Split(fields, []byte{';'}) {
		if len(capability) > 0 {
			count++
		}
	}
	return count
}

func terminalQuerySequenceResponseCount(sequence []byte) int {
	payloadStart := 0
	osc := false
	dcs := false
	switch {
	case len(sequence) >= 2 &&
		sequence[0] == '\x1b' &&
		sequence[1] == ']':
		payloadStart = 2
		osc = true
	case len(sequence) >= 1 && sequence[0] == 0x9d:
		payloadStart = 1
		osc = true
	case len(sequence) >= 2 &&
		sequence[0] == '\x1b' &&
		sequence[1] == 'P':
		payloadStart = 2
		dcs = true
	case len(sequence) >= 1 && sequence[0] == 0x90:
		payloadStart = 1
		dcs = true
	default:
		return 1
	}
	findTerminator := findStringTerminator
	if osc {
		findTerminator = findOscTerminator
	}
	end, _, ok := findTerminator(sequence[payloadStart:])
	if !ok {
		return 1
	}
	payload := sequence[payloadStart : payloadStart+end]
	if dcs {
		if !bytes.HasPrefix(payload, []byte("+q")) {
			return 1
		}
		return dcsCapabilityCount(payload[2:])
	}
	code, value, ok := strings.Cut(
		string(payload),
		";",
	)
	if !ok || code != "4" {
		return 1
	}
	args := strings.Split(value, ";")
	count := 0
	for index := 0; index+1 < len(args); index += 2 {
		paletteIndex, err := strconv.Atoi(strings.TrimSpace(args[index]))
		if err != nil ||
			paletteIndex < 0 ||
			paletteIndex > 255 ||
			strings.TrimSpace(args[index+1]) != "?" {
			continue
		}
		count++
	}
	if count == 0 {
		return 1
	}
	return count
}

func terminalResponseSequenceExpectationCount(sequence []byte) int {
	payloadStart := 0
	switch {
	case len(sequence) >= 2 &&
		sequence[0] == '\x1b' &&
		sequence[1] == 'P':
		payloadStart = 2
	case len(sequence) >= 1 && sequence[0] == 0x90:
		payloadStart = 1
	default:
		return 1
	}
	end, _, ok := findStringTerminator(sequence[payloadStart:])
	if !ok {
		return 1
	}
	payload := sequence[payloadStart : payloadStart+end]
	if !bytes.HasPrefix(payload, []byte("0+r")) &&
		!bytes.HasPrefix(payload, []byte("1+r")) {
		return 1
	}
	if count := dcsCapabilityCount(payload[3:]); count > 0 {
		return count
	}
	return 1
}

// cursorPositionQuery asks the terminal where the cursor is (DSR 6). Programs
// that lay out relative to the cursor, Codex for one, send it after every
// resize and draw nothing until the answer arrives.
const cursorPositionQuery = "\x1b[6n"

// extendedCursorPositionQuery is DECXCPR, answered as CSI ? row ; col R.
const extendedCursorPositionQuery = "\x1b[?6n"

// heldCursorQueriesLocked returns the byte ranges of the cursor position
// queries in chunk that MonkeyMux answers itself from the screen model, because
// a redraw or a chat is holding output from every attached terminal.
//
// Held, such a query reaches the terminal only when the pause ends, so the
// program cannot draw the temporary size until then and its frame arrives
// after the transaction that was meant to hide it, then its real frame one
// round trip later: the picture visibly shifts and shifts back. The terminal's
// own answer would be stale besides, since it has not seen the held bytes,
// while the screen model has absorbed every one of them.
//
// Only queries ahead of every other query qualify, and only while the window
// holds or queues no other query for the terminal, so a local answer does not
// overtake the terminal's answer to an earlier one. Callers check that the
// window is active and attached, that no attached terminal still owes it a
// reply (terminalOwesRepliesLocked), and call this before the chunk is
// observed.
func (w *muxWindow) heldCursorQueriesLocked(chunk []byte) [][2]int {
	if w.holdsTerminalQueriesLocked() {
		return nil
	}
	return w.leadingCursorQueriesLocked(chunk, true, false)
}

// holdsTerminalQueriesLocked reports whether the window holds or queues a
// query for the terminal, whose reply a local answer must not overtake.
func (w *muxWindow) holdsTerminalQueriesLocked() bool {
	return len(w.redrawForwardingQueryBuffer) > 0 ||
		len(w.secondaryQueryCarry) > 0 ||
		len(w.attachOscBuffer) > 0 ||
		len(w.pendingTerminalQueryCarry) > 0 ||
		len(w.pendingTerminalQueries) > 0 ||
		len(w.pendingTerminalQueriesInFlight) > 0
}

// conPtyCursorQueriesLocked returns the byte ranges of the cursor position
// queries in a ConPTY window's chunk that MonkeyMux answers itself from the
// screen model. ordered reports that no reply to an earlier query is still to
// come: the window holds no query for the terminal and none is owed.
//
// ConPTY asks the terminal where the cursor is (CSI 6 n) when a program reads
// its console cursor after output ConPTY passed through without interpreting,
// which Codex does after every resize. It keeps the program waiting for the
// answer and gives up after half a second; an answer that arrives later is
// handed to the program as input, where it can show up as typed text
// ("[28;35R" in Codex's composer). The terminal's answer is never sooner than
// a network round trip, and a redraw pause, a reply the terminal still owes,
// or the window not being shown (whose queries wait until it is) makes it
// later still. A phone keyboard opening or closing resizes the window several
// times in a row.
//
// ConPTY takes the answer to its own query out of its input, so it cannot be
// out of order with the program's replies, and an earlier query does not hold
// a CSI 6 n back. ConPTY never asks with DECXCPR (CSI ? 6 n), so that query is
// the program's own and is answered locally only when ordered. A program's
// query may also be waiting behind another in the same output, so the scan
// stops at the first other query in the chunk. Call this before the chunk is
// observed.
func (w *muxWindow) conPtyCursorQueriesLocked(chunk []byte, ordered bool) [][2]int {
	return w.leadingCursorQueriesLocked(chunk, ordered && !w.holdsTerminalQueriesLocked(), true)
}

// leadingCursorQueriesLocked returns the byte ranges of the cursor position
// queries in chunk ahead of every other query. DECXCPR counts as a cursor
// position query only with extended; otherwise it ends the scan like any
// other query.
//
// The query scanner does not know every string or sequence the screen model
// is inside, so it starts only between sequences: with toGround, where the
// window's output parser, carried into chunk, next reaches ground (a read can
// end inside a control string or sequence); otherwise nothing is returned
// unless chunk starts there. appendHistoryReportingCursorLocked checks each
// query in turn.
func (w *muxWindow) leadingCursorQueriesLocked(chunk []byte, extended bool, toGround bool) [][2]int {
	start := 0
	if !w.terminalOutputIsGroundLocked() {
		if !toGround {
			return nil
		}
		parser := terminalOutputParserSnapshot{
			state:         w.terminalOutputState,
			utf8Remaining: w.terminalOutputUtf8Remaining,
		}
		for start < len(chunk) && !parser.isGround() {
			parser.observe(chunk[start : start+1])
			start++
		}
		// Completing a character ends no sequence.
		if !parser.isGround() ||
			(w.terminalOutputState != terminalOutputParserGround &&
				w.completesTerminalQueryLocked(chunk[:start])) {
			return nil
		}
	}
	leadingUtf8Prefix := leadingUtf8ContinuationPrefix(
		chunk,
		w.queryUtf8Remaining,
	)
	var queries [][2]int
	for i := start; i < len(chunk); {
		end, isQuery, incomplete, recognized :=
			terminalQuerySequenceAtWithUtf8Prefix(chunk, i, leadingUtf8Prefix)
		if incomplete {
			break
		}
		if !recognized {
			i++
			continue
		}
		if isQuery {
			if query := string(chunk[i:end]); query != cursorPositionQuery &&
				(!extended || query != extendedCursorPositionQuery) {
				break
			}
			queries = append(queries, [2]int{i, end})
		}
		i = end
	}
	return queries
}

// completesTerminalQueryLocked reports whether rest completes a query the
// window's history ends inside of, or might: one the terminal answers, whose
// reply a later local answer must not overtake. A sequence that began too
// long ago to find counts as one.
func (w *muxWindow) completesTerminalQueryLocked(rest []byte) bool {
	const lookBehind = 4096
	tail := w.history[max(0, len(w.history)-lookBehind):]
	// The sequence's introducer; an ESC that ends a string comes after it.
	start := len(tail)
	for {
		start = bytes.LastIndexByte(tail[:start], 0x1b)
		if start < 0 {
			return true
		}
		if start+1 < len(tail) && bytes.IndexByte([]byte("[]P_^X"), tail[start+1]) >= 0 {
			break
		}
	}
	sequence := append(append([]byte(nil), tail[start:]...), rest...)
	// A query MonkeyMux answers itself counts too: its reply is queued after
	// the chunk's cursor reports, which would overtake it.
	_, isQuery, incomplete, recognized := terminalQuerySequenceAtWithUtf8Prefix(sequence, 0, 0)
	return !recognized || incomplete || isQuery
}

// terminalOwesRepliesLocked reports whether an attached terminal still owes
// windowID the reply to a query: one queued to it, sent and awaited, or
// received but not yet written to the window.
func (s *muxServer) terminalOwesRepliesLocked(windowID string) bool {
	now := time.Now()
	for _, client := range s.attachClients {
		if client.owesTerminalReplies(windowID, now) {
			return true
		}
	}
	// A removed client's input worker can still be writing replies it
	// received before it went away.
	for client := range s.detachedReplyClients {
		if !client.deliversReplies() {
			delete(s.detachedReplyClients, client)
		} else if client.owesTerminalReplies(windowID, now) {
			return true
		}
	}
	return false
}

// withoutByteRanges returns data with the ascending, disjoint ranges removed.
func withoutByteRanges(data []byte, ranges [][2]int) []byte {
	if len(ranges) == 0 {
		return data
	}
	output := make([]byte, 0, len(data))
	start := 0
	for _, r := range ranges {
		output = append(output, data[start:r[0]]...)
		start = r[1]
	}
	return append(output, data[start:]...)
}

func (w *muxWindow) secondaryAttachOutputLocked(chunk []byte) []byte {
	out, _ := w.secondaryAttachOutputForLocked(chunk, true)
	return out
}

// secondaryAttachOutputForLocked extracts forwarded terminal queries and
// tracks split query carry/UTF-8 state. When buildSecondary is true, it also
// returns chunk with terminal queries and Kitty clipboard OSCs removed,
// allocating an output buffer lazily only when bytes are actually stripped.
func (w *muxWindow) secondaryAttachOutputForLocked(chunk []byte, buildSecondary bool) ([]byte, bool) {
	w.lastForwardedTerminalQueries = w.lastForwardedTerminalQueries[:0]
	if len(chunk) == 0 && len(w.secondaryQueryCarry) == 0 {
		return chunk, false
	}
	data := chunk
	previousUtf8Remaining := w.queryUtf8Remaining
	leadingUtf8Prefix := leadingUtf8ContinuationPrefix(
		data,
		previousUtf8Remaining,
	)
	w.queryUtf8Remaining = 0
	if len(w.secondaryQueryCarry) > 0 {
		combined := make([]byte, 0, len(w.secondaryQueryCarry)+len(chunk))
		combined = append(combined, w.secondaryQueryCarry...)
		combined = append(combined, chunk...)
		data = combined
		w.secondaryQueryCarry = nil
		leadingUtf8Prefix = 0
	}

	var output []byte
	copyStart := 0
	hasQuery := false
	for i := 0; i < len(data); {
		sequenceEnd, isQuery, incomplete, recognized :=
			terminalQuerySequenceAtWithUtf8Prefix(
				data,
				i,
				leadingUtf8Prefix,
			)
		if incomplete {
			w.queryUtf8Remaining = 0
			if !w.storeSecondaryQueryCarryLocked(data[i:]) {
				if !buildSecondary {
					return nil, hasQuery
				}
				if output == nil {
					return data, hasQuery
				}
				output = append(output, data[copyStart:]...)
				return output, hasQuery
			}
			if !buildSecondary {
				return nil, hasQuery
			}
			if output == nil {
				return data[:i], hasQuery
			}
			output = append(output, data[copyStart:i]...)
			return output, hasQuery
		}
		if !recognized {
			i++
			continue
		}
		if isQuery {
			hasQuery = true
			if len(w.lastForwardedTerminalQueries)+sequenceEnd-i <=
				pendingTerminalQueryLimitBytes {
				w.lastForwardedTerminalQueries = append(
					w.lastForwardedTerminalQueries,
					data[i:sequenceEnd]...,
				)
			}
			if buildSecondary {
				if output == nil {
					output = make([]byte, 0, len(data)-(sequenceEnd-i))
				}
				output = append(output, data[copyStart:i]...)
				copyStart = sequenceEnd
			}
		} else if buildSecondary && isKittyClipboardOscSequence(data[i:sequenceEnd]) {
			// Clipboard requests go to the primary client alone, which
			// answers them.
			if output == nil {
				output = make([]byte, 0, len(data)-(sequenceEnd-i))
			}
			output = append(output, data[copyStart:i]...)
			copyStart = sequenceEnd
		}
		i = sequenceEnd
	}
	w.queryUtf8Remaining = nextQueryUtf8Remaining(
		data,
		previousUtf8Remaining,
		leadingUtf8Prefix,
	)
	if !buildSecondary {
		return nil, hasQuery
	}
	if output == nil {
		return data, hasQuery
	}
	output = append(output, data[copyStart:]...)
	return output, hasQuery
}

func (w *muxWindow) storeSecondaryQueryCarryLocked(data []byte) bool {
	if len(data) > oscBufferLimitBytes {
		w.secondaryQueryCarry = nil
		return false
	}
	w.secondaryQueryCarry = append(w.secondaryQueryCarry[:0], data...)
	return true
}

// kittyGraphicsEvent is a complete retained Kitty root, animation command, or
// hard image-data delete in its original stream order.
type kittyGraphicsEvent struct {
	id          string
	imageNumber string
	buf         []byte
	animation   bool
	delete      bool
	mappingOnly bool
	// control holds the keys of a delete or a placement event; placement
	// marks a display command, or the relative placement an a=T root makes.
	control   map[string]string
	placement bool
	// offset and end are where the command starts and ends in the scanned
	// data.
	offset int
	end    int
}

// scanKittyTransmissions parses complete Kitty graphics events from the front of
// data. It returns retained roots (a=T rewritten to a=t), animation commands and
// hard deletes in stream order, plus the number of leading bytes fully consumed.
// data[consumed:] is the trailing remainder, which either is empty or begins an
// incomplete transmission and must be prepended to the next chunk.
//
// Non-graphics bytes are consumed and discarded; the remainder therefore never
// accumulates ordinary terminal output.
func scanKittyTransmissions(
	data []byte,
) (events []kittyGraphicsEvent, consumed int) {
	i := 0
	for i < len(data) {
		if data[i] != '\x1b' {
			i++
			consumed = i
			continue
		}
		// data[i] == ESC. A graphics command is ESC _ G.
		if i+2 >= len(data) {
			// Not enough bytes to tell. If it cannot become "_G", consume the
			// ESC; otherwise carry the partial introducer forward.
			if i+1 < len(data) && data[i+1] != '_' {
				i++
				consumed = i
				continue
			}
			return events, i
		}
		if data[i+1] != '_' || data[i+2] != 'G' {
			i++
			consumed = i
			continue
		}
		end, buf, id, imageNumber, isDelete, isAnimation, ok :=
			assembleKittyTransmission(data, i)
		if !ok {
			// Incomplete transmission: carry everything from here forward.
			return events, i
		}
		if isDelete {
			args := parseKittyControl(kittyControl(data, i, end))
			events = append(events, kittyGraphicsEvent{
				id: id, imageNumber: imageNumber, delete: true, control: args,
				offset: i, end: end,
			})
		} else if buf != nil {
			args := parseKittyControl(kittyControl(data, i, kittyApcEnd(data, i)))
			events = append(events, kittyGraphicsEvent{
				id: id, imageNumber: imageNumber, buf: buf, animation: isAnimation,
				control: args, offset: i, end: end,
			})
			if !isAnimation {
				// An a=T root placed relative to a parent replays as an
				// a=p after the image, since the root itself replays as a=t.
				// Only a root with an explicit image id can be placed again
				// by id.
				if args["a"] == "T" && kittyNonZero(args["P"]) &&
					!kittyNonZero(args["U"]) && kittyIDValue(args["i"]) != "" {
					events = append(events, kittyGraphicsEvent{
						control: args, placement: true, offset: i,
					})
				}
			}
		} else {
			args := parseKittyControl(kittyControl(data, i, end))
			if args["a"] == "p" && args["i"] != "" && args["I"] != "" {
				events = append(events, kittyGraphicsEvent{
					id: args["i"], imageNumber: args["I"], mappingOnly: true,
					offset: i,
				})
			} else if args["a"] == "p" {
				events = append(events, kittyGraphicsEvent{
					control: args, placement: true, offset: i,
				})
			}
		}
		i = end
		consumed = end
	}
	return events, consumed
}

// assembleKittyTransmission parses a (possibly multi-chunk) Kitty graphics
// command beginning at start. It returns the index just past the final APC, the
// store-only transmission bytes (nil for non-transmissions), the image id, an
// isDelete flag for a=d commands, and ok=false if the command is incomplete and
// needs more bytes. a=T is downgraded to a=t so replay never draws or moves the
// cursor.
func assembleKittyTransmission(
	data []byte,
	start int,
) (
	end int,
	buf []byte,
	id string,
	imageNumber string,
	isDelete bool,
	isAnimation bool,
	ok bool,
) {
	apcEnd := kittyApcEnd(data, start)
	if apcEnd < 0 {
		return 0, nil, "", "", false, false, false
	}
	args := parseKittyControl(kittyControl(data, start, apcEnd))
	action := args["a"]
	if action == "" {
		action = "t"
	}
	switch action {
	case "d":
		// Every delete reaches the retained placements; which ones also free
		// retained image data is decided when the event is applied.
		return apcEnd, nil, args["i"], args["I"], true, false, true
	case "t", "T":
		// An image transmission; assemble continuation chunks below.
		buf = append(buf, rewriteKittyReplayCommand(data[start:apcEnd], true)...)
	case "f":
		// Animation frame payloads use the same continuation rules as roots.
		buf = append(buf, rewriteKittyReplayCommand(data[start:apcEnd], false)...)
		isAnimation = true
	case "a", "c":
		// Control/composition commands have no chunked payload.
		return apcEnd, rewriteKittyReplayCommand(data[start:apcEnd], false),
			args["i"], args["I"], false, true, true
	default:
		// Queries (a=q), placements (a=p) etc. are complete but not retained.
		return apcEnd, nil, "", "", false, false, true
	}

	more := args["m"] == "1"
	next := apcEnd
	for more {
		if next+2 >= len(data) || data[next] != '\x1b' ||
			data[next+1] != '_' || data[next+2] != 'G' {
			return 0, nil, "", "", false, false, false
		}
		chunkEnd := kittyApcEnd(data, next)
		if chunkEnd < 0 {
			return 0, nil, "", "", false, false, false
		}
		chunkArgs := parseKittyControl(kittyControl(data, next, chunkEnd))
		buf = append(buf, data[next:chunkEnd]...)
		more = chunkArgs["m"] == "1"
		next = chunkEnd
	}
	return next, buf, args["i"], args["I"], false, isAnimation, true
}

// observeKittyGraphicsLocked retains the Kitty image transmissions seen in chunk
// so they can be replayed on reattach regardless of how much later output has
// evicted them from the rolling visible history. Partial transmissions split
// across chunks are carried forward in kittyGraphicsPending.
func (w *muxWindow) observeKittyGraphicsLocked(chunk []byte) bool {
	if len(chunk) == 0 && len(w.kittyGraphicsPending) == 0 {
		return false
	}
	data := chunk
	if len(w.kittyGraphicsPending) > 0 {
		if len(chunk) > maxKittyGraphicsPendingBytes-len(w.kittyGraphicsPending) {
			// The incomplete root cannot ever fit into the replay budget. Drop
			// it, then scan the new chunk independently so a later well-formed
			// root can resynchronize immediately.
			w.clearKittyGraphicsPendingLocked()
			return w.observeKittyGraphicsLocked(chunk)
		}
		w.kittyGraphicsPending = append(w.kittyGraphicsPending, chunk...)
		nextScan, nextTerm, complete, valid := advanceKittyGraphicsPending(
			w.kittyGraphicsPending,
			w.kittyGraphicsPendingScan,
			w.kittyGraphicsPendingTerm,
		)
		w.kittyGraphicsPendingScan = nextScan
		w.kittyGraphicsPendingTerm = nextTerm
		if !valid {
			recovery := resyncKittyGraphicsData(
				w.kittyGraphicsPending,
				w.kittyGraphicsPendingScan,
			)
			w.clearKittyGraphicsPendingLocked()
			if len(recovery) == 0 {
				return false
			}
			return w.observeKittyGraphicsLocked(recovery)
		}
		if !complete {
			return false
		}
		data = w.kittyGraphicsPending
		w.clearKittyGraphicsPendingLocked()
	}

	events, consumed := scanKittyTransmissions(data)
	changed := w.applyKittyGraphicsEventsLocked(events, data)

	remainder := data[consumed:]
	if len(remainder) > maxKittyGraphicsPendingBytes {
		// An unterminated or oversized graphics sequence: drop it rather than
		// buffer unbounded bytes; parsing resyncs at the next introducer.
		w.clearKittyGraphicsPendingLocked()
		return changed
	}
	if len(remainder) == 0 {
		w.clearKittyGraphicsPendingLocked()
		w.kittyTracking.modeCarry = kittyPartialModeChange(data)
		return changed
	}
	w.kittyGraphicsPending = append(w.kittyGraphicsPending[:0], remainder...)
	nextScan, nextTerm, complete, valid := advanceKittyGraphicsPending(
		w.kittyGraphicsPending,
		0,
		0,
	)
	w.kittyGraphicsPendingScan = nextScan
	w.kittyGraphicsPendingTerm = nextTerm
	if !valid {
		recovery := resyncKittyGraphicsData(
			w.kittyGraphicsPending,
			w.kittyGraphicsPendingScan,
		)
		w.clearKittyGraphicsPendingLocked()
		if len(recovery) > 0 {
			changed = w.observeKittyGraphicsLocked(recovery) || changed
		}
	} else if complete {
		recovery := append([]byte(nil), w.kittyGraphicsPending...)
		w.clearKittyGraphicsPendingLocked()
		changed = w.observeKittyGraphicsLocked(recovery) || changed
	}
	return changed
}

// advanceKittyGraphicsPending scans only APC boundaries that arrived since the
// previous call. It avoids reparsing and copying the whole image for every
// 32-KiB PTY read while a multi-megabyte m=1 transmission is still in flight.
// The full transmission is assembled once, after its final m=0 chunk arrives.
func advanceKittyGraphicsPending(
	data []byte,
	scan int,
	termScan int,
) (nextScan int, nextTermScan int, complete bool, valid bool) {
	const introducer = "\x1b_G"
	for {
		if scan >= len(data) {
			return scan, termScan, false, true
		}
		remaining := len(data) - scan
		if remaining < len(introducer) {
			if bytes.Equal(data[scan:], []byte(introducer[:remaining])) {
				return scan, termScan, false, true
			}
			return scan, termScan, false, false
		}
		if !bytes.Equal(data[scan:scan+len(introducer)], []byte(introducer)) {
			return scan, termScan, false, false
		}
		if termScan < scan+len(introducer) {
			termScan = scan + len(introducer)
		}
		end := -1
		for i := termScan; i+1 < len(data); i++ {
			if data[i] == '\x1b' && data[i+1] == '\\' {
				end = i + 2
				break
			}
		}
		if end < 0 {
			// Keep a one-byte overlap so an ESC at the end of this read can
			// pair with the ST backslash at the start of the next read.
			nextTerm := len(data) - 1
			if nextTerm < scan+len(introducer) {
				nextTerm = scan + len(introducer)
			}
			return scan, nextTerm, false, true
		}
		args := parseKittyControl(kittyControl(data, scan, end))
		if args["m"] != "1" {
			return end, end, true, true
		}
		scan = end
		termScan = scan + len(introducer)
	}
}

func (w *muxWindow) clearKittyGraphicsPendingLocked() {
	w.kittyGraphicsPending = nil
	w.kittyGraphicsPendingScan = 0
	w.kittyGraphicsPendingTerm = 0
}

func resyncKittyGraphicsData(data []byte, scan int) []byte {
	const introducer = "\x1b_G"
	searchFrom := scan + 1
	if searchFrom < 0 {
		searchFrom = 0
	}
	if searchFrom < len(data) {
		if next := bytes.Index(data[searchFrom:], []byte(introducer)); next >= 0 {
			return data[searchFrom+next:]
		}
	}
	for keep := len(introducer) - 1; keep > 0; keep-- {
		if len(data) >= keep &&
			bytes.Equal(data[len(data)-keep:], []byte(introducer[:keep])) {
			return data[len(data)-keep:]
		}
	}
	return nil
}

func (w *muxWindow) applyKittyGraphicsEventsLocked(
	events []kittyGraphicsEvent,
	data []byte,
) bool {
	if len(events) == 0 && len(w.kittyPlacements) == 0 {
		w.kittyTracking.modeCarry = nil
		w.kittyScreenMode1047 = w.privateModes["1047"]
		w.kittyScreenMode1049 = w.privateModes["1049"]
		w.kittyPlacementsAlt = w.alternateScreenModeActiveLocked()
		return false
	}
	changed := false
	screen := w.newKittyScreenTrackerLocked(data)
	defer screen.finish()
	// data ends with the output the screen model read last, when it has one.
	var modelOffset int64
	if w.screen != nil {
		modelOffset = w.screen.Written() - int64(len(data))
	}
	for _, event := range events {
		if event.placement {
			if w.observeKittyPlacementLocked(
				event.control,
				screen.at(event.offset),
			) {
				changed = true
			}
			continue
		}
		if event.delete {
			if w.applyKittyImageDeleteLocked(
				event,
				screen.at(event.offset),
				w.kittyScreenAtLocked(data, event.offset, event.end),
			) {
				changed = true
			}
			continue
		}
		id := event.id
		if event.imageNumber != "" {
			if id == "" {
				if event.animation {
					id = w.kittyImageNumberToID[event.imageNumber]
				} else {
					id = fmt.Sprintf(
						"I:%s:%d",
						event.imageNumber,
						kittyImageStoreSeq.Add(1),
					)
					if _, exists := w.kittyImageNumberToID[event.imageNumber]; !exists &&
						len(w.kittyImageNumberToID) >= maxRetainedKittyImageNumbers {
						w.evictOldestKittyImageNumberMappingLocked()
					}
					w.recordKittyImageNumberMappingLocked(event.imageNumber, id)
				}
			} else {
				if (event.mappingOnly || event.animation) &&
					w.kittyImages[id] == nil {
					continue
				}
				if w.kittyImageNumberToID == nil {
					w.kittyImageNumberToID = map[string]string{}
				}
				if _, exists := w.kittyImageNumberToID[event.imageNumber]; !exists &&
					len(w.kittyImageNumberToID) >= maxRetainedKittyImageNumbers {
					w.evictOldestKittyImageNumberMappingLocked()
				}
				w.recordKittyImageNumberMappingLocked(event.imageNumber, id)
			}
		}
		if event.mappingOnly {
			w.kittyImageSeq[id] = kittyImageStoreSeq.Add(1)
			w.enforceKittyImageCapsLocked()
			changed = true
			continue
		}
		if id == "" {
			continue // cannot dedupe or replay without an id
		}
		if event.animation {
			animation := rewriteKittyImageReferenceToID(event.buf, id)
			changed = w.appendKittyImageAnimationLocked(id, animation) || changed
		} else {
			// A retransmission replaces the image and every placement of it.
			w.dropKittyImagePlacementsLocked(id)
			w.noteKittyRootScreenLocked(id, screen.at(event.offset))
			w.storeKittyImageLocked(id, event.buf)
			if w.screen != nil && w.kittyImages[id] != nil {
				if w.kittyImageEnd == nil {
					w.kittyImageEnd = map[string]int64{}
				}
				w.kittyImageEnd[id] = modelOffset + int64(event.end)
			}
			if event.control["a"] == "T" && !kittyNonZero(event.control["U"]) &&
				!kittyNonZero(event.control["P"]) {
				w.noteKittyPhysicalPlacementLocked(
					id,
					kittyIDValue(event.control["p"]),
					screen.at(event.offset),
				)
			}
			changed = true
		}
	}
	return changed
}

func (w *muxWindow) storeKittyImageLocked(id string, buf []byte) {
	if w.kittyImages == nil {
		w.kittyImages = map[string][]byte{}
	}
	if w.kittyImageSeq == nil {
		w.kittyImageSeq = map[string]uint64{}
	}
	if w.kittyImageToken == nil {
		w.kittyImageToken = map[string]uint32{}
	}
	if _, exists := w.kittyImages[id]; exists {
		w.kittyImageOrder = removeStringOnce(w.kittyImageOrder, id)
	}
	w.kittyImageOrder = append(w.kittyImageOrder, id)
	w.kittyImages[id] = append([]byte(nil), buf...)
	delete(w.kittyImageAnimations, id)
	w.kittyImageToken[id] = kittyTransmissionPayloadSignature(buf)
	w.kittyImageSeq[id] = kittyImageStoreSeq.Add(1)
	w.enforceKittyImageCapsLocked()
}

func (w *muxWindow) appendKittyImageAnimationLocked(id string, buf []byte) bool {
	if len(buf) == 0 {
		return false
	}
	if _, exists := w.kittyImages[id]; !exists {
		return false
	}
	if w.kittyImageAnimations == nil {
		w.kittyImageAnimations = map[string][]byte{}
	}
	if len(w.kittyImages[id])+len(w.kittyImageAnimations[id])+len(buf) >
		kittyImagePerIDBudgetBytes {
		return w.removeKittyImageLocked(id)
	}
	w.kittyImageAnimations[id] = append(w.kittyImageAnimations[id], buf...)
	w.kittyImageSeq[id] = kittyImageStoreSeq.Add(1)
	w.enforceKittyImageCapsLocked()
	return true
}

func (w *muxWindow) removeKittyImageLocked(id string) bool {
	if _, ok := w.kittyImages[id]; !ok {
		return false
	}
	w.dropKittyImagePlacementsLocked(id)
	delete(w.kittyImages, id)
	delete(w.kittyImageAnimations, id)
	delete(w.kittyImageSeq, id)
	delete(w.kittyImageToken, id)
	delete(w.kittyImageEnd, id)
	for number, mappedID := range w.kittyImageNumberToID {
		if mappedID == id {
			delete(w.kittyImageNumberToID, number)
			delete(w.kittyImageNumberSeq, number)
		}
	}
	w.kittyImageOrder = removeStringOnce(w.kittyImageOrder, id)
	return true
}

func (w *muxWindow) evictOldestKittyImageNumberMappingLocked() {
	var oldestNumber string
	var oldestSeq uint64
	for number := range w.kittyImageNumberToID {
		seq := w.kittyImageNumberSeq[number]
		if oldestNumber == "" || seq < oldestSeq ||
			(seq == oldestSeq && number < oldestNumber) {
			oldestNumber = number
			oldestSeq = seq
		}
	}
	if oldestNumber != "" {
		delete(w.kittyImageNumberToID, oldestNumber)
		delete(w.kittyImageNumberSeq, oldestNumber)
	}
}

func (w *muxWindow) recordKittyImageNumberMappingLocked(number, id string) {
	if w.kittyImageNumberToID == nil {
		w.kittyImageNumberToID = map[string]string{}
	}
	if w.kittyImageNumberSeq == nil {
		w.kittyImageNumberSeq = map[string]uint64{}
	}
	w.kittyImageNumberToID[number] = id
	w.kittyImageNumberSeq[number] = kittyImageStoreSeq.Add(1)
}

func (w *muxWindow) clearKittyImagesLocked() bool {
	changed := len(w.kittyImages) > 0
	w.kittyImages = nil
	w.kittyImageAnimations = nil
	w.kittyImageNumberToID = nil
	w.kittyImageNumberSeq = nil
	w.kittyImageOrder = nil
	w.kittyImageSeq = nil
	w.kittyImageToken = nil
	w.kittyImageEnd = nil
	w.kittyPlacements = nil
	w.kittyTracking.physical = nil
	w.kittyTracking.rootAlt = nil
	return changed
}

func (w *muxWindow) enforceKittyImageCapsLocked() {
	total := 0
	for id, b := range w.kittyImages {
		total += len(b) + len(w.kittyImageAnimations[id])
	}
	for len(w.kittyImageOrder) > 0 &&
		(len(w.kittyImageOrder) > maxRetainedKittyImages ||
			(total > maxRetainedKittyImageBytes && len(w.kittyImageOrder) > 1)) {
		oldest := w.kittyEvictionCandidateLocked()
		total -= len(w.kittyImages[oldest]) + len(w.kittyImageAnimations[oldest])
		w.removeKittyImageLocked(oldest)
	}
}

// kittyImageStoreSeq is a global monotonic counter assigning each image mutation
// an order, used to evict the least recently changed image under the local and
// machine-wide budgets. Atomic so independent servers in parallel tests do not
// race on it.
var kittyImageStoreSeq atomic.Uint64

// kittyImagePerIDBudgetBytes prevents one long-running animation from bypassing
// the per-window/global "keep one image" policy and growing without bound.
// Package-level so tests can exercise overflow without allocating 64 MiB.
var kittyImagePerIDBudgetBytes = maxRetainedKittyImageBytes

// kittyImageGlobalBudgetBytes bounds the total Kitty image bytes retained across
// all windows so a busy multi-window session cannot exhaust memory on a small
// host (e.g. a Raspberry Pi). Computed once from detected system memory; a var
// so tests can override it.
var kittyImageGlobalBudgetBytes = computeKittyImageGlobalBudgetBytes()

// enforceGlobalKittyImageBudgetLocked evicts the globally-oldest retained images
// across every window until the total retained bytes fit the machine-wide
// budget. The server lock must be held.
func (s *muxServer) enforceGlobalKittyImageBudgetLocked() {
	budget := kittyImageGlobalBudgetBytes
	if budget <= 0 {
		return
	}
	total := 0
	count := 0
	for _, w := range s.windows {
		for id, b := range w.kittyImages {
			total += len(b) + len(w.kittyImageAnimations[id])
			count++
		}
	}
	// Keep at least one image so a single oversized image is never fully
	// dropped (it would just render blank otherwise); the per-window caps still
	// bound any single window.
	for total > budget && count > 1 {
		var victimWin *muxWindow
		var victimID string
		var victimSeq uint64
		victimTransient := false
		found := false
		for _, w := range s.windows {
			for id, seq := range w.kittyImageSeq {
				root, ok := w.kittyImages[id]
				if !ok {
					continue
				}
				// Transient images (Kitty usage hint N=1) go first.
				transient := kittyRootTransient(root)
				if !found || (transient && !victimTransient) ||
					(transient == victimTransient && seq < victimSeq) {
					found = true
					victimSeq = seq
					victimWin = w
					victimID = id
					victimTransient = transient
				}
			}
		}
		if !found || victimWin == nil {
			return
		}
		total -= len(victimWin.kittyImages[victimID]) +
			len(victimWin.kittyImageAnimations[victimID])
		count--
		victimWin.removeKittyImageLocked(victimID)
	}
}

// computeKittyImageGlobalBudgetBytes derives the machine-wide image cache budget
// from detected system memory, clamped to a safe range. Unknown memory falls
// back to a conservative default.
func computeKittyImageGlobalBudgetBytes() int {
	const (
		floorBytes    = 32 * 1024 * 1024  // always allow some image caching
		ceilingBytes  = 512 * 1024 * 1024 // cap on large machines
		defaultBytes  = 256 * 1024 * 1024 // used when memory is undetectable
		memoryDivisor = 8                 // ~12.5% of RAM for the image cache
	)
	mem := detectSystemMemoryBytes()
	if mem == 0 {
		return defaultBytes
	}
	budget := int(mem / memoryDivisor)
	if budget < floorBytes {
		budget = floorBytes
	}
	if budget > ceilingBytes {
		budget = ceilingBytes
	}
	return budget
}

// kittyImageReplaySelectionLocked returns the most-recent retained image
// transmissions, bounded by count and bytes, so a reattaching client
// repopulates the images most likely still on screen without decoding many
// megabytes on its UI thread. Older retained transmissions are omitted; the
// foreground app re-emits them on its next redraw if they are still visible.
// The set of roots it emitted lets a caller that needs more images (a rendered
// frame whose placeholder cells point at older roots) skip the ones covered.
//
// Images whose id maps to a matching signature in clientHas are omitted: the
// client already holds identical bytes and would re-parse (then discard) them,
// so re-sending only adds switch latency. The id still counts against the caps
// so the "most recent N" window is unchanged whether or not the client has them.
func (w *muxWindow) kittyImageReplaySelectionLocked(
	clientHas map[string]uint32,
) ([]byte, map[string]struct{}) {
	if len(w.kittyImageOrder) == 0 {
		return nil, nil
	}
	// Select by mutation recency so an actively changing older root is retained.
	// Emission below still follows root order to preserve I= mapping semantics.
	candidates := append([]string(nil), w.kittyImageOrder...)
	slices.SortStableFunc(candidates, func(a, b string) int {
		return cmp.Compare(w.kittyImageSeq[b], w.kittyImageSeq[a])
	})
	selected := make([]string, 0, maxReplayedKittyImages)
	numberReplays := make(map[string][]byte, maxReplayedKittyImages)
	total := 0
	for _, id := range candidates {
		if len(selected) >= maxReplayedKittyImages {
			break
		}
		numberReplay := w.kittyImageNumberReplayLocked(id)
		numberReplays[id] = numberReplay
		rootBytes := len(w.kittyImages[id])
		if len(clientHas) > 0 {
			if token, ok := clientHas[id]; ok && token == w.kittyImageToken[id] {
				// Already cached on the client: root bytes will not be sent.
				rootBytes = 0
			}
		}
		imageBytes := rootBytes +
			len(numberReplay) +
			len(w.kittyImageAnimations[id])
		if imageBytes > maxReplayedKittyImageBytes ||
			total+imageBytes > maxReplayedKittyImageBytes {
			continue
		}
		selected = append(selected, id)
		total += imageBytes
	}
	selectedSet := make(map[string]struct{}, len(selected))
	for _, id := range selected {
		selectedSet[id] = struct{}{}
	}
	// Emit selected roots in original transmission order so repeated I= mappings
	// end in the same state as the live stream.
	var out []byte
	for _, id := range w.kittyImageOrder {
		if _, ok := selectedSet[id]; !ok {
			continue
		}
		clientHasRoot := false
		if len(clientHas) > 0 {
			if token, ok := clientHas[id]; ok &&
				token == w.kittyImageToken[id] {
				clientHasRoot = true
			}
		}
		if !clientHasRoot {
			out = append(out, w.kittyImageRootReplayLocked(id)...)
		}
		out = append(out, numberReplays[id]...)
		out = append(out, w.kittyImageAnimations[id]...)
	}
	return out, selectedSet
}

// kittyPlaceholderImageReplayLocked returns store-only transmissions for every
// retained image the screen model's Kitty unicode placeholder cells refer to
// and that replayed does not already cover.
//
// A frame rendered from the screen model reproduces the placeholder cells but
// not the APC transmissions behind them, and the recency-selected replay is
// capped at a handful of images, so a frame referencing more images than that
// would ship placeholders the client cannot composite and paint blank image
// areas. These are the exact images that frame needs, so they are bounded by
// bytes only, not by count.
func (w *muxWindow) kittyPlaceholderImageReplayLocked(
	replayed map[string]struct{},
	clientHas map[string]uint32,
	budget int,
) []byte {
	// A frame painted from the model places its direct placements again; a
	// history replay carries them in its own bytes instead.
	var direct []string
	if w != nil && w.usesForegroundRedrawReplayLocked() {
		direct = w.screenLocked().KittyPlacementImageIDs()
	}
	out, _ := w.kittyFrameImageReplayLocked(replayed, clientHas, budget, direct)
	return out
}

// kittyFrameImageReplayLocked is kittyPlaceholderImageReplayLocked for a
// frame whose direct placements show the images direct, and returns the ids
// it sends too.
func (w *muxWindow) kittyFrameImageReplayLocked(
	replayed map[string]struct{},
	clientHas map[string]uint32,
	budget int,
	direct []string,
) ([]byte, []string) {
	if w == nil || budget <= 0 || len(w.kittyImages) == 0 {
		return nil, nil
	}
	// The images kept virtual and relative placements show come back too, or
	// the placements replayed after them would have nothing to place.
	wanted := append(
		w.screenLocked().PlaceholderImageIDs(),
		w.kittyPlacementImageIDsLocked()...,
	)
	wanted = append(wanted, direct...)
	if len(wanted) == 0 {
		return nil, nil
	}
	want := make(map[string]struct{}, len(wanted))
	for _, id := range wanted {
		want[id] = struct{}{}
	}
	// Emit in original transmission order so repeated I= number mappings end in
	// the same state as the live stream, exactly as the recency replay does.
	ids := make([]string, 0, len(wanted))
	for _, id := range w.kittyImageOrder {
		if _, ok := want[id]; !ok {
			continue
		}
		if _, ok := replayed[id]; ok {
			continue
		}
		if token, ok := clientHas[id]; ok && token == w.kittyImageToken[id] {
			// The client holds these exact bytes already; re-sending them only
			// adds parse latency to the repair it is waiting on.
			continue
		}
		ids = append(ids, id)
	}
	if len(ids) == 0 {
		return nil, nil
	}
	return w.kittyImageTransmissionsForBoundedLocked(ids, 0, budget)
}

// kittyPlaceholderImageFollowUpLocked returns the store-only transmissions to
// enqueue after a replay, for every retained image the screen model's Kitty
// unicode placeholder cells reference that the replay does not already carry:
// neither among the roots the recency selection emitted (replayed) nor inside
// the raw history bytes the replay ships verbatim (replayHistory, nil when the
// replay carries no raw history), and that the client does not already hold.
//
// It is a no-op whenever the replay covers everything the frame references,
// which is the common case for a window with a handful of images.
func (w *muxWindow) kittyPlaceholderImageFollowUpLocked(
	replayed map[string]struct{},
	replayHistory []byte,
	clientHas map[string]uint32,
	budget int,
) []byte {
	if w == nil || budget <= 0 || len(w.kittyImages) == 0 {
		return nil
	}
	covered := replayed
	if len(replayHistory) > 0 {
		if transmitted := w.kittyImageIDsTransmittedInLocked(
			replayHistory,
		); len(transmitted) > 0 {
			covered = make(map[string]struct{}, len(replayed)+len(transmitted))
			for id := range replayed {
				covered[id] = struct{}{}
			}
			for id := range transmitted {
				covered[id] = struct{}{}
			}
		}
	}
	return w.kittyPlaceholderImageReplayLocked(covered, clientHas, budget)
}

// kittyImageIDsTransmittedInLocked reports the retained root ids whose image
// bytes already travel inside data, so a follow-up never re-sends an image the
// replay itself carries.
func (w *muxWindow) kittyImageIDsTransmittedInLocked(
	data []byte,
) map[string]struct{} {
	if len(data) == 0 {
		return nil
	}
	events, _ := scanKittyTransmissions(data)
	var transmitted map[string]struct{}
	for _, event := range events {
		if event.delete || event.mappingOnly || event.animation ||
			len(event.buf) == 0 {
			continue
		}
		id := event.id
		if id == "" && event.imageNumber != "" {
			id = w.kittyImageNumberToID[event.imageNumber]
		}
		if id == "" {
			continue
		}
		if transmitted == nil {
			transmitted = make(map[string]struct{}, len(events))
		}
		transmitted[id] = struct{}{}
	}
	return transmitted
}

func (w *muxWindow) kittyImageNumberReplayLocked(id string) []byte {
	numericID, err := strconv.ParseUint(id, 10, 32)
	if err != nil || numericID == 0 {
		return nil
	}
	var numbers []string
	for number, mappedID := range w.kittyImageNumberToID {
		if mappedID == id {
			numbers = append(numbers, number)
		}
	}
	slices.Sort(numbers)
	var out []byte
	for _, number := range numbers {
		out = append(out, "\x1b_Ga=a,i="...)
		out = append(out, id...)
		out = append(out, ",I="...)
		out = append(out, number...)
		out = append(out, ",q=2\x1b\\"...)
	}
	return out
}

// kittyImageTransmissionsForLocked returns the concatenated store-only
// transmissions of the requested image ids, in request order, skipping ids that
// are unknown or duplicated. Missing-image repair keeps the replay count cap
// but allows a larger byte budget because it runs after attach and targets only
// placeholder images the visible terminal explicitly reports missing.
func (w *muxWindow) kittyImageTransmissionsForLocked(
	ids []string,
) ([]byte, []string) {
	return w.kittyImageTransmissionsForBoundedLocked(
		ids,
		maxReplayedKittyImages,
		maxKittyImageRepairBytes,
	)
}

// kittyImageTransmissionsForBoundedLocked is kittyImageTransmissionsForLocked
// with explicit bounds: maxImages <= 0 emits as many as the byte budget allows,
// which is what a caller replaying the exact images a frame references needs.
func (w *muxWindow) kittyImageTransmissionsForBoundedLocked(
	ids []string,
	maxImages int,
	budget int,
) ([]byte, []string) {
	return w.kittyImageTransmissionsOntoLocked(
		ids,
		maxImages,
		budget,
		w.alternateScreenModeActiveLocked(),
	)
}

// kittyImageTransmissionsOntoLocked is kittyImageTransmissionsForBoundedLocked
// for transmissions sent while the main screen or the alternate one shows.
func (w *muxWindow) kittyImageTransmissionsOntoLocked(
	ids []string,
	maxImages int,
	budget int,
	alt bool,
) ([]byte, []string) {
	if len(ids) == 0 || budget <= 0 || len(w.kittyImages) == 0 {
		return nil, nil
	}
	var out []byte
	var served []string
	var seen map[string]struct{}
	for _, id := range ids {
		if maxImages > 0 && len(seen) >= maxImages {
			break
		}
		if id == "" {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		buf, ok := w.kittyImages[id]
		if !ok {
			continue
		}
		buf = w.kittyImageRootReplayOnLocked(id, alt)
		mappings := w.kittyImageNumberReplayLocked(id)
		animation := w.kittyImageAnimations[id]
		imageBytes := len(buf) + len(mappings) + len(animation)
		if imageBytes > budget || len(out)+imageBytes > budget {
			continue
		}
		if seen == nil {
			seen = make(map[string]struct{}, len(ids))
		}
		seen[id] = struct{}{}
		out = append(out, buf...)
		out = append(out, mappings...)
		out = append(out, animation...)
		served = append(served, id)
	}
	return out, served
}

func (w *muxWindow) kittyImageRootReplayLocked(id string) []byte {
	return w.kittyImageRootReplayOnLocked(id, w.alternateScreenModeActiveLocked())
}

// kittyImageRootReplayOnLocked is kittyImageRootReplayLocked for a root sent
// while the main screen or the alternate one shows.
func (w *muxWindow) kittyImageRootReplayOnLocked(id string, alt bool) []byte {
	buf := w.kittyImages[id]
	if len(buf) == 0 {
		return buf
	}
	apcEnd := kittyApcEnd(buf, 0)
	if apcEnd < 0 {
		return buf
	}
	control := parseKittyControl(kittyControl(buf, 0, apcEnd))
	// The client keeps placements per screen, and the root is replayed onto
	// the screen alt names: the virtual placement it made for itself goes
	// only onto the screen it was made on (kittyRootIsVirtual). On the other
	// the root only stores the image.
	if kittyNonZero(control["U"]) && w.kittyTracking.rootAlt[id] != alt {
		buf = withoutKittyControlKey(buf, "U")
	}
	number := control["I"]
	if number == "" || w.kittyImageNumberToID[number] == id {
		return buf
	}
	return rewriteKittyImageReferenceToID(buf, id)
}

func removeStringOnce(items []string, target string) []string {
	for i, item := range items {
		if item == target {
			return append(items[:i], items[i+1:]...)
		}
	}
	return items
}

// base64DecodeValue maps an ASCII byte to its 6-bit base64 value, or -1 for any
// non-base64 byte (whitespace, padding, control). Package-level so the lenient
// decoder allocates nothing per call.
var base64DecodeValue = func() [256]int8 {
	var table [256]int8
	for i := range table {
		table[i] = -1
	}
	const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	for i := 0; i < len(alphabet); i++ {
		table[alphabet[i]] = int8(i)
	}
	return table
}()

// decodeLenientBase64 decodes base64 the same way the client parser does:
// non-base64 bytes (whitespace, padding) are skipped and 6-bit groups are
// emitted as bytes as they accumulate, tolerating a missing final group. Both
// sides must decode identically for the payload signatures to match.
func decodeLenientBase64(payload []byte) []byte {
	out := make([]byte, 0, len(payload)*3/4+1)
	var accumulator uint32
	var bits int
	for _, c := range payload {
		v := base64DecodeValue[c]
		if v < 0 {
			continue
		}
		accumulator = (accumulator << 6) | uint32(v)
		bits += 6
		if bits >= 8 {
			bits -= 8
			out = append(out, byte((accumulator>>uint(bits))&0xff))
		}
	}
	return out
}

func kittyTransmissionPayloadSignature(buf []byte) uint32 {
	// Every chunk's base64 body, padding trimmed. The decoded bytes are a
	// plain 6-bit-per-character bit stream when no other non-base64 byte is
	// present, which is how Kitty clients emit them, so the sampled bytes
	// are read straight out of the bodies instead of decoding the whole
	// image. Any stray byte (whitespace) falls back to the lenient decode.
	var bodies [][]byte
	total := 0
	direct := true
	for i := 0; i+2 < len(buf); {
		if buf[i] != '\x1b' || buf[i+1] != '_' || buf[i+2] != 'G' {
			i++
			continue
		}
		apcEnd := kittyApcEnd(buf, i)
		if apcEnd < 0 {
			break
		}
		chunk := buf[i:apcEnd]
		if semi := bytes.IndexByte(chunk, ';'); semi >= 0 {
			body := chunk[semi+1:]
			if end := bytes.Index(body, []byte{'\x1b', '\\'}); end >= 0 {
				body = body[:end]
			}
			if bel := bytes.IndexByte(body, '\a'); bel >= 0 {
				body = body[:bel]
			}
			body = bytes.TrimRight(body, "=")
			for _, c := range body {
				if base64DecodeValue[c] < 0 {
					direct = false
					break
				}
			}
			bodies = append(bodies, body)
			total += len(body) * 6 / 8
		}
		i = apcEnd
	}
	if !direct {
		var payload []byte
		for _, body := range bodies {
			payload = append(payload, decodeLenientBase64(body)...)
		}
		return fnv32ImageSignature(payload)
	}
	if total == 0 {
		return 0
	}
	body, offset := 0, 0
	return fnv32SampledSignature(total, func(index int) byte {
		// Samples are requested in increasing order, so the chunk cursor
		// only ever moves forward.
		for index-offset >= len(bodies[body])*6/8 {
			offset += len(bodies[body]) * 6 / 8
			body++
		}
		bit := (index - offset) * 8
		chars := bodies[body]
		pair := uint32(base64DecodeValue[chars[bit/6]])<<6 |
			uint32(base64DecodeValue[chars[bit/6+1]])
		return byte(pair >> (4 - uint(bit%6)))
	})
}

// fnv32ImageSignature mirrors the client's terminalGraphicsSourceSignature: an
// FNV-1a-32 over the exact length (4 little-endian bytes) plus an evenly-spaced
// sample of at most ~4096 bytes. Returns a non-zero value for non-empty input.
func fnv32ImageSignature(b []byte) uint32 {
	return fnv32SampledSignature(len(b), func(index int) byte { return b[index] })
}

// fnv32SampledSignature is fnv32ImageSignature over a payload of the given
// length read through byteAt, which is called with increasing indexes.
func fnv32SampledSignature(length int, byteAt func(index int) byte) uint32 {
	if length == 0 {
		return 0
	}
	const (
		fnvOffset = uint32(0x811c9dc5)
		fnvPrime  = uint32(0x01000193)
	)
	hash := fnvOffset
	remaining := length
	for i := 0; i < 4; i++ {
		hash = (hash ^ uint32(remaining&0xFF)) * fnvPrime
		remaining >>= 8
	}
	step := 1
	if length > 4096 {
		step = length / 4096
	}
	for i := 0; i < length; i += step {
		hash = (hash ^ uint32(byteAt(i))) * fnvPrime
	}
	if hash == 0 {
		return 1
	}
	return hash
}

// kittyApcEnd returns the index just past the ST (ESC \) that terminates the
// Kitty APC sequence beginning at start, or -1 if it is incomplete. The base64
// payload never contains ESC, so the first ESC \ after the introducer is the
// terminator.
func kittyApcEnd(data []byte, start int) int {
	for i := start + 3; i+1 < len(data); i++ {
		if data[i] == '\x1b' && data[i+1] == '\\' {
			return i + 2
		}
	}
	return -1
}

// kittyControl returns the control portion (the bytes between "_G" and the ';'
// payload separator, or the ST if there is no payload) of the APC sequence that
// spans [start, end).
func kittyControl(data []byte, start, end int) string {
	from := start + 3
	to := end - 2 // before the terminating ESC \
	if to > len(data) {
		to = len(data)
	}
	if semi := bytes.IndexByte(data[from:to], ';'); semi >= 0 {
		to = from + semi
	}
	if from > to {
		return ""
	}
	return string(data[from:to])
}

// parseKittyControl parses a comma-separated key=value Kitty control string.
func parseKittyControl(control string) map[string]string {
	args := map[string]string{}
	if control == "" {
		return args
	}
	for _, pair := range strings.Split(control, ",") {
		if eq := strings.IndexByte(pair, '='); eq >= 0 {
			args[pair[:eq]] = pair[eq+1:]
		}
	}
	return args
}

func rewriteKittyControlSpan(
	seq []byte,
	controlStart, controlEnd int,
	edit func(parts []string) []string,
) []byte {
	parts := edit(strings.Split(string(seq[controlStart:controlEnd]), ","))
	out := make([]byte, 0, len(seq)+8)
	out = append(out, seq[:controlStart]...)
	out = append(out, strings.Join(parts, ",")...)
	return append(out, seq[controlEnd:]...)
}

// rewriteFirstKittyControl rewrites the key=value control section of the first
// 7-bit Kitty APC command in seq, preserving any trailing chunks.
func rewriteFirstKittyControl(seq []byte, edit func(parts []string) []string) []byte {
	apcEnd := kittyApcEnd(seq, 0)
	if apcEnd < 0 {
		return seq
	}
	controlEnd := apcEnd - 2 // before ST
	if semi := bytes.IndexByte(seq[:apcEnd], ';'); semi >= 0 {
		controlEnd = semi
	}
	return rewriteKittyControlSpan(seq, 3, controlEnd, edit)
}

// rewriteKittyReplayCommand suppresses protocol responses during replay and,
// for roots, downgrades a=T to store-only a=t so replay never draws or moves
// the cursor before the foreground app redraws its placements.
func rewriteKittyReplayCommand(seq []byte, storeOnly bool) []byte {
	controlStart, controlEnd, ok := kittyCommandControl(seq)
	if !ok {
		return append([]byte(nil), seq...)
	}
	return rewriteKittyControlSpan(seq, controlStart, controlEnd, func(parts []string) []string {
		foundQuiet := false
		for index, part := range parts {
			key, _, _ := strings.Cut(part, "=")
			switch key {
			case "a":
				if storeOnly && part == "a=T" {
					parts[index] = "a=t"
				}
			case "q":
				parts[index] = "q=2"
				foundQuiet = true
			}
		}
		if !foundQuiet {
			parts = append(parts, "q=2")
		}
		return parts
	})
}

// rewriteKittyImageReferenceToID makes a retained command independent of an
// image-number mapping that may change later. Synthetic I=-only roots have no
// numeric id yet and are intentionally left unchanged.
func rewriteKittyImageReferenceToID(seq []byte, imageID string) []byte {
	numericID, err := strconv.ParseUint(imageID, 10, 32)
	if err != nil || numericID == 0 || len(seq) < 5 {
		return seq
	}
	return rewriteFirstKittyControl(seq, func(parts []string) []string {
		rewritten := make([]string, 0, len(parts)+1)
		foundID := false
		for _, part := range parts {
			key, _, _ := strings.Cut(part, "=")
			switch key {
			case "I":
				continue
			case "i":
				rewritten = append(rewritten, "i="+imageID)
				foundID = true
			default:
				rewritten = append(rewritten, part)
			}
		}
		if !foundID {
			rewritten = append(rewritten, "i="+imageID)
		}
		return rewritten
	})
}

func csiSequenceEnd(data []byte, start int) int {
	for i := start; i < len(data); i++ {
		if data[i] >= 0x40 && data[i] <= 0x7e {
			return i
		}
	}
	return -1
}

func terminalQuerySequenceAt(
	data []byte,
	index int,
) (int, bool, bool, bool) {
	return terminalQuerySequenceAtWithUtf8Prefix(data, index, 0)
}

// controlString locates one ESC- or C1-introduced control string: kind is the
// 7-bit introducer ('[' CSI, ']' OSC, 'P' DCS, '_' APC; 0 for a bare trailing
// ESC), data[payloadStart:payloadEnd] is the payload (the whole sequence for a
// CSI) and end is the index just past the terminator. incomplete reports a
// string whose terminator has not arrived yet.
type controlString struct {
	kind         byte
	payloadStart int
	payloadEnd   int
	end          int
	incomplete   bool
}

// controlStringAt recognises the control string starting at index. It reports
// false for any other byte, including a continuation byte that belongs to the
// leading UTF-8 prefix carried over from the previous chunk and a C1 byte that
// continues a multi-byte character.
func controlStringAt(
	data []byte,
	index int,
	leadingUtf8Prefix int,
) (controlString, bool) {
	if index < 0 || index >= len(data) {
		return controlString{}, false
	}
	if index < leadingUtf8Prefix && data[index]&0xc0 == 0x80 {
		return controlString{}, false
	}
	introducer := data[index]
	payloadStart := index + 1
	if introducer == '\x1b' {
		if index+1 >= len(data) {
			return controlString{incomplete: true}, true
		}
		switch data[index+1] {
		case '[', ']', 'P', '_':
			introducer = data[index+1]
			payloadStart = index + 2
		default:
			return controlString{}, false
		}
	} else if isUtf8ContinuationAt(data, index) {
		return controlString{}, false
	} else {
		switch introducer {
		case 0x9b:
			introducer = '['
		case 0x9d:
			introducer = ']'
		case 0x90:
			introducer = 'P'
		case 0x9f:
			introducer = '_'
		default:
			return controlString{}, false
		}
	}
	result := controlString{kind: introducer, payloadStart: payloadStart}
	if introducer == '[' {
		end := csiSequenceEnd(data, payloadStart)
		if end < 0 {
			result.incomplete = true
			return result, true
		}
		result.payloadStart = index
		result.payloadEnd = end + 1
		result.end = end + 1
		return result, true
	}
	findTerminator := findStringTerminator
	if introducer == ']' {
		findTerminator = findOscTerminator
	}
	end, terminatorLength, ok := findTerminator(data[payloadStart:])
	if !ok {
		result.incomplete = true
		return result, true
	}
	result.payloadEnd = payloadStart + end
	result.end = payloadStart + end + terminatorLength
	return result, true
}

func terminalQuerySequenceAtWithUtf8Prefix(
	data []byte,
	index int,
	leadingUtf8Prefix int,
) (int, bool, bool, bool) {
	sequence, ok := controlStringAt(data, index, leadingUtf8Prefix)
	if !ok {
		return -1, false, false, false
	}
	if sequence.incomplete {
		return -1, false, true, true
	}
	payload := data[sequence.payloadStart:sequence.payloadEnd]
	query := false
	switch sequence.kind {
	case '[':
		query = isReplayUnsafeCsiQuery(payload)
	case ']':
		query = isReplayUnsafeOscQuery(payload)
	case 'P':
		query = isReplayUnsafeDcsQuery(payload)
	case '_':
		query = isReplayUnsafeKittyQuery(payload)
	}
	return sequence.end, query, false, true
}

func leadingUtf8ContinuationPrefix(data []byte, remaining int) int {
	count := 0
	for count < len(data) &&
		count < remaining &&
		data[count]&0xc0 == 0x80 {
		count++
	}
	return count
}

func nextQueryUtf8Remaining(
	data []byte,
	previousRemaining int,
	leadingPrefix int,
) int {
	if leadingPrefix == len(data) && leadingPrefix < previousRemaining {
		return previousRemaining - leadingPrefix
	}
	return trailingUtf8ContinuationCount(data)
}

func isReplayUnsafeOscNotificationSequence(sequence []byte) bool {
	payloadStart := 0
	switch {
	case len(sequence) >= 2 && sequence[0] == '\x1b' && sequence[1] == ']':
		payloadStart = 2
	case len(sequence) >= 1 && sequence[0] == 0x9d:
		payloadStart = 1
	default:
		return false
	}
	end, _, ok := findOscTerminator(sequence[payloadStart:])
	return ok && isReplayUnsafeOscNotification(
		sequence[payloadStart:payloadStart+end],
	)
}

// normalizedCsiQueryParams drops leading zeros from each numeric parameter,
// as the terminal reads parameters as numbers: CSI 06 n asks for the cursor
// position as CSI 6 n does.
func normalizedCsiQueryParams(params string) string {
	out := make([]byte, 0, len(params))
	started := false
	for i := 0; i < len(params); i++ {
		b := params[i]
		if b < '0' || b > '9' {
			started = false
			out = append(out, b)
			continue
		}
		if b == '0' && !started && i+1 < len(params) &&
			params[i+1] >= '0' && params[i+1] <= '9' {
			// A leading zero of a longer number.
			continue
		}
		started = true
		out = append(out, b)
	}
	return string(out)
}

// csiQueryPrefixAndFirstParam splits normalized CSI parameters into the
// private prefix ('<' to '?', or 0) and the digits of the first parameter.
func csiQueryPrefixAndFirstParam(params string) (byte, string) {
	var prefix byte
	if params != "" && params[0] >= '<' && params[0] <= '?' {
		prefix, params = params[0], params[1:]
	}
	end := 0
	for end < len(params) && params[end] >= '0' && params[end] <= '9' {
		end++
	}
	return prefix, params[:end]
}

func isReplayUnsafeCsiQuery(sequence []byte) bool {
	bodyStart := 0
	switch {
	case len(sequence) >= 3 && sequence[0] == '\x1b' && sequence[1] == '[':
		bodyStart = 2
	case len(sequence) >= 2 && sequence[0] == 0x9b:
		bodyStart = 1
	default:
		return false
	}
	final := sequence[len(sequence)-1]
	switch final {
	case 'c', 'n', 'q', 'p', 't', 'u':
	default:
		return false
	}
	params := normalizedCsiQueryParams(string(sequence[bodyStart : len(sequence)-1]))
	// The terminal answers by the prefix and the first parameter, ignoring
	// further parameters, sub-parameters and intermediates.
	prefix, first := csiQueryPrefixAndFirstParam(params)
	switch final {
	case 'c':
		// Any unprefixed form is DA1 to the terminal.
		return prefix == 0 || prefix == '?' || prefix == '>' || prefix == '='
	case 'n':
		if first == "5" || first == "6" {
			return true
		}
		return prefix == '?' && (first == "15" || first == "25" ||
			first == "26" || first == "53" || first == "996")
	case 'q':
		// XTVERSION (CSI > q): the child asks the terminal to identify itself,
		// which agents such as Copilot CLI use to unlock richer rendering. The
		// space-intermediate DECSCUSR cursor-style control (CSI Ps SP q) is not
		// a query. Replaying an already-answered XTVERSION would make the
		// terminal send a second, unsolicited identity report.
		return strings.HasPrefix(params, ">")
	case 'p':
		return strings.HasSuffix(params, "$")
	case 't':
		primary, _, _ := strings.Cut(params, ";")
		switch primary {
		case "14", "15", "16", "18", "19", "20", "21":
			return true
		default:
			return false
		}
	case 'u':
		return params == "?"
	default:
		return false
	}
}

const (
	capabilityHintRecordSeparator = 0x1e
	capabilityHintFieldSeparator  = 0x1f

	capabilityHintKeyPrimaryDeviceAttributes   = "da1"
	capabilityHintKeySecondaryDeviceAttributes = "da2"
	capabilityHintKeyTertiaryDeviceAttributes  = "da3"
	capabilityHintKeyTerminalVersion           = "xtversion"
	capabilityHintKeyDeviceStatus              = "dsr"
)

// capabilityHintResponseMap parses the attaching client's static terminal
// capability replies into a query-key -> reply map. The wire format is
// `key US reply` records joined by RS; both separators are C0 controls that
// never occur inside a terminal reply, so no escaping is needed.
func capabilityHintResponseMap(hint []byte) map[string][]byte {
	if len(hint) == 0 {
		return nil
	}
	responses := map[string][]byte{}
	for _, record := range bytes.Split(
		hint,
		[]byte{capabilityHintRecordSeparator},
	) {
		key, response, found := bytes.Cut(
			record,
			[]byte{capabilityHintFieldSeparator},
		)
		if !found {
			continue
		}
		name := strings.TrimSpace(string(key))
		if name == "" || len(response) == 0 {
			continue
		}
		responses[name] = append([]byte(nil), response...)
	}
	if len(responses) == 0 {
		return nil
	}
	return responses
}

// isTerminalColorSchemeQuery reports whether sequence is the DEC colour-scheme
// status query (`CSI ? 996 n`), which asks whether the terminal is currently
// using a dark or a light colour scheme.
func isTerminalColorSchemeQuery(sequence []byte) bool {
	bodyStart := 0
	switch {
	case len(sequence) >= 3 && sequence[0] == '\x1b' && sequence[1] == '[':
		bodyStart = 2
	case len(sequence) >= 2 && sequence[0] == 0x9b:
		bodyStart = 1
	default:
		return false
	}
	return sequence[len(sequence)-1] == 'n' &&
		string(sequence[bodyStart:len(sequence)-1]) == "?996"
}

// capabilityQueryKey maps a terminal query sequence to the capability hint key
// whose cached reply answers it, or "" when the answer is not constant for a
// terminal (cursor position, window metrics, kitty keyboard flags, ...) and so
// must come from the client itself.
func capabilityQueryKey(sequence []byte) string {
	bodyStart := 0
	switch {
	case len(sequence) >= 3 && sequence[0] == '\x1b' && sequence[1] == '[':
		bodyStart = 2
	case len(sequence) >= 2 && sequence[0] == 0x9b:
		bodyStart = 1
	default:
		return ""
	}
	final := sequence[len(sequence)-1]
	params := string(sequence[bodyStart : len(sequence)-1])
	switch final {
	case 'c':
		switch params {
		case "", "0":
			return capabilityHintKeyPrimaryDeviceAttributes
		case ">", ">0":
			return capabilityHintKeySecondaryDeviceAttributes
		case "=", "=0":
			return capabilityHintKeyTertiaryDeviceAttributes
		}
	case 'q':
		if params == ">" || params == ">0" {
			return capabilityHintKeyTerminalVersion
		}
	case 'n':
		if params == "5" {
			return capabilityHintKeyDeviceStatus
		}
	}
	return ""
}

// Bracketed-paste start/end markers in ESC-based and single-byte C1 forms.
var (
	bracketedPasteStart7Bit = []byte("\x1b[200~")
	bracketedPasteStart8Bit = []byte("\x9b200~")
	bracketedPasteEnd7Bit   = []byte("\x1b[201~")
	bracketedPasteEnd8Bit   = []byte("\x9b201~")
)

type bracketedPasteStartMatch struct {
	index  int
	length int
}

func matchBracketedPasteMarker(
	data, sevenBit, eightBit []byte,
	leadingUtf8Prefix int,
) bracketedPasteStartMatch {
	match := bracketedPasteStartMatch{index: -1}
	if index := bytes.Index(data, sevenBit); index >= 0 {
		match = bracketedPasteStartMatch{
			index:  index,
			length: len(sevenBit),
		}
	}
	for offset := 0; offset < len(data); {
		index := bytes.Index(data[offset:], eightBit)
		if index < 0 {
			break
		}
		index += offset
		if (index >= leadingUtf8Prefix ||
			data[index]&0xc0 != 0x80) &&
			!isUtf8ContinuationAt(data, index) {
			if match.index < 0 || index < match.index {
				match = bracketedPasteStartMatch{
					index:  index,
					length: len(eightBit),
				}
			}
			break
		}
		offset = index + 1
	}
	return match
}

func bracketedPasteMarkerSuffixLength(
	data, sevenBit, eightBit []byte,
	leadingUtf8Prefix int,
) int {
	longest := 0
	for _, marker := range [][]byte{
		sevenBit,
		eightBit,
	} {
		maximum := min(len(data), len(marker)-1)
		for length := maximum; length > longest; length-- {
			start := len(data) - length
			if !bytes.Equal(data[start:], marker[:length]) {
				continue
			}
			if marker[0] == 0x9b &&
				((start < leadingUtf8Prefix &&
					data[start]&0xc0 == 0x80) ||
					isUtf8ContinuationAt(data, start)) {
				continue
			}
			longest = length
			break
		}
	}
	return longest
}

func bracketedPasteStart(data []byte, leadingUtf8Prefix int) bracketedPasteStartMatch {
	return matchBracketedPasteMarker(data, bracketedPasteStart7Bit, bracketedPasteStart8Bit, leadingUtf8Prefix)
}

func bracketedPasteEnd(data []byte, leadingUtf8Prefix int) bracketedPasteStartMatch {
	return matchBracketedPasteMarker(data, bracketedPasteEnd7Bit, bracketedPasteEnd8Bit, leadingUtf8Prefix)
}

func bracketedPasteStartSuffixLength(data []byte, leadingUtf8Prefix int) int {
	return bracketedPasteMarkerSuffixLength(data, bracketedPasteStart7Bit, bracketedPasteStart8Bit, leadingUtf8Prefix)
}

func bracketedPasteEndSuffix(data []byte, leadingUtf8Prefix int) []byte {
	longest := bracketedPasteMarkerSuffixLength(data, bracketedPasteEnd7Bit, bracketedPasteEnd8Bit, leadingUtf8Prefix)
	if longest == 0 {
		return nil
	}
	return append([]byte(nil), data[len(data)-longest:]...)
}

func (c *attachClient) beginBracketedPasteLocked(data []byte) int {
	if end := bracketedPasteEnd(data, 0); end.index >= 0 {
		c.inputBracketedPasteActive = false
		c.inputBracketedPasteEndCarry = nil
		return end.index + end.length
	}
	c.inputBracketedPasteActive = true
	c.inputBracketedPasteEndCarry = bracketedPasteEndSuffix(data, 0)
	return len(data)
}

func (c *attachClient) continueBracketedPasteLocked(
	data []byte,
	leadingUtf8Prefix int,
) int {
	combined := data
	carryLength := len(c.inputBracketedPasteEndCarry)
	if len(c.inputBracketedPasteEndCarry) > 0 {
		combined = make(
			[]byte,
			0,
			len(c.inputBracketedPasteEndCarry)+len(data),
		)
		combined = append(combined, c.inputBracketedPasteEndCarry...)
		combined = append(combined, data...)
		leadingUtf8Prefix = 0
	}
	if end := bracketedPasteEnd(
		combined,
		leadingUtf8Prefix,
	); end.index >= 0 {
		c.inputBracketedPasteActive = false
		c.inputBracketedPasteEndCarry = nil
		return end.index + end.length - carryLength
	}
	c.inputBracketedPasteEndCarry = bracketedPasteEndSuffix(
		combined,
		leadingUtf8Prefix,
	)
	return len(data)
}

func scanTerminalResponseInput(
	data []byte,
	leadingUtf8Prefix int,
) ([]int, int, byte, int) {
	if len(data) == 0 {
		return nil, -1, 0, 0
	}
	var responseEnds []int
	for index := 0; index < len(data); {
		sequence, ok := controlStringAt(data, index, leadingUtf8Prefix)
		if !ok {
			return responseEnds, -1, 0, index
		}
		if sequence.incomplete {
			kind := sequence.kind
			if kind == '[' {
				kind = 0
			}
			return responseEnds, index, kind, len(data)
		}
		payload := data[sequence.payloadStart:sequence.payloadEnd]
		isResponse := false
		switch sequence.kind {
		case '[':
			isResponse = isTerminalResponseCsi(payload)
		case ']':
			isResponse = isTerminalResponseOsc(payload)
		case 'P':
			isResponse = isTerminalResponseDcs(payload)
		case '_':
			isResponse = isTerminalResponseKitty(payload)
		}
		if !isResponse {
			return responseEnds, -1, 0, index
		}
		responseEnds = append(responseEnds, sequence.end)
		index = sequence.end
	}
	return responseEnds, -1, 0, len(data)
}

func stripFocusOutInput(data []byte) ([]byte, []byte) {
	var output []byte
	copyStart := 0
	for index := 0; index < len(data); {
		sequenceLength := 0
		switch {
		case bytes.HasPrefix(data[index:], []byte("\x1b[O")):
			sequenceLength = 3
		case bytes.HasPrefix(data[index:], []byte{0x9b, 'O'}):
			sequenceLength = 2
		case bytes.Equal(data[index:], []byte{'\x1b'}) ||
			bytes.Equal(data[index:], []byte("\x1b[")) ||
			bytes.Equal(data[index:], []byte{0x9b}):
			if output == nil {
				output = append([]byte(nil), data[:index]...)
			} else {
				output = append(output, data[copyStart:index]...)
			}
			return output, append([]byte(nil), data[index:]...)
		default:
			index++
			continue
		}
		if output == nil {
			output = make([]byte, 0, len(data)-sequenceLength)
		}
		output = append(output, data[copyStart:index]...)
		index += sequenceLength
		copyStart = index
	}
	if output == nil {
		return data, nil
	}
	output = append(output, data[copyStart:]...)
	return output, nil
}

func consumeTerminalResponseContinuation(
	data []byte,
	kind byte,
	leadingEscape bool,
	utf8Remaining int,
) ([]byte, bool, bool, int) {
	if leadingEscape && len(data) > 0 && data[0] == '\\' {
		return data[1:], true, false, 0
	}
	for index := 0; index < len(data); index++ {
		if utf8Remaining > 0 {
			if data[index]&0xc0 == 0x80 {
				utf8Remaining--
				continue
			}
			utf8Remaining = 0
		}
		if remaining := utf8ContinuationCount(data[index]); remaining > 0 {
			utf8Remaining = remaining
			continue
		}
		if data[index] == 0x9c ||
			(kind == ']' && data[index] == '\a') {
			return data[index+1:], true, false, 0
		}
		if data[index] == '\x1b' &&
			index+1 < len(data) &&
			data[index+1] == '\\' {
			return data[index+2:], true, false, 0
		}
	}
	return nil,
		false,
		len(data) > 0 && data[len(data)-1] == '\x1b',
		utf8Remaining
}

func utf8ContinuationCount(lead byte) int {
	switch {
	case lead >= 0xc2 && lead <= 0xdf:
		return 1
	case lead >= 0xe0 && lead <= 0xef:
		return 2
	case lead >= 0xf0 && lead <= 0xf4:
		return 3
	default:
		return 0
	}
}

func trailingUtf8ContinuationCount(data []byte) int {
	if len(data) == 0 {
		return 0
	}
	_, size := utf8.DecodeLastRune(data)
	if size > 1 {
		return 0
	}
	for index := len(data) - 1; index >= 0 && len(data)-index <= 4; index-- {
		remaining := utf8ContinuationCount(data[index])
		if remaining == 0 {
			if data[index]&0xc0 == 0x80 {
				continue
			}
			// Any other byte ends a character before it, valid or not.
			return 0
		}
		available := len(data) - index - 1
		if available < remaining {
			return remaining - available
		}
		return 0
	}
	return 0
}

func isTerminalResponseCsi(sequence []byte) bool {
	bodyStart := 0
	switch {
	case len(sequence) >= 3 && sequence[0] == '\x1b' && sequence[1] == '[':
		bodyStart = 2
	case len(sequence) >= 2 && sequence[0] == 0x9b:
		bodyStart = 1
	default:
		return false
	}
	final := sequence[len(sequence)-1]
	params := string(sequence[bodyStart : len(sequence)-1])
	switch final {
	case 'c':
		return strings.HasPrefix(params, "?") ||
			strings.HasPrefix(params, ">") ||
			strings.HasPrefix(params, "=")
	case 'n':
		return params == "0" || strings.HasPrefix(params, "?")
	case 'R':
		return terminalResponseNumericParams(
			strings.TrimPrefix(params, "?"),
		)
	case 't':
		first, _, ok := strings.Cut(params, ";")
		return ok && slices.Contains([]string{"4", "5", "6", "8", "9"}, first)
	case 'y':
		return strings.HasSuffix(params, "$")
	case 'u':
		return strings.HasPrefix(params, "?")
	default:
		return false
	}
}

func terminalResponseNumericParams(value string) bool {
	if value == "" {
		return false
	}
	for _, character := range value {
		if (character < '0' || character > '9') && character != ';' {
			return false
		}
	}
	return true
}

// isTerminalColorOscCode reports the OSC codes whose "?" form queries the
// terminal's palette, colors, or clipboard and whose reply carries the value.
func isTerminalColorOscCode(code string) bool {
	switch code {
	case "4", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "52":
		return true
	default:
		return false
	}
}

func isTerminalResponseOsc(payload []byte) bool {
	if len(payload) > 0 && (payload[0] == 'L' || payload[0] == 'l') {
		return true
	}
	code, value, ok := strings.Cut(string(payload), ";")
	if !ok || value == "?" {
		return false
	}
	return isTerminalColorOscCode(code)
}

func isTerminalResponseDcs(payload []byte) bool {
	return bytes.HasPrefix(payload, []byte(">|")) ||
		bytes.HasPrefix(payload, []byte("!|")) ||
		bytes.HasPrefix(payload, []byte("0+r")) ||
		bytes.HasPrefix(payload, []byte("1+r")) ||
		bytes.HasPrefix(payload, []byte("0$r")) ||
		bytes.HasPrefix(payload, []byte("1$r"))
}

func isTerminalResponseKitty(payload []byte) bool {
	if len(payload) < 2 || payload[0] != 'G' {
		return false
	}
	separator := bytes.IndexByte(payload, ';')
	if separator < 0 || separator+1 >= len(payload) {
		return false
	}
	response := payload[separator+1:]
	return bytes.HasPrefix(response, []byte("OK")) || isKittyErrorCode(response)
}

// isKittyErrorCode reports a Kitty graphics error reply: an errno-style code
// (E and capitals, such as EINVAL, ENOENT or ENOPARENT), then the end or a
// colon and its message.
func isKittyErrorCode(response []byte) bool {
	if len(response) < 2 || response[0] != 'E' {
		return false
	}
	for _, b := range response[1:] {
		if b == ':' {
			return true
		}
		if b < 'A' || b > 'Z' {
			return false
		}
	}
	return true
}

func isReplayUnsafeOscQuery(payload []byte) bool {
	if isProgramStatusQueryPayload(payload) {
		return true
	}
	code, value, ok := strings.Cut(string(payload), ";")
	if !ok || !strings.Contains(value, "?") {
		return false
	}
	return isTerminalColorOscCode(code)
}

func isReplayUnsafeDcsQuery(payload []byte) bool {
	return bytes.HasPrefix(payload, []byte("$q")) ||
		bytes.HasPrefix(payload, []byte("+q"))
}

func isReplayUnsafeKittyQuery(payload []byte) bool {
	if len(payload) < 2 || payload[0] != 'G' {
		return false
	}
	control := payload[1:]
	if separator := bytes.IndexByte(control, ';'); separator >= 0 {
		control = control[:separator]
	}
	for _, field := range bytes.Split(control, []byte{','}) {
		if bytes.Equal(field, []byte("a=q")) {
			return true
		}
	}
	return false
}

// isForwardableOscNotification reports whether a captured OSC payload is a
// desktop notification the client shows (OSC 9 / 777 / 99), mirroring the
// client's notify set. Internal 1337 agent-identity binds are excluded: the
// client ignores them and they must never surface as notifications.
func isForwardableOscNotification(payload []byte) bool {
	if !isReplayUnsafeOscNotification(payload) {
		return false
	}
	code, _, _ := bytes.Cut(payload, []byte(";"))
	return string(code) != "1337"
}

// isReplayUnsafeOscNotification reports whether payload is a desktop
// notification escape (OSC 9 / 777 / 99). These are transient events, so
// replaying them when a window is reattached would re-fire the notification.
func isReplayUnsafeOscNotification(payload []byte) bool {
	code, rest, ok := strings.Cut(string(payload), ";")
	if !ok {
		return false
	}
	switch code {
	case "99", "777":
		return true
	case "1337":
		if strings.HasPrefix(rest, monkeyMuxAgentIdentityOSCPrefix) {
			return true
		}
		for _, tool := range agentTools {
			if hooks := agentRegistry[tool].hooks; hooks != nil && hooks.osc1337Prefix != "" && strings.HasPrefix(rest, hooks.osc1337Prefix) {
				return true
			}
		}
		return false
	case "9":
		// iTerm2 notifications are `OSC 9 ; <text>`. ConEmu reuses OSC 9 with a
		// numeric sub-command (9;4 progress, 9;9 working dir, ...); leave those
		// alone since they aren't notifications.
		if first, _, hasSub := strings.Cut(rest, ";"); hasSub {
			if _, err := strconv.Atoi(strings.TrimSpace(first)); err == nil {
				return false
			}
		}
		return true
	default:
		return false
	}
}

func (w *muxWindow) processID() int {
	if w == nil || w.proc == nil {
		return 0
	}
	return w.proc.Pid()
}

func (w *muxWindow) metadataProcessIDLocked() int {
	if w.foregroundPid > 0 {
		return w.foregroundPid
	}
	return w.processID()
}

func (w *muxWindow) currentCommandLocked() string {
	if strings.TrimSpace(w.foregroundCommand) != "" {
		return w.foregroundCommand
	}
	return w.command
}

func (w *muxWindow) agentToolConfirmedLocked() bool {
	if strings.TrimSpace(w.nativeAcpProviderID) != "" || strings.TrimSpace(w.nativeAcpBridgeID) != "" {
		return nativeAgentToolForProvider(w.nativeAcpProviderID) != ""
	}
	if agentToolFromCommandName(w.currentCommandLocked()) != "" {
		return true
	}
	return w.agentToolConfirmed
}

func (w *muxWindow) agentToolLocked() string {
	if strings.TrimSpace(w.nativeAcpProviderID) != "" || strings.TrimSpace(w.nativeAcpBridgeID) != "" {
		return nativeAgentToolForProvider(w.nativeAcpProviderID)
	}
	if tool := agentToolFromCommandName(w.currentCommandLocked()); tool != "" {
		return tool
	}
	return agentToolFromRetainedMetadata(
		w.agentTool, w.agentToolConfirmed, w.paneTitle, w.name,
	)
}

// agentToolFromRetainedMetadata identifies the agent from what a window
// retains when no live command names it: the recorded tool, then the pane
// title and window name unless the tool was confirmed to have retired.
func agentToolFromRetainedMetadata(
	agentTool string,
	confirmed bool,
	paneTitle string,
	name string,
) string {
	if tool := strings.TrimSpace(agentTool); tool != "" {
		return tool
	}
	// A restored retired agent is now a known shell, even if its retained
	// title/name resembles another tool. Live commands still win above.
	if confirmed {
		return ""
	}
	if tool := agentToolFromTerminalTitle(paneTitle); tool != "" {
		return tool
	}
	return agentToolFromCommandName(name)
}

func (w *muxWindow) broadcastIdentityLocked() windowBroadcastIdentity {
	identity := windowBroadcastIdentity{
		taskStatus:                w.task.Status,
		name:                      w.name,
		cwd:                       w.cwd,
		worktreePathsKey:          strings.Join(w.worktreePaths, "\x00"),
		command:                   w.currentCommandLocked(),
		paneTitle:                 w.paneTitle,
		agentTool:                 w.agentToolLocked(),
		agentToolConfirmed:        w.agentToolConfirmedLocked(),
		agentModelProvider:        w.agentModelProvider,
		agentSessionID:            w.agentSessionID,
		agentSessionDir:           w.agentSessionDir,
		agentSessionPath:          w.agentSessionPath,
		agentSessionIdentityExact: w.agentSessionIdentityExact,
		agentSessionTitle:         w.agentSessionTitle,
		agentVersion:              w.agentVersion,
		agentResumable:            w.agentResumableLocked(),
		nativeAcpBridgeID:         w.nativeAcpBridgeID,
		nativeAcpProviderID:       w.nativeAcpProviderID,
		nativeAcpSessionID:        w.nativeAcpSessionID,
		panePid:                   w.metadataProcessIDLocked(),
		alert:                     w.alert,
		programStatus:             w.programStatusSummaryLocked(),
	}
	identity.programStatusReporter = w.programStatusReporter != nil
	if progress := w.terminalProgress; progress != nil {
		identity.progressActive = true
		identity.progressState = progress.State
		if progress.Percentage != nil {
			identity.progressHasPercentage = true
			identity.progressPercentage = *progress.Percentage
		}
	}
	return identity
}

func (s *muxServer) refreshAllProcessMetadata() {
	s.mu.Lock()
	windows := append([]*muxWindow(nil), s.windows...)
	s.mu.Unlock()
	for _, window := range windows {
		s.refreshProcessMetadata(window.id)
	}
}

func (s *muxServer) refreshProcessMetadata(windowID string) {
	s.refreshProcessMetadataWithForce(windowID, false)
}

func (s *muxServer) refreshProcessMetadataForce(windowID string) {
	s.refreshProcessMetadataWithForce(windowID, true)
}

func (s *muxServer) refreshProcessMetadataWithForce(windowID string, force bool) {
	s.mu.Lock()
	if windowID == "" {
		windowID = s.activeID
	}
	w := s.windowByIDLocked(windowID)
	now := time.Now()
	if w == nil || w.closed || w.pty == nil ||
		(!force && !w.lastProcessMetadataRefresh.IsZero() &&
			now.Sub(w.lastProcessMetadataRefresh) < processMetadataInterval) {
		s.mu.Unlock()
		return
	}
	wasInitialRefresh := w.lastProcessMetadataRefresh.IsZero()
	defer s.syncWindowSessionWorktree(windowID)
	defer s.refreshAgentSessionBinding(windowID)
	w.lastProcessMetadataRefresh = now
	pgrp := w.foregroundProcessGroupLocked()
	pty, process := w.pty, w.proc
	identity := w.broadcastIdentityLocked()
	fallbackTool := agentToolFromRetainedMetadata(
		w.agentTool, w.agentToolConfirmed, w.paneTitle, w.name,
	)
	sessionID := w.agentSessionID
	boundSessionID := sessionID
	sessionPath := w.agentSessionPath
	sessionAssigned := w.agentSessionAssigned
	sessionIdentityExact := w.agentSessionIdentityExact
	bridgeID := w.nativeAcpBridgeID
	knownNativeSessionID := w.nativeAcpSessionID
	windowCreatedAt := w.createdAt
	procPid := 0
	if process != nil {
		procPid = process.Pid()
	}
	prevVersionProbed := w.agentVersionProbed
	prevVersionTool := w.agentVersionTool
	prevVersionPid := w.agentVersionPid
	prevVersionStarted := w.agentVersionStarted
	prevVersionImage := w.agentVersionImage
	prevPolicyProbed := w.agentPolicyProbed
	prevPolicyTool := w.agentPolicyTool
	prevPolicyPid := w.agentPolicyPid
	prevPolicyStarted := w.agentPolicyStarted
	prevPolicyImage := w.agentPolicyImage
	prevStartRefresh := w.lastProcessStartRefresh
	prevPersistedKey := w.agentSessionPersistedKey
	prevPersisted := w.agentSessionPersisted
	isInteractiveShell := w.interactiveShell
	// Skip exec'ing `ps` when the foreground process group is unchanged and we
	// already know its command, rechecking periodically for exec-in-place.
	needCommandLookup := force ||
		wasInitialRefresh ||
		pgrp <= 0 ||
		pgrp != w.foregroundCommandPid ||
		w.foregroundCommand == "" ||
		w.lastForegroundCommandRefresh.IsZero() ||
		now.Sub(w.lastForegroundCommandRefresh) >= processCommandRecheckInterval
	existingCommand := w.foregroundCommand
	existingAgent := w.foregroundAgent
	existingAgentYolo := w.agentYolo
	existingAgentReadOnly := w.agentReadOnly
	s.mu.Unlock()

	command := existingCommand
	var agent foregroundAgent
	if needCommandLookup {
		switch {
		case force:
			command = commandNameForProcessGroupWithProcesses(pgrp, refreshCachedProcessTable(now))
		case agentToolFromCommandName(existingCommand) != "":
			command, agent = recheckAgentCommand(pgrp, existingCommand, existingAgent)
		default:
			command = commandNameForProcessGroup(pgrp)
		}
	}
	tool := identity.agentTool
	if bridgeID == "" && command != "" {
		tool = firstNonEmptyString(agentToolFromCommandName(command), fallbackTool)
	}
	versionTool := tool
	if bridgeID == "" && command != "" &&
		agentToolFromCommandName(command) == "" &&
		!isGenericRuntimeCommandName(command) {
		versionTool = ""
	}
	sessionTitle, nativeSessionID := w.readAgentSessionTitleAndNativeSessionID(
		tool, sessionID, sessionPath, bridgeID, knownNativeSessionID, now,
	)
	var pidStarted time.Time
	var pidImage string
	sessions := agentRegistry[tool].sessions
	needPeriodicFallback := bridgeID == "" &&
		tool != "" &&
		sessionID == "" &&
		sessions != nil &&
		sessions.periodicFallback != nil &&
		pgrp > 0
	needStartLookup := false
	if bridgeID == "" && (versionTool != "" || needPeriodicFallback) && pgrp > 0 {
		needStartLookup = (versionTool != "" && (!prevVersionProbed ||
			prevVersionTool != versionTool ||
			prevVersionPid != pgrp ||
			!prevPolicyProbed ||
			prevPolicyTool != versionTool ||
			prevPolicyPid != pgrp ||
			prevStartRefresh.IsZero() ||
			now.Sub(prevStartRefresh) >= processCommandRecheckInterval)) ||
			(needPeriodicFallback && prevVersionStarted.IsZero())
		if !needStartLookup {
			pidStarted = prevVersionStarted
			pidImage = prevVersionImage
		} else {
			pidStarted = processStartedAtForMetadata(pgrp)
			if pidStarted.IsZero() && pgrp == procPid {
				pidStarted = windowCreatedAt
			}
			if versionTool != "" {
				pidImage = processImageIdentityForMetadata(pgrp)
			}
		}
	}
	var policyUpdate windowAgentPolicyUpdate
	if bridgeID == "" {
		policyUpdate = evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
			command:            command,
			versionTool:        versionTool,
			pgrp:               pgrp,
			procPid:            procPid,
			interactiveShell:   isInteractiveShell,
			pidStarted:         pidStarted,
			pidImage:           pidImage,
			existingYolo:       existingAgentYolo,
			existingReadOnly:   existingAgentReadOnly,
			prevProbed:         prevPolicyProbed,
			prevTool:           prevPolicyTool,
			prevPid:            prevPolicyPid,
			prevStarted:        prevPolicyStarted,
			prevImage:          prevPolicyImage,
			readProcessCommand: processCommandLineForRestore,
		})
	}
	if needPeriodicFallback && !pidStarted.IsZero() {
		sessionID = sessions.periodicFallback(identity.cwd, pidStarted)
	}
	var probedVersion string
	shouldUpdateVersion := false
	if bridgeID == "" {
		if versionTool == "" || pgrp <= 0 {
			shouldUpdateVersion = prevVersionProbed || prevVersionTool != "" || prevVersionPid != 0
		} else {
			sameProcess := prevVersionProbed &&
				prevVersionTool == versionTool &&
				prevVersionPid == pgrp &&
				prevVersionStarted.Equal(pidStarted)
			// An exec-in-place upgrade preserves PID and start timestamp but
			// changes the running executable or script identity. Ignore a
			// script-path drop alone (when a runtime like Node overwrites its
			// cmdline via process.title without replacing the executable).
			imageChanged := sameProcess &&
				prevVersionImage != "" &&
				pidImage != "" &&
				prevVersionImage != pidImage &&
				!strings.HasPrefix(prevVersionImage, pidImage+"\x00")
			if !sameProcess || imageChanged {
				versionRefTime := pidStarted
				if imageChanged {
					versionRefTime = now
				}
				probedVersion = detectRunningAgentVersionForMetadata(versionTool, pgrp, versionRefTime, command)
				shouldUpdateVersion = true
			}
		}
	}
	persistedKey := ""
	persistedChecked := false
	persistedExists := false
	if bridgeID == "" && tool != "" && sessionID != "" && sessionAssigned && !sessionIdentityExact {
		persistedKey = tool + "\x00" + sessionID
		if !prevPersisted || prevPersistedKey != persistedKey {
			persistedChecked = true
			persistedExists = agentSessionExistsInStore(tool, sessionID)
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	// Re-check the process and the inputs the result was derived from. The
	// output reader keeps running meanwhile, so display-only state it changes
	// (titles, alerts, progress) must not discard the refresh.
	if s.windowByIDLocked(windowID) != w || w.closed || w.pty != pty || w.proc != process ||
		w.lastProcessMetadataRefresh != now || w.foregroundProcessGroupLocked() != pgrp ||
		w.agentToolLocked() != identity.agentTool || w.cwd != identity.cwd ||
		agentToolFromRetainedMetadata(w.agentTool, w.agentToolConfirmed, w.paneTitle, w.name) != fallbackTool {
		return
	}
	if command != "" {
		if needCommandLookup {
			w.lastForegroundCommandRefresh = now
			w.foregroundAgent = agent
		}
		w.noteForegroundCommandLocked(pgrp, command)
		w.resetWheelGovernorIfInactiveLocked()
	}
	if bridgeID == "" && policyUpdate.apply {
		w.agentYolo = policyUpdate.yolo
		w.agentReadOnly = policyUpdate.readOnly
		w.agentPolicyProbed = policyUpdate.probed
		w.agentPolicyTool = policyUpdate.tool
		w.agentPolicyPid = policyUpdate.pid
		w.agentPolicyStarted = policyUpdate.started
		w.agentPolicyImage = policyUpdate.image
	} else if bridgeID == "" && w.agentPolicyProbed && w.agentPolicyImage == "" && pidImage != "" &&
		w.agentPolicyPid == pgrp && w.agentPolicyTool == versionTool {
		w.agentPolicyImage = pidImage
	}
	if w.agentSessionPath == sessionPath && w.nativeAcpBridgeID == bridgeID &&
		w.agentSessionID == boundSessionID && w.nativeAcpSessionID == knownNativeSessionID {
		w.agentSessionTitle = sessionTitle
		if nativeSessionID != "" {
			w.setNativeAcpSessionIDLocked(nativeSessionID)
		}
	}
	if w.agentSessionID == "" && sessionID != "" && s.allowAgentSessionFallbackLocked(w, tool, sessionID) {
		w.agentSessionID = sessionID
		w.agentSessionIdentityExact = true
	}
	if shouldUpdateVersion {
		if versionTool == "" || pgrp <= 0 {
			w.agentVersion = ""
			w.agentVersionTool = ""
			w.agentVersionPid = 0
			w.agentVersionStarted = time.Time{}
			w.agentVersionImage = ""
			w.agentVersionProbed = false
			w.lastProcessStartRefresh = time.Time{}
		} else {
			w.agentVersion = probedVersion
			w.agentVersionTool = versionTool
			w.agentVersionPid = pgrp
			w.agentVersionStarted = pidStarted
			w.agentVersionImage = pidImage
			w.agentVersionProbed = true
			if needStartLookup {
				w.lastProcessStartRefresh = now
			}
		}
	} else if needStartLookup && bridgeID == "" && versionTool != "" && pgrp > 0 {
		if w.agentVersionImage == "" && pidImage != "" {
			w.agentVersionImage = pidImage
		}
		w.lastProcessStartRefresh = now
	}
	if persistedChecked && w.agentSessionID == sessionID && w.agentToolLocked() == tool {
		w.agentSessionPersisted = persistedExists
		w.agentSessionPersistedKey = persistedKey
	}
}

type windowAgentPolicyInput struct {
	command            string
	versionTool        string
	pgrp               int
	procPid            int
	interactiveShell   bool
	pidStarted         time.Time
	pidImage           string
	existingYolo       bool
	existingReadOnly   bool
	prevProbed         bool
	prevTool           string
	prevPid            int
	prevStarted        time.Time
	prevImage          string
	readProcessCommand func(int) []string
}

type windowAgentPolicyUpdate struct {
	apply    bool
	yolo     bool
	readOnly bool
	probed   bool
	tool     string
	pid      int
	started  time.Time
	image    string
}

func evaluateWindowAgentPolicyUpdate(in windowAgentPolicyInput) windowAgentPolicyUpdate {
	if isShellCommandName(in.command) {
		// While a non-interactive launch wrapper (`sh -c ...`) is still
		// starting the initial agent before any agent process has been probed,
		// preserve launch-time policy flags. Once an agent has been probed, or
		// in an interactive shell or fallback interactive shell, clear them.
		if !in.interactiveShell && !in.prevProbed && in.pgrp > 0 && in.pgrp == in.procPid &&
			(in.existingYolo || in.existingReadOnly) && in.readProcessCommand != nil {
			for _, arg := range in.readProcessCommand(in.pgrp) {
				if arg == "-c" {
					return windowAgentPolicyUpdate{}
				}
			}
		}
		if in.existingYolo || in.existingReadOnly || in.prevProbed || in.prevPid != 0 || in.prevTool != "" {
			return windowAgentPolicyUpdate{apply: true}
		}
		return windowAgentPolicyUpdate{}
	}
	if in.command != "" && in.versionTool == "" {
		if in.existingYolo || in.existingReadOnly || in.prevProbed || in.prevPid != 0 || in.prevTool != "" {
			return windowAgentPolicyUpdate{apply: true}
		}
		return windowAgentPolicyUpdate{}
	}
	if in.versionTool == "" || in.pgrp <= 0 {
		return windowAgentPolicyUpdate{}
	}
	sameProcess := in.prevProbed &&
		in.prevTool == in.versionTool &&
		in.prevPid == in.pgrp &&
		in.prevStarted.Equal(in.pidStarted)
	imageChanged := sameProcess &&
		in.prevImage != "" &&
		in.pidImage != "" &&
		in.prevImage != in.pidImage &&
		!strings.HasPrefix(in.prevImage, in.pidImage+"\x00")
	if sameProcess && !imageChanged {
		return windowAgentPolicyUpdate{}
	}
	var argv []string
	if in.readProcessCommand != nil {
		argv = in.readProcessCommand(in.pgrp)
	}
	probedYolo := isCommandLineYoloForAgent(in.versionTool, "", argv, nil)
	probedReadOnly := !probedYolo && isCommandLineReadOnlyForAgent(in.versionTool, "", argv, nil)
	update := windowAgentPolicyUpdate{
		apply:   true,
		probed:  true,
		tool:    in.versionTool,
		pid:     in.pgrp,
		started: in.pidStarted,
		image:   in.pidImage,
	}
	switch {
	case probedYolo:
		update.yolo = true
	case probedReadOnly:
		update.readOnly = true
	case !in.prevProbed && (in.existingYolo || in.existingReadOnly):
		// Initial launched agent process: preserve launch-time flags (for
		// example env-based OPENCODE_PERMISSION or unreadable/stripped argv).
		update.yolo = in.existingYolo
		update.readOnly = in.existingReadOnly && !in.existingYolo
	}
	return update
}

// themeHintFocusTransitionLocked reports whether theme refresh should send a
// synthetic FocusOut/FocusIn pair.
//
// Any focus-reporting window gets this nudge — including coding agents we do
// not yet detect by name. DEC 2031 is not required: focus mode is the opt-in.
// Apps that never enabled focus reporting are left alone.
func (w *muxWindow) themeHintFocusTransitionLocked() bool {
	return w.focusModeActiveLocked()
}

// Theme refresh proactively notifies subscribers and nudges focus-aware apps.
// OSC color replies only answer live queries in handleWindowOutput: replaying
// an old reply can insert it into an app's prompt. Agent identity is irrelevant.
func (w *muxWindow) themeHintRefreshDataLocked(themeHint []byte) []byte {
	if w.themeHintModeReportLocked() {
		return terminalThemeModeReportFromHint(themeHint)
	}
	return nil
}

// themeHintModeReportLocked reports whether this window should receive the DEC
// 997 color-scheme mode report (?997;1n dark / ?997;2n light) on a theme
// refresh.
//
// DEC private mode 2031 is the only opt-in. Apps that want live theme flips
// enable it after startup (Copilot CLI does so after its OSC 10/11 + ?996n
// handshake; Cursor Agent enables it from its theme-detection hook). Gating on
// 2031 — not an agent-name allowlist — keeps future agents working and avoids
// pushing unsolicited CSI at shells or TUIs that never asked for color-scheme
// updates. CSI mode reports are also safe under Windows ConPTY, unlike
// unsolicited OSC color pushes which must stay suppressed there.
func (w *muxWindow) themeHintModeReportLocked() bool {
	return w.themeRefreshModeActiveLocked()
}

func (w *muxWindow) themeRefreshModeActiveLocked() bool {
	if w == nil || !w.privateModes["2031"] {
		return false
	}
	activePid := w.activeForegroundPidLocked()
	return w.themeRefreshModeProcessID <= 0 ||
		activePid <= 0 ||
		w.themeRefreshModeProcessID == activePid
}

func (w *muxWindow) activeForegroundPidLocked() int {
	if w.pty == nil {
		return w.metadataProcessIDLocked()
	}
	return w.foregroundProcessGroupLocked()
}

func (w *muxWindow) focusModeActiveLocked() bool {
	if w == nil || !w.focusModeEnabled {
		return false
	}
	activePid := w.activeForegroundPidLocked()
	return w.focusModeProcessID <= 0 ||
		activePid <= 0 ||
		w.focusModeProcessID == activePid
}

func commandNameForProcessGroup(pgrp int) string {
	return commandNameForProcessGroupWithProcesses(pgrp, cachedProcessTable(time.Now()))
}

func commandNameForProcessGroupWithProcesses(pgrp int, processes map[int]processInfo) string {
	if pgrp <= 0 {
		return ""
	}
	info := processes[pgrp]
	directCommand := commandNameFromProcessFields(info.comm, info.args)
	if directCommand != "" &&
		!isGenericRuntimeCommandName(directCommand) &&
		!isShellCommandName(directCommand) {
		return directCommand
	}

	fallback := directCommand
	if agentToolFromCommandName(fallback) != "" {
		return fallback
	}

	if len(processes) == 0 {
		return fallback
	}
	for _, process := range processes {
		if process.pgid != pgrp {
			continue
		}
		command := commandNameFromProcessFields(process.comm, process.args)
		if command == "" {
			continue
		}
		if agentToolFromCommandName(command) != "" {
			return command
		}
		if process.pid == pgrp && !isGenericRuntimeCommandName(command) {
			return command
		}
		if fallback == "" ||
			(!isShellCommandName(command) &&
				!isGenericRuntimeCommandName(command)) {
			fallback = command
		}
	}
	return fallback
}

func commandNameFromProcessFields(command string, args string) string {
	commTool := agentToolFromCommandName(command)
	argsCommand := agentCommandNameFromProcessArgs(args)
	if commTool != "" {
		// Prefer a recognized agent executable in comm (for example Grok
		// Build's agent-host invoked via a cursor-agent symlink) over a
		// conflicting tool token in args. Keep argsCommand when both name the
		// same tool so executable aliases (e.g. opencode2) survive, or when
		// args resolves a cursor-agent symlink under ~/.grok/bin to grok.
		if argsCommand != "" {
			argsTool := agentToolFromCommandName(argsCommand)
			if argsTool == commTool || (commTool == "cursor-agent" && argsTool == "grok") {
				return argsCommand
			}
		}
		return canonicalAgentCommandName(command)
	}
	if argsCommand != "" {
		return argsCommand
	}
	if command := cleanProcessCommandName(command); command != "" {
		return command
	}
	return cleanProcessCommandName(args)
}

func cleanProcessCommandName(value string) string {
	for _, line := range strings.Split(value, "\n") {
		command := strings.TrimSpace(line)
		if command == "" {
			continue
		}
		return executableName(strings.Fields(command)[0])
	}
	return ""
}

// executableName is cleanProcessCommandName for a single executable path,
// whose directories may have spaces in their names.
func executableName(path string) string {
	path = strings.Trim(path, `"'`)
	if path == "" {
		return ""
	}
	name := strings.TrimSuffix(filepath.Base(path), ".exe")
	return strings.TrimSuffix(name, ".js")
}

func agentCommandNameFromProcessArgs(args string) string {
	if tool := agentLaunchToolFromCommand(args); tool != "" {
		return tool
	}
	trimmed := strings.TrimSpace(args)
	if trimmed == "" {
		return ""
	}
	for _, token := range strings.Fields(trimmed) {
		if strings.HasPrefix(token, "@") {
			continue
		}
		if agentToolFromCommandName(token) != "" {
			return canonicalAgentCommandName(token)
		}
	}

	return agentToolFromProcessArgsSubstring(strings.ToLower(trimmed))
}

func agentToolFromCommandText(command string) string {
	if tool := agentLaunchToolFromCommand(command); tool != "" {
		return tool
	}
	return firstNonEmptyString(
		agentToolFromCommandName(commandNameFromShellCommand(command)),
		agentToolFromCommandName(agentCommandNameFromProcessArgs(command)),
	)
}

func monkeyMuxAgentLaunchCommand(command string) string {
	for _, tool := range agentTools {
		if rewrite := agentRegistry[tool].launch.rewriteLaunchCommand; rewrite != nil {
			if rewritten, ok := rewrite(command); ok {
				return rewritten
			}
		}
	}
	return rewriteAgentLaunchCommand(command)
}

func agentLaunchEnvironment(tool string, startInYoloMode bool) []string {
	return agentLaunchEnvironmentForOS(tool, startInYoloMode, runtime.GOOS)
}

func agentLaunchEnvironmentForOS(tool string, startInYoloMode bool, goos string) []string {
	// On Unix, agentLaunchCommand sets yoloEnvKey inline for the agent command
	// only. Putting it on cmd.Env would leak YOLO permissions into
	// holdAgentWindowCommand's `exec $SHELL -i` fallback shell.
	if goos != "windows" || !startInYoloMode {
		return nil
	}
	launch := agentRegistry[tool].launch
	if launch.yoloEnvKey == "" {
		return nil
	}
	return []string{launch.yoloEnvKey + "=" + launch.yoloEnvValue}
}

func agentLaunchCommand(tool string, startInYoloMode bool, executables ...string) string {
	return agentLaunchCommandWithReadOnly(tool, startInYoloMode, false, executables...)
}

func agentLaunchCommandWithReadOnly(tool string, startInYoloMode bool, readOnly bool, executables ...string) string {
	if readOnly {
		startInYoloMode = false
	}
	launch := agentRegistry[tool].launch
	if launch.customLaunchCommand != nil {
		return launch.customLaunchCommand(restoreWindowState{}, startInYoloMode)
	}
	command := launch.executable
	if len(executables) > 0 && executables[0] != "" {
		var ok bool
		command, ok = shellExecutableCommand(executables[0])
		if !ok {
			return ""
		}
	}
	if command == "" {
		return ""
	}
	if readOnly {
		if launch.readOnlyFlags != "" {
			command += " " + launch.readOnlyFlags
		}
		return command
	}
	if startInYoloMode {
		if launch.permissionFlags != "" {
			command += " " + launch.permissionFlags
		}
		if launch.yoloEnvKey != "" && runtime.GOOS != "windows" {
			command = launch.yoloEnvKey + "=" + shellQuote(launch.yoloEnvValue) + " " + command
		}
	}
	return command
}

func agentResumeCommand(tool string, sessionID string, startInYoloMode bool, executables ...string) string {
	return agentResumeCommandWithReadOnly(tool, sessionID, startInYoloMode, false, executables...)
}

func agentResumeCommandWithReadOnly(tool string, sessionID string, startInYoloMode bool, readOnly bool, executables ...string) string {
	if readOnly {
		startInYoloMode = false
	}
	quotedSessionID, ok := shellArgument(sessionID)
	if !ok {
		return ""
	}
	spec := agentRegistry[tool].launch
	if spec.customResumeCommand != nil {
		return spec.customResumeCommand(restoreWindowState{}, sessionID, startInYoloMode)
	}
	launch := agentLaunchCommandWithReadOnly(tool, startInYoloMode, readOnly, executables...)
	if launch == "" {
		return ""
	}
	if sessionID == "_continue" && spec.continueArgs != "" {
		return launch + " " + spec.continueArgs
	}
	return launch + " " + spec.resumeArgument + " " + quotedSessionID
}

func canonicalAgentCommandName(command string) string {
	cleaned := cleanProcessCommandName(command)
	tool := agentToolFromCommandName(command)
	if tool != "" {
		descriptor := agentRegistry[tool]
		if descriptor.identity.preserveExecutableAlias ||
			slices.Contains(descriptor.launch.executableSearchOrder, strings.ToLower(cleaned)) {
			// CurrentCommand is also serialized into restore state. Keep static
			// CLI aliases (e.g. opencode2, codex-cli, claude-code) so restore
			// relaunches the same CLI as before, while collapsing dynamic
			// binaries (e.g. muse-bin-*) and ACP-only adapters to the tool id.
			return cleaned
		}
	}
	return firstNonEmptyString(tool, cleaned)
}

// resumeCommandWithFreshFallback wraps a restored agent's --resume command
// so a resume that exits immediately falls back to launching the agent fresh,
// keeping the restored window alive instead of letting it vanish.
//
// After a MonkeyMux helper upgrade every window is recreated by relaunching its
// foreground process. For an agent this is something like `copilot --resume
// <id>`. When that session can no longer be resumed — a window that never
// committed a session before the restart, a session store that lives on another
// machine, a stale id — the CLI prints an error and exits non-zero (Copilot CLI
// reports "No session, task, or name matched" and exits 1). The window's shell
// then has nothing left to run, so the pane closes and the user loses the whole
// window. Falling back to a fresh launch preserves the window; a successful
// resume runs interactively and only exits when the user quits, so the "||"
// branch is reached solely when the resume itself failed to start. An
// intentional close signals the whole process group (SIGHUP), which terminates
// the shell before it can reach the fallback, so closing a window never
// relaunches the agent. During Codex server teardown, shutdownCodex freezes the
// wrapping shell before TERM and leaves it stopped through the final group kill.
func resumeCommandWithFreshFallback(resume string, launch string) string {
	resume = strings.TrimSpace(resume)
	launch = strings.TrimSpace(launch)
	if resume == "" {
		return launch
	}
	if launch == "" || launch == resume {
		return resume
	}
	return shellOrElseJoin(resume, launch)
}

func isGenericRuntimeCommandName(command string) bool {
	switch strings.ToLower(cleanProcessCommandName(command)) {
	case "node", "nodejs", "npm", "npx", "bun", "deno", "python", "python3":
		return true
	default:
		return false
	}
}

func isShellCommandName(command string) bool {
	switch shellProcessName(command) {
	case "sh", "bash", "zsh", "fish", "dash", "ksh", "ash", "mksh", "oksh",
		"yash", "csh", "tcsh", "nu", "elvish", "xonsh",
		"cmd", "powershell", "pwsh":
		return true
	default:
		return false
	}
}

// shellProcessName is a command name with the leading dash a login shell's
// process name carries removed: macOS reports MonkeyMux's own shell as -zsh.
func shellProcessName(command string) string {
	return strings.TrimPrefix(strings.ToLower(cleanProcessCommandName(command)), "-")
}

func commandNameFromShellCommand(command string) string {
	normalized := strings.TrimSpace(command)
	for normalized != "" {
		if match := leadingCdCommandPattern.FindStringIndex(normalized); match != nil && match[0] == 0 {
			normalized = strings.TrimSpace(normalized[match[1]:])
			continue
		}
		if match := leadingEnvPattern.FindStringIndex(normalized); match != nil && match[0] == 0 {
			normalized = strings.TrimSpace(normalized[match[1]:])
			continue
		}
		break
	}
	token := leadingShellToken(normalized)
	if token == "" {
		return ""
	}
	if isGrokUnifiedBinaryPath(token) {
		return "grok"
	}
	return executableName(token)
}

func leadingShellToken(value string) string {
	trimmed := strings.TrimSpace(value)
	if trimmed == "" {
		return ""
	}
	if quote := trimmed[0]; quote == '\'' || quote == '"' {
		if end := strings.IndexByte(trimmed[1:], quote); end >= 0 {
			return trimmed[1 : end+1]
		}
	}
	fields := strings.Fields(trimmed)
	if len(fields) == 0 {
		return ""
	}
	return fields[0]
}

// observeTerminalModesLocked tracks the modes a replay restores from a chunk
// of the window's output. Called before observeTerminalOutputStateLocked
// takes in the chunk, so terminalOutputUtf8Remaining tells whether it starts
// inside a character.
func (w *muxWindow) observeTerminalModesLocked(chunk []byte) {
	if len(chunk) == 0 {
		return
	}
	data := chunk
	leadingUtf8Prefix := leadingUtf8ContinuationPrefix(chunk, w.terminalOutputUtf8Remaining)
	if len(w.csiBuffer) > 0 {
		combined := make([]byte, 0, len(w.csiBuffer)+len(chunk))
		combined = append(combined, w.csiBuffer...)
		combined = append(combined, chunk...)
		data = combined
		leadingUtf8Prefix = 0
		w.csiBuffer = nil
	}

	for index := 0; index < len(data); index++ {
		paramsStart := index + 1
		eightBit := false
		switch {
		case data[index] == 0x9b:
			if index < leadingUtf8Prefix || isUtf8ContinuationAt(data, index) {
				continue
			}
			eightBit = true
		case data[index] != '\x1b':
			continue
		case index+1 >= len(data):
			w.storePartialCsiLocked(data[index:])
			return
		default:
			switch data[index+1] {
			case '[':
				paramsStart = index + 2
			case 'c':
				w.resetTerminalModesLocked(true)
				index++
				continue
			case '=':
				w.applicationKeypadEnabled = true
				w.applicationKeypadKnown = true
				index++
				continue
			case '>':
				w.applicationKeypadEnabled = false
				w.applicationKeypadKnown = true
				index++
				continue
			default:
				continue
			}
		}

		end := csiSequenceEnd(data, paramsStart)
		if end < 0 {
			w.storePartialCsiLocked(data[index:])
			return
		}
		final := data[end]
		rawParams := data[paramsStart:end]
		index = end
		switch final {
		case 'n', 'p':
			if len(rawParams) > 0 && rawParams[0] == '?' {
				w.observeVisibilityCsiLocked(string(rawParams), final)
			} else if !eightBit && final == 'p' && len(rawParams) == 1 && rawParams[0] == '!' {
				w.resetTerminalModesLocked(false)
			}
		case 'h', 'l':
			if eightBit {
				// A terminal that decodes UTF-8 does not read a raw 0x9b as CSI,
				// so it changes none of the attached terminal's modes. The
				// visibility mode is MonkeyMux's own, and its parsers do.
				if len(rawParams) > 0 && rawParams[0] == '?' {
					forEachCsiModeParamBytes(rawParams[1:], func(mode []byte) {
						if isVisibilityReportsModeBytes(mode) {
							w.setVisibilityReportsLocked(final == 'h')
						}
					})
				}
				continue
			}
			enabled := final == 'h'
			if len(rawParams) > 0 && rawParams[0] == '?' {
				forEachCsiModeParamBytes(rawParams[1:], func(mode []byte) {
					w.setPrivateModeBytesLocked(mode, enabled)
				})
			} else if len(rawParams) > 0 {
				forEachCsiModeParamBytes(rawParams, func(mode []byte) {
					if len(mode) == 1 && mode[0] == '4' {
						w.insertModeEnabled = enabled
						w.insertModeKnown = true
					}
				})
			}
		case 'u':
			if !eightBit && len(rawParams) > 0 &&
				(rawParams[0] == '>' || rawParams[0] == '<' || rawParams[0] == '=') {
				w.observeKittyKeyboardLocked(string(rawParams))
			}
		case 'm':
			if !eightBit && len(rawParams) > 0 && rawParams[0] == '>' {
				w.observeModifyOtherKeysLocked(string(rawParams))
			}
		}
	}
}

// resetTerminalModesLocked applies RIS (full) or DECSTR to the modes a replay
// restores, as the screen model and the client apply them to their own state,
// so the next replay does not re-enable what the terminal already reset.
// DECSTR returns IRM, DECOM, DECAWM, DECCKM, DECKPAM, DECTCEM, bracketed paste
// and focus reporting to their power-up values; RIS also leaves the alternate
// screen and resets mouse reporting, the keyboard encodings, DECBKM, reverse
// video, cursor blink and visibility reports, and turns grapheme clustering
// (2027) back on. Neither touches colour-scheme updates (2031), which the
// client keeps outside its terminal state, or ConPTY's win32-input-mode.
func (w *muxWindow) resetTerminalModesLocked(full bool) {
	modes := []string{"1", "6", "7", "1004", "2004"}
	if full {
		modes = append(modes, "1000", "1002", "1003", "1006", "1007", "1047", "1049", "67", "5", "12", "5522", "2027")
		w.resetKeyboardModesLocked()
		w.resetVisibilityReportsLocked()
	}
	for _, mode := range modes {
		if _, ok := w.privateModes[mode]; ok {
			w.setPrivateModeLocked(mode, mode == "7" || mode == "2027")
		}
	}
	w.setPrivateModeLocked("25", true)
	w.insertModeEnabled, w.insertModeKnown = false, true
	w.applicationKeypadEnabled, w.applicationKeypadKnown = false, true
}

func (w *muxWindow) storePartialCsiLocked(data []byte) {
	if len(data) > csiBufferLimitBytes {
		w.csiBuffer = nil
		return
	}
	w.csiBuffer = append(w.csiBuffer[:0], data...)
}

// appendPendingTerminalQueriesLocked scans a chunk of the window's child output
// for terminal capability/status queries (CSI, OSC, and DCS). It is called only
// while no terminal is showing the window, so these queries are not being
// forwarded to a terminal that could answer them.
//
// Queries whose reply is constant for the attached terminal are answered right
// away from [hint]: the returned bytes must be written to the window's pty by
// the caller. This is what keeps an agent relaunched by an upgrade restore from
// timing out on its startup XTVERSION/device-attribute probes and settling on a
// less capable rendering mode while it waits in a background (or not yet
// attached) window.
//
// The colour-scheme query (`CSI ? 996 n`) is answered from [themeHint], which
// carries the client's current dark/light mode report. Buffering it instead
// would replay it to the terminal on the next attach, and the reply lands in
// the window pty as input: if the process that asked has exited by then (an
// agent that quit while the window ran unwatched), its shell echoes the reply
// as literal `^[[?997;1n` text at the prompt.
//
// The remaining queries are buffered in pendingTerminalQueries, and
// flushPendingTerminalQueriesLocked re-delivers them once a terminal attaches
// or the window is selected. A query split across pty reads is carried in
// pendingTerminalQueryCarry until the rest arrives. Queries answered from the
// cached theme hint are stripped before reaching this scanner.
//
// A capability probe group is conventionally terminated by a fence query — DA1
// or DSR — that the child reads as "the terminal has answered everything it
// supports". Answering a fence from the hint while an earlier probe of the same
// group is still buffered would close the group before those answers exist, so
// fence queries are only answered while nothing is already waiting on the
// terminal. That keeps a probe group the daemon cannot fully answer (XTGETTCAP,
// DECRQM, kitty graphics) on the buffer-and-replay path, in emission order,
// exactly as before.
func (w *muxWindow) appendPendingTerminalQueriesLocked(
	chunk []byte,
	hint []byte,
	themeHint []byte,
) []byte {
	if len(chunk) == 0 {
		return nil
	}
	var answers []byte
	var hintResponses map[string][]byte
	hintParsed := false
	withinAnswerBudget := func(response []byte) bool {
		// Bound what a window running unwatched can push into its own child's
		// stdin. Output replayed into a background window (an ANSI art file, a
		// terminal recording) can carry an unbounded stream of device attribute
		// queries, and synthesizing a reply for each would block the window's
		// reader goroutine on a child that is not draining its input. Queries
		// past the budget fall through to the buffer, whose own limit then
		// closes the fence gate below for the rest of the stream.
		return len(response) > 0 &&
			w.capabilityAnswerBytes+len(answers)+len(response) <=
				pendingTerminalQueryLimitBytes
	}
	answerFor := func(sequence []byte) []byte {
		// Like XTVERSION, the colour-scheme query is never used as a probe
		// group terminator, so it is answered even behind a buffered probe.
		if isTerminalColorSchemeQuery(sequence) {
			response := terminalThemeModeReportFromHint(themeHint)
			if !withinAnswerBudget(response) {
				return nil
			}
			return response
		}
		key := capabilityQueryKey(sequence)
		if key == "" {
			return nil
		}
		// DA1/DA2/DA3 and DSR are the conventional group terminators, so they
		// are only answered while nothing is already waiting on the terminal.
		// XTVERSION is never used as a terminator — its DCS reply identifies
		// itself — so it is answered even behind a buffered probe, which is
		// what actually restores an agent's richer rendering mode.
		if key != capabilityHintKeyTerminalVersion &&
			(len(w.pendingTerminalQueries) > 0 ||
				len(w.pendingTerminalQueriesInFlight) > 0) {
			return nil
		}
		if !hintParsed {
			hintResponses = capabilityHintResponseMap(hint)
			hintParsed = true
		}
		response := hintResponses[key]
		if !withinAnswerBudget(response) {
			return nil
		}
		return response
	}
	data := chunk
	previousUtf8Remaining := w.queryUtf8Remaining
	leadingUtf8Prefix := leadingUtf8ContinuationPrefix(
		data,
		previousUtf8Remaining,
	)
	w.queryUtf8Remaining = 0
	if len(w.pendingTerminalQueryCarry) > 0 {
		combined := make([]byte, 0, len(w.pendingTerminalQueryCarry)+len(chunk))
		combined = append(combined, w.pendingTerminalQueryCarry...)
		combined = append(combined, chunk...)
		data = combined
		w.pendingTerminalQueryCarry = nil
		leadingUtf8Prefix = 0
	}
	for index := 0; index < len(data); {
		sequenceEnd, isQuery, incomplete, recognized :=
			terminalQuerySequenceAtWithUtf8Prefix(
				data,
				index,
				leadingUtf8Prefix,
			)
		if incomplete {
			w.queryUtf8Remaining = 0
			w.storePartialPendingTerminalQueryLocked(data[index:])
			w.capabilityAnswerBytes += len(answers)
			return answers
		}
		if !recognized {
			index++
			continue
		}
		sequence := data[index:sequenceEnd]
		if isQuery {
			if response := answerFor(sequence); len(response) > 0 {
				answers = append(answers, response...)
			} else if len(w.pendingTerminalQueries)+len(sequence) <=
				pendingTerminalQueryLimitBytes {
				w.pendingTerminalQueries = append(
					w.pendingTerminalQueries,
					sequence...,
				)
			}
		}
		index = sequenceEnd
	}
	w.queryUtf8Remaining = nextQueryUtf8Remaining(
		data,
		previousUtf8Remaining,
		leadingUtf8Prefix,
	)
	w.capabilityAnswerBytes += len(answers)
	return answers
}

func (w *muxWindow) storePartialPendingTerminalQueryLocked(data []byte) {
	if len(data) > pendingTerminalQueryLimitBytes {
		w.pendingTerminalQueryCarry = nil
		return
	}
	w.pendingTerminalQueryCarry = append(w.pendingTerminalQueryCarry[:0], data...)
}

func (w *muxWindow) setPrivateModeLocked(mode string, enabled bool) {
	if isVisibilityReportsMode(mode) {
		w.setVisibilityReportsLocked(enabled)
		return
	}
	if mode == "25" {
		w.cursorVisible = enabled
		w.cursorVisibilityKnown = true
		return
	}
	if mode == "9001" {
		w.win32InputMode = enabled
		return
	}
	if mode == "1004" {
		w.focusModeEnabled = enabled
		if enabled {
			w.focusModeProcessID = w.activeForegroundPidLocked()
		} else {
			w.focusModeProcessID = 0
		}
	}
	if mode == "2031" {
		if enabled {
			w.themeRefreshModeProcessID = w.activeForegroundPidLocked()
		} else {
			w.themeRefreshModeProcessID = 0
		}
	}
	if _, ok := trackedPrivateModes[mode]; !ok {
		return
	}
	if w.privateModes == nil {
		w.privateModes = map[string]bool{}
	}
	w.privateModes[mode] = enabled
	if mode == "1000" || mode == "1002" || mode == "1003" {
		// Remember which foreground process owns mouse tracking so it can be
		// suppressed once that process is no longer in the foreground. Clear it
		// once no mouse-tracking mode remains enabled.
		if w.reportsMouseWheelRawLocked() {
			if enabled {
				w.mouseTrackingProcessID = w.activeForegroundPidLocked()
			}
		} else {
			w.mouseTrackingProcessID = 0
		}
		w.resetWheelGovernorIfInactiveLocked()
	}
}

func (w *muxWindow) setPrivateModeBytesLocked(mode []byte, enabled bool) {
	if isVisibilityReportsModeBytes(mode) {
		w.setVisibilityReportsLocked(enabled)
		return
	}
	if string(mode) == "25" {
		w.cursorVisible = enabled
		w.cursorVisibilityKnown = true
		return
	}
	if string(mode) == "9001" {
		w.win32InputMode = enabled
		return
	}
	if string(mode) == "1004" || string(mode) == "2031" {
		w.setPrivateModeLocked(string(mode), enabled)
		return
	}
	if _, ok := trackedPrivateModes[string(mode)]; !ok {
		return
	}
	w.setPrivateModeLocked(string(mode), enabled)
}

func forEachCsiModeParamBytes(params []byte, fn func(mode []byte)) {
	for len(params) > 0 {
		sep := bytes.IndexByte(params, ';')
		var part []byte
		if sep < 0 {
			part = params
			params = nil
		} else {
			part = params[:sep]
			params = params[sep+1:]
		}
		if len(part) == 0 {
			continue
		}
		if colon := bytes.IndexByte(part, ':'); colon >= 0 {
			part = part[:colon]
		}
		if len(part) > 0 {
			fn(part)
		}
	}
}

func csiModeParams(params string) []string {
	if params == "" {
		return nil
	}
	parts := strings.Split(params, ";")
	modes := make([]string, 0, len(parts))
	for _, part := range parts {
		if part == "" {
			continue
		}
		mode, _, _ := strings.Cut(part, ":")
		if mode != "" {
			modes = append(modes, mode)
		}
	}
	return modes
}

func (w *muxWindow) cursorVisibleForReplayLocked() bool {
	return !w.cursorVisibilityKnown || w.cursorVisible
}

func cursorVisibilityReplaySequence(visible bool) string {
	if visible {
		return "\x1b[?25h"
	}
	return "\x1b[?25l"
}

func (w *muxWindow) observeTerminalMetadataLocked(chunk []byte) []string {
	if len(chunk) == 0 {
		return nil
	}
	data := chunk
	leadingUtf8Prefix := leadingUtf8ContinuationPrefix(
		chunk,
		w.terminalOutputUtf8Remaining,
	)
	if len(w.oscBuffer) > 0 {
		combined := make([]byte, 0, len(w.oscBuffer)+len(chunk))
		combined = append(combined, w.oscBuffer...)
		combined = append(combined, chunk...)
		data = combined
		leadingUtf8Prefix = 0
		w.oscBuffer = nil
	}

	var observedThemeQueries []string
	for len(data) > 0 {
		sequenceStart := -1
		payloadStart := -1
		for index := 0; index < len(data); index++ {
			switch data[index] {
			case '\x1b':
				if index+1 >= len(data) {
					w.storePartialOscLocked(data[index:])
					return observedThemeQueries
				}
				if data[index+1] == ']' {
					sequenceStart = index
					payloadStart = index + 2
				} else if data[index+1] == 'c' {
					// RIS removes every OSC 7501 record. Handled in this scan,
					// not with the other modes, so it applies in byte order
					// with the reports around it.
					w.resetProgramStatusLocked()
					w.noteProgramStatusStepLocked()
				}
			case 0x9d:
				if index >= leadingUtf8Prefix &&
					!isUtf8ContinuationAt(data, index) {
					sequenceStart = index
					payloadStart = index + 1
				}
			}
			if sequenceStart >= 0 {
				break
			}
		}
		if sequenceStart < 0 {
			return observedThemeQueries
		}

		payloadEnd, terminatorLength, ok := findOscTerminator(data[payloadStart:])
		if !ok {
			w.storePartialOscLocked(data[sequenceStart:])
			return observedThemeQueries
		}
		payload := data[payloadStart : payloadStart+payloadEnd]
		// MonkeyMux answers OSC 7501 queries in either form, and the asker
		// becomes the window's reporter. Noted here, in byte order with RIS
		// and the reports around it.
		if isProgramStatusQueryPayload(payload) {
			w.noteProgramStatusReporterLocked()
		}
		observedThemeQueries = appendThemeQueryKeys(
			observedThemeQueries,
			w.applyOscPayloadLocked(string(payload)),
		)
		data = data[payloadStart+payloadEnd+terminatorLength:]
		leadingUtf8Prefix = 0
	}
	return observedThemeQueries
}

func findOscTerminator(data []byte) (payloadEnd int, terminatorLength int, ok bool) {
	for i := 0; i < len(data); i++ {
		switch data[i] {
		case '\a':
			return i, 1, true
		case 0x9c:
			if !isUtf8ContinuationAt(data, i) {
				return i, 1, true
			}
		case '\x1b':
			if i+1 >= len(data) {
				return 0, 0, false
			}
			if data[i+1] == '\\' {
				return i, 2, true
			}
		}
	}
	return 0, 0, false
}

func findStringTerminator(
	data []byte,
) (payloadEnd int, terminatorLength int, ok bool) {
	for index := 0; index < len(data); index++ {
		if data[index] == 0x9c && !isUtf8ContinuationAt(data, index) {
			return index, 1, true
		}
		if data[index] == '\x1b' &&
			index+1 < len(data) &&
			data[index+1] == '\\' {
			return index, 2, true
		}
	}
	return 0, 0, false
}

func isUtf8ContinuationAt(data []byte, index int) bool {
	if index <= 0 || index >= len(data) || data[index]&0xc0 != 0x80 {
		return false
	}
	for start := index - 1; start >= 0 && index-start <= 3; start-- {
		if data[start]&0xc0 == 0x80 {
			continue
		}
		expected := utf8ContinuationCount(data[start])
		return expected > 0 && index-start <= expected
	}
	return false
}

func (w *muxWindow) storePartialOscLocked(data []byte) {
	if len(data) > oscBufferLimitBytes {
		w.oscBuffer = nil
		return
	}
	w.oscBuffer = append(w.oscBuffer[:0], data...)
}

func copyTerminalProgressSnapshot(
	progress *terminalProgressSnapshot,
) *terminalProgressSnapshot {
	if progress == nil {
		return nil
	}
	copied := &terminalProgressSnapshot{State: progress.State}
	if progress.Percentage != nil {
		percentage := *progress.Percentage
		copied.Percentage = &percentage
	}
	return copied
}

func (w *muxWindow) applyTerminalProgressPayloadLocked(value string) {
	parts := strings.Split(value, ";")
	if len(parts) < 2 || strings.TrimSpace(parts[0]) != "4" {
		return
	}
	state, err := strconv.Atoi(strings.TrimSpace(parts[1]))
	if err != nil {
		return
	}
	switch state {
	case 0:
		w.terminalProgress = nil
	case 1:
		percentage, ok := terminalProgressPercentage(parts, 2)
		if !ok {
			return
		}
		w.terminalProgress = &terminalProgressSnapshot{
			State:      state,
			Percentage: &percentage,
		}
	case 2, 4:
		var percentage *int
		if len(parts) > 2 && strings.TrimSpace(parts[2]) != "" {
			parsed, ok := terminalProgressPercentage(parts, 2)
			if !ok {
				return
			}
			percentage = &parsed
		} else if w.terminalProgress != nil && w.terminalProgress.Percentage != nil {
			parsed := *w.terminalProgress.Percentage
			percentage = &parsed
		}
		w.terminalProgress = &terminalProgressSnapshot{
			State:      state,
			Percentage: percentage,
		}
	case 3:
		w.terminalProgress = &terminalProgressSnapshot{State: state}
	}
}

func terminalProgressPercentage(parts []string, index int) (int, bool) {
	if len(parts) <= index {
		return 0, false
	}
	percentage, err := strconv.Atoi(strings.TrimSpace(parts[index]))
	if err != nil || percentage < 0 || percentage > 100 {
		return 0, false
	}
	return percentage, true
}

func (w *muxWindow) applyOscPayloadLocked(payload string) []string {
	code, value, ok := strings.Cut(payload, ";")
	if !ok {
		return nil
	}
	switch code {
	case "0", "1", "2":
		title := cleanTerminalTitle(value)
		if title == "" {
			return nil
		}
		w.paneTitle = title
		w.resetWheelGovernorIfInactiveLocked()
	case "7":
		path := pathFromOsc7(value)
		if path != "" {
			w.cwd = path
		}
	case "9":
		w.applyTerminalProgressPayloadLocked(value)
	case "133", "633":
		// A prompt ends whatever ran before it. OSC 633 is VS Code's variant
		// of the OSC 133 shell integration marks.
		if value == "A" || strings.HasPrefix(value, "A;") {
			w.dropRunningProgramStatusLocked(nil)
			w.noteProgramStatusStepLocked()
		}
	case programStatusOscCode:
		w.applyProgramStatusPayloadLocked(value)
		w.noteProgramStatusStepLocked()
	case programResumeOscCode:
		w.applyProgramResumePayloadLocked(value)
	case "1337":
		for _, tool := range agentTools {
			if hooks := agentRegistry[tool].hooks; hooks != nil && hooks.osc1337Handler != nil &&
				(hooks.osc1337Prefix == "" || strings.HasPrefix(value, hooks.osc1337Prefix)) {
				hooks.osc1337Handler(w, value)
			}
		}
		w.applyAgentIdentityPayloadLocked(value)
		w.resetWheelGovernorIfInactiveLocked()
	}
	queryKeys := themeQueryKeysFromOscPayload(payload)
	if len(queryKeys) == 0 {
		return nil
	}
	if w.win32InputMode {
		// ConPTY forwards the child's OSC 4 palette queries out of the pty but
		// swallows its OSC 10/11 default-colour queries, so a colour
		// interrogation observed under win32-input-mode implies the swallowed
		// default foreground/background queries as well. Answering them
		// unprompted is the only way the child ever learns those colours.
		queryKeys = appendThemeQueryKeys(queryKeys, conPtySwallowedThemeQueryKeys)
	}
	queryPid := w.activeForegroundPidLocked()
	if queryPid <= 0 {
		return nil
	}
	return queryKeys
}

func appendThemeQueryKeys(existing []string, keys []string) []string {
	if len(keys) == 0 {
		return existing
	}
	seen := make(map[string]bool, len(existing)+len(keys))
	for _, key := range existing {
		seen[key] = true
	}
	for _, key := range keys {
		if seen[key] {
			continue
		}
		seen[key] = true
		existing = append(existing, key)
	}
	return existing
}

func themeQueryKeysFromOscPayload(payload string) []string {
	parts := strings.Split(payload, ";")
	if len(parts) < 2 {
		return nil
	}
	code := strings.TrimSpace(parts[0])
	args := parts[1:]
	switch code {
	case "4":
		return paletteThemeQueryKeys(args)
	case "10", "11", "12", "17", "19":
		if strings.TrimSpace(args[0]) == "?" {
			return []string{code}
		}
	}
	return nil
}

func paletteThemeQueryKeys(args []string) []string {
	var keys []string
	for i := 0; i+1 < len(args); i += 2 {
		if strings.TrimSpace(args[i+1]) != "?" {
			continue
		}
		index, err := strconv.Atoi(strings.TrimSpace(args[i]))
		if err != nil || index < 0 || index > 255 {
			continue
		}
		keys = append(keys, fmt.Sprintf("4;%d", index))
	}
	return keys
}

func themeHintResponsesForKeys(hint []byte, keys []string) []byte {
	if len(hint) == 0 || len(keys) == 0 {
		return nil
	}
	responses := themeHintResponseMap(hint)
	if len(responses) == 0 {
		return nil
	}
	var output []byte
	seen := make(map[string]bool, len(keys))
	for _, key := range keys {
		if seen[key] {
			continue
		}
		seen[key] = true
		response := responses[key]
		if len(response) == 0 {
			continue
		}
		output = append(output, response...)
	}
	return output
}

func terminalThemeModeReportFromHint(hint []byte) []byte {
	const darkReport = "\x1b[?997;1n"
	const lightReport = "\x1b[?997;2n"
	darkIndex := bytes.Index(hint, []byte(darkReport))
	lightIndex := bytes.Index(hint, []byte(lightReport))
	if darkIndex < 0 && lightIndex < 0 {
		return nil
	}
	if lightIndex < 0 || (darkIndex >= 0 && darkIndex < lightIndex) {
		return []byte(darkReport)
	}
	return []byte(lightReport)
}

func themeHintResponseMap(hint []byte) map[string][]byte {
	responses := map[string][]byte{}
	data := hint
	for len(data) > 0 {
		escapeIndex := bytes.IndexByte(data, '\x1b')
		if escapeIndex < 0 {
			return responses
		}
		if escapeIndex+1 >= len(data) {
			return responses
		}
		if data[escapeIndex+1] != ']' {
			data = data[escapeIndex+1:]
			continue
		}

		payloadStart := escapeIndex + 2
		payloadEnd, terminatorLength, ok := findOscTerminator(data[payloadStart:])
		if !ok {
			return responses
		}
		sequenceEnd := payloadStart + payloadEnd + terminatorLength
		key := themeResponseKeyFromOscPayload(
			string(data[payloadStart : payloadStart+payloadEnd]),
		)
		if key != "" {
			responses[key] = append([]byte(nil), data[escapeIndex:sequenceEnd]...)
		}
		data = data[sequenceEnd:]
	}
	return responses
}

func themeResponseKeyFromOscPayload(payload string) string {
	parts := strings.Split(payload, ";")
	if len(parts) < 2 {
		return ""
	}
	code := strings.TrimSpace(parts[0])
	switch code {
	case "4":
		if len(parts) < 3 {
			return ""
		}
		index, err := strconv.Atoi(strings.TrimSpace(parts[1]))
		if err != nil || index < 0 || index > 255 {
			return ""
		}
		return fmt.Sprintf("4;%d", index)
	case "10", "11", "12", "17", "19":
		if strings.TrimSpace(parts[1]) == "?" {
			return ""
		}
		return code
	}
	return ""
}

func cleanTerminalTitle(value string) string {
	title := strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, value)
	title = strings.Join(strings.Fields(title), " ")
	if len(title) <= maxTitleBytes {
		return title
	}
	for i := range title {
		if i > maxTitleBytes {
			return title[:i]
		}
	}
	return title
}

func pathFromOsc7(value string) string {
	parsed, err := url.Parse(value)
	if err != nil || parsed.Scheme != "file" {
		return ""
	}
	if !strings.HasPrefix(parsed.Path, "/") {
		return ""
	}
	if runtime.GOOS == "windows" {
		return windowsFileURIPath(parsed.Path)
	}
	return parsed.Path
}

// windowsFileURIPath turns the path of a Windows file URI into a native path:
// file:///C:/Users/me has the path /C:/Users/me, which is C:\Users\me.
func windowsFileURIPath(path string) string {
	if len(path) >= 3 && path[0] == '/' && path[2] == ':' &&
		(path[1] >= 'A' && path[1] <= 'Z' || path[1] >= 'a' && path[1] <= 'z') {
		path = path[1:]
	}
	return filepath.FromSlash(path)
}

func (s *muxServer) clearAlertsLocked(activeID string) {
	for _, window := range s.windows {
		if window.id == activeID {
			window.alert = false
			window.notificationOscs = nil
		}
	}
}

func (s *muxServer) reindexWindowsLocked() {
	index := 0
	for _, window := range s.windows {
		if window.closed {
			continue
		}
		window.index = index
		index++
	}
}

func (s *muxServer) close() {
	s.mu.Lock()
	if s.closed {
		// Shutdown is triggered concurrently (`go s.close()`) as well as from
		// deferred calls, so a later caller must not report the server as torn
		// down while the first caller is still tearing it down. Wait for that
		// caller instead of returning immediately.
		inFlight := s.closeDone
		s.mu.Unlock()
		if inFlight != nil {
			<-inFlight
		}
		return
	}
	teardown := s.beginShutdownLocked(false)
	s.mu.Unlock()
	teardown()
}

// closeIfIdle ends a session whose last window went away. The decision is
// re-made under s.mu at the moment of closing: a window registered since, or an
// admitted start still pending, keeps the server running. A pending start that
// later fails retries the decision.
func (s *muxServer) closeIfIdle() {
	s.mu.Lock()
	teardown := s.beginIdleShutdownLocked()
	s.mu.Unlock()
	if teardown != nil {
		teardown()
	}
}

func (s *muxServer) beginIdleShutdownLocked() func() {
	if s.closed {
		return nil
	}
	for _, window := range s.windows {
		if !window.closed {
			return nil
		}
	}
	if s.pendingWindowStartCount > 0 {
		s.idleShutdownDeferred = true
		return nil
	}
	return s.beginShutdownLocked(true)
}

// beginShutdownLocked commits shutdown while the caller holds s.mu and returns
// the teardown to run after unlocking. flushAttach lets output already queued
// for attach clients reach them before they close, for a session that ends
// because its last window did.
func (s *muxServer) beginShutdownLocked(flushAttach bool) func() {
	s.stopControlRequests.Store(true)
	s.closed = true
	// A reboot may deliver SIGTERM before taking down the PTYs. Capture
	// their final state before teardown marks them all closed. Explicit
	// shutdown and the natural end of the last window retire the file.
	recovery := s.recovery
	if recovery != nil {
		var final []recoveryWindow
		if !s.discardRecovery {
			final = s.recoveryWindowsLocked()
		}
		recovery.final <- final
	}
	s.themeWork.close()
	s.closeDone = make(chan struct{})
	closeDone := s.closeDone
	// Pushes still on their way go out beside the teardown, and a later
	// close() waits for them through closeDone.
	drained := s.startPushDrain()
	listener := s.listener
	socket := s.socketPath
	identity := s.socketIdentity
	s.listener = nil
	attachClients := make([]*attachClient, 0, len(s.attachClients))
	for _, client := range s.attachClients {
		attachClients = append(attachClients, client)
	}
	s.attachConn = nil
	s.attachClients = map[net.Conn]*attachClient{}
	controls := make([]*controlClient, 0, len(s.controls)+len(s.drainingControls))
	for control := range s.controls {
		controls = append(controls, control)
	}
	for control := range s.drainingControls {
		controls = append(controls, control)
	}
	windows := append([]*muxWindow(nil), s.windows...)
	// Read each pane's foreground process group while its pty is still open:
	// an interactive pane shell keeps its jobs in their own groups, so a
	// hangup-ignoring agent is only reachable through the terminal's
	// foreground group, never through the shell's.
	foregroundGroups := shutdownForegroundGroups(windows)
	// Mark the windows closed while still holding s.mu. A watcher that outruns
	// the bounded wait below then finds its window already closed and returns
	// from markWindowClosed before touching any server state.
	gracefulShutdowns := make(map[*muxWindow]func(time.Time))
	for _, window := range windows {
		if !window.closed && window.nativeAcpBridgeID == "" {
			if lifecycle := agentRegistry[window.agentToolLocked()].lifecycle; lifecycle != nil && lifecycle.gracefulShutdown != nil {
				if shutdown := lifecycle.gracefulShutdown(window); shutdown != nil {
					gracefulShutdowns[window] = shutdown
				}
			}
		}
		window.closed = true
		window.replies.take()
		window.injectInput.close(fmt.Errorf("window %q not found", window.id))
		window.wheelGovernor.reset(nil)
		window.releaseRedrawForwardingStateLocked()
		window.clearKittyGraphicsPendingLocked()
	}
	return func() {
		defer func() {
			<-drained
			close(closeDone)
		}()
		if recovery != nil {
			<-recovery.done
		}
		if listener != nil {
			_ = listener.Close()
		}
		if socket != "" {
			removeSocketPathIfUnchanged(socket, identity)
		}
		attachDeadline := time.Now().Add(attachWriteTimeout)
		for _, client := range attachClients {
			if flushAttach {
				client.closeAfterQueuedWrites(attachDeadline)
			} else {
				client.close()
			}
		}
		var teardowns sync.WaitGroup
		for _, control := range controls {
			teardowns.Go(func() {
				control.closingTerminals.Wait()
				control.closeOutput()
			})
		}
		shutdownDeadline := time.Now().Add(windowWatcherShutdownTimeout)
		var otherWindows []*muxWindow
		for _, window := range windows {
			if shutdown := gracefulShutdowns[window]; shutdown != nil {
				teardowns.Add(1)
				go func() {
					defer teardowns.Done()
					shutdown(shutdownDeadline)
					if window.pty != nil {
						_ = window.closePty(window.pty)
					}
				}()
				continue
			}
			otherWindows = append(otherWindows, window)
			if window.proc != nil {
				window.proc.Hangup()
			}
			if window.pty != nil {
				// Closing the master also hangs up the foreground job-control group.
				_ = window.closePty(window.pty)
			}
		}
		// Agents with custom graceful shutdown get their own deadline above.
		// Other windows still need forced cleanup when they ignore the initial
		// terminal hangup.
		killSurvivingWindowProcesses(otherWindows, foregroundGroups, windowHangupGrace)
		// Bridges stop independently, and confirming that one already exited
		// takes up to a retry window, so stop them in parallel: shutdown then
		// costs the slowest bridge, not the sum of all of them.
		for _, window := range windows {
			bridgeID := window.nativeAcpBridgeID
			if bridgeID == "" {
				continue
			}
			teardowns.Add(1)
			go func() {
				defer teardowns.Done()
				_ = stopNativeAcpBridgeForWindow(bridgeID)
			}()
		}
		teardowns.Wait()
		s.closingBridges.Wait()
		s.closingTerminals.Wait()
		// Closing the ptys ends the reader goroutines and the hangup above ends the
		// child processes, so the watchers finish promptly. Wait for them so no
		// goroutine mutates server state after close returns. The wait is bounded
		// because a child that ignores SIGHUP must not be able to hang shutdown;
		// marking the windows closed above is what makes overrunning a watcher
		// harmless rather than a late mutation of server state.
		s.waitForWindowWatchers(time.Until(shutdownDeadline))
		// A republisher may already have bound a replacement and be waiting to
		// reacquire s.mu. Join it before close returns so it can observe closed and
		// remove that listener's path rather than leaving stale socket residue.
		s.socketRepublishers.Wait()
		// Admission closed under s.mu before any Wait, so no start can join late.
		// Unlike normal watchers, unpublished children have no useful work to
		// preserve: join their forced cleanup through Wait before closing closeDone.
		s.pendingWindowStarts.Wait()
		s.metadataRefreshes.Wait()
		// Let queued control frames (the shutdown reply among them) reach their
		// clients within the same budget, then drop whatever a stalled one left.
		for _, control := range controls {
			if control.conn == nil {
				continue
			}
			select {
			case <-control.finished:
			case <-time.After(time.Until(shutdownDeadline)):
				control.finishOutput()
			}
		}
	}
}

// windowWatcherShutdownTimeout includes Codex's parallel graceful escalation
// and the remaining watcher wait. Do not add the grace period to this budget:
// server replacement allows only one additional second for the old server exit.
const windowWatcherShutdownTimeout = 2 * time.Second

// windowOutputDrainTimeout bounds how long an exited window stays registered
// while its reader drains final output.
const windowOutputDrainTimeout = 500 * time.Millisecond

// windowHangupGrace bounds how long close waits for hung-up children to exit
// before killing their process groups. Cooperative children exit within a few
// milliseconds, so the bound only matters for those that ignore SIGHUP.
const windowHangupGrace = time.Second

// shutdownForegroundGroups records each window's current foreground process
// group. It must run while the ptys are still open.
func shutdownForegroundGroups(windows []*muxWindow) map[*muxWindow]int {
	groups := make(map[*muxWindow]int, len(windows))
	for _, window := range windows {
		if group := foregroundProcessGroupForWindow(window); group > 0 {
			groups[window] = group
		}
	}
	return groups
}

// killSurvivingWindowProcesses kills, for every window whose children are
// still alive once the grace period has elapsed, the child's own process group
// and the pane's foreground process group (an interactive pane shell keeps
// its jobs in their own groups). Each liveness check runs right before its
// kill so a group that already exited (and was reaped) is never signalled
// through a recycled id.
func killSurvivingWindowProcesses(windows []*muxWindow, foregroundGroups map[*muxWindow]int, grace time.Duration) {
	deadline := time.Now().Add(grace)
	for _, window := range windows {
		leader, group := 0, foregroundGroups[window]
		if window.proc != nil {
			leader = window.proc.Pid()
		}
		leaderAlive := func() bool { return leader > 0 && processIDAlive(leader) }
		groupAlive := func() bool { return processGroupAlive(group) }
		for (leaderAlive() || groupAlive()) && time.Now().Before(deadline) {
			time.Sleep(20 * time.Millisecond)
		}
		if leaderAlive() {
			window.proc.Kill()
		}
		if groupAlive() {
			killProcessGroup(group)
		}
	}
}

func (s *muxServer) waitForWindowWatchers(timeout time.Duration) {
	done := make(chan struct{})
	go func() {
		s.windowWatchers.Wait()
		close(done)
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-done:
	case <-timer.C:
	}
}

func (s *muxServer) isClosed() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.closed
}

func (s *muxServer) currentListener() net.Listener {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.listener
}

func (s *muxServer) acceptConnection() (net.Conn, error) {
	for {
		listener := s.currentListener()
		if listener == nil {
			return nil, net.ErrClosed
		}
		conn, err := listener.Accept()
		if err == nil {
			return conn, nil
		}
		if s.isClosed() {
			return nil, err
		}
		if current := s.currentListener(); current != nil && current != listener {
			continue
		}
		return nil, err
	}
}

func (s *muxServer) startSocketRepublisher() {
	s.socketRepublishers.Add(1)
	go func() {
		defer s.socketRepublishers.Done()
		s.republishSocketLoop()
	}()
}

// startAgentSessionTitleRefresher also ends the OSC 7501 records of programs
// that have exited, which quiet windows would otherwise keep showing.
func (s *muxServer) startAgentSessionTitleRefresher() {
	go func() {
		ticker := time.NewTicker(agentSessionTitleRefreshInterval)
		defer ticker.Stop()
		var nextExpiryCheck time.Time
		for now := range ticker.C {
			if !now.Before(nextExpiryCheck) {
				nextExpiryCheck = now.Add(time.Hour)
				s.expireSettledTasks(now)
			}
			if !s.refreshQuietAgentSessionTitles() {
				return
			}
			s.dropExitedProgramStatus()
			s.identifyProgramResumeOwners()
		}
	}()
}

// refreshQuietAgentSessionTitles rereads every window's agent session title
// while a control client is watching and broadcasts the windows whose title
// changed. Output refreshes a busy window's title with the rest of its
// metadata, but a native agent window prints nothing and an agent can rename
// its session right after its last output. Only titles are read here: a full
// metadata refresh scans the process table, which quiet windows do not need.
// It reports false once the server has closed.
func (s *muxServer) refreshQuietAgentSessionTitles() bool {
	type titleSource struct {
		window             *muxWindow
		tool               string
		sessionID          string
		sessionPath        string
		bridgeID           string
		nativeAcpSessionID string
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return false
	}
	if len(s.controls) == 0 {
		s.mu.Unlock()
		return true
	}
	sources := make([]titleSource, 0, len(s.windows))
	for _, window := range s.windows {
		if !window.closed {
			sources = append(sources, titleSource{
				window:             window,
				tool:               window.agentToolLocked(),
				sessionID:          window.agentSessionID,
				sessionPath:        window.agentSessionPath,
				bridgeID:           window.nativeAcpBridgeID,
				nativeAcpSessionID: window.nativeAcpSessionID,
			})
		}
	}
	s.mu.Unlock()
	now := time.Now()
	for _, source := range sources {
		window := source.window
		title, nativeSessionID := window.readAgentSessionTitleAndNativeSessionID(
			source.tool, source.sessionID, source.sessionPath, source.bridgeID, source.nativeAcpSessionID, now,
		)
		s.mu.Lock()
		if s.windowByIDLocked(window.id) != window || window.closed ||
			window.agentToolLocked() != source.tool ||
			window.agentSessionID != source.sessionID ||
			window.agentSessionPath != source.sessionPath ||
			window.nativeAcpBridgeID != source.bridgeID ||
			window.nativeAcpSessionID != source.nativeAcpSessionID {
			s.mu.Unlock()
			continue
		}
		changed := false
		if window.agentSessionTitle != title {
			window.agentSessionTitle = title
			changed = true
		}
		if nativeSessionID != "" && window.setNativeAcpSessionIDLocked(nativeSessionID) {
			changed = true
		}
		if !changed {
			s.mu.Unlock()
			continue
		}
		snapshot := s.snapshotLocked(window)
		serverID := s.serverIDLocked()
		orderRevision := s.orderRevisionLocked()
		stateRevision := s.bumpStateRevisionLocked()
		window.lastBroadcast = time.Now()
		s.broadcastLocked(controlResponse{
			Type:          "window_updated",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Window:        &snapshot,
		})
		s.mu.Unlock()
		if nativeSessionID != "" {
			s.syncWindowSessionWorktree(window.id)
		}
	}
	return true
}

// republishSocketLoop puts the session path back when it no longer names this
// listener. An outgoing helper that still unlinks by path can delete the name
// after this process rebound it, leaving a live server that nobody can dial.
func (s *muxServer) republishSocketLoop() {
	ticker := time.NewTicker(socketRepublishInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			if !s.republishSocketIfMissing() {
				return
			}
		}
	}
}

func (s *muxServer) republishSocketIfMissing() bool {
	s.mu.Lock()
	closed := s.closed
	listener := s.listener
	path := s.socketPath
	identity := s.socketIdentity
	s.mu.Unlock()
	if closed || listener == nil || path == "" {
		return false
	}
	if current, err := socketFileIdentity(path); err == nil {
		if !identity.valid() || current == identity {
			return true
		}
		// Another process already rebound the name. Leave it alone.
		return true
	} else if !errors.Is(err, os.ErrNotExist) {
		return true
	}
	replacement, err := net.Listen("unix", path)
	if err != nil {
		return true
	}
	disableUnixListenerUnlink(replacement)
	rebound, reboundErr := socketFileIdentity(path)
	_ = os.Chmod(path, 0o600)
	if hook := s.beforeInstallRepublishedSocket; hook != nil {
		hook()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.listener != listener {
		_ = replacement.Close()
		// Even without inode identity, use the guarded path-only cleanup. A
		// different helper may have rebound the name while this goroutine waited
		// for s.mu; unlinking by name would orphan that live listener.
		removeSocketPathIfUnchanged(path, rebound)
		return !s.closed
	}
	s.listener = replacement
	if reboundErr == nil {
		s.socketIdentity = rebound
	}
	_ = listener.Close()
	return true
}

type runningServerStatus struct {
	version      string
	capabilities []string
	unrestored   int
}

func (s runningServerStatus) displayVersion() string {
	if strings.TrimSpace(s.version) == "" {
		return "unknown"
	}
	return s.version
}

func (s runningServerStatus) supportsCapability(capability string) bool {
	return slices.Contains(s.capabilities, capability)
}

func promptForServerUpdate(
	reader io.Reader,
	writer io.Writer,
	session string,
	status runningServerStatus,
) bool {
	fmt.Fprintf(
		writer,
		"\r\nMonkeyMux workspace %q is running with helper %s; this app includes helper %s.\r\n",
		session,
		status.displayVersion(),
		monkeyMuxVersion,
	)
	if status.supportsCapability("shutdown") {
		fmt.Fprint(
			writer,
			"Update now? MonkeyMux will try to restore existing windows in the new helper. [y/N] ",
		)
	} else {
		fmt.Fprint(
			writer,
			"Update now? This old helper cannot close itself; MonkeyMux will try to restore windows but may abandon the old ones. [y/N] ",
		)
	}
	answer, err := bufio.NewReader(reader).ReadString('\n')
	if err != nil {
		fmt.Fprint(writer, "\r\nmonkeymux: update skipped; continuing existing workspace.\r\n")
		return false
	}
	answer = strings.ToLower(strings.TrimSpace(answer))
	if answer == "y" || answer == "yes" {
		return true
	}
	fmt.Fprint(writer, "monkeymux: update skipped; continuing existing workspace.\r\n")
	return false
}

func shouldUpdateRunningServer(
	reader io.Reader,
	writer io.Writer,
	session string,
	status runningServerStatus,
	updatePolicy string,
) bool {
	switch updatePolicy {
	case serverUpdatePolicyNever:
		return false
	case serverUpdatePolicyAlways:
		return true
	case serverUpdatePolicyForce:
		fmt.Fprintf(writer, "monkeymux: forcing reload of workspace %q on helper %s\r\n", session, status.displayVersion())
		return true
	default:
		return promptForServerUpdate(reader, writer, session, status)
	}
}

func normalizeServerUpdatePolicy(value string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", serverUpdatePolicyPrompt:
		return serverUpdatePolicyPrompt, nil
	case serverUpdatePolicyNever:
		return serverUpdatePolicyNever, nil
	case serverUpdatePolicyAlways:
		return serverUpdatePolicyAlways, nil
	case serverUpdatePolicyForce:
		return serverUpdatePolicyForce, nil
	default:
		return "", fmt.Errorf("invalid update policy %q", value)
	}
}

func queryRunningServerStatus(session string) (runningServerStatus, error) {
	conn, _, _, hello, err := dialControlClient(session)
	if err != nil {
		return runningServerStatus{}, err
	}
	defer conn.Close()
	return runningServerStatus{
		version:      hello.Version,
		capabilities: hello.Capabilities,
		unrestored:   hello.UnrestoredWindows,
	}, nil
}

// terminalWindowIDsForNativeAcpHandoff selects only windows whose terminal
// processes must be recreated by the replacement helper.
func terminalWindowIDsForNativeAcpHandoff(
	restore *serverRestore,
) ([]string, error) {
	terminalWindowIDs := make([]string, 0, len(restore.Windows))
	for _, window := range restore.Windows {
		if window.NativeAcpBridgeID != "" && window.NativeAcpProviderID != "" {
			continue
		}
		if window.ID == "" {
			return nil, errors.New("terminal restore window is missing its id")
		}
		terminalWindowIDs = append(terminalWindowIDs, window.ID)
	}
	return terminalWindowIDs, nil
}

// requestNativeAcpUpgradeHandoff reduces the outgoing workspace to its
// native ACP windows. Their in-process bridges remain alive while the new
// helper recreates terminal windows and starts placeholders that wait on those
// same bridge sockets. The outgoing helper exits naturally after its last
// native bridge/window closes.
func requestNativeAcpUpgradeHandoff(
	session string,
	restore *serverRestore,
) error {
	terminalWindowIDs, err := terminalWindowIDsForNativeAcpHandoff(restore)
	if err != nil {
		return err
	}
	if len(terminalWindowIDs) == 0 {
		return nil
	}

	conn, err := dialSession(session)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(socketTimeout))
	return closeOutgoingTerminalWindows(conn, session, terminalWindowIDs)
}

func closeOutgoingTerminalWindows(
	conn net.Conn,
	session string,
	windowIDs []string,
) error {
	enc, dec, _, err := handshakeControlClient(conn, session)
	if err != nil {
		return err
	}
	for index, windowID := range windowIDs {
		response, err := sendControlRequest(enc, dec, controlMessage{
			ID:           fmt.Sprintf("native-handoff-%d-%d", time.Now().UnixNano(), index),
			KeepRecovery: true,
			Type:         "close_window",
			Session:      session,
			WindowID:     windowID,
		}, "unable to close outgoing terminal window")
		if err != nil {
			return err
		}
		if response.Type != "window_closed" {
			return errors.New("unexpected terminal-window handoff response")
		}
	}
	return nil
}

func requestServerShutdown(session string) error {
	return requestServerShutdownWithRecovery(session, false)
}

func requestServerShutdownWithRecovery(session string, keepRecovery bool) error {
	conn, err := dialSession(session)
	if err != nil {
		return err
	}
	defer conn.Close()
	return sendServerShutdownWithTimeout(conn, session, socketTimeout, keepRecovery)
}

func requestServerShutdownOnConnectionWithTimeout(conn net.Conn, session string, timeout time.Duration) error {
	defer conn.Close()
	return sendServerShutdownWithTimeout(conn, session, timeout, false)
}

func sendServerShutdown(conn net.Conn, session string) error {
	return sendServerShutdownWithTimeout(conn, session, socketTimeout, false)
}

func sendServerShutdownWithTimeout(conn net.Conn, session string, timeout time.Duration, keepRecovery bool) error {
	_ = conn.SetDeadline(time.Now().Add(timeout))

	enc, dec, _, err := handshakeControlClient(conn, session)
	if err != nil {
		return err
	}
	// handleControl sends hello and then a window_list before reading requests.
	// Closing now can fail that second write, closing the server-side connection
	// before its scanner consumes shutdown. Drain greetings/events and wait for
	// our acknowledgement so a buffered write cannot masquerade as a shutdown.
	response, err := sendControlRequest(enc, dec, controlMessage{
		Type:         "shutdown",
		Session:      session,
		KeepRecovery: keepRecovery,
	}, "server rejected shutdown")
	if err != nil {
		return err
	}
	if response.Type != "shutdown" || response.Status != "ok" {
		return errors.New("unexpected server shutdown response")
	}
	return nil
}

func waitForServerExit(session string, timeout time.Duration) bool {
	owner, _ := sessionServerOwner(session)
	return waitForServerProcessExit(session, owner, timeout)
}

// waitForServerProcessExit waits until the outgoing helper is gone, not just
// until its socket path stops answering. After an upgrade the old process can
// still be inside close() and later unlink a replacement that already rebound
// the same path.
func waitForServerProcessExit(
	session string,
	owner pidRecord,
	timeout time.Duration,
) bool {
	deadline := time.Now().Add(timeout)
	hasExited := func() bool {
		switch {
		case owner.pid > 0 && pidRecordOwnership(owner, session) == pidOwnershipGone:
			return true
		case owner.pid <= 0:
			conn, err := dialSession(session)
			if err != nil {
				return true
			}
			_ = conn.Close()
		}
		return false
	}
	for time.Now().Before(deadline) {
		if hasExited() {
			return true
		}
		time.Sleep(50 * time.Millisecond)
	}
	// The process can exit during the final sleep that crosses the deadline.
	// Check once more before reporting a timeout and retaining a helper that is
	// no longer running.
	return hasExited()
}

func terminalEnvironment(base []string) []string {
	env := slices.Clone(base)
	env = appendEnvironmentDefault(env, "TERM", "xterm-256color", terminalTermIsUsable)
	env = appendEnvironmentDefault(env, "COLORTERM", "truecolor", terminalColorTermIsTrueColor)
	env = appendEnvironmentDefault(env, "TERM_PROGRAM", "kitty", terminalProgramSupportsInlineImages)
	env = appendEnvironmentDefault(env, "KITTY_WINDOW_ID", "1", terminalEnvironmentValueIsPresent)
	env = appendEnvironmentDefault(env, "FORCE_HYPERLINK", "1", terminalEnvironmentValueIsPresent)
	return env
}

func appendEnvironmentDefault(
	env []string,
	key string,
	value string,
	valid func(string) bool,
) []string {
	prefix := key + "="
	defaultEntry := prefix + value
	replacement := defaultEntry
	for _, entry := range env {
		if strings.HasPrefix(entry, prefix) && valid(strings.TrimPrefix(entry, prefix)) {
			replacement = entry
			break
		}
	}

	result := make([]string, 0, len(env)+1)
	inserted := false
	for _, entry := range env {
		if !strings.HasPrefix(entry, prefix) {
			result = append(result, entry)
			continue
		}
		if !inserted {
			result = append(result, replacement)
			inserted = true
		}
	}
	if !inserted {
		result = append(result, defaultEntry)
	}
	return result
}

func terminalColorTermIsTrueColor(value string) bool {
	normalized := strings.TrimSpace(strings.ToLower(value))
	return normalized == "truecolor" || normalized == "24bit"
}

func terminalTermIsUsable(value string) bool {
	normalized := strings.TrimSpace(strings.ToLower(value))
	return normalized != "" && normalized != "dumb"
}

func terminalProgramSupportsInlineImages(value string) bool {
	normalized := strings.TrimSpace(strings.ToLower(value))
	switch normalized {
	case "kitty", "wezterm", "ghostty":
		return true
	default:
		return false
	}
}

func terminalEnvironmentValueIsPresent(value string) bool {
	return strings.TrimSpace(value) != ""
}

func expandHomePath(path string) (string, error) {
	if path != "~" && !strings.HasPrefix(path, "~/") {
		return path, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return path, err
	}
	if path == "~" {
		return home, nil
	}
	return filepath.Join(home, strings.TrimPrefix(path, "~/")), nil
}

// resolveStartupDirectory returns a directory that exists and can be used as a
// new window's working directory. A restored window can reference a directory
// that no longer exists — a git worktree, temp build dir, or scratch checkout
// removed between sessions is common — and starting the PTY there fails with
// "chdir: no such file or directory", which previously dropped the window from
// the restore entirely. To keep every window, fall back to the nearest existing
// ancestor of the requested directory, then the home directory, then the serve
// process's own working directory.
func resolveStartupDirectory(requested string) string {
	// Absolute paths include the literal directories reported via OSC 7.
	// A trailing space can distinguish two valid siblings, even if the
	// original directory is now gone and we must use its parent.
	candidate := requested
	if !filepath.IsAbs(candidate) {
		candidate = strings.TrimSpace(candidate)
	}
	if candidate == "" {
		// No directory requested: preserve the historical behavior of
		// inheriting the serve process's working directory.
		if current, err := os.Getwd(); err == nil && directoryExists(current) {
			return current
		}
		if home, err := os.UserHomeDir(); err == nil && directoryExists(home) {
			return home
		}
		return ""
	}
	if expanded, err := expandHomePath(candidate); err == nil {
		candidate = expanded
	}
	if directoryExists(candidate) {
		return candidate
	}
	// The requested directory is gone. Walk up to the nearest existing ancestor
	// so a removed leaf directory falls back close to where the window used to
	// live, then fall back to home, then the process's own working directory.
	for candidate != "" {
		parent := filepath.Dir(candidate)
		if parent == candidate {
			break
		}
		candidate = parent
		if directoryExists(candidate) {
			return candidate
		}
	}
	if home, err := os.UserHomeDir(); err == nil && directoryExists(home) {
		return home
	}
	if current, err := os.Getwd(); err == nil && directoryExists(current) {
		return current
	}
	return ""
}

func directoryExists(path string) bool {
	if strings.TrimSpace(path) == "" {
		return false
	}
	info, err := os.Stat(path)
	return err == nil && info.IsDir()
}

func firstShellWord(command string) string {
	if command := agentCommandNameFromProcessArgs(command); command != "" {
		return command
	}
	if command := commandNameFromShellCommand(command); command != "" {
		return command
	}
	if strings.TrimSpace(command) == "" {
		return "shell"
	}
	return cleanProcessCommandName(command)
}

func firstNonEmptyString(values ...string) string {
	for _, value := range values {
		if strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

func shellQuote(value string) string {
	return "'" + strings.ReplaceAll(value, "'", "'\"'\"'") + "'"
}

func makeTerminalRaw() func() {
	if !term.IsTerminal(int(os.Stdin.Fd())) {
		return func() {}
	}
	state, err := term.MakeRaw(int(os.Stdin.Fd()))
	if err != nil {
		return func() {}
	}
	return func() {
		_ = term.Restore(int(os.Stdin.Fd()), state)
	}
}

func sendOneWayControlMessage(session string, message controlMessage) {
	conn, err := dialSession(session)
	if err != nil {
		return
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(socketTimeout))
	enc := json.NewEncoder(conn)
	dec := json.NewDecoder(conn)
	_ = enc.Encode(controlMessage{Role: "control", Session: session})
	_ = dec.Decode(&controlResponse{})
	_ = dec.Decode(&controlResponse{})
	message.ID = strconv.FormatInt(time.Now().UnixNano(), 10)
	message.Session = session
	_ = enc.Encode(message)
}

func sendResize(session string, clientID string, width int, height int) {
	cellWidth, cellHeight := terminalCellPixelSize()
	sendOneWayControlMessage(session, controlMessage{
		Type:       "resize",
		ClientID:   clientID,
		Width:      width,
		Height:     height,
		CellWidth:  cellWidth,
		CellHeight: cellHeight,
	})
}

// sendCellSize reports this client terminal's cell size in pixels. A server
// older than cell_size answers with an error, which is not read.
func sendCellSize(
	session string,
	clientID string,
	token string,
	width int,
	height int,
) {
	sendOneWayControlMessage(session, controlMessage{
		Type:       "cell_size",
		ClientID:   clientID,
		CellToken:  token,
		CellWidth:  width,
		CellHeight: height,
	})
}

func socketPath(session string) (string, error) {
	dir, err := runtimeDirectory()
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(session))
	return filepath.Join(dir, "monkeymux-"+hex.EncodeToString(sum[:])[:24]+".sock"), nil
}

// socketIdentity names a specific unix-socket inode so a helper can tell
// whether the path still refers to the listener it created. Go's default
// UnixListener.Close unlinks by path, so an outgoing upgrade that still
// holds the old fd will delete a replacement's freshly rebound name.
type socketIdentity struct {
	device uint64
	inode  uint64
}

func (id socketIdentity) valid() bool {
	return id.device != 0 || id.inode != 0
}

func socketFileIdentity(path string) (socketIdentity, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return socketIdentity{}, err
	}
	return socketInfoIdentity(info)
}

func disableUnixListenerUnlink(listener net.Listener) {
	unix, ok := listener.(*net.UnixListener)
	if !ok {
		return
	}
	unix.SetUnlinkOnClose(false)
}

func removeSocketPathIfUnchanged(path string, identity socketIdentity) {
	if identity.valid() {
		current, err := socketFileIdentity(path)
		if err != nil || current != identity {
			return
		}
		_ = os.Remove(path)
		return
	}
	removeAbandonedSessionSocket(path)
}

// removeAbandonedSessionSocket deletes a session socket only when nothing is
// accepting on it. An upgrade that rebound the path must not be unlinked by
// the outgoing helper, or the replacement is left listening on an orphaned
// inode and attach reports "not accepting connections".
func removeAbandonedSessionSocket(path string) {
	conn, err := net.DialTimeout("unix", path, 150*time.Millisecond)
	if err == nil {
		_ = conn.Close()
		return
	}
	// A timeout, permission failure, full backlog, or local resource error does
	// not prove the listener is abandoned. Only remove when the OS conclusively
	// reports a missing path or a socket with no listener.
	if errors.Is(err, os.ErrNotExist) || isStaleUnixSocketError(err) {
		_ = os.Remove(path)
	}
}

func runtimeDirectory() (string, error) {
	if dir := os.Getenv("XDG_RUNTIME_DIR"); strings.TrimSpace(dir) != "" {
		path := filepath.Join(dir, "monkeyssh", "monkeymux")
		return path, os.MkdirAll(path, 0o700)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	path := filepath.Join(home, ".monkeyssh", "run")
	return path, os.MkdirAll(path, 0o700)
}

func dialSession(session string) (net.Conn, error) {
	socket, err := socketPath(session)
	if err != nil {
		return nil, err
	}
	return net.DialTimeout("unix", socket, 500*time.Millisecond)
}

func ptrWindowSnapshot(snapshot windowSnapshot) *windowSnapshot {
	return &snapshot
}

func snapshotByID(snapshots []windowSnapshot, id string) *windowSnapshot {
	for i := range snapshots {
		if snapshots[i].ID == id {
			return &snapshots[i]
		}
	}
	return nil
}

func fatal(err error) {
	fmt.Fprintf(os.Stderr, "monkeymux: %v\n", err)
	os.Exit(1)
}
