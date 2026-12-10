package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"
)

const (
	testTokenWatch      = "watch-process-token-0004"
	testPhonePromptDone = `{"jsonrpc":"2.0","id":"prompt-phone","result":{"stopReason":"end_turn"}}`
)

// queueTestClient is one attached client that queues prompts in the bridge.
type queueTestClient struct {
	t      *testing.T
	conn   net.Conn
	reader *bufio.Reader
	refs   int
}

type testQueueIndex struct {
	SessionID string `json:"sessionId"`
	Prompts   []struct {
		ID     string `json:"id"`
		Prompt []struct {
			Text string `json:"text"`
		} `json:"prompt"`
		Held bool `json:"held"`
	} `json:"prompts"`
}

// String lists the queue as "id=text" for a prompt sent with its content
// and "id" for one sent without, each followed by "!" when it is held.
func (q testQueueIndex) String() string {
	entries := make([]string, 0, len(q.Prompts))
	for _, prompt := range q.Prompts {
		entry := prompt.ID
		if len(prompt.Prompt) > 0 {
			var text strings.Builder
			for _, block := range prompt.Prompt {
				text.WriteString(block.Text)
			}
			entry += "=" + text.String()
		}
		if prompt.Held {
			entry += "!"
		}
		entries = append(entries, entry)
	}
	return strings.Join(entries, "; ")
}

type testQueueNotice struct {
	Method string `json:"method"`
	Params struct {
		SessionID string          `json:"sessionId"`
		ID        string          `json:"id"`
		QueueID   string          `json:"queueId"`
		RequestID json.RawMessage `json:"requestId"`
		Ref       string          `json:"ref"`
		OK        bool            `json:"ok"`
		Reason    string          `json:"reason"`
		Busy      bool            `json:"busy"`
		Result    json.RawMessage `json:"result"`
		Error     *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	} `json:"params"`
}

// attachQueueClient attaches a sharing client that queues in the bridge,
// with sessions open, and reads its hello and the queue of each session.
func attachQueueClient(
	t *testing.T,
	bridge *acpBridge,
	label string,
	token string,
	sessions ...string,
) *queueTestClient {
	t.Helper()
	conn, reader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: []string{
			acpWriterLeaseCapability, acpSharedAttachCapability, acpSharedQueueCapability,
		},
		DeviceLabel: label,
		ClientToken: token,
		ReplayMode:  testSharedReplayAll,
		Sessions:    sessions,
	})
	hello := readTestAcpFrame(t, reader, conn)
	if hello.Type != "hello" || !hello.CanSend {
		t.Fatalf("hello = %#v, want a client that may send", hello)
	}
	client := &queueTestClient{t: t, conn: conn, reader: reader}
	return client
}

// notice reads frames until one that carries method, and returns it. A
// frame with a sequence is acknowledged by nobody here, so the others are
// only skipped.
func (c *queueTestClient) notice(method string) testQueueNotice {
	c.t.Helper()
	for {
		message := readTestAcpFrame(c.t, c.reader, c.conn)
		var notice testQueueNotice
		if len(message.Data) == 0 || json.Unmarshal(message.Data, &notice) != nil ||
			notice.Method != method {
			continue
		}
		return notice
	}
}

// direct reads the next frame sent outside the sequence. Those in it are
// the conversation, which is not what these tests are about.
func (c *queueTestClient) direct() acpWireMessage {
	c.t.Helper()
	for {
		if message := readTestAcpFrame(c.t, c.reader, c.conn); message.Sequence == 0 {
			return message
		}
	}
}

// queue reads the next frame outside the sequence, which must say what
// waits for a session.
func (c *queueTestClient) queue() testQueueIndex {
	c.t.Helper()
	message := c.direct()
	var notice struct {
		Method string         `json:"method"`
		Params testQueueIndex `json:"params"`
	}
	if err := json.Unmarshal(message.Data, &notice); err != nil {
		c.t.Fatalf("frame = %#v (data %s): %v", message, message.Data, err)
	}
	if message.Type != "output" || message.Passive || notice.Method != acpQueueMethod {
		c.t.Fatalf("frame = %#v (data %s), want a queue, unsequenced", message, message.Data)
	}
	return notice.Params
}

