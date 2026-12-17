package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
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
	// caps is the body of the agent's capabilities.
	caps string
	// initExtra is appended inside the agent's initialize result object.
	initExtra string
	// holdPrompt pauses prompt responses until closed, when non-nil.
	holdPrompt chan struct{}
	// promptGates, when indexed by 0-based prompt arrival, pauses each prompt
	// individually until closed (taking precedence over holdPrompt).
	promptGates []chan struct{}
	// promptStopReasons overrides the stopReason for each prompt by 0-based index.
	promptStopReasons []string
	// promptErrors, when non-zero for a 0-based prompt index, returns that JSON-RPC error.
	promptErrors []int
	// promptNoOutput skips agent_message_chunk updates for a 0-based prompt index.
	promptNoOutput []bool
	// promptBurstAfterError, when non-empty, is emitted as an agent_message_chunk
	// in the same write immediately after a promptErrors response with no delay.
	promptBurstAfterError string
	// promptBurstBeforeError, when non-empty on a gated promptErrors call, is
	// emitted as an agent_message_chunk before waiting on the gate to reply.
	promptBurstBeforeError string
	// promptStarted receives a signal when a prompt arrives, when non-nil.
	promptStarted chan struct{}
	// permissionSent receives a signal when ask sends session/request_permission.
	permissionSent chan struct{}
	// steerOutcome overrides the default "injected" steering outcome.
	steerOutcome string
	// steerReceived receives a signal when _session/steering arrives, when non-nil.
	steerReceived chan struct{}
	// holdSteer pauses _session/steering responses until closed, when non-nil.
	holdSteer chan struct{}
	// exitOnSteer closes the backend stdout immediately after receiving a steer.
	exitOnSteer bool
	// steerAfterReply is sent as an agent_message_chunk immediately after the steer reply.
	steerAfterReply string
	// blockInputAfterPrompt pauses reading from the agent's stdin pipe after a prompt arrives.
	blockInputAfterPrompt chan struct{}
	// commands are the agent's own commands, instead of one named after it.
	commands []string
	// holdDescribe pauses the agent's post-session/new command and usage updates
	// until closed, when non-nil.
	holdDescribe chan struct{}
	// history is what the agent replays when it loads a session: updates
	// with a %q for the session id.
	history []string
	// work is what the agent sends before each answer, in the same form.
	work []string
	// answer is the agent's answer, instead of one that counts its turns.
	answer string
	// usage is the body of a usage update the agent sends with a session.
	usage string

	mu sync.Mutex
	// refuse makes the agent refuse that many prompts.
	refuse        int
	starts        int
	cancels       int
	prompts       []string
	steers        []string
	steerRaw      []string
	initRaw       []string
	newSessionRaw []string
	// opened lists the sessions the agent was asked for: the method and,
	// for a stored one, its id.
	opened []string
}

func (a *anyTestAgent) openedSessions() string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return strings.Join(a.opened, " ")
}

func (a *anyTestAgent) started() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.starts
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
	var describeWG sync.WaitGroup
	stopDescribe := make(chan struct{})
	go func() {
		defer func() {
			close(stopDescribe)
			describeWG.Wait()
			_ = outWrite.Close()
		}()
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
					SessionID string `json:"sessionId"`
					Value     string `json:"value"`
					Prompt    []struct {
						Text string `json:"text"`
					} `json:"prompt"`
				} `json:"params"`
			}
			if json.Unmarshal(line, &message) != nil {
				continue
			}
			update := func(session string, body string) {
				write(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":%s}}`, session, body)
			}
			// Real agents list their commands right behind the answer.
			describe := func(describeSession string) {
				names := a.commands
				if names == nil {
					names = []string{a.id + "-command"}
				}
				var listed []string
				for _, name := range names {
					listed = append(listed, fmt.Sprintf(`{"name":%q}`, name))
				}
				update(describeSession, `{"sessionUpdate":"available_commands_update","availableCommands":[`+strings.Join(listed, ",")+`]}`)
				if a.usage != "" {
					update(describeSession, `{"sessionUpdate":"usage_update",`+a.usage+`}`)
				}
			}
			scheduleDescribe := func(describeSession string) {
				a.mu.Lock()
				holdDescribe := a.holdDescribe
				a.mu.Unlock()
				if holdDescribe == nil {
					describe(describeSession)
					return
				}
				describeWG.Add(1)
				go func() {
					defer describeWG.Done()
					select {
					case <-holdDescribe:
						describe(describeSession)
					case <-stopDescribe:
					}
				}()
			}
			switch message.Method {
			case "initialize":
				a.mu.Lock()
				a.initRaw = append(a.initRaw, string(line))
				a.mu.Unlock()
				write(`{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{%s}%s}}`, message.ID, a.caps, a.initExtra)
			case "session/new":
				a.mu.Lock()
				a.opened = append(a.opened, "new")
				a.newSessionRaw = append(a.newSessionRaw, string(line))
				a.mu.Unlock()
				if a.signedOut {
					write(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"Authentication required"}}`, message.ID)
					continue
				}
				write(`{"jsonrpc":"2.0","id":%s,"result":{"sessionId":%q%s}}`, message.ID, session, a.setup)
				scheduleDescribe(session)
			case "session/load", "session/resume":
				a.mu.Lock()
				a.opened = append(a.opened, strings.TrimPrefix(message.Method, "session/")+":"+message.Params.SessionID)
				a.mu.Unlock()
				if strings.HasPrefix(message.Params.SessionID, "gone") {
					write(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32002,"message":"No such session"}}`, message.ID)
					continue
				}
				session = message.Params.SessionID
				if message.Method == "session/load" {
					for _, body := range a.history {
						update(session, body)
					}
				}
				write(`{"jsonrpc":"2.0","id":%s,"result":{%s}}`, message.ID, strings.TrimPrefix(a.setup, ","))
				scheduleDescribe(session)
			case "session/set_config_option", "session/set_model":
				write(`{"jsonrpc":"2.0","id":%s,"result":{}}`, message.ID)
			case "session/cancel":
				a.mu.Lock()
				a.cancels++
				a.mu.Unlock()
			case "session/prompt":
				var texts []string
				for _, block := range message.Params.Prompt {
					texts = append(texts, block.Text)
				}
				a.mu.Lock()
				promptIndex := len(a.prompts)
				a.prompts = append(a.prompts, strings.Join(texts, "\n<block>\n"))
				answer := cmp.Or(a.answer, fmt.Sprintf("%s answer %d", a.id, len(a.prompts)))
				refused := a.refuse > 0
				if refused {
					a.refuse--
				}
				promptStarted := a.promptStarted
				holdPrompt := a.holdPrompt
				if promptIndex < len(a.promptGates) {
					holdPrompt = a.promptGates[promptIndex]
				}
				stopReason := "end_turn"
				if promptIndex < len(a.promptStopReasons) && a.promptStopReasons[promptIndex] != "" {
					stopReason = a.promptStopReasons[promptIndex]
				}
				promptErrCode := 0
				if promptIndex < len(a.promptErrors) {
					promptErrCode = a.promptErrors[promptIndex]
				}
				noOutput := promptIndex < len(a.promptNoOutput) && a.promptNoOutput[promptIndex]
				burstAfterError := a.promptBurstAfterError
				burstBeforeError := a.promptBurstBeforeError
				permissionSent := a.permissionSent
				blockInput := a.blockInputAfterPrompt
				a.mu.Unlock()
				id, session := message.ID, session
				if refused {
					write(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"Overloaded"}}`, id)
					continue
				}
				if promptErrCode != 0 {
					if holdPrompt != nil {
						go func() {
							if promptStarted != nil {
								select {
								case promptStarted <- struct{}{}:
								default:
								}
							}
							if burstBeforeError != "" {
								update(session, fmt.Sprintf(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%q}}`, burstBeforeError))
							}
							<-holdPrompt
							write(`{"jsonrpc":"2.0","id":%s,"error":{"code":%d,"message":"busy"}}`, id, promptErrCode)
						}()
						continue
					}
					if promptStarted != nil {
						select {
						case promptStarted <- struct{}{}:
						default:
						}
					}
					if burstAfterError != "" {
						write(
							`{"jsonrpc":"2.0","id":%s,"error":{"code":%d,"message":"busy"}}`+"\n"+
								`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%q}}}}`,
							id, promptErrCode, session, burstAfterError,
						)
						continue
					}
					write(`{"jsonrpc":"2.0","id":%s,"error":{"code":%d,"message":"busy"}}`, id, promptErrCode)
					continue
				}
				go func() {
					if promptStarted != nil {
						select {
						case promptStarted <- struct{}{}:
						default:
						}
					}
					if a.ask && promptIndex == 0 {
						write(`{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":%q,"options":[]}}`, session)
						if permissionSent != nil {
							select {
							case permissionSent <- struct{}{}:
							default:
							}
						}
						if holdPrompt != nil {
							<-holdPrompt
						}
						answer += " after " + <-replies
					} else if holdPrompt != nil {
						<-holdPrompt
					}
					if !noOutput {
						update(session, `{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"echo"}}`)
						for _, body := range a.work {
							update(session, body)
						}
						update(session, fmt.Sprintf(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%q}}`, answer))
					}
					write(`{"jsonrpc":"2.0","id":%s,"result":{"stopReason":%q}}`, id, stopReason)
				}()
				if blockInput != nil {
					<-blockInput
				}
			case "_session/steering":
				var texts []string
				for _, block := range message.Params.Prompt {
					texts = append(texts, block.Text)
				}
				a.mu.Lock()
				a.steers = append(a.steers, strings.Join(texts, "\n<block>\n"))
				a.steerRaw = append(a.steerRaw, strings.TrimSpace(string(line)))
				outcome := cmp.Or(a.steerOutcome, "injected")
				afterReply := a.steerAfterReply
				exitOnSteer := a.exitOnSteer
				steerReceived := a.steerReceived
				holdSteer := a.holdSteer
				a.mu.Unlock()
				if steerReceived != nil {
					select {
					case steerReceived <- struct{}{}:
					default:
					}
				}
				if exitOnSteer {
					return
				}
				id, session := message.ID, session
				go func() {
					if holdSteer != nil {
						<-holdSteer
					}
					writeMu.Lock()
					_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"outcome":%q}}`+"\n", id, outcome)
					if afterReply != "" {
						_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":%q}}}}`+"\n", session, afterReply)
					}
					writeMu.Unlock()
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
	router *anyAgentRouter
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
	rig := &anyTestRig{t: t, router: router, in: inWrite, frames: make(chan anyFrame, 256)}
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
	return r.readWithin(5*time.Second, match)
}

func (r *anyTestRig) readWithin(limit time.Duration, match func(anyFrame) bool) anyFrame {
	r.t.Helper()
	timeout := time.After(limit)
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

func TestAnyAgentHidingDuringPromptFinishesOnlyTheCurrentTurn(t *testing.T) {
	hold := make(chan struct{})
	release := sync.OnceFunc(func() { close(hold) })
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, holdPrompt: hold, promptStarted: make(chan struct{}, 1)}
	rig := newAnyTestRig(t, t.TempDir(), alpha)
	defer release()
	session, _ := rig.newSession()
	rig.send(`{"jsonrpc":"2.0","id":"p","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"first"}]}}`, session)
	select {
	case <-alpha.promptStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("agent did not receive the prompt")
	}
	rig.router.mu.Lock()
	backend := rig.router.sessions[session].backends["alpha"]
	rig.router.mu.Unlock()

	// The last selectable agent is hidden while its reply is still pending.
	rig.send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[]}}`, anyAgentMethodConfigure)
	updated := rig.read(func(frame anyFrame) bool {
		return frame.Method == "session/update" && strings.Contains(string(frame.Params), `"config_option_update"`) &&
			!strings.Contains(string(frame.Params), `"group":"alpha"`)
	})
	if strings.Contains(string(updated.Params), "alpha/") || strings.Contains(string(updated.Params), "effort") {
		t.Fatalf("hidden agent still shown in options: %s", updated.Params)
	}
	rig.send(`{"jsonrpc":"2.0","id":"pick","method":"session/set_config_option","params":{"sessionId":%q,"configId":"any_agent_model","value":"alpha/a1"}}`, session)
	if rig.answer("pick").Error == nil {
		t.Fatal("hidden agent could still be selected")
	}
	release()
	var replied bool
	answer := rig.read(func(frame anyFrame) bool {
		replied = replied || strings.Contains(string(frame.Params), "alpha answer 1")
		return string(frame.ID) == `"p"`
	})
	if answer.Error != nil || !replied {
		t.Fatalf("hiding interrupted the response: %v, replied=%v", answer.Error, replied)
	}
	select {
	case <-backend.conn.done:
	case <-time.After(5 * time.Second):
		t.Fatal("hidden agent was not retired after its reply")
	}
	rig.send(`{"jsonrpc":"2.0","id":"next","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"second"}]}}`, session)
	if rig.answer("next").Error == nil || alpha.prompt(1) != "" {
		t.Fatal("a new prompt reached the hidden agent")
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
		if !strings.Contains(string(frame.Params), "available_commands_update") {
			return false
		}
		if strings.Contains(string(frame.Params), `"alpha-command"`) {
			t.Fatalf("the previous agent's commands were shown after switching: %s", frame.Params)
		}
		return strings.Contains(string(frame.Params), `"beta-command"`)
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
	anyTestContains(t, updates, `Handed off: Alpha · A One → Beta · B One`, `"text":"beta answer 1"`)
	if strings.Contains(updates, `"text":"echo"`) || strings.Contains(updates, "this note is from MonkeySSH") {
		t.Fatalf("the client was shown the note or its echo:\n%s", updates)
	}
	got := beta.prompt(0)
	anyTestContains(t, got,
		"has now picked you (Beta) to answer",
		"#1 · User:\nfirst question\n\n#2 · Alpha · A One:\nalpha answer 1\n\n[End of the earlier conversation.",
		"<block>\nsecond question")

	// Back with the first agent: it hears only what it missed.
	rig.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":"alpha/a2"}`, session))
	updates = strings.Join(rig.prompt(session, "third question"), "\n")
	anyTestContains(t, updates, `Handed off: Beta · B One → Alpha · A Two`)
	got = alpha.prompt(1)
	anyTestContains(t, got,
		"have now come back to you (Alpha)",
		"#3 · User:\nsecond question\n\n#4 · Beta · B One:\nbeta answer 1\n\n[End of the earlier conversation.",
		"<block>\nthird question")
	if strings.Contains(got, "first question") {
		t.Fatalf("the agent was told what it already knew:\n%s", got)
	}
	// Staying with it needs no note and no new byline.
	updates = strings.Join(rig.prompt(session, "fourth question"), "\n")
	if got := alpha.prompt(2); got != "fourth question" || strings.Contains(updates, "MonkeySSH") {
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
		`Handed off: Alpha · A One → Beta · B One`,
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
		"#1 · User:\nfirst question\n\n#2 · Alpha · A One:\nalpha answer 1\n\n#3 · User:\nsecond question\n\n#4 · Beta · B One:\nbeta answer 1",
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

func (r *anyTestRig) pick(session string, value string) {
	r.t.Helper()
	r.request("session/set_config_option",
		fmt.Sprintf(`{"sessionId":%q,"configId":"any_agent_model","value":%q}`, session, value))
}

// An agent that refuses a prompt did not take in the note that came with it,
// so the next prompt tells it again.
func TestAnyAgentTellsAnAgentAgainAfterARefusedPrompt(t *testing.T) {
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup, refuse: 1}
	rig := newAnyTestRig(t, t.TempDir(), alpha, beta)
	session, _ := rig.newSession()
	rig.prompt(session, "first question")
	rig.pick(session, "beta/b1")
	rig.send(`{"jsonrpc":"2.0","id":"p","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"second question"}]}}`, session)
	if answer := rig.answer("p"); answer.Error == nil || answer.Error.Message != "Overloaded" {
		t.Fatalf("answer = %+v", answer)
	}
	rig.prompt(session, "second question again")
	got := beta.prompt(1)
	anyTestContains(t, got,
		"has now picked you (Beta) to answer", "#1 · User:\nfirst question\n\n#2 · Alpha · A One:\nalpha answer 1",
		"<block>\nsecond question again")
	// What the agent was sent itself, it is not told as something it missed.
	if strings.Contains(got, "User:\nsecond question\n") {
		t.Fatalf("the agent was told its own refused prompt:\n%s", got)
	}
	// Once it has taken a prompt, it is told nothing twice.
	rig.prompt(session, "third question")
	if got := beta.prompt(2); got != "third question" {
		t.Fatalf("the agent was sent %q", got)
	}
}

// An agent that joins is told what the others did, not only what they said:
// the commands they ran, the files they changed and their plan.
func TestAnyAgentTellsWhatOtherAgentsDid(t *testing.T) {
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, work: []string{
		`{"sessionUpdate":"plan","entries":[{"content":"Run the tests","status":"in_progress"},{"content":"Fix them","status":"pending"}]}`,
		`{"sessionUpdate":"tool_call","toolCallId":"t1","title":"Run tests","kind":"execute","status":"in_progress","rawInput":{"command":"go test ./..."}}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"ok  example 0.2s"}}]}`,
		`{"sessionUpdate":"tool_call","toolCallId":"t2","title":"Read main.go","kind":"read","status":"completed"}`,
		// Output and exit code the way agents with a terminal of their own report them.
		`{"sessionUpdate":"tool_call","toolCallId":"t4","title":"make","kind":"execute","status":"pending","content":[{"type":"terminal","terminalId":"t4"}]}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"t4","_meta":{"terminal_output":{"terminal_id":"t4","data":"building\n"}}}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"t4","_meta":{"terminal_output":{"terminal_id":"t4","data":"make: *** failed"}}}`,
		`{"sessionUpdate":"tool_call_update","toolCallId":"t4","status":"failed","_meta":{"terminal_exit":{"terminal_id":"t4","exit_code":2,"signal":null}}}`,
		`{"sessionUpdate":"tool_call","toolCallId":"t5","title":"ls","kind":"execute","status":"completed","rawOutput":{"stdout":"a.go\n","stderr":"","exit_code":0}}`,
		`{"sessionUpdate":"tool_call","toolCallId":"t3","title":"Edit main.go","kind":"edit","status":"completed","locations":[{"path":"/w/main.go"}],"content":[{"type":"diff","path":"/w/main.go","oldText":"a","newText":"b"},{"type":"diff","path":"/w/util.go","oldText":"","newText":"c"}]}`,
		`{"sessionUpdate":"plan","entries":[{"content":"Run the tests","status":"completed"},{"content":"Fix them","status":"completed"}]}`,
	}}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, t.TempDir(), alpha, beta)
	session, _ := rig.newSession()
	rig.prompt(session, "fix the tests")
	rig.pick(session, "beta/b1")
	rig.prompt(session, "what changed?")
	got := beta.prompt(0)
	anyTestContains(t, got,
		"#1 · User:\nfix the tests",
		"#2 · Alpha · A One's plan:\n- [completed] Run the tests\n- [completed] Fix them",
		"#3 · Alpha · A One ran a command:\nCommand: go test ./...\nStatus: completed\nok  example 0.2s",
		"#4 · Alpha · A One ran a command:\nCommand: make\nStatus: failed\nExit code: 2\nbuilding\nmake: *** failed",
		"#5 · Alpha · A One ran a command:\nCommand: ls\nStatus: completed\nExit code: 0\na.go",
		"#6 · Alpha · A One changed files:\n/w/main.go, /w/util.go",
		"#7 · Alpha · A One:\nalpha answer 1")
	if strings.Contains(got, "Read main.go") {
		t.Fatalf("the agent was told what another one only read:\n%s", got)
	}
}

