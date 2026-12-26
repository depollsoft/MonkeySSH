package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"net"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"
)

func boolPtr(value bool) *bool {
	return &value
}

func newWindowLayoutTestServer(t *testing.T, count int) *muxServer {
	t.Helper()
	server := newMuxServer("layout-" + t.Name())
	now := time.Now()
	for i := 0; i < count; i++ {
		id := "@" + string(rune('1'+i))
		server.windows = append(server.windows, &muxWindow{
			id:           id,
			index:        i,
			name:         "win-" + string(rune('a'+i)),
			pty:          &recordingPty{},
			lastActivity: now,
		})
	}
	if count > 0 {
		server.activeID = server.windows[0].id
	}
	if count > 1 {
		server.lastActiveID = server.windows[1].id
	}
	server.nextID = count
	return server
}

type layoutControlPeer struct {
	t      *testing.T
	conn   net.Conn
	reader *bufio.Reader
	enc    *json.Encoder
}

func connectLayoutControlPeer(t *testing.T, server *muxServer) (*layoutControlPeer, controlResponse, controlResponse) {
	t.Helper()
	clientConn, serverConn := net.Pipe()
	go server.handleControl(serverConn, bufio.NewReader(serverConn))
	t.Cleanup(func() {
		_ = clientConn.Close()
		_ = serverConn.Close()
	})
	peer := &layoutControlPeer{
		t:      t,
		conn:   clientConn,
		reader: bufio.NewReaderSize(clientConn, 64*1024),
		enc:    json.NewEncoder(clientConn),
	}
	hello := peer.readNext()
	initial := peer.readNext()
	return peer, hello, initial
}

func (p *layoutControlPeer) sendRaw(raw string) {
	p.t.Helper()
	if _, err := p.conn.Write([]byte(raw + "\n")); err != nil {
		p.t.Fatalf("write raw control frame: %v", err)
	}
}

func (p *layoutControlPeer) send(msg controlMessage) {
	p.t.Helper()
	if err := p.enc.Encode(msg); err != nil {
		p.t.Fatalf("encode control frame: %v", err)
	}
}

func (p *layoutControlPeer) readNext() controlResponse {
	p.t.Helper()
	_ = p.conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	line, err := p.reader.ReadBytes('\n')
	if err != nil {
		p.t.Fatalf("read control frame failed: %v", err)
	}
	var resp controlResponse
	if err := json.Unmarshal(bytes.TrimSpace(line), &resp); err != nil {
		p.t.Fatalf("unmarshal control response %q: %v", string(line), err)
	}
	return resp
}

func (p *layoutControlPeer) expectNoFrame(wait time.Duration) {
	p.t.Helper()
	_ = p.conn.SetReadDeadline(time.Now().Add(wait))
	line, err := p.reader.ReadBytes('\n')
	if err == nil {
		p.t.Fatalf("unexpected frame: %s", string(line))
	}
	var netErr net.Error
	if !errors.As(err, &netErr) || !netErr.Timeout() {
		p.t.Fatalf("unexpected read error while expecting silence: %v", err)
	}
}

func windowIDsAndPins(snaps []windowSnapshot) ([]string, []bool, []int) {
	ids := make([]string, len(snaps))
	pins := make([]bool, len(snaps))
	indices := make([]int, len(snaps))
	for i, w := range snaps {
		ids[i] = w.ID
		pins[i] = w.Pinned
		indices[i] = w.Index
	}
	return ids, pins, indices
}

func TestWindowLayoutCapabilityAdvertised(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 2)
	_, hello, initial := connectLayoutControlPeer(t, server)
	if !slices.Contains(hello.Capabilities, windowLayoutCapability) {
		t.Fatalf("hello capabilities = %v, want %q", hello.Capabilities, windowLayoutCapability)
	}
	if hello.OrderRevision != 1 {
		t.Fatalf("hello orderRevision = %d, want 1", hello.OrderRevision)
	}
	if initial.Type != "window_list" || initial.OrderRevision != 1 {
		t.Fatalf("initial frame = (%q, rev=%d), want (window_list, rev=1)", initial.Type, initial.OrderRevision)
	}
}

