//go:build !windows

package main

import (
	"fmt"
	"testing"
	"time"
)

func TestCreateWindowDoesNotBlockControlReader(t *testing.T) {
	server := newMuxServer("create")
	t.Cleanup(server.close)
	peer, _, _ := connectLayoutControlPeer(t, server)

	// Hold window activation. Send all frames in one write so a blocked
	// reader fails at the read deadline instead of hanging the test writer.
	func() {
		server.attachMu.Lock()
		defer server.attachMu.Unlock()
		peer.sendRaw(`{"id":"new","type":"create_window","args":["/bin/sleep","30"]}
{"id":"edit","type":"rename_window","name":"renamed"}
{"id":"check","type":"ping"}`)
		if reply := peer.readNext(); reply.ID != "check" || reply.Type != "pong" {
			t.Fatalf("expected pong while activation was blocked, got %+v", reply)
		}
	}()
	expectCreatedWindow(t, peer)
	for {
		reply := peer.readNext()
		if reply.ID == "edit" {
			if reply.Type != "window_renamed" || reply.Window == nil || reply.Window.Name != "renamed" {
				t.Fatalf("edit did not follow creation: %+v", reply)
			}
			break
		}
	}
}

func TestCreateWindowDisconnectClosesAcpBeforeDrainingQueue(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.open("chat")

	h.server.attachMu.Lock()
	defer h.server.attachMu.Unlock()
	h.write(controlMessage{ID: "new", Type: "create_window", Args: []string{"/bin/sleep", "30"}})
	// Fill the 16 slots even if the worker has already picked up the create.
	for i := range 17 {
		h.write(controlMessage{ID: fmt.Sprintf("edit-%d", i), Type: "rename_window", Name: "renamed"})
	}
	if reply := h.read(); reply.Status != "error" || reply.Error != "window operation queue is full" {
		t.Fatalf("expected queue overflow while activation was blocked, got %+v", reply)
	}
	_ = h.client.Close()
	if !waitAcpStreamBridgeClosed(bridge) {
		t.Fatal("disconnect left the chat subscribed while the window queue was blocked")
	}
}

func TestCreateWindowRepliesBeforeMetadataRefresh(t *testing.T) {
	server := newMuxServer("create")
	t.Cleanup(server.close)
	peer, _, _ := connectLayoutControlPeer(t, server)

	// The initial process probe cannot finish, even on a cache hit.
	commandProcessTableCache.mu.Lock()
	defer commandProcessTableCache.mu.Unlock()
	peer.send(controlMessage{ID: "new", Type: "create_window", Args: []string{"/bin/sleep", "30"}})
	expectCreatedWindow(t, peer)
}

func TestCreateWindowWithSlowSessionStore(t *testing.T) {
	server := newMuxServer("create")
	t.Cleanup(server.close)
	peer, _, _ := connectLayoutControlPeer(t, server)
	loading := make(chan struct{})
	server.mu.Lock()
	server.agentSessionBindings.stores = map[string]*agentSessionStoreSnapshot{
		"codex": {ready: loading, deadline: time.Now().Add(agentSessionStoreWait)},
	}
	server.mu.Unlock()
	defer func() {
		server.mu.Lock()
		server.agentSessionBindings.stores["codex"].at = time.Now()
		close(loading)
		server.mu.Unlock()
	}()

	// Exercise a history-backed launch without running the actual agent.
	peer.send(controlMessage{ID: "new", Type: "create_window", Name: "codex", Args: []string{"/bin/sleep", "30"}})
	expectCreatedWindow(t, peer)
}

func expectCreatedWindow(t *testing.T, peer *layoutControlPeer) {
	t.Helper()
	for {
		reply := peer.readNext()
		if reply.ID != "new" {
			continue
		}
		if reply.Type != "window_created" || reply.Status != "ok" || reply.Window == nil || !reply.Window.Active {
			t.Fatalf("expected a newly active window, got %+v", reply)
		}
		return
	}
}