// expectQueue reads the next frame, which must be session's queue as want.
func (c *queueTestClient) expectQueue(session string, want string) {
	c.t.Helper()
	if queue := c.queue(); queue.SessionID != session || queue.String() != want {
		c.t.Fatalf("queue of %q = %q, want %q for %q", queue.SessionID, queue.String(), want, session)
	}
}

// op sends a change to session's queue and reads to the frame that answers
// it, past the queues sent before. It returns why the bridge refused, or
// nothing.
func (c *queueTestClient) op(name string, session string, id string, text string, first bool) string {
	c.t.Helper()
	c.refs++
	ref := fmt.Sprintf("ref-%d", c.refs)
	op := map[string]any{"op": name, "ref": ref, "sessionId": session, "id": id}
	if text != "" {
		op["prompt"] = []map[string]string{{"type": "text", "text": text}}
	}
	if first {
		op["first"] = true
	}
	data, err := json.Marshal(op)
	if err != nil {
		c.t.Fatal(err)
	}
	_ = c.conn.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(c.conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "queue",
		Data:    data,
	}); err != nil {
		c.t.Fatal(err)
	}
	for {
		message := c.direct()
		var reply testQueueNotice
		if err := json.Unmarshal(message.Data, &reply); err != nil {
			c.t.Fatalf("frame = %#v (data %s): %v", message, message.Data, err)
		}
		if reply.Method == acpQueueMethod {
			continue
		}
		if reply.Method != acpQueueReplyMethod || reply.Params.Ref != ref ||
			reply.Params.OK != (reply.Params.Reason == "") {
			c.t.Fatalf("frame = %#v (data %s), want the answer to %s", message, message.Data, ref)
		}
		return reply.Params.Reason
	}
}

func (c *queueTestClient) add(session string, id string, text string) string {
	c.t.Helper()
	return c.op("add", session, id, text, false)
}

// expectQueueThenStatus asks the bridge for its status, and reads session's
// queue as want and then the answer: the bridge noticed something when it
// read the request.
func (c *queueTestClient) expectQueueThenStatus(session string, want string) {
	c.t.Helper()
	_ = c.conn.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(c.conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "status",
	}); err != nil {
		c.t.Fatal(err)
	}
	c.expectQueue(session, want)
	if message := c.direct(); message.Type != "status" {
		c.t.Fatalf("frame = %#v (data %s), want the status", message, message.Data)
	}
}

// status asks the bridge for its status, and reads the next frame outside
// the sequence, which must be the answer: no queue was sent first.
func (c *queueTestClient) status() {
	c.t.Helper()
	_ = c.conn.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(c.conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "status",
	}); err != nil {
		c.t.Fatal(err)
	}
	if message := c.direct(); message.Type != "status" {
		c.t.Fatalf("frame = %#v (data %s), want the status alone", message, message.Data)
	}
}

type testQueuedSend struct {
	ID     string `json:"id"`
	Method string `json:"method"`
	Params struct {
		SessionID string `json:"sessionId"`
		Prompt    []struct {
			Text string `json:"text"`
		} `json:"prompt"`
	} `json:"params"`
}

// nextQueuedSend reads the next line written to the provider, which must be
// a prompt the bridge sent for session saying text, and returns its ID.
func nextQueuedSend(t *testing.T, lines <-chan string, session string, text string) string {
	t.Helper()
	line := nextProviderLine(t, lines)
	var sent testQueuedSend
	if err := json.Unmarshal([]byte(line), &sent); err != nil {
		t.Fatal(err)
	}
	if sent.Method != acpPromptMethod || sent.Params.SessionID != session ||
		len(sent.Params.Prompt) != 1 || sent.Params.Prompt[0].Text != text ||
		!strings.HasPrefix(sent.ID, "monkeymux-host-") {
		t.Fatalf("provider input = %s, want the bridge's prompt %q for %q", line, text, session)
	}
	return sent.ID
}

