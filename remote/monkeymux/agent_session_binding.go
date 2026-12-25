package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	agentSessionStoreWait            = 250 * time.Millisecond
	agentSessionStorePollInterval    = 2 * time.Second
	agentSessionStoreMaxPollInterval = 30 * time.Second
)

// agentSessionStoreClock times store reads; tests replace it.
var agentSessionStoreClock = time.Now

var processCommandLineForBinding = processCommandLine

// All binding state is owned by muxServer.mu. Store reads and process probes
// happen outside that lock; their results are checked against the live watch.
type agentSessionWatch struct {
	tool, cwd                     string
	pid, registryPID              int
	started, pidStarted, lastPoll time.Time
	unresolvedPolls               int
	// A nil baseline disables time-based matching. An empty, completed
	// baseline allows it because we know the store was empty at launch.
	baseline              map[string]bool
	firstSeen             map[string]time.Time
	processPIDs, toolPIDs map[int]bool
	done, exited          bool
	settled               settledAgent
}

// settledAgent identifies the process that scans find for a window whose
// session is known. While it runs on unchanged, a refresh skips the scan. Its
// pid is not watch.pid, which a window bound by a hook leaves at 0 and which
// decides when a scan retires the watch.
type settledAgent struct {
	pid     int
	started time.Time
	// The process can exec a program that starts another agent.
	command []string
}

// inspectSettledAgent returns only the pid when it cannot identify the process.
// That is always so on Windows, where refreshes keep scanning: there is no
// foreground process group, and a scan starts no process.
func inspectSettledAgent(pid int) settledAgent {
	command := processCommandLineForBinding(pid)
	if len(command) == 0 {
		return settledAgent{pid: pid}
	}
	return settledAgent{pid: pid, started: processStartedAtForMetadata(pid), command: command}
}

func (a settledAgent) sameProcess(other settledAgent) bool {
	return a.pid == other.pid && !a.started.IsZero() && a.started.Equal(other.started) &&
		slices.Equal(a.command, other.command)
}

func (w *agentSessionWatch) pollInterval() time.Duration {
	if w.unresolvedPolls <= 3 {
		return agentSessionStorePollInterval
	}
	shift := min(w.unresolvedPolls-3, 4)
	interval := agentSessionStorePollInterval << shift
	if interval > agentSessionStoreMaxPollInterval {
		return agentSessionStoreMaxPollInterval
	}
	return interval
}

type agentSessionCandidate struct {
	id, path, cwd    string
	created, updated time.Time
	ownerPID         int
	ownershipPath    string
	registry         bool
}

// A store scan publishes its candidates and the index of pre-existing
// sessions together. Both are immutable once ready closes.
type agentSessionStoreSnapshot struct {
	ready    chan struct{}
	deadline time.Time
	// Only retained while a refresh is in flight. A watch that missed the
	// last scan can consume it once, but a launch must never use it.
	previous   *agentSessionStoreSnapshot
	at         time.Time
	candidates []agentSessionCandidate
	baseline   map[string]bool
}

type agentSessionBindingState struct {
	pending int
	stores  map[string]*agentSessionStoreSnapshot
}

func agentSessionBaseline(candidates []agentSessionCandidate) map[string]bool {
	baseline := make(map[string]bool, len(candidates))
	for _, candidate := range candidates {
		baseline[candidate.id] = true
		if candidate.path != "" {
			baseline[candidate.path] = true
		}
	}
	return baseline
}

func newAgentSessionWatch(tool, cwd string, started time.Time, baseline map[string]bool) *agentSessionWatch {
	if !fileBackedAgent(tool) {
		return nil
	}
	return &agentSessionWatch{
		tool:      tool,
		cwd:       normalizedMetadataPath(cwd),
		started:   started,
		baseline:  baseline,
		firstSeen: map[string]time.Time{},
	}
}

// Register the pending launch before taking the baseline. A concurrent launch
// cannot claim its file while this process is starting but is not yet a window.
func (s *muxServer) prepareAgentSessionWatch(tool, cwd string, options createWindowOptions) (*agentSessionWatch, func()) {
	if options.nativeAcpBridgeID != "" || !fileBackedAgent(tool) || options.agentSessionIdentityExact {
		return nil, func() {}
	}
	s.mu.Lock()
	s.agentSessionBindings.pending++
	s.mu.Unlock()
	var baseline map[string]bool
	if !agentRegistry[tool].sessions.exactOwnershipOnly {
		baseline = s.agentSessionStore(tool, time.Now()).baseline
	}
	watch := newAgentSessionWatch(tool, cwd, time.Now(), baseline)
	return watch, func() {
		s.mu.Lock()
		s.agentSessionBindings.pending--
		s.mu.Unlock()
	}
}

// Snapshots include all tool trees so callers can exclude their own window's
// PIDs without repeating process and open-file probes for each candidate.
type foreignOwnershipSnapshot struct {
	tool      string
	owners    map[string][]int
	at        time.Time
	processes map[int]processInfo
	home      string
}

