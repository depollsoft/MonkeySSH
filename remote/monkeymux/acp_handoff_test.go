package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const handoffTestScope = "scope-0123456789abcdef"

func handoffSessionRequest(id int, servers string) string {
	return `{"jsonrpc":"2.0","id":` + string(rune('0'+id)) +
		`,"method":"session/new","params":{"cwd":"/tmp","mcpServers":[` + servers + `]}}`
}

func handoffMarker(scope string) string {
	return `{"name":"monkeyssh","command":"monkeymux:agent-handoff","args":["` + scope + `"],"env":[]}`
}

type handoffTestServers struct {
	Params struct {
		McpServers []struct {
			Name    string   `json:"name"`
			Command string   `json:"command"`
			Args    []string `json:"args"`
		} `json:"mcpServers"`
	} `json:"params"`
}

func TestHandoffMarkerBecomesServerCommand(t *testing.T) {
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	bridge.handoffLauncher = func(context.Context, *acpBridge, handoffAgent, string, bool) (*acpBridge, error) {
		return nil, errors.New("unused")
	}
	conn, _, hello := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	if !strings.Contains(strings.Join(hello.Capabilities, ","), acpAgentHandoffCapability) {
		t.Fatalf("hello capabilities = %v", hello.Capabilities)
	}

	writeMcpUiClientInput(t, conn, handoffSessionRequest(1,
		`{"name":"plain","command":"node","args":["srv.js"],"env":[]},`+
			handoffMarker(handoffTestScope)+`,`+handoffMarker("bad scope")))
	got := waitProviderLine(t, lines, 2*time.Second)
	if strings.Contains(got, handoffMarkerCommand) {
		t.Fatalf("marker reached the provider: %s", got)
	}
	var parsed handoffTestServers
	if err := json.Unmarshal([]byte(got), &parsed); err != nil {
		t.Fatal(err)
	}
	servers := parsed.Params.McpServers
	if len(servers) != 2 || servers[0].Command != "node" {
		t.Fatalf("servers = %#v", servers)
	}
	want := []string{handoffSubcommand, "--socket", sockPath, "--scope", handoffTestScope}
	if servers[1].Name != "monkeyssh" || strings.Join(servers[1].Args, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("handoff server = %#v", servers[1])
	}
}

func TestHandoffServerIsNotWrappedByMcpUiProxy(t *testing.T) {
	bridge, lines, sockPath := newMcpUiTestBridge(t)
	bridge.handoffLauncher = func(context.Context, *acpBridge, handoffAgent, string, bool) (*acpBridge, error) {
		return nil, errors.New("unused")
	}
	conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientCapabilities":{"_meta":{"io.modelcontextprotocol/ui":{"mimeTypes":["text/html;profile=mcp-app"]}}}}}`)
	_ = waitProviderLine(t, lines, 2*time.Second)

	writeMcpUiClientInput(t, conn, handoffSessionRequest(2,
		`{"name":"plain","command":"node","args":["srv.js"],"env":[]},`+handoffMarker(handoffTestScope)))
	var parsed handoffTestServers
	if err := json.Unmarshal([]byte(waitProviderLine(t, lines, 2*time.Second)), &parsed); err != nil {
		t.Fatal(err)
	}
	servers := parsed.Params.McpServers
	if len(servers) != 2 || servers[0].Args[0] != "mcp-proxy" || servers[1].Args[0] != handoffSubcommand {
		t.Fatalf("servers = %#v", servers)
	}
}

// handoffTestServer runs the MCP server against the bridge at sockPath and
// returns a function that sends one line and one that reads the next answer.
func handoffTestServer(t *testing.T, sockPath string, scope string) (func(string), func() map[string]json.RawMessage) {
	t.Helper()
	inReader, inWriter := io.Pipe()
	outReader, outWriter := io.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = runHandoffMcpServer(inReader, outWriter, func(
			ctx context.Context,
			request handoffCallRequest,
			emit func(text string, isError bool) bool,
		) handoffCallOutcome {
			return callHandoffBridgeWithEmit(ctx, sockPath, scope, request, emit)
		})
		_ = outWriter.Close()
	}()
	t.Cleanup(func() {
		_ = inWriter.Close()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Error("handoff MCP server did not stop")
		}
	})
	answers := make(chan map[string]json.RawMessage, 16)
	go func() {
		scanner := bufio.NewScanner(outReader)
		scanner.Buffer(make([]byte, 0, 64*1024), handoffMaxLineBytes)
		for scanner.Scan() {
			var answer map[string]json.RawMessage
			if json.Unmarshal(scanner.Bytes(), &answer) == nil {
				answers <- answer
			}
		}
		close(answers)
	}()
	send := func(line string) {
		t.Helper()
		if _, err := io.WriteString(inWriter, line+"\n"); err != nil {
			t.Fatal(err)
		}
	}
	read := func() map[string]json.RawMessage {
		t.Helper()
		select {
		case answer, ok := <-answers:
			if !ok {
				t.Fatal("handoff MCP server closed its output")
			}
			return answer
		case <-time.After(5 * time.Second):
			t.Fatal("timed out waiting for an MCP answer")
			return nil
		}
	}
	return send, read
}

func handoffToolText(t *testing.T, answer map[string]json.RawMessage) (string, bool) {
	t.Helper()
	var result struct {
		Content []struct {
			Text string `json:"text"`
		} `json:"content"`
		IsError bool `json:"isError"`
	}
	if err := json.Unmarshal(answer["result"], &result); err != nil || len(result.Content) != 1 {
		t.Fatalf("tool answer = %s (%v)", answer["result"], err)
	}
	return result.Content[0].Text, result.IsError
}

// A bridge that cannot open windows, and one whose agent was itself handed a
// task, offer no handoff: the marker is dropped and the hello says so.
func TestHandoffIsNotOfferedWithoutALauncherOrToAHandedOffChat(t *testing.T) {
	for name, configure := range map[string]func(*acpBridge){
		"no launcher": func(*acpBridge) {},
		"handed-off chat": func(bridge *acpBridge) {
			bridge.handoffLauncher = func(context.Context, *acpBridge, handoffAgent, string, bool) (*acpBridge, error) {
				return nil, errors.New("unused")
			}
			bridge.handoffParent = "fedcba9876543210fedcba9876543210"
		},
	} {
		t.Run(name, func(t *testing.T) {
			bridge, lines, sockPath := newMcpUiTestBridge(t)
			configure(bridge)
			conn, _, hello := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
			if slices.Contains(hello.Capabilities, acpAgentHandoffCapability) {
				t.Fatalf("hello capabilities = %v", hello.Capabilities)
			}
			writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
			var parsed handoffTestServers
			if err := json.Unmarshal([]byte(waitProviderLine(t, lines, 2*time.Second)), &parsed); err != nil {
				t.Fatal(err)
			}
			if len(parsed.Params.McpServers) != 0 {
				t.Fatalf("servers = %#v", parsed.Params.McpServers)
			}
		})
	}
}

// handoffTestAgent is a scripted ACP agent behind a test bridge: it answers
// setup itself and ends a prompt's turn when the test says how.
type handoffTestAgent struct {
	bridge     *acpBridge
	prompts    chan string
	cancels    chan string
	answers    chan string
	modelCalls chan string
	turns      chan handoffTestTurn
	// auto ends every turn at once with this message.
	auto string
	// Optional overrides for protocol setup and model switching tests.
	initResult       string
	newSessionResult string
	onModelRequest   func(method string, params json.RawMessage) (result string, rpcErr string)
	afterModelReply  func(method string)
	ignoreCancel     bool
}

type handoffTestTurn struct {
	message    string
	stopReason string
	// raw is published as is instead of ending the turn.
	raw string
}

func newHandoffTestAgent(t *testing.T, auto string) *handoffTestAgent {
	t.Helper()
	bridge, lines, _ := newMcpUiTestBridge(t)
	agent := &handoffTestAgent{
		bridge:     bridge,
		prompts:    make(chan string, 16),
		cancels:    make(chan string, 16),
		answers:    make(chan string, 16),
		modelCalls: make(chan string, 16),
		turns:      make(chan handoffTestTurn, 16),
		auto:       auto,
	}
	go agent.run(lines)
	return agent
}

func (a *handoffTestAgent) publish(format string, args ...any) {
	a.bridge.publish("output", json.RawMessage(fmt.Sprintf(format, args...)), "", nil)
}