func endTestTurn(t *testing.T, bridge *acpBridge, requestID string) {
	t.Helper()
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"`+requestID+`","result":{"stopReason":"end_turn"}}`)
}

func TestAcpSharedQueueSendsAQueuedPromptWhenTheTurnEnds(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad := attachQueueClient(t, bridge, "iPad", testTokenIPad, "s")
	ipad.expectQueue("s", "")
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")

	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)

	// The iPad's prompt waits in the bridge. The iPad has its content; the
	// iPhone is sent it.
	if reason := ipad.add("s", "q1", "run the tests"); reason != "" {
		t.Fatalf("add refused: %s", reason)
	}
	ipad.expectQueue("s", "q1")
	iphone.expectQueue("s", "q1=run the tests")
	expectNoProviderLine(t, lines)

	// The turn ends: the bridge sends the prompt itself, and every device
	// is told it was sent, then that it left the queue.
	publishTestProviderFrame(t, bridge, testPhonePromptDone)
	requestID := nextQueuedSend(t, lines, "s", "run the tests")
	for _, client := range []*queueTestClient{ipad, iphone} {
		sent := client.notice(acpPeerPromptMethod)
		if sent.Params.SessionID != "s" || sent.Params.QueueID != "q1" ||
			string(sent.Params.RequestID) != `"`+requestID+`"` {
			t.Fatalf("notice = %#v, want q1 sent as %s", sent, requestID)
		}
		client.expectQueue("s", "")
	}

	// How its turn ended reaches every device: none sent the prompt, so
	// none is answered by the provider.
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"`+requestID+`","result":{"stopReason":"end_turn","usage":{"inputTokens":3}}}`)
	for _, client := range []*queueTestClient{ipad, iphone} {
		done := client.notice(acpQueueDoneMethod)
		if done.Params.SessionID != "s" || done.Params.ID != "q1" ||
			string(done.Params.RequestID) != `"`+requestID+`"` || done.Params.Busy ||
			done.Params.Error != nil ||
			string(done.Params.Result) != `{"stopReason":"end_turn","usage":{"inputTokens":3}}` {
			t.Fatalf("done = %#v (result %s), want the provider's answer", done, done.Params.Result)
		}
	}
}

func TestAcpSharedQueueSendsWithNoDeviceAttached(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)
	iphone.add("s", "q1", "run the tests")
	iphone.add("s", "q2", "then push")

	// The phone is locked. Its prompts are the bridge's to send.
	_ = iphone.conn.Close()
	waitForSharedClients(t, bridge, 0)
	publishTestProviderFrame(t, bridge, testPhonePromptDone)
	first := nextQueuedSend(t, lines, "s", "run the tests")
	expectNoProviderLine(t, lines)
	endTestTurn(t, bridge, first)
	second := nextQueuedSend(t, lines, "s", "then push")
	endTestTurn(t, bridge, second)
	expectNoProviderLine(t, lines)

	// A device that opens the chat afterwards finds nothing waiting.
	ipad := attachQueueClient(t, bridge, "iPad", testTokenIPad, "s")
	ipad.expectQueue("s", "")
}