type foreignOwnershipCacheEntry struct {
	snapshot *foreignOwnershipSnapshot
	loading  chan struct{}
}

var foreignOwnershipCache = struct {
	sync.Mutex
	tools map[string]foreignOwnershipCacheEntry
}{}

// Concurrent callers share the first build as well as subsequent cached reads.
func foreignOwnershipFor(tool string) *foreignOwnershipSnapshot {
	home, _ := os.UserHomeDir()
	for {
		foreignOwnershipCache.Lock()
		cached := foreignOwnershipCache.tools[tool]
		if cached.loading != nil {
			foreignOwnershipCache.Unlock()
			<-cached.loading
			continue
		}
		if snapshot := cached.snapshot; snapshot != nil && snapshot.home == home &&
			time.Since(snapshot.at) < agentSessionStorePollInterval {
			foreignOwnershipCache.Unlock()
			return snapshot
		}
		if foreignOwnershipCache.tools == nil {
			foreignOwnershipCache.tools = map[string]foreignOwnershipCacheEntry{}
		}
		loading := make(chan struct{})
		foreignOwnershipCache.tools[tool] = foreignOwnershipCacheEntry{loading: loading}
		foreignOwnershipCache.Unlock()

		snapshot := buildForeignOwnershipSnapshot(tool, home)
		// Start the reuse interval after probing, which can itself take seconds.
		snapshot.at = time.Now()
		foreignOwnershipCache.Lock()
		foreignOwnershipCache.tools[tool] = foreignOwnershipCacheEntry{snapshot: snapshot}
		close(loading)
		foreignOwnershipCache.Unlock()
		return snapshot
	}
}

func buildForeignOwnershipSnapshot(tool, home string) *foreignOwnershipSnapshot {
	s := &foreignOwnershipSnapshot{tool: tool, home: home, owners: map[string][]int{}, processes: processTableForMetadata()}
	if home == "" {
		s.processes = nil
	}
	if s.processes == nil {
		return s
	}
	sessions := agentRegistry[tool].sessions
	if sessions == nil {
		return s
	}
	add := func(id string, pid int) {
		if _, alive := s.processes[pid]; id == "" || !alive {
			return
		}
		for _, owner := range s.owners[id] {
			if owner == pid {
				return
			}
		}
		s.owners[id] = append(s.owners[id], pid)
	}
	if sessions.foreignOwners != nil {
		for _, owner := range sessions.foreignOwners(home) {
			add(owner.id, owner.pid)
		}
		return s
	}
	if sessions.sessionIDFromOpenPath == nil {
		return s
	}
	roots := []int{}
	for pid, info := range s.processes {
		if agentToolFromCommandName(commandNameFromProcessFields(info.comm, info.args)) == tool {
			roots = append(roots, pid)
		}
	}
	for pid := range s.processes {
		for _, root := range roots {
			if processDepthFromAncestor(s.processes, pid, root) < 0 {
				continue
			}
			// Workers can hold exact ownership signals under other executable
			// names. Probe each member once, even with nested tool roots.
			for _, path := range processOpenFilePathsForMetadata(pid) {
				add(sessions.sessionIDFromOpenPath(s.home, normalizedMetadataPath(path)), pid)
			}
			break
		}
	}
	return s
}

// OpenCode's shared database cannot identify a particular session row.
const foreignOwnershipAnySession = "*"

// The captured process table supplies liveness until the next poll. Unknown
// ownership excludes every inferred ID rather than risking a foreign binding.
func (s *foreignOwnershipSnapshot) ownedElsewhere(id string, windowPids map[int]struct{}) bool {
	if id == "" {
		return false
	}
	if s.processes == nil {
		return true
	}
	for _, key := range []string{id, foreignOwnershipAnySession} {
		for _, pid := range s.owners[key] {
			_, alive := s.processes[pid]
			_, own := windowPids[pid]
			if alive && !own {
				return true
			}
		}
	}
	return false
}

func agentSessionOwnedElsewhere(tool, id string, windowPids map[int]struct{}) bool {
	if id == "" {
		return false
	}
	return foreignOwnershipFor(tool).ownedElsewhere(id, windowPids)
}

func agentProcessTree(processes map[int]processInfo, pid int) map[int]struct{} {
	pids := map[int]struct{}{}
	if _, alive := processes[pid]; !alive || pid <= 0 {
		return pids
	}
	for child := range processes {
		if processDepthFromAncestor(processes, child, pid) >= 0 {
			pids[child] = struct{}{}
		}
	}
	return pids
}