func TestWindowLayoutPinAndUnpinSemantics(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 4) // @1, @2, @3, @4; active=@1, lastActive=@2
	peer, _, _ := connectLayoutControlPeer(t, server)
	watcher, _, _ := connectLayoutControlPeer(t, server)

	// Pin @3 -> moves to end of pinned (index 0): [@3(p), @1, @2, @4]
	peer.send(controlMessage{
		ID:       "r1",
		Type:     "pin_window",
		WindowID: "@3",
		Pinned:   boolPtr(true),
	})
	broadcast := peer.readNext()
	reply := peer.readNext()
	watchBroadcast := watcher.readNext()

	if broadcast.Type != "window_list" || broadcast.AppliedRequestID != "r1" || broadcast.OrderRevision != 2 {
		t.Fatalf("broadcast = %+v, want window_list appliedRequestId=r1 rev=2", broadcast)
	}
	if reply.Type != "window_pinned" || reply.ID != "r1" || reply.Status != "ok" || reply.OrderRevision != 2 {
		t.Fatalf("reply = %+v, want window_pinned id=r1 rev=2", reply)
	}
	if watchBroadcast.Type != "window_list" || watchBroadcast.OrderRevision != 2 {
		t.Fatalf("watcher broadcast = %+v", watchBroadcast)
	}
	ids, pins, indices := windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@3", "@1", "@2", "@4"}) {
		t.Fatalf("ids = %v, want [@3 @1 @2 @4]", ids)
	}
	if !slices.Equal(pins, []bool{true, false, false, false}) {
		t.Fatalf("pins = %v", pins)
	}
	if !slices.Equal(indices, []int{0, 1, 2, 3}) {
		t.Fatalf("indices = %v", indices)
	}
	if server.activeID != "@1" || server.lastActiveID != "@2" {
		t.Fatalf("active=%q lastActive=%q, want @1/@2 unchanged", server.activeID, server.lastActiveID)
	}

	// Pin @4 -> appends to pinned group after @3: [@3(p), @4(p), @1, @2]
	peer.send(controlMessage{
		ID:       "r2",
		Type:     "pin_window",
		WindowID: "@4",
		Pinned:   boolPtr(true),
	})
	_ = peer.readNext() // broadcast
	reply = peer.readNext()
	_ = watcher.readNext()
	ids, pins, _ = windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@3", "@4", "@1", "@2"}) || !slices.Equal(pins, []bool{true, true, false, false}) {
		t.Fatalf("after pinning @4: ids=%v pins=%v", ids, pins)
	}
	if reply.OrderRevision != 3 {
		t.Fatalf("rev = %d, want 3", reply.OrderRevision)
	}

	// Idempotent pin @3 again -> no reposition, no revision bump, no broadcast!
	peer.send(controlMessage{
		ID:       "r3",
		Type:     "pin_window",
		WindowID: "@3",
		Pinned:   boolPtr(true),
	})
	reply = peer.readNext()
	if reply.Type != "window_pinned" || reply.ID != "r3" || reply.OrderRevision != 3 {
		t.Fatalf("idempotent pin reply = %+v, want rev=3 without broadcast", reply)
	}
	ids, _, _ = windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@3", "@4", "@1", "@2"}) {
		t.Fatalf("idempotent pin moved @3: %v", ids)
	}
	watcher.expectNoFrame(40 * time.Millisecond)

	// Unpin @3 -> inserts at start of unpinned group: [@4(p), @3, @1, @2]
	peer.send(controlMessage{
		ID:       "r4",
		Type:     "pin_window",
		WindowID: "@3",
		Pinned:   boolPtr(false),
	})
	broadcast = peer.readNext()
	reply = peer.readNext()
	_ = watcher.readNext()
	if broadcast.Type != "window_list" || broadcast.OrderRevision != 4 || reply.OrderRevision != 4 {
		t.Fatalf("unpin broadcast/reply rev = %d/%d, want 4", broadcast.OrderRevision, reply.OrderRevision)
	}
	ids, pins, _ = windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@4", "@3", "@1", "@2"}) || !slices.Equal(pins, []bool{true, false, false, false}) {
		t.Fatalf("after unpinning @3: ids=%v pins=%v", ids, pins)
	}
}