func TestAcpSharedQueueLetsAnyDeviceChangeIt(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	ipad := attachQueueClient(t, bridge, "iPad", testTokenIPad, "s")
	ipad.expectQueue("s", "")
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)

	for _, queued := range [][2]string{{"q1", "one"}, {"q2", "two"}, {"q3", "three"}} {
		if reason := ipad.add("s", queued[0], queued[1]); reason != "" {
			t.Fatalf("add refused: %s", reason)
		}
		ipad.queue()
		iphone.queue()
	}

	// The iPhone edits what the iPad queued. Only the iPad is sent the new
	// content: the iPhone wrote it.
	if reason := iphone.op("replace", "s", "q2", "two, edited", false); reason != "" {
		t.Fatalf("replace refused: %s", reason)
	}
	iphone.expectQueue("s", "q1; q2; q3")
	ipad.expectQueue("s", "q1; q2=two, edited; q3")

	// It moves one to the front, and cancels another.
	iphone.op("promote", "s", "q3", "", false)
	iphone.expectQueue("s", "q3; q1; q2")
	ipad.expectQueue("s", "q3; q1; q2")
	iphone.op("remove", "s", "q1", "", false)
	iphone.expectQueue("s", "q3; q2")
	ipad.expectQueue("s", "q3; q2")

	// It takes one to steer the turn with, and puts it back first when the
	// agent declines.
	if reason := iphone.op("take", "s", "q2", "", false); reason != "" {
		t.Fatalf("take refused: %s", reason)
	}
	iphone.expectQueue("s", "q3")
	ipad.expectQueue("s", "q3")
	if reason := iphone.op("add", "s", "q2", "two, edited", true); reason != "" {
		t.Fatalf("add refused: %s", reason)
	}
	iphone.expectQueue("s", "q2; q3")
	ipad.expectQueue("s", "q2=two, edited; q3")

	// What is no longer queued cannot be changed, and a cancelled prompt
	// that a client adds again, not having heard, stays cancelled.
	for _, op := range []string{"replace", "remove", "take", "promote", "hold", "release"} {
		if reason := ipad.op(op, "s", "q1", "late", false); reason != "gone" {
			t.Fatalf("%s of a cancelled prompt = %q, want gone", op, reason)
		}
	}
	if reason := ipad.add("s", "q1", "one"); reason != "gone" {
		t.Fatalf("add of a cancelled prompt = %q, want gone", reason)
	}
	// Adding what is queued already changes nothing.
	if reason := ipad.add("s", "q3", "three"); reason != "" {
		t.Fatalf("add of a queued prompt = %q, want it taken", reason)
	}
	if reason := ipad.op("add", "s", "", "nameless", false); reason != "invalid" {
		t.Fatalf("add without an ID = %q, want invalid", reason)
	}
	ipad.status()
	iphone.status()

	// They are sent in the order they were left in.
	publishTestProviderFrame(t, bridge, testPhonePromptDone)
	endTestTurn(t, bridge, nextQueuedSend(t, lines, "s", "two, edited"))
	endTestTurn(t, bridge, nextQueuedSend(t, lines, "s", "three"))
	expectNoProviderLine(t, lines)

	// One that was sent is spent too.
	ipad.notice(acpQueueDoneMethod)
	ipad.notice(acpQueueDoneMethod)
	if reason := ipad.add("s", "q3", "three"); reason != "gone" {
		t.Fatalf("add of a sent prompt = %q, want gone", reason)
	}
}

func TestAcpSharedQueueHoldsAPromptBeingEdited(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad := attachQueueClient(t, bridge, "iPad", testTokenIPad, "s")
	ipad.expectQueue("s", "")
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")

	// Queued while the session is idle, but held before the bridge looks.
	bridge.mu.Lock()
	bridge.inFlightSessions = map[string]string{"setup": "s"}
	bridge.mu.Unlock()
	iphone.add("s", "q1", "one")
	iphone.expectQueue("s", "q1")
	ipad.expectQueue("s", "q1=one")
	if reason := iphone.op("hold", "s", "q1", "", false); reason != "" {
		t.Fatalf("hold refused: %s", reason)
	}
	// The other device sees that it is being edited, and cannot take it.
	iphone.expectQueue("s", "q1")
	ipad.expectQueue("s", "q1!")
	for _, op := range []string{"replace", "take", "hold"} {
		if reason := ipad.op(op, "s", "q1", "mine", false); reason != "held" {
			t.Fatalf("%s of a held prompt = %q, want held", op, reason)
		}
	}
	bridge.mu.Lock()
	delete(bridge.inFlightSessions, "setup")
	bridge.mu.Unlock()
	time.Sleep(3 * acpHostIdlePoll)
	expectNoProviderLine(t, lines)

	// Saving the edit ends the hold, and the prompt is sent as edited.
	if reason := iphone.op("replace", "s", "q1", "one, edited", false); reason != "" {
		t.Fatalf("replace refused: %s", reason)
	}
	first := nextQueuedSend(t, lines, "s", "one, edited")
	ipad.expectQueue("s", "q1=one, edited")
	ipad.expectQueue("s", "")

	// A device that leaves for good while it edits holds nothing.
	ipad.add("s", "q2", "two")
	if reason := ipad.op("hold", "s", "q2", "", false); reason != "" {
		t.Fatalf("hold refused: %s", reason)
	}
	_ = ipad.conn.Close()
	waitForSharedClients(t, bridge, 1)
	endTestTurn(t, bridge, first)
	clock.Advance(acpSharedDetachGrace - time.Second)
	time.Sleep(3 * acpHostIdlePoll)
	expectNoProviderLine(t, lines)
	clock.Advance(time.Second)
	nextQueuedSend(t, lines, "s", "two")
}

