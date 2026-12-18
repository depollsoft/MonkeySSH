package main

import (
	"context"
	"errors"
	"os"
	"runtime"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const testClaimBridgeID = "0123456789abcdef0123456789abcdef"

// stubAcpBridgeForSession replaces the lookup of the bridge that runs a
// session for the test.
func stubAcpBridgeForSession(t *testing.T, find func(providerID, sessionID, except string) (acpBridgeInfo, bool)) {
	t.Helper()
	original := acpBridgeForSession
	acpBridgeForSession = find
	t.Cleanup(func() { acpBridgeForSession = original })
}

func TestAcpSessionStartsOfOneSessionWaitForEachOther(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", dir)
	var running atomic.Bool
	stubAcpBridgeForSession(t, func(providerID, sessionID, _ string) (acpBridgeInfo, bool) {
		if !running.Load() || providerID != "test:agent" || sessionID != "s" {
			return acpBridgeInfo{}, false
		}
		return acpBridgeInfo{ID: testClaimBridgeID}, true
	})

	existing, started, err := claimAcpSessionStart(context.Background(), "test:agent", "s", "")
	if err != nil || existing != nil {
		t.Fatalf("first start = %#v, %v, want to go ahead", existing, err)
	}
	// Another session, and the same session ID under another agent, are
	// not held up.
	for _, other := range [][2]string{{"test:agent", "other"}, {"test:other", "s"}} {
		existing, otherStarted, err := claimAcpSessionStart(context.Background(), other[0], other[1], "")
		if err != nil || existing != nil {
			t.Fatalf("start of %v = %#v, %v, want to go ahead", other, existing, err)
		}
		otherStarted()
	}

	second := make(chan *acpBridgeInfo, 1)
	go func() {
		existing, started, err := claimAcpSessionStart(context.Background(), "test:agent", "s", "")
		if err != nil {
			t.Error(err)
		}
		started()
		second <- existing
	}()
	select {
	case <-second:
		t.Fatal("a second start of the session did not wait for the first")
	case <-time.After(100 * time.Millisecond):
	}

	// The first start's bridge answers, and the second is given it.
	running.Store(true)
	started()
	select {
	case existing := <-second:
		if existing == nil || existing.ID != testClaimBridgeID {
			t.Fatalf("second start = %#v, want the first one's bridge", existing)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the second start never finished")
	}

	if runtime.GOOS == "windows" {
		// An open file cannot be removed there.
		return
	}
	lockDir, err := runtimeDirectory()
	if err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(lockDir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.HasSuffix(entry.Name(), ".lock") {
			t.Fatalf("lock file %s was left behind", entry.Name())
		}
	}
}

func TestAcpSessionStartGivesUpOnAStartThatNeverFinishes(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	stubAcpBridgeForSession(t, func(string, string, string) (acpBridgeInfo, bool) {
		return acpBridgeInfo{}, false
	})
	originalWait := acpSessionStartWait
	acpSessionStartWait = 60 * time.Millisecond
	t.Cleanup(func() { acpSessionStartWait = originalWait })

	_, started, err := claimAcpSessionStart(context.Background(), "test:agent", "s", "")
	if err != nil {
		t.Fatal(err)
	}
	defer started()
	if _, _, err := claimAcpSessionStart(context.Background(), "test:agent", "s", ""); !errors.Is(err, errAcpSessionStartBusy) {
		t.Fatalf("second start = %v, want it to give up", err)
	}
}

func TestAcpSessionStartThatNamesNoSessionClaimsNothing(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	stubAcpBridgeForSession(t, func(string, string, string) (acpBridgeInfo, bool) {
		t.Error("looked for a bridge without a session to look for")
		return acpBridgeInfo{}, false
	})
	// A new chat has no session yet: two of them start side by side.
	for range 2 {
		existing, started, err := claimAcpSessionStart(context.Background(), "test:agent", "", "")
		if err != nil || existing != nil {
			t.Fatalf("start = %#v, %v, want to go ahead", existing, err)
		}
		defer started()
	}
}

func TestAcpBridgeRunsSession(t *testing.T) {
	t.Parallel()
	running := acpBridgeInfo{ProviderID: "test:agent", State: "running", SessionID: "s"}
	for name, test := range map[string]struct {
		change func(*acpBridgeInfo)
		want   bool
	}{
		"the session it last set up":       {func(*acpBridgeInfo) {}, true},
		"a session it was started to load": {func(info *acpBridgeInfo) { info.SessionID, info.OpenSessionIDs = "", []string{"s"} }, true},
		"a session a client shows":         {func(info *acpBridgeInfo) { info.SessionID, info.OpenSessionIDs = "fork", []string{"other", "s"} }, true},
		"another session":                  {func(info *acpBridgeInfo) { info.SessionID = "other" }, false},
		"another agent":                    {func(info *acpBridgeInfo) { info.ProviderID = "test:other" }, false},
		"an agent that exited":             {func(info *acpBridgeInfo) { info.State = "exited" }, false},
		"a bridge that was stopped":        {func(info *acpBridgeInfo) { info.State = "stopped" }, false},
		"an agent handed a task":           {func(info *acpBridgeInfo) { info.HandoffChild = true }, false},
	} {
		info := running
		test.change(&info)
		if got := acpBridgeRunsSession(info, "test:agent", "s"); got != test.want {
			t.Errorf("%s: runs the session = %v, want %v", name, got, test.want)
		}
	}
}

func TestAcpBridgeStatusNamesALongSessionByItsDigest(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	// Far too long to list whole, with room for its fork's name.
	long := strings.Repeat("s", 4000)
	bridge.resumeSessionID = long
	ipad, ipadReader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
		DeviceLabel:  "iPad",
		ClientToken:  testTokenIPad,
		Sessions:     []string{long + "-fork", long + "-fork"},
	})
	readTestAcpFrame(t, ipadReader, ipad)

	info := bridge.snapshot()
	if len(info.OpenSessionIDs) != 2 {
		t.Fatalf("open sessions = %d, want the one to load and its fork, once", len(info.OpenSessionIDs))
	}
	for _, ref := range info.OpenSessionIDs {
		if len(ref) > acpOpenSessionIDMaxBytes {
			t.Fatalf("a session is listed in %d bytes, want at most %d", len(ref), acpOpenSessionIDMaxBytes)
		}
	}
	info.State, info.ProviderID = "running", "test:agent"
	for id, want := range map[string]bool{long: true, long + "-fork": true, long + "-other": false, long[:3999]: false} {
		if got := acpBridgeRunsSession(info, "test:agent", id); got != want {
			t.Errorf("runs a session of %d bytes = %v, want %v", len(id), got, want)
		}
	}
}

