package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
)

const windowLayoutCapability = "window-layout-v1"

func newServerInstanceID() string {
	var buf [16]byte
	_, _ = rand.Read(buf[:])
	return hex.EncodeToString(buf[:])
}

// parseWindowIDNumber parses a canonical MonkeyMux window ID (`@1`, `@2`, ...)
// and returns its positive numeric suffix.
func parseWindowIDNumber(id string) (int, bool) {
	trimmed := strings.TrimSpace(id)
	if !strings.HasPrefix(trimmed, "@") {
		return 0, false
	}
	num, err := strconv.Atoi(trimmed[1:])
	if err != nil || num <= 0 {
		return 0, false
	}
	if fmt.Sprintf("@%d", num) != trimmed {
		return 0, false
	}
	return num, true
}

// reserveRestoreWindowIDs assigns each valid, unique persisted window ID to its
// restore entry and returns the highest numeric ID seen so fresh allocations
// for missing or duplicate entries never collide with later entries.
func reserveRestoreWindowIDs(windows []restoreWindowState) ([]string, int) {
	assigned := make([]string, len(windows))
	seen := make(map[string]struct{}, len(windows))
	maxID := 0
	for i, state := range windows {
		num, ok := parseWindowIDNumber(state.ID)
		if !ok {
			continue
		}
		canonical := fmt.Sprintf("@%d", num)
		if _, dup := seen[canonical]; dup {
			continue
		}
		seen[canonical] = struct{}{}
		assigned[i] = canonical
		if num > maxID {
			maxID = num
		}
	}
	return assigned, maxID
}

// nullableWindowID distinguishes an omitted JSON field from an explicit null
// (meaning "end of partition") and a string window ID.
type nullableWindowID struct {
	set    bool
	isNull bool
	value  string
}

func windowAnchorID(id string) nullableWindowID {
	return nullableWindowID{set: true, value: id}
}

func windowAnchorEnd() nullableWindowID {
	return nullableWindowID{set: true, isNull: true}
}

func (n nullableWindowID) IsZero() bool {
	return !n.set
}

func (n *nullableWindowID) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	n.set = true
	if bytes.Equal(trimmed, []byte("null")) {
		n.isNull = true
		n.value = ""
		return nil
	}
	var value string
	if err := json.Unmarshal(trimmed, &value); err != nil {
		return err
	}
	n.isNull = false
	n.value = value
	return nil
}

func (n nullableWindowID) MarshalJSON() ([]byte, error) {
	if !n.set || n.isNull {
		return []byte("null"), nil
	}
	return json.Marshal(n.value)
}

func (s *muxServer) serverIDLocked() string {
	return s.serverID
}

func (s *muxServer) orderRevisionLocked() uint64 {
	return s.orderRevision
}

func (s *muxServer) stateRevisionLocked() uint64 {
	return s.stateRevision
}

func (s *muxServer) bumpStateRevisionLocked() uint64 {
	s.stateRevision++
	return s.stateRevision
}

func (s *muxServer) bumpOrderRevisionLocked() uint64 {
	s.orderRevision++
	s.bumpStateRevisionLocked()
	return s.orderRevision
}

// normalizeWindowPartitionLocked enforces the canonical partition invariant:
// all open pinned windows precede all open unpinned windows, preserving
// relative order within each group, followed by contiguous 0..N-1 reindexing.
func (s *muxServer) normalizeWindowPartitionLocked() {
	if len(s.windows) == 0 {
		return
	}
	s.windows = s.partitionedWindowsLocked(nil)
	s.reindexWindowsLocked()
}

// partitionedWindowsLocked returns the open pinned windows, the open unpinned
// ones and the closed ones, each group in its present order. A boundary window
// goes between the pinned and the unpinned.
func (s *muxServer) partitionedWindowsLocked(boundary *muxWindow) []*muxWindow {
	rank := func(window *muxWindow) int {
		switch {
		case window == boundary:
			return 1
		case window.closed:
			return 3
		case window.pinned:
			return 0
		default:
			return 2
		}
	}
	windows := slices.Clone(s.windows)
	slices.SortStableFunc(windows, func(a, b *muxWindow) int { return rank(a) - rank(b) })
	return windows
}

