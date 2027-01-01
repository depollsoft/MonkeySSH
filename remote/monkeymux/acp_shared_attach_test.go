package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

const (
	testTokenMac        = "mac-process-token-00003"
	testAgentUpdate     = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}`
	testReadRequest     = `{"jsonrpc":"2.0","id":"read-1","method":"fs/read_text_file","params":{"sessionId":"s","path":"/notes"}}`
	testReadAnswer      = `{"jsonrpc":"2.0","id":"read-1","result":{"content":"notes"}}`
	testPhonePrompt     = `{"jsonrpc":"2.0","id":"prompt-phone","method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"from the phone"}]}}`
	testLoadInput       = `{"jsonrpc":"2.0","id":"load-1","method":"session/load","params":{"sessionId":"s","cwd":"/","mcpServers":[]}}`
	testSharedReplayAll = "adaptive"
)

// attachSharedClient attaches a client that shares the chat, resuming after
// lastAck when that is not zero, and returns its hello.
func attachSharedClient(
	t *testing.T,
	bridge *acpBridge,
	label string,
	token string,
	lastAck uint64,
) (net.Conn, *bufio.Reader, acpWireMessage) {
	t.Helper()
	conn, reader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
		DeviceLabel:  label,
		ClientToken:  token,
		ReplayMode:   testSharedReplayAll,
		LastAck:      lastAck,
	})
	return conn, reader, readTestAcpFrame(t, reader, conn)
}

type testSharedFrame struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params struct {
		SessionID string            `json:"sessionId"`
		RequestID json.RawMessage   `json:"requestId"`
		Prompt    []json.RawMessage `json:"prompt"`
	} `json:"params"`
}

// readSharedOutput reads the next frame, which must be an output frame with
// content at sequence, and returns that content.
func readSharedOutput(
	t *testing.T,
	reader *bufio.Reader,
	conn net.Conn,
	sequence uint64,
) testSharedFrame {
	t.Helper()
	message := readTestAcpFrame(t, reader, conn)
	if message.Type != "output" || message.Passive || message.Sequence != sequence ||
		len(message.Data) == 0 {
		t.Fatalf("frame = %#v (data %s), want output %d with content",
			message, message.Data, sequence)
	}
	var frame testSharedFrame
	if err := json.Unmarshal(message.Data, &frame); err != nil {
		t.Fatal(err)
	}
	return frame
}

// readSharedPassive reads the next frame, which must carry sequence and
// nothing else.
func readSharedPassive(t *testing.T, reader *bufio.Reader, conn net.Conn, sequence uint64) {
	t.Helper()
	message := readTestAcpFrame(t, reader, conn)
	if message.Type != "output" || !message.Passive || message.Sequence != sequence ||
		len(message.Data) != 0 {
		t.Fatalf("frame = %#v (data %s), want passive %d", message, message.Data, sequence)
	}
}

// ackShared acknowledges sequence from the client with token, and waits for
// the bridge to record it.
func ackShared(t *testing.T, bridge *acpBridge, conn net.Conn, token string, sequence uint64) {
	t.Helper()
	_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "ack",
		Ack:     sequence,
	}); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(time.Second)
	for {
		bridge.mu.Lock()
		recorded := false
		for _, client := range bridge.clients {
			recorded = recorded || (client.token == token && client.ackedSequence >= sequence)
		}
		bridge.mu.Unlock()
		if recorded {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the bridge did not record the ack of %d", sequence)
		}
		time.Sleep(time.Millisecond)
	}
}

// sharedTestClient returns the attached client of the app process with token.
func sharedTestClient(t *testing.T, bridge *acpBridge, token string) *acpBridgeClient {
	t.Helper()
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	for _, client := range bridge.clients {
		if client.token == token {
			return client
		}
	}
	t.Fatalf("no client attached with token %s", token)
	return nil
}

func waitForSharedClients(t *testing.T, bridge *acpBridge, want int) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for bridge.snapshot().ClientCount != want {
		if time.Now().After(deadline) {
			t.Fatalf("client count = %d, want %d", bridge.snapshot().ClientCount, want)
		}
		time.Sleep(time.Millisecond)
	}
}

