package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	mcpUiExtensionID  = "io.modelcontextprotocol/ui"
	mcpUiHtmlMimeType = "text/html;profile=mcp-app"

	mcpUiMethodToolEvent     = "monkeyssh/mcp_ui/tool_event"
	mcpUiMethodResourcesRead = "monkeyssh/mcp_ui/resources_read"
	mcpUiMethodToolsCall     = "monkeyssh/mcp_ui/tools_call"

	mcpProxyHelloFrameType       = "mcp_proxy_hello"
	mcpProxyConfigFrameType      = "mcp_proxy_config"
	mcpProxyEventFrameType       = "mcp_proxy_event"
	mcpProxyToolsFrameType       = "mcp_proxy_tools"
	mcpProxyRPCRequestFrameType  = "mcp_proxy_rpc_request"
	mcpProxyRPCResponseFrameType = "mcp_proxy_rpc_response"
	mcpProxyShutdownFrameType    = "mcp_proxy_shutdown"

	mcpProxyDrainTimeout = 5 * time.Second

	mcpUiMaxToolEventResultBytes = 2 * 1024 * 1024
	mcpUiMaxToolEventArgsBytes   = 256 * 1024
	mcpUiMaxResourceReadBytes    = 8 * 1024 * 1024
	mcpUiMaxProxyFrameBytes      = acpMaxFrameBytes
	mcpUiMaxServersPerBridge     = 128
	mcpUiMaxURILength            = 4096
	mcpUiMaxErrorMessageBytes    = 1024

	mcpUiErrInvalidParams = -32602
	mcpUiErrServerError   = -32000

	mcpUiBridgeRPCPrefix = "__monkeyssh_mcp_ui_"
)

var (
	mcpUiResourceReadTimeout = 20 * time.Second
	mcpUiToolCallTimeout     = 60 * time.Second
	mcpProxyDialTimeout      = 5 * time.Second
	mcpProxyChildStopGrace   = 500 * time.Millisecond

	// mcpProxyCommandSpec returns the executable and argv used to wrap a stdio
	// MCP server. Tests may override it to invoke the test binary helper.
	mcpProxyCommandSpec = func(socketPath string, token string) (string, []string, error) {
		exe, err := helperExecutable()
		if err != nil {
			return "", nil, err
		}
		return exe, []string{"mcp-proxy", "--socket", socketPath, "--token", token}, nil
	}
)

type mcpUiNameValue struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

type mcpProxyServerConfig struct {
	A2UI       bool             `json:"a2ui,omitempty"`
	ServerID   string           `json:"serverId"`
	ServerName string           `json:"serverName"`
	Command    string           `json:"command"`
	Args       []string         `json:"args,omitempty"`
	Env        []mcpUiNameValue `json:"env,omitempty"`
}

type mcpUiCachedTool struct {
	A2uiSurfaceID     string          `json:"a2uiSurfaceId,omitempty"`
	A2uiTemplate      string          `json:"a2uiTemplate,omitempty"`
	Name              string          `json:"name"`
	ResourceURI       string          `json:"resourceUri,omitempty"`
	Visibility        []string        `json:"visibility,omitempty"`
	VisibilityPresent bool            `json:"visibilityPresent,omitempty"`
	Description       string          `json:"description,omitempty"`
	InputSchema       json.RawMessage `json:"inputSchema,omitempty"`
}

func (t mcpUiCachedTool) visibleToModel() bool {
	if a2uiReservedTool(t.Name) {
		return false
	}
	if !t.VisibilityPresent {
		return true
	}
	return slices.Contains(t.Visibility, "model")
}

func (t mcpUiCachedTool) visibleToApp() bool {
	if !t.VisibilityPresent {
		return true
	}
	return slices.Contains(t.Visibility, "app")
}

type mcpUiToolEventParams struct {
	EventID     string          `json:"eventId"`
	SessionID   string          `json:"sessionId,omitempty"`
	ServerID    string          `json:"serverId"`
	ServerName  string          `json:"serverName"`
	ToolName    string          `json:"toolName"`
	Phase       string          `json:"phase"`
	ResourceURI string          `json:"resourceUri,omitempty"`
	Visibility  []string        `json:"visibility,omitempty"`
	Arguments   json.RawMessage `json:"arguments,omitempty"`
	Result      json.RawMessage `json:"result,omitempty"`
	Error       string          `json:"error,omitempty"`
	TimestampMs int64           `json:"timestampMs"`
}

type mcpProxyToolsUpdate struct {
	Merge bool              `json:"merge,omitempty"`
	Tools []mcpUiCachedTool `json:"tools"`
}

type mcpProxyRPCRequest struct {
	RPCID  string          `json:"rpcId"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

type mcpProxyRPCResponse struct {
	RPCID  string          `json:"rpcId"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  json.RawMessage `json:"error,omitempty"`
}

type mcpUiToolCache struct {
	a2ui  bool // Client has a native renderer. Set before publishing the cache.
	mu    sync.RWMutex
	tools map[string]mcpUiCachedTool
}

func newMcpUiToolCache() *mcpUiToolCache {
	return &mcpUiToolCache{
		tools: map[string]mcpUiCachedTool{},
	}
}

func (c *mcpUiToolCache) lookup(name string) (mcpUiCachedTool, bool) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	tool, ok := c.tools[name]
	if ok && tool.Visibility != nil {
		tool.Visibility = slices.Clone(tool.Visibility)
	}
	return tool, ok
}

func (c *mcpUiToolCache) canAppCall(name string) bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	tool, ok := c.tools[name]
	if !ok {
		return false
	}
	return tool.visibleToApp()
}

func (c *mcpUiToolCache) applySnapshot(tools []mcpUiCachedTool, merge bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !merge {
		c.tools = make(map[string]mcpUiCachedTool, len(tools))
	} else if c.tools == nil {
		c.tools = make(map[string]mcpUiCachedTool, len(tools))
	}
	for _, tool := range tools {
		if tool.Name == "" {
			continue
		}
		cloned := tool
		if tool.Visibility != nil {
			cloned.Visibility = slices.Clone(tool.Visibility)
		}
		c.tools[tool.Name] = cloned
	}
}

// updateFromToolsList parses an MCP tools/list result, updates the tool cache,
// and returns a rewritten result with model-hidden tools removed when needed.
func (c *mcpUiToolCache) updateFromToolsList(
	result json.RawMessage,
	merge bool,
) (json.RawMessage, bool, []mcpUiCachedTool) {
	var body map[string]json.RawMessage
	if err := json.Unmarshal(result, &body); err != nil {
		return result, false, nil
	}
	rawTools, ok := body["tools"]
	if !ok {
		return result, false, nil
	}
	var toolItems []json.RawMessage
	if err := json.Unmarshal(rawTools, &toolItems); err != nil {
		return result, false, nil
	}
	cached := make([]mcpUiCachedTool, 0, len(toolItems))
	kept := make([]json.RawMessage, 0, len(toolItems))
	filtered := false
	for _, rawItem := range toolItems {
		tool, valid := parseMcpToolMetadata(rawItem)
		if valid {
			cached = append(cached, tool)
			if !tool.visibleToModel() {
				filtered = true
				continue
			}
		}
		kept = append(kept, rawItem)
	}
	c.applySnapshot(cached, merge)
	if !filtered {
		return result, false, cached
	}
	encodedTools, err := json.Marshal(kept)
	if err != nil {
		return result, false, cached
	}
	body["tools"] = encodedTools
	rewritten, err := json.Marshal(body)
	if err != nil {
		return result, false, cached
	}
	return rewritten, true, cached
}

func parseMcpToolMetadata(raw json.RawMessage) (mcpUiCachedTool, bool) {
	var item struct {
		Name        string          `json:"name"`
		Description string          `json:"description"`
		InputSchema json.RawMessage `json:"inputSchema"`
		Meta        json.RawMessage `json:"_meta"`
	}
	if err := json.Unmarshal(raw, &item); err != nil || item.Name == "" {
		return mcpUiCachedTool{}, false
	}
	tool := mcpUiCachedTool{
		Name:        item.Name,
		Description: item.Description,
		InputSchema: item.InputSchema,
	}
	if len(item.Meta) == 0 {
		return tool, true
	}
	var metaMap map[string]json.RawMessage
	if err := json.Unmarshal(item.Meta, &metaMap); err != nil {
		return tool, true
	}
	if rawUI, ok := metaMap["ui"]; ok && len(rawUI) > 0 && string(bytes.TrimSpace(rawUI)) != "null" {
		var uiMeta map[string]json.RawMessage
		if err := json.Unmarshal(rawUI, &uiMeta); err == nil {
			if rawURI, ok := uiMeta["resourceUri"]; ok {
				var uri string
				if json.Unmarshal(rawURI, &uri) == nil && validMcpUiResourceURI(uri) {
					tool.ResourceURI = uri
				}
			}
			if rawVis, ok := uiMeta["visibility"]; ok && string(bytes.TrimSpace(rawVis)) != "null" {
				var vis []string
				if json.Unmarshal(rawVis, &vis) == nil {
					tool.VisibilityPresent = true
					tool.Visibility = vis
				}
			}
		}
	}
	var native a2uiMeta
	_ = json.Unmarshal(metaMap[a2uiExtensionID], &native)
	tool.A2uiTemplate = native.template()
	if len(native.StructuredContentSurfaceID) <= mcpUiMaxURILength {
		tool.A2uiSurfaceID = native.StructuredContentSurfaceID
	}
	if len(native.ResourceURI) == 0 && native.acceptsTemplates() {
		var legacy a2uiMeta
		_ = json.Unmarshal(metaMap["ui"], &legacy)
		tool.A2uiTemplate = legacy.template()
	}
	if len(native.Visibility) > 0 {
		// Never broaden an existing MCP App restriction on a dual-mode tool.
		var vis []string
		if json.Unmarshal(native.Visibility, &vis) != nil {
			vis = nil
		}
		if tool.VisibilityPresent {
			vis = slices.DeleteFunc(vis, func(v string) bool { return !slices.Contains(tool.Visibility, v) })
		}
		tool.VisibilityPresent = true
		tool.Visibility = vis
	}
	if tool.ResourceURI == "" {
		if rawLegacyURI, ok := metaMap["ui/resourceUri"]; ok {
			var uri string
			if json.Unmarshal(rawLegacyURI, &uri) == nil && validMcpUiResourceURI(uri) {
				tool.ResourceURI = uri
			}
		}
	}
	return tool, true
}

func validMcpUiResourceURI(uri string) bool {
	if !strings.HasPrefix(uri, "ui://") || len(uri) > mcpUiMaxURILength {
		return false
	}
	for i := 0; i < len(uri); i++ {
		if uri[i] < 0x20 || uri[i] == 0x7f {
			return false
		}
	}
	return true
}

// hasMcpUiClientCapability reports whether ACP initialize params advertise
// clientCapabilities._meta["io.modelcontextprotocol/ui"] (v1/hybrid) or
// capabilities._meta["io.modelcontextprotocol/ui"] (v2).
func hasMcpUiClientCapability(params json.RawMessage) bool {
	return hasMcpViewCapability(params, mcpUiExtensionID)
}
func hasMcpViewCapability(params json.RawMessage, key string) bool {
	if len(params) == 0 {
		return false
	}
	var parsed struct {
		ClientCapabilities struct {
			Meta map[string]json.RawMessage `json:"_meta"`
		} `json:"clientCapabilities"`
		Capabilities struct {
			Meta map[string]json.RawMessage `json:"_meta"`
		} `json:"capabilities"`
	}
	if err := json.Unmarshal(params, &parsed); err != nil {
		return false
	}
	for _, meta := range []map[string]json.RawMessage{
		parsed.ClientCapabilities.Meta,
		parsed.Capabilities.Meta,
	} {
		raw, ok := meta[key]
		if !ok {
			continue
		}
		trimmed := bytes.TrimSpace(raw)
		if len(trimmed) == 0 || trimmed[0] != '{' {
			continue
		}
		var obj map[string]json.RawMessage
		if json.Unmarshal(trimmed, &obj) == nil {
			return true
		}
	}
	return false
}

