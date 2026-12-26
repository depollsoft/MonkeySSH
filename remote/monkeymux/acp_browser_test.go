package main

import (
	"bufio"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestValidateAcpOpenURL(t *testing.T) {
	t.Parallel()
	validCases := []string{
		"https://accounts.x.ai/oauth2/device?user_code=ABCD-1234",
		"http://127.0.0.1:54321/callback?code=xyz",
		"https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback",
		"  https://example.com/login  ",
	}
	for _, tc := range validCases {
		got, ok := validateAcpOpenURL(tc)
		if !ok || got != strings.TrimSpace(tc) {
			t.Fatalf("validateAcpOpenURL(%q) = (%q, %v), want (%q, true)", tc, got, ok, strings.TrimSpace(tc))
		}
	}

	invalidCases := []string{
		"",
		"   ",
		"file:///etc/passwd",
		"javascript:alert(1)",
		"custom:https://example.com",
		"https:///no-host",
		"https://user:pass@example.com/login",
		"https://example.com/bad url",
		"https://example.com/bad\nurl",
		"https://example.com/" + strings.Repeat("a", acpOpenURLMaxLength),
	}
	for _, tc := range invalidCases {
		if got, ok := validateAcpOpenURL(tc); ok {
			t.Fatalf("validateAcpOpenURL(%q) = (%q, true), want false", tc, got)
		}
	}
}

func TestExtractAcpBrowserURL(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		args []string
		want string
		ok   bool
	}{
		{
			name: "plain url",
			args: []string{"https://accounts.x.ai/oauth2/device?user_code=1234"},
			want: "https://accounts.x.ai/oauth2/device?user_code=1234",
			ok:   true,
		},
		{
			name: "macos open with app flag",
			args: []string{"-a", "Google Chrome", "--background", "https://example.com/oauth"},
			want: "https://example.com/oauth",
			ok:   true,
		},
		{
			name: "double dash before url",
			args: []string{"--", "https://example.com/login"},
			want: "https://example.com/login",
			ok:   true,
		},
		{
			name: "ignores url after --args",
			args: []string{"-a", "Safari", "--args", "https://example.com/not-target"},
			want: "",
			ok:   false,
		},
		{
			name: "ignores local file path",
			args: []string{"-R", "/tmp/report.pdf"},
			want: "",
			ok:   false,
		},
		{
			name: "ignores non-http scheme",
			args: []string{"file:///etc/passwd"},
			want: "",
			ok:   false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := extractAcpBrowserURL(tc.args)
			if ok != tc.ok || got != tc.want {
				t.Fatalf("extractAcpBrowserURL(%v) = (%q, %v), want (%q, %v)", tc.args, got, ok, tc.want, tc.ok)
			}
		})
	}
}

func TestWithAcpBrowserEnvironment(t *testing.T) {
	t.Parallel()
	env := []string{"HOME=/tmp/home", "PATH=/usr/bin:/bin", "BROWSER=/usr/bin/old-browser"}
	updated := withAcpBrowserEnvironment(env, "/run/shim", "/run/shim/monkeymux-browser")
	if got, _ := envLookupValueForOS(updated, "BROWSER", runtime.GOOS); got != "/run/shim/monkeymux-browser" {
		t.Fatalf("BROWSER = %q, want shim binary", got)
	}
	if got, _ := envLookupValueForOS(updated, acpBrowserDirEnv, runtime.GOOS); got != "/run/shim" {
		t.Fatalf("%s = %q, want /run/shim", acpBrowserDirEnv, got)
	}
	if got, _ := envLookupValueForOS(updated, acpBrowserBinEnv, runtime.GOOS); got != "/run/shim/monkeymux-browser" {
		t.Fatalf("%s = %q, want shim binary", acpBrowserBinEnv, got)
	}
	wantPath := "/run/shim" + string(os.PathListSeparator) + "/usr/bin:/bin"
	if got, _ := envLookupValueForOS(updated, "PATH", runtime.GOOS); got != wantPath {
		t.Fatalf("PATH = %q, want %q", got, wantPath)
	}
}