// assertProviderError reads the next line written to the provider, which
// must answer request id with an error of code.
func assertProviderError(t *testing.T, lines <-chan string, id string, code int) {
	t.Helper()
	line := nextProviderLine(t, lines)
	var answer struct {
		ID    json.RawMessage `json:"id"`
		Error *struct {
			Code int `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(line), &answer); err != nil {
		t.Fatal(err)
	}
	if string(answer.ID) != id || answer.Error == nil || answer.Error.Code != code {
		t.Fatalf("provider input = %s, want error %d for %s", line, code, id)
	}
}

func assertPrimary(t *testing.T, bridge *acpBridge, wantLabel string) {
	t.Helper()
	writer := bridge.snapshot().Writer
	if wantLabel == "" {
		if writer != nil {
			t.Fatalf("primary = %#v, want none", writer)
		}
		return
	}
	if writer == nil || writer.Label != wantLabel || !writer.Shared {
		t.Fatalf("primary = %#v, want shared %q", writer, wantLabel)
	}
}

func TestAcpSharedAttachWaitsForRestoredProviderSettings(t *testing.T) {
	for _, disconnect := range []bool{false, true} {
		bridge, lines := newCancelTestBridge(t)
		bridge.recoveredChat = true
		bridge.recoverySetup = make(chan struct{})
		bridge.resumeSessionID = "s"
		first, _, hello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
		if !hello.CanSend {
			t.Fatal("first device cannot initialize the chat")
		}
		second, reader := attachTestClient(t, bridge, acpWireMessage{
			Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
			DeviceLabel:  "phone", ClientToken: testTokenIPhone,
		})
		// Check that the second device has not been admitted while the
		// first decides which provider settings apply.
		_ = second.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
		if _, err := reader.Peek(1); err == nil {
			t.Fatal("shared chat opened before setup")
		}
		if info := bridge.snapshot(); info.ClientCount != 1 {
			t.Fatal("two clients would both skip configuration")
		}
		_ = second.SetReadDeadline(time.Time{})
		if disconnect {
			_ = first.Close()
		} else {
			sendTestClientInput(t, first, testLoadInput)
			nextProviderLine(t, lines)
		}
		next := readTestAcpFrame(t, reader, second)
		if !next.CanSend {
			t.Fatalf("second device did not join, disconnect = %v", disconnect)
		}
		want := 2
		if disconnect {
			want = 1
		}
		if info := bridge.snapshot(); info.ClientCount != want {
			t.Fatalf("client count = %d, want %d", info.ClientCount, want)
		}
	}
}

func TestRecoveredChatRearmsSetupOnFailedLoad(t *testing.T) {
	bridge, lines := newCancelTestBridge(t)
	bridge.recoveredChat = true
	bridge.recoverySetup = make(chan struct{})
	bridge.resumeSessionID = "s"
	first, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	sendTestClientInput(t, first, testLoadInput)
	nextProviderLine(t, lines)
	peer, reader, peerHello := attachSharedClient(t, bridge, "phone", testTokenIPhone, 0)
	if !peerHello.CanSend {
		t.Fatal("peer cannot answer permissions during a load")
	}
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-1","error":{"code":-32603,"message":"retry"}}`)
	_ = readTestAcpFrame(t, reader, peer)
	sendTestClientInput(t, peer, strings.Replace(testLoadInput, "load-1", "peer-load", 1))
	refusal := readTestAcpFrame(t, reader, peer)
	if !bytes.Contains(refusal.Data, []byte("peer-load")) || !bytes.Contains(refusal.Data, []byte("error")) {
		t.Fatalf("peer retry was not refused: %+v", refusal)
	}
	expectNoProviderLine(t, lines)
	bridge.mu.Lock()
	rearmed := bridge.recoverySetup != nil && bridge.resumeSessionID == "s"
	bridge.mu.Unlock()
	if !rearmed {
		t.Fatal("failed load left retries open to simultaneous setup")
	}
	sendTestClientInput(t, first, testLoadInput)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-1","result":{}}`)
	if bridge.snapshot().RecoveryPending {
		t.Fatal("completed recovery still pending")
	}
}

func TestAcpSharedAttachLetsEveryDeviceSendAndReceive(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)

	ipad, ipadReader, ipadHello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	if !ipadHello.CanSend || !slices.Contains(ipadHello.Capabilities, acpSharedAttachCapability) {
		t.Fatalf("first hello = %#v, want a writer on a bridge that shares", ipadHello)
	}
	iphone, iphoneReader, iphoneHello := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	if !iphoneHello.CanSend || iphoneHello.Bridge == nil || iphoneHello.Bridge.Writer == nil ||
		iphoneHello.Bridge.Writer.Label != "iPad" || !iphoneHello.Bridge.Writer.Shared {
		t.Fatalf("second hello = %#v, want to send beside the iPad", iphoneHello)
	}
	if info := bridge.snapshot(); info.ClientCount != 2 {
		t.Fatalf("client count = %d, want both devices", info.ClientCount)
	}

	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)

	// The other device is told of the prompt before the provider has it;
	// the sender shows its own.
	sendTestClientInput(t, iphone, testPhonePrompt)
	if line := nextProviderLine(t, lines); line != testPhonePrompt {
		t.Fatalf("provider input = %s, want the iPhone's prompt", line)
	}
	notice := readSharedOutput(t, ipadReader, ipad, 2)
	if notice.Method != acpPeerPromptMethod || notice.Params.SessionID != "s" ||
		string(notice.Params.RequestID) != `"prompt-phone"` ||
		len(notice.Params.Prompt) != 1 ||
		string(notice.Params.Prompt[0]) != `{"type":"text","text":"from the phone"}` {
		t.Fatalf("peer prompt = %#v", notice)
	}
	readSharedPassive(t, iphoneReader, iphone, 2)
	assertPrimary(t, bridge, "iPhone")

	// So is a steer of the turn that prompt started.
	const steer = `{"jsonrpc":"2.0","id":"steer-pad","method":"_session/steering","params":{"sessionId":"s","prompt":[{"type":"text","text":"and the pad"}]}}`
	sendTestClientInput(t, ipad, steer)
	if line := nextProviderLine(t, lines); line != steer {
		t.Fatalf("provider input = %s, want the iPad's steer", line)
	}
	if notice := readSharedOutput(t, iphoneReader, iphone, 3); notice.Method != acpPeerPromptMethod ||
		string(notice.Params.RequestID) != `"steer-pad"` {
		t.Fatalf("peer prompt = %#v, want the steer", notice)
	}
	readSharedPassive(t, ipadReader, ipad, 3)
	assertPrimary(t, bridge, "iPad")
}

func TestAcpSharedAttachSendsTheFirstAnswerToARequestForEveryDevice(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	publishTestProviderFrame(t, bridge, testPermissionRequest)
	for _, frame := range []testSharedFrame{
		readSharedOutput(t, ipadReader, ipad, 1),
		readSharedOutput(t, iphoneReader, iphone, 1),
	} {
		if frame.Method != acpPermissionRequestMethod {
			t.Fatalf("frame = %#v, want the permission request", frame)
		}
	}

	sendTestClientInput(t, iphone, testAllowAnswer)
	if line := nextProviderLine(t, lines); line != testAllowAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}
	resolved := readSharedOutput(t, ipadReader, ipad, 2)
	if resolved.Method != acpPeerRequestResolvedMethod ||
		string(resolved.Params.RequestID) != `"permission-1"` {
		t.Fatalf("frame = %#v, want the request resolved", resolved)
	}
	readSharedPassive(t, iphoneReader, iphone, 2)
	// Whoever answers is where the user is.
	assertPrimary(t, bridge, "iPhone")

	sendTestClientInput(t, ipad, `{"jsonrpc":"2.0","id":"permission-1","result":{"outcome":{"outcome":"cancelled"}}}`)
	expectNoProviderLine(t, lines)
}