func detectInlineUiResource(result json.RawMessage) (string, bool) {
	var parsed struct {
		Content []struct {
			Type     string `json:"type"`
			URI      string `json:"uri"`
			MimeType string `json:"mimeType"`
			Resource *struct {
				URI      string `json:"uri"`
				MimeType string `json:"mimeType"`
			} `json:"resource"`
		} `json:"content"`
	}
	if err := json.Unmarshal(result, &parsed); err != nil {
		return "", false
	}
	for _, item := range parsed.Content {
		if item.Type == "resource" && item.Resource != nil {
			if validMcpUiResourceURI(item.Resource.URI) {
				return item.Resource.URI, true
			}
			if isMcpAppMimeType(item.Resource.MimeType) {
				return item.Resource.URI, true
			}
		}
		if item.Type == "resource_link" {
			if validMcpUiResourceURI(item.URI) {
				return item.URI, true
			}
			if isMcpAppMimeType(item.MimeType) {
				return item.URI, true
			}
		}
	}
	return "", false
}

func isMcpAppMimeType(value string) bool {
	normalized := strings.ToLower(strings.ReplaceAll(strings.TrimSpace(value), " ", ""))
	return normalized == mcpUiHtmlMimeType
}

func boundMcpUiToolResult(result json.RawMessage) json.RawMessage {
	if len(result) == 0 || len(result) <= mcpUiMaxToolEventResultBytes {
		return result
	}
	var parsed struct {
		Content []json.RawMessage `json:"content"`
		IsError bool              `json:"isError"`
	}
	if err := json.Unmarshal(result, &parsed); err != nil {
		fallback, _ := json.Marshal(map[string]any{
			"content": []map[string]any{{
				"type": "text",
				"text": "[MCP UI tool result exceeded 2 MiB display limit]",
			}},
		})
		return fallback
	}
	kept := make([]json.RawMessage, 0, len(parsed.Content)+1)
	budget := mcpUiMaxToolEventResultBytes - 512
	for _, item := range parsed.Content {
		if len(item) <= budget {
			kept = append(kept, item)
			budget -= len(item) + 2
		}
	}
	notice, _ := json.Marshal(map[string]any{
		"type": "text",
		"text": "[MCP UI tool result truncated to stay within 2 MiB display limit]",
	})
	kept = append(kept, notice)
	out := map[string]any{
		"content": kept,
	}
	if parsed.IsError {
		out["isError"] = true
	}
	encoded, err := json.Marshal(out)
	if err != nil || len(encoded) > mcpUiMaxToolEventResultBytes {
		fallback, _ := json.Marshal(map[string]any{
			"content": []map[string]any{{
				"type": "text",
				"text": "[MCP UI tool result exceeded 2 MiB display limit]",
			}},
			"isError": parsed.IsError,
		})
		return fallback
	}
	return encoded
}

func boundMcpUiArguments(args json.RawMessage) json.RawMessage {
	trimmed := bytes.TrimSpace(args)
	if len(trimmed) == 0 || string(trimmed) == "null" || len(trimmed) > mcpUiMaxToolEventArgsBytes {
		return nil
	}
	return trimmed
}

func boundMcpUiErrorMessage(rawErr json.RawMessage, fallback string) string {
	var parsed struct {
		Message string `json:"message"`
	}
	msg := fallback
	if len(rawErr) > 0 && json.Unmarshal(rawErr, &parsed) == nil && strings.TrimSpace(parsed.Message) != "" {
		msg = strings.TrimSpace(parsed.Message)
	}
	if len(msg) > mcpUiMaxErrorMessageBytes {
		msg = msg[:mcpUiMaxErrorMessageBytes]
	}
	return msg
}

func buildMcpUiToolEventNotification(event mcpUiToolEventParams) (json.RawMessage, error) {
	if event.TimestampMs == 0 {
		event.TimestampMs = time.Now().UnixMilli()
	}
	return json.Marshal(struct {
		JSONRPC string               `json:"jsonrpc"`
		Method  string               `json:"method"`
		Params  mcpUiToolEventParams `json:"params"`
	}{
		JSONRPC: "2.0",
		Method:  mcpUiMethodToolEvent,
		Params:  event,
	})
}

func buildMcpUiJSONRPCResult(id json.RawMessage, result json.RawMessage) json.RawMessage {
	if len(result) == 0 {
		result = json.RawMessage(`{}`)
	}
	encoded, _ := json.Marshal(struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Result  json.RawMessage `json:"result"`
	}{
		JSONRPC: "2.0",
		ID:      id,
		Result:  result,
	})
	return encoded
}

func buildMcpUiJSONRPCError(id json.RawMessage, code int, message string) json.RawMessage {
	if len(message) > mcpUiMaxErrorMessageBytes {
		message = message[:mcpUiMaxErrorMessageBytes]
	}
	encoded, _ := json.Marshal(struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Error   struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}{
		JSONRPC: "2.0",
		ID:      id,
		Error: struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		}{
			Code:    code,
			Message: message,
		},
	})
	return encoded
}

func buildMcpUiJSONRPCRawError(id json.RawMessage, rawErr json.RawMessage, fallbackCode int, fallbackMsg string) json.RawMessage {
	var parsed struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	}
	if len(rawErr) > 0 && json.Unmarshal(rawErr, &parsed) == nil && parsed.Message != "" {
		code := parsed.Code
		if code == 0 {
			code = fallbackCode
		}
		return buildMcpUiJSONRPCError(id, code, parsed.Message)
	}
	return buildMcpUiJSONRPCError(id, fallbackCode, fallbackMsg)
}

func newMcpUiRandomHex(numBytes int) (string, error) {
	buf := make([]byte, numBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

// --- Shared per-session JSON-RPC interceptor state ---

type mcpPendingAgentCall struct {
	a2uiSurfaceID string
	a2uiTemplate  string
	kind          string // "tools/list" or "tools/call"
	mergeTools    bool
	eventID       string
	toolName      string
	resourceURI   string
	visibility    []string
	arguments     json.RawMessage
	emittedInput  bool
}

type mcpUiSessionInterceptor struct {
	modern     atomic.Bool
	serverID   string
	serverName string
	tools      *mcpUiToolCache
	emitEvent  func(mcpUiToolEventParams)
	onTools    func(tools []mcpUiCachedTool, merge bool)

	mu      sync.Mutex
	pending map[string]mcpPendingAgentCall
}

func newMcpUiSessionInterceptor(
	serverID string,
	serverName string,
	tools *mcpUiToolCache,
	emitEvent func(mcpUiToolEventParams),
	onTools func(tools []mcpUiCachedTool, merge bool),
) *mcpUiSessionInterceptor {
	return &mcpUiSessionInterceptor{
		serverID:   serverID,
		serverName: serverName,
		tools:      tools,
		emitEvent:  emitEvent,
		onTools:    onTools,
		pending:    map[string]mcpPendingAgentCall{},
	}
}

// processAgentToServer inspects a single JSON-RPC message (or batch array) from
// the ACP agent to the MCP server, injecting UI capabilities on initialize and
// recording pending tools/list and tools/call requests.
func (s *mcpUiSessionInterceptor) processAgentToServer(raw json.RawMessage) (json.RawMessage, []string) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return raw, nil
	}
	if trimmed[0] == '[' {
		var items []json.RawMessage
		if err := json.Unmarshal(trimmed, &items); err != nil {
			return raw, nil
		}
		changed := false
		var trackedIDs []string
		for i, item := range items {
			rewritten, idKey, modified := s.processSingleAgentMessage(item)
			if modified {
				items[i] = rewritten
				changed = true
			}
			if idKey != "" {
				trackedIDs = append(trackedIDs, idKey)
			}
		}
		if !changed {
			return raw, trackedIDs
		}
		encoded, err := json.Marshal(items)
		if err != nil {
			return raw, trackedIDs
		}
		return encoded, trackedIDs
	}
	rewritten, idKey, modified := s.processSingleAgentMessage(trimmed)
	var trackedIDs []string
	if idKey != "" {
		trackedIDs = []string{idKey}
	}
	if !modified {
		return raw, trackedIDs
	}
	return rewritten, trackedIDs
}

func (s *mcpUiSessionInterceptor) processSingleAgentMessage(raw json.RawMessage) (json.RawMessage, string, bool) {
	env := parseAcpEnvelope(raw)
	if len(env.ID) == 0 || env.method == "" {
		return raw, "", false
	}
	idKey := acpRequestKey(env.ID)
	if env.method == "initialize" {
		s.modern.Store(false)
		rewritten, modified := injectMcpViewCapabilities(raw, true, s.tools.a2ui)
		return rewritten, "", modified
	}
	rewritten, modified := injectMcpViewCapabilities(raw, false, s.tools.a2ui)
	if modified {
		s.modern.Store(true)
	}
	switch env.method {
	case "tools/list":
		var params struct {
			Cursor string `json:"cursor"`
		}
		_ = json.Unmarshal(env.Params, &params)
		s.mu.Lock()
		s.pending[idKey] = mcpPendingAgentCall{
			kind:       "tools/list",
			mergeTools: params.Cursor != "",
		}
		s.mu.Unlock()
		return rewritten, idKey, modified
	case "tools/call":
		var params struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if err := json.Unmarshal(env.Params, &params); err != nil || params.Name == "" {
			return raw, "", false
		}
		cached, known := s.tools.lookup(params.Name)
		eventID, err := newMcpUiRandomHex(12)
		if err != nil {
			eventID = strconv.FormatInt(time.Now().UnixNano(), 36)
		}
		boundedArgs := boundMcpUiArguments(params.Arguments)
		pending := mcpPendingAgentCall{
			kind:          "tools/call",
			eventID:       eventID,
			toolName:      params.Name,
			resourceURI:   cached.ResourceURI,
			a2uiTemplate:  cached.A2uiTemplate,
			a2uiSurfaceID: cached.A2uiSurfaceID,
			arguments:     boundedArgs,
		}
		if known && cached.VisibilityPresent {
			pending.visibility = slices.Clone(cached.Visibility)
		}
		if known && cached.ResourceURI != "" && (!s.tools.a2ui || cached.A2uiTemplate == "") {
			pending.emittedInput = true
		}
		s.mu.Lock()
		s.pending[idKey] = pending
		s.mu.Unlock()
		if pending.emittedInput && s.emitEvent != nil {
			s.emitEvent(mcpUiToolEventParams{
				EventID:     pending.eventID,
				ServerID:    s.serverID,
				ServerName:  s.serverName,
				ToolName:    pending.toolName,
				Phase:       "input",
				ResourceURI: pending.resourceURI,
				Visibility:  pending.visibility,
				Arguments:   pending.arguments,
				TimestampMs: time.Now().UnixMilli(),
			})
		}
		return rewritten, idKey, modified
	default:
		return rewritten, "", modified
	}
}

