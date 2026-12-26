//go:build !windows

package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func TestRequestAcpBridgeStopAndWaitTreatsMissingBridgeAsStopped(t *testing.T) {
	runtimeRoot := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	if err := requestAcpBridgeStopAndWait(bridgeID); err != nil {
		t.Fatalf("missing bridge stop = %v, want success", err)
	}
}

func TestRequestAcpBridgeStopAndWaitPropagatesRuntimePathFailure(t *testing.T) {
	runtimeRoot := shortUnixSocketDir(t)
	brokenRuntime := filepath.Join(runtimeRoot, "broken-runtime")
	if err := os.Symlink(filepath.Join(runtimeRoot, "missing", "runtime"), brokenRuntime); err != nil {
		t.Fatal(err)
	}
	t.Setenv("XDG_RUNTIME_DIR", brokenRuntime)

	const bridgeID = "fedcba9876543210fedcba9876543210"
	if err := requestAcpBridgeStopAndWait(bridgeID); err == nil {
		t.Fatal("runtime path failure was treated as an already-stopped bridge")
	}
}

func TestRequestAcpBridgeStopAndWaitRemovesAbandonedSocket(t *testing.T) {
	runtimeRoot := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)
	previousWindow := acpStopRetryWindow
	acpStopRetryWindow = 60 * time.Millisecond
	t.Cleanup(func() { acpStopRetryWindow = previousWindow })

	const bridgeID = "abcdef0123456789abcdef0123456789"
	socket, err := acpSocketPath(bridgeID)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	listener.SetUnlinkOnClose(false)
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(socket); err != nil {
		t.Fatalf("abandoned socket was not retained: %v", err)
	}

	if err := requestAcpBridgeStopAndWait(bridgeID); err != nil {
		t.Fatalf("abandoned bridge stop = %v, want success", err)
	}
	if _, err := os.Stat(socket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("abandoned socket stat = %v, want not exist", err)
	}
}

// A live bridge with a full accept queue refuses connections on macOS just as
// an abandoned socket does. A refusal that clears while stop retries must
// reach the bridge instead of unlinking its socket.
func TestRequestAcpBridgeStopRetriesRefusalUntilTheBridgeAccepts(t *testing.T) {
	runtimeRoot := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)
	previousWindow := acpStopRetryWindow
	acpStopRetryWindow = 30 * time.Second
	t.Cleanup(func() { acpStopRetryWindow = previousWindow })

	const bridgeID = "00112233445566778899aabbccddeeff"
	socket, err := acpSocketPath(bridgeID)
	if err != nil {
		t.Fatal(err)
	}
	refusing, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	refusing.SetUnlinkOnClose(false)
	if err := refusing.Close(); err != nil {
		t.Fatal(err)
	}
	if conn, err := net.Dial("unix", socket); err == nil || !isStaleUnixSocketError(err) {
		if conn != nil {
			conn.Close()
		}
		t.Fatalf("socket dial = %v, want refused", err)
	}

	// The bridge comes back by renaming a listening socket over the refusing
	// one, so the path never goes missing in between.
	staged := filepath.Join(runtimeRoot, "live.sock")
	live, err := net.ListenUnix("unix", &net.UnixAddr{Name: staged, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer live.Close()
	commands := make(chan acpWireMessage, 1)
	go func() {
		conn, err := live.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		if message, err := readAcpWireFrame(bufio.NewReader(conn)); err == nil {
			commands <- message
		}
	}()
	renamed := make(chan error, 1)
	go func() {
		time.Sleep(4 * acpStopRetryInterval)
		renamed <- os.Rename(staged, socket)
	}()

	_, running, err := requestAcpBridgeStopIfRunning(bridgeID)
	if renameErr := <-renamed; renameErr != nil {
		t.Fatal(renameErr)
	}
	if err != nil || !running {
		t.Fatalf("stop = running %v, %v; want the bridge to take the request", running, err)
	}
	select {
	case message := <-commands:
		if message.Type != "command" || message.Command != "stop" {
			t.Fatalf("bridge received %+v, want stop", message)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("bridge never received the stop request")
	}
	if _, err := os.Stat(socket); err != nil {
		t.Fatalf("live socket stat = %v, want it kept", err)
	}
}

// abandonAcpTestSocket leaves a socket file at the bridge's path that refuses
// connections, as a bridge that crashed (or a live one with a full accept
// queue on macOS) does.
func abandonAcpTestSocket(t *testing.T, bridgeID string) string {
	t.Helper()
	socket, err := acpSocketPath(bridgeID)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	listener.SetUnlinkOnClose(false)
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}
	return socket
}

// The lifetime lock, not the socket, decides whether a bridge that cannot be
// reached still runs: a held lock keeps a suspended bridge's session and
// socket, and a free one ends a crashed bridge's session without waiting out
// the retry window.
func TestRequestAcpBridgeStopJudgesUnreachableBridgesByLifetime(t *testing.T) {
	for _, tc := range []struct {
		name         string
		refusing     bool
		lifetime     acpBridgeLifetime
		wantStopped  bool
		wantResidual bool
	}{
		{name: "refusing and held", refusing: true, lifetime: acpBridgeLifetimeHeld, wantResidual: true},
		{name: "missing and held", lifetime: acpBridgeLifetimeHeld, wantResidual: true},
		{name: "refusing and free", refusing: true, lifetime: acpBridgeLifetimeFree, wantStopped: true},
		{name: "missing and free", lifetime: acpBridgeLifetimeFree, wantStopped: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			runtimeRoot := shortUnixSocketDir(t)
			t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)
			previousWindow := acpStopRetryWindow
			t.Cleanup(func() { acpStopRetryWindow = previousWindow })
			if tc.wantStopped {
				// A free lock is proof; stop must not wait for the window.
				acpStopRetryWindow = 30 * time.Second
			} else {
				acpStopRetryWindow = 200 * time.Millisecond
			}

			const bridgeID = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"
			socket, err := acpSocketPath(bridgeID)
			if err != nil {
				t.Fatal(err)
			}
			if tc.refusing {
				abandonAcpTestSocket(t, bridgeID)
			}
			lifetime := acpBridgeLifetimePath(socket)
			if tc.lifetime == acpBridgeLifetimeHeld {
				release := holdAcpBridgeLifetime(socket)
				t.Cleanup(release)
			} else if err := os.WriteFile(lifetime, nil, 0o600); err != nil {
				t.Fatal(err)
			}
			if got := probeAcpBridgeLifetime(socket); got != tc.lifetime {
				t.Fatalf("lifetime probe = %v, want %v", got, tc.lifetime)
			}

			started := time.Now()
			_, running, err := requestAcpBridgeStopIfRunning(bridgeID)
			if running {
				t.Fatal("stop reached a bridge that cannot accept connections")
			}
			if tc.wantStopped {
				if err != nil {
					t.Fatalf("stop = %v, want the exited bridge treated as stopped", err)
				}
				if elapsed := time.Since(started); elapsed > 5*time.Second {
					t.Fatalf("stop took %v despite a free lifetime lock", elapsed)
				}
			} else if !errors.Is(err, errAcpBridgeUnreachable) {
				t.Fatalf("stop = %v, want %v", err, errAcpBridgeUnreachable)
			}

			_, socketErr := os.Lstat(socket)
			_, lifetimeErr := os.Stat(lifetime)
			if tc.wantResidual {
				if lifetimeErr != nil || (tc.refusing && socketErr != nil) {
					t.Fatalf("running bridge lost its files: socket %v, lifetime %v", socketErr, lifetimeErr)
				}
			} else if !errors.Is(socketErr, os.ErrNotExist) || !errors.Is(lifetimeErr, os.ErrNotExist) {
				t.Fatalf("exited bridge left residue: socket %v, lifetime %v", socketErr, lifetimeErr)
			}
		})
	}
}

// A lifetime file that cannot be checked proves nothing either way, so stop
// retries for the window, then fails and leaves the socket and the file.
// A bridge that is just stopping can still accept a connection and close it
// unanswered.
func TestRequestAcpBridgeStopTriesAgainAfterAHangup(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	for _, hangup := range []error{io.EOF, io.ErrUnexpectedEOF, syscall.EPIPE, syscall.ECONNRESET} {
		asked := 0
		_, running, err := requestAcpBridgeStopIfRunningWith(strings.Repeat("a", 32), func(id string) error {
			if asked++; asked == 1 {
				return fmt.Errorf("read: %w", hangup)
			}
			return requestAcpBridgeStopUnattached(id)
		})
		if err != nil || running || asked != 2 {
			t.Errorf("stop after %v = running %v, %v, asked %d times; want it stopped at the second", hangup, running, err, asked)
		}
	}
}

func TestRequestAcpBridgeStopFailsWhenLifetimeCannotBeChecked(t *testing.T) {
	runtimeRoot := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)
	previousWindow := acpStopRetryWindow
	acpStopRetryWindow = 200 * time.Millisecond
	t.Cleanup(func() { acpStopRetryWindow = previousWindow })
	const bridgeID = "4b5a69788796a5b4c3d2e1f00f1e2d3c"
	socket := abandonAcpTestSocket(t, bridgeID)
	lifetime := acpBridgeLifetimePath(socket)
	if err := os.WriteFile(lifetime, nil, 0); err != nil {
		t.Fatal(err)
	}
	if file, err := os.OpenFile(lifetime, os.O_RDWR, 0); err == nil {
		_ = file.Close()
		t.Skip("current user bypasses file permissions")
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeUnknown {
		t.Fatalf("lifetime probe = %v, want unknown", got)
	}
	_, running, err := requestAcpBridgeStopIfRunning(bridgeID)
	if running || !errors.Is(err, errAcpBridgeLivenessUnknown) {
		t.Fatalf("stop = running %v, %v; want %v", running, err, errAcpBridgeLivenessUnknown)
	}
	if _, err := os.Lstat(socket); err != nil {
		t.Fatalf("socket stat = %v, want it kept", err)
	}
	if _, err := os.Lstat(lifetime); err != nil {
		t.Fatalf("lifetime stat = %v, want it kept", err)
	}
}

// A client that started a bridge for a session and then gave it up stops it.
// Another device may have been answered with that bridge meanwhile, and its
// agent is not the first client's to stop.
func TestStopAcpBridgeIfUnattachedSparesABridgeWithAClient(t *testing.T) {
	bridge, cleanup := startTestAcpBridge(t, "cat")
	defer cleanup()
	previousWait, previousRetry := acpStopUnattachedWait, acpStopUnattachedRetry
	acpStopUnattachedWait, acpStopUnattachedRetry = 300*time.Millisecond, 10*time.Millisecond
	t.Cleanup(func() { acpStopUnattachedWait, acpStopUnattachedRetry = previousWait, previousRetry })
	attach := func() net.Conn {
		t.Helper()
		conn, err := dialAcpBridge(bridge.id)
		if err != nil {
			t.Fatal(err)
		}
		if err := writeAcpWireFrame(conn, acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "hello",
			BridgeID: bridge.id,
		}); err != nil {
			t.Fatal(err)
		}
		if hello := readTestAcpFrame(t, bufio.NewReader(conn), conn); hello.Type != "hello" {
			t.Fatalf("attach hello = %#v", hello)
		}
		return conn
	}

	other := attach()
	defer other.Close()
	started := time.Now()
	stopping, err := stopAcpBridgeIfUnattached(bridge.id)
	if err != nil || stopping {
		t.Fatalf("stop with a client attached = %v, %v, want the bridge spared", stopping, err)
	}
	if waited := time.Since(started); waited < acpStopUnattachedWait {
		t.Fatalf("gave up after %v, want the client waited for", waited)
	}
	if info := bridge.snapshot(); info.State != "running" || info.ClientCount != 1 {
		t.Fatalf("bridge = %s with %d clients, want it running for its client", info.State, info.ClientCount)
	}

	// The command the app runs says so.
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cli := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestAcpStopCommandReportsExitedBridgesStopping$")
	cli.Env = append(os.Environ(), "MONKEYMUX_ACP_STOP_CLI_BRIDGE="+bridge.id,
		"MONKEYMUX_ACP_STOP_CLI_FLAG=--unattached")
	if stdout, err := cli.Output(); err != nil || !strings.Contains(string(stdout), `"type":"in_use"`) ||
		!strings.Contains(string(stdout), bridge.id) {
		t.Fatalf("acp stop --unattached = %v, stdout %q; want in_use", err, stdout)
	}
	if info := bridge.snapshot(); info.State != "running" || info.ClientCount != 1 {
		t.Fatalf("bridge = %s with %d clients after the command, want it running", info.State, info.ClientCount)
	}

	// The asking client's own connection closes while the stop waits.
	go func() {
		time.Sleep(50 * time.Millisecond)
		_ = other.Close()
	}()
	stopping, err = stopAcpBridgeIfUnattached(bridge.id)
	if err != nil || !stopping {
		t.Fatalf("stop once the client left = %v, %v, want the bridge stopped", stopping, err)
	}
	select {
	case <-bridge.done:
	case <-time.After(time.Second):
		t.Fatal("the bridge did not stop")
	}
	// With no client, the bridge counts as stopped from the moment it is
	// asked: a client that attaches before the stop has run does not find
	// an agent that is about to be taken from it.
	idle := newTestAcpBridge()
	clock := newTestLeaseClock(idle)
	// A start was answered with it, and that device has yet to attach.
	if !idle.expectClient() || idle.claimUnattachedStop() || idle.snapshot().State != "running" {
		t.Fatalf("a bridge a start was answered with is %s, want it spared", idle.snapshot().State)
	}
	clock.Advance(acpExpectedClientGrace - time.Second)
	if idle.claimUnattachedStop() {
		t.Fatal("the bridge stopped before the expected client could attach")
	}
	// It never came.
	clock.Advance(time.Second)
	if !idle.claimUnattachedStop() || idle.snapshot().State != "stopped" {
		t.Fatalf("an unattached bridge asked to stop is %s, want stopped", idle.snapshot().State)
	}
	// A start is not answered with a bridge that is stopping. One from
	// before it could be asked still runs the session.
	if idle.expectClient() {
		t.Fatal("a stopping bridge took a client")
	}
	for answer, want := range map[string]bool{"expecting": true, "stopping": false, "error": true} {
		if got := acpBridgeExpectsClient(acpWireMessage{Type: answer}); got != want {
			t.Errorf("a bridge that answers %q can be joined = %v, want %v", answer, got, want)
		}
	}
	// Nothing is left to stop, which is no failure.
	if stopping, err := stopAcpBridgeIfUnattached(bridge.id); err != nil || !stopping {
		t.Fatalf("stop of a stopped bridge = %v, %v, want it reported stopping", stopping, err)
	}
}