func TestAcpSharedAttachGivesAFileRequestToThePrimaryAlone(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	publishTestProviderFrame(t, bridge, testReadRequest)
	if frame := readSharedOutput(t, ipadReader, ipad, 1); frame.Method != "fs/read_text_file" {
		t.Fatalf("frame = %#v, want the read request", frame)
	}
	readSharedPassive(t, iphoneReader, iphone, 1)

	sendTestClientInput(t, ipad, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the iPad's answer", line)
	}
	// No other device was asked, so none is told, and serving a request is
	// not the user choosing a device.
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedOutput(t, iphoneReader, iphone, 2)
	assertPrimary(t, bridge, "iPad")
}

func TestAcpSharedAttachRoutesATerminalRequestToTheDeviceThatMadeIt(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"create-1","method":"terminal/create","params":{"sessionId":"s","command":"ls"}}`)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	const created = `{"jsonrpc":"2.0","id":"create-1","result":{"terminalId":"term-1"}}`
	sendTestClientInput(t, ipad, created)
	if line := nextProviderLine(t, lines); line != created {
		t.Fatalf("provider input = %s, want the terminal", line)
	}

	sendTestClientInput(t, iphone, testPhonePrompt)
	nextProviderLine(t, lines)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedPassive(t, iphoneReader, iphone, 2)
	assertPrimary(t, bridge, "iPhone")

	// The terminal lives on the iPad; anything else goes to the primary.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"output-1","method":"terminal/output","params":{"sessionId":"s","terminalId":"term-1"}}`)
	if frame := readSharedOutput(t, ipadReader, ipad, 3); frame.Method != "terminal/output" {
		t.Fatalf("frame = %#v, want the terminal request", frame)
	}
	readSharedPassive(t, iphoneReader, iphone, 3)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedPassive(t, ipadReader, ipad, 4)
	readSharedOutput(t, iphoneReader, iphone, 4)

	// Releasing the terminal forgets where it was.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"release-1","method":"terminal/release","params":{"sessionId":"s","terminalId":"term-1"}}`)
	readSharedOutput(t, ipadReader, ipad, 5)
	readSharedPassive(t, iphoneReader, iphone, 5)
	const released = `{"jsonrpc":"2.0","id":"release-1","result":{}}`
	sendTestClientInput(t, ipad, released)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"output-2","method":"terminal/output","params":{"sessionId":"s","terminalId":"term-1"}}`)
	readSharedPassive(t, ipadReader, ipad, 6)
	readSharedOutput(t, iphoneReader, iphone, 6)
}

func TestAcpSharedAttachKeepsADroppedDevicesPlaceUntilItReturns(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	assertPrimary(t, bridge, "")
	clock.Advance(acpSharedDetachGrace - time.Second)

	// No device has the request until the primary is back.
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedPassive(t, iphoneReader, iphone, 1)

	// The other device can still write meanwhile.
	sendTestClientInput(t, iphone, `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}}`)
	nextProviderLine(t, lines)
	assertPrimary(t, bridge, "")

	ipad, ipadReader, hello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	if !hello.CanSend || hello.ReplayMode != "pending" {
		t.Fatalf("hello = %#v, want a writer sent what is pending", hello)
	}
	pending := readTestAcpFrame(t, ipadReader, ipad)
	if pending.Type != "pending" || string(pending.Data) != testReadRequest {
		t.Fatalf("frame = %#v (data %s), want the read request", pending, pending.Data)
	}
	assertPrimary(t, bridge, "iPad")
	sendTestClientInput(t, ipad, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the iPad's answer", line)
	}
}

func TestAcpSharedAttachFailsWhatALostDeviceWasServing(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	// A request that comes while the iPad's place is kept waits for it: the
	// iPhone does not have that chat open.
	const second = `{"jsonrpc":"2.0","id":"read-2","method":"fs/read_text_file","params":{"sessionId":"s","path":"/more"}}`
	publishTestProviderFrame(t, bridge, second)
	readSharedPassive(t, iphoneReader, iphone, 2)

	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	assertPrimary(t, bridge, "iPhone")
	// The iPad may have acted on what it was sent, so the agent is told
	// both failed and the iPhone is not asked to do either again. The
	// notices that they are no longer the iPad's are not for the iPhone.
	failed := map[string]bool{}
	for range 2 {
		var answer struct {
			ID    string `json:"id"`
			Error struct {
				Code int `json:"code"`
			} `json:"error"`
		}
		if err := json.Unmarshal([]byte(nextProviderLine(t, lines)), &answer); err != nil {
			t.Fatal(err)
		}
		failed[answer.ID] = answer.Error.Code == acpDeviceLostErrorCode
	}
	if !failed["read-1"] || !failed["read-2"] {
		t.Fatalf("failed = %v, want both requests", failed)
	}
	readSharedPassive(t, iphoneReader, iphone, 3)
	readSharedPassive(t, iphoneReader, iphone, 4)

	// The iPad resumes as a second device, and drops the requests it held.
	ipad, ipadReader, hello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 1)
	if !hello.CanSend {
		t.Fatalf("hello = %#v, want to send", hello)
	}
	readSharedPassive(t, ipadReader, ipad, 2)
	resolved := map[string]bool{}
	for sequence := uint64(3); sequence <= 4; sequence++ {
		frame := readSharedOutput(t, ipadReader, ipad, sequence)
		if frame.Method != acpPeerRequestResolvedMethod {
			t.Fatalf("frame = %#v, want a request resolved", frame)
		}
		resolved[string(frame.Params.RequestID)] = true
	}
	if !resolved[`"read-1"`] || !resolved[`"read-2"`] {
		t.Fatalf("resolved = %v, want both requests", resolved)
	}
	assertPrimary(t, bridge, "iPhone")
	// An answer it had on its way does not reach the agent a second time.
	sendTestClientInput(t, ipad, testReadAnswer)
	const cancel = `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}}`
	sendTestClientInput(t, ipad, cancel)
	if line := nextProviderLine(t, lines); line != cancel {
		t.Fatalf("provider input = %s, want only the cancel", line)
	}
}

func TestAcpSharedAttachGivesARequestToADeviceWithItsChatWhileThePrimaryIsAway(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	declareSharedSessions(t, bridge, iphone, testTokenIPhone, "s")

	// The iPad's connection drops mid-turn and its place is kept. The agent
	// goes on working, and the iPhone, which shows the chat, serves it.
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	assertPrimary(t, bridge, "")
	publishTestProviderFrame(t, bridge, testReadRequest)
	if frame := readSharedOutput(t, iphoneReader, iphone, 1); string(frame.ID) != `"read-1"` {
		t.Fatalf("frame = %#v, want the read request", frame)
	}
	sendTestClientInput(t, iphone, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}
}

func TestAcpSharedAttachFailsALostDevicesTerminalAndMcpRequests(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"term-1","method":"terminal/create","params":{"sessionId":"s","command":"make"}}`)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"mcp-1","method":"mcp/connect","params":{"sessionId":"s","acpId":"server"}}`)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedPassive(t, iphoneReader, iphone, 2)
	ackShared(t, bridge, ipad, testTokenIPad, 2)

	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()

	// The command may already be running on the iPad: the iPhone is not
	// asked to run it again.
	got := map[string]int{}
	for range 2 {
		line := nextProviderLine(t, lines)
		var answer struct {
			ID    string `json:"id"`
			Error struct {
				Code int `json:"code"`
			} `json:"error"`
		}
		if err := json.Unmarshal([]byte(line), &answer); err != nil {
			t.Fatal(err)
		}
		got[answer.ID] = answer.Error.Code
	}
	if got["term-1"] != acpDeviceLostErrorCode || got["mcp-1"] != acpMcpServerUnavailableCode {
		t.Fatalf("provider errors = %v, want one for each request", got)
	}
	readSharedPassive(t, iphoneReader, iphone, 3)
	readSharedPassive(t, iphoneReader, iphone, 4)
	assertPrimary(t, bridge, "iPhone")
}

func TestAcpSharedAttachResumeLeavesOutWhatOtherDevicesHandled(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 1)

	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 2)
	sendTestClientInput(t, ipad, testAllowAnswer)
	nextProviderLine(t, lines)
	readSharedPassive(t, ipadReader, ipad, 3)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 4)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 5)

	// The iPad held the lease meanwhile, which sends a client that does not
	// share back to a fresh attach. One that shares continues.
	iphone, iphoneReader, hello := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	if !hello.CanSend || hello.ReplayMode != "" {
		t.Fatalf("hello = %#v, want a resume", hello)
	}
	readSharedPassive(t, iphoneReader, iphone, 2)
	if resolved := readSharedOutput(t, iphoneReader, iphone, 3); resolved.Method != acpPeerRequestResolvedMethod {
		t.Fatalf("frame = %#v, want the request resolved", resolved)
	}
	readSharedPassive(t, iphoneReader, iphone, 4)
	if update := readSharedOutput(t, iphoneReader, iphone, 5); update.Method != "session/update" {
		t.Fatalf("frame = %#v, want the update", update)
	}
}

func TestAcpSharedAttachFreshAttachIsSentOnlyTheRequestsItMayAnswer(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 2)

	iphone, iphoneReader, hello := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	if !hello.CanSend || hello.ReplayMode != "pending" {
		t.Fatalf("hello = %#v, want a writer sent what is pending", hello)
	}
	pending := readTestAcpFrame(t, iphoneReader, iphone)
	if pending.Type != "pending" || string(pending.Data) != testPermissionRequest {
		t.Fatalf("frame = %#v (data %s), want the permission request", pending, pending.Data)
	}
	if end := readTestAcpFrame(t, iphoneReader, iphone); end.Type != "replay_end" {
		t.Fatalf("frame = %#v, want the end of the replay", end)
	}
}

func TestAcpSharedAttachRestartedAppTakesWhatItsOldProcessWasAsked(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	// A write the app showed its user for approval, and acknowledged.
	publishTestProviderFrame(t, bridge, testWriteInS)
	readSharedOutput(t, ipadReader, ipad, 1)
	ackShared(t, bridge, ipad, testTokenIPad, 1)
	// A command written to the app once the system had suspended it.
	publishTestProviderFrame(t, bridge, testCommandRequest)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 0)

	// The system killed the app and its user opens it again: a new process,
	// with no other device attached. It takes over what the old one was
	// asked, as a writer taking a free lease does, and shows the approval
	// again.
	restarted, reader, hello := attachSharedClient(t, bridge, "iPad", testTokenIPhone, 0)
	if !hello.CanSend || hello.ReplayMode != "pending" {
		t.Fatalf("hello = %#v, want a writer sent what is pending", hello)
	}
	for _, want := range []string{testWriteInS, testCommandRequest} {
		pending := readTestAcpFrame(t, reader, restarted)
		if pending.Type != "pending" || string(pending.Data) != want {
			t.Fatalf("frame = %#v (data %s), want %s", pending, pending.Data, want)
		}
	}
	const written = `{"jsonrpc":"2.0","id":"write-s","result":null}`
	sendTestClientInput(t, restarted, written)
	if line := nextProviderLine(t, lines); line != written {
		t.Fatalf("provider input = %s, want the write's answer", line)
	}
}

func TestAcpSharedAttachFailsARequestTheOnlyDeviceLeftHasPassed(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	ackShared(t, bridge, iphone, testTokenIPhone, 1)
	_ = ipad.Close()
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 0)

	// The iPhone comes back alone and resumes past the request, which it
	// was sent without its content. Its replay cannot give it the request,
	// so the agent is told it failed instead of waiting for good.
	_, _, hello := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	if !hello.CanSend {
		t.Fatalf("hello = %#v, want a writer", hello)
	}
	assertProviderError(t, lines, `"read-1"`, acpDeviceLostErrorCode)
}

func TestAcpSharedAttachSendsALoadsHistoryToTheDeviceThatAsked(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedPassive(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	// Whether the agent is working is for every device, load or not.
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update","state":"idle"}}}`)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedOutput(t, iphoneReader, iphone, 2)

	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-1","result":{}}`)
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedOutput(t, iphoneReader, iphone, 3)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 4)
	readSharedOutput(t, iphoneReader, iphone, 4)
}