func TestWindowLayoutMoveSemanticsAndValidation(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 4) // @1, @2, @3, @4
	server.windows[0].pinned = true
	server.windows[1].pinned = true
	peer, _, _ := connectLayoutControlPeer(t, server)
	watcher, _, _ := connectLayoutControlPeer(t, server)

	// Move @2 before @1 within pinned group: [@2(p), @1(p), @3, @4]
	peer.send(controlMessage{
		ID:             "m1",
		Type:           "move_window",
		WindowID:       "@2",
		Pinned:         boolPtr(true),
		BeforeWindowID: windowAnchorID("@1"),
	})
	b := peer.readNext()
	reply := peer.readNext()
	_ = watcher.readNext()
	if b.Type != "window_list" || b.AppliedRequestID != "m1" || reply.Type != "window_moved" || reply.OrderRevision != 2 {
		t.Fatalf("move m1: broadcast=%+v reply=%+v", b, reply)
	}
	ids, pins, indices := windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@2", "@1", "@3", "@4"}) ||
		!slices.Equal(pins, []bool{true, true, false, false}) ||
		!slices.Equal(indices, []int{0, 1, 2, 3}) {
		t.Fatalf("after m1: ids=%v pins=%v indices=%v", ids, pins, indices)
	}

	// Move @2 to end of pinned group (explicit null): [@1(p), @2(p), @3, @4]
	peer.sendRaw(`{"id":"m2","type":"move_window","windowId":"@2","pinned":true,"beforeWindowId":null}`)
	_ = peer.readNext()
	reply = peer.readNext()
	_ = watcher.readNext()
	ids, _, _ = windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@1", "@2", "@3", "@4"}) || reply.OrderRevision != 3 {
		t.Fatalf("after m2: ids=%v rev=%d", ids, reply.OrderRevision)
	}

	// Move @3 to end of unpinned group (null): [@1(p), @2(p), @4, @3]
	peer.send(controlMessage{
		ID:             "m3",
		Type:           "move_window",
		WindowID:       "@3",
		Pinned:         boolPtr(false),
		BeforeWindowID: windowAnchorEnd(),
	})
	_ = peer.readNext()
	reply = peer.readNext()
	_ = watcher.readNext()
	ids, _, _ = windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@1", "@2", "@4", "@3"}) || reply.OrderRevision != 4 {
		t.Fatalf("after m3: ids=%v rev=%d", ids, reply.OrderRevision)
	}

	// Already in place (move @3 to end again) -> no-op, no broadcast, no rev bump.
	peer.send(controlMessage{
		ID:             "m4",
		Type:           "move_window",
		WindowID:       "@3",
		Pinned:         boolPtr(false),
		BeforeWindowID: windowAnchorEnd(),
	})
	reply = peer.readNext()
	if reply.Type != "window_moved" || reply.ID != "m4" || reply.OrderRevision != 4 {
		t.Fatalf("no-op move reply = %+v, want rev=4", reply)
	}
	watcher.expectNoFrame(40 * time.Millisecond)

	// Self-anchor -> no-op, no broadcast.
	peer.send(controlMessage{
		ID:             "m5",
		Type:           "move_window",
		WindowID:       "@1",
		Pinned:         boolPtr(true),
		BeforeWindowID: windowAnchorID("@1"),
	})
	reply = peer.readNext()
	if reply.Type != "window_moved" || reply.ID != "m5" || reply.OrderRevision != 4 {
		t.Fatalf("self-anchor reply = %+v", reply)
	}

	// Validation errors:
	errorCases := []struct {
		name string
		raw  string
	}{
		{"pin missing bool", `{"id":"e1","type":"pin_window","windowId":"@1"}`},
		{"pin missing windowId", `{"id":"e2","type":"pin_window","pinned":true}`},
		{"pin unknown window", `{"id":"e3","type":"pin_window","windowId":"@99","pinned":true}`},
		{"move omitted beforeWindowId", `{"id":"e4","type":"move_window","windowId":"@1","pinned":true}`},
		{"move empty beforeWindowId", `{"id":"e5","type":"move_window","windowId":"@1","pinned":true,"beforeWindowId":""}`},
		{"move missing pinned", `{"id":"e6","type":"move_window","windowId":"@1","beforeWindowId":null}`},
		{"move source partition mismatch", `{"id":"e7","type":"move_window","windowId":"@1","pinned":false,"beforeWindowId":null}`},
		{"move cross-partition anchor", `{"id":"e8","type":"move_window","windowId":"@1","pinned":true,"beforeWindowId":"@4"}`},
		{"move unknown anchor", `{"id":"e9","type":"move_window","windowId":"@1","pinned":true,"beforeWindowId":"@99"}`},
		{"move unknown source", `{"id":"e10","type":"move_window","windowId":"@99","pinned":true,"beforeWindowId":null}`},
	}
	for _, tc := range errorCases {
		peer.sendRaw(tc.raw)
		resp := peer.readNext()
		if resp.Status != "error" || resp.Error == "" {
			t.Fatalf("%s: got %+v, want error", tc.name, resp)
		}
	}
	// Closing window cannot be pinned or moved.
	server.mu.Lock()
	server.windows[3].closing = true
	server.mu.Unlock()
	peer.sendRaw(`{"id":"e11","type":"pin_window","windowId":"@3","pinned":true}`)
	if resp := peer.readNext(); resp.Status != "error" {
		t.Fatalf("closing window pin = %+v, want error", resp)
	}
}