func TestServeAcpBridgeHoldsItsLifetimeUntilStopped(t *testing.T) {
	bridge, cleanup := startTestAcpBridge(t, "cat")
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeHeld {
		t.Fatalf("serving bridge lifetime = %v, want held", got)
	}
	cleanup()
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeAbsent {
		t.Fatalf("stopped bridge lifetime = %v, want removed", got)
	}
}

// Neither gc may unlink a refusing bridge socket whose lifetime lock is held,
// and both clear what a crashed bridge left.
func TestGCJudgesRefusingBridgeSocketsByLifetime(t *testing.T) {
	runtimeRoot := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)
	const heldID = "11111111111111111111111111111111"
	const freeID = "22222222222222222222222222222222"
	const loneID = "33333333333333333333333333333333"
	heldSocket := abandonAcpTestSocket(t, heldID)
	release := holdAcpBridgeLifetime(heldSocket)
	t.Cleanup(release)
	freeSocket := abandonAcpTestSocket(t, freeID)
	if err := os.WriteFile(acpBridgeLifetimePath(freeSocket), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	loneSocket, err := acpSocketPath(loneID)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(acpBridgeLifetimePath(loneSocket), nil, 0o600); err != nil {
		t.Fatal(err)
	}

	gcCommand()

	if _, err := os.Lstat(heldSocket); err != nil {
		t.Fatalf("gc unlinked a running bridge's socket: %v", err)
	}
	if got := probeAcpBridgeLifetime(heldSocket); got != acpBridgeLifetimeHeld {
		t.Fatalf("running bridge lifetime after gc = %v, want held", got)
	}
	for _, path := range []string{freeSocket, acpBridgeLifetimePath(freeSocket), acpBridgeLifetimePath(loneSocket)} {
		if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("gc kept crash residue %s: %v", filepath.Base(path), err)
		}
	}
}

// The app closes a native session it owns with `monkeymux acp stop`. When the
// session's bridge already exited (a host restart, a server update), the
// command must report it stopping rather than exit without output, or the
// session can never be closed.
func TestAcpStopCommandReportsExitedBridgesStopping(t *testing.T) {
	if id, ok := os.LookupEnv("MONKEYMUX_ACP_STOP_CLI_BRIDGE"); ok {
		args := []string{"stop", id}
		if flag := os.Getenv("MONKEYMUX_ACP_STOP_CLI_FLAG"); flag != "" {
			args = []string{"stop", flag, id}
		}
		acpCommand(args)
		os.Exit(0)
	}
	runtimeRoot := shortUnixSocketDir(t)
	const missingID = "0123456789abcdef0123456789abcdef"
	const abandonedID = "abcdef0123456789abcdef0123456789"
	t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)
	abandonedSocket, err := acpSocketPath(abandonedID)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: abandonedSocket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	listener.SetUnlinkOnClose(false)
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}

	brokenRuntime := filepath.Join(runtimeRoot, "broken-runtime")
	if err := os.Symlink(filepath.Join(runtimeRoot, "missing", "runtime"), brokenRuntime); err != nil {
		t.Fatal(err)
	}

	runWith := func(runtimeDir, id string, flag string) (string, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestAcpStopCommandReportsExitedBridgesStopping$")
		cmd.Env = append(os.Environ(), "XDG_RUNTIME_DIR="+runtimeDir, "MONKEYMUX_ACP_STOP_CLI_BRIDGE="+id,
			"MONKEYMUX_ACP_STOP_CLI_FLAG="+flag)
		var stdout bytes.Buffer
		cmd.Stdout = &stdout
		err := cmd.Run()
		return stdout.String(), err
	}
	run := func(runtimeDir, id string) (string, error) { return runWith(runtimeDir, id, "") }

	// A stop that spares an attached client finds nothing to spare either.
	if stdout, err := runWith(runtimeRoot, missingID, "--unattached"); err != nil ||
		!strings.Contains(stdout, `"type":"stopping"`) || !strings.Contains(stdout, missingID) {
		t.Fatalf("acp stop --unattached = %v, stdout %q; want stopping", err, stdout)
	}

	for _, id := range []string{missingID, abandonedID} {
		stdout, err := run(runtimeRoot, id)
		if err != nil {
			t.Fatalf("acp stop %s = %v, stdout %q; want success", id, err, stdout)
		}
		var message acpWireMessage
		if err := json.Unmarshal([]byte(stdout), &message); err != nil {
			t.Fatalf("acp stop %s stdout %q: %v", id, stdout, err)
		}
		if message.Version != acpBridgeProtocolVersion || message.Type != "stopping" || message.BridgeID != id {
			t.Fatalf("acp stop %s = %+v, want stopping", id, message)
		}
	}
	if _, err := os.Stat(abandonedSocket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("abandoned socket stat = %v, want not exist", err)
	}

	// A socket that cannot be resolved may belong to a running provider, so
	// the session must stay open.
	if stdout, err := run(brokenRuntime, missingID); err == nil || stdout != "" {
		t.Fatalf("runtime path failure: acp stop = %v, stdout %q; want failure without output", err, stdout)
	}
}

func TestRequestAcpBridgeStopAndWaitRespectsLifetimeLock(t *testing.T) {
	t.Run("waits until held lifetime lock releases", func(t *testing.T) {
		t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
		previousWait := acpStopWaitTimeout
		acpStopWaitTimeout = 2 * time.Second
		t.Cleanup(func() { acpStopWaitTimeout = previousWait })

		const bridgeID = "1234567890abcdef1234567890abcdef"
		socket, err := acpSocketPath(bridgeID)
		if err != nil {
			t.Fatal(err)
		}
		release := holdAcpBridgeLifetime(socket)
		var releasing atomic.Bool
		done := make(chan struct{})
		listener, err := net.Listen("unix", socket)
		if err != nil {
			release()
			t.Fatal(err)
		}
		t.Cleanup(func() {
			_ = listener.Close()
			<-done
		})
		go func() {
			defer close(done)
			conn, err := listener.Accept()
			if err != nil {
				release()
				return
			}
			_, _ = readAcpWireFrame(bufio.NewReader(conn))
			_ = conn.Close()
			// Remove the socket before releasing the lifetime lock, mirroring
			// a provider still shutting down or a deleted socket on a live bridge.
			_ = listener.Close()
			_ = os.Remove(socket)
			time.Sleep(120 * time.Millisecond)
			releasing.Store(true)
			release()
		}()

		err = requestAcpBridgeStopAndWait(bridgeID)
		if err != nil {
			t.Fatalf("requestAcpBridgeStopAndWait = %v, want nil after lock release", err)
		}
		if !releasing.Load() {
			t.Fatal("requestAcpBridgeStopAndWait returned before lifetime lock was released")
		}
		<-done
	})

	t.Run("times out while lifetime lock remains held", func(t *testing.T) {
		t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
		previousWait := acpStopWaitTimeout
		acpStopWaitTimeout = 150 * time.Millisecond
		t.Cleanup(func() { acpStopWaitTimeout = previousWait })

		const bridgeID = "abcdef1234567890abcdef1234567890"
		socket, err := acpSocketPath(bridgeID)
		if err != nil {
			t.Fatal(err)
		}
		release := holdAcpBridgeLifetime(socket)
		t.Cleanup(release)
		listener, err := net.Listen("unix", socket)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = listener.Close() })
		go func() {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			_, _ = readAcpWireFrame(bufio.NewReader(conn))
			_ = conn.Close()
			_ = listener.Close()
			_ = os.Remove(socket)
		}()

		if err := requestAcpBridgeStopAndWait(bridgeID); !errors.Is(err, errAcpBridgeStopTimeout) {
			t.Fatalf("requestAcpBridgeStopAndWait = %v, want %v", err, errAcpBridgeStopTimeout)
		}
	})

	t.Run("times out when lifetime lock cannot be checked", func(t *testing.T) {
		t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
		previousWait := acpStopWaitTimeout
		acpStopWaitTimeout = 150 * time.Millisecond
		t.Cleanup(func() { acpStopWaitTimeout = previousWait })

		const bridgeID = "fedcba0987654321fedcba0987654321"
		socket, err := acpSocketPath(bridgeID)
		if err != nil {
			t.Fatal(err)
		}
		lifetime := acpBridgeLifetimePath(socket)
		if err := os.WriteFile(lifetime, nil, 0); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			_ = os.Chmod(lifetime, 0o600)
			_ = os.Remove(lifetime)
		})
		if file, err := os.OpenFile(lifetime, os.O_RDWR, 0); err == nil {
			_ = file.Close()
			t.Skip("current user bypasses file permissions")
		}
		listener, err := net.Listen("unix", socket)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = listener.Close() })
		go func() {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			_, _ = readAcpWireFrame(bufio.NewReader(conn))
			_ = conn.Close()
			_ = listener.Close()
			_ = os.Remove(socket)
		}()

		if err := requestAcpBridgeStopAndWait(bridgeID); !errors.Is(err, errAcpBridgeStopTimeout) {
			t.Fatalf("requestAcpBridgeStopAndWait = %v, want %v", err, errAcpBridgeStopTimeout)
		}
	})

	t.Run("treats ENOTCONN on a closing listener as hangup", func(t *testing.T) {
		if !isAcpHangup(&net.OpError{Op: "write", Net: "unix", Err: &os.SyscallError{Syscall: "write", Err: syscall.ENOTCONN}}) {
			t.Fatal("expected ENOTCONN write error to count as an ACP bridge hangup")
		}
	})
}

func TestAcpStopWaitCommandWaitsForProviderExit(t *testing.T) {
	if id, ok := os.LookupEnv("MONKEYMUX_ACP_STOP_WAIT_CLI_BRIDGE"); ok {
		acpCommand([]string{"stop", "--wait", id})
		os.Exit(0)
	}
	tempDir := t.TempDir()
	ready := filepath.Join(tempDir, "provider-ready")
	marker := filepath.Join(tempDir, "provider-exited")
	bridge, cleanup := startTestAcpBridge(
		t,
		fmt.Sprintf("trap 'sleep 0.15; touch %s; exit 0' TERM; touch %s; while :; do sleep 0.05; done", marker, ready),
	)
	t.Cleanup(cleanup)
	runtimeRoot := os.Getenv("XDG_RUNTIME_DIR")
	readyDeadline := time.Now().Add(3 * time.Second)
	for {
		if _, err := os.Stat(ready); err == nil {
			break
		}
		if !time.Now().Before(readyDeadline) {
			t.Fatal("provider did not install TERM trap in time")
		}
		time.Sleep(10 * time.Millisecond)
	}
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestAcpStopWaitCommandWaitsForProviderExit$")
	cmd.Env = append(os.Environ(), "XDG_RUNTIME_DIR="+runtimeRoot, "MONKEYMUX_ACP_STOP_WAIT_CLI_BRIDGE="+bridge.id)
	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	if err := cmd.Run(); err != nil {
		t.Fatalf("acp stop --wait %s = %v, stdout %q; want success", bridge.id, err, stdout.String())
	}
	var message acpWireMessage
	if err := json.Unmarshal(stdout.Bytes(), &message); err != nil {
		t.Fatalf("acp stop --wait stdout %q: %v", stdout.String(), err)
	}
	if message.Version != acpBridgeProtocolVersion || message.Type != "stopped" || message.BridgeID != bridge.id {
		t.Fatalf("acp stop --wait = %+v, want stopped", message)
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("provider exit marker missing after acp stop --wait returned: %v", err)
	}
	if _, err := os.Lstat(socket); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("socket still exists after acp stop --wait: %v", err)
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeAbsent {
		t.Fatalf("lifetime probe after acp stop --wait = %v, want absent", got)
	}
}