// An item that does not fit is left out whole, never cut, and the note says
// where it can be read.
func TestAnyAgentLeavesOutWholeItemsAndSaysWhereTheyAre(t *testing.T) {
	dir := t.TempDir()
	long := strings.Repeat("long answer. ", 6000)
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, answer: long}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, dir, alpha, beta)
	session, _ := rig.newSession()
	rig.prompt(session, "first question")
	rig.pick(session, "beta/b1")
	rig.prompt(session, "second question")
	got := beta.prompt(0)
	store, _ := newAnyStore(dir)
	path := store.transcriptPath(session)
	anyTestContains(t, got,
		"[Left out to fit (1 of 2 items): #2. Read one only if the request needs it: "+
			"the whole conversation is in "+path+", one section per item, headed \"## #N\".]",
		"#1 · User:\nfirst question\n\n[End of the earlier conversation.")
	if strings.Contains(got, "long answer") || len(got) > anyContextBudgetBytes {
		t.Fatalf("the note holds part of the item that does not fit (%d bytes)", len(got))
	}
	file, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	anyTestContains(t, string(file), "## #1 · User\n\nfirst question\n", "## #2 · Alpha · A One\n\n"+strings.TrimSpace(long)+"\n")
}

// The note shrinks with the room left in the agent's context.
func TestAnyAgentContextBudgetFollowsTheAgentsContext(t *testing.T) {
	for _, test := range []struct {
		window, used int64
		prompt, want int
	}{
		{0, 0, 100, anyContextBudgetBytes},
		{200_000, 0, 100, anyContextBudgetBytes},
		{200_000, 120_000, 1_000, 29_000},
		{200_000, 160_000, 100, 0},
		{20_000, 0, 0, 10_000},
	} {
		if got := anyContextBudget(test.window, test.used, test.prompt); got != test.want {
			t.Errorf("budget(%d, %d, %d) = %d, want %d", test.window, test.used, test.prompt, got, test.want)
		}
	}

	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, answer: strings.Repeat("x", 2000)}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup, usage: `"used":96500,"size":130000`}
	rig := newAnyTestRig(t, t.TempDir(), alpha, beta)
	session, _ := rig.newSession()
	rig.prompt(session, "first question")
	rig.pick(session, "beta/b1")
	rig.read(func(frame anyFrame) bool {
		return strings.Contains(string(frame.Params), `"usage_update"`)
	})
	rig.prompt(session, "second question")
	got := beta.prompt(0)
	// About a thousand bytes are left: room for the question, not the answer.
	anyTestContains(t, got, "[Left out to fit (1 of 2 items): #2.", "#1 · User:\nfirst question")
	if strings.Contains(got, "xxxx") {
		t.Fatalf("the note does not fit the agent's context:\n%s", got)
	}
}

// /clear starts the conversation afresh for every agent. An agent with no
// such command is started in a new session by the router.
func TestAnyAgentClearStartsEveryAgentAfresh(t *testing.T) {
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup, commands: []string{"clear"}}
	rig := newAnyTestRig(t, t.TempDir(), alpha, beta)
	session, _ := rig.newSession()
	commands := rig.read(func(frame anyFrame) bool {
		return strings.Contains(string(frame.Params), "available_commands_update") &&
			strings.Contains(string(frame.Params), `"alpha-command"`)
	})
	anyTestContains(t, string(commands.Params), `"alpha-command"`, `{"description":"Start a new context: every agent forgets the conversation so far","name":"clear"}`)
	rig.prompt(session, "first question")

	updates := strings.Join(rig.prompt(session, "/clear"), "\n")
	anyTestContains(t, updates, `MonkeySSH, not the user.]\n\nNew context"`)
	if got := alpha.prompt(1); got != "" {
		t.Fatalf("an agent without the command was sent %q", got)
	}
	rig.prompt(session, "second question")
	if got, starts := alpha.prompt(1), alpha.started(); got != "second question" || starts != 2 {
		t.Fatalf("after a fresh start the agent was sent %q in start %d", got, starts)
	}

	// An agent with the command clears its own session and keeps running;
	// the others are told nothing from before.
	rig.pick(session, "beta/b1")
	rig.prompt(session, "third question")
	anyTestContains(t, beta.prompt(0), "#4 · User:\nsecond question")
	if strings.Contains(beta.prompt(0), "first question") {
		t.Fatalf("an agent was told what was cleared:\n%s", beta.prompt(0))
	}
	updates = strings.Join(rig.prompt(session, "/clear"), "\n")
	anyTestContains(t, updates, `New context"`)
	if got := beta.prompt(1); got != "/clear" {
		t.Fatalf("the agent's own command was sent as %q", got)
	}
	rig.pick(session, "alpha/a1")
	rig.prompt(session, "fourth question")
	if got, starts := alpha.prompt(2), alpha.started(); got != "fourth question" || starts != 3 {
		t.Fatalf("after the second fresh start the agent was sent %q in start %d", got, starts)
	}
	if starts := beta.started(); starts != 1 {
		t.Fatalf("the agent that cleared its own session started %d times", starts)
	}
}

// A chat opened again starts each agent in the session it had, so the agent
// still knows what it was told and is told only what came since.
func TestAnyAgentGoesOnInEachAgentsOwnSession(t *testing.T) {
	dir := t.TempDir()
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, caps: `"sessionCapabilities":{"resume":{}}`}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup, caps: `"loadSession":true`,
		history: []string{`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"replayed"}}`}}
	rig := newAnyTestRig(t, dir, alpha, beta)
	session, _ := rig.newSession()
	rig.prompt(session, "first question")
	rig.pick(session, "beta/b1")
	rig.prompt(session, "second question")

	restored := newAnyTestRig(t, dir, alpha, beta)
	_, updates := restored.request("session/load", fmt.Sprintf(`{"sessionId":%q,"cwd":"/tmp","mcpServers":[]}`, session))
	updates = append(updates, restored.prompt(session, "third question")...)
	if got := beta.prompt(1); got != "third question" {
		t.Fatalf("the agent that had been told everything was sent %q", got)
	}
	anyTestContains(t, beta.openedSessions(), "new load:beta-own-1")
	if shown := strings.Join(updates, "\n"); strings.Contains(shown, "replayed") {
		t.Fatalf("the client was shown what an agent replayed of its own session:\n%s", shown)
	}
	restored.pick(session, "alpha/a1")
	restored.prompt(session, "fourth question")
	got := alpha.prompt(1)
	anyTestContains(t, alpha.openedSessions(), "new resume:alpha-own-1")
	anyTestContains(t, got, "have now come back to you (Alpha)", "#3 · User:\nsecond question", "#6 · Beta · B One:\nbeta answer 2")
	if strings.Contains(got, "first question") {
		t.Fatalf("the agent was told what its own session holds:\n%s", got)
	}
}

// A chat can take over a conversation one agent had on its own: the agent
// loads it, the chat shows it, and another agent picked next is told it.
func TestAnyAgentTakesOverAnAgentsOwnConversation(t *testing.T) {
	dir := t.TempDir()
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, caps: `"loadSession":true`, history: []string{
		`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"earlier question"}}`,
		`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"earlier answer"}}`,
	}}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, dir, alpha, beta)
	const session = "alpha~native-7"
	load := fmt.Sprintf(`{"sessionId":%q,"cwd":"/tmp","mcpServers":[]}`, session)
	answer, updates := rig.request("session/load", load)
	shown := strings.Join(updates, "\n")
	anyTestContains(t, shown,
		`{"sessionId":"alpha~native-7","update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"earlier question"}}}`,
		`"text":"earlier answer"`)
	anyTestContains(t, string(answer.Result), `"currentValue":"alpha/a1"`, `"id":"effort"`)
	anyTestContains(t, alpha.openedSessions(), "load:native-7")

	// The agent it came from goes on without being told anything.
	rig.prompt(session, "next question")
	if got := alpha.prompt(0); got != "next question" {
		t.Fatalf("the agent whose conversation it is was sent %q", got)
	}
	rig.pick(session, "beta/")
	updates = rig.prompt(session, "and you?")
	anyTestContains(t, strings.Join(updates, "\n"), `Handed off: Alpha · A One → Beta · B One`)
	anyTestContains(t, beta.prompt(0),
		"#1 · User:\nearlier question\n\n#2 · Alpha · A One:\nearlier answer\n\n#3 · User:\nnext question\n\n#4 · Alpha · A One:\nalpha answer 1",
		"<block>\nand you?")

	// The chat is stored under the id it was asked for by.
	restored := newAnyTestRig(t, dir, alpha, beta)
	_, updates = restored.request("session/load", load)
	anyTestContains(t, strings.Join(updates, "\n"), `"text":"earlier question"`, `"text":"beta answer 1"`)
	if opened := alpha.openedSessions(); strings.Count(opened, "load:native-7") != 1 {
		t.Fatalf("the conversation was taken over again: %s", opened)
	}
	restored.pick(session, "alpha/a1")
	restored.prompt(session, "back to you")
	anyTestContains(t, alpha.prompt(1), "#5 · User:\nand you?", "#6 · Beta · B One:\nbeta answer 1")
	if strings.Contains(alpha.prompt(1), "earlier question") {
		t.Fatalf("the agent was told its own conversation:\n%s", alpha.prompt(1))
	}
}

// Taking over fails without leaving a chat behind when the agent cannot load
// the conversation, and that does not mark the agent as broken.
func TestAnyAgentCannotTakeOverWhatTheAgentCannotLoad(t *testing.T) {
	dir := t.TempDir()
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup, caps: `"loadSession":true`}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, dir, alpha, beta)
	for session, want := range map[string]string{
		"alpha~gone-1":  "Alpha could not load this conversation: No such session",
		"beta~native-1": "Beta cannot load an earlier conversation",
	} {
		rig.send(`{"jsonrpc":"2.0","id":%q,"method":"session/load","params":{"sessionId":%q,"cwd":"/tmp","mcpServers":[]}}`, session, session)
		if answer := rig.answer(session); answer.Error == nil || !strings.Contains(answer.Error.Message, want) {
			t.Fatalf("%s: answer = %+v", session, answer)
		}
	}
	_, result := rig.newSession()
	if strings.Contains(result, "Not available") {
		t.Fatalf("a conversation that could not be loaded marked its agent as broken: %s", result)
	}
	entries, _ := os.ReadDir(dir)
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), "adopted-") {
			t.Fatalf("a chat that did not open left %s behind", entry.Name())
		}
	}
}

