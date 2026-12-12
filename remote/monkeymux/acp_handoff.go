package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"net"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// Agent handoff lets the agent of one native chat give a task to another
// agent on the same machine. The agent sees an MCP server, `monkeymux
// mcp-handoff`, which the bridge puts in place of a marker entry the client
// sends in a session's mcpServers. That server holds no state: each tool call
// goes to the bridge, which carries it out (acp_handoff_tasks.go).
//
// The bridge starts the other agent itself, behind a second bridge with no
// window, sends it the task and hands its final message back, so a handoff
// runs to the end while no client is attached. Clients see the other agent
// as a subagent of the calling chat (acp_handoff_relay.go). The client's part
// is to say beforehand how each agent is started (the configure message),
// since only it knows which agents are set up and with which flags.
const (
	acpAgentHandoffCapability = "agent_handoff"

	// handoffMarkerCommand is the command of the mcpServers entry a client
	// sends to ask for the handoff server. Its one argument is the scope.
	handoffMarkerCommand = "monkeymux:agent-handoff"
	handoffSubcommand    = "mcp-handoff"

	handoffMethodConfigure = "monkeyssh/handoff/configure"

	handoffHelloFrameType  = "handoff_hello"
	handoffCallFrameType   = "handoff_call"
	handoffResultFrameType = "handoff_result"

	handoffMaxScopesPerBridge = 64
	handoffMaxArgumentsBytes  = 512 * 1024
	handoffMaxToolNameBytes   = 64
	handoffMaxLineBytes       = 4 * 1024 * 1024
	handoffMaxAgents          = 32
)

