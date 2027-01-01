package main

import (
	"bytes"
	"encoding/json"
	"math/rand/v2"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

const (
	testAcpChunkLine      = `{"version":1,"type":"output","bridgeId":"b","sequence":4,"data":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}}}` + "\n"
	testAcpToolLine       = `{"version":1,"type":"output","data":{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call"}}}}` + "\n"
	testAcpEndLine        = `{"version":1,"type":"output","data":{"id":3,"result":{"stopReason":"end_turn"}}}` + "\n"
	testAcpPermissionLine = `{"version":1,"type":"output","bridgeId":"b","sequence":5,"data":{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s"}}}` + "\n"
)

func TestAcpLineCanWait(t *testing.T) {
	for line, want := range map[string]bool{
		testAcpChunkLine:      true,
		testAcpPermissionLine: false,
		// The agent's message, without a bridge frame around it.
		`{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update"}}}`:             false,
		`{"type":"provider_exited","data":{"method":"session/update"}}`:                                    false,
		`{"type":"output","data":{"method":"session/update","params":{"update":{"sessionUpdate":"tool_`:    false,
		`{"type":"output","data":[{"method":"session/update"}]}`:                                           false,
		`{"type":"output","data":{"method":"session/update","params":{"update":{"sessionUpdate":["x"]}}}}`: false,
	} {
		if got, _ := acpLineCanWait([]byte(line), nil); got != want {
			t.Errorf("acpLineCanWait(%s) = %v, want %v", line, got, want)
		}
	}
	for data, want := range map[string]bool{
		`{"method": "session/update", "params": {"update": {"sessionUpdate": "tool_call_update"}}}`:                                               true,
		`{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call"}}}`:                                                           false,
		`{"method":"session/update","params":{"update":{"sessionUpdate":"state_update","state":"idle"}}}`:                                         false,
		`{"id":6,"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update"}}}`:                                             false,
		`{"id":6,"method":"session/request_permission","params":{"update":{"sessionUpdate":"tool_call_update"}}}`:                                 false,
		`{"id":3,"result":{"stopReason":"end_turn"}}`:                                                                                             false,
		`{"id":4,"method":"fs/write_text_file","params":{"content":"{\"sessionUpdate\":\"agent_message_chunk\"}"}}`:                               false,
		`{"method":"session/update","params":{"update":{"content":{"text":"\"sessionUpdate\":\"plan\""},"sessionUpdate":"agent_message_chunk"}}}`: true,
		// An update that a request carries along.
		`{"id":8,"method":"session/request_permission","params":{"_meta":{"cause":{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update"}}}}}}`: false,
		`{"method":"_x/notice","params":{"_meta":{"method":"session/update"},"update":{"sessionUpdate":"tool_call_update"}}}`:                                              false,
		`{"id":9,"result":{"_meta":["session/update",{"sessionUpdate":"agent_message_chunk"}]}}`:                                                                           false,
		`{"method":"session/update","params":{"_meta":{"sessionUpdate":"agent_message_chunk"},"update":{"sessionUpdate":"plan"}}}`:                                         false,
	} {
		frame, err := marshalAcpWireFrame(acpWireMessage{Type: "output", Sequence: 1, Data: json.RawMessage(data)})
		if err != nil {
			t.Fatal(err)
		}
		if got, _ := acpLineCanWait(bytes.TrimSuffix(frame, []byte("\n")), nil); got != want {
			t.Errorf("acpLineCanWait(%s) = %v, want %v", frame, got, want)
		}
	}
}

func TestAcpLineOfAPrompt(t *testing.T) {
	prompted := []string{acpPushSessionIDRef("s")}
	for data, want := range map[string][2]bool{
		`{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk"}}}`: {true, true},
		`{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call"}}}`:           {true, true},
		// Another chat on the same bridge, whose agent began by itself.
		`{"method":"session/update","params":{"sessionId":"t","update":{"sessionUpdate":"agent_message_chunk"}}}`: {true, false},
		`{"method":"session/update","params":{"sessionId":"t","update":{"sessionUpdate":"tool_call"}}}`:           {false, false},
		`{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call"}}}`:                           {false, false},
		`{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"state_update"}}}`:        {false, false},
		`{"id":7,"method":"session/request_permission","params":{"sessionId":"s"}}`:                               {false, false},
		`{"id":3,"result":{"stopReason":"end_turn"}}`:                                                             {false, false},
	} {
		wait, prompt := acpLineCanWait([]byte(`{"type":"output","data":`+data+`}`), prompted)
		if wait != want[0] || prompt != want[1] {
			t.Errorf("acpLineCanWait(%s) = %v, %v, want %v", data, wait, prompt, want)
		}
	}
}

// What an agent does for a prompt comes with the end of the prompt, however
// long that takes. What it does by itself comes at the shorter pace.
func TestAcpStreamPaceHoldsAPromptUntilItEnds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		running := stubAcpPrompts(t, "s")
		h := newAcpStreamTestHarness(t)
		h.write(controlMessage{Type: "acp_stream_pace", PaceMs: 10_000, PromptPaceMs: 120_000})
		bridge := h.open("s1")
		h.fromBridge(bridge, testAcpChunkLine)
		if response := h.read(); response.Data != testAcpChunkLine {
			t.Fatalf("first update = %#v", response)
		}
		time.Sleep(2 * promptsAnswerTime)
		// The clock of the test starts at a shared moment, so nothing is due
		// before the end of the second minute.
		h.fromBridge(bridge, testAcpChunkLine)
		h.fromBridge(bridge, testAcpToolLine)
		time.Sleep(100 * time.Second)
		running.Store(nil)
		h.fromBridge(bridge, testAcpChunkLine)
		h.fromBridge(bridge, testAcpEndLine)
		held := strings.NewReplacer("\n{", "\n"+`{"heldMs":100000,`).Replace("\n" + testAcpChunkLine + testAcpToolLine)[1:]
		if response := h.read(); response.Data != held+testAcpChunkLine+testAcpEndLine {
			t.Fatalf("frame = %#v, want all of the prompt with its end", response)
		}

		wantIn := func(when string, wait time.Duration) {
			t.Helper()
			sent := time.Now()
			_ = h.client.SetReadDeadline(sent.Add(time.Hour))
			var response controlResponse
			if err := h.decoder.Decode(&response); err != nil || !strings.HasSuffix(response.Data, testAcpChunkLine[1:]) || time.Since(sent) != wait {
				t.Fatalf("%s the frame %#v came after %v, want an update after %v (%v)", when, response, time.Since(sent), wait, err)
			}
		}
		for range 2 {
			h.fromBridge(bridge, testAcpChunkLine)
			wantIn("after the prompt", 10*time.Second)
		}

		// The answer to a question from before the end does not count.
		synctest.Wait() // for the question that came with the last update
		running.Store(&[]string{acpPushSessionIDRef("s")})
		time.Sleep(time.Minute)
		h.fromBridge(bridge, testAcpChunkLine)
		wantIn("after a quiet minute", 0)
		h.fromBridge(bridge, testAcpEndLine)
		if response := h.read(); response.Data != testAcpEndLine {
			t.Fatalf("frame = %#v, want the end", response)
		}
		time.Sleep(2 * promptsAnswerTime)
		h.fromBridge(bridge, testAcpChunkLine)
		wantIn("after the next end", 10*time.Second-2*promptsAnswerTime)
	})
}