func TestAnyAgentToolIDsDoNotCollideAcrossAgentsOrClear(t *testing.T) {
	toolFrame := func(title string) []byte {
		return []byte(fmt.Sprintf(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","kind":"execute","title":%q,"status":"completed"}}}`, title))
	}
	var items anyItems
	items.add(anyNoticeFrame("s1", anyNoticeAnswering+"Alpha · A One"), "s1", nil)
	items.add(toolFrame("echo alpha"), "s1", nil)
	items.add(anyNoticeFrame("s1", anyNoticeHandedOff+"Alpha · A One → Beta · B One"), "s1", nil)
	items.add(toolFrame("echo beta"), "s1", nil)
	items.add(anyNoticeFrame("s1", anyNoticeFresh), "s1", nil)
	items.add(toolFrame("echo fresh"), "s1", nil)

	if len(items.items) != 3 {
		t.Fatalf("expected 3 separate tool items, got %d", len(items.items))
	}
	if items.items[0].title != "echo alpha" || items.items[1].title != "echo beta" || items.items[2].title != "echo fresh" {
		t.Fatalf("tool titles corrupted: %q, %q, %q", items.items[0].title, items.items[1].title, items.items[2].title)
	}
}

func TestAnyContextNoteReturnsEmptyWhenBudgetSmallerThanScaffolding(t *testing.T) {
	missed := []anyNumbered{{number: 1, item: &anyItem{kind: anyItemUser}}}
	missed[0].item.text.WriteString("hello")
	if note, refers := anyContextNote(missed, "Beta", false, 0, "/tmp/transcript.md"); note != "" || refers {
		t.Fatalf("budget=0 produced non-empty note (%d bytes, refers=%v)", len(note), refers)
	}
	if note, refers := anyContextNote(missed, "Beta", false, 40, "/tmp/transcript.md"); note != "" || refers {
		t.Fatalf("budget=40 produced non-empty note (%d bytes, refers=%v)", len(note), refers)
	}
}

func TestAnyConnCallReturnsBufferedReplyOnImmediateEOF(t *testing.T) {
	c := newAnyConn(io.Discard)
	r, w := io.Pipe()
	go c.read(r, func(anyFrame, []byte) {}, func(anyFrame, []byte) {}, func(anyFrame) {})
	go func() {
		// Wait until call registers pending id, then write reply and immediately close stdout.
		for {
			c.mu.Lock()
			var id string
			for pending := range c.pending {
				id = pending
			}
			c.mu.Unlock()
			if id != "" {
				_, _ = fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%q,"result":{"ok":true}}`+"\n", id)
				_ = w.Close()
				return
			}
			time.Sleep(time.Millisecond)
		}
	}()
	for range 10 {
		result, err := c.call(context.Background(), "ping", map[string]any{})
		if err != nil {
			t.Fatalf("expected buffered reply, got error: %+v", err)
		}
		if string(result) != `{"ok":true}` {
			t.Fatalf("result = %s", result)
		}
		break
	}
}

func TestAnyAgentLoadReplaysStoredSessionTitle(t *testing.T) {
	dir := t.TempDir()
	store, err := newAnyStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	sessionID := "11111111-1111-4111-8111-111111111111"
	store.saveMeta(sessionID, anySessionMeta{
		Cwd:       "/work/MonkeySSH",
		Title:     "Fix UI Alignment And Reconnect State",
		Agent:     "alpha",
		Model:     "a1",
		UpdatedAt: time.Now().UTC(),
	})

	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	rig := newAnyTestRig(t, dir, alpha)
	_, updates := rig.request("session/load", fmt.Sprintf(`{"sessionId":%q,"cwd":"/work/MonkeySSH","mcpServers":[]}`, sessionID))
	anyTestContains(t, strings.Join(updates, "\n"),
		`"sessionUpdate":"session_info_update"`,
		`"title":"Fix UI Alignment And Reconnect State"`)
}

func TestAnyAgentAdoptReplaysSessionTitle(t *testing.T) {
	dir := t.TempDir()
	alpha := &anyTestAgent{
		id:    "alpha",
		caps:  `"loadSession":true`,
		setup: anyTestAlphaSetup,
		history: []string{
			`{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Fix the reconnect bug"}}`,
			`{"sessionUpdate":"session_info_update","title":"Adopted Conversation Title"}`,
		},
	}
	rig := newAnyTestRig(t, dir, alpha)
	_, updates := rig.request("session/load", `{"sessionId":"alpha~native-123","cwd":"/work/MonkeySSH","mcpServers":[]}`)
	anyTestContains(t, strings.Join(updates, "\n"),
		`"sessionUpdate":"session_info_update"`,
		`"title":"Adopted Conversation Title"`)
}

func TestAnyBackendSupportsSteering(t *testing.T) {
	cases := []struct {
		name    string
		meta    string
		capMeta string
		agent   string
		version string
		want    bool
	}{
		{"codex legacy", `{"steering":{"supported":true}}`, "", "@agentclientprotocol/codex-acp", "2.3.9", false},
		{"codex prerelease cutoff", `{"steering":{"supported":true}}`, "", "@agentclientprotocol/codex-acp", "2.4.0-rc.1", false},
		{"codex missing version", `{"steering":{"supported":true}}`, "", "@agentclientprotocol/codex-acp", "", false},
		{"codex supported", `{"steering":{"supported":true}}`, "", "@agentclientprotocol/codex-acp", "2.4.0", true},
		{"codex newer prerelease", `{"steering":{"supported":true}}`, "", "@agentclientprotocol/codex-acp", "2.14.0-rc.1", true},
		{"claude legacy", `{"steering":{"supported":true}}`, "", "@agentclientprotocol/claude-agent-acp", "0.63.9", false},
		{"claude supported", `{"steering":{"supported":true}}`, "", "@agentclientprotocol/claude-agent-acp", "0.64.0", true},
		{"opencode", `{"steering":{"supported":true}}`, "", "OpenCode", "2.4.4", true},
		{"muse code", `{"steering":{"supported":true,"idle":"reject"}}`, "", "@bex-co/muse-code-acp", "0.11.0", true},
		{"cap meta steering", "", `{"steering":{"supported":true}}`, "OpenCode", "2.4.4", true},
		{"bool steering", `{"steering":true}`, "", "custom", "1.0.0", true},
		{"disabled", `{"steering":{"supported":false}}`, "", "OpenCode", "2.4.4", false},
		{"absent", `{}`, "", "Copilot", "1.0.121", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := anyBackendSupportsSteering(json.RawMessage(tc.meta), json.RawMessage(tc.capMeta), tc.agent, tc.version)
			if got != tc.want {
				t.Fatalf("anyBackendSupportsSteering(%q, %q) = %v, want %v", tc.agent, tc.version, got, tc.want)
			}
		})
	}
}

func TestAnyAgentInitializeAdvertisesSteering(t *testing.T) {
	dir := t.TempDir()
	store, err := newAnyStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	inRead, inWrite := io.Pipe()
	outRead, outWrite := io.Pipe()
	router := newAnyAgentRouter(outWrite, store, func(handoffAgent, string) (*anyBackendProcess, error) {
		return nil, errors.New("unused")
	})
	done := make(chan struct{})
	go func() {
		router.serve(inRead)
		_ = outWrite.Close()
		close(done)
	}()
	t.Cleanup(func() {
		_ = inWrite.Close()
		<-done
	})
	_, _ = fmt.Fprintln(inWrite, `{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":1}}`)
	line, err := bufio.NewReader(outRead).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	anyTestContains(t, line, `"monkeymux-any-agent"`, `"steering":{"supported":true}`)
}

func TestAnyAgentNormalizesDualStackV2InitializeToV1(t *testing.T) {
	dir := t.TempDir()
	store, err := newAnyStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	alpha := &anyTestAgent{
		id:        "alpha",
		setup:     anyTestAlphaSetup,
		initExtra: `,"agentInfo":{"name":"@agentclientprotocol/claude-agent-acp","version":"0.115.0"},"_meta":{"steering":{"supported":true}}`,
	}
	agents := map[string]*anyTestAgent{"alpha": alpha}
	inRead, inWrite := io.Pipe()
	outRead, outWrite := io.Pipe()
	router := newAnyAgentRouter(outWrite, store, func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
		return agents[agent.ID].launch(), nil
	})
	done := make(chan struct{})
	go func() {
		router.serve(inRead)
		_ = outWrite.Close()
		close(done)
	}()
	t.Cleanup(func() {
		_ = inWrite.Close()
		<-done
	})

	reader := bufio.NewReader(outRead)
	write := func(line string) {
		if _, err := fmt.Fprintln(inWrite, line); err != nil {
			t.Fatal(err)
		}
	}
	readAnswer := func(id string) string {
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				t.Fatal(err)
			}
			var frame struct {
				ID json.RawMessage `json:"id"`
			}
			if json.Unmarshal([]byte(line), &frame) == nil && string(frame.ID) == id {
				return line
			}
		}
	}

	write(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":2,"info":{"name":"monkeyssh","version":"1"},"capabilities":{"_meta":{"steering":{"supported":true}}},"clientCapabilities":{"_meta":{"steering":{"supported":true}}},"clientInfo":{"name":"monkeyssh","version":"1"}}}`)
	initReply := readAnswer(`"init"`)
	anyTestContains(t, initReply, `"protocolVersion":1`, `"steering":{"supported":true}`)

	write(`{"jsonrpc":"2.0","method":"_monkeymux/any_agent/configure","params":{"agents":[{"id":"alpha","label":"Alpha","command":"alpha"}]}}`)
	write(`{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	_ = readAnswer(`"new"`)

	alpha.mu.Lock()
	if len(alpha.initRaw) != 1 {
		alpha.mu.Unlock()
		t.Fatalf("alpha init calls = %d, want 1", len(alpha.initRaw))
	}
	gotInit := alpha.initRaw[0]
	alpha.mu.Unlock()

	var req struct {
		Params map[string]json.RawMessage `json:"params"`
	}
	if err := json.Unmarshal([]byte(gotInit), &req); err != nil {
		t.Fatalf("unmarshal backend initialize: %v", err)
	}
	if string(req.Params["protocolVersion"]) != "1" {
		t.Fatalf("backend protocolVersion = %s, want 1", req.Params["protocolVersion"])
	}
	if _, hasInfo := req.Params["info"]; hasInfo {
		t.Fatalf("backend initialize unexpectedly kept v2 info: %s", gotInit)
	}
	if _, hasCaps := req.Params["capabilities"]; hasCaps {
		t.Fatalf("backend initialize unexpectedly kept v2 capabilities: %s", gotInit)
	}
	anyTestContains(t, string(req.Params["clientCapabilities"]), `"steering":{"supported":true}`)
}

func TestAnyAgentSteeringTargetsActiveTurnAndRecordsHistory(t *testing.T) {
	dir := t.TempDir()
	hold := make(chan struct{})
	started := make(chan struct{}, 1)
	alpha := &anyTestAgent{
		id:            "alpha",
		setup:         anyTestAlphaSetup,
		initExtra:     `,"agentInfo":{"name":"OpenCode","version":"2.4.4"},"_meta":{"steering":{"supported":true}}`,
		holdPrompt:    hold,
		promptStarted: started,
	}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, dir, alpha, beta)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}
	sessionID := createdResult.SessionID

	// Steering while idle returns promptRequired without calling the backend.
	idleResp, _ := rig.request("_session/steering", fmt.Sprintf(
		`{"sessionId":%q,"prompt":[{"type":"text","text":"too early"}]}`, sessionID))
	anyTestContains(t, string(idleResp.Result), `"outcome":"promptRequired"`, `"reason":"noRunningTurn"`)

	// Start a turn on alpha and hold it open.
	rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"start work"}]}}`, sessionID)
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("alpha did not receive prompt")
	}

	// Switch the model picker to beta while alpha's turn is still running.
	rig.send(`{"jsonrpc":"2.0","id":"sw","method":"session/set_config_option","params":{"sessionId":%q,"configId":%q,"value":"beta/b1"}}`, sessionID, anyAgentModelOption)
	rig.answer("sw")

	// Steer mid-turn with text and an image alpha cannot read.
	rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"focus on tests"},{"type":"image","mimeType":"image/png","data":"AA=="}]}}`, sessionID)
	steerAnswer := rig.answer("st1")
	anyTestContains(t, string(steerAnswer.Result), `"outcome":"injected"`)

	alpha.mu.Lock()
	if len(alpha.steers) != 1 {
		alpha.mu.Unlock()
		t.Fatalf("alpha steers = %d, want 1", len(alpha.steers))
	}
	steerText := alpha.steers[0]
	steerRaw := alpha.steerRaw[0]
	alpha.mu.Unlock()
	anyTestContains(t, steerText, "focus on tests", "[The user attached an image, which Alpha cannot read.]")
	anyTestContains(t, steerRaw, `"sessionId":"alpha-own-1"`, `"idleBehavior":"promptRequired"`)

	beta.mu.Lock()
	if len(beta.steers) != 0 {
		beta.mu.Unlock()
		t.Fatalf("beta unexpectedly received steer: %v", beta.steers)
	}
	beta.mu.Unlock()

	close(hold)
	rig.answer("p1")

	// The next turn goes to beta, which should see the steered message in its handoff context.
	rig.request("session/prompt", fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":"continue"}]}`, sessionID))
	anyTestContains(t, beta.prompt(0), "focus on tests", "start work")
}

