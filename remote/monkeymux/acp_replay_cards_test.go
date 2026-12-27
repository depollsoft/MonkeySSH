package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

// testCard is a frame that sends the whole card of call again, padded to size.
func testCard(session, call string, step, size int) string {
	return historyTestUpdate(session, "tool_call_update", fmt.Sprintf(
		`"toolCallId":%q,"title":"Workflow","content":[{"type":"content","content":{"type":"text","text":"step %d %s"}}]`,
		call, step, strings.Repeat("x", size)))
}

func testCardID(session, call string) string {
	return historyTestUpdate(session, "tool_call_update", fmt.Sprintf(`"toolCallId":%q`, call))
}

// cardReplayTest publishes to a bridge and knows what its replay buffer must hold.
type cardReplayTest struct {
	*testing.T
	bridge *acpBridge
	acked  uint64
	want   []string
}

func newCardReplayTest(t *testing.T) *cardReplayTest {
	t.Helper()
	bridge := newHistoryTestBridge(t)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call", `"toolCallId":"flow","title":"Workflow","status":"in_progress"`))
	return &cardReplayTest{T: t, bridge: bridge, acked: bridge.nextSequence}
}

func (c *cardReplayTest) publish(frames ...string) {
	c.Helper()
	for _, frame := range frames {
		publishTranscriptTest(c.T, c.bridge, frame)
		c.want = append(c.want, frame)
	}
}

func (c *cardReplayTest) card(step int) string { return testCard("root", "flow", step, 3000) }

// emptied says that the buffer keeps only the ID of the call in the card of step.
func (c *cardReplayTest) emptied(step int) {
	c.Helper()
	index := slices.Index(c.want, c.card(step))
	if index < 0 {
		c.Fatalf("step %d was not published", step)
	}
	c.want[index] = testCardID("root", "flow")
}

// check compares the buffer with what it must hold.
func (c *cardReplayTest) check() {
	c.Helper()
	c.bridge.mu.Lock()
	defer c.bridge.mu.Unlock()
	size := 0
	var got []string
	for index, event := range c.bridge.replay {
		if event.message.Sequence != uint64(index+1) {
			c.Fatalf("event %d has sequence %d", index, event.message.Sequence)
		}
		if event.bytes != len(event.message.Data)+acpReplayEventOverheadBytes {
			c.Fatalf("event %d counts %d bytes for %d", index, event.bytes, len(event.message.Data))
		}
		size += event.bytes
		if event.message.Sequence > c.acked {
			got = append(got, string(event.message.Data))
		}
	}
	if c.bridge.replayBytes != size {
		c.Fatalf("replay bytes = %d, want %d", c.bridge.replayBytes, size)
	}
	compareCardFrames(c.T, got, c.want)
}

func compareCardFrames(t *testing.T, got, want []string) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("%d frames, want %d", len(got), len(want))
	}
	for index := range want {
		if got[index] != want[index] {
			t.Fatalf("frame %d = %.200s (%d bytes), want %.200s (%d bytes)",
				index, got[index], len(got[index]), want[index], len(want[index]))
		}
	}
}

// attach resumes after lastAck and returns the connection past its hello.
func (c *cardReplayTest) attach(hello acpWireMessage, lastAck uint64) (net.Conn, *bufio.Reader) {
	c.Helper()
	hello.LastAck = lastAck
	conn, reader := attachTestClient(c.T, c.bridge, hello)
	readTestAcpFrame(c.T, reader, conn)
	return conn, reader
}

// read returns the frames up to the newest event, none of which may be an overflow.
func (c *cardReplayTest) read(conn net.Conn, reader *bufio.Reader, after uint64) []string {
	c.Helper()
	var got []string
	for after < c.bridge.nextSequence {
		message := readTestAcpFrame(c.T, reader, conn)
		after++
		if message.Type != "output" || message.Sequence != after {
			c.Fatalf("frame = %s %d, want output %d", message.Type, message.Sequence, after)
		}
		got = append(got, string(message.Data))
	}
	return got
}

