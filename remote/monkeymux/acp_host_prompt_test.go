package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

// testOlderPrompt is what a client that keeps its own queue sends from it.
const testOlderPrompt = `{"jsonrpc":"2.0","id":"prompt-older","method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"from the older app"}]}}`

// hostPromptLooks waits until the bridge may prompt session "s", giving up
// after limit looks at it, and returns how many it took. Only a wait that
// has a pause or a reason to wait looks more than once.
func hostPromptLooks(t *testing.T, bridge *acpBridge, limit int) int {
	t.Helper()
	looks := 0
	err := bridge.waitHostIdleWithGate(t.Context(), "s", func() bool {
		looks++
		return looks <= limit
	})
	if err != nil && !errors.Is(err, errAcpHostPromptAborted) {
		t.Fatal(err)
	}
	return looks
}

// readTestTurns ends the turn of each prompt the provider is sent, until it
// has been sent want, and returns their texts in order.
func readTestTurns(t *testing.T, bridge *acpBridge, lines <-chan string, want int, single bool) []string {
	t.Helper()
	var texts []string
	for len(texts) < want {
		var sent testQueuedSend
		if err := json.Unmarshal([]byte(nextProviderLine(t, lines)), &sent); err != nil ||
			len(sent.Params.Prompt) != 1 {
			t.Fatalf("provider input = %+v, want a prompt (%v)", sent, err)
		}
		texts = append(texts, sent.Params.Prompt[0].Text)
		if single {
			// Nothing else is sent while its turn runs.
			expectNoProviderLine(t, lines)
		}
		endTestTurn(t, bridge, sent.ID)
	}
	return texts
}

func startHostPrompt(t *testing.T, bridge *acpBridge, text string, gate func() bool) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = bridge.hostPromptWhen(ctx, "s", text, gate)
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
}

// noteLook tells waitForLook of a look. It never blocks the bridge.
func noteLook(looked chan<- struct{}) {
	select {
	case looked <- struct{}{}:
	default:
	}
}

func waitForLook(t *testing.T, looked <-chan struct{}) {
	t.Helper()
	select {
	case <-looked:
	case <-time.After(testHangGuard):
		t.Fatal("the bridge did not look whether it may send")
	}
}

// Only a client that keeps its own queue has a prompt to send that the
// bridge cannot know of.
func TestAcpHostPromptPausesOnlyForAClientWithItsOwnQueue(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	newTestLeaseClock(bridge)
	if looks := hostPromptLooks(t, bridge, 1000); looks != 1 {
		t.Fatalf("with no device the bridge looked %d times, want it to send at once", looks)
	}
	attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
	if looks := hostPromptLooks(t, bridge, 1000); looks != 1 {
		t.Fatalf("with a device that queues in the bridge it looked %d times, want it to send at once", looks)
	}
	older, _, _ := attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
	if looks := hostPromptLooks(t, bridge, 1000); looks < 2 {
		t.Fatal("the bridge did not pause for a device that keeps its own queue")
	}
	_ = older.Close()
	waitForSharedClients(t, bridge, 1)
	if looks := hostPromptLooks(t, bridge, 1000); looks != 1 {
		t.Fatalf("once that device left the bridge looked %d times, want it to send at once", looks)
	}
}

func TestAcpHostPromptWaitsForTheUsersQueuedPrompt(t *testing.T) {
	t.Parallel()
	for name, test := range map[string]struct {
		queue acpSessionQueue
		waits bool
	}{
		// "x" may be back any moment, "gone" left too long ago to keep its hold.
		"next in line": {acpSessionQueue{sending: true, prompts: []*acpQueuedPrompt{{id: "q1"}}}, true},
		"being edited": {acpSessionQueue{sending: true, prompts: []*acpQueuedPrompt{{id: "q1", heldBy: "x"}}}, false},
		"left behind":  {acpSessionQueue{sending: true, prompts: []*acpQueuedPrompt{{id: "q1", heldBy: "gone"}}}, true},
		// The agent did not take it, and the bridge does not try again by itself.
		"not taken": {acpSessionQueue{prompts: []*acpQueuedPrompt{{id: "q1"}}}, false},
		"sent":      {acpSessionQueue{sending: true}, false},
	} {
		t.Run(name, func(t *testing.T) {
			bridge, _ := newCancelTestBridge(t)
			clock := newTestLeaseClock(bridge)
			bridge.detached = map[string]time.Time{"gone": clock.Now()}
			clock.Advance(acpSharedDetachGrace)
			bridge.detached["x"] = clock.Now()
			bridge.queues = map[string]*acpSessionQueue{"s": &test.queue, "other": {
				sending: true, prompts: []*acpQueuedPrompt{{id: "q2"}},
			}}
			if looks := hostPromptLooks(t, bridge, 5); (looks > 5) != test.waits {
				t.Fatalf("looked %d times, want it to wait: %v", looks, test.waits)
			}
		})
	}
}

