package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"time"
)

// One agent process runs a session.
//
// A client that finds its chat's agent gone starts another and loads the
// session into it. Clients sharing a chat all find it gone at the same
// moment, when one of them restarts the agent or the agent dies, and each
// would start its own. Two processes then write one session's files, and each
// device talks to a different one. So a start names the session it is for,
// and is answered with the bridge that already runs that session when there
// is one.

// acpSessionStartWait is how long a start waits for another start of the same
// session. A restart holds the session while the old agent stops and the new
// one starts.
var acpSessionStartWait = acpStopWaitTimeout + acpBridgeStartTimeout + socketTimeout + time.Second

const (
	// acpOpenSessionIDsMax bounds the sessions a bridge's status lists, and
	// acpOpenSessionIDMaxBytes the length of each. A longer id is listed by
	// its digest: see acpOpenSessionRef.
	acpOpenSessionIDsMax     = 16
	acpOpenSessionIDMaxBytes = 256
)

// acpOpenSessionRef is how a bridge's status names a session its agent has
// open: the id, or the id's digest when it is too long to list whole. A
// status is read for every start, and a session id can be 4096 bytes.
func acpOpenSessionRef(sessionID string) string {
	if len(sessionID) <= acpOpenSessionIDMaxBytes {
		return sessionID
	}
	sum := sha256.Sum256([]byte(sessionID))
	return "sha256:" + hex.EncodeToString(sum[:])
}

// errAcpSessionStartBusy answers a start that outwaited another start of its
// session.
var errAcpSessionStartBusy = errors.New("this session is still starting on another device")

func acpSessionLockPath(providerID string, sessionID string) (string, error) {
	dir, err := runtimeDirectory()
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(providerID + "\x00" + sessionID))
	return filepath.Join(dir, "monkeymux-session-"+hex.EncodeToString(sum[:16])+".lock"), nil
}

// lockAcpSessionStart takes the lock held while an agent is started for a
// session, and returns what releases it. The lock is a file because agents
// are started by more than one process: each MonkeyMux server, and
// `monkeymux acp start` where there is none.
func lockAcpSessionStart(ctx context.Context, providerID string, sessionID string) (func(), error) {
	path, err := acpSessionLockPath(providerID, sessionID)
	if err != nil {
		return nil, err
	}
	deadline := time.NewTimer(acpSessionStartWait)
	defer deadline.Stop()
	ticker := time.NewTicker(20 * time.Millisecond)
	defer ticker.Stop()
	for {
		file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
		if err != nil {
			return nil, err
		}
		locked, err := tryLockPushStateFile(file)
		if err != nil {
			_ = file.Close()
			return nil, err
		}
		if locked {
			if acpLockFileCurrent(file, path) {
				return func() {
					// Removed while still locked: once it is unlocked
					// another start may hold it.
					_ = os.Remove(path)
					unlockPushStateFile(file)
					_ = file.Close()
				}, nil
			}
			// The last holder removed the file as it let go. A lock on a
			// removed file excludes nobody who opens the path afterwards.
			unlockPushStateFile(file)
			_ = file.Close()
			continue
		}
		_ = file.Close()
		select {
		case <-ctx.Done():
			return nil, errAcpSessionStartBusy
		case <-deadline.C:
			return nil, errAcpSessionStartBusy
		case <-ticker.C:
		}
	}
}

func acpLockFileCurrent(file *os.File, path string) bool {
	held, err := file.Stat()
	if err != nil {
		return false
	}
	current, err := os.Stat(path)
	return err == nil && os.SameFile(held, current)
}

// acpBridgeForSession is replaced in tests.
var acpBridgeForSession = findAcpBridgeForSession