// A handoff's prompt is the bridge's too, and takes the session's turn
// before it is written.
func TestAcpSharedQueueWaitsForAPromptTheBridgeSendsForAHandoff(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")

	handoff := &acpHostTurn{idle: make(chan acpStateUpdate, 1)}
	bridge.mu.Lock()
	bridge.hostTurns = map[string]*acpHostTurn{"s": handoff}
	bridge.mu.Unlock()
	iphone.add("s", "q1", "one")
	iphone.expectQueue("s", "q1")
	time.Sleep(3 * acpHostIdlePoll)
	expectNoProviderLine(t, lines)

	bridge.mu.Lock()
	delete(bridge.hostTurns, "s")
	bridge.mu.Unlock()
	nextQueuedSend(t, lines, "s", "one")
	// The turn is the queue's now, and a handoff's prompt waits for it.
	bridge.mu.Lock()
	turn := bridge.hostTurns["s"]
	bridge.mu.Unlock()
	if turn == nil || turn == handoff {
		t.Fatal("the session's turn is not the queued prompt's while it runs")
	}
}

func TestAcpSharedQueueTellsADeviceThatOpensTheChatLater(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)
	iphone.add("s", "q1", "run the tests")
	iphone.expectQueue("s", "q1")

	// A device whose hello names the chat is told with it, content and all.
	ipad := attachQueueClient(t, bridge, "iPad", testTokenIPad, "s")
	ipad.expectQueue("s", "q1=run the tests")

	// One that opens the chat afterwards is told then, and once.
	mac := attachQueueClient(t, bridge, "Mac", testTokenMac)
	declareSharedSessions(t, bridge, mac.conn, testTokenMac, "s")
	mac.expectQueue("s", "q1=run the tests")
	declareSharedSessions(t, bridge, mac.conn, testTokenMac, "s", "other")
	mac.expectQueue("other", "")
	mac.status()
	// It closes the chat and opens it again, and is told the content again.
	declareSharedSessions(t, bridge, mac.conn, testTokenMac, "other")
	mac.status()
	declareSharedSessions(t, bridge, mac.conn, testTokenMac, "s", "other")
	mac.expectQueue("s", "q1=run the tests")
	mac.status()

	// A chat a device does not have open is not its business, and a client
	// that does not queue here is sent no queues and may change none.
	iphone.add("other", "q9", "elsewhere")
	mac.expectQueue("other", "q9=elsewhere")
	ipad.status()
	watch, watchReader, _ := attachSharedClient(t, bridge, "Watch", testTokenWatch, 0)
	declareSharedSessions(t, bridge, watch, testTokenWatch, "s")
	_ = watch.SetWriteDeadline(time.Now().Add(time.Second))
	if err := writeAcpWireFrame(watch, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "queue",
		Data:    json.RawMessage(`{"op":"remove","ref":"r","sessionId":"s","id":"q1"}`),
	}); err != nil {
		t.Fatal(err)
	}
	old := &queueTestClient{t: t, conn: watch, reader: watchReader}
	old.status()
	iphone.add("s", "q2", "then push")
	iphone.expectQueue("s", "q1; q2")
	ipad.expectQueue("s", "q1; q2=then push")
	old.status()
}

