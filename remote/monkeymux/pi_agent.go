package main

import (
	"bufio"
	"bytes"
	"cmp"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const monkeyMuxPiIdentityOSCPrefix = "MonkeyMuxPi="

const piIdentityExtensionSource = `export default function (pi) {
  // MonkeySSH turns touch drags into wheel reports and measures how many rows
  // one report moves, so for touch the client owns the scroll distance. Pi's
  // default "auto" fullscreenWheelScrollLines speeds up fast wheel spins on
  // every terminal except a local macOS one, which makes a quick drag
  // overshoot. The client writes a touch report's column with a leading
  // zero; those reports get the one line per report that Pi already uses for
  // terminals that accelerate their own wheel input, and mouse wheel notches
  // keep Pi's own behaviour. Pi has no flag or environment variable for this,
  // so its fullscreen screen is patched; an explicit line count from the user
  // still applies unchanged.
  import("@earendil-works/pi-tui").then(({ TuiAltScreen }) => {
    const screen = TuiAltScreen?.prototype;
    const parse = screen?.parseWheelEvent;
    if (typeof parse !== "function" || parse.monkeyMux) return;
    const accelerates = new WeakMap();
    const patched = function (data) {
      const wheel = this.wheelScroll;
      if (typeof wheel?.accelerate === "boolean") {
        if (!accelerates.has(wheel)) accelerates.set(wheel, wheel.accelerate);
        wheel.accelerate = accelerates.get(wheel) && !/^\x1b\[<\d+;0/.test(data);
      }
      return parse.call(this, data);
    };
    patched.monkeyMux = true;
    screen.parseWheelEvent = patched;
  }).catch(() => {});
  const publish = (ctx, model) => {
    const id = ctx.sessionManager.getSessionId();
    const file = ctx.sessionManager.getSessionFile();
    if (!id || !file) return;
    const payload = Buffer.from(JSON.stringify({ id, file, provider: model?.provider ?? null }), "utf8")
      .toString("base64url");
    process.stdout.write("\u001b]1337;MonkeyMuxPi=" + payload + "\u0007");
  };
  pi.on("session_start", (_event, ctx) => publish(ctx, ctx.model));
  pi.on("model_select", (event, ctx) => publish(ctx, event.model));
  pi.on("session_shutdown", (_event, ctx) => publish(ctx, undefined));
}
`

func piAgentCommand(args []string) {
	commandArgs, err := preparePiAgentArgs(args, os.Environ(), "")
	if err != nil {
		fatal(fmt.Errorf("prepare Pi session integration: %w", err))
	}
	command := exec.Command("pi", commandArgs...)
	command.Stdin = os.Stdin
	command.Stdout = os.Stdout
	command.Stderr = os.Stderr
	command.Env = os.Environ()
	if err := command.Run(); err != nil {
		if exitError, ok := err.(*exec.ExitError); ok {
			os.Exit(exitError.ExitCode())
		}
		fatal(err)
	}
}

func preparePiAgentArgs(args, env []string, cwd string) ([]string, error) {
	extensionPath, err := ensurePiIdentityExtension()
	if err != nil {
		return nil, err
	}
	commandArgs := make([]string, 0, len(args)+4)
	commandArgs = append(commandArgs, "--extension", extensionPath)
	if bundle := resolveCustomInstructions(effectiveAgentLaunchCwd("pi", args, cwd), env); bundle.HasInstructions() {
		if directory, dirErr := runtimeDirectory(); dirErr == nil {
			if instArgs, instErr := piCustomInstructionsArgs(directory, bundle, args); instErr == nil {
				commandArgs = append(commandArgs, instArgs...)
			}
		}
	}
	commandArgs = append(commandArgs, args...)
	return commandArgs, nil
}

func ensurePiIdentityExtension() (string, error) {
	directory, err := runtimeDirectory()
	if err != nil {
		return "", err
	}
	path := filepath.Join(directory, "monkeymux-pi-identity.ts")
	if data, readErr := os.ReadFile(path); readErr == nil && string(data) == piIdentityExtensionSource {
		return path, nil
	}
	if err := os.WriteFile(path, []byte(piIdentityExtensionSource), 0o600); err != nil {
		return "", err
	}
	return path, nil
}

func monkeyMuxPiAgentLaunchCommand() string {
	executable, err := helperExecutable()
	if err == nil {
		if invocation, ok := shellExecutableCommand(executable); ok {
			return invocation + " pi-agent"
		}
	}
	return "monkeymux pi-agent"
}

func piRewriteLaunchCommand(command string) (string, bool) {
	offset := agentLaunchExecutableOffset(command)
	wordOffset := skipPowerShellCallOperator(command, offset)
	word, end := agentLaunchShellWord(command[wordOffset:])
	if end == 0 || strings.ContainsAny(command[wordOffset:wordOffset+end], "~$`*?[]{}") {
		return "", false
	}
	if word != "pi" {
		return "", false
	}
	return command[:offset] + monkeyMuxPiAgentLaunchCommand() + command[wordOffset+end:], true
}

func piLaunchCommand(sessionDir string) string {
	sessionDir = strings.TrimSpace(sessionDir)
	if sessionDir == "" {
		return monkeyMuxPiAgentLaunchCommand()
	}
	argument, ok := shellArgument(sessionDir)
	if !ok {
		return ""
	}
	return monkeyMuxPiAgentLaunchCommand() + " --session-dir " + argument
}

func piResumeCommand(sessionID string, sessionDir string, sessionPath string) string {
	if !safePiSessionIDPattern.MatchString(strings.TrimSpace(sessionID)) {
		return ""
	}
	if sessionPath = strings.TrimSpace(sessionPath); sessionPath != "" {
		argument, ok := shellArgument(sessionPath)
		if !ok {
			return ""
		}
		return monkeyMuxPiAgentLaunchCommand() + " --session " + argument
	}
	launch := piLaunchCommand(sessionDir)
	if launch == "" {
		return ""
	}
	return launch + " --session " + sessionID
}

func (w *muxWindow) applyPiIdentityPayloadLocked(value string) {
	if !strings.HasPrefix(value, monkeyMuxPiIdentityOSCPrefix) || w.agentToolLocked() != "pi" {
		return
	}
	encoded := strings.TrimPrefix(value, monkeyMuxPiIdentityOSCPrefix)
	data, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil || len(data) == 0 || len(data) > oscBufferLimitBytes {
		return
	}
	var identity struct {
		ID       string `json:"id"`
		File     string `json:"file"`
		Provider string `json:"provider"`
	}
	if json.Unmarshal(data, &identity) != nil {
		return
	}
	identity.ID = strings.TrimSpace(identity.ID)
	identity.File = filepath.Clean(strings.TrimSpace(identity.File))
	if !safePiSessionIDPattern.MatchString(identity.ID) ||
		!filepath.IsAbs(identity.File) ||
		!strings.HasSuffix(strings.ToLower(identity.File), ".jsonl") {
		return
	}
	// Only known quota providers are exposed as window metadata. Missing or
	// custom providers clear a previous selection, including older extensions.
	w.agentModelProvider = ""
	if piAllowedUsageProviders[identity.Provider] {
		w.agentModelProvider = identity.Provider
	}
	w.agentSessionID = identity.ID
	w.agentSessionPath = identity.File
	w.agentSessionDir = filepath.Dir(identity.File)
	w.agentSessionIdentityExact = true
	w.agentTool = "pi"
	w.agentToolConfirmed = true
	w.resetWheelGovernorIfInactiveLocked()
	if s := w.agentIdentityServer; s != nil {
		s.scheduleWindowSessionWorktreeSyncLocked(w)
	}
}

// piSessionEntry is the resumable metadata stored in a primary Pi JSONL file.
type piSessionEntry struct {
	sessionID   string
	sessionName string
	rawCwd      string
	cwd         string
	path        string
	modTime     time.Time
	createdAt   time.Time
	// parentPath is the session file this one was rotated or relocated from
	// (the header's parentSession), which may no longer exist on disk.
	parentPath string
	// originDir and originCreatedAt describe the root of the parentSession
	// chain: the directory name and creation time of the session the pane's
	// Pi process originally started. Pi's worktree flow relocates a session
	// to a new cwd-encoded directory with a fresh id and timestamp and
	// deletes the original file, so only the chain origin still matches the
	// pane's working directory and process start time.
	originDir       string
	originCreatedAt time.Time
}

type piRestoreSession struct {
	sessionID     string
	sessionDir    string
	sessionPath   string
	identityExact bool
}

func piRestoreDiscovery(restore *serverRestore, processes map[int]processInfo, panePids map[int]struct{}, cache *restoreOverrideCache) {
	applyPiRestoreSessions(restore, discoverPiSessionsWithCache(restore, processes, panePids, cache))
}

func applyPiRestoreSessions(restore *serverRestore, sessions map[int]piRestoreSession) {
	for i := range restore.Windows {
		if isNativeAcpRestoreWindow(restore.Windows[i]) || agentToolCandidateForRestore(restore.Windows[i]) != "pi" {
			continue
		}
		restore.Windows[i].AgentSessionID = ""
		restore.Windows[i].AgentSessionDir = ""
		restore.Windows[i].AgentSessionPath = ""
		restore.Windows[i].AgentSessionIdentityExact = false
		if session, ok := sessions[i]; ok && agentToolForRestore(restore.Windows[i]) == "pi" {
			restore.Windows[i].AgentSessionID = session.sessionID
			restore.Windows[i].AgentSessionDir = session.sessionDir
			restore.Windows[i].AgentSessionPath = session.sessionPath
			restore.Windows[i].AgentSessionIdentityExact = session.identityExact
		}
	}
}

// discoverPiSessions first correlates each pane with its live Pi process. A
// named Pi session is matched to the exact terminal title Pi publishes. Pi
// writes JSONL entries with short-lived append calls, so an open-file match is
// only a best-effort shortcut. When neither is available, a unique session
// header creation time is matched against the process start. File mtime is used
// only to reject a match after later unowned activity, never to infer ownership.
// Plain cwd fallback remains limited to one unambiguous unused primary session.
func discoverPiSessions(
	restore *serverRestore,
	processes map[int]processInfo,
	panePids map[int]struct{},
) map[int]piRestoreSession {
	return discoverPiSessionsWithCache(restore, processes, panePids, &restoreOverrideCache{})
}

func discoverPiSessionsWithCache(
	restore *serverRestore,
	processes map[int]processInfo,
	panePids map[int]struct{},
	cache *restoreOverrideCache,
) map[int]piRestoreSession {
	if restore == nil {
		return nil
	}
	used := map[string]bool{}
	for _, window := range restore.Windows {
		if isNativeAcpRestoreWindow(window) || agentToolForRestore(window) == "pi" {
			continue
		}
		if id := strings.TrimSpace(window.AgentSessionID); id != "" {
			used[id] = true
		}
	}
	piPanePids := map[int]struct{}{}
	shellOverrideWindows := map[int]restoreWindowState{}
	for _, window := range restore.Windows {
		if isNativeAcpRestoreWindow(window) {
			continue
		}
		if window.PanePid > 0 && agentToolCandidateForRestore(window) == "pi" {
			piPanePids[window.PanePid] = struct{}{}
			if restoreWindowHasKnownShellCommand(window) {
				shellOverrideWindows[window.PanePid] = window
			}
		}
	}
	piProcesses := piProcessesByPaneForRestore(processes, panePids, piPanePids, shellOverrideWindows, cache)
	sessions := map[int]piRestoreSession{}
	processStarts := map[int]time.Time{}
	livePiWindows := map[int]bool{}
	trustedPiWindows := map[int]bool{}
	type fallbackKey struct {
		root string
		cwd  string
	}
	fallbackWindows := map[fallbackKey][]int{}
	for i, window := range restore.Windows {
		if isNativeAcpRestoreWindow(window) || agentToolCandidateForRestore(window) != "pi" {
			continue
		}
		process, hasProcess := piProcesses[window.PanePid]
		if agentToolForRestore(window) != "pi" && !hasProcess {
			continue
		}
		if hasProcess {
			if strings.TrimSpace(restore.Windows[i].AgentTool) == "" {
				restore.Windows[i].AgentTool = "pi"
			}
			restore.Windows[i].AgentToolConfirmed = true
			livePiWindows[i] = true
		}
		trustedPiWindows[i] = hasProcess ||
			(restore.Windows[i].AgentToolConfirmed &&
				agentToolForRestore(restore.Windows[i]) == "pi")
		if hasProcess {
			if window.AgentSessionIdentityExact {
				path := normalizedPiSessionDirectory(window.AgentSessionPath, window.Cwd)
				if entry, ok := readPiSessionEntry(path); ok &&
					entry.sessionID == strings.TrimSpace(window.AgentSessionID) &&
					!used[entry.sessionID] {
					sessions[i] = piRestoreSession{
						sessionID:     entry.sessionID,
						sessionDir:    filepath.Dir(entry.path),
						sessionPath:   entry.path,
						identityExact: true,
					}
					used[entry.sessionID] = true
					continue
				}
			}
			if entry, ok := piSessionFromProcessArgs(process.args, window.Cwd); ok && !used[entry.sessionID] {
				sessions[i] = piRestoreSession{
					sessionID:   entry.sessionID,
					sessionDir:  filepath.Dir(entry.path),
					sessionPath: entry.path,
				}
				used[entry.sessionID] = true
				continue
			}
			if sessionID := agentSessionIDFromArgs("pi", process.args); safePiSessionIDPattern.MatchString(sessionID) && !used[sessionID] {
				sessionDir := piSessionDirFromArgs(process.args, window.Cwd)
				sessions[i] = piRestoreSession{sessionID: sessionID, sessionDir: sessionDir}
				used[sessionID] = true
				continue
			}
			if entry, ok := piSessionFromOpenFiles(process.pid); ok && !used[entry.sessionID] {
				sessions[i] = piRestoreSession{
					sessionID:   entry.sessionID,
					sessionDir:  filepath.Dir(entry.path),
					sessionPath: entry.path,
				}
				used[entry.sessionID] = true
				continue
			}
			processStarts[i] = processStartedAtForMetadata(process.pid)
		}
		cwd := normalizedWorkingDirectory(window.Cwd)
		if cwd == "" {
			continue
		}
		root := ""
		if hasProcess {
			root = piSessionDirFromArgs(process.args, window.Cwd)
		}
		if root == "" && strings.TrimSpace(window.AgentSessionDir) != "" {
			root = normalizedPiSessionDirectory(window.AgentSessionDir, window.Cwd)
		}
		if root == "" && strings.TrimSpace(window.AgentSessionPath) != "" {
			root = filepath.Dir(normalizedPiSessionDirectory(window.AgentSessionPath, window.Cwd))
		}
		if root == "" {
			root = piSessionRootForWorkingDirectory(window.Cwd)
		}
		if root != "" {
			key := fallbackKey{root: root, cwd: cwd}
			fallbackWindows[key] = append(fallbackWindows[key], i)
		}
	}
	sessionsByRoot := map[string]*piRootSessions{}
	keys := make([]fallbackKey, 0, len(fallbackWindows))
	for key := range fallbackWindows {
		keys = append(keys, key)
	}
	slices.SortFunc(keys, func(a, b fallbackKey) int {
		return cmp.Or(cmp.Compare(a.root, b.root), cmp.Compare(a.cwd, b.cwd))
	})
	for _, key := range keys {
		indices := fallbackWindows[key]
		rootSessions, ok := sessionsByRoot[key.root]
		if !ok {
			rootSessions = &piRootSessions{entries: readPiSessionEntries(key.root)}
			sessionsByRoot[key.root] = rootSessions
		}
		// Pi's interactive /resume picker can switch to a session recorded in a
		// different working directory without putting the selected path in argv
		// or changing the shell process' cwd. Load current names before applying
		// cwd filtering so Pi's published title can retain that exact cross-cwd
		// candidate. Unnamed titles retain every matching cwd basename and rely
		// on the existing one-to-one activity/process evidence below.
		entries := rootSessions.entries
		if piPaneTitlesMayBeNamed(restore, indices) {
			entries = rootSessions.withLatestNames()
		}
		encodedCwd := piEncodedSessionDirName(key.cwd)
		candidates := []piSessionEntry{}
		for _, entry := range entries {
			if used[entry.sessionID] {
				continue
			}
			matchesPublishedTitle := false
			for _, index := range indices {
				if piSessionMatchesPaneTitle(entry, restore.Windows[index].PaneTitle) ||
					piSessionCwdMatchesPaneTitle(entry, restore.Windows[index].PaneTitle) {
					matchesPublishedTitle = true
					break
				}
			}
			// A relocated session (Pi's worktree flow) records the pane's
			// working directory only in the origin of its parentSession
			// chain, so match either the live cwd, that origin bucket, or an
			// exact title published after an interactive cross-cwd resume.
			if entry.cwd == key.cwd ||
				(encodedCwd != "" && entry.originDir == encodedCwd) ||
				matchesPublishedTitle {
				candidates = append(candidates, entry)
			}
		}

		// Official Pi publishes named sessions as `π - <name> - <cwd>`;
		// older/custom builds may use `Pi`. Unlike process-start correlation, this
		// remains authoritative when Pi delayed creating
		// its JSONL until the first assistant response or several restored Pi
		// processes started together during an earlier helper upgrade.
		for index, candidate := range uniquePiSessionsByPaneTitle(
			restore,
			indices,
			candidates,
		) {
			if !trustedPiWindows[index] ||
				!piSessionFreshForRestoreWindow(
					restore.Windows[index],
					candidate,
					processStarts[index],
					livePiWindows[index],
				) {
				continue
			}
			sessions[index] = piRestoreSession{
				sessionID:   candidate.sessionID,
				sessionDir:  filepath.Dir(candidate.path),
				sessionPath: candidate.path,
			}
			used[candidate.sessionID] = true
		}
		remainingIndices := make([]int, 0, len(indices))
		for _, index := range indices {
			if _, ok := sessions[index]; !ok {
				remainingIndices = append(remainingIndices, index)
			}
		}
		remainingCandidates := make([]piSessionEntry, 0, len(candidates))
		for _, candidate := range candidates {
			if !used[candidate.sessionID] {
				remainingCandidates = append(remainingCandidates, candidate)
			}
		}

		// Unnamed Pi windows all publish the same `Pi - <cwd>` title. Their
		// latest terminal output still brackets the JSONL append for that turn,
		// which gives upgrades a one-to-one signal even after /new or /resume
		// made process-start correlation stale. Fail closed if timestamps overlap.
		activityMatches := uniquePiSessionsByWindowActivity(
			restore,
			remainingIndices,
			remainingCandidates,
			trustedPiWindows,
		)
		freshActivityMatches := map[int]piSessionEntry{}
		activityOwnedSessionIDs := map[string]bool{}
		for index, candidate := range activityMatches {
			if !piSessionFreshForRestoreWindow(
				restore.Windows[index],
				candidate,
				processStarts[index],
				livePiWindows[index],
			) {
				continue
			}
			freshActivityMatches[index] = candidate
			activityOwnedSessionIDs[candidate.sessionID] = true
		}
		for index, candidate := range freshActivityMatches {
			if !processStarts[index].IsZero() && piSessionWasSuperseded(
				remainingCandidates,
				candidate,
				processStarts[index],
				activityOwnedSessionIDs,
			) {
				continue
			}
			sessions[index] = piRestoreSession{
				sessionID:   candidate.sessionID,
				sessionDir:  filepath.Dir(candidate.path),
				sessionPath: candidate.path,
			}
			used[candidate.sessionID] = true
		}
		remainingIndices = remainingIndices[:0]
		for _, index := range indices {
			if _, ok := sessions[index]; !ok {
				remainingIndices = append(remainingIndices, index)
			}
		}
		remainingCandidates = remainingCandidates[:0]
		for _, candidate := range candidates {
			if !used[candidate.sessionID] {
				remainingCandidates = append(remainingCandidates, candidate)
			}
		}

		// Compute every pane's process-time match before reserving any session.
		// A greedy pass can let an earlier pane steal a later pane's only match.
		processMatchesByWindow := map[int][]piSessionEntry{}
		for _, index := range remainingIndices {
			processMatchesByWindow[index] = piLeafSessionMatches(
				piSessionsCreatedForProcessStart(
					remainingCandidates,
					processStarts[index],
				),
				remainingCandidates,
			)
		}
		provisional := uniqueAssignments(processMatchesByWindow, piSessionEntryID)
		ownedSessionIDs := map[string]bool{}
		for _, candidate := range provisional {
			ownedSessionIDs[candidate.sessionID] = true
		}
		accepted := map[int]piSessionEntry{}
		for index, candidate := range provisional {
			if piSessionWasSuperseded(
				remainingCandidates,
				candidate,
				processStarts[index],
				ownedSessionIDs,
			) {
				continue
			}
			accepted[index] = candidate
		}
		for index, candidate := range accepted {
			sessions[index] = piRestoreSession{
				sessionID:   candidate.sessionID,
				sessionDir:  filepath.Dir(candidate.path),
				sessionPath: candidate.path,
			}
			used[candidate.sessionID] = true
		}

		// Persisted identity is the last evidence-backed correlation before the
		// one-to-one cwd fallback. It carries unnamed Pi sessions through a second
		// upgrade after Pi has hidden its argv, but it must never override live
		// process/title evidence or a later /new or /resume rotation.
		persisted := map[int]piSessionEntry{}
		persistedOwners := map[string][]int{}
		for _, index := range remainingIndices {
			if _, ok := sessions[index]; ok || !livePiWindows[index] {
				continue
			}
			state := restore.Windows[index]
			persistedID := strings.TrimSpace(state.AgentSessionID)
			persistedPath := strings.TrimSpace(state.AgentSessionPath)
			if persistedID == "" && persistedPath == "" {
				continue
			}
			matches := []piSessionEntry{}
			for _, candidate := range remainingCandidates {
				if used[candidate.sessionID] ||
					(persistedID != "" && candidate.sessionID != persistedID) ||
					(persistedPath != "" && candidate.path != filepath.Clean(persistedPath)) {
					continue
				}
				matches = append(matches, candidate)
			}
			matches = piLeafSessionMatches(matches, remainingCandidates)
			if len(matches) != 1 ||
				!sessionUpdatedDuringProcess(matches[0].modTime, processStarts[index]) {
				continue
			}
			persisted[index] = matches[0]
			persistedOwners[matches[0].sessionID] = append(
				persistedOwners[matches[0].sessionID],
				index,
			)
		}
		for index, candidate := range persisted {
			if len(persistedOwners[candidate.sessionID]) != 1 {
				delete(persisted, index)
				continue
			}
			ownedSessionIDs[candidate.sessionID] = true
		}
		for index, candidate := range persisted {
			if piSessionWasSuperseded(
				remainingCandidates,
				candidate,
				processStarts[index],
				ownedSessionIDs,
			) {
				continue
			}
			sessions[index] = piRestoreSession{
				sessionID:   candidate.sessionID,
				sessionDir:  filepath.Dir(candidate.path),
				sessionPath: candidate.path,
			}
			used[candidate.sessionID] = true
		}

		// If process-table inspection was unavailable, a single confirmed Pi
		// window may still own the newest primary session in its cwd bucket. This
		// is weaker than an exact title/activity match, so allow it only for one
		// window, require a unique newest file no later than captured activity,
		// and never use it when another Pi pane could claim the same bucket.
		if len(indices) == 1 {
			index := indices[0]
			if _, ok := sessions[index]; !ok && trustedPiWindows[index] &&
				!livePiWindows[index] {
				if candidate, ok := uniqueLatestPiSession(remainingCandidates); ok {
					activity := time.Unix(restore.Windows[index].LastActivityEpochSeconds, 0)
					if !activity.IsZero() &&
						!candidate.modTime.After(activity.Add(piSessionActivityMatchTolerance)) {
						sessions[index] = piRestoreSession{
							sessionID:   candidate.sessionID,
							sessionDir:  filepath.Dir(candidate.path),
							sessionPath: candidate.path,
						}
						used[candidate.sessionID] = true
					}
				}
			}
		}

		// Preserve the old cwd fallback only for a genuinely one-to-one
		// bucket. Never hand a leftover session to a pane after a multi-pane
		// process match was rejected as ambiguous.
		if len(indices) == 1 && len(candidates) == 1 {
			index := indices[0]
			candidate := candidates[0]
			if _, ok := sessions[index]; !ok &&
				livePiWindows[index] &&
				sessionUpdatedDuringProcess(candidate.modTime, processStarts[index]) &&
				!piSessionWasSuperseded(
					candidates,
					candidate,
					processStarts[index],
					map[string]bool{candidate.sessionID: true},
				) {
				sessions[index] = piRestoreSession{
					sessionID:   candidate.sessionID,
					sessionDir:  filepath.Dir(candidate.path),
					sessionPath: candidate.path,
				}
				used[candidate.sessionID] = true
			}
		}
	}
	return sessions
}

func piSessionEntryID(entry piSessionEntry) string { return entry.sessionID }

func uniqueLatestPiSession(candidates []piSessionEntry) (piSessionEntry, bool) {
	var latest piSessionEntry
	found := false
	tied := false
	for _, candidate := range candidates {
		if candidate.modTime.IsZero() {
			continue
		}
		if !found || candidate.modTime.After(latest.modTime) {
			latest = candidate
			found = true
			tied = false
			continue
		}
		if candidate.modTime.Equal(latest.modTime) {
			tied = true
		}
	}
	return latest, found && !tied
}

func piSessionFreshForRestoreWindow(
	window restoreWindowState,
	candidate piSessionEntry,
	processStarted time.Time,
	hasLiveProcess bool,
) bool {
	if hasLiveProcess {
		return sessionUpdatedDuringProcess(candidate.modTime, processStarted)
	}
	if !window.AgentToolConfirmed || agentToolForRestore(window) != "pi" {
		return false
	}
	// A published Pi session name is an exact identity signal and remains
	// stable even while a long-running progress animation advances window
	// activity without touching the JSONL file.
	if piSessionMatchesPaneTitle(candidate, window.PaneTitle) {
		return true
	}
	if window.LastActivityEpochSeconds <= 0 || candidate.modTime.IsZero() {
		return false
	}
	return withinActivityTolerance(candidate.modTime, time.Unix(window.LastActivityEpochSeconds, 0))
}

func uniquePiSessionsByWindowActivity(
	restore *serverRestore,
	indices []int,
	candidates []piSessionEntry,
	livePiWindows map[int]bool,
) map[int]piSessionEntry {
	matchesByWindow := map[int][]piSessionEntry{}
	for _, index := range indices {
		if !livePiWindows[index] {
			continue
		}
		epoch := restore.Windows[index].LastActivityEpochSeconds
		if epoch <= 0 {
			continue
		}
		activity := time.Unix(epoch, 0)
		matches := []piSessionEntry{}
		for _, candidate := range candidates {
			if candidate.modTime.IsZero() {
				continue
			}
			if withinActivityTolerance(candidate.modTime, activity) {
				matches = append(matches, candidate)
			}
		}
		matchesByWindow[index] = piLeafSessionMatches(matches, candidates)
	}
	return uniqueAssignments(matchesByWindow, piSessionEntryID)
}

func uniquePiSessionsByPaneTitle(
	restore *serverRestore,
	indices []int,
	candidates []piSessionEntry,
) map[int]piSessionEntry {
	matchesByWindow := map[int][]piSessionEntry{}
	for _, index := range indices {
		matches := []piSessionEntry{}
		for _, candidate := range candidates {
			if piSessionMatchesPaneTitle(candidate, restore.Windows[index].PaneTitle) {
				matches = append(matches, candidate)
			}
		}
		matchesByWindow[index] = piLeafSessionMatches(matches, candidates)
	}
	return uniqueAssignments(matchesByWindow, piSessionEntryID)
}

func piPaneTitlesMayBeNamed(restore *serverRestore, indices []int) bool {
	for _, index := range indices {
		title := cleanTerminalTitle(restore.Windows[index].PaneTitle)
		if strings.HasPrefix(title, "π - ") || strings.HasPrefix(title, "Pi - ") {
			return true
		}
	}
	return false
}

// piRootSessions holds one session root's entries for a single discovery pass.
// Latest names need a full transcript scan, so they are loaded at most once per
// root no matter how many cwd buckets share it.
type piRootSessions struct {
	entries []piSessionEntry
	named   []piSessionEntry
	loaded  bool
}

func (r *piRootSessions) withLatestNames() []piSessionEntry {
	if r.loaded {
		return r.named
	}
	r.loaded = true
	r.named = append([]piSessionEntry(nil), r.entries...)
	var scratch []byte
	for i := range r.named {
		name, found, reused := piLatestSessionName(r.named[i].path, scratch)
		if found {
			r.named[i].sessionName = name
		}
		scratch = reused
	}
	return r.named
}

func piSessionMatchesPaneTitle(entry piSessionEntry, paneTitle string) bool {
	name := strings.TrimSpace(entry.sessionName)
	titleCwd := firstNonEmptyString(entry.rawCwd, entry.cwd)
	cwdName := filepath.Base(strings.TrimSpace(titleCwd))
	if name == "" || cwdName == "" {
		return false
	}
	title := cleanTerminalTitle(paneTitle)
	wantSuffix := " - " + name + " - " + cwdName
	return title == cleanTerminalTitle("π"+wantSuffix) ||
		title == cleanTerminalTitle("Pi"+wantSuffix)
}

func piSessionCwdMatchesPaneTitle(entry piSessionEntry, paneTitle string) bool {
	titleCwd := firstNonEmptyString(entry.rawCwd, entry.cwd)
	cwdName := filepath.Base(strings.TrimSpace(titleCwd))
	if cwdName == "" {
		return false
	}
	title := cleanTerminalTitle(paneTitle)
	wantSuffix := " - " + cwdName
	return title == cleanTerminalTitle("π"+wantSuffix) ||
		title == cleanTerminalTitle("Pi"+wantSuffix)
}

func piSessionsCreatedForProcessStart(
	entries []piSessionEntry,
	processStarted time.Time,
) []piSessionEntry {
	if processStarted.IsZero() {
		return nil
	}
	matches := []piSessionEntry{}
	for _, entry := range entries {
		// A relocated session's own timestamp records the relocation, not the
		// launch, so correlate the process start against the chain origin.
		createdAt := entry.originCreatedAt
		if createdAt.IsZero() {
			createdAt = entry.createdAt
		}
		if createdAt.IsZero() {
			continue
		}
		if !createdAt.Before(processStarted.Add(-2*time.Second)) &&
			!createdAt.After(processStarted.Add(10*time.Second)) {
			matches = append(matches, entry)
		}
	}
	return matches
}

// piLeafSessionMatches drops matches that another match descends from. Both
// rotation (/new, /resume) and worktree relocation record the file they came
// from as parentSession, so a match that a sibling match links back to is a
// session the pane has already left; the surviving leaf is where it is now.
// Forks branch from a shared parent without superseding each other, so a
// branched history keeps every leaf and stays ambiguous.
func piLeafSessionMatches(matches []piSessionEntry, entries []piSessionEntry) []piSessionEntry {
	if len(matches) < 2 {
		return matches
	}
	parentByPath := make(map[string]string, len(entries))
	for _, entry := range entries {
		parentByPath[entry.path] = entry.parentPath
	}
	matchedPaths := make(map[string]struct{}, len(matches))
	for _, match := range matches {
		matchedPaths[match.path] = struct{}{}
	}
	ancestors := map[string]struct{}{}
	for _, match := range matches {
		seen := map[string]struct{}{}
		for parent := match.parentPath; parent != ""; parent = parentByPath[parent] {
			if _, ok := seen[parent]; ok {
				break
			}
			seen[parent] = struct{}{}
			if _, ok := matchedPaths[parent]; ok {
				ancestors[parent] = struct{}{}
			}
		}
	}
	leaves := make([]piSessionEntry, 0, len(matches))
	for _, match := range matches {
		if _, ok := ancestors[match.path]; ok {
			continue
		}
		leaves = append(leaves, match)
	}
	return leaves
}

// piSessionWasSuperseded prevents the process's initial session from winning
// after Pi rotates to another session via /new or /resume. Sessions uniquely
// owned by another pane's process-start match are ignored; any other same-cwd
// file written later makes the current pane ambiguous and therefore fresh.
func piSessionWasSuperseded(
	entries []piSessionEntry,
	candidate piSessionEntry,
	processStarted time.Time,
	ownedSessionIDs map[string]bool,
) bool {
	if processStarted.IsZero() {
		return true
	}
	for _, entry := range entries {
		if entry.sessionID == candidate.sessionID || ownedSessionIDs[entry.sessionID] {
			continue
		}
		if entry.modTime.Before(processStarted.Add(-2 * time.Second)) {
			continue
		}
		if entry.modTime.After(candidate.modTime) ||
			(!entry.createdAt.IsZero() &&
				entry.createdAt.After(processStarted.Add(10*time.Second)) &&
				!entry.modTime.Before(candidate.modTime)) {
			return true
		}
	}
	return false
}

func piProcessesByPane(
	processes map[int]processInfo,
	panePids map[int]struct{},
	knownPiPanePids map[int]struct{},
) map[int]processInfo {
	return piProcessesByPaneForRestore(processes, panePids, knownPiPanePids, nil, nil)
}

func piProcessesByPaneForRestore(
	processes map[int]processInfo,
	panePids map[int]struct{},
	knownPiPanePids map[int]struct{},
	shellOverrideWindows map[int]restoreWindowState,
	cache *restoreOverrideCache,
) map[int]processInfo {
	return uniqueShallowestProcessesByPaneMatching(
		processes,
		panePids,
		func(panePid int, process processInfo, command string) bool {
			_, knownPiPane := knownPiPanePids[panePid]
			if agentToolFromCommandName(command) != "pi" &&
				!(knownPiPane && isGenericRuntimeCommandName(command)) {
				return false
			}
			if window, needsOverride := shellOverrideWindows[panePid]; needsOverride {
				return restoreProcessConfirmsAgentOverride(window, processes, process, "pi", cache)
			}
			return true
		},
	)
}

func piSessionFromProcessArgs(args string, cwd string) (piSessionEntry, bool) {
	sessionArgument := strings.TrimSpace(agentSessionIDFromArgs("pi", args))
	if sessionArgument == "" {
		return piSessionEntry{}, false
	}
	if strings.ContainsAny(sessionArgument, "/\\") ||
		strings.HasSuffix(strings.ToLower(sessionArgument), ".jsonl") {
		return readPiSessionEntry(normalizedPiSessionDirectory(sessionArgument, cwd))
	}
	if !safePiSessionIDPattern.MatchString(sessionArgument) {
		return piSessionEntry{}, false
	}
	root := piSessionDirFromArgs(args, cwd)
	if root == "" {
		root = piSessionRootForWorkingDirectory(cwd)
	}
	for _, entry := range readPiSessionEntries(root) {
		if entry.sessionID == sessionArgument {
			return entry, true
		}
	}
	return piSessionEntry{}, false
}

func piSessionFromOpenFiles(pid int) (piSessionEntry, bool) {
	matches := map[string]piSessionEntry{}
	for _, path := range processOpenFilePathsForMetadata(pid) {
		if !strings.HasSuffix(strings.ToLower(path), ".jsonl") {
			continue
		}
		if entry, ok := readPiSessionEntry(path); ok {
			matches[entry.sessionID] = entry
		}
	}
	if len(matches) != 1 {
		return piSessionEntry{}, false
	}
	for _, entry := range matches {
		return entry, true
	}
	return piSessionEntry{}, false
}

func readPiSessionEntries(root string) []piSessionEntry {
	root = strings.TrimSpace(root)
	if root == "" {
		return nil
	}
	entries := []piSessionEntry{}
	_ = filepath.WalkDir(root, func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		relative, err := filepath.Rel(root, path)
		if err != nil {
			return nil
		}
		depth := 0
		if relative != "." {
			depth = len(strings.Split(relative, string(filepath.Separator)))
		}
		if entry.IsDir() {
			if depth >= 2 {
				return filepath.SkipDir
			}
			return nil
		}
		if depth > 2 || !strings.HasSuffix(strings.ToLower(entry.Name()), ".jsonl") {
			return nil
		}
		if session, ok := readPiSessionEntry(path); ok {
			entries = append(entries, session)
		}
		return nil
	})
	annotatePiSessionOrigins(entries)
	slices.SortStableFunc(entries, func(a, b piSessionEntry) int { return b.modTime.Compare(a.modTime) })
	return entries
}

