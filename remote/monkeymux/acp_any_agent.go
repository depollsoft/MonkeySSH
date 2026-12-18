package main

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"os/signal"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// An "any agent" chat is one native chat answered by whichever installed
// agent the user picks, turn by turn. Its bridge runs this router as its ACP
// provider. The router is an ACP agent to the bridge and an ACP client to
// the real agents: it starts them, shows their models as one grouped model
// option, sends each prompt to the agent whose model is selected, and tells
// an agent that joins what was said without it. The bridge, its replay and
// its clients need to know nothing about any of that.

const (
	anyAgentSubcommand      = "acp-any"
	anyAgentMethodConfigure = "_monkeymux/any_agent/configure"
	// anyAgentModelOption is the id of the model option clients see. Its
	// values are "<agent id>/<the agent's own model id>".
	anyAgentModelOption = "any_agent_model"
	// anyAgentModeOption stands in for an agent's session modes when it
	// reports them the older way, so a switch can replace them.
	anyAgentModeOption = "any_agent_mode"
)

var (
	// anyAgentConfigWait is how long a new chat waits to be told which
	// agents the machine has.
	anyAgentConfigWait = 45 * time.Second
	anyAgentStartWait  = 3 * time.Minute
	// anyAgentSteerWait bounds how long a steer waits for backend acknowledgement.
	anyAgentSteerWait = time.Minute
	// anyAgentIdleLife is how long an agent the user switched away from
	// keeps running, and anyAgentProbeLife how long one that was only
	// started to list its models does.
	anyAgentIdleLife  = 30 * time.Minute
	anyAgentProbeLife = 2 * time.Minute
	// anyAgentModelsLife is how long an agent's stored model list is shown
	// without asking the agent again, and anyAgentProblemLife how long an
	// agent that did not start is left alone unless the user picks it.
	anyAgentModelsLife  = 7 * 24 * time.Hour
	anyAgentProblemLife = time.Hour
	anyAgentSweepEvery  = 30 * time.Second
)

// anyAgentProviderCommand is the provider process of an any-agent bridge:
// this executable. Tests may override it.
var anyAgentProviderCommand = func() (*exec.Cmd, error) {
	exe, err := helperExecutable()
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(exe, anyAgentSubcommand)
	setCommandProcessGroup(cmd)
	return cmd, nil
}

// anyBackendProcess is a started agent.
type anyBackendProcess struct {
	claudeLaunch claudeAcpLaunch
	stdin        io.WriteCloser
	stdout       io.Reader
	stop         func()
}

type anyBackendLauncher func(agent handoffAgent, cwd string) (*anyBackendProcess, error)

// anyBackend is one agent taking part in a session.
type anyBackend struct {
	agent   handoffAgent
	process *anyBackendProcess
	conn    *anyConn
	// ready closes once the agent has a session or failed to get one.
	ready   chan struct{}
	failure *anyRPCError

	// The rest is guarded by the router's mutex.
	sessionID             string
	image, audio          bool
	embedded              bool
	mcpHTTP               bool
	mcpSSE                bool
	steering              bool
	isAntigravity         bool
	concurrentPromptSteer bool
	concurrentTurn        *anyConcurrentTurn
	models                []anyModel
	currentModel          string
	// modelOption is the id of the agent's own model option, or "" when it
	// lists models the older way or not at all.
	modelOption string
	// options are the agent's other options, as it sent them.
	options []json.RawMessage
	// modes is the stand-in for older session modes, or nil.
	modes    json.RawMessage
	commands json.RawMessage
	// status holds the agent's latest frame of each kind that describes it
	// rather than the conversation: its sign-in and its context use. They
	// are shown while the agent is the selected one.
	status map[string][]byte
	// seen is how much of the conversation the agent has been told, as a
	// count of the session's updates, and joined whether it has taken a
	// prompt of this conversation.
	seen   int
	joined bool
	// replay says what to do with the updates of a stored session of the
	// agent's own while it loads.
	replay anyReplay
	// discard marks an agent stopped because the conversation started
	// afresh: its own session is not gone back to.
	discard                        bool
	started                        bool
	stopped                        bool
	turns                          int
	used                           bool
	lastUsed                       time.Time
	customInstructionsPending      string
	customInstructionsFallback     string
	replayCustomInstructionsFilter *acpCustomInstructionsOutputFilter
}

// anyReplay is what happens to the conversation an agent replays while it
// loads a session of its own.
type anyReplay int

const (
	anyReplayNone anyReplay = iota
	// anyReplayShow makes it this chat's conversation: the chat is taking
	// over a conversation the agent had on its own.
	anyReplayShow
	// anyReplayDrop leaves it out: the chat already holds it.
	anyReplayDrop
)

// anyAdoption is a conversation an agent had on its own that a chat takes
// over when it opens.
type anyAdoption struct {
	agent, native string
}

type anySession struct {
	id string
	// setup holds the client's session/new or session/load params, which
	// every agent's own session is created from.
	setup map[string]json.RawMessage
	cwd   string
	// emit orders what goes to the client and into the stored session.
	emit sync.Mutex

	// The rest is guarded by the router's mutex.
	backends map[string]*anyBackend
	current  string
	// picked is the model the user chose per agent.
	picked    map[string]string
	items     anyItems
	title     string
	announced bool
	// resume holds the sessions of agents that are not running, which they
	// are started on again, and adopt the conversation to take over.
	resume map[string]anyBackendMeta
	adopt  *anyAdoption
	// firstByline names who answered a conversation the chat took over,
	// before any line of the router's said so.
	firstByline string
	// turn is the agent whose turn is running; a prompt for another agent
	// waits for it.
	turn      *anyBackend
	turnDone  *sync.Cond
	cancelled int
	// stampedSubagents tracks root-announced child session ids whose initial
	// subagent_update has already been observed, so later status-only patches
	// never overwrite an earlier explicit or previous-backend model.
	stampedSubagents     map[string]struct{}
	stampedSubagentOrder []string
}

type anyRoute struct {
	backend *anyBackend
	id      json.RawMessage
}

type anySteerEntry struct {
	cancel context.CancelFunc
}

type anyAgentRouter struct {
	client *anyConn
	store  *anyStore
	launch anyBackendLauncher

	mu         sync.Mutex
	initialize json.RawMessage
	agents     []handoffAgent
	configured chan struct{}
	sessions   map[string]*anySession
	// routes are the agents' requests the client has yet to answer, by the
	// id the client saw.
	routes    map[string]anyRoute
	nextRoute int
	// steers tracks cancellable in-flight client steering requests by request key.
	steers map[string]*anySteerEntry
	models anyModelCache
	probes chan struct{}
}

func newAnyAgentRouter(out io.Writer, store *anyStore, launch anyBackendLauncher) *anyAgentRouter {
	return &anyAgentRouter{
		client:     newAnyConn(out),
		store:      store,
		launch:     launch,
		configured: make(chan struct{}),
		sessions:   map[string]*anySession{},
		routes:     map[string]anyRoute{},
		steers:     map[string]*anySteerEntry{},
		models:     store.loadModels(),
		probes:     make(chan struct{}, 2),
	}
}

// anyAgentCommand runs the router over stdio until the bridge closes it or
// signals shutdown.
func anyAgentCommand(_ []string) {
	dir, err := defaultAnyStoreDir()
	if err != nil {
		os.Exit(1)
	}
	store, err := newAnyStore(dir)
	if err != nil {
		os.Exit(1)
	}
	router := newAnyAgentRouter(os.Stdout, store, launchAnyBackend)
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(sig)
	go func() {
		<-sig
		_ = os.Stdin.Close()
	}()
	router.serve(os.Stdin)
}

// launchAnyBackend starts an agent in its own process group so stopping it
// terminates any descendants it spawned.
func launchAnyBackend(agent handoffAgent, cwd string) (*anyBackendProcess, error) {
	cmd := newAnyBackendCommand(agent.Command)
	cmd.Dir = cwd
	cmd.Env = withForwardedAgentSocket(slices.Clone(os.Environ()))
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	claudeLaunch := prepareClaudeAcpLaunch(cmd, agent.ProviderID)
	if err := cmd.Start(); err != nil {
		claudeLaunch.close()
		return nil, err
	}
	var once sync.Once
	return &anyBackendProcess{stdin: stdin, stdout: stdout, claudeLaunch: claudeLaunch, stop: func() {
		once.Do(func() {
			_ = stdin.Close()
			terminateAnyBackendCommand(cmd)
			kill := time.AfterFunc(2*time.Second, func() { killCommandProcessGroup(cmd) })
			_ = cmd.Wait()
			claudeLaunch.close()
			kill.Stop()
		})
	}}, nil
}

func (a *anyAgentRouter) serve(in io.Reader) {
	stop := make(chan struct{})
	go a.sweep(stop)
	a.client.read(in, a.clientRequest, a.clientNotify, a.clientReply)
	close(stop)
	a.mu.Lock()
	var backends []*anyBackend
	for _, session := range a.sessions {
		for _, backend := range session.backends {
			backends = append(backends, backend)
		}
	}
	a.mu.Unlock()
	for _, backend := range backends {
		a.stopBackend(backend)
	}
	a.store.close()
}

func (a *anyAgentRouter) stopBackend(backend *anyBackend) {
	<-backend.ready
	if backend.process != nil {
		backend.process.stop()
	}
}

// sweep stops agents nobody has used for a while. The selected agent stays.
func (a *anyAgentRouter) sweep(stop <-chan struct{}) {
	ticker := time.NewTicker(anyAgentSweepEvery)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return
		case now := <-ticker.C:
			var idle []*anyBackend
			a.mu.Lock()
			for _, session := range a.sessions {
				for id, backend := range session.backends {
					life := anyAgentIdleLife
					if !backend.used {
						life = anyAgentProbeLife
					}
					select {
					case <-backend.ready:
					default:
						continue
					}
					if id != session.current && backend.turns == 0 && now.Sub(backend.lastUsed) > life {
						idle = append(idle, backend)
					}
				}
			}
			a.mu.Unlock()
			for _, backend := range idle {
				a.stopBackend(backend)
			}
		}
	}
}

func (a *anyAgentRouter) session(params json.RawMessage) *anySession {
	id := acpSessionID(params)
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.sessions[id]
}

// ---------------------------------------------------------------- client

func (a *anyAgentRouter) clientRequest(frame anyFrame, _ []byte) {
	switch frame.Method {
	case "initialize":
		a.mu.Lock()
		a.initialize = anyBackendInitializeParams(frame.Params)
		a.mu.Unlock()
		a.client.respond(frame.ID, map[string]any{
			"protocolVersion": 1,
			"agentCapabilities": map[string]any{
				"loadSession": true,
				"promptCapabilities": map[string]any{
					"image": true, "audio": false, "embeddedContext": true,
				},
				"mcpCapabilities": map[string]any{"http": true, "sse": true},
				"sessionCapabilities": map[string]any{
					"systemPrompt": map[string]any{},
				},
			},
			"agentInfo": map[string]any{
				"name": "monkeymux-any-agent", "title": "Any agent", "version": monkeyMuxVersion,
			},
			"authMethods": []any{},
			"_meta": map[string]any{
				"steering": map[string]any{"supported": true},
			},
		}, nil)
	case "session/new":
		go a.newSession(frame)
	case "session/load":
		go a.loadSession(frame)
	case "session/prompt":
		go a.prompt(frame)
	case "_session/steering":
		ctx, entry := a.beginSteer(frame.ID)
		snap := a.snapshotSteer(frame.Params)
		go a.steer(ctx, entry, frame, snap)
	case "session/set_config_option":
		a.setConfigOption(frame)
	default:
		go a.passOn(frame)
	}
}

