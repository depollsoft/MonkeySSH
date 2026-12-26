package main

import (
	"net"
	"time"
)

// acpStatusHold bounds how long a bridge holds a status request that asked to
// be answered when the chat ends. The waiter then asks again, so a missed
// change costs at most this long.
const acpStatusHold = 5 * time.Minute

func acpStateEnded(state string) bool {
	return state == "exited" || state == "stopped" || state == "protocol_error"
}

// endLocked records a state from which the chat does not come back and wakes
// the status requests held for it. The caller holds b.mu.
func (b *acpBridge) endLocked(state string) {
	b.state = state
	b.drainingExit = false
	if b.ended != nil {
		close(b.ended)
		b.ended = nil
	}
}

// Mark the provider as finished immediately, but keep acp wait from retiring
// the window until the final state has made it through each live writer.
func (b *acpBridge) startDrainLocked(state string) []*acpBridgeClient {
	b.state = state
	b.drainingExit = true
	clients := make([]*acpBridgeClient, 0, len(b.clients))
	for _, client := range b.clients {
		clients = append(clients, client)
	}
	return clients
}

// All clients share one deadline. Closing a window explicitly still cancels
// its clients immediately, and a stalled reader cannot hold the window open.
func (b *acpBridge) finishDrain(state string, clients []*acpBridgeClient) {
	if clients == nil {
		return
	}
	if len(clients) > 0 {
		timer := time.NewTimer(acpProviderDrainTimeout)
		defer timer.Stop()
	drain:
		for _, client := range clients {
			select {
			case <-client.finalFlushed:
			case <-client.done:
			case <-client.displaced:
			case <-timer.C:
				break drain
			}
		}
	}
	b.mu.Lock()
	if b.state == state {
		b.endLocked(state)
	}
	b.mu.Unlock()
}

// waitEnded blocks until the chat has ended, the peer is gone or hold passes.
func (b *acpBridge) waitEnded(conn net.Conn, hold time.Duration) {
	b.mu.Lock()
	if acpStateEnded(b.state) && !b.drainingExit {
		b.mu.Unlock()
		return
	}
	if b.ended == nil {
		b.ended = make(chan struct{})
	}
	ended := b.ended
	b.mu.Unlock()
	gone := make(chan struct{})
	go func() {
		defer close(gone)
		// The waiter sends nothing more, so this returns when it hangs up or
		// when this side closes the connection after answering.
		var one [1]byte
		_, _ = conn.Read(one[:])
	}()
	timer := time.NewTimer(hold)
	defer timer.Stop()
	select {
	case <-ended:
	case <-gone:
	case <-timer.C:
	}
}

// acpWaitStatus returns the status reader for `acp wait`. The first request is
// answered at once, to introduce the window. Later ones ask the bridge to
// answer when the chat ends. A bridge from an older helper ignores that and
// answers at once, which leaves the caller polling it as before.
func acpWaitStatus() func(string) (acpBridgeInfo, error) {
	introduced := false
	return func(id string) (acpBridgeInfo, error) {
		if !introduced {
			info, err := acpBridgeStatus(id)
			introduced = err == nil
			return info, err
		}
		conn, err := dialAcpBridge(id)
		if err != nil {
			return acpBridgeInfo{}, err
		}
		defer conn.Close()
		return acpBridgeRequestStatus(conn, acpStatusHold+acpRequestTimeout, true)
	}
}