func TestRequestAcpBridgeStopAndWaitPreservesStatusFailures(t *testing.T) {
	previousTimeout := acpRequestTimeout
	acpRequestTimeout = 150 * time.Millisecond
	t.Cleanup(func() { acpRequestTimeout = previousTimeout })
	for _, response := range []string{"", "invalid\n", `{"version":1,"type":"status"}` + "\n",
		`{"version":1,"type":"error","bridge":{}}` + "\n",
		`{"version":2,"type":"status","bridge":{}}` + "\n"} {
		t.Run(response, func(t *testing.T) {
			t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
			bridge := newTestAcpBridge()
			socket, err := acpSocketPath(bridge.id)
			if err != nil {
				t.Fatal(err)
			}
			listener, err := net.Listen("unix", socket)
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			done := make(chan struct{})
			go func() {
				defer close(done)
				for {
					conn, err := listener.Accept()
					if err != nil {
						return
					}
					_ = conn.SetDeadline(time.Now().Add(2 * socketTimeout))
					message, err := readAcpWireFrame(bufio.NewReader(conn))
					if err == nil && message.Command == "status" {
						if response == "" {
							_, _ = io.Copy(io.Discard, conn)
						} else {
							_, _ = io.WriteString(conn, response)
						}
					}
					_ = conn.Close()
				}
			}()
			server := newMuxServer("test")
			server.windows = []*muxWindow{{id: "@1", nativeAcpBridgeID: bridge.id}}
			server.activeID = "@1"
			for _, stop := range []func() error{
				func() error { return requestAcpBridgeStopAndWait(bridge.id) },
				func() error {
					shutdown, err := server.closeWindow("@1")
					if shutdown || server.windows[0].closed || server.windows[0].closing {
						t.Error("status failure did not preserve a retryable window")
					}
					return err
				},
			} {
				started := time.Now()
				err := stop()
				if err == nil {
					t.Fatal("status failure was treated as successful shutdown")
				}
				if response == "" {
					var timeout net.Error
					if !errors.As(err, &timeout) || !timeout.Timeout() {
						t.Fatalf("status error = %v, want preserved timeout", err)
					}
				}
				if response == "invalid\n" {
					var syntax *json.SyntaxError
					if !errors.As(err, &syntax) {
						t.Fatalf("status error = %v, want preserved JSON error", err)
					}
				}
				if time.Since(started) > acpRequestTimeout+time.Second {
					t.Error("status request exceeded its deadline")
				}
			}
			_ = listener.Close()
			<-done
			if _, err := server.closeWindow("@1"); err != nil {
				t.Fatalf("retry after bridge disappeared: %v", err)
			}
		})
	}
}

func TestCloseNativeWindowPreservesRetryableWindowOnStopReplyFailures(t *testing.T) {
	previousTimeout := acpRequestTimeout
	acpRequestTimeout = 150 * time.Millisecond
	t.Cleanup(func() { acpRequestTimeout = previousTimeout })

	for _, response := range []string{
		"",
		"invalid\n",
		`{"version":1,"type":"error","error":"refused"}` + "\n",
		`{"version":1,"type":"status"}` + "\n",
		`{"version":2,"type":"stopping"}` + "\n",
		`{"version":1,"type":"stopping","bridgeId":"00000000000000000000000000000000"}` + "\n",
	} {
		t.Run(response, func(t *testing.T) {
			t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
			bridge := newTestAcpBridge()
			socket, err := acpSocketPath(bridge.id)
			if err != nil {
				t.Fatal(err)
			}
			listener, err := net.Listen("unix", socket)
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			done := make(chan struct{})
			go func() {
				defer close(done)
				for {
					conn, err := listener.Accept()
					if err != nil {
						return
					}
					_ = conn.SetDeadline(time.Now().Add(2 * socketTimeout))
					message, err := readAcpWireFrame(bufio.NewReader(conn))
					if err == nil && message.Command == "stop" {
						if response == "" {
							_, _ = io.Copy(io.Discard, conn)
						} else {
							_, _ = io.WriteString(conn, response)
						}
					}
					_ = conn.Close()
				}
			}()
			server := newMuxServer("test")
			server.windows = []*muxWindow{{id: "@1", nativeAcpBridgeID: bridge.id}}
			server.activeID = "@1"

			started := time.Now()
			shutdown, err := server.closeWindow("@1")
			if err == nil {
				t.Fatal("bad stop reply was treated as successful shutdown")
			}
			if shutdown || server.windows[0].closed || server.windows[0].closing {
				t.Fatal("bad stop reply did not preserve a retryable window")
			}
			if response == "" {
				var timeout net.Error
				if !errors.As(err, &timeout) || !timeout.Timeout() {
					t.Fatalf("stop error = %v, want preserved timeout", err)
				}
			}
			if response == "invalid\n" {
				var syntax *json.SyntaxError
				if !errors.As(err, &syntax) {
					t.Fatalf("stop error = %v, want preserved JSON error", err)
				}
			}
			if time.Since(started) > acpRequestTimeout+time.Second {
				t.Error("stop request exceeded its deadline")
			}

			_ = listener.Close()
			<-done
			if _, err := server.closeWindow("@1"); err != nil {
				t.Fatalf("retry after bridge disappeared: %v", err)
			}
		})
	}
}

func TestCloseNativeWindowWaitsForLegacyBridgeWithoutAsyncStopCapability(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	previousWait := acpStopWaitTimeout
	acpStopWaitTimeout = 2 * time.Second
	t.Cleanup(func() { acpStopWaitTimeout = previousWait })

	bridge := newTestAcpBridge()
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	release := holdAcpBridgeLifetime(socket)
	var released atomic.Bool
	listener, err := net.Listen("unix", socket)
	if err != nil {
		release()
		t.Fatal(err)
	}
	done := make(chan struct{})
	t.Cleanup(func() {
		_ = listener.Close()
		<-done
	})
	go func() {
		defer close(done)
		conn, err := listener.Accept()
		if err != nil {
			release()
			return
		}
		message, readErr := readAcpWireFrame(bufio.NewReader(conn))
		if readErr == nil && message.Command == "stop" {
			// Simulate a 0.1.303 bridge: acknowledges "stopping" without
			// advertising async_stop, then finishes shutdown later.
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version:  acpBridgeProtocolVersion,
				Type:     "stopping",
				BridgeID: bridge.id,
			})
		}
		_ = conn.Close()
		_ = listener.Close()
		_ = os.Remove(socket)
		time.Sleep(150 * time.Millisecond)
		released.Store(true)
		release()
	}()

	server := newMuxServer("legacy-upgrade")
	server.windows = []*muxWindow{{id: "@1", nativeAcpBridgeID: bridge.id}}
	server.activeID = "@1"

	if _, err := server.closeWindow("@1"); err != nil {
		t.Fatalf("closeWindow on legacy bridge = %v, want nil after exit", err)
	}
	if !released.Load() {
		t.Fatal("closeWindow retired a legacy bridge before its lifetime lock released")
	}
}

func TestGCAcpArtifactsPreservesUnconfirmedSockets(t *testing.T) {
	for _, state := range []string{"live", "abandoned", "live_without_identity", "abandoned_without_identity", "runtime_error", "permission"} {
		t.Run(state, func(t *testing.T) {
			runtimeRoot := shortUnixSocketDir(t)
			t.Setenv("XDG_RUNTIME_DIR", runtimeRoot)
			socket, err := acpSocketPath(newTestAcpBridge().id)
			if err != nil {
				t.Fatal(err)
			}
			listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
			if err != nil {
				t.Fatal(err)
			}
			listener.SetUnlinkOnClose(false)
			defer listener.Close()
			switch state {
			case "abandoned", "abandoned_without_identity":
				_ = listener.Close()
			case "runtime_error":
				t.Setenv("XDG_RUNTIME_DIR", socket)
			case "permission":
				private := filepath.Join(runtimeRoot, "private")
				if err := os.Mkdir(private, 0o700); err != nil {
					t.Fatal(err)
				}
				target, err := filepath.Abs(filepath.Join(private, "bridge.sock"))
				if err != nil {
					t.Fatal(err)
				}
				if err := os.Rename(socket, target); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(target, socket); err != nil {
					t.Fatal(err)
				}
				if err := os.Chmod(private, 0); err != nil {
					t.Fatal(err)
				}
				defer os.Chmod(private, 0o700)
				conn, err := dialAcpBridge(newTestAcpBridge().id)
				if err == nil {
					_ = conn.Close()
					t.Skip("current user bypasses directory permissions")
				}
				if !errors.Is(err, os.ErrPermission) {
					t.Fatalf("dial = %v, want permission error", err)
				}
			}
			if strings.HasSuffix(state, "_without_identity") {
				// Windows cannot identify socket inodes. Exercise its fallback
				// against real Unix sockets, including a still-live listener.
				identityRequested := false
				gcAcpArtifactsWithSocketIdentity(filepath.Dir(socket), func(path string) (socketIdentity, error) {
					identityRequested = true
					if path != socket {
						t.Fatalf("identity path = %q, want %q", path, socket)
					}
					return socketIdentity{}, errors.New("windows socket identity unavailable")
				})
				if !identityRequested {
					t.Fatal("GC did not attempt socket identity lookup")
				}
			} else {
				gcAcpArtifacts(filepath.Dir(socket))
			}
			_, err = os.Lstat(socket)
			if state == "abandoned" || state == "abandoned_without_identity" {
				if !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("abandoned socket remains: %v", err)
				}
			} else if err != nil {
				t.Fatalf("unconfirmed socket was removed: %v", err)
			}
		})
	}
}

func TestAcpWireFramingRoundTrip(t *testing.T) {
	t.Parallel()
	var buffer bytes.Buffer
	want := acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "input",
		BridgeID: "0123456789abcdef0123456789abcdef",
		Data:     json.RawMessage(`{"jsonrpc":"2.0","method":"session/prompt"}`),
	}
	if err := writeAcpWireFrame(&buffer, want); err != nil {
		t.Fatal(err)
	}
	got, err := readAcpWireFrame(bufio.NewReader(&buffer))
	if err != nil {
		t.Fatal(err)
	}
	if got.Type != want.Type || got.BridgeID != want.BridgeID ||
		!bytes.Equal(got.Data, want.Data) {
		t.Fatalf("wire frame = %#v, want %#v", got, want)
	}
	want.Data = nil
	base, err := json.Marshal(want)
	if err != nil {
		t.Fatal(err)
	}
	for _, size := range []int{acpMaxFrameBytes - 1, acpMaxFrameBytes, acpMaxFrameBytes + 1} {
		want.Type = strings.Repeat("x", size-len(base)+len("input"))
		buffer.Reset()
		err := writeAcpWireFrame(&buffer, want)
		if size >= acpMaxFrameBytes {
			if err == nil || buffer.Len() != 0 {
				t.Fatalf("accepted oversized JSON payload of %d bytes", size)
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		if _, err := readAcpWireFrame(bufio.NewReader(&buffer)); err != nil {
			t.Fatal(err)
		}
	}

}

func TestAcpAdaptiveReplayPolicy(t *testing.T) {
	t.Parallel()
	tests := []struct {
		name                  string
		mode                  string
		lastAck               uint64
		replayBytes           int
		replayIncomplete      bool
		containsClientRequest bool
		transcriptTail        bool
		want                  string
	}{
		{name: "short complete replay stays direct", mode: "adaptive", replayBytes: acpAdaptiveReplayMaxBytes, want: "direct"},
		{name: "transcript tail client takes the tail", mode: "adaptive", transcriptTail: true, want: "pending"},
		{name: "large replay becomes pending-only", mode: "adaptive", replayBytes: acpAdaptiveReplayMaxBytes + 1, want: "pending"},
		{name: "incomplete replay becomes pending-only", mode: "adaptive", replayIncomplete: true, want: "pending"},
		{name: "historical client request becomes pending-only", mode: "adaptive", containsClientRequest: true, want: "pending"},
		{name: "explicit pending remains supported", mode: "pending", replayBytes: 1, want: "pending"},
		{name: "nonzero ack always resumes strictly", mode: "adaptive", lastAck: 1, replayBytes: acpReplayMaxBytes, want: ""},
		{name: "unknown mode stays ordinary", mode: "unknown", replayBytes: acpReplayMaxBytes, want: ""},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			hello := acpWireMessage{ReplayMode: test.mode, LastAck: test.lastAck}
			if test.transcriptTail {
				hello.Capabilities = []string{"transcript_tail"}
			}
			got := replayModeForAttach(
				hello,
				test.replayBytes,
				test.replayIncomplete,
				test.containsClientRequest,
			)
			if got != test.want {
				t.Fatalf("replayModeForAttach() = %q, want %q", got, test.want)
			}
		})
	}
}