func TestAnyAgentSteeringDeclinesUnsupportedAndLegacyBackends(t *testing.T) {
	for _, tc := range []struct {
		name      string
		initExtra string
	}{
		{"unsupported", `,"agentInfo":{"name":"Pi","version":"1.0.0"}`},
		{"legacy codex", `,"agentInfo":{"name":"@agentclientprotocol/codex-acp","version":"2.3.9"},"_meta":{"steering":{"supported":true}}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			hold := make(chan struct{})
			started := make(chan struct{}, 1)
			alpha := &anyTestAgent{
				id:            "alpha",
				setup:         anyTestAlphaSetup,
				initExtra:     tc.initExtra,
				holdPrompt:    hold,
				promptStarted: started,
			}
			rig := newAnyTestRig(t, dir, alpha)
			created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
			var createdResult struct {
				SessionID string `json:"sessionId"`
			}
			if err := json.Unmarshal(created.Result, &createdResult); err != nil {
				t.Fatal(err)
			}
			rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"work"}]}}`, createdResult.SessionID)
			select {
			case <-started:
			case <-time.After(5 * time.Second):
				t.Fatal("alpha did not receive prompt")
			}
			rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"nudge"}]}}`, createdResult.SessionID)
			steerAnswer := rig.answer("st1")
			anyTestContains(t, string(steerAnswer.Result), `"outcome":"promptRequired"`, `"reason":"unsupported"`)
			alpha.mu.Lock()
			gotSteers := len(alpha.steers)
			alpha.mu.Unlock()
			if gotSteers != 0 {
				t.Fatalf("backend received %d steers, want 0", gotSteers)
			}
			close(hold)
			rig.answer("p1")
		})
	}
}

func TestAnyAgentConcurrentPromptSteeringForCopilotAndAntigravity(t *testing.T) {
	for _, tc := range []struct {
		name      string
		agentID   string
		initExtra string
		// steerFirst settles S1 before P1 to verify out-of-order settlement.
		steerFirst bool
	}{
		{
			name:      "copilot settles P1 then S1",
			agentID:   "copilot",
			initExtra: `,"agentInfo":{"name":"github-copilot","version":"1.0.121"}`,
		},
		{
			name:       "antigravity settles S1 then P1",
			agentID:    "antigravity",
			initExtra:  `,"agentInfo":{"name":"Antigravity ACP Server","version":"1.0.0"}`,
			steerFirst: true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			gate1 := make(chan struct{})
			gate2 := make(chan struct{})
			started := make(chan struct{}, 2)
			agent := &anyTestAgent{
				id:                tc.agentID,
				setup:             anyTestAlphaSetup,
				initExtra:         tc.initExtra,
				promptGates:       []chan struct{}{gate1, gate2},
				promptStopReasons: []string{"cancelled", "end_turn"},
				promptStarted:     started,
			}
			rig := newAnyTestRig(t, dir, agent)
			created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
			var createdResult struct {
				SessionID string `json:"sessionId"`
			}
			if err := json.Unmarshal(created.Result, &createdResult); err != nil {
				t.Fatal(err)
			}

			rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"initial work"}]}}`, createdResult.SessionID)
			select {
			case <-started:
			case <-time.After(5 * time.Second):
				t.Fatal("agent did not receive initial prompt")
			}

			rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"focus on tests"}]}}`, createdResult.SessionID)
			steerAnswer := rig.answer("st1")
			anyTestContains(t, string(steerAnswer.Result), `"outcome":"injected"`)

			select {
			case <-started:
			case <-time.After(5 * time.Second):
				t.Fatal("agent did not receive concurrent steer session/prompt")
			}

			if tc.steerFirst {
				close(gate2)
				time.Sleep(20 * time.Millisecond)
				close(gate1)
			} else {
				close(gate1)
				time.Sleep(20 * time.Millisecond)
				close(gate2)
			}
			promptAnswer := rig.answer("p1")
			anyTestContains(t, string(promptAnswer.Result), `"stopReason":"end_turn"`)

			agent.mu.Lock()
			gotCancels := agent.cancels
			gotPrompts := slices.Clone(agent.prompts)
			gotSteers := len(agent.steers)
			agent.mu.Unlock()
			if gotCancels != 0 {
				t.Fatalf("backend received %d session/cancel notifications, want 0", gotCancels)
			}
			if gotSteers != 0 {
				t.Fatalf("backend received %d _session/steering requests, want 0", gotSteers)
			}
			if !slices.Equal(gotPrompts, []string{"initial work", "focus on tests"}) {
				t.Fatalf("backend prompts = %v, want [initial work, focus on tests]", gotPrompts)
			}
		})
	}
}

func TestAnyAgentAntigravityDeclinesSteerDuringPendingPermission(t *testing.T) {
	dir := t.TempDir()
	hold := make(chan struct{})
	started := make(chan struct{}, 2)
	permSent := make(chan struct{}, 1)
	agy := &anyTestAgent{
		id:             "antigravity",
		setup:          anyTestAlphaSetup,
		initExtra:      `,"agentInfo":{"name":"Antigravity ACP Server","version":"1.0.0"}`,
		ask:            true,
		holdPrompt:     hold,
		promptStarted:  started,
		permissionSent: permSent,
	}
	rig := newAnyTestRig(t, dir, agy)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}

	rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"run tool"}]}}`, createdResult.SessionID)
	select {
	case <-permSent:
	case <-time.After(5 * time.Second):
		t.Fatal("antigravity did not send permission request")
	}
	// Wait until the router has forwarded the permission request (so a.routes holds it).
	var permID json.RawMessage
	deadline := time.After(5 * time.Second)
	for len(permID) == 0 {
		select {
		case frame := <-rig.frames:
			if frame.Method == "session/request_permission" {
				permID = frame.ID
			}
		case <-deadline:
			t.Fatal("client did not receive routed permission request")
		}
	}

	rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"wait"}]}}`, createdResult.SessionID)
	steerAnswer := rig.answer("st1")
	anyTestContains(t, string(steerAnswer.Result), `"outcome":"promptRequired"`, `"reason":"pendingRequest"`)
	if strings.Contains(string(steerAnswer.Result), `"unsupported"`) {
		t.Fatalf("unexpected unsupported reason: %s", steerAnswer.Result)
	}

	// Answer the permission request and release the turn.
	rig.send(`{"jsonrpc":"2.0","id":%s,"result":{"outcome":"approved"}}`, permID)
	close(hold)
	rig.answer("p1")

	agy.mu.Lock()
	gotPrompts := slices.Clone(agy.prompts)
	gotCancels := agy.cancels
	agy.mu.Unlock()
	if len(gotPrompts) != 1 || gotCancels != 0 {
		t.Fatalf("prompts=%v cancels=%d, want 1 prompt and 0 cancels", gotPrompts, gotCancels)
	}
}

func TestAnyAgentConcurrentPromptSteerEdgeCases(t *testing.T) {
	t.Run("blocked write cancels and unblocks stop", func(t *testing.T) {
		dir := t.TempDir()
		holdPrompt := make(chan struct{})
		started := make(chan struct{}, 1)
		blockInput := make(chan struct{})
		t.Cleanup(func() { close(blockInput) })
		copilot := &anyTestAgent{
			id:                    "copilot",
			setup:                 anyTestAlphaSetup,
			initExtra:             `,"agentInfo":{"name":"copilot-cli","version":"1.0.0"}`,
			holdPrompt:            holdPrompt,
			promptStarted:         started,
			blockInputAfterPrompt: blockInput,
		}
		rig := newAnyTestRig(t, dir, copilot)
		created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil {
			t.Fatal(err)
		}
		rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"work"}]}}`, createdResult.SessionID)
		<-started

		savedWait := anyAgentSteerWait
		anyAgentSteerWait = 60 * time.Millisecond
		t.Cleanup(func() { anyAgentSteerWait = savedWait })
		rig.send(`{"jsonrpc":"2.0","id":"st-blocked","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"blocked"}]}}`, createdResult.SessionID)
		resp := rig.answer("st-blocked")
		if resp.Error == nil || resp.Error.Code != -32800 {
			t.Fatalf("blocked-write steer = %+v, want error code -32800", resp)
		}
		// Sending session/cancel afterwards must not hang on writeSem.
		rig.send(`{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":%q}}`, createdResult.SessionID)
		close(holdPrompt)
		rig.answer("p1")
	})

	t.Run("rejected steer surfaces error and stays out of handoff", func(t *testing.T) {
		dir := t.TempDir()
		gate1 := make(chan struct{})
		started := make(chan struct{}, 2)
		agy := &anyTestAgent{
			id:                    "antigravity",
			setup:                 anyTestAlphaSetup,
			initExtra:             `,"agentInfo":{"name":"Antigravity ACP Server","version":"1.0.0"}`,
			promptGates:           []chan struct{}{gate1},
			promptErrors:          []int{0, -32603},
			promptBurstAfterError: "original turn output after rejection",
			promptStarted:         started,
		}
		beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
		rig := newAnyTestRig(t, dir, agy, beta)
		created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil {
			t.Fatal(err)
		}
		rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"first"}]}}`, createdResult.SessionID)
		<-started

		rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"rejected instruction"}]}}`, createdResult.SessionID)
		anyTestContains(t, string(rig.answer("st1").Result), `"outcome":"injected"`)
		<-started // steer reached backend and emitted -32603 + output burst in one write

		close(gate1)
		p1Answer := rig.answer("p1")
		if p1Answer.Error == nil || p1Answer.Error.Code != -32603 {
			t.Fatalf("p1 answer = %+v, want -32603 error surfacing rejected steer", p1Answer)
		}

		// Switch to beta and verify the rejected steer is not in handoff history.
		rig.request("session/set_config_option", fmt.Sprintf(`{"sessionId":%q,"configId":%q,"value":"beta/b1"}`, createdResult.SessionID, anyAgentModelOption))
		rig.request("session/prompt", fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":"continue"}]}`, createdResult.SessionID))
		beta.mu.Lock()
		gotBeta := strings.Join(beta.prompts, "\n")
		beta.mu.Unlock()
		if strings.Contains(gotBeta, "rejected instruction") {
			t.Fatalf("rejected steer leaked into handoff history:\n%s", gotBeta)
		}
		if !strings.Contains(gotBeta, "original turn output after rejection") {
			t.Fatalf("original turn output missing from handoff history:\n%s", gotBeta)
		}
	})

	t.Run("flushed steer retracts from session log and handoff on pre-admission rejection", func(t *testing.T) {
		dir := t.TempDir()
		gateP1 := make(chan struct{})
		gateS1 := make(chan struct{})
		started := make(chan struct{}, 2)
		copilot := &anyTestAgent{
			id:                     "copilot",
			setup:                  anyTestAlphaSetup,
			initExtra:              `,"agentInfo":{"name":"copilot-cli","version":"1.0.0"}`,
			promptGates:            []chan struct{}{gateP1, gateS1},
			promptErrors:           []int{0, -32602},
			promptBurstBeforeError: "original output before rejection",
			promptStarted:          started,
		}
		beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
		rig := newAnyTestRig(t, dir, copilot, beta)
		created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil {
			t.Fatal(err)
		}
		rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"first"}]}}`, createdResult.SessionID)
		<-started

		rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"rejected after output"}]}}`, createdResult.SessionID)
		// The backend can emit the chunk before the router acknowledges S1.
		// Observe both in one pass so neither read discards the other frame.
		var injected, sawOutput bool
		rig.readWithin(2*time.Second, func(frame anyFrame) bool {
			switch {
			case frame.Method == "" && string(frame.ID) == `"st1"`:
				anyTestContains(t, string(frame.Result), `"outcome":"injected"`)
				injected = true
			case frame.Method == "session/update" && strings.Contains(string(frame.Params), copilot.promptBurstBeforeError):
				sawOutput = true
			}
			return injected && sawOutput
		})

		rig.router.mu.Lock()
		session := rig.router.sessions[createdResult.SessionID]
		turn := session.turn.concurrentTurn
		flushed := len(turn.flushed)
		rig.router.mu.Unlock()
		if flushed != 1 {
			t.Fatalf("flushed steers before rejection = %d, want 1", flushed)
		}

		// Reject S1 with -32602 (pre-admission protocol error), then let P1 finish.
		close(gateS1)
		waitUntil(t, 2*time.Second, 5*time.Millisecond, func() bool {
			rig.router.mu.Lock()
			defer rig.router.mu.Unlock()
			return turn.inFlight == 1
		}, func() {
			t.Fatal("steer rejection did not settle while the original prompt was pending")
		})
		close(gateP1)
		p1Answer := rig.answer("p1")
		if p1Answer.Error != nil {
			t.Fatalf("p1 answer = %+v, want original prompt success preserved on pre-admission steer error", p1Answer)
		}

		// Verify the rejected steer was retracted from the persisted session log
		// and in-memory item count stays aligned with stored frames.
		updates, err := rig.router.store.updates(createdResult.SessionID)
		if err != nil {
			t.Fatal(err)
		}
		var storedText strings.Builder
		for _, u := range updates {
			storedText.Write(u)
			storedText.WriteByte('\n')
		}
		if strings.Contains(storedText.String(), "rejected after output") {
			t.Fatalf("rejected steer survived in persisted session log:\n%s", storedText.String())
		}
		if !strings.Contains(storedText.String(), "original output before rejection") {
			t.Fatalf("original turn output missing from persisted session log:\n%s", storedText.String())
		}
		rig.router.mu.Lock()
		inMemoryFrames := session.items.frames
		rig.router.mu.Unlock()
		if inMemoryFrames != len(updates) {
			t.Fatalf("session.items.frames = %d, stored updates = %d", inMemoryFrames, len(updates))
		}

		// Switch to beta and verify the rejected steer is absent from handoff history.
		rig.request("session/set_config_option", fmt.Sprintf(`{"sessionId":%q,"configId":%q,"value":"beta/b1"}`, createdResult.SessionID, anyAgentModelOption))
		rig.request("session/prompt", fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":"continue"}]}`, createdResult.SessionID))
		beta.mu.Lock()
		gotBeta := strings.Join(beta.prompts, "\n")
		beta.mu.Unlock()
		if strings.Contains(gotBeta, "rejected after output") {
			t.Fatalf("rejected steer leaked into handoff history:\n%s", gotBeta)
		}
		if !strings.Contains(gotBeta, "original output before rejection") {
			t.Fatalf("original turn output missing from handoff history:\n%s", gotBeta)
		}
	})

	t.Run("response-only steers publish in dispatch order when completing in reverse", func(t *testing.T) {
		for _, tc := range []struct {
			name      string
			s1Err     int
			s2Err     int
			wantS1    bool
			wantP1Err int
		}{
			{name: "both succeed", wantS1: true},
			{name: "earlier fails after later succeeds", s1Err: -32603, wantS1: false},
			{name: "later cancelled behind provisional steer stays persisted", s2Err: -32800, wantS1: true, wantP1Err: -32800},
		} {
			t.Run(tc.name, func(t *testing.T) {
				dir := t.TempDir()
				gateP1 := make(chan struct{})
				gateS1 := make(chan struct{})
				gateS2 := make(chan struct{})
				started := make(chan struct{}, 3)
				copilot := &anyTestAgent{
					id:             "copilot",
					setup:          anyTestAlphaSetup,
					initExtra:      `,"agentInfo":{"name":"copilot-cli","version":"1.0.0"}`,
					promptGates:    []chan struct{}{gateP1, gateS1, gateS2},
					promptErrors:   []int{0, tc.s1Err, tc.s2Err},
					promptNoOutput: []bool{true, true, true},
					promptStarted:  started,
				}
				beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
				rig := newAnyTestRig(t, dir, copilot, beta)
				created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
				var createdResult struct {
					SessionID string `json:"sessionId"`
				}
				if err := json.Unmarshal(created.Result, &createdResult); err != nil {
					t.Fatal(err)
				}
				rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"first"}]}}`, createdResult.SessionID)
				<-started

				rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"steer one"}]}}`, createdResult.SessionID)
				anyTestContains(t, string(rig.answer("st1").Result), `"outcome":"injected"`)
				<-started

				rig.send(`{"jsonrpc":"2.0","id":"st2","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"steer two"}]}}`, createdResult.SessionID)
				anyTestContains(t, string(rig.answer("st2").Result), `"outcome":"injected"`)
				<-started

				session := rig.router.sessions[createdResult.SessionID]
				rig.router.mu.Lock()
				turn := session.turn.concurrentTurn
				rig.router.mu.Unlock()

				// Release S2 before S1 and wait for S2's settlement before releasing S1.
				close(gateS2)
				deadline := time.Now().Add(2 * time.Second)
				for time.Now().Before(deadline) {
					rig.router.mu.Lock()
					inFlight := turn.inFlight
					rig.router.mu.Unlock()
					if inFlight == 2 {
						break
					}
					time.Sleep(5 * time.Millisecond)
				}
				close(gateS1)
				close(gateP1)
				p1Resp := rig.answer("p1")
				if tc.wantP1Err == 0 {
					if p1Resp.Error != nil {
						t.Fatalf("p1 answer = %+v, want S2 success as latest outcome", p1Resp)
					}
				} else if p1Resp.Error == nil || p1Resp.Error.Code != tc.wantP1Err {
					t.Fatalf("p1 answer = %+v, want error code %d", p1Resp, tc.wantP1Err)
				}

				updates, err := rig.router.store.updates(createdResult.SessionID)
				if err != nil {
					t.Fatal(err)
				}
				var storedText strings.Builder
				for _, u := range updates {
					storedText.Write(u)
					storedText.WriteByte('\n')
				}
				if !strings.Contains(storedText.String(), "steer two") {
					t.Fatalf("steer two missing from persisted session log:\n%s", storedText.String())
				}

				rig.request("session/set_config_option", fmt.Sprintf(`{"sessionId":%q,"configId":%q,"value":"beta/b1"}`, createdResult.SessionID, anyAgentModelOption))
				rig.request("session/prompt", fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":"continue"}]}`, createdResult.SessionID))
				beta.mu.Lock()
				gotBeta := strings.Join(beta.prompts, "\n")
				beta.mu.Unlock()
				idxS1 := strings.Index(gotBeta, "steer one")
				idxS2 := strings.Index(gotBeta, "steer two")
				if idxS2 < 0 {
					t.Fatalf("steer two missing from handoff history:\n%s", gotBeta)
				}
				if tc.wantS1 {
					if idxS1 < 0 || idxS1 >= idxS2 {
						t.Fatalf("want steer one before steer two in handoff history (idxS1=%d idxS2=%d):\n%s", idxS1, idxS2, gotBeta)
					}
				} else if idxS1 >= 0 {
					t.Fatalf("rejected steer one leaked into handoff history:\n%s", gotBeta)
				}
			})
		}
	})

	t.Run("removeUserMessage keeps agent entries separate across New context boundary", func(t *testing.T) {
		var items anyItems
		backendA := &anyBackend{}
		backendB := &anyBackend{}
		items.add(anyNoticeFrame("s1", anyNoticeAnswering+"Alpha"), "s1", backendA)
		items.add(anyUpdateFrame("s1", "agent_message_chunk", "", anyTextBlock("before reset")), "s1", backendA)
		items.add(anyNoticeFrame("s1", anyNoticeFresh), "s1", nil)
		startFrame := items.frames
		items.add(anyUpdateFrame("s1", "user_message_chunk", "steer-retract", anyTextBlock("rejected steer")), "s1", backendA)
		items.add(anyUpdateFrame("s1", "agent_message_chunk", "", anyTextBlock("after reset")), "s1", backendA)

		items.removeUserMessage("steer-retract", startFrame, 1)

		missed := items.missed(backendB)
		if len(missed) != 1 || missed[0].item.text.String() != "after reset" {
			t.Fatalf("missed after boundary retraction = %+v, want single post-reset item", missed)
		}
	})

	t.Run("reused steer request ID stays cancellable after prior steer finishes", func(t *testing.T) {
		dir := t.TempDir()
		gateP1 := make(chan struct{})
		gateS1 := make(chan struct{})
		started := make(chan struct{}, 2)
		copilot := &anyTestAgent{
			id:            "copilot",
			setup:         anyTestAlphaSetup,
			initExtra:     `,"agentInfo":{"name":"copilot-cli","version":"1.0.0"}`,
			promptGates:   []chan struct{}{gateP1, gateS1},
			promptStarted: started,
		}
		rig := newAnyTestRig(t, dir, copilot)
		created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil {
			t.Fatal(err)
		}
		rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"first"}]}}`, createdResult.SessionID)
		<-started

		rig.send(`{"jsonrpc":"2.0","id":"steer-reuse","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"steer one"}]}}`, createdResult.SessionID)
		anyTestContains(t, string(rig.answer("steer-reuse").Result), `"outcome":"injected"`)
		<-started

		session := rig.router.sessions[createdResult.SessionID]
		rig.router.mu.Lock()
		backend := session.turn
		turn := backend.concurrentTurn
		rig.router.mu.Unlock()

		// Pause S2 before it writes by holding writeSem, then reuse the same ID.
		<-backend.conn.writeSem
		defer func() {
			select {
			case backend.conn.writeSem <- struct{}{}:
			default:
			}
		}()
		rig.send(`{"jsonrpc":"2.0","id":"steer-reuse","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"steer two"}]}}`, createdResult.SessionID)
		key := acpRequestKey(json.RawMessage(`"steer-reuse"`))
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			rig.router.mu.Lock()
			registered := rig.router.steers[key] != nil
			rig.router.mu.Unlock()
			if registered {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}

		// Finish S1 so its worker exits and runs its deferred endSteer.
		close(gateS1)
		deadline = time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			rig.router.mu.Lock()
			inFlight := turn.inFlight
			rig.router.mu.Unlock()
			if inFlight == 1 {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}

		// $/cancel_request for the reused ID must still cancel S2.
		rig.send(`{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":"steer-reuse"}}`)
		s2Resp := rig.answer("steer-reuse")
		if s2Resp.Error == nil || s2Resp.Error.Code != -32800 {
			t.Fatalf("reused-ID steer answer = %+v, want -32800", s2Resp)
		}
		backend.conn.writeSem <- struct{}{}
		close(gateP1)
		rig.answer("p1")
	})

	t.Run("stop cannot be overtaken by earlier steer", func(t *testing.T) {
		dir := t.TempDir()
		gate1 := make(chan struct{})
		started := make(chan struct{}, 2)
		copilot := &anyTestAgent{
			id:            "copilot",
			setup:         anyTestAlphaSetup,
			initExtra:     `,"agentInfo":{"name":"copilot-cli","version":"1.0.0"}`,
			promptGates:   []chan struct{}{gate1},
			promptStarted: started,
		}
		rig := newAnyTestRig(t, dir, copilot)
		created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil {
			t.Fatal(err)
		}
		rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"first"}]}}`, createdResult.SessionID)
		<-started

		// Hold writeSem briefly while sending steer followed immediately by Stop
		// so the client reader processes Stop before steer writes.
		session := rig.router.sessions[createdResult.SessionID]
		rig.router.mu.Lock()
		backend := session.turn
		rig.router.mu.Unlock()
		<-backend.conn.writeSem
		rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"after stop"}]}}`, createdResult.SessionID)
		rig.send(`{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":%q}}`, createdResult.SessionID)
		// Wait until session.cancelled increments on the reader goroutine, then release writeSem.
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			rig.router.mu.Lock()
			cancelled := session.cancelled
			rig.router.mu.Unlock()
			if cancelled > 0 {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		backend.conn.writeSem <- struct{}{}

		stResp := rig.answer("st1")
		if stResp.Error == nil || stResp.Error.Code != -32800 {
			t.Fatalf("steer overtaken by stop = %+v, want -32800", stResp)
		}
		close(gate1)
		rig.answer("p1")

		copilot.mu.Lock()
		gotPrompts := slices.Clone(copilot.prompts)
		copilot.mu.Unlock()
		if !slices.Equal(gotPrompts, []string{"first"}) {
			t.Fatalf("backend prompts = %v, want only [first] after Stop", gotPrompts)
		}
	})

	t.Run("fresh command clear returns promptRequired", func(t *testing.T) {
		dir := t.TempDir()
		gate1 := make(chan struct{})
		started := make(chan struct{}, 2)
		copilot := &anyTestAgent{
			id:            "copilot",
			setup:         anyTestAlphaSetup,
			initExtra:     `,"agentInfo":{"name":"copilot-cli","version":"1.0.0"}`,
			promptGates:   []chan struct{}{gate1},
			promptStarted: started,
		}
		rig := newAnyTestRig(t, dir, copilot)
		created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil {
			t.Fatal(err)
		}
		rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"work"}]}}`, createdResult.SessionID)
		<-started

		rig.send(`{"jsonrpc":"2.0","id":"st-clear","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"/clear"}]}}`, createdResult.SessionID)
		resp := rig.answer("st-clear")
		anyTestContains(t, string(resp.Result), `"outcome":"promptRequired"`, `"reason":"freshCommand"`)
		close(gate1)
		rig.answer("p1")

		copilot.mu.Lock()
		gotPrompts := slices.Clone(copilot.prompts)
		copilot.mu.Unlock()
		if !slices.Equal(gotPrompts, []string{"work"}) {
			t.Fatalf("backend prompts = %v, want only [work]", gotPrompts)
		}
	})
}

func TestAnyAgentSteeringHonorsCancelAndTimeout(t *testing.T) {
	dir := t.TempDir()
	holdPrompt := make(chan struct{})
	promptStarted := make(chan struct{}, 1)
	holdSteer := make(chan struct{})
	steerReceived := make(chan struct{}, 2)
	alpha := &anyTestAgent{
		id:            "alpha",
		setup:         anyTestAlphaSetup,
		initExtra:     `,"agentInfo":{"name":"OpenCode","version":"2.4.4"},"_meta":{"steering":{"supported":true}}`,
		holdPrompt:    holdPrompt,
		promptStarted: promptStarted,
		holdSteer:     holdSteer,
		steerReceived: steerReceived,
	}
	rig := newAnyTestRig(t, dir, alpha)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}
	sessionID := createdResult.SessionID

	rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"work"}]}}`, sessionID)
	<-promptStarted

	// Client cancellation unblocks the wait and reports -32800 (no auto-retry).
	rig.send(`{"jsonrpc":"2.0","id":"st-cancel","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"nudge 1"}]}}`, sessionID)
	<-steerReceived
	rig.send(`{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":"st-cancel"}}`)
	cancelled := rig.answer("st-cancel")
	if cancelled.Error == nil || cancelled.Error.Code != -32800 {
		t.Fatalf("cancelled steer = %+v, want error code -32800", cancelled)
	}

	// Timeout bounds an unacknowledged steer and reports -32800.
	savedWait := anyAgentSteerWait
	anyAgentSteerWait = 40 * time.Millisecond
	t.Cleanup(func() { anyAgentSteerWait = savedWait })
	rig.send(`{"jsonrpc":"2.0","id":"st-timeout","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"nudge 2"}]}}`, sessionID)
	timedOut := rig.answer("st-timeout")
	if timedOut.Error == nil || timedOut.Error.Code != -32800 {
		t.Fatalf("timed-out steer = %+v, want error code -32800", timedOut)
	}

	close(holdSteer)
	close(holdPrompt)
	rig.answer("p1")
}

func TestAnyAgentSteeringReportsBackendExitAsCancelled(t *testing.T) {
	dir := t.TempDir()
	holdPrompt := make(chan struct{})
	promptStarted := make(chan struct{}, 1)
	alpha := &anyTestAgent{
		id:            "alpha",
		setup:         anyTestAlphaSetup,
		initExtra:     `,"agentInfo":{"name":"OpenCode","version":"2.4.4"},"_meta":{"steering":{"supported":true}}`,
		holdPrompt:    holdPrompt,
		promptStarted: promptStarted,
		exitOnSteer:   true,
	}
	rig := newAnyTestRig(t, dir, alpha)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}
	rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"work"}]}}`, createdResult.SessionID)
	<-promptStarted

	rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"nudge"}]}}`, createdResult.SessionID)
	resp := rig.answer("st1")
	if resp.Error == nil || resp.Error.Code != -32800 {
		t.Fatalf("stopped steer = %+v, want error code -32800", resp)
	}
	close(holdPrompt)
	rig.answer("p1")
}

