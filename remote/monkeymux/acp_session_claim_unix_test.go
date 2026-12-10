//go:build !windows

package main

import (
	"bufio"
	"encoding/json"
	"net"
	"slices"
	"sync"
	"testing"
	"time"
)

// Two devices share a chat. One restarts its agent, and the other, seeing the
// agent stop, starts one for the session itself. Through a real server and
// real bridges, both end up on the one new agent.
func TestStartAcpBridgeForASessionThatIsRunningReturnsItsBridge(t *testing.T) {
	dir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", dir)
	t.Setenv("SHELL", "/bin/sh")
	originalWindowArguments := nativeAcpWindowArguments
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return []string{"/bin/sh", "-c", "sleep 60"}, nil
	}
	t.Cleanup(func() { nativeAcpWindowArguments = originalWindowArguments })

	server := newMuxServer("test")
	t.Cleanup(server.close)
	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() { _ = clientConn.Close(); _ = serverConn.Close() })
	go server.handleControl(serverConn, bufio.NewReader(serverConn))

	// Answers arrive in any order, among the server's own announcements.
	answers := make(chan controlResponse, 64)
	go func() {
		decoder := json.NewDecoder(clientConn)
		for {
			var response controlResponse
			if decoder.Decode(&response) != nil {
				close(answers)
				return
			}
			if response.ID != "" {
				answers <- response
			}
		}
	}()
	early := map[string]controlResponse{}
	answer := func(id string, wait time.Duration) (acpWireMessage, bool) {
		t.Helper()
		deadline := time.After(wait)
		for {
			if response, ok := early[id]; ok {
				delete(early, id)
				var started acpWireMessage
				if response.Status != "ok" || json.Unmarshal([]byte(response.Data), &started) != nil {
					t.Fatalf("answer to %s = %#v", id, response)
				}
				return started, true
			}
			select {
			case response, open := <-answers:
				if !open {
					t.Fatal("the control connection closed")
				}
				early[response.ID] = response
			case <-deadline:
				return acpWireMessage{}, false
			}
		}
	}
	var bridgeIDs []string
	t.Cleanup(func() {
		for _, id := range bridgeIDs {
			_ = requestAcpBridgeStopAndWait(id)
		}
	})
	send := func(id string, sessionID string, replace string) {
		t.Helper()
		data, err := json.Marshal(controlMessage{
			ID:              id,
			Type:            "start_acp_bridge",
			ProviderID:      "test:agent",
			Provider:        "Test Agent",
			Command:         "exec sleep 60",
			Cwd:             dir,
			ResumeSessionID: sessionID,
			ReplaceBridgeID: replace,
		})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := clientConn.Write(append(data, '\n')); err != nil {
			t.Fatal(err)
		}
	}
	start := func(id string, sessionID string) acpWireMessage {
		t.Helper()
		send(id, sessionID, "")
		started, ok := answer(id, 10*time.Second)
		if !ok {
			t.Fatalf("no answer to %s", id)
		}
		if !started.Existing {
			bridgeIDs = append(bridgeIDs, started.BridgeID)
		}
		return started
	}

	first := start("first", "session-1")
	if first.Existing || first.WindowID == "" {
		t.Fatalf("first start = %#v, want a new bridge in a window", first)
	}
	if info, err := acpBridgeStatus(first.BridgeID); err != nil || !slices.Equal(info.OpenSessionIDs, []string{"session-1"}) {
		t.Fatalf("status = %#v, %v, want the session it was started to load", info, err)
	}

	// A second device opens the same session, and joins that agent.
	if second := start("second", "session-1"); !second.Existing ||
		second.BridgeID != first.BridgeID || second.WindowID != first.WindowID {
		t.Fatalf("second start = %#v, want the first one's bridge and window", second)
	}
	// That device has yet to attach. The first, giving the bridge up as one
	// nobody uses, does not stop it meanwhile.
	previousWait := acpStopUnattachedWait
	acpStopUnattachedWait = 50 * time.Millisecond
	stopped, err := stopAcpBridgeIfUnattached(first.BridgeID)
	acpStopUnattachedWait = previousWait
	if err != nil || stopped {
		t.Fatalf("stop of a bridge a start was answered with = %v, %v, want it spared", stopped, err)
	}
	if info, err := acpBridgeStatus(first.BridgeID); err != nil || info.State != "running" {
		t.Fatalf("status = %#v, %v, want the bridge running", info, err)
	}
	// Another session, and a new chat, get agents of their own.
	other := start("other", "session-2")
	fresh := start("fresh", "")
	if other.Existing || fresh.Existing || other.BridgeID == first.BridgeID ||
		fresh.BridgeID == first.BridgeID || fresh.BridgeID == other.BridgeID {
		t.Fatalf("other starts = %#v and %#v, want two new bridges", other, fresh)
	}

	// One device restarts the agent. The restart is held where the old
	// agent is being stopped.
	originalStop := stopNativeAcpBridgeForWindow
	stopping := make(chan struct{})
	release := make(chan struct{})
	var stoppingOnce, releaseOnce sync.Once
	letRestartGoOn := func() { releaseOnce.Do(func() { close(release) }) }
	stopNativeAcpBridgeForWindow = func(id string) error {
		if id == first.BridgeID {
			stoppingOnce.Do(func() { close(stopping) })
			<-release
		}
		return originalStop(id)
	}
	// Registered last, so a failed test lets the restart finish before
	// the server closes.
	t.Cleanup(func() {
		letRestartGoOn()
		stopNativeAcpBridgeForWindow = originalStop
	})
	send("restart", "session-1", first.BridgeID)
	select {
	case <-stopping:
	case <-time.After(10 * time.Second):
		t.Fatal("the restart never stopped the old agent")
	}

	// The other device sees its agent stop and starts one for the session.
	// It is made to wait for the restart.
	send("recreate", "session-1", "")
	if started, answered := answer("recreate", 200*time.Millisecond); answered {
		t.Fatalf("recreate = %#v, want it to wait for the restart", started)
	}
	letRestartGoOn()

	restarted, ok := answer("restart", 15*time.Second)
	if !ok || restarted.Existing || restarted.BridgeID == first.BridgeID || restarted.WindowID == "" {
		t.Fatalf("restart = %#v, want a new bridge in a window", restarted)
	}
	bridgeIDs = append(bridgeIDs, restarted.BridgeID)
	recreated, ok := answer("recreate", 15*time.Second)
	if !ok || !recreated.Existing || recreated.BridgeID != restarted.BridgeID ||
		recreated.WindowID != restarted.WindowID {
		t.Fatalf("recreate = %#v, want the restart's bridge %s", recreated, restarted.BridgeID)
	}

	// One agent runs the session, in one window.
	windows := 0
	for _, window := range server.snapshots() {
		if window.NativeAcpBridgeID == restarted.BridgeID {
			windows++
		}
		if window.NativeAcpBridgeID == first.BridgeID {
			t.Fatalf("the old agent still has window %s", window.ID)
		}
	}
	if windows != 1 {
		t.Fatalf("windows on the new agent = %d, want 1", windows)
	}
	if info, found := findAcpBridgeForSession("test:agent", "session-1", first.BridgeID); !found || info.ID != restarted.BridgeID {
		t.Fatalf("bridge for the session = %#v, %v, want %s", info, found, restarted.BridgeID)
	}

	// An app that does not name its session can still start a second agent
	// for one. Restarting that agent restarts it: the device is not moved to
	// the other agent with this one left running.
	send("restart-fresh", "session-1", fresh.BridgeID)
	again, ok := answer("restart-fresh", 15*time.Second)
	if !ok || again.Existing || again.BridgeID == fresh.BridgeID || again.BridgeID == restarted.BridgeID {
		t.Fatalf("restart of the second agent = %#v, want a new bridge", again)
	}
	bridgeIDs = append(bridgeIDs, again.BridgeID)
	if _, err := acpBridgeStatus(fresh.BridgeID); err == nil {
		t.Fatal("the second agent still runs after its restart")
	}
}
