package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
)

const modernMcpMeta = `{
    "io.modelcontextprotocol/protocolVersion":"2026-07-28",
    "io.modelcontextprotocol/clientCapabilities":{
        "extensions":{"other.example/feature":{}, "io.modelcontextprotocol/ui":{"mimeTypes":["custom/type"], "extra":true}}
    },
    "traceparent":"agent-only"
}`

func TestMcpUiPerRequestCapabilities(t *testing.T) {
	for _, method := range []string{"server/discover", "tools/list", "tools/call", "resources/read"} {
		t.Run(method, func(t *testing.T) {
			s := newMcpUiSessionInterceptor("a", "server", newMcpUiToolCache(), nil, nil)
			req := json.RawMessage(`{"jsonrpc":"2.0","id":9007199254740993,"method":"` + method + `","params":{"name":"show","_meta":` + modernMcpMeta + `}}`)
			forwarded, _ := s.processAgentToServer(req)
			if !bytes.Contains(forwarded, []byte(`"id":9007199254740993`)) {
				t.Fatalf("lost request id: %s", forwarded)
			}
			var p struct {
				Meta struct {
					Trace string `json:"traceparent"`
					Caps  struct {
						Extensions map[string]struct {
							MimeTypes []string `json:"mimeTypes"`
							Extra     bool     `json:"extra"`
						} `json:"extensions"`
					} `json:"io.modelcontextprotocol/clientCapabilities"`
				} `json:"_meta"`
			}
			if err := json.Unmarshal(parseAcpEnvelope(forwarded).Params, &p); err != nil {
				t.Fatal(err)
			}
			ext := p.Meta.Caps.Extensions
			ui := ext[mcpUiExtensionID]
			if _, ok := ext["other.example/feature"]; !ok || !ui.Extra || p.Meta.Trace != "agent-only" || len(ext) != 2 ||
				!slices.Equal(ui.MimeTypes, []string{"custom/type", mcpUiHtmlMimeType}) {
				t.Errorf("incorrect capability merge: %s", forwarded)
			}
		})
	}
}

func TestMcpUiA2UIVisibility(t *testing.T) {
	cache := newMcpUiToolCache()
	list, _, _ := cache.updateFromToolsList(json.RawMessage(`{"tools":[
        {"name":"a2ui_action"},
        {"name":"a2ui_function_response","_meta":{"ui":{"visibility":["model","app"]}}},
        {"name":"a2ui_error","_meta":{"org.a2ui/ui":{"visibility":["app"]}}},
        {"name":"a2ui_call_function"},
        {"name":"on_select","_meta":{"org.a2ui/ui":{"visibility":["app"]}}},
        {"name":"agent","_meta":{"org.a2ui/ui":{"visibility":["model"]}}},
        {"name":"both","_meta":{"org.a2ui/ui":{"resourceUri":"a2ui://layout"},"ui":{"resourceUri":"ui://fallback"}}}
    ]}`), false)
	var visible struct{ Tools []struct{ Name string } }
	if err := json.Unmarshal(list, &visible); err != nil {
		t.Fatal(err)
	}
	if len(visible.Tools) != 2 || visible.Tools[0].Name != "agent" || visible.Tools[1].Name != "both" {
		t.Errorf("unexpected model tools: %s", list)
	}
	canAppCall := func(name string) bool {
		tool, ok := cache.lookup(name)
		return ok && tool.visibleToApp()
	}
	if canAppCall("agent") || !canAppCall("on_select") || !canAppCall("a2ui_error") {
		t.Error("wrong callback visibility")
	}
	if tool, _ := cache.lookup("both"); tool.ResourceURI != "ui://fallback" {
		t.Errorf("lost HTML fallback: %#v", tool)
	}
}