// Probe before taking the server lock; process open-file queries can block.
func excludeForeignAgentSessions(tool string, candidates []agentSessionCandidate, pids map[int]struct{}, watch *agentSessionWatch, assignedID string) []agentSessionCandidate {
	checked, excluded := map[string]bool{}, map[string]bool{}
	result := make([]agentSessionCandidate, 0, len(candidates))
	for _, candidate := range candidates {
		// Only inferred or provisionally assigned identities need an exclusion
		// probe. Do not scan every process for old, unrelated baseline files.
		fallback := watch != nil && watch.baseline != nil && !candidate.registry && candidate.ownerPID == 0 &&
			watch.cwd != "" && normalizedMetadataPath(candidate.cwd) == watch.cwd &&
			!watch.started.IsZero() && !candidate.created.IsZero() && !candidate.created.Before(watch.started) &&
			!watch.baseline[candidate.id] && !watch.baseline[candidate.path]
		if !fallback && (assignedID == "" || candidate.id != assignedID) {
			result = append(result, candidate)
			continue
		}
		if !checked[candidate.id] {
			excluded[candidate.id] = agentSessionOwnedElsewhere(tool, candidate.id, pids)
			checked[candidate.id] = true
		}
		if !excluded[candidate.id] {
			result = append(result, candidate)
		}
	}
	return result
}

// Snapshot discovery shares the watcher's exact-signal precedence and parsers.
// No pre-launch baseline is available, so only exact evidence can bind.
func exactAgentSessionForProcess(tool, cwd string, process processInfo, processes map[int]processInfo) *muxWindow {
	var candidates []agentSessionCandidate
	home, _ := os.UserHomeDir()
	sessions := agentRegistry[tool].sessions
	if sessions != nil && sessions.readExactCandidates != nil {
		candidates = sessions.readExactCandidates(home)
	}
	pids := agentProcessTree(processes, process.pid)
	watch := newAgentSessionWatch(tool, cwd, processStartedAtForMetadata(process.pid), nil)
	w := &muxWindow{agentTool: tool, cwd: cwd, agentSessionWatch: watch}
	if watch == nil || len(pids) == 0 {
		return w
	}
	watch.pid, watch.pidStarted = process.pid, watch.started
	watch.processPIDs, watch.toolPIDs = map[int]bool{}, map[int]bool{}
	var openPaths []string
	for pid := range pids {
		watch.processPIDs[pid] = true
		if pid == process.pid || agentToolFromCommandName(commandNameFromProcessFields(processes[pid].comm, processes[pid].args)) == tool {
			watch.toolPIDs[pid] = true
		}
		if sessions != nil && sessions.probeOpenFiles {
			openPaths = append(openPaths, processOpenFilePathsForMetadata(pid)...)
		}
	}
	openEvidence := decodeOpenPathEvidence(tool, openPaths)
	s := &muxServer{windows: []*muxWindow{w}}
	s.bindAgentSessionCandidatesLocked(w, watch, candidates, agentSessionIDFromArgs(tool, process.args), openEvidence, time.Now())
	return w
}

// agentSessionFileMetadata is what a session file's contents yielded. A poll
// reuses it while the file keeps its identity, size and modification time, so
// long-lived installs with thousands of sessions do not reopen every
// historical file each interval.
type agentSessionFileMetadata struct {
	info    os.FileInfo
	id, cwd string
}

// agentSessionFileCache holds the metadata from each store root's latest walk;
// files that disappear drop out with the next walk.
var agentSessionFileCache struct {
	sync.Mutex
	roots map[string]map[string]agentSessionFileMetadata
}

// readCachedSessionFiles walks root and decodes matching files, caching parsed
// metadata by file identity, size, and mtime. When maxDepth > 0, only files at
// exactly maxDepth components below root are included and deeper directories
// are skipped.
func readCachedSessionFiles(
	root string,
	maxDepth int,
	match func(path string) bool,
	decode func(path string) (id, cwd string),
) []agentSessionCandidate {
	if root == "" {
		return nil
	}
	agentSessionFileCache.Lock()
	previous := agentSessionFileCache.roots[root]
	agentSessionFileCache.Unlock()
	current := make(map[string]agentSessionFileMetadata, len(previous))
	var candidates []agentSessionCandidate
	// The baseline must include old files too, even if they later gain a new
	// mtime: walk the whole tree, with no top-N limit and no ordering.
	_ = filepath.WalkDir(root, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		depth := 0
		if maxDepth > 0 && path != root {
			rel, relErr := filepath.Rel(root, path)
			if relErr != nil {
				return nil
			}
			depth = strings.Count(filepath.ToSlash(rel), "/") + 1
		}
		if entry.IsDir() {
			if maxDepth > 0 && depth >= maxDepth {
				return filepath.SkipDir
			}
			return nil
		}
		if (maxDepth > 0 && depth != maxDepth) || !match(path) {
			return nil
		}
		info, err := os.Stat(path)
		if err != nil {
			return nil
		}
		metadata, ok := previous[path]
		if !ok || !os.SameFile(metadata.info, info) || metadata.info.Size() != info.Size() || !metadata.info.ModTime().Equal(info.ModTime()) {
			id, cwd := decode(path)
			metadata = agentSessionFileMetadata{info: info, id: id, cwd: cwd}
		}
		current[path] = metadata
		candidates = append(candidates, agentSessionCandidate{
			id:      metadata.id,
			path:    path,
			cwd:     metadata.cwd,
			created: info.ModTime(),
			updated: info.ModTime(),
		})
		return nil
	})
	agentSessionFileCache.Lock()
	if agentSessionFileCache.roots == nil {
		agentSessionFileCache.roots = map[string]map[string]agentSessionFileMetadata{}
	}
	agentSessionFileCache.roots[root] = current
	agentSessionFileCache.Unlock()
	return candidates
}