func TestAcpSharedAttachSendsEveryDeviceTwoLoadsThatOverlap(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	// The iPad's load runs beside the iPhone's. Whose history each frame is
	// cannot be told: neither device is sent only the other's.
	sendTestClientInput(t, ipad,
		`{"jsonrpc":"2.0","id":"load-2","method":"session/load","params":{"sessionId":"s","cwd":"/","mcpServers":[]}}`)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
}

func TestAcpSharedAttachSendsEveryDeviceWhatArrivesWhenALoadCrossesAPrompt(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	sendTestClientInput(t, ipad, testPromptInput)
	nextProviderLine(t, lines)
	readSharedPassive(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	// The agent is answering the iPad's prompt when the iPhone loads the
	// conversation: what follows may be either, and the iPad must not miss
	// its reply.
	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedOutput(t, iphoneReader, iphone, 2)
}

func TestAcpSharedAttachFailsMcpRequestsWhenAProbeReapsTheLastDevice(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"mcp-1","method":"mcp/connect","params":{"sessionId":"s","acpId":"server"}}`)
	readSharedOutput(t, ipadReader, ipad, 1)
	clock.Advance(acpWriterStaleAfter)

	// An older app resumes from where the iPad wrote, and is told to attach
	// afresh. The iPad had gone silent, so no device is left to serve MCP.
	probe, probeReader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: []string{acpWriterLeaseCapability},
		DeviceLabel:  "Mac",
		ClientToken:  testTokenMac,
		LastAck:      1,
	})
	if hello := readTestAcpFrame(t, probeReader, probe); hello.CanSend {
		t.Fatalf("hello = %#v, want a probe answer", hello)
	}
	assertProviderError(t, lines, `"mcp-1"`, acpMcpServerUnavailableCode)
}

func TestAcpSharedAttachReapsADeviceThatWentSilent(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	ackShared(t, bridge, ipad, testTokenIPad, 1)

	clock.Advance(acpWriterStaleAfter)
	// A heartbeat from the iPhone is when the bridge notices.
	_ = iphone.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(iphone, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "ack",
		Ack:     1,
	}); err != nil {
		t.Fatal(err)
	}
	// Its request is answered at once: a device that is asleep is not
	// coming back within moments.
	assertProviderError(t, lines, `"read-1"`, acpDeviceLostErrorCode)
	readSharedPassive(t, iphoneReader, iphone, 2)
	waitForSharedClients(t, bridge, 1)
	assertPrimary(t, bridge, "iPhone")
	_ = ipad.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := readAcpWireFrame(ipadReader); err == nil {
		t.Fatal("the silent device's connection stayed open")
	}
}

func TestAcpSharedAttachYieldsToAClientThatDoesNotShare(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)

	// An older app is told who has the chat, as before.
	probe, _, probeHello := attachLeaseClient(t, bridge, "Mac", testTokenMac, false)
	if probeHello.CanSend || probeHello.Writer == nil || probeHello.Writer.Label != "iPad" ||
		!probeHello.Writer.Shared {
		t.Fatalf("probe hello = %#v (writer %#v), want held by the iPad", probeHello, probeHello.Writer)
	}
	_ = probe.Close()

	// Taking over makes it the only writer, so the devices sharing lose the
	// chat like any writer would.
	mac, _, macHello := attachLeaseClient(t, bridge, "Mac", testTokenMac, true)
	if !macHello.CanSend {
		t.Fatalf("takeover hello = %#v, want writer", macHello)
	}
	assertLeaseLost(t, readTestAcpFrame(t, ipadReader, ipad), "Mac")
	assertLeaseLost(t, readTestAcpFrame(t, iphoneReader, iphone), "Mac")
	waitForSharedClients(t, bridge, 1)
	sendTestClientInput(t, mac, testPromptInput)
	if line := nextProviderLine(t, lines); line != testPromptInput {
		t.Fatalf("provider input = %s, want the Mac's prompt", line)
	}

	// A device that shares cannot join a writer that does not.
	held, _, heldHello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	if heldHello.CanSend || heldHello.Writer == nil || heldHello.Writer.Label != "Mac" ||
		heldHello.Writer.Shared {
		t.Fatalf("hello = %#v (writer %#v), want held by the Mac", heldHello, heldHello.Writer)
	}
	_ = held.Close()
	_ = mac.Close()
	waitForSharedClients(t, bridge, 0)

	// The Mac's prompt was announced to no one, so a replay across it would
	// show its reply without it.
	resumed, _, resumedHello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 1)
	if resumedHello.CanSend {
		t.Fatalf("resume hello = %#v, want a fresh attach asked for", resumedHello)
	}
	_ = resumed.Close()
	_, _, freshHello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	if !freshHello.CanSend {
		t.Fatalf("fresh hello = %#v, want writer", freshHello)
	}
}

func TestAcpSharedAttachWithdrawsASteerTheAgentDeclined(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	steer := func(id string) string {
		return `{"jsonrpc":"2.0","id":"` + id + `","method":"_session/steering","params":{"sessionId":"s","prompt":[{"type":"text","text":"also this"}]}}`
	}

	// A steer that joins the running turn stays in the conversation.
	sendTestClientInput(t, ipad, steer("steer-1"))
	nextProviderLine(t, lines)
	readSharedPassive(t, ipadReader, ipad, 1)
	if announced := readSharedOutput(t, iphoneReader, iphone, 1); announced.Method != acpPeerPromptMethod {
		t.Fatalf("frame = %#v, want the steer announced", announced)
	}
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"steer-1","result":{"outcome":"injected"}}`)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedOutput(t, iphoneReader, iphone, 2)

	// One the agent has no turn for goes back to the iPad's queue, to be
	// sent and announced as a prompt. The iPhone would show it twice.
	sendTestClientInput(t, ipad, steer("steer-2"))
	nextProviderLine(t, lines)
	readSharedPassive(t, ipadReader, ipad, 3)
	readSharedOutput(t, iphoneReader, iphone, 3)
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"steer-2","result":{"outcome":"promptRequired","reason":"noRunningTurn"}}`)
	readSharedOutput(t, ipadReader, ipad, 4)
	readSharedOutput(t, iphoneReader, iphone, 4)
	readSharedPassive(t, ipadReader, ipad, 5)
	withdrawn := readSharedOutput(t, iphoneReader, iphone, 5)
	if withdrawn.Method != acpPeerPromptWithdrawnMethod || withdrawn.Params.SessionID != "s" ||
		string(withdrawn.Params.RequestID) != `"steer-2"` {
		t.Fatalf("frame = %#v, want the second steer withdrawn", withdrawn)
	}
}

func TestAcpSharedAttachTellsTheOtherDevicesOfAConfigurationChange(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	const options = `[{"type":"select","id":"model","name":"Model","currentValue":"sonnet","options":[{"value":"sonnet","name":"Sonnet"}]}]`
	changeTo := func(id string, value string) string {
		return `{"jsonrpc":"2.0","id":"` + id + `","method":"session/set_config_option","params":{"sessionId":"s","configId":"model","value":` + value + `}}`
	}
	change := func(id string) string { return changeTo(id, `"opus"`) }

	sendTestClientInput(t, iphone, change("model-1"))
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"model-1","result":{"configOptions":`+options+`}}`)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	// The iPhone read the answer. The iPad is sent what the answer said, as
	// the update an agent sends when its configuration changes.
	message := readTestAcpFrame(t, ipadReader, ipad)
	var update struct {
		Method string `json:"method"`
		Params struct {
			SessionID string `json:"sessionId"`
			Update    struct {
				SessionUpdate string          `json:"sessionUpdate"`
				ConfigOptions json.RawMessage `json:"configOptions"`
				Meta          struct {
					MonkeySSH struct {
						RequestedConfig json.RawMessage `json:"requestedConfig"`
					} `json:"monkeyssh"`
				} `json:"_meta"`
			} `json:"update"`
		} `json:"params"`
	}
	if err := json.Unmarshal(message.Data, &update); err != nil {
		t.Fatal(err)
	}
	// The agent answered with the model it still runs: it changes at the
	// end of the turn. So the iPad is also told what was asked for.
	if message.Sequence != 2 || message.Passive || update.Method != "session/update" ||
		update.Params.SessionID != "s" ||
		update.Params.Update.SessionUpdate != "config_option_update" ||
		string(update.Params.Update.ConfigOptions) != options ||
		string(update.Params.Update.Meta.MonkeySSH.RequestedConfig) != `{"configId":"model","value":"opus"}` {
		t.Fatalf("frame = %#v (data %s), want the configuration the agent answered with and the change asked for",
			message, message.Data)
	}
	readSharedPassive(t, iphoneReader, iphone, 2)

	// A change the agent refused changed nothing.
	sendTestClientInput(t, iphone, change("model-2"))
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"model-2","error":{"code":-32602,"message":"no such model"}}`)
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedOutput(t, iphoneReader, iphone, 3)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 4)
	readSharedOutput(t, iphoneReader, iphone, 4)

	// A change too large to name is passed on without its name.
	sendTestClientInput(t, iphone, changeTo("model-3", `"`+strings.Repeat("m", acpConfigOptionRequestedMaxBytes)+`"`))
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"model-3","result":{"configOptions":`+options+`}}`)
	readSharedOutput(t, ipadReader, ipad, 5)
	readSharedOutput(t, iphoneReader, iphone, 5)
	unnamed := readTestAcpFrame(t, ipadReader, ipad)
	if unnamed.Sequence != 6 || !bytes.Contains(unnamed.Data, []byte(`"configOptions"`)) ||
		bytes.Contains(unnamed.Data, []byte(`_meta`)) {
		t.Fatalf("frame = %#v (data %s), want the configuration alone", unnamed, unnamed.Data)
	}
}