var (
	handoffDialTimeout = 5 * time.Second

	handoffScopePattern   = regexp.MustCompile(`^[A-Za-z0-9_-]{8,64}$`)
	handoffAgentIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,31}$`)

	// handoffCommandSpec returns the executable and argv of the handoff MCP
	// server. Tests may override it to invoke the test binary helper.
	handoffCommandSpec = func(socketPath string, scope string) (string, []string, error) {
		exe, err := helperExecutable()
		if err != nil {
			return "", nil, err
		}
		return exe, []string{handoffSubcommand, "--socket", socketPath, "--scope", scope}, nil
	}
)

const handoffUnreachableText = "MonkeyMux could not be reached, so nothing was started. " +
	"Carry on without the other agent, or try again later."

type handoffCallRequest struct {
	CallID    string          `json:"callId"`
	Tool      string          `json:"tool"`
	Arguments json.RawMessage `json:"arguments,omitempty"`
}

type handoffCallOutcome struct {
	CallID  string `json:"callId"`
	Text    string `json:"text"`
	IsError bool   `json:"isError,omitempty"`
	// delivers is the task whose result this answer carries, at turn.
	delivers *handoffTask
	turn     int
}

// handoffScope is one session that was given the handoff server.
type handoffScope struct {
	token     string
	sessionID string
	cwd       string
}

// handoffAgent is how the client says one agent is started.
type handoffAgent struct {
	ID          string   `json:"id"`
	Label       string   `json:"label"`
	Aliases     []string `json:"aliases,omitempty"`
	ProviderID  string   `json:"providerId"`
	Command     string   `json:"command,omitempty"`
	SafeCommand string   `json:"safeCommand,omitempty"`
	// Problem says why the agent cannot be started, for the calling agent.
	Problem string `json:"problem,omitempty"`
}

// handoffConfig is the client's configure message.
type handoffConfig struct {
	Enabled bool `json:"enabled"`
	// AutoApprove is whether the calling chat approves permission requests
	// on its own. A handed-off chat gets the same and never more.
	AutoApprove bool `json:"autoApprove"`
	// SessionID scopes this policy and agent list to one session when forks
	// share a bridge. Empty applies as the bridge default.
	SessionID string `json:"sessionId,omitempty"`
	// Initialize holds the params of the ACP initialize request the bridge
	// sends a new agent, which describe the client that will attach.
	Initialize json.RawMessage `json:"initialize"`
	Agents     []handoffAgent  `json:"agents"`
}

func (c *handoffConfig) valid() bool {
	if len(c.Agents) > handoffMaxAgents || (c.SessionID != "" && !validAcpSessionID(c.SessionID)) {
		return false
	}
	var initialize map[string]json.RawMessage
	if c.Enabled && json.Unmarshal(c.Initialize, &initialize) != nil {
		return false
	}
	for _, agent := range c.Agents {
		if !handoffAgentIDPattern.MatchString(agent.ID) ||
			strings.TrimSpace(agent.Label) == "" || len(agent.Label) > 128 ||
			len(agent.Aliases) > 8 || len(agent.Problem) > 1024 {
			return false
		}
		if agent.Problem == "" &&
			(validateAcpProviderID(agent.ProviderID) != nil ||
				strings.TrimSpace(agent.Command) == "" || len(agent.Command) > 8192 ||
				strings.ContainsRune(agent.Command, 0)) {
			return false
		}
		if agent.SafeCommand != "" &&
			(strings.TrimSpace(agent.SafeCommand) == "" || len(agent.SafeCommand) > 8192 ||
				strings.ContainsRune(agent.SafeCommand, 0)) {
			return false
		}
	}
	return true
}

// handoffLauncher starts an agent behind a bridge of its own and returns
// that bridge.
type handoffLauncher func(
	ctx context.Context,
	parent *acpBridge,
	agent handoffAgent,
	cwd string,
	autoApprove bool,
) (*acpBridge, error)

type handoffBridgeState struct {
	// mu is taken after the bridge's mu, never before it.
	mu     sync.Mutex
	scopes []*handoffScope
	// setups maps a session setup request in flight to the scope it carries.
	setups         map[string]string
	config         *handoffConfig
	sessionConfigs map[string]*handoffConfig
	// configured closes once the client has sent its first configure.
	configured chan struct{}
	tasks      []*handoffTask
	nextTask   int
	// knownOptions remembers the live session options (models, thought levels,
	// modes, and config options) each agent last advertised in session/new on
	// this bridge, keyed by agent id.
	knownOptions map[string]handoffSessionOptions
	// launching counts, per session, the agents being started for a task.
	launching map[string]int
	// stopGen increments whenever a session is stopped, cancelling launches
	// and pending result wakes that started earlier.
	stopGen map[string]uint64
	// closed is set when the owning bridge shuts down.
	closed bool
	// wakers holds the sessions with a goroutine sending them results.
	wakers map[string]bool
	// ctx ends when the bridge stops, which calls stop.
	ctx  context.Context
	stop context.CancelFunc
	// wake hands a session the results it is owed.
	wake func(session string)
	// nextRelay numbers the requests published for handed-off agents.
	nextRelay uint64
	// busyMu orders syncBusy calls; it is taken before mu and the bridge's.
	busyMu sync.Mutex
}

func (b *acpBridge) ensureHandoffState() *handoffBridgeState {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.handoff == nil {
		ctx, cancel := context.WithCancel(context.Background())
		state := &handoffBridgeState{
			setups:         map[string]string{},
			sessionConfigs: map[string]*handoffConfig{},
			configured:     make(chan struct{}),
			knownOptions:   map[string]handoffSessionOptions{},
			wakers:         map[string]bool{},
			launching:      map[string]int{},
			stopGen:        map[string]uint64{},
			ctx:            ctx,
			stop:           cancel,
		}
		state.wake = func(session string) { state.wakeSession(b, session) }
		b.handoff = state
		if done := b.done; done != nil {
			go func() {
				<-done
				state.stop()
				state.closeAll()
			}()
		}
	}
	return b.handoff
}

// offersHandoff reports whether this bridge can carry out handoffs: it runs
// in a MonkeyMux server, which can start agents, and its own agent was not
// started by a handoff. One level keeps a task from fanning out unseen.
func (b *acpBridge) offersHandoff() bool {
	return b.handoffLauncher != nil && b.handoffParent == ""
}

func (s *handoffBridgeState) registerScope(scope handoffScope, setupRequestID string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if setupRequestID != "" {
		s.setups[setupRequestID] = scope.token
	}
	for _, known := range s.scopes {
		if known.token == scope.token {
			if scope.sessionID != "" {
				known.sessionID = scope.sessionID
			}
			if scope.cwd != "" {
				known.cwd = scope.cwd
			}
			return
		}
	}
	s.scopes = append(s.scopes, &scope)
	if len(s.scopes) > handoffMaxScopesPerBridge {
		s.scopes = slices.Delete(s.scopes, 0, len(s.scopes)-handoffMaxScopesPerBridge)
	}
}

// scope returns a copy of the scope named token.
func (s *handoffBridgeState) scope(token string) (handoffScope, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, known := range s.scopes {
		if known.token == token {
			return *known, true
		}
	}
	return handoffScope{}, false
}

// completeHandoffSetupLocked records which session a scope belongs to once
// the provider answered the setup request that carried it.
func (b *acpBridge) completeHandoffSetupLocked(requestID, resultSessionID, requestedSessionID string, succeeded bool) {
	state := b.handoff
	if state == nil {
		return
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	token, ok := state.setups[requestID]
	if !ok {
		return
	}
	delete(state.setups, requestID)
	sessionID := resultSessionID
	if sessionID == "" {
		sessionID = requestedSessionID
	}
	if !succeeded || !validAcpSessionID(sessionID) {
		return
	}
	for _, known := range state.scopes {
		if known.token == token {
			known.sessionID = sessionID
		}
	}
}

func (b *acpBridge) forgetHandoffSetup(requestID string) {
	b.mu.Lock()
	state := b.handoff
	b.mu.Unlock()
	if state == nil || requestID == "" {
		return
	}
	state.mu.Lock()
	delete(state.setups, requestID)
	state.mu.Unlock()
}

// isHandoffMcpServer reports whether an mcpServers entry is the handoff
// server the bridge wrote, which the MCP UI proxy leaves alone.
func isHandoffMcpServer(fields map[string]json.RawMessage) bool {
	if rawType, ok := fields["type"]; ok {
		var serverType string
		if json.Unmarshal(rawType, &serverType) == nil && serverType != "" && serverType != "stdio" {
			return false
		}
	}
	var args []string
	if json.Unmarshal(fields["args"], &args) != nil || len(args) == 0 {
		return false
	}
	return args[0] == handoffSubcommand
}

// rewriteHandoffMcpServers replaces each handoff marker in a session setup
// request's mcpServers with the command that starts the handoff server for
// this bridge. A marker that cannot be honored (a bridge that offers no
// handoff, no socket, a bad scope) is removed, so the marker itself never
// reaches the provider.
func (b *acpBridge) rewriteHandoffMcpServers(raw json.RawMessage, requestID string) json.RawMessage {
	if !bytes.Contains(raw, []byte(handoffMarkerCommand)) {
		return raw
	}
	var msg map[string]json.RawMessage
	if json.Unmarshal(raw, &msg) != nil {
		return raw
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(msg["params"], &params) != nil {
		return raw
	}
	var servers []json.RawMessage
	if json.Unmarshal(params["mcpServers"], &servers) != nil {
		return raw
	}
	scope := handoffScope{sessionID: acpSessionID(msg["params"])}
	_ = json.Unmarshal(params["cwd"], &scope.cwd)
	out := make([]json.RawMessage, 0, len(servers))
	changed := false
	for _, server := range servers {
		var fields map[string]json.RawMessage
		var serverType string
		var command string
		if json.Unmarshal(server, &fields) != nil {
			out = append(out, server)
			continue
		}
		if rawType, ok := fields["type"]; ok {
			_ = json.Unmarshal(rawType, &serverType)
		}
		if (serverType != "" && serverType != "stdio") ||
			json.Unmarshal(fields["command"], &command) != nil ||
			command != handoffMarkerCommand {
			out = append(out, server)
			continue
		}
		changed = true
		if rewritten, ok := b.handoffMcpServer(fields, scope, requestID); ok {
			out = append(out, rewritten)
		}
	}
	if !changed {
		return raw
	}
	var err error
	if params["mcpServers"], err = json.Marshal(out); err != nil {
		return raw
	}
	if msg["params"], err = json.Marshal(params); err != nil {
		return raw
	}
	encoded, err := json.Marshal(msg)
	if err != nil || len(encoded) > acpMaxFrameBytes {
		return raw
	}
	return encoded
}

func (b *acpBridge) handoffMcpServer(
	fields map[string]json.RawMessage,
	scope handoffScope,
	requestID string,
) (json.RawMessage, bool) {
	var args []string
	if !b.offersHandoff() || json.Unmarshal(fields["args"], &args) != nil || len(args) != 1 ||
		!handoffScopePattern.MatchString(args[0]) {
		return nil, false
	}
	socketPath := b.getSocketPath()
	if socketPath == "" {
		return nil, false
	}
	exe, exeArgs, err := handoffCommandSpec(socketPath, args[0])
	if err != nil {
		return nil, false
	}
	if rawType, hasType := fields["type"]; (!hasType || string(bytes.TrimSpace(rawType)) == "null") && b.isAcpV2() {
		fields["type"] = json.RawMessage(`"stdio"`)
	}
	fields["command"], _ = json.Marshal(exe)
	fields["args"], _ = json.Marshal(exeArgs)
	fields["env"] = json.RawMessage(`[]`)
	rewritten, err := json.Marshal(fields)
	if err != nil {
		return nil, false
	}
	scope.token = args[0]
	b.ensureHandoffState().registerScope(scope, requestID)
	return rewritten, true
}

// handleHandoffConnection serves one tool call from a `monkeymux mcp-handoff`
// process: a hello naming its scope, one call, and the answer. The call ends
// when the process closes the connection.
func (b *acpBridge) handleHandoffConnection(
	conn net.Conn,
	reader *bufio.Reader,
	hello acpWireMessage,
) {
	refuse := func(reason string) {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   reason,
		})
	}
	state := b.ensureHandoffState()
	scope, known := state.scope(hello.ClientToken)
	if hello.Version != acpBridgeProtocolVersion || !known {
		refuse("unauthorized agent handoff")
		return
	}
	frame, err := readAcpWireFrame(reader)
	if err != nil {
		return
	}
	var request handoffCallRequest
	if frame.Type != handoffCallFrameType || json.Unmarshal(frame.Data, &request) != nil ||
		request.Tool == "" || len(request.Tool) > handoffMaxToolNameBytes ||
		len(request.Arguments) > handoffMaxArgumentsBytes {
		refuse("invalid agent handoff call")
		return
	}

	ctx, cancel := context.WithCancel(state.ctx)
	defer cancel()
	go func() {
		// The process sends nothing more; a read that returns means it left.
		_, _ = reader.ReadByte()
		cancel()
	}()
	b.noteActivity()
	outcome := b.runHandoffTool(ctx, scope, request)
	outcome.CallID = request.CallID
	data, err := json.Marshal(outcome)
	if err == nil {
		err = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    handoffResultFrameType,
			Data:    data,
		})
	}
	if outcome.delivers != nil {
		// A caller that left before the answer never read the result, so
		// the result still has to reach its agent some other way.
		state.finishDelivery(b, outcome.delivers, outcome.turn, err == nil && ctx.Err() == nil)
	}
}

// handleHandoffClientMessage takes the client's handoff messages, which are
// for the bridge and never reach the provider.
func (b *acpBridge) handleHandoffClientMessage(client *acpBridgeClient, raw json.RawMessage) bool {
	var message struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params handoffConfig   `json:"params"`
	}
	if !bytes.Contains(raw, []byte(`"monkeyssh/handoff/`)) ||
		json.Unmarshal(raw, &message) != nil || message.Method != handoffMethodConfigure {
		return false
	}
	valid := message.Params.valid()
	offers := b.offersHandoff()
	accepted := offers && valid
	if !offers && valid && !message.Params.AutoApprove {
		// A delegated bridge does not offer handoff tools, but still honors
		// permission downgrades so turning YOLO off stops auto-approval.
		b.mu.Lock()
		if message.Params.SessionID != "" {
			if b.hostAutoApproveBySession == nil {
				b.hostAutoApproveBySession = map[string]bool{}
			}
			b.hostAutoApproveBySession[message.Params.SessionID] = false
		} else {
			b.hostAutoApprove = false
			b.hostAutoApproveBySession = nil
		}
		b.mu.Unlock()
		accepted = true
	}
	if offers && valid {
		config := message.Params
		autoApprove := config.Enabled && config.AutoApprove
		state := b.ensureHandoffState()
		b.mu.Lock()
		// The client approves this chat's permission requests on its own
		// when it is attached; the bridge does the same while it is away,
		// so a result that arrives then does not strand the agent.
		if config.SessionID != "" {
			if b.hostAutoApproveBySession == nil {
				b.hostAutoApproveBySession = map[string]bool{}
			}
			b.hostAutoApproveBySession[config.SessionID] = autoApprove
		} else {
			b.hostAutoApprove = autoApprove
		}
		state.mu.Lock()
		first := state.config == nil
		if config.SessionID != "" {
			if state.sessionConfigs == nil {
				state.sessionConfigs = map[string]*handoffConfig{}
			}
			state.sessionConfigs[config.SessionID] = &config
			if first {
				state.config = &config
			}
		} else {
			state.config = &config
		}
		if first {
			close(state.configured)
		}
		state.mu.Unlock()
		anyAgent := b.providerID == anyAgentProviderID
		b.mu.Unlock()
		if !autoApprove {
			state.downgradeSessionPermissions(b, config.SessionID)
		} else {
			// Ensure downgraded child tasks keep their explicit Ask override
			// even when the parent session enables auto-approval.
			state.reapplyChildAskOverrides(b)
		}
		if anyAgent && config.Enabled {
			// An any-agent chat's provider starts the agents itself.
			if frame, err := json.Marshal(map[string]any{
				"jsonrpc": "2.0",
				"method":  anyAgentMethodConfigure,
				"params":  map[string]any{"agents": config.Agents},
			}); err == nil {
				_ = b.queueProviderInput(frame, nil)
			}
		}
	}
	if len(message.ID) > 0 && string(message.ID) != "null" {
		result, _ := json.Marshal(map[string]bool{"accepted": accepted})
		b.enqueueDirectOutput(client, buildMcpUiJSONRPCResult(message.ID, result))
	}
	return true
}