const promptsAnswerTime = time.Second

// stubAcpPrompts makes the bridge say that session works on a prompt, until
// the test stores something else. It takes its time to say so.
func stubAcpPrompts(t *testing.T, session string) *atomic.Pointer[[]string] {
	var refs atomic.Pointer[[]string]
	refs.Store(&[]string{acpPushSessionIDRef(session)})
	original := acpControlStreamPrompts
	acpControlStreamPrompts = func(string) []string {
		list := refs.Load()
		time.Sleep(promptsAnswerTime)
		if list == nil {
			return nil
		}
		return *list
	}
	t.Cleanup(func() {
		// For the last answer.
		time.Sleep(2 * promptsAnswerTime)
		synctest.Wait()
		acpControlStreamPrompts = original
	})
	return &refs
}

// A client that shortens either pace gets what waits.
func TestAcpStreamPaceThatGetsShorterSendsWhatWaits(t *testing.T) {
	for _, shorter := range []controlMessage{
		{Type: "acp_stream_pace"},
		{Type: "acp_stream_pace", PaceMs: 5_000, PromptPaceMs: 120_000},
		{Type: "acp_stream_pace", PaceMs: 10_000, PromptPaceMs: 60_000},
		{Type: "acp_stream_pace", PaceMs: 10_000},
	} {
		synctest.Test(t, func(t *testing.T) {
			stubAcpPrompts(t, "s")
			h := newAcpStreamTestHarness(t)
			h.write(controlMessage{Type: "acp_stream_pace", PaceMs: 10_000, PromptPaceMs: 120_000})
			bridge := h.open("s1")
			h.fromBridge(bridge, testAcpChunkLine)
			h.read()
			time.Sleep(2 * promptsAnswerTime)
			h.fromBridge(bridge, testAcpChunkLine)
			synctest.Wait()
			sent := time.Now()
			h.write(shorter)
			if response := h.read(); response.Data != testAcpChunkLine || time.Since(sent) != 0 {
				t.Errorf("with %d and %d ms the frame %q came after %v, want the update at once", shorter.PaceMs, shorter.PromptPaceMs, response.Data, time.Since(sent))
			}
		})
	}
}

