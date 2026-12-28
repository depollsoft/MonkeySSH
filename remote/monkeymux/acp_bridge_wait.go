package main

import (
	"context"
	"net"
	"time"
)

// acpStatusHold bounds how long a bridge holds a status request that asked to
// be answered when the chat ends. The waiter then asks again, so a missed
// change costs at most this long.
const acpStatusHold = 5 * time.Minute

// acpWaitPollInterval is the pause between two status requests of `acp wait`.
const acpWaitPollInterval = 500 * time.Millisecond

func acpStateEnded(state string) bool {
	return state == "exited" || state == "stopped" || state == "protocol_error"
}

// endLocked records a state from which the chat does not come back and wakes
// the status requests held for it. The caller holds b.mu.
func (b *acpBridge) endLocked(state string) {
	b.state = state
	if b.exitDrain != nil {
		close(b.exitDrain.wake)
		b.exitDrain = nil
	}
	if b.ended != nil {
		close(b.ended)
		b.ended = nil
	}
}

// A socket flush can leave the final frames in a control stream that closes
// with the window. Wait for the app's sequence acknowledgment instead.
type acpExitDrain struct {
	sequence uint64
	wake     chan struct{}
}

func (b *acpBridge) startDrainLocked(state string) *acpExitDrain {
	b.state = state
	if b.exitDrain != nil {
		close(b.exitDrain.wake)
	}
	b.exitDrain = &acpExitDrain{wake: make(chan struct{}, 1)}
	return b.exitDrain
}

// Recheck the live clients under the attach lock after each acknowledgment or
// departure. A late replay shares the original deadline with the first reader.
func (b *acpBridge) finishDrain(state string, d *acpExitDrain) {
	if d == nil {
		return
	}
	timer := time.NewTimer(acpProviderDrainTimeout)
	defer timer.Stop()
	b.mu.Lock()
	defer b.mu.Unlock()
	for b.exitDrain == d {
		var pending *acpBridgeClient
		for _, client := range b.clients {
			if client.ackedSequence < d.sequence {
				pending = client
				break
			}
		}
		if pending == nil {
			break
		}
		b.mu.Unlock()
		expired := false
		select {
		case <-d.wake:
		case <-pending.done:
		case <-pending.displaced:
		case <-timer.C:
			expired = true
		}
		b.mu.Lock()
		if expired {
			break
		}
	}
	if b.exitDrain == d {
		b.endLocked(state)
	}
}

// waitEnded blocks until the chat has ended, the peer is gone or hold passes.
func (b *acpBridge) waitEnded(conn net.Conn, hold time.Duration) {
	b.mu.Lock()
	if acpStateEnded(b.state) && b.exitDrain == nil {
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
// answers at once, which leaves the caller polling it as before. ctx ends a
// request that is held.
func acpWaitStatus(ctx context.Context) func(string) (acpBridgeInfo, error) {
	introduced := false
	return func(id string) (acpBridgeInfo, error) {
		if !introduced {
			info, err := acpBridgeStatusContext(ctx, id)
			introduced = err == nil
			return info, err
		}
		conn, err := dialAcpBridgeContext(ctx, id)
		if err != nil {
			return acpBridgeInfo{}, err
		}
		defer conn.Close()
		defer context.AfterFunc(ctx, func() { _ = conn.Close() })()
		return acpBridgeRequestStatus(conn, acpStatusHold+acpRequestTimeout, true)
	}
}