// observeHandoffClientInput watches what a client sent the provider. A client
// that cancels a session's turn is the user pressing Stop, which also stops
// the tasks that session handed off: their results would otherwise restart
// the agent the user just stopped.
func (b *acpBridge) observeHandoffClientInput(raw json.RawMessage) {
	if !bytes.Contains(raw, []byte(`"session/cancel"`)) {
		return
	}
	b.mu.Lock()
	state := b.handoff
	b.mu.Unlock()
	var message struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if state == nil || json.Unmarshal(raw, &message) != nil ||
		message.Method != "session/cancel" || len(message.ID) != 0 {
		return
	}
	if session := acpSessionID(message.Params); session != "" {
		state.parentStopped(b, session)
	}
}

// handoffMcpCommand is `monkeymux mcp-handoff`, the stdio MCP server an agent
// starts from the entry the bridge wrote into its session.
func handoffMcpCommand(args []string) {
	fs := flag.NewFlagSet(handoffSubcommand, flag.ExitOnError)
	socketPath := fs.String("socket", "", "ACP bridge socket path")
	scope := fs.String("scope", "", "handoff scope")
	_ = fs.Parse(args)
	if fs.NArg() != 0 || strings.TrimSpace(*socketPath) == "" ||
		!handoffScopePattern.MatchString(*scope) {
		os.Exit(2)
	}
	call := func(ctx context.Context, request handoffCallRequest) handoffCallOutcome {
		return callHandoffBridge(ctx, *socketPath, *scope, request)
	}
	if err := runHandoffMcpServer(os.Stdin, os.Stdout, call); err != nil {
		os.Exit(1)
	}
}