func piSessionRootForWorkingDirectory(cwd string) string {
	if configured := strings.TrimSpace(os.Getenv("PI_CODING_AGENT_SESSION_DIR")); configured != "" {
		return normalizedPiSessionDirectory(configured, cwd)
	}
	agentDirectory := strings.TrimSpace(os.Getenv("PI_CODING_AGENT_DIR"))
	if agentDirectory == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return ""
		}
		agentDirectory = filepath.Join(home, ".pi", "agent")
	} else {
		agentDirectory = normalizedPiSessionDirectory(agentDirectory, cwd)
	}
	setting := readPiSessionDirectorySetting(filepath.Join(agentDirectory, "settings.json"))
	projectDirectory := normalizedWorkingDirectory(cwd)
	if projectDirectory != "" {
		if projectSetting := readPiSessionDirectorySetting(filepath.Join(projectDirectory, ".pi", "settings.json")); projectSetting != "" {
			setting = projectSetting
		}
	}
	if setting != "" {
		return normalizedPiSessionDirectory(setting, cwd)
	}
	return filepath.Join(agentDirectory, "sessions")
}

func readPiSessionDirectorySetting(path string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	var settings struct {
		SessionDir string `json:"sessionDir"`
	}
	if json.Unmarshal(data, &settings) != nil {
		return ""
	}
	return strings.TrimSpace(settings.SessionDir)
}