func TestWindowLayoutNavigationFollowsReorderedWindows(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 3) // @1, @2, @3; active=@1
	peer, _, _ := connectLayoutControlPeer(t, server)

	// Pin @3 -> [@3(0), @1(1), @2(2)], active is still @1.
	peer.send(controlMessage{
		ID:       "p1",
		Type:     "pin_window",
		WindowID: "@3",
		Pinned:   boolPtr(true),
	})
	_ = peer.readNext()
	_ = peer.readNext()

	if got := server.windowIDForIndex(0); got != "@3" {
		t.Fatalf("windowIDForIndex(0) = %q, want @3", got)
	}
	if err := server.selectRelativeWindow(1); err != nil {
		t.Fatalf("selectRelativeWindow(1): %v", err)
	}
	if server.activeID != "@2" {
		t.Fatalf("active after next from @1 = %q, want @2", server.activeID)
	}
	if err := server.selectRelativeWindow(1); err != nil {
		t.Fatalf("selectRelativeWindow(1) wrap: %v", err)
	}
	if server.activeID != "@3" {
		t.Fatalf("active after wrap = %q, want @3", server.activeID)
	}
	if err := server.selectWindowByIndex(1); err != nil {
		t.Fatalf("selectWindowByIndex(1): %v", err)
	}
	if server.activeID != "@1" {
		t.Fatalf("active after index 1 = %q, want @1", server.activeID)
	}
}