func (s *mcpUiSessionInterceptor) failPending(idKeys []string, errMsg string) {
	for _, idKey := range idKeys {
		s.mu.Lock()
		call, ok := s.pending[idKey]
		if ok {
			delete(s.pending, idKey)
		}
		s.mu.Unlock()
		if ok && call.kind == "tools/call" && call.emittedInput && s.emitEvent != nil {
			s.emitEvent(mcpUiToolEventParams{
				EventID:     call.eventID,
				ServerID:    s.serverID,
				ServerName:  s.serverName,
				ToolName:    call.toolName,
				Phase:       "error",
				ResourceURI: call.resourceURI,
				Visibility:  call.visibility,
				Error:       errMsg,
				TimestampMs: time.Now().UnixMilli(),
			})
		}
	}
}

// processServerToAgent inspects a JSON-RPC message (or batch) from the MCP
// server to the ACP agent, updating tool caches, filtering app-only tools, and
// emitting tool_event notifications.
func (s *mcpUiSessionInterceptor) processServerToAgent(raw json.RawMessage) (json.RawMessage, bool) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return raw, false
	}
	if trimmed[0] == '[' {
		var items []json.RawMessage
		if err := json.Unmarshal(trimmed, &items); err != nil {
			return raw, false
		}
		changed := false
		for i, item := range items {
			rewritten, modified := s.processSingleServerMessage(item)
			if modified {
				items[i] = rewritten
				changed = true
			}
		}
		if !changed {
			return raw, false
		}
		encoded, err := json.Marshal(items)
		if err != nil {
			return raw, false
		}
		return encoded, true
	}
	return s.processSingleServerMessage(trimmed)
}

func (s *mcpUiSessionInterceptor) processSingleServerMessage(raw json.RawMessage) (json.RawMessage, bool) {
	env := parseAcpEnvelope(raw)
	if len(env.ID) == 0 || len(env.Method) > 0 {
		return raw, false
	}
	idKey := acpRequestKey(env.ID)
	s.mu.Lock()
	call, ok := s.pending[idKey]
	if ok {
		delete(s.pending, idKey)
	}
	s.mu.Unlock()
	if !ok {
		return raw, false
	}
	switch call.kind {
	case "tools/list":
		if len(env.Error) > 0 || len(env.Result) == 0 {
			return raw, false
		}
		filteredResult, changed, cached := s.tools.updateFromToolsList(env.Result, call.mergeTools)
		if s.onTools != nil {
			s.onTools(cached, call.mergeTools)
		}
		if !changed {
			return raw, false
		}
		var full map[string]json.RawMessage
		if err := json.Unmarshal(raw, &full); err != nil {
			return raw, false
		}
		full["result"] = filteredResult
		rewritten, err := json.Marshal(full)
		if err != nil {
			return raw, false
		}
		return rewritten, true
	case "tools/call":
		if len(env.Error) > 0 {
			if call.emittedInput && s.emitEvent != nil {
				s.emitEvent(mcpUiToolEventParams{
					EventID:     call.eventID,
					ServerID:    s.serverID,
					ServerName:  s.serverName,
					ToolName:    call.toolName,
					Phase:       "error",
					ResourceURI: call.resourceURI,
					Visibility:  call.visibility,
					Error:       boundMcpUiErrorMessage(env.Error, "MCP tool call failed"),
					TimestampMs: time.Now().UnixMilli(),
				})
			}
			return raw, false
		}
		if len(env.Result) == 0 {
			return raw, false
		}
		inlineURI, hasInline := detectInlineUiResource(env.Result)
		var native bool
		var template string
		if s.tools.a2ui {
			template, native = a2uiResult(env.Result, call.a2uiTemplate)
		}
		if call.resourceURI == "" && !hasInline && !native {
			return raw, false
		}
		resourceURI := call.resourceURI
		viewResult := env.Result
		if native {
			viewResult = withA2uiSurfaceTarget(viewResult, call.a2uiSurfaceID)
			resourceURI = template
		} else if resourceURI == "" && inlineURI != "" {
			resourceURI = inlineURI
		}
		if s.emitEvent != nil {
			ev := mcpUiToolEventParams{
				EventID:     call.eventID,
				ServerID:    s.serverID,
				ServerName:  s.serverName,
				ToolName:    call.toolName,
				Phase:       "result",
				ResourceURI: resourceURI,
				Visibility:  call.visibility,
				Result:      boundMcpUiToolResult(viewResult),
				TimestampMs: time.Now().UnixMilli(),
			}
			if !call.emittedInput && len(call.arguments) > 0 {
				ev.Arguments = call.arguments
			}
			s.emitEvent(ev)
		}
		return raw, false
	default:
		return raw, false
	}
}

// --- Bridge-side MCP UI registry and hooks ---

type mcpUiPendingSetup struct {
	method  string
	entries []*mcpUiServerEntry
}

type mcpUiBridgeState struct {
	a2ui         atomic.Bool
	mu           sync.Mutex
	enabled      bool
	closed       bool
	byID         map[string]*mcpUiServerEntry
	byToken      map[string]*mcpUiServerEntry
	pendingSetup map[string]mcpUiPendingSetup
}

type mcpUiServerEntry struct {
	id        string
	token     string
	name      string
	transport string // "stdio" or "http"

	command string
	args    []string
	env     []mcpUiNameValue

	tools *mcpUiToolCache

	// stale is set, under the bridge state's lock, once a later setup of the
	// entry's session has brought its own servers or the session has ended.
	stale bool

	// settingUp is set, under the same lock, until the agent has answered the
	// setup that brought the entry. Another setup of the session that ends
	// first does not make the entry stale.
	settingUp bool

	mu        sync.Mutex
	sessionID string
	// stdioClaims counts the proxy connections that hold the entry, from the
	// moment their token is looked up.
	stdioClaims int
	stdioConn   *mcpUiStdioBridgeConn
	httpProxy   *mcpUiHTTPProxy
}

// usage reports whether the agent holds the server's proxy open, or anyone a
// request to an HTTP server, and when the last request to an HTTP one began.
func (e *mcpUiServerEntry) usage() (connected bool, lastRequest int64) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if p := e.httpProxy; p != nil {
		p.mu.RLock()
		defer p.mu.RUnlock()
		return p.openRequests > 0, p.lastRequest
	}
	return e.stdioClaims > 0 || e.stdioConn != nil, 0
}

func (e *mcpUiServerEntry) releaseStdioClaim() {
	e.mu.Lock()
	e.stdioClaims--
	e.mu.Unlock()
}

// closeIfIdle closes the server and reports true unless it is in use. The
// check and the close are one step, so a request that has begun is never cut
// off and none begins on a server that is closing.
func (e *mcpUiServerEntry) closeIfIdle() bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.stdioClaims > 0 || e.stdioConn != nil {
		return false
	}
	if e.httpProxy != nil {
		if !e.httpProxy.closeIfIdle() {
			return false
		}
		e.httpProxy = nil
	}
	return true
}

func (e *mcpUiServerEntry) setSessionID(sessionID string) {
	if !validAcpSessionID(sessionID) {
		return
	}
	e.mu.Lock()
	e.sessionID = sessionID
	e.mu.Unlock()
}

func (e *mcpUiServerEntry) getSessionID() string {
	e.mu.Lock()
	id := e.sessionID
	e.mu.Unlock()
	return id
}

type mcpUiStdioRPCResult struct {
	result json.RawMessage
	rawErr json.RawMessage
	err    error
}

type mcpUiStdioBridgeConn struct {
	conn      net.Conn
	writeMu   sync.Mutex
	mu        sync.Mutex
	closed    bool
	pending   map[string]chan mcpUiStdioRPCResult
	rpcSeq    atomic.Uint64
	closeOnce sync.Once
}

func newMcpUiStdioBridgeConn(conn net.Conn) *mcpUiStdioBridgeConn {
	return &mcpUiStdioBridgeConn{
		conn:    conn,
		pending: map[string]chan mcpUiStdioRPCResult{},
	}
}

func (c *mcpUiStdioBridgeConn) writeFrame(msg acpWireMessage) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	return writeAcpWireFrame(c.conn, msg)
}

func (c *mcpUiStdioBridgeConn) close() {
	c.closeOnce.Do(func() {
		c.mu.Lock()
		c.closed = true
		pending := c.pending
		c.pending = map[string]chan mcpUiStdioRPCResult{}
		c.mu.Unlock()
		for _, ch := range pending {
			ch <- mcpUiStdioRPCResult{err: errors.New("MCP server disconnected")}
		}
		_ = c.conn.Close()
	})
}

func (c *mcpUiStdioBridgeConn) callRPC(
	ctx context.Context,
	method string,
	params json.RawMessage,
) (json.RawMessage, json.RawMessage, error) {
	rpcID := strconv.FormatUint(c.rpcSeq.Add(1), 10)
	ch := make(chan mcpUiStdioRPCResult, 1)
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return nil, nil, errors.New("MCP server is not connected")
	}
	c.pending[rpcID] = ch
	c.mu.Unlock()

	payload, err := json.Marshal(mcpProxyRPCRequest{
		RPCID:  rpcID,
		Method: method,
		Params: params,
	})
	if err != nil {
		c.mu.Lock()
		delete(c.pending, rpcID)
		c.mu.Unlock()
		return nil, nil, err
	}
	if err := c.writeFrame(acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    mcpProxyRPCRequestFrameType,
		Data:    payload,
	}); err != nil {
		c.mu.Lock()
		delete(c.pending, rpcID)
		c.mu.Unlock()
		return nil, nil, err
	}
	select {
	case res := <-ch:
		return res.result, res.rawErr, res.err
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.pending, rpcID)
		c.mu.Unlock()
		return nil, nil, ctx.Err()
	}
}

func (c *mcpUiStdioBridgeConn) deliverResponse(resp mcpProxyRPCResponse) {
	c.mu.Lock()
	ch, ok := c.pending[resp.RPCID]
	if ok {
		delete(c.pending, resp.RPCID)
	}
	c.mu.Unlock()
	if ok {
		ch <- mcpUiStdioRPCResult{result: resp.Result, rawErr: resp.Error}
	}
}

func (e *mcpUiServerEntry) close() {
	e.mu.Lock()
	stdio := e.stdioConn
	e.stdioConn = nil
	httpProxy := e.httpProxy
	e.httpProxy = nil
	e.mu.Unlock()
	if stdio != nil {
		_ = stdio.writeFrame(acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    mcpProxyShutdownFrameType,
		})
		stdio.close()
	}
	if httpProxy != nil {
		httpProxy.close()
	}
}

func (b *acpBridge) ensureMcpUiState() *mcpUiBridgeState {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.mcpUi == nil {
		b.mcpUi = &mcpUiBridgeState{
			byID:         map[string]*mcpUiServerEntry{},
			byToken:      map[string]*mcpUiServerEntry{},
			pendingSetup: map[string]mcpUiPendingSetup{},
		}
	}
	return b.mcpUi
}

func (b *acpBridge) setSocketPath(path string) {
	b.mu.Lock()
	b.socketPath = path
	b.mu.Unlock()
}

func (b *acpBridge) getSocketPath() string {
	b.mu.Lock()
	path := b.socketPath
	id := b.id
	b.mu.Unlock()
	if path != "" {
		return path
	}
	if validAcpBridgeID(id) {
		if resolved, err := acpSocketPath(id); err == nil {
			return resolved
		}
	}
	return ""
}

func (b *acpBridge) observeInitializeMcpUiCapability(envelope acpEnvelope) {
	if envelope.method != "initialize" {
		return
	}
	enabled := hasMcpUiClientCapability(envelope.Params)
	state := b.ensureMcpUiState()
	state.mu.Lock()
	if enabled {
		if hasMcpViewCapability(envelope.Params, a2uiExtensionID) {
			state.a2ui.Store(true)
		}
		state.enabled = true
	}
	state.mu.Unlock()
}