// A prompt that a device sent is on its way before the agent has it. Another
// request that the agent does not answer holds nothing up.
func TestAcpHostPromptWaitsForAPromptOnItsWay(t *testing.T) {
	t.Parallel()
	bridge, _ := newCancelTestBridge(t)
	option := json.RawMessage(`{"jsonrpc":"2.0","id":"option","method":"session/set_config_option","params":{"sessionId":"s","configId":"model","value":"x"}}`)
	if err := bridge.forwardInput(option, parseAcpEnvelope(option)); err != nil {
		t.Fatal(err)
	}
	if looks := hostPromptLooks(t, bridge, 5); looks != 1 {
		t.Fatalf("looked %d times, want it not to wait for a request that is no prompt", looks)
	}
	// Neither does the user's queued prompt that waits for it: after a pause
	// the bridge's own goes.
	bridge.queues = map[string]*acpSessionQueue{"s": {sending: true, prompts: []*acpQueuedPrompt{{id: "q1"}}}}
	if looks := hostPromptLooks(t, bridge, 1000); looks < 2 || looks > 1000 {
		t.Fatalf("looked %d times, want a pause for the queued prompt", looks)
	}
	bridge.queues = nil

	prompt := parseAcpEnvelope([]byte(testPhonePrompt))
	if err := bridge.admitPrompt(prompt); err != nil {
		t.Fatal(err)
	}
	if looks := hostPromptLooks(t, bridge, 5); looks <= 5 {
		t.Fatalf("looked %d times, want it to wait for the device's prompt", looks)
	}
	// An ACP v2 agent may end the turn before it answers the prompt.
	bridge.push.prompts = map[string]acpPendingPrompt{acpRequestKey(prompt.ID): {sessionID: "s", settled: true}}
	if looks := hostPromptLooks(t, bridge, 5); looks != 1 {
		t.Fatalf("looked %d times, want it not to wait once the turn has ended", looks)
	}
}

// Everything the user has queued goes before what agents send, whether or not
// a device is attached, and of two agents each prompt gets its own turn.
func TestAcpHostPromptsFollowTheUsersQueue(t *testing.T) {
	t.Parallel()
	for _, attached := range []bool{true, false} {
		name := "with a device"
		if !attached {
			name = "with no device"
		}
		t.Run(name, func(t *testing.T) {
			bridge, lines := newCancelTestBridge(t)
			newTestLeaseClock(bridge)
			iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
			iphone.expectQueue("s", "")
			sendTestClientInput(t, iphone.conn, testPhonePrompt)
			nextProviderLine(t, lines)

			looked := make(chan struct{}, 1)
			gate := func() bool {
				noteLook(looked)
				return true
			}
			startHostPrompt(t, bridge, "agent one", gate)
			startHostPrompt(t, bridge, "agent two", gate)
			waitForLook(t, looked)
			want := []string{"1", "2", "3", "4", "5", "6"}
			for _, text := range want {
				if reason := iphone.add("s", "q"+text, text); reason != "" {
					t.Fatalf("add refused: %s", reason)
				}
			}
			if !attached {
				_ = iphone.conn.Close()
				waitForSharedClients(t, bridge, 0)
			}
			publishTestProviderFrame(t, bridge, testPhonePromptDone)
			sent := readTestTurns(t, bridge, lines, len(want)+2, true)
			agents := sent[len(want):]
			slices.Sort(agents)
			if !slices.Equal(sent[:len(want)], want) || !slices.Equal(agents, []string{"agent one", "agent two"}) {
				t.Fatalf("sent %q, want the user's %q and then each agent's once", sent, want)
			}
		})
	}
}

// An older app sends from its own queue once it hears that the turn ended,
// which the bridge cannot know of before.
func TestAcpHostPromptLetsAnOlderClientsOwnQueueGoFirst(t *testing.T) {
	t.Parallel()
	for _, both := range []bool{false, true} {
		name := "alone"
		if both {
			name = "beside a newer app's queued prompt"
		}
		t.Run(name, func(t *testing.T) {
			bridge, lines := newCancelTestBridge(t)
			newTestLeaseClock(bridge)
			attachSharedClient(t, bridge, "iPad", testTokenIPad, 0)
			iphone := attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
			iphone.expectQueue("s", "")
			sendTestClientInput(t, iphone.conn, testPhonePrompt)
			nextProviderLine(t, lines)

			users := []string{"from the older app"}
			if both {
				iphone.add("s", "q1", "queued")
				users = append(users, "queued")
			}
			// The older app's prompt comes during the pause: at the third look
			// that finds the turn over. Without a pause the second is the last.
			looked := make(chan struct{}, 1)
			idle := 0
			startHostPrompt(t, bridge, "agent", func() bool {
				noteLook(looked)
				bridge.mu.Lock()
				busy := bridge.hostSessionBusyLocked("s")
				bridge.mu.Unlock()
				if !busy {
					idle++
				}
				if !busy && idle == 3 {
					data := json.RawMessage(testOlderPrompt)
					if err := bridge.forwardInput(data, parseAcpEnvelope(data)); err != nil {
						t.Error(err)
					}
				}
				return true
			})
			waitForLook(t, looked)
			publishTestProviderFrame(t, bridge, testPhonePromptDone)
			sent := readTestTurns(t, bridge, lines, len(users)+1, !both)
			got := slices.Clone(sent[:len(users)])
			slices.Sort(got)
			if !slices.Equal(got, users) || sent[len(users)] != "agent" {
				t.Fatalf("sent %q, want the user's %q first", sent, users)
			}
		})
	}
}