func TestWindowLayoutRestorePreservesPinsAndPartitions(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 3)
	server.windows[0].pinned = true
	server.windows[0].name = "pinned-shell"
	server.windows[1].nativeAcpBridgeID = "bridge-1"
	server.windows[1].nativeAcpProviderID = "copilot-cli"
	server.windows[1].pinned = true
	server.windows[2].pinned = false

	restore := server.restoreSnapshot()
	if len(restore.Windows) != 3 {
		t.Fatalf("restore windows = %d, want 3", len(restore.Windows))
	}
	if !restore.Windows[0].Pinned || !restore.Windows[1].Pinned || restore.Windows[2].Pinned {
		t.Fatalf("restore pins = [%v %v %v], want [true true false]",
			restore.Windows[0].Pinned, restore.Windows[1].Pinned, restore.Windows[2].Pinned)
	}

	// Verify createWindowOptionsForRestore carries pinned for both shell and ACP.
	acpOpts := createWindowOptionsForRestore(restore.Windows[1], false)
	if !acpOpts.pinned {
		t.Fatal("native ACP restore options lost pinned=true")
	}
	shellOpts := createWindowOptionsForRestore(restore.Windows[0], false)
	if !shellOpts.pinned {
		t.Fatal("shell restore options lost pinned=true")
	}

	// Verify restoreFromWindowSnapshots carries pinned.
	fromSnaps := restoreFromWindowSnapshots(server.snapshots())
	if !fromSnaps.Windows[0].Pinned || !fromSnaps.Windows[1].Pinned || fromSnaps.Windows[2].Pinned {
		t.Fatalf("restoreFromWindowSnapshots pins = [%v %v %v]",
			fromSnaps.Windows[0].Pinned, fromSnaps.Windows[1].Pinned, fromSnaps.Windows[2].Pinned)
	}

	// Verify normalizeWindowPartitionLocked stably partitions mixed input.
	mixed := newMuxServer("mixed-partition")
	mixed.windows = []*muxWindow{
		{id: "@1", index: 0, pinned: false},
		{id: "@2", index: 1, pinned: true},
		{id: "@3", index: 2, pinned: false},
		{id: "@4", index: 3, pinned: true},
	}
	mixed.normalizeWindowPartitionLocked()
	ids, pins, indices := windowIDsAndPins(mixed.snapshotsLocked())
	if !slices.Equal(ids, []string{"@2", "@4", "@1", "@3"}) ||
		!slices.Equal(pins, []bool{true, true, false, false}) ||
		!slices.Equal(indices, []int{0, 1, 2, 3}) {
		t.Fatalf("normalized mixed = ids:%v pins:%v indices:%v", ids, pins, indices)
	}

	// Legacy restore JSON without "pinned" defaults to pinned=false.
	var legacy restoreWindowState
	if err := json.Unmarshal([]byte(`{"id":"@9","index":0,"name":"legacy"}`), &legacy); err != nil {
		t.Fatalf("unmarshal legacy restoreWindowState: %v", err)
	}
	if legacy.Pinned {
		t.Fatal("legacy restoreWindowState without pinned field should default false")
	}
}

func TestWindowLayoutSingleWindowPinAndAllPinnedCreate(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 1) // @1 only, active=@1
	peer, _, _ := connectLayoutControlPeer(t, server)

	// Pin single window -> stays at index 0, active unchanged, rev bumps.
	peer.send(controlMessage{
		ID:       "s1",
		Type:     "pin_window",
		WindowID: "@1",
		Pinned:   boolPtr(true),
	})
	b := peer.readNext()
	reply := peer.readNext()
	if b.Type != "window_list" || b.OrderRevision != 2 || reply.OrderRevision != 2 {
		t.Fatalf("single pin: broadcast=%+v reply=%+v", b, reply)
	}
	ids, pins, indices := windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@1"}) || !slices.Equal(pins, []bool{true}) || !slices.Equal(indices, []int{0}) {
		t.Fatalf("single pin result: ids=%v pins=%v indices=%v", ids, pins, indices)
	}
	if server.activeID != "@1" {
		t.Fatalf("activeID = %q, want @1", server.activeID)
	}

	// When all existing windows are pinned, a newly added unpinned window
	// appends after the pinned partition.
	server.mu.Lock()
	server.nextID++
	server.windows = append(server.windows, &muxWindow{
		id:           "@2",
		index:        len(server.windows),
		pinned:       false,
		name:         "fresh",
		pty:          &recordingPty{},
		lastActivity: time.Now(),
	})
	server.normalizeWindowPartitionLocked()
	rev := server.bumpOrderRevisionLocked()
	snaps := server.snapshotsLocked()
	server.mu.Unlock()

	if rev != 3 {
		t.Fatalf("rev = %d, want 3", rev)
	}
	ids, pins, indices = windowIDsAndPins(snaps)
	if !slices.Equal(ids, []string{"@1", "@2"}) ||
		!slices.Equal(pins, []bool{true, false}) ||
		!slices.Equal(indices, []int{0, 1}) {
		t.Fatalf("after unpinned append: ids=%v pins=%v indices=%v", ids, pins, indices)
	}

	// Unpin @1 -> stays ahead of @2 (start of unpinned group).
	peer.send(controlMessage{
		ID:       "s2",
		Type:     "pin_window",
		WindowID: "@1",
		Pinned:   boolPtr(false),
	})
	_ = peer.readNext()
	reply = peer.readNext()
	ids, pins, indices = windowIDsAndPins(reply.Windows)
	if !slices.Equal(ids, []string{"@1", "@2"}) ||
		!slices.Equal(pins, []bool{false, false}) ||
		!slices.Equal(indices, []int{0, 1}) {
		t.Fatalf("after unpinning @1: ids=%v pins=%v indices=%v", ids, pins, indices)
	}
}

