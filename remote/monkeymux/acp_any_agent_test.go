package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"strings"
	"sync"
	"testing"
	"time"
)

// anyTestAgent is a stand-in ACP agent the router starts in-process.
type anyTestAgent struct {
	id string
	// setup is the agent's session/new result, without the session id.
	setup string
	// ask makes the agent ask for permission before it answers.
	ask bool
	// signedOut makes the agent refuse to open a session.
	signedOut bool

	mu      sync.Mutex
	starts  int
	prompts []string
	answers []string
}

func (a *anyTestAgent) prompt(index int) string {
	a.mu.Lock()
	defer a.mu.Unlock()
	if index >= len(a.prompts) {
		return ""
	}
	return a.prompts[index]
}

func (a *anyTestAgent) launch() *anyBackendProcess {
	a.mu.Lock()
	a.starts++
	session := fmt.Sprintf("%s-own-%d", a.id, a.starts)
	a.mu.Unlock()
	inRead, inWrite := io.Pipe()
	outRead, outWrite := io.Pipe()
	var writeMu sync.Mutex
	write := func(format string, args ...any) {
		writeMu.Lock()
		defer writeMu.Unlock()
		_, _ = fmt.Fprintf(outWrite, format+"\n", args...)
	}
	replies := make(chan string, 4)
	go func() {
		defer outWrite.Close()
		reader := bufio.NewReader(inRead)
		for {
			line, err := reader.ReadBytes('\n')
			if err != nil {
				return
			}
			var message struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
				Result json.RawMessage `json:"result"`
				Params struct {
					Value  string `json:"value"`
					Prompt []struct {
						Text string `json:"text"`
					} `json:"prompt"`
				} `json:"params"`
			}
			if json.Unmarshal(line, &message) != nil {
				continue
			}
			switch message.Method {
			case "initialize":
				write(`{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{}}}`, message.ID)
			case "session/new":
				if a.signedOut {
					write(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"Authentication required"}}`, message.ID)
					continue
				}
				write(`{"jsonrpc":"2.0","id":%s,"result":{"sessionId":%q%s}}`, message.ID, session, a.setup)
				// Real agents list their commands right behind the answer.
				write(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":%q}]}}}`, session, a.id+"-command")
			case "session/set_config_option", "session/set_model":
				write(`{"jsonrpc":"2.0","id":%s,"result":{}}`, message.ID)
			case "session/prompt":
				var texts []string
				for _, block := range message.Params.Prompt {
					texts = append(texts, block.Text)
				}
				a.mu.Lock()
				a.prompts = append(a.prompts, strings.Join(texts, "\n<block>\n"))
				answer := fmt.Sprintf("%s answer %d", a.id, len(a.prompts))
				a.mu.Unlock()
				id := message.ID
				go func() {
					if a.ask {
						write(`{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":%q,"options":[]}}`, session)
						answer += " after " + <-replies
					}
					write(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"echo"}}}}`, session)
					write(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%q}}}}`, session, answer)
					write(`{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}`, id)
				}()
			case "":
				replies <- string(message.Result)
			}
		}
	}()
	return &anyBackendProcess{stdin: inWrite, stdout: outRead, stop: func() { _ = inWrite.Close() }}
}

// anyTestRig drives a router the way a bridge does.
type anyTestRig struct {
	t      *testing.T
	in     io.WriteCloser
	frames chan anyFrame
	next   int
}

const (
	anyTestAlphaSetup = `,"configOptions":[` +
		`{"id":"model","name":"Model","category":"model","type":"select","currentValue":"a1","options":[{"value":"a1","name":"A One"},{"value":"a2","name":"A Two"}]},` +
		`{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":"high","options":[{"value":"high","name":"High"}]}]`
	anyTestBetaSetup = `,"models":{"currentModelId":"b1","availableModels":[{"modelId":"b1","name":"B One"}]},` +
		`"modes":{"currentModeId":"ask","availableModes":[{"id":"ask","name":"Ask"},{"id":"code","name":"Code"}]}`
)