func TestAcpSharedQueueLetsAnOlderClientsOwnQueueGoFirst(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	// It keeps a queue of its own, and sends from it the moment a turn
	// ends.
	attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)
	iphone.add("s", "q1", "run the tests")

	ended := time.Now()
	publishTestProviderFrame(t, bridge, testPhonePromptDone)
	nextQueuedSend(t, lines, "s", "run the tests")
	if waited := time.Since(ended); waited < acpHostQuietPeriod {
		t.Fatalf("sent %s after the turn ended, want at least %s", waited, acpHostQuietPeriod)
	}
}

func TestAcpSharedQueueGoesOnAfterAPromptTheAgentRefused(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)
	iphone.add("s", "q1", "one")
	iphone.add("s", "q2", "two")

	publishTestProviderFrame(t, bridge, testPhonePromptDone)
	first := nextQueuedSend(t, lines, "s", "one")
	// A steer of that turn is still running when the prompt is answered.
	const steer = `{"jsonrpc":"2.0","id":"steer-phone","method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"also"}]}}`
	sendTestClientInput(t, iphone.conn, steer)
	nextProviderLine(t, lines)
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"`+first+`","error":{"code":-32000,"message":"rate limited"}}`)
	done := iphone.notice(acpQueueDoneMethod)
	if done.Params.ID != "q1" || done.Params.Error == nil || done.Params.Error.Code != -32000 ||
		done.Params.Error.Message != "rate limited" || len(done.Params.Result) != 0 ||
		!done.Params.Busy {
		t.Fatalf("done = %#v, want the agent's error while the steer runs", done)
	}
	expectNoProviderLine(t, lines)

	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","id":"steer-phone","result":{"stopReason":"end_turn"}}`)
	second := nextQueuedSend(t, lines, "s", "two")
	endTestTurn(t, bridge, second)
	if done := iphone.notice(acpQueueDoneMethod); done.Params.ID != "q2" || done.Params.Busy {
		t.Fatalf("done = %#v, want q2's, with nothing left running", done)
	}
}

func TestAcpSharedQueueForgetsTheHoldOfADeviceThatLeft(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	clock := newTestLeaseClock(bridge)
	ipad := attachQueueClient(t, bridge, "iPad", testTokenIPad, "s")
	ipad.expectQueue("s", "")
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)
	ipad.add("s", "q1", "one")
	ipad.add("s", "q2", "two")
	ipad.op("hold", "s", "q2", "", false)
	iphone.expectQueue("s", "q1=one")
	iphone.expectQueue("s", "q1; q2=two")
	iphone.expectQueue("s", "q1; q2!")

	// Its connection dropped: it may be back to finish the edit.
	_ = ipad.conn.Close()
	waitForSharedClients(t, bridge, 1)
	clock.Advance(acpSharedDetachGrace - time.Second)
	iphone.status()
	if reason := iphone.op("take", "s", "q2", "", false); reason != "held" {
		t.Fatalf("take of a held prompt = %q, want held", reason)
	}

	// It stayed away, so the others are told nobody is editing the prompt.
	clock.Advance(time.Second)
	iphone.expectQueueThenStatus("s", "q1; q2")
	if reason := iphone.op("take", "s", "q2", "", false); reason != "" {
		t.Fatalf("take refused: %s", reason)
	}
}