func TestWindowLayoutConcurrentMutationsRaceSafe(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 4)
	peer1, _, _ := connectLayoutControlPeer(t, server)
	peer2, _, _ := connectLayoutControlPeer(t, server)

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 15; i++ {
			peer1.send(controlMessage{
				ID:       "p1-" + string(rune('a'+i)),
				Type:     "pin_window",
				WindowID: "@2",
				Pinned:   boolPtr(i%2 == 0),
			})
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 15; i++ {
			peer2.send(controlMessage{
				ID:             "p2-" + string(rune('a'+i)),
				Type:           "move_window",
				WindowID:       "@4",
				Pinned:         boolPtr(false),
				BeforeWindowID: windowAnchorID("@3"),
			})
		}
	}()
	wg.Wait()

	// Drain until both peers answer a ping, confirming all commands settled.
	peer1.send(controlMessage{ID: "done1", Type: "ping"})
	for {
		if resp := peer1.readNext(); resp.ID == "done1" {
			break
		}
	}
	peer2.send(controlMessage{ID: "done2", Type: "ping"})
	for {
		if resp := peer2.readNext(); resp.ID == "done2" {
			break
		}
	}

	server.mu.Lock()
	snaps := server.snapshotsLocked()
	rev := server.orderRevisionLocked()
	server.mu.Unlock()
	if len(snaps) != 4 || rev < 2 {
		t.Fatalf("final snaps=%d rev=%d", len(snaps), rev)
	}
	seenUnpinned := false
	for i, w := range snaps {
		if w.Index != i {
			t.Fatalf("non-contiguous index at %d: %+v", i, w)
		}
		if !w.Pinned {
			seenUnpinned = true
		} else if seenUnpinned {
			t.Fatalf("partition violated after concurrent mutations: %+v", snaps)
		}
	}
}

func TestWindowLayoutReserveRestoreWindowIDs(t *testing.T) {
	restore := []restoreWindowState{
		{ID: "@5", Name: "pinned-five", Pinned: true},
		{ID: "@2", Name: "unpinned-two"},
		{ID: "@2", Name: "duplicate-two"},
		{ID: "", Name: "missing"},
		{ID: "bad", Name: "invalid"},
		{ID: "@01", Name: "leading-zero"},
	}
	assigned, maxID := reserveRestoreWindowIDs(restore)
	if maxID != 5 {
		t.Fatalf("expected maxID=5, got %d", maxID)
	}
	want := []string{"@5", "@2", "", "", "", ""}
	for i := range want {
		if assigned[i] != want[i] {
			t.Fatalf("assigned[%d] = %q, want %q", i, assigned[i], want[i])
		}
	}
}