func (a *anyAgentRouter) clientNotify(frame anyFrame, raw []byte) {
	switch frame.Method {
	case anyAgentMethodConfigure:
		var config struct {
			Agents []handoffAgent `json:"agents"`
		}
		if json.Unmarshal(frame.Params, &config) != nil {
			return
		}
		a.mu.Lock()
		a.agents = config.Agents
		byID := make(map[string]handoffAgent, len(config.Agents))
		for _, agent := range config.Agents {
			byID[agent.ID] = agent
		}
		// If an agent's launch command changed (for example turning YOLO off
		// removed permissive flags), retire existing processes so the next
		// turn restarts with the updated command while keeping resume state.
		var retired []*anyBackend
		var switched []*anySession
		for _, session := range a.sessions {
			// Show the same fallback the next prompt will use. The current
			// turn stays attached to session.turn even if the picker changes.
			if session.announced && byID[session.current].Command == "" {
				session.current = a.promptAgentLocked(session)
				switched = append(switched, session)
			}
			for id, backend := range session.backends {
				updated, ok := byID[id]
				if ok && updated.Command == backend.agent.Command && updated.Problem == "" {
					continue
				}
				// A hidden agent disappears from the picker at once. Keep its
				// active turn connected until leaveTurn receives the reply.
				// A changed command still takes effect immediately.
				if !ok && backend.turns > 0 {
					continue
				}
				session.retireBackendLocked(backend)
				retired = append(retired, backend)
			}
		}
		select {
		case <-a.configured:
		default:
			close(a.configured)
		}
		sessions := a.announcedSessionsLocked()
		a.mu.Unlock()
		for _, backend := range retired {
			go a.stopBackend(backend)
		}
		for _, session := range sessions {
			a.emitConfig(session)
		}
		for _, session := range switched {
			session.emit.Lock()
			a.emitCommandsEmitting(session)
			session.emit.Unlock()
		}
	case "session/cancel":
		id := acpSessionID(frame.Params)
		a.mu.Lock()
		session := a.sessions[id]
		var running []*anyBackend
		for _, candidate := range a.sessions {
			if session != nil && candidate != session {
				continue
			}
			for _, backend := range candidate.backends {
				if backend.turns > 0 {
					running = append(running, backend)
				}
			}
		}
		if session != nil {
			session.cancelled++
			session.turnDone.Broadcast()
		}
		a.mu.Unlock()
		for _, backend := range running {
			if session == nil {
				// A subagent's own session: its agent knows it by that id.
				_ = backend.conn.writeRaw(raw)
				continue
			}
			backend.conn.notify("session/cancel", map[string]string{"sessionId": backend.sessionID})
		}
	case "$/cancel_request":
		var params struct {
			RequestID json.RawMessage `json:"requestId"`
		}
		if json.Unmarshal(frame.Params, &params) != nil || len(params.RequestID) == 0 {
			return
		}
		key := acpRequestKey(params.RequestID)
		a.mu.Lock()
		entry := a.steers[key]
		delete(a.steers, key)
		a.mu.Unlock()
		if entry != nil {
			entry.cancel()
		}
	}
}

// clientReply hands the client's answer to the agent that asked.
func (a *anyAgentRouter) clientReply(frame anyFrame) {
	var id string
	if json.Unmarshal(frame.ID, &id) != nil {
		return
	}
	a.mu.Lock()
	route, ok := a.routes[id]
	delete(a.routes, id)
	a.mu.Unlock()
	if !ok {
		return
	}
	answer := map[string]any{"id": route.id}
	if frame.Error != nil {
		answer["error"] = frame.Error
	} else {
		answer["result"] = json.RawMessage(cmp.Or(string(frame.Result), "null"))
	}
	_ = route.backend.conn.write(answer)
}

func (a *anyAgentRouter) announcedSessionsLocked() []*anySession {
	var sessions []*anySession
	for _, session := range a.sessions {
		if session.announced {
			sessions = append(sessions, session)
		}
	}
	return sessions
}

func (a *anyAgentRouter) waitConfigured() *anyRPCError {
	select {
	case <-a.configured:
		return nil
	case <-time.After(anyAgentConfigWait):
		return anyError(-32000, "MonkeySSH has not said which agents this machine has. "+
			"Turn on Agent handoff in MonkeySSH's settings and open this chat again.")
	}
}

func (a *anyAgentRouter) agentLocked(id string) (handoffAgent, bool) {
	for _, agent := range a.agents {
		if agent.ID == id && agent.Command != "" {
			return agent, true
		}
	}
	return handoffAgent{}, false
}

func (a *anyAgentRouter) addSession(id string, params json.RawMessage) *anySession {
	session := &anySession{
		id: id, backends: map[string]*anyBackend{}, picked: map[string]string{},
		resume: map[string]anyBackendMeta{},
	}
	session.turnDone = sync.NewCond(&a.mu)
	_ = json.Unmarshal(params, &session.setup)
	_ = json.Unmarshal(session.setup["cwd"], &session.cwd)
	delete(session.setup, "sessionId")
	a.mu.Lock()
	a.sessions[id] = session
	a.mu.Unlock()
	return session
}

func (a *anyAgentRouter) newSession(frame anyFrame) {
	if failure := a.waitConfigured(); failure != nil {
		a.client.respond(frame.ID, nil, failure)
		return
	}
	id, err := newAnySessionID()
	if err != nil {
		a.client.respond(frame.ID, nil, anyError(-32603, "Could not create a session."))
		return
	}
	session := a.addSession(id, frame.Params)
	// The chat opens on the model picked last, or on the first agent that
	// starts.
	a.mu.Lock()
	var order []string
	if _, ok := a.agentLocked(a.models.LastAgent); ok {
		order = append(order, a.models.LastAgent)
		session.picked[a.models.LastAgent] = a.models.LastModel
	}
	for _, agent := range a.agents {
		if agent.Command != "" && !slices.Contains(order, agent.ID) {
			order = append(order, agent.ID)
		}
	}
	a.mu.Unlock()
	var problems []string
	started := false
	for _, agent := range order {
		a.mu.Lock()
		session.current = agent
		a.mu.Unlock()
		if _, failure := a.backend(session, agent); failure != nil {
			problems = append(problems, failure.Message)
			continue
		}
		started = true
		break
	}
	if !started {
		a.mu.Lock()
		delete(a.sessions, id)
		a.mu.Unlock()
		message := "No agent on this machine is set up for native chat."
		if len(problems) > 0 {
			message = strings.Join(problems, " ")
		}
		a.client.respond(frame.ID, nil, anyError(-32000, "%s", message))
		return
	}
	a.saveMeta(session)
	session.emit.Lock()
	a.mu.Lock()
	options := a.configOptionsLocked(session)
	session.announced = true
	a.mu.Unlock()
	a.client.respond(frame.ID, map[string]any{"sessionId": id, "configOptions": options}, nil)
	a.emitCommandsEmitting(session)
	session.emit.Unlock()
	go a.probe(session)
}

func (a *anyAgentRouter) loadSession(frame anyFrame) {
	id := acpSessionID(frame.Params)
	a.mu.Lock()
	session := a.sessions[id]
	a.mu.Unlock()
	frames, err := a.store.updates(id)
	restored := false
	if session == nil {
		meta, ok := a.store.loadMeta(id)
		if agent, native, adopted := anyAdoptedSession(id); adopted && !ok {
			a.adoptSession(frame, id, agent, native)
			return
		}
		if !ok || err != nil {
			a.client.respond(frame.ID, nil,
				anyError(-32002, "This conversation is no longer stored on this machine."))
			return
		}
		session = a.addSession(id, frame.Params)
		restored = true
		a.mu.Lock()
		session.current = meta.Agent
		session.title = meta.Title
		if meta.Agent != "" {
			session.picked[meta.Agent] = meta.Model
		}
		session.firstByline, session.items.byline = meta.Byline, meta.Byline
		maps.Copy(session.resume, meta.Backends)
		for _, stored := range frames {
			session.items.add(stored, id, nil)
		}
		a.mu.Unlock()
	}
	session.emit.Lock()
	for _, stored := range frames {
		_ = a.client.writeRaw(stored)
	}
	a.mu.Lock()
	title := session.title
	options := a.configOptionsLocked(session)
	session.announced = true
	a.mu.Unlock()
	if title != "" {
		a.client.notify("session/update", map[string]any{
			"sessionId": id,
			"update": map[string]any{
				"sessionUpdate": "session_info_update",
				"title":         title,
			},
		})
	}
	a.client.respond(frame.ID, map[string]any{"configOptions": options}, nil)
	a.emitCommandsEmitting(session)
	session.emit.Unlock()
	if restored {
		// The agent the chat was left on is the likeliest to be asked next.
		go func() {
			select {
			case <-a.configured:
				a.mu.Lock()
				current := session.current
				a.mu.Unlock()
				if current != "" {
					_, _ = a.backend(session, current)
				}
				a.probe(session)
			case <-time.After(anyAgentConfigWait):
			}
		}()
	}
}

// adoptSession opens a chat on a conversation one agent had on its own: the
// agent loads it, what it replays becomes the chat's conversation, and from
// then on any agent can be picked to go on with it.
func (a *anyAgentRouter) adoptSession(frame anyFrame, id string, agent string, native string) {
	if failure := a.waitConfigured(); failure != nil {
		a.client.respond(frame.ID, nil, failure)
		return
	}
	// What an attempt that was cut short stored would be replayed twice.
	a.store.forget(id)
	session := a.addSession(id, frame.Params)
	a.mu.Lock()
	session.current = agent
	session.adopt = &anyAdoption{agent: agent, native: native}
	a.mu.Unlock()
	if _, failure := a.backend(session, agent); failure != nil {
		a.mu.Lock()
		delete(a.sessions, id)
		a.mu.Unlock()
		a.store.forget(id)
		a.client.respond(frame.ID, nil, failure)
		return
	}
	a.saveMeta(session)
	session.emit.Lock()
	a.mu.Lock()
	title := session.title
	options := a.configOptionsLocked(session)
	session.announced = true
	a.mu.Unlock()
	if title != "" {
		a.client.notify("session/update", map[string]any{
			"sessionId": id,
			"update": map[string]any{
				"sessionUpdate": "session_info_update",
				"title":         title,
			},
		})
	}
	a.client.respond(frame.ID, map[string]any{"configOptions": options}, nil)
	a.emitCommandsEmitting(session)
	session.emit.Unlock()
	go a.probe(session)
}

func (a *anyAgentRouter) saveMeta(session *anySession) {
	a.mu.Lock()
	meta := anySessionMeta{
		Cwd:       session.cwd,
		Title:     session.title,
		Agent:     session.current,
		Model:     a.modelLocked(session, session.current),
		Byline:    session.firstByline,
		Backends:  maps.Clone(session.resume),
		UpdatedAt: time.Now().UTC(),
	}
	for id, backend := range session.backends {
		if backend.joined && backend.sessionID != "" && !backend.discard {
			meta.Backends[id] = anyBackendMeta{SessionID: backend.sessionID, Seen: backend.seen}
		}
	}
	a.mu.Unlock()
	a.store.saveMeta(session.id, meta)
}

// probe starts the agents whose models are not known, to list them.
func (a *anyAgentRouter) probe(session *anySession) {
	a.mu.Lock()
	var unknown []string
	for _, agent := range a.agents {
		cached, ok := a.models.Agents[agent.ID]
		life := anyAgentModelsLife
		if cached.Problem != "" {
			life = anyAgentProblemLife
		}
		if agent.Command != "" && session.backends[agent.ID] == nil && (!ok || time.Since(cached.At) > life) {
			unknown = append(unknown, agent.ID)
		}
	}
	a.mu.Unlock()
	var wait sync.WaitGroup
	for _, agent := range unknown {
		wait.Add(1)
		go func() {
			defer wait.Done()
			a.probes <- struct{}{}
			defer func() { <-a.probes }()
			_, _ = a.backend(session, agent)
		}()
	}
	wait.Wait()
}

// ------------------------------------------------------------ the agents

// retireBackendLocked preserves the conversation if the agent returns.
func (s *anySession) retireBackendLocked(backend *anyBackend) {
	id := backend.agent.ID
	if backend.joined && backend.sessionID != "" && !backend.discard {
		s.resume[id] = anyBackendMeta{SessionID: backend.sessionID, Seen: backend.seen}
	}
	delete(s.backends, id)
}

// backend returns the session's running agent, starting it first if needed.
func (a *anyAgentRouter) backend(session *anySession, agentID string) (*anyBackend, *anyRPCError) {
	a.mu.Lock()
	// A backend finishing its last turn may no longer accept new work.
	agent, ok := a.agentLocked(agentID)
	if !ok {
		problem := "That agent is not set up for native chat on this machine. Pick another model."
		for _, known := range a.agents {
			if known.ID == agentID && known.Problem != "" {
				problem = known.Problem
			}
		}
		a.mu.Unlock()
		return nil, anyError(-32000, "%s", problem)
	}
	backend := session.backends[agentID]
	if backend == nil {
		backend = &anyBackend{agent: agent, ready: make(chan struct{}), lastUsed: time.Now()}
		session.backends[agentID] = backend
		go a.startBackend(session, backend)
	}
	a.mu.Unlock()
	select {
	case <-backend.ready:
	case <-time.After(anyAgentStartWait):
		return nil, anyError(-32000, "%s is taking too long to start.", backend.agent.Label)
	}
	if backend.failure != nil {
		return nil, backend.failure
	}
	return backend, nil
}

func (a *anyAgentRouter) backendActiveLocked(session *anySession, backend *anyBackend) bool {
	return a.sessions[session.id] == session && session.backends[backend.agent.ID] == backend
}