func TestMcpUiModernHTTP(t *testing.T) {
	var events []mcpUiToolEventParams
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Error(err)
			return
		}
		env := parseAcpEnvelope(body)
		var params struct {
			Name string
			URI  string
			Meta map[string]json.RawMessage `json:"_meta"`
		}
		if err := json.Unmarshal(env.Params, &params); err != nil {
			t.Error(err)
			return
		}
		var caps struct {
			Extensions map[string]struct{ MimeTypes []string }
		}
		if json.Unmarshal(params.Meta["io.modelcontextprotocol/clientCapabilities"], &caps) != nil ||
			!slices.Contains(caps.Extensions[mcpUiExtensionID].MimeTypes, mcpUiHtmlMimeType) ||
			string(params.Meta["io.modelcontextprotocol/protocolVersion"]) != `"2026-07-28"` {
			t.Errorf("missing MCP Apps request metadata: %s", body)
		}
		if _, ok := caps.Extensions["org.a2ui/ui"]; ok {
			t.Error("advertised a native renderer")
		}
		if r.Header.Get("Mcp-Method") != env.method || r.Header.Get("Mcp-Name") != params.Name+params.URI ||
			r.Header.Get("MCP-Protocol-Version") != "2026-07-28" {
			t.Errorf("missing routing headers: %v", r.Header)
		}
		if params.Name == "a2ui_action" || env.method == "resources/read" {
			if len(params.Meta) != 2 || len(caps.Extensions) != 1 || r.Header.Get("Mcp-Param-Region") != "" {
				t.Errorf("copied agent metadata into view request: %s", body)
			}
		} else if params.Name == "show" && r.Header.Get("Mcp-Param-Region") != "west" {
			t.Error("lost agent-supplied MCP parameter header")
		}
		result := json.RawMessage(`{"content":[]}`)
		switch env.method {
		case "tools/list":
			result = json.RawMessage(`{"tools":[{"name":"show","_meta":{"ui":{"resourceUri":"ui://card"}}},{"name":"a2ui_action","_meta":{"org.a2ui/ui":{"visibility":["app"]}}}]}`)
		case "tools/call":
			if params.Name == "show" {
				result = json.RawMessage(`{"content":[{"type":"text","text":"Summary"}],"_meta":{"org.a2ui/ui":{"messages":[{"version":"1.0","deleteSurface":{"surfaceId":"card"}}]}}}`)
			}
		case "resources/read":
			result = json.RawMessage(`{"contents":[{"uri":"ui://card","mimeType":"text/html;profile=mcp-app","text":"<html/>"}]}`)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(buildMcpUiJSONRPCResult(env.ID, result))
	}))
	defer upstream.Close()
	proxy, err := newMcpUiHTTPProxy("a", "server", upstream.URL, nil, "token", newMcpUiToolCache(), func(e mcpUiToolEventParams) { events = append(events, e) })
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.close()
	post := func(method, name string) acpEnvelope {
		body := `{"jsonrpc":"2.0","id":1,"method":"` + method + `","params":{"_meta":` + modernMcpMeta
		if name != "" {
			body += `,"name":"` + name + `"`
		}
		req := httptest.NewRequest(http.MethodPost, proxy.localURL(), bytes.NewBufferString(body+"}}"))
		req.Header.Set("MCP-Protocol-Version", "2026-07-28")
		req.Header.Set("Mcp-Method", method)
		if name != "" {
			req.Header.Set("Mcp-Name", name)
		}
		if name == "show" {
			req.Header.Set("Mcp-Param-Region", "west")
		}
		resp := httptest.NewRecorder()
		proxy.ServeHTTP(resp, req)
		return parseAcpEnvelope(resp.Body.Bytes())
	}
	if list := post("tools/list", ""); bytes.Contains(list.Result, []byte("a2ui_action")) {
		t.Error("exposed callback")
	}
	if call := post("tools/call", "show"); !bytes.Contains(call.Result, []byte("Summary")) {
		t.Error("missing text fallback")
	}
	if len(events) != 2 || !bytes.Contains(events[1].Result, []byte("org.a2ui/ui")) {
		t.Errorf("missing view result: %#v", events)
	}
	if call := post("tools/call", "a2ui_action"); len(call.Error) == 0 {
		t.Error("allowed agent to call A2UI callback")
	}
	for method, params := range map[string]string{"resources/read": `{"uri":"ui://card"}`, "tools/call": `{"name":"a2ui_action","arguments":{}}`} {
		if _, rpcErr, err := proxy.callRPC(t.Context(), method, json.RawMessage(params), 4096); err != nil || len(rpcErr) != 0 {
			t.Errorf("%s failed: %v %s", method, err, rpcErr)
		}
	}
}