func TestAcpResolvedClientRequestRemainsUnsafeForDirectReplay(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","id":"permission-1","method":"session/request_permission"}`),
		"",
		nil,
	)
	bridge.mu.Lock()
	bridge.releasePendingReplayLocked(`"permission-1"`)
	replay := append([]acpReplayEvent(nil), bridge.replay...)
	bridge.mu.Unlock()

	if len(replay) != 1 || replay[0].pendingID != "" {
		t.Fatalf("resolved replay = %#v, want retained non-pending event", replay)
	}
	if !replayContainsClientRequest(replay) {
		t.Fatal("resolved client request was incorrectly marked safe for direct replay")
	}
}

func TestAcpCachedInitializeResponseAvoidsDuplicateProviderRequest(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	providerInput := &testWriteCloser{}
	bridge.stdin = providerInput
	firstInitialize := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`)
	for _, response := range []string{
		`{"id":1}`, `{"id":1,"result":null}`, `{"id":"1","result":{}}`,
		`{"id":1,"result":{},"error":null}`, `{"id":1,"error":{"code":-1}}`,
	} {
		bridge := newTestAcpBridge()
		bridge.trackClientRequest(parseAcpEnvelope(firstInitialize))
		bridge.publish("output", json.RawMessage(response), "", nil)
		if got := bridge.cachedInitializeResponse(parseAcpEnvelope(firstInitialize)); got != nil {
			t.Fatalf("cached unsuccessful or mismatched initialize %s: %s", response, got)
		}
	}
	if _, ok := bridge.trackClientRequest(parseAcpEnvelope(firstInitialize)); !ok {
		t.Fatal("first initialize request was not tracked")
	}
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}`),
		"",
		nil,
	)

	peer, reader := attachTestClient(t, bridge, acpWireMessage{LastAck: 1})
	if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" {
		t.Fatalf("first attach frame = %#v, want hello", hello)
	}
	secondInitialize := json.RawMessage(`{"jsonrpc":"2.0","id":"reattach","method":"initialize","params":{}}`)
	if err := writeAcpWireFrame(peer, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "input",
		BridgeID: bridge.id,
		Data:     secondInitialize,
	}); err != nil {
		t.Fatal(err)
	}
	response := readTestAcpFrame(t, reader, peer)
	var envelope struct {
		ID     string `json:"id"`
		Result struct {
			ProtocolVersion int `json:"protocolVersion"`
		} `json:"result"`
	}
	if response.Type != "output" || json.Unmarshal(response.Data, &envelope) != nil ||
		envelope.ID != "reattach" || envelope.Result.ProtocolVersion != 1 {
		t.Fatalf("cached initialize response = %#v / %#v", response, envelope)
	}
	if providerInput.Len() != 0 {
		t.Fatalf("duplicate initialize reached provider: %q", providerInput.String())
	}
}

func TestAcpAttachQueuesHelloBeforeConcurrentLiveEvent(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	peer, primed, release, attachDone := startPrimedTestAttach(t, bridge)
	defer finishPrimedTestAttach(t, peer, release, attachDone)
	<-primed

	published := make(chan struct{})
	go func() {
		bridge.publish(
			"output",
			json.RawMessage(`{"jsonrpc":"2.0","method":"live"}`),
			"",
			nil,
		)
		close(published)
	}()
	close(release)
	<-published

	reader := bufio.NewReader(peer)
	hello := readTestAcpFrame(t, reader, peer)
	live := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" {
		t.Fatalf("first attach frame = %#v, want hello", hello)
	}
	if live.Type != "output" || live.Sequence != 1 {
		t.Fatalf("second attach frame = %#v, want live sequence 1", live)
	}
}

func TestAcpAttachQueuesReplayBeforeConcurrentLiveEvent(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"one"}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"two"}`), "", nil)
	peer, primed, release, attachDone := startPrimedTestAttach(t, bridge)
	defer finishPrimedTestAttach(t, peer, release, attachDone)
	<-primed

	published := make(chan struct{})
	go func() {
		bridge.publish(
			"output",
			json.RawMessage(`{"jsonrpc":"2.0","method":"live"}`),
			"",
			nil,
		)
		close(published)
	}()
	close(release)
	<-published

	reader := bufio.NewReader(peer)
	frames := []acpWireMessage{
		readTestAcpFrame(t, reader, peer),
		readTestAcpFrame(t, reader, peer),
		readTestAcpFrame(t, reader, peer),
		readTestAcpFrame(t, reader, peer),
	}
	if frames[0].Type != "hello" {
		t.Fatalf("first attach frame = %#v, want hello", frames[0])
	}
	for index, sequence := range []uint64{1, 2, 3} {
		frame := frames[index+1]
		if frame.Type != "output" || frame.Sequence != sequence {
			t.Fatalf(
				"attach frame %d = %#v, want output sequence %d",
				index+1,
				frame,
				sequence,
			)
		}
	}
}

func TestAcpAdaptiveAttachEchoesDirectForSafeShortReplay(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","method":"session/update"}`),
		"",
		nil,
	)
	peer, reader := attachTestClient(t, bridge, acpWireMessage{ReplayMode: "adaptive"})
	hello := readTestAcpFrame(t, reader, peer)
	replayed := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" || hello.ReplayMode != "direct" {
		t.Fatalf("adaptive hello = %#v, want direct replay", hello)
	}
	if replayed.Type != "output" || replayed.Sequence != 1 {
		t.Fatalf("adaptive direct replay = %#v, want output sequence 1", replayed)
	}
}

func TestAcpChildAssociationRetainsRoutingFieldsAndLiveState(t *testing.T) {
	b := newTestAcpBridge()
	raw := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"subagent_update","sessionId":"child","title":"private","state":{"state":"running"}}}}`)
	b.publish("output", raw, "", nil)
	b.publish("output", raw, "", nil)
	if len(b.childAssociations) != 1 {
		t.Fatalf("got %d child associations", len(b.childAssociations))
	}
	encoded, err := json.Marshal(b.childAssociations[0])
	if err != nil || string(encoded) != `{"sessionId":"parent","update":{"sessionUpdate":"subagent_update","sessionId":"child","state":{"state":"running"},"title":"private"}}` {
		t.Fatalf("unexpected routing snapshot %s, %v", encoded, err)
	}
}

func TestAcpSiblingForkRetainsChildrenWhenOriginalRootIsFull(t *testing.T) {
	b := newTestAcpBridge()
	announce := func(parent, child string) bool {
		raw := fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"subagent_update","sessionId":%q,"cwd":"/work"}}}`, parent, child)
		if !b.publish("output", json.RawMessage(raw), "", nil) {
			t.Fatal("failed to publish child")
		}
		return b.replay[len(b.replay)-1].message.childAnnouncement
	}

	// The first child arrives while the root's identity is still provisional.
	announce("root", "first")
	b.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"id":1,"method":"session/fork","params":{"sessionId":"root"}}`)))
	b.publish("output", json.RawMessage(`{"id":1,"result":{"sessionId":"fork"}}`), "", nil)
	for i := 1; i < acpMaxChildrenPerRoot; i++ {
		if !announce("first", fmt.Sprintf("descendant-%d", i)) {
			t.Fatal("root filled before its limit")
		}
	}
	if announce("root", "extra") || announce("fork", "first") {
		t.Fatal("unretained announcement marked as primed")
	}
	if !announce("fork", "sibling-child") || !announce("sibling-child", "nested") {
		t.Fatal("sibling fork lost its child snapshots")
	}
	last := b.childAssociations[len(b.childAssociations)-1]
	if last.Parent != "sibling-child" || last.root != "fork" || string(last.Update.Cwd) != `"/work"` {
		t.Fatalf("incorrect nested workspace: %+v", last)
	}

	for i := range acpMaxChildrenPerRoot {
		if !announce(fmt.Sprintf("unknown-%d", i), fmt.Sprintf("other-%d", i)) {
			t.Fatal("provisional allowance did not reset after confirming root")
		}
	}
	if announce("another-unknown", "overflow") || !announce("fork", "next") {
		t.Fatal("provisional allowance must be bounded independently of confirmed forks")
	}
}

func TestAcpChildWorkspaceReplayPreservesLatestLiveRoots(t *testing.T) {
	bridge := newTestAcpBridge()
	announce := func(parent, child, cwd string) {
		raw := fmt.Sprintf(`{"jsonrpc":"2.0","id":null,"method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"subagent_update","sessionId":%q,"cwd":%q}}}`, parent, child, cwd)
		if !bridge.publish("output", json.RawMessage(raw), "", nil) {
			t.Fatal("notification rejected")
		}
	}
	announce("root", "child", "/repo/work")
	announce("child", "nested", "/repo/work/nested")
	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"root"}}`)))
	announce("child", "nested", "/repo")
	if !bridge.replay[len(bridge.replay)-1].message.HistoricalChild || string(bridge.childAssociations[1].Update.Cwd) != `"/repo/work/nested"` {
		t.Fatal("history replaced the nested child's workspace")
	}
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{}}`), "", nil)
	announce("child", "nested", "/repo/next")
	if bridge.pendingReplayEvents != 0 || bridge.replay[len(bridge.replay)-1].message.HistoricalChild || string(bridge.childAssociations[1].Update.Cwd) != `"/repo/next"` {
		t.Fatal("live null-ID update was retained as a request or lost its workspace")
	}
}

func TestAcpFreshAttachSkipsHistoricalReplayButKeepsPending(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"subagent_update","sessionId":"child","cwd":"/repo/work","title":"Old title"}}}`), "", nil)
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","method":"historical"}`),
		"",
		nil,
	)
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","id":"permission-1","method":"session/request_permission","params":{"sessionId":"child"}}`),
		"",
		nil,
	)

	server, peer := net.Pipe()
	primed := make(chan struct{})
	release := make(chan struct{})
	bridge.beforeClientVisible = func() {
		close(primed)
		<-release
	}
	attachDone := make(chan struct{})
	go func() {
		defer close(attachDone)
		bridge.handleAttach(
			server,
			bufio.NewReader(server),
			acpWireMessage{
				Version:    acpBridgeProtocolVersion,
				Type:       "hello",
				ReplayMode: "pending",
			},
		)
	}()
	defer finishPrimedTestAttach(t, peer, release, attachDone)
	<-primed
	close(release)

	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","method":"live"}`),
		"",
		nil,
	)

	reader := bufio.NewReader(peer)
	hello := readTestAcpFrame(t, reader, peer)
	association := readTestAcpFrame(t, reader, peer)
	pending := readTestAcpFrame(t, reader, peer)
	replayEnd := readTestAcpFrame(t, reader, peer)
	live := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" || hello.ReplayMode != "pending" ||
		hello.Bridge == nil || hello.Bridge.NextSequence != 3 {
		t.Fatalf("fresh attach hello = %#v", hello)
	}
	if association.Type != "output" || association.Sequence != 0 ||
		!bytes.Contains(association.Data, []byte(`"cwd":"/repo/work"`)) ||
		// The title names the child for a view that does not load history.
		!bytes.Contains(association.Data, []byte(`"title":"Old title"`)) {
		t.Fatalf("fresh attach child routing = %#v", association)
	}
	if pending.Type != "pending" || pending.Sequence != 0 ||
		!bytes.Contains(pending.Data, []byte("session/request_permission")) {
		t.Fatalf("fresh attach pending frame = %#v", pending)
	}
	if replayEnd.Type != "replay_end" || replayEnd.ReplayMode != "pending" {
		t.Fatalf("fresh attach replay end = %#v", replayEnd)
	}
	if live.Type != "output" || live.Sequence != 4 ||
		!bytes.Contains(live.Data, []byte("live")) {
		t.Fatalf("fresh attach live frame = %#v", live)
	}
}