func newAnyTestRig(t *testing.T, dir string, agents ...*anyTestAgent) *anyTestRig {
	t.Helper()
	store, err := newAnyStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	byID := map[string]*anyTestAgent{}
	var listed []string
	for _, agent := range agents {
		byID[agent.id] = agent
		listed = append(listed, fmt.Sprintf(`{"id":%q,"label":%q,"providerId":"p","command":"run"}`,
			agent.id, strings.ToUpper(agent.id[:1])+agent.id[1:]))
	}
	inRead, inWrite := io.Pipe()
	outRead, outWrite := io.Pipe()
	router := newAnyAgentRouter(outWrite, store, func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
		return byID[agent.ID].launch(), nil
	})
	done := make(chan struct{})
	go func() {
		router.serve(inRead)
		_ = outWrite.Close()
		close(done)
	}()
	rig := &anyTestRig{t: t, in: inWrite, frames: make(chan anyFrame, 256)}
	go func() {
		reader := bufio.NewReader(outRead)
		for {
			line, err := reader.ReadBytes('\n')
			var frame anyFrame
			if json.Unmarshal(line, &frame) == nil {
				rig.frames <- frame
			}
			if err != nil {
				close(rig.frames)
				return
			}
		}
	}()
	t.Cleanup(func() {
		_ = inWrite.Close()
		<-done
	})
	rig.send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[%s]}}`,
		anyAgentMethodConfigure, strings.Join(listed, ","))
	rig.send(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":1}}`)
	rig.answer("init")
	return rig
}

func (r *anyTestRig) send(format string, args ...any) {
	if _, err := fmt.Fprintf(r.in, format+"\n", args...); err != nil {
		r.t.Fatal(err)
	}
}

// read returns the next frame match accepts, skipping the others.
func (r *anyTestRig) read(match func(anyFrame) bool) anyFrame {
	r.t.Helper()
	timeout := time.After(5 * time.Second)
	for {
		select {
		case frame, ok := <-r.frames:
			if !ok {
				r.t.Fatal("the router stopped")
			}
			if strings.Contains(string(frame.Params), "-own-") {
				r.t.Fatalf("an agent's own session id reached the client: %s", frame.Params)
			}
			if match(frame) {
				return frame
			}
		case <-timeout:
			r.t.Fatal("timed out waiting for a frame")
		}
	}
}

func (r *anyTestRig) answer(id string) anyFrame {
	r.t.Helper()
	return r.read(func(frame anyFrame) bool { return frame.Method == "" && string(frame.ID) == `"`+id+`"` })
}

// request sends a request and returns its answer with every session update
// that came before it.
func (r *anyTestRig) request(method string, params string) (anyFrame, []string) {
	r.t.Helper()
	r.next++
	id := fmt.Sprintf("c%d", r.next)
	r.send(`{"jsonrpc":"2.0","id":%q,"method":%q,"params":%s}`, id, method, params)
	var updates []string
	answer := r.read(func(frame anyFrame) bool {
		if frame.Method == "session/update" {
			updates = append(updates, string(frame.Params))
		}
		return frame.Method == "" && string(frame.ID) == `"`+id+`"`
	})
	if answer.Error != nil {
		r.t.Fatalf("%s failed: %s", method, answer.Error.Message)
	}
	return answer, updates
}

func (r *anyTestRig) newSession() (string, string) {
	r.t.Helper()
	answer, _ := r.request("session/new", `{"cwd":"/tmp","mcpServers":[]}`)
	var result struct {
		SessionID string `json:"sessionId"`
	}
	if json.Unmarshal(answer.Result, &result) != nil || result.SessionID == "" {
		r.t.Fatalf("session/new result = %s", answer.Result)
	}
	return result.SessionID, string(answer.Result)
}

func (r *anyTestRig) prompt(session string, text string) []string {
	r.t.Helper()
	_, updates := r.request("session/prompt",
		fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":%q}]}`, session, text))
	return updates
}

func anyTestContains(t *testing.T, got string, wants ...string) {
	t.Helper()
	for _, want := range wants {
		if !strings.Contains(got, want) {
			t.Fatalf("%q is missing from:\n%s", want, got)
		}
	}
}

// One model option lists every agent's models, grouped by agent, next to the
// selected agent's own options.
func TestAnyAgentListsEveryAgentsModelsInOneOption(t *testing.T) {
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, t.TempDir(), alpha, beta)
	session, result := rig.newSession()
	anyTestContains(t, result,
		`"id":"any_agent_model"`, `"currentValue":"alpha/a1"`,
		`{"group":"alpha","name":"Alpha","options":[{"value":"alpha/a1","name":"A One"},{"value":"alpha/a2","name":"A Two"}]}`,
		`"id":"effort"`)
	if strings.Contains(result, `"id":"model"`) {
		t.Fatalf("the agent's own model option is shown: %s", result)
	}
	// The other agent is started only to list its models, which arrive later.
	update := rig.read(func(frame anyFrame) bool {
		return frame.Method == "session/update" && strings.Contains(string(frame.Params), `"beta/b1"`)
	})
	anyTestContains(t, string(update.Params),
		`"sessionId":"`+session+`"`, `"sessionUpdate":"config_option_update"`,
		`{"group":"beta","name":"Beta","options":[{"value":"beta/b1","name":"B One"}]}`)

	// Picking a model of the other agent shows that agent's options at once,
	// and its commands instead of the first agent's.
	rig.send(`{"jsonrpc":"2.0","id":"pick","method":"session/set_config_option","params":{"sessionId":%q,"configId":"any_agent_model","value":"beta/b1"}}`, session)
	answer := rig.answer("pick")
	commands := rig.read(func(frame anyFrame) bool {
		return strings.Contains(string(frame.Params), "available_commands_update")
	})
	anyTestContains(t, string(commands.Params), `"sessionId":"`+session+`"`, `"beta-command"`)
	anyTestContains(t, string(answer.Result), `"currentValue":"beta/b1"`, `"id":"any_agent_mode"`, `"value":"code"`)
	if strings.Contains(string(answer.Result), `"id":"effort"`) {
		t.Fatalf("the previous agent's options are still shown: %s", answer.Result)
	}
}