func readAgentSessionCandidates(tool string) []agentSessionCandidate {
	sessions := agentRegistry[tool].sessions
	if sessions == nil || sessions.readCandidates == nil {
		return nil
	}
	home, _ := os.UserHomeDir()
	return sessions.readCandidates(home)
}

// Launches and refreshes share one scan and one wait budget per tool.
// A late result can warm the cache, never backfill a launch's baseline.
func (s *muxServer) agentSessionStore(tool string, now time.Time) agentSessionStoreSnapshot {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return agentSessionStoreSnapshot{}
	}
	stores := s.agentSessionBindings.stores
	snapshot := stores[tool]
	if snapshot != nil && !snapshot.at.IsZero() && now.Sub(snapshot.at) < agentSessionStorePollInterval {
		s.mu.Unlock()
		return *snapshot
	}
	if snapshot == nil || !snapshot.at.IsZero() {
		if stores == nil {
			stores = make(map[string]*agentSessionStoreSnapshot)
			s.agentSessionBindings.stores = stores
		}
		snapshot = &agentSessionStoreSnapshot{
			ready:    make(chan struct{}),
			deadline: time.Now().Add(agentSessionStoreWait),
			previous: snapshot,
		}
		stores[tool] = snapshot
		// This read owns no child or PTY. An uninterruptible filesystem
		// read must not consume the shutdown budget for window watchers.
		clock := agentSessionStoreClock
		go func() {
			started := clock()
			candidates := readAgentSessionCandidates(tool)
			var baseline map[string]bool
			if sessions := agentRegistry[tool].sessions; sessions != nil && !sessions.exactOwnershipOnly {
				baseline = agentSessionBaseline(candidates)
			}
			s.mu.Lock()
			if !s.closed {
				// Count the reuse interval from completion, even for slow stores.
				snapshot.at = now.Add(clock().Sub(started))
				snapshot.candidates = candidates
				snapshot.baseline = baseline
			}
			snapshot.previous = nil
			close(snapshot.ready)
			s.mu.Unlock()
		}()
	}
	previous := snapshot.previous
	s.mu.Unlock()

	if remaining := time.Until(snapshot.deadline); remaining > 0 {
		select {
		case <-snapshot.ready:
			return *snapshot
		case <-time.After(remaining):
		}
	}
	return agentSessionStoreSnapshot{previous: previous}
}