func (a *handoffTestAgent) run(lines <-chan string) {
	var pending json.RawMessage
	finish := func(turn handoffTestTurn) {
		if turn.raw != "" {
			a.publish("%s", turn.raw)
			return
		}
		if pending == nil {
			return
		}
		if turn.message != "" {
			text, _ := json.Marshal(turn.message)
			a.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%s}}}}`, text)
		}
		if turn.stopReason == "" {
			turn.stopReason = "end_turn"
		}
		a.publish(`{"jsonrpc":"2.0","id":%s,"result":{"stopReason":%q}}`, pending, turn.stopReason)
		pending = nil
	}
	for {
		select {
		case turn := <-a.turns:
			finish(turn)
		case line, ok := <-lines:
			if !ok {
				return
			}
			var message struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
				Params json.RawMessage `json:"params"`
			}
			if json.Unmarshal([]byte(line), &message) != nil {
				continue
			}
			switch message.Method {
			case "initialize":
				res := a.initResult
				if res == "" {
					res = `{"protocolVersion":1,"agentCapabilities":{}}`
				}
				a.publish(`{"jsonrpc":"2.0","id":%s,"result":%s}`, message.ID, res)
			case "session/new":
				res := a.newSessionResult
				if res == "" {
					res = `{"sessionId":"child-1"}`
				}
				a.publish(`{"jsonrpc":"2.0","id":%s,"result":%s}`, message.ID, res)
			case "session/set_config_option", "session/set_model", "session/set_mode":
				a.modelCalls <- line
				if a.onModelRequest != nil {
					res, rpcErr := a.onModelRequest(message.Method, message.Params)
					if rpcErr != "" {
						a.publish(`{"jsonrpc":"2.0","id":%s,"error":%s}`, message.ID, rpcErr)
						continue
					}
					if res == "" {
						res = `{}`
					}
					a.publish(`{"jsonrpc":"2.0","id":%s,"result":%s}`, message.ID, res)
					if a.afterModelReply != nil {
						a.afterModelReply(message.Method)
					}
					continue
				}
				a.publish(`{"jsonrpc":"2.0","id":%s,"result":{}}`, message.ID)
				if a.afterModelReply != nil {
					a.afterModelReply(message.Method)
				}
			case "session/prompt":
				var params struct {
					Prompt []struct {
						Text string `json:"text"`
					} `json:"prompt"`
				}
				_ = json.Unmarshal(message.Params, &params)
				pending = message.ID
				if len(params.Prompt) > 0 {
					a.prompts <- params.Prompt[0].Text
				}
				if a.auto != "" {
					finish(handoffTestTurn{message: a.auto})
				}
			case "session/cancel":
				var params struct {
					SessionID string `json:"sessionId"`
				}
				_ = json.Unmarshal(message.Params, &params)
				a.cancels <- params.SessionID
				if !a.ignoreCancel {
					finish(handoffTestTurn{stopReason: "cancelled"})
				}
			case "":
				a.answers <- line
			}
		}
	}
}

// The waits are shortened for the whole test binary rather than per test: a
// bridge's goroutines read them until the bridge has stopped.
func init() {
	acpHostQuietPeriod = 30 * time.Millisecond
	acpHostIdlePoll = 5 * time.Millisecond
	handoffWaitPoll = 10 * time.Millisecond
	handoffConfigTimeout = 200 * time.Millisecond
}

// handoffTestRig is a calling chat: a bridge with a client attached, a
// session that was given the handoff server, and agents ready to be started.
type handoffTestRig struct {
	t        *testing.T
	parent   *acpBridge
	lines    chan string
	sockPath string
	conn     net.Conn
	frames   chan acpWireMessage
	ready    chan *handoffTestAgent
	launches chan handoffAgent
	approves chan bool
}

const handoffTestConfig = `{"enabled":true,"autoApprove":false,"initialize":{"protocolVersion":1},"agents":[` +
	`{"id":"codex","label":"Codex","aliases":["codex-acp"],"providerId":"builtin:codex","command":"codex-acp"},` +
	`{"id":"agy","label":"Antigravity","providerId":"builtin:agy","problem":"Antigravity is not set up for native chat."}]}`

func newHandoffTestRig(t *testing.T, config string, agents ...*handoffTestAgent) *handoffTestRig {
	t.Helper()
	parent, lines, sockPath := newMcpUiTestBridge(t)
	parent.provider = "Claude Code"
	rig := &handoffTestRig{
		t:        t,
		parent:   parent,
		lines:    lines,
		sockPath: sockPath,
		frames:   make(chan acpWireMessage, 256),
		ready:    make(chan *handoffTestAgent, len(agents)),
		launches: make(chan handoffAgent, 16),
		approves: make(chan bool, 16),
	}
	for _, agent := range agents {
		rig.ready <- agent
	}
	parent.handoffLauncher = func(_ context.Context, from *acpBridge, agent handoffAgent, _ string, autoApprove bool) (*acpBridge, error) {
		select {
		case child := <-rig.ready:
			child.bridge.handoffParent = from.id
			child.bridge.hostAutoApprove = autoApprove
			rig.launches <- agent
			rig.approves <- autoApprove
			return child.bridge, nil
		default:
			return nil, errors.New("unable to start ACP provider")
		}
	}
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	rig.conn = conn
	go func() {
		for {
			frame, err := readAcpWireFrame(reader)
			if err != nil {
				return
			}
			rig.frames <- frame
		}
	}()
	writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
	_ = waitProviderLine(t, lines, 2*time.Second)
	parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"parent-1"}}`), "", nil)
	if scope, _ := parent.ensureHandoffState().scope(handoffTestScope); scope.sessionID != "parent-1" || scope.cwd != "/tmp" {
		t.Fatalf("scope = %#v", scope)
	}
	if config != "" {
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":"configure","method":"`+handoffMethodConfigure+`","params":`+config+`}`)
		if answer := rig.frame(func(data string) bool { return strings.Contains(data, `"configure"`) }); !strings.Contains(answer, `"accepted":true`) {
			t.Fatalf("configure answer = %s", answer)
		}
	}
	return rig
}

// frame returns the data of the next client frame that matches.
func (r *handoffTestRig) frame(match func(data string) bool) string {
	r.t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		select {
		case frame := <-r.frames:
			if match(string(frame.Data)) {
				return string(frame.Data)
			}
		case <-deadline:
			r.t.Fatal("timed out waiting for a client frame")
			return ""
		}
	}
}

func (r *handoffTestRig) call(tool string, arguments string) (string, bool) {
	r.t.Helper()
	outcome := callHandoffBridge(context.Background(), r.sockPath, handoffTestScope,
		handoffCallRequest{CallID: "call", Tool: tool, Arguments: json.RawMessage(arguments)})
	return outcome.Text, outcome.IsError
}

// wake returns the id and text of the next prompt the bridge sent the
// calling agent.
func (r *handoffTestRig) wake() (string, string) {
	r.t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		select {
		case line := <-r.lines:
			var message struct {
				ID     string `json:"id"`
				Method string `json:"method"`
				Params struct {
					SessionID string `json:"sessionId"`
					Prompt    []struct {
						Text string `json:"text"`
					} `json:"prompt"`
				} `json:"params"`
			}
			if json.Unmarshal([]byte(line), &message) != nil || message.Method != "session/prompt" ||
				!strings.HasPrefix(message.ID, "monkeymux-host-") {
				continue
			}
			if message.Params.SessionID != "parent-1" || len(message.Params.Prompt) != 1 {
				r.t.Fatalf("wake = %s", line)
			}
			return message.ID, message.Params.Prompt[0].Text
		case <-deadline:
			r.t.Fatal("timed out waiting for a message to the calling agent")
			return "", ""
		}
	}
}

func (r *handoffTestRig) noWake(wait time.Duration) {
	r.t.Helper()
	deadline := time.After(wait)
	for {
		select {
		case line := <-r.lines:
			if strings.Contains(line, `"monkeymux-host-`) {
				r.t.Fatalf("unexpected message to the calling agent: %s", line)
			}
		case <-deadline:
			return
		}
	}
}

// noProviderLine fails if the calling agent's provider is sent a line that
// contains text within wait.
func (r *handoffTestRig) noProviderLine(text string, wait time.Duration) {
	r.t.Helper()
	deadline := time.After(wait)
	for {
		select {
		case line := <-r.lines:
			if strings.Contains(line, text) {
				r.t.Fatalf("the calling agent's provider was sent: %s", line)
			}
		case <-deadline:
			return
		}
	}
}

// shown is the session clients see a task's agent under.
func (r *handoffTestRig) shown(taskID string) string {
	return handoffShownSession(r.parent.id, taskID)
}

func (r *handoffTestRig) endParentTurn(id string) {
	r.parent.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%q,"result":{"stopReason":"end_turn"}}`, id)), "", nil)
}

func handoffTestPrompt(t *testing.T, agent *handoffTestAgent) string {
	t.Helper()
	select {
	case prompt := <-agent.prompts:
		return prompt
	case <-time.After(5 * time.Second):
		t.Fatal("the other agent was not sent a prompt")
		return ""
	}
}

func TestHandoffWaitingCallReturnsTheOtherAgentsFinalMessage(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	type answer struct {
		text    string
		isError bool
	}
	done := make(chan answer, 1)
	go func() {
		text, isError := rig.call("delegate_task", `{"agent":"Codex","task":"Review calc.py","wait_seconds":30}`)
		done <- answer{text, isError}
	}()
	prompt := handoffTestPrompt(t, child)
	if !strings.HasPrefix(prompt, "[MonkeySSH: Claude Code, working in another chat, sent this task") ||
		!strings.HasSuffix(prompt, "\n\nReview calc.py") {
		t.Fatalf("task prompt = %q", prompt)
	}
	if agent := <-rig.launches; agent.ID != "codex" || agent.Command != "codex-acp" {
		t.Fatalf("launched = %#v", agent)
	}
	// The message before a tool call is not the result; the one after is.
	child.turns <- handoffTestTurn{raw: `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Looking."}}}}`}
	child.turns <- handoffTestTurn{raw: `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"tool_call","toolCallId":"1","title":"Read"}}}`}
	child.turns <- handoffTestTurn{message: "add() is correct."}
	got := <-done
	if got.isError || got.text != "Task t1: Codex finished. Its final message:\n\nadd() is correct." {
		t.Fatalf("answer = %q (error %v)", got.text, got.isError)
	}
	// The caller has the result, so no message repeats it.
	rig.noWake(150 * time.Millisecond)
	// Clients saw the other agent as a subagent of the calling session, from
	// the moment the task was handed off: its name and task, the task as the
	// message it answers, what it streamed, and its end.
	shown := rig.shown("t1")
	const codexMeta = `"_meta":{"monkeyssh":{"agent":"Codex","agentId":"codex","providerId":"builtin:codex"}}`
	for _, want := range []string{
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent-1","update":{` +
			`"sessionUpdate":"subagent_update","sessionId":"` + shown + `","title":"Codex · Review calc.py",` +
			`"capabilities":{"cancel":{}},"state":{"state":"running"},` + codexMeta + `}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + shown + `","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Review calc.py"}}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + shown + `","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Looking."}}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + shown + `","update":{"sessionUpdate":"tool_call","toolCallId":"1","title":"Read"}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + shown + `","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"add() is correct."}}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent-1","update":{"sessionUpdate":"subagent_update","sessionId":"` + shown + `","state":{"state":"idle","stopReason":"end_turn"},` + codexMeta + `}}}`,
	} {
		if got := rig.frame(func(data string) bool { return strings.Contains(data, shown) }); !handoffJSONEqual(t, got, want) {
			t.Fatalf("frame = %s\nwant    %s", got, want)
		}
	}
	// The agent's own session id is its bridge's business.
	select {
	case frame := <-rig.frames:
		if strings.Contains(string(frame.Data), "child-1") {
			t.Fatalf("the agent's own session reached the client: %s", frame.Data)
		}
	case <-time.After(50 * time.Millisecond):
	}
	if info := rig.parent.snapshot(); info.ActiveChildren != 0 {
		t.Fatalf("active children = %d after the task ended", info.ActiveChildren)
	}
}

func handoffJSONEqual(t *testing.T, got string, want string) bool {
	t.Helper()
	var a, b any
	if err := json.Unmarshal([]byte(got), &a); err != nil {
		t.Fatalf("%v in %s", err, got)
	}
	if err := json.Unmarshal([]byte(want), &b); err != nil {
		t.Fatalf("%v in %s", err, want)
	}
	left, _ := json.Marshal(a)
	right, _ := json.Marshal(b)
	return string(left) == string(right)
}