// drained waits until no attach reads the buffer.
func (c *cardReplayTest) drained() {
	c.Helper()
	for deadline := time.Now().Add(testHangGuard); ; time.Sleep(time.Millisecond) {
		c.bridge.mu.Lock()
		readers := c.bridge.replayReaders
		c.bridge.mu.Unlock()
		if readers == 0 {
			return
		}
		if time.Now().After(deadline) {
			c.Fatal("the replay is still being read")
		}
	}
}

var cardTestShared = acpWireMessage{
	Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
	ClientToken:  testTokenMac,
}

func TestAcpReconnectAfterALongRunOfCardCopies(t *testing.T) {
	t.Parallel()
	c := newCardReplayTest(t)
	// Half an hour of steps, in fewer and larger copies: more than the
	// buffer holds.
	const copies, size = 144, 300 * 1024
	if copies*size <= acpReplayMaxBytes {
		t.Fatal("the copies fit in the buffer")
	}
	for step := range copies {
		c.publish(testCard("root", "flow", step, size),
			historyTestText("agent_message_chunk", fmt.Sprintf("m%d", step), fmt.Sprintf("message %d", step)))
		if step > 0 && step < copies-1 {
			c.want[2*step] = testCardID("root", "flow")
		}
	}
	for name, hello := range map[string]acpWireMessage{"exclusive": {}, "shared": cardTestShared} {
		t.Run(name, func(t *testing.T) {
			c := *c
			c.T = t
			conn, reader := c.attach(hello, c.acked)
			got := c.read(conn, reader, c.acked)
			// Every message, and the newest card in full.
			compareCardFrames(t, got, c.want)
			if sent := len(strings.Join(got, "")); sent > 1<<20 {
				t.Fatalf("the reconnect was sent %d bytes", sent)
			}
		})
	}
}

func TestAcpCardCopiesBetweenOtherOutput(t *testing.T) {
	t.Parallel()
	for name, between := range map[string]string{
		"a message":                         historyTestText("agent_message_chunk", "m", "working"),
		"another call's status":             historyTestUpdate("root", "tool_call_update", `"toolCallId":"read","status":"completed"`),
		"another call's card":               testCard("root", "read", 1, 3000),
		"a file request":                    testReadRequest,
		"an escaped control character":      `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\u001b[1m"}}}}`,
		"the card of another session":       testCard("other", "flow", 1, 3000),
		"a message that names a toolCallId": historyTestText("agent_message_chunk", "m", `{"toolCallId":"flow"}`),
	} {
		t.Run(name, func(t *testing.T) {
			c := newCardReplayTest(t)
			c.publish(c.card(1), c.card(2))
			c.check()
			c.publish(between, c.card(3))
			c.emptied(2)
			c.check()
			c.publish(c.card(4))
			c.emptied(3)
			c.check()
			var kept []string
			for _, entry := range c.bridge.transcript.entries {
				if entry.kind == "tool_call_update" && entry.sessionID == "root" && strings.Contains(string(entry.data), `"flow"`) {
					kept = append(kept, string(entry.data))
				}
			}
			compareCardFrames(t, kept, []string{c.card(1), c.card(2), c.card(3), c.card(4)})
		})
	}
}