func TestAcpReconnectPrimesCurrentChildWorkspaceBeforeOlderUpdates(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"first"}`), "", nil)
	for _, path := range []string{"/repo", "/repo/work"} {
		raw := fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"child","cwd":%q}}}`, path)
		bridge.publish("output", json.RawMessage(raw), "", nil)
	}
	peer, reader := attachTestClient(t, bridge, acpWireMessage{LastAck: 1})
	hello := readTestAcpFrame(t, reader, peer)
	current := readTestAcpFrame(t, reader, peer)
	old := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" || current.Sequence != 0 || !bytes.Contains(current.Data, []byte(`"cwd":"/repo/work"`)) ||
		old.Sequence != 2 || !old.HistoricalChild {
		t.Fatalf("unexpected reconnect order: %v %v %v", hello.Type, current.Sequence, old.Sequence)
	}
}

func TestAcpCompactReplayRetainsOnlyTranscriptAndOutstandingRequests(t *testing.T) {
	bridge := newTestAcpBridge()
	publish := func(raw string) {
		t.Helper()
		if !bridge.publish("output", json.RawMessage(raw), "", nil) {
			t.Fatal("publish failed")
		}
	}
	chunk := func(kind, text string) string {
		return fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":%q,"content":{"type":"text","text":%q}}}}`, kind, text)
	}
	// A transcript client gets the transcript, which includes it.
	early := chunk("agent_message_chunk", strings.Repeat("x", acpAdaptiveReplayMaxBytes/2))
	publish(early)
	first, second := chunk("user_message_chunk", "question"), chunk("agent_message_chunk", "answer")
	publish(first)
	publish(chunk("notice", "old notice"))
	publish(`{"jsonrpc":"2.0","id":42,"result":{}}`)
	publish(second)
	permission := `{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{}}`
	publish(permission)
	peer, reader := attachTestClient(t, bridge, acpWireMessage{ReplayMode: "adaptive", Capabilities: []string{"transcript_tail"}})
	hello := readTestAcpFrame(t, reader, peer)
	if hello.ReplayMode != "pending" {
		t.Fatalf("replay mode = %q", hello.ReplayMode)
	}
	for _, want := range []string{early, first, second, permission} {
		got := readTestAcpFrame(t, reader, peer)
		if got.Type != "pending" || got.Sequence != 0 || string(got.Data) != want {
			t.Fatalf("unexpected compact replay frame: %s", got.Type)
		}
	}
	if end := readTestAcpFrame(t, reader, peer); end.Type != "replay_end" {
		t.Fatalf("last frame = %s", end.Type)
	}
}

func TestAcpPendingReplayModeRequiresFreshAck(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","method":"one"}`),
		"",
		nil,
	)
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","method":"two"}`),
		"",
		nil,
	)

	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		LastAck:    1,
		ReplayMode: "pending",
	})
	hello := readTestAcpFrame(t, reader, peer)
	replayed := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" || hello.ReplayMode != "" {
		t.Fatalf("non-fresh hello = %#v, want ordinary replay", hello)
	}
	if replayed.Type != "output" || replayed.Sequence != 2 {
		t.Fatalf("non-fresh replay = %#v, want sequence 2", replayed)
	}
}

func TestAcpAttachPrimesMaximumPinnedReplay(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	pinnedCount := acpPendingReplayMaxEvents
	for index := range pinnedCount {
		request := json.RawMessage(fmt.Sprintf(
			`{"jsonrpc":"2.0","id":"permission-%d","method":"session/request_permission"}`,
			index,
		))
		if !bridge.publish("output", request, "", nil) {
			t.Fatalf("pending request %d was rejected below the limit", index)
		}
	}
	peer, primed, release, attachDone := startPrimedTestAttach(t, bridge)
	defer finishPrimedTestAttach(t, peer, release, attachDone)
	select {
	case <-primed:
	case <-time.After(time.Second):
		t.Fatal("attach blocked while priming pinned replay")
	}

	published := make(chan struct{})
	go func() {
		bridge.publish(
			"output",
			json.RawMessage(`{"jsonrpc":"2.0","method":"live"}`),
			"",
			nil,
		)
		close(published)
	}()
	close(release)
	<-published

	reader := bufio.NewReader(peer)
	hello := readTestAcpFrame(t, reader, peer)
	if hello.Type != "hello" {
		t.Fatalf("first attach frame = %#v, want hello", hello)
	}
	for sequence := uint64(1); sequence <= uint64(pinnedCount+1); sequence++ {
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type != "output" || frame.Sequence != sequence {
			t.Fatalf(
				"replay frame sequence %d = %#v, want ordered output",
				sequence,
				frame,
			)
		}
	}
}

func TestAcpPublishSerializesSequenceAndClientVisibility(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	client := &acpBridgeClient{
		id:   "client",
		send: make(chan acpWireMessage, 2),
		done: make(chan struct{}),
	}
	bridge.clients[client.id] = client

	firstVisible := make(chan struct{})
	releaseFirst := make(chan struct{})
	bridge.beforePublishVisible = func(message acpWireMessage) {
		if message.Sequence == 1 {
			close(firstVisible)
			<-releaseFirst
		}
	}

	firstDone := make(chan struct{})
	go func() {
		bridge.publish(
			"output",
			json.RawMessage(`{"jsonrpc":"2.0","method":"first"}`),
			"",
			nil,
		)
		close(firstDone)
	}()
	<-firstVisible

	secondStarted := make(chan struct{})
	secondDone := make(chan struct{})
	go func() {
		close(secondStarted)
		bridge.publish("state", nil, "exited", nil)
		close(secondDone)
	}()
	<-secondStarted
	select {
	case <-secondDone:
		t.Fatal("later publish became visible before the first publish")
	case <-time.After(25 * time.Millisecond):
	}

	close(releaseFirst)
	<-firstDone
	<-secondDone
	first := <-client.send
	second := <-client.send
	if first.Sequence != 1 || second.Sequence != 2 {
		t.Fatalf(
			"client sequence order = %d, %d, want 1, 2",
			first.Sequence,
			second.Sequence,
		)
	}
}

func TestAcpDetachedClientCannotReclaimWriter(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	if bridge.clientCanSend("detached") {
		t.Fatal("detached client was allowed to send")
	}
	if bridge.writerClientID != "" {
		t.Fatalf("detached client claimed writer role: %q", bridge.writerClientID)
	}
}

func TestAcpBridgeCapturesSessionIdentityForDurableListing(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.providerID = "builtin:pi-acp"
	bridge.cwd = "/repo"
	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(
		`{"jsonrpc":"2.0","id":7,"method":"session/new","params":{"cwd":"/repo"}}`,
	)))
	bridge.publish("output", json.RawMessage(
		`{"jsonrpc":"2.0","id":7,"result":{"sessionId":"session-7"}}`,
	), "", nil)

	info := bridge.snapshot()
	if info.ProviderID != "builtin:pi-acp" || info.SessionID != "session-7" ||
		info.Cwd != "/repo" {
		t.Fatalf("durable metadata = %#v", info)
	}
}

func TestAcpProviderExitWaitsForFinalOutputDrain(t *testing.T) {
	t.Parallel()
	cmd := newAcpProviderCommand("exit 0")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	bridge := newTestAcpBridge()
	bridge.cmd = cmd
	bridge.providerDone = make(chan struct{})
	bridge.providerOutputDone = make(chan struct{})

	waitDone := make(chan struct{})
	go func() {
		bridge.waitForProvider()
		close(waitDone)
	}()
	select {
	case <-bridge.providerDone:
	case <-time.After(time.Second):
		t.Fatal("provider process did not exit")
	}

	bridge.mu.Lock()
	replayBeforeDrain := len(bridge.replay)
	bridge.mu.Unlock()
	if replayBeforeDrain != 0 {
		t.Fatal("provider exit was published before stdout finished draining")
	}

	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","method":"final"}`),
		"",
		nil,
	)
	close(bridge.providerOutputDone)
	select {
	case <-waitDone:
	case <-time.After(time.Second):
		t.Fatal("provider exit was not published after stdout drained")
	}

	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if len(bridge.replay) != 2 {
		t.Fatalf("replay length = %d, want final output and exit", len(bridge.replay))
	}
	if bridge.replay[0].message.Type != "output" ||
		bridge.replay[0].message.Sequence != 1 ||
		bridge.replay[1].message.State != "exited" ||
		bridge.replay[1].message.Sequence != 2 {
		t.Fatalf("provider replay order = %#v", bridge.replay)
	}
}

func TestValidateAcpProviderEnvironmentDetectsLockedCursorKeychain(t *testing.T) {
	originalGOOS := acpRuntimeGOOS
	originalProbe := cursorAgentKeychainProbe
	t.Cleanup(func() {
		acpRuntimeGOOS = originalGOOS
		cursorAgentKeychainProbe = originalProbe
	})
	t.Setenv("CURSOR_API_KEY", "")
	t.Setenv("AGENT_CLI_CREDENTIAL_STORE", "")
	acpRuntimeGOOS = "darwin"
	cursorAgentKeychainProbe = func(context.Context) int { return 36 }

	if err := validateAcpProviderEnvironment(t.Context(), cursorAgentAcpProviderID); !errors.Is(err, errCursorAgentKeychainLocked) {
		t.Fatalf("locked Cursor keychain error = %v", err)
	}
	if err := validateAcpProviderEnvironment(t.Context(), "builtin:other"); err != nil {
		t.Fatalf("other provider inherited Cursor keychain error: %v", err)
	}
	cursorAgentKeychainProbe = func(context.Context) int { return 44 }
	if err := validateAcpProviderEnvironment(t.Context(), cursorAgentAcpProviderID); err != nil {
		t.Fatalf("missing Cursor credential was classified as locked: %v", err)
	}
	t.Setenv("CURSOR_API_KEY", "configured")
	cursorAgentKeychainProbe = func(context.Context) int { return 36 }
	if err := validateAcpProviderEnvironment(t.Context(), cursorAgentAcpProviderID); err != nil {
		t.Fatalf("API-key Cursor launch probed keychain: %v", err)
	}
}

func TestAcpProviderExitDrainsRealPipeBeforePublishingExit(t *testing.T) {
	t.Parallel()
	const outputCount = 300
	bridge, err := newAcpBridge(
		"0123456789abcdef0123456789abcdef",
		"",
		"test",
		`sleep 0.2; i=0; while [ "$i" -lt 300 ]; do printf '{"jsonrpc":"2.0","method":"final/%s"}\n' "$i"; i=$((i+1)); done`,
		".",
	)
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.stop()
	bridge.mu.Lock()
	bridge.beforePublishVisible = func(message acpWireMessage) {
		if message.Type == "output" {
			time.Sleep(100 * time.Microsecond)
		}
	}
	bridge.mu.Unlock()

	select {
	case <-bridge.providerDone:
	case <-time.After(2 * time.Second):
		t.Fatal("provider process did not exit")
	}
	select {
	case <-bridge.providerOutputDone:
	case <-time.After(2 * time.Second):
		t.Fatal("provider output did not finish draining")
	}

	deadline := time.Now().Add(time.Second)
	for {
		bridge.mu.Lock()
		outputs := 0
		for _, event := range bridge.replay {
			if event.message.Type == "output" {
				outputs++
			}
		}
		replay := append([]acpReplayEvent(nil), bridge.replay...)
		bridge.mu.Unlock()
		exitPublished :=
			len(replay) > 0 && replay[len(replay)-1].message.State == "exited"
		if exitPublished {
			if outputs != outputCount {
				t.Fatalf(
					"retained output frames = %d, want %d before exit",
					outputs,
					outputCount,
				)
			}
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("provider exit state was not published")
		}
		time.Sleep(time.Millisecond)
	}
}

func TestAcpPendingProviderRequestsAreBoundedByCount(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	for index := range acpPendingReplayMaxEvents {
		request := json.RawMessage(fmt.Sprintf(
			`{"jsonrpc":"2.0","id":"permission-%d","method":"session/request_permission"}`,
			index,
		))
		if !bridge.publish("output", request, "", nil) {
			t.Fatalf("pending request %d was rejected below the limit", index)
		}
	}
	overflow := json.RawMessage(
		`{"jsonrpc":"2.0","id":"overflow","method":"session/request_permission"}`,
	)
	if bridge.publish("output", overflow, "", nil) {
		t.Fatal("pending request above the count limit was retained")
	}

	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if len(bridge.pendingRequests) != acpPendingReplayMaxEvents {
		t.Fatalf(
			"pending request count = %d, want %d",
			len(bridge.pendingRequests),
			acpPendingReplayMaxEvents,
		)
	}
	if bridge.pendingReplayEvents != acpPendingReplayMaxEvents {
		t.Fatalf(
			"pending replay event count = %d, want %d",
			bridge.pendingReplayEvents,
			acpPendingReplayMaxEvents,
		)
	}
}