func TestAnyAgentSteeringStoresBlocksBeforeFollowingOutput(t *testing.T) {
	dir := t.TempDir()
	holdPrompt := make(chan struct{})
	promptStarted := make(chan struct{}, 1)
	alpha := &anyTestAgent{
		id:              "alpha",
		setup:           anyTestAlphaSetup,
		initExtra:       `,"agentInfo":{"name":"OpenCode","version":"2.4.4"},"_meta":{"steering":{"supported":true}}`,
		holdPrompt:      holdPrompt,
		promptStarted:   promptStarted,
		steerAfterReply: "output after steer",
	}
	rig := newAnyTestRig(t, dir, alpha)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}
	sessionID := createdResult.SessionID

	rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"start"}]}}`, sessionID)
	<-promptStarted

	rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"steer part 1"},{"type":"text","text":"steer part 2"}]}}`, sessionID)
	resp := rig.answer("st1")
	anyTestContains(t, string(resp.Result), `"outcome":"injected"`)

	close(holdPrompt)
	rig.answer("p1")

	// Reopen the stored session and check that both steered blocks appear
	// contiguously before the agent output that followed the injected reply.
	reopened := newAnyTestRig(t, dir, &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup})
	_, updates := reopened.request("session/load", fmt.Sprintf(`{"sessionId":%q,"cwd":"/repo","mcpServers":[]}`, sessionID))
	joined := strings.Join(updates, "\n")
	i1 := strings.Index(joined, "steer part 1")
	i2 := strings.Index(joined, "steer part 2")
	iOut := strings.Index(joined, "output after steer")
	if i1 < 0 || i2 < 0 || iOut < 0 || !(i1 < i2 && i2 < iOut) {
		t.Fatalf("unexpected replay order (part1=%d part2=%d out=%d):\n%s", i1, i2, iOut, joined)
	}
}

func TestAnyAgentSteeringDoesNotAdvanceSeenPastUndeliveredContext(t *testing.T) {
	dir := t.TempDir()
	holdPrompt := make(chan struct{})
	promptStarted := make(chan struct{}, 1)
	alpha := &anyTestAgent{
		id:        "alpha",
		setup:     anyTestAlphaSetup,
		initExtra: `,"agentInfo":{"name":"OpenCode","version":"2.4.4"},"_meta":{"steering":{"supported":true}}`,
		commands:  []string{"status"},
	}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup, answer: "beta did important work"}
	rig := newAnyTestRig(t, dir, alpha, beta)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}
	sessionID := createdResult.SessionID
	rig.read(func(frame anyFrame) bool {
		return strings.Contains(string(frame.Params), "available_commands_update") &&
			strings.Contains(string(frame.Params), `"status"`)
	})

	// Beta runs the first turn while alpha has not joined yet.
	rig.request("session/set_config_option", fmt.Sprintf(`{"sessionId":%q,"configId":%q,"value":"beta/b1"}`, sessionID, anyAgentModelOption))
	rig.request("session/prompt", fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":"beta prompt"}]}`, sessionID))

	// Switch to alpha and run a slash-command turn (which skips the handoff note)
	// with a mid-turn steer.
	rig.request("session/set_config_option", fmt.Sprintf(`{"sessionId":%q,"configId":%q,"value":"alpha/a1"}`, sessionID, anyAgentModelOption))
	alpha.mu.Lock()
	alpha.holdPrompt = holdPrompt
	alpha.promptStarted = promptStarted
	alpha.mu.Unlock()

	rig.send(`{"jsonrpc":"2.0","id":"p-cmd","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"/status"}]}}`, sessionID)
	<-promptStarted
	rig.send(`{"jsonrpc":"2.0","id":"st1","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"steer during command"}]}}`, sessionID)
	anyTestContains(t, string(rig.answer("st1").Result), `"outcome":"injected"`)
	close(holdPrompt)
	rig.answer("p-cmd")

	// On the next normal prompt, alpha must still receive beta's earlier turn
	// in its handoff note, without re-receiving its own steered message.
	alpha.mu.Lock()
	alpha.holdPrompt = nil
	alpha.promptStarted = nil
	alpha.mu.Unlock()
	rig.request("session/prompt", fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":"now continue"}]}`, sessionID))
	got := alpha.prompt(1)
	anyTestContains(t, got, "beta prompt", "beta did important work")
	if strings.Contains(got, "steer during command") {
		t.Fatalf("alpha handoff note unexpectedly repeated its own steer:\n%s", got)
	}
}

func TestAnyAgentSteeringCancelsBlockedWrite(t *testing.T) {
	dir := t.TempDir()
	holdPrompt := make(chan struct{})
	promptStarted := make(chan struct{}, 1)
	blockInput := make(chan struct{})
	t.Cleanup(func() { close(blockInput) })
	alpha := &anyTestAgent{
		id:                    "alpha",
		setup:                 anyTestAlphaSetup,
		initExtra:             `,"agentInfo":{"name":"OpenCode","version":"2.4.4"},"_meta":{"steering":{"supported":true}}`,
		holdPrompt:            holdPrompt,
		promptStarted:         promptStarted,
		blockInputAfterPrompt: blockInput,
	}
	rig := newAnyTestRig(t, dir, alpha)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}
	sessionID := createdResult.SessionID

	rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"work"}]}}`, sessionID)
	<-promptStarted

	// The backend stopped reading its stdin pipe, so writing the steer blocks.
	// Client cancellation must still return -32800 promptly and close the stalled stream.
	savedWait := anyAgentSteerWait
	anyAgentSteerWait = 60 * time.Millisecond
	t.Cleanup(func() { anyAgentSteerWait = savedWait })
	rig.send(`{"jsonrpc":"2.0","id":"st-blocked","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"blocked write"}]}}`, sessionID)
	resp := rig.answer("st-blocked")
	if resp.Error == nil || resp.Error.Code != -32800 {
		t.Fatalf("blocked-write steer = %+v, want error code -32800", resp)
	}
	close(holdPrompt)
	rig.answer("p1")
}

func TestAnyAgentSteeringRecordsLateConfirmedInjection(t *testing.T) {
	dir := t.TempDir()
	holdPrompt := make(chan struct{})
	promptStarted := make(chan struct{}, 1)
	holdSteer := make(chan struct{})
	steerReceived := make(chan struct{}, 1)
	alpha := &anyTestAgent{
		id:              "alpha",
		setup:           anyTestAlphaSetup,
		initExtra:       `,"agentInfo":{"name":"OpenCode","version":"2.4.4"},"_meta":{"steering":{"supported":true}}`,
		holdPrompt:      holdPrompt,
		promptStarted:   promptStarted,
		holdSteer:       holdSteer,
		steerReceived:   steerReceived,
		steerAfterReply: "applied late steer",
	}
	beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
	rig := newAnyTestRig(t, dir, alpha, beta)
	created, _ := rig.request("session/new", `{"cwd":"/repo","mcpServers":[]}`)
	var createdResult struct {
		SessionID string `json:"sessionId"`
	}
	if err := json.Unmarshal(created.Result, &createdResult); err != nil {
		t.Fatal(err)
	}
	sessionID := createdResult.SessionID

	rig.send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"start"}]}}`, sessionID)
	<-promptStarted

	// Cancel the client wait after the backend already received the steer.
	rig.send(`{"jsonrpc":"2.0","id":"st-late","method":"_session/steering","params":{"sessionId":%q,"prompt":[{"type":"text","text":"late instruction"}]}}`, sessionID)
	<-steerReceived
	rig.send(`{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":"st-late"}}`)
	cancelled := rig.answer("st-late")
	if cancelled.Error == nil || cancelled.Error.Code != -32800 {
		t.Fatalf("cancelled steer = %+v, want error code -32800", cancelled)
	}

	// Backend later confirms the injection and emits output, then finishes the turn.
	// The router must forward the late-confirmed steer to the live client as a
	// user_message_chunk before the following output, without a second response.
	close(holdSteer)
	var liveUpdates []string
	rig.read(func(frame anyFrame) bool {
		if frame.Method == "" && string(frame.ID) == `"st-late"` {
			t.Fatalf("unexpected second client response for st-late: %+v", frame)
		}
		if frame.Method == "session/update" {
			liveUpdates = append(liveUpdates, string(frame.Params))
			return strings.Contains(string(frame.Params), "applied late steer")
		}
		return false
	})
	liveJoined := strings.Join(liveUpdates, "\n")
	liveSteer := strings.Index(liveJoined, "late instruction")
	liveOut := strings.Index(liveJoined, "applied late steer")
	if liveSteer < 0 || liveOut < 0 || liveSteer >= liveOut {
		t.Fatalf("expected live client user_message_chunk before output (steer=%d out=%d):\n%s", liveSteer, liveOut, liveJoined)
	}
	close(holdPrompt)
	rig.answer("p1")

	// Handoff to beta must include the late-confirmed steer in context, and
	// no second client response for st-late should have been sent.
	rig.request("session/set_config_option", fmt.Sprintf(`{"sessionId":%q,"configId":%q,"value":"beta/b1"}`, sessionID, anyAgentModelOption))
	rig.request("session/prompt", fmt.Sprintf(`{"sessionId":%q,"prompt":[{"type":"text","text":"next"}]}`, sessionID))
	anyTestContains(t, beta.prompt(0), "late instruction", "applied late steer")

	// Reopening the stored session also replays the late-confirmed steer before the output.
	reopened := newAnyTestRig(t, dir, &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup})
	_, updates := reopened.request("session/load", fmt.Sprintf(`{"sessionId":%q,"cwd":"/repo","mcpServers":[]}`, sessionID))
	joined := strings.Join(updates, "\n")
	iSteer := strings.Index(joined, "late instruction")
	iOut := strings.Index(joined, "applied late steer")
	if iSteer < 0 || iOut < 0 || iSteer >= iOut {
		t.Fatalf("unexpected late-steer replay order (steer=%d out=%d):\n%s", iSteer, iOut, joined)
	}
}

func TestAnyConnLateCallbackBudgetAndClose(t *testing.T) {
	inRead, inWrite := io.Pipe()
	outRead, outWrite := io.Pipe()
	conn := newAnyConn(inWrite)
	go func() {
		// Drain written frames without answering.
		_, _ = io.Copy(io.Discard, inRead)
	}()
	done := make(chan struct{})
	go func() {
		conn.read(outRead, func(anyFrame, []byte) {}, func(anyFrame, []byte) {}, nil)
		close(done)
	}()

	// Retain two 5 MiB late callbacks against the 8 MiB budget: the second must
	// evict the first so retained bytes stay within anyMaxLateBytes.
	for range 2 {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Millisecond)
		_, _ = conn.callFirstOpts(ctx, "_session/steering", map[string]any{},
			func(json.RawMessage, bool) {}, 5*1024*1024, true, nil, nil)
		cancel()
	}
	conn.mu.Lock()
	gotPending, gotBytes := len(conn.pending), conn.lateBytes
	conn.mu.Unlock()
	if gotPending != 1 || gotBytes != 5*1024*1024 {
		t.Fatalf("after eviction: pending=%d bytes=%d, want 1 and %d", gotPending, gotBytes, 5*1024*1024)
	}

	// Closing the stream clears all retained callbacks and resets the budget.
	_ = outWrite.Close()
	_ = inWrite.Close()
	<-done
	conn.mu.Lock()
	afterPending, afterBytes, afterIDs := len(conn.pending), conn.lateBytes, len(conn.lateIDs)
	conn.mu.Unlock()
	if afterPending != 0 || afterBytes != 0 || afterIDs != 0 {
		t.Fatalf("after close: pending=%d bytes=%d lateIDs=%d, want all 0", afterPending, afterBytes, afterIDs)
	}
}

func TestAnyItemsAdvanceSeenStopsAtOtherAgentsItem(t *testing.T) {
	alpha := &anyBackend{agent: handoffAgent{ID: "alpha", Label: "Alpha"}}
	beta := &anyBackend{agent: handoffAgent{ID: "beta", Label: "Beta"}}
	var items anyItems
	items.add(anyUpdateFrame("s", "user_message_chunk", "u1", anyTextBlock("first")), "s", alpha)
	items.add(anyUpdateFrame("s", "agent_message_chunk", "a1", anyTextBlock("alpha reply")), "s", alpha)
	handoffEnd := items.frames // beta built its handoff through frame 2

	// Beta adds its own turn items, interleaved with a late steer recorded on alpha.
	items.add(anyUpdateFrame("s", "user_message_chunk", "u2", anyTextBlock("beta prompt")), "s", beta)
	items.add(anyUpdateFrame("s", "user_message_chunk", "u-late", anyTextBlock("alpha late steer")), "s", alpha)
	items.add(anyUpdateFrame("s", "agent_message_chunk", "a2", anyTextBlock("beta reply")), "s", beta)

	beta.seen = items.advanceSeen(beta, handoffEnd)
	if beta.seen != 3 {
		t.Fatalf("beta.seen = %d, want 3 (before alpha late steer)", beta.seen)
	}
	missed := items.missed(beta)
	if len(missed) != 1 || missed[0].item.body(anyToolOutputBytes) != "alpha late steer" {
		t.Fatalf("beta missed = %d items, want only alpha late steer", len(missed))
	}
}

func TestAnyItemsDoesNotMergeAcrossFreshBoundary(t *testing.T) {
	alpha := &anyBackend{agent: handoffAgent{ID: "alpha", Label: "Alpha"}}
	beta := &anyBackend{agent: handoffAgent{ID: "beta", Label: "Beta"}}
	var items anyItems
	items.add(anyUpdateFrame("s", "user_message_chunk", "same-id", anyTextBlock("/clear")), "s", alpha)
	items.add(anyNoticeFrame("s", anyNoticeFresh), "s", nil)
	items.add(anyUpdateFrame("s", "user_message_chunk", "same-id", anyTextBlock("second question")), "s", alpha)

	missed := items.missed(beta)
	if len(missed) != 1 || missed[0].item.body(anyToolOutputBytes) != "second question" {
		t.Fatalf("beta missed = %d items, want post-boundary second question", len(missed))
	}
	if a, b := nextAnyUserMessageID(), nextAnyUserMessageID(); a == b {
		t.Fatalf("consecutive user message IDs collided: %q", a)
	}
}

func TestAnyConnQueuedWriteCancelSkipsWriteAndKeepsStream(t *testing.T) {
	var buf strings.Builder
	conn := newAnyConn(&buf)
	// Hold the write semaphore to simulate another write in progress.
	<-conn.writeSem
	stopped := false
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	_, failure := conn.callFirstOpts(ctx, "_session/steering", map[string]any{"x": 1},
		func(json.RawMessage, bool) {}, 16, true, nil, func() { stopped = true })
	// Release the semaphore after the cancelled call returns; nothing should be written.
	conn.writeSem <- struct{}{}
	time.Sleep(10 * time.Millisecond)
	if failure == nil || failure.Code != -32800 {
		t.Fatalf("failure = %+v, want -32800", failure)
	}
	if stopped {
		t.Fatal("onBlockedWrite called for a queued write that never started")
	}
	if buf.Len() != 0 {
		t.Fatalf("cancelled queued write still wrote %q", buf.String())
	}
}

func TestAnyAgentDeliversDelayedCommandsAndUsageAfterSwitch(t *testing.T) {
	holdBetaDescribe := make(chan struct{})
	alpha := &anyTestAgent{id: "alpha", setup: anyTestAlphaSetup}
	beta := &anyTestAgent{
		id:           "beta",
		setup:        anyTestBetaSetup,
		usage:        `"used":1000,"size":200000`,
		holdDescribe: holdBetaDescribe,
	}
	rig := newAnyTestRig(t, t.TempDir(), alpha, beta)
	session, _ := rig.newSession()
	rig.read(func(frame anyFrame) bool {
		return frame.Method == "session/update" && strings.Contains(string(frame.Params), `"beta/b1"`)
	})

	// Switching before beta sends available_commands_update immediately clears
	// alpha's commands; beta's commands and usage arrive once beta emits them.
	rig.send(`{"jsonrpc":"2.0","id":"pick","method":"session/set_config_option","params":{"sessionId":%q,"configId":"any_agent_model","value":"beta/b1"}}`, session)
	rig.answer("pick")
	cleared := rig.read(func(frame anyFrame) bool {
		return strings.Contains(string(frame.Params), "available_commands_update")
	})
	anyTestContains(t, string(cleared.Params), `"sessionId":"`+session+`"`, `"name":"clear"`)
	if strings.Contains(string(cleared.Params), `"alpha-command"`) ||
		strings.Contains(string(cleared.Params), `"beta-command"`) {
		t.Fatalf("unexpected commands before beta described itself: %s", cleared.Params)
	}

	close(holdBetaDescribe)
	var gotCommands, gotUsage bool
	for !gotCommands || !gotUsage {
		frame := rig.read(func(frame anyFrame) bool {
			return strings.Contains(string(frame.Params), "available_commands_update") ||
				strings.Contains(string(frame.Params), `"usage_update"`)
		})
		params := string(frame.Params)
		if strings.Contains(params, "available_commands_update") {
			if strings.Contains(params, `"alpha-command"`) {
				t.Fatalf("stale alpha commands emitted after switch: %s", params)
			}
			if strings.Contains(params, `"beta-command"`) {
				anyTestContains(t, params, `"sessionId":"`+session+`"`, `"name":"clear"`)
				gotCommands = true
			}
		}
		if strings.Contains(params, `"usage_update"`) {
			anyTestContains(t, params, `"sessionId":"`+session+`"`, `"used":1000`)
			gotUsage = true
		}
	}
}