// A stream can end while lines have waited for so long that they are to say so.
func TestAcpStreamPaceEndsWithLinesThatWaited(t *testing.T) {
	for name, end := range map[string]func(h *acpStreamTestHarness, bridge net.Conn){
		"the client closes the stream": func(h *acpStreamTestHarness, _ net.Conn) {
			h.write(controlMessage{Type: "acp_stream_close", Stream: "s1"})
		},
		"the control connection ends": func(h *acpStreamTestHarness, _ net.Conn) {
			_ = h.client.Close()
		},
		"the bridge ends": func(h *acpStreamTestHarness, bridge net.Conn) {
			_ = bridge.Close()
			want := `{"heldMs":5000,` + testAcpChunkLine[1:]
			if response := h.read(); response.Data != want {
				h.t.Errorf("last frame = %#v, want the update", response)
			}
			if response := h.read(); response.Type != "acp_stream_closed" {
				h.t.Errorf("frame after the last = %#v", response)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				stubAcpPrompts(t, "s")
				h := newAcpStreamTestHarness(t)
				h.write(controlMessage{Type: "acp_stream_pace", PaceMs: 10_000, PromptPaceMs: 120_000})
				bridge := h.open("s1")
				h.fromBridge(bridge, testAcpChunkLine)
				h.read()
				time.Sleep(2 * promptsAnswerTime)
				h.fromBridge(bridge, testAcpChunkLine)
				time.Sleep(5 * time.Second)
				end(h, bridge)
				synctest.Wait()
				if !waitAcpStreamBridgeClosed(bridge) {
					t.Error("the stream still reads from the bridge")
				}
				time.Sleep(3 * time.Minute)
			})
		})
	}

	// Output that was read before the close and is relayed after it.
	s := &acpControlStream{client: &controlClient{}}
	s.cond = sync.NewCond(&s.mu)
	s.pace.interval, s.pace.promptInterval, s.pace.lastSentAt = time.Minute, 2*time.Minute, time.Now()
	s.relayOutput([]byte(strings.Repeat(testAcpChunkLine, 2)))
	s.close()
	s.relayOutput([]byte(testAcpChunkLine))
	if s.pace.pending != nil || s.pace.timer != nil {
		t.Errorf("a closed stream keeps %d bytes", len(s.pace.pending))
	}
}

// Every byte arrives once and in order, whatever happens to the pace, and
// nothing later than it may.
func TestAcpStreamPaceRandom(t *testing.T) {
	for seed := range uint64(acpStreamPaceRandomRounds) {
		synctest.Test(t, func(t *testing.T) {
			t.Helper()
			acpStreamPaceRandomRound(t, seed)
		})
		if t.Failed() {
			t.Fatalf("seed %d", seed)
		}
	}
}

