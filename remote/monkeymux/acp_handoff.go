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
// sends in a session's mcpServers. That server holds no state and starts
// nothing: each tool call goes to the bridge, which passes it to the attached
// writer client, and the client (the MonkeySSH app, which knows how to start
// every agent and shows their chats) carries it out and answers.
//
// The bridge never starts an agent or answers a call on its own, so a call
// made while no client is attached fails after handoffAttachTimeout instead
// of starting work nobody asked to see.
const (
	acpAgentHandoffCapability = "agent_handoff"

	// handoffMarkerCommand is the command of the mcpServers entry a client
	// sends to ask for the handoff server. Its one argument is the scope.
	handoffMarkerCommand = "monkeymux:agent-handoff"
	handoffSubcommand    = "mcp-handoff"

	handoffMethodCall   = "monkeyssh/handoff/call"
	handoffMethodAck    = "monkeyssh/handoff/ack"
	handoffMethodResult = "monkeyssh/handoff/result"

	handoffHelloFrameType  = "handoff_hello"
	handoffCallFrameType   = "handoff_call"
	handoffResultFrameType = "handoff_result"

	handoffMaxScopesPerBridge = 64
	handoffMaxPendingCalls    = 32
	handoffMaxArgumentsBytes  = 512 * 1024
	handoffMaxResultBytes     = 1024 * 1024
	handoffMaxToolNameBytes   = 64
	handoffMaxLineBytes       = 4 * 1024 * 1024
)

var (
	// handoffAttachTimeout is how long a call waits for a writer client to
	// take it. A client that is attached takes it at once.
	handoffAttachTimeout = 10 * time.Second
	// handoffResultTimeout is how long a taken call waits for its answer. It
	// stays under the 60 s tool timeout some agents apply to MCP calls, and
	// the client bounds its own waits below it.
	handoffResultTimeout = 55 * time.Second
	handoffRedeliverTick = time.Second
	handoffDialTimeout   = 5 * time.Second

	handoffScopePattern = regexp.MustCompile(`^[A-Za-z0-9_-]{8,64}$`)

	// handoffCommandSpec returns the executable and argv of the handoff MCP
	// server. Tests may override it to invoke the test binary helper.
	handoffCommandSpec = func(socketPath string, scope string) (string, []string, error) {
		exe, err := os.Executable()
		if err != nil {
			return "", nil, err
		}
		return exe, []string{handoffSubcommand, "--socket", socketPath, "--scope", scope}, nil
	}
)

const (
	handoffNotConnectedText = "The MonkeySSH app is not connected to this conversation right now, " +
		"so nothing was started. Carry on without the other agent, or try again later."
	handoffTimedOutText = "MonkeySSH did not answer in time. Nothing is known about this call; " +
		"use task_status to check a task before starting it again."
)

type handoffCallRequest struct {
	CallID    string          `json:"callId"`
	Tool      string          `json:"tool"`
	Arguments json.RawMessage `json:"arguments,omitempty"`
}

type handoffCallOutcome struct {
	CallID  string `json:"callId"`
	Text    string `json:"text"`
	IsError bool   `json:"isError,omitempty"`
}

type handoffPendingCall struct {
	notification json.RawMessage
	// acked closes once a client has taken the call. taken and gone are
	// guarded by the bridge state's mu: a call is either taken by a client
	// or given up on, never both.
	acked   chan struct{}
	taken   bool
	gone    bool
	outcome chan handoffCallOutcome
}

type handoffBridgeState struct {
	mu     sync.Mutex
	scopes []string
	calls  map[string]*handoffPendingCall
}

func (b *acpBridge) ensureHandoffState() *handoffBridgeState {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.handoff == nil {
		b.handoff = &handoffBridgeState{calls: map[string]*handoffPendingCall{}}
	}
	return b.handoff
}

func (s *handoffBridgeState) registerScope(scope string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if slices.Contains(s.scopes, scope) {
		return
	}
	s.scopes = append(s.scopes, scope)
	if len(s.scopes) > handoffMaxScopesPerBridge {
		s.scopes = slices.Delete(s.scopes, 0, len(s.scopes)-handoffMaxScopesPerBridge)
	}
}

func (s *handoffBridgeState) knowsScope(scope string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Contains(s.scopes, scope)
}

// isHandoffMcpServer reports whether an mcpServers entry is the handoff
// server the bridge wrote, which the MCP UI proxy leaves alone.
func isHandoffMcpServer(fields map[string]json.RawMessage) bool {
	var args []string
	if json.Unmarshal(fields["args"], &args) != nil || len(args) == 0 {
		return false
	}
	return args[0] == handoffSubcommand
}