func TestAcpSharedAttachStatusNamesTheSessionsThatAreBusy(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)

	// A client that shows another chat on this bridge is not kept busy by
	// this one's turn.
	sendTestClientInput(t, ipad, testPromptInput)
	nextProviderLine(t, lines)
	info := bridge.snapshot()
	// The app computes the same name for the session from its ID.
	const sessionRef = "043a718774c572bd8a25adbeb1bfcd5c0256ae11cecf9f9c3f925d0e52beaf89"
	if info.InFlightTurn != 1 || !slices.Equal(info.InFlightSessionRefs, []string{sessionRef}) {
		t.Fatalf("status = %d in flight for %v, want one for the session", info.InFlightTurn, info.InFlightSessionRefs)
	}

	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"prompt-1","result":{"stopReason":"end_turn"}}`)
	info = bridge.snapshot()
	encoded, err := json.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	// An empty list says no session is busy; a client reads null as a
	// bridge that cannot say.
	if info.InFlightTurn != 0 || !bytes.Contains(encoded, []byte(`"inFlightSessionRefs":[]`)) {
		t.Fatalf("status = %s, want no session in flight", encoded)
	}
}

// Chat pacing holds back what these sessions send until their prompt ends.
func TestAcpBridgeStatusNamesTheSessionsThatWorkOnAPrompt(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	check := func(when string, want ...string) {
		t.Helper()
		var refs []string
		for _, session := range want {
			refs = append(refs, acpPushSessionIDRef(session))
		}
		if got := bridge.snapshot().PromptedSessionRefs; !slices.Equal(got, refs) {
			t.Fatalf("%s: %v, want %v for %v", when, got, refs, want)
		}
	}
	check("at rest")
	sendTestClientInput(t, ipad, testPromptInput)
	nextProviderLine(t, lines)
	check("during a prompt", "s")
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"subagent_update","sessionId":"child","state":{"state":"running"}}}}`)
	check("with a subagent", "s", "child")
	bridge.mu.Lock()
	bridge.loadingSessions = map[string]string{"load": "s"}
	bridge.mu.Unlock()
	check("during a history load")
	bridge.mu.Lock()
	bridge.loadingSessions = nil
	bridge.mu.Unlock()
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"prompt-1","result":{"stopReason":"end_turn"}}`)
	check("after the prompt")

	// An ACP v2 agent also reports the turns that it begins by itself. The app
	// takes a pause in those for their end.
	state := func(name string) {
		publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update","state":"`+name+`"}}}`)
	}
	bridge.mu.Lock()
	bridge.push.trackClientRequestAtLocked(acpPromptMethod, "v2", json.RawMessage(`{"sessionId":"s"}`), bridge.nextSequence)
	bridge.mu.Unlock()
	state("running")
	check("during a turn of a prompt", "s", "child")
	bridge.mu.Lock()
	bridge.push.observeAsyncPromptAckLocked("v2", true, "")
	bridge.mu.Unlock()
	check("after the agent took the prompt", "s", "child")
	state("idle")
	state("running")
	check("during a turn of the agent's own")
	bridge.mu.Lock()
	bridge.push.trackClientRequestAtLocked(acpPromptMethod, "v2", json.RawMessage(`{"sessionId":"s"}`), bridge.nextSequence)
	bridge.push.observeAsyncPromptAckLocked("v2", true, "")
	bridge.mu.Unlock()
	check("after it took a prompt in that turn", "s", "child")
	state("idle")
	check("after both")
}