func TestAcpBridgeOpenURLInterception(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix domain socket bridge flow runs on !windows")
	}
	runDir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runDir)

	id, err := newAcpBridgeID()
	if err != nil {
		t.Fatalf("newAcpBridgeID: %v", err)
	}
	bridge, err := newAcpBridge(id, "builtin:grok-build", "Grok", "cat", ".")
	if err != nil {
		t.Fatalf("newAcpBridge: %v", err)
	}
	shimDir := bridge.browserShimDir
	token := bridge.browserToken
	if shimDir == "" || token == "" {
		bridge.stop()
		t.Fatalf("expected browser shim dir and token to be initialized")
	}
	if _, err := os.Stat(filepath.Join(shimDir, "monkeymux-browser")); err != nil {
		bridge.stop()
		t.Fatalf("monkeymux-browser shim missing: %v", err)
	}

	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		_ = serveAcpBridge(bridge)
	}()
	t.Cleanup(func() {
		bridge.stop()
		<-serveDone
	})

	socketPath, err := acpSocketPath(id)
	if err != nil {
		t.Fatalf("acpSocketPath: %v", err)
	}
	var conn net.Conn
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		conn, err = dialAcpBridge(id)
		if err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err != nil {
		t.Fatalf("dialAcpBridge: %v", err)
	}
	defer conn.Close()

	reader := bufio.NewReader(conn)
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:      acpBridgeProtocolVersion,
		Type:         "hello",
		BridgeID:     id,
		Capabilities: []string{acpWriterLeaseCapability, acpOpenURLCapability},
		ClientToken:  "test-client-token-0123456789",
	}); err != nil {
		t.Fatalf("write hello: %v", err)
	}
	hello, err := readAcpWireFrame(reader)
	if err != nil {
		t.Fatalf("read hello: %v", err)
	}
	if !slices.Contains(hello.Capabilities, acpOpenURLCapability) {
		t.Fatalf("hello capabilities = %v, want %q", hello.Capabilities, acpOpenURLCapability)
	}

	authURL := "https://accounts.x.ai/oauth2/device?user_code=TEST-CODE"

	// 1. Rejected when no authenticate request is in flight.
	if err := sendAcpOpenURLRequest(socketPath, token, authURL); err == nil {
		t.Fatal("expected open_url to be rejected outside active auth")
	}

	// 2. Rejected with wrong token even while auth is active.
	authReq := json.RawMessage(`{"jsonrpc":"2.0","id":7,"method":"authenticate","params":{"methodId":"grok.com"}}`)
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "input",
		Data:    authReq,
	}); err != nil {
		t.Fatalf("write authenticate: %v", err)
	}
	// cat echoes the request back as an output frame (no matching response yet).
	if _, err := readAcpWireFrame(reader); err != nil {
		t.Fatalf("read echoed authenticate: %v", err)
	}

	if err := sendAcpOpenURLRequest(socketPath, "wrong-token", authURL); err == nil {
		t.Fatal("expected open_url to be rejected with wrong token")
	}

	// 3. Accepted while authenticate is in flight and delivered live to client.
	if err := sendAcpOpenURLRequest(socketPath, token, authURL); err != nil {
		t.Fatalf("sendAcpOpenURLRequest during auth: %v", err)
	}
	got, err := readAcpWireFrame(reader)
	if err != nil {
		t.Fatalf("read open_url frame: %v", err)
	}
	if got.Type != acpOpenURLFrameType || got.URL != authURL {
		t.Fatalf("got frame (%q, %q), want (%q, %q)", got.Type, got.URL, acpOpenURLFrameType, authURL)
	}

	// 4. Never stored in replay history.
	bridge.mu.Lock()
	for _, ev := range bridge.replay {
		if ev.message.Type == acpOpenURLFrameType {
			bridge.mu.Unlock()
			t.Fatal("open_url frame must never be persisted in bridge replay")
		}
	}
	bridge.mu.Unlock()

	// 5. Rejected after client cancels authenticate with $/cancel_request.
	cancelNotif := json.RawMessage(`{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":7}}`)
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "input",
		Data:    cancelNotif,
	}); err != nil {
		t.Fatalf("write cancel: %v", err)
	}
	if _, err := readAcpWireFrame(reader); err != nil {
		t.Fatalf("read echoed cancel: %v", err)
	}
	if err := sendAcpOpenURLRequest(socketPath, token, authURL); err == nil {
		t.Fatal("expected open_url to be rejected after $/cancel_request")
	}

	// 6. Stop removes the browser shim directory.
	bridge.stop()
	<-serveDone
	if _, err := os.Stat(shimDir); !os.IsNotExist(err) {
		t.Fatalf("expected shim dir %q to be removed on stop, got err=%v", shimDir, err)
	}
}