func TestAcpCardCopiesAroundAnotherUpdateStayWhole(t *testing.T) {
	t.Parallel()
	frame := func(frame string) func(*cardReplayTest) {
		return func(c *cardReplayTest) { c.publish(frame) }
	}
	// changed is a card that differs from a copy in one place.
	changed := func(from, to string) func(*cardReplayTest) {
		return func(c *cardReplayTest) {
			card := strings.Replace(testCard("root", "flow", 0, 3000), from, to, 1)
			if !json.Valid([]byte(card)) || !strings.Contains(card, to) {
				c.Fatalf("bad test card %.200s", card)
			}
			c.publish(card)
		}
	}
	load := `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root","cwd":"/","mcpServers":[]}}`
	loaded := `{"jsonrpc":"2.0","id":"load","result":{}}`
	for name, between := range map[string]func(*cardReplayTest){
		"content chunk": frame(historyTestUpdate("root", "tool_call_content_chunk",
			`"toolCallId":"flow","content":{"type":"content","content":{"type":"text","text":"more"}}`)),
		"status":             frame(historyTestUpdate("root", "tool_call_update", `"toolCallId":"flow","status":"completed"`)),
		"tool call":          frame(historyTestUpdate("root", "tool_call", `"toolCallId":"flow","title":"Workflow"`)),
		"small card":         frame(testCard("root", "flow", 0, 10)),
		"unknown update":     frame(historyTestUpdate("root", "tool_call_progress", `"toolCallId":"flow"`)),
		"unreadable update":  frame(historyTestUpdate("root", "tool_call_update", `"toolCallId":7`)),
		"cursor at the call": frame(rewindTestCursor("c", `{"type":"tool_call","toolCallId":"flow","position":"after"}`)),
		"rewind":             frame(rewindTestRewound("c")),
		"permission request": frame(`{"jsonrpc":"2.0","id":"ask","method":"session/request_permission","params":{"sessionId":"root","toolCall":{"toolCallId":"flow"},"options":[]}}`),
		"escaped status":     frame(historyTestUpdate("root", "tool_call_update", `"toolCall\u0049d":"flow","status":"completed"`)),
		"escaped request":    frame(`{"jsonrpc":"2.0","id":"ask","method":"session/request_permission","params":{"sessionId":"root","toolCall":{"\u0074oolCallId":"flow"},"options":[]}}`),
		"rewind of a call":   frame(historyTestUpdate("root", "session_rewound", `"toolCallId":"read"`)),
		"escaped rewind":     frame(strings.Replace(rewindTestRewound("c"), "rewound", `rew\u006fund`, 1)),
		"kind given twice":   changed(`"title"`, `"sessionUpdate":null,"title"`),
		"call given twice": frame(historyTestUpdate("root", "tool_call_update",
			`"toolCallId":"read","toolCallId":"flow","toolcallid":"read","status":"completed"`)),
		"status in a card":   changed(`"title"`, `"status":"completed","title"`),
		"_meta in a card":    changed(`"title"`, `"_meta":{},"title"`),
		"null field":         changed(`"title"`, `"status":null,"title"`),
		"null title":         changed(`"title":"Workflow"`, `"title":null`),
		"number as title":    changed(`"title":"Workflow"`, `"title":7`),
		"no title":           changed(`"title":"Workflow",`, ``),
		"misspelt title":     changed(`"title"`, `"Title"`),
		"two blocks":         changed(`"content":[`, `"content":[{"type":"content","content":{"type":"text","text":""}},`),
		"diff":               changed(`{"type":"content"`, `{"type":"diff"`),
		"other block":        changed(`"type":"text"`, `"type":"markdown"`),
		"annotated block":    changed(`"type":"text"`, `"annotations":{},"type":"text"`),
		"item with _meta":    changed(`{"type":"content"`, `{"_meta":{},"type":"content"`),
		"params with _meta":  changed(`"update"`, `"_meta":{},"update"`),
		"frame with a field": changed(`"params"`, `"extra":1,"params"`),
		"other protocol":     changed(`"2.0"`, `"1.0"`),
		"another route": func(c *cardReplayTest) {
			card := testCard("root", "flow", 0, 3000)
			if !c.bridge.publishRouted("output", json.RawMessage(card), "", nil, acpEventRoute{only: "phone"}, false) {
				c.Fatal("the card was not published")
			}
			c.want = append(c.want, card)
		},
		"history load": func(c *cardReplayTest) {
			trackTranscriptTestRequest(c.T, c.bridge, load)
			for range 3 {
				c.publish(testCard("root", "flow", 0, 3000))
			}
			c.publish(loaded)
		},
		"empty history load": func(c *cardReplayTest) {
			trackTranscriptTestRequest(c.T, c.bridge, load)
			c.publish(loaded)
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := newCardReplayTest(t)
			c.publish(c.card(1), c.card(2))
			between(c)
			c.publish(c.card(3), c.card(4))
			c.check()
			// A new run began after it.
			c.publish(c.card(5))
			c.emptied(4)
			c.check()
		})
	}
}

func TestAcpCardCopiesStayWholeOnceAnMcpAppIsUsed(t *testing.T) {
	t.Parallel()
	c := newCardReplayTest(t)
	c.publish(c.card(1), c.card(2))
	event := mcpUiToolEventParams{SessionID: "root", ToolName: "chart", TimestampMs: 1}
	c.bridge.publishMcpUiToolEvent(event)
	notification, err := buildMcpUiToolEventNotification(event)
	if err != nil {
		t.Fatal(err)
	}
	c.want = append(c.want, string(notification))
	c.publish(c.card(3), c.card(4), c.card(5))
	c.check()
}