func TestAnyAgentConcurrentSwitchAndBackendUpdatesNeverLoseOrClobberCommands(t *testing.T) {
	store, err := newAnyStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer store.close()

	outRead, outWrite := io.Pipe()
	router := newAnyAgentRouter(outWrite, store, func(handoffAgent, string) (*anyBackendProcess, error) {
		return nil, errors.New("unexpected backend launch")
	})
	router.agents = []handoffAgent{
		{ID: "alpha", Label: "Alpha", Command: "run"},
		{ID: "beta", Label: "Beta", Command: "run"},
	}
	close(router.configured)

	readyAlpha := make(chan struct{})
	close(readyAlpha)
	readyBeta := make(chan struct{})
	close(readyBeta)
	alpha := &anyBackend{
		agent:        router.agents[0],
		conn:         newAnyConn(io.Discard),
		ready:        readyAlpha,
		sessionID:    "alpha-own-1",
		models:       []anyModel{{ID: "a1", Name: "A One"}},
		currentModel: "a1",
	}
	beta := &anyBackend{
		agent:        router.agents[1],
		conn:         newAnyConn(io.Discard),
		ready:        readyBeta,
		sessionID:    "beta-own-1",
		models:       []anyModel{{ID: "b1", Name: "B One"}},
		currentModel: "b1",
	}
	session := router.addSession("sess-1", json.RawMessage(`{"cwd":"/tmp"}`))
	session.current = "alpha"
	session.announced = true
	session.backends["alpha"] = alpha
	session.backends["beta"] = beta

	frames := make(chan anyFrame, 4096)
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		defer close(frames)
		reader := bufio.NewReader(outRead)
		for {
			line, readErr := reader.ReadBytes('\n')
			var frame anyFrame
			if json.Unmarshal(line, &frame) == nil {
				frames <- frame
			}
			if readErr != nil {
				return
			}
		}
	}()
	defer func() {
		session.emit.Lock()
		router.mu.Lock()
		session.announced = false
		router.mu.Unlock()
		session.emit.Unlock()
		_ = outWrite.Close()
		<-readerDone
	}()

	notifyCommands := func(backend *anyBackend, ownSession string, commandName string) {
		raw := []byte(fmt.Sprintf(
			`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":%q}]}}}`,
			ownSession, commandName,
		))
		var frame anyFrame
		if err := json.Unmarshal(raw, &frame); err != nil {
			t.Errorf("unmarshal notify frame: %v", err)
			return
		}
		router.backendNotify(session, backend, frame, raw)
	}
	pick := func(id string, value string) {
		router.setConfigOption(anyFrame{
			ID:     json.RawMessage(fmt.Sprintf("%q", id)),
			Method: "session/set_config_option",
			Params: json.RawMessage(fmt.Sprintf(`{"sessionId":"sess-1","configId":"any_agent_model","value":%q}`, value)),
		})
	}

	const iterations = 15
	const updatesPerIter = 25
	for iter := range iterations {
		session.emit.Lock()
		router.mu.Lock()
		session.current = "alpha"
		alpha.commands = nil
		beta.commands = nil
		router.mu.Unlock()
		session.emit.Unlock()

		var wg sync.WaitGroup
		wg.Add(3)
		go func() {
			defer wg.Done()
			for i := 1; i <= updatesPerIter; i++ {
				notifyCommands(alpha, "alpha-own-1", fmt.Sprintf("alpha-cmd-%d", i))
			}
		}()
		go func() {
			defer wg.Done()
			for i := 1; i <= updatesPerIter; i++ {
				notifyCommands(beta, "beta-own-1", fmt.Sprintf("beta-cmd-%d", i))
			}
		}()
		finalPickID := fmt.Sprintf("pick-final-%d", iter)
		go func() {
			defer wg.Done()
			for i := range 16 {
				if i%2 == 0 {
					pick(fmt.Sprintf("pick-%d-%d", iter, i), "beta/b1")
				} else {
					pick(fmt.Sprintf("pick-%d-%d", iter, i), "alpha/a1")
				}
			}
			pick(finalPickID, "beta/b1")
		}()
		wg.Wait()

		syncID := fmt.Sprintf("sync-%d", iter)
		session.emit.Lock()
		router.client.respond(json.RawMessage(fmt.Sprintf("%q", syncID)), nil, nil)
		session.emit.Unlock()

		var sawFinalPick bool
		var lastCommands string
		lastBetaSeq := 0
		for {
			frame := <-frames
			if frame.Method == "" && string(frame.ID) == fmt.Sprintf("%q", syncID) {
				break
			}
			if frame.Method == "" && string(frame.ID) == fmt.Sprintf("%q", finalPickID) {
				sawFinalPick = true
				continue
			}
			if frame.Method != "session/update" || !strings.Contains(string(frame.Params), "available_commands_update") {
				continue
			}
			params := string(frame.Params)
			lastCommands = params
			if sawFinalPick && strings.Contains(params, `"alpha-cmd-`) {
				t.Fatalf("iter %d: stale alpha command emitted after final beta switch: %s", iter, params)
			}
			var payload struct {
				Update struct {
					Commands []struct {
						Name string `json:"name"`
					} `json:"availableCommands"`
				} `json:"update"`
			}
			if err := json.Unmarshal(frame.Params, &payload); err != nil {
				t.Fatalf("unmarshal commands update: %v", err)
			}
			for _, cmd := range payload.Update.Commands {
				var seq int
				if n, _ := fmt.Sscanf(cmd.Name, "beta-cmd-%d", &seq); n == 1 {
					if seq < lastBetaSeq {
						t.Fatalf("iter %d: beta commands regressed from %d to %d: %s", iter, lastBetaSeq, seq, params)
					}
					lastBetaSeq = seq
				}
			}
		}
		if !sawFinalPick {
			t.Fatalf("iter %d: missed final pick response", iter)
		}
		wantFinal := fmt.Sprintf(`"beta-cmd-%d"`, updatesPerIter)
		if !strings.Contains(lastCommands, wantFinal) {
			t.Fatalf("iter %d: last available_commands_update lost/clobbered %s; got: %s", iter, wantFinal, lastCommands)
		}
	}
}

func TestAnyAgentIgnoresRetiredBackendNotificationsAfterReplacement(t *testing.T) {
	store, err := newAnyStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer store.close()

	outRead, outWrite := io.Pipe()
	router := newAnyAgentRouter(outWrite, store, func(handoffAgent, string) (*anyBackendProcess, error) {
		return nil, errors.New("unexpected backend launch")
	})
	router.agents = []handoffAgent{
		{ID: "alpha", Label: "Alpha", Command: "run"},
	}
	close(router.configured)

	newAlphaBackend := func(ownSession string, initialCommand string) *anyBackend {
		ready := make(chan struct{})
		close(ready)
		backend := &anyBackend{
			agent:     router.agents[0],
			conn:      newAnyConn(io.Discard),
			ready:     ready,
			sessionID: ownSession,
			commands:  json.RawMessage(fmt.Sprintf(`[{"name":%q}]`, initialCommand)),
		}
		backend.applySetup(json.RawMessage(fmt.Sprintf(
			`{"sessionId":%q,"models":{"currentModelId":"a1","availableModels":[{"modelId":"a1","name":"A One"}]},"modes":{"currentModeId":"ask","availableModes":[{"id":"ask","name":"Ask"},{"id":"code","name":"Code"}]}}`,
			ownSession,
		)))
		return backend
	}

	retired := newAlphaBackend("alpha-own-1", "old-cmd")
	retired.status = map[string][]byte{
		"usage_update": []byte(`{"existing":"old"}`),
	}
	replacement := newAlphaBackend("alpha-own-2", "initial-live-cmd")

	session := router.addSession("sess-1", json.RawMessage(`{"cwd":"/tmp"}`))
	session.current = "alpha"
	session.announced = true
	// Install the replacement backend for the same agent ID so the retired
	// instance still matches session.current by agent ID but fails the
	// installed-backend identity check.
	session.backends["alpha"] = replacement

	frames := make(chan anyFrame, 64)
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		defer close(frames)
		reader := bufio.NewReader(outRead)
		for {
			line, readErr := reader.ReadBytes('\n')
			var frame anyFrame
			if json.Unmarshal(line, &frame) == nil {
				frames <- frame
			}
			if readErr != nil {
				return
			}
		}
	}()
	defer func() {
		session.emit.Lock()
		router.mu.Lock()
		session.announced = false
		router.mu.Unlock()
		session.emit.Unlock()
		_ = outWrite.Close()
		<-readerDone
	}()

	deliver := func(backend *anyBackend, raw string) {
		t.Helper()
		var frame anyFrame
		if err := json.Unmarshal([]byte(raw), &frame); err != nil {
			t.Fatalf("unmarshal notify frame: %v", err)
		}
		router.backendNotify(session, backend, frame, []byte(raw))
	}
	drainUntilSync := func(syncID string) []anyFrame {
		t.Helper()
		session.emit.Lock()
		router.client.respond(json.RawMessage(fmt.Sprintf("%q", syncID)), nil, nil)
		session.emit.Unlock()
		var emitted []anyFrame
		for {
			frame := <-frames
			if frame.Method == "" && string(frame.ID) == fmt.Sprintf("%q", syncID) {
				return emitted
			}
			emitted = append(emitted, frame)
		}
	}

	// Late notifications from the retired backend must neither mutate cached
	// state nor emit anything to the client.
	deliver(retired, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"retired-cmd"}]}}}`)
	deliver(retired, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-1","update":{"sessionUpdate":"usage_update","used":999,"size":200000}}}`)
	deliver(retired, `{"jsonrpc":"2.0","method":"session/status_note","params":{"sessionId":"alpha-own-1","note":"retired"}}`)
	deliver(retired, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-1","update":{"sessionUpdate":"current_mode_update","currentModeId":"code"}}}`)
	deliver(retired, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-1","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"retired-model","options":[{"value":"retired-model","name":"Retired Model"}]}]}}}`)
	deliver(retired, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-1","update":{"sessionUpdate":"session_info_update","title":"Retired Title"}}}`)

	if got := drainUntilSync("sync-retired"); len(got) != 0 {
		t.Fatalf("retired backend emitted %d frame(s) to client: %+v", len(got), got)
	}

	router.mu.Lock()
	if got := string(retired.commands); got != `[{"name":"old-cmd"}]` {
		router.mu.Unlock()
		t.Fatalf("retired backend cached commands mutated: got %s", got)
	}
	if got := string(replacement.commands); got != `[{"name":"initial-live-cmd"}]` {
		router.mu.Unlock()
		t.Fatalf("replacement backend cached commands mutated: got %s", got)
	}
	if got := string(retired.status["usage_update"]); got != `{"existing":"old"}` {
		router.mu.Unlock()
		t.Fatalf("retired backend cached status mutated: got %s", got)
	}
	if _, leaked := retired.status["session/status_note"]; leaked {
		router.mu.Unlock()
		t.Fatalf("retired backend cached non-update status")
	}
	if len(replacement.status) != 0 {
		router.mu.Unlock()
		t.Fatalf("replacement backend status mutated by retired backend: %v", replacement.status)
	}
	if !strings.Contains(string(retired.modes), `"currentValue":"ask"`) {
		router.mu.Unlock()
		t.Fatalf("retired backend mode mutated: %s", retired.modes)
	}
	if retired.currentModel != "a1" {
		router.mu.Unlock()
		t.Fatalf("retired backend model mutated: %q", retired.currentModel)
	}
	if session.title != "" {
		router.mu.Unlock()
		t.Fatalf("session title mutated by retired backend: %q", session.title)
	}
	cachedModels := router.models.Agents["alpha"]
	if cachedModels.Current == "retired-model" {
		router.mu.Unlock()
		t.Fatalf("retired backend leaked current model into cache: %+v", cachedModels)
	}
	for _, cached := range cachedModels.Models {
		if cached.ID == "retired-model" {
			router.mu.Unlock()
			t.Fatalf("retired backend leaked model into cache: %+v", cachedModels)
		}
	}
	router.mu.Unlock()

	// Notifications from the installed replacement backend must update cached
	// state and reach the client normally.
	deliver(replacement, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-2","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"replacement-cmd"}]}}}`)
	deliver(replacement, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-2","update":{"sessionUpdate":"usage_update","used":123,"size":200000}}}`)
	deliver(replacement, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-2","update":{"sessionUpdate":"current_mode_update","currentModeId":"code"}}}`)
	deliver(replacement, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-2","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"a2","options":[{"value":"a1","name":"A One"},{"value":"a2","name":"A Two"}]}]}}}`)
	deliver(replacement, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-2","update":{"sessionUpdate":"session_info_update","title":"Replacement Title"}}}`)

	got := drainUntilSync("sync-replacement")
	var sawCommands, sawUsage, sawModeConfig, sawModelConfig, sawInfo bool
	for _, frame := range got {
		if frame.Method != "session/update" {
			t.Fatalf("unexpected non-update frame: %+v", frame)
		}
		params := string(frame.Params)
		if strings.Contains(params, "retired-cmd") ||
			strings.Contains(params, "retired-model") ||
			strings.Contains(params, "Retired Title") ||
			strings.Contains(params, `"used":999`) {
			t.Fatalf("retired backend content leaked to client: %s", params)
		}
		switch {
		case strings.Contains(params, `"available_commands_update"`):
			anyTestContains(t, params, `"sessionId":"sess-1"`, `"replacement-cmd"`, `"name":"clear"`)
			sawCommands = true
		case strings.Contains(params, `"usage_update"`):
			anyTestContains(t, params, `"sessionId":"sess-1"`, `"used":123`)
			sawUsage = true
		case strings.Contains(params, `"config_option_update"`):
			if strings.Contains(params, `"currentValue":"code"`) {
				sawModeConfig = true
			}
			if strings.Contains(params, `"alpha/a2"`) {
				sawModelConfig = true
			}
		case strings.Contains(params, `"session_info_update"`):
			anyTestContains(t, params, `"sessionId":"sess-1"`, `"title":"Replacement Title"`)
			sawInfo = true
		}
	}
	if !sawCommands || !sawUsage || !sawModeConfig || !sawModelConfig || !sawInfo {
		t.Fatalf("missing replacement updates: commands=%v usage=%v mode=%v model=%v info=%v (got %d frames)",
			sawCommands, sawUsage, sawModeConfig, sawModelConfig, sawInfo, len(got))
	}

	router.mu.Lock()
	if got := string(replacement.commands); !strings.Contains(got, `"replacement-cmd"`) {
		router.mu.Unlock()
		t.Fatalf("replacement backend commands not updated: %s", got)
	}
	if got := string(replacement.status["usage_update"]); !strings.Contains(got, `"used":123`) {
		router.mu.Unlock()
		t.Fatalf("replacement backend usage status not updated: %s", got)
	}
	if replacement.currentModel != "a2" {
		router.mu.Unlock()
		t.Fatalf("replacement backend currentModel = %q, want a2", replacement.currentModel)
	}
	if session.title != "Replacement Title" {
		router.mu.Unlock()
		t.Fatalf("session.title = %q, want Replacement Title", session.title)
	}
	router.mu.Unlock()
}

