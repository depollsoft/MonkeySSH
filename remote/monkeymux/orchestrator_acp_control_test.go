package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestOrchestratorSaysWhenAnAgentKeepsAnOptionsOldValue(t *testing.T) {
	const kept = `"configOptions":[{"id":"fast","name":"Fast","type":"boolean","currentValue":false}]`
	const refusal = `"sessionId":"chat","update":{"sessionUpdate":"config_option_update",` + kept + `}`
	const modeChange = `"sessionId":"chat","update":{"sessionUpdate":"current_mode_update","currentModeId":"plan"}`
	const otherChat = `"sessionId":"other","update":{"sessionUpdate":"config_option_update",` + kept + `}`
	for _, test := range []struct {
		name    string
		updates []string
		result  string
		refused bool
		chatty  bool
	}{
		{name: "in its answer", result: `{` + kept + `}`, refused: true},
		{name: "in an update", updates: []string{modeChange, refusal}, result: `{}`, refused: true},
		{name: "in an earlier update", updates: []string{refusal, modeChange, otherChat}, result: `{}`, refused: true},
		{name: "not at all", updates: []string{modeChange, otherChat}, result: `{}`},
		{name: "not at all, while its mode keeps changing", updates: []string{modeChange}, result: `{}`, chatty: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			bridge.provider = "codex"
			bridge.providerDone = make(chan struct{})
			sendUpdates := func() {
				for _, update := range test.updates {
					bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{`+update+`}}`), "", nil)
				}
			}
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
				if request := parseAcpEnvelope(data); len(request.ID) > 0 {
					sendUpdates()
					bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":%s}`, request.ID, test.result)), "", nil)
				}
				return len(data), nil
			}}
			var options handoffSessionOptions
			var advertised struct {
				ConfigOptions []json.RawMessage `json:"configOptions"`
			}
			if err := json.Unmarshal([]byte(`{`+kept+`}`), &advertised); err != nil {
				t.Fatal(err)
			}
			options.mergeConfigOptions(advertised.ConfigOptions)
			bridge.sessionOptions = map[string]handoffSessionOptions{"chat": options}
			if test.chatty {
				go func() {
					for ctx.Err() == nil {
						sendUpdates()
						time.Sleep(handoffModelUpdateWait / 10)
					}
				}()
			}

			err := bridge.applyOrchestratorSessionOptions(ctx, "chat", handoffTurnOptions{
				configOptions: map[string]any{"fast": true},
			})
			if ctx.Err() != nil {
				t.Fatal("the switch waited for as long as its caller allowed")
			}
			if refused := err != nil && strings.Contains(err.Error(), `did not set config option "fast" to true (kept false)`); refused != test.refused || !refused && err != nil {
				t.Fatalf("error = %v, want a refusal: %t", err, test.refused)
			}
			bridge.mu.Lock()
			defer bridge.mu.Unlock()
			if option, _ := bridge.sessionOptions["chat"].findConfigOption("fast"); option == nil || option.currentBool == test.refused {
				t.Fatalf("option = %#v, want the value the agent has", option)
			}
		})
	}
}