// findAcpBridgeForSession returns the running bridge of providerID, other
// than except, whose agent has sessionID open or was started to load it.
//
// except is the bridge a restart replaces. While it still runs there is none
// to return: the restart is of that agent, whatever else runs its session. It
// has stopped when another restart of the chat got there first.
func findAcpBridgeForSession(providerID string, sessionID string, except string) (acpBridgeInfo, bool) {
	ids, err := listAcpBridgeIDs()
	if err != nil {
		return acpBridgeInfo{}, false
	}
	var found *acpBridgeInfo
	for _, id := range ids {
		info, err := acpBridgeStatus(id)
		if err != nil {
			continue
		}
		if id == except {
			if info.State == "running" {
				return acpBridgeInfo{}, false
			}
			continue
		}
		if found == nil && acpBridgeRunsSession(info, providerID, sessionID) {
			found = &info
		}
	}
	// The start is answered with this bridge, and its client attaches after.
	// The bridge is told, so the device that started it does not stop it
	// meanwhile as one nobody uses. A bridge that has stopped since it gave
	// its status is not one to join.
	if found == nil || !requestAcpBridgeExpectClient(found.ID) {
		return acpBridgeInfo{}, false
	}
	return *found, true
}

func acpBridgeMatchesSession(info acpBridgeInfo, providerID string, sessionID string) bool {
	// An agent another agent handed a task to answers that agent's bridge,
	// not a chat of its own.
	if info.HandoffChild || info.ProviderID != providerID {
		return false
	}
	return info.SessionID == sessionID ||
		slices.Contains(info.OpenSessionIDs, acpOpenSessionRef(sessionID))
}

func acpHandoffAgentIDForProvider(providerID string) string {
	tool := nativeAgentToolForProvider(providerID)
	if tool == "cursor-agent" {
		return "cursor"
	}
	return tool
}

// acpStoppingBridgeMatchesSession reports whether a stopping bridge owns the
// underlying session being started, including cross-provider handoffs between
// a single-agent provider and any-agent's adopted `<agent>~<session>` form.
func acpStoppingBridgeMatchesSession(info acpBridgeInfo, providerID string, sessionID string) bool {
	if acpBridgeMatchesSession(info, providerID, sessionID) {
		return true
	}
	if info.HandoffChild {
		return false
	}
	if providerID == anyAgentProviderID {
		if agent, native, adopted := anyAdoptedSession(sessionID); adopted &&
			acpHandoffAgentIDForProvider(info.ProviderID) == agent {
			return info.SessionID == native ||
				slices.Contains(info.OpenSessionIDs, acpOpenSessionRef(native))
		}
		return false
	}
	if info.ProviderID == anyAgentProviderID {
		if agent := acpHandoffAgentIDForProvider(providerID); agent != "" {
			adopted := agent + "~" + sessionID
			return info.SessionID == adopted ||
				slices.Contains(info.OpenSessionIDs, acpOpenSessionRef(adopted))
		}
	}
	return false
}

func acpBridgeRunsSession(info acpBridgeInfo, providerID string, sessionID string) bool {
	return info.State == "running" && acpBridgeMatchesSession(info, providerID, sessionID)
}

// waitForStoppingAcpBridgesForSession waits for any already-stopping bridge
// that owned (providerID, sessionID) to finish stopping its provider process
// before a fresh bridge starts for the same session. That lets window close
// return immediately while still guaranteeing two providers never touch one
// session's files at the same time if the user reopens the session right away.
func waitForStoppingAcpBridgesForSession(
	ctx context.Context,
	providerID string,
	sessionID string,
	except string,
) error {
	ids, err := listAcpBridgeIDs()
	if err != nil {
		return nil
	}
	for _, id := range ids {
		if id == except {
			continue
		}
		info, err := acpBridgeStatusContext(ctx, id)
		if err != nil {
			if ctx.Err() != nil {
				return errAcpSessionStartBusy
			}
			continue
		}
		if info.State != "stopped" || !acpStoppingBridgeMatchesSession(info, providerID, sessionID) {
			continue
		}
		socket, err := acpSocketPath(id)
		if err != nil {
			return err
		}
		if err := waitForAcpBridgeStop(ctx, socket, id); err != nil {
			if ctx.Err() != nil {
				return errAcpSessionStartBusy
			}
			return err
		}
	}
	return nil
}