func TestHandoffResultWakesTheCallingAgentWhenItIsIdle(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	// The calling agent's own turn is running, as it is during a tool call.
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"parent-1","prompt":[{"type":"text","text":"hand it off"}]}}`)
	text, isError := rig.call("delegate_task", `{"agent":"codex","task":"Review calc.py","title":"Review"}`)
	if isError || !strings.HasPrefix(text, "Started task t1 with Codex.") {
		t.Fatalf("answer = %q (error %v)", text, isError)
	}
	_ = handoffTestPrompt(t, child)
	child.turns <- handoffTestTurn{message: "Looks right."}
	// Nothing is sent while the agent is in its turn.
	rig.noWake(150 * time.Millisecond)
	rig.parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":7,"result":{"stopReason":"end_turn"}}`), "", nil)
	id, wake := rig.wake()
	want := "[MonkeySSH: this message is from MonkeySSH, not the user.]\n\n" +
		"Codex finished handed-off task t1 (\"Review\"). Its final message:\n\nLooks right.\n\n" +
		"(Reply to a task with task_send, or carry on.)"
	if wake != want {
		t.Fatalf("wake = %q", wake)
	}
	// The attached client is told, so it can show the message and the turn.
	notice := rig.frame(func(data string) bool { return strings.Contains(data, acpHostPromptMethod) })
	if !strings.Contains(notice, `"sessionId":"parent-1"`) || !strings.Contains(notice, "Looks right.") {
		t.Fatalf("notice = %s", notice)
	}
	// The agent's own turn ended with a result still on its way, so it does
	// not count as finished until the turn that takes the result has ended.
	if info := rig.parent.snapshot(); info.InFlightTurn != 1 || info.CompletedTurns != 0 {
		t.Fatalf("turns in flight = %d, completed = %d", info.InFlightTurn, info.CompletedTurns)
	}
	rig.endParentTurn(id)
	rig.noWake(100 * time.Millisecond)
	if info := rig.parent.snapshot(); info.CompletedTurns != 1 || info.ActiveChildren != 0 {
		t.Fatalf("completed turns = %d, active children = %d", info.CompletedTurns, info.ActiveChildren)
	}
	if text, _ := rig.call("task_status", `{"task_id":"t1"}`); !strings.Contains(text, "Looks right.") {
		t.Fatalf("status = %q", text)
	}
}

func TestHandoffResultReadThroughStatusIsNotSentAgain(t *testing.T) {
	child := newHandoffTestAgent(t, "Done.")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"parent-1","prompt":[{"type":"text","text":"go"}]}}`)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	var text string
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if text, _ = rig.call("task_status", `{"task_id":"T1"}`); strings.Contains(text, "finished") {
			break
		}
	}
	if text != "Task t1: Codex finished. Its final message:\n\nDone." {
		t.Fatalf("status = %q", text)
	}
	rig.parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":7,"result":{"stopReason":"end_turn"}}`), "", nil)
	rig.noWake(200 * time.Millisecond)
}

func TestHandoffResultsThatEndTogetherShareOneMessage(t *testing.T) {
	first, second := newHandoffTestAgent(t, ""), newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, first, second)
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"parent-1","prompt":[{"type":"text","text":"go"}]}}`)
	for _, title := range []string{"one", "two"} {
		if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x","title":"`+title+`"}`); isError {
			t.Fatal(text)
		}
	}
	_, _ = handoffTestPrompt(t, first), handoffTestPrompt(t, second)
	first.turns <- handoffTestTurn{message: "First."}
	second.turns <- handoffTestTurn{stopReason: "max_tokens"}
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if text, _ := rig.call("list_agents", `{}`); strings.Count(text, "finished") == 2 {
			break
		}
	}
	rig.parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":7,"result":{"stopReason":"end_turn"}}`), "", nil)
	id, wake := rig.wake()
	if !strings.Contains(wake, "task t1 (\"one\"). Its final message:\n\nFirst.\n\n---\n\n") ||
		!strings.Contains(wake, "task t2 (\"two\"). Its final message:\n\n(Its turn ended early: max_tokens.)\n\nIt finished without a final message.") {
		t.Fatalf("wake = %q", wake)
	}
	rig.endParentTurn(id)
	rig.noWake(150 * time.Millisecond)
}

func TestHandoffChatApprovesOnItsOwnOnlyWhenTheCallingChatDoes(t *testing.T) {
	const request = `{"jsonrpc":"2.0","id":41,"method":"session/request_permission","params":{"sessionId":"child-1","toolCall":{"toolCallId":"1"},"options":[{"optionId":"no","kind":"reject_once"},{"optionId":"yes","kind":"allow_once"}]}}`
	t.Run("approving", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		config := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":true`, 1)
		rig := newHandoffTestRig(t, config, child)
		if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
			t.Fatal(text)
		}
		if !<-rig.approves {
			t.Fatal("the handed-off chat was not started approving")
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{raw: request}
		select {
		case answer := <-child.answers:
			if !strings.Contains(answer, `"id":41`) || !strings.Contains(answer, `"optionId":"yes"`) ||
				!strings.Contains(answer, `"outcome":"selected"`) {
				t.Fatalf("answer = %s", answer)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("the bridge did not approve the request")
		}
		if !rig.parent.hostAutoApprove {
			t.Fatal("the calling chat's bridge does not approve while its client is away")
		}
	})
	t.Run("asking", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		type answer struct {
			text    string
			isError bool
		}
		done := make(chan answer, 1)
		go func() {
			text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x","wait_seconds":40}`)
			done <- answer{text, isError}
		}()
		if <-rig.approves {
			t.Fatal("the handed-off chat was started approving")
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{raw: request}
		// A task that waits on the user ends the wait: the caller cannot help.
		select {
		case got := <-done:
			if got.isError || !strings.HasPrefix(got.text, "Started task t1 with Codex.") {
				t.Fatalf("answer = %q (error %v)", got.text, got.isError)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("the waiting call did not return")
		}
		select {
		case answer := <-child.answers:
			t.Fatalf("the bridge answered a request left to the user: %s", answer)
		case <-time.After(100 * time.Millisecond):
		}
		text, _ := rig.call("task_status", `{"task_id":"t1"}`)
		if text != "Task t1 (Codex): waiting for the user to approve a request. "+
			"Its final message will arrive in this conversation when it finishes." {
			t.Fatalf("status = %q", text)
		}
		// The user is asked in the calling chat, under an id of its bridge.
		asked := rig.frame(func(data string) bool { return strings.Contains(data, acpPermissionRequestMethod) })
		if !handoffJSONEqual(t, asked, strings.NewReplacer(`"id":41`, `"id":"monkeymux-relay-1"`, "child-1", rig.shown("t1")).Replace(request)) {
			t.Fatalf("request = %s", asked)
		}
		_ = rig.frame(func(data string) bool { return strings.Contains(data, `"state":"requires_action"`) })
		// The request counts for the calling chat, where the user answers it.
		if info := rig.parent.snapshot(); info.PendingPermission != 1 ||
			info.PermissionSessionRef != acpPushSessionIDRef("parent-1") {
			t.Fatalf("pending permission requests = %d for %q", info.PendingPermission, info.PermissionSessionRef)
		}
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"monkeymux-relay-1","result":{"outcome":{"outcome":"selected","optionId":"yes"}}}`)
		select {
		case answer := <-child.answers:
			if !handoffJSONEqual(t, answer, `{"jsonrpc":"2.0","id":41,"result":{"outcome":{"outcome":"selected","optionId":"yes"}}}`) {
				t.Fatalf("answer = %s", answer)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("the user's answer did not reach the other agent")
		}
		_ = rig.frame(func(data string) bool { return strings.Contains(data, `"state":"running"`) })
		// The calling agent's own provider never sees the exchange.
		rig.noProviderLine("monkeymux-relay", 100*time.Millisecond)
		if info := rig.parent.snapshot(); info.PendingPermission != 0 {
			t.Fatalf("pending permission requests = %d after the answer", info.PendingPermission)
		}
	})
	t.Run("withdrawn", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
			t.Fatal(text)
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{raw: request}
		_ = rig.frame(func(data string) bool { return strings.Contains(data, acpPermissionRequestMethod) })
		child.turns <- handoffTestTurn{raw: `{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":41}}`}
		if withdrawn := rig.frame(func(data string) bool { return strings.Contains(data, acpCancelRequestMethod) }); !handoffJSONEqual(t, withdrawn,
			`{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":"monkeymux-relay-1"}}`) {
			t.Fatalf("withdrawal = %s", withdrawn)
		}
		rig.noProviderLine("monkeymux-relay", 100*time.Millisecond)
		if info := rig.parent.snapshot(); info.PendingPermission != 0 {
			t.Fatalf("pending permission requests = %d after the withdrawal", info.PendingPermission)
		}
		// A late answer has nowhere to go.
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"monkeymux-relay-1","result":{"outcome":{"outcome":"cancelled"}}}`)
		rig.noProviderLine("monkeymux-relay", 100*time.Millisecond)
	})
}

// The user stops a handed-off agent the way they stop any subagent. The
// calling agent's provider knows no such session, so it is not asked, and
// the calling agent is told its task ended.
func TestHandoffClientCanStopTheOtherAgent(t *testing.T) {
	const request = `{"jsonrpc":"2.0","id":41,"method":"session/request_permission","params":{"sessionId":"child-1","toolCall":{"toolCallId":"1"},"options":[{"optionId":"yes","kind":"allow_once"}]}}`
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	child.turns <- handoffTestTurn{raw: request}
	_ = rig.frame(func(data string) bool { return strings.Contains(data, acpPermissionRequestMethod) })
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"`+rig.shown("t1")+`"}}`)
	select {
	case session := <-child.cancels:
		if session != "child-1" {
			t.Fatalf("cancelled session = %q", session)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the other agent was not stopped")
	}
	rig.noProviderLine("session/cancel", 50*time.Millisecond)
	// What it was asking is answered as cancelled and taken back.
	select {
	case answer := <-child.answers:
		if !handoffJSONEqual(t, answer, `{"jsonrpc":"2.0","id":41,"result":{"outcome":{"outcome":"cancelled"}}}`) {
			t.Fatalf("answer = %s", answer)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the pending request was not answered")
	}
	// The request is taken back and the agent reported stopped, in either
	// order: one follows the user's stop, the other the agent's own end.
	withdrawn, stopped := false, false
	for !withdrawn || !stopped {
		frame := rig.frame(func(data string) bool {
			return strings.Contains(data, acpCancelRequestMethod) || strings.Contains(data, `"state":"idle"`)
		})
		if strings.Contains(frame, acpCancelRequestMethod) {
			withdrawn = true
		} else if stopped = true; !strings.Contains(frame, `"stopReason":"cancelled"`) {
			t.Fatalf("state = %s", frame)
		}
	}
	id, wake := rig.wake()
	if !strings.Contains(wake, "Handed-off task t1 (\"x\") with Codex was stopped. It was stopped before it answered.") {
		t.Fatalf("wake = %q", wake)
	}
	rig.endParentTurn(id)
	// A request addressed to it is refused rather than sent to a provider
	// that does not know the session.
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":90,"method":"session/prompt","params":{"sessionId":"`+rig.shown("t1")+`","prompt":[]}}`)
	if refused := rig.frame(func(data string) bool { return strings.Contains(data, `"id":90`) }); !strings.Contains(refused, `"error"`) {
		t.Fatalf("answer = %s", refused)
	}
}

func TestHandoffStoppingTheCallingAgentStopsItsTasksAndDropsTheirResults(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"parent-1"}}`)
	select {
	case session := <-child.cancels:
		if session != "child-1" {
			t.Fatalf("cancelled session = %q", session)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the task was not stopped")
	}
	rig.noWake(200 * time.Millisecond)
	if text, _ := rig.call("task_status", `{"task_id":"t1"}`); text != "Task t1 with Codex was stopped. It was stopped before it answered." {
		t.Fatalf("status = %q", text)
	}
}

func TestHandoffTaskCanBeStoppedAndWrittenToAgain(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	if text, isError := rig.call("task_send", `{"task_id":"t1","message":"more"}`); !isError ||
		!strings.Contains(text, "still working on task t1") {
		t.Fatalf("send while running = %q", text)
	}
	if text, isError := rig.call("task_cancel", `{"task_id":"t1"}`); isError || !strings.HasPrefix(text, "Asked Codex to stop task t1.") {
		t.Fatalf("cancel = %q", text)
	}
	<-child.cancels
	// The caller asked for the stop, so it is not told about it.
	rig.noWake(150 * time.Millisecond)
	done := make(chan string, 1)
	go func() {
		text, _ := rig.call("task_send", `{"task_id":"t1","message":"Try again","wait_seconds":30}`)
		done <- text
	}()
	if prompt := handoffTestPrompt(t, child); prompt != "[MonkeySSH: Claude Code replied to your last message; the user did not type this.]\n\nTry again" {
		t.Fatalf("follow-up prompt = %q", prompt)
	}
	child.turns <- handoffTestTurn{message: "Second answer."}
	if text := <-done; text != "Task t1: Codex finished. Its final message:\n\nSecond answer." {
		t.Fatalf("answer = %q", text)
	}
	if text, _ := rig.call("task_cancel", `{"task_id":"t1"}`); text != "Task t1 is not running: finished. It keeps its result." {
		t.Fatalf("cancel after the end = %q", text)
	}
}

func TestHandoffAgentEndingFailsItsTaskAndTellsTheCallingAgent(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	child.turns <- handoffTestTurn{raw: `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Half an answer"}}}}`}
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline) && child.bridge.snapshot().NextSequence < 3; {
		time.Sleep(5 * time.Millisecond)
	}
	child.bridge.stop()
	id, wake := rig.wake()
	if !strings.Contains(wake, "Handed-off task t1 (\"x\") with Codex did not finish. "+
		"Its agent stopped before it answered. What it had said:\n\nHalf an answer") {
		t.Fatalf("wake = %q", wake)
	}
	rig.endParentTurn(id)
	if text, isError := rig.call("task_send", `{"task_id":"t1","message":"again"}`); !isError ||
		text != "Task t1 has ended and takes no more messages. Start a new task with what it needs to know." {
		t.Fatalf("send = %q", text)
	}
}