func (s *muxServer) refreshAgentSessionBinding(windowID string) {
	now := time.Now()
	s.mu.Lock()
	w := s.windowByIDLocked(windowID)
	if w == nil || w.closed || w.nativeAcpBridgeID != "" {
		s.mu.Unlock()
		return
	}
	tool, cwd, panePID := w.agentToolLocked(), w.cwd, w.processID()
	sessions := agentRegistry[tool].sessions
	followChanges := sessions != nil && sessions.followSessionChanges
	exact := w.agentSessionIdentityExact
	assignedID := ""
	if w.agentSessionAssigned {
		assignedID = w.agentSessionID
	}
	watch := w.agentSessionWatch
	if !fileBackedAgent(tool) && watch == nil {
		s.mu.Unlock()
		return
	}
	var previousPoll time.Time
	if watch != nil {
		previousPoll = watch.lastPoll
		interval := agentSessionStorePollInterval
		if !exact {
			interval = watch.pollInterval()
		} else {
			watch.unresolvedPolls = 0
		}
		if !watch.lastPoll.IsZero() && now.Sub(watch.lastPoll) < interval {
			s.mu.Unlock()
			return
		}
		watch.lastPoll = now
		if !exact {
			watch.unresolvedPolls++
		}
	}
	if exact && followChanges && sessions.readRegistryForPID != nil {
		if watch != nil && watch.exited {
			s.mu.Unlock()
			return
		}
		pid := 0
		if watch != nil {
			pid = watch.registryPID
			if pid == 0 {
				pid = watch.pid
			}
		}
		if pid > 0 {
			s.mu.Unlock()
			started := processStartedAtForMetadata(pid)
			s.mu.Lock()
			if s.windowByIDLocked(windowID) != w || w.closed || w.agentSessionWatch != watch || watch.exited ||
				!w.agentSessionIdentityExact || w.agentToolLocked() != tool {
				s.mu.Unlock()
				return
			}
			if started.IsZero() || (!watch.pidStarted.IsZero() && !started.Equal(watch.pidStarted)) {
				watch.exited, watch.done = true, true
				watch.baseline, watch.firstSeen = nil, nil
				s.mu.Unlock()
				return
			}
			watch.pidStarted = started
			s.mu.Unlock()
			home, err := os.UserHomeDir()
			if err != nil {
				return
			}
			candidate := sessions.readRegistryForPID(home, pid)
			s.mu.Lock()
			defer s.mu.Unlock()
			if s.windowByIDLocked(windowID) != w || w.closed || w.agentSessionWatch != watch || watch.exited ||
				!w.agentSessionIdentityExact || w.agentToolLocked() != tool || candidate.id == "" || candidate.ownerPID != pid ||
				(candidate.cwd != "" && candidate.cwd != normalizedMetadataPath(w.cwd)) ||
				(!candidate.created.IsZero() && !watch.started.IsZero() && !sessionUpdatedDuringProcess(candidate.created, watch.started)) ||
				s.exactAgentSessionOwnerLocked(tool, candidate.id, w) {
				return
			}
			if w.agentSessionID != candidate.id {
				w.agentSessionID = candidate.id
				w.agentSessionPath, w.agentSessionDir = "", ""
			}
			watch.registryPID = candidate.ownerPID
			return
		}
		// A hook can arrive before discovery knows the agent PID. Discover it
		// once so later refreshes can follow the registry without scanning.
	}
	var inspected settledAgent
	// A scan picks the topmost agent process in a pane. Nothing is above the
	// pane's own process. Any other agent has to lead the foreground process
	// group, because it can stay suspended while a new one starts above it.
	if exact && !followChanges && watch != nil && !watch.exited && watch.tool == tool && watch.settled.pid > 0 &&
		(watch.settled.pid == panePID || watch.settled.pid == w.foregroundPid) {
		settled := watch.settled
		// A scan also releases the sessions of agents that ended in other
		// windows, so all of those must still be running too.
		var others []int
		for _, other := range s.windows {
			if prior := other.agentSessionWatch; prior != nil && prior != watch && prior.pid > 0 && !prior.exited {
				others = append(others, prior.pid)
			}
		}
		s.mu.Unlock()
		inspected = inspectSettledAgent(settled.pid)
		if inspected.sameProcess(settled) && !slices.ContainsFunc(others, func(pid int) bool {
			return processStartedAtForMetadata(pid).IsZero()
		}) {
			return
		}
		s.mu.Lock()
		if s.windowByIDLocked(windowID) != w || w.closed || w.agentSessionWatch != watch {
			s.mu.Unlock()
			return
		}
		watch.settled = settledAgent{}
	}
	panePIDs := map[int]struct{}{}
	for _, window := range s.windows {
		if !window.closed && window.processID() > 0 {
			panePIDs[window.processID()] = struct{}{}
		}
	}
	s.mu.Unlock()
	processes := processTableForMetadata()
	// A failed process-table probe is not evidence that an agent exited.
	if processes == nil {
		return
	}
	process, ok := agentProcessesByPane(processes, panePIDs, tool)[panePID]
	s.mu.Lock()
	if s.windowByIDLocked(windowID) != w || w.closed || w.agentSessionWatch != watch {
		s.mu.Unlock()
		return
	}
	// Release all watched owners whose processes disappeared, even if another
	// window is polled first. Keep their IDs for restore, but not exclusivity.
	for _, other := range s.windows {
		if prior := other.agentSessionWatch; prior != nil && prior.pid > 0 {
			if _, alive := processes[prior.pid]; !alive {
				prior.exited, prior.done = true, true
				prior.baseline, prior.firstSeen = nil, nil
			}
		}
	}
	if !ok {
		s.mu.Unlock()
		return
	}
	needsBaseline := watch == nil || watch.tool != tool || (watch.pid != 0 && watch.pid != process.pid) || watch.exited
	if !needsBaseline && w.agentSessionIdentityExact && !followChanges {
		// Settle on what was inspected before the scan. Inspected after it, the
		// pid could already belong to another program.
		if inspected.pid != process.pid {
			inspected = settledAgent{pid: process.pid}
		}
		watch.settled = inspected
		s.mu.Unlock()
		return
	}
	var fallbackWatch *agentSessionWatch
	if !needsBaseline {
		// Baseline contents are immutable after construction. Copy the watch
		// fields under the lock because another refresh can retire this watch.
		copy := *watch
		fallbackWatch = &copy
	}
	s.mu.Unlock()
	started := processStartedAtForMetadata(process.pid)
	if directory := processWorkingDirectoryForMetadata(process.pid); directory != "" {
		cwd = directory
	}
	store := s.agentSessionStore(tool, now)
	candidates := store.candidates
	// Backoff can outlast the store cache. If this poll also times out,
	// use a scan completed since the same process's previous poll. Never
	// reuse an expired scan to seed a new or replacement watch.
	if prior := store.previous; prior != nil && !needsBaseline && !previousPoll.IsZero() &&
		prior.at.After(previousPoll) {
		candidates = prior.candidates
	}
	matchCwd := cwd
	if fallbackWatch != nil {
		matchCwd = fallbackWatch.cwd
	}
	candidates = agentSessionCandidatesForDirectory(tool, matchCwd, candidates)
	processPIDs, toolPIDs := map[int]bool{}, map[int]bool{}
	var openPaths []string
	probeOpenFiles := sessions != nil && sessions.probeOpenFiles && (needsBaseline || !exact)
	for pid, child := range processes {
		if ancestorPanePID(processes, pid, panePIDs) != panePID {
			continue
		}
		if processDepthFromAncestor(processes, pid, process.pid) < 0 {
			continue
		}
		processPIDs[pid] = true
		if pid == process.pid || agentToolFromCommandName(commandNameFromProcessFields(child.comm, child.args)) == tool {
			toolPIDs[pid] = true
		}
		if probeOpenFiles {
			openPaths = append(openPaths, processOpenFilePathsForMetadata(pid)...)
		}
	}
	candidates = excludeForeignAgentSessions(tool, candidates, agentProcessTree(processes, process.pid), fallbackWatch, assignedID)
	argsID := agentSessionIDFromArgs(tool, process.args)
	openEvidence := decodeOpenPathEvidence(tool, openPaths)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.windowByIDLocked(windowID) != w || w.closed || w.agentSessionWatch != watch {
		return
	}
	if needsBaseline {
		if watch != nil && (watch.tool != tool || watch.pid != 0 && watch.pid != process.pid) {
			// A replacement process must not inherit the exited agent's ID.
			w.agentSessionID, w.agentSessionPath, w.agentSessionDir = "", "", ""
			w.agentSessionIdentityExact, w.agentSessionAssigned = false, false
		}
		// Late discovery must not mistake existing files for fresh sessions. Exact
		// process signals and wrapper-assigned IDs can still confirm baseline IDs.
		watch = newAgentSessionWatch(tool, cwd, started, store.baseline)
		if watch == nil {
			return
		}
		w.agentSessionWatch = watch
		if w.agentSessionIdentityExact && !followChanges {
			watch.done = true
		}
	}
	watch.pid, watch.pidStarted, watch.lastPoll = process.pid, started, now
	watch.processPIDs, watch.toolPIDs = processPIDs, toolPIDs
	s.bindAgentSessionCandidatesLocked(w, watch, candidates, argsID, openEvidence, now)
}