func TestAcpSharedAttachFailsAProviderThatCannotBeToldItsRequestFailed(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	// The provider never reads its input.
	providerInput, providerPeer := net.Pipe()
	defer providerPeer.Close()
	bridge.stdin = providerInput
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	ackShared(t, bridge, ipad, testTokenIPad, 1)
	// The writer takes one frame and blocks writing it. Filling the queue
	// before it has would leave room for one more once it does.
	if err := bridge.queueProviderInput(json.RawMessage(`{}`), nil); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(time.Second)
	for {
		bridge.mu.Lock()
		taken := len(bridge.providerInput) == 0
		bridge.mu.Unlock()
		if taken {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the provider input writer did not start")
		}
		time.Sleep(time.Millisecond)
	}
	for bridge.queueProviderInput(json.RawMessage(`{}`), nil) == nil {
	}

	// The iPad is gone with a request it may have acted on. The error the
	// bridge answers for it is the only answer that request will get, and
	// the provider has no room for it.
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	bridge.mu.Lock()
	state := bridge.state
	bridge.mu.Unlock()
	if state != "protocol_error" {
		t.Fatalf("state = %q, want the provider failed rather than left waiting", state)
	}
}

func TestAcpSharedAttachCountsAPromptInFlightBeforeItIsAnnounced(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	// A device told of the prompt may ask at once whether its turn runs.
	announced, busyThen := 0, false
	bridge.beforePublishVisible = func(message acpWireMessage) {
		if !bytes.Contains(message.Data, []byte(acpPeerPromptMethod)) {
			return
		}
		announced++
		busyThen = slices.Contains(bridge.inFlightSessionRefsLocked(), acpPushSessionIDRef("s"))
	}
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	sendTestClientInput(t, ipad, testPromptInput)
	nextProviderLine(t, lines)
	readSharedOutput(t, iphoneReader, iphone, 1)
	bridge.mu.Lock()
	gotAnnounced, gotBusy := announced, busyThen
	bridge.mu.Unlock()
	if gotAnnounced != 1 || !gotBusy {
		t.Fatalf("announced = %d, in flight by then = %v, want the turn counted first",
			gotAnnounced, gotBusy)
	}
}