func TestWindowLayoutRestorePreservesWindowIDsWhenReordered(t *testing.T) {
	server := newMuxServerWithSize("restore-ids", 80, 24)
	defer server.close()

	restore := &serverRestore{
		SchemaVersion: restoreSchemaVersion,
		Windows: []restoreWindowState{
			{ID: "@3", Name: "pinned-three", Pinned: true},
			{ID: "@1", Name: "first-shell", Pinned: false, Active: true},
			{ID: "@3", Name: "dup-id", Pinned: false},
			{ID: "", Name: "missing-id", Pinned: false},
		},
	}
	if err := server.restoreOrCreateInitialWindow(restore, createWindowOptions{name: "fallback"}); err != nil {
		t.Fatalf("restoreOrCreateInitialWindow: %v", err)
	}

	server.mu.Lock()
	snaps := server.snapshotsLocked()
	nextID := server.nextID
	activeID := server.activeID
	server.mu.Unlock()

	if len(snaps) != 4 {
		t.Fatalf("expected 4 restored windows, got %d", len(snaps))
	}
	if snaps[0].ID != "@3" || !snaps[0].Pinned || snaps[0].Index != 0 {
		t.Fatalf("expected @3 pinned at index 0, got %+v", snaps[0])
	}
	if snaps[1].ID != "@1" || snaps[1].Pinned || snaps[1].Index != 1 {
		t.Fatalf("expected @1 unpinned at index 1, got %+v", snaps[1])
	}
	if snaps[2].ID != "@4" || snaps[3].ID != "@5" {
		t.Fatalf("expected fresh IDs @4 and @5 for duplicate/missing entries, got %q and %q", snaps[2].ID, snaps[3].ID)
	}
	if activeID != "@1" {
		t.Fatalf("expected restored active window @1, got %q", activeID)
	}
	if nextID < 5 {
		t.Fatalf("expected nextID >= 5, got %d", nextID)
	}
}

func TestWindowLayoutServerIDAndStateRevision(t *testing.T) {
	server := newWindowLayoutTestServer(t, 2)
	peer, hello, initialList := connectLayoutControlPeer(t, server)

	if hello.Type != "hello" {
		t.Fatalf("expected hello, got %+v", hello)
	}
	if hello.ServerID == "" {
		t.Fatalf("expected non-empty serverId on hello")
	}
	if hello.StateRevision == 0 || hello.OrderRevision == 0 {
		t.Fatalf("expected positive revisions on hello, got order=%d state=%d", hello.OrderRevision, hello.StateRevision)
	}
	if initialList.Type != "window_list" || initialList.ServerID != hello.ServerID {
		t.Fatalf("expected initial window_list with matching serverId, got %+v", initialList)
	}

	peer.send(controlMessage{ID: "list-1", Type: "list_windows"})
	listResp := peer.readNext()
	if listResp.ID != "list-1" || listResp.ServerID != hello.ServerID {
		t.Fatalf("expected list_windows with serverId %q, got %+v", hello.ServerID, listResp)
	}
	beforeOrder := listResp.OrderRevision
	beforeState := listResp.StateRevision

	if err := server.selectWindowWithoutReplay("@2"); err != nil {
		t.Fatalf("selectWindowWithoutReplay: %v", err)
	}
	activeChanged := peer.readNext()
	if activeChanged.Type != "active_window_changed" {
		t.Fatalf("expected active_window_changed, got %+v", activeChanged)
	}
	if activeChanged.ServerID != hello.ServerID {
		t.Fatalf("expected serverId %q, got %q", hello.ServerID, activeChanged.ServerID)
	}
	if activeChanged.OrderRevision != beforeOrder {
		t.Fatalf("selectWindow should not bump orderRevision: got %d want %d", activeChanged.OrderRevision, beforeOrder)
	}
	if activeChanged.StateRevision <= beforeState {
		t.Fatalf("selectWindow should bump stateRevision: got %d want > %d", activeChanged.StateRevision, beforeState)
	}
}

func TestListWindowsAdvancesStateRevisionWhenMetadataChanges(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 1)
	peer, hello, initialList := connectLayoutControlPeer(t, server)
	beforeState := initialList.StateRevision

	sessionPath := filepath.Join(t.TempDir(), "session.jsonl")
	appendPiTitleTestRecords(t, sessionPath,
		piTitleTestHeader,
		`{"type":"message","message":{"role":"user","content":"Fresh session title"}}`+"\n",
	)

	server.mu.Lock()
	window := server.windows[0]
	window.agentTool = "pi"
	window.agentToolConfirmed = true
	window.agentSessionID = "01a0f9cd-03d9-75cd-9ffa-8b89ede923c4"
	window.agentSessionPath = sessionPath
	window.lastProcessMetadataRefresh = time.Time{}
	server.mu.Unlock()

	peer.send(controlMessage{ID: "list-meta", Type: "list_windows"})

	first := peer.readNext()
	second := peer.readNext()
	if first.Type != "window_updated" || first.Window == nil {
		t.Fatalf("expected window_updated broadcast before window_list, got %+v", first)
	}
	if first.StateRevision <= beforeState {
		t.Fatalf("window_updated should bump stateRevision: got %d want > %d", first.StateRevision, beforeState)
	}
	if first.Window.AgentSessionTitle != "Fresh session title" {
		t.Fatalf("window_updated title = %q, want %q", first.Window.AgentSessionTitle, "Fresh session title")
	}
	if second.Type != "window_list" || second.ID != "list-meta" {
		t.Fatalf("expected list_windows reply second, got %+v", second)
	}
	if second.ServerID != hello.ServerID || second.StateRevision != first.StateRevision {
		t.Fatalf("list_windows reply = %+v, want serverId=%q stateRevision=%d", second, hello.ServerID, first.StateRevision)
	}
	if len(second.Windows) != 1 || second.Windows[0].AgentSessionTitle != "Fresh session title" {
		t.Fatalf("list_windows windows = %+v, want updated title", second.Windows)
	}
}