func TestAcpBridgeStatusListsTheSessionsItsAgentHasOpen(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	bridge.resumeSessionID = "s"
	if info := bridge.snapshot(); info.SessionID != "" || !slices.Equal(info.OpenSessionIDs, []string{"s"}) {
		t.Fatalf("status = session %q, open %v, want the session it was started to load", info.SessionID, info.OpenSessionIDs)
	}

	// A device shows a fork of it.
	ipad, ipadReader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
		DeviceLabel:  "iPad",
		ClientToken:  testTokenIPad,
		Sessions:     []string{"fork"},
	})
	if hello := readTestAcpFrame(t, ipadReader, ipad); !hello.CanSend {
		t.Fatalf("hello = %#v, want to send", hello)
	}
	if info := bridge.snapshot(); !slices.Equal(info.OpenSessionIDs, []string{"s", "fork"}) {
		t.Fatalf("open sessions = %v, want the one to load and the fork", info.OpenSessionIDs)
	}

	// Once the session is loaded it is the bridge's own.
	sendTestClientInput(t, ipad, testLoadInput)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-1","result":{}}`)
	if info := bridge.snapshot(); info.SessionID != "s" || !slices.Equal(info.OpenSessionIDs, []string{"fork"}) {
		t.Fatalf("status = session %q, open %v, want the loaded session and the fork", info.SessionID, info.OpenSessionIDs)
	}

	// The chat then loads another session in place. The bridge no longer
	// counts as running the one it was started for.
	sendTestClientInput(t, ipad,
		`{"jsonrpc":"2.0","id":"load-2","method":"session/load","params":{"sessionId":"other","cwd":"/","mcpServers":[]}}`)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-2","result":{}}`)
	if info := bridge.snapshot(); info.SessionID != "other" || !slices.Equal(info.OpenSessionIDs, []string{"fork"}) {
		t.Fatalf("status = session %q, open %v, want the other session and the fork", info.SessionID, info.OpenSessionIDs)
	}
}

