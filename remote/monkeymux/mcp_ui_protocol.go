package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"mime"
	"net/http"
	"slices"
	"strings"
)

const (
	mcpRequestVersion  = "2026-07-28"
	mcpVersionKey      = "io.modelcontextprotocol/protocolVersion"
	mcpCapabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
	a2uiExtensionID    = "org.a2ui/ui"
	a2uiMimeType       = "application/a2ui+json"
)

// Add only the renderer capabilities. In particular, never replay the agent's
// request metadata, trace IDs, or callback capabilities on a view's RPC.
func mcpViewCapabilities(caps map[string]any, a2ui bool) bool {
	extensions, ok := caps["extensions"].(map[string]any)
	if !ok {
		if caps["extensions"] != nil {
			return false
		}
		extensions = map[string]any{}
		caps["extensions"] = extensions
	}
	ui, ok := extensions[mcpUiExtensionID].(map[string]any)
	if !ok {
		if extensions[mcpUiExtensionID] != nil {
			return false
		}
		ui = map[string]any{}
		extensions[mcpUiExtensionID] = ui
	}
	mimes, ok := ui["mimeTypes"].([]any)
	if !ok && ui["mimeTypes"] != nil {
		return false
	}
	if !slices.Contains(mimes, any(mcpUiHtmlMimeType)) {
		ui["mimeTypes"] = append(mimes, mcpUiHtmlMimeType)
	}
	if a2ui && extensions[a2uiExtensionID] == nil {
		// Fixed-template support. Don't promise arbitrary negotiated catalogs.
		extensions[a2uiExtensionID] = map[string]any{}
	}
	return true
}

// MCP through 2025-11-25 negotiates once at initialize. Newer MCP carries
// version and capabilities on each request. Leave other dialects untouched.
func injectMcpViewCapabilities(raw json.RawMessage, initialize, a2ui bool) (json.RawMessage, bool) {
	var msg map[string]json.RawMessage
	if json.Unmarshal(raw, &msg) != nil || msg == nil {
		return raw, false
	}
	var method string
	if json.Unmarshal(msg["method"], &method) != nil || method == "" || (method == "initialize") != initialize {
		return raw, false
	}
	params := map[string]json.RawMessage{}
	if rawParams := msg["params"]; len(rawParams) > 0 && string(rawParams) != "null" {
		if json.Unmarshal(rawParams, &params) != nil || params == nil {
			return raw, false
		}
	}
	target, key := params, "capabilities"
	if !initialize {
		var meta map[string]json.RawMessage
		var version string
		if json.Unmarshal(params["_meta"], &meta) != nil || json.Unmarshal(meta[mcpVersionKey], &version) != nil || version != mcpRequestVersion {
			return raw, false
		}
		target, key = meta, mcpCapabilitiesKey
	}
	caps := map[string]any{}
	if source := target[key]; len(source) > 0 && string(source) != "null" {
		decoder := json.NewDecoder(bytes.NewReader(source))
		decoder.UseNumber()
		if decoder.Decode(&caps) != nil || caps == nil {
			return raw, false
		}
	}
	if !mcpViewCapabilities(caps, a2ui) {
		return raw, false
	}
	target[key], _ = json.Marshal(caps)
	if !initialize {
		params["_meta"], _ = json.Marshal(target)
	}
	msg["params"], _ = json.Marshal(params)
	data, err := json.Marshal(msg)
	if err != nil {
		return raw, false
	}
	return data, true
}

func (s *mcpUiSessionInterceptor) viewParams(params json.RawMessage) json.RawMessage {
	caps := map[string]any{}
	mcpViewCapabilities(caps, s.tools.a2ui)
	var fields map[string]json.RawMessage
	if json.Unmarshal(params, &fields) != nil || fields == nil {
		return params
	}
	fields["_meta"], _ = json.Marshal(map[string]any{mcpVersionKey: mcpRequestVersion, mcpCapabilitiesKey: caps})
	data, _ := json.Marshal(fields)
	return data
}

func mcpHeaderValue(name string) string {
	encode := strings.TrimSpace(name) != name || (strings.HasPrefix(name, "=?base64?") && strings.HasSuffix(name, "?="))
	for i := 0; i < len(name); i++ {
		if name[i] < 0x20 || name[i] > 0x7e {
			encode = true
			break
		}
	}
	if encode {
		return "=?base64?" + base64.StdEncoding.EncodeToString([]byte(name)) + "?="
	}
	return name
}

func setMcpViewHeaders(h http.Header, method string, params json.RawMessage) {
	h.Set("MCP-Protocol-Version", mcpRequestVersion)
	h.Set("Mcp-Method", method)
	var fields struct {
		Name string `json:"name"`
		URI  string `json:"uri"`
	}
	_ = json.Unmarshal(params, &fields)
	if method == "resources/read" {
		fields.Name = fields.URI
	}
	h.Set("Mcp-Name", mcpHeaderValue(fields.Name))
}

func a2uiReservedTool(name string) bool {
	switch name {
	case "a2ui_action", "a2ui_error", "a2ui_call_function", "a2ui_function_response":
		return true
	}
	return false
}