func TestAcpPendingProviderRequestsAreBoundedByBytes(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	if got := bridge.maxPendingReplayBytes(); got != acpPendingReplayMaxBytes {
		t.Fatalf("default pending replay byte cap = %d, want %d", got, acpPendingReplayMaxBytes)
	}
	if acpPendingReplayMaxBytes != acpReplayMaxBytes || acpPendingReplayMaxBytes <= acpMaxFrameBytes {
		t.Fatalf(
			"unexpected production byte limits: pending=%d replay=%d maxFrame=%d",
			acpPendingReplayMaxBytes,
			acpReplayMaxBytes,
			acpMaxFrameBytes,
		)
	}

	const byteCap = 4 * 1024
	bridge.pendingReplayMaxBytes = byteCap
	value := strings.Repeat("x", 1024)
	rejected := false
	for index := range acpPendingReplayMaxEvents {
		request := json.RawMessage(fmt.Sprintf(
			`{"jsonrpc":"2.0","id":"permission-%d","method":"session/request_permission","params":{"value":"%s"}}`,
			index,
			value,
		))
		if !bridge.publish("output", request, "", nil) {
			rejected = true
			break
		}
	}
	if !rejected {
		t.Fatal("pending request bytes were not bounded")
	}

	bridge.mu.Lock()
	usedBeforeExact := bridge.pendingReplayBytes
	eventsBeforeExact := bridge.pendingReplayEvents
	bridge.mu.Unlock()

	if usedBeforeExact <= 0 || usedBeforeExact > byteCap {
		t.Fatalf("pending replay bytes = %d, want in (0, %d]", usedBeforeExact, byteCap)
	}
	if eventsBeforeExact == 0 || eventsBeforeExact >= acpPendingReplayMaxEvents {
		t.Fatalf("pending replay events = %d, want byte limit before event limit (%d)", eventsBeforeExact, acpPendingReplayMaxEvents)
	}

	// Verify exact-fit acceptance at byteCap and rejection at byteCap+1.
	const exactTemplate = `{"jsonrpc":"2.0","id":"exact","method":"session/request_permission","params":{"value":"%s"}}`
	emptyExactBytes := len(fmt.Sprintf(exactTemplate, "")) + acpReplayEventOverheadBytes
	if pad := byteCap - usedBeforeExact - emptyExactBytes; pad >= 0 {
		exact := json.RawMessage(fmt.Sprintf(exactTemplate, strings.Repeat("y", pad)))
		if !bridge.publish("output", exact, "", nil) {
			t.Fatalf("request filling exact byte cap (%d) was rejected", byteCap)
		}
		overflow := json.RawMessage(`{"jsonrpc":"2.0","id":"overflow","method":"session/request_permission"}`)
		if bridge.publish("output", overflow, "", nil) {
			t.Fatal("request above exact byte cap was retained")
		}
	}

	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if bridge.pendingReplayBytes > byteCap {
		t.Fatalf(
			"pending replay bytes = %d, limit %d",
			bridge.pendingReplayBytes,
			byteCap,
		)
	}
	if bridge.pendingReplayEvents >= acpPendingReplayMaxEvents {
		t.Fatal("byte limit did not trigger before the event limit")
	}
	if len(bridge.pendingRequests) != bridge.pendingReplayEvents {
		t.Fatalf(
			"pending request map count = %d, replay event count = %d",
			len(bridge.pendingRequests),
			bridge.pendingReplayEvents,
		)
	}
}

type testWriteCloser struct {
	bytes.Buffer
}

func (*testWriteCloser) Close() error { return nil }

func startPrimedTestAttach(
	t *testing.T,
	bridge *acpBridge,
) (net.Conn, <-chan struct{}, chan struct{}, <-chan struct{}) {
	t.Helper()
	server, peer := net.Pipe()
	primed := make(chan struct{})
	release := make(chan struct{})
	bridge.beforeClientVisible = func() {
		close(primed)
		<-release
	}
	attachDone := make(chan struct{})
	go func() {
		defer close(attachDone)
		bridge.handleAttach(
			server,
			bufio.NewReader(server),
			acpWireMessage{Version: acpBridgeProtocolVersion, Type: "hello"},
		)
	}()
	return peer, primed, release, attachDone
}

func finishPrimedTestAttach(
	t *testing.T,
	peer net.Conn,
	release chan struct{},
	attachDone <-chan struct{},
) {
	t.Helper()
	select {
	case <-release:
	default:
		close(release)
	}
	_ = peer.Close()
	select {
	case <-attachDone:
	case <-time.After(time.Second):
		t.Error("primed attach did not stop")
	}
}

func TestAcpDetachedIdleClientStopsWriter(t *testing.T) {
	t.Parallel()
	server, peer := net.Pipe()
	defer peer.Close()
	client := &acpBridgeClient{
		id:   "client",
		conn: server,
		send: make(chan acpWireMessage, 1),
		done: make(chan struct{}),
	}
	bridge := &acpBridge{
		clients: map[string]*acpBridgeClient{client.id: client},
	}
	writerDone := make(chan struct{})
	go func() {
		bridge.writeClient(client)
		close(writerDone)
	}()

	bridge.detachClient(client.id)

	select {
	case <-writerDone:
	case <-time.After(time.Second):
		t.Fatal("idle detached client left its writer goroutine running")
	}
}

func TestAcpProviderReapGateBlocksWaitUntilGroupCleanup(t *testing.T) {
	t.Parallel()
	cmd := newAcpProviderCommand("sleep 30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	bridge := newTestAcpBridge()
	bridge.cmd = cmd
	bridge.providerDone = make(chan struct{})
	bridge.providerOutputDone = make(chan struct{})
	bridge.providerReapReady = make(chan struct{})
	close(bridge.providerOutputDone)

	go bridge.waitForProvider()
	select {
	case <-bridge.providerDone:
		t.Fatal("provider was reaped while its process group was still live")
	case <-time.After(50 * time.Millisecond):
	}

	bridge.stopProviderProcess()
	select {
	case <-bridge.providerDone:
	case <-time.After(time.Second):
		t.Fatal("provider was not reaped after group cleanup opened the gate")
	}
}

func TestAcpProviderExitCancelsDelayedForceStop(t *testing.T) {
	t.Parallel()
	cmd := newAcpProviderCommand("sleep 30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	forced := make(chan struct{}, 1)

	stopAcpProviderAfter(cmd, nil, 250*time.Millisecond, func(*exec.Cmd) {
		forced <- struct{}{}
	})
	_ = cmd.Wait()

	select {
	case <-forced:
		t.Fatal("force stop ran after the provider had exited")
	default:
	}
}

func TestAcpProviderWrapperExitStillForcesSurvivingProcessGroup(t *testing.T) {
	t.Parallel()
	readyPath := filepath.Join(t.TempDir(), "child-ready")
	cmd := newAcpProviderCommand(fmt.Sprintf( // nosemgrep
		"trap 'exit 0' TERM; "+
			"(trap '' TERM; : > %q; while :; do sleep 1; done) & wait",
		readyPath,
	))
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	forced := make(chan struct{}, 1)
	leaderReservedBeforeForce := false
	readyDeadline := time.Now().Add(time.Second)
	for {
		if _, err := os.Stat(readyPath); err == nil {
			break
		}
		if time.Now().After(readyDeadline) {
			forceStopAcpProvider(cmd)
			_ = cmd.Wait()
			t.Fatal("TERM-ignoring provider child did not start")
		}
		time.Sleep(10 * time.Millisecond)
	}

	stopAcpProviderAfter(cmd, nil, 100*time.Millisecond, func(cmd *exec.Cmd) {
		snapshot := inspectProcess(cmd.Process.Pid)
		leaderReservedBeforeForce = snapshot.known && !snapshot.running &&
			syscall.Kill(-cmd.Process.Pid, 0) == nil
		forced <- struct{}{}
		forceStopAcpProvider(cmd)
	})

	select {
	case <-forced:
	default:
		t.Fatal("wrapper exit skipped force-stop for a surviving process group")
	}
	if !leaderReservedBeforeForce {
		t.Fatal("provider group leader was not an unreaped zombie before force-stop")
	}
	deadline := time.Now().Add(time.Second)
	groupStopped := false
	for time.Now().Before(deadline) {
		live, err := acpProviderProcessGroupHasLiveMember(cmd)
		if err == nil && !live {
			groupStopped = true
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	_ = cmd.Wait()
	if !groupStopped {
		t.Fatal("provider process group survived force-stop")
	}
}

func TestAcpProviderForceWaitsForProcessGroupExit(t *testing.T) {
	t.Parallel()
	readyPath := filepath.Join(t.TempDir(), "async-force-child-ready")
	cmd := newAcpProviderCommand(fmt.Sprintf( // nosemgrep
		"trap 'exit 0' TERM; "+
			"(trap '' TERM; : > %q; while :; do sleep 1; done) & wait",
		readyPath,
	))
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	reaped := false
	defer func() {
		if reaped {
			return
		}
		forceStopAcpProvider(cmd)
		_ = cmd.Wait()
	}()
	readyDeadline := time.Now().Add(time.Second)
	for {
		if _, err := os.Stat(readyPath); err == nil {
			break
		}
		if time.Now().After(readyDeadline) {
			t.Fatal("TERM-ignoring provider child did not start")
		}
		time.Sleep(10 * time.Millisecond)
	}

	forced := make(chan struct{})
	stopDone := make(chan struct{})
	go func() {
		stopAcpProviderAfter(cmd, nil, 50*time.Millisecond, func(cmd *exec.Cmd) {
			close(forced)
			go func() {
				time.Sleep(100 * time.Millisecond)
				forceStopAcpProvider(cmd)
			}()
		})
		close(stopDone)
	}()
	select {
	case <-forced:
	case <-time.After(time.Second):
		t.Fatal("force-stop was not requested")
	}
	select {
	case <-stopDone:
		t.Fatal("provider stop returned before the process group exited")
	case <-time.After(50 * time.Millisecond):
	}
	select {
	case <-stopDone:
	case <-time.After(time.Second):
		t.Fatal("provider stop did not finish after the process group exited")
	}
	_ = cmd.Wait()
	reaped = true
}

func TestAcpConcurrentProviderWritesKeepFramesIntact(t *testing.T) {
	t.Parallel()
	providerInput, peer := net.Pipe()
	defer peer.Close()
	bridge := &acpBridge{stdin: providerInput}
	defer bridge.closeProviderInput()
	payloads := []json.RawMessage{
		json.RawMessage(`{"jsonrpc":"2.0","method":"first"}`),
		json.RawMessage(`{"jsonrpc":"2.0","method":"second"}`),
	}
	writerDone := make(chan error, len(payloads))
	for _, payload := range payloads {
		go func() { writerDone <- bridge.writeProvider(payload) }()
	}
	peer.SetReadDeadline(time.Now().Add(testHangGuard))
	reader := bufio.NewReader(peer)
	seen := make(map[string]bool)
	for range payloads {
		line, err := readBoundedAcpLine(reader)
		if err != nil {
			t.Fatal(err)
		}
		seen[string(line)] = true
	}
	for _, payload := range payloads {
		if !seen[string(payload)] {
			t.Fatalf("provider did not receive intact frame %s", payload)
		}
		select {
		case err := <-writerDone:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(testHangGuard):
			t.Fatal("provider write did not finish")
		}
	}
}

func TestAcpBridgeStartConnectListStatusAndStop(t *testing.T) {
	bridge, cleanup := startTestAcpBridge(t, "cat")
	defer cleanup()

	ids, err := listAcpBridgeIDs()
	if err != nil {
		t.Fatal(err)
	}
	if len(ids) != 1 || ids[0] != bridge.id {
		t.Fatalf("bridge IDs = %#v, want %q", ids, bridge.id)
	}
	status, err := acpBridgeStatus(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	if status.ID != bridge.id || status.State != "running" || status.CommandHash == "" {
		t.Fatalf("status = %#v", status)
	}

	conn, err := dialAcpBridge(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "hello",
		BridgeID: bridge.id,
	}); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(conn)
	hello := readTestAcpFrame(t, reader, conn)
	if hello.Type != "hello" || !hello.CanSend || hello.Bridge == nil {
		t.Fatalf("attach hello = %#v", hello)
	}
	if err := requestAcpBridgeStopAndWait(bridge.id); err != nil {
		t.Fatal(err)
	}
	select {
	case <-bridge.done:
	case <-time.After(time.Second):
		t.Fatal("bridge did not stop")
	}
}

func TestAcpReconnectReplaysAfterAck(t *testing.T) {
	bridge, cleanup := startTestAcpBridge(t, "cat")
	defer cleanup()
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"one"}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"two"}`), "", nil)

	conn, err := dialAcpBridge(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "hello",
		BridgeID: bridge.id,
		LastAck:  1,
	}); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(conn)
	_ = readTestAcpFrame(t, reader, conn) // hello
	replayed := readTestAcpFrame(t, reader, conn)
	if replayed.Type != "output" || replayed.Sequence != 2 {
		t.Fatalf("replayed event = %#v, want sequence 2", replayed)
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "ack",
		Ack:     replayed.Sequence,
	}); err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()

	conn, err = dialAcpBridge(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "hello",
		BridgeID: bridge.id,
		LastAck:  2,
	}); err != nil {
		t.Fatal(err)
	}
	reader = bufio.NewReader(conn)
	_ = readTestAcpFrame(t, reader, conn)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"three"}`), "", nil)
	next := readTestAcpFrame(t, reader, conn)
	if next.Type != "output" || next.Sequence != 3 {
		t.Fatalf("next event = %#v, want sequence 3", next)
	}
}