func TestAcpStoppingBridgeMatchesSessionAcrossHandoff(t *testing.T) {
	t.Parallel()
	tests := []struct {
		name       string
		info       acpBridgeInfo
		providerID string
		sessionID  string
		want       bool
	}{
		{
			name:       "same provider and session",
			info:       acpBridgeInfo{ProviderID: "builtin:codex-acp", State: "stopped", SessionID: "thread-1"},
			providerID: "builtin:codex-acp",
			sessionID:  "thread-1",
			want:       true,
		},
		{
			name:       "any-agent adopts stopping codex bridge by SessionID",
			info:       acpBridgeInfo{ProviderID: "builtin:codex-acp", State: "stopped", SessionID: "thread-1"},
			providerID: anyAgentProviderID,
			sessionID:  "codex~thread-1",
			want:       true,
		},
		{
			name:       "any-agent adopts stopping codex bridge by OpenSessionIDs",
			info:       acpBridgeInfo{ProviderID: "builtin:codex-acp", State: "stopped", OpenSessionIDs: []string{"thread-1"}},
			providerID: anyAgentProviderID,
			sessionID:  "codex~thread-1",
			want:       true,
		},
		{
			name:       "any-agent maps cursor-agent tool to cursor handoff id",
			info:       acpBridgeInfo{ProviderID: cursorAgentAcpProviderID, State: "stopped", SessionID: "cur-1"},
			providerID: anyAgentProviderID,
			sessionID:  "cursor~cur-1",
			want:       true,
		},
		{
			name:       "native provider waits for stopping any-agent adopted bridge",
			info:       acpBridgeInfo{ProviderID: anyAgentProviderID, State: "stopped", SessionID: "codex~thread-1"},
			providerID: "builtin:codex-acp",
			sessionID:  "thread-1",
			want:       true,
		},
		{
			name:       "handoff child is ignored",
			info:       acpBridgeInfo{ProviderID: "builtin:codex-acp", State: "stopped", SessionID: "thread-1", HandoffChild: true},
			providerID: anyAgentProviderID,
			sessionID:  "codex~thread-1",
			want:       false,
		},
		{
			name:       "mismatched source agent does not match",
			info:       acpBridgeInfo{ProviderID: "builtin:claude-agent-acp", State: "stopped", SessionID: "thread-1"},
			providerID: anyAgentProviderID,
			sessionID:  "codex~thread-1",
			want:       false,
		},
		{
			name:       "non-adopted any-agent session does not match single-agent bridge",
			info:       acpBridgeInfo{ProviderID: "builtin:codex-acp", State: "stopped", SessionID: "thread-1"},
			providerID: anyAgentProviderID,
			sessionID:  "thread-1",
			want:       false,
		},
	}
	for _, tc := range tests {
		if got := acpStoppingBridgeMatchesSession(tc.info, tc.providerID, tc.sessionID); got != tc.want {
			t.Errorf("%s: got %v, want %v", tc.name, got, tc.want)
		}
	}
}

func TestReplaceAcpWindowName(t *testing.T) {
	t.Parallel()
	tests := []struct {
		name            string
		oldWindow       *muxWindow
		requestProvider string
		requestID       string
		want            string
	}{
		{
			name:            "cross-provider replaces default old-provider name",
			oldWindow:       &muxWindow{name: "Codex", nativeAcpProviderID: "builtin:codex-acp"},
			requestID:       anyAgentProviderID,
			requestProvider: "Any agent",
			want:            "Any agent",
		},
		{
			name:            "cross-provider preserves custom conversation title",
			oldWindow:       &muxWindow{name: "Fix login race", nativeAcpProviderID: "builtin:codex-acp"},
			requestID:       anyAgentProviderID,
			requestProvider: "Any agent",
			want:            "Fix login race",
		},
		{
			name:            "same-provider preserves existing name",
			oldWindow:       &muxWindow{name: "Codex", nativeAcpProviderID: "builtin:codex-acp"},
			requestID:       "builtin:codex-acp",
			requestProvider: "Codex",
			want:            "Codex",
		},
		{
			name:            "empty name falls back to request provider",
			oldWindow:       &muxWindow{name: "  ", nativeAcpProviderID: "builtin:codex-acp"},
			requestID:       anyAgentProviderID,
			requestProvider: "Any agent",
			want:            "Any agent",
		},
	}
	for _, tc := range tests {
		if got := replaceAcpWindowName(tc.oldWindow, tc.requestID, tc.requestProvider); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}
}
