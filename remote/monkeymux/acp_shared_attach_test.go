package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net"
	"slices"
	"sync/atomic"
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

// evictSharedReplayEvent drops a retained event, as trimming does once the
// buffer is over its limit and nothing pins the event.
func evictSharedReplayEvent(t *testing.T, bridge *acpBridge, sequence uint64) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for {
		bridge.mu.Lock()
		// A client still reading its replay reads the array unlocked.
		if bridge.replayReaders == 0 {
			break
		}
		bridge.mu.Unlock()
		if time.Now().After(deadline) {
			t.Fatal("a client is still reading its replay")
		}
		time.Sleep(time.Millisecond)
	}
	defer bridge.mu.Unlock()
	for index, event := range bridge.replay {
		if event.message.Sequence != sequence {
			continue
		}
		if event.pendingID != "" {
			t.Fatalf("event %d is pinned and would not be evicted", sequence)
		}
		bridge.replayBytes -= event.bytes
		bridge.replay = slices.Delete(bridge.replay, index, index+1)
		return
	}
	t.Fatalf("no retained event %d", sequence)
}

// sendSharedAnswer sends an answer stamped with seen, the last sequence the
// client had committed when it wrote it.
func sendSharedAnswer(t *testing.T, conn net.Conn, data string, seen uint64) {
	t.Helper()
	_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "input",
		Ack:     seen,
		Data:    json.RawMessage(data),
	}); err != nil {
		t.Fatal(err)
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

func TestAcpSharedAttachFailsWhatALostDeviceWasSentAndMovesTheRest(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	ackShared(t, bridge, ipad, testTokenIPad, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	const second = `{"jsonrpc":"2.0","id":"read-2","method":"fs/read_text_file","params":{"sessionId":"s","path":"/more"}}`
	publishTestProviderFrame(t, bridge, second)
	readSharedPassive(t, iphoneReader, iphone, 2)

	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	assertPrimary(t, bridge, "iPhone")
	// The iPad received the first request and may have acted on it, so the
	// agent is told it failed. The notice that it is no longer the iPad's
	// is not for the iPhone.
	assertProviderError(t, lines, `"read-1"`, acpDeviceLostErrorCode)
	readSharedPassive(t, iphoneReader, iphone, 3)
	// No device was sent the second. The iPhone passed its place in the
	// sequence, so it is sent the request again.
	if frame := readSharedOutput(t, iphoneReader, iphone, 4); string(frame.ID) != `"read-2"` {
		t.Fatalf("frame = %#v, want the second request", frame)
	}

	const secondAnswer = `{"jsonrpc":"2.0","id":"read-2","result":{"content":"more"}}`
	sendTestClientInput(t, iphone, secondAnswer)
	if line := nextProviderLine(t, lines); line != secondAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}

	// The iPad resumes as a second device, and drops the request it held.
	ipad, ipadReader, hello := attachSharedClient(t, bridge, "iPad", testTokenIPad, 1)
	if !hello.CanSend {
		t.Fatalf("hello = %#v, want to send", hello)
	}
	readSharedPassive(t, ipadReader, ipad, 2)
	if resolved := readSharedOutput(t, ipadReader, ipad, 3); resolved.Method != acpPeerRequestResolvedMethod ||
		string(resolved.Params.RequestID) != `"read-1"` {
		t.Fatalf("frame = %#v, want the first request resolved", resolved)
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

func TestAcpSharedAttachMovesARequestItsDeviceNeverAcknowledged(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	// The iPad's app was suspended before the request came: it is written to
	// a connection nothing reads.
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedPassive(t, iphoneReader, iphone, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()

	readSharedPassive(t, iphoneReader, iphone, 2)
	if frame := readSharedOutput(t, iphoneReader, iphone, 3); string(frame.ID) != `"read-1"` {
		t.Fatalf("frame = %#v, want the read request", frame)
	}

	// The iPad had the request after all, and comes back with its answer
	// before it reads that the request moved. Only the iPhone's counts.
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 1)
	sendTestClientInput(t, ipad, `{"jsonrpc":"2.0","id":"read-1","result":{"content":"stale"}}`)
	const cancel = `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}}`
	sendTestClientInput(t, ipad, cancel)
	if line := nextProviderLine(t, lines); line != cancel {
		t.Fatalf("provider input = %s, want only the cancel", line)
	}
	if resolved := readSharedOutput(t, ipadReader, ipad, 2); resolved.Method != acpPeerRequestResolvedMethod {
		t.Fatalf("frame = %#v, want the request resolved", resolved)
	}
	sendTestClientInput(t, iphone, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}
}

func TestAcpSharedAttachHandsARequestOverInSequence(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedPassive(t, iphoneReader, iphone, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	assertPrimary(t, bridge, "iPhone")

	// The iPhone's connection drops before it reads the request it was
	// handed. Its resume delivers it.
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 0)
	iphone, iphoneReader, hello := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	if !hello.CanSend || hello.ReplayMode != "" {
		t.Fatalf("hello = %#v, want a resume that may send", hello)
	}
	if frame := readSharedOutput(t, iphoneReader, iphone, 2); string(frame.ID) != `"read-1"` {
		t.Fatalf("frame = %#v, want the read request", frame)
	}

	// A resume past it does not deliver it a second time.
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 0)
	iphone, iphoneReader, _ = attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 2)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	if frame := readSharedOutput(t, iphoneReader, iphone, 3); frame.Method != "session/update" {
		t.Fatalf("frame = %#v, want the agent's update", frame)
	}
	sendTestClientInput(t, iphone, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}
}

func TestAcpSharedAttachResumeFromBeforeAHandedOverRequestDeliversItOnce(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"term-1","method":"terminal/create","params":{"sessionId":"s","command":"make"}}`)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	assertPrimary(t, bridge, "iPhone")

	// The iPhone's connection drops before it reads either frame. Both the
	// request's own place and the handover are now its to replay; acting on
	// both would run the command twice.
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 0)
	iphone, iphoneReader, _ = attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	readSharedPassive(t, iphoneReader, iphone, 2)
	if frame := readSharedOutput(t, iphoneReader, iphone, 3); string(frame.ID) != `"term-1"` {
		t.Fatalf("frame = %#v, want the terminal request", frame)
	}
}

func TestAcpSharedAttachHandsARequestOverAgainWhenTheBufferLetItsHandoverGo(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedPassive(t, iphoneReader, iphone, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	assertPrimary(t, bridge, "iPhone")

	// The iPhone drops before it reads the handover, which the buffer then
	// lets go. The request's own event is kept, but that one the iPhone is
	// sent as a passive frame.
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 0)
	evictSharedReplayEvent(t, bridge, 2)

	iphone, iphoneReader, _ = attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	if overflow := readTestAcpFrame(t, iphoneReader, iphone); overflow.Type != "overflow" {
		t.Fatalf("frame = %#v, want the replay marked incomplete", overflow)
	}
	if frame := readSharedOutput(t, iphoneReader, iphone, 3); string(frame.ID) != `"read-1"` {
		t.Fatalf("frame = %#v, want the read request", frame)
	}
	sendTestClientInput(t, iphone, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}
}

func TestAcpSharedAttachFailsAHandedOverRequestItsNewDeviceReceived(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedPassive(t, iphoneReader, iphone, 1)
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 0)

	// The iPhone comes back alone, past the request's place in the
	// sequence, and is sent it after its replay.
	iphone, iphoneReader, hello := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 1)
	if !hello.CanSend || hello.ReplayMode != "" {
		t.Fatalf("hello = %#v, want a resume that may send", hello)
	}
	if frame := readSharedOutput(t, iphoneReader, iphone, 2); string(frame.ID) != `"read-1"` {
		t.Fatalf("frame = %#v, want the read request", frame)
	}
	ackShared(t, bridge, iphone, testTokenIPhone, 2)

	// It has the request now, so losing it fails the request: the Mac is
	// not asked to do what the iPhone may have done.
	mac, macReader, _ := attachSharedClient(t, bridge, "Mac", testTokenMac, 0)
	if end := readTestAcpFrame(t, macReader, mac); end.Type != "replay_end" {
		t.Fatalf("frame = %#v (data %s), want no request for the Mac", end, end.Data)
	}
	_ = iphone.Close()
	waitForSharedClients(t, bridge, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	assertProviderError(t, lines, `"read-1"`, acpDeviceLostErrorCode)
	assertPrimary(t, bridge, "Mac")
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

func TestAcpSharedAttachOnlyDeviceTakesEverythingAtOnce(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 0)

	// The app was killed before it acknowledged the request and started
	// again: a new process on the same device, with no other device attached
	// that the request could wait for.
	restarted, reader, hello := attachSharedClient(t, bridge, "iPad", testTokenIPhone, 0)
	if !hello.CanSend {
		t.Fatalf("hello = %#v, want a writer", hello)
	}
	pending := readTestAcpFrame(t, reader, restarted)
	if pending.Type != "pending" || string(pending.Data) != testReadRequest {
		t.Fatalf("frame = %#v (data %s), want the read request", pending, pending.Data)
	}
}

func TestAcpSharedAttachRestartedAppIsNotGivenWhatItsOldProcessReceived(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	ackShared(t, bridge, ipad, testTokenIPad, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 0)

	restarted, reader, hello := attachSharedClient(t, bridge, "iPad", testTokenIPhone, 0)
	if !hello.CanSend {
		t.Fatalf("hello = %#v, want a writer", hello)
	}
	assertProviderError(t, lines, `"read-1"`, acpDeviceLostErrorCode)
	// Its replay has the request's place in the sequence and nothing to act
	// on; the next event is the first it is sent with content.
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	for {
		frame := readTestAcpFrame(t, reader, restarted)
		if len(frame.Data) == 0 {
			continue
		}
		var content testSharedFrame
		if err := json.Unmarshal(frame.Data, &content); err != nil {
			t.Fatal(err)
		}
		if content.Method == "session/update" {
			break
		}
		t.Fatalf("frame = %#v (data %s), want nothing before the update", frame, frame.Data)
	}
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

func TestAcpSharedAttachSendsOneLoadOfASessionAtATime(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	// A provider may answer two loads in either order, and their history
	// does not say whose it is: the iPad's waits for the iPhone's to end.
	const second = `{"jsonrpc":"2.0","id":"load-2","method":"session/load","params":{"sessionId":"s","cwd":"/","mcpServers":[]}}`
	sendTestClientInput(t, ipad, second)
	expectNoProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedPassive(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)

	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-1","result":{}}`)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedOutput(t, iphoneReader, iphone, 2)
	if line := nextProviderLine(t, lines); line != second {
		t.Fatalf("provider input = %s, want the iPad's load", line)
	}
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedPassive(t, iphoneReader, iphone, 3)
}