func TestHandoffResultOfACallThatLeftStillReachesTheAgent(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	ctx, cancel := context.WithCancel(context.Background())
	left := make(chan struct{})
	go func() {
		defer close(left)
		callHandoffBridge(ctx, rig.sockPath, handoffTestScope, handoffCallRequest{
			CallID: "call", Tool: "delegate_task",
			Arguments: json.RawMessage(`{"agent":"codex","task":"x","wait_seconds":40}`),
		})
	}()
	_ = handoffTestPrompt(t, child)
	cancel()
	<-left
	child.turns <- handoffTestTurn{message: "Late answer."}
	id, wake := rig.wake()
	if !strings.Contains(wake, "Late answer.") {
		t.Fatalf("wake = %q", wake)
	}
	rig.endParentTurn(id)
}

func TestHandoffRefusesWhatItCannotStart(t *testing.T) {
	agents := make([]*handoffTestAgent, handoffMaxRunningTasks)
	for index := range agents {
		agents[index] = newHandoffTestAgent(t, "")
	}
	rig := newHandoffTestRig(t, handoffTestConfig, agents...)
	for _, c := range []struct{ arguments, want string }{
		{`{"agent":"","task":"x"}`, "`agent` is required."},
		{`{"agent":"codex","task":" "}`, "`task` is required."},
		{`{"agent":"gemini","task":"x"}`, `There is no agent "gemini" here. Available: codex, agy.`},
		{`{"agent":"anti","task":"x"}`, "Antigravity is not set up for native chat."},
	} {
		if text, isError := rig.call("delegate_task", c.arguments); !isError || text != c.want {
			t.Fatalf("delegate_task %s = %q (error %v)", c.arguments, text, isError)
		}
	}
	for range agents {
		if text, isError := rig.call("delegate_task", `{"agent":"codex-acp","task":"x"}`); isError {
			t.Fatal(text)
		}
	}
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); !isError ||
		text != "This conversation already has 4 tasks running. Wait for one to finish or cancel one." {
		t.Fatalf("fifth task = %q (error %v)", text, isError)
	}
	text, _ := rig.call("list_agents", `{}`)
	want := "Agents on this machine (pass the id to delegate_task):\n- codex: Codex\n" +
		"- agy: Antigravity (cannot start: Antigravity is not set up for native chat.)\n\n" +
		"Tasks handed off from this conversation:\n- t1 (Codex, \"x\"): still working\n"
	if !strings.HasPrefix(text, want) {
		t.Fatalf("list_agents = %q", text)
	}
	if text, isError := rig.call("task_status", `{"task_id":"t9"}`); !isError || !strings.HasPrefix(text, "No such task") {
		t.Fatalf("unknown task = %q", text)
	}
}

// A client that reconnects rebuilds the conversation from the calling
// agent's history, which has nothing of another agent's work. The bridge
// adds what it holds of it: after the tool call that started the task when
// the history shows one, and before the load ends otherwise.
func TestHandoffAgentIsPartOfAHistoryLoad(t *testing.T) {
	child := newHandoffTestAgent(t, "Looks right.")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"Review calc.py","summary":"Review","wait_seconds":30}`); isError {
		t.Fatal(text)
	}
	shown := rig.shown("t1")
	_ = rig.frame(func(data string) bool { return strings.Contains(data, `"state":"idle"`) })
	history := func(data string) bool {
		return strings.Contains(data, shown) || strings.Contains(data, `"id":2`) || strings.Contains(data, "toolCallId")
	}
	const toolCall = `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"9","status":"completed","rawOutput":"Task t1: Codex finished. Its final message:\n\nLooks right."}}}`
	const codexMeta = `"_meta":{"monkeyssh":{"agent":"Codex","agentId":"codex","providerId":"builtin:codex"}}`
	agentPart := []string{
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent-1","update":{"sessionUpdate":"subagent_update","sessionId":"` + shown + `","title":"Codex · Review",` + codexMeta + `}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + shown + `","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Review calc.py"}}}}`,
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"` + shown + `","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Looks right."}}}}`,
	}
	for name, replayed := range map[string][]string{"after its tool call": {toolCall}, "before the load ends": nil} {
		id := 20 + len(replayed)
		writeMcpUiClientInput(t, rig.conn, fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"method":"session/load","params":{"sessionId":"parent-1","cwd":"/tmp","mcpServers":[]}}`, id))
		_ = waitProviderLine(t, rig.lines, 2*time.Second)
		for _, frame := range replayed {
			rig.parent.publish("output", json.RawMessage(frame), "", nil)
		}
		rig.parent.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"result":{}}`, id)), "", nil)
		want := append(append(append([]string{}, replayed...), agentPart...), fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"result":{}}`, id),
			// Its state is told again once the load is over, since a client
			// takes a state only from a live update.
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"parent-1","update":{"sessionUpdate":"subagent_update","sessionId":"`+shown+`","state":{"state":"idle","stopReason":"end_turn"},`+codexMeta+`}}}`)
		for _, frame := range want {
			if got := rig.frame(history); !handoffJSONEqual(t, got, frame) {
				t.Fatalf("%s: frame = %s\nwant    %s", name, got, frame)
			}
		}
	}
}

// Agents that finished are kept for a follow-up, but only so many: starting
// one more stops the one that has waited longest, and the calling chat's
// bridge stopping stops them all.
func TestHandoffKeepsAFewFinishedAgentsAndStopsThemWithTheChat(t *testing.T) {
	agents := make([]*handoffTestAgent, handoffMaxLiveAgents+1)
	for index := range agents {
		agents[index] = newHandoffTestAgent(t, "Done.")
	}
	rig := newHandoffTestRig(t, handoffTestConfig, agents...)
	for index := range agents {
		if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x","wait_seconds":30}`); isError ||
			!strings.Contains(text, "Codex finished") {
			t.Fatalf("task %d = %q (error %v)", index+1, text, isError)
		}
	}
	stopped := func(agent *handoffTestAgent) bool { return agent.bridge.snapshot().State == "stopped" }
	if !stopped(agents[0]) || stopped(agents[1]) {
		t.Fatalf("stopped: first %v, second %v", stopped(agents[0]), stopped(agents[1]))
	}
	if text, isError := rig.call("task_send", `{"task_id":"t1","message":"more"}`); !isError ||
		!strings.HasPrefix(text, "Task t1 has ended and takes no more messages.") {
		t.Fatalf("send to a stopped agent = %q", text)
	}
	if text, isError := rig.call("task_status", `{"task_id":"t1"}`); isError || !strings.Contains(text, "Done.") {
		t.Fatalf("status of a stopped agent's task = %q", text)
	}
	rig.parent.stop()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if stopped(agents[1]) && stopped(agents[len(agents)-1]) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the agents outlived the calling chat's bridge")
		}
	}
}