func (a *anyAgentRouter) startBackend(session *anySession, backend *anyBackend) {
	label := backend.agent.Label
	// taking says the agent is started to take over a conversation. That
	// failing says nothing about whether the agent works.
	taking := false
	fail := func(failure *anyRPCError) {
		a.mu.Lock()
		active := a.backendActiveLocked(session, backend)
		if active {
			session.retireBackendLocked(backend)
		}
		store := func() {}
		if active && !taking {
			// The models it listed before still say what it offers once
			// it starts again.
			entry := a.models.Agents[backend.agent.ID]
			entry.Problem, entry.At = failure.Message, time.Now().UTC()
			store = a.rememberLocked(backend.agent.ID, entry)
		}
		a.mu.Unlock()
		store()
		backend.failure = failure
		if backend.process != nil {
			backend.process.stop()
		}
		close(backend.ready)
		if active {
			a.emitConfig(session)
		}
	}
	retiredError := func() *anyRPCError {
		return anyError(-32000, "%s was replaced before it finished starting.", label)
	}
	a.mu.Lock()
	active := a.backendActiveLocked(session, backend)
	a.mu.Unlock()
	if !active {
		fail(retiredError())
		return
	}
	process, err := a.launch(backend.agent, session.cwd)
	if err != nil {
		fail(anyError(-32000, "%s could not be started on this machine.", label))
		return
	}
	backend.process = process
	backend.conn = newAnyConn(process.stdin)
	go func() {
		backend.conn.read(process.stdout,
			func(frame anyFrame, raw []byte) { a.backendRequest(session, backend, frame, raw) },
			func(frame anyFrame, raw []byte) { a.backendNotify(session, backend, frame, raw) },
			nil)
		process.stop()
		a.backendStopped(session, backend)
	}()
	ctx, cancel := context.WithTimeout(context.Background(), anyAgentStartWait)
	defer cancel()
	a.mu.Lock()
	if !a.backendActiveLocked(session, backend) {
		a.mu.Unlock()
		fail(retiredError())
		return
	}
	initialize := anyBackendInitializeParams(a.initialize)
	a.mu.Unlock()
	result, failure := backend.conn.call(ctx, "initialize", initialize)
	if failure != nil {
		fail(anyError(-32000, "%s could not be started: %s", label, failure.Message))
		return
	}
	var initialized struct {
		AgentInfo struct {
			Name    string `json:"name"`
			Version string `json:"version"`
		} `json:"agentInfo"`
		Meta         json.RawMessage `json:"_meta"`
		Capabilities struct {
			Meta        json.RawMessage            `json:"_meta"`
			LoadSession bool                       `json:"loadSession"`
			Session     map[string]json.RawMessage `json:"sessionCapabilities"`
			Prompt      struct {
				Image    bool `json:"image"`
				Audio    bool `json:"audio"`
				Embedded bool `json:"embeddedContext"`
			} `json:"promptCapabilities"`
			MCP struct {
				HTTP bool `json:"http"`
				SSE  bool `json:"sse"`
			} `json:"mcpCapabilities"`
		} `json:"agentCapabilities"`
	}
	_ = json.Unmarshal(result, &initialized)
	backend.image = initialized.Capabilities.Prompt.Image
	backend.audio = initialized.Capabilities.Prompt.Audio
	backend.embedded = initialized.Capabilities.Prompt.Embedded
	backend.mcpHTTP = initialized.Capabilities.MCP.HTTP
	backend.mcpSSE = initialized.Capabilities.MCP.SSE
	backend.steering = anyBackendSupportsSteering(
		initialized.Meta,
		initialized.Capabilities.Meta,
		initialized.AgentInfo.Name,
		initialized.AgentInfo.Version,
	)
	backend.isAntigravity = anyBackendIsAntigravity(backend.agent.ID, initialized.AgentInfo.Name)
	backend.concurrentPromptSteer = !backend.steering &&
		(backend.isAntigravity || anyBackendIsCopilot(backend.agent.ID, initialized.AgentInfo.Name))

	setup := map[string]json.RawMessage{}
	for key, value := range session.setup {
		setup[key] = value
	}
	setup["mcpServers"] = anyUsableMcpServers(setup["mcpServers"], backend.mcpHTTP, backend.mcpSSE)
	if process.claudeLaunch.chromeEnabled() {
		addClaudeChromeOption(setup)
	}
	pendingCustomInstructions := ""
	if customText := acpSystemPromptText(setup["systemPrompt"]); customText != "" {
		if !acpInitializeSupportsSystemPrompt(result) {
			delete(setup, "systemPrompt")
			if acpInitializeSupportsAntigravitySystemPrompt(result) {
				setup["_meta"] = injectAntigravitySystemPromptMeta(setup["_meta"], customText)
			} else {
				pendingCustomInstructions = customText
			}
		}
	}
	canLoad := initialized.Capabilities.LoadSession
	canResume := anySupports(initialized.Capabilities.Session["resume"])

	a.mu.Lock()
	if !a.backendActiveLocked(session, backend) {
		a.mu.Unlock()
		fail(retiredError())
		return
	}
	backend.customInstructionsPending = pendingCustomInstructions
	backend.customInstructionsFallback = pendingCustomInstructions
	adopt := session.adopt
	if adopt != nil && adopt.agent == backend.agent.ID {
		session.adopt = nil
	} else {
		adopt = nil
	}
	stored, known := session.resume[backend.agent.ID]
	delete(session.resume, backend.agent.ID)
	a.mu.Unlock()
	taking = adopt != nil
	opened := false
	switch {
	case adopt != nil:
		if !canLoad {
			fail(anyError(-32000, "%s cannot load an earlier conversation, so another agent cannot go on with this one.", label))
			return
		}
		result, failure = a.openStored(ctx, session, backend, setup, adopt.native, "session/load", anyReplayShow)
		if failure != nil {
			fail(anyError(-32000, "%s could not load this conversation: %s", label, failure.Message))
			return
		}
		opened = true
	case known && (canResume || canLoad):
		// The agent goes on in the session it had, which holds everything
		// it was told. One that cannot is started afresh and told again.
		method, replay := "session/load", anyReplayDrop
		if canResume {
			method, replay = "session/resume", anyReplayNone
		}
		result, failure = a.openStored(ctx, session, backend, setup, stored.SessionID, method, replay)
		opened = failure == nil
	}
	if opened {
		a.mu.Lock()
		if !a.backendActiveLocked(session, backend) {
			a.mu.Unlock()
			fail(retiredError())
			return
		}
		backend.joined = true
		backend.seen = stored.Seen
		if adopt != nil {
			backend.seen = session.items.frames
			byline := backend.bylineLocked()
			session.firstByline = byline
			session.items.byline = byline
			for _, item := range session.items.items {
				if item.byline == "" {
					item.byline = byline
				}
			}
		}
		a.mu.Unlock()
		failure = nil
	} else {
		a.mu.Lock()
		backend.sessionID, backend.replay = "", anyReplayNone
		a.mu.Unlock()
		// The agent's updates follow its answer at once, and are told
		// apart by the session id in it.
		result, failure = backend.conn.callFirst(ctx, "session/new", setup, func(result json.RawMessage) {
			var created struct {
				SessionID string `json:"sessionId"`
			}
			_ = json.Unmarshal(result, &created)
			session.emit.Lock()
			a.mu.Lock()
			backend.sessionID = created.SessionID
			if a.backendActiveLocked(session, backend) {
				backend.applySetup(result)
			}
			a.mu.Unlock()
			session.emit.Unlock()
		})
	}
	if failure != nil {
		if failure.Code == -32000 && strings.Contains(strings.ToLower(failure.Message), "auth") {
			fail(anyError(-32000, "%s is not signed in on this machine. Open a %s chat from "+
				"MonkeySSH once to sign in, then pick its model again.", label, label))
			return
		}
		fail(anyError(-32000, "%s could not be started: %s", label, failure.Message))
		return
	}
	a.mu.Lock()
	if backend.sessionID == "" {
		a.mu.Unlock()
		fail(anyError(-32000, "%s did not open a session.", label))
		return
	}
	if !a.backendActiveLocked(session, backend) {
		a.mu.Unlock()
		fail(retiredError())
		return
	}
	if backend.stopped || backend.conn.closed() {
		a.mu.Unlock()
		fail(anyError(-32000, "%s stopped before it was ready.", label))
		return
	}
	backend.lastUsed = time.Now()
	picked := session.picked[backend.agent.ID]
	store := a.rememberModelsLocked(backend)
	a.mu.Unlock()
	store()
	if picked != "" {
		// A model that is gone is not an error here: the agent's own
		// default is shown instead.
		if setErr := a.setModel(session, backend, picked); setErr != nil && setErr != errAnyAgentStopped {
			a.mu.Lock()
			if a.backendActiveLocked(session, backend) && !backend.stopped && !backend.conn.closed() && session.picked[backend.agent.ID] == picked {
				delete(session.picked, backend.agent.ID)
			}
			a.mu.Unlock()
		}
	}
	a.mu.Lock()
	if !a.backendActiveLocked(session, backend) {
		a.mu.Unlock()
		fail(retiredError())
		return
	}
	if backend.stopped || backend.conn.closed() {
		a.mu.Unlock()
		fail(anyError(-32000, "%s stopped before it was ready.", label))
		return
	}
	backend.started = true
	a.mu.Unlock()
	close(backend.ready)
	session.emit.Lock()
	a.mu.Lock()
	active = a.backendActiveLocked(session, backend)
	current := active && session.current == backend.agent.ID
	a.mu.Unlock()
	if active {
		a.emitConfigEmitting(session)
	}
	if current {
		a.emitCommandsEmitting(session)
	}
	session.emit.Unlock()
}

// openStored has the agent open a session of its own it had before.
func (a *anyAgentRouter) openStored(
	ctx context.Context,
	session *anySession,
	backend *anyBackend,
	setup map[string]json.RawMessage,
	native string,
	method string,
	replay anyReplay,
) (json.RawMessage, *anyRPCError) {
	params := maps.Clone(setup)
	params["sessionId"], _ = json.Marshal(native)
	var replayFilter *acpCustomInstructionsOutputFilter
	if replay == anyReplayShow {
		replayFilter = newAcpCustomInstructionsOutputFilter()
	}
	a.mu.Lock()
	backend.sessionID, backend.replay, backend.replayCustomInstructionsFilter = native, replay, replayFilter
	a.mu.Unlock()
	// What the agent sends after its answer is new, not a replay.
	res, err := backend.conn.callFirst(ctx, method, params, func(result json.RawMessage) {
		session.emit.Lock()
		a.mu.Lock()
		filter := backend.replayCustomInstructionsFilter
		backend.replayCustomInstructionsFilter = nil
		a.mu.Unlock()
		if filter != nil {
			if flushed := filter.flushAll(); len(flushed) > 0 {
				a.publishBatchLocked(session, rawMessagesToBytes(flushed), backend, true)
			}
		}
		a.mu.Lock()
		backend.replay = anyReplayNone
		if a.backendActiveLocked(session, backend) {
			backend.applySetup(result)
		}
		a.mu.Unlock()
		session.emit.Unlock()
	})
	if err != nil {
		a.mu.Lock()
		backend.replayCustomInstructionsFilter = nil
		a.mu.Unlock()
	}
	return res, err
}

// anySupports reports whether a capability is advertised: present and
// neither null nor false.
func anySupports(raw json.RawMessage) bool {
	value := strings.TrimSpace(string(raw))
	return value != "" && value != "null" && value != "false"
}