func (s *muxServer) handlePinWindowRequest(client *controlClient, request controlMessage) {
	windowID := strings.TrimSpace(request.WindowID)
	if windowID == "" {
		client.sendError(request, errors.New("missing window id"))
		return
	}
	if request.Pinned == nil {
		client.sendError(request, errors.New("missing pinned state"))
		return
	}
	desiredPinned := *request.Pinned

	s.mu.Lock()
	defer s.mu.Unlock()

	target := s.windowByIDLocked(windowID)
	if target == nil || target.closed || target.closing {
		client.sendError(request, fmt.Errorf("window %q not found", windowID))
		return
	}
	if target.pinned == desiredPinned {
		serverID := s.serverIDLocked()
		rev := s.orderRevisionLocked()
		stateRev := s.stateRevisionLocked()
		snaps := s.snapshotsLocked()
		client.send(controlResponse{
			ID:            request.ID,
			Type:          "window_pinned",
			Status:        "ok",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: rev,
			StateRevision: stateRev,
			Windows:       snaps,
		})
		return
	}

	target.pinned = desiredPinned
	// Pinning puts the window at the end of the pinned block; unpinning puts
	// it at the start of the unpinned block. Both are the partition boundary.
	s.windows = s.partitionedWindowsLocked(target)
	s.reindexWindowsLocked()
	serverID := s.serverIDLocked()
	rev := s.bumpOrderRevisionLocked()
	stateRev := s.stateRevisionLocked()
	snaps := s.snapshotsLocked()
	s.broadcastLocked(controlResponse{
		Type:             "window_list",
		Session:          s.session,
		ServerID:         serverID,
		OrderRevision:    rev,
		StateRevision:    stateRev,
		AppliedRequestID: request.ID,
		Windows:          snaps,
	})
	client.send(controlResponse{
		ID:            request.ID,
		Type:          "window_pinned",
		Status:        "ok",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: rev,
		StateRevision: stateRev,
		Windows:       snaps,
	})
}

func (s *muxServer) handleMoveWindowRequest(client *controlClient, request controlMessage) {
	windowID := strings.TrimSpace(request.WindowID)
	if windowID == "" {
		client.sendError(request, errors.New("missing window id"))
		return
	}
	if request.Pinned == nil {
		client.sendError(request, errors.New("missing pinned state"))
		return
	}
	if !request.BeforeWindowID.set {
		client.sendError(request, errors.New("missing target position"))
		return
	}
	anchorID := ""
	if !request.BeforeWindowID.isNull {
		anchorID = strings.TrimSpace(request.BeforeWindowID.value)
		if anchorID == "" {
			client.sendError(request, errors.New("missing destination window id"))
			return
		}
	}
	expectedPinned := *request.Pinned

	s.mu.Lock()
	defer s.mu.Unlock()

	source := s.windowByIDLocked(windowID)
	if source == nil || source.closed || source.closing {
		client.sendError(request, fmt.Errorf("window %q not found", windowID))
		return
	}
	if source.pinned != expectedPinned {
		client.sendError(request, errors.New("window pin state changed"))
		return
	}
	if !request.BeforeWindowID.isNull && anchorID == source.id {
		serverID := s.serverIDLocked()
		rev := s.orderRevisionLocked()
		stateRev := s.stateRevisionLocked()
		snaps := s.snapshotsLocked()
		client.send(controlResponse{
			ID:            request.ID,
			Type:          "window_moved",
			Status:        "ok",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: rev,
			StateRevision: stateRev,
			Windows:       snaps,
		})
		return
	}
	var anchor *muxWindow
	if !request.BeforeWindowID.isNull {
		anchor = s.windowByIDLocked(anchorID)
		if anchor == nil || anchor.closed || anchor.closing {
			client.sendError(request, fmt.Errorf("destination window %q not found", anchorID))
			return
		}
		if anchor.pinned != expectedPinned {
			client.sendError(request, errors.New("destination window pin state changed"))
			return
		}
	}

	next := slices.DeleteFunc(s.partitionedWindowsLocked(nil), func(window *muxWindow) bool { return window == source })
	position := slices.IndexFunc(next, func(window *muxWindow) bool {
		if anchor != nil {
			return window == anchor
		}
		// The end of source's group.
		return window.closed || expectedPinned && !window.pinned
	})
	if position < 0 {
		position = len(next)
	}
	next = slices.Insert(next, position, source)
	openWindows := func(windows []*muxWindow) []*muxWindow {
		return slices.DeleteFunc(slices.Clone(windows), func(window *muxWindow) bool { return window.closed })
	}
	if slices.Equal(openWindows(s.windows), openWindows(next)) {
		serverID := s.serverIDLocked()
		rev := s.orderRevisionLocked()
		stateRev := s.stateRevisionLocked()
		snaps := s.snapshotsLocked()
		client.send(controlResponse{
			ID:            request.ID,
			Type:          "window_moved",
			Status:        "ok",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: rev,
			StateRevision: stateRev,
			Windows:       snaps,
		})
		return
	}

	s.windows = next
	s.reindexWindowsLocked()
	serverID := s.serverIDLocked()
	rev := s.bumpOrderRevisionLocked()
	stateRev := s.stateRevisionLocked()
	snaps := s.snapshotsLocked()
	s.broadcastLocked(controlResponse{
		Type:             "window_list",
		Session:          s.session,
		ServerID:         serverID,
		OrderRevision:    rev,
		StateRevision:    stateRev,
		AppliedRequestID: request.ID,
		Windows:          snaps,
	})
	client.send(controlResponse{
		ID:            request.ID,
		Type:          "window_moved",
		Status:        "ok",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: rev,
		StateRevision: stateRev,
		Windows:       snaps,
	})
}