func TestAcpHostPromptReachesADeviceThatWasAway(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	publishTestProviderFrame(t, bridge, testAgentUpdate)

	// The bridge asks the agent something with nobody attached, and the
	// agent answers without repeating the prompt.
	ended := make(chan error, 1)
	go func() {
		_, err := bridge.hostPrompt(context.Background(), "s", "Carry on")
		ended <- err
	}()
	sent := parseAcpEnvelope([]byte(nextProviderLine(t, lines)))
	if sent.method != acpPromptMethod {
		t.Fatalf("provider input = %#v, want the prompt", sent)
	}
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":`+string(sent.ID)+`,"result":{"stopReason":"end_turn"}}`)
	select {
	case err := <-ended:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(testHangGuard):
		t.Fatal("the turn did not end")
	}

	// A device that had the first update gets the prompt before the answer.
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	prompt := readSharedOutput(t, iphoneReader, iphone, 2)
	if prompt.Method != acpHostPromptMethod || prompt.Params.SessionID != "s" ||
		string(prompt.Params.RequestID) != string(sent.ID) ||
		len(prompt.Params.Prompt) != 1 || !bytes.Contains(prompt.Params.Prompt[0], []byte("Carry on")) {
		t.Fatalf("frame = %#v, want the prompt", prompt)
	}
	if answer := readSharedOutput(t, iphoneReader, iphone, 3); answer.Method != "session/update" {
		t.Fatalf("frame = %#v, want the answer", answer)
	}

	// One that takes the transcript finds the prompt there, and only there.
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "adaptive",
		Capabilities: []string{"transcript_tail", acpSharedAttachCapability},
	})
	shown := 0
	for {
		frame := readTestAcpFrame(t, reader, peer)
		if bytes.Contains(frame.Data, []byte("Carry on")) {
			shown++
		}
		if frame.Type == "replay_end" {
			break
		}
	}
	if shown != 1 {
		t.Fatalf("the prompt was sent %d times, want once", shown)
	}
}

func TestAcpHostPromptTheProviderDidNotGetIsWithdrawn(t *testing.T) {
	t.Parallel()
	// The provider's input is closed, so the prompt cannot be sent on.
	bridge := newTestAcpBridge()
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	if _, err := bridge.hostPrompt(context.Background(), "s", "Carry on"); err == nil {
		t.Fatal("the prompt was sent")
	}
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	prompt := readSharedOutput(t, iphoneReader, iphone, 2)
	withdrawn := readSharedOutput(t, iphoneReader, iphone, 3)
	if prompt.Method != acpHostPromptMethod || withdrawn.Method != acpPeerPromptWithdrawnMethod ||
		withdrawn.Params.SessionID != "s" || len(prompt.Params.RequestID) == 0 ||
		string(withdrawn.Params.RequestID) != string(prompt.Params.RequestID) {
		t.Fatalf("frames = %#v and %#v, want the prompt withdrawn", prompt, withdrawn)
	}
}