func TestAcpSharedAttachHoldsAPromptUntilAnotherDevicesLoadEnds(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	sendTestClientInput(t, ipad, testPromptInput)
	expectNoProviderLine(t, lines)

	// The prompt follows the load, so the load's history cannot hold it and
	// the reply cannot be taken for history.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"load-1","result":{}}`)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	if line := nextProviderLine(t, lines); line != testPromptInput {
		t.Fatalf("provider input = %s, want the iPad's prompt", line)
	}
	readSharedPassive(t, ipadReader, ipad, 2)
	if announced := readSharedOutput(t, iphoneReader, iphone, 2); announced.Method != acpPeerPromptMethod {
		t.Fatalf("frame = %#v, want the prompt announced", announced)
	}
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedOutput(t, iphoneReader, iphone, 3)
}

func TestAcpSharedAttachSendsOnAHeldPromptWhenTheProviderAsksItsDevice(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	sendTestClientInput(t, ipad, testPromptInput)
	expectNoProviderLine(t, lines)

	// The load may not end before the iPad answers, and its answer waits
	// behind its prompt.
	publishTestProviderFrame(t, bridge, testReadRequest)
	if line := nextProviderLine(t, lines); line != testPromptInput {
		t.Fatalf("provider input = %s, want the iPad's prompt", line)
	}
	if request := readSharedOutput(t, ipadReader, ipad, 1); request.Method != "fs/read_text_file" {
		t.Fatalf("frame = %#v, want the read request", request)
	}
	readSharedPassive(t, iphoneReader, iphone, 1)
	sendTestClientInput(t, ipad, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the iPad's answer", line)
	}
}

