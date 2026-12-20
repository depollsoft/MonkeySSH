package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"time"
)

// Unlike the short-lived upgrade snapshot, this file survives a reboot.
// Keep an allowlist in both directions. In particular, never persist or run
// shell commands, argv, program-reported resume commands, or terminal output.
type windowRecovery struct {
	Version  int              `json:"version"`
	Session  string           `json:"session"`
	ServerID string           `json:"serverId"`
	Windows  []recoveryWindow `json:"windows"`
}

type recoveryWindow struct {
	ID                         string   `json:"id"`
	Name                       string   `json:"name"`
	Cwd                        string   `json:"cwd"`
	Pinned                     bool     `json:"pinned,omitempty"`
	Active                     bool     `json:"active,omitempty"`
	OrchestratorMcpDisabled    bool     `json:"orchestratorMcpDisabled,omitempty"`
	AgentTool                  string   `json:"agentTool,omitempty"`
	AgentSessionID             string   `json:"agentSessionId,omitempty"`
	AgentSessionPath           string   `json:"agentSessionPath,omitempty"`
	NativeAcpBridgeID          string   `json:"nativeAcpBridgeId,omitempty"`
	NativeAcpPreviousBridgeIDs []string `json:"nativeAcpPreviousBridgeIds,omitempty"`
	NativeAcpProviderID        string   `json:"nativeAcpProviderId,omitempty"`
	NativeAcpSessionID         string   `json:"nativeAcpSessionId,omitempty"`
}

// A native chat is recoverable only by an exact session on a built-in
// provider. Never infer a launch from the window name or a custom command.
func (w recoveryWindow) nativeTool() string {
	tool := nativeAgentToolForProvider(w.NativeAcpProviderID)
	// These providers scope ids to a launch profile. The window has no
	// verified profile, so the current default could load a different chat.
	if tool == "hermes" || tool == "openclaw" {
		return ""
	}
	spec, ok := orchestratorBuiltinAcpSpecs[tool]
	if !ok || spec.providerID != w.NativeAcpProviderID || !validAcpBridgeID(w.NativeAcpBridgeID) ||
		!validAcpSessionID(w.NativeAcpSessionID) || strings.TrimSpace(w.NativeAcpSessionID) != w.NativeAcpSessionID {
		return ""
	}
	return tool
}

func (s *muxServer) recoveryWindowsLocked() []recoveryWindow {
	if r := s.recovery; r != nil && r.handoff != nil {
		return r.handoff
	}
	if r := s.recovery; r != nil && r.beforeInterrupt != nil {
		if time.Now().Before(r.interruptDeadline) {
			return r.beforeInterrupt
		}
		r.beforeInterrupt = nil
	}
	windows := make([]recoveryWindow, 0, len(s.windows))
	for _, w := range s.windows {
		if w.closed || w.closing {
			continue
		}
		window := recoveryWindow{
			ID: w.id, Name: w.name, Cwd: w.cwd, Active: s.activeID == w.id, Pinned: w.pinned,
			OrchestratorMcpDisabled: w.orchestratorMcpDisabled,
		}
		if w.nativeAcpBridgeID != "" {
			// A live handoff from an older server lacks this evidence.
			// Never assume that an inherited chat used the default store.
			if !w.nativeAcpDefaultStore {
				continue
			}
			window.NativeAcpBridgeID = w.nativeAcpBridgeID
			window.NativeAcpPreviousBridgeIDs = w.nativeAcpPreviousBridgeIDs
			window.NativeAcpProviderID = w.nativeAcpProviderID
			window.NativeAcpSessionID = w.nativeAcpSessionID
			if window.nativeTool() == "" {
				// An unavailable chat is not a terminal. Leave it to recents.
				continue
			}
		} else if tool := w.liveAgentToolForRestartLocked(); w.agentToolConfirmedLocked() && agentToolRelaunchable(tool) {
			window.AgentTool = tool
			if w.agentSessionIdentityExact && agentSessionIDValid(tool, w.agentSessionID) {
				window.AgentSessionID = w.agentSessionID
				if tool == "pi" {
					window.AgentSessionPath = w.agentSessionPath
				}
			}
		}
		windows = append(windows, window)
	}
	return windows
}

