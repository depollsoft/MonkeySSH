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

	// Attaching client advertising session_setup gets monkeyssh/session/setup
	// before transcript_tail and replay_end even on a pending-only attach.
	conn, reader, hello := attachSessionSetupTestClient(t, bridge, "phone-session-setup-1", true, "pending")
	defer conn.Close()
	if !slices.Contains(hello.Capabilities, acpSessionSetupCapability) {
		t.Fatalf("hello capabilities = %v, want %q", hello.Capabilities, acpSessionSetupCapability)
	}
	if hello.ReplayMode != "pending" {
		t.Fatalf("hello.ReplayMode = %q, want pending", hello.ReplayMode)
	}

	setupFrame := readTestAcpFrame(t, reader, conn)
	if setupFrame.Type != "output" || setupFrame.Sequence != 0 {
		t.Fatalf("first primed frame = %#v, want unsequenced output", setupFrame)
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

	// Drain until replay_end to verify primed transcript tail follows cleanly.
	sawReplayEnd := false
	for range 8 {
		next := readTestAcpFrame(t, reader, conn)
		if next.Type == "replay_end" {
			sawReplayEnd = true
			break
		}
	}
	if !sawReplayEnd {
		t.Fatal("did not receive replay_end after primed session setup")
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
	bridge := newTestAcpBridge()
	defer close(bridge.done)

	newReq := json.RawMessage(`{"jsonrpc":"2.0","id":"init-s1","method":"session/new","params":{"cwd":"/repo","mcpServers":[]}}`)
	bridge.trackClientRequest(parseAcpEnvelope(newReq))
	newResp := json.RawMessage(`{"jsonrpc":"2.0","id":"init-s1","result":{` +
		`"sessionId":"sess-opt-1",` +
		`"models":{"currentModelId":"model-a","availableModels":[{"modelId":"model-a","name":"Model A"},{"modelId":"model-b","name":"Model B"}]},` +
		`"modes":{"currentModeId":"ask","availableModes":[{"id":"ask","name":"Ask"},{"id":"auto","name":"Auto"}]},` +
		`"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"model-a","options":[{"value":"model-a","name":"Model A"},{"value":"model-b","name":"Model B"}]}]` +
		`}}`)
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

	// Orchestrator/peer changes the model via session/set_model and config via
	// session/set_config_option; attached clients receive updated setup frames.
	setModelReq := json.RawMessage(`{"jsonrpc":"2.0","id":"opt-1","method":"session/set_model","params":{"sessionId":"sess-opt-1","modelId":"model-b"}}`)
	bridge.trackClientRequest(parseAcpEnvelope(setModelReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"opt-1","result":{"currentModelId":"model-b"}}`), "", nil) {
		t.Fatal("failed to publish session/set_model response")
	}

	_ = readTestAcpFrame(t, reader, conn) // rpc response itself
	broadcast := readTestAcpFrame(t, reader, conn)
	if broadcast.Type != "output" || broadcast.Sequence != 0 || !strings.Contains(string(broadcast.Data), `"currentModelId":"model-b"`) {
		t.Fatalf("broadcast setup after set_model = %#v (%s)", broadcast, broadcast.Data)
	}

	// Also change config option via session/set_config_option returning empty
	// result (value patched from request params) and mode via session/update.
	setConfigReq := json.RawMessage(`{"jsonrpc":"2.0","id":"opt-2","method":"session/set_config_option","params":{"sessionId":"sess-opt-1","configId":"model","value":"model-b"}}`)
	bridge.trackClientRequest(parseAcpEnvelope(setConfigReq))
	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"opt-2","result":{}}`), "", nil) {
		t.Fatal("failed to publish session/set_config_option response")
	}
	_ = readTestAcpFrame(t, reader, conn) // rpc response
	configBroadcast := readTestAcpFrame(t, reader, conn)
	if !strings.Contains(string(configBroadcast.Data), `"currentValue":"model-b"`) {
		t.Fatalf("broadcast setup after set_config_option = %s", configBroadcast.Data)
	}

	if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-opt-1","update":{"sessionUpdate":"current_mode_update","currentModeId":"auto"}}}`), "", nil) {
		t.Fatal("failed to publish current_mode_update")
	}

	// A newly attaching client sees all patched values immediately.
	conn2, reader2, _ := attachSessionSetupTestClient(t, bridge, "phone-live-opt-2", true, "pending")
	defer conn2.Close()
	primed := readTestAcpFrame(t, reader2, conn2)
	body := string(primed.Data)
	if !strings.Contains(body, `"currentModelId":"model-b"`) ||
		!strings.Contains(body, `"currentModeId":"auto"`) ||
		!strings.Contains(body, `"currentValue":"model-b"`) {
		t.Fatalf("primed setup missing patched values: %s", body)
	}
}

func TestOrchestratorInitSessionSendsUnattendedCapabilitiesAndFallsBackToV1(t *testing.T) {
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