func TestAcpSharedAttachSendsEveryDeviceWhatOverlapsALoadThatOutlastsTheWait(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	bridge.sharedLoadWait = 20 * time.Millisecond
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	mac, macReader, _ := attachSharedClient(t, bridge, "Mac", testTokenMac, 0)

	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedPassive(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	readSharedPassive(t, macReader, mac, 1)

	// The iPad's prompt goes on once it has waited. Its reply and the
	// iPhone's history now arrive together, and no device may miss either.
	sendTestClientInput(t, ipad, testPromptInput)
	if line := nextProviderLine(t, lines); line != testPromptInput {
		t.Fatalf("provider input = %s, want the iPad's prompt", line)
	}
	readSharedPassive(t, ipadReader, ipad, 2)
	readSharedOutput(t, iphoneReader, iphone, 2)
	readSharedOutput(t, macReader, mac, 2)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedOutput(t, iphoneReader, iphone, 3)
	readSharedOutput(t, macReader, mac, 3)

}

func TestAcpSharedAttachSendsEveryDeviceTwoLoadsThatOverlap(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	bridge.sharedLoadWait = 20 * time.Millisecond
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	sendTestClientInput(t, iphone, testLoadInput)
	nextProviderLine(t, lines)
	// The iPhone's load outlasts the wait, so the iPad's runs beside it.
	// Whose history each frame is cannot be told: neither device is sent
	// only the other's.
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

func TestAcpSharedAttachAnnouncesAnAnswerBeforeTheProviderReusesItsRequestID(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)

	// The provider has the iPad's answer, and asks again under the same ID
	// before the bridge has told the iPhone of that answer. The steps are
	// the input loop's, with the provider's request between the last two.
	answer := parseAcpEnvelope(json.RawMessage(testAllowAnswer))
	client := sharedTestClient(t, bridge, testTokenIPad)
	number := takeSharedAnswer(t, bridge, client, testAllowAnswer)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	bridge.publishOwedResolution(acpRequestKey(answer.ID), number)

	// Told of the answer after the new request, the iPhone would drop the
	// new request with it.
	if resolved := readSharedOutput(t, iphoneReader, iphone, 2); resolved.Method != acpPeerRequestResolvedMethod {
		t.Fatalf("frame = %#v, want the answer announced first", resolved)
	}
	if again := readSharedOutput(t, iphoneReader, iphone, 3); again.Method != acpPermissionRequestMethod ||
		string(again.ID) != `"permission-1"` {
		t.Fatalf("frame = %#v, want the provider's new request", again)
	}
	readSharedPassive(t, ipadReader, ipad, 2)
	readSharedOutput(t, ipadReader, ipad, 3)
	// And told once.
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	if update := readSharedOutput(t, iphoneReader, iphone, 4); update.Method != "session/update" {
		t.Fatalf("frame = %#v, want the agent's update", update)
	}
}

// takeSharedAnswer takes client's answer to a request every device was given
// as the input loop does, up to the point where the provider has it, and
// returns the answer's number.
func takeSharedAnswer(t *testing.T, bridge *acpBridge, client *acpBridgeClient, data string) uint64 {
	t.Helper()
	answer := parseAcpEnvelope(json.RawMessage(data))
	if bridge.claimClientResponseFrom(client, answer, 0) != acpClaimForward {
		t.Fatal("the answer was not taken")
	}
	number := bridge.observeSharedInput(client, answer)
	if number == 0 {
		t.Fatal("the answer was not taken as the one for every device")
	}
	if err := bridge.forwardInputFromClient(client.id, json.RawMessage(data), answer); err != nil {
		t.Fatal(err)
	}
	return number
}

func TestAcpSharedAttachTellsTheRightDevicesWhenAnAnswersNoticeCrossesItsIDsReuse(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	key := acpRequestKey(json.RawMessage(`"permission-1"`))

	// The provider has the iPad's answer. What tells the iPhone of it has
	// read which device to leave out, and stalls there.
	ipadClient := sharedTestClient(t, bridge, testTokenIPad)
	first := takeSharedAnswer(t, bridge, ipadClient, testAllowAnswer)
	nextProviderLine(t, lines)
	stalled := acpEventRoute{except: ipadClient.identity(), resolves: key, answer: first}

	// The provider asks again under the same ID, which announces the iPad's
	// answer first, and this time the iPhone answers.
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	second := takeSharedAnswer(t, bridge, sharedTestClient(t, bridge, testTokenIPhone), testAllowAnswer)
	nextProviderLine(t, lines)

	// The stalled notice goes on. The answer owed now is the iPhone's, which
	// the iPad has yet to hear of: leaving the iPad out would leave its
	// request showing.
	bridge.publishNotice(acpRequestResolvedNotice(json.RawMessage(key)), stalled)
	bridge.publishOwedResolution(key, second)

	readSharedPassive(t, ipadReader, ipad, 2)
	readSharedOutput(t, ipadReader, ipad, 3)
	if resolved := readSharedOutput(t, ipadReader, ipad, 4); resolved.Method != acpPeerRequestResolvedMethod {
		t.Fatalf("frame = %#v, want the iPhone's answer announced to the iPad", resolved)
	}
	readSharedOutput(t, iphoneReader, iphone, 2)
	readSharedOutput(t, iphoneReader, iphone, 3)
	readSharedPassive(t, iphoneReader, iphone, 4)
	// And each answer was announced once.
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	readSharedOutput(t, ipadReader, ipad, 5)
	readSharedOutput(t, iphoneReader, iphone, 5)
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

// countingProviderInput is a provider's input that counts its writes.
type countingProviderInput struct{ writes atomic.Int64 }

func (p *countingProviderInput) Write(data []byte) (int, error) {
	p.writes.Add(1)
	return len(data), nil
}

func (p *countingProviderInput) Close() error { return nil }

func TestAcpSharedAttachTellsALostDeviceBeforeTheProviderHasItsError(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	provider := &countingProviderInput{}
	bridge.stdin = provider
	// The provider may ask again under the request's ID once it has the
	// error. The notice that the request is over must be in the sequence by
	// then, or the device that comes back takes it for the new request.
	notices, errorFirst := 0, false
	bridge.beforePublishVisible = func(message acpWireMessage) {
		if !bytes.Contains(message.Data, []byte(acpPeerRequestResolvedMethod)) {
			return
		}
		notices++
		errorFirst = bridge.providerInputWriting || len(bridge.providerInput) > 0 ||
			provider.writes.Load() > 0
	}
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	ackShared(t, bridge, ipad, testTokenIPad, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)

	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	bridge.mu.Lock()
	gotNotices, gotErrorFirst := notices, errorFirst
	bridge.mu.Unlock()
	if gotNotices != 1 || gotErrorFirst {
		t.Fatalf("notices = %d, error sent first = %v, want one notice ahead of the error",
			gotNotices, gotErrorFirst)
	}
	readSharedPassive(t, iphoneReader, iphone, 2)
	deadline := time.Now().Add(time.Second)
	for provider.writes.Load() == 0 {
		if time.Now().After(deadline) {
			t.Fatal("the provider was not sent the error")
		}
		time.Sleep(time.Millisecond)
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

func TestAcpSharedAttachDropsAnAnswerWrittenBeforeItsRequestIDWasReused(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)

	// Both devices allow it. The provider has the iPad's answer and asks
	// about something else under the same ID while the iPhone's is on its
	// way.
	sendSharedAnswer(t, ipad, testAllowAnswer, 1)
	if line := nextProviderLine(t, lines); line != testAllowAnswer {
		t.Fatalf("provider input = %s, want the iPad's answer", line)
	}
	readSharedPassive(t, ipadReader, ipad, 2)
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 3)

	// The iPhone wrote its answer having seen only the first request, so it
	// does not decide the second.
	sendSharedAnswer(t, iphone, testAllowAnswer, 1)
	const cancel = `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}}`
	sendTestClientInput(t, iphone, cancel)
	if line := nextProviderLine(t, lines); line != cancel {
		t.Fatalf("provider input = %s, want only the cancel", line)
	}

	// Once it has the second request, its answer counts.
	readSharedOutput(t, iphoneReader, iphone, 2)
	readSharedOutput(t, iphoneReader, iphone, 3)
	sendSharedAnswer(t, iphone, testAllowAnswer, 3)
	if line := nextProviderLine(t, lines); line != testAllowAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}
}

const testCommandRequest = `{"jsonrpc":"2.0","id":"term-1","method":"terminal/create","params":{"sessionId":"s","command":"make"}}`

func TestAcpSharedAttachFailsACommandItsLostDeviceNeverAcknowledged(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	// The iPad reads the command and its connection drops before it has
	// acknowledged it. A device starts a command before it acknowledges
	// it, so the command may be running.
	publishTestProviderFrame(t, bridge, testCommandRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()

	assertProviderError(t, lines, `"term-1"`, acpDeviceLostErrorCode)
	assertPrimary(t, bridge, "iPhone")
	// The iPhone is not asked to run it: the next thing it is sent with
	// content is the agent's update.
	readSharedPassive(t, iphoneReader, iphone, 2)
	publishTestProviderFrame(t, bridge, testAgentUpdate)
	if update := readSharedOutput(t, iphoneReader, iphone, 3); update.Method != "session/update" {
		t.Fatalf("frame = %#v, want the agent's update", update)
	}
}

func TestAcpSharedAttachLoneDeviceTakesACommandNoDeviceAcknowledged(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	// Written to an app the system has suspended, which it then kills.
	publishTestProviderFrame(t, bridge, testCommandRequest)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 0)

	// The app starts again with no other device attached, and takes the
	// command over as a writer taking a free lease does.
	restarted, reader, hello := attachSharedClient(t, bridge, "iPad", testTokenIPhone, 0)
	if !hello.CanSend {
		t.Fatalf("hello = %#v, want a writer", hello)
	}
	pending := readTestAcpFrame(t, reader, restarted)
	if pending.Type != "pending" || string(pending.Data) != testCommandRequest {
		t.Fatalf("frame = %#v (data %s), want the command", pending, pending.Data)
	}
}

const testSessionCancel = `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}}`

func TestAcpSharedAttachDropsADevicesAnswerWrittenBeforeItWasSentTheRequest(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	// The iPad makes a terminal, so requests about it are the iPad's.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"create-1","method":"terminal/create","params":{"sessionId":"s","command":"ls"}}`)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedPassive(t, iphoneReader, iphone, 1)
	const created = `{"jsonrpc":"2.0","id":"create-1","result":{"terminalId":"term-1"}}`
	sendSharedAnswer(t, ipad, created, 1)
	if line := nextProviderLine(t, lines); line != created {
		t.Fatalf("provider input = %s, want the terminal", line)
	}

	// Both devices allow a permission request, and the provider has the
	// iPhone's answer first. It then uses the request's ID again, for the
	// terminal's output, while the iPad's answer is on its way.
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedOutput(t, iphoneReader, iphone, 2)
	sendSharedAnswer(t, iphone, testAllowAnswer, 2)
	if line := nextProviderLine(t, lines); line != testAllowAnswer {
		t.Fatalf("provider input = %s, want the iPhone's answer", line)
	}
	readSharedOutput(t, ipadReader, ipad, 3)
	readSharedPassive(t, iphoneReader, iphone, 3)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"permission-1","method":"terminal/output","params":{"sessionId":"s","terminalId":"term-1"}}`)
	readSharedPassive(t, iphoneReader, iphone, 4)

	// The iPad serves that request, but wrote this answer before it had it.
	sendSharedAnswer(t, ipad, testAllowAnswer, 2)
	sendTestClientInput(t, ipad, testSessionCancel)
	if line := nextProviderLine(t, lines); line != testSessionCancel {
		t.Fatalf("provider input = %s, want only the cancel", line)
	}

	// A connection that drops changes nothing: the answer is sent again as
	// it was written.
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	ipad, ipadReader, _ = attachSharedClient(t, bridge, "iPad", testTokenIPad, 3)
	if frame := readSharedOutput(t, ipadReader, ipad, 4); frame.Method != "terminal/output" {
		t.Fatalf("frame = %#v, want the terminal request", frame)
	}
	sendSharedAnswer(t, ipad, testAllowAnswer, 2)
	sendTestClientInput(t, ipad, testSessionCancel)
	if line := nextProviderLine(t, lines); line != testSessionCancel {
		t.Fatalf("provider input = %s, want only the cancel", line)
	}

	// The answer it writes with the request in hand counts.
	const output = `{"jsonrpc":"2.0","id":"permission-1","result":{"output":"notes","truncated":false}}`
	sendSharedAnswer(t, ipad, output, 4)
	if line := nextProviderLine(t, lines); line != output {
		t.Fatalf("provider input = %s, want the terminal's output", line)
	}
}

func TestAcpSharedAttachDropsAnAnswerWrittenBeforeItsRequestWasHandedOver(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	// The provider has the iPad's answer to a permission request, and uses
	// the request's ID again to read a file, which the iPad serves.
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	sendSharedAnswer(t, ipad, testAllowAnswer, 1)
	if line := nextProviderLine(t, lines); line != testAllowAnswer {
		t.Fatalf("provider input = %s, want the iPad's answer", line)
	}
	readSharedOutput(t, iphoneReader, iphone, 2)
	const read = `{"jsonrpc":"2.0","id":"permission-1","method":"fs/read_text_file","params":{"sessionId":"s","path":"/notes"}}`
	publishTestProviderFrame(t, bridge, read)
	readSharedPassive(t, iphoneReader, iphone, 3)

	// The iPad is lost before it has the read, which moves to the iPhone.
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 1)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()
	readSharedPassive(t, iphoneReader, iphone, 4)
	if frame := readSharedOutput(t, iphoneReader, iphone, 5); frame.Method != "fs/read_text_file" {
		t.Fatalf("frame = %#v, want the read request", frame)
	}

	// The iPhone wrote its own answer to the permission request after the
	// read's first place in the sequence, where it was sent nothing, and
	// before the read was handed to it.
	sendSharedAnswer(t, iphone, testAllowAnswer, 4)
	sendTestClientInput(t, iphone, testSessionCancel)
	if line := nextProviderLine(t, lines); line != testSessionCancel {
		t.Fatalf("provider input = %s, want only the cancel", line)
	}
	const content = `{"jsonrpc":"2.0","id":"permission-1","result":{"content":"notes"}}`
	sendSharedAnswer(t, iphone, content, 5)
	if line := nextProviderLine(t, lines); line != content {
		t.Fatalf("provider input = %s, want the file", line)
	}
}

const (
	testForkPrompt = `{"jsonrpc":"2.0","id":"prompt-fork","method":"session/prompt","params":{"sessionId":"fork","prompt":[{"type":"text","text":"in the fork"}]}}`
	testWriteInS   = `{"jsonrpc":"2.0","id":"write-s","method":"fs/write_text_file","params":{"sessionId":"s","path":"/notes","content":"new"}}`
	testWriteFork  = `{"jsonrpc":"2.0","id":"write-fork","method":"fs/write_text_file","params":{"sessionId":"fork","path":"/notes","content":"new"}}`
)

func TestAcpSharedAttachGivesAChatsRequestToTheDeviceThatActedInIt(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	// The iPad is in one chat and the iPhone in a fork of it, on the same
	// provider. The iPhone sent last, so it is primary.
	sendTestClientInput(t, ipad, testPromptInput)
	nextProviderLine(t, lines)
	readSharedPassive(t, ipadReader, ipad, 1)
	readSharedOutput(t, iphoneReader, iphone, 1)
	sendTestClientInput(t, iphone, testForkPrompt)
	nextProviderLine(t, lines)
	readSharedOutput(t, ipadReader, ipad, 2)
	readSharedPassive(t, iphoneReader, iphone, 2)
	assertPrimary(t, bridge, "iPhone")

	// A write needs approving where its chat is open: the iPhone does not
	// show the iPad's.
	publishTestProviderFrame(t, bridge, testWriteInS)
	if frame := readSharedOutput(t, ipadReader, ipad, 3); frame.Method != "fs/write_text_file" {
		t.Fatalf("frame = %#v, want the write", frame)
	}
	readSharedPassive(t, iphoneReader, iphone, 3)
	publishTestProviderFrame(t, bridge, testWriteFork)
	readSharedPassive(t, ipadReader, ipad, 4)
	readSharedOutput(t, iphoneReader, iphone, 4)
	// A chat no device is known to have open is the primary's, as before.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"write-other","method":"fs/write_text_file","params":{"sessionId":"other","path":"/notes","content":"new"}}`)
	readSharedPassive(t, ipadReader, ipad, 5)
	readSharedOutput(t, iphoneReader, iphone, 5)
	assertPrimary(t, bridge, "iPhone")

	const written = `{"jsonrpc":"2.0","id":"write-s","result":null}`
	sendTestClientInput(t, ipad, written)
	if line := nextProviderLine(t, lines); line != written {
		t.Fatalf("provider input = %s, want the iPad's answer", line)
	}

	// Answering a request about the first chat puts the iPhone's user in
	// it, and its next write goes there.
	publishTestProviderFrame(t, bridge, testPermissionRequest)
	readSharedOutput(t, ipadReader, ipad, 6)
	readSharedOutput(t, iphoneReader, iphone, 6)
	sendTestClientInput(t, iphone, testAllowAnswer)
	nextProviderLine(t, lines)
	readSharedOutput(t, ipadReader, ipad, 7)
	readSharedPassive(t, iphoneReader, iphone, 7)
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"write-again","method":"fs/write_text_file","params":{"sessionId":"s","path":"/notes","content":"newer"}}`)
	readSharedPassive(t, ipadReader, ipad, 8)
	readSharedOutput(t, iphoneReader, iphone, 8)
}

func TestAcpSharedAttachGivesAChatsRequestToADeviceThatOpenedIt(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad, ipadReader, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)

	// Both devices open the chat, and the iPhone forks it. Neither sends
	// anything, so the iPad stays primary.
	for sequence, step := range []struct {
		conn   net.Conn
		input  string
		answer string
	}{
		{ipad, `{"jsonrpc":"2.0","id":"resume-pad","method":"session/resume","params":{"sessionId":"s","cwd":"/","mcpServers":[]}}`,
			`{"jsonrpc":"2.0","id":"resume-pad","result":{}}`},
		{iphone, `{"jsonrpc":"2.0","id":"resume-phone","method":"session/resume","params":{"sessionId":"s","cwd":"/","mcpServers":[]}}`,
			`{"jsonrpc":"2.0","id":"resume-phone","result":{}}`},
		{iphone, `{"jsonrpc":"2.0","id":"fork-1","method":"session/fork","params":{"sessionId":"s","cwd":"/","mcpServers":[]}}`,
			`{"jsonrpc":"2.0","id":"fork-1","result":{"sessionId":"fork"}}`},
	} {
		sendTestClientInput(t, step.conn, step.input)
		nextProviderLine(t, lines)
		publishTestProviderFrame(t, bridge, step.answer)
		readSharedOutput(t, ipadReader, ipad, uint64(sequence+1))
		readSharedOutput(t, iphoneReader, iphone, uint64(sequence+1))
	}
	assertPrimary(t, bridge, "iPad")

	// Only the iPhone has the fork open.
	publishTestProviderFrame(t, bridge, testWriteFork)
	readSharedPassive(t, ipadReader, ipad, 4)
	if frame := readSharedOutput(t, iphoneReader, iphone, 4); frame.Method != "fs/write_text_file" {
		t.Fatalf("frame = %#v, want the fork's write", frame)
	}
	// Both have the first chat open, and the primary serves it.
	publishTestProviderFrame(t, bridge, testWriteInS)
	readSharedOutput(t, ipadReader, ipad, 5)
	readSharedPassive(t, iphoneReader, iphone, 5)
	assertPrimary(t, bridge, "iPad")
}

func TestAcpSharedAttachHandsARequestToADeviceThatHasItsChatOpen(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	iphone, iphoneReader, _ := attachSharedClient(t, bridge, "iPhone", testTokenIPhone, 0)
	mac, macReader, _ := attachSharedClient(t, bridge, "Mac", testTokenMac, 0)

	// The Mac and then the iPad send to one chat, and the iPhone to a fork.
	const macPrompt = `{"jsonrpc":"2.0","id":"prompt-mac","method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"from the Mac"}]}}`
	for sequence, step := range []struct {
		conn  net.Conn
		input string
	}{{mac, macPrompt}, {ipad, testPromptInput}, {iphone, testForkPrompt}} {
		sendTestClientInput(t, step.conn, step.input)
		nextProviderLine(t, lines)
		for _, device := range []struct {
			conn   net.Conn
			reader *bufio.Reader
		}{{iphone, iphoneReader}, {mac, macReader}} {
			if device.conn == step.conn {
				readSharedPassive(t, device.reader, device.conn, uint64(sequence+1))
			} else {
				readSharedOutput(t, device.reader, device.conn, uint64(sequence+1))
			}
		}
	}
	assertPrimary(t, bridge, "iPhone")

	// A read in the first chat is the iPad's, which is lost before it has
	// the request.
	publishTestProviderFrame(t, bridge, testReadRequest)
	readSharedPassive(t, iphoneReader, iphone, 4)
	readSharedPassive(t, macReader, mac, 4)
	_ = ipad.Close()
	waitForSharedClients(t, bridge, 2)
	clock.Advance(acpSharedDetachGrace)
	bridge.settleAfterGrace()

	// It moves to the Mac, which has that chat open, not to the primary.
	readSharedPassive(t, iphoneReader, iphone, 5)
	readSharedPassive(t, macReader, mac, 5)
	readSharedPassive(t, iphoneReader, iphone, 6)
	if frame := readSharedOutput(t, macReader, mac, 6); string(frame.ID) != `"read-1"` {
		t.Fatalf("frame = %#v, want the read request", frame)
	}
	sendTestClientInput(t, mac, testReadAnswer)
	if line := nextProviderLine(t, lines); line != testReadAnswer {
		t.Fatalf("provider input = %s, want the Mac's answer", line)
	}
	assertPrimary(t, bridge, "iPhone")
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
		for session, devices := range bridge.sessionDevices {
			if _, has := devices[token]; has {
				open = append(open, session)
			}
		}
		bridge.mu.Unlock()
		slices.Sort(open)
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