func TestAcpBridgeOpenURLRequiresClientCapability(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix domain socket bridge flow runs on !windows")
	}
	runDir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runDir)

	id, err := newAcpBridgeID()
	if err != nil {
		t.Fatalf("newAcpBridgeID: %v", err)
	}
	bridge, err := newAcpBridge(id, "builtin:grok-build", "Grok", "cat", ".")
	if err != nil {
		t.Fatalf("newAcpBridge: %v", err)
	}
	token := bridge.browserToken
	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		_ = serveAcpBridge(bridge)
	}()
	t.Cleanup(func() {
		bridge.stop()
		<-serveDone
	})

	socketPath, _ := acpSocketPath(id)
	var conn net.Conn
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		conn, err = dialAcpBridge(id)
		if err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err != nil {
		t.Fatalf("dialAcpBridge: %v", err)
	}
	defer conn.Close()

	reader := bufio.NewReader(conn)
	// Legacy client without acpOpenURLCapability.
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:      acpBridgeProtocolVersion,
		Type:         "hello",
		BridgeID:     id,
		Capabilities: []string{acpWriterLeaseCapability},
		ClientToken:  "legacy-client-token-0123456",
	}); err != nil {
		t.Fatalf("write hello: %v", err)
	}
	if _, err := readAcpWireFrame(reader); err != nil {
		t.Fatalf("read hello: %v", err)
	}

	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "input",
		Data:    json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"auth/login","params":{"methodId":"grok.com"}}`),
	}); err != nil {
		t.Fatalf("write auth/login: %v", err)
	}
	if _, err := readAcpWireFrame(reader); err != nil {
		t.Fatalf("read echoed auth/login: %v", err)
	}

	if err := sendAcpOpenURLRequest(socketPath, token, "https://accounts.x.ai/oauth2/device?user_code=OLD"); err == nil {
		t.Fatal("expected open_url to be rejected when attached client lacks open_url capability")
	}
}

func TestAcpBridgePrivateAuthPollResponseStaysOutOfReplayAndOtherClients(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix domain socket bridge flow runs on !windows")
	}
	runDir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", runDir)

	id, err := newAcpBridgeID()
	if err != nil {
		t.Fatalf("newAcpBridgeID: %v", err)
	}
	// Reply to `_x.ai/auth/get_url` with a sensitive auth_url/short_code, and
	// reply normally to every other JSON-RPC request.
	providerCmd := `sh -c 'while IFS= read -r line; do
		case "$line" in
			*"_x.ai/auth/get_url"*)
				printf "%s\n" "{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{\"auth_url\":\"https://accounts.x.ai/oauth2/device?user_code=SECRET12\",\"short_code\":\"SECRET12\"}}"
				;;
			*)
				printf "%s\n" "{\"jsonrpc\":\"2.0\",\"id\":43,\"result\":{\"ok\":true}}"
				;;
		esac
	done'`
	bridge, err := newAcpBridge(id, "builtin:grok-build", "Grok", providerCmd, ".")
	if err != nil {
		t.Fatalf("newAcpBridge: %v", err)
	}
	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		_ = serveAcpBridge(bridge)
	}()
	t.Cleanup(func() {
		bridge.stop()
		<-serveDone
	})

	dial := func() (net.Conn, *bufio.Reader) {
		var conn net.Conn
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			conn, err = dialAcpBridge(id)
			if err == nil {
				return conn, bufio.NewReader(conn)
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("dialAcpBridge: %v", err)
		return nil, nil
	}

	// Client A: writer that polls `_x.ai/auth/get_url`.
	connA, readerA := dial()
	defer connA.Close()
	if err := writeAcpWireFrame(connA, acpWireMessage{
		Version:      acpBridgeProtocolVersion,
		Type:         "hello",
		BridgeID:     id,
		Capabilities: []string{acpWriterLeaseCapability, acpOpenURLCapability},
		ClientToken:  "client-a-writer-token-012345",
	}); err != nil {
		t.Fatalf("write hello A: %v", err)
	}
	helloA, err := readAcpWireFrame(readerA)
	if err != nil || !helloA.CanSend {
		t.Fatalf("read hello A: err=%v canSend=%v", err, helloA.CanSend)
	}

	// Client B: second attached observer (legacy non-lease attach).
	connB, readerB := dial()
	defer connB.Close()
	if err := writeAcpWireFrame(connB, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "hello",
		BridgeID: id,
	}); err != nil {
		t.Fatalf("write hello B: %v", err)
	}
	if _, err := readAcpWireFrame(readerB); err != nil {
		t.Fatalf("read hello B: %v", err)
	}

	// Send sensitive poll followed by a normal request.
	if err := writeAcpWireFrame(connA, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "input",
		Data:    json.RawMessage(`{"jsonrpc":"2.0","id":42,"method":"_x.ai/auth/get_url","params":{}}`),
	}); err != nil {
		t.Fatalf("write auth poll: %v", err)
	}
	pollResp, err := readAcpWireFrame(readerA)
	if err != nil {
		t.Fatalf("read private poll response on A: %v", err)
	}
	if pollResp.Type != "output" || pollResp.Sequence != 0 {
		t.Fatalf("expected unsequenced output frame for private poll, got type=%q seq=%d", pollResp.Type, pollResp.Sequence)
	}
	if !strings.Contains(string(pollResp.Data), "SECRET12") {
		t.Fatalf("expected poll response on A to contain SECRET12, got %s", string(pollResp.Data))
	}

	// Also verify a delayed response for an already-detached requester is dropped.
	bridge.mu.Lock()
	bridge.privateResponseClients[acpRequestKey(json.RawMessage(`99`))] = "detached-client"
	bridge.mu.Unlock()
	bridge.publish(
		"output",
		json.RawMessage(`{"jsonrpc":"2.0","id":99,"result":{"auth_url":"https://accounts.x.ai/oauth2/device?user_code=DROPPED99","short_code":"DROPPED99"}}`),
		"",
		nil,
	)

	// Send a normal request; its response must be seq=1 and the first output B sees.
	if err := writeAcpWireFrame(connA, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "input",
		Data:    json.RawMessage(`{"jsonrpc":"2.0","id":43,"method":"session/list","params":{}}`),
	}); err != nil {
		t.Fatalf("write normal request: %v", err)
	}
	normalA, err := readAcpWireFrame(readerA)
	if err != nil {
		t.Fatalf("read normal response on A: %v", err)
	}
	if normalA.Sequence != 1 || !strings.Contains(string(normalA.Data), `"id":43`) {
		t.Fatalf("expected normal response on A with seq=1 id=43, got seq=%d data=%s", normalA.Sequence, string(normalA.Data))
	}

	normalB, err := readAcpWireFrame(readerB)
	if err != nil {
		t.Fatalf("read response on B: %v", err)
	}
	if normalB.Sequence != 1 || !strings.Contains(string(normalB.Data), `"id":43`) {
		t.Fatalf("expected B to skip private responses and receive seq=1 id=43, got seq=%d data=%s", normalB.Sequence, string(normalB.Data))
	}

	// Verify replay has no trace of either private auth payload.
	bridge.mu.Lock()
	for _, ev := range bridge.replay {
		body := string(ev.message.Data)
		if strings.Contains(body, "SECRET12") || strings.Contains(body, "DROPPED99") {
			bridge.mu.Unlock()
			t.Fatalf("private auth polling response leaked into bridge replay: %s", body)
		}
	}
	if bridge.nextSequence != 1 {
		seq := bridge.nextSequence
		bridge.mu.Unlock()
		t.Fatalf("expected nextSequence=1, got %d", seq)
	}
	bridge.mu.Unlock()

	// Client C attaching later must only replay the normal response.
	connC, readerC := dial()
	defer connC.Close()
	if err := writeAcpWireFrame(connC, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "hello",
		BridgeID: id,
		LastAck:  0,
	}); err != nil {
		t.Fatalf("write hello C: %v", err)
	}
	if _, err := readAcpWireFrame(readerC); err != nil {
		t.Fatalf("read hello C: %v", err)
	}
	replayedC, err := readAcpWireFrame(readerC)
	if err != nil {
		t.Fatalf("read replay on C: %v", err)
	}
	if replayedC.Sequence != 1 || !strings.Contains(string(replayedC.Data), `"id":43`) {
		t.Fatalf("expected C to replay only seq=1 id=43, got seq=%d data=%s", replayedC.Sequence, string(replayedC.Data))
	}
}