func TestCachedListWindowsAnswersBeforeRefreshingMetadata(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 2)
	peer, hello, initialList := connectLayoutControlPeer(t, server)

	sessionPath := filepath.Join(t.TempDir(), "session.jsonl")
	appendPiTitleTestRecords(t, sessionPath,
		piTitleTestHeader,
		`{"type":"message","message":{"role":"user","content":"Fresh session title"}}`+"\n",
	)
	server.mu.Lock()
	window := server.windows[0]
	window.agentTool = "pi"
	window.agentToolConfirmed = true
	window.agentSessionID = "01a0f9cd-03d9-75cd-9ffa-8b89ede923c4"
	window.agentSessionPath = sessionPath
	window.privateModes = map[string]bool{"2004": true}
	window.lastProcessMetadataRefresh = time.Time{}
	server.mu.Unlock()

	peer.send(controlMessage{ID: "list-cached", Type: "list_windows", Cached: true})

	list := peer.readNext()
	if list.Type != "window_list" || list.ID != "list-cached" || list.ServerID != hello.ServerID ||
		list.StateRevision != initialList.StateRevision || len(list.Windows) != 2 {
		t.Fatalf("expected the known window list first, got %+v", list)
	}
	if list.Windows[0].AgentSessionTitle != "" {
		t.Fatalf("title = %q, want the reply before the refresh", list.Windows[0].AgentSessionTitle)
	}
	// A paste reads this mode from the reply, so it must be the live one.
	if !list.Windows[0].TerminalBracketedPaste {
		t.Fatal("cached list missed the window's bracketed paste mode")
	}
	updated := peer.readNext()
	if updated.Type != "window_updated" || updated.Window == nil ||
		updated.Window.AgentSessionTitle != "Fresh session title" ||
		updated.StateRevision <= list.StateRevision {
		t.Fatalf("expected the refresh to follow as window_updated, got %+v", updated)
	}
}

// The app reads directories from this list to decide whether a git worktree is
// still in use before it offers to remove it, so they must not wait for the
// refresh.
func TestCachedListWindowsReportsADirectoryChangeJustBefore(t *testing.T) {
	t.Parallel()
	server := newWindowLayoutTestServer(t, 2)
	peer, _, _ := connectLayoutControlPeer(t, server)
	server.mu.Lock()
	windowID := server.windows[1].id
	server.mu.Unlock()

	for _, uri := range []string{"file:///C:/work/first", "file:///C:/work/first-worktrees/fix"} {
		// Windows and Unix hosts write the same directory differently.
		directory := pathFromOsc7(uri)
		if directory == "" {
			t.Fatalf("no directory in %q", uri)
		}
		server.handleWindowOutput(windowID, []byte("\x1b]7;"+uri+"\x07"))
		peer.send(controlMessage{ID: directory, Type: "list_windows", Cached: true})
		for {
			response := peer.readNext()
			if response.Type != "window_list" || response.ID != directory {
				continue
			}
			if got := response.Windows[1].CurrentPath; got != directory {
				t.Fatalf("currentPath = %q, want %q", got, directory)
			}
			break
		}
	}
}