// A prompt that was taken is work from then on: an agent that sends one and
// waits for the chat must not find it idle before its prompt was even sent.
func TestOrchestratorWaitCountsAPromptThatIsQueued(t *testing.T) {
	setupAcpStartTest(t)
	t.Setenv(orchestratorMcpEnableEnvVar, "1")
	for _, attached := range []bool{true, false} {
		name := "with a device"
		if !attached {
			name = "with no device"
		}
		t.Run(name, func(t *testing.T) {
			server := newMuxServer("wait")
			socket, err := socketPath("wait")
			if err != nil {
				t.Fatal(err)
			}
			server.socketPath = socket
			bridge, lines := newCancelTestBridge(t)
			enabled := true
			bridge.orchestratorMcp = &enabled
			bridge.sessionID = "s"
			bridgeSocket, err := acpSocketPath(bridge.id)
			if err != nil {
				t.Fatal(err)
			}
			for path, handle := range map[string]func(net.Conn){
				socket:       server.handleConnection,
				bridgeSocket: bridge.handleConnection,
			} {
				listener, err := net.Listen("unix", path)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = listener.Close() })
				go func() {
					for {
						conn, err := listener.Accept()
						if err != nil {
							return
						}
						go handle(conn)
					}
				}()
			}
			server.windows = []*muxWindow{
				{id: "@1", order: 1, name: "Chat", nativeAcpBridgeID: bridge.id, lastActivity: time.Now()},
			}
			server.activeID = "@1"
			client := newOrchestratorClient(socket, "wait", "", "")
			wait := func(seconds float64) orchestratorWaitResult {
				t.Helper()
				return client.waitForWindowsInternal(
					t.Context(), "", []string{"@1"}, "any", "idle", "", 0.1, seconds, false, false, nil)
			}
			if attached {
				attachQueueClient(t, bridge, "iPhone", testTokenIPhone, "s")
			}

			statusOf := func(session string) string {
				info := bridge.snapshot()
				window := classifyOrchestratorWindow(
					windowSnapshot{NativeAcpBridgeID: bridge.id, NativeAcpSessionID: session}, &info, "", time.Now())
				return strings.TrimSpace(window.Status + " " + window.StatusDetail)
			}
			status := func() string { return statusOf("") }

			// Something the bridge waits for and does not count as a turn.
			bridge.mu.Lock()
			bridge.loadingSessions = map[string]string{"load": "s"}
			bridge.mu.Unlock()
			if resp, err := acpBridgePrompt(t.Context(), bridge.id, "s", "work", 0); err != nil || resp.Status != "queued" {
				t.Fatalf("the prompt = %+v (%v), want it queued", resp, err)
			}
			if early := wait(0.5); !early.TimedOut || status() != "working queued" {
				t.Fatalf("waiting for a chat with a queued prompt = %+v, status %q", early, status())
			}
			// The bridge may run another chat, such as a fork, that has none.
			if own, other := statusOf("s"), statusOf("fork"); own != "working queued" || other != "idle" {
				t.Fatalf("the chat is %q and another of its bridge %q, want only the first at work", own, other)
			}
			expectNoProviderLine(t, lines)

			bridge.mu.Lock()
			bridge.loadingSessions = nil
			bridge.mu.Unlock()
			id := nextQueuedSend(t, lines, "s", "work")

			// One that waits for that turn keeps the chat at work in between.
			if resp, err := acpBridgePrompt(t.Context(), bridge.id, "s", "more work", 0); err != nil || resp.Status != "queued" {
				t.Fatalf("the second prompt = %+v (%v), want it queued", resp, err)
			}
			endTestTurn(t, bridge, id)
			for deadline := time.Now().Add(testHangGuard); len(lines) == 0; {
				if now := status(); !strings.HasPrefix(now, "working") || time.Now().After(deadline) {
					t.Fatalf("between the turns the chat is %q", now)
				}
			}
			endTestTurn(t, bridge, nextQueuedSend(t, lines, "s", "more work"))
			if done := wait(10); done.TimedOut || status() != "idle" {
				t.Fatalf("waiting for a chat that is done = %+v, status %q", done, status())
			}

			// A window that shows a fork sends its prompts there.
			server.mu.Lock()
			server.windows[0].nativeAcpSessionID = "fork"
			server.mu.Unlock()
			for tool, target := range map[string]string{"send_prompt": `"window":"@1"`, "broadcast_prompt": `"windows":["@1"]`} {
				if out := client.callTool(t.Context(), tool, json.RawMessage(`{`+target+`,"text":"fork work"}`)); out.IsError {
					t.Fatalf("%s: %+v", tool, out)
				}
				endTestTurn(t, bridge, nextQueuedSend(t, lines, "fork", "fork work"))
			}
		})
	}
}