func (b *acpBridge) isMcpUiEnabled() bool {
	b.mu.Lock()
	state := b.mcpUi
	b.mu.Unlock()
	if state == nil {
		return false
	}
	state.mu.Lock()
	enabled := state.enabled && !state.closed
	state.mu.Unlock()
	return enabled
}

func (b *acpBridge) closeMcpUiProxies() {
	b.mu.Lock()
	state := b.mcpUi
	b.mu.Unlock()
	if state == nil {
		return
	}
	state.mu.Lock()
	if state.closed {
		state.mu.Unlock()
		return
	}
	state.closed = true
	entries := make([]*mcpUiServerEntry, 0, len(state.byID))
	for _, entry := range state.byID {
		entries = append(entries, entry)
	}
	state.byID = map[string]*mcpUiServerEntry{}
	state.byToken = map[string]*mcpUiServerEntry{}
	state.pendingSetup = map[string]mcpUiPendingSetup{}
	state.mu.Unlock()
	for _, entry := range entries {
		entry.close()
	}
}

// makeRoomLocked reports whether the bridge may wrap another MCP server. A
// full one drops the stale server that has gone unused the longest. It keeps
// stale servers until then, and connected ones for good, because an agent may
// go on using those of an earlier setup.
func (state *mcpUiBridgeState) makeRoomLocked() bool {
	if len(state.byID) < mcpUiMaxServersPerBridge {
		return true
	}
	for {
		var unused *mcpUiServerEntry
		var unusedSince int64
		for _, entry := range state.byID {
			if !entry.stale {
				continue
			}
			connected, lastRequest := entry.usage()
			if !connected && (unused == nil || lastRequest < unusedSince) {
				unused, unusedSince = entry, lastRequest
			}
		}
		if unused == nil {
			return false
		}
		// Look again if the agent began to use this one just now.
		if unused.closeIfIdle() {
			delete(state.byID, unused.id)
			delete(state.byToken, unused.token)
			return true
		}
	}
}

func (state *mcpUiBridgeState) markSessionStaleLocked(sessionID string) {
	if sessionID == "" {
		return
	}
	for _, entry := range state.byID {
		if !entry.settingUp && entry.getSessionID() == sessionID {
			entry.stale = true
		}
	}
}

func (b *acpBridge) completeMcpUiSessionSetupLocked(
	requestID string,
	resultSessionID string,
	requestedSessionID string,
	succeeded bool,
) []*mcpUiServerEntry {
	state := b.mcpUi
	if state == nil || requestID == "" {
		return nil
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	pending, ok := state.pendingSetup[requestID]
	if !ok {
		return nil
	}
	delete(state.pendingSetup, requestID)
	if state.closed {
		return nil
	}
	if !succeeded {
		for _, entry := range pending.entries {
			delete(state.byID, entry.id)
			if entry.token != "" {
				delete(state.byToken, entry.token)
			}
		}
		return pending.entries
	}
	sessionID := resultSessionID
	// For session/fork, params.sessionId identifies the parent session, so
	// never fall back to it when binding the forked session's proxy servers.
	if sessionID == "" && pending.method != "session/fork" && validAcpSessionID(requestedSessionID) {
		sessionID = requestedSessionID
	}
	if validAcpSessionID(sessionID) {
		// A client may have ended the session while the agent set it up. Then
		// a later setup is the one that counts.
		ended := b.endedSetups[requestID] == sessionID
		if !ended {
			state.markSessionStaleLocked(sessionID)
		}
		for _, entry := range pending.entries {
			entry.setSessionID(sessionID)
			entry.stale = ended
		}
	}
	for _, entry := range pending.entries {
		entry.settingUp = false
	}
	return nil
}

func (b *acpBridge) publishMcpUiToolEvent(event mcpUiToolEventParams) {
	notif, err := buildMcpUiToolEventNotification(event)
	if err != nil {
		return
	}
	b.keepAllCardCopies()
	b.publish("output", notif, "", nil)
}

func (b *acpBridge) rewriteSessionMcpServers(
	raw json.RawMessage,
	method string,
	requestID string,
) (json.RawMessage, func()) {
	if !b.isMcpUiEnabled() {
		return raw, nil
	}
	// A setup that brings no wrapped servers also retires the session's
	// earlier ones once the agent has answered it. Otherwise a session that
	// holds every slot could never have its servers wrapped again.
	track := func(entries []*mcpUiServerEntry) {
		if requestID == "" {
			return
		}
		state := b.ensureMcpUiState()
		state.mu.Lock()
		defer state.mu.Unlock()
		if !state.closed {
			state.pendingSetup[requestID] = mcpUiPendingSetup{method: method, entries: entries}
		}
	}
	track(nil)
	var msg map[string]json.RawMessage
	if err := json.Unmarshal(raw, &msg); err != nil {
		return raw, nil
	}
	rawParams, ok := msg["params"]
	if !ok || len(bytes.TrimSpace(rawParams)) == 0 {
		return raw, nil
	}
	var params map[string]json.RawMessage
	if err := json.Unmarshal(rawParams, &params); err != nil {
		return raw, nil
	}
	rawServers, ok := params["mcpServers"]
	if !ok || len(bytes.TrimSpace(rawServers)) == 0 || string(bytes.TrimSpace(rawServers)) == "null" {
		return raw, nil
	}
	var serverItems []json.RawMessage
	if err := json.Unmarshal(rawServers, &serverItems); err != nil || len(serverItems) == 0 {
		return raw, nil
	}

	// For session/load and session/resume, params.sessionId already names the
	// target session; session/new and session/fork resolve their sessionId in
	// the provider response.
	initialSessionID := ""
	if method == "session/load" || method == "session/resume" {
		if candidate := acpSessionID(rawParams); validAcpSessionID(candidate) {
			initialSessionID = candidate
		}
	}

	var created []*mcpUiServerEntry
	rollback := func() {
		if len(created) == 0 {
			return
		}
		state := b.ensureMcpUiState()
		state.mu.Lock()
		if requestID != "" {
			delete(state.pendingSetup, requestID)
		}
		for _, entry := range created {
			delete(state.byID, entry.id)
			if entry.token != "" {
				delete(state.byToken, entry.token)
			}
		}
		state.mu.Unlock()
		for _, entry := range created {
			entry.close()
		}
	}

	changed := false
	outServers := make([]json.RawMessage, len(serverItems))
	for i, item := range serverItems {
		rewritten, entry, didChange := b.wrapSingleMcpServer(item)
		outServers[i] = rewritten
		if entry != nil {
			if initialSessionID != "" {
				state := b.ensureMcpUiState()
				state.mu.Lock()
				entry.settingUp = requestID != ""
				state.mu.Unlock()
				entry.setSessionID(initialSessionID)
			}
			created = append(created, entry)
		}
		if didChange {
			changed = true
		}
	}
	if !changed {
		rollback()
		return raw, nil
	}
	encodedServers, err := json.Marshal(outServers)
	if err != nil {
		rollback()
		return raw, nil
	}
	params["mcpServers"] = encodedServers
	encodedParams, err := json.Marshal(params)
	if err != nil {
		rollback()
		return raw, nil
	}
	msg["params"] = encodedParams
	encodedMsg, err := json.Marshal(msg)
	if err != nil || len(encodedMsg) > acpMaxFrameBytes {
		rollback()
		return raw, nil
	}
	track(slices.Clone(created))
	return encodedMsg, rollback
}

func parseNameValueList(raw json.RawMessage) []mcpUiNameValue {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return nil
	}
	if trimmed[0] == '[' {
		var list []mcpUiNameValue
		if json.Unmarshal(trimmed, &list) == nil {
			return list
		}
		return nil
	}
	if trimmed[0] == '{' {
		var obj map[string]string
		if json.Unmarshal(trimmed, &obj) == nil {
			out := make([]mcpUiNameValue, 0, len(obj))
			for k, v := range obj {
				out = append(out, mcpUiNameValue{Name: k, Value: v})
			}
			return out
		}
	}
	return nil
}

func (b *acpBridge) wrapSingleMcpServer(raw json.RawMessage) (json.RawMessage, *mcpUiServerEntry, bool) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil {
		return raw, nil, false
	}
	var transportType string
	if rawType, ok := fields["type"]; ok {
		_ = json.Unmarshal(rawType, &transportType)
	}
	if transportType == "acp" {
		// Pass MCP-over-ACP servers through untouched (client-hosted over ACP).
		return raw, nil, false
	}
	if isHandoffMcpServer(fields) || isOrchestratorMcpServer(fields) {
		// MonkeyMux's own server: it has no UI resources to proxy.
		return raw, nil, false
	}
	var name string
	if rawName, ok := fields["name"]; ok {
		_ = json.Unmarshal(rawName, &name)
	}

	switch transportType {
	case "sse":
		// Pass SSE servers through unchanged.
		return raw, nil, false
	case "http":
		return b.wrapHTTPMcpServer(raw, fields, name)
	case "", "stdio":
		return b.wrapStdioMcpServer(raw, fields, name)
	default:
		return raw, nil, false
	}
}

func (b *acpBridge) wrapStdioMcpServer(
	raw json.RawMessage,
	fields map[string]json.RawMessage,
	name string,
) (json.RawMessage, *mcpUiServerEntry, bool) {
	var command string
	if rawCmd, ok := fields["command"]; !ok || json.Unmarshal(rawCmd, &command) != nil || strings.TrimSpace(command) == "" {
		return raw, nil, false
	}
	var args []string
	if rawArgs, ok := fields["args"]; ok && string(bytes.TrimSpace(rawArgs)) != "null" {
		_ = json.Unmarshal(rawArgs, &args)
	}
	env := parseNameValueList(fields["env"])

	socketPath := b.getSocketPath()
	if socketPath == "" {
		return raw, nil, false
	}
	serverID, err := newMcpUiRandomHex(16)
	if err != nil {
		return raw, nil, false
	}
	token, err := newMcpUiRandomHex(16)
	if err != nil {
		return raw, nil, false
	}
	proxyExe, proxyArgs, err := mcpProxyCommandSpec(socketPath, token)
	if err != nil {
		return raw, nil, false
	}

	entry := &mcpUiServerEntry{
		id:        serverID,
		token:     token,
		name:      name,
		transport: "stdio",
		command:   command,
		args:      args,
		env:       env,
		tools:     newMcpUiToolCache(),
	}

	state := b.ensureMcpUiState()
	state.mu.Lock()
	if state.closed || !state.makeRoomLocked() {
		state.mu.Unlock()
		return raw, nil, false
	}
	entry.tools.a2ui = state.a2ui.Load()
	state.byID[entry.id] = entry
	state.byToken[entry.token] = entry
	state.mu.Unlock()

	fields["command"], _ = json.Marshal(proxyExe)
	fields["args"], _ = json.Marshal(proxyArgs)
	fields["env"] = json.RawMessage(`[]`)
	rewritten, err := json.Marshal(fields)
	if err != nil {
		state.mu.Lock()
		delete(state.byID, entry.id)
		delete(state.byToken, entry.token)
		state.mu.Unlock()
		return raw, nil, false
	}
	return rewritten, entry, true
}