func TestAcpReplayRetainsManyTinyStreamingUpdates(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	const updates = 4096
	for range updates {
		bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"update"}`), "", nil)
	}
	if len(bridge.replay) != updates || bridge.replay[0].message.Sequence != 1 {
		t.Fatalf("retained replay = %d events from %d, want %d events from 1", len(bridge.replay), bridge.replay[0].message.Sequence, updates)
	}
}

func TestAcpReplayOverflowSignalsRetainedSequence(t *testing.T) {
	bridge, cleanup := startTestAcpBridge(t, "cat")
	defer cleanup()
	bridge.mu.Lock()
	bridge.nextSequence = 2
	bridge.appendReplayLocked(acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "output",
		BridgeID: bridge.id,
		Sequence: 2,
		Data:     json.RawMessage(`{"jsonrpc":"2.0","method":"update"}`),
	}, "", acpEventRoute{})
	bridge.mu.Unlock()
	conn, err := dialAcpBridge(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "hello",
		BridgeID: bridge.id,
	}); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(conn)
	_ = readTestAcpFrame(t, reader, conn)
	overflow := readTestAcpFrame(t, reader, conn)
	if overflow.Type != "overflow" || overflow.RetainedFrom != 2 {
		t.Fatalf("overflow = %#v, want retained sequence 2", overflow)
	}
}

func TestAcpPendingProviderRequestSurvivesDetachAndBlocksIdleCleanup(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.publish("output", json.RawMessage(
		`{"jsonrpc":"2.0","id":"permission-1","method":"session/request_permission"}`,
	), "", nil)
	bridge.lastActivity = time.Now().Add(-acpIdleTimeout - time.Second)
	pending := len(bridge.pendingRequests)
	if pending != 1 {
		t.Fatalf("pending request count = %d, want 1", pending)
	}
	if bridge.shouldIdleShutdown(time.Now()) {
		t.Fatal("pending provider request allowed idle shutdown")
	}
}

func TestAcpReplayRetainsPendingProviderRequest(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	permission := json.RawMessage(
		`{"jsonrpc":"2.0","id":"permission-1","method":"session/request_permission"}`,
	)
	bridge.publish("output", permission, "", nil)
	bridge.replay = append(bridge.replay, acpReplayEvent{
		message: acpWireMessage{Sequence: 2},
		bytes:   acpReplayMaxBytes,
	})
	bridge.replayBytes += acpReplayMaxBytes
	bridge.trimReplayLocked()
	found := false
	for _, event := range bridge.replay {
		if event.pendingID == `"permission-1"` &&
			bytes.Equal(event.message.Data, permission) {
			found = true
		}
	}
	if !found {
		t.Fatal("pending provider request was evicted from replay")
	}
	bridge.observeClientMessage(parseAcpEnvelope(json.RawMessage(
		`{"jsonrpc":"2.0","id":"permission-1","result":{"outcome":"selected"}}`,
	)))
	if len(bridge.pendingRequests) != 0 {
		t.Fatal("provider request remained pending after its real response")
	}
}

func TestAcpIdleCleanupRequiresTrueIdle(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.lastActivity = time.Now().Add(-acpIdleTimeout - time.Second)
	if !bridge.shouldIdleShutdown(time.Now()) {
		t.Fatal("true idle bridge was not eligible for cleanup")
	}
	bridge.inFlightTurns["turn"] = struct{}{}
	if bridge.shouldIdleShutdown(time.Now()) {
		t.Fatal("in-flight turn allowed idle shutdown")
	}
}

func TestCursorAcpProviderRejectsLockedKeychainBeforeLaunch(t *testing.T) {
	originalGOOS := acpRuntimeGOOS
	originalProbe := cursorAgentKeychainProbe
	t.Cleanup(func() {
		acpRuntimeGOOS = originalGOOS
		cursorAgentKeychainProbe = originalProbe
	})
	t.Setenv("CURSOR_API_KEY", "")
	t.Setenv("AGENT_CLI_CREDENTIAL_STORE", "")
	acpRuntimeGOOS = "darwin"
	cursorAgentKeychainProbe = func(context.Context) int { return 36 }

	bridge, err := newAcpBridge(
		"0123456789abcdef0123456789abcdef",
		cursorAgentAcpProviderID,
		"Cursor Agent",
		"exit 0",
		".",
	)
	if bridge != nil || !errors.Is(err, errCursorAgentKeychainLocked) {
		t.Fatalf("locked Cursor bridge = %#v, %v", bridge, err)
	}
}

func TestStartAcpBridgePreservesLockedKeychainError(t *testing.T) {
	originalGOOS := acpRuntimeGOOS
	originalProbe := cursorAgentKeychainProbe
	t.Cleanup(func() {
		acpRuntimeGOOS = originalGOOS
		cursorAgentKeychainProbe = originalProbe
	})
	t.Setenv("CURSOR_API_KEY", "")
	t.Setenv("AGENT_CLI_CREDENTIAL_STORE", "")
	acpRuntimeGOOS = "darwin"
	cursorAgentKeychainProbe = func(context.Context) int { return 36 }

	bridge, err := startAcpBridgeInProcess(
		context.Background(),
		cursorAgentAcpProviderID,
		"Cursor Agent",
		"exit 0",
		".",
		nil,
	)
	if bridge != nil || !errors.Is(err, errCursorAgentKeychainLocked) {
		t.Fatalf("locked Cursor start = %v, %v", bridge, err)
	}
}

func TestAcpProviderExitPublishesExitedState(t *testing.T) {
	dir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", dir)
	bridge, err := newAcpBridge(
		"0123456789abcdef0123456789abcdef",
		"",
		"test",
		"exit 7",
		".",
	)
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.stop()
	// The bridge records the exited state before it publishes the state
	// frame, so wait for the frame itself rather than the snapshot.
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if code := lastPublishedExitCode(bridge); code != nil {
			if *code != 7 {
				t.Fatalf("exit code = %d, want 7", *code)
			}
			if state := bridge.snapshot().State; state != "exited" {
				t.Fatalf("state = %q, want exited", state)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("provider exit was not published")
}

func TestAcpProviderCommandUsesPipesNotTerminal(t *testing.T) {
	t.Parallel()
	bridge, err := newAcpBridge(
		"0123456789abcdef0123456789abcdef",
		"",
		"test",
		"test ! -t 0 && test ! -t 1",
		".",
	)
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.stop()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if bridge.snapshot().State == "exited" {
			if code := lastPublishedExitCode(bridge); code == nil || *code != 0 {
				t.Fatalf("non-pipe provider exit = %#v", code)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("provider did not exit")
}

func TestReplayHasGapIncludesTrailingHighWaterGap(t *testing.T) {
	t.Parallel()
	replay := []acpReplayEvent{
		{message: acpWireMessage{Sequence: 3}},
		{message: acpWireMessage{Sequence: 4}},
	}
	if !replayHasGap(replay, 2, 6) {
		t.Fatal("expected missing trailing sequences 5-6 to be reported")
	}
	if replayHasGap(replay, 2, 4) {
		t.Fatal("contiguous replay through high-water was reported as incomplete")
	}
}

func TestReadProviderOutputFailsMalformedAndOversizedFrames(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name   string
		output string
	}{
		{name: "malformed", output: "not-json\n"},
		{name: "oversized", output: strings.Repeat("x", acpMaxFrameBytes+1) + "\n"},
		// Within the input limit, but escaping each U+2028 (3 UTF-8 bytes) to
		// \u2028 (6 bytes) takes the wrapped event past the wire limit.
		{name: "oversized once encoded", output: `"` + strings.Repeat("\u2028", acpMaxFrameBytes/5) + "\"\n"},
		// Within the input limit, but adding the bridge wire envelope takes it
		// past the wire limit.
		{name: "oversized once wrapped", output: `"` + strings.Repeat("x", acpMaxFrameBytes-10) + "\"\n"},
	} {
		t.Run(test.name, func(t *testing.T) {
			bridge := &acpBridge{
				state:        "running",
				providerDone: make(chan struct{}),
			}
			bridge.readProviderOutput(strings.NewReader(test.output))
			if bridge.state != "protocol_error" {
				t.Fatalf("state = %q, want protocol_error", bridge.state)
			}
			if len(bridge.replay) != 1 || bridge.replay[0].message.State != "protocol_error" {
				t.Fatalf("protocol failure replay = %#v", bridge.replay)
			}
		})
	}
}