func TestMcpUiNativeA2uiNegotiationAndResultSelection(t *testing.T) {
	for _, native := range []bool{false, true} {
		tools := newMcpUiToolCache()
		tools.a2ui = native
		var events []mcpUiToolEventParams
		s := newMcpUiSessionInterceptor("one", "builds", tools, func(e mcpUiToolEventParams) { events = append(events, e) }, nil)
		for _, request := range []string{
			`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}`,
			`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":` + modernMcpMeta + `}}`,
		} {
			forwarded, _ := s.processAgentToServer(json.RawMessage(request))
			if bytes.Contains(forwarded, []byte(a2uiExtensionID)) != native {
				t.Fatalf("native=%v: %s", native, forwarded)
			}
		}
		s.processServerToAgent(json.RawMessage(`{"jsonrpc":"2.0","id":2,"result":{"tools":[
          {"name":"report","_meta":{"org.a2ui/ui":{"resourceUri":"a2ui://report"},"ui":{"resourceUri":"ui://fallback"}}},
          {"name":"refresh","_meta":{"org.a2ui/ui":{"visibility":["app"]}}}
        ]}}`))
		if _, blocked := s.rejectAgentCalls(json.RawMessage(`{"id":1,"method":"tools/call","params":{"name":"refresh"}}`)); !blocked {
			t.Fatal("agent could invoke app-only tool")
		}
		if errReply, blocked := s.rejectAgentCalls(json.RawMessage(`[{"id":2,"method":"tools/list"},{"id":3,"method":"tools/call","params":{"name":"a2ui_error"}}]`)); !blocked || bytes.Count(errReply, []byte(`"error"`)) != 2 {
			t.Fatalf("bad batch rejection: %s", errReply)
		}
		for _, tc := range []struct{ name, result, want string }{
			{"report", `{"structuredContent":{"title":"Builds"}}`, "a2ui://report"},
			{"report", `{"_meta":{"org.a2ui/ui":{"resourceUri":["file:///x","a2ui://other"]}}}`, "a2ui://other"},
			{"report", `{"_meta":{"org.a2ui/ui":{"resourceUri":[]}}}`, "ui://fallback"},
			{"report", `{"_meta":{"org.a2ui/ui":{"resourceUri":"a2ui://other","mimeType":"text/html"}}}`, "ui://fallback"},
			{"dynamic", `{"_meta":{"org.a2ui/ui":{"messages":[{"version":"1.0","deleteSurface":{"surfaceId":"x"}}]},"other":"ok"}}`, ""},
			{"dynamic", `{"content":[{"type":"resource","resource":{"uri":"a2ui://inline","mimeType":"application/a2ui+json","text":"[]"}}]}`, ""},
		} {
			events = nil
			s.processAgentToServer(json.RawMessage(`{"id":3,"method":"tools/call","params":{"name":"` + tc.name + `","_meta":` + modernMcpMeta + `}}`))
			s.processServerToAgent(json.RawMessage(`{"id":3,"result":` + tc.result + `}`))
			if !native && tc.name == "dynamic" {
				if len(events) != 0 {
					t.Error("sent A2UI to legacy client")
				}
				continue
			}
			want := tc.want
			if !native {
				want = "ui://fallback"
			}
			if len(events) == 0 || events[len(events)-1].ResourceURI != want || events[len(events)-1].Phase != "result" {
				t.Errorf("native=%v result=%s wanted %q, got %#v", native, tc.result, want, events)
			}
		}
		view := s.viewParams(json.RawMessage(`{"name":"a2ui_action"}`))
		if bytes.Contains(view, []byte(a2uiExtensionID)) != native || bytes.Contains(view, []byte("traceparent")) {
			t.Fatalf("incorrect callback metadata: %s", view)
		}
	}
}