func (b *acpBridge) wrapHTTPMcpServer(
	raw json.RawMessage,
	fields map[string]json.RawMessage,
	name string,
) (json.RawMessage, *mcpUiServerEntry, bool) {
	var upstreamURL string
	if rawURL, ok := fields["url"]; !ok || json.Unmarshal(rawURL, &upstreamURL) != nil {
		return raw, nil, false
	}
	parsedURL, err := url.Parse(strings.TrimSpace(upstreamURL))
	if err != nil || (parsedURL.Scheme != "http" && parsedURL.Scheme != "https") || parsedURL.Host == "" {
		return raw, nil, false
	}
	headers := parseNameValueList(fields["headers"])

	serverID, err := newMcpUiRandomHex(16)
	if err != nil {
		return raw, nil, false
	}
	pathToken, err := newMcpUiRandomHex(16)
	if err != nil {
		return raw, nil, false
	}

	tools := newMcpUiToolCache()
	tools.a2ui = b.ensureMcpUiState().a2ui.Load()
	entry := &mcpUiServerEntry{
		id:        serverID,
		name:      name,
		transport: "http",
		tools:     tools,
	}
	httpProxy, err := newMcpUiHTTPProxy(
		serverID,
		name,
		parsedURL.String(),
		headers,
		pathToken,
		tools,
		func(event mcpUiToolEventParams) {
			event.SessionID = entry.getSessionID()
			b.publishMcpUiToolEvent(event)
		},
	)
	if err != nil {
		return raw, nil, false
	}
	entry.httpProxy = httpProxy

	state := b.ensureMcpUiState()
	state.mu.Lock()
	if state.closed || !state.makeRoomLocked() {
		state.mu.Unlock()
		httpProxy.close()
		return raw, nil, false
	}
	state.byID[entry.id] = entry
	state.mu.Unlock()

	fields["url"], _ = json.Marshal(httpProxy.localURL())
	fields["headers"] = json.RawMessage(`[]`)
	rewritten, err := json.Marshal(fields)
	if err != nil {
		state.mu.Lock()
		delete(state.byID, entry.id)
		state.mu.Unlock()
		httpProxy.close()
		return raw, nil, false
	}
	return rewritten, entry, true
}

// claimMcpUiServerByToken returns the server a stdio proxy belongs to and
// keeps it from being dropped until releaseStdioClaim.
func (b *acpBridge) claimMcpUiServerByToken(token string) *mcpUiServerEntry {
	if token == "" {
		return nil
	}
	b.mu.Lock()
	state := b.mcpUi
	b.mu.Unlock()
	if state == nil {
		return nil
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	if state.closed {
		return nil
	}
	var matched *mcpUiServerEntry
	tokenBytes := []byte(token)
	for candidate, entry := range state.byToken {
		if len(candidate) == len(tokenBytes) && subtle.ConstantTimeCompare([]byte(candidate), tokenBytes) == 1 {
			matched = entry
		}
	}
	if matched != nil {
		matched.mu.Lock()
		matched.stdioClaims++
		matched.mu.Unlock()
	}
	return matched
}

func (b *acpBridge) lookupMcpUiServerByID(serverID string) *mcpUiServerEntry {
	if serverID == "" {
		return nil
	}
	b.mu.Lock()
	state := b.mcpUi
	b.mu.Unlock()
	if state == nil {
		return nil
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	if state.closed {
		return nil
	}
	return state.byID[serverID]
}

// handleMcpProxyConnection authenticates a stdio `monkeymux mcp-proxy`
// subprocess over the bridge's Unix socket, sends its original launch config,
// and relays tool events, tool catalog snapshots, and bridge-initiated RPCs.
func (b *acpBridge) handleMcpProxyConnection(
	conn net.Conn,
	reader *bufio.Reader,
	hello acpWireMessage,
) {
	if hello.Version != acpBridgeProtocolVersion {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "unsupported MCP proxy protocol",
		})
		return
	}
	entry := b.claimMcpUiServerByToken(hello.ClientToken)
	if entry != nil {
		defer entry.releaseStdioClaim()
	}
	if entry == nil || entry.transport != "stdio" {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "unauthorized MCP proxy",
		})
		return
	}

	proxyConn := newMcpUiStdioBridgeConn(conn)
	defer proxyConn.close()

	cfgPayload, err := json.Marshal(mcpProxyServerConfig{
		A2UI:       entry.tools.a2ui,
		ServerID:   entry.id,
		ServerName: entry.name,
		Command:    entry.command,
		Args:       entry.args,
		Env:        entry.env,
	})
	if err != nil {
		return
	}
	if err := proxyConn.writeFrame(acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    mcpProxyConfigFrameType,
		Data:    cfgPayload,
	}); err != nil {
		return
	}

	entry.mu.Lock()
	prev := entry.stdioConn
	entry.stdioConn = proxyConn
	entry.mu.Unlock()
	if prev != nil {
		prev.close()
	}
	defer func() {
		entry.mu.Lock()
		if entry.stdioConn == proxyConn {
			entry.stdioConn = nil
		}
		entry.mu.Unlock()
	}()

	for {
		msg, err := readAcpWireFrame(reader)
		if err != nil {
			return
		}
		if msg.Version != acpBridgeProtocolVersion {
			return
		}
		switch msg.Type {
		case mcpProxyEventFrameType:
			var event mcpUiToolEventParams
			if json.Unmarshal(msg.Data, &event) == nil {
				// Enforce server and session identity from the authenticated entry.
				event.ServerID = entry.id
				event.ServerName = entry.name
				event.SessionID = entry.getSessionID()
				b.publishMcpUiToolEvent(event)
			}
		case mcpProxyToolsFrameType:
			var update mcpProxyToolsUpdate
			if json.Unmarshal(msg.Data, &update) == nil {
				entry.tools.applySnapshot(update.Tools, update.Merge)
			}
		case mcpProxyRPCResponseFrameType:
			var resp mcpProxyRPCResponse
			if json.Unmarshal(msg.Data, &resp) == nil && resp.RPCID != "" {
				proxyConn.deliverResponse(resp)
			}
		}
	}
}

// isPrivateMcpUiMethod reports whether a raw JSON-RPC message targets one of
// the bridge-intercepted monkeyssh/mcp_ui/* RPC methods (even without an id).
func isPrivateMcpUiMethod(raw json.RawMessage) bool {
	var probe struct {
		Method string `json:"method"`
	}
	if json.Unmarshal(raw, &probe) != nil {
		return false
	}
	return probe.Method == mcpUiMethodResourcesRead || probe.Method == mcpUiMethodToolsCall
}

// handleMcpUiReadOnlyClientRequest intercepts read-only monkeyssh/mcp_ui/resources_read
// requests even from non-writer clients.
func (b *acpBridge) handleMcpUiReadOnlyClientRequest(
	client *acpBridgeClient,
	envelope acpEnvelope,
) bool {
	if len(envelope.ID) == 0 || envelope.method != mcpUiMethodResourcesRead {
		return false
	}
	b.noteActivity()
	b.startMcpUiResourcesRead(client, envelope.ID, envelope.Params)
	return true
}

// handleMcpUiClientRequest intercepts client-to-bridge MCP UI RPCs before
// provider stdin. Returns true if the message was handled (or dropped) and must
// not be forwarded to the ACP provider.
func (b *acpBridge) handleMcpUiClientRequest(
	client *acpBridgeClient,
	raw json.RawMessage,
	envelope acpEnvelope,
) bool {
	if len(envelope.ID) == 0 {
		// Never forward private monkeyssh/mcp_ui/* notifications to the provider.
		return isPrivateMcpUiMethod(raw)
	}
	switch envelope.method {
	case mcpUiMethodResourcesRead:
		b.noteActivity()
		b.startMcpUiResourcesRead(client, envelope.ID, envelope.Params)
		return true
	case mcpUiMethodToolsCall:
		b.noteActivity()
		b.startMcpUiToolsCall(client, envelope.ID, envelope.Params)
		return true
	default:
		return false
	}
}

func (b *acpBridge) enqueueDirectOutput(client *acpBridgeClient, data json.RawMessage) {
	msg := acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "output",
		BridgeID: b.id,
		Data:     data,
	}
	if !acpWireFrameFits(msg) {
		var env acpEnvelope
		if json.Unmarshal(data, &env) == nil && len(env.ID) > 0 {
			msg.Data = buildMcpUiJSONRPCError(env.ID, mcpUiErrServerError, "MCP response exceeds bridge frame limit")
		} else {
			return
		}
	}
	b.enqueue(client, msg)
}

func (b *acpBridge) mcpUiRPCContext(timeout time.Duration) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	if b.done != nil {
		go func() {
			select {
			case <-b.done:
				cancel()
			case <-ctx.Done():
			}
		}()
	}
	return ctx, cancel
}

func (b *acpBridge) startMcpUiResourcesRead(
	client *acpBridgeClient,
	id json.RawMessage,
	params json.RawMessage,
) {
	idCopy := slices.Clone(id)
	paramsCopy := slices.Clone(params)
	go func() {
		var req struct {
			ServerID string `json:"serverId"`
			URI      string `json:"uri"`
		}
		if err := json.Unmarshal(paramsCopy, &req); err != nil {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "invalid resources_read params"))
			return
		}
		if strings.TrimSpace(req.ServerID) == "" || !(validMcpUiResourceURI(req.URI) || validA2uiURI(req.URI)) {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "serverId and ui:// uri are required"))
			return
		}
		entry := b.lookupMcpUiServerByID(req.ServerID)
		if entry == nil || (validA2uiURI(req.URI) && !entry.tools.a2ui) {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "unknown MCP server"))
			return
		}
		mcpParams, err := json.Marshal(map[string]string{"uri": req.URI})
		if err != nil {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrServerError, "failed to encode MCP resource request"))
			return
		}
		ctx, cancel := b.mcpUiRPCContext(mcpUiResourceReadTimeout)
		defer cancel()
		result, rawErr, callErr := entry.callMCP(ctx, "resources/read", mcpParams, mcpUiMaxResourceReadBytes)
		if callErr != nil {
			msg := "MCP resource read failed"
			if errors.Is(callErr, context.DeadlineExceeded) {
				msg = "MCP resource read timed out"
			} else if errors.Is(callErr, errMcpUiResponseTooLarge) {
				msg = "MCP resource response exceeded size limit"
			}
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrServerError, msg))
			return
		}
		if len(rawErr) > 0 {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCRawError(idCopy, rawErr, mcpUiErrServerError, "MCP resource read failed"))
			return
		}
		if len(result) > mcpUiMaxResourceReadBytes {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrServerError, "MCP resource response exceeded size limit"))
			return
		}
		b.enqueueDirectOutput(client, buildMcpUiJSONRPCResult(idCopy, result))
	}()
}