func TestAcpSharedQueueKeepsAPromptTheAgentDidNotGet(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)
	iphone.add("s", "q1", "run the tests")
	iphone.expectQueue("s", "q1")

	// The agent stops reading before the turn ends.
	bridge.closeProviderInput()
	publishTestProviderFrame(t, bridge, testPhonePromptDone)
	sent := iphone.notice(acpPeerPromptMethod)
	iphone.expectQueue("s", "")
	// The prompt comes out of the conversation, and waits again.
	withdrawn := iphone.notice(acpPeerPromptWithdrawnMethod)
	if sent.Params.QueueID != "q1" || withdrawn.Params.SessionID != "s" ||
		string(withdrawn.Params.RequestID) != string(sent.Params.RequestID) {
		t.Fatalf("withdrawn = %#v after %#v, want the prompt taken back", withdrawn, sent)
	}
	iphone.expectQueue("s", "q1=run the tests")
	if info := bridge.snapshot(); info.InFlightTurn != 0 {
		t.Fatalf("status = %d in flight, want none for a prompt that was not sent", info.InFlightTurn)
	}
	// It is queued like any other: a client may add it again, not being
	// sure, take it to steer with, and put it back.
	if reason := iphone.add("s", "q1", "run the tests"); reason != "" {
		t.Fatalf("add of the prompt = %q, want it taken as queued", reason)
	}
	if reason := iphone.op("take", "s", "q1", "", false); reason != "" {
		t.Fatalf("take refused: %s", reason)
	}
	if reason := iphone.op("add", "s", "q1", "run the tests", true); reason != "" {
		t.Fatalf("add of the prompt taken = %q, want it queued again", reason)
	}
	// None of that makes the bridge try an agent that reads nothing.
	time.Sleep(3 * acpHostIdlePoll)
	bridge.mu.Lock()
	attempts := bridge.hostNextID
	bridge.mu.Unlock()
	if attempts != 1 {
		t.Fatalf("the bridge tried to send %d times, want once", attempts)
	}
}

func TestAcpSharedQueueReportsTheEndOfAV2Turn(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	bridge.initializeResult = json.RawMessage(`{"protocolVersion":2,"info":{"name":"v2-agent","version":"1"}}`)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	iphone.add("s", "q1", "run the tests")
	requestID := nextQueuedSend(t, lines, "s", "run the tests")
	iphone.expectQueue("s", "q1")
	iphone.expectQueue("s", "")

	// A v2 agent answers that it took the prompt, and says the turn is
	// over in a state update.
	publishTestProviderFrame(t, bridge, `{"jsonrpc":"2.0","id":"`+requestID+`","result":{}}`)
	iphone.status()
	publishTestProviderFrame(t, bridge,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}}}`)
	done := iphone.notice(acpQueueDoneMethod)
	if done.Params.ID != "q1" || done.Params.Error != nil ||
		string(done.Params.Result) != `{"stopReason":"end_turn"}` {
		t.Fatalf("done = %#v (result %s), want the turn's stop reason", done, done.Params.Result)
	}
}

func TestAcpSharedQueueBoundsWhatWaits(t *testing.T) {
	t.Parallel()
	bridge, lines := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	iphone.expectQueue("s", "")
	sendTestClientInput(t, iphone.conn, testPhonePrompt)
	nextProviderLine(t, lines)

	for index := range acpQueuePromptsMax {
		if reason := iphone.add("s", fmt.Sprintf("q%d", index), "text"); reason != "" {
			t.Fatalf("add %d refused: %s", index, reason)
		}
		iphone.queue()
	}
	if reason := iphone.add("s", "one-more", "text"); reason != "full" {
		t.Fatalf("add past the limit = %q, want full", reason)
	}
	// Another chat's queue has room of its own.
	if reason := iphone.add("other", "q0", "text"); reason != "" {
		t.Fatalf("add to another chat refused: %s", reason)
	}
	bridge.mu.Lock()
	queued, bytes := len(bridge.queues["s"].prompts), bridge.queues["s"].bytes
	bridge.mu.Unlock()
	if want := acpQueuePromptsMax * len(`{"text":"text","type":"text"}`); queued != acpQueuePromptsMax || bytes != want {
		t.Fatalf("queue holds %d prompts in %d bytes, want %d in %d", queued, bytes, acpQueuePromptsMax, want)
	}
}