// A taken prompt that never got to the agent stops counting.
func TestOrchestratorPromptThatIsGivenUpIsNoWork(t *testing.T) {
	t.Setenv(orchestratorMcpEnableEnvVar, "1")
	bridge, lines := newCancelTestBridge(t)
	enabled := true
	bridge.orchestratorMcp = &enabled
	bridge.sessionID = "s"
	bridge.hostTurns = map[string]*acpHostTurn{"s": {}}
	conn, peer := net.Pipe()
	answered := make(chan struct{})
	go func() {
		defer close(answered)
		bridge.handleOrchestratorPromptCommand(conn, acpWireMessage{
			Data: json.RawMessage(`{"text":"work","waitSeconds":60}`),
		})
	}()
	waiting := func(want int) {
		t.Helper()
		deadline := time.Now().Add(testHangGuard)
		for len(bridge.snapshot().WaitingSessionRefs) != want {
			if time.Now().After(deadline) {
				t.Fatalf("chats with a waiting prompt = %d, want %d", len(bridge.snapshot().WaitingSessionRefs), want)
			}
			time.Sleep(time.Millisecond)
		}
	}
	busy := func() string {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		return bridge.busyReasonLocked(time.Now())
	}
	waiting(1)
	if busy() == "" {
		t.Fatal("the chat may be stopped as idle with a prompt waiting")
	}
	// The caller hangs up before its prompt's turn came.
	_ = peer.Close()
	<-answered
	waiting(0)
	if reason := busy(); reason != "" {
		t.Fatalf("the chat is still busy: %s", reason)
	}
	expectNoProviderLine(t, lines)
}

// Two agents that prompt each other in the middle of their turns both get an
// answer, so both turns can end and both prompts go out.
func TestAcpChatsThatPromptEachOtherDoNotBlock(t *testing.T) {
	setupAcpStartTest(t)
	t.Setenv(orchestratorMcpEnableEnvVar, "1")
	for name, waitSeconds := range map[string]int{"without waiting": 0, "waiting for the result": 1} {
		t.Run(name, func(t *testing.T) {
			var bridges [2]*acpBridge
			var lines [2]<-chan string
			var turns [2]string
			for i, id := range []string{"0123456789abcdef0123456789abcdef", "fedcba9876543210fedcba9876543210"} {
				bridges[i], lines[i] = newCancelTestBridge(t)
				enabled := true
				bridges[i].id, bridges[i].orchestratorMcp, bridges[i].sessionID = id, &enabled, "s"
				path, err := acpSocketPath(id)
				if err != nil {
					t.Fatal(err)
				}
				listener, err := net.Listen("unix", path)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = listener.Close() })
				go func() {
					for {
						conn, err := listener.Accept()
						if err != nil {
							return
						}
						go bridges[i].handleConnection(conn)
					}
				}()
				attachQueueClient(t, bridges[i], "iPhone", testTokenIPhone, "s")
				if _, err := acpBridgePrompt(t.Context(), id, "s", "work", 0); err != nil {
					t.Fatal(err)
				}
				turns[i] = nextQueuedSend(t, lines[i], "s", "work")
			}

			answers := make(chan string, len(bridges))
			for _, other := range bridges {
				go func() {
					resp, err := acpBridgePrompt(t.Context(), other.id, "s", "question", waitSeconds)
					if err != nil {
						t.Error(err)
					}
					answers <- resp.Status
				}()
			}
			// Neither turn ends before both agents have their answer.
			for range bridges {
				if status := <-answers; status != "queued" {
					t.Fatalf("a prompt to an agent at work = %q, want it queued", status)
				}
			}
			for i, bridge := range bridges {
				endTestTurn(t, bridge, turns[i])
			}
			for i, bridge := range bridges {
				endTestTurn(t, bridge, nextQueuedSend(t, lines[i], "s", "question"))
			}
		})
	}
}