// Each prompt goes to the agent whose model is selected. An agent that joins
// is told what was said without it, once, and the client is told who answers.
func TestAnyAgentSwitchesAgentsMidChat(t *testing.T) {
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, t.TempDir(), alpha, beta)
	session, _ := rig.newSession()

	updates := strings.Join(rig.prompt(session, "first question"), "\n")
	anyTestContains(t, updates,
		`"sessionId":"`+session+`"`, `Now answering: Alpha · A One`, `"text":"alpha answer 1"`)
	if got := alpha.prompt(0); got != "first question" {
		t.Fatalf("the first agent was sent %q", got)
	}
	if strings.Contains(updates, `"text":"echo"`) {
		t.Fatalf("the client was shown the agent's echo of its own prompt:\n%s", updates)
	}

	rig.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":"beta/b1"}`, session))
	updates = strings.Join(rig.prompt(session, "second question"), "\n")
	anyTestContains(t, updates, `Now answering: Beta · B One`, `"text":"beta answer 1"`)
	if strings.Contains(updates, `"text":"echo"`) || strings.Contains(updates, "this note is from MonkeySSH") {
		t.Fatalf("the client was shown the note or its echo:\n%s", updates)
	}
	got := beta.prompt(0)
	anyTestContains(t, got,
		"has now picked you (Beta) to answer",
		"User:\nfirst question\n\nAlpha · A One:\nalpha answer 1\n\n[End of the earlier conversation.",
		"<block>\nsecond question")

	// Back with the first agent: it hears only what it missed.
	rig.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":"alpha/a2"}`, session))
	updates = strings.Join(rig.prompt(session, "third question"), "\n")
	anyTestContains(t, updates, `Now answering: Alpha · A Two`)
	got = alpha.prompt(1)
	anyTestContains(t, got,
		"have now come back to you (Alpha)",
		"User:\nsecond question\n\nBeta · B One:\nbeta answer 1\n\n[End of the earlier conversation.",
		"<block>\nthird question")
	if strings.Contains(got, "first question") {
		t.Fatalf("the agent was told what it already knew:\n%s", got)
	}
	// Staying with it needs no note and no new byline.
	updates = strings.Join(rig.prompt(session, "fourth question"), "\n")
	if got := alpha.prompt(2); got != "fourth question" || strings.Contains(updates, "Now answering") {
		t.Fatalf("prompt = %q, updates:\n%s", got, updates)
	}
	// An agent's own command must open the prompt, so it carries no note.
	rig.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":"beta/b1"}`, session))
	rig.prompt(session, "/compact now")
	if got := beta.prompt(1); got != "/compact now" {
		t.Fatalf("a command was sent as %q", got)
	}
	rig.prompt(session, "fifth question")
	anyTestContains(t, beta.prompt(2), "User:\nthird question", "fourth question", "<block>\nfifth question")
}