// Visibility also governs invocation. Reject a legacy batch as a unit before
// registering any pending IDs or emitting a tool event for a rejected call.
func (s *mcpUiSessionInterceptor) rejectAgentCalls(raw json.RawMessage) (json.RawMessage, bool) {
	type request struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	raw = bytes.TrimSpace(raw)
	batch := len(raw) > 0 && raw[0] == '['
	var requests []request
	if batch {
		if json.Unmarshal(raw, &requests) != nil {
			return nil, false
		}
	} else {
		var r request
		if json.Unmarshal(raw, &r) != nil {
			return nil, false
		}
		requests = []request{r}
	}
	for _, r := range requests {
		if r.Method != "tools/call" {
			continue
		}
		var p struct {
			Name string `json:"name"`
		}
		if json.Unmarshal(r.Params, &p) != nil {
			continue
		}
		tool, known := s.tools.lookup(p.Name)
		if !a2uiReservedTool(p.Name) && (!known || tool.visibleToModel()) {
			continue
		}
		var replies []json.RawMessage
		for _, call := range requests {
			if len(call.ID) == 0 || call.Method == "" {
				continue
			}
			replies = append(replies, buildMcpUiJSONRPCError(call.ID, mcpUiErrInvalidParams, "request includes a tool unavailable to the model"))
		}
		if len(replies) == 0 {
			return nil, true
		}
		if !batch {
			return replies[0], true
		}
		reply, _ := json.Marshal(replies)
		return reply, true
	}
	return nil, false
}

func validA2uiURI(uri string) bool {
	return strings.HasPrefix(uri, "a2ui://") && len(uri) > len("a2ui://") && len(uri) <= mcpUiMaxURILength && strings.IndexFunc(uri, func(r rune) bool { return r <= 0x20 || r == 0x7f }) < 0
}

type a2uiMeta struct {
	StructuredContentSurfaceID string          `json:"structuredContentSurfaceId"`
	ResourceURI                json.RawMessage `json:"resourceUri"`
	MimeType                   json.RawMessage `json:"mimeType"`
	Messages                   json.RawMessage `json:"messages"`
	Visibility                 json.RawMessage `json:"visibility"`
}

// An omitted type permits the legacy alias. An explicit invalid type
// rejects layout linkage on this metadata object, including that alias.
func (m a2uiMeta) acceptsTemplates() bool {
	if len(m.MimeType) == 0 {
		return true
	}
	var value string
	if json.Unmarshal(m.MimeType, &value) != nil {
		return false
	}
	mt, _, err := mime.ParseMediaType(value)
	return err == nil && mt == a2uiMimeType
}

func (m a2uiMeta) template() string {
	if !m.acceptsTemplates() {
		return ""
	}
	var uri string
	if json.Unmarshal(m.ResourceURI, &uri) == nil && validA2uiURI(uri) {
		return uri
	}
	var uris []string
	if json.Unmarshal(m.ResourceURI, &uris) == nil {
		for _, u := range uris {
			if validA2uiURI(u) {
				return u
			}
		}
	}
	return ""
}

// Fill the descriptor default on the view's copy only. A result may choose
// a different surface, and unrelated metadata and numeric IDs must survive.
func withA2uiSurfaceTarget(result json.RawMessage, target string) json.RawMessage {
	if target == "" {
		return result
	}
	var body map[string]json.RawMessage
	if json.Unmarshal(result, &body) != nil || len(body["structuredContent"]) == 0 {
		return result
	}
	meta := map[string]json.RawMessage{}
	if raw := body["_meta"]; len(raw) > 0 && (json.Unmarshal(raw, &meta) != nil || meta == nil) {
		return result
	}
	ui := map[string]json.RawMessage{}
	if raw := meta[a2uiExtensionID]; len(raw) > 0 && (json.Unmarshal(raw, &ui) != nil || ui == nil) {
		return result
	}
	if _, ok := ui["structuredContentSurfaceId"]; ok {
		return result
	}
	ui["structuredContentSurfaceId"], _ = json.Marshal(target)
	meta[a2uiExtensionID], _ = json.Marshal(ui)
	body["_meta"], _ = json.Marshal(meta)
	data, err := json.Marshal(body)
	if err != nil {
		return result
	}
	return data
}

type a2uiAnnotations struct {
	Audience []string `json:"audience"`
}

func (a a2uiAnnotations) userVisible() bool {
	return len(a.Audience) == 0 || slices.Contains(a.Audience, "user")
}

// A per-call template replaces the descriptor. An explicit empty list
// suppresses the native view, allowing a dual-mode tool's HTML fallback.
func a2uiResult(result json.RawMessage, template string) (string, bool) {
	var body struct {
		Meta       map[string]json.RawMessage `json:"_meta"`
		IsError    bool                       `json:"isError"`
		ResultType string                     `json:"resultType"`
		Content    []struct {
			Type        string          `json:"type"`
			Annotations a2uiAnnotations `json:"annotations"`
			Resource    struct {
				Annotations a2uiAnnotations `json:"annotations"`
				URI         string          `json:"uri"`
				MimeType    string          `json:"mimeType"`
			} `json:"resource"`
		} `json:"content"`
	}
	if json.Unmarshal(result, &body) != nil || body.IsError || (body.ResultType != "" && body.ResultType != "complete") {
		return "", false
	}
	var meta, legacyMeta a2uiMeta
	_ = json.Unmarshal(body.Meta[a2uiExtensionID], &meta)
	_ = json.Unmarshal(body.Meta["ui"], &legacyMeta)
	if len(meta.ResourceURI) > 0 {
		uri := meta.template()
		return uri, uri != ""
	}
	if legacy := legacyMeta.template(); meta.acceptsTemplates() && legacy != "" {
		template = legacy
	}
	if template != "" {
		return template, true
	}
	if len(meta.Messages) > 0 && meta.Messages[0] == '[' {
		return "", true
	}
	for _, item := range body.Content {
		if item.Type == "resource" && validA2uiURI(item.Resource.URI) && item.Annotations.userVisible() && item.Resource.Annotations.userVisible() {
			if mt, _, err := mime.ParseMediaType(item.Resource.MimeType); err == nil && mt == a2uiMimeType {
				return "", true
			}
		}
	}
	return "", false
}