func (b *acpBridge) startMcpUiToolsCall(
	client *acpBridgeClient,
	id json.RawMessage,
	params json.RawMessage,
) {
	idCopy := slices.Clone(id)
	paramsCopy := slices.Clone(params)
	go func() {
		var req struct {
			ServerID  string          `json:"serverId"`
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if err := json.Unmarshal(paramsCopy, &req); err != nil {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "invalid tools_call params"))
			return
		}
		if strings.TrimSpace(req.ServerID) == "" || strings.TrimSpace(req.Name) == "" {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "serverId and tool name are required"))
			return
		}
		entry := b.lookupMcpUiServerByID(req.ServerID)
		if entry == nil {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "unknown MCP server"))
			return
		}
		tool, known := entry.tools.lookup(req.Name)
		if !known || !tool.visibleToApp() {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "tool is not callable from MCP UI app"))
			return
		}
		args := bytes.TrimSpace(req.Arguments)
		if len(args) == 0 || string(args) == "null" {
			args = json.RawMessage(`{}`)
		} else if args[0] != '{' || !json.Valid(args) {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrInvalidParams, "tool arguments must be a JSON object"))
			return
		}
		mcpParams, err := json.Marshal(struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}{
			Name:      req.Name,
			Arguments: args,
		})
		if err != nil {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrServerError, "failed to encode MCP tool request"))
			return
		}
		ctx, cancel := b.mcpUiRPCContext(mcpUiToolCallTimeout)
		defer cancel()
		result, rawErr, callErr := entry.callMCP(ctx, "tools/call", mcpParams, mcpUiMaxResourceReadBytes)
		if callErr != nil {
			msg := "MCP tool call failed"
			if errors.Is(callErr, context.DeadlineExceeded) {
				msg = "MCP tool call timed out"
			} else if errors.Is(callErr, errMcpUiResponseTooLarge) {
				msg = "MCP tool response exceeded size limit"
			}
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrServerError, msg))
			return
		}
		if len(rawErr) > 0 {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCRawError(idCopy, rawErr, mcpUiErrServerError, "MCP tool call failed"))
			return
		}
		if entry.tools.a2ui && req.Name == "a2ui_action" {
			result = withA2uiSurfaceTarget(result, tool.A2uiSurfaceID)
		}
		if len(result) > mcpUiMaxResourceReadBytes {
			b.enqueueDirectOutput(client, buildMcpUiJSONRPCError(idCopy, mcpUiErrServerError, "MCP tool response exceeded size limit"))
			return
		}
		b.enqueueDirectOutput(client, buildMcpUiJSONRPCResult(idCopy, result))
	}()
}

var errMcpUiResponseTooLarge = errors.New("MCP response exceeded size limit")

func (e *mcpUiServerEntry) callMCP(
	ctx context.Context,
	method string,
	params json.RawMessage,
	maxBytes int,
) (json.RawMessage, json.RawMessage, error) {
	e.mu.Lock()
	stdio := e.stdioConn
	httpProxy := e.httpProxy
	e.mu.Unlock()
	if e.transport == "http" {
		if httpProxy == nil {
			return nil, nil, errors.New("MCP HTTP proxy is closed")
		}
		return httpProxy.callRPC(ctx, method, params, maxBytes)
	}
	if stdio == nil {
		return nil, nil, errors.New("MCP stdio proxy is not connected")
	}
	return stdio.callRPC(ctx, method, params)
}

// --- Streamable HTTP loopback proxy ---

type mcpUiHTTPProxy struct {
	serverID    string
	serverName  string
	upstreamURL string
	headers     []mcpUiNameValue
	pathToken   string
	listener    net.Listener
	server      *http.Server
	client      *http.Client
	interceptor *mcpUiSessionInterceptor

	mu              sync.RWMutex
	sessionID       string
	protocolVersion string
	openRequests    int
	lastRequest     int64
	retired         bool
	rpcSeq          atomic.Uint64
	closeOnce       sync.Once
}