type decodedOpenPathEvidence struct {
	openNormalized map[string]bool
	direct         []agentSessionCandidate
	invalid        map[string]bool
}

// decodeOpenPathEvidence decodes direct open-file session metadata off the
// server mutex so filesystem I/O (such as scanning Muse session files on a slow
// or network-mounted store) never blocks unrelated window or control operations.
func decodeOpenPathEvidence(tool string, openPaths []string) decodedOpenPathEvidence {
	evidence := decodedOpenPathEvidence{
		openNormalized: make(map[string]bool, len(openPaths)),
	}
	sessions := agentRegistry[tool].sessions
	var directFn func(string) (string, bool)
	if sessions != nil {
		directFn = sessions.directOpenPathIdentity
	}
	for _, path := range openPaths {
		normalized := normalizedMetadataPath(path)
		evidence.openNormalized[normalized] = true
		if directFn == nil {
			continue
		}
		id, reject := directFn(path)
		if reject {
			if evidence.invalid == nil {
				evidence.invalid = map[string]bool{}
			}
			evidence.invalid[normalized] = true
			continue
		}
		if id != "" {
			evidence.direct = append(evidence.direct, agentSessionCandidate{id: id, path: path})
		}
	}
	return evidence
}

func (s *muxServer) exactAgentSessionOwnerLocked(tool, id string, except *muxWindow) bool {
	if id == "" {
		return false
	}
	for _, other := range s.windows {
		if other != except && !other.closed && other.nativeAcpBridgeID == "" && (other.agentSessionWatch == nil || !other.agentSessionWatch.exited) && other.agentSessionIdentityExact && other.agentToolLocked() == tool && other.agentSessionID == id {
			return true
		}
	}
	return false
}

func agentSessionCandidatesForDirectory(tool, cwd string, candidates []agentSessionCandidate) []agentSessionCandidate {
	sessions := agentRegistry[tool].sessions
	if sessions == nil || sessions.filterForCwd == nil {
		return candidates
	}
	return sessions.filterForCwd(normalizedMetadataPath(cwd), candidates)
}