func TestMcpUiModernHeaderEncoding(t *testing.T) {
	for name, want := range map[string]string{"report": "report", "=?base64?literal?=": "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=", "Hello, 世界": "=?base64?SGVsbG8sIOS4lueVjA==?="} {
		if got := mcpHeaderValue(name); got != want {
			t.Errorf("header = %q, want %q", got, want)
		}
	}
}

func TestMcpUiA2uiDescriptorSurfaceTarget(t *testing.T) {
	tools := newMcpUiToolCache()
	tools.a2ui = true
	var events []mcpUiToolEventParams
	s := newMcpUiSessionInterceptor("one", "builds", tools, func(e mcpUiToolEventParams) { events = append(events, e) }, nil)
	s.processAgentToServer(json.RawMessage(`{"id":1,"method":"tools/list","params":{}}`))
	s.processServerToAgent(json.RawMessage(`{"id":1,"result":{"tools":[{"name":"build","_meta":{"org.a2ui/ui":{"resourceUri":"a2ui://report","structuredContentSurfaceId":"details"}}}]}}`))
	for _, tc := range []struct{ meta, want string }{
		{"", "details"},
		{`,"_meta":{"org.a2ui/ui":{"messages":[]},"vendor/key":true}`, "details"},
		{`,"_meta":{"org.a2ui/ui":{"structuredContentSurfaceId":"summary"}}`, "summary"},
	} {
		events = nil
		s.processAgentToServer(json.RawMessage(`{"id":2,"method":"tools/call","params":{"name":"build"}}`))
		reply := json.RawMessage(`{"id":2,"result":{"structuredContent":{"id":9007199254740993}` + tc.meta + `}}`)
		forwarded, _ := s.processServerToAgent(reply)
		if !bytes.Equal(reply, forwarded) || len(events) != 1 {
			t.Fatalf("agent result changed or event missing: %s", forwarded)
		}
		result := events[0].Result
		if !bytes.Contains(result, []byte(`"structuredContentSurfaceId":"`+tc.want+`"`)) || !bytes.Contains(result, []byte("9007199254740993")) {
			t.Errorf("expected target %q, got %s", tc.want, result)
		}
		if bytes.Contains(reply, []byte("vendor/key")) && !bytes.Contains(result, []byte("vendor/key")) {
			t.Error("lost other metadata")
		}
	}
}

func TestMcpUiHiddenNativeContentKeepsHTMLFallback(t *testing.T) {
	result := json.RawMessage(`{"content":[{"type":"resource","annotations":{"audience":["assistant"]},"resource":{"uri":"a2ui://hidden","mimeType":"application/a2ui+json","text":"[]"}}]}`)
	if _, native := a2uiResult(result, ""); native {
		t.Fatal("model-only resource displaced HTML fallback")
	}
}

func TestMcpUiCanonicalMimeControlsLegacyTemplate(t *testing.T) {
	for _, tc := range []struct{ mime, want string }{
		{`"text/html"`, ""},
		{`""`, ""},
		{`null`, ""},
		{`"application/a2ui+json; charset=utf-8"`, "a2ui://legacy"},
	} {
		meta := `{"org.a2ui/ui":{"mimeType":` + tc.mime + `},"ui":{"resourceUri":"a2ui://legacy"}}`
		tool, ok := parseMcpToolMetadata(json.RawMessage(`{"name":"test","_meta":` + meta + `}`))
		if !ok || tool.A2uiTemplate != tc.want {
			t.Errorf("descriptor MIME %s: got %q", tc.mime, tool.A2uiTemplate)
		}
		uri, active := a2uiResult(json.RawMessage(`{"_meta":`+meta+`}`), "")
		if uri != tc.want || active != (tc.want != "") {
			t.Errorf("result MIME %s: got %q, active=%v", tc.mime, uri, active)
		}
	}
}