func piSessionDirFromArgs(args string, cwd string) string {
	match := piSessionDirArgumentPattern.FindStringSubmatch(args)
	if match == nil {
		return ""
	}
	for _, group := range match[1:] {
		if value := strings.TrimSpace(group); value != "" {
			return normalizedPiSessionDirectory(value, cwd)
		}
	}
	return ""
}

func normalizedPiSessionDirectory(path string, cwd string) string {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return ""
	}
	if expanded, err := expandHomePath(trimmed); err == nil {
		trimmed = expanded
	}
	if !filepath.IsAbs(trimmed) {
		base := normalizedWorkingDirectory(cwd)
		if base == "" {
			if absolute, err := filepath.Abs(trimmed); err == nil {
				return filepath.Clean(absolute)
			}
			return filepath.Clean(trimmed)
		}
		trimmed = filepath.Join(base, trimmed)
	}
	return filepath.Clean(trimmed)
}

func readPiSessionEntry(path string) (piSessionEntry, bool) {
	file, err := os.Open(path)
	if err != nil {
		return piSessionEntry{}, false
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return piSessionEntry{}, false
	}
	reader := bufio.NewReaderSize(file, 64*1024)
	scannedBytes := 0
	var scratch []byte
	for scannedBytes < piSessionHeaderScanLimitBytes {
		line, truncated, bytesRead, readErr := readBoundedLineInto(
			reader,
			piSessionMetadataRecordLimitBytes,
			scratch,
		)
		scratch = line[:0]
		scannedBytes += bytesRead
		if readErr != nil {
			return piSessionEntry{}, false
		}
		if scannedBytes > piSessionHeaderScanLimitBytes || truncated || len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		var metadata struct {
			Type          string `json:"type"`
			ID            string `json:"id"`
			Timestamp     string `json:"timestamp"`
			Cwd           string `json:"cwd"`
			ParentSession string `json:"parentSession"`
		}
		if json.Unmarshal(line, &metadata) != nil || metadata.Type != "session" {
			continue
		}
		entry := piSessionEntry{
			sessionID: strings.TrimSpace(metadata.ID),
			rawCwd:    filepath.Clean(strings.TrimSpace(metadata.Cwd)),
			cwd:       normalizedWorkingDirectory(metadata.Cwd),
			path:      filepath.Clean(path),
			modTime:   info.ModTime(),
		}
		if entry.sessionID == "" || entry.cwd == "" {
			return piSessionEntry{}, false
		}
		entry.createdAt, _ = time.Parse(
			time.RFC3339Nano,
			strings.TrimSpace(metadata.Timestamp),
		)
		if parent := strings.TrimSpace(metadata.ParentSession); parent != "" {
			entry.parentPath = filepath.Clean(parent)
		}
		entry.originDir = filepath.Base(filepath.Dir(entry.path))
		entry.originCreatedAt = entry.createdAt
		return entry, true
	}
	return piSessionEntry{}, false
}