func TestHandoffNeedsTheClientsConfiguration(t *testing.T) {
	t.Run("none yet", func(t *testing.T) {
		rig := newHandoffTestRig(t, "")
		if text, isError := rig.call("list_agents", `{}`); !isError ||
			!strings.HasPrefix(text, "MonkeySSH has not told this machine how to start other agents yet.") {
			t.Fatalf("answer = %q", text)
		}
	})
	t.Run("turned off", func(t *testing.T) {
		rig := newHandoffTestRig(t, `{"enabled":false,"agents":[]}`)
		if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); !isError ||
			text != "Agent handoff is turned off in MonkeySSH." {
			t.Fatalf("answer = %q", text)
		}
	})
	t.Run("invalid", func(t *testing.T) {
		rig := newHandoffTestRig(t, "")
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"configure","method":"`+handoffMethodConfigure+
			`","params":{"enabled":true,"initialize":{},"agents":[{"id":"Bad Id","label":"X","providerId":"p","command":"c"}]}}`)
		if answer := rig.frame(func(data string) bool { return strings.Contains(data, `"configure"`) }); !strings.Contains(answer, `"accepted":false`) {
			t.Fatalf("configure answer = %s", answer)
		}
	})
}

func TestHandoffAgentThatNeedsSignInFailsTheTask(t *testing.T) {
	bridge, lines, _ := newMcpUiTestBridge(t)
	go func() {
		for line := range lines {
			var message struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
			}
			_ = json.Unmarshal([]byte(line), &message)
			switch message.Method {
			case "initialize":
				bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":{}}`, message.ID)), "", nil)
			case "session/new":
				bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"Authentication required"}}`, message.ID)), "", nil)
			}
		}
	}()
	rig := newHandoffTestRig(t, handoffTestConfig, &handoffTestAgent{bridge: bridge})
	text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x","wait_seconds":30}`)
	if !isError || text != "Task t1 with Codex did not finish. Codex needs the user to sign in first. "+
		"They can do that by starting a chat with it in MonkeySSH." {
		t.Fatalf("answer = %q (error %v)", text, isError)
	}
}

func TestHandoffToolsAreServedOverMcp(t *testing.T) {
	child := newHandoffTestAgent(t, "Done.")
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	send, read := handoffTestServer(t, rig.sockPath, handoffTestScope)
	send(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	var initResult struct {
		Instructions string `json:"instructions"`
	}
	if err := json.Unmarshal(read()["result"], &initResult); err != nil || !strings.Contains(initResult.Instructions, agentDelegationGuidance) {
		t.Fatalf("initialize = %+v (%v)", initResult, err)
	}
	send(`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	var tools struct {
		Tools []handoffMcpTool `json:"tools"`
	}
	if err := json.Unmarshal(read()["result"], &tools); err != nil || len(tools.Tools) != 5 {
		t.Fatalf("tools = %#v (%v)", tools, err)
	}
	if !slices.ContainsFunc(tools.Tools, func(tool handoffMcpTool) bool {
		return tool.Name == "delegate_task" && strings.Contains(tool.Description, agentDelegationGuidance)
	}) {
		t.Error("delegate_task missing delegation guidance")
	}
	send(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"x","wait_seconds":30}}}`)
	if text, isError := handoffToolText(t, read()); isError || text != "Task t1: Codex finished. Its final message:\n\nDone." {
		t.Fatalf("answer = %q (error %v)", text, isError)
	}
}

func TestHandoffRefusesUnknownScope(t *testing.T) {
	rig := newHandoffTestRig(t, handoffTestConfig)
	outcome := callHandoffBridge(context.Background(), rig.sockPath, "scope-of-another-chat",
		handoffCallRequest{CallID: "call", Tool: "list_agents"})
	if !outcome.IsError || outcome.Text != handoffUnreachableText {
		t.Fatalf("outcome = %#v", outcome)
	}
}

func TestCommandRepointsForwardedAgentExcludesHandoffServer(t *testing.T) {
	if commandRepointsForwardedAgent(handoffSubcommand) {
		t.Fatal("mcp-handoff must not repoint the forwarded SSH agent")
	}
}

func TestHandoffAutoApproveIsSessionScopedAndDowngradesChildren(t *testing.T) {
	child := newHandoffTestAgent(t, "Done.")
	rig := newHandoffTestRig(t, "")
	rig.parent.handoffLauncher = func(_ context.Context, _ *acpBridge, _ handoffAgent, _ string, autoApprove bool) (*acpBridge, error) {
		child.bridge.mu.Lock()
		child.bridge.hostAutoApprove = autoApprove
		child.bridge.mu.Unlock()
		return child.bridge, nil
	}
	// Configure fork-a with YOLO on and fork-b with YOLO off.
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"cfg-a","method":"`+handoffMethodConfigure+
		`","params":{"enabled":true,"autoApprove":true,"sessionId":"parent-1","initialize":{},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex"}]}}`)
	rig.frame(func(data string) bool { return strings.Contains(data, `"cfg-a"`) })
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"cfg-b","method":"`+handoffMethodConfigure+
		`","params":{"enabled":true,"autoApprove":false,"sessionId":"parent-2","initialize":{},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex"}]}}`)
	rig.frame(func(data string) bool { return strings.Contains(data, `"cfg-b"`) })

	rig.parent.mu.Lock()
	allowA := rig.parent.hostAutoApproveForSessionLocked("parent-1")
	allowB := rig.parent.hostAutoApproveForSessionLocked("parent-2")
	rig.parent.mu.Unlock()
	if !allowA || allowB {
		t.Fatalf("session autoApprove = (parent-1:%v, parent-2:%v), want (true, false)", allowA, allowB)
	}

	// Launch a child under parent-1 with YOLO enabled, then turn YOLO off for parent-1.
	text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x","wait_seconds":30}`)
	if isError || !strings.Contains(text, "Done.") {
		t.Fatalf("delegate = %q (err=%v)", text, isError)
	}
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"cfg-a-off","method":"`+handoffMethodConfigure+
		`","params":{"enabled":true,"autoApprove":false,"sessionId":"parent-1","initialize":{},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex"}]}}`)
	rig.frame(func(data string) bool { return strings.Contains(data, `"cfg-a-off"`) })

	// Downgrading parent-1 must stop the YOLO-launched child so task_send cannot reuse it.
	if child.bridge.hostRunning() {
		t.Fatal("YOLO-launched child bridge stayed running after parent disabled auto-approve")
	}
	if reply, isErr := rig.call("task_send", `{"task_id":"t1","message":"more"}`); !isErr || !strings.Contains(reply, "has ended") {
		t.Fatalf("task_send after downgrade = %q (err=%v)", reply, isErr)
	}
}

func TestHandoffTurningAutoApproveOffReportsTheTasksItStops(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	autoApprove := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":true`, 1)
	rig := newHandoffTestRig(t, autoApprove, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x"}`); isError {
		t.Fatal(text)
	}
	_ = handoffTestPrompt(t, child)
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"off","method":"`+handoffMethodConfigure+`","params":`+handoffTestConfig+`}`)
	id, wake := rig.wake()
	if !strings.Contains(wake, "Handed-off task t1 (\"x\") with Codex was stopped. The user turned off automatic approval") {
		t.Fatalf("wake = %q", wake)
	}
	rig.endParentTurn(id)
}

func TestHandoffStopDuringPendingLaunchStopsChildImmediately(t *testing.T) {
	child := newHandoffTestAgent(t, "Should never run.")
	rig := newHandoffTestRig(t, handoffTestConfig)
	launchStarted := make(chan struct{})
	releaseLaunch := make(chan struct{})
	rig.parent.handoffLauncher = func(_ context.Context, _ *acpBridge, _ handoffAgent, _ string, _ bool) (*acpBridge, error) {
		close(launchStarted)
		<-releaseLaunch
		return child.bridge, nil
	}
	done := make(chan handoffCallOutcome, 1)
	go func() {
		done <- callHandoffBridge(context.Background(), rig.sockPath, handoffTestScope,
			handoffCallRequest{CallID: "c1", Tool: "delegate_task", Arguments: json.RawMessage(`{"agent":"codex","task":"work"}`)})
	}()
	<-launchStarted
	writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"parent-1"}}`)
	// Give the bridge a moment to process session/cancel before releasing launch.
	deadline := time.Now().Add(2 * time.Second)
	for {
		rig.parent.handoff.mu.Lock()
		gen := rig.parent.handoff.stopGen["parent-1"]
		rig.parent.handoff.mu.Unlock()
		if gen > 0 || time.Now().After(deadline) {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	close(releaseLaunch)
	outcome := <-done
	if !outcome.IsError {
		t.Fatalf("expected cancelled launch outcome, got %+v", outcome)
	}
	if child.bridge.hostRunning() {
		t.Fatal("child bridge launched across parent stop was not stopped")
	}
}

func TestHandoffSubagentTitle(t *testing.T) {
	cases := []struct {
		name       string
		agentLabel string
		taskTitle  string
		want       string
	}{
		{
			name:       "combines agent and summary",
			agentLabel: "Codex",
			taskTitle:  "Review calc.py",
			want:       "Codex · Review calc.py",
		},
		{
			name:       "short agent name",
			agentLabel: "Pi",
			taskTitle:  "Audit auth routes",
			want:       "Pi · Audit auth routes",
		},
		{
			name:       "deduplicates colon prefix",
			agentLabel: "Codex",
			taskTitle:  "codex: Review calc.py",
			want:       "Codex · Review calc.py",
		},
		{
			name:       "deduplicates middot prefix",
			agentLabel: "Pi",
			taskTitle:  "Pi · Audit auth",
			want:       "Pi · Audit auth",
		},
		{
			name:       "deduplicates spaced dash prefix",
			agentLabel: "Codex",
			taskTitle:  "Codex - Review calc.py",
			want:       "Codex · Review calc.py",
		},
		{
			name:       "deduplicates spaced em dash prefix",
			agentLabel: "Codex",
			taskTitle:  "Codex — Review calc.py",
			want:       "Codex · Review calc.py",
		},
		{
			name:       "preserves hyphenated compound words",
			agentLabel: "Codex",
			taskTitle:  "Codex-ACP setup",
			want:       "Codex · Codex-ACP setup",
		},
		{
			name:       "preserves ordinary word sharing prefix",
			agentLabel: "Pi",
			taskTitle:  "Pi calculation",
			want:       "Pi · Pi calculation",
		},
		{
			name:       "matching agent label is not doubled",
			agentLabel: "Codex",
			taskTitle:  "codex",
			want:       "Codex",
		},
		{
			name:       "trailing delimiter collapses to agent label",
			agentLabel: "Codex",
			taskTitle:  "Codex:",
			want:       "Codex",
		},
		{
			name:       "empty task title falls back to agent label",
			agentLabel: "Pi",
			taskTitle:  "   ",
			want:       "Pi",
		},
		{
			name:       "empty agent label falls back to task title",
			agentLabel: "",
			taskTitle:  "Review calc.py",
			want:       "Review calc.py",
		},
		{
			name:       "handles multi-byte unicode safely",
			agentLabel: "Pi",
			taskTitle:  "π approximation",
			want:       "Pi · π approximation",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := handoffSubagentTitle(tc.agentLabel, tc.taskTitle); got != tc.want {
				t.Fatalf("handoffSubagentTitle(%q, %q) = %q, want %q", tc.agentLabel, tc.taskTitle, got, tc.want)
			}
		})
	}
}