// claimAcpSessionStart begins starting an agent for sessionID. It returns the
// bridge that already runs the session when one does. Otherwise it returns
// what to call once the new bridge answers its socket: until then, another
// start of the session waits, and afterwards it finds that bridge. A start
// that names no session claims nothing.
func claimAcpSessionStart(
	ctx context.Context,
	providerID string,
	sessionID string,
	except string,
) (existing *acpBridgeInfo, started func(), err error) {
	started = func() {}
	if !validAcpSessionID(sessionID) {
		return nil, started, nil
	}
	unlock, err := lockAcpSessionStart(ctx, providerID, sessionID)
	if errors.Is(err, errAcpSessionStartBusy) {
		return nil, started, err
	}
	if err != nil {
		// No lock file can be made here. The start goes on unguarded, as
		// every start did before.
		unlock = func() {}
	}
	if info, found := acpBridgeForSession(providerID, sessionID, except); found {
		unlock()
		return &info, started, nil
	}
	if err := waitForStoppingAcpBridgesForSession(ctx, providerID, sessionID, except); err != nil {
		unlock()
		return nil, started, err
	}
	return nil, unlock, nil
}

func (b *acpBridge) recordStoppingSessionLocked(sessionID string) {
	if !validAcpSessionID(sessionID) {
		return
	}
	ref := acpOpenSessionRef(sessionID)
	if slices.Contains(b.stoppingOpenSessionIDs, ref) {
		return
	}
	b.stoppingOpenSessionIDs = append(b.stoppingOpenSessionIDs, ref)
}

// snapshotStoppingSessionsLocked captures the bridge's primary session and
// every other open session before shutdown clears clients or a late setup
// response overwrites b.sessionID.
func (b *acpBridge) snapshotStoppingSessionsLocked() {
	// Keep the primary session first so bounded status lists never drop it.
	b.recordStoppingSessionLocked(b.sessionID)
	for _, ref := range b.liveOpenSessionIDsLocked() {
		if !slices.Contains(b.stoppingOpenSessionIDs, ref) {
			b.stoppingOpenSessionIDs = append(b.stoppingOpenSessionIDs, ref)
		}
	}
	// Also preserve any pending session setup target IDs (such as an in-flight
	// session/load from orchestrator_init_session) so reopening that session
	// before its setup response arrives still waits for teardown.
	if len(b.sessionSetupRequests) > 0 {
		pending := make([]string, 0, len(b.sessionSetupRequests))
		for _, targetID := range b.sessionSetupRequests {
			if validAcpSessionID(targetID) {
				pending = append(pending, targetID)
			}
		}
		slices.Sort(pending)
		for _, targetID := range pending {
			b.recordStoppingSessionLocked(targetID)
		}
	}
}

// openSessionIDsLocked lists the sessions this bridge's agent has open beside
// sessionID, as far as the bridge knows: the one it was started to load, and
// those its clients show. While stopping, it returns the snapshotted sessions
// (minus the current sessionID, which is already reported in info.SessionID)
// so a late setup response cannot drop the original session from status.
func (b *acpBridge) openSessionIDsLocked() []string {
	if b.state == "stopped" && len(b.stoppingOpenSessionIDs) > 0 {
		currentRef := ""
		if validAcpSessionID(b.sessionID) {
			currentRef = acpOpenSessionRef(b.sessionID)
		}
		ids := make([]string, 0, min(len(b.stoppingOpenSessionIDs), acpOpenSessionIDsMax))
		for _, ref := range b.stoppingOpenSessionIDs {
			if ref == currentRef {
				continue
			}
			ids = append(ids, ref)
			if len(ids) >= acpOpenSessionIDsMax {
				break
			}
		}
		return ids
	}
	return b.liveOpenSessionIDsLocked()
}

func (b *acpBridge) liveOpenSessionIDsLocked() []string {
	listed := func(id string) bool {
		return id != b.sessionID && validAcpSessionID(id)
	}
	var shown []string
	for _, client := range b.clients {
		for _, id := range client.sessions {
			ref := acpOpenSessionRef(id)
			if listed(id) && id != b.resumeSessionID && !slices.Contains(shown, ref) {
				shown = append(shown, ref)
			}
		}
	}
	slices.Sort(shown)
	var ids []string
	if listed(b.resumeSessionID) {
		ids = append(ids, acpOpenSessionRef(b.resumeSessionID))
	}
	return append(ids, shown[:min(len(shown), acpOpenSessionIDsMax-len(ids))]...)
}