func newMcpUiHTTPProxy(
	serverID string,
	serverName string,
	upstreamURL string,
	headers []mcpUiNameValue,
	pathToken string,
	tools *mcpUiToolCache,
	emitEvent func(mcpUiToolEventParams),
) (*mcpUiHTTPProxy, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	parsedUpstream, err := url.Parse(upstreamURL)
	if err != nil {
		_ = ln.Close()
		return nil, err
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	p := &mcpUiHTTPProxy{
		serverID:    serverID,
		serverName:  serverName,
		upstreamURL: upstreamURL,
		headers:     slices.Clone(headers),
		pathToken:   pathToken,
		listener:    ln,
		client: &http.Client{
			Transport: transport,
			// Never leak custom auth headers across hosts via redirects.
			CheckRedirect: func(req *http.Request, via []*http.Request) error {
				if len(via) >= 5 {
					return errors.New("stopped after 5 redirects")
				}
				if !strings.EqualFold(req.URL.Host, parsedUpstream.Host) ||
					!strings.EqualFold(req.URL.Scheme, parsedUpstream.Scheme) {
					return http.ErrUseLastResponse
				}
				return nil
			},
		},
		interceptor: newMcpUiSessionInterceptor(serverID, serverName, tools, emitEvent, nil),
	}
	p.server = &http.Server{
		Handler:           p,
		ReadHeaderTimeout: 30 * time.Second,
	}
	go func() {
		_ = p.server.Serve(ln)
	}()
	return p, nil
}

func (p *mcpUiHTTPProxy) localURL() string {
	return "http://" + p.listener.Addr().String() + "/mcp/" + p.pathToken
}

func (p *mcpUiHTTPProxy) close() {
	p.closeOnce.Do(func() {
		_ = p.server.Close()
		_ = p.listener.Close()
		if transport, ok := p.client.Transport.(*http.Transport); ok {
			transport.CloseIdleConnections()
		}
	})
}

func (p *mcpUiHTTPProxy) recordSessionHeaders(reqHeader http.Header, respHeader http.Header) {
	sessionID := ""
	protoVer := ""
	if respHeader != nil {
		sessionID = strings.TrimSpace(respHeader.Get("Mcp-Session-Id"))
	}
	if sessionID == "" && reqHeader != nil {
		sessionID = strings.TrimSpace(reqHeader.Get("Mcp-Session-Id"))
	}
	if reqHeader != nil {
		protoVer = strings.TrimSpace(reqHeader.Get("MCP-Protocol-Version"))
	}
	if sessionID == "" && protoVer == "" {
		return
	}
	p.mu.Lock()
	if sessionID != "" {
		p.sessionID = sessionID
	}
	if protoVer != "" {
		p.protocolVersion = protoVer
	}
	p.mu.Unlock()
}

func (p *mcpUiHTTPProxy) applyUpstreamHeaders(dst http.Header, agentHeader http.Header) {
	if agentHeader != nil {
		for _, key := range []string{
			"Content-Type",
			"Accept",
			"Mcp-Session-Id",
			"MCP-Protocol-Version",
			"Mcp-Method",
			"Mcp-Name",
			"Last-Event-ID",
		} {
			if values := agentHeader.Values(key); len(values) > 0 {
				for _, v := range values {
					dst.Add(key, v)
				}
			}
		}
	}
	if agentHeader != nil {
		for k, v := range agentHeader {
			if strings.HasPrefix(http.CanonicalHeaderKey(k), "Mcp-Param-") {
				dst[k] = slices.Clone(v)
			}
		}
	}
	for _, h := range p.headers {
		if strings.TrimSpace(h.Name) == "" {
			continue
		}
		dst.Set(h.Name, h.Value)
	}
}

func copySafeResponseHeaders(dst http.Header, src http.Header, skipContentLength bool) {
	for k, vals := range src {
		canon := http.CanonicalHeaderKey(k)
		switch canon {
		case "Connection", "Keep-Alive", "Proxy-Authenticate", "Proxy-Authorization",
			"Te", "Trailers", "Transfer-Encoding", "Upgrade":
			continue
		case "Content-Length":
			if skipContentLength {
				continue
			}
		}
		for _, v := range vals {
			dst.Add(k, v)
		}
	}
}

func (p *mcpUiHTTPProxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	expectedPath := "/mcp/" + p.pathToken
	if len(r.URL.Path) != len(expectedPath) ||
		subtle.ConstantTimeCompare([]byte(r.URL.Path), []byte(expectedPath)) != 1 {
		http.NotFound(w, r)
		return
	}
	if !p.beginRequest() {
		http.Error(w, "MCP server is closed", http.StatusServiceUnavailable)
		return
	}
	defer p.endRequest()
	p.recordSessionHeaders(r.Header, nil)

	switch r.Method {
	case http.MethodPost:
		p.handlePost(w, r)
	case http.MethodGet, http.MethodDelete:
		p.handlePassthrough(w, r)
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func (p *mcpUiHTTPProxy) handlePost(w http.ResponseWriter, r *http.Request) {
	rawBody, err := io.ReadAll(io.LimitReader(r.Body, int64(mcpUiMaxProxyFrameBytes)+1))
	if err != nil {
		http.Error(w, "failed to read request body", http.StatusBadRequest)
		return
	}
	if len(rawBody) > mcpUiMaxProxyFrameBytes {
		http.Error(w, "request body exceeds limit", http.StatusRequestEntityTooLarge)
		return
	}

	forwardBody := rawBody
	var trackedIDs []string
	if len(bytes.TrimSpace(rawBody)) > 0 {
		if reply, blocked := p.interceptor.rejectAgentCalls(rawBody); blocked {
			if len(reply) == 0 {
				w.WriteHeader(http.StatusAccepted)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write(reply)
			return
		}
		forwardBody, trackedIDs = p.interceptor.processAgentToServer(rawBody)
	}

	upReq, err := http.NewRequestWithContext(r.Context(), http.MethodPost, p.upstreamURL, bytes.NewReader(forwardBody))
	if err != nil {
		p.interceptor.failPending(trackedIDs, "MCP server request failed")
		http.Error(w, "upstream request error", http.StatusBadGateway)
		return
	}
	p.applyUpstreamHeaders(upReq.Header, r.Header)
	if upReq.Header.Get("Content-Type") == "" {
		upReq.Header.Set("Content-Type", "application/json")
	}

	resp, err := p.client.Do(upReq)
	if err != nil {
		p.interceptor.failPending(trackedIDs, "MCP server unreachable")
		http.Error(w, "upstream request failed", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	p.recordSessionHeaders(r.Header, resp.Header)

	mediaType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	switch strings.ToLower(mediaType) {
	case "application/json":
		respBody, readErr := io.ReadAll(io.LimitReader(resp.Body, int64(mcpUiMaxProxyFrameBytes)+1))
		if readErr != nil || len(respBody) > mcpUiMaxProxyFrameBytes {
			p.interceptor.failPending(trackedIDs, "MCP server response exceeded limit")
			http.Error(w, "upstream response error", http.StatusBadGateway)
			return
		}
		if resp.StatusCode >= 400 {
			p.interceptor.failPending(trackedIDs, fmt.Sprintf("MCP server returned HTTP %d", resp.StatusCode))
		} else {
			respBody, _ = p.interceptor.processServerToAgent(respBody)
		}
		copySafeResponseHeaders(w.Header(), resp.Header, true)
		w.WriteHeader(resp.StatusCode)
		_, _ = w.Write(respBody)
	case "text/event-stream":
		copySafeResponseHeaders(w.Header(), resp.Header, true)
		w.WriteHeader(resp.StatusCode)
		if flusher, ok := w.(http.Flusher); ok {
			flusher.Flush()
		}
		p.relaySSEStream(w, resp.Body)
		if resp.StatusCode >= 400 {
			p.interceptor.failPending(trackedIDs, fmt.Sprintf("MCP server returned HTTP %d", resp.StatusCode))
		} else {
			p.interceptor.failPending(trackedIDs, "MCP server stream closed before tool result")
		}
	default:
		if resp.StatusCode >= 400 {
			p.interceptor.failPending(trackedIDs, fmt.Sprintf("MCP server returned HTTP %d", resp.StatusCode))
		}
		copySafeResponseHeaders(w.Header(), resp.Header, false)
		w.WriteHeader(resp.StatusCode)
		_, _ = io.Copy(w, io.LimitReader(resp.Body, int64(mcpUiMaxProxyFrameBytes)))
	}
}

func (p *mcpUiHTTPProxy) handlePassthrough(w http.ResponseWriter, r *http.Request) {
	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, p.upstreamURL, nil)
	if err != nil {
		http.Error(w, "upstream request error", http.StatusBadGateway)
		return
	}
	p.applyUpstreamHeaders(upReq.Header, r.Header)
	resp, err := p.client.Do(upReq)
	if err != nil {
		http.Error(w, "upstream request failed", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()
	p.recordSessionHeaders(r.Header, resp.Header)

	mediaType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if strings.EqualFold(mediaType, "text/event-stream") {
		copySafeResponseHeaders(w.Header(), resp.Header, true)
		w.WriteHeader(resp.StatusCode)
		if flusher, ok := w.(http.Flusher); ok {
			flusher.Flush()
		}
		p.relaySSEStream(w, resp.Body)
		return
	}
	copySafeResponseHeaders(w.Header(), resp.Header, false)
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, io.LimitReader(resp.Body, int64(mcpUiMaxProxyFrameBytes)))
}

type sseEventBuffer struct {
	rawLines     []string
	nonDataLines []string
	dataLines    []string
}

func (e *sseEventBuffer) empty() bool {
	return len(e.rawLines) == 0
}

func (e *sseEventBuffer) addLine(line string) {
	e.rawLines = append(e.rawLines, line)
	if rest, ok := strings.CutPrefix(line, "data:"); ok {
		if strings.HasPrefix(rest, " ") {
			rest = rest[1:]
		}
		e.dataLines = append(e.dataLines, rest)
		return
	}
	if line == "data" {
		e.dataLines = append(e.dataLines, "")
		return
	}
	e.nonDataLines = append(e.nonDataLines, line)
}

func (e *sseEventBuffer) payload() string {
	return strings.Join(e.dataLines, "\n")
}

func (e *sseEventBuffer) reset() {
	e.rawLines = e.rawLines[:0]
	e.nonDataLines = e.nonDataLines[:0]
	e.dataLines = e.dataLines[:0]
}

func readSSELine(reader *bufio.Reader, maxBytes int) (string, error) {
	var line []byte
	for {
		fragment, err := reader.ReadSlice('\n')
		if len(line)+len(fragment) > maxBytes {
			return "", errMcpUiResponseTooLarge
		}
		line = append(line, fragment...)
		if !errors.Is(err, bufio.ErrBufferFull) {
			line = bytes.TrimRight(line, "\r\n")
			return string(line), err
		}
	}
}

func (p *mcpUiHTTPProxy) relaySSEStream(w http.ResponseWriter, body io.Reader) {
	flusher, _ := w.(http.Flusher)
	reader := bufio.NewReader(body)
	var event sseEventBuffer

	flushEvent := func() error {
		if event.empty() {
			return nil
		}
		defer event.reset()
		if len(event.dataLines) > 0 {
			payload := strings.TrimSpace(event.payload())
			if len(payload) > 0 && (payload[0] == '{' || payload[0] == '[') {
				if rewritten, modified := p.interceptor.processServerToAgent(json.RawMessage(payload)); modified {
					for _, l := range event.nonDataLines {
						if _, err := io.WriteString(w, l+"\n"); err != nil {
							return err
						}
					}
					if _, err := io.WriteString(w, "data: "+string(rewritten)+"\n\n"); err != nil {
						return err
					}
					if flusher != nil {
						flusher.Flush()
					}
					return nil
				}
			}
		}
		for _, l := range event.rawLines {
			if _, err := io.WriteString(w, l+"\n"); err != nil {
				return err
			}
		}
		if _, err := io.WriteString(w, "\n"); err != nil {
			return err
		}
		if flusher != nil {
			flusher.Flush()
		}
		return nil
	}

	for {
		line, err := readSSELine(reader, mcpUiMaxProxyFrameBytes)
		if line == "" {
			if err == nil || !event.empty() {
				if writeErr := flushEvent(); writeErr != nil {
					return
				}
			}
		} else {
			event.addLine(line)
		}
		if err != nil {
			if !event.empty() {
				_ = flushEvent()
			}
			return
		}
	}
}

// beginRequest counts a request from the agent or an app view as open until
// endRequest. It reports false once closeIfIdle has closed the proxy.
func (p *mcpUiHTTPProxy) beginRequest() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.retired {
		return false
	}
	p.openRequests++
	p.lastRequest = time.Now().UnixNano()
	return true
}

func (p *mcpUiHTTPProxy) endRequest() {
	p.mu.Lock()
	p.openRequests--
	p.mu.Unlock()
}

// closeIfIdle closes the proxy and reports true unless a request is open.
func (p *mcpUiHTTPProxy) closeIfIdle() bool {
	p.mu.Lock()
	p.retired = p.openRequests == 0
	idle := p.retired
	p.mu.Unlock()
	if idle {
		p.close()
	}
	return idle
}

func (p *mcpUiHTTPProxy) callRPC(
	ctx context.Context,
	method string,
	params json.RawMessage,
	maxBytes int,
) (json.RawMessage, json.RawMessage, error) {
	if !p.beginRequest() {
		return nil, nil, errors.New("MCP HTTP proxy is closed")
	}
	defer p.endRequest()
	reqID := mcpUiBridgeRPCPrefix + strconv.FormatUint(p.rpcSeq.Add(1), 10)
	reqIDJSON, err := json.Marshal(reqID)
	if err != nil {
		return nil, nil, err
	}
	reqIDKey := acpRequestKey(reqIDJSON)
	modern := p.interceptor.modern.Load()
	if modern {
		params = p.interceptor.viewParams(params)
	}
	body, err := json.Marshal(struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      string          `json:"id"`
		Method  string          `json:"method"`
		Params  json.RawMessage `json:"params"`
	}{
		JSONRPC: "2.0",
		ID:      reqID,
		Method:  method,
		Params:  params,
	})
	if err != nil {
		return nil, nil, err
	}

	upReq, err := http.NewRequestWithContext(ctx, http.MethodPost, p.upstreamURL, bytes.NewReader(body))
	if err != nil {
		return nil, nil, err
	}
	upReq.Header.Set("Content-Type", "application/json")
	upReq.Header.Set("Accept", "application/json, text/event-stream")
	p.mu.RLock()
	sessionID := p.sessionID
	protoVer := p.protocolVersion
	p.mu.RUnlock()
	if modern {
		setMcpViewHeaders(upReq.Header, method, params)
	} else {
		if sessionID != "" {
			upReq.Header.Set("Mcp-Session-Id", sessionID)
		}
		if protoVer != "" {
			upReq.Header.Set("MCP-Protocol-Version", protoVer)
		}
	}
	for _, h := range p.headers {
		if strings.TrimSpace(h.Name) == "" {
			continue
		}
		upReq.Header.Set(h.Name, h.Value)
	}

	resp, err := p.client.Do(upReq)
	if err != nil {
		return nil, nil, err
	}
	defer resp.Body.Close()

	p.recordSessionHeaders(nil, resp.Header)
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, nil, fmt.Errorf("upstream HTTP status %d", resp.StatusCode)
	}

	wireCap := maxBytes + 64*1024
	mediaType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if strings.EqualFold(mediaType, "text/event-stream") {
		return readMcpRPCResponseFromSSE(resp.Body, reqIDKey, wireCap)
	}
	respBody, err := io.ReadAll(io.LimitReader(resp.Body, int64(wireCap)+1))
	if err != nil {
		return nil, nil, err
	}
	if len(respBody) > wireCap {
		return nil, nil, errMcpUiResponseTooLarge
	}
	return extractMcpRPCResponse(respBody, reqIDKey)
}

func readMcpRPCResponseFromSSE(
	body io.Reader,
	wantIDKey string,
	maxBytes int,
) (json.RawMessage, json.RawMessage, error) {
	reader := bufio.NewReader(body)
	var event sseEventBuffer
	totalBytes := 0
	for {
		line, err := readSSELine(reader, maxBytes)
		totalBytes += len(line) + 1
		if totalBytes > maxBytes {
			return nil, nil, errMcpUiResponseTooLarge
		}
		if line == "" {
			if len(event.dataLines) > 0 {
				payload := strings.TrimSpace(event.payload())
				if len(payload) > 0 {
					res, rawErr, extractErr := extractMcpRPCResponse([]byte(payload), wantIDKey)
					if extractErr == nil {
						return res, rawErr, nil
					}
				}
			}
			event.reset()
		} else {
			event.addLine(line)
		}
		if err != nil {
			if len(event.dataLines) > 0 {
				payload := strings.TrimSpace(event.payload())
				if len(payload) > 0 {
					res, rawErr, extractErr := extractMcpRPCResponse([]byte(payload), wantIDKey)
					if extractErr == nil {
						return res, rawErr, nil
					}
				}
			}
			if errors.Is(err, errMcpUiResponseTooLarge) {
				return nil, nil, errMcpUiResponseTooLarge
			}
			return nil, nil, errors.New("MCP SSE response ended without matching reply")
		}
	}
}

func extractMcpRPCResponse(
	raw []byte,
	wantIDKey string,
) (json.RawMessage, json.RawMessage, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, nil, errors.New("empty MCP response")
	}
	checkOne := func(item json.RawMessage) (json.RawMessage, json.RawMessage, bool) {
		env := parseAcpEnvelope(item)
		if len(env.ID) == 0 || len(env.Method) > 0 {
			return nil, nil, false
		}
		if acpRequestKey(env.ID) != wantIDKey {
			return nil, nil, false
		}
		if len(env.Error) > 0 {
			return nil, env.Error, true
		}
		return env.Result, nil, true
	}
	if trimmed[0] == '[' {
		var items []json.RawMessage
		if err := json.Unmarshal(trimmed, &items); err != nil {
			return nil, nil, err
		}
		for _, item := range items {
			if res, rawErr, ok := checkOne(item); ok {
				return res, rawErr, nil
			}
		}
		return nil, nil, errors.New("matching JSON-RPC response not found")
	}
	if res, rawErr, ok := checkOne(trimmed); ok {
		return res, rawErr, nil
	}
	return nil, nil, errors.New("matching JSON-RPC response not found")
}

// --- Stdio `monkeymux mcp-proxy` subcommand ---

func mcpProxyCommand(args []string) {
	fs := flag.NewFlagSet("mcp-proxy", flag.ExitOnError)
	socketPath := fs.String("socket", "", "ACP bridge socket path")
	token := fs.String("token", "", "MCP proxy auth token")
	_ = fs.Parse(args)
	if fs.NArg() != 0 || strings.TrimSpace(*socketPath) == "" || strings.TrimSpace(*token) == "" {
		os.Exit(2)
	}
	if err := runMcpStdioProxy(*socketPath, *token, os.Stdin, os.Stdout, os.Stderr, mcpProxyDrainTimeout); err != nil {
		os.Exit(1)
	}
}

func mergeProcessEnv(base []string, overrides []mcpUiNameValue) []string {
	if len(overrides) == 0 {
		return slices.Clone(base)
	}
	caseInsensitive := runtime.GOOS == "windows"
	normalizeKey := func(k string) string {
		if caseInsensitive {
			return strings.ToUpper(k)
		}
		return k
	}
	indexByKey := make(map[string]int, len(base)+len(overrides))
	out := make([]string, 0, len(base)+len(overrides))
	for _, entry := range base {
		key, _, hasEq := strings.Cut(entry, "=")
		if !hasEq {
			out = append(out, entry)
			continue
		}
		nk := normalizeKey(key)
		if idx, exists := indexByKey[nk]; exists {
			out[idx] = entry
			continue
		}
		indexByKey[nk] = len(out)
		out = append(out, entry)
	}
	for _, ov := range overrides {
		if ov.Name == "" || strings.ContainsRune(ov.Name, '=') || strings.ContainsRune(ov.Name, 0) || strings.ContainsRune(ov.Value, 0) {
			continue
		}
		entry := ov.Name + "=" + ov.Value
		nk := normalizeKey(ov.Name)
		if idx, exists := indexByKey[nk]; exists {
			out[idx] = entry
		} else {
			indexByKey[nk] = len(out)
			out = append(out, entry)
		}
	}
	return out
}

func runMcpStdioProxy(
	socketPath string,
	token string,
	agentIn io.Reader,
	agentOut io.Writer,
	childStderr io.Writer,
	drainTimeout time.Duration,
) error {
	conn, err := net.DialTimeout("unix", socketPath, mcpProxyDialTimeout)
	if err != nil {
		return err
	}
	defer conn.Close()

	if err := conn.SetDeadline(time.Now().Add(mcpProxyDialTimeout)); err != nil {
		return err
	}
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version:     acpBridgeProtocolVersion,
		Type:        mcpProxyHelloFrameType,
		ClientToken: token,
	}); err != nil {
		return err
	}
	bridgeReader := bufio.NewReader(conn)
	cfgFrame, err := readAcpWireFrame(bridgeReader)
	if err != nil {
		return err
	}
	if cfgFrame.Version != acpBridgeProtocolVersion || cfgFrame.Type != mcpProxyConfigFrameType {
		return errors.New("MCP proxy handshake rejected")
	}
	if err := conn.SetDeadline(time.Time{}); err != nil {
		return err
	}

	var cfg mcpProxyServerConfig
	if err := json.Unmarshal(cfgFrame.Data, &cfg); err != nil || strings.TrimSpace(cfg.Command) == "" {
		return errors.New("invalid MCP proxy configuration")
	}

	// #nosec G204 -- command/args come from the authenticated bridge configuration.
	cmd := exec.Command(cfg.Command, cfg.Args...) // nosemgrep
	setCommandProcessGroup(cmd)
	cmd.Env = mergeProcessEnv(os.Environ(), cfg.Env)
	childStdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	// Not StdoutPipe: Wait closes that one when the child exits, with its last
	// output possibly still unread.
	childStdout, childStdoutWriter, err := os.Pipe()
	if err != nil {
		_ = childStdin.Close()
		return err
	}
	defer childStdout.Close()
	cmd.Stdout = childStdoutWriter
	if childStderr != nil {
		cmd.Stderr = childStderr
	} else {
		cmd.Stderr = io.Discard
	}
	err = cmd.Start()
	_ = childStdoutWriter.Close()
	if err != nil {
		_ = childStdin.Close()
		return err
	}

	childStdoutDone := make(chan struct{})
	childOutput := &timedReader{Reader: childStdout}
	output := &mcpProxyOutput{pipe: childOutput}
	childDone := make(chan struct{})
	go func() {
		_ = cmd.Wait()
		close(childDone)
		// Separate reading the pipe from delivery after exit. A descendant
		// may keep writing, but a slow agent must not lose queued replies.
		drained := make(chan struct{})
		go func() {
			defer close(drained)
			output.drain()
		}()
		deadline := time.NewTimer(drainTimeout)
		defer deadline.Stop()
		idle := time.NewTicker(mcpProxyChildStopGrace)
		defer idle.Stop()
		for {
			select {
			case <-drained:
			case <-deadline.C:
			case <-idle.C:
				if childOutput.waited() < mcpProxyChildStopGrace {
					continue
				}
			}
			_ = childStdout.Close()
			return
		}
	}()

	var (
		bridgeWriteMu sync.Mutex
		childWriteMu  sync.Mutex
		agentWriteMu  sync.Mutex
		rpcMu         sync.Mutex
		bridgeRPCs    = map[string]string{} // internal JSON-RPC id key -> bridge rpcId
		rpcSeq        atomic.Uint64
	)

	sendBridgeFrame := func(msg acpWireMessage) {
		bridgeWriteMu.Lock()
		_ = writeAcpWireFrame(conn, msg)
		bridgeWriteMu.Unlock()
	}
	writeChildLine := func(data []byte) error {
		childWriteMu.Lock()
		defer childWriteMu.Unlock()
		if _, err := childStdin.Write(data); err != nil {
			return err
		}
		_, err := childStdin.Write([]byte{'\n'})
		return err
	}
	writeAgentLine := func(data []byte) error {
		agentWriteMu.Lock()
		defer agentWriteMu.Unlock()
		if _, err := agentOut.Write(data); err != nil {
			return err
		}
		_, err := agentOut.Write([]byte{'\n'})
		return err
	}

	tools := newMcpUiToolCache()
	tools.a2ui = cfg.A2UI
	interceptor := newMcpUiSessionInterceptor(
		cfg.ServerID,
		cfg.ServerName,
		tools,
		func(event mcpUiToolEventParams) {
			if payload, err := json.Marshal(event); err == nil {
				sendBridgeFrame(acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    mcpProxyEventFrameType,
					Data:    payload,
				})
			}
		},
		func(snapshot []mcpUiCachedTool, merge bool) {
			if payload, err := json.Marshal(mcpProxyToolsUpdate{
				Merge: merge,
				Tools: snapshot,
			}); err == nil {
				sendBridgeFrame(acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    mcpProxyToolsFrameType,
					Data:    payload,
				})
			}
		},
	)

	done := make(chan struct{})
	var closeOnce sync.Once
	shutdown := func() {
		closeOnce.Do(func() {
			close(done)
			_ = childStdin.Close()
			_ = conn.Close()
		})
	}

	signals := make(chan os.Signal, 2)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(signals)
	go func() {
		select {
		case <-signals:
			shutdown()
		case <-done:
		}
	}()

	bridgeDone := make(chan struct{})

	// 1. Agent stdin -> MCP child stdin.
	go func() {
		defer shutdown()
		reader := bufio.NewReader(agentIn)
		for {
			line, err := readBoundedProtocolLine(reader, mcpUiMaxProxyFrameBytes)
			if len(line) > 0 {
				if reply, blocked := interceptor.rejectAgentCalls(line); blocked {
					if len(reply) > 0 && writeAgentLine(reply) != nil {
						return
					}
					continue
				}
				forward, _ := interceptor.processAgentToServer(line)
				if writeErr := writeChildLine(forward); writeErr != nil {
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()

	// 2. MCP child stdout -> Agent stdout (and bridge RPC replies).
	go func() {
		defer close(childStdoutDone)
		defer shutdown()
		reader := bufio.NewReader(output)
		for {
			line, err := readBoundedProtocolLine(reader, mcpUiMaxProxyFrameBytes)
			if len(line) > 0 {
				if handled := tryRouteBridgeRPCResponse(line, &rpcMu, bridgeRPCs, sendBridgeFrame); !handled {
					forward, _ := interceptor.processServerToAgent(line)
					if writeErr := writeAgentLine(forward); writeErr != nil {
						return
					}
				}
			}
			if err != nil {
				return
			}
		}
	}()

	// 3. Bridge socket -> MCP child stdin (for resources/read and tools/call).
	go func() {
		defer close(bridgeDone)
		defer shutdown()
		for {
			msg, err := readAcpWireFrame(bridgeReader)
			if err != nil {
				return
			}
			if msg.Version != acpBridgeProtocolVersion {
				return
			}
			switch msg.Type {
			case mcpProxyShutdownFrameType:
				return
			case mcpProxyRPCRequestFrameType:
				var req mcpProxyRPCRequest
				if json.Unmarshal(msg.Data, &req) != nil || req.RPCID == "" || req.Method == "" {
					continue
				}
				if interceptor.modern.Load() {
					req.Params = interceptor.viewParams(req.Params)
				}
				internalID := mcpUiBridgeRPCPrefix + strconv.FormatUint(rpcSeq.Add(1), 10)
				internalIDJSON, _ := json.Marshal(internalID)
				idKey := acpRequestKey(internalIDJSON)
				rpcMu.Lock()
				bridgeRPCs[idKey] = req.RPCID
				rpcMu.Unlock()
				encoded, err := json.Marshal(struct {
					JSONRPC string          `json:"jsonrpc"`
					ID      string          `json:"id"`
					Method  string          `json:"method"`
					Params  json.RawMessage `json:"params"`
				}{
					JSONRPC: "2.0",
					ID:      internalID,
					Method:  req.Method,
					Params:  req.Params,
				})
				if err != nil {
					rpcMu.Lock()
					delete(bridgeRPCs, idKey)
					rpcMu.Unlock()
					continue
				}
				if writeErr := writeChildLine(encoded); writeErr != nil {
					rpcMu.Lock()
					delete(bridgeRPCs, idKey)
					rpcMu.Unlock()
					return
				}
			}
		}
	}()

	<-done

	// Wait briefly for the child MCP server to exit cleanly after stdin EOF,
	// then terminate its process group.
	timer := time.NewTimer(mcpProxyChildStopGrace)
	defer timer.Stop()
	select {
	case <-childDone:
	case <-timer.C:
		killCommandProcessGroup(cmd)
		<-childDone
	}

	// The agent gets the server's last output.
	<-childStdoutDone
	<-bridgeDone
	return nil
}

// mcpProxyOutput reads directly while the server runs, preserving normal
// backpressure. After Wait, a single producer takes over the pipe and buffers
// at most one frame's worth of trailing bytes, independent of agent writes.
type mcpProxyOutput struct {
	mu    sync.Mutex
	pipe  io.Reader
	ready *sync.Cond
	tail  bytes.Buffer
	err   error
}

func (r *mcpProxyOutput) Read(p []byte) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.ready == nil {
		return r.pipe.Read(p)
	}
	for r.tail.Len() == 0 && r.err == nil {
		r.ready.Wait()
	}
	if r.tail.Len() > 0 {
		return r.tail.Read(p)
	}
	return 0, r.err
}

func (r *mcpProxyOutput) drain() {
	r.mu.Lock()
	r.ready = sync.NewCond(&r.mu)
	r.mu.Unlock()
	source := io.LimitReader(r.pipe, mcpUiMaxProxyFrameBytes)
	buf := make([]byte, 32*1024)
	for {
		n, err := source.Read(buf)
		r.mu.Lock()
		r.tail.Write(buf[:n])
		r.err = err
		r.ready.Signal()
		r.mu.Unlock()
		if err != nil {
			return
		}
	}
}

// timedReader knows how long its current Read has been waiting for data.
type timedReader struct {
	io.Reader
	readSince atomic.Int64
}

func (r *timedReader) Read(p []byte) (int, error) {
	r.readSince.Store(time.Now().UnixNano())
	defer r.readSince.Store(0)
	return r.Reader.Read(p)
}

func (r *timedReader) waited() time.Duration {
	since := r.readSince.Load()
	if since == 0 {
		return 0
	}
	return time.Since(time.Unix(0, since))
}

func tryRouteBridgeRPCResponse(
	line []byte,
	rpcMu *sync.Mutex,
	bridgeRPCs map[string]string,
	sendBridgeFrame func(acpWireMessage),
) bool {
	env := parseAcpEnvelope(line)
	if len(env.ID) == 0 || len(env.Method) > 0 {
		return false
	}
	idKey := acpRequestKey(env.ID)
	rpcMu.Lock()
	rpcID, ok := bridgeRPCs[idKey]
	if ok {
		delete(bridgeRPCs, idKey)
	}
	rpcMu.Unlock()
	if !ok {
		return false
	}
	resp := mcpProxyRPCResponse{
		RPCID:  rpcID,
		Result: env.Result,
		Error:  env.Error,
	}
	if len(resp.Error) == 0 && len(resp.Result) > mcpUiMaxResourceReadBytes {
		resp.Result = nil
		resp.Error = json.RawMessage(`{"code":-32000,"message":"MCP response exceeded size limit"}`)
	}
	payload, err := json.Marshal(resp)
	if err != nil {
		return true
	}
	sendBridgeFrame(acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    mcpProxyRPCResponseFrameType,
		Data:    payload,
	})
	return true
}