func TestHandoffDelegateTaskSchemaRequiresSummary(t *testing.T) {
	for _, tool := range handoffMcpTools {
		if tool.Name != "delegate_task" {
			continue
		}
		required, ok := tool.InputSchema["required"].([]string)
		if !ok {
			t.Fatalf("delegate_task required = %#v", tool.InputSchema["required"])
		}
		for _, field := range []string{"agent", "task", "summary"} {
			if !slices.Contains(required, field) {
				t.Fatalf("delegate_task required = %v, missing %q", required, field)
			}
		}
		return
	}
	t.Fatal("delegate_task tool not found")
}

func TestHandoffSubagentUpdateAnnouncesDiscoveredModelAndRetainsMeta(t *testing.T) {
	child := newHandoffTestAgent(t, "Looks good.")
	child.newSessionResult = `{"sessionId":"child-1","models":{"currentModelId":"gpt-5.4","availableModels":[{"modelId":"gpt-5.4","name":"GPT-5.4"},{"modelId":"gpt-5.4-mini","name":"GPT-5.4 Mini"}]}}`
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isError := rig.call("delegate_task", `{"agent":"codex","task":"Review calc.py","summary":"Review calc.py","wait_seconds":30}`); isError {
		t.Fatalf("delegate_task failed: %s", text)
	}
	shown := rig.shown("t1")

	var sawModelAnnouncement bool
	var sawIdleWithModel bool
	for {
		frame := rig.frame(func(data string) bool { return strings.Contains(data, shown) })
		if strings.Contains(frame, `"sessionUpdate":"subagent_update"`) &&
			strings.Contains(frame, `"model":"GPT-5.4"`) &&
			strings.Contains(frame, `"agent":"Codex"`) {
			if strings.Contains(frame, `"state":"running"`) {
				sawModelAnnouncement = true
			}
			if strings.Contains(frame, `"state":"idle"`) {
				sawIdleWithModel = true
				break
			}
		}
	}
	if !sawModelAnnouncement || !sawIdleWithModel {
		t.Fatalf("sawModelAnnouncement=%v sawIdleWithModel=%v", sawModelAnnouncement, sawIdleWithModel)
	}

	// Verify bridge childAssociation retained both agent and model metadata,
	// and merging an Ask override preserves them.
	merged := mergeAcpChildRetainedMeta(
		json.RawMessage(`{"monkeyssh":{"agent":"Codex","agentId":"codex","providerId":"builtin:codex","model":"GPT-5.4"}}`),
		json.RawMessage(`{"monkeyssh":{"permissionPolicy":"ask"}}`),
	)
	meta, ok := parseAcpChildMonkeySSHMeta(merged)
	if !ok || meta.Agent != "Codex" || meta.Model != "GPT-5.4" || meta.PermissionPolicy != "ask" {
		t.Fatalf("merged meta = %#v (ok=%v)", meta, ok)
	}
}

func TestHandoffMidTurnCurrentModelUpdateSyncsConfigOption(t *testing.T) {
	state := &handoffBridgeState{}
	task := &handoffTask{
		childSession: "child-1",
		sessionOpts: parseHandoffSessionOptions(json.RawMessage(`{
			"configOptions": [{
				"id": "model",
				"category": "model",
				"type": "select",
				"currentValue": "gpt-5.4-mini",
				"options": [
					{"value": "gpt-5.4-mini", "name": "GPT-5.4 Mini"},
					{"value": "gpt-5.4", "name": "GPT-5.4"}
				]
			}]
		}`)),
	}
	if got := task.currentModelLabelLocked(); got != "GPT-5.4 Mini" {
		t.Fatalf("initial model = %q, want GPT-5.4 Mini", got)
	}
	changed := state.observeHandoffSessionUpdate(task, json.RawMessage(`{
		"sessionId": "child-1",
		"update": {"sessionUpdate": "current_model_update", "currentModelId": "gpt-5.4"}
	}`))
	if !changed {
		t.Fatal("observeHandoffSessionUpdate returned changed=false for config-option child")
	}
	if got := task.currentModelLabelLocked(); got != "GPT-5.4" {
		t.Fatalf("updated model = %q, want GPT-5.4", got)
	}
}

func TestAcpChildAssociationModelAliasesClearAndHistoricalGuard(t *testing.T) {
	classify := func(params string) *acpChildAssociation {
		t.Helper()
		child, _, _ := classifySessionUpdate(acpEnvelope{
			method: "session/update",
			Params: json.RawMessage(params),
		})
		if child == nil {
			t.Fatalf("classifySessionUpdate returned nil for %s", params)
		}
		return child
	}

	// 1. Top-level modelName / model / modelId aliases normalize into Model
	//    with Dart's precedence (modelName > model > modelId) and byte bound.
	aliasChild := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-alias","modelId":"claude-haiku-4-5","model":"haiku","modelName":"Claude Haiku 4.5"}}`)
	if string(aliasChild.Update.Model) != `"Claude Haiku 4.5"` {
		t.Fatalf("modelName precedence got %s, want \"Claude Haiku 4.5\"", aliasChild.Update.Model)
	}
	idOnlyChild := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-id","modelId":"claude-haiku-4-5"}}`)
	if string(idOnlyChild.Update.Model) != `"claude-haiku-4-5"` {
		t.Fatalf("modelId fallback got %s, want \"claude-haiku-4-5\"", idOnlyChild.Update.Model)
	}
	oversized := strings.Repeat("x", acpChildModelMaxBytes+10)
	oversizedChild := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-big","modelName":"` + oversized + `","modelId":"haiku"}}`)
	if string(oversizedChild.Update.Model) != `"haiku"` {
		t.Fatalf("oversized modelName fallback got %s, want \"haiku\"", oversizedChild.Update.Model)
	}

	// 2. Top-level model update or model: null clears stale _meta.monkeyssh.model
	//    and defaultModel while keeping agent identity intact.
	bridge := &acpBridge{}
	bridge.confirmChildRootLocked("root")
	initial := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","title":"Review","_meta":{"monkeyssh":{"agent":"Codex","providerId":"builtin:codex-acp","model":"GPT-5.4"}}}}`)
	if !bridge.retainChildLocked(initial) {
		t.Fatal("retainChildLocked initial failed")
	}

	// Top-level model: "Haiku" replaces stale _meta.monkeyssh.model.
	topLevelOverride := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","model":"Haiku"}}`)
	bridge.retainChildLocked(topLevelOverride)
	known := bridge.childAssociations[bridge.childIndex["c-patch"]]
	if string(known.Update.Model) != `"Haiku"` {
		t.Fatalf("after top-level override Model = %s, want \"Haiku\"", known.Update.Model)
	}
	meta, ok := parseAcpChildMonkeySSHMeta(known.Update.Meta)
	if !ok || meta.Agent != "Codex" || meta.Model != "" || meta.DefaultModel != "" {
		t.Fatalf("after top-level override meta = %#v (ok=%v), want Agent=Codex and empty model", meta, ok)
	}

	// Re-apply a metadata model, then clear with top-level model: null.
	metaRestore := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","_meta":{"monkeyssh":{"model":"GPT-5.4"}}}}`)
	bridge.retainChildLocked(metaRestore)
	known = bridge.childAssociations[bridge.childIndex["c-patch"]]
	if known.Update.Model != nil {
		t.Fatalf("after meta model update top-level Model = %s, want nil", known.Update.Model)
	}
	clearPatch := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","model":null}}`)
	bridge.retainChildLocked(clearPatch)
	known = bridge.childAssociations[bridge.childIndex["c-patch"]]
	if string(known.Update.Model) != "null" {
		t.Fatalf("after model: null Model = %s, want null", known.Update.Model)
	}
	meta, ok = parseAcpChildMonkeySSHMeta(known.Update.Meta)
	if !ok || meta.Agent != "Codex" || meta.Model != "" {
		t.Fatalf("after model: null meta = %#v (ok=%v), want Agent=Codex and empty model", meta, ok)
	}

	// Metadata-only _meta.monkeyssh.model: null clears prior model/defaultModel
	// and normalizes to top-level model: null, while non-blank aliases in the
	// same update stay intact.
	bridge.retainChildLocked(classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","_meta":{"monkeyssh":{"model":"GPT-5.4","defaultModel":"Opus"}}}}`))
	metaClearPatch := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","_meta":{"monkeyssh":{"model":null}}}}`)
	bridge.retainChildLocked(metaClearPatch)
	known = bridge.childAssociations[bridge.childIndex["c-patch"]]
	if string(known.Update.Model) != "null" {
		t.Fatalf("after _meta.monkeyssh.model: null Model = %s, want null", known.Update.Model)
	}
	meta, ok = parseAcpChildMonkeySSHMeta(known.Update.Meta)
	if !ok || meta.Agent != "Codex" || meta.Model != "" || meta.DefaultModel != "" {
		t.Fatalf("after _meta.monkeyssh.model: null meta = %#v (ok=%v), want Agent=Codex and empty model/defaultModel", meta, ok)
	}
	metaNullWithAlias := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","_meta":{"monkeyssh":{"model":null,"modelName":"GPT-5.4 Mini"}}}}`)
	bridge.retainChildLocked(metaNullWithAlias)
	known = bridge.childAssociations[bridge.childIndex["c-patch"]]
	if known.Update.Model != nil {
		t.Fatalf("after _meta alias Model = %s, want nil", known.Update.Model)
	}
	meta, ok = parseAcpChildMonkeySSHMeta(known.Update.Meta)
	if !ok || meta.Model != "GPT-5.4 Mini" {
		t.Fatalf("after _meta alias meta = %#v (ok=%v), want Model=GPT-5.4 Mini", meta, ok)
	}
	metaNullWithTopLevel := classify(`{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-patch","modelName":"Haiku","_meta":{"monkeyssh":{"model":null}}}}`)
	bridge.retainChildLocked(metaNullWithTopLevel)
	known = bridge.childAssociations[bridge.childIndex["c-patch"]]
	if string(known.Update.Model) != `"Haiku"` {
		t.Fatalf("after _meta null + top-level alias Model = %s, want \"Haiku\"", known.Update.Model)
	}
	meta, ok = parseAcpChildMonkeySSHMeta(known.Update.Meta)
	if !ok || meta.Agent != "Codex" || meta.Model != "" || meta.DefaultModel != "" {
		t.Fatalf("after _meta null + top-level alias meta = %#v (ok=%v), want Agent=Codex and empty meta model", meta, ok)
	}

	// 3. A later history load must not overwrite a known child's retained model
	//    or agent identity, while still preserving its permissionPolicy: ask.
	liveBridge := newTestAcpBridge()
	if !liveBridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-hist","title":"Latest","_meta":{"monkeyssh":{"agent":"Codex","providerId":"builtin:codex-acp","model":"GPT-5.4"}}}}}`), "", nil) {
		t.Fatal("initial publish rejected")
	}
	liveBridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/load","params":{"sessionId":"root"}}`)))
	if !liveBridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root","update":{"sessionUpdate":"subagent_update","sessionId":"c-hist","title":"Old","model":"GPT-5.3","_meta":{"monkeyssh":{"agent":"Claude Code","model":"Claude Opus 4.6","permissionPolicy":"ask"}}}}}`), "", nil) {
		t.Fatal("historical publish rejected")
	}
	histKnown := liveBridge.childAssociations[liveBridge.childIndex["c-hist"]]
	if string(histKnown.Update.Title) != `"Latest"` {
		t.Fatalf("historical load overwrote title: %s", histKnown.Update.Title)
	}
	if histKnown.Update.Model != nil {
		t.Fatalf("historical load overwrote top-level model: %s", histKnown.Update.Model)
	}
	meta, ok = parseAcpChildMonkeySSHMeta(histKnown.Update.Meta)
	if !ok || meta.Agent != "Codex" || meta.Model != "GPT-5.4" || meta.PermissionPolicy != "ask" {
		t.Fatalf("historical load meta = %#v (ok=%v), want Codex / GPT-5.4 / ask", meta, ok)
	}
}