func callHandoffBridge(
	ctx context.Context,
	socketPath string,
	scope string,
	request handoffCallRequest,
) handoffCallOutcome {
	unreachable := handoffCallOutcome{Text: handoffUnreachableText, IsError: true}
	conn, err := net.DialTimeout("unix", socketPath, handoffDialTimeout)
	if err != nil {
		return unreachable
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	data, err := json.Marshal(request)
	if err != nil {
		return unreachable
	}
	for _, frame := range []acpWireMessage{
		{Version: acpBridgeProtocolVersion, Type: handoffHelloFrameType, ClientToken: scope},
		{Version: acpBridgeProtocolVersion, Type: handoffCallFrameType, Data: data},
	} {
		if err := writeAcpWireFrame(conn, frame); err != nil {
			return unreachable
		}
	}
	frame, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil {
		return unreachable
	}
	var outcome handoffCallOutcome
	if frame.Type != handoffResultFrameType || json.Unmarshal(frame.Data, &outcome) != nil {
		return unreachable
	}
	return outcome
}

type handoffMcpTool struct {
	Name        string         `json:"name"`
	Title       string         `json:"title"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
}

const agentDelegationGuidance = "Unless the user specifies otherwise, prefer your own subagents for delegated work. " +
	"Next, try MonkeySSH Agent Handoff (`monkeyssh`) in this chat if available. Match the agent to the model " +
	"provider, for example Antigravity (`agy`) for Gemini, Claude Code for Claude, or Codex for GPT."

const handoffMcpInstructions = "MonkeySSH can hand work to other coding agents installed on this machine. " +
	agentDelegationGuidance + " " +
	"Use these tools when the user asks for another agent or model by name, or wants a second opinion " +
	"or an independent review from a different agent. Call " +
	"list_agents before the first delegate_task. The user sees a handed-off agent working inside " +
	"this conversation, like one of your subagents, and can stop it there. The other agent has the " +
	"same permissions as this conversation, and only the user can approve what it asks for."

func handoffObjectSchema(required []string, properties map[string]any) map[string]any {
	return map[string]any{
		"type":                 "object",
		"properties":           properties,
		"required":             required,
		"additionalProperties": false,
	}
}

var handoffWaitSchema = map[string]any{
	"type":    "integer",
	"minimum": 0,
	"maximum": 40,
	"description": "Seconds to wait for the agent to finish before returning, at most 40. " +
		"Leave out for work that takes longer than that.",
}

var handoffTaskIDSchema = map[string]any{
	"type":        "string",
	"description": "The task id delegate_task returned.",
}

var handoffModelSchema = map[string]any{
	"type": "string",
	"description": "Optional model id or display name for the agent to use. " +
		"Leave out to keep the current/default model.",
}

var handoffThoughtLevelSchema = map[string]any{
	"type": "string",
	"description": "Optional reasoning / thinking effort level (for example \"low\", \"medium\", " +
		"\"high\", or a display name) for the agent to use.",
}

var handoffModeSchema = map[string]any{
	"type": "string",
	"description": "Optional session mode id or display name (for example \"plan\", \"code\", or " +
		"\"ask\") for the agent to use.",
}

var handoffConfigOptionsSchema = map[string]any{
	"type": "object",
	"description": "Optional map of additional ACP session config options (keyed by config id or " +
		"name) to string or boolean values.",
	"additionalProperties": map[string]any{
		"oneOf": []map[string]any{
			{"type": "string"},
			{"type": "boolean"},
		},
	},
}

var handoffTimeoutSchema = map[string]any{
	"type":    "integer",
	"minimum": 1,
	"maximum": 3600,
	"description": "Optional maximum seconds to let the agent work on this turn before " +
		"cancelling it automatically (1 to 3600). Unlike wait_seconds, which only limits how " +
		"long this tool call waits, timeout_seconds enforces a hard deadline on the task turn.",
}

var handoffMcpTools = []handoffMcpTool{
	{
		Name:  "list_agents",
		Title: "List agents",
		Description: "List the other coding agents on this machine that can take a task through " +
			"delegate_task, their known models/options, and the tasks this conversation has handed " +
			"off so far. Pass `agent` (optionally with `probe: true`) to inspect an agent's live " +
			"models, thought levels, modes, and config options.",
		InputSchema: handoffObjectSchema([]string{}, map[string]any{
			"agent": map[string]any{
				"type":        "string",
				"description": "Optional agent id to inspect in detail (models, thought levels, modes, config options).",
			},
			"probe": map[string]any{
				"type": "boolean",
				"description": "When true, briefly starts the agent (with auto-approval disabled) to " +
					"discover live models, thought levels, modes, and config options if not already known. " +
					"Pass `agent` to probe one agent quickly.",
			},
		}),
	},
	{
		Name:  "delegate_task",
		Title: "Hand off a task",
		Description: "Hand a task to another coding agent on this machine. " + agentDelegationGuidance + " " +
			"The agent works in this conversation's working directory (or `cwd` if given). It receives " +
			"only `task` and has no conversation history, so include what it needs (the goal, the files that " +
			"matter, constraints, what to report back). Returns a task id at once. When the agent " +
			"finishes, its final message arrives in this conversation as a new message, so do not " +
			"poll: carry on with other work, or end your turn if nothing is left.",
		InputSchema: handoffObjectSchema([]string{"agent", "task", "summary"}, map[string]any{
			"agent": map[string]any{
				"type":        "string",
				"description": "An agent id from list_agents, for example \"codex\".",
			},
			"task": map[string]any{
				"type":        "string",
				"description": "The complete instructions for the other agent.",
			},
			// Clients lead a tool call and its subagent row with `summary`, so
			// the user reads what was handed off rather than only the tool or agent.
			"summary": map[string]any{
				"type":        "string",
				"description": "A short summary of the task (a few words), shown to the user.",
			},
			"model":          handoffModelSchema,
			"thought_level":  handoffThoughtLevelSchema,
			"mode":           handoffModeSchema,
			"config_options": handoffConfigOptionsSchema,
			"cwd": map[string]any{
				"type": "string",
				"description": "Optional working directory for the agent (absolute, ~-prefixed, or " +
					"relative to this conversation's working directory). Leave out to use this " +
					"conversation's directory.",
			},
			"auto_approve": map[string]any{
				"type": "boolean",
				"description": "Optional permission override. Pass false to require user approval " +
					"even when this conversation auto-approves permissions. Cannot enable " +
					"auto-approval when this conversation requires approval.",
			},
			"timeout_seconds": handoffTimeoutSchema,
			"wait_seconds":    handoffWaitSchema,
		}),
	},
	{
		Name:  "task_status",
		Title: "Check a handed-off task",
		Description: "Read a handed-off task: whether its agent is still working, is waiting for " +
			"the user to approve or answer something, was stopped or has finished, with " +
			"the agent's final message once it has. Do not call it on a running task just to wait: " +
			"its result arrives by itself.",
		InputSchema: handoffObjectSchema([]string{"task_id"}, map[string]any{
			"task_id":      handoffTaskIDSchema,
			"wait_seconds": handoffWaitSchema,
		}),
	},
	{
		Name:  "task_send",
		Title: "Reply to a handed-off task",
		Description: "Send a follow-up message to the agent of a handed-off task. It keeps its " +
			"context for a while after it finishes, so use this to answer its question, respond to " +
			"its result or ask for more. You can optionally switch `model`, `thought_level`, " +
			"`mode`, or `config_options` before the follow-up turn. The reply arrives the same way " +
			"as the first result.",
		InputSchema: handoffObjectSchema([]string{"task_id", "message"}, map[string]any{
			"task_id": handoffTaskIDSchema,
			"message": map[string]any{
				"type":        "string",
				"description": "The message for the other agent.",
			},
			"model":           handoffModelSchema,
			"thought_level":   handoffThoughtLevelSchema,
			"mode":            handoffModeSchema,
			"config_options":  handoffConfigOptionsSchema,
			"timeout_seconds": handoffTimeoutSchema,
			"wait_seconds":    handoffWaitSchema,
		}),
	},
	{
		Name:  "task_cancel",
		Title: "Stop a handed-off task",
		Description: "Stop the agent's current work on a handed-off task. A task that already " +
			"finished keeps its result.",
		InputSchema: handoffObjectSchema([]string{"task_id"}, map[string]any{
			"task_id": handoffTaskIDSchema,
		}),
	},
}

var handoffMcpProtocolVersions = []string{"2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"}

// runHandoffMcpServer speaks MCP over newline-delimited JSON-RPC until its
// input closes. Every tool call is passed to call; calls run concurrently.
func runHandoffMcpServer(
	in io.Reader,
	out io.Writer,
	call func(context.Context, handoffCallRequest) handoffCallOutcome,
) error {
	var writeMu sync.Mutex
	write := func(id json.RawMessage, key string, value any) {
		data, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, key: value})
		if err != nil {
			return
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		_, _ = out.Write(append(data, '\n'))
	}
	fail := func(id json.RawMessage, code int, message string) {
		write(id, "error", map[string]any{"code": code, "message": message})
	}

	ctx, cancelAll := context.WithCancel(context.Background())
	defer cancelAll()
	var callsMu sync.Mutex
	calls := map[string]context.CancelFunc{}
	var running sync.WaitGroup
	defer running.Wait()
	defer cancelAll()

	reader := bufio.NewReaderSize(in, 64*1024)
	for {
		line, err := readHandoffMcpLine(reader)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		var message struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		if json.Unmarshal(line, &message) != nil {
			fail(json.RawMessage(`null`), -32700, "parse error")
			continue
		}
		hasID := len(message.ID) > 0 && string(message.ID) != "null"
		switch message.Method {
		case "initialize":
			var params struct {
				ProtocolVersion string `json:"protocolVersion"`
			}
			_ = json.Unmarshal(message.Params, &params)
			version := handoffMcpProtocolVersions[0]
			if slices.Contains(handoffMcpProtocolVersions, params.ProtocolVersion) {
				version = params.ProtocolVersion
			}
			write(message.ID, "result", map[string]any{
				"protocolVersion": version,
				"capabilities":    map[string]any{"tools": map[string]any{}},
				"serverInfo": map[string]any{
					"name":    "monkeyssh",
					"title":   "MonkeySSH agent handoff",
					"version": monkeyMuxVersion,
				},
				"instructions": handoffMcpInstructions,
			})
		case "ping":
			write(message.ID, "result", map[string]any{})
		case "tools/list":
			write(message.ID, "result", map[string]any{"tools": handoffMcpTools})
		case "tools/call":
			var params struct {
				Name      string          `json:"name"`
				Arguments json.RawMessage `json:"arguments"`
			}
			if json.Unmarshal(message.Params, &params) != nil ||
				!slices.ContainsFunc(handoffMcpTools, func(tool handoffMcpTool) bool {
					return tool.Name == params.Name
				}) {
				fail(message.ID, -32602, "unknown tool")
				continue
			}
			if !hasID {
				continue
			}
			key := string(message.ID)
			callCtx, cancel := context.WithCancel(ctx)
			callsMu.Lock()
			calls[key] = cancel
			callsMu.Unlock()
			running.Add(1)
			go func() {
				defer running.Done()
				outcome := call(callCtx, handoffCallRequest{
					CallID:    key,
					Tool:      params.Name,
					Arguments: params.Arguments,
				})
				cancelled := callCtx.Err() != nil
				callsMu.Lock()
				delete(calls, key)
				callsMu.Unlock()
				cancel()
				if cancelled {
					// The agent withdrew the request and expects no answer.
					return
				}
				write(message.ID, "result", map[string]any{
					"content": []map[string]any{{"type": "text", "text": outcome.Text}},
					"isError": outcome.IsError,
				})
			}()
		case "notifications/cancelled":
			var params struct {
				RequestID json.RawMessage `json:"requestId"`
			}
			if json.Unmarshal(message.Params, &params) == nil {
				callsMu.Lock()
				cancel := calls[string(params.RequestID)]
				callsMu.Unlock()
				if cancel != nil {
					cancel()
				}
			}
		default:
			if hasID {
				fail(message.ID, -32601, "method not found")
			}
		}
	}
}

func readHandoffMcpLine(reader *bufio.Reader) ([]byte, error) {
	var line []byte
	for {
		chunk, err := reader.ReadSlice('\n')
		line = append(line, chunk...)
		if len(line) > handoffMaxLineBytes {
			return nil, errors.New("MCP message exceeds limit")
		}
		if err == nil {
			return line, nil
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) && len(line) > 0 {
			return line, nil
		}
		return nil, err
	}
}