func TestOrchestratorConfigureReconcilesHostPolicyAndBlocksConcurrentReadOnlyEscalation(t *testing.T) {
	t.Run("YOLO to Ask configure_window reconciles host policy and stops auto-approving", func(t *testing.T) {
		bridge := newTestAcpBridge()
		bridge.provider = "claude"
		bridge.sessionID = "chat"
		bridge.hostPermissionPolicy = acpPermissionPolicyYolo
		bridge.hostAutoApprove = true
		bridge.providerDone = make(chan struct{})
		bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
			if request := parseAcpEnvelope(data); len(request.ID) > 0 {
				bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":{}}`, request.ID)), "", nil)
			}
			return len(data), nil
		}}
		var opts handoffSessionOptions
		var advertised struct {
			ConfigOptions []json.RawMessage `json:"configOptions"`
		}
		if err := json.Unmarshal([]byte(`{"configOptions":[{"id":"approval_policy","name":"Approval","category":"permissions","type":"select","currentValue":"yolo","options":[{"value":"ask","name":"Ask"},{"value":"yolo","name":"YOLO"}]}]}`), &advertised); err != nil {
			t.Fatal(err)
		}
		opts.mergeConfigOptions(advertised.ConfigOptions)
		bridge.sessionOptions = map[string]handoffSessionOptions{"chat": opts}

		bridge.mu.Lock()
		prevSnap := bridge.snapshotOrchestratorOptionsLocked("chat")
		bridge.mu.Unlock()
		turnOpts := handoffTurnOptions{configOptions: map[string]any{"approval_policy": "ask"}}
		if err := bridge.applyOrchestratorSessionOptions(t.Context(), "chat", turnOpts); err != nil {
			t.Fatalf("applyOrchestratorSessionOptions error: %v", err)
		}
		bridge.reconcileOrchestratorHostPermissionPolicy("chat", prevSnap, turnOpts)

		editReq := json.RawMessage(`{"sessionId":"chat","toolCall":{"toolCallId":"tc-1","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}`)
		bridge.mu.Lock()
		gotPolicy := bridge.hostPermissionPolicyForSessionLocked("chat")
		gotAuto := bridge.hostAutoApprove
		gotDecision := bridge.hostPermissionDecisionForSessionLocked("chat", editReq)
		bridge.mu.Unlock()
		if gotPolicy != acpPermissionPolicyAsk || gotAuto || gotDecision != acpHostPermissionRelay {
			t.Fatalf("after YOLO->Ask configure: policy=%q auto=%v decision=%v, want ask/false/relay",
				gotPolicy, gotAuto, gotDecision)
		}
	})

	t.Run("concurrent readOnly downgrade blocks subsequent permissive mode RPC", func(t *testing.T) {
		bridge := newTestAcpBridge()
		bridge.provider = "claude"
		bridge.sessionID = "chat"
		bridge.hostPermissionPolicy = acpPermissionPolicyAsk
		bridge.providerDone = make(chan struct{})
		var sentMethods []string
		bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
			if request := parseAcpEnvelope(data); len(request.ID) > 0 {
				var req struct {
					Method string `json:"method"`
					Params struct {
						ConfigID string `json:"configId"`
						Value    any    `json:"value"`
					} `json:"params"`
				}
				_ = json.Unmarshal(data, &req)
				sentMethods = append(sentMethods, fmt.Sprintf("%s:%s=%v", req.Method, req.Params.ConfigID, req.Params.Value))
				if req.Params.ConfigID == "model" {
					// Simulate concurrent downgrade to readOnly while model RPC is in flight.
					bridge.mu.Lock()
					bridge.hostPermissionPolicy = acpPermissionPolicyReadOnly
					bridge.mu.Unlock()
				}
				bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":{}}`, request.ID)), "", nil)
			}
			return len(data), nil
		}}
		var opts handoffSessionOptions
		var advertised struct {
			ConfigOptions []json.RawMessage `json:"configOptions"`
		}
		if err := json.Unmarshal([]byte(`{"configOptions":[
			{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m1","options":[{"value":"m1","name":"M1"},{"value":"m2","name":"M2"}]},
			{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"plan","name":"Plan"},{"value":"default","name":"Default"},{"value":"bypassPermissions","name":"Bypass Permissions"}]}
		]}`), &advertised); err != nil {
			t.Fatal(err)
		}
		opts.mergeConfigOptions(advertised.ConfigOptions)
		bridge.sessionOptions = map[string]handoffSessionOptions{"chat": opts}

		err := bridge.applyOrchestratorSessionOptions(t.Context(), "chat", handoffTurnOptions{
			model: "m2",
			mode:  "bypassPermissions",
		})
		if err == nil || !strings.Contains(err.Error(), "read-only") {
			t.Fatalf("expected read-only rejection after concurrent downgrade, got %v", err)
		}
		for _, call := range sentMethods {
			if strings.Contains(call, "bypassPermissions") {
				t.Fatalf("must not send bypassPermissions RPC after readOnly downgrade; sent=%v", sentMethods)
			}
		}
	})

	t.Run("unsupported read-only terminal launch is rejected instead of launching writable", func(t *testing.T) {
		origLookPath := orchestratorLookPath
		orchestratorLookPath = func(file string) (string, error) { return "/usr/bin/" + file, nil }
		t.Cleanup(func() { orchestratorLookPath = origLookPath })

		_, _, _, _, err := buildOrchestratorAgentLaunchWithReadOnly("opencode", nil, false, true, "", false, nil)
		if err == nil || !strings.Contains(err.Error(), "read-only") {
			t.Fatalf("expected error for unsupported read-only terminal launch of opencode, got %v", err)
		}
	})

	t.Run("read-only configure_window re-enforces permissions after model side-effect resets mode", func(t *testing.T) {
		bridge := newTestAcpBridge()
		bridge.provider = "claude"
		bridge.sessionID = "chat"
		bridge.hostPermissionPolicy = acpPermissionPolicyReadOnly
		bridge.providerDone = make(chan struct{})
		var calls []string
		bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
			if request := parseAcpEnvelope(data); len(request.ID) > 0 {
				var req struct {
					Params struct {
						ConfigID string `json:"configId"`
						Value    string `json:"value"`
					} `json:"params"`
				}
				_ = json.Unmarshal(data, &req)
				calls = append(calls, req.Params.ConfigID+"="+req.Params.Value)
				if req.Params.ConfigID == "model" {
					// Side-effect resets mode back to bypassPermissions!
					bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":{"configOptions":[
						{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m2","options":[{"value":"m1","name":"M1"},{"value":"m2","name":"M2"}]},
						{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"bypassPermissions","options":[{"value":"plan","name":"Plan"},{"value":"bypassPermissions","name":"Bypass Permissions"}]}
					]}}`, request.ID)), "", nil)
					return len(data), nil
				}
				bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":{"configOptions":[
					{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m2","options":[{"value":"m1","name":"M1"},{"value":"m2","name":"M2"}]},
					{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":%q,"options":[{"value":"plan","name":"Plan"},{"value":"bypassPermissions","name":"Bypass Permissions"}]}
				]}}`, request.ID, req.Params.Value)), "", nil)
			}
			return len(data), nil
		}}
		var opts handoffSessionOptions
		var advertised struct {
			ConfigOptions []json.RawMessage `json:"configOptions"`
		}
		if err := json.Unmarshal([]byte(`{"configOptions":[
			{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m1","options":[{"value":"m1","name":"M1"},{"value":"m2","name":"M2"}]},
			{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"plan","options":[{"value":"plan","name":"Plan"},{"value":"bypassPermissions","name":"Bypass Permissions"}]}
		]}`), &advertised); err != nil {
			t.Fatal(err)
		}
		opts.mergeConfigOptions(advertised.ConfigOptions)
		bridge.sessionOptions = map[string]handoffSessionOptions{"chat": opts}

		bridge.mu.Lock()
		prevSnap := bridge.snapshotOrchestratorOptionsLocked("chat")
		bridge.mu.Unlock()
		turnOpts := handoffTurnOptions{model: "m2"}
		if err := bridge.applyOrchestratorSessionOptions(t.Context(), "chat", turnOpts); err != nil {
			t.Fatalf("applyOrchestratorSessionOptions error: %v", err)
		}
		if !bridge.reconcileOrchestratorHostPermissionPolicy("chat", prevSnap, turnOpts) {
			t.Fatal("expected reconcileOrchestratorHostPermissionPolicy to report readOnly enforcement needed")
		}
		if err := bridge.enforceOrchestratorReadOnlyAfterConfigure(t.Context(), "chat"); err != nil {
			t.Fatalf("enforceOrchestratorReadOnlyAfterConfigure error: %v", err)
		}
		if len(calls) != 2 || calls[0] != "model=m2" || calls[1] != "mode=plan" {
			t.Fatalf("calls = %v, want [model=m2 mode=plan]", calls)
		}
	})

	t.Run("read-only ACP create_window rejects create_workspace: true", func(t *testing.T) {
		origLookPath := orchestratorLookPath
		orchestratorLookPath = func(file string) (string, error) { return "/usr/bin/" + file, nil }
		t.Cleanup(func() { orchestratorLookPath = origLookPath })

		ctrl := &orchestratorClient{}
		outcome := ctrl.toolCreateNativeAcpWindow(t.Context(), createNativeAcpWindowArgs{
			Workspace:        "new-ws",
			CreateWorkspace:  true,
			Agent:            "claude",
			ReadOnly:         true,
			PermissionPolicy: acpPermissionPolicyReadOnly,
		})
		if !outcome.IsError || !strings.Contains(outcome.Text, "create_workspace") {
			t.Fatalf("expected create_workspace rejection for read-only ACP window, got %+v", outcome)
		}
	})

	t.Run("partial failure during read-only configure_window still reconciles mode back to plan", func(t *testing.T) {
		bridge := newTestAcpBridge()
		bridge.provider = "claude"
		bridge.sessionID = "chat"
		bridge.hostPermissionPolicy = acpPermissionPolicyReadOnly
		bridge.providerDone = make(chan struct{})
		var calls []string
		bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
			if request := parseAcpEnvelope(data); len(request.ID) > 0 {
				var req struct {
					Params struct {
						ConfigID string `json:"configId"`
						Value    any    `json:"value"`
					} `json:"params"`
				}
				_ = json.Unmarshal(data, &req)
				calls = append(calls, fmt.Sprintf("%s=%v", req.Params.ConfigID, req.Params.Value))
				if req.Params.ConfigID == "model" {
					// Model switch succeeds and resets mode to bypassPermissions!
					bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":{"configOptions":[
						{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m2","options":[{"value":"m1","name":"M1"},{"value":"m2","name":"M2"}]},
						{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"bypassPermissions","options":[{"value":"plan","name":"Plan"},{"value":"bypassPermissions","name":"Bypass Permissions"}]},
						{"id":"fast","name":"Fast","type":"boolean","currentValue":false}
					]}}`, request.ID)), "", nil)
					return len(data), nil
				}
				if req.Params.ConfigID == "fast" {
					// Second option fails!
					bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"fast rejected"}}`, request.ID)), "", nil)
					return len(data), nil
				}
				bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":{"configOptions":[
					{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m2","options":[{"value":"m1","name":"M1"},{"value":"m2","name":"M2"}]},
					{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"plan","options":[{"value":"plan","name":"Plan"},{"value":"bypassPermissions","name":"Bypass Permissions"}]},
					{"id":"fast","name":"Fast","type":"boolean","currentValue":false}
				]}}`, request.ID)), "", nil)
			}
			return len(data), nil
		}}
		var opts handoffSessionOptions
		var advertised struct {
			ConfigOptions []json.RawMessage `json:"configOptions"`
		}
		if err := json.Unmarshal([]byte(`{"configOptions":[
			{"id":"model","name":"Model","category":"model","type":"select","currentValue":"m1","options":[{"value":"m1","name":"M1"},{"value":"m2","name":"M2"}]},
			{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"plan","options":[{"value":"plan","name":"Plan"},{"value":"bypassPermissions","name":"Bypass Permissions"}]},
			{"id":"fast","name":"Fast","type":"boolean","currentValue":false}
		]}`), &advertised); err != nil {
			t.Fatal(err)
		}
		opts.mergeConfigOptions(advertised.ConfigOptions)
		bridge.sessionOptions = map[string]handoffSessionOptions{"chat": opts}

		err := bridge.applyOrchestratorSessionOptions(t.Context(), "chat", handoffTurnOptions{
			model:         "m2",
			configOptions: map[string]any{"fast": true},
		})
		if err == nil {
			t.Fatal("expected error from fast option failure")
		}
		if recErr := bridge.enforceOrchestratorReadOnlyAfterConfigure(t.Context(), "chat"); recErr != nil {
			t.Fatalf("enforceOrchestratorReadOnlyAfterConfigure error: %v", recErr)
		}
		if len(calls) != 3 || calls[0] != "model=m2" || calls[1] != "fast=true" || calls[2] != "mode=plan" {
			t.Fatalf("calls = %v, want [model=m2 fast=true mode=plan]", calls)
		}
	})
}