// piLatestSessionName mirrors Pi's last-session_info-wins behavior. Empty names
// are authoritative clears. Oversized unrelated records are skipped, while an
// actual I/O error makes the name unusable rather than accepting stale metadata.
// scratch is reused across records and returned for the next file.
func piLatestSessionName(path string, scratch []byte) (string, bool, []byte) {
	file, err := os.Open(path)
	if err != nil {
		return "", false, scratch
	}
	defer file.Close()
	reader := bufio.NewReaderSize(file, 64*1024)
	name := ""
	found := false
	for {
		line, truncated, _, readErr := readBoundedLineInto(
			reader,
			piSessionMetadataRecordLimitBytes,
			scratch,
		)
		if line != nil {
			scratch = line[:0]
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				return name, found, scratch
			}
			return "", false, scratch
		}
		if truncated {
			continue
		}
		var metadata struct {
			Type string `json:"type"`
			Name string `json:"name"`
		}
		if json.Unmarshal(line, &metadata) == nil && metadata.Type == "session_info" {
			name = strings.TrimSpace(metadata.Name)
			found = true
		}
	}
}

// piEncodedSessionDirName mirrors Pi's session bucket naming: the resolved
// cwd with its leading separator stripped and every path separator or drive
// colon replaced by "-", wrapped in "--". A deleted origin file's bucket name
// therefore still identifies the working directory it was created in.
func piEncodedSessionDirName(cwd string) string {
	resolved := normalizedWorkingDirectory(cwd)
	if resolved == "" {
		return ""
	}
	if resolved[0] == '/' || resolved[0] == '\\' {
		resolved = resolved[1:]
	}
	replaced := strings.NewReplacer("/", "-", "\\", "-", ":", "-").Replace(resolved)
	return "--" + replaced + "--"
}