// anyBackendInitializeParams rewrites a client's initialize params to ACP v1
// before forwarding them to backends, because the any-agent router itself
// speaks ACP v1 (agentInfo/agentCapabilities, blocking session/prompt, and
// _session/steering). Without this, dual-stack v2 clients cause v2-capable
// backends like claude-agent-acp and codex-acp to negotiate v2 and omit v1
// fields and _meta.steering.
func anyBackendInitializeParams(raw json.RawMessage) json.RawMessage {
	const fallback = `{"protocolVersion":1,"clientCapabilities":{}}`
	if len(bytes.TrimSpace(raw)) == 0 {
		return json.RawMessage(fallback)
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(raw, &params) != nil || params == nil {
		return json.RawMessage(fallback)
	}
	params["protocolVersion"] = json.RawMessage(`1`)
	delete(params, "info")
	delete(params, "capabilities")
	if _, ok := params["clientCapabilities"]; !ok {
		params["clientCapabilities"] = json.RawMessage(`{}`)
	}
	encoded, err := json.Marshal(params)
	if err != nil {
		return json.RawMessage(fallback)
	}
	return encoded
}

func anySteeringAdvertised(meta json.RawMessage) bool {
	if len(meta) == 0 {
		return false
	}
	var wrapper struct {
		Steering json.RawMessage `json:"steering"`
	}
	if json.Unmarshal(meta, &wrapper) != nil || len(wrapper.Steering) == 0 {
		return false
	}
	var flag bool
	if json.Unmarshal(wrapper.Steering, &flag) == nil {
		return flag
	}
	var object struct {
		Supported bool `json:"supported"`
	}
	return json.Unmarshal(wrapper.Steering, &object) == nil && object.Supported
}

// anyBackendSupportsSteering reports whether a backend accepts mid-turn
// steering with host-owned idle fallback. Older Codex and Claude adapters
// advertise steering too, but can start an untracked turn when idle.
func anyBackendSupportsSteering(meta, capMeta json.RawMessage, agentName, agentVersion string) bool {
	if !anySteeringAdvertised(meta) && !anySteeringAdvertised(capMeta) {
		return false
	}
	minimum, restricted := acpSteeringMinVersions[agentName]
	if !restricted {
		return true
	}
	return anyVersionAtLeast(agentVersion, minimum)
}

func anyBackendIsAntigravity(agentID, agentName string) bool {
	if agentID == "antigravity" {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(agentName)) {
	case "antigravity", "antigravity acp server", "antigravity-acp",
		"antigravity-cli", "google-antigravity", "google antigravity", "agy":
		return true
	default:
		return false
	}
}

func anyBackendIsCopilot(agentID, agentName string) bool {
	if agentID == "copilot" {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(agentName)) {
	case "copilot", "copilot-cli", "github-copilot", "github-copilot-cli",
		"github copilot", "github copilot cli", "@github/copilot", "@github/copilot-cli":
		return true
	default:
		return false
	}
}

var anyMessageSeq atomic.Uint64

func nextAnyUserMessageID() string {
	return fmt.Sprintf("monkeymux-any-user-%d-%d", time.Now().UnixNano(), anyMessageSeq.Add(1))
}

type anyProvisionalSteer struct {
	seq       int
	messageID string
	frames    [][]byte
	toClient  bool
	accepted  bool
}

type anyFlushedSteer struct {
	messageID  string
	startFrame int
	frameCount int
}

func isAnyPreAdmissionError(err *anyRPCError) bool {
	return err != nil && (err.Code == -32600 || err.Code == -32601 || err.Code == -32602)
}

// anyConcurrentTurn tracks overlapping v1 session/prompt RPCs for backends
// (Copilot CLI, Antigravity) that steer via concurrent session/prompt rather
// than _session/steering or session/cancel. Guarded by anyAgentRouter.mu.
type anyConcurrentTurn struct {
	inFlight      int
	nextSeq       int
	started       chan struct{}
	startedOK     bool
	done          chan struct{}
	hasResult     bool
	resultSeq     int
	result        json.RawMessage
	failure       *anyRPCError
	provisional   []anyProvisionalSteer
	publishedSeqs []int
	flushed       map[int]anyFlushedSteer
}

func (t *anyConcurrentTurn) markStartedLocked(ok bool) {
	select {
	case <-t.started:
		return
	default:
		t.startedOK = ok
		close(t.started)
	}
}

func (t *anyConcurrentTurn) cancelReservationLocked() {
	t.inFlight--
	if t.inFlight == 0 {
		close(t.done)
	}
}

func (t *anyConcurrentTurn) dropProvisionalLocked(seq int) {
	kept := t.provisional[:0]
	for _, entry := range t.provisional {
		if entry.seq != seq {
			kept = append(kept, entry)
		}
	}
	t.provisional = kept
}

func (t *anyConcurrentTurn) takeAllProvisionalLocked() []anyProvisionalSteer {
	entries := t.provisional
	t.provisional = nil
	for _, entry := range entries {
		t.publishedSeqs = append(t.publishedSeqs, entry.seq)
	}
	return entries
}

func (t *anyConcurrentTurn) settleProvisionalLocked(seq int, accepted bool) []anyProvisionalSteer {
	if accepted {
		for i := range t.provisional {
			if t.provisional[i].seq == seq {
				t.provisional[i].accepted = true
				break
			}
		}
	} else {
		t.dropProvisionalLocked(seq)
	}
	n := 0
	for n < len(t.provisional) && t.provisional[n].accepted {
		t.publishedSeqs = append(t.publishedSeqs, t.provisional[n].seq)
		n++
	}
	if n == 0 {
		return nil
	}
	ready := make([]anyProvisionalSteer, n)
	copy(ready, t.provisional[:n])
	t.provisional = t.provisional[n:]
	return ready
}

func (t *anyConcurrentTurn) finishLocked(seq int, result json.RawMessage, failure *anyRPCError) {
	if !(seq > 0 && isAnyPreAdmissionError(failure)) && (!t.hasResult || seq >= t.resultSeq) {
		t.hasResult = true
		t.resultSeq = seq
		t.result = result
		t.failure = failure
	}
	t.inFlight--
	if t.inFlight == 0 {
		close(t.done)
	}
}

type anySemver struct {
	numbers []int
	pre     []string
}

func parseAnySemver(value string) (anySemver, bool) {
	if value == "" {
		return anySemver{}, false
	}
	coreAndPre := value
	if before, after, ok := strings.Cut(value, "+"); ok {
		if !validAnySemverSuffix(after) {
			return anySemver{}, false
		}
		coreAndPre = before
	}
	core := coreAndPre
	var pre []string
	if before, after, ok := strings.Cut(coreAndPre, "-"); ok {
		if !validAnySemverSuffix(after) {
			return anySemver{}, false
		}
		core = before
		pre = strings.Split(after, ".")
	}
	parts := strings.Split(core, ".")
	if len(parts) < 2 || len(parts) > 4 {
		return anySemver{}, false
	}
	numbers := make([]int, len(parts))
	for i, part := range parts {
		if part == "" {
			return anySemver{}, false
		}
		for j := 0; j < len(part); j++ {
			if part[j] < '0' || part[j] > '9' {
				return anySemver{}, false
			}
		}
		n, err := strconv.Atoi(part)
		if err != nil {
			return anySemver{}, false
		}
		numbers[i] = n
	}
	return anySemver{numbers: numbers, pre: pre}, true
}

func validAnySemverSuffix(value string) bool {
	if value == "" {
		return false
	}
	for _, part := range strings.Split(value, ".") {
		if part == "" {
			return false
		}
		for i := 0; i < len(part); i++ {
			c := part[i]
			if !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '-') {
				return false
			}
		}
	}
	return true
}

func anyVersionAtLeast(version, minimum string) bool {
	a, ok := parseAnySemver(version)
	if !ok {
		return false
	}
	b, ok := parseAnySemver(minimum)
	if !ok {
		return false
	}
	count := max(len(a.numbers), len(b.numbers))
	for i := 0; i < count; i++ {
		av, bv := 0, 0
		if i < len(a.numbers) {
			av = a.numbers[i]
		}
		if i < len(b.numbers) {
			bv = b.numbers[i]
		}
		if av != bv {
			return av > bv
		}
	}
	if len(a.pre) == 0 {
		return true
	}
	if len(b.pre) == 0 {
		return false
	}
	for i := 0; i < len(a.pre) && i < len(b.pre); i++ {
		av, bv := a.pre[i], b.pre[i]
		if av == bv {
			continue
		}
		an, aErr := strconv.Atoi(av)
		bn, bErr := strconv.Atoi(bv)
		if aErr == nil && bErr == nil {
			return an > bn
		}
		if aErr == nil {
			return false
		}
		if bErr == nil {
			return true
		}
		return av > bv
	}
	return len(a.pre) >= len(b.pre)
}

// bylineLocked names the agent and the model it answers with.
func (b *anyBackend) bylineLocked() string {
	for _, model := range b.models {
		if model.ID == b.currentModel && cmp.Or(model.Name, model.ID) != "" {
			return b.agent.Label + " · " + cmp.Or(model.Name, model.ID)
		}
	}
	return b.agent.Label
}

