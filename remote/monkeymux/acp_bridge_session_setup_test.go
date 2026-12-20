package main

import (
	"bufio"
	"encoding/json"
	"io"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

func attachSessionSetupTestClient(
	t *testing.T,
	bridge *acpBridge,
	token string,
	withSessionSetup bool,
	replayMode string,
) (net.Conn, *bufio.Reader, acpWireMessage) {
	t.Helper()
	caps := []string{acpWriterLeaseCapability, acpSharedAttachCapability, "transcript_tail"}
	if withSessionSetup {
		caps = append(caps, acpSessionSetupCapability)
	}
	conn, reader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: caps,
		DeviceLabel:  "Phone",
		ClientToken:  token,
		ReplayMode:   replayMode,
	})
	return conn, reader, readTestAcpFrame(t, reader, conn)
}

func TestAcpBridgePrimesSessionSetupOnMidTurnAttach(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	// Simulate an orchestrator-initiated session/new whose response returned
	// models, modes, configOptions, and availableCommands, followed by an
	// active turn.
	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"monkeymux-host-1","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"monkeymux-host-1","result":{` +
		`"sessionId":"sess-agy-1",` +
		`"models":{"currentModelId":"gemini-2.5-pro","availableModels":[{"modelId":"gemini-2.5-pro","name":"Gemini 2.5 Pro"},{"modelId":"gemini-2.5-flash","name":"Gemini 2.5 Flash"}]},` +
		`"modes":{"currentModeId":"auto","availableModes":[{"id":"auto","name":"Auto"},{"id":"plan","name":"Plan"}]},` +
		`"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"gemini-2.5-pro","options":[{"value":"gemini-2.5-pro","name":"Gemini 2.5 Pro"},{"value":"gemini-2.5-flash","name":"Gemini 2.5 Flash"}]}],` +
		`"availableCommands":[{"name":"review","description":"Review changes"}]` +
		`}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	promptReq := json.RawMessage(`{"jsonrpc":"2.0","id":"monkeymux-host-2","method":"session/prompt","params":{"sessionId":"sess-agy-1","prompt":[{"type":"text","text":"work"}]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(promptReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-agy-1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thinking"}}}}`), "", nil) {
		t.Fatal("failed to publish thought chunk")
	}

	// Attaching client advertising session_setup gets transcript_tail followed
	// by monkeyssh/session/setup and replay_end even on a pending-only attach.
	conn, reader, hello := attachSessionSetupTestClient(t, bridge, "phone-session-setup-1", true, "pending")
	defer conn.Close()
	if !slices.Contains(hello.Capabilities, acpSessionSetupCapability) {
		t.Fatalf("hello capabilities = %v, want %q", hello.Capabilities, acpSessionSetupCapability)
	}
	if hello.ReplayMode != "pending" {
		t.Fatalf("hello.ReplayMode = %q, want pending", hello.ReplayMode)
	}

	var setupFrame acpWireMessage
	sawThought := false
	sawSetupAfterThought := false
	sawReplayEnd := false
	for range 8 {
		next := readTestAcpFrame(t, reader, conn)
		if next.Type == "replay_end" {
			sawReplayEnd = true
			break
		}
		if strings.Contains(string(next.Data), `"agent_thought_chunk"`) {
			sawThought = true
		}
		if strings.Contains(string(next.Data), acpSessionSetupMethod) {
			setupFrame = next
			sawSetupAfterThought = sawThought
		}
	}
	if !sawReplayEnd {
		t.Fatal("did not receive replay_end after primed session setup")
	}
	if !sawSetupAfterThought {
		t.Fatal("expected monkeyssh/session/setup after transcript_tail")
	}
	if setupFrame.Type != "output" || setupFrame.Sequence != 0 {
		t.Fatalf("primed setup frame = %#v, want unsequenced output", setupFrame)
	}
	var payload struct {
		Method string `json:"method"`
		Params struct {
			SessionID string `json:"sessionId"`
			Models    struct {
				CurrentModelID string `json:"currentModelId"`
			} `json:"models"`
			Modes struct {
				CurrentModeID string `json:"currentModeId"`
			} `json:"modes"`
			ConfigOptions []struct {
				ID           string `json:"id"`
				CurrentValue string `json:"currentValue"`
			} `json:"configOptions"`
			AvailableCommands []struct {
				Name string `json:"name"`
			} `json:"availableCommands"`
		} `json:"params"`
	}
	if err := json.Unmarshal(setupFrame.Data, &payload); err != nil {
		t.Fatalf("unmarshal session setup frame: %v", err)
	}
	if payload.Method != acpSessionSetupMethod {
		t.Fatalf("method = %q, want %q", payload.Method, acpSessionSetupMethod)
	}
	if payload.Params.SessionID != "sess-agy-1" {
		t.Fatalf("sessionId = %q, want sess-agy-1", payload.Params.SessionID)
	}
	if payload.Params.Models.CurrentModelID != "gemini-2.5-pro" {
		t.Fatalf("currentModelId = %q, want gemini-2.5-pro", payload.Params.Models.CurrentModelID)
	}
	if payload.Params.Modes.CurrentModeID != "auto" {
		t.Fatalf("currentModeId = %q, want auto", payload.Params.Modes.CurrentModeID)
	}
	if len(payload.Params.ConfigOptions) != 1 || payload.Params.ConfigOptions[0].CurrentValue != "gemini-2.5-pro" {
		t.Fatalf("configOptions = %+v, want model=gemini-2.5-pro", payload.Params.ConfigOptions)
	}
	if len(payload.Params.AvailableCommands) != 1 || payload.Params.AvailableCommands[0].Name != "review" {
		t.Fatalf("availableCommands = %+v, want [review]", payload.Params.AvailableCommands)
	}

	// An older client without session_setup capability must not receive
	// monkeyssh/session/setup frames.
	legacyConn, legacyReader, _ := attachSessionSetupTestClient(t, bridge, "legacy-session-setup-2", false, "pending")
	defer legacyConn.Close()
	for range 8 {
		next := readTestAcpFrame(t, legacyReader, legacyConn)
		if strings.Contains(string(next.Data), acpSessionSetupMethod) {
			t.Fatalf("legacy client unexpectedly received %s: %s", acpSessionSetupMethod, next.Data)
		}
		if next.Type == "replay_end" {
			break
		}
	}
}

func TestAcpBridgeUpdatesAndBroadcastsSessionSetupOnOptionChanges(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-s1","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-s1","result":{` +
		`"sessionId":"sess-opt-1",` +
		`"models":{"currentModelId":"model-a","availableModels":[{"modelId":"model-a","name":"Model A"},{"modelId":"model-b","name":"Model B"}]},` +
		`"modes":{"currentModeId":"ask","availableModes":[{"id":"ask","name":"Ask"},{"id":"auto","name":"Auto"}]},` +
		`"configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"model-a","options":[{"value":"model-a","name":"Model A"},{"value":"model-b","name":"Model B"}]},` +
		`{"id":"mode","category":"mode","type":"select","currentValue":"ask","options":[{"value":"ask","name":"Ask"},{"value":"auto","name":"Auto"}]},` +
		`{"id":"effort","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"medium","name":"Medium"},{"value":"high","name":"High"}]}` +
		`]}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	// Attach a live client supporting session_setup and drain its initial frames.
	conn, reader, _ := attachSessionSetupTestClient(t, bridge, "phone-live-opt-1", true, "pending")
	defer conn.Close()
	for range 4 {
		frame := readTestAcpFrame(t, reader, conn)
		if frame.Type == "replay_end" {
			break
		}
	}

	// session/set_model patches both legacy models and the model configOption.
	setModelReq := json.RawMessage(`{"jsonrpc":"2.0","id":"opt-1","method":"session/set_model","params":{"sessionId":"sess-opt-1","modelId":"model-b"}}`)
	bridge.trackClientRequest(parseAcpEnvelope(setModelReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"opt-1","result":{"currentModelId":"model-b"}}`), "", nil) {
		t.Fatal("failed to publish session/set_model response")
	}

	_ = readTestAcpFrame(t, reader, conn) // rpc response itself
	broadcast := readTestAcpFrame(t, reader, conn)
	if broadcast.Type != "output" || broadcast.Sequence != 0 ||
		!strings.Contains(string(broadcast.Data), `"currentModelId":"model-b"`) ||
		!strings.Contains(string(broadcast.Data), `"id":"model","options":[{"value":"model-a","name":"Model A"},{"value":"model-b","name":"Model B"}],"type":"select"`) &&
			!strings.Contains(string(broadcast.Data), `"currentValue":"model-b"`) {
		t.Fatalf("broadcast setup after set_model = %#v (%s)", broadcast, broadcast.Data)
	}
	if !strings.Contains(string(broadcast.Data), `"currentValue":"model-b"`) {
		t.Fatalf("broadcast setup after set_model did not patch model configOption: %s", broadcast.Data)
	}

	// session/set_config_option returning empty result patches from request params.
	setConfigReq := json.RawMessage(`{"jsonrpc":"2.0","id":"opt-2","method":"session/set_config_option","params":{"sessionId":"sess-opt-1","configId":"effort","value":"high"}}`)
	bridge.trackClientRequest(parseAcpEnvelope(setConfigReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"opt-2","result":{}}`), "", nil) {
		t.Fatal("failed to publish session/set_config_option response")
	}
	_ = readTestAcpFrame(t, reader, conn) // rpc response
	configBroadcast := readTestAcpFrame(t, reader, conn)
	if !strings.Contains(string(configBroadcast.Data), `"currentValue":"high"`) {
		t.Fatalf("broadcast setup after set_config_option = %s", configBroadcast.Data)
	}

	// Notification-driven updates patch both legacy state and configOptions
	// AND broadcast a refreshed setup snapshot to attached clients.
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-opt-1","update":{"sessionUpdate":"current_mode_update","currentModeId":"auto"}}}`), "", nil) {
		t.Fatal("failed to publish current_mode_update")
	}
	_ = readTestAcpFrame(t, reader, conn) // original session/update notification
	modeBroadcast := readTestAcpFrame(t, reader, conn)
	if modeBroadcast.Sequence != 0 ||
		!strings.Contains(string(modeBroadcast.Data), acpSessionSetupMethod) ||
		!strings.Contains(string(modeBroadcast.Data), `"currentModeId":"auto"`) ||
		!strings.Contains(string(modeBroadcast.Data), `"currentValue":"auto"`) {
		t.Fatalf("broadcast setup after current_mode_update = %#v (%s)", modeBroadcast, modeBroadcast.Data)
	}

	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-opt-1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"compact","description":"Compact"}]}}}`), "", nil) {
		t.Fatal("failed to publish available_commands_update")
	}
	_ = readTestAcpFrame(t, reader, conn) // original session/update notification
	cmdBroadcast := readTestAcpFrame(t, reader, conn)
	if cmdBroadcast.Sequence != 0 ||
		!strings.Contains(string(cmdBroadcast.Data), acpSessionSetupMethod) ||
		!strings.Contains(string(cmdBroadcast.Data), `"name":"compact"`) {
		t.Fatalf("broadcast setup after available_commands_update = %#v (%s)", cmdBroadcast, cmdBroadcast.Data)
	}

	// A newly attaching client sees all patched values after transcript_tail.
	conn2, reader2, _ := attachSessionSetupTestClient(t, bridge, "phone-live-opt-2", true, "pending")
	defer conn2.Close()
	var primedBody string
	for range 8 {
		frame := readTestAcpFrame(t, reader2, conn2)
		if frame.Type == "replay_end" {
			break
		}
		if strings.Contains(string(frame.Data), acpSessionSetupMethod) {
			primedBody = string(frame.Data)
		}
	}
	if !strings.Contains(primedBody, `"currentModelId":"model-b"`) ||
		!strings.Contains(primedBody, `"currentModeId":"auto"`) ||
		!strings.Contains(primedBody, `"currentValue":"model-b"`) ||
		!strings.Contains(primedBody, `"currentValue":"auto"`) ||
		!strings.Contains(primedBody, `"currentValue":"high"`) ||
		!strings.Contains(primedBody, `"name":"compact"`) {
		t.Fatalf("primed setup missing patched values: %s", primedBody)
	}
}

func TestAcpBridgeDeliversSessionSetupAfterStaleReplayedSelectorUpdates(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-stale","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-stale","result":{` +
		`"sessionId":"sess-stale-1",` +
		`"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"model-a","options":[{"value":"model-a","name":"Model A"},{"value":"model-b","name":"Model B"}]}]` +
		`}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	// Retained config_option_update selects model-a in transcript and replay.
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-stale-1","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","category":"model","type":"select","currentValue":"model-a","options":[{"value":"model-a","name":"Model A"},{"value":"model-b","name":"Model B"}]}]}}}`), "", nil) {
		t.Fatal("failed to publish config_option_update")
	}

	// A subsequent set_config_option selects model-b without emitting a new
	// config_option_update notification.
	setReq := json.RawMessage(`{"jsonrpc":"2.0","id":"set-b","method":"session/set_config_option","params":{"sessionId":"sess-stale-1","configId":"model","value":"model-b"}}`)
	bridge.trackClientRequest(parseAcpEnvelope(setReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"set-b","result":{}}`), "", nil) {
		t.Fatal("failed to publish set_config_option response")
	}

	// Pending-only attach (transcript_tail): setup snapshot with model-b MUST
	// arrive after the replayed config_option_update selecting model-a.
	connPending, readerPending, _ := attachSessionSetupTestClient(t, bridge, "phone-stale-pending", true, "pending")
	defer connPending.Close()
	sawStaleUpdate := false
	sawSetupAfterStale := false
	for range 8 {
		frame := readTestAcpFrame(t, readerPending, connPending)
		if frame.Type == "replay_end" {
			break
		}
		body := string(frame.Data)
		if strings.Contains(body, `"config_option_update"`) && strings.Contains(body, `"currentValue":"model-a"`) {
			sawStaleUpdate = true
		}
		if strings.Contains(body, acpSessionSetupMethod) && strings.Contains(body, `"currentValue":"model-b"`) {
			sawSetupAfterStale = sawStaleUpdate
		}
	}
	if !sawSetupAfterStale {
		t.Fatal("pending attach did not deliver authoritative session/setup (model-b) after stale config_option_update (model-a)")
	}

	// Full-replay attach (afterSeq=0, replayMode=""): setup snapshot with
	// model-b MUST arrive after all replayed frames including model-a.
	connFull, readerFull, _ := attachSessionSetupTestClient(t, bridge, "phone-stale-full", true, "")
	defer connFull.Close()
	sawStaleReplay := false
	sawSetupAfterReplay := false
	for range 10 {
		frame := readTestAcpFrame(t, readerFull, connFull)
		body := string(frame.Data)
		if strings.Contains(body, `"config_option_update"`) && strings.Contains(body, `"currentValue":"model-a"`) {
			sawStaleReplay = true
		}
		if strings.Contains(body, acpSessionSetupMethod) && strings.Contains(body, `"currentValue":"model-b"`) {
			sawSetupAfterReplay = sawStaleReplay
			break
		}
	}
	if !sawSetupAfterReplay {
		t.Fatal("full-replay attach did not deliver authoritative session/setup (model-b) after replayed config_option_update (model-a)")
	}
}

func TestOrchestratorInitSessionSendsUnattendedCapabilitiesAndFallsBackToV1(t *testing.T) {
	t.Parallel()
	providerInR, providerInW := io.Pipe()
	bridge := newTestAcpBridge()
	bridge.stdin = providerInW
	bridge.providerDone = make(chan struct{})
	bridge.setOrchestratorMcpEnabled(true)
	defer func() {
		_ = providerInW.Close()
		_ = providerInR.Close()
		close(bridge.providerDone)
		close(bridge.done)
	}()

	var initParams []map[string]any
	providerErrCh := make(chan error, 1)
	go func() {
		scanner := bufio.NewScanner(providerInR)
		for scanner.Scan() {
			var msg struct {
				ID     json.RawMessage `json:"id"`
				Method string          `json:"method"`
				Params map[string]any  `json:"params"`
			}
			if err := json.Unmarshal(scanner.Bytes(), &msg); err != nil {
				providerErrCh <- err
				return
			}
			switch msg.Method {
			case "initialize":
				initParams = append(initParams, msg.Params)
				if version, _ := msg.Params["protocolVersion"].(float64); version >= 2 {
					resp, _ := json.Marshal(map[string]any{
						"jsonrpc": "2.0",
						"id":      msg.ID,
						"error": map[string]any{
							"code":    acpUnsupportedProtocolVersionErrorCode,
							"message": "unsupported protocol version",
						},
					})
					bridge.publish("output", resp, "", nil)
					continue
				}
				resp, _ := json.Marshal(map[string]any{
					"jsonrpc": "2.0",
					"id":      msg.ID,
					"result": map[string]any{
						"protocolVersion":   1,
						"agentCapabilities": map[string]any{"loadSession": true},
					},
				})
				bridge.publish("output", resp, "", nil)
			case "session/new":
				resp, _ := json.Marshal(map[string]any{
					"jsonrpc": "2.0",
					"id":      msg.ID,
					"result": map[string]any{
						"sessionId": "sess-v1-fallback",
						"models": map[string]any{
							"currentModelId": "model-1",
							"availableModels": []map[string]any{
								{"modelId": "model-1", "name": "Model 1"},
							},
						},
					},
				})
				bridge.publish("output", resp, "", nil)
			}
		}
		providerErrCh <- scanner.Err()
	}()

	clientConn, serverConn := net.Pipe()
	defer clientConn.Close()
	defer serverConn.Close()

	reqData, _ := json.Marshal(acpOrchestratorInitSessionRequest{Cwd: "/repo"})
	go bridge.handleOrchestratorInitSessionCommand(serverConn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "command",
		Command: acpOrchestratorInitSessionCommand,
		Data:    reqData,
	})

	_ = clientConn.SetReadDeadline(time.Now().Add(5 * time.Second))
	respFrame, err := readAcpWireFrame(bufio.NewReader(clientConn))
	if err != nil {
		t.Fatalf("read init_session response: %v", err)
	}
	if respFrame.Type != acpOrchestratorInitSessionCommand {
		t.Fatalf("response type = %q (error=%q), want %q", respFrame.Type, respFrame.Error, acpOrchestratorInitSessionCommand)
	}
	if len(initParams) != 2 {
		t.Fatalf("initialize attempts = %d, want 2 (v2 then v1 fallback)", len(initParams))
	}
	if v, _ := initParams[0]["protocolVersion"].(float64); v != 2 {
		t.Fatalf("first protocolVersion = %v, want 2", initParams[0]["protocolVersion"])
	}
	if _, hasV2Caps := initParams[0]["capabilities"]; !hasV2Caps {
		t.Fatal("first initialize request missing v2 capabilities")
	}
	if v, _ := initParams[1]["protocolVersion"].(float64); v != 1 {
		t.Fatalf("fallback protocolVersion = %v, want 1", initParams[1]["protocolVersion"])
	}
	if _, hasV2Caps := initParams[1]["capabilities"]; hasV2Caps {
		t.Fatal("v1 fallback initialize must not include v2 capabilities")
	}
	v1Caps, _ := initParams[1]["clientCapabilities"].(map[string]any)
	if v1Caps == nil {
		t.Fatal("v1 fallback missing clientCapabilities")
	}
	if _, hasFS := v1Caps["fs"]; hasFS {
		t.Fatal("unattended initialize must not advertise client fs capability")
	}
	if term, _ := v1Caps["terminal"].(bool); term {
		t.Fatal("unattended initialize must not advertise client terminal capability")
	}
	meta, _ := v1Caps["_meta"].(map[string]any)
	if meta == nil || meta["subagent-transcript"] != true || meta["steering"] == nil {
		t.Fatalf("unattended clientCapabilities._meta = %+v, want steering and subagent-transcript", meta)
	}
}

func TestAcpBridgeSessionSetupDoesNotConflateUnrelatedModeControls(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-mode","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-mode","result":{` +
		`"sessionId":"sess-mode-1",` +
		`"modes":{"currentModeId":"agent","availableModes":[{"id":"agent","name":"Agent"},{"id":"plan","name":"Plan"}]},` +
		`"configOptions":[{"id":"approval_mode","category":"mode","type":"select","currentValue":"yolo","options":[{"value":"ask","name":"Ask"},{"value":"yolo","name":"YOLO"}]}]` +
		`}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	// Selecting legacy mode "plan" while an unrelated approval_mode update
	// arrives in flight must still apply the "plan" fallback on empty {} and
	// must neither write "plan" into approval_mode nor overwrite legacy mode
	// with "ask".
	setModeReq := json.RawMessage(`{"jsonrpc":"2.0","id":"mode-1","method":"session/set_mode","params":{"sessionId":"sess-mode-1","modeId":"plan"}}`)
	bridge.trackClientRequest(parseAcpEnvelope(setModeReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-mode-1","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"approval_mode","category":"mode","type":"select","currentValue":"ask","options":[{"value":"ask","name":"Ask"},{"value":"yolo","name":"YOLO"}]}]}}}`), "", nil) {
		t.Fatal("failed to publish config_option_update")
	}
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"mode-1","result":{}}`), "", nil) {
		t.Fatal("failed to publish set_mode response")
	}

	conn, reader, _ := attachSessionSetupTestClient(t, bridge, "phone-unrelated-mode", true, "pending")
	defer conn.Close()
	var setupData string
	for range 8 {
		frame := readTestAcpFrame(t, reader, conn)
		if frame.Type == "replay_end" {
			break
		}
		if strings.Contains(string(frame.Data), acpSessionSetupMethod) {
			setupData = string(frame.Data)
		}
	}
	if !strings.Contains(setupData, `"currentModeId":"plan"`) {
		t.Fatalf("legacy modes.currentModeId was overwritten: %s", setupData)
	}
	if !strings.Contains(setupData, `"currentValue":"ask"`) || strings.Contains(setupData, `"currentValue":"plan"`) {
		t.Fatalf("approval_mode configOption was corrupted: %s", setupData)
	}
	bridge.mu.Lock()
	opts := bridge.sessionOptions["sess-mode-1"]
	bridge.mu.Unlock()
	if opt, _ := opts.findConfigOption("approval_mode"); opt == nil || opt.currentStr != "ask" {
		t.Fatalf("sessionOptions approval_mode = %+v, want ask", opt)
	}
	if opts.legacyMode != "plan" {
		t.Fatalf("sessionOptions legacyMode = %q, want plan", opts.legacyMode)
	}
}

func TestAcpBridgeSessionSetupPersistsProviderMetaModesAndEmptyConfigClear(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	// Grok-style metadata-only modes under _meta["x.ai/sessionConfig"]["options"]
	// plus initial configOptions that will later be explicitly cleared.
	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-meta","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-meta","result":{` +
		`"sessionId":"sess-meta-1",` +
		`"configOptions":[{"id":"effort","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"medium","name":"Medium"},{"value":"high","name":"High"}]}],` +
		`"_meta":{"x.ai/sessionConfig":{"options":[{"id":"fast","category":"mode","label":"Fast","selected":true},{"id":"deep","category":"mode","label":"Deep","selected":false}]}}` +
		`}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	// Switch metadata-only mode via session/set_mode.
	setModeReq := json.RawMessage(`{"jsonrpc":"2.0","id":"meta-mode-1","method":"session/set_mode","params":{"sessionId":"sess-meta-1","modeId":"deep"}}`)
	bridge.trackClientRequest(parseAcpEnvelope(setModeReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"meta-mode-1","result":{}}`), "", nil) {
		t.Fatal("failed to publish set_mode response")
	}

	// Explicitly clear configOptions via config_option_update: [].
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-meta-1","update":{"sessionUpdate":"config_option_update","configOptions":[]}}}`), "", nil) {
		t.Fatal("failed to publish empty config_option_update")
	}

	// A later available_commands_update must not resurrect cleared configOptions.
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-meta-1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"help","description":"Help"}]}}}`), "", nil) {
		t.Fatal("failed to publish available_commands_update")
	}

	conn, reader, _ := attachSessionSetupTestClient(t, bridge, "phone-meta-clear", true, "pending")
	defer conn.Close()
	var setupPayload struct {
		Params struct {
			ConfigOptions []json.RawMessage `json:"configOptions"`
			Meta          struct {
				SessionConfig struct {
					Options []struct {
						ID       string `json:"id"`
						Selected bool   `json:"selected"`
					} `json:"options"`
				} `json:"x.ai/sessionConfig"`
			} `json:"_meta"`
		} `json:"params"`
	}
	var setupRaw string
	for range 10 {
		frame := readTestAcpFrame(t, reader, conn)
		if frame.Type == "replay_end" {
			break
		}
		if strings.Contains(string(frame.Data), acpSessionSetupMethod) {
			setupRaw = string(frame.Data)
		}
	}
	if setupRaw == "" {
		t.Fatal("did not receive primed session setup frame")
	}
	if !strings.Contains(setupRaw, `"configOptions":[]`) {
		t.Fatalf("expected explicit empty configOptions clear in setup frame: %s", setupRaw)
	}
	if err := json.Unmarshal([]byte(setupRaw), &setupPayload); err != nil {
		t.Fatalf("unmarshal setup frame: %v", err)
	}
	if len(setupPayload.Params.ConfigOptions) != 0 {
		t.Fatalf("configOptions len = %d, want 0", len(setupPayload.Params.ConfigOptions))
	}
	var fastSelected, deepSelected bool
	for _, opt := range setupPayload.Params.Meta.SessionConfig.Options {
		switch opt.ID {
		case "fast":
			fastSelected = opt.Selected
		case "deep":
			deepSelected = opt.Selected
		}
	}
	if fastSelected || !deepSelected {
		t.Fatalf("metadata-only mode selection = (fast=%v, deep=%v), want (false, true): %s", fastSelected, deepSelected, setupRaw)
	}
}

func TestAcpBridgeOptionFallbacksDoNotOverwriteAuthoritativeUpdates(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-auth","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-auth","result":{` +
		`"sessionId":"sess-auth-1",` +
		`"models":{"currentModelId":"haiku","availableModels":[{"modelId":"haiku","name":"Haiku"},{"modelId":"sonnet","name":"Sonnet"},{"modelId":"opus","name":"Opus"}]},` +
		`"modes":{"currentModeId":"ask","availableModes":[{"id":"ask","name":"Ask"},{"id":"agent","name":"Agent"},{"id":"plan","name":"Plan"}]},` +
		`"configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"haiku","options":[{"value":"haiku","name":"Haiku"},{"value":"sonnet","name":"Sonnet"},{"value":"opus","name":"Opus"}]},` +
		`{"id":"effort","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"}]}` +
		`]}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	// 1. Request Opus, provider authoritatively reports Sonnet, then returns {}.
	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"m1","method":"session/set_model","params":{"sessionId":"sess-auth-1","modelId":"opus"}}`)))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-auth-1","update":{"sessionUpdate":"current_model_update","currentModelId":"sonnet"}}}`), "", nil) {
		t.Fatal("failed to publish current_model_update")
	}
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"m1","result":{}}`), "", nil) {
		t.Fatal("failed to publish empty set_model response")
	}

	// 2. Request plan, provider authoritatively reports agent, then returns {}.
	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"m2","method":"session/set_mode","params":{"sessionId":"sess-auth-1","modeId":"plan"}}`)))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-auth-1","update":{"sessionUpdate":"current_mode_update","currentModeId":"agent"}}}`), "", nil) {
		t.Fatal("failed to publish current_mode_update")
	}
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"m2","result":{}}`), "", nil) {
		t.Fatal("failed to publish empty set_mode response")
	}

	// 3. Request effort=high, provider authoritatively reports effort=low, then returns {}.
	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"m3","method":"session/set_config_option","params":{"sessionId":"sess-auth-1","configId":"effort","value":"high"}}`)))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-auth-1","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"model","category":"model","type":"select","currentValue":"sonnet","options":[{"value":"haiku","name":"Haiku"},{"value":"sonnet","name":"Sonnet"},{"value":"opus","name":"Opus"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"low","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"},{"value":"high","name":"High"}]}]}}}`), "", nil) {
		t.Fatal("failed to publish config_option_update")
	}
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"m3","result":{}}`), "", nil) {
		t.Fatal("failed to publish empty set_config_option response")
	}

	conn, reader, _ := attachSessionSetupTestClient(t, bridge, "phone-auth-check", true, "pending")
	defer conn.Close()
	var setupData string
	for range 12 {
		frame := readTestAcpFrame(t, reader, conn)
		if frame.Type == "replay_end" {
			break
		}
		if strings.Contains(string(frame.Data), acpSessionSetupMethod) {
			setupData = string(frame.Data)
		}
	}
	if !strings.Contains(setupData, `"currentModelId":"sonnet"`) || strings.Contains(setupData, `"currentModelId":"opus"`) {
		t.Fatalf("fallback overwrote authoritative model: %s", setupData)
	}
	if !strings.Contains(setupData, `"currentModeId":"agent"`) || strings.Contains(setupData, `"currentModeId":"plan"`) {
		t.Fatalf("fallback overwrote authoritative mode: %s", setupData)
	}
	if !strings.Contains(setupData, `"currentValue":"low"`) || strings.Contains(setupData, `"currentValue":"high"`) {
		t.Fatalf("fallback overwrote authoritative config option: %s", setupData)
	}
	bridge.mu.Lock()
	opts := bridge.sessionOptions["sess-auth-1"]
	bridge.mu.Unlock()
	if got := opts.modelSpec().current; got != "sonnet" {
		t.Fatalf("sessionOptions model = %q, want sonnet", got)
	}
	if got := opts.modeSpec().current; got != "agent" {
		t.Fatalf("sessionOptions mode = %q, want agent", got)
	}
}