const acpStreamPaceRandomRounds = 40

func acpStreamPaceRandomRound(t *testing.T, seed uint64) {
	random := rand.New(rand.NewPCG(seed, 0))
	refs := stubAcpPrompts(t, "s")
	h := newAcpStreamTestHarness(t)
	bridge := h.open("s1")

	// The client reads all the time. Its acknowledgements can be so late that
	// the stream runs out of credit.
	type frame struct {
		data string
		at   time.Time
	}
	var frames []frame
	acks, acked, read := make(chan int, 1<<16), make(chan struct{}), make(chan struct{})
	t.Cleanup(func() {
		_ = h.client.Close()
		<-read
		<-acked
	})
	go func() {
		defer close(acked)
		random := rand.New(rand.NewPCG(seed, 1))
		for bytes := range acks {
			if random.IntN(20) == 0 {
				time.Sleep(time.Duration(random.Int64N(int64(10 * time.Minute))))
			}
			_ = json.NewEncoder(h.client).Encode(controlMessage{Type: "acp_stream_ack", Stream: "s1", Bytes: bytes})
		}
	}()
	_ = h.client.SetReadDeadline(time.Time{})
	_ = h.client.SetWriteDeadline(time.Time{})
	go func() {
		defer close(read)
		defer close(acks)
		for {
			var response controlResponse
			if h.decoder.Decode(&response) != nil || response.Type == "acp_stream_closed" {
				return
			}
			if response.Type == "acp_stream_data" {
				frames = append(frames, frame{response.Data, time.Now()})
				acks <- response.Bytes
			}
		}
	}()
	send := func(message controlMessage) { _ = json.NewEncoder(h.client).Encode(message) }

	type line struct {
		text string
		at   time.Time
		wait time.Duration // at most
	}
	var lines []line
	text := testAcpChunkLine
	for range 150 {
		switch random.IntN(12) {
		case 0:
			send(controlMessage{Type: "acp_stream_pace", PaceMs: []int{0, 10_000, 10_000}[random.IntN(3)], PromptPaceMs: []int{0, 120_000, 120_000}[random.IntN(3)]})
		case 1:
			refs.Store([]*[]string{nil, {acpPushSessionIDRef("s")}}[random.IntN(2)])
		case 2, 3, 4:
			time.Sleep(time.Duration(random.Int64N(int64(50 * time.Second))))
		default:
			wait := 2 * time.Minute
			switch random.IntN(8) {
			case 0:
				text, wait = testAcpEndLine, 0
			case 1:
				text, wait = testAcpPermissionLine, 0
			case 2:
				text = testAcpToolLine
			case 3:
				text = strings.Replace(testAcpChunkLine, "hi", strings.Repeat("日本語🙂", random.IntN(12_000)), 1)
			default:
				text = strings.Replace(testAcpChunkLine, "hi", strings.Repeat("x", random.IntN(3_000)), 1)
			}
			if random.IntN(3) == 0 {
				// A session that never has a prompt.
				text, wait = strings.ReplaceAll(text, `"sessionId":"s"`, `"sessionId":"t"`), min(wait, 10*time.Second)
			}
			for rest := text; rest != ""; {
				cut := len(rest)
				if random.IntN(3) == 0 {
					cut = 1 + random.IntN(len(rest))
				}
				if _, err := bridge.Write([]byte(rest[:cut])); err != nil {
					t.Fatal(err)
				}
				if rest = rest[cut:]; rest != "" && random.IntN(4) == 0 {
					time.Sleep(time.Duration(random.Int64N(int64(20 * time.Second))))
				}
			}
			synctest.Wait()
			lines = append(lines, line{text, time.Now(), wait})
		}
	}
	whole := false
	switch random.IntN(4) {
	case 0:
		send(controlMessage{Type: "acp_stream_close", Stream: "s1"})
		synctest.Wait()
		_ = h.client.Close()
	case 1:
		_ = h.client.Close()
	default:
		whole = true
		_ = bridge.Close()
	}
	<-read

	received := 0
	var arrived strings.Builder
	for _, frame := range frames {
		arrived.WriteString(frame.data)
		for {
			got, rest, complete := strings.Cut(arrived.String(), "\n")
			if !complete {
				break
			}
			arrived.Reset()
			arrived.WriteString(rest)
			if received == len(lines) {
				t.Fatalf("line %d was never sent: %.200s", received, got)
			}
			want := lines[received]
			waited := frame.at.Sub(want.at)
			if after, held := strings.CutPrefix(got, `{"heldMs":`); held {
				ms, after, _ := strings.Cut(after, ",")
				if got = "{" + after; ms != strconv.FormatInt(waited.Milliseconds(), 10) || waited < time.Second {
					t.Errorf("line %d says it waited %s ms, not %v", received, ms, waited)
				}
			}
			if got+"\n" != want.text {
				t.Fatalf("line %d arrived as %.200s, want %.200s", received, got, want.text)
			}
			if waited < 0 || waited > want.wait {
				t.Errorf("line %d arrived after %v: %.200s", received, waited, got)
			}
			received++
		}
	}
	if whole && (received != len(lines) || arrived.Len() != 0) {
		t.Errorf("%d of %d lines arrived, and %d bytes more", received, len(lines), arrived.Len())
	}
}

