package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const nativeTitleTestSessionID = "5f0c7d1e-2b3a-4c8d-9e6f-0a1b2c3d4e5f"

func TestClaudeSessionTitleScanFollowsClaudesTitlePrecedence(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	project := filepath.Join(home, ".claude", "projects", "-work-repo")
	if err := os.MkdirAll(project, 0o700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(project, nativeTitleTestSessionID+".jsonl")
	var scan claudeSessionTitleScan
	now := time.Now()
	if got := scan.title(home, nativeTitleTestSessionID, now); got != "" {
		t.Fatalf("title before the file exists = %q", got)
	}

	appendPiTitleTestRecords(t, path,
		`{"type":"user","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>ignored</local-command-caveat>"}}`+"\n",
		`{"type":"user","message":{"role":"user","content":"/model sonnet"}}`+"\n",
		`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Fix the   flaky\nbuild"}]}}`+"\n",
		`{"type":"user","message":{"role":"user","content":"Second ask"}}`+"\n",
	)
	// The file is found once, then followed without another directory search.
	now = now.Add(nativeAgentSessionLookupInterval)
	if got := scan.title(home, nativeTitleTestSessionID, now); got != "Fix the flaky build" {
		t.Fatalf("first prompt title = %q", got)
	}
	appendPiTitleTestRecords(t, path, `{"type":"last-prompt","lastPrompt":"Second ask","sessionId":"x"}`+"\n")
	if got := scan.title(home, nativeTitleTestSessionID, now); got != "Second ask" {
		t.Fatalf("last prompt title = %q", got)
	}
	appendPiTitleTestRecords(t, path, `{"type":"ai-title","aiTitle":"Fixing the flaky build","sessionId":"x"}`+"\n")
	if got := scan.title(home, nativeTitleTestSessionID, now); got != "Fixing the flaky build" {
		t.Fatalf("generated title = %q", got)
	}
	// A record still being written is read once its newline lands.
	appendPiTitleTestRecords(t, path, `{"type":"custom-title","customTitle":"Build`)
	if got := scan.title(home, nativeTitleTestSessionID, now); got != "Fixing the flaky build" {
		t.Fatalf("title with a partial record = %q", got)
	}
	appendPiTitleTestRecords(t, path, ` fix","sessionId":"x"}`+"\n",
		`{"type":"ai-title","aiTitle":"A later generated title","sessionId":"x"}`+"\n")
	if got := scan.title(home, nativeTitleTestSessionID, now); got != "Build fix" {
		t.Fatalf("renamed title = %q", got)
	}

	// A rewritten (shorter) file is read again from the start.
	if err := os.WriteFile(path, []byte(`{"type":"user","message":{"role":"user","content":"Fresh start"}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := scan.title(home, nativeTitleTestSessionID, now); got != "Fresh start" {
		t.Fatalf("title after a rewrite = %q", got)
	}
	if got := claudeSessionFile(home, "../escape"); got != "" {
		t.Fatalf("unsafe session id path = %q", got)
	}
}

func TestCodexSessionTitleScanPrefersTheThreadName(t *testing.T) {
	t.Parallel()
	codexHome := t.TempDir()
	day := filepath.Join(codexHome, "sessions", "2026", "10", "01")
	older := filepath.Join(codexHome, "sessions", "2026", "09", "30")
	for _, directory := range []string{day, older} {
		if err := os.MkdirAll(directory, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	appendPiTitleTestRecords(t, filepath.Join(older, "rollout-2026-09-30T08-00-00-other.jsonl"),
		`{"type":"event_msg","payload":{"type":"user_message","message":"Wrong session"}}`+"\n")
	rollout := filepath.Join(day, "rollout-2026-10-01T09-00-00-"+nativeTitleTestSessionID+".jsonl")
	var scan codexSessionTitleScan
	now := time.Now()
	if got := scan.title(codexHome, nativeTitleTestSessionID, now); got != "" {
		t.Fatalf("title before the first turn = %q", got)
	}

	// Codex writes the rollout on the first turn; the miss is retried.
	appendPiTitleTestRecords(t, rollout,
		`{"type":"session_meta","payload":{"id":"`+nativeTitleTestSessionID+`"}}`+"\n",
		`{"type":"event_msg","payload":{"type":"user_message","message":"Add a retry to the uploader"}}`+"\n",
		`{"type":"event_msg","payload":{"type":"user_message","message":"Then run the tests"}}`+"\n",
	)
	now = now.Add(nativeAgentSessionLookupInterval)
	if got := scan.title(codexHome, nativeTitleTestSessionID, now); got != "Add a retry to the uploader" {
		t.Fatalf("first message title = %q", got)
	}

	index := filepath.Join(codexHome, "session_index.jsonl")
	appendPiTitleTestRecords(t, index,
		`{"id":"other","thread_name":"Not this one","updated_at":"2026-10-01T09:00:00Z"}`+"\n",
		`{"id":"`+nativeTitleTestSessionID+`","thread_name":"Uploader retries","updated_at":"2026-10-01T09:01:00Z"}`+"\n",
	)
	if got := scan.title(codexHome, nativeTitleTestSessionID, now); got != "Uploader retries" {
		t.Fatalf("thread name title = %q", got)
	}
	appendPiTitleTestRecords(t, index,
		`{"id":"`+nativeTitleTestSessionID+`","thread_name":"Uploader backoff","updated_at":"2026-10-01T09:02:00Z"}`+"\n")
	if got := scan.title(codexHome, nativeTitleTestSessionID, now); got != "Uploader backoff" {
		t.Fatalf("renamed thread title = %q", got)
	}
}

func TestCodexSessionTitleScanSkipsInjectedContext(t *testing.T) {
	t.Parallel()
	codexHome := t.TempDir()
	day := filepath.Join(codexHome, "sessions", "2026", "10", "01")
	if err := os.MkdirAll(day, 0o700); err != nil {
		t.Fatal(err)
	}
	// Codex 0.160 logs prompts only as response items, after the AGENTS.md
	// and environment context it sends as user messages.
	appendPiTitleTestRecords(t, filepath.Join(day, "rollout-2026-10-01T09-00-00-"+nativeTitleTestSessionID+".jsonl"),
		`{"type":"session_meta","payload":{"id":"`+nativeTitleTestSessionID+`","originator":"monkeyssh"}}`+"\n",
		`{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"Developer text"}]}}`+"\n",
		`{"type":"response_item","payload":{"type":"message","role":"user","content":[`+
			`{"type":"input_text","text":"# AGENTS.md instructions for /work"},`+
			`{"type":"input_text","text":"<environment_context>\\n<cwd>/work</cwd>"}]}}`+"\n",
		`{"type":"response_item","payload":{"type":"message","role":"user","content":[`+
			`{"type":"input_text","text":"<image name=[Image #1]>"},`+
			`{"type":"input_image","image_url":"data:"},`+
			`{"type":"input_text","text":"</image>"},`+
			`{"type":"input_text","text":"  <div> breaks the layout  "}]}}`+"\n",
		`{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Second prompt"}]}}`+"\n",
	)
	var scan codexSessionTitleScan
	// A prompt that starts with markup is still the user's.
	if got := scan.title(codexHome, nativeTitleTestSessionID, time.Now()); got != "<div> breaks the layout" {
		t.Fatalf("first prompt title = %q", got)
	}
}