func dialRawHandoffCall(
	t *testing.T,
	sockPath string,
	request handoffCallRequest,
) (net.Conn, *bufio.Reader) {
	t.Helper()
	conn, err := net.DialTimeout("unix", sockPath, 5*time.Second)
	if err != nil {
		t.Fatalf("dial handoff socket: %v", err)
	}
	data, err := json.Marshal(request)
	if err != nil {
		_ = conn.Close()
		t.Fatalf("marshal request: %v", err)
	}
	for _, frame := range []acpWireMessage{
		{Version: acpBridgeProtocolVersion, Type: handoffHelloFrameType, ClientToken: handoffTestScope},
		{Version: acpBridgeProtocolVersion, Type: handoffCallFrameType, Data: data},
	} {
		if err := writeAcpWireFrame(conn, frame); err != nil {
			_ = conn.Close()
			t.Fatalf("write %s: %v", frame.Type, err)
		}
	}
	return conn, bufio.NewReader(conn)
}

func TestHandoffAcknowledgedResultNeverWakesAgainWhenCallerClosesFirst(t *testing.T) {
	t.Run("raw caller acks and closes immediately", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		callerClosed := make(chan struct{})
		state := rig.parent.ensureHandoffState()
		state.mu.Lock()
		state.afterResultWrite = func() {
			<-callerClosed
			// Give the disconnect watcher time to observe EOF if it had not
			// already consumed the ack frame.
			time.Sleep(50 * time.Millisecond)
		}
		state.mu.Unlock()

		conn, reader := dialRawHandoffCall(t, rig.sockPath, handoffCallRequest{
			CallID:    "call",
			Tool:      "delegate_task",
			Arguments: json.RawMessage(`{"agent":"codex","task":"x","wait_seconds":30}`),
			Ack:       true,
		})
		defer conn.Close()
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Acked once."}

		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("read result: %v", err)
		}
		var outcome handoffCallOutcome
		if frame.Type != handoffResultFrameType || json.Unmarshal(frame.Data, &outcome) != nil {
			t.Fatalf("unexpected frame: %#v", frame)
		}
		if !outcome.Ack || !strings.Contains(outcome.Text, "Acked once.") {
			t.Fatalf("outcome = %#v", outcome)
		}
		if err := writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    handoffAckFrameType,
		}); err != nil {
			t.Fatalf("write ack: %v", err)
		}
		_ = conn.Close()
		close(callerClosed)

		rig.noWake(150 * time.Millisecond)
	})

	t.Run("callHandoffBridge waits for server delivery record", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		state := rig.parent.ensureHandoffState()
		state.mu.Lock()
		state.afterResultWrite = func() { time.Sleep(50 * time.Millisecond) }
		state.mu.Unlock()

		done := make(chan string, 1)
		go func() {
			text, isError := rig.call("delegate_task", `{"agent":"codex","task":"x","wait_seconds":30}`)
			if isError {
				done <- "ERR:" + text
				return
			}
			done <- text
		}()
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Delivered once."}
		if text := <-done; !strings.Contains(text, "Delivered once.") {
			t.Fatalf("answer = %q", text)
		}
		if info := rig.parent.snapshot(); info.ActiveChildren != 0 {
			t.Fatalf("active children = %d right after callHandoffBridge returned", info.ActiveChildren)
		}
		rig.noWake(150 * time.Millisecond)
	})

	t.Run("legacy caller without ack does not wake again after closing", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		callerClosed := make(chan struct{})
		state := rig.parent.ensureHandoffState()
		state.mu.Lock()
		state.afterResultWrite = func() {
			<-callerClosed
			time.Sleep(50 * time.Millisecond)
		}
		state.mu.Unlock()

		conn, reader := dialRawHandoffCall(t, rig.sockPath, handoffCallRequest{
			CallID:    "call",
			Tool:      "delegate_task",
			Arguments: json.RawMessage(`{"agent":"codex","task":"x","wait_seconds":30}`),
		})
		defer conn.Close()
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Legacy once."}

		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("read result: %v", err)
		}
		var outcome handoffCallOutcome
		if frame.Type != handoffResultFrameType || json.Unmarshal(frame.Data, &outcome) != nil {
			t.Fatalf("unexpected frame: %#v", frame)
		}
		if outcome.Ack || !strings.Contains(outcome.Text, "Legacy once.") {
			t.Fatalf("outcome = %#v", outcome)
		}
		_ = conn.Close()
		close(callerClosed)

		rig.noWake(150 * time.Millisecond)
	})
}

func TestHandoffUnacknowledgedResultStillWakesTheCallingAgent(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	conn, reader := dialRawHandoffCall(t, rig.sockPath, handoffCallRequest{
		CallID:    "call",
		Tool:      "delegate_task",
		Arguments: json.RawMessage(`{"agent":"codex","task":"x","wait_seconds":30}`),
		Ack:       true,
	})
	defer conn.Close()
	_ = handoffTestPrompt(t, child)
	child.turns <- handoffTestTurn{message: "Unacked answer."}

	// Read the result frame so we know the bridge wrote it without error, then
	// close without sending handoff_ack (the same state as a write buffered
	// into an already-closed Windows socket).
	frame, err := readAcpWireFrame(reader)
	if err != nil {
		t.Fatalf("read result: %v", err)
	}
	var outcome handoffCallOutcome
	if frame.Type != handoffResultFrameType || json.Unmarshal(frame.Data, &outcome) != nil {
		t.Fatalf("unexpected frame: %#v", frame)
	}
	if !outcome.Ack {
		t.Fatalf("expected bridge to request ack, got %#v", outcome)
	}
	_ = conn.Close()

	id, wake := rig.wake()
	if !strings.Contains(wake, "Unacked answer.") {
		t.Fatalf("wake = %q", wake)
	}
	rig.endParentTurn(id)
}

type blockingMcpWriter struct {
	mu      sync.Mutex
	entered chan struct{}
	release chan struct{}
	err     error
	writes  []string
	held    bool
}

func newBlockingMcpWriter(err error) *blockingMcpWriter {
	return &blockingMcpWriter{
		entered: make(chan struct{}),
		release: make(chan struct{}),
		err:     err,
	}
}

func (w *blockingMcpWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	shouldBlock := !w.held
	if shouldBlock {
		w.held = true
	}
	w.mu.Unlock()
	if shouldBlock {
		close(w.entered)
		<-w.release
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.err != nil {
		return 0, w.err
	}
	w.writes = append(w.writes, string(p))
	return len(p), nil
}

func (w *blockingMcpWriter) snapshot() []string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return append([]string(nil), w.writes...)
}