// The router keeps the conversation, since no agent has all of it: a history
// load replays it, and an agent started afterwards is told all of it.
func TestAnyAgentHistoryLoadReplaysTheWholeChat(t *testing.T) {
	dir := t.TempDir()
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, dir, alpha, beta)
	session, _ := rig.newSession()
	rig.prompt(session, "first question")
	rig.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":"beta/b1"}`, session))
	rig.prompt(session, "second question")

	want := []string{
		`"text":"first question"`,
		`Now answering: Alpha · A One`,
		`"text":"alpha answer 1"`,
		`"text":"second question"`,
		`Now answering: Beta · B One`,
		`"text":"beta answer 1"`,
	}
	check := func(rig *anyTestRig) {
		t.Helper()
		answer, updates := rig.request("session/load",
			fmt.Sprintf(`{"sessionId":%q,"cwd":"/tmp","mcpServers":[]}`, session))
		anyTestContains(t, string(answer.Result), `"currentValue":"beta/b1"`)
		var shown []string
		for _, update := range updates {
			if !strings.Contains(update, "config_option_update") &&
				!strings.Contains(update, "available_commands_update") {
				shown = append(shown, update)
			}
		}
		if len(shown) != len(want) {
			t.Fatalf("replayed %d updates, want %d:\n%s", len(shown), len(want), strings.Join(shown, "\n"))
		}
		for index, update := range shown {
			anyTestContains(t, update, want[index], `"sessionId":"`+session+`"`)
		}
	}
	// A client that reconnects to the running chat.
	check(rig)
	// The chat resumed on a new bridge, after the first one is gone.
	restored := newAnyTestRig(t, dir, alpha, beta)
	check(restored)
	restored.prompt(session, "third question")
	anyTestContains(t, beta.prompt(1),
		"User:\nfirst question\n\nAlpha · A One:\nalpha answer 1\n\nUser:\nsecond question\n\nBeta · B One:\nbeta answer 1",
		"<block>\nthird question")
}

// What an agent asks the client reaches it under the chat's session and an id
// no other agent uses, and the answer goes back to the agent that asked.
func TestAnyAgentPassesAgentRequestsToTheClient(t *testing.T) {
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, ask: true}
	rig := newAnyTestRig(t, t.TempDir(), alpha)
	session, _ := rig.newSession()
	rig.send(`{"jsonrpc":"2.0","id":"p","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"go"}]}}`, session)
	asked := rig.read(func(frame anyFrame) bool { return frame.Method == "session/request_permission" })
	anyTestContains(t, string(asked.Params), `"sessionId":"`+session+`"`)
	if string(asked.ID) == "7" {
		t.Fatal("the agent's own request id reached the client")
	}
	rig.send(`{"jsonrpc":"2.0","id":%s,"result":{"outcome":"ok"}}`, asked.ID)
	update := rig.read(func(frame anyFrame) bool {
		return strings.Contains(string(frame.Params), "agent_message_chunk")
	})
	anyTestContains(t, string(update.Params), `alpha answer 1 after {\"outcome\":\"ok\"}`)
	rig.answer("p")
}

// A model list is kept between chats, so a new chat lists an agent's models
// without starting it, and opens on the model picked last.
func TestAnyAgentRemembersModelsAndTheLastPick(t *testing.T) {
	dir := t.TempDir()
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, dir, alpha, beta)
	session, _ := rig.newSession()
	rig.read(func(frame anyFrame) bool { return strings.Contains(string(frame.Params), `"beta/b1"`) })
	rig.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":"beta/b1"}`, session))
	rig.prompt(session, "hello")

	next := newAnyTestRig(t, dir, alpha, beta)
	_, result := next.newSession()
	anyTestContains(t, result, `"currentValue":"beta/b1"`, `"value":"alpha/a2"`, `"id":"any_agent_mode"`)
	alpha.mu.Lock()
	starts := alpha.starts
	alpha.mu.Unlock()
	if starts != 1 {
		t.Fatalf("the agent that was not picked started %d times, want 1", starts)
	}
}

// An agent that cannot start is listed with the reason, a prompt for it says
// the same, and the next chat does not start it again just to list it.
func TestAnyAgentListsAnAgentThatCannotStartWithTheReason(t *testing.T) {
	dir := t.TempDir()
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{id: "beta", signedOut: true}
	rig := newAnyTestRig(t, dir, alpha, beta)
	rig.newSession()
	update := rig.read(func(frame anyFrame) bool {
		return frame.Method == "session/update" && strings.Contains(string(frame.Params), "Not available")
	})
	anyTestContains(t, string(update.Params),
		`{"group":"beta","name":"Beta","options":[{"value":"beta/","name":"Not available","description":"Beta is not signed in on this machine.`)

	beta.mu.Lock()
	starts := beta.starts
	beta.mu.Unlock()

	next := newAnyTestRig(t, dir, alpha, beta)
	session, result := next.newSession()
	anyTestContains(t, result, `"name":"Not available"`)
	time.Sleep(100 * time.Millisecond)
	beta.mu.Lock()
	again := beta.starts - starts
	beta.mu.Unlock()
	if again != 0 {
		t.Fatalf("the agent was started %d more times to list it", again)
	}
	// Picking it tries again.
	next.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":"beta/"}`, session))
	next.send(`{"jsonrpc":"2.0","id":"p","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"hi"}]}}`, session)
	if answer := next.answer("p"); answer.Error == nil || !strings.Contains(answer.Error.Message, "Beta is not signed in") {
		t.Fatalf("answer = %+v", answer)
	}
}