// rewriteHandoffMcpServers replaces each handoff marker in a session setup
// request's mcpServers with the command that starts the handoff server for
// this bridge. A marker that cannot be honored (no socket, a bad scope) is
// removed, so the marker itself never reaches the provider.
func (b *acpBridge) rewriteHandoffMcpServers(raw json.RawMessage) json.RawMessage {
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
	out := make([]json.RawMessage, 0, len(servers))
	changed := false
	for _, server := range servers {
		var fields map[string]json.RawMessage
		var command string
		if json.Unmarshal(server, &fields) != nil ||
			json.Unmarshal(fields["command"], &command) != nil ||
			command != handoffMarkerCommand {
			out = append(out, server)
			continue
		}
		changed = true
		if rewritten, ok := b.handoffMcpServer(fields); ok {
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

func (b *acpBridge) handoffMcpServer(fields map[string]json.RawMessage) (json.RawMessage, bool) {
	var args []string
	if json.Unmarshal(fields["args"], &args) != nil || len(args) != 1 ||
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
	fields["command"], _ = json.Marshal(exe)
	fields["args"], _ = json.Marshal(exeArgs)
	fields["env"] = json.RawMessage(`[]`)
	rewritten, err := json.Marshal(fields)
	if err != nil {
		return nil, false
	}
	b.ensureHandoffState().registerScope(args[0])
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
	scope := hello.ClientToken
	if hello.Version != acpBridgeProtocolVersion || !state.knowsScope(scope) {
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

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		// The process sends nothing more; a read that returns means it left.
		_, _ = reader.ReadByte()
		cancel()
	}()
	b.noteActivity()
	outcome := b.runHandoffCall(ctx, scope, request)
	outcome.CallID = request.CallID
	data, err := json.Marshal(outcome)
	if err != nil {
		return
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    handoffResultFrameType,
		Data:    data,
	})
}

func (b *acpBridge) runHandoffCall(
	ctx context.Context,
	scope string,
	request handoffCallRequest,
) handoffCallOutcome {
	failed := func(text string) handoffCallOutcome {
		return handoffCallOutcome{Text: text, IsError: true}
	}
	callID, err := newAcpBridgeID()
	if err != nil {
		return failed(handoffNotConnectedText)
	}
	arguments := request.Arguments
	if len(bytes.TrimSpace(arguments)) == 0 {
		arguments = json.RawMessage(`{}`)
	}
	notification, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  handoffMethodCall,
		"params": map[string]any{
			"callId":    callID,
			"scope":     scope,
			"tool":      request.Tool,
			"arguments": arguments,
		},
	})
	if err != nil {
		return failed("The call could not be encoded.")
	}
	call := &handoffPendingCall{
		notification: notification,
		acked:        make(chan struct{}),
		outcome:      make(chan handoffCallOutcome, 1),
	}
	state := b.ensureHandoffState()
	state.mu.Lock()
	if len(state.calls) >= handoffMaxPendingCalls {
		state.mu.Unlock()
		return failed("Too many handoff calls are waiting. Try again in a moment.")
	}
	state.calls[callID] = call
	state.mu.Unlock()
	defer func() {
		state.mu.Lock()
		call.gone = true
		delete(state.calls, callID)
		state.mu.Unlock()
	}()
	// giveUp ends a call no client took. A client that takes it at the same
	// moment wins, and the call goes on to wait for its answer.
	giveUp := func() bool {
		state.mu.Lock()
		defer state.mu.Unlock()
		if call.taken {
			return false
		}
		call.gone = true
		delete(state.calls, callID)
		return true
	}

	// A client that attaches while the call waits gets it on the next tick;
	// the client drops a call it has already taken.
	ticker := time.NewTicker(handoffRedeliverTick)
	defer ticker.Stop()
	attach := time.NewTimer(handoffAttachTimeout)
	defer attach.Stop()
	b.deliverHandoffCall(call)
	for acked := false; !acked; {
		select {
		case <-call.acked:
			acked = true
		case outcome := <-call.outcome:
			return outcome
		case <-ticker.C:
			b.deliverHandoffCall(call)
		case <-attach.C:
			if giveUp() {
				return failed(handoffNotConnectedText)
			}
			acked = true
		case <-ctx.Done():
			return failed("cancelled")
		case <-b.done:
			return failed(handoffNotConnectedText)
		}
	}
	result := time.NewTimer(handoffResultTimeout)
	defer result.Stop()
	select {
	case outcome := <-call.outcome:
		return outcome
	case <-result.C:
		return failed(handoffTimedOutText)
	case <-ctx.Done():
		return failed("cancelled")
	case <-b.done:
		return failed(handoffNotConnectedText)
	}
}

// deliverHandoffCall sends the call to the client holding the writer lease,
// outside the replay sequence: it is only meaningful while it is pending.
func (b *acpBridge) deliverHandoffCall(call *handoffPendingCall) {
	b.mu.Lock()
	client := b.clients[b.writerClientID]
	b.mu.Unlock()
	if client != nil {
		b.enqueueDirectOutput(client, call.notification)
	}
}