func TestHandoffMcpCancellationCoordinatesWithDeliveryAck(t *testing.T) {
	t.Run("cancellation during post-ack completion wait cannot suppress emitted answer", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		releaseBridge := make(chan struct{})
		state := rig.parent.ensureHandoffState()
		state.mu.Lock()
		state.afterResultWrite = func() { <-releaseBridge }
		state.mu.Unlock()
		t.Cleanup(func() {
			select {
			case <-releaseBridge:
			default:
				close(releaseBridge)
			}
		})

		send, read := handoffTestServer(t, rig.sockPath, handoffTestScope)
		send(`{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"x","wait_seconds":30}}}`)
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Emitted before ack."}

		// The MCP server emits the JSON-RPC result before waiting for the
		// bridge to finish recording delivery, so a late notifications/cancelled
		// during that wait cannot drop the answer.
		answer := read()
		if !strings.Contains(string(answer["result"]), "Emitted before ack.") {
			t.Fatalf("answer = %v", answer)
		}
		send(`{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}`)
		close(releaseBridge)

		waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
			return rig.parent.snapshot().ActiveChildren == 0
		}, func() {
			t.Fatalf("active children = %d after acked MCP call", rig.parent.snapshot().ActiveChildren)
		})
		rig.noWake(150 * time.Millisecond)
	})

	t.Run("slow MCP stdout does not trigger a duplicate wake before emission finishes", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		inReader, inWriter := io.Pipe()
		outReader, outWriter := io.Pipe()
		done := make(chan struct{})
		go func() {
			defer close(done)
			_ = runHandoffMcpServer(inReader, outWriter, func(
				ctx context.Context,
				request handoffCallRequest,
				emit func(text string, isError bool) bool,
			) handoffCallOutcome {
				return callHandoffBridgeWithEmit(ctx, rig.sockPath, handoffTestScope, request, emit)
			})
			_ = outWriter.Close()
		}()
		t.Cleanup(func() {
			_ = inWriter.Close()
			_ = outReader.Close()
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Error("handoff MCP server did not stop")
			}
		})

		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"x","wait_seconds":30}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Delayed stdout answer."}

		// Keep outReader unread so emit blocks on outWriter.Write; the bridge
		// must wait for emission or disconnect rather than time out and
		// schedule a duplicate fallback wake.
		rig.noWake(200 * time.Millisecond)

		line, err := bufio.NewReader(outReader).ReadString('\n')
		if err != nil {
			t.Fatalf("read MCP reply: %v", err)
		}
		if !strings.Contains(line, "Delayed stdout answer.") {
			t.Fatalf("MCP reply = %q", line)
		}
		waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
			return rig.parent.snapshot().ActiveChildren == 0
		}, func() {
			t.Fatalf("active children = %d after delayed stdout ack", rig.parent.snapshot().ActiveChildren)
		})
		rig.noWake(150 * time.Millisecond)
	})

	t.Run("broken MCP stdout prevents ack and falls back to wake", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		inReader, inWriter := io.Pipe()
		outReader, outWriter := io.Pipe()
		// Close the read side of stdout so writing the MCP result fails.
		_ = outReader.Close()
		done := make(chan struct{})
		go func() {
			defer close(done)
			_ = runHandoffMcpServer(inReader, outWriter, func(
				ctx context.Context,
				request handoffCallRequest,
				emit func(text string, isError bool) bool,
			) handoffCallOutcome {
				return callHandoffBridgeWithEmit(ctx, rig.sockPath, handoffTestScope, request, emit)
			})
			_ = outWriter.Close()
		}()
		t.Cleanup(func() {
			_ = inWriter.Close()
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Error("handoff MCP server did not stop")
			}
		})

		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"x","wait_seconds":30}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Fallback after broken stdout."}

		id, wake := rig.wake()
		if !strings.Contains(wake, "Fallback after broken stdout.") {
			t.Fatalf("wake = %q", wake)
		}
		rig.endParentTurn(id)
	})

	t.Run("cancellation while waiting for writeMu releases bridge and suppresses response", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		inReader, inWriter := io.Pipe()
		out := newBlockingMcpWriter(nil)
		call11EnteredEmit := make(chan struct{})
		done := make(chan struct{})
		go func() {
			defer close(done)
			_ = runHandoffMcpServer(inReader, out, func(
				ctx context.Context,
				request handoffCallRequest,
				emit func(text string, isError bool) bool,
			) handoffCallOutcome {
				wrappedEmit := emit
				if request.CallID == "11" {
					wrappedEmit = func(text string, isError bool) bool {
						close(call11EnteredEmit)
						return emit(text, isError)
					}
				}
				return callHandoffBridgeWithEmit(ctx, rig.sockPath, handoffTestScope, request, wrappedEmit)
			})
		}()
		t.Cleanup(func() {
			_ = inWriter.Close()
			select {
			case <-out.release:
			default:
				close(out.release)
			}
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Error("handoff MCP server did not stop")
			}
		})

		// Start call 10 and wait until it owns writeMu inside out.Write before
		// sending call 11, so call 11 deterministically blocks on writeMu.
		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"list_agents","arguments":{}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		select {
		case <-out.entered:
		case <-time.After(5 * time.Second):
			t.Fatal("call 10 did not enter stdout writer")
		}
		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"x","wait_seconds":30}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Cancelled while waiting for stdout lock."}
		select {
		case <-call11EnteredEmit:
		case <-time.After(5 * time.Second):
			t.Fatal("call 11 did not reach emit")
		}

		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":11}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		// Closing the bridge socket via ctx cancellation must wake the calling
		// agent immediately even while call 10 still holds writeMu.
		id, wake := rig.wake()
		if !strings.Contains(wake, "Cancelled while waiting for stdout lock.") {
			t.Fatalf("wake = %q", wake)
		}
		rig.endParentTurn(id)

		// Unblock call 10 and close stdin: only call 10 may emit a response;
		// call 11 must stay suppressed now that the fallback wake delivered it.
		close(out.release)
		_ = inWriter.Close()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("handoff MCP server did not stop")
		}
		replies := out.snapshot()
		if len(replies) != 1 || !strings.Contains(replies[0], `"id":10`) {
			t.Fatalf("replies = %q, want only id 10", replies)
		}
	})

	t.Run("EOF during blocked stdout write finishes once without fallback wake", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		inReader, inWriter := io.Pipe()
		out := newBlockingMcpWriter(nil)
		done := make(chan struct{})
		go func() {
			defer close(done)
			_ = runHandoffMcpServer(inReader, out, func(
				ctx context.Context,
				request handoffCallRequest,
				emit func(text string, isError bool) bool,
			) handoffCallOutcome {
				return callHandoffBridgeWithEmit(ctx, rig.sockPath, handoffTestScope, request, emit)
			})
		}()
		t.Cleanup(func() {
			_ = inWriter.Close()
			select {
			case <-out.release:
			default:
				close(out.release)
			}
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Error("handoff MCP server did not stop")
			}
		})

		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"x","wait_seconds":30}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Delivered during EOF shutdown."}
		select {
		case <-out.entered:
		case <-time.After(5 * time.Second):
			t.Fatal("call 12 did not enter stdout writer")
		}

		// Stdin EOF while out.Write is already in progress must not close the
		// bridge connection and schedule a duplicate fallback wake.
		_ = inWriter.Close()
		rig.noWake(200 * time.Millisecond)

		close(out.release)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("handoff MCP server did not stop")
		}
		replies := out.snapshot()
		if len(replies) != 1 || !strings.Contains(replies[0], "Delivered during EOF shutdown.") {
			t.Fatalf("replies = %q", replies)
		}
		waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
			return rig.parent.snapshot().ActiveChildren == 0
		}, func() {
			t.Fatalf("active children = %d after EOF write completion", rig.parent.snapshot().ActiveChildren)
		})
		rig.noWake(150 * time.Millisecond)
	})

	t.Run("EOF during blocked stdout write falls back to wake when write fails", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		inReader, inWriter := io.Pipe()
		out := newBlockingMcpWriter(io.ErrClosedPipe)
		done := make(chan struct{})
		go func() {
			defer close(done)
			_ = runHandoffMcpServer(inReader, out, func(
				ctx context.Context,
				request handoffCallRequest,
				emit func(text string, isError bool) bool,
			) handoffCallOutcome {
				return callHandoffBridgeWithEmit(ctx, rig.sockPath, handoffTestScope, request, emit)
			})
		}()
		t.Cleanup(func() {
			_ = inWriter.Close()
			select {
			case <-out.release:
			default:
				close(out.release)
			}
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Error("handoff MCP server did not stop")
			}
		})

		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"x","wait_seconds":30}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "Fallback after EOF write failure."}
		select {
		case <-out.entered:
		case <-time.After(5 * time.Second):
			t.Fatal("call 13 did not enter stdout writer")
		}

		_ = inWriter.Close()
		close(out.release)

		id, wake := rig.wake()
		if !strings.Contains(wake, "Fallback after EOF write failure.") {
			t.Fatalf("wake = %q", wake)
		}
		rig.endParentTurn(id)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("handoff MCP server did not stop")
		}
	})

	t.Run("reused request id during post-ack wait does not suppress next call", func(t *testing.T) {
		child1 := newHandoffTestAgent(t, "")
		child2 := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child1, child2)

		releaseFirst := make(chan struct{})
		var holdOnce sync.Once
		state := rig.parent.ensureHandoffState()
		state.mu.Lock()
		state.afterResultWrite = func() {
			holdOnce.Do(func() { <-releaseFirst })
		}
		state.mu.Unlock()
		t.Cleanup(func() {
			select {
			case <-releaseFirst:
			default:
				close(releaseFirst)
			}
		})

		inReader, inWriter := io.Pipe()
		outReader, outWriter := io.Pipe()
		firstCtxCh := make(chan context.Context, 1)
		secondStarted := make(chan struct{})
		var callCount atomic.Int32
		done := make(chan struct{})
		go func() {
			defer close(done)
			_ = runHandoffMcpServer(inReader, outWriter, func(
				ctx context.Context,
				request handoffCallRequest,
				emit func(text string, isError bool) bool,
			) handoffCallOutcome {
				switch callCount.Add(1) {
				case 1:
					firstCtxCh <- ctx
				case 2:
					close(secondStarted)
				}
				return callHandoffBridgeWithEmit(ctx, rig.sockPath, handoffTestScope, request, emit)
			})
			_ = outWriter.Close()
		}()
		t.Cleanup(func() {
			_ = inWriter.Close()
			_ = outReader.Close()
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Error("handoff MCP server did not stop")
			}
		})

		reader := bufio.NewReader(outReader)
		readLine := func() string {
			t.Helper()
			lineCh := make(chan string, 1)
			errCh := make(chan error, 1)
			go func() {
				line, err := reader.ReadString('\n')
				if err != nil {
					errCh <- err
					return
				}
				lineCh <- line
			}()
			select {
			case line := <-lineCh:
				return line
			case err := <-errCh:
				t.Fatalf("read MCP reply: %v", err)
			case <-time.After(5 * time.Second):
				t.Fatal("timed out waiting for MCP reply")
			}
			return ""
		}

		// Call 1 emits its reply while the bridge still blocks in afterResultWrite,
		// so call 1's goroutine has not run its post-call cleanup yet.
		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"first","wait_seconds":30}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		_ = handoffTestPrompt(t, child1)
		child1.turns <- handoffTestTurn{message: "First reused id."}
		if reply := readLine(); !strings.Contains(reply, "First reused id.") {
			t.Fatalf("first reply = %q", reply)
		}

		// Call 2 reuses the same JSON-RPC id before call 1 finishes cleanup.
		if _, err := io.WriteString(inWriter, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"second","wait_seconds":30}}}`+"\n"); err != nil {
			t.Fatal(err)
		}
		select {
		case <-secondStarted:
		case <-time.After(5 * time.Second):
			t.Fatal("second call did not start")
		}
		_ = handoffTestPrompt(t, child2)

		// Let call 1 complete and wait for its callCtx cancellation, which runs
		// right after call 1's map cleanup, before letting call 2 emit.
		close(releaseFirst)
		firstCtx := <-firstCtxCh
		select {
		case <-firstCtx.Done():
		case <-time.After(5 * time.Second):
			t.Fatal("first call did not finish cleanup")
		}

		child2.turns <- handoffTestTurn{message: "Second reused id."}
		if reply := readLine(); !strings.Contains(reply, "Second reused id.") {
			t.Fatalf("second reply = %q", reply)
		}
		waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
			return rig.parent.snapshot().ActiveChildren == 0
		}, func() {
			t.Fatalf("active children = %d after reused id calls", rig.parent.snapshot().ActiveChildren)
		})
		rig.noWake(150 * time.Millisecond)
	})
}