func (r windowRecovery) restore() *serverRestore {
	restore := &serverRestore{SchemaVersion: restoreSchemaVersion, Recovery: true}
	for _, saved := range r.Windows {
		state := restoreWindowState{
			ID: saved.ID, Name: saved.Name, Cwd: saved.Cwd, Pinned: saved.Pinned, Active: saved.Active,
			OrchestratorMcpDisabled: saved.OrchestratorMcpDisabled,
			// Only suppress name-based agent inference where it could turn a
			// shell into an agent. Other shells still learn from later titles.
			AgentToolConfirmed: agentToolFromCommandName(saved.Name) != "" ||
				agentToolFromTerminalTitle(saved.Name) != "",
		}
		if saved.NativeAcpBridgeID != "" || saved.NativeAcpProviderID != "" || saved.NativeAcpSessionID != "" {
			if saved.nativeTool() == "" {
				continue
			}
			// Only the new bridge will own this window. The old id lets a
			// reconnecting device recognize its detached conversation.
			state.NativeAcpPreviousBridgeIDs = previousNativeAcpBridgeIDs(saved.NativeAcpPreviousBridgeIDs, saved.NativeAcpBridgeID, "")
			state.NativeAcpProviderID = saved.NativeAcpProviderID
			state.NativeAcpSessionID = saved.NativeAcpSessionID
			state.NativeAcpDefaultStore = true
		} else if tool := saved.AgentTool; agentToolRelaunchable(tool) {
			state.AgentTool = tool
			if agentToolResumable(tool) && agentSessionIDValid(tool, saved.AgentSessionID) {
				state.AgentSessionID = saved.AgentSessionID
				state.AgentSessionIdentityExact = true
				if tool == "pi" && filepath.IsAbs(saved.AgentSessionPath) && strings.HasSuffix(saved.AgentSessionPath, ".jsonl") {
					state.AgentSessionPath = saved.AgentSessionPath
				}
			}
		}
		restore.Windows = append(restore.Windows, state)
	}
	return restore
}

// Older agy versions accept an unknown subcommand as prompt text. Match
// the app's top-level help check before passing "acp" to the executable.
var agyAcpHelp = regexp.MustCompile(`(?m)^\s*acp[ \t]+`)

func (s *muxServer) supportsAgyAcp(ctx context.Context, executable, cwd string) bool {
	if !filepath.IsAbs(executable) {
		return false
	}
	// Use the same launch environment for shims that need a profile-managed
	// interpreter, but invoke only the help command on the resolved binary.
	spec := orchestratorBuiltinAcpSpecs["antigravity"]
	if runtime.GOOS == "windows" {
		spec.windowsPreamble = recoveryWindowsProfile + spec.windowsPreamble
	}
	command, err := spec.shellCommandForOS(runtime.GOOS, []string{executable, "--help"}, nil)
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(ctx, socketTimeout/4)
	defer cancel()
	// agy writes its help listing to stderr on macOS.
	output, status, _, err := s.runShellCommandContextWithOptions(ctx, command, runCommandOptions{cwd: cwd})
	return err == nil && status == 0 && ctx.Err() == nil && agyAcpHelp.MatchString(output)
}

// Publish stopping status synchronously, then reap off the readiness path.
// A startup timeout may precede socket publication, so retain that claim
// until the process and its listener are both gone.
func (s *muxServer) abortRecoveredChat(bridge *acpBridge, release func()) {
	bridge.beginStop()
	s.mu.Lock()
	tracked := !s.closed
	if tracked {
		s.closingBridges.Add(1)
	}
	s.mu.Unlock()
	finish := func() {
		bridge.stop()
		<-bridge.servedDone
		if release != nil {
			release()
		}
	}
	if !tracked {
		finish()
		return
	}
	go func() {
		defer s.closingBridges.Done()
		finish()
	}()
}

// These references live only for one restore. Bridges started during this
// pass can answer a session claim in memory. Always probe other owners.
type nativeRecovery struct {
	agySupport  map[string]bool
	bridges     map[string]*acpBridge
	windowsPath *string
}

func recoverySessionOccupied(info acpBridgeInfo, providerID, sessionID string) bool {
	// An exited provider no longer owns the session even if its status
	// socket is still around. A stopping provider may still be writing.
	return info.State != "exited" && acpBridgeMatchesSession(info, providerID, sessionID)
}

// The session claim stays held until the window and callback are installed.
// A concurrent start from Recents may then safely join the bridge.
type recoveredNativeChat struct {
	*acpBridge
	release func()
}