// usageLocked is the size of the agent's context and how much of it is in
// use, in tokens, or zeros when the agent has not said.
func (b *anyBackend) usageLocked() (window int64, used int64) {
	var usage struct {
		Params struct {
			Update struct {
				Used int64 `json:"used"`
				Size int64 `json:"size"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(b.status["usage_update"], &usage) != nil {
		return 0, 0
	}
	return usage.Params.Update.Size, usage.Params.Update.Used
}

// offersLocked reports whether the agent has a command of its own by that
// name.
func (b *anyBackend) offersLocked(name string) bool {
	return slices.Contains(anyCommandNames(b.commands), name)
}

func anyCommandNames(commands json.RawMessage) []string {
	var list []struct {
		Name string `json:"name"`
	}
	_ = json.Unmarshal(commands, &list)
	names := make([]string, 0, len(list))
	for _, command := range list {
		names = append(names, strings.ToLower(strings.TrimPrefix(command.Name, "/")))
	}
	return names
}

// anyWithFreshCommand adds the router's own /clear to an agent's commands
// when the agent has no command that starts afresh.
func anyWithFreshCommand(commands json.RawMessage) json.RawMessage {
	for _, name := range anyCommandNames(commands) {
		if slices.Contains(anyFreshCommands, name) {
			return commands
		}
	}
	var list []json.RawMessage
	_ = json.Unmarshal(commands, &list)
	own, _ := json.Marshal(map[string]string{
		"name":        anyFreshCommands[0],
		"description": "Start a new context: every agent forgets the conversation so far",
	})
	data, _ := json.Marshal(append(list, own))
	return data
}

// rememberModelsLocked keeps what the agent offers now. The caller runs the
// returned function once it has let go of the mutex, to store it for the
// next chat.
func (a *anyAgentRouter) rememberModelsLocked(backend *anyBackend) func() {
	return a.rememberLocked(backend.agent.ID,
		anyAgentModels{Models: backend.models, Current: backend.currentModel, At: time.Now().UTC()})
}

func (a *anyAgentRouter) rememberLocked(agent string, entry anyAgentModels) func() {
	a.models.Agents[agent] = entry
	return func() {
		a.store.updateModels(func(cache *anyModelCache) {
			a.mu.Lock()
			latest, ok := a.models.Agents[agent]
			a.mu.Unlock()
			if ok {
				cache.Agents[agent] = latest
			}
		})
	}
}

// backendStopped tidies up after an agent's process ended.
func (a *anyAgentRouter) backendStopped(session *anySession, backend *anyBackend) {
	a.mu.Lock()
	backend.stopped = true
	active := backend.started && a.backendActiveLocked(session, backend)
	if active {
		session.retireBackendLocked(backend)
	}
	var withdrawn []string
	for id, route := range a.routes {
		if route.backend == backend {
			withdrawn = append(withdrawn, id)
			delete(a.routes, id)
		}
	}
	announced := session.announced
	a.mu.Unlock()
	// Nobody is left to take the answers to what the agent asked.
	for _, id := range withdrawn {
		a.client.notify("$/cancel_request", map[string]string{"requestId": id})
	}
	if active && announced {
		a.emitConfig(session)
	}
}

// applySetup takes the models, options and modes of a session/new result.
func (b *anyBackend) applySetup(result json.RawMessage) {
	var setup struct {
		ConfigOptions []json.RawMessage `json:"configOptions"`
		Models        *struct {
			Available []json.RawMessage `json:"availableModels"`
			Current   string            `json:"currentModelId"`
		} `json:"models"`
		Modes *struct {
			Available []struct {
				ID          string `json:"id"`
				Name        string `json:"name"`
				Description string `json:"description,omitempty"`
			} `json:"availableModes"`
			Current string `json:"currentModeId"`
		} `json:"modes"`
	}
	if json.Unmarshal(result, &setup) != nil {
		return
	}
	hasMode := b.applyConfigOptions(setup.ConfigOptions)
	if b.modelOption == "" && setup.Models != nil {
		b.models = nil
		for _, raw := range setup.Models.Available {
			var model struct {
				ID          string `json:"id"`
				ModelID     string `json:"modelId"`
				Name        string `json:"name"`
				Description string `json:"description"`
			}
			if json.Unmarshal(raw, &model) == nil && cmp.Or(model.ModelID, model.ID) != "" {
				b.models = append(b.models, anyModel{
					ID: cmp.Or(model.ModelID, model.ID), Name: model.Name, Description: model.Description,
				})
			}
		}
		b.currentModel = setup.Models.Current
	}
	if !hasMode && setup.Modes != nil && len(setup.Modes.Available) > 0 {
		options := make([]map[string]string, 0, len(setup.Modes.Available))
		for _, mode := range setup.Modes.Available {
			option := map[string]string{"value": mode.ID, "name": cmp.Or(mode.Name, mode.ID)}
			if mode.Description != "" {
				option["description"] = mode.Description
			}
			options = append(options, option)
		}
		b.modes, _ = json.Marshal(map[string]any{
			"id": anyAgentModeOption, "name": "Mode", "category": "mode", "type": "select",
			"currentValue": setup.Modes.Current, "options": options,
		})
	}
}

// applyConfigOptions takes the agent's options: its model option becomes the
// agent's group of the shared one, the rest are shown as they are. It
// reports whether the agent has a mode option.
func (b *anyBackend) applyConfigOptions(options []json.RawMessage) bool {
	b.options = nil
	found, hasMode := false, false
	for _, raw := range options {
		var option struct {
			ID           string            `json:"id"`
			Category     string            `json:"category"`
			Type         string            `json:"type"`
			CurrentValue json.RawMessage   `json:"currentValue"`
			Options      []json.RawMessage `json:"options"`
		}
		if json.Unmarshal(raw, &option) != nil {
			continue
		}
		category := strings.ToLower(option.Category)
		if !found && option.Type == "select" && category == "model" {
			found = true
			b.modelOption = option.ID
			b.models = anySelectValues(option.Options, "")
			_ = json.Unmarshal(option.CurrentValue, &b.currentModel)
			continue
		}
		hasMode = hasMode || category == "mode"
		b.options = append(b.options, raw)
	}
	if hasMode {
		b.modes = nil
	}
	return hasMode
}

// anySelectValues flattens a select option's values; a value of a group is
// named after both.
func anySelectValues(options []json.RawMessage, group string) []anyModel {
	var values []anyModel
	for _, raw := range options {
		var option struct {
			Value       string            `json:"value"`
			Name        string            `json:"name"`
			Description string            `json:"description"`
			Group       *string           `json:"group"`
			Options     []json.RawMessage `json:"options"`
		}
		if json.Unmarshal(raw, &option) != nil {
			continue
		}
		if option.Group != nil {
			values = append(values, anySelectValues(option.Options, option.Name)...)
			continue
		}
		name := cmp.Or(option.Name, option.Value)
		if group != "" {
			name = group + " · " + name
		}
		values = append(values, anyModel{ID: option.Value, Name: name, Description: option.Description})
	}
	return values
}

// anyUsableMcpServers drops the servers an agent cannot connect to.
func anyUsableMcpServers(raw json.RawMessage, http bool, sse bool) json.RawMessage {
	var servers []json.RawMessage
	if json.Unmarshal(raw, &servers) != nil {
		return json.RawMessage("[]")
	}
	usable := make([]json.RawMessage, 0, len(servers))
	for _, server := range servers {
		var kind struct {
			Type string `json:"type"`
		}
		_ = json.Unmarshal(server, &kind)
		if (kind.Type == "http" && !http) || (kind.Type == "sse" && !sse) {
			continue
		}
		usable = append(usable, server)
	}
	data, _ := json.Marshal(usable)
	return data
}

// setModel selects one of the agent's own models.
func (a *anyAgentRouter) setModel(session *anySession, backend *anyBackend, model string) *anyRPCError {
	a.mu.Lock()
	option, current, own := backend.modelOption, backend.currentModel, backend.sessionID
	listed := len(backend.models) > 0
	a.mu.Unlock()
	if model == "" || model == current || !listed {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	if option == "" {
		_, failure := backend.conn.callFirst(ctx, "session/set_model",
			map[string]string{"sessionId": own, "modelId": model},
			func(json.RawMessage) {
				session.emit.Lock()
				a.mu.Lock()
				if a.backendActiveLocked(session, backend) {
					backend.currentModel = model
				}
				a.mu.Unlock()
				session.emit.Unlock()
			})
		return failure
	}
	_, failure := backend.conn.callFirst(ctx, "session/set_config_option",
		map[string]string{"sessionId": own, "configId": option, "value": model},
		func(result json.RawMessage) {
			var store func()
			session.emit.Lock()
			a.mu.Lock()
			if a.backendActiveLocked(session, backend) {
				applied := a.applyOptionsResultLocked(backend, result)
				backend.currentModel = model
				if applied {
					store = a.rememberModelsLocked(backend)
				}
			}
			a.mu.Unlock()
			session.emit.Unlock()
			if store != nil {
				store()
			}
		})
	return failure
}

func (a *anyAgentRouter) applyOptionsResultLocked(backend *anyBackend, result json.RawMessage) bool {
	var answer struct {
		ConfigOptions []json.RawMessage `json:"configOptions"`
	}
	if json.Unmarshal(result, &answer) == nil && answer.ConfigOptions != nil {
		backend.applyConfigOptions(answer.ConfigOptions)
		return true
	}
	return false
}

// ------------------------------------------------------- what clients see

// modelLocked is the agent's model the session would use.
func (a *anyAgentRouter) modelLocked(session *anySession, agent string) string {
	if picked := session.picked[agent]; picked != "" {
		return picked
	}
	if backend := session.backends[agent]; backend != nil && backend.currentModel != "" {
		return backend.currentModel
	}
	return a.models.Agents[agent].Current
}

func (a *anyAgentRouter) modelsLocked(session *anySession, agent string) []anyModel {
	if backend := session.backends[agent]; backend != nil && len(backend.models) > 0 {
		return backend.models
	}
	return a.models.Agents[agent].Models
}

// configOptionsLocked is the session's options: one model option with a
// group per agent, then the selected agent's own.
func (a *anyAgentRouter) configOptionsLocked(session *anySession) []json.RawMessage {
	type value struct {
		Value       string `json:"value"`
		Name        string `json:"name"`
		Description string `json:"description,omitempty"`
	}
	type group struct {
		Group   string  `json:"group"`
		Name    string  `json:"name"`
		Options []value `json:"options"`
	}
	groups := []group{}
	for _, agent := range a.agents {
		if agent.Command == "" {
			continue
		}
		current := a.modelLocked(session, agent.ID)
		entry := group{Group: agent.ID, Name: agent.Label}
		if problem := a.models.Agents[agent.ID].Problem; problem != "" && session.backends[agent.ID] == nil {
			// Picking it tries again, and a prompt says the same.
			entry.Options = []value{{Value: agent.ID + "/" + current, Name: "Not available", Description: problem}}
			groups = append(groups, entry)
			continue
		}
		listed := false
		for _, model := range a.modelsLocked(session, agent.ID) {
			listed = listed || model.ID == current
			entry.Options = append(entry.Options, value{
				Value: agent.ID + "/" + model.ID, Name: cmp.Or(model.Name, model.ID),
				Description: model.Description,
			})
		}
		if !listed {
			entry.Options = append(entry.Options, value{
				Value: agent.ID + "/" + current, Name: cmp.Or(current, "Default model"),
			})
		}
		groups = append(groups, entry)
	}
	currentValue := ""
	if session.current != "" {
		currentValue = session.current + "/" + a.modelLocked(session, session.current)
	}
	model, _ := json.Marshal(map[string]any{
		"id": anyAgentModelOption, "name": "Model", "category": "model", "type": "select",
		"currentValue": currentValue,
		"options":      groups,
	})
	options := []json.RawMessage{model}
	if backend := session.backends[session.current]; backend != nil {
		options = append(options, backend.options...)
		if backend.modes != nil {
			options = append(options, backend.modes)
		}
	}
	return options
}

func (a *anyAgentRouter) emitConfig(session *anySession) {
	session.emit.Lock()
	defer session.emit.Unlock()
	a.emitConfigEmitting(session)
}

func (a *anyAgentRouter) emitConfigEmitting(session *anySession) {
	a.mu.Lock()
	announced := session.announced
	options := a.configOptionsLocked(session)
	a.mu.Unlock()
	if announced {
		a.client.notify("session/update", map[string]any{
			"sessionId": session.id,
			"update":    map[string]any{"sessionUpdate": "config_option_update", "configOptions": options},
		})
	}
}

// emitCommandsEmitting shows the selected agent's commands and what it last
// said about itself. Callers must hold session.emit.
func (a *anyAgentRouter) emitCommandsEmitting(session *anySession) {
	a.mu.Lock()
	announced := session.announced
	commands := json.RawMessage("[]")
	var status [][]byte
	if backend := session.backends[session.current]; backend != nil {
		if backend.commands != nil {
			commands = backend.commands
		}
		commands = anyWithFreshCommand(commands)
		for _, kind := range slices.Sorted(maps.Keys(backend.status)) {
			status = append(status, backend.status[kind])
		}
	}
	a.mu.Unlock()
	if !announced {
		return
	}
	a.client.notify("session/update", map[string]any{
		"sessionId": session.id,
		"update": map[string]any{
			"sessionUpdate": "available_commands_update", "availableCommands": commands,
		},
	})
	for _, frame := range status {
		_ = a.client.writeRaw(frame)
	}
}

// showStatus keeps a frame in which the agent describes itself and shows it
// if the agent is the selected one.
func (a *anyAgentRouter) showStatus(session *anySession, backend *anyBackend, kind string, frame []byte) {
	session.emit.Lock()
	defer session.emit.Unlock()
	a.mu.Lock()
	active := a.backendActiveLocked(session, backend)
	if active {
		if backend.status == nil {
			backend.status = map[string][]byte{}
		}
		backend.status[kind] = frame
	}
	show := active && session.announced && session.current == backend.agent.ID
	a.mu.Unlock()
	if show {
		_ = a.client.writeRaw(frame)
	}
}

// publish sends a part of the conversation to the client and stores it.
func (a *anyAgentRouter) publish(session *anySession, frame []byte, via *anyBackend, toClient bool) {
	a.publishBatch(session, [][]byte{frame}, via, toClient)
}

// publishBatch stores and optionally forwards frames as one contiguous unit.
func (a *anyAgentRouter) publishBatch(session *anySession, frames [][]byte, via *anyBackend, toClient bool) {
	if len(frames) == 0 {
		return
	}
	session.emit.Lock()
	defer session.emit.Unlock()
	a.publishBatchLocked(session, frames, via, toClient)
}

func (a *anyAgentRouter) publishBatchLocked(session *anySession, frames [][]byte, via *anyBackend, toClient bool) int {
	if len(frames) == 0 {
		return 0
	}
	for _, frame := range frames {
		if toClient {
			_ = a.client.writeRaw(frame)
		}
		a.store.appendUpdate(session.id, frame)
	}
	a.mu.Lock()
	startFrame := session.items.frames
	for _, frame := range frames {
		session.items.add(frame, session.id, via)
	}
	a.mu.Unlock()
	return startFrame
}

func (a *anyAgentRouter) flushProvisionalSteers(session *anySession, backend *anyBackend) {
	session.emit.Lock()
	defer session.emit.Unlock()
	a.mu.Lock()
	turn := backend.concurrentTurn
	if turn == nil || len(turn.provisional) == 0 {
		a.mu.Unlock()
		return
	}
	entries := turn.takeAllProvisionalLocked()
	a.mu.Unlock()
	for _, entry := range entries {
		startFrame := a.publishBatchLocked(session, entry.frames, backend, entry.toClient)
		if !entry.accepted {
			a.mu.Lock()
			if turn.flushed == nil {
				turn.flushed = map[int]anyFlushedSteer{}
			}
			turn.flushed[entry.seq] = anyFlushedSteer{
				messageID:  entry.messageID,
				startFrame: startFrame,
				frameCount: len(entry.frames),
			}
			a.mu.Unlock()
		}
	}
}

func (a *anyAgentRouter) settleProvisionalSteer(
	session *anySession,
	backend *anyBackend,
	turn *anyConcurrentTurn,
	seq int,
	rpcErr *anyRPCError,
	delivered bool,
) {
	admitted := delivered && (rpcErr == nil || rpcErr.Code == -32800)
	session.emit.Lock()
	defer session.emit.Unlock()
	a.mu.Lock()
	var retract *anyFlushedSteer
	if admitted {
		delete(turn.flushed, seq)
	} else if flushed, ok := turn.flushed[seq]; ok {
		delete(turn.flushed, seq)
		if !delivered || isAnyPreAdmissionError(rpcErr) {
			copyFlushed := flushed
			retract = &copyFlushed
			turn.publishedSeqs = slices.DeleteFunc(turn.publishedSeqs, func(s int) bool { return s == seq })
			for otherSeq, other := range turn.flushed {
				if other.startFrame > flushed.startFrame {
					other.startFrame -= flushed.frameCount
					turn.flushed[otherSeq] = other
				}
			}
		}
	}
	entries := turn.settleProvisionalLocked(seq, admitted)
	a.mu.Unlock()
	if retract != nil {
		a.store.removeMessage(session.id, retract.messageID)
		a.mu.Lock()
		session.items.removeUserMessage(retract.messageID, retract.startFrame, retract.frameCount)
		a.mu.Unlock()
	}
	for _, entry := range entries {
		a.publishBatchLocked(session, entry.frames, backend, entry.toClient)
	}
}

// anyUpdateFrame is a message chunk of the router's own. Its message id
// keeps a client from joining it to the agent's chunks around it.
func anyUpdateFrame(session string, kind string, message string, content json.RawMessage) []byte {
	data, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": session,
			"update":    map[string]any{"sessionUpdate": kind, "messageId": message, "content": content},
		},
	})
	return data
}

func anyTextBlock(text string) json.RawMessage {
	data, _ := json.Marshal(map[string]string{"type": "text", "text": text})
	return data
}

// --------------------------------------------------------------- requests

func (a *anyAgentRouter) setConfigOption(frame anyFrame) {
	var params struct {
		ConfigID string          `json:"configId"`
		Value    json.RawMessage `json:"value"`
	}
	session := a.session(frame.Params)
	if session == nil || json.Unmarshal(frame.Params, &params) != nil {
		a.client.respond(frame.ID, nil, anyError(-32602, "Unknown session."))
		return
	}
	if params.ConfigID != anyAgentModelOption {
		go a.setAgentOption(session, frame, params.ConfigID, params.Value)
		return
	}
	var value string
	_ = json.Unmarshal(params.Value, &value)
	agent, model, _ := strings.Cut(value, "/")
	session.emit.Lock()
	a.mu.Lock()
	if _, ok := a.agentLocked(agent); !ok {
		a.mu.Unlock()
		session.emit.Unlock()
		a.client.respond(frame.ID, nil, anyError(-32602, "That model is not available on this machine."))
		return
	}
	switched := session.current != agent
	session.current = agent
	session.picked[agent] = model
	a.models.LastAgent, a.models.LastModel = agent, model
	backend := session.backends[agent]
	if backend != nil {
		backend.lastUsed = time.Now()
	}
	options := a.configOptionsLocked(session)
	a.mu.Unlock()
	// The picker answers at once. The agent starts, or changes model,
	// behind it, and a prompt sent meanwhile waits for that.
	a.client.respond(frame.ID, map[string]any{"configOptions": options}, nil)
	if switched {
		a.emitCommandsEmitting(session)
	}
	session.emit.Unlock()
	go a.store.updateModels(func(cache *anyModelCache) { cache.LastAgent, cache.LastModel = agent, model })
	go a.saveMeta(session)
	go func() {
		if backend == nil {
			// Starting applies the picked model.
			_, _ = a.backend(session, agent)
			return
		}
		<-backend.ready
		if backend.failure == nil && a.setModel(session, backend, model) == nil {
			session.emit.Lock()
			a.mu.Lock()
			active := a.backendActiveLocked(session, backend)
			a.mu.Unlock()
			if active {
				a.emitConfigEmitting(session)
			}
			session.emit.Unlock()
		}
	}()
}

// setAgentOption changes one of the selected agent's own options.
func (a *anyAgentRouter) setAgentOption(session *anySession, frame anyFrame, id string, value json.RawMessage) {
	a.mu.Lock()
	current := session.current
	a.mu.Unlock()
	backend, failure := a.backend(session, current)
	if failure != nil {
		a.client.respond(frame.ID, nil, failure)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	var responded atomic.Bool
	if id == anyAgentModeOption {
		var mode string
		_ = json.Unmarshal(value, &mode)
		_, failure = backend.conn.callFirst(ctx, "session/set_mode",
			map[string]string{"sessionId": backend.sessionID, "modeId": mode},
			func(json.RawMessage) {
				session.emit.Lock()
				a.mu.Lock()
				if a.backendActiveLocked(session, backend) {
					backend.setMode(mode)
				}
				options := a.configOptionsLocked(session)
				a.mu.Unlock()
				responded.Store(true)
				a.client.respond(frame.ID, map[string]any{"configOptions": options}, nil)
				session.emit.Unlock()
			})
	} else {
		_, failure = backend.conn.callFirst(ctx, "session/set_config_option", map[string]any{
			"sessionId": backend.sessionID, "configId": id, "value": value,
		}, func(result json.RawMessage) {
			var store func()
			session.emit.Lock()
			a.mu.Lock()
			if a.backendActiveLocked(session, backend) && a.applyOptionsResultLocked(backend, result) {
				store = a.rememberModelsLocked(backend)
			}
			options := a.configOptionsLocked(session)
			a.mu.Unlock()
			responded.Store(true)
			a.client.respond(frame.ID, map[string]any{"configOptions": options}, nil)
			session.emit.Unlock()
			if store != nil {
				store()
			}
		})
	}
	if failure != nil && !responded.Load() {
		a.client.respond(frame.ID, nil, failure)
	}
}

func (b *anyBackend) setMode(mode string) {
	var option map[string]json.RawMessage
	if b.modes == nil || json.Unmarshal(b.modes, &option) != nil {
		return
	}
	option["currentValue"], _ = json.Marshal(mode)
	b.modes, _ = json.Marshal(option)
}

// passOn sends a request the router has no part in to the selected agent.
func (a *anyAgentRouter) passOn(frame anyFrame) {
	session := a.session(frame.Params)
	if session == nil {
		a.client.respond(frame.ID, nil, anyError(-32601, "Method not found: %s", frame.Method))
		return
	}
	a.mu.Lock()
	current := session.current
	a.mu.Unlock()
	backend, failure := a.backend(session, current)
	if failure != nil {
		a.client.respond(frame.ID, nil, failure)
		return
	}
	result, failure := backend.conn.call(context.Background(), frame.Method,
		anyWithSession(frame.Params, backend.sessionID))
	if failure != nil {
		a.client.respond(frame.ID, nil, failure)
		return
	}
	a.client.respond(frame.ID, result, nil)
}

// anyWithSession returns params naming session.
func anyWithSession(params json.RawMessage, session string) json.RawMessage {
	var fields map[string]json.RawMessage
	if json.Unmarshal(params, &fields) != nil {
		return params
	}
	fields["sessionId"], _ = json.Marshal(session)
	data, _ := json.Marshal(fields)
	return data
}

var errAnyTurnCancelled = errors.New("cancelled")

// enterTurn waits until no other agent's turn is running in the session.
func (a *anyAgentRouter) enterTurn(session *anySession, backend *anyBackend) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	cancelled := session.cancelled
	for session.turn != nil && session.turn != backend {
		session.turnDone.Wait()
		if session.cancelled != cancelled {
			return errAnyTurnCancelled
		}
	}
	// Visibility or the launch command may have changed while we waited.
	if _, ok := a.agentLocked(backend.agent.ID); !ok || !a.backendActiveLocked(session, backend) {
		return errAnyTurnCancelled
	}
	session.turn = backend
	backend.turns++
	backend.used = true
	backend.lastUsed = time.Now()
	return nil
}

func (a *anyAgentRouter) leaveTurn(session *anySession, backend *anyBackend) {
	a.mu.Lock()
	backend.turns--
	backend.lastUsed = time.Now()
	if backend.turns == 0 {
		if _, ok := a.agentLocked(backend.agent.ID); !ok && a.backendActiveLocked(session, backend) {
			session.retireBackendLocked(backend)
			go a.stopBackend(backend)
		}
		if session.turn == backend {
			session.turn = nil
		}
		session.turnDone.Broadcast()
	}
	a.mu.Unlock()
}

func (a *anyAgentRouter) beginSteer(id json.RawMessage) (context.Context, *anySteerEntry) {
	ctx, cancel := context.WithTimeout(context.Background(), anyAgentSteerWait)
	entry := &anySteerEntry{cancel: cancel}
	key := acpRequestKey(id)
	a.mu.Lock()
	if a.steers == nil {
		a.steers = map[string]*anySteerEntry{}
	}
	a.steers[key] = entry
	a.mu.Unlock()
	return ctx, entry
}

func (a *anyAgentRouter) endSteer(id json.RawMessage, entry *anySteerEntry) {
	key := acpRequestKey(id)
	a.mu.Lock()
	if a.steers[key] == entry {
		delete(a.steers, key)
	}
	a.mu.Unlock()
	entry.cancel()
}

type anySteerSnapshot struct {
	session   *anySession
	backend   *anyBackend
	turn      *anyConcurrentTurn
	cancelGen int
}

// snapshotSteer captures the active turn and cancellation generation on the
// client-reader goroutine before the steer worker starts, so a subsequent
// session/cancel cannot be overtaken by an earlier steer.
func (a *anyAgentRouter) snapshotSteer(params json.RawMessage) anySteerSnapshot {
	id := acpSessionID(params)
	a.mu.Lock()
	defer a.mu.Unlock()
	session := a.sessions[id]
	if session == nil {
		return anySteerSnapshot{}
	}
	backend := session.turn
	var turn *anyConcurrentTurn
	if backend != nil {
		turn = backend.concurrentTurn
	}
	return anySteerSnapshot{
		session:   session,
		backend:   backend,
		turn:      turn,
		cancelGen: session.cancelled,
	}
}

func (a *anyAgentRouter) steer(ctx context.Context, entry *anySteerEntry, frame anyFrame, snap anySteerSnapshot) {
	defer a.endSteer(frame.ID, entry)
	session := snap.session
	if session == nil {
		a.client.respond(frame.ID, nil, anyError(-32602, "Unknown session."))
		return
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(frame.Params, &params) != nil {
		a.client.respond(frame.ID, nil, anyError(-32602, "Invalid steering parameters."))
		return
	}
	var blocks []json.RawMessage
	if rawPrompt, ok := params["prompt"]; ok {
		_ = json.Unmarshal(rawPrompt, &blocks)
	}
	a.mu.Lock()
	if session.cancelled != snap.cancelGen {
		a.mu.Unlock()
		a.client.respond(frame.ID, nil, anyError(-32800, "Steering acknowledgement was cancelled or timed out."))
		return
	}
	backend := snap.backend
	if backend == nil || session.turn != backend || backend.sessionID == "" {
		a.mu.Unlock()
		a.client.respond(frame.ID, map[string]any{"outcome": "promptRequired", "reason": "noRunningTurn"}, nil)
		return
	}
	if !backend.steering && !backend.concurrentPromptSteer {
		a.mu.Unlock()
		a.client.respond(frame.ID, map[string]any{"outcome": "promptRequired", "reason": "unsupported"}, nil)
		return
	}
	concurrentSteer := backend.concurrentPromptSteer
	turn := snap.turn
	if turn == nil {
		turn = backend.concurrentTurn
	}
	cancelGen := snap.cancelGen
	nativeSessionID := backend.sessionID
	sent := anyUsableBlocks(blocks, backend)
	a.mu.Unlock()

	if backend.conn.closed() {
		a.client.respond(frame.ID, map[string]any{"outcome": "promptRequired", "reason": "noRunningTurn"}, nil)
		return
	}

	if concurrentSteer {
		a.steerConcurrentPrompt(ctx, entry, frame, session, backend, turn, cancelGen, nativeSessionID, blocks, sent)
		return
	}

	params["sessionId"], _ = json.Marshal(nativeSessionID)
	params["prompt"], _ = json.Marshal(sent)
	params["_meta"] = anySteeringMeta(params["_meta"])

	messageID := nextAnyUserMessageID()
	stored := make([][]byte, 0, len(blocks))
	storedBytes := 0
	for _, block := range blocks {
		encoded := anyUpdateFrame(session.id, "user_message_chunk", messageID, block)
		stored = append(stored, encoded)
		storedBytes += len(encoded)
	}

	result, failure := backend.conn.callFirstOpts(
		ctx,
		"_session/steering",
		params,
		func(result json.RawMessage, late bool) {
			var answer struct {
				Outcome string `json:"outcome"`
			}
			if json.Unmarshal(result, &answer) == nil && answer.Outcome == "injected" {
				// Forward late-confirmed steers to live clients (whose wait already
				// ended with -32800 and removed the local queued prompt).
				a.publishBatch(session, stored, backend, late)
			}
		},
		storedBytes,
		true,
		func(retain func() bool) bool {
			// Hold session.emit while converting to a late callback and writing
			// -32800 so the cancellation response always precedes any late
			// user_message_chunk update on the wire.
			session.emit.Lock()
			defer session.emit.Unlock()
			if !retain() {
				return false
			}
			a.client.respond(frame.ID, nil, anyError(-32800, "Steering acknowledgement was cancelled or timed out."))
			return true
		},
		func() {
			if backend.process != nil {
				go backend.process.stop()
			}
		},
	)
	if failure != nil {
		if failure == errAnyLateResponded {
			return
		}
		if ctx.Err() != nil {
			a.client.respond(frame.ID, nil, anyError(-32800, "Steering acknowledgement was cancelled or timed out."))
			return
		}
		if failure == errAnyAgentStopped {
			a.client.respond(frame.ID, nil, anyError(-32800, "The agent stopped before confirming steering."))
			return
		}
		a.client.respond(frame.ID, nil, failure)
		return
	}
	a.client.respond(frame.ID, result, nil)
}

func (a *anyAgentRouter) backendHasPendingRouteLocked(backend *anyBackend) bool {
	for _, route := range a.routes {
		if route.backend == backend {
			return true
		}
	}
	return false
}

func (a *anyAgentRouter) steerConcurrentPrompt(
	ctx context.Context,
	entry *anySteerEntry,
	frame anyFrame,
	session *anySession,
	backend *anyBackend,
	turn *anyConcurrentTurn,
	cancelGen int,
	nativeSessionID string,
	blocks []json.RawMessage,
	sent []json.RawMessage,
) {
	if len(blocks) > 0 {
		if match := anySlashCommand.FindStringSubmatch(anyBlockText(blocks[0])); match != nil &&
			slices.Contains(anyFreshCommands, strings.ToLower(match[1])) {
			a.client.respond(frame.ID, map[string]any{"outcome": "promptRequired", "reason": "freshCommand"}, nil)
			return
		}
	}
	if turn == nil {
		a.client.respond(frame.ID, map[string]any{"outcome": "promptRequired", "reason": "noRunningTurn"}, nil)
		return
	}
	select {
	case <-turn.started:
	case <-ctx.Done():
		a.client.respond(frame.ID, nil, anyError(-32800, "Steering acknowledgement was cancelled or timed out."))
		return
	case <-backend.conn.done:
		a.client.respond(frame.ID, map[string]any{"outcome": "promptRequired", "reason": "noRunningTurn"}, nil)
		return
	}

	messageID := nextAnyUserMessageID()
	stored := make([][]byte, 0, len(blocks))
	for _, block := range blocks {
		stored = append(stored, anyUpdateFrame(session.id, "user_message_chunk", messageID, block))
	}
	promptParams := map[string]any{
		"sessionId": nativeSessionID,
		"prompt":    sent,
	}

	var seq int
	var reserved bool
	var declineReason string
	handle, failure := backend.conn.startCall(ctx, "session/prompt", promptParams, func() *anyRPCError {
		a.mu.Lock()
		defer a.mu.Unlock()
		if session.cancelled != cancelGen {
			return anyError(-32800, "Steering acknowledgement was cancelled or timed out.")
		}
		if session.turn != backend || backend.concurrentTurn != turn || !turn.startedOK || turn.inFlight <= 0 {
			declineReason = "noRunningTurn"
			return anyError(-32000, "No running turn.")
		}
		if backend.isAntigravity && a.backendHasPendingRouteLocked(backend) {
			declineReason = "pendingRequest"
			return anyError(-32000, "Pending request.")
		}
		seq = turn.nextSeq
		turn.nextSeq++
		turn.inFlight++
		turn.provisional = append(turn.provisional, anyProvisionalSteer{
			seq:       seq,
			messageID: messageID,
			frames:    stored,
		})
		reserved = true
		return nil
	}, func(reply anyFrame) {
		a.settleProvisionalSteer(session, backend, turn, seq, reply.Error, true)
	}, func() {
		if backend.process != nil {
			go backend.process.stop()
		}
	})
	late := failure == errAnyLateResponded && handle != nil
	if failure != nil && !late {
		if reserved {
			a.settleProvisionalSteer(session, backend, turn, seq, failure, false)
			a.mu.Lock()
			turn.cancelReservationLocked()
			a.mu.Unlock()
		}
		if declineReason != "" {
			a.client.respond(frame.ID, map[string]any{"outcome": "promptRequired", "reason": declineReason}, nil)
			return
		}
		if ctx.Err() != nil || failure.Code == -32800 {
			a.client.respond(frame.ID, nil, anyError(-32800, "Steering acknowledgement was cancelled or timed out."))
			return
		}
		if failure == errAnyAgentStopped {
			a.client.respond(frame.ID, nil, anyError(-32800, "The agent stopped before confirming steering."))
			return
		}
		a.client.respond(frame.ID, nil, failure)
		return
	}

	a.endSteer(frame.ID, entry)
	if late {
		session.emit.Lock()
		a.client.respond(frame.ID, nil, anyError(-32800, "Steering acknowledgement was cancelled or timed out."))
		a.mu.Lock()
		marked := false
		for i := range turn.provisional {
			if turn.provisional[i].seq == seq {
				turn.provisional[i].toClient = true
				marked = true
				break
			}
		}
		alreadyPublished := !marked && slices.Contains(turn.publishedSeqs, seq)
		a.mu.Unlock()
		if alreadyPublished {
			for _, f := range stored {
				_ = a.client.writeRaw(f)
			}
		}
		session.emit.Unlock()
	} else {
		a.client.respond(frame.ID, map[string]any{"outcome": "injected"}, nil)
	}

	result, rpcErr := handle.wait()
	a.settleProvisionalSteer(session, backend, turn, seq, rpcErr, true)
	a.mu.Lock()
	turn.finishLocked(seq, result, rpcErr)
	a.mu.Unlock()
}

func anySteeringMeta(raw json.RawMessage) json.RawMessage {
	var meta map[string]any
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &meta)
	}
	if meta == nil {
		meta = map[string]any{}
	}
	var steering map[string]any
	if existing, ok := meta["steering"].(map[string]any); ok {
		steering = maps.Clone(existing)
	} else {
		steering = map[string]any{}
	}
	steering["idleBehavior"] = "promptRequired"
	meta["steering"] = steering
	data, _ := json.Marshal(meta)
	return data
}

// A chat whose selected agent is gone goes on with the first available one.
func (a *anyAgentRouter) promptAgentLocked(session *anySession) string {
	if _, ok := a.agentLocked(session.current); ok {
		return session.current
	}
	for _, candidate := range a.agents {
		if candidate.Command != "" {
			return candidate.ID
		}
	}
	return ""
}

func (a *anyAgentRouter) prompt(frame anyFrame) {
	session := a.session(frame.Params)
	if session == nil {
		a.client.respond(frame.ID, nil, anyError(-32602, "Unknown session."))
		return
	}
	if failure := a.waitConfigured(); failure != nil {
		a.client.respond(frame.ID, nil, failure)
		return
	}
	a.mu.Lock()
	agent := a.promptAgentLocked(session)
	session.current = agent
	a.mu.Unlock()
	backend, failure := a.backend(session, agent)
	if failure != nil {
		a.client.respond(frame.ID, nil, failure)
		return
	}
	if a.enterTurn(session, backend) != nil {
		a.client.respond(frame.ID, map[string]string{"stopReason": "cancelled"}, nil)
		return
	}
	defer a.leaveTurn(session, backend)
	var concurrentTurn *anyConcurrentTurn
	if backend.concurrentPromptSteer {
		a.mu.Lock()
		if backend.concurrentTurn == nil {
			concurrentTurn = &anyConcurrentTurn{
				inFlight: 1,
				nextSeq:  1,
				started:  make(chan struct{}),
				done:     make(chan struct{}),
			}
			backend.concurrentTurn = concurrentTurn
		}
		a.mu.Unlock()
		if concurrentTurn != nil {
			defer func() {
				a.mu.Lock()
				if backend.concurrentTurn == concurrentTurn {
					backend.concurrentTurn = nil
				}
				concurrentTurn.markStartedLocked(false)
				a.mu.Unlock()
			}()
		}
	}
	a.mu.Lock()
	picked := session.picked[agent]
	a.mu.Unlock()
	if failure := a.setModel(session, backend, picked); failure != nil {
		a.client.respond(frame.ID, nil, anyError(-32000,
			"%s could not switch to that model: %s", backend.agent.Label, failure.Message))
		return
	}

	var params map[string]json.RawMessage
	var blocks []json.RawMessage
	_ = json.Unmarshal(frame.Params, &params)
	_ = json.Unmarshal(params["prompt"], &blocks)
	name := ""
	if len(blocks) > 0 {
		if match := anySlashCommand.FindStringSubmatch(anyBlockText(blocks[0])); match != nil {
			name = strings.ToLower(match[1])
		}
	}
	command := name != ""
	fresh := slices.Contains(anyFreshCommands, name)

	a.mu.Lock()
	byline := backend.bylineLocked()
	notice := ""
	if previous := session.items.byline; previous != byline {
		notice = anyNoticeAnswering + byline
		if agent, _, _ := strings.Cut(previous, " · "); agent == backend.agent.Label {
			notice = anyNoticeModel + previous + anyNoticeArrow + byline
		} else if previous != "" {
			notice = anyNoticeHandedOff + previous + anyNoticeArrow + byline
		}
	}
	// A fresh start the agent has no command for is the router's to do.
	own := fresh && !backend.offersLocked(name)
	seen := backend.seen
	handoffEnd := session.items.frames
	var note, plain, transcript string
	var missed []anyNumbered
	refers := false
	if !command {
		missed = session.items.missed(backend)
		if len(missed) > 0 {
			window, used := backend.usageLocked()
			budget := anyContextBudget(window, used, len(params["prompt"]))
			note, refers = anyContextNote(missed, backend.agent.Label, backend.joined, budget,
				a.store.transcriptPath(session.id))
			if refers {
				transcript = session.items.transcript()
				plain, _ = anyContextNote(missed, backend.agent.Label, backend.joined, budget, "")
			}
		}
	}
	a.mu.Unlock()
	if refers && !a.store.saveTranscript(session.id, transcript) {
		note = plain
	}

	// The client shows what the user sent itself; the stored copy is for
	// history loads and for the agents that join later.
	messageID := nextAnyUserMessageID()
	for _, block := range blocks {
		a.publish(session, anyUpdateFrame(session.id, "user_message_chunk",
			messageID, block), backend, false)
	}
	if own {
		a.startAfresh(session, nil)
		a.saveMeta(session)
		a.client.respond(frame.ID, map[string]string{"stopReason": "end_turn"}, nil)
		// The agent is ready again by the time the user has typed.
		go func() { _, _ = a.backend(session, agent) }()
		return
	}
	if notice != "" {
		a.publish(session, anyNoticeFrame(session.id, notice), backend, true)
	}
	a.mu.Lock()
	sentAt := session.items.frames
	// If missed context did not fit in the agent's remaining budget, do not
	// advance seen so a later turn can still deliver it.
	undeliveredContext := len(missed) > 0 && note == ""
	if !command && !undeliveredContext {
		backend.seen = session.items.advanceSeen(backend, handoffEnd)
	}
	sent := anyUsableBlocks(blocks, backend)
	if note != "" {
		sent = append([]json.RawMessage{anyTextBlock(note)}, sent...)
	}
	pendingInstructions := ""
	if !command && backend.customInstructionsPending != "" {
		pendingInstructions = backend.customInstructionsPending
		sent = append([]json.RawMessage{anyTextBlock(formatCustomInstructionsPromptBlock(pendingInstructions))}, sent...)
	}
	a.mu.Unlock()
	params["prompt"], _ = json.Marshal(sent)
	params["sessionId"], _ = json.Marshal(backend.sessionID)

	var result json.RawMessage
	if concurrentTurn != nil {
		handle, startErr := backend.conn.startCall(context.Background(), "session/prompt", params, nil, nil, nil)
		a.mu.Lock()
		concurrentTurn.markStartedLocked(startErr == nil)
		a.mu.Unlock()
		failure = startErr
		if failure == nil {
			result, failure = handle.wait()
		}
		a.mu.Lock()
		concurrentTurn.finishLocked(0, result, failure)
		a.mu.Unlock()
		<-concurrentTurn.done
		a.mu.Lock()
		result, failure = concurrentTurn.result, concurrentTurn.failure
		a.mu.Unlock()
	} else {
		result, failure = backend.conn.call(context.Background(), "session/prompt", params)
	}
	a.mu.Lock()
	if failure == nil || session.items.wroteSince(backend, sentAt) {
		backend.joined = true
		if pendingInstructions != "" {
			backend.customInstructionsPending = ""
		}
		if !command && !undeliveredContext {
			// Advance only through delivered handoff context and this agent's
			// own items so a late steer from another agent is never skipped.
			backend.seen = session.items.advanceSeen(backend, handoffEnd)
		}
	} else if !command {
		// An agent that refused the prompt and wrote nothing did not take
		// the note in either: the next prompt tells it again.
		backend.seen = seen
		if kept, ok := session.resume[agent]; ok && kept.SessionID == backend.sessionID {
			kept.Seen = seen
			session.resume[agent] = kept
		}
	}
	a.mu.Unlock()
	if failure == nil && fresh {
		a.startAfresh(session, backend)
	}
	// Stored before the turn is reported over, so a chat opened again
	// right after knows what each agent was told.
	a.saveMeta(session)
	if failure != nil {
		if failure == errAnyAgentStopped {
			failure = anyError(-32000, "%s stopped before it finished. Send the message again to restart it.",
				backend.agent.Label)
		}
		a.client.respond(frame.ID, nil, failure)
		return
	}
	a.client.respond(frame.ID, result, nil)
}

// startAfresh makes this point the start of the conversation for every
// agent: none is told what came before, and the agents that were told it
// are stopped and start in new sessions. keep is the agent that cleared its
// own session, if one did.
func (a *anyAgentRouter) startAfresh(session *anySession, keep *anyBackend) {
	a.mu.Lock()
	var stale []*anyBackend
	for id, backend := range session.backends {
		if backend != keep && backend.joined {
			// Gone from the session at once: the next prompt for the
			// agent starts it anew instead of reaching one that is ending.
			backend.discard = true
			delete(session.backends, id)
			stale = append(stale, backend)
		}
	}
	if keep != nil && keep.customInstructionsFallback != "" {
		keep.customInstructionsPending = keep.customInstructionsFallback
	}
	clear(session.resume)
	a.mu.Unlock()
	a.publish(session, anyNoticeFrame(session.id, anyNoticeFresh), keep, true)
	for _, backend := range stale {
		go a.stopBackend(backend)
	}
}

// anyNoticeFrame is a line of the router's own in the conversation.
func anyNoticeFrame(session string, line string) []byte {
	return anyUpdateFrame(session, "agent_message_chunk",
		fmt.Sprintf("monkeymux-any-byline-%d-%d", time.Now().UnixNano(), anyMessageSeq.Add(1)),
		anyTextBlock(anyNoticeHeader+line))
}

// anyUsableBlocks replaces what the agent cannot read with a line saying so.
func anyUsableBlocks(blocks []json.RawMessage, backend *anyBackend) []json.RawMessage {
	usable := make([]json.RawMessage, 0, len(blocks))
	for _, block := range blocks {
		var kind struct {
			Type string `json:"type"`
		}
		_ = json.Unmarshal(block, &kind)
		switch {
		case kind.Type == "image" && !backend.image:
			block = anyTextBlock(fmt.Sprintf("[The user attached an image, which %s cannot read.]", backend.agent.Label))
		case kind.Type == "audio" && !backend.audio:
			block = anyTextBlock(fmt.Sprintf("[The user attached audio, which %s cannot play.]", backend.agent.Label))
		case kind.Type == "resource" && !backend.embedded:
			block = anyTextBlock(anyBlockText(block))
		}
		usable = append(usable, block)
	}
	return usable
}

// ------------------------------------------------------- from the agents

// backendRequest passes an agent's request to the client under an id of the
// router's own, since two agents may use the same one.
func (a *anyAgentRouter) backendRequest(session *anySession, backend *anyBackend, frame anyFrame, raw []byte) {
	a.mu.Lock()
	a.nextRoute++
	id := fmt.Sprintf("monkeymux-any-route-%d", a.nextRoute)
	a.routes[id] = anyRoute{backend: backend, id: frame.ID}
	own := backend.sessionID
	a.mu.Unlock()
	var envelope map[string]json.RawMessage
	if json.Unmarshal(handoffShowAs(raw, own, session.id), &envelope) != nil {
		return
	}
	envelope["id"], _ = json.Marshal(id)
	data, _ := json.Marshal(envelope)
	_ = a.client.writeRaw(data)
}

func (a *anyAgentRouter) backendNotify(session *anySession, backend *anyBackend, frame anyFrame, raw []byte) {
	a.mu.Lock()
	own, replay, replayFilter := backend.sessionID, backend.replay, backend.replayCustomInstructionsFilter
	a.mu.Unlock()
	if frame.Method == "$/cancel_request" {
		var params struct {
			RequestID json.RawMessage `json:"requestId"`
		}
		_ = json.Unmarshal(frame.Params, &params)
		a.mu.Lock()
		var withdrawn string
		for id, route := range a.routes {
			if route.backend == backend && bytes.Equal(route.id, params.RequestID) {
				withdrawn = id
				delete(a.routes, id)
			}
		}
		a.mu.Unlock()
		if withdrawn != "" {
			a.client.notify("$/cancel_request", map[string]string{"requestId": withdrawn})
		}
		return
	}
	shown := handoffShowAs(raw, own, session.id)
	if frame.Method != "session/update" {
		a.showStatus(session, backend, frame.Method, shown)
		return
	}
	var params struct {
		SessionID string `json:"sessionId"`
		Update    struct {
			Kind          string            `json:"sessionUpdate"`
			ConfigOptions []json.RawMessage `json:"configOptions"`
			Commands      json.RawMessage   `json:"availableCommands"`
			Mode          string            `json:"currentModeId"`
			Title         *string           `json:"title"`
		} `json:"update"`
	}
	if json.Unmarshal(frame.Params, &params) != nil {
		return
	}
	if own == "" {
		// Before the agent has a session there is nothing to show yet.
		return
	}
	if params.SessionID != own {
		// A subagent of the agent: part of the conversation as it is.
		// Leave nested subagent_update frames unstamped so they inherit
		// runtime metadata from their announcing parent subagent.
		if replay != anyReplayDrop {
			a.flushProvisionalSteers(session, backend)
			a.publish(session, shown, backend, true)
		}
		return
	}
	switch params.Update.Kind {
	case "config_option_update":
		session.emit.Lock()
		a.mu.Lock()
		active := a.backendActiveLocked(session, backend)
		var store func()
		if active {
			backend.applyConfigOptions(params.Update.ConfigOptions)
			store = a.rememberModelsLocked(backend)
		}
		a.mu.Unlock()
		if active {
			a.emitConfigEmitting(session)
		}
		session.emit.Unlock()
		if store != nil {
			store()
		}
	case "current_mode_update":
		session.emit.Lock()
		a.mu.Lock()
		active := a.backendActiveLocked(session, backend)
		if active {
			backend.setMode(params.Update.Mode)
		}
		current := active && session.current == backend.agent.ID
		a.mu.Unlock()
		if current {
			a.emitConfigEmitting(session)
		}
		session.emit.Unlock()
	case "available_commands_update":
		session.emit.Lock()
		a.mu.Lock()
		active := a.backendActiveLocked(session, backend)
		if active {
			backend.commands = params.Update.Commands
		}
		current := active && session.current == backend.agent.ID
		a.mu.Unlock()
		if current {
			a.emitCommandsEmitting(session)
		}
		session.emit.Unlock()
	case "usage_update":
		a.showStatus(session, backend, params.Update.Kind, shown)
	case "session_info_update":
		save := false
		session.emit.Lock()
		a.mu.Lock()
		current := a.backendActiveLocked(session, backend) && session.current == backend.agent.ID
		keep := true
		if title := params.Update.Title; title != nil {
			// An agent that names a conversation after its first prompt
			// would name this one after the router's note.
			keep = current && session.title == "" && !strings.HasPrefix(*title, "[MonkeySSH:")
			if keep {
				session.title = *title
				save = true
			}
		}
		show := keep && current && session.announced
		a.mu.Unlock()
		if show {
			_ = a.client.writeRaw(shown)
		}
		session.emit.Unlock()
		if save {
			go a.saveMeta(session)
		}
	case "user_message_chunk", "user_message":
		// An agent's echo of a prompt. The client shows what it sent, and
		// the echo may carry the router's note. In a conversation the chat
		// takes over, it is what the user said.
		if replay == anyReplayShow {
			env, _ := parseAcpProviderOutput(shown)
			flushed, rewritten, drop := replayFilter.filter(env, shown)
			if len(flushed) > 0 {
				a.publishBatch(session, rawMessagesToBytes(flushed), backend, true)
			}
			if drop {
				return
			}
			if rewritten != nil {
				shown = rewritten
			}
			a.publish(session, shown, backend, true)
		}
	default:
		if replay != anyReplayDrop {
			if replay == anyReplayShow && replayFilter != nil && acpUpdateEndsUserMessageStream(params.Update.Kind) {
				if flushed := replayFilter.flushAll(); len(flushed) > 0 {
					a.publishBatch(session, rawMessagesToBytes(flushed), backend, true)
				}
			}
			if params.Update.Kind == "subagent_update" {
				shown = a.stampSubagentRuntime(session, shown, backend)
			}
			a.flushProvisionalSteers(session, backend)
			a.publish(session, shown, backend, true)
		}
	}
}

const anyMaxTrackedStampedSubagents = 512

func (s *anySession) markStampedSubagentLocked(childID string) bool {
	if s == nil || childID == "" {
		return false
	}
	if _, seen := s.stampedSubagents[childID]; seen {
		return true
	}
	if s.stampedSubagents == nil {
		s.stampedSubagents = make(map[string]struct{})
	}
	for len(s.stampedSubagentOrder) >= anyMaxTrackedStampedSubagents {
		evicted := s.stampedSubagentOrder[0]
		s.stampedSubagentOrder = s.stampedSubagentOrder[1:]
		delete(s.stampedSubagents, evicted)
	}
	s.stampedSubagents[childID] = struct{}{}
	s.stampedSubagentOrder = append(s.stampedSubagentOrder, childID)
	return false
}

func anyHasExplicitSubagentModel(update map[string]json.RawMessage) bool {
	for _, key := range []string{"model", "modelName", "modelId"} {
		raw, ok := update[key]
		if !ok {
			continue
		}
		var value string
		if json.Unmarshal(raw, &value) == nil && strings.TrimSpace(value) != "" {
			return true
		}
	}
	return false
}

func anyHasExplicitMetaModel(mssh map[string]any) bool {
	for _, key := range []string{"model", "modelName", "modelId"} {
		if value, ok := mssh[key].(string); ok && strings.TrimSpace(value) != "" {
			return true
		}
	}
	return false
}

// stampSubagentRuntime adds missing MonkeySSH agent and model metadata to the
// initial root-level subagent_update coming from backend so an any-agent chat
// preserves which agent and model ran a subagent even after the chat switches
// to another agent or model. Later patches for the same child session are left
// untouched so status-only updates never overwrite an earlier explicit model.
func (a *anyAgentRouter) stampSubagentRuntime(session *anySession, raw json.RawMessage, backend *anyBackend) json.RawMessage {
	var envelope, params, update map[string]json.RawMessage
	if json.Unmarshal(raw, &envelope) != nil ||
		json.Unmarshal(envelope["params"], &params) != nil ||
		json.Unmarshal(params["update"], &update) != nil {
		return raw
	}
	var childID string
	_ = json.Unmarshal(update["sessionId"], &childID)
	childID = strings.TrimSpace(childID)

	a.mu.Lock()
	alreadySeen := session.markStampedSubagentLocked(childID)
	agentLabel := strings.TrimSpace(backend.agent.Label)
	agentID := strings.TrimSpace(backend.agent.ID)
	providerID := strings.TrimSpace(backend.agent.ProviderID)
	modelLabel := strings.TrimSpace(backend.currentModel)
	if modelLabel != "" {
		for _, m := range backend.models {
			if m.ID == backend.currentModel && strings.TrimSpace(m.Name) != "" {
				modelLabel = strings.TrimSpace(m.Name)
				break
			}
		}
	}
	a.mu.Unlock()
	if alreadySeen || (agentLabel == "" && agentID == "" && providerID == "" && modelLabel == "") {
		return raw
	}
	var meta map[string]json.RawMessage
	if len(update["_meta"]) > 0 {
		_ = json.Unmarshal(update["_meta"], &meta)
	}
	if meta == nil {
		meta = map[string]json.RawMessage{}
	}
	var mssh map[string]any
	if len(meta["monkeyssh"]) > 0 {
		_ = json.Unmarshal(meta["monkeyssh"], &mssh)
	}
	if mssh == nil {
		mssh = map[string]any{}
	}
	changed := false
	setIfMissing := func(key, value string) {
		if value == "" {
			return
		}
		if existing, ok := mssh[key].(string); ok && strings.TrimSpace(existing) != "" {
			return
		}
		mssh[key] = value
		changed = true
	}
	// If the subagent already names a different agent (e.g. a handoff), keep
	// its own identity and do not stamp this backend's model onto it.
	if existingAgent, ok := mssh["agent"].(string); !ok || strings.TrimSpace(existingAgent) == "" {
		setIfMissing("agent", agentLabel)
		setIfMissing("agentId", agentID)
		setIfMissing("providerId", providerID)
		if !anyHasExplicitSubagentModel(update) && !anyHasExplicitMetaModel(mssh) {
			setIfMissing("defaultModel", modelLabel)
		}
	}
	if !changed {
		return raw
	}
	encodedMssh, err := json.Marshal(mssh)
	if err != nil {
		return raw
	}
	meta["monkeyssh"] = encodedMssh
	encodedMeta, err := json.Marshal(meta)
	if err != nil {
		return raw
	}
	update["_meta"] = encodedMeta
	encodedUpdate, err := json.Marshal(update)
	if err != nil {
		return raw
	}
	params["update"] = encodedUpdate
	encodedParams, err := json.Marshal(params)
	if err != nil {
		return raw
	}
	envelope["params"] = encodedParams
	rewritten, err := json.Marshal(envelope)
	if err != nil {
		return raw
	}
	return rewritten
}