func TestCodexHomeDirectoryHonorsCodexHome(t *testing.T) {
	t.Setenv("CODEX_HOME", "")
	if got := codexHomeDirectory("/home/me"); got != filepath.Join("/home/me", ".codex") {
		t.Fatalf("default codex home = %q", got)
	}
	t.Setenv("CODEX_HOME", "/srv/codex")
	if got := codexHomeDirectory("/home/me"); got != "/srv/codex" {
		t.Fatalf("configured codex home = %q", got)
	}
}

func TestCopilotWorkspaceTitleReadsTheSessionName(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	directory := filepath.Join(home, ".copilot", "session-state", nativeTitleTestSessionID)
	if err := os.MkdirAll(directory, 0o700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(directory, "workspace.yaml")
	var state copilotWorkspaceTitle
	if got := state.title(home, nativeTitleTestSessionID); got != "" {
		t.Fatalf("title before the workspace exists = %q", got)
	}
	if err := os.WriteFile(path, []byte("id: x\nsummary_count: 0\nname: \"Tidy the \\\"README\\\"\"\nuser_named: false\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := state.title(home, nativeTitleTestSessionID); got != `Tidy the "README"` {
		t.Fatalf("workspace name title = %q", got)
	}
	// Copilot rewrites the file in place when the session is renamed.
	if err := os.WriteFile(path, []byte("id: x\nname: 'Release notes'\nuser_named: true\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	later := time.Now().Add(time.Minute)
	if err := os.Chtimes(path, later, later); err != nil {
		t.Fatal(err)
	}
	if got := state.title(home, nativeTitleTestSessionID); got != "Release notes" {
		t.Fatalf("renamed workspace title = %q", got)
	}
	if got := state.title(home, "../escape"); got != "" {
		t.Fatalf("unsafe session id title = %q", got)
	}
}

func TestNativeAgentToolForProviderMapsBuiltinIDs(t *testing.T) {
	t.Parallel()
	for providerID, want := range map[string]string{
		"builtin:claude-agent-acp": "claude",
		"builtin:codex-acp":        "codex",
		"builtin:copilot-cli":      "copilot",
		"builtin:pi-acp":           "pi",
		"custom:my-agent":          "",
		"":                         "",
	} {
		if got := nativeAgentToolForProvider(providerID); got != want {
			t.Errorf("nativeAgentToolForProvider(%q) = %q, want %q", providerID, got, want)
		}
	}
}

func TestQuietTitleRefreshTitlesNativeClaudeCodexAndCopilotWindows(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("CODEX_HOME", "")
	claudeSession := "11111111-1111-4111-8111-111111111111"
	codexSession := "22222222-2222-4222-8222-222222222222"
	copilotSession := "33333333-3333-4333-8333-333333333333"
	claudeProject := filepath.Join(home, ".claude", "projects", "-work")
	codexDay := filepath.Join(home, ".codex", "sessions", "2026", "10", "01")
	copilotState := filepath.Join(home, ".copilot", "session-state", copilotSession)
	for _, directory := range []string{claudeProject, codexDay, copilotState} {
		if err := os.MkdirAll(directory, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	appendPiTitleTestRecords(t, filepath.Join(claudeProject, claudeSession+".jsonl"),
		`{"type":"ai-title","aiTitle":"Claude native title","sessionId":"x"}`+"\n")
	appendPiTitleTestRecords(t, filepath.Join(home, ".codex", "session_index.jsonl"),
		`{"id":"`+codexSession+`","thread_name":"Codex native title"}`+"\n")
	if err := os.WriteFile(filepath.Join(copilotState, "workspace.yaml"), []byte("name: Copilot native title\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	sessions := map[string]string{
		"11111111111111111111111111111111": claudeSession,
		"22222222222222222222222222222222": codexSession,
		"33333333333333333333333333333333": copilotSession,
	}
	stubPiTitleBridgeStatus(t, func(id string) (acpBridgeInfo, error) {
		sessionID, ok := sessions[id]
		if !ok {
			return acpBridgeInfo{}, errors.New("unknown bridge")
		}
		return acpBridgeInfo{ID: id, SessionID: sessionID, Cwd: "/work"}, nil
	})
	newNativeWindow := func(id, name, bridgeID, providerID string) *muxWindow {
		return &muxWindow{
			id:                  id,
			name:                name,
			command:             "monkeymux acp wait " + bridgeID,
			nativeAcpBridgeID:   bridgeID,
			nativeAcpProviderID: providerID,
		}
	}
	// Native windows carry the provider's display label, which the command
	// name detection does not recognize for Claude Agent or Copilot CLI.
	claude := newNativeWindow("@1", "Claude Agent", "11111111111111111111111111111111", "builtin:claude-agent-acp")
	codex := newNativeWindow("@2", "Codex", "22222222222222222222222222222222", "builtin:codex-acp")
	copilot := newNativeWindow("@3", "Copilot CLI", "33333333333333333333333333333333", "builtin:copilot-cli")
	server, control := newPiTitleTestServer(claude)
	server.windows = []*muxWindow{claude, codex, copilot}

	server.refreshQuietAgentSessionTitles()
	for _, want := range []string{"Claude native title", "Codex native title", "Copilot native title"} {
		if !strings.Contains(control.String(), `"agentSessionTitle":"`+want+`"`) {
			t.Fatalf("%q was not broadcast: %s", want, control.String())
		}
	}

	// A terminal window of the same agent is left to its own title sources.
	terminal := &muxWindow{id: "@4", name: "claude", foregroundCommand: "claude", agentTool: "claude", agentToolConfirmed: true}
	if got := terminal.readAgentSessionTitle("claude", "", "", "", time.Now()); got != "" {
		t.Fatalf("terminal window title = %q, want empty", got)
	}
}

func TestNativeAgentSessionTitleFollowsTheBridgeToAnotherSession(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	project := filepath.Join(home, ".claude", "projects", "-work")
	if err := os.MkdirAll(project, 0o700); err != nil {
		t.Fatal(err)
	}
	first := "44444444-4444-4444-8444-444444444444"
	second := "55555555-5555-4555-8555-555555555555"
	appendPiTitleTestRecords(t, filepath.Join(project, first+".jsonl"),
		`{"type":"custom-title","customTitle":"First session"}`+"\n")
	appendPiTitleTestRecords(t, filepath.Join(project, second+".jsonl"),
		`{"type":"user","message":{"role":"user","content":"Second session"}}`+"\n")
	bridgeID := "66666666666666666666666666666666"
	hosted := first
	stubPiTitleBridgeStatus(t, func(id string) (acpBridgeInfo, error) {
		return acpBridgeInfo{ID: id, SessionID: hosted}, nil
	})
	var lookup nativeAgentSessionTitle
	now := time.Now()
	if got := lookup.title("claude", bridgeID, now); got != "First session" {
		t.Fatalf("first session title = %q", got)
	}
	// The bridge is asked again only after the lookup interval.
	hosted = second
	if got := lookup.title("claude", bridgeID, now.Add(time.Second)); got != "First session" {
		t.Fatalf("title within the lookup interval = %q", got)
	}
	if got := lookup.title("claude", bridgeID, now.Add(nativeAgentSessionLookupInterval)); got != "Second session" {
		t.Fatalf("loaded session title = %q", got)
	}
	hosted = "../escape"
	if got := lookup.title("claude", bridgeID, now.Add(2*nativeAgentSessionLookupInterval)); got != "" {
		t.Fatalf("unsafe session id title = %q", got)
	}
	if got := lookup.title("opencode", bridgeID, now); got != "" {
		t.Fatalf("agent without a file-backed title = %q", got)
	}
	if got := lookup.title("claude", "not-a-bridge", now); got != "" {
		t.Fatalf("invalid bridge title = %q", got)
	}
}

func TestAntigravityConversationTitlePrefersAnnotationOverFirstPrompt(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	root := filepath.Join(home, ".gemini", "antigravity-cli")
	if err := os.MkdirAll(filepath.Join(root, "annotations"), 0o700); err != nil {
		t.Fatal(err)
	}
	session := "44444444-4444-4444-8444-444444444444"
	other := "55555555-5555-4555-8555-555555555555"
	appendPiTitleTestRecords(t, filepath.Join(root, "history.jsonl"),
		`{"display":"Other work","conversationId":"`+other+`"}`+"\n"+
			`{"display":"/model","conversationId":"`+session+`"}`+"\n"+
			`{"display":"Fix the flaky   CI job","conversationId":"`+session+`"}`+"\n"+
			`{"display":"Continue","conversationId":"`+session+`"}`+"\n")
	var state antigravityConversationTitle
	if got := state.title(home, session); got != "Fix the flaky CI job" {
		t.Fatalf("untitled conversation = %q, want its first prompt", got)
	}

	annotation := filepath.Join(root, "annotations", session+".pbtxt")
	if err := os.WriteFile(annotation, []byte(`title:"Stabilize \"CI\""  plan_execute:true`), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := state.title(home, session); got != `Stabilize "CI"` {
		t.Fatalf("annotated conversation = %q", got)
	}
	appendPiTitleTestRecords(t, filepath.Join(root, "history.jsonl"),
		`{"display":"do both","conversationId":"`+session+`"}`+"\n")
	if got := state.title(home, session); got != `Stabilize "CI"` {
		t.Fatalf("a later prompt changed the title to %q", got)
	}

	// agy rewrites the annotation in place when the conversation is renamed.
	if err := os.WriteFile(annotation, []byte(`title:"Renamed"`), 0o600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(time.Minute)
	if err := os.Chtimes(annotation, future, future); err != nil {
		t.Fatal(err)
	}
	if got := state.title(home, session); got != "Renamed" {
		t.Fatalf("renamed conversation = %q", got)
	}
	if got := state.title(home, "../escape"); got != "" {
		t.Fatalf("unsafe session id title = %q", got)
	}
}

func TestQuietTitleRefreshTitlesTerminalAndNativeAntigravityWindows(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	annotations := filepath.Join(home, ".gemini", "antigravity-cli", "annotations")
	if err := os.MkdirAll(annotations, 0o700); err != nil {
		t.Fatal(err)
	}
	terminalSession := "66666666-6666-4666-8666-666666666666"
	nativeSession := "77777777-7777-4777-8777-777777777777"
	for session, title := range map[string]string{
		terminalSession: "Terminal agy title",
		nativeSession:   "Native agy title",
	} {
		if err := os.WriteFile(filepath.Join(annotations, session+".pbtxt"), []byte(`title:"`+title+`"`), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	stubPiTitleBridgeStatus(t, func(id string) (acpBridgeInfo, error) {
		if id != "77777777777777777777777777777777" {
			return acpBridgeInfo{}, errors.New("unknown bridge")
		}
		return acpBridgeInfo{ID: id, SessionID: nativeSession, Cwd: "/work"}, nil
	})
	terminal := &muxWindow{
		id: "@1", name: "agy", foregroundCommand: "agy",
		agentTool: "antigravity", agentToolConfirmed: true,
		agentSessionID: terminalSession, agentSessionIdentityExact: true,
	}
	native := &muxWindow{
		id: "@2", name: "Antigravity", command: "monkeymux acp wait 77777777777777777777777777777777",
		nativeAcpBridgeID: "77777777777777777777777777777777", nativeAcpProviderID: "builtin:antigravity-acp",
	}
	server, control := newPiTitleTestServer(terminal)
	server.windows = []*muxWindow{terminal, native}

	server.refreshQuietAgentSessionTitles()
	for _, want := range []string{"Terminal agy title", "Native agy title"} {
		if !strings.Contains(control.String(), `"agentSessionTitle":"`+want+`"`) {
			t.Fatalf("%q was not broadcast: %s", want, control.String())
		}
	}
}

func TestQuietTitleRefreshUsesBridgeSessionTitleForCustomAndBuiltinAgents(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	customBridge := "88888888888888888888888888888888"
	openCodeBridge := "99999999999999999999999999999999"
	titles := map[string]string{
		customBridge:   "Fix UI Alignment And Reconnect State",
		openCodeBridge: "OpenCode ACP Title",
	}
	stubPiTitleBridgeStatus(t, func(id string) (acpBridgeInfo, error) {
		title, ok := titles[id]
		if !ok {
			return acpBridgeInfo{}, errors.New("unknown bridge")
		}
		return acpBridgeInfo{ID: id, SessionID: "sess:" + id[:4], SessionTitle: title, Cwd: "/work"}, nil
	})
	custom := &muxWindow{
		id:                  "@1",
		name:                "Any agent",
		command:             "monkeymux acp wait " + customBridge,
		nativeAcpBridgeID:   customBridge,
		nativeAcpProviderID: "any-agent",
	}
	openCode := &muxWindow{
		id:                  "@2",
		name:                "OpenCode",
		command:             "monkeymux acp wait " + openCodeBridge,
		nativeAcpBridgeID:   openCodeBridge,
		nativeAcpProviderID: "builtin:opencode",
	}
	server, control := newPiTitleTestServer(custom)
	server.windows = []*muxWindow{custom, openCode}

	server.refreshQuietAgentSessionTitles()
	for _, want := range []string{"Fix UI Alignment And Reconnect State", "OpenCode ACP Title"} {
		if !strings.Contains(control.String(), `"agentSessionTitle":"`+want+`"`) {
			t.Fatalf("%q was not broadcast: %s", want, control.String())
		}
	}
}

func TestNativeAgentSessionTitlePrefersBridgeTitleAndFallsBackToFile(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	project := filepath.Join(home, ".claude", "projects", "-work")
	if err := os.MkdirAll(project, 0o700); err != nil {
		t.Fatal(err)
	}
	sessionID := "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
	appendPiTitleTestRecords(t, filepath.Join(project, sessionID+".jsonl"),
		`{"type":"custom-title","customTitle":"File-backed Claude title"}`+"\n")
	bridgeID := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	bridgeTitle := "Bridge-reported title"
	stubPiTitleBridgeStatus(t, func(id string) (acpBridgeInfo, error) {
		return acpBridgeInfo{ID: id, SessionID: sessionID, SessionTitle: bridgeTitle}, nil
	})

	var lookup nativeAgentSessionTitle
	now := time.Now()
	if got := lookup.title("claude", bridgeID, now); got != "Bridge-reported title" {
		t.Fatalf("title with bridge title = %q, want bridge title", got)
	}
	// When the bridge clears its title, the file-backed reader still supplies one.
	bridgeTitle = ""
	if got := lookup.title("claude", bridgeID, now.Add(nativeAgentSessionLookupInterval)); got != "File-backed Claude title" {
		t.Fatalf("title after clearing bridge title = %q, want file title", got)
	}
}

func TestNativeAgentSessionTitleFallsBackToAnyAgentStore(t *testing.T) {
	stateHome := t.TempDir()
	t.Setenv("XDG_STATE_HOME", stateHome)
	store, err := newAnyStore(filepath.Join(stateHome, "monkeyssh", "any-agent"))
	if err != nil {
		t.Fatal(err)
	}
	uuidSessionID := "22222222-2222-4222-8222-222222222222"
	adoptedSessionID := "claude~5f0c7d1e-2b3a-4c8d-9e6f-0a1b2c3d4e5f"
	store.saveMeta(uuidSessionID, anySessionMeta{
		Cwd:       "/work/MonkeySSH",
		Title:     "Stored Any Agent UUID Title",
		UpdatedAt: time.Now().UTC(),
	})
	store.saveMeta(adoptedSessionID, anySessionMeta{
		Cwd:       "/work/MonkeySSH",
		Title:     "Stored Adopted Any Agent Title",
		UpdatedAt: time.Now().UTC(),
	})

	uuidBridge := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	adoptedBridge := "cccccccccccccccccccccccccccccccc"
	stubPiTitleBridgeStatus(t, func(id string) (acpBridgeInfo, error) {
		switch id {
		case uuidBridge:
			return acpBridgeInfo{ID: id, SessionID: uuidSessionID, Cwd: "/work/MonkeySSH"}, nil
		case adoptedBridge:
			return acpBridgeInfo{ID: id, SessionID: adoptedSessionID, Cwd: "/work/MonkeySSH"}, nil
		default:
			return acpBridgeInfo{}, errors.New("unknown bridge")
		}
	})

	uuidWindow := &muxWindow{
		id:                  "@1",
		name:                "Any agent",
		command:             "monkeymux acp wait " + uuidBridge,
		nativeAcpBridgeID:   uuidBridge,
		nativeAcpProviderID: anyAgentProviderID,
	}
	adoptedWindow := &muxWindow{
		id:                  "@2",
		name:                "Any agent",
		command:             "monkeymux acp wait " + adoptedBridge,
		nativeAcpBridgeID:   adoptedBridge,
		nativeAcpProviderID: anyAgentProviderID,
	}
	server, control := newPiTitleTestServer(uuidWindow)
	server.windows = []*muxWindow{uuidWindow, adoptedWindow}

	server.refreshQuietAgentSessionTitles()
	for _, want := range []string{"Stored Any Agent UUID Title", "Stored Adopted Any Agent Title"} {
		if !strings.Contains(control.String(), `"agentSessionTitle":"`+want+`"`) {
			t.Fatalf("%q was not broadcast: %s", want, control.String())
		}
	}
}

func TestQuietTitleRefreshDoesNotRevertNativeAcpSessionID(t *testing.T) {
	bridgeID := "dddddddddddddddddddddddddddddddd"
	var (
		statusInfo acpBridgeInfo
		statusErr  error
		statusHook func()
		calls      int
	)
	stubPiTitleBridgeStatus(t, func(id string) (acpBridgeInfo, error) {
		if id != bridgeID {
			return acpBridgeInfo{}, errors.New("unknown bridge")
		}
		calls++
		if statusHook != nil {
			hook := statusHook
			statusHook = nil
			hook()
		}
		return statusInfo, statusErr
	})

	window := &muxWindow{
		id:                  "@1",
		name:                "Claude Code",
		command:             "monkeymux acp wait " + bridgeID,
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "builtin:claude-code",
	}
	server, control := newPiTitleTestServer(window)
	resetControl := func() {
		_ = control.String()
		control.Reset()
	}

	// 1. Prime cache with session S1.
	statusInfo = acpBridgeInfo{ID: bridgeID, SessionID: "session-1", SessionTitle: "Session One"}
	server.refreshQuietAgentSessionTitles()
	if window.nativeAcpSessionID != "session-1" || window.agentSessionTitle != "Session One" {
		t.Fatalf("after initial refresh got session=%q title=%q", window.nativeAcpSessionID, window.agentSessionTitle)
	}
	if calls != 1 {
		t.Fatalf("initial status calls = %d, want 1", calls)
	}

	// 2. Bridge loads/forks session-2 inside the 5s lookup window. The cache
	// must be bypassed so session-1 is never restored or re-broadcast.
	resetControl()
	statusInfo = acpBridgeInfo{ID: bridgeID, SessionID: "session-2", SessionTitle: "Session Two"}
	server.updateNativeAcpSessionID(window.id, bridgeID, "session-2")
	if window.nativeAcpSessionID != "session-2" || window.agentSessionTitle != "" {
		t.Fatalf("after updateNativeAcpSessionID got session=%q title=%q", window.nativeAcpSessionID, window.agentSessionTitle)
	}
	if !strings.Contains(control.String(), `"nativeAcpSessionId":"session-2"`) ||
		!strings.Contains(control.String(), `"stateRevision":`) {
		t.Fatalf("expected session-2 update with stateRevision, got %s", control.String())
	}

	resetControl()
	server.refreshQuietAgentSessionTitles()
	if calls != 2 {
		t.Fatalf("expected immediate cache bypass on session change, calls = %d, want 2", calls)
	}
	if window.nativeAcpSessionID != "session-2" || window.agentSessionTitle != "Session Two" {
		t.Fatalf("after session-2 refresh got session=%q title=%q", window.nativeAcpSessionID, window.agentSessionTitle)
	}
	if strings.Contains(control.String(), `"session-1"`) {
		t.Fatalf("stale session-1 was broadcast: %s", control.String())
	}

	// 3. Transient lookup error after advancing to session-3 must not revert
	// to session-2, and must leave the cache unprimed for the next tick.
	resetControl()
	statusErr = errors.New("temporary bridge timeout")
	server.updateNativeAcpSessionID(window.id, bridgeID, "session-3")
	resetControl()
	server.refreshQuietAgentSessionTitles()
	if calls != 3 {
		t.Fatalf("expected refresh attempt for session-3, calls = %d, want 3", calls)
	}
	if window.nativeAcpSessionID != "session-3" || window.agentSessionTitle != "" {
		t.Fatalf("after failed session-3 refresh got session=%q title=%q", window.nativeAcpSessionID, window.agentSessionTitle)
	}
	if strings.Contains(control.String(), `"session-2"`) {
		t.Fatalf("stale session-2 was broadcast on error: %s", control.String())
	}
	statusErr = nil
	statusInfo = acpBridgeInfo{ID: bridgeID, SessionID: "session-3", SessionTitle: "Session Three"}
	server.refreshQuietAgentSessionTitles()
	if calls != 4 {
		t.Fatalf("expected retry on next tick after failed stale refresh, calls = %d, want 4", calls)
	}
	if window.nativeAcpSessionID != "session-3" || window.agentSessionTitle != "Session Three" {
		t.Fatalf("after recovered session-3 refresh got session=%q title=%q", window.nativeAcpSessionID, window.agentSessionTitle)
	}

	// 4. Concurrent session change while refreshQuietAgentSessionTitles is
	// reading bridge status must discard the stale read.
	window.nativeAgentTitle.mu.Lock()
	window.nativeAgentTitle.state.checkedAt = time.Time{}
	window.nativeAgentTitle.mu.Unlock()
	statusInfo = acpBridgeInfo{ID: bridgeID, SessionID: "session-3", SessionTitle: "Session Three Updated"}
	statusHook = func() {
		server.updateNativeAcpSessionID(window.id, bridgeID, "session-4")
	}
	resetControl()
	server.refreshQuietAgentSessionTitles()
	if window.nativeAcpSessionID != "session-4" || window.agentSessionTitle != "" {
		t.Fatalf("in-flight stale refresh overwrote session-4: session=%q title=%q", window.nativeAcpSessionID, window.agentSessionTitle)
	}
	if strings.Contains(control.String(), `"session-3"`) {
		t.Fatalf("in-flight stale refresh broadcast session-3: %s", control.String())
	}

	// 5. seedNativeAcpSessionID must not overwrite an existing session ID.
	server.seedNativeAcpSessionID(window.id, bridgeID, "session-0")
	if window.nativeAcpSessionID != "session-4" {
		t.Fatalf("seedNativeAcpSessionID overwrote existing session: got %q", window.nativeAcpSessionID)
	}
}