func (s *muxServer) bindAgentSessionCandidatesLocked(w *muxWindow, watch *agentSessionWatch, candidates []agentSessionCandidate, argsID string, openEvidence decodedOpenPathEvidence, now time.Time) {
	sessions := agentRegistry[watch.tool].sessions
	followChanges := sessions != nil && sessions.followSessionChanges
	if watch.done || watch.exited || w.closed || (w.agentSessionIdentityExact && !followChanges) {
		return
	}
	open := openEvidence.openNormalized
	eligible, direct, registries := map[string]agentSessionCandidate{}, map[string]agentSessionCandidate{}, map[string]agentSessionCandidate{}
	invalidOpenPaths := openEvidence.invalid
	// An open path is exact even if it lives outside the default home or was
	// unlinked after opening. Evidence was pre-decoded off s.mu.
	for _, candidate := range openEvidence.direct {
		if candidate.id != "" && !s.exactAgentSessionOwnerLocked(watch.tool, candidate.id, w) {
			direct[candidate.id] = candidate
		}
	}
	var confirmed, locked agentSessionCandidate
	lockAmbiguous := false
	argument := agentSessionCandidate{id: argsID}
	probeOpenFiles := sessions != nil && sessions.probeOpenFiles
	for _, candidate := range candidates {
		if invalidOpenPaths[normalizedMetadataPath(candidate.path)] {
			continue // A cached entry cannot override a failed live metadata check.
		}
		if candidate.id == "" || s.exactAgentSessionOwnerLocked(watch.tool, candidate.id, w) {
			continue
		}
		sameCwd := watch.cwd != "" && normalizedMetadataPath(candidate.cwd) == watch.cwd
		if candidate.registry {
			owns := candidate.ownerPID == watch.pid || watch.toolPIDs[candidate.ownerPID]
			// startedAt also rejects a stale registry whose PID has been reused.
			if owns && (candidate.created.IsZero() || watch.started.IsZero() || sessionUpdatedDuringProcess(candidate.created, watch.started)) && (watch.registryPID == 0 || watch.registryPID == candidate.ownerPID) {
				registries[candidate.id] = candidate
			}
		} else if candidate.ownerPID > 0 && (candidate.ownerPID == watch.pid || watch.processPIDs[candidate.ownerPID]) && (watch.started.IsZero() || sessionUpdatedDuringProcess(candidate.created, watch.started)) {
			if locked.id == "" || candidate.created.After(locked.created) {
				locked, lockAmbiguous = candidate, false
			} else if candidate.created.Equal(locked.created) && candidate.id != locked.id {
				lockAmbiguous = true
			}
		}
		if probeOpenFiles && ((candidate.ownershipPath != "" && open[normalizedMetadataPath(candidate.ownershipPath)]) ||
			(candidate.path != "" && open[normalizedMetadataPath(candidate.path)])) {
			direct[candidate.id] = candidate
		}
		if candidate.id == argsID {
			argument = candidate
		}
		if w.agentSessionAssigned && candidate.id == w.agentSessionID {
			confirmed = candidate
		}
		if watch.baseline == nil || !sameCwd || candidate.registry || candidate.ownerPID > 0 {
			continue
		}
		first, seen := watch.firstSeen[candidate.id]
		if !seen {
			first = candidate.created
			watch.firstSeen[candidate.id] = first
		}
		if watch.started.IsZero() || watch.baseline[candidate.id] || watch.baseline[candidate.path] || first.IsZero() || first.Before(watch.started) {
			continue
		}
		eligible[candidate.id] = candidate
	}
	if locked.id != "" {
		if lockAmbiguous {
			return
		}
		direct[locked.id] = locked
	}
	// Resume arguments establish ownership before a lazy store file exists.
	// A contradictory open session log must not fall back to argument-only
	// binding. A wrapper-assigned ID still needs store confirmation.
	if len(direct) == 0 && argsID != "" && len(invalidOpenPaths) == 0 && !w.agentSessionAssigned && !w.agentSessionIdentityExact && !s.exactAgentSessionOwnerLocked(watch.tool, argsID, w) {
		direct[argsID] = argument
	}
	var chosen agentSessionCandidate
	if len(registries) == 1 {
		for _, candidate := range registries {
			chosen = candidate
		}
	} else if len(registries) > 1 {
		// The launched process takes precedence over nested agent processes.
		for _, candidate := range registries {
			if candidate.ownerPID == watch.pid {
				chosen = candidate
			}
		}
	} else if !w.agentSessionIdentityExact {
		if len(direct) == 1 {
			for _, candidate := range direct {
				chosen = candidate
			}
		} else if confirmed.id != "" {
			chosen = confirmed
		} else if len(direct) == 0 && !w.agentSessionAssigned && len(eligible) == 1 && s.agentSessionBindings.pending == 0 {
			for _, other := range s.windows {
				if other != w && !other.closed && other.nativeAcpBridgeID == "" && !other.agentSessionIdentityExact && (other.agentSessionWatch == nil || !other.agentSessionWatch.exited) && other.agentToolLocked() == watch.tool && normalizedMetadataPath(other.cwd) == watch.cwd {
					return
				}
			}
			for _, candidate := range eligible {
				chosen = candidate
			}
		}
	}
	if chosen.id == "" {
		return
	}
	w.agentSessionID = chosen.id
	w.agentSessionIdentityExact = true
	w.agentSessionPath, w.agentSessionDir = chosen.path, ""
	if chosen.path != "" {
		w.agentSessionDir = filepath.Dir(chosen.path)
	}
	if chosen.registry {
		watch.registryPID = chosen.ownerPID
	}
	watch.done = !followChanges
}