func TestAcpSharedAttachForgetsAPromptTheProviderDidNotGet(t *testing.T) {
	t.Parallel()
	// The provider's input is closed, so the prompt cannot be sent on.
	bridge := newTestAcpBridge()
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	sendTestClientInput(t, ipad, testPromptInput)
	readSharedPassive(t, ipadReader, ipad, 1)
	readSharedPassive(t, ipadReader, ipad, 2)
	if refused := readTestAcpFrame(t, ipadReader, ipad); refused.Type != "error" {
		t.Fatalf("frame = %#v, want the prompt refused", refused)
	}
	// The iPhone was shown the prompt, and takes it out again.
	if announced := readSharedOutput(t, iphoneReader, iphone, 1); announced.Method != acpPeerPromptMethod {
		t.Fatalf("frame = %#v, want the prompt announced", announced)
	}
	if withdrawn := readSharedOutput(t, iphoneReader, iphone, 2); withdrawn.Method != acpPeerPromptWithdrawnMethod ||
		withdrawn.Params.SessionID != "s" || string(withdrawn.Params.RequestID) != `"prompt-1"` {
		t.Fatalf("frame = %#v, want the prompt withdrawn", withdrawn)
	}
	if info := bridge.snapshot(); info.InFlightTurn != 0 || len(info.InFlightSessionRefs) != 0 {
		t.Fatalf("status = %d in flight for %v, want none", info.InFlightTurn, info.InFlightSessionRefs)
	}
}

const testCommandRequest = `{"jsonrpc":"2.0","id":"term-1","method":"terminal/create","params":{"sessionId":"s","command":"make"}}`

const testSessionCancel = `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}}`

const (
	testForkPrompt = `{"jsonrpc":"2.0","id":"prompt-fork","method":"session/prompt","params":{"sessionId":"fork","prompt":[{"type":"text","text":"in the fork"}]}}`
	testWriteInS   = `{"jsonrpc":"2.0","id":"write-s","method":"fs/write_text_file","params":{"sessionId":"s","path":"/notes","content":"new"}}`
	testWriteFork  = `{"jsonrpc":"2.0","id":"write-fork","method":"fs/write_text_file","params":{"sessionId":"fork","path":"/notes","content":"new"}}`
)

func TestAcpSharedAttachGivesAChatsRequestToADeviceThatHasItOpen(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	// Both devices have one chat open, and the iPhone a fork of it too, on
	// the same provider.
	declareSharedSessions(t, bridge, ipad, testTokenIPad, "s")
	declareSharedSessions(t, bridge, iphone, testTokenIPhone, "s", "fork")
	assertPrimary(t, bridge, "iPad")

	// A write needs approving where its chat is open, and only the iPhone
	// shows the fork.
	publishTestProviderFrame(t, bridge, testWriteFork)
	readSharedPassive(t, ipadReader, ipad, 1)
	if frame := readSharedOutput(t, iphoneReader, iphone, 1); frame.Method != "fs/write_text_file" {
		t.Fatalf("frame = %#v, want the fork's write", frame)
	}
	// Both have the first chat open, and the primary serves it.
	publishTestProviderFrame(t, bridge, testWriteInS)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedPassive(t, iphoneReader, iphone, 2)
	// A chat no device has open is the primary's too.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"write-other","method":"fs/write_text_file","params":{"sessionId":"other","path":"/notes","content":"new"}}`)
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedPassive(t, iphoneReader, iphone, 3)
	assertPrimary(t, bridge, "iPad")
}

// declareSharedSessions sends the sessions the client with token has open,
// and waits for the bridge to record them.
func declareSharedSessions(t *testing.T, bridge *acpBridge, conn net.Conn, token string, sessions ...string) {
	t.Helper()
	_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "sessions",
		Sessions: sessions,
	}); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(time.Second)
	for {
		bridge.mu.Lock()
		var open []string
		for _, client := range bridge.clients {
			if client.token == token {
				open = slices.Sorted(slices.Values(client.sessions))
			}
		}
		bridge.mu.Unlock()
		want := slices.Sorted(slices.Values(sessions))
		if slices.Equal(open, want) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the bridge has %v open for the client, want %v", open, want)
		}
		time.Sleep(time.Millisecond)
	}
}

func TestAcpSharedAttachGivesAChatsRequestToADeviceThatSaysItHasItOpen(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	declareSharedSessions(t, bridge, ipad, testTokenIPad, "s")
	sendTestClientInput(t, ipad, testPromptInput)
	nextProviderLine(t, lines)
	readSharedPassive(t, ipadReader, ipad, 1)

	// The iPhone's app restarted while the turn of its chat, a fork, ran.
	// It joins that turn without loading or resuming the chat, so all the
	// bridge hears of the chat is the hello naming it.
	iphone, iphoneReader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
		DeviceLabel:  "iPhone",
		ClientToken:  testTokenIPhone,
		LastAck:      1,
		Sessions:     []string{"fork"},
	})
	if hello := readTestAcpFrame(t, iphoneReader, iphone); !hello.CanSend {
		t.Fatalf("hello = %#v, want to send", hello)
	}
	assertPrimary(t, bridge, "iPad")

	// The iPad cannot show the fork's write, and the iPhone can.
	publishTestProviderFrame(t, bridge, testWriteFork)
	readSharedPassive(t, ipadReader, ipad, 2)
	if frame := readSharedOutput(t, iphoneReader, iphone, 2); frame.Method != "fs/write_text_file" {
		t.Fatalf("frame = %#v, want the fork's write", frame)
	}

	// The iPhone opens the first chat too and sends to it, so that chat's
	// writes are the iPhone's.
	declareSharedSessions(t, bridge, iphone, testTokenIPhone, "fork", "s")
	sendTestClientInput(t, iphone, testPhonePrompt)
	nextProviderLine(t, lines)
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedPassive(t, iphoneReader, iphone, 3)
	publishTestProviderFrame(t, bridge, testWriteInS)
	readSharedPassive(t, ipadReader, ipad, 4)
	readSharedOutput(t, iphoneReader, iphone, 4)

	// It closes that chat and keeps the fork. Nothing about that reaches
	// the provider, and the chat's next write goes to the iPad, which still
	// has it open.
	declareSharedSessions(t, bridge, iphone, testTokenIPhone, "fork")
	assertPrimary(t, bridge, "iPhone")
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"write-again","method":"fs/write_text_file","params":{"sessionId":"s","path":"/notes","content":"newer"}}`)
	if frame := readSharedOutput(t, ipadReader, ipad, 5); string(frame.ID) != `"write-again"` {
		t.Fatalf("frame = %#v, want the first chat's write", frame)
	}
	readSharedPassive(t, iphoneReader, iphone, 5)
}