// handleHandoffClientMessage takes the client's handoff messages, which are
// for the bridge and never reach the provider. An ack sent as a request is
// answered with whether the call is still waiting, so a client that read the
// call late (an app that was suspended, say) does not act on one the agent
// was already told had failed.
func (b *acpBridge) handleHandoffClientMessage(client *acpBridgeClient, raw json.RawMessage) bool {
	var message struct {
		ID     json.RawMessage    `json:"id"`
		Method string             `json:"method"`
		Params handoffCallOutcome `json:"params"`
	}
	if !bytes.Contains(raw, []byte(`"monkeyssh/handoff/`)) ||
		json.Unmarshal(raw, &message) != nil {
		return false
	}
	if message.Method != handoffMethodAck && message.Method != handoffMethodResult {
		return false
	}
	b.mu.Lock()
	state := b.handoff
	b.mu.Unlock()
	var call *handoffPendingCall
	if state != nil {
		state.mu.Lock()
		call = state.calls[message.Params.CallID]
		if call != nil && call.gone {
			call = nil
		}
		if call != nil && !call.taken {
			call.taken = true
			close(call.acked)
		}
		state.mu.Unlock()
	}
	if message.Method == handoffMethodAck {
		if len(message.ID) > 0 && string(message.ID) != "null" {
			result, _ := json.Marshal(map[string]bool{"pending": call != nil})
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCResult(message.ID, result))
		}
		return true
	}
	if call == nil {
		return true
	}
	outcome := message.Params
	if len(outcome.Text) > handoffMaxResultBytes {
		outcome.Text = strings.ToValidUTF8(outcome.Text[:handoffMaxResultBytes], "")
	}
	select {
	case call.outcome <- outcome:
	default:
	}
	return true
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
	unreachable := handoffCallOutcome{Text: handoffNotConnectedText, IsError: true}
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

const handoffMcpInstructions = "MonkeySSH can hand work to the other coding agents installed on this " +
	"machine (for example Claude Code, Codex, Copilot, Antigravity or OpenCode). Use these tools when " +
	"the user asks for another agent or model by name, or wants a second opinion or an independent " +
	"review from a different agent. For ordinary subtasks use your own subagent tools. Call " +
	"list_agents before the first delegate_task. Each handed-off task opens as its own chat on the " +
	"user's phone, where they can watch it and reply to it."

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

var handoffMcpTools = []handoffMcpTool{
	{
		Name:  "list_agents",
		Title: "List agents",
		Description: "List the other coding agents on this machine that can take a task through " +
			"delegate_task, and the tasks this conversation has handed off so far.",
		InputSchema: handoffObjectSchema([]string{}, map[string]any{}),
	},
	{
		Name:  "delegate_task",
		Title: "Hand off a task",
		Description: "Hand a task to another coding agent on this machine. It opens as its own chat " +
			"in the user's MonkeySSH app, in this conversation's working directory, and starts with " +
			"only `task`: none of this conversation's history, so include what it needs (the goal, " +
			"the files that matter, constraints, what to report back). Returns a task id at once. " +
			"When the agent finishes, its final message arrives in this conversation as a new " +
			"message, so do not poll: carry on with other work, or end your turn if nothing is left.",
		InputSchema: handoffObjectSchema([]string{"agent", "task"}, map[string]any{
			"agent": map[string]any{
				"type":        "string",
				"description": "An agent id from list_agents, for example \"codex\".",
			},
			"task": map[string]any{
				"type":        "string",
				"description": "The complete instructions for the other agent.",
			},
			"title": map[string]any{
				"type":        "string",
				"description": "A few words naming the task, shown to the user.",
			},
			"wait_seconds": handoffWaitSchema,
		}),
	},
	{
		Name:  "task_status",
		Title: "Check a handed-off task",
		Description: "Read a handed-off task: whether its agent is still working, is waiting for " +
			"the user, was stopped or has finished, with the agent's final message once it has.",
		InputSchema: handoffObjectSchema([]string{"task_id"}, map[string]any{
			"task_id":      handoffTaskIDSchema,
			"wait_seconds": handoffWaitSchema,
		}),
	},
	{
		Name:  "task_send",
		Title: "Reply to a handed-off task",
		Description: "Send a follow-up message to the agent of a handed-off task. Its chat keeps " +
			"its context, so use this to answer its question, respond to its result or ask for " +
			"more. The reply arrives the same way as the first result.",
		InputSchema: handoffObjectSchema([]string{"task_id", "message"}, map[string]any{
			"task_id": handoffTaskIDSchema,
			"message": map[string]any{
				"type":        "string",
				"description": "The message for the other agent.",
			},
			"wait_seconds": handoffWaitSchema,
		}),
	},
	{
		Name:  "task_cancel",
		Title: "Stop a handed-off task",
		Description: "Stop the agent's current work on a handed-off task. Its chat stays open " +
			"for the user.",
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