func TestAcpBridgeSessionSetupMatchesV2ConfigIdOptions(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-v2","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-v2","result":{` +
		`"sessionId":"sess-v2-1",` +
		`"configOptions":[{"configId":"model","category":"model","type":"select","currentValue":"model-a","options":[{"value":"model-a","name":"Model A"},{"value":"model-b","name":"Model B"}]}]` +
		`}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"set-v2","method":"session/set_config_option","params":{"sessionId":"sess-v2-1","configId":"model","value":"model-b"}}`)))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"set-v2","result":{}}`), "", nil) {
		t.Fatal("failed to publish set_config_option response")
	}

	conn, reader, _ := attachSessionSetupTestClient(t, bridge, "phone-v2-configid", true, "pending")
	defer conn.Close()
	var setupData string
	for range 6 {
		frame := readTestAcpFrame(t, reader, conn)
		if frame.Type == "replay_end" {
			break
		}
		if strings.Contains(string(frame.Data), acpSessionSetupMethod) {
			setupData = string(frame.Data)
		}
	}
	if !strings.Contains(setupData, `"currentValue":"model-b"`) {
		t.Fatalf("v2 configId option was not patched on empty response: %s", setupData)
	}
}

func TestAcpBridgePerOptionConfigObservationTracking(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-per-opt","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-per-opt","result":{` +
		`"sessionId":"sess-per-opt-1",` +
		`"models":{"currentModelId":"model-a","availableModels":[{"modelId":"model-a","name":"Model A"},{"modelId":"model-b","name":"Model B"}]},` +
		`"configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"model-a","options":[{"value":"model-a","name":"Model A"},{"value":"model-b","name":"Model B"}]},` +
		`{"id":"effort","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"medium","name":"Medium"},{"value":"high","name":"High"}]}` +
		`]}}`)
	if !bridge.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new response")
	}

	// Case 1: set_config_option(model=model-b) followed by an authoritative
	// current_model_update(model-a) (unchanged value) and empty {} response
	// must NOT overwrite model with model-b.
	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"cfg-model","method":"session/set_config_option","params":{"sessionId":"sess-per-opt-1","configId":"model","value":"model-b"}}`)))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-per-opt-1","update":{"sessionUpdate":"current_model_update","currentModelId":"model-a"}}}`), "", nil) {
		t.Fatal("failed to publish unchanged current_model_update")
	}
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"cfg-model","result":{}}`), "", nil) {
		t.Fatal("failed to publish empty set_config_option(model) response")
	}

	// Case 2: set_config_option(effort=high) with an unrelated model change
	// arriving before {} MUST still apply the effort=high fallback.
	bridge.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"cfg-effort","method":"session/set_config_option","params":{"sessionId":"sess-per-opt-1","configId":"effort","value":"high"}}`)))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-per-opt-1","update":{"sessionUpdate":"current_model_update","currentModelId":"model-b"}}}`), "", nil) {
		t.Fatal("failed to publish unrelated current_model_update")
	}
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"cfg-effort","result":{}}`), "", nil) {
		t.Fatal("failed to publish empty set_config_option(effort) response")
	}

	conn, reader, _ := attachSessionSetupTestClient(t, bridge, "phone-per-opt", true, "pending")
	defer conn.Close()
	var setupData string
	for range 12 {
		frame := readTestAcpFrame(t, reader, conn)
		if frame.Type == "replay_end" {
			break
		}
		if strings.Contains(string(frame.Data), acpSessionSetupMethod) {
			setupData = string(frame.Data)
		}
	}
	// Model moved to model-b ONLY because of Case 2's authoritative update, and
	// effort moved to high because Case 2's unrelated model update did not
	// suppress effort's fallback.
	if !strings.Contains(setupData, `"currentValue":"high"`) {
		t.Fatalf("unrelated model update suppressed pending effort fallback: %s", setupData)
	}
	if !strings.Contains(setupData, `"currentValue":"model-b"`) {
		t.Fatalf("expected model-b from Case 2 authoritative update: %s", setupData)
	}

	// Also assert Case 1 in isolation: after Case 1 alone, model remained model-a.
	bridge2 := newTestAcpBridge()
	defer close(bridge2.done)
	bridge2.trackClientRequest(parseAcpEnvelope(newReq))
	if !bridge2.publish("output", newResp, "", nil) {
		t.Fatal("failed to publish session/new on bridge2")
	}
	bridge2.trackClientRequest(parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"cfg-model-2","method":"session/set_config_option","params":{"sessionId":"sess-per-opt-1","configId":"model","value":"model-b"}}`)))
	if !bridge2.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-per-opt-1","update":{"sessionUpdate":"current_model_update","currentModelId":"model-a"}}}`), "", nil) {
		t.Fatal("failed to publish unchanged current_model_update on bridge2")
	}
	if !bridge2.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"cfg-model-2","result":{}}`), "", nil) {
		t.Fatal("failed to publish empty response on bridge2")
	}
	conn2, reader2, _ := attachSessionSetupTestClient(t, bridge2, "phone-per-opt-2", true, "pending")
	defer conn2.Close()
	var setupData2 string
	for range 8 {
		frame := readTestAcpFrame(t, reader2, conn2)
		if frame.Type == "replay_end" {
			break
		}
		if strings.Contains(string(frame.Data), acpSessionSetupMethod) {
			setupData2 = string(frame.Data)
		}
	}
	if !strings.Contains(setupData2, `"currentValue":"model-a"`) || strings.Contains(setupData2, `"currentValue":"model-b"`) {
		t.Fatalf("unchanged authoritative current_model_update did not suppress set_config_option fallback: %s", setupData2)
	}
}