func TestAnyAgentRetiredStartupDoesNotOverwriteReplacementModelCacheOrEmitConfig(t *testing.T) {
	cases := []struct {
		name      string
		failV1New bool
	}{
		{name: "retired startup succeeds after replacement", failV1New: false},
		{name: "retired startup fails after replacement", failV1New: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			store, err := newAnyStore(dir)
			if err != nil {
				t.Fatal(err)
			}

			beta := &anyTestAgent{id: "beta", setup: anyTestBetaSetup}
			alphaV2 := &anyTestAgent{
				id:       "alpha",
				setup:    `,"models":{"currentModelId":"fresh-model","availableModels":[{"modelId":"fresh-model","name":"Fresh Model"}]}`,
				commands: []string{"fresh-cmd"},
			}

			v1NewEntered := make(chan struct{})
			releaseV1New := make(chan struct{})
			v1Stopped := make(chan struct{})
			var releaseV1Once sync.Once
			releaseV1 := func() { releaseV1Once.Do(func() { close(releaseV1New) }) }
			var v1EnteredOnce sync.Once
			var v1StoppedOnce sync.Once

			launchAlphaV1 := func() *anyBackendProcess {
				inRead, inWrite := io.Pipe()
				outRead, outWrite := io.Pipe()
				go func() {
					defer func() { _ = outWrite.Close() }()
					scanner := bufio.NewScanner(inRead)
					scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
					for scanner.Scan() {
						var message struct {
							ID     json.RawMessage `json:"id"`
							Method string          `json:"method"`
						}
						if json.Unmarshal(scanner.Bytes(), &message) != nil {
							continue
						}
						switch message.Method {
						case "initialize":
							_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{}}}`+"\n", message.ID)
						case "session/new":
							v1EnteredOnce.Do(func() { close(v1NewEntered) })
							<-releaseV1New
							if tc.failV1New {
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"stale startup failure"}}`+"\n", message.ID)
							} else {
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"alpha-v1-own-1","models":{"currentModelId":"stale-model","availableModels":[{"modelId":"stale-model","name":"Stale Model"}]}}}`+"\n", message.ID)
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-v1-own-1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"stale-cmd"}]}}}`+"\n")
							}
						}
					}
				}()
				return &anyBackendProcess{
					stdin:  inWrite,
					stdout: outRead,
					stop: func() {
						_ = inWrite.Close()
						v1StoppedOnce.Do(func() { close(v1Stopped) })
					},
				}
			}

			inRead, inWrite := io.Pipe()
			outRead, outWrite := io.Pipe()
			router := newAnyAgentRouter(outWrite, store, func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
				switch agent.Command {
				case "beta":
					return beta.launch(), nil
				case "alpha-v1":
					return launchAlphaV1(), nil
				case "alpha-v2":
					return alphaV2.launch(), nil
				default:
					return nil, fmt.Errorf("unexpected launch command %q", agent.Command)
				}
			})

			serveDone := make(chan struct{})
			go func() {
				router.serve(inRead)
				_ = outWrite.Close()
				close(serveDone)
			}()
			frames := make(chan anyFrame, 128)
			go func() {
				reader := bufio.NewReader(outRead)
				for {
					line, readErr := reader.ReadBytes('\n')
					var frame anyFrame
					if json.Unmarshal(line, &frame) == nil {
						frames <- frame
					}
					if readErr != nil {
						close(frames)
						return
					}
				}
			}()
			t.Cleanup(func() {
				releaseV1()
				_ = inWrite.Close()
				<-serveDone
			})

			send := func(format string, args ...any) {
				t.Helper()
				if _, err := fmt.Fprintf(inWrite, format+"\n", args...); err != nil {
					t.Fatal(err)
				}
			}
			waitFrame := func(desc string, match func(anyFrame) bool) anyFrame {
				t.Helper()
				timeout := time.After(5 * time.Second)
				for {
					select {
					case frame, ok := <-frames:
						if !ok {
							t.Fatalf("router stopped while waiting for %s", desc)
						}
						if match(frame) {
							return frame
						}
					case <-timeout:
						t.Fatalf("timed out waiting for %s", desc)
					}
				}
			}
			waitSignal := func(desc string, ch <-chan struct{}) {
				t.Helper()
				select {
				case <-ch:
				case <-time.After(5 * time.Second):
					t.Fatalf("timed out waiting for %s", desc)
				}
			}

			// Configure beta + alpha-v1 and open a session. Beta starts first,
			// then background probe launches alpha-v1 and pauses in session/new.
			send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"beta","label":"Beta","providerId":"p","command":"beta"},{"id":"alpha","label":"Alpha","providerId":"p","command":"alpha-v1"}]}}`,
				anyAgentMethodConfigure)
			send(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":1}}`)
			waitFrame("init answer", func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"init"` })

			send(`{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/tmp","mcpServers":[]}}`)
			created := waitFrame("session/new answer", func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"new"` })
			var createdResult struct {
				SessionID string `json:"sessionId"`
			}
			if err := json.Unmarshal(created.Result, &createdResult); err != nil || createdResult.SessionID == "" {
				t.Fatalf("bad session/new result: %s", created.Result)
			}
			sessionID := createdResult.SessionID

			waitSignal("alpha-v1 session/new entry", v1NewEntered)

			router.mu.Lock()
			session := router.sessions[sessionID]
			retiredBackend := session.backends["alpha"]
			router.mu.Unlock()
			if retiredBackend == nil || retiredBackend.agent.Command != "alpha-v1" {
				t.Fatalf("expected alpha-v1 backend in session, got %+v", retiredBackend)
			}

			// Reconfigure alpha to alpha-v2 while alpha-v1 is mid-startup, then
			// select alpha so alpha-v2 starts and commits fresh-model.
			send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"beta","label":"Beta","providerId":"p","command":"beta"},{"id":"alpha","label":"Alpha","providerId":"p","command":"alpha-v2"}]}}`,
				anyAgentMethodConfigure)
			send(`{"jsonrpc":"2.0","id":"pick-alpha","method":"session/set_config_option","params":{"sessionId":%q,"configId":%q,"value":"alpha/"}}`,
				sessionID, anyAgentModelOption)

			var sawPickAnswer, sawFreshConfig, sawFreshCommands bool
			timeout := time.After(5 * time.Second)
			for !sawPickAnswer || !sawFreshConfig || !sawFreshCommands {
				select {
				case frame, ok := <-frames:
					if !ok {
						t.Fatal("router stopped before replacement alpha-v2 became ready")
					}
					if frame.Method == "" && string(frame.ID) == `"pick-alpha"` {
						sawPickAnswer = true
					}
					if frame.Method == "session/update" {
						params := string(frame.Params)
						if strings.Contains(params, `"config_option_update"`) && strings.Contains(params, `"alpha/fresh-model"`) {
							sawFreshConfig = true
						}
						if strings.Contains(params, `"available_commands_update"`) && strings.Contains(params, `"fresh-cmd"`) {
							sawFreshCommands = true
						}
					}
				case <-timeout:
					t.Fatalf("timed out waiting for alpha-v2 startup (pick=%v config=%v commands=%v)",
						sawPickAnswer, sawFreshConfig, sawFreshCommands)
				}
			}

			router.mu.Lock()
			replacementBackend := session.backends["alpha"]
			router.mu.Unlock()
			if replacementBackend == nil || replacementBackend == retiredBackend || replacementBackend.agent.Command != "alpha-v2" {
				t.Fatalf("expected alpha-v2 replacement backend, got %+v", replacementBackend)
			}
			waitSignal("replacement ready", replacementBackend.ready)

			syncEmit := func(syncID string) []anyFrame {
				t.Helper()
				session.emit.Lock()
				router.client.respond(json.RawMessage(fmt.Sprintf("%q", syncID)), nil, nil)
				session.emit.Unlock()
				var collected []anyFrame
				deadline := time.After(5 * time.Second)
				for {
					select {
					case frame, ok := <-frames:
						if !ok {
							t.Fatalf("router stopped waiting for %s", syncID)
						}
						if frame.Method == "" && string(frame.ID) == fmt.Sprintf("%q", syncID) {
							return collected
						}
						collected = append(collected, frame)
					case <-deadline:
						t.Fatalf("timed out waiting for %s", syncID)
					}
				}
			}
			_ = syncEmit("sync-before-v1")

			// Release the retired alpha-v1 startup and verify it completes ready
			// and stops its process without overwriting the cache or emitting config.
			releaseV1()
			waitSignal("retired backend ready", retiredBackend.ready)
			waitSignal("retired backend process stop", v1Stopped)
			waitSignal("retired backend conn done", retiredBackend.conn.done)

			emittedAfterV1 := syncEmit("sync-after-v1")
			if len(emittedAfterV1) != 0 {
				t.Fatalf("retired startup emitted %d unexpected frame(s): %+v", len(emittedAfterV1), emittedAfterV1)
			}
			if retiredBackend.failure == nil {
				t.Fatal("retired startup finished without failure; expected retirement error")
			}

			assertModels := func(source string, entry anyAgentModels) {
				t.Helper()
				if entry.Problem != "" {
					t.Fatalf("%s model cache recorded problem %q", source, entry.Problem)
				}
				if entry.Current != "fresh-model" {
					t.Fatalf("%s model cache Current = %q, want fresh-model", source, entry.Current)
				}
				if len(entry.Models) != 1 || entry.Models[0].ID != "fresh-model" {
					t.Fatalf("%s model cache Models = %+v, want [fresh-model]", source, entry.Models)
				}
			}

			router.mu.Lock()
			if session.backends["alpha"] != replacementBackend {
				router.mu.Unlock()
				t.Fatalf("replacement backend was displaced: got %+v", session.backends["alpha"])
			}
			memEntry := router.models.Agents["alpha"]
			router.mu.Unlock()
			assertModels("in-memory", memEntry)
			assertModels("persisted", store.loadModels().Agents["alpha"])
		})
	}
}

func TestAnyAgentSetOptionPreservesFollowUpNotificationsAndIgnoresRetiredBackend(t *testing.T) {
	t.Run("set_mode_followed_by_current_mode_update", func(t *testing.T) {
		dir := t.TempDir()
		launch := func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
			inRead, inWrite := io.Pipe()
			outRead, outWrite := io.Pipe()
			var stopOnce sync.Once
			stop := func() {
				stopOnce.Do(func() {
					_ = inWrite.Close()
					_ = inRead.Close()
					_ = outWrite.Close()
				})
			}
			go func() {
				defer func() { _ = outWrite.Close() }()
				reader := bufio.NewReader(inRead)
				for {
					line, err := reader.ReadBytes('\n')
					if len(bytes.TrimSpace(line)) > 0 {
						var msg struct {
							ID     json.RawMessage `json:"id"`
							Method string          `json:"method"`
						}
						_ = json.Unmarshal(line, &msg)
						switch msg.Method {
						case "initialize":
							_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}`+"\n", msg.ID)
						case "session/new":
							_, _ = fmt.Fprintf(outWrite,
								`{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"alpha-own-1","models":{"availableModels":[{"modelId":"a1","name":"A One"}],"currentModelId":"a1"},"modes":{"availableModes":[{"id":"ask","name":"Ask"},{"id":"plan","name":"Plan"},{"id":"code","name":"Code"}],"currentModeId":"ask"}}}`+"\n",
								msg.ID)
						case "session/set_mode":
							// Write the RPC reply and a subsequent mode notification in one burst
							// so the reader processes them back-to-back without yielding.
							burst := fmt.Sprintf(
								`{"jsonrpc":"2.0","id":%s,"result":{}}`+"\n"+
									`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-1","update":{"sessionUpdate":"current_mode_update","currentModeId":"code"}}}`+"\n",
								msg.ID)
							_, _ = io.WriteString(outWrite, burst)
						}
					}
					if err != nil {
						return
					}
				}
			}()
			return &anyBackendProcess{stdin: inWrite, stdout: outRead, stop: stop}, nil
		}

		inRead, inWrite := io.Pipe()
		outRead, outWrite := io.Pipe()
		store, err := newAnyStore(dir)
		if err != nil {
			t.Fatalf("newAnyStore: %v", err)
		}
		router := newAnyAgentRouter(outWrite, store, launch)
		done := make(chan struct{})
		go func() {
			router.serve(inRead)
			_ = outWrite.Close()
			close(done)
		}()
		frames := make(chan anyFrame, 256)
		go func() {
			defer close(frames)
			reader := bufio.NewReader(outRead)
			for {
				line, err := reader.ReadBytes('\n')
				if line = bytes.TrimSpace(line); len(line) > 0 {
					var frame anyFrame
					if json.Unmarshal(line, &frame) == nil {
						frames <- frame
					}
				}
				if err != nil {
					return
				}
			}
		}()
		t.Cleanup(func() {
			_ = inWrite.Close()
			<-done
			_ = outRead.Close()
		})
		send := func(format string, args ...any) {
			t.Helper()
			if _, err := fmt.Fprintf(inWrite, format+"\n", args...); err != nil {
				t.Fatalf("send: %v", err)
			}
		}
		readUntil := func(match func(anyFrame) bool) anyFrame {
			t.Helper()
			deadline := time.After(5 * time.Second)
			for {
				select {
				case frame, ok := <-frames:
					if !ok {
						t.Fatal("router stopped")
					}
					if match(frame) {
						return frame
					}
				case <-deadline:
					t.Fatal("timed out waiting for frame")
				}
			}
		}

		send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"alpha","label":"Alpha","providerId":"p","command":"alpha"}]}}`, anyAgentMethodConfigure)
		send(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":1}}`)
		readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"init"` })
		send(`{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
		created := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"new"` })
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil || createdResult.SessionID == "" {
			t.Fatalf("bad session/new result: %s", created.Result)
		}

		send(`{"jsonrpc":"2.0","id":"set-mode","method":"session/set_config_option","params":{"sessionId":%q,"configId":%q,"value":"plan"}}`,
			createdResult.SessionID, anyAgentModeOption)

		// The RPC reply must arrive with "plan" before the follow-up "code" update,
		// and cached state must settle on "code" without being overwritten by "plan".
		var sawReply, sawCodeUpdate bool
		deadline := time.After(5 * time.Second)
		for !sawReply || !sawCodeUpdate {
			select {
			case frame, ok := <-frames:
				if !ok {
					t.Fatal("router stopped waiting for mode reply/update")
				}
				if frame.Method == "" && string(frame.ID) == `"set-mode"` {
					if frame.Error != nil {
						t.Fatalf("set-mode error: %+v", frame.Error)
					}
					if sawCodeUpdate {
						t.Fatalf("set-mode reply arrived after follow-up code update: %s", frame.Result)
					}
					anyTestContains(t, string(frame.Result), `"id":"any_agent_mode"`, `"currentValue":"plan"`)
					sawReply = true
				}
				if frame.Method == "session/update" && strings.Contains(string(frame.Params), `"config_option_update"`) &&
					strings.Contains(string(frame.Params), `"currentValue":"code"`) {
					sawCodeUpdate = true
				}
			case <-deadline:
				t.Fatalf("timed out waiting for set-mode reply/update (reply=%v code=%v)", sawReply, sawCodeUpdate)
			}
		}

		router.mu.Lock()
		session := router.sessions[createdResult.SessionID]
		backend := session.backends["alpha"]
		gotModes := string(backend.modes)
		router.mu.Unlock()
		anyTestContains(t, gotModes, `"currentValue":"code"`)
	})

	t.Run("set_config_option_followed_by_config_option_update", func(t *testing.T) {
		dir := t.TempDir()
		optionJSON := func(effort string) string {
			return fmt.Sprintf(
				`[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"a1","options":[{"value":"a1","name":"A One"}]},{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":%q,"options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"}]}]`,
				effort)
		}
		launch := func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
			inRead, inWrite := io.Pipe()
			outRead, outWrite := io.Pipe()
			var stopOnce sync.Once
			stop := func() {
				stopOnce.Do(func() {
					_ = inWrite.Close()
					_ = inRead.Close()
					_ = outWrite.Close()
				})
			}
			go func() {
				defer func() { _ = outWrite.Close() }()
				reader := bufio.NewReader(inRead)
				for {
					line, err := reader.ReadBytes('\n')
					if len(bytes.TrimSpace(line)) > 0 {
						var msg struct {
							ID     json.RawMessage `json:"id"`
							Method string          `json:"method"`
						}
						_ = json.Unmarshal(line, &msg)
						switch msg.Method {
						case "initialize":
							_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}`+"\n", msg.ID)
						case "session/new":
							_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"alpha-own-1","configOptions":%s}}`+"\n",
								msg.ID, optionJSON("low"))
						case "session/set_config_option":
							burst := fmt.Sprintf(
								`{"jsonrpc":"2.0","id":%s,"result":{"configOptions":%s}}`+"\n"+
									`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"alpha-own-1","update":{"sessionUpdate":"config_option_update","configOptions":%s}}}`+"\n",
								msg.ID, optionJSON("medium"), optionJSON("high"))
							_, _ = io.WriteString(outWrite, burst)
						}
					}
					if err != nil {
						return
					}
				}
			}()
			return &anyBackendProcess{stdin: inWrite, stdout: outRead, stop: stop}, nil
		}

		inRead, inWrite := io.Pipe()
		outRead, outWrite := io.Pipe()
		store, err := newAnyStore(dir)
		if err != nil {
			t.Fatalf("newAnyStore: %v", err)
		}
		router := newAnyAgentRouter(outWrite, store, launch)
		done := make(chan struct{})
		go func() {
			router.serve(inRead)
			_ = outWrite.Close()
			close(done)
		}()
		frames := make(chan anyFrame, 256)
		go func() {
			defer close(frames)
			reader := bufio.NewReader(outRead)
			for {
				line, err := reader.ReadBytes('\n')
				if line = bytes.TrimSpace(line); len(line) > 0 {
					var frame anyFrame
					if json.Unmarshal(line, &frame) == nil {
						frames <- frame
					}
				}
				if err != nil {
					return
				}
			}
		}()
		t.Cleanup(func() {
			_ = inWrite.Close()
			<-done
			_ = outRead.Close()
		})
		send := func(format string, args ...any) {
			t.Helper()
			if _, err := fmt.Fprintf(inWrite, format+"\n", args...); err != nil {
				t.Fatalf("send: %v", err)
			}
		}
		readUntil := func(match func(anyFrame) bool) anyFrame {
			t.Helper()
			deadline := time.After(5 * time.Second)
			for {
				select {
				case frame, ok := <-frames:
					if !ok {
						t.Fatal("router stopped")
					}
					if match(frame) {
						return frame
					}
				case <-deadline:
					t.Fatal("timed out waiting for frame")
				}
			}
		}

		send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"alpha","label":"Alpha","providerId":"p","command":"alpha"}]}}`, anyAgentMethodConfigure)
		send(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":1}}`)
		readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"init"` })
		send(`{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
		created := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"new"` })
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil || createdResult.SessionID == "" {
			t.Fatalf("bad session/new result: %s", created.Result)
		}

		send(`{"jsonrpc":"2.0","id":"set-opt","method":"session/set_config_option","params":{"sessionId":%q,"configId":"effort","value":"medium"}}`,
			createdResult.SessionID)

		var sawReply, sawHighUpdate bool
		deadline := time.After(5 * time.Second)
		for !sawReply || !sawHighUpdate {
			select {
			case frame, ok := <-frames:
				if !ok {
					t.Fatal("router stopped waiting for option reply/update")
				}
				if frame.Method == "" && string(frame.ID) == `"set-opt"` {
					if frame.Error != nil {
						t.Fatalf("set-opt error: %+v", frame.Error)
					}
					if sawHighUpdate {
						t.Fatalf("set-opt reply arrived after follow-up high update: %s", frame.Result)
					}
					anyTestContains(t, string(frame.Result), `"id":"effort"`, `"currentValue":"medium"`)
					sawReply = true
				}
				if frame.Method == "session/update" && strings.Contains(string(frame.Params), `"config_option_update"`) &&
					strings.Contains(string(frame.Params), `"currentValue":"high"`) {
					sawHighUpdate = true
				}
			case <-deadline:
				t.Fatalf("timed out waiting for set-opt reply/update (reply=%v high=%v)", sawReply, sawHighUpdate)
			}
		}

		router.mu.Lock()
		session := router.sessions[createdResult.SessionID]
		backend := session.backends["alpha"]
		var joinedOptions strings.Builder
		for _, opt := range backend.options {
			joinedOptions.Write(opt)
		}
		router.mu.Unlock()
		anyTestContains(t, joinedOptions.String(), `"id":"effort"`, `"currentValue":"high"`)
	})

	t.Run("retired_backend_set_option_reply_does_not_overwrite_replacement", func(t *testing.T) {
		dir := t.TempDir()
		store, err := newAnyStore(dir)
		if err != nil {
			t.Fatalf("newAnyStore: %v", err)
		}
		inSetOpt := make(chan struct{})
		releaseReply := make(chan struct{})
		var releaseOnce sync.Once
		release := func() { releaseOnce.Do(func() { close(releaseReply) }) }
		t.Cleanup(release)

		optionJSON := func(model, effort string) string {
			return fmt.Sprintf(
				`[{"id":"model","name":"Model","category":"model","type":"select","currentValue":%q,"options":[{"value":%q,"name":%q}]},{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":%q,"options":[{"value":%q,"name":%q}]}]`,
				model, model, model, effort, effort, effort)
		}

		launch := func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
			inRead, inWrite := io.Pipe()
			outRead, outWrite := io.Pipe()
			var stopOnce sync.Once
			stop := func() {
				stopOnce.Do(func() {
					// For alpha-v1, allow the held set_config_option reply to be written
					// on stdout before closing when releaseReply closes.
					_ = inWrite.Close()
					_ = inRead.Close()
				})
			}
			go func() {
				defer func() { _ = outWrite.Close() }()
				reader := bufio.NewReader(inRead)
				for {
					line, err := reader.ReadBytes('\n')
					if len(bytes.TrimSpace(line)) > 0 {
						var msg struct {
							ID     json.RawMessage `json:"id"`
							Method string          `json:"method"`
						}
						_ = json.Unmarshal(line, &msg)
						switch msg.Method {
						case "initialize":
							_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}`+"\n", msg.ID)
						case "session/new":
							if agent.Command == "alpha-v1" {
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"alpha-v1-1","configOptions":%s}}`+"\n",
									msg.ID, optionJSON("v1-model", "low"))
							} else {
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"alpha-v2-1","configOptions":%s}}`+"\n",
									msg.ID, optionJSON("fresh-model", "fresh-val"))
							}
						case "session/set_config_option":
							if agent.Command == "alpha-v1" {
								close(inSetOpt)
								<-releaseReply
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"configOptions":%s}}`+"\n",
									msg.ID, optionJSON("retired-model", "retired-val"))
								return
							}
							_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"configOptions":%s}}`+"\n",
								msg.ID, optionJSON("fresh-model", "fresh-val"))
						}
					}
					if err != nil {
						return
					}
				}
			}()
			return &anyBackendProcess{stdin: inWrite, stdout: outRead, stop: stop}, nil
		}

		inRead, inWrite := io.Pipe()
		outRead, outWrite := io.Pipe()
		router := newAnyAgentRouter(outWrite, store, launch)
		done := make(chan struct{})
		go func() {
			router.serve(inRead)
			_ = outWrite.Close()
			close(done)
		}()
		frames := make(chan anyFrame, 256)
		go func() {
			defer close(frames)
			reader := bufio.NewReader(outRead)
			for {
				line, err := reader.ReadBytes('\n')
				if line = bytes.TrimSpace(line); len(line) > 0 {
					var frame anyFrame
					if json.Unmarshal(line, &frame) == nil {
						frames <- frame
					}
				}
				if err != nil {
					return
				}
			}
		}()
		t.Cleanup(func() {
			release()
			_ = inWrite.Close()
			<-done
			_ = outRead.Close()
		})
		send := func(format string, args ...any) {
			t.Helper()
			if _, err := fmt.Fprintf(inWrite, format+"\n", args...); err != nil {
				t.Fatalf("send: %v", err)
			}
		}
		readUntil := func(match func(anyFrame) bool) anyFrame {
			t.Helper()
			deadline := time.After(5 * time.Second)
			for {
				select {
				case frame, ok := <-frames:
					if !ok {
						t.Fatal("router stopped")
					}
					if match(frame) {
						return frame
					}
				case <-deadline:
					t.Fatal("timed out waiting for frame")
				}
			}
		}

		send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"alpha","label":"Alpha","providerId":"p","command":"alpha-v1"}]}}`, anyAgentMethodConfigure)
		send(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":1}}`)
		readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"init"` })
		send(`{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
		created := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"new"` })
		var createdResult struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(created.Result, &createdResult); err != nil || createdResult.SessionID == "" {
			t.Fatalf("bad session/new result: %s", created.Result)
		}

		// Start setAgentOption against alpha-v1 and wait until alpha-v1 holds the reply.
		send(`{"jsonrpc":"2.0","id":"set-opt","method":"session/set_config_option","params":{"sessionId":%q,"configId":"effort","value":"retired-val"}}`,
			createdResult.SessionID)
		select {
		case <-inSetOpt:
		case <-time.After(5 * time.Second):
			t.Fatal("timed out waiting for alpha-v1 to receive session/set_config_option")
		}

		// Replace alpha-v1 with alpha-v2 and bring alpha-v2 online.
		send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"alpha","label":"Alpha","providerId":"p","command":"alpha-v2"}]}}`, anyAgentMethodConfigure)
		send(`{"jsonrpc":"2.0","id":"pick-v2","method":"session/set_config_option","params":{"sessionId":%q,"configId":%q,"value":"alpha/"}}`,
			createdResult.SessionID, anyAgentModelOption)
		readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"pick-v2"` })
		readUntil(func(f anyFrame) bool {
			return f.Method == "session/update" && strings.Contains(string(f.Params), `"alpha/fresh-model"`)
		})

		// Release alpha-v1's late RPC reply and verify it advertises alpha-v2's
		// state and does not overwrite alpha-v2's options or model cache.
		release()
		reply := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"set-opt"` })
		if reply.Error != nil {
			t.Fatalf("set-opt returned error: %+v", reply.Error)
		}
		anyTestContains(t, string(reply.Result), `"alpha/fresh-model"`, `"fresh-val"`)
		if strings.Contains(string(reply.Result), "retired-model") || strings.Contains(string(reply.Result), "retired-val") {
			t.Fatalf("retired backend reply leaked into client response: %s", reply.Result)
		}

		router.mu.Lock()
		session := router.sessions[createdResult.SessionID]
		replacement := session.backends["alpha"]
		var joinedOptions strings.Builder
		for _, opt := range replacement.options {
			joinedOptions.Write(opt)
		}
		memModels := router.models.Agents["alpha"]
		router.mu.Unlock()

		anyTestContains(t, joinedOptions.String(), `"fresh-val"`)
		if strings.Contains(joinedOptions.String(), "retired-val") {
			t.Fatalf("retired backend overwrote replacement options: %s", joinedOptions.String())
		}
		if memModels.Current != "fresh-model" {
			t.Fatalf("in-memory model cache Current = %q, want fresh-model", memModels.Current)
		}
		if persisted := store.loadModels().Agents["alpha"]; persisted.Current != "fresh-model" {
			t.Fatalf("persisted model cache Current = %q, want fresh-model", persisted.Current)
		}
	})
}