// piSessionFileTimestampPattern matches Pi's session file name prefix
// (an RFC3339 timestamp with ":" and "." replaced by "-").
var piSessionFileTimestampPattern = regexp.MustCompile(
	`^(\d{4})-(\d{2})-(\d{2})T(\d{2})-(\d{2})-(\d{2})-(\d{3})Z_`,
)

func piSessionCreatedAtFromFileName(name string) time.Time {
	match := piSessionFileTimestampPattern.FindStringSubmatch(name)
	if match == nil {
		return time.Time{}
	}
	fields := make([]int, 0, 7)
	for _, group := range match[1:] {
		value, err := strconv.Atoi(group)
		if err != nil {
			return time.Time{}
		}
		fields = append(fields, value)
	}
	return time.Date(
		fields[0],
		time.Month(fields[1]),
		fields[2],
		fields[3],
		fields[4],
		fields[5],
		fields[6]*int(time.Millisecond),
		time.UTC,
	)
}

// annotatePiSessionOrigins resolves each entry's parentSession chain to its
// origin. Intermediate links may still exist on disk (rotation via /new keeps
// the old file) or may be gone (worktree relocation deletes it); a missing
// link terminates the chain with the directory name and file-name timestamp
// taken from the dangling path itself.
//
// Each chain is walked once: every entry on a walk shares the walk's result.
// An entry whose chain loops keeps its own origin.
func annotatePiSessionOrigins(entries []piSessionEntry) {
	type origin struct {
		keepOwn      bool
		hasCreatedAt bool
		dir          string
		createdAt    time.Time
	}
	const ( // the zero state is unvisited
		visiting = iota + 1
		resolved
	)
	byPath := make(map[string]int, len(entries))
	for i := range entries {
		byPath[entries[i].path] = i
	}
	origins := make([]origin, len(entries))
	states := make([]uint8, len(entries))
	var walk []int
	for i := range entries {
		walk = walk[:0]
		var result origin
		for current := i; ; {
			if states[current] == resolved {
				result = origins[current]
				break
			}
			if states[current] == visiting {
				result = origin{keepOwn: true}
				break
			}
			states[current] = visiting
			walk = append(walk, current)
			parent := entries[current].parentPath
			if parent == "" {
				result = origin{
					hasCreatedAt: true,
					dir:          filepath.Base(filepath.Dir(entries[current].path)),
					createdAt:    entries[current].createdAt,
				}
				break
			}
			next, ok := byPath[parent]
			if !ok {
				createdAt := piSessionCreatedAtFromFileName(filepath.Base(parent))
				result = origin{
					hasCreatedAt: !createdAt.IsZero(),
					dir:          filepath.Base(filepath.Dir(parent)),
					createdAt:    createdAt,
				}
				break
			}
			current = next
		}
		for _, index := range walk {
			origins[index] = result
			states[index] = resolved
		}
	}
	for i, origin := range origins {
		if origin.keepOwn {
			continue
		}
		entries[i].originDir = origin.dir
		if origin.hasCreatedAt {
			entries[i].originCreatedAt = origin.createdAt
		}
	}
}