// recoverNativeChat starts the adapter only after Restore was accepted.
// The app initializes it and requests session/load on first attach. Claim
// that session now, so another device cannot start a second writer.
func (s *muxServer) recoverNativeChat(ctx context.Context, state restoreWindowState, recovery *nativeRecovery) (*recoveredNativeChat, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	tool := nativeAgentToolForProvider(state.NativeAcpProviderID)
	_, providerID, label, command, _, err := resolveBuiltinAcpLaunch(ctx, tool, false, nil, nil, true, func(name string) (string, error) {
		return s.recoveryExecutable(ctx, name, state.Cwd, recovery)
	})
	if err != nil || providerID != state.NativeAcpProviderID || !validAcpSessionID(state.NativeAcpSessionID) {
		return nil, errors.New("native chat provider unavailable")
	}
	// Use the same cross-process lock as a normal start, but never join or
	// stop another workspace's bridge. A busy or stopping owner keeps it.
	release, err := acquireAcpSessionStart(ctx, providerID, state.NativeAcpSessionID, false)
	if err != nil {
		return nil, err
	}
	defer func() {
		if release != nil {
			release()
		}
	}()
	ids, err := listAcpBridgeIDs()
	if err != nil {
		return nil, err
	}
	for _, id := range ids {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if local := recovery.bridges[id]; local != nil {
			if recoverySessionOccupied(local.snapshot(), providerID, state.NativeAcpSessionID) {
				return nil, errAcpSessionStartBusy
			}
			continue
		}
		info, err := acpBridgeStatusContext(ctx, id)
		if err != nil {
			if isStaleUnixSocketError(err) || errors.Is(err, os.ErrNotExist) {
				continue
			}
			return nil, err
		}
		if recoverySessionOccupied(info, providerID, state.NativeAcpSessionID) {
			return nil, errAcpSessionStartBusy
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	bridge, err := startAcpBridgeWithAbort(ctx, providerID, label, command, state.Cwd, func(b *acpBridge) {
		acpBridgeForChat(state.NativeAcpSessionID)(b)
		b.recoveredChat = true
		b.recoverySetup = make(chan struct{})
		b.setOrchestratorContext(s.session, s.socketPath, "")
		b.setDisableChildOrchestratorMcp(state.OrchestratorMcpDisabled)
	}, func(b *acpBridge) {
		s.abortRecoveredChat(b, release)
		release = nil
	})
	if err != nil {
		return nil, err
	}
	if recovery.bridges == nil {
		recovery.bridges = make(map[string]*acpBridge)
	}
	recovery.bridges[bridge.id] = bridge
	s.trackInProcessAcpBridge(bridge)
	chat := &recoveredNativeChat{acpBridge: bridge, release: release}
	release = nil
	return chat, nil
}

// Grok ships a cursor-agent alias that can shadow an installed Cursor.
// Check both the path and the symlink destination, and keep searching.
func recoveryExecutableInPath(path, name string) (string, error) {
	isGrok := func(candidate string) bool {
		normalized := strings.ToLower(filepath.ToSlash(candidate))
		base := trimGrokExecutableSuffix(filepath.Base(normalized))
		return strings.Contains(normalized, "/.grok/") || base == "agent-host" || strings.HasPrefix(base, "agent-host-")
	}
	for _, dir := range filepath.SplitList(path) {
		if !filepath.IsAbs(dir) {
			continue
		}
		candidate, err := exec.LookPath(filepath.Join(dir, name))
		if err != nil {
			continue
		}
		if name != "cursor-agent" && name != "agent" {
			return candidate, nil
		}
		if isGrok(candidate) {
			continue
		}
		resolved, err := filepath.EvalSymlinks(candidate)
		if err == nil && !isGrok(resolved) {
			return candidate, nil
		}
	}
	return "", exec.ErrNotFound
}

// Keep ACP adapter names separate from terminal commands. Only the direct
// CLI implementations share the registry's executable search order.
func recoveryExecutableNames(name string) []string {
	switch name {
	case "opencode", "copilot", "agy":
		return agentRegistry[agentToolFromCommandName(name)].launch.executableSearchOrder
	case "cursor-agent":
		return []string{"cursor-agent", "agent"}
	}
	return []string{name}
}

// Muse's adapter can launch a native binary outside PATH. A configured
// but unusable override must not silently fall through to another install.
func (s *muxServer) recoveryMuseOverride(ctx context.Context, cwd string) (string, error) {
	probe := orchestratorPosixLaunchPrefix + `printf '%s' "${MUSE_CODE_EXECUTABLE-}"`
	if runtime.GOOS == "windows" {
		probe = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " +
			encodePowerShellCommandUTF16LE(recoveryWindowsProfile+`[Console]::OutputEncoding=[Text.Encoding]::UTF8;[Console]::Write([string]$env:MUSE_CODE_EXECUTABLE)`)
	}
	path, status, _, err := s.runShellCommandContextWithOptions(ctx, probe, runCommandOptions{cwd: cwd, stdoutOnly: true})
	if err != nil || status != 0 {
		return "", exec.ErrNotFound
	}
	if path == "" {
		return "", nil
	}
	if !filepath.IsAbs(path) || (runtime.GOOS == "windows" && !strings.EqualFold(filepath.Ext(path), ".exe")) {
		return "", exec.ErrNotFound
	}
	return exec.LookPath(path)
}

func (s *muxServer) recoveryExecutable(ctx context.Context, name, cwd string, recovery *nativeRecovery) (string, error) {
	if name == "muse" {
		if path, err := s.recoveryMuseOverride(ctx, cwd); err != nil || path != "" {
			return path, err
		}
	}
	names := recoveryExecutableNames(name)
	find := func(path string) (string, error) {
		for _, candidate := range names {
			if err := ctx.Err(); err != nil {
				return "", err
			}
			executable, err := recoveryExecutableInPath(path, candidate)
			if err != nil {
				continue
			}
			if name == "agy" {
				if recovery.agySupport == nil {
					recovery.agySupport = make(map[string]bool)
				}
				if _, checked := recovery.agySupport[executable]; !checked {
					recovery.agySupport[executable] = s.supportsAgyAcp(ctx, executable, cwd)
				}
				if !recovery.agySupport[executable] {
					continue
				}
			}
			return executable, nil
		}
		return "", exec.ErrNotFound
	}
	if path, err := find(os.Getenv("PATH")); err == nil {
		return path, nil
	}
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	// A single command -v would stop at a shadowing Grok alias.
	probe := orchestratorPosixLaunchPrefix + `printf '%s' "$PATH"`
	if runtime.GOOS == "windows" {
		if recovery.windowsPath != nil {
			return find(*recovery.windowsPath)
		}
		probe = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " +
			encodePowerShellCommandUTF16LE(recoveryWindowsProfile+`[Console]::OutputEncoding=[Text.Encoding]::UTF8;[Console]::Write($env:Path)`)
	}
	profilePath, status, _, probeErr := s.runShellCommandContextWithOptions(ctx, probe, runCommandOptions{cwd: cwd, stdoutOnly: true})
	if probeErr != nil || status != 0 {
		return "", exec.ErrNotFound
	}
	if runtime.GOOS == "windows" {
		recovery.windowsPath = &profilePath
	}
	return find(profilePath)
}

func recoveryDirectory() string {
	home, err := os.UserHomeDir()
	if err != nil || !filepath.IsAbs(home) {
		return ""
	}
	return filepath.Join(home, ".monkeyssh", "state", "workspaces")
}

func recoveryFilename(session string) string {
	return sessionToken(session) + ".json"
}

// One writer serializes the initial checkpoint, coalesced edits and shutdown.
// No disk I/O runs with the terminal mutex held. A periodic sample also sees
// changes made without a control client (e.g. OSC 7 in a detached shell).
type recoveryWriter struct {
	final chan []recoveryWindow
	done  chan struct{}

	// Protected by muxServer.mu. These slices are immutable once captured.
	handoff           []recoveryWindow
	beforeInterrupt   []recoveryWindow
	interruptDeadline time.Time
}

// A shutdown can signal the entire login session. If Wait observes the
// signal before the server handles its own SIGTERM, keep the complete
// layout through that burst of exits, including an idle shutdown. If the
// server stays up, resume normal sampling after two checkpoint intervals.
func (s *muxServer) noteInterruptedWindow(w *muxWindow, err error) {
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	// POSIX wrapper shells return 128 + signal for their child. Do not
	// mistake a user typing "exit 143" in an ordinary shell for a reboot.
	if exit.ExitCode() != -1 && !(launchedWindowOutlivesProgram && !w.interactiveShell &&
		!w.directProcess && w.agentTool != "" && (exit.ExitCode() == 143 || exit.ExitCode() == 129 || exit.ExitCode() == 137)) {
		return
	}
	r := s.recovery
	if r == nil || s.closed || w.closed || w.closing || w.restarting ||
		s.windowByIDLocked(w.id) != w || (r.beforeInterrupt != nil && time.Now().Before(r.interruptDeadline)) {
		return
	}
	r.beforeInterrupt = s.recoveryWindowsLocked()
	r.interruptDeadline = time.Now().Add(2 * time.Second)
}

func (s *muxServer) startRecoveryWriter() {
	dir := recoveryDirectory()
	if dir == "" {
		return
	}
	s.mu.Lock()
	if s.closed {
		// A fast initial command can finish idle shutdown before registration.
		// Startup succeeded and ended normally, so retire the old layout too.
		state := windowRecovery{Session: s.session}
		s.mu.Unlock()
		_ = state.save(dir)
		return
	}
	writer := &recoveryWriter{final: make(chan []recoveryWindow, 1), done: make(chan struct{})}
	s.recovery = writer
	state := windowRecovery{Session: s.session, ServerID: s.serverIDLocked(), Windows: s.recoveryWindowsLocked()}
	s.mu.Unlock()
	go func() {
		defer close(writer.done)
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		var saved []recoveryWindow
		for {
			// When only unresumable chats remain, retire the old layout too.
			if (saved == nil || !reflect.DeepEqual(saved, state.Windows)) && state.save(dir) == nil {
				saved = state.Windows
			}
			select {
			case state.Windows = <-writer.final:
				if len(state.Windows) == 0 || !reflect.DeepEqual(saved, state.Windows) {
					_ = state.save(dir)
				}
				return
			case <-ticker.C:
				// A detached agent can exit and print its final prompt inside
				// the output refresh throttle. Recheck quiet agent panes and
				// windows with unexamined activity, without scanning idle shells.
				var due []*muxWindow
				s.mu.Lock()
				if !s.closed && s.pendingWindowStartCount == 0 && writer.handoff == nil {
					state.Windows = s.recoveryWindowsLocked()
					for _, w := range s.windows {
						if w.pty != nil && !w.closed && !w.closing && w.nativeAcpBridgeID == "" &&
							time.Since(w.lastProcessMetadataRefresh) >= detachedProcessMetadataInterval &&
							(w.lastActivity.After(w.lastProcessMetadataRefresh) || w.liveAgentToolForRestartLocked() != "") {
							due = append(due, w)
						}
					}
				} else if writer.handoff != nil {
					state.Windows = writer.handoff
				}
				s.mu.Unlock()
				for _, w := range due {
					s.scheduleProcessMetadataRefresh(w)
				}
			}
		}
	}()
}

func (r windowRecovery) save(dir string) error {
	// A native bridge can outlive an upgrade. Serialize the ownership check
	// with publication so its old helper can never clobber the new one.
	unlock, err := lockPushState(filepath.Join(dir, ".writer"))
	if err != nil {
		return err
	}
	defer unlock()
	pidPath, err := sessionPIDPath(r.Session)
	if err != nil {
		return err
	}
	if pid, err := readPIDFile(pidPath); err != nil || pid != os.Getpid() {
		return errors.New("workspace no longer owned by this server")
	}
	path := filepath.Join(dir, recoveryFilename(r.Session))
	if len(r.Windows) == 0 {
		return removeRecoveryFile(path)
	}
	// A v1 helper would discard the native fields and open shell copies.
	// Retain rollback compatibility for terminal-only workspaces.
	r.Version = 1
	for _, w := range r.Windows {
		if w.NativeAcpBridgeID != "" {
			r.Version = 2
			break
		}
	}
	data, err := json.Marshal(r)
	if err != nil {
		return err
	}
	return writePrivateStateFile(path, ".workspace-*", data, publishRecoveryFile)
}

func readWindowRecovery(dir, filename string) (*windowRecovery, string) {
	if dir == "" {
		return nil, ""
	}
	path := filepath.Join(dir, filename)
	const maxBytes = 4 << 20
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxBytes {
		return nil, ""
	}
	data, err := os.ReadFile(path)
	var r windowRecovery
	if err != nil || json.Unmarshal(data, &r) != nil || (r.Version != 1 && r.Version != 2) || r.ServerID == "" ||
		validateSessionName(r.Session) != nil || recoveryFilename(r.Session) != filename || len(r.Windows) == 0 {
		return nil, ""
	}
	// Bind the user's answer to exactly the file they were offered.
	return &r, sessionToken(string(data))
}

type recoveryPreview struct {
	Name   string `json:"name"`
	Active bool   `json:"active"`
	Tool   string `json:"tool"`
}

type recoveryOffer struct {
	Preview     []recoveryPreview `json:"preview"`
	Token       string            `json:"token"`
	Windows     int               `json:"windows"`
	Agents      int               `json:"agents"`
	NativeChats int               `json:"nativeChats,omitempty"`
}

func availableRecovery(session string) *recoveryOffer {
	r, token := readWindowRecovery(recoveryDirectory(), recoveryFilename(session))
	if r == nil {
		return nil
	}
	if _, ownership := sessionServerOwner(session); ownership != pidOwnershipGone {
		return nil
	}
	if _, err := queryRunningServerStatus(session); err == nil {
		return nil
	}
	offer := &recoveryOffer{Token: token, Windows: len(r.Windows)}
	for _, w := range r.Windows {
		item := recoveryPreview{Name: firstNonEmptyString(cleanTerminalTitle(w.Name), "shell"), Active: w.Active}
		if tool := w.nativeTool(); tool != "" {
			offer.NativeChats++
			item.Tool = tool
		} else if agentToolRelaunchable(w.AgentTool) {
			offer.Agents++
			item.Tool = w.AgentTool
		}
		offer.Preview = append(offer.Preview, item)
	}
	return offer
}

func promptForRecovery(in io.Reader, out io.Writer, session string, offer recoveryOffer) (string, error) {
	unit := "windows"
	if offer.Windows == 1 {
		unit = "window"
	}
	fmt.Fprintf(out, "MonkeyMux workspace %q stopped with %d %s open.\r\n", session, offer.Windows, unit)
	preview := offer.Preview
	if len(preview) > 4 {
		preview = slices.Clone(preview[:4])
		for _, w := range offer.Preview[4:] {
			if w.Active {
				preview[3] = w
				break
			}
		}
	}
	reader := bufio.NewReader(in)
	for {
		for _, window := range preview {
			label := ""
			if window.Active {
				label = " (last active)"
			}
			fmt.Fprintf(out, "  %q%s\r\n", window.Name, label)
		}
		if more := offer.Windows - len(preview); more > 0 {
			fmt.Fprintf(out, "  + %d more (type all to see every window)\r\n", more)
		}
		fmt.Fprint(out, "Restore windows in their last directories")
		if offer.Agents > 0 {
			fmt.Fprint(out, " and restart supported CLI agents")
		}
		if offer.NativeChats > 0 {
			fmt.Fprint(out, " and reopen native chats in MonkeySSH")
		}
		fmt.Fprint(out, "? [y/N] ")
		line, err := reader.ReadString('\n')
		if err != nil {
			return "", err
		}
		switch strings.ToLower(strings.TrimSpace(line)) {
		case "all":
			preview = offer.Preview
		case "y", "yes":
			return "restore-" + offer.Token, nil
		case "", "n", "no":
			return "fresh-" + offer.Token, nil
		default:
			fmt.Fprint(out, "Please enter y, n or all.\r\n")
		}
	}
}

// Called under the session startup lock, only after ruling out a live owner.
func resolveRecovery(session, choice string) (*serverRestore, error) {
	r, token := readWindowRecovery(recoveryDirectory(), recoveryFilename(session))
	if choice == "" {
		if r == nil {
			return nil, nil
		}
		// A quiet attach can follow a timed-out SSH probe or a helper that
		// died between the probe and the attach. Don't erase its checkpoint.
		return nil, errors.New("saved MonkeyMux windows need a decision; attach interactively or use recovery-info")
	}
	if r != nil {
		switch choice {
		case "restore-" + token:
			return r.restore(), nil
		case "fresh-" + token:
			return nil, nil
		}
	}
	return nil, errors.New("saved MonkeyMux windows changed; attach again to review them")
}

// With no live sessions, bare interactive "monkeymux" also finds named
// workspaces. Keep list-workspaces and --existing strictly live-only.
func savedSessions() []runningSessionInfo {
	dir := recoveryDirectory()
	entries, _ := os.ReadDir(dir)
	var sessions []runningSessionInfo
	for _, entry := range entries {
		if !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		r, _ := readWindowRecovery(dir, entry.Name())
		if r == nil {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			continue
		}
		sessions = append(sessions, runningSessionInfo{
			name: r.Session, savedWindowCount: len(r.Windows), lastActive: info.ModTime().Unix(),
		})
	}
	return sessions
}