func TestAnyAgentRestoresResumeMetadataWhenResumedBackendExitsDuringStartup(t *testing.T) {
	for _, tc := range []struct {
		name           string
		pickModel      string
		exitDuringCall string
	}{
		{name: "exit_immediately_after_resume_reply", pickModel: "", exitDuringCall: "session/resume"},
		{name: "exit_during_set_model_after_resume", pickModel: "a2", exitDuringCall: "session/set_config_option"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			var mu sync.Mutex
			var attempts int
			var attemptMethods [][]string
			var attemptResumedIDs []string
			var attemptPrompts [][]string
			attempt1Stop := make(chan struct{})
			var stop1Once sync.Once
			stopAttempt1 := func() { stop1Once.Do(func() { close(attempt1Stop) }) }
			t.Cleanup(stopAttempt1)

			setup := `{"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"a1","options":[{"value":"a1","name":"A One"},{"value":"a2","name":"A Two"}]}]}`

			launch := func(agent handoffAgent, _ string) (*anyBackendProcess, error) {
				mu.Lock()
				attempts++
				attempt := attempts
				attemptMethods = append(attemptMethods, nil)
				attemptResumedIDs = append(attemptResumedIDs, "")
				attemptPrompts = append(attemptPrompts, nil)
				mu.Unlock()

				inRead, inWrite := io.Pipe()
				outRead, outWrite := io.Pipe()
				var stopOnce sync.Once
				stop := func() {
					stopOnce.Do(func() {
						_ = inWrite.Close()
						_ = inRead.Close()
						_ = outWrite.Close()
					})
				}
				if attempt == 1 {
					go func() {
						<-attempt1Stop
						stop()
					}()
				}
				go func() {
					defer func() { _ = outWrite.Close() }()
					reader := bufio.NewReader(inRead)
					for {
						line, err := reader.ReadBytes('\n')
						if len(bytes.TrimSpace(line)) > 0 {
							var msg struct {
								ID     json.RawMessage `json:"id"`
								Method string          `json:"method"`
								Params struct {
									SessionID string `json:"sessionId"`
									Prompt    []struct {
										Text string `json:"text"`
									} `json:"prompt"`
								} `json:"params"`
							}
							_ = json.Unmarshal(line, &msg)
							mu.Lock()
							attemptMethods[attempt-1] = append(attemptMethods[attempt-1], msg.Method)
							if msg.Method == "session/resume" {
								attemptResumedIDs[attempt-1] = msg.Params.SessionID
							}
							if msg.Method == "session/prompt" {
								var texts []string
								for _, block := range msg.Params.Prompt {
									texts = append(texts, block.Text)
								}
								attemptPrompts[attempt-1] = append(attemptPrompts[attempt-1], strings.Join(texts, "\n"))
							}
							mu.Unlock()

							switch msg.Method {
							case "initialize":
								_, _ = fmt.Fprintf(outWrite,
									`{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"resume":{}}}}}`+"\n",
									msg.ID)
							case "session/new":
								_, _ = fmt.Fprintf(outWrite,
									`{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"alpha-own-%d","configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"a1","options":[{"value":"a1","name":"A One"},{"value":"a2","name":"A Two"}]}]}}`+"\n",
									msg.ID, attempt)
							case "session/resume":
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":%s}`+"\n", msg.ID, setup)
								if attempt == 2 && tc.exitDuringCall == "session/resume" {
									return
								}
							case "session/set_config_option":
								if attempt == 2 && tc.exitDuringCall == "session/set_config_option" {
									return
								}
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{}}`+"\n", msg.ID)
							case "session/prompt":
								_, _ = fmt.Fprintf(outWrite,
									`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok"}}}}`+"\n",
									msg.Params.SessionID)
								_, _ = fmt.Fprintf(outWrite, `{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}`+"\n", msg.ID)
							}
						}
						if err != nil {
							return
						}
					}
				}()
				return &anyBackendProcess{stdin: inWrite, stdout: outRead, stop: stop}, nil
			}

			inRead, inWrite := io.Pipe()
			outRead, outWrite := io.Pipe()
			store, err := newAnyStore(dir)
			if err != nil {
				t.Fatalf("newAnyStore: %v", err)
			}
			router := newAnyAgentRouter(outWrite, store, launch)
			done := make(chan struct{})
			go func() {
				router.serve(inRead)
				_ = outWrite.Close()
				close(done)
			}()
			frames := make(chan anyFrame, 256)
			go func() {
				defer close(frames)
				reader := bufio.NewReader(outRead)
				for {
					line, err := reader.ReadBytes('\n')
					if line = bytes.TrimSpace(line); len(line) > 0 {
						var frame anyFrame
						if json.Unmarshal(line, &frame) == nil {
							frames <- frame
						}
					}
					if err != nil {
						return
					}
				}
			}()
			t.Cleanup(func() {
				_ = inWrite.Close()
				<-done
				_ = outRead.Close()
			})
			send := func(format string, args ...any) {
				t.Helper()
				if _, err := fmt.Fprintf(inWrite, format+"\n", args...); err != nil {
					t.Fatalf("send: %v", err)
				}
			}
			readUntil := func(match func(anyFrame) bool) anyFrame {
				t.Helper()
				deadline := time.After(5 * time.Second)
				for {
					select {
					case frame, ok := <-frames:
						if !ok {
							t.Fatal("router stopped")
						}
						if match(frame) {
							return frame
						}
					case <-deadline:
						t.Fatal("timed out waiting for frame")
					}
				}
			}

			send(`{"jsonrpc":"2.0","method":%q,"params":{"agents":[{"id":"alpha","label":"Alpha","providerId":"p","command":"alpha"}]}}`, anyAgentMethodConfigure)
			send(`{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":1}}`)
			readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"init"` })
			send(`{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
			created := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"new"` })
			var createdResult struct {
				SessionID string `json:"sessionId"`
			}
			if err := json.Unmarshal(created.Result, &createdResult); err != nil || createdResult.SessionID == "" {
				t.Fatalf("bad session/new result: %s", created.Result)
			}
			sessionID := createdResult.SessionID

			// Run one turn on attempt 1 so alpha joins alpha-own-1 and advances seen.
			send(`{"jsonrpc":"2.0","id":"p1","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"first question"}]}}`, sessionID)
			p1 := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"p1"` })
			if p1.Error != nil {
				t.Fatalf("first prompt failed: %+v", p1.Error)
			}

			// Stop attempt 1 cleanly after it has started so backendStopped records resume metadata.
			router.mu.Lock()
			session := router.sessions[sessionID]
			backend1 := session.backends["alpha"]
			wantSeen := backend1.seen
			router.mu.Unlock()
			if wantSeen == 0 {
				t.Fatal("expected attempt 1 to advance backend.seen")
			}

			stopAttempt1()
			select {
			case <-backend1.conn.done:
			case <-time.After(5 * time.Second):
				t.Fatal("timed out waiting for attempt 1 connection to close")
			}
			deadline := time.Now().Add(5 * time.Second)
			var resumedBeforeAttempt2 anyBackendMeta
			var ok bool
			for {
				router.mu.Lock()
				stopped := session.backends["alpha"] == nil
				resumedBeforeAttempt2, ok = session.resume["alpha"]
				if stopped && ok && tc.pickModel != "" {
					session.picked["alpha"] = tc.pickModel
				}
				router.mu.Unlock()
				if stopped && ok {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("timed out waiting for attempt 1 backendStopped (stopped=%v resume=%+v ok=%v)",
						stopped, resumedBeforeAttempt2, ok)
				}
				time.Sleep(5 * time.Millisecond)
			}
			if resumedBeforeAttempt2.SessionID != "alpha-own-1" || resumedBeforeAttempt2.Seen != wantSeen {
				t.Fatalf("resume before attempt 2 = %+v, want alpha-own-1 seen=%d",
					resumedBeforeAttempt2, wantSeen)
			}

			// Attempt 2 resumes alpha-own-1 and exits before backend.started is set.
			send(`{"jsonrpc":"2.0","id":"p2","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"second question"}]}}`, sessionID)
			p2 := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"p2"` })
			if p2.Error == nil {
				t.Fatalf("attempt 2 unexpectedly succeeded: %+v", p2)
			}
			if tc.exitDuringCall == "session/set_config_option" && !strings.Contains(p2.Error.Message, "stopped before it was ready") {
				t.Fatalf("attempt 2 answer = %+v, want stopped before it was ready", p2)
			}
			if tc.exitDuringCall == "session/resume" &&
				!strings.Contains(p2.Error.Message, "stopped before it was ready") &&
				!strings.Contains(p2.Error.Message, "stopped before it finished") {
				t.Fatalf("attempt 2 answer = %+v, want stopped error", p2)
			}

			// Wait for attempt 2 cleanup if it crossed backend.started right before EOF.
			deadline = time.Now().Add(5 * time.Second)
			var resumedAfterAttempt2 anyBackendMeta
			var gotPicked string
			for {
				router.mu.Lock()
				stopped := session.backends["alpha"] == nil
				resumedAfterAttempt2, ok = session.resume["alpha"]
				gotPicked = session.picked["alpha"]
				router.mu.Unlock()
				if stopped && ok {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("timed out waiting for attempt 2 cleanup (stopped=%v resume=%+v ok=%v)",
						stopped, resumedAfterAttempt2, ok)
				}
				time.Sleep(5 * time.Millisecond)
			}
			if resumedAfterAttempt2.SessionID != "alpha-own-1" || resumedAfterAttempt2.Seen != wantSeen {
				t.Fatalf("resume after attempt 2 = %+v, want alpha-own-1 seen=%d",
					resumedAfterAttempt2, wantSeen)
			}
			if tc.pickModel != "" && gotPicked != tc.pickModel {
				t.Fatalf("picked model after startup crash = %q, want %q", gotPicked, tc.pickModel)
			}

			// Attempt 3 must resume alpha-own-1 rather than opening a fresh session/new,
			// and must not replay the already-seen first turn as a handoff note.
			send(`{"jsonrpc":"2.0","id":"p3","method":"session/prompt","params":{"sessionId":%q,"prompt":[{"type":"text","text":"second question"}]}}`, sessionID)
			p3 := readUntil(func(f anyFrame) bool { return f.Method == "" && string(f.ID) == `"p3"` })
			if p3.Error != nil {
				t.Fatalf("attempt 3 prompt failed: %+v", p3.Error)
			}

			mu.Lock()
			defer mu.Unlock()
			if attempts != 3 {
				t.Fatalf("attempts = %d, want 3", attempts)
			}
			if attemptResumedIDs[2] != "alpha-own-1" {
				t.Fatalf("attempt 3 resumed sessionId = %q (methods=%v), want alpha-own-1",
					attemptResumedIDs[2], attemptMethods[2])
			}
			if slices.Contains(attemptMethods[2], "session/new") {
				t.Fatalf("attempt 3 opened a fresh session/new instead of resuming: methods=%v", attemptMethods[2])
			}
			if len(attemptPrompts[2]) != 1 || strings.Contains(attemptPrompts[2][0], "first question") {
				t.Fatalf("attempt 3 prompts = %q, expected resumed conversation without replaying first turn",
					attemptPrompts[2])
			}
		})
	}
}