func TestAcpCardCopiesReachEveryDevice(t *testing.T) {
	t.Parallel()
	c := newCardReplayTest(t)
	conn, reader := c.attach(cardTestShared, c.acked)
	c.drained()
	c.publish(c.card(1), c.card(2), c.card(3))
	live := []string{c.card(1), c.card(2), c.card(3)}
	compareCardFrames(t, c.read(conn, reader, c.acked), live)

	// One that left in the middle of the run goes on from where it was.
	away := acpWireMessage{Capabilities: cardTestShared.Capabilities, ClientToken: "phone-process-token-0001"}
	between := c.bridge.nextSequence
	left, leftReader := c.attach(away, between-1)
	compareCardFrames(t, c.read(left, leftReader, between-1), live[2:])
	_ = left.Close()
	waitForSharedClients(t, c.bridge, 1)
	c.drained()
	c.publish(c.card(4), c.card(5))
	back, backReader := c.attach(away, between)
	compareCardFrames(t, c.read(back, backReader, between), []string{testCardID("root", "flow"), c.card(5)})
	c.drained()

	// The one that stayed got every copy whole, and so does either now.
	c.publish(c.card(6))
	compareCardFrames(t, c.read(conn, reader, between), []string{c.card(4), c.card(5), c.card(6)})
	compareCardFrames(t, c.read(back, backReader, between+2), []string{c.card(6)})
	for _, step := range []int{2, 3, 4, 5} {
		c.emptied(step)
	}
	c.check()
}

func TestAcpCardCopiesStayWholeWhileAnAttachReadsThem(t *testing.T) {
	t.Parallel()
	c := newCardReplayTest(t)
	c.publish(c.card(1), c.card(2))
	// Larger than the writer's buffer, so that it is still at work until the
	// test reads.
	c.publish(historyTestText("agent_message_chunk", "m", strings.Repeat("x", 128*1024)))
	conn, reader := c.attach(acpWireMessage{}, c.acked)
	c.publish(c.card(3), c.card(4))
	c.check()
	compareCardFrames(t, c.read(conn, reader, c.acked), c.want)
	c.drained()
	c.publish(c.card(5))
	c.emptied(4)
	c.check()
}

func TestAcpCardRunsAreBounded(t *testing.T) {
	t.Parallel()
	c := newCardReplayTest(t)
	c.publish(c.card(1), c.card(2))
	for call := range 10 * acpCardRunsMax {
		c.publish(testCard("root", fmt.Sprintf("call-%d", call), 0, 3000))
		if runs := len(c.bridge.cardRuns); runs > acpCardRunsMax {
			t.Fatalf("the bridge follows %d runs", runs)
		}
	}
	c.publish(c.card(3), c.card(4))
	c.check()

	// The buffer drops the newest copy before the next one arrives.
	message := historyTestText("agent_message_chunk", "m", "working")
	c.publish(message)
	c.bridge.mu.Lock()
	c.bridge.replay = c.bridge.replay[len(c.bridge.replay)-1:]
	c.bridge.mu.Unlock()
	c.publish(c.card(5))
	var got []string
	for _, event := range c.bridge.replay {
		got = append(got, string(event.message.Data))
	}
	compareCardFrames(t, got, []string{message, c.card(5)})
}

func TestAcpCardCopyMakesRoomForTheNext(t *testing.T) {
	t.Parallel()
	c := newCardReplayTest(t)
	c.publish(c.card(1), c.card(2))
	// The buffer has room for an ID, but not for a card.
	const full = acpReplayMaxBytes - 1024
	c.bridge.mu.Lock()
	c.bridge.replay[0].bytes += full - c.bridge.replayBytes
	c.bridge.replayBytes = full
	c.bridge.mu.Unlock()
	c.publish(c.card(3))
	if first := c.bridge.replay[0].message.Sequence; first != 1 {
		t.Fatalf("the buffer dropped the events before %d", first)
	}
}