func startTestAcpBridge(t *testing.T, command string) (*acpBridge, func()) {
	t.Helper()
	dir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", dir)
	id, err := newAcpBridgeID()
	if err != nil {
		t.Fatal(err)
	}
	bridge, err := newAcpBridge(id, "", "test", command, ".")
	if err != nil {
		t.Fatal(err)
	}
	errs := make(chan error, 1)
	go func() {
		errs <- serveAcpBridge(bridge)
	}()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if conn, err := dialAcpBridge(id); err == nil {
			_ = conn.Close()
			return bridge, func() {
				bridge.stop()
				select {
				case err := <-errs:
					if err != nil {
						t.Errorf("ACP serve: %v", err)
					}
				case <-time.After(time.Second):
					t.Error("ACP server did not stop")
				}
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	bridge.stop()
	t.Fatal("ACP socket did not start")
	return nil, nil
}

func TestAcpWaitRejectsInvalidStatusFrame(t *testing.T) {
	t.Parallel()
	for _, response := range []string{
		"invalid\n", "\n", `{"type":1}` + "\n",
		`{"version":1,"type":"status"}` + "\n",
		`{"version":1,"type":"error","bridge":{}}` + "\n",
		`{"version":2,"type":"status","bridge":{}}` + "\n",
	} {
		t.Run(response, func(t *testing.T) {
			polls := 0
			status := func(string) (acpBridgeInfo, error) {
				polls++
				if polls > acpWaitMaxFailures {
					t.Fatal("waiter kept polling invalid status frames")
				}
				client, server := net.Pipe()
				defer client.Close()
				done := make(chan struct{})
				go func() {
					defer close(done)
					defer server.Close()
					_ = server.SetDeadline(time.Now().Add(time.Second))
					request, err := readAcpWireFrame(bufio.NewReader(server))
					if err != nil || request.Command != "status" {
						t.Errorf("request = %+v, error = %v, want status only", request, err)
						return
					}
					_, _ = io.WriteString(server, response)
				}()
				info, err := acpBridgeStatusFromConn(client)
				<-done
				return info, err
			}
			// A ready clock avoids real polling delays while bounding a regression.
			ticks := make(chan time.Time)
			close(ticks)
			var output bytes.Buffer
			err := waitForAcpBridge("test", status, ticks, &output)
			var protocolErr *protocolFrameError
			if !errors.As(err, &protocolErr) {
				t.Fatalf("wait error = %v, want protocol error", err)
			}
			if polls != 1 {
				t.Fatalf("status polls = %d, want immediate exit after 1", polls)
			}
			if output.Len() != 0 {
				t.Fatalf("introduction printed without successful status: %q", output.String())
			}
		})
	}
}

func TestAcpWaitBoundsNonTransientFailures(t *testing.T) {
	t.Parallel()
	for _, failure := range []error{errors.New("status unavailable"), io.EOF, os.ErrPermission} {
		t.Run(failure.Error(), func(t *testing.T) {
			polls := 0
			var lastErr error
			status := func(string) (acpBridgeInfo, error) {
				polls++
				if polls > acpWaitMaxFailures {
					t.Fatal("waiter exceeded failure limit")
				}
				lastErr = fmt.Errorf("poll %d: %w", polls, failure)
				return acpBridgeInfo{}, lastErr
			}
			ticks := make(chan time.Time)
			close(ticks)
			if err := waitForAcpBridge("test", status, ticks, io.Discard); err == nil || err != lastErr {
				t.Fatalf("wait error = %v, want last error %v", err, lastErr)
			}
			if polls != acpWaitMaxFailures {
				t.Fatalf("status polls = %d, want %d", polls, acpWaitMaxFailures)
			}
		})
	}
}

func TestAcpWaitResetsFailuresAfterTransientTimeoutsAndSuccess(t *testing.T) {
	t.Parallel()
	for _, terminalState := range []string{"exited", "stopped", "protocol_error"} {
		t.Run(terminalState, func(t *testing.T) {
			var failures []error
			// Timeouts must not consume the bounded failure budget. A successful
			// status between two near-limit runs must reset that budget.
			for range 2 {
				for range acpWaitMaxFailures - 1 {
					failures = append(failures, io.EOF)
				}
				for range acpWaitMaxFailures + 1 {
					failures = append(failures, fmt.Errorf("status read: %w", os.ErrDeadlineExceeded))
				}
				failures = append(failures, nil)
			}
			var output bytes.Buffer
			polls := 0
			status := func(string) (acpBridgeInfo, error) {
				if polls >= len(failures) {
					t.Fatal("waiter polled after terminal status")
				}
				failure := failures[polls]
				polls++
				if polls <= len(failures)/2 && output.Len() != 0 {
					t.Fatal("introduction printed before first successful status")
				}
				state := "running"
				if polls == len(failures) {
					state = terminalState
				}
				return acpBridgeInfo{State: state, Provider: "Test agent"}, failure
			}
			ticks := make(chan time.Time)
			close(ticks)
			if err := waitForAcpBridge("test", status, ticks, &output); err != nil {
				t.Fatalf("wait error = %v, want recovery and normal exit", err)
			}
			if polls != len(failures) {
				t.Fatalf("status polls = %d, want %d", polls, len(failures))
			}
			if strings.Count(output.String(), "Native agent window: Test agent\r\n") != 1 {
				t.Fatalf("want exactly one introduction, got %q", output.String())
			}
		})
	}
}

type acpWaitTemporaryError struct{}

func (acpWaitTemporaryError) Error() string   { return "temporary network failure" }
func (acpWaitTemporaryError) Timeout() bool   { return false }
func (acpWaitTemporaryError) Temporary() bool { return true }

func TestAcpWaitClassifiesTransientStatusErrors(t *testing.T) {
	t.Parallel()
	for _, err := range []error{
		context.DeadlineExceeded, os.ErrDeadlineExceeded, syscall.ECONNRESET,
		syscall.EAGAIN, syscall.EWOULDBLOCK, syscall.EINTR, acpWaitTemporaryError{},
	} {
		t.Run(err.Error(), func(t *testing.T) {
			if !isTransientAcpStatusError(fmt.Errorf("status: %w", err)) {
				t.Fatalf("%v was not classified as transient", err)
			}
		})
	}
	for _, err := range []error{io.EOF, os.ErrPermission, errors.New("unknown failure")} {
		if isTransientAcpStatusError(err) {
			t.Errorf("%v was classified as transient", err)
		}
	}
}

func TestAcpWaitSurvivesTransientStatusTimeout(t *testing.T) {
	t.Parallel()
	const statusTimeout = 150 * time.Millisecond
	for _, timeoutRequest := range []int{0, 1} {
		t.Run(fmt.Sprintf("timeout request %d", timeoutRequest), func(t *testing.T) {
			t.Parallel()
			polls := 0
			status := func(string) (acpBridgeInfo, error) {
				index := polls
				polls++
				if polls > timeoutRequest+3 {
					t.Fatal("waiter polled after terminal status")
				}
				client, server := net.Pipe()
				defer client.Close()
				done := make(chan struct{})
				go func() {
					defer close(done)
					defer server.Close()
					_ = server.SetDeadline(time.Now().Add(2 * time.Second))
					request, err := readAcpWireFrame(bufio.NewReader(server))
					if err != nil || request.Command != "status" {
						t.Errorf("request = %+v, error = %v, want status only", request, err)
						return
					}
					if index == timeoutRequest {
						// Wait for the client's actual status deadline, then its close.
						_, _ = io.Copy(io.Discard, server)
						return
					}
					state := "running"
					if index == timeoutRequest+2 {
						state = "exited"
					}
					_ = writeAcpWireFrame(server, acpWireMessage{
						Version: acpBridgeProtocolVersion, Type: "status",
						Bridge: &acpBridgeInfo{State: state, Provider: "Test agent"},
					})
				}()
				// Keep generous headroom on positive polls so -race scheduling
				// cannot turn a healthy poll into an unexpected timeout.
				pollTimeout := 2 * time.Second
				if index == timeoutRequest {
					pollTimeout = statusTimeout
				}
				info, err := acpBridgeStatusFromConnWithTimeout(client, pollTimeout)
				_ = client.Close()
				<-done
				if index == timeoutRequest {
					var netErr net.Error
					if !errors.As(err, &netErr) || !netErr.Timeout() {
						t.Fatalf("status error = %v, want timeout", err)
					}
				}
				return info, err
			}
			ticker := time.NewTicker(15 * time.Millisecond)
			defer ticker.Stop()
			if err := waitForAcpBridge("test", status, ticker.C, io.Discard); err != nil {
				t.Fatalf("wait error = %v, want recovery and normal exit", err)
			}
			if polls != timeoutRequest+3 {
				t.Fatalf("status requests = %d, waiter exited before recovery", polls)
			}
		})
	}
}

func TestAcpAttachWithoutReplayTakesNoReaderHold(t *testing.T) {
	t.Parallel()
	// An attach before any provider output has no snapshot to drain, so it
	// must not leave replayReaders raised for the bridge's lifetime.
	bridge := newTestAcpBridge()
	peer, reader := attachTestClient(t, bridge, acpWireMessage{})
	if hello := readTestAcpFrame(t, reader, peer); hello.Type != "hello" {
		t.Fatalf("first attach frame = %#v, want hello", hello)
	}
	bridge.mu.Lock()
	readers := bridge.replayReaders
	bridge.mu.Unlock()
	if readers != 0 {
		t.Fatalf("replayReaders = %d after an attach with no replay, want 0", readers)
	}
}

func TestAcpTrimReplayLeavesSnapshotIntactWhileAttachDrains(t *testing.T) {
	t.Parallel()
	// An attach writer reads its replay snapshot without the lock, so a trim
	// that runs meanwhile must neither zero evicted slots nor compact into
	// the shared array.
	for _, pinned := range []bool{false, true} {
		t.Run(map[bool]string{false: "prefix", true: "compaction"}[pinned], func(t *testing.T) {
			bridge := newTestAcpBridge()
			for i := 0; i < 3; i++ {
				event := acpReplayEvent{
					message: acpWireMessage{Sequence: uint64(i + 1), Data: json.RawMessage(`{}`)},
					bytes:   acpReplayMaxBytes / 2,
				}
				if pinned && i == 0 {
					event.pendingID = "permission"
					bridge.pendingReplayEvents++
					bridge.pendingReplayBytes += event.bytes
				}
				bridge.replay = append(bridge.replay, event)
				bridge.replayBytes += event.bytes
			}
			snapshot := bridge.replay
			before := append([]acpReplayEvent(nil), snapshot...)
			bridge.replayReaders = 1
			bridge.trimReplayLocked()
			if !reflect.DeepEqual(snapshot, before) {
				t.Fatalf("trim rewrote the drained snapshot: %+v", snapshot)
			}
			var got []uint64
			for _, event := range bridge.replay {
				got = append(got, event.message.Sequence)
			}
			// Compaction keeps evicting below the ceiling, leaving only the pin.
			want := []uint64{2, 3}
			if pinned {
				want = []uint64{1}
			}
			if !reflect.DeepEqual(got, want) {
				t.Fatalf("retained sequences = %v, want %v", got, want)
			}
		})
	}
}

func TestAcpBridgeTracksSessionTitleAcrossUpdatesAndRenames(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()

	// Session setup binds the active session id.
	setupReq := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{}}`))
	bridge.trackClientRequest(setupReq)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"sess-1"}}`), "", nil)

	// session_info_update sets the title (sanitizing control characters/whitespace).
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"session_info_update","title":"Fix\n\tAny Agent   Title"}}}`), "", nil)
	bridge.mu.Lock()
	got := bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if got != "Fix Any Agent Title" {
		t.Fatalf("SessionTitle after session_info_update = %q, want %q", got, "Fix Any Agent Title")
	}

	// A patch omitting title preserves the previous title.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"session_info_update","updatedAt":"2026-12-03T19:50:00Z"}}}`), "", nil)
	bridge.mu.Lock()
	got = bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if got != "Fix Any Agent Title" {
		t.Fatalf("SessionTitle after partial patch = %q, want preserved title", got)
	}

	// session/set_title updates the title from the provider's normalized result.
	renameReq := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":2,"method":"session/set_title","params":{"sessionId":"sess-1","title":"Requested"}}`))
	bridge.trackClientRequest(renameReq)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":2,"result":{"title":"Normalized Title"}}`), "", nil)
	bridge.mu.Lock()
	got = bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if got != "Normalized Title" {
		t.Fatalf("SessionTitle after session/set_title = %q, want %q", got, "Normalized Title")
	}

	// A failed session/set_title keeps the previous title.
	badRename := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":3,"method":"session/set_title","params":{"sessionId":"sess-1","title":"Should Not Apply"}}`))
	bridge.trackClientRequest(badRename)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":3,"error":{"code":-32601,"message":"unsupported"}}`), "", nil)
	bridge.mu.Lock()
	got = bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if got != "Normalized Title" {
		t.Fatalf("SessionTitle after failed rename = %q, want %q", got, "Normalized Title")
	}

	// Switching to another session whose title arrived during load shows that session's title.
	loadReq := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":4,"method":"session/load","params":{"sessionId":"sess-2"}}`))
	bridge.trackClientRequest(loadReq)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-2","update":{"sessionUpdate":"session_info_update","title":"Loaded Session"}}}`), "", nil)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":4,"result":{}}`), "", nil)
	bridge.mu.Lock()
	got = bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if got != "Loaded Session" {
		t.Fatalf("SessionTitle after session/load = %q, want %q", got, "Loaded Session")
	}

	// Explicit null title clears the active session's title.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-2","update":{"sessionUpdate":"session_info_update","title":null}}}`), "", nil)
	bridge.mu.Lock()
	got = bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if got != "" {
		t.Fatalf("SessionTitle after null patch = %q, want empty", got)
	}

	// A title patch emitted during a session/load that fails must not overwrite
	// or clear the existing title.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-2","update":{"sessionUpdate":"session_info_update","title":"Stable Title"}}}`), "", nil)
	failedLoad := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":5,"method":"session/load","params":{"sessionId":"sess-2"}}`))
	bridge.trackClientRequest(failedLoad)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-2","update":{"sessionUpdate":"session_info_update","title":null}}}`), "", nil)
	bridge.mu.Lock()
	duringLoad := bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if duringLoad != "Stable Title" {
		t.Fatalf("SessionTitle during in-flight load = %q, want %q", duringLoad, "Stable Title")
	}
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":5,"error":{"code":-32000,"message":"load failed"}}`), "", nil)
	bridge.mu.Lock()
	afterFailedLoad := bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if afterFailedLoad != "Stable Title" {
		t.Fatalf("SessionTitle after failed load = %q, want %q", afterFailedLoad, "Stable Title")
	}

	// When two overlapping loads of the same session finish out of order, the
	// older load finishing later must not overwrite the newer load's title.
	olderLoad := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":6,"method":"session/load","params":{"sessionId":"sess-2"}}`))
	bridge.trackClientRequest(olderLoad)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-2","update":{"sessionUpdate":"session_info_update","title":"Older Reload Title"}}}`), "", nil)
	newerLoad := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":7,"method":"session/load","params":{"sessionId":"sess-2"}}`))
	bridge.trackClientRequest(newerLoad)
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-2","update":{"sessionUpdate":"session_info_update","title":"Newer Reload Title"}}}`), "", nil)
	// Newer load succeeds first.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":7,"result":{}}`), "", nil)
	// Older load succeeds second and must not clobber the newer title.
	bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":6,"result":{}}`), "", nil)
	bridge.mu.Lock()
	afterReversedLoads := bridge.snapshotLocked().SessionTitle
	bridge.mu.Unlock()
	if afterReversedLoads != "Newer Reload Title" {
		t.Fatalf("SessionTitle after reversed overlapping loads = %q, want %q", afterReversedLoads, "Newer Reload Title")
	}
}

func TestNewAcpBridgeInitializesProviderID(t *testing.T) {
	t.Parallel()
	const wantProviderID = "builtin:grok-build"
	bridge, err := newAcpBridge(
		"0123456789abcdef0123456789abcdef",
		wantProviderID,
		"Grok Build",
		"true",
		t.TempDir(),
	)
	if err != nil {
		t.Fatalf("newAcpBridge: %v", err)
	}
	defer bridge.stop()
	if bridge.providerID != wantProviderID {
		t.Fatalf("bridge.providerID = %q, want %q", bridge.providerID, wantProviderID)
	}
}