// Periodic workspace fallback remains available after the watch, but must not
// defeat either an active ambiguous watch or an exact owner.
func (s *muxServer) allowAgentSessionFallbackLocked(w *muxWindow, tool, id string) bool {
	if s.exactAgentSessionOwnerLocked(tool, id, w) {
		return false
	}
	// Windows without a launch watch (the agent was typed into a shell pane)
	// still rely on the periodic fallback; a watch that is pending or whose
	// agent exited must not be second-guessed by it.
	watch := w.agentSessionWatch
	if w.agentSessionAssigned || (watch != nil && (!watch.done || watch.exited)) {
		return false
	}
	// The periodic path predates the multi-pane workspace guard used during
	// restore. Do not let it mark a shared-workspace guess as exact.
	for _, other := range s.windows {
		if other != w && !other.closed && other.nativeAcpBridgeID == "" && other.agentToolLocked() == tool && normalizedMetadataPath(other.cwd) == normalizedMetadataPath(w.cwd) {
			return false
		}
	}
	return true
}

// Enrichment runs on a snapshot outside the server. Preserve exact file-backed
// identities and reserve every exact owner's ID before accepting fallback IDs.
func protectExactAgentSessionBindings(restore *serverRestore) func() {
	exact := map[int]restoreWindowState{}
	for i, window := range restore.Windows {
		if window.AgentSessionIdentityExact && window.AgentSessionID != "" {
			exact[i] = window
		}
	}
	return func() {
		owners := map[string]int{}
		for i, original := range exact {
			if fileBackedAgent(agentToolCandidateForRestore(original)) {
				restore.Windows[i].AgentSessionID = original.AgentSessionID
				restore.Windows[i].AgentSessionDir = original.AgentSessionDir
				restore.Windows[i].AgentSessionPath = original.AgentSessionPath
				restore.Windows[i].AgentSessionIdentityExact = true
			}
		}
		// Captured exact identities take priority over identities inferred later.
		for i, window := range restore.Windows {
			if _, captured := exact[i]; captured && window.AgentSessionIdentityExact && window.AgentSessionID != "" {
				key := agentToolCandidateForRestore(window) + "\x00" + window.AgentSessionID
				if _, exists := owners[key]; !exists {
					owners[key] = i
				}
			}
		}
		for i, window := range restore.Windows {
			if window.AgentSessionIdentityExact && window.AgentSessionID != "" {
				key := agentToolCandidateForRestore(window) + "\x00" + window.AgentSessionID
				if _, exists := owners[key]; !exists {
					owners[key] = i
				}
			}
		}
		for i := range restore.Windows {
			window := &restore.Windows[i]
			key := agentToolCandidateForRestore(*window) + "\x00" + window.AgentSessionID
			if owner, exists := owners[key]; exists && owner != i {
				window.AgentSessionID, window.AgentSessionDir, window.AgentSessionPath = "", "", ""
				window.AgentSessionIdentityExact = false
			}
		}
	}
}

// Run last, after provisional-ID preservation, so an exited launch cannot
// regain a guessed or merely allocated ID from an older snapshot field.
func protectLiveAgentSessionInference(restore *serverRestore) func() {
	originals := append([]restoreWindowState(nil), restore.Windows...)
	return func() {
		panes := map[int]struct{}{}
		for _, window := range originals {
			if window.PanePid > 0 {
				panes[window.PanePid] = struct{}{}
			}
		}
		processes := processTableForMetadata()
		for i := range restore.Windows {
			window, original := &restore.Windows[i], originals[i]
			if original.NativeAcpBridgeID != "" {
				continue
			}
			tool := agentToolCandidateForRestore(original)
			if !fileBackedAgent(tool) || (original.AgentSessionIdentityExact && original.AgentSessionID != "") {
				continue
			}
			// A wrapper-assigned ID that the agent's own store confirms is as
			// trustworthy as an exact hook report: the pane's agent ran it.
			if original.AgentSessionAssigned && original.AgentSessionID != "" &&
				agentSessionExistsInStore(tool, original.AgentSessionID) {
				continue
			}
			process, live := agentProcessesByPane(processes, panes, tool)[original.PanePid]
			if !live {
				window.AgentSessionID = agentSessionIDFromArgs(tool, original.CurrentCommand)
				window.AgentSessionDir, window.AgentSessionPath = "", ""
				window.AgentSessionIdentityExact = window.AgentSessionID != ""
			} else if window.AgentSessionID != "" &&
				window.AgentSessionID != agentSessionIDFromArgs(tool, process.args) &&
				agentSessionOwnedElsewhere(tool, window.AgentSessionID, agentProcessTree(processes, process.pid)) {
				window.AgentSessionID, window.AgentSessionDir, window.AgentSessionPath = "", "", ""
				window.AgentSessionIdentityExact = false
			}
		}
	}
}