// Batches go out at the moments that the terminal uses, and never later than
// the pace after the last one.
func TestAcpStreamPaceOfAPromptKeepsToTheSharedMoments(t *testing.T) {
	const pace = 2 * time.Minute
	moment := time.Date(2026, 1, 2, 3, 4, 0, 0, time.UTC)
	for since, want := range map[time.Duration]time.Duration{
		0:                      pace,
		time.Nanosecond:        pace - time.Nanosecond,
		59 * time.Second:       61 * time.Second,
		pace / 2:               pace / 2,
		61 * time.Second:       59 * time.Second,
		pace - time.Nanosecond: time.Nanosecond,
	} {
		p := acpStreamPace{
			interval: 10 * time.Second, promptInterval: pace, lastSentAt: moment.Add(since),
			prompted: []string{acpPushSessionIDRef("s")}, pending: []byte(testAcpChunkLine),
		}
		if got := p.waitLocked(p.lastSentAt); got != want {
			t.Errorf("%v after a shared moment an update may wait %v, want %v", since, got, want)
		}
	}
}

// What waits for the end of a prompt has to arrive before a chat that comes
// back is current, so less of it is kept than of other output.
func TestAcpStreamPaceKeepsLessOfAPrompt(t *testing.T) {
	now := time.Now()
	for size, want := range map[int][2]bool{
		acpStreamPromptFlushBytes - 1: {true, true},
		acpStreamPromptFlushBytes:     {false, true},
		acpStreamPaceFlushBytes:       {false, false},
	} {
		for i, session := range []string{"s", "t"} {
			p := acpStreamPace{
				interval: time.Minute, promptInterval: 2 * time.Minute, lastSentAt: now,
				prompted: []string{acpPushSessionIDRef(session)}, pending: bytes.Repeat([]byte(testAcpChunkLine), size/len(testAcpChunkLine)),
			}
			p.pending = append(p.pending, strings.Repeat(" ", size-len(p.pending))...)
			if got := p.waitLocked(now) > 0; got != want[i] {
				t.Errorf("%d bytes for session s wait = %v while %s has a prompt, want %v", size, got, session, want[i])
			}
		}
	}
}

// The app times the tools it hears of, so a line says how late it comes.
func TestAcpStreamPaceSaysHowLongALineWaited(t *testing.T) {
	const other = `{"version":1,"type":"output","data":{"id":3,"result":{}}}` + "\n"
	start := time.Now()
	for promptPace, want := range map[time.Duration]string{
		time.Minute: `{"heldMs":5500,` + testAcpChunkLine[1:] + testAcpChunkLine + other,
		0:           testAcpChunkLine + testAcpChunkLine + other, // an older app
	} {
		pace := acpStreamPace{interval: 10 * time.Second, promptInterval: promptPace, lastSentAt: start}
		for _, line := range []struct {
			data string
			at   time.Duration
			wait bool
		}{{testAcpChunkLine, 0, true}, {testAcpChunkLine, 5 * time.Second, true}, {other, 5500 * time.Millisecond, false}} {
			pace.pending = append(pace.pending, line.data...)
			if wait := pace.waitLocked(start.Add(line.at)); (wait > 0) != line.wait {
				t.Fatalf("%s may wait %v", line.data, wait)
			}
		}
		if got := string(pace.takeLocked(start.Add(5500 * time.Millisecond))); got != want {
			t.Errorf("with a pace of %v for prompts the batch is\n%s, want\n%s", promptPace, got, want)
		}
	}
}

func (h *acpStreamTestHarness) openPaced(stream string, pace time.Duration) net.Conn {
	h.t.Helper()
	h.write(controlMessage{Type: "acp_stream_pace", PaceMs: int(pace / time.Millisecond)})
	bridge := h.open(stream)
	// The first update after a quiet spell goes out at once.
	h.fromBridge(bridge, testAcpChunkLine)
	if response := h.read(); response.Data != testAcpChunkLine {
		h.t.Fatalf("first update = %#v", response)
	}
	return bridge
}

func (h *acpStreamTestHarness) fromBridge(bridge net.Conn, data string) {
	h.t.Helper()
	if err := bridge.SetWriteDeadline(time.Now().Add(2 * time.Second)); err != nil {
		h.t.Fatal(err)
	}
	if _, err := bridge.Write([]byte(data)); err != nil {
		h.t.Fatal(err)
	}
}

func TestAcpStreamPaceBatchesTranscriptUpdates(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", 150*time.Millisecond)
	for range 5 {
		h.fromBridge(bridge, testAcpChunkLine)
	}
	want := strings.Repeat(testAcpChunkLine, 5)
	if response := h.read(); response.Data != want || response.Bytes != len(want) {
		t.Fatalf("batch = %#v, want five updates in one frame", response)
	}
}

func TestAcpStreamPaceSendsRequestsAtOnceInOrder(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", time.Minute)
	h.fromBridge(bridge, testAcpChunkLine)
	h.fromBridge(bridge, testAcpPermissionLine[:20])
	h.fromBridge(bridge, testAcpPermissionLine[20:])
	if response := h.read(); response.Data != testAcpChunkLine+testAcpPermissionLine {
		t.Fatalf("frame = %#v, want the update and the request behind it", response)
	}
}

func TestAcpStreamPaceSendsALongLineWhole(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", time.Minute)
	line := strings.Replace(testAcpChunkLine, "hi", strings.Repeat("日本語🙂", 24000), 1)
	go func() { _, _ = bridge.Write([]byte(line)) }()
	var received strings.Builder
	for received.Len() < len(line) {
		response := h.read()
		if len(response.Data) > acpControlStreamChunkBytes {
			t.Fatalf("frame of %d bytes", len(response.Data))
		}
		received.WriteString(response.Data)
	}
	if received.String() != line {
		t.Fatal("the line arrived changed")
	}
}

func TestAcpStreamPaceReleasesWhenTheUserReturnsOrTheBridgeEnds(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", time.Minute)
	h.fromBridge(bridge, testAcpChunkLine)
	h.write(controlMessage{Type: "acp_stream_pace"})
	if response := h.read(); response.Data != testAcpChunkLine {
		t.Fatalf("frame after return = %#v", response)
	}

	h.write(controlMessage{Type: "acp_stream_pace", PaceMs: 60_000})
	h.write(controlMessage{ID: "sync", Type: "acp_stream_open", Stream: "bad id!"})
	if response := h.read(); response.ID != "sync" {
		t.Fatalf("sync response = %#v", response)
	}
	h.fromBridge(bridge, testAcpChunkLine)
	_ = bridge.Close()
	if response := h.read(); response.Data != testAcpChunkLine {
		t.Fatalf("frame at the end = %#v", response)
	}
	if response := h.read(); response.Type != "acp_stream_closed" {
		t.Fatalf("last frame = %#v", response)
	}
}
