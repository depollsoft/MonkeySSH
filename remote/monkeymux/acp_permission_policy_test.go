package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestAntigravityAutoDoesNotGrantOtherProvidersPermission(t *testing.T) {
	snap := &orchestratorAcpOptionsSnapshot{Mode: "auto", AvailableModes: []orchestratorAcpOptionChoice{{ID: "auto"}, {ID: "accept-edits"}, {ID: "default"}}}
	if got := effectiveOrchestratorPermissionPolicy("builtin:antigravity-acp", acpPermissionPolicyAsk, snap); got != acpPermissionPolicyAutoAcceptEdits {
		t.Fatalf("Antigravity got policy %q", got)
	}
	if got := effectiveOrchestratorPermissionPolicy("custom:other", acpPermissionPolicyAsk, snap); got != acpPermissionPolicyAsk {
		t.Fatalf("an unrelated provider got policy %q", got)
	}
}

func TestAntigravityAutoPermissionMode(t *testing.T) {
	mode := handoffConfigOption{
		id: "mode", kind: "select", currentStr: "auto",
		options: []handoffModelOption{{id: "default"}, {id: "accept-edits"}, {id: "auto"}, {id: "plan"}},
	}
	if got := inferHandoffPermissionPolicyFromOption("custom:other", mode); got != "" {
		t.Fatalf("inferred %q from a different provider", got)
	}
	if got := inferHandoffPermissionPolicyFromOption("builtin:antigravity-acp", mode); got != acpPermissionPolicyAutoAcceptEdits {
		t.Errorf("Auto config policy = %q, want autoAcceptEdits", got)
	}
	spec := handoffSelectSpec{current: mode.currentStr, options: mode.options}
	if got := inferHandoffPermissionPolicyFromModeSpec("builtin:antigravity-acp", spec); got != acpPermissionPolicyAutoAcceptEdits {
		t.Errorf("Auto legacy mode policy = %q, want autoAcceptEdits", got)
	}
	if got, ok := selectHandoffPermissionOptionValue(mode, acpPermissionPolicyAutoAcceptEdits); !ok || got != "accept-edits" {
		t.Errorf("inheriting edits only selected %v, want accept-edits", got)
	}
	if !handoffModeValueExceedsPolicy("builtin:antigravity-acp", spec, "auto", acpPermissionPolicyAsk) {
		t.Error("an Ask handoff must not be able to select Auto")
	}
	const provider = "builtin:antigravity-acp"
	const edits = acpPermissionPolicyAutoAcceptEdits
	// An Auto child must stop when its parent drops from full approval
	// to edits only, even though local Auto requests only get edit grants.
	for _, requested := range []string{
		classifyHandoffPermissionModeValue(provider, spec, "auto"),
		classifyHandoffPermissionOptionValue(provider, mode, "auto"),
	} {
		task := handoffTask{maxAppliedPolicy: edits}
		task.recordAppliedPermissionPolicyLocked(recordedHandoffAppliedPolicy(requested, acpPermissionPolicyYolo))
		if task.maxAppliedPolicy != acpPermissionPolicyYolo {
			t.Errorf("Auto child retained at %q, could survive parent downgrade", task.maxAppliedPolicy)
		}
	}
	if !handoffModeValueExceedsPolicy(provider, spec, "auto", edits) ||
		!handoffConfigOptionValueExceedsPolicy(provider, mode, "auto", edits) {
		t.Error("an edits-only handoff must not be able to select Auto")
	}
	if handoffModeValueExceedsPolicy(provider, spec, "accept-edits", edits) ||
		handoffConfigOptionValueExceedsPolicy(provider, mode, "accept-edits", edits) {
		t.Error("an edits-only handoff must be able to select Accept edits")
	}
	for _, opts := range []handoffSessionOptions{
		{configOptions: []handoffConfigOption{mode}},
		{hasLegacyModes: true, legacyMode: "auto", legacyModes: mode.options},
	} {
		if problem := validateHandoffSessionOptionsForPolicy(provider, "", opts, edits); problem == "" {
			t.Error("an edits-only handoff cannot remain in Auto")
		}
	}
	mode.options = []handoffModelOption{{id: "auto"}, {id: "plan"}}
	if got := inferHandoffPermissionPolicyFromOption("builtin:antigravity-acp", mode); got != "" {
		t.Errorf("ambiguous Auto workflow policy = %q", got)
	}
}

func TestAntigravityEmptyModeResponse(t *testing.T) {
	const provider = "builtin:antigravity-acp"
	b := &acpBridge{providerID: provider,
		sessionOptions: map[string]handoffSessionOptions{"chat": {configOptions: []handoffConfigOption{
			{id: "mode", kind: "select", currentStr: "default"},
		}}},
	}
	for _, reply := range []string{"{}", `{"configOptions":[]}`} {
		req := acpSessionOptionRequest{method: "session/set_config_option", sessionID: "chat", configID: "mode", value: json.RawMessage(`"auto"`)}
		b.applySessionOptionResponseLocked(req, json.RawMessage(reply))
		if got := b.sessionOptions["chat"].modeSpec().current; got != "default" {
			t.Fatalf("empty response set mode to %q", got)
		}
	}
}

func TestAntigravityHandoffConfirmation(t *testing.T) {
	const accepted = `{"configOptions":[{"type":"select","id":"mode","currentValue":"accept-edits","options":[{"value":"auto"},{"value":"accept-edits"}]}]}`
	for _, tc := range []struct {
		live, reply string
		ok          bool
	}{
		{"", "{}", false},
		{"accept-edits", "{}", true},
		{"auto", accepted, false},
		{"", `{"configOptions":[{"type":"boolean","id":"other","currentValue":true}]}`, false},
		{"", accepted, true},
	} {
		child, lines, _ := newMcpUiTestBridge(t)
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		s := &handoffBridgeState{}
		task := &handoffTask{agent: handoffAgent{ProviderID: "builtin:antigravity-acp"}, observedModeSeq: 1, observedMode: "accept-edits"}
		spec := handoffSelectSpec{optionID: "mode", current: "auto", options: []handoffModelOption{{id: "auto"}, {id: "accept-edits"}}}
		task.sessionOpts.configOptions = []handoffConfigOption{{id: "mode", kind: "select", currentStr: "auto", options: spec.options}}
		label := "mode"
		if tc.live != "" {
			label = "config option mode"
		}
		done := make(chan string, 1)
		go func() {
			done <- s.applyHandoffSelectConfigOption(ctx, task, child, "Antigravity", "chat", false, label, spec, "accept-edits", 0, 0)
		}()
		select {
		case line := <-lines:
			if tc.live != "" {
				s.observeHandoffSessionUpdate(task, json.RawMessage(fmt.Sprintf(`{"sessionId":"chat","update":{"sessionUpdate":"current_mode_update","currentModeId":%q}}`, tc.live)))
			}
			req := parseAcpEnvelope(json.RawMessage(line))
			child.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":%s}`, req.ID, tc.reply)), "", nil)
		case <-ctx.Done():
			t.Fatal("missing option request")
		}
		if problem := <-done; (problem == "") != tc.ok {
			t.Errorf("live update %q, problem %q", tc.live, problem)
		}
		if current := task.sessionOpts.modeSpec().current; (!tc.ok && current != "auto") || (tc.ok && current != "accept-edits") {
			t.Errorf("live update %q, retained mode %q", tc.live, current)
		}
	}
}

func TestAntigravityOrchestratorModeConfirmation(t *testing.T) {
	for _, response := range []string{"conflict", "explicit", "delayed"} {
		b, lines, _ := newMcpUiTestBridge(t)
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		setup := json.RawMessage(`{"configOptions":[{"id":"mode","type":"select","name":"Mode","category":"mode","currentValue":"auto","options":[{"value":"auto","name":"Auto"},{"value":"accept-edits","name":"Accept edits"}]}]}`)
		b.mu.Lock()
		b.providerID = "builtin:antigravity-acp"
		b.observeSessionOptionsSetupLocked("chat", setup)
		b.recordSessionSetupLocked("chat", setup)
		b.mu.Unlock()
		done := make(chan error, 1)
		go func() {
			done <- b.applyOrchestratorSessionOptions(ctx, "chat", handoffTurnOptions{mode: "accept-edits"})
		}()
		select {
		case line := <-lines:
			if response == "conflict" {
				b.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"chat","update":{"sessionUpdate":"current_mode_update","currentModeId":"auto"}}}`), "", nil)
			}
			req := parseAcpEnvelope(json.RawMessage(line))
			reply := strings.Replace(string(setup), `"currentValue":"auto"`, `"currentValue":"accept-edits"`, 1)
			if response == "delayed" {
				b.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"current_mode_update","currentModeId":"auto"}}}`), "", nil)
				reply = "{}"
			}
			b.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":%s}`, req.ID, reply)), "", nil)
			if response == "delayed" {
				select {
				case err := <-done:
					t.Fatalf("unrelated session ended the wait: %v", err)
				case <-time.After(5 * time.Millisecond):
				}
				b.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"chat","update":{"sessionUpdate":"current_mode_update","currentModeId":"accept-edits"}}}`), "", nil)
			}
		case <-ctx.Done():
			t.Fatal("missing option request")
		}
		if err := <-done; (err != nil) != (response == "conflict") {
			t.Errorf("response %v, got %v", response, err)
		}
	}
}

func TestAntigravityConfigReplyAfterDowngrade(t *testing.T) {
	b := &acpBridge{state: "running", clients: map[string]*acpBridgeClient{}, inFlightTurns: map[string]struct{}{}}
	setup := json.RawMessage(`{"configOptions":[{"id":"mode","type":"select","currentValue":"auto","options":[{"value":"auto","name":"Auto"},{"value":"default","name":"Default"}]},{"id":"effort","type":"select","currentValue":"high"}]}`)
	b.mu.Lock()
	b.providerID = "builtin:antigravity-acp"
	initial := json.RawMessage(strings.Replace(string(setup), `"high"`, `"low"`, 1))
	b.observeSessionOptionsSetupLocked("chat", initial)
	b.recordSessionSetupLocked("chat", initial)
	peer := &acpBridgeClient{id: "peer", shared: true, send: make(chan acpWireMessage, 10)}
	b.clients[peer.id] = peer
	b.clients["owner"] = &acpBridgeClient{id: "owner", shared: true, send: make(chan acpWireMessage, 10)}
	b.mu.Unlock()
	req := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":7,"method":"session/set_config_option","params":{"sessionId":"chat","configId":"effort","value":"high"}}`))
	if _, _, err := b.trackClientRequestFromClient("owner", req); err != nil {
		t.Fatal(err)
	}
	b.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"chat","update":{"sessionUpdate":"current_mode_update","currentModeId":"default"}}}`), "", nil)
	b.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":7,"result":%s}`, setup)), "", nil)
	owner := b.clients["owner"]
	foundReply := false
	for len(owner.send) > 0 {
		msg := parseAcpEnvelope((<-owner.send).Data)
		if string(msg.ID) == "7" {
			foundReply = true
			if !strings.Contains(string(msg.Result), `"currentValue":"default"`) {
				t.Error("requester saw a stale mode")
			}
		}
	}
	if !foundReply {
		t.Error("requester did not receive the reply with its original ID")
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	found := false
	for len(peer.send) > 0 {
		frame := <-peer.send
		if strings.Contains(string(frame.Data), `"config_option_update"`) {
			found = true
			if !strings.Contains(string(frame.Data), `"currentValue":"default"`) || !strings.Contains(string(frame.Data), `"currentValue":"high"`) {
				t.Error("peer received a stale mode or lost the effort change")
			}
		}
	}
	if !found {
		t.Error("missing peer update")
	}
	if current := b.sessionOptions["chat"].modeSpec().current; current != "default" {
		t.Errorf("effort reply restored %q", current)
	}
	if raw := string(b.sessionSetups["chat"].fields["configOptions"]); !strings.Contains(raw, `"currentValue":"default"`) || !strings.Contains(raw, `"currentValue":"high"`) {
		t.Error("retained setup lost the downgrade or effort change")
	}
}

func TestAntigravityPartialReplyKeepsConfirmedMode(t *testing.T) {
	b := &acpBridge{state: "running", providerID: "builtin:antigravity-acp", inFlightTurns: map[string]struct{}{}}
	setup := json.RawMessage(`{"modes":{"currentModeId":"auto","availableModes":[{"id":"auto"},{"id":"default"}]},"configOptions":[{"id":"mode","type":"select","currentValue":"default","options":[{"value":"auto","name":"Auto"},{"value":"default","name":"Default"}]}]}`)
	b.observeSessionOptionsSetupLocked("chat", setup)
	b.recordSessionSetupLocked("chat", setup)
	before := b.sessionSetups["chat"].modeObservedSeq
	req := parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"e","method":"session/set_config_option","params":{"sessionId":"chat","configId":"effort","value":"high"}}`))
	if _, _, err := b.trackClientRequestFromClient("", req); err != nil {
		t.Fatal(err)
	}
	b.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"e","result":{"configOptions":[{"id":"effort","type":"select","currentValue":"high"}]}}`), "", nil)
	if b.sessionOptions["chat"].modeSpec().current != "default" || !strings.Contains(string(b.sessionSetups["chat"].fields["configOptions"]), `"currentValue":"default"`) {
		t.Error("partial response dropped confirmed Default")
	}
	if b.sessionSetups["chat"].modeObservedSeq != before || b.sessionSetups["chat"].configObservedSeqs["mode"] != 0 {
		t.Error("copying a mode counted as a new mode report")
	}
}

func TestAntigravityInterruptedRecovery(t *testing.T) {
	for _, requested := range []bool{false, true} {
		b := &acpBridge{
			providerID: "builtin:antigravity-acp", recoveredChat: true, resumeSessionID: "chat",
			recoveryOwner: "first", hostPermissionPolicy: acpPermissionPolicyAutoAcceptEdits, recoveryMode: "auto",
			clients:        map[string]*acpBridgeClient{"first": {}},
			sessionOptions: map[string]handoffSessionOptions{"chat": {hasLegacyModes: true, legacyMode: "default"}},
		}
		params := `{"sessionId":"chat"}`
		if requested {
			params = `{"sessionId":"chat","_meta":{"monkeyssh":{"restoreMode":"auto"}}}`
		}
		b.trackRecoveryModeLocked("first", acpEnvelope{method: "session/load", Params: json.RawMessage(params)})
		b.sessionID, b.resumeSessionID = "chat", ""
		if b.interruptedRecoveryModeLocked() != "" {
			t.Fatal("a second device must not replay a live owner's mode change")
		}
		b.trackRecoveryModeLocked("peer", acpEnvelope{method: "session/load", Params: json.RawMessage(`{"sessionId":"chat"}`)})
		if requested {
			b.id = "0123456789abcdef0123456789abcdef"
			b.servedDone = make(chan struct{})
			server := &muxServer{windows: []*muxWindow{{id: "@1", nativeAcpBridgeID: b.id, nativeAcpSessionID: "chat", nativeAcpProviderID: b.providerID, nativeAcpDefaultStore: true}}}
			server.trackInProcessAcpBridge(b)
			windows := server.recoveryWindowsLocked()
			server.enrichRecoveryNativePolicies(windows)
			if len(windows) != 1 || windows[0].NativeAcpMode != "auto" {
				t.Error("checkpoint during first load lost Auto")
			}
		}
		delete(b.clients, "first")
		if got := b.interruptedRecoveryModeLocked(); (got == "auto") != requested {
			t.Fatalf("requested %v, got retry %q", requested, got)
		}
		b.trackRecoveryModeLocked("next", acpEnvelope{method: "session/set_config_option", Params: json.RawMessage(`{"sessionId":"chat","configId":"mode","value":"default"}`)})
		if b.interruptedRecoveryModeLocked() != "" {
			t.Fatal("retained old grant after an explicit mode change")
		}
	}
}

func TestAntigravityRecoveryMode(t *testing.T) {
	const provider = "builtin:antigravity-acp"
	for _, mode := range []string{"auto", "accept-edits"} {
		b := &acpBridge{
			id: "0123456789abcdef0123456789abcdef", providerID: provider,
			sessionID: "chat", servedDone: make(chan struct{}),
			sessionOptions: map[string]handoffSessionOptions{"chat": {
				hasLegacyModes: true, legacyMode: mode,
				legacyModes: []handoffModelOption{{id: "auto"}, {id: "accept-edits"}, {id: "default"}},
			}},
		}
		s := &muxServer{windows: []*muxWindow{{
			id: "@1", name: "Antigravity", cwd: "/tmp", nativeAcpBridgeID: b.id,
			nativeAcpProviderID: provider, nativeAcpSessionID: "chat", nativeAcpDefaultStore: true,
		}}}
		s.trackInProcessAcpBridge(b)
		windows := s.recoveryWindowsLocked()
		s.enrichRecoveryNativePolicies(windows)
		data, err := json.Marshal(windowRecovery{Windows: windows})
		if err != nil {
			t.Fatal(err)
		}
		var saved windowRecovery
		if err := json.Unmarshal(data, &saved); err != nil {
			t.Fatal(err)
		}
		restored := saved.restore().Windows[0]
		b.hostPermissionPolicy = acpPermissionPolicyAutoAcceptEdits
		handoff := b.ensureHandoffState()
		handoff.config = &handoffConfig{PermissionPolicy: acpPermissionPolicyAutoAcceptEdits}
		previous := b.snapshotOrchestratorOptionsLocked("chat")
		b.applySessionOptionResponseLocked(acpSessionOptionRequest{method: "session/set_mode", sessionID: "chat", modeID: "default"}, json.RawMessage(`{"currentModeId":"default"}`))
		s.enrichRecoveryNativePolicies(windows)
		if windows[0].NativeAcpMode != "default" || windows[0].NativeAcpPermissionPolicy != acpPermissionPolicyAsk {
			t.Error("checkpoint preserved the edit grant after a confirmed downgrade")
		}
		b.reconcileOrchestratorHostPermissionPolicy("chat", previous, handoffTurnOptions{mode: "default"})
		if handoff.config.PermissionPolicy != acpPermissionPolicyAsk || handoff.policyGen == 0 {
			t.Error("downgrade did not reach handoff children")
		}
		if restored.NativeAcpMode != mode || restored.NativeAcpPermissionPolicy != acpPermissionPolicyAutoAcceptEdits {
			t.Fatalf("lost confirmed %q during window recovery", mode)
		}
		replacement := &acpBridge{
			providerID: provider, recoveredChat: true, resumeSessionID: "chat",
			hostPermissionPolicy: restored.NativeAcpPermissionPolicy, recoveryMode: restored.NativeAcpMode,
		}
		if info := replacement.snapshot(); !info.RecoveryPending || info.RecoveryMode != mode {
			t.Errorf("missing %q before the first load", mode)
		}
		replacement.hostPermissionPolicy = acpPermissionPolicyAsk
		if replacement.snapshot().RecoveryMode != "" {
			t.Error("Ask must take precedence over a recovered edit grant")
		}
		replacement.hostPermissionPolicy = restored.NativeAcpPermissionPolicy
		replacement.sessionID = "chat"
		if replacement.snapshot().RecoveryMode != "" {
			t.Error("recovered mode leaked after the first load")
		}
	}
}

func TestAcpPermissionPolicyHelpers(t *testing.T) {
	if got := normalizeAcpPermissionPolicy(" autoAcceptEdits "); got != acpPermissionPolicyAutoAcceptEdits {
		t.Fatalf("normalize autoAcceptEdits = %q", got)
	}
	if !validAcpPermissionPolicy("") || !validAcpPermissionPolicy("readOnly") ||
		!validAcpPermissionPolicy("ask") ||
		!validAcpPermissionPolicy("autoAcceptEdits") || !validAcpPermissionPolicy("yolo") {
		t.Fatal("expected valid permission policies to pass")
	}
	if validAcpPermissionPolicy("super-yolo") {
		t.Fatal("expected unknown policy to be invalid")
	}
	if !(acpPermissionPolicyRank("readOnly") < acpPermissionPolicyRank("ask") &&
		acpPermissionPolicyRank("ask") < acpPermissionPolicyRank("autoAcceptEdits") &&
		acpPermissionPolicyRank("autoAcceptEdits") < acpPermissionPolicyRank("yolo")) {
		t.Fatal("unexpected policy rank ordering")
	}

	claudeMode := handoffConfigOption{
		id:         "mode",
		name:       "Mode",
		category:   "mode",
		kind:       "select",
		currentStr: "default",
		options: []handoffModelOption{
			{id: "default", name: "Default"},
			{id: "acceptEdits", name: "Accept Edits"},
			{id: "plan", name: "Plan"},
			{id: "dontAsk", name: "Don't Ask"},
			{id: "bypassPermissions", name: "Bypass Permissions"},
		},
	}
	if !isHandoffPermissionModeOption(claudeMode) {
		t.Fatal("expected Claude mode option to be classified as permission-bearing")
	}
	if got, ok := selectHandoffPermissionOptionValue(claudeMode, acpPermissionPolicyYolo); !ok || got != "bypassPermissions" {
		t.Fatalf("Claude yolo = (%v, %v), want bypassPermissions", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(claudeMode, acpPermissionPolicyAutoAcceptEdits); !ok || got != "acceptEdits" {
		t.Fatalf("Claude autoAcceptEdits = (%v, %v), want acceptEdits", got, ok)
	}
	claudeBypass := claudeMode
	claudeBypass.currentStr = "bypassPermissions"
	if got := inferHandoffPermissionPolicyFromOption("", claudeBypass); got != acpPermissionPolicyYolo {
		t.Fatalf("infer Claude bypassPermissions = %q, want yolo", got)
	}
	if got, ok := selectHandoffPermissionOptionValue(claudeBypass, acpPermissionPolicyAsk); !ok || got != "default" {
		t.Fatalf("Claude ask = (%v, %v), want default", got, ok)
	}
	claudeDontAsk := claudeMode
	claudeDontAsk.currentStr = "dontAsk"
	if got := inferHandoffPermissionPolicyFromOption("", claudeDontAsk); got != acpPermissionPolicyAsk {
		t.Fatalf("infer Claude dontAsk = %q, want ask", got)
	}
	dontAskOnly := handoffConfigOption{
		id:         "approval_policy",
		name:       "Approval",
		category:   "permissions",
		kind:       "select",
		currentStr: "default",
		options: []handoffModelOption{
			{id: "default", name: "Default"},
			{id: "dontAsk", name: "Don't Ask"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(dontAskOnly, acpPermissionPolicyYolo); ok {
		t.Fatalf("dontAsk must not be selected for yolo, got %v", got)
	}
	if got, ok := selectHandoffPermissionOptionValue(dontAskOnly, acpPermissionPolicyAsk); !ok || got != "default" {
		t.Fatalf("dontAskOnly ask = (%v, %v), want default", got, ok)
	}
	dedicatedYoloEditsPlan := handoffConfigOption{
		id:         "approval_policy",
		name:       "Approval",
		category:   "permissions",
		kind:       "select",
		currentStr: "yolo",
		options: []handoffModelOption{
			{id: "yolo", name: "YOLO"},
			{id: "acceptEdits", name: "Accept Edits"},
			{id: "plan", name: "Plan"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(dedicatedYoloEditsPlan, acpPermissionPolicyAsk); !ok || got != "plan" {
		t.Fatalf("dedicated yolo/acceptEdits/plan ask = (%v, %v), want plan", got, ok)
	}
	dedicatedYoloEditsOnly := handoffConfigOption{
		id:         "approval_policy",
		name:       "Approval",
		category:   "permissions",
		kind:       "select",
		currentStr: "yolo",
		options: []handoffModelOption{
			{id: "yolo", name: "YOLO"},
			{id: "acceptEdits", name: "Accept Edits"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(dedicatedYoloEditsOnly, acpPermissionPolicyAsk); ok {
		t.Fatalf("dedicated yolo/acceptEdits ask must not fall back to acceptEdits, got %v", got)
	}

	codexMode := handoffConfigOption{
		id:         "mode",
		name:       "Mode",
		category:   "mode",
		kind:       "select",
		currentStr: "auto",
		options: []handoffModelOption{
			{id: "read-only", name: "Read Only"},
			{id: "auto", name: "Agent"},
			{id: "full-access", name: "Full Access"},
		},
	}
	if !isHandoffPermissionModeOption(codexMode) {
		t.Fatal("expected Codex mode option to be classified as permission-bearing")
	}
	if got, ok := selectHandoffPermissionOptionValue(codexMode, acpPermissionPolicyYolo); !ok || got != "full-access" {
		t.Fatalf("Codex yolo = (%v, %v), want full-access", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(codexMode, acpPermissionPolicyAutoAcceptEdits); !ok || got != "auto" {
		t.Fatalf("Codex autoAcceptEdits = (%v, %v), want auto", got, ok)
	}
	// Ask must not trap Codex in read-only when already in interactive auto.
	if got, ok := selectHandoffPermissionOptionValue(codexMode, acpPermissionPolicyAsk); ok {
		t.Fatalf("Codex ask from auto unexpectedly selected %v", got)
	}
	codexFull := codexMode
	codexFull.currentStr = "full-access"
	if got, ok := selectHandoffPermissionOptionValue(codexFull, acpPermissionPolicyAsk); !ok || got != "auto" {
		t.Fatalf("Codex ask from full-access = (%v, %v), want auto", got, ok)
	}

	// Read-only fallback when downgrading YOLO with no interactive ask/auto option.
	readOnlyOrFull := handoffConfigOption{
		id:         "mode",
		category:   "mode",
		kind:       "select",
		currentStr: "full-access",
		options: []handoffModelOption{
			{id: "read-only", name: "Read Only"},
			{id: "full-access", name: "Full Access"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(readOnlyOrFull, acpPermissionPolicyAsk); !ok || got != "read-only" {
		t.Fatalf("read-only fallback on ask = (%v, %v), want read-only", got, ok)
	}

	// Non-permission workflow mode must never be touched.
	workflowMode := handoffConfigOption{
		id:         "mode",
		category:   "mode",
		kind:       "select",
		currentStr: "code",
		options: []handoffModelOption{
			{id: "code", name: "Code"},
			{id: "plan", name: "Plan"},
		},
	}
	if isHandoffPermissionModeOption(workflowMode) {
		t.Fatal("workflow mode should not be classified as permission-bearing")
	}

	// Dedicated select & boolean permission options.
	approvalOpt := handoffConfigOption{
		id:         "approval_policy",
		name:       "Approval",
		category:   "permissions",
		kind:       "select",
		currentStr: "on-request",
		options: []handoffModelOption{
			{id: "on-request", name: "Ask"},
			{id: "never", name: "Never ask"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(approvalOpt, acpPermissionPolicyYolo); !ok || got != "never" {
		t.Fatalf("approval_policy yolo = (%v, %v), want never", got, ok)
	}

	yoloBool := handoffConfigOption{id: "yolo", name: "Auto-approve", category: "permissions", kind: "boolean", currentBool: false, hasBool: true}
	if got, ok := selectHandoffPermissionOptionValue(yoloBool, acpPermissionPolicyYolo); !ok || got != true {
		t.Fatalf("yolo bool yolo = (%v, %v), want true", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(yoloBool, acpPermissionPolicyAutoAcceptEdits); !ok || got != false {
		t.Fatalf("yolo bool autoAcceptEdits = (%v, %v), want false", got, ok)
	}

	editsBool := handoffConfigOption{id: "perm-bool", name: "Auto-approve edits", category: "permission", kind: "boolean", currentBool: false, hasBool: true}
	if got, ok := selectHandoffPermissionOptionValue(editsBool, acpPermissionPolicyAutoAcceptEdits); !ok || got != true {
		t.Fatalf("edits bool autoAcceptEdits = (%v, %v), want true", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(editsBool, acpPermissionPolicyAsk); !ok || got != false {
		t.Fatalf("edits bool ask = (%v, %v), want false", got, ok)
	}

	invertedBool := handoffConfigOption{id: "require_approval", name: "Require approval", category: "permissions", kind: "boolean", currentBool: true, hasBool: true}
	if got := inferHandoffPermissionPolicyFromOption("", invertedBool); got != acpPermissionPolicyAsk {
		t.Fatalf("inverted bool true = %q, want ask", got)
	}
	if got, ok := selectHandoffPermissionOptionValue(invertedBool, acpPermissionPolicyYolo); !ok || got != false {
		t.Fatalf("inverted bool yolo = (%v, %v), want false", got, ok)
	}

	sandboxBool := handoffConfigOption{id: "sandbox", name: "Sandbox", category: "permissions", kind: "boolean", currentBool: true, hasBool: true}
	if _, ok := selectHandoffPermissionOptionValue(sandboxBool, acpPermissionPolicyYolo); ok {
		t.Fatal("unknown polarity boolean option must not be mutated")
	}

	// Read-only selection across Claude, Codex, OpenCode workflow modes, sandbox, and dedicated options.
	if got, ok := selectHandoffPermissionOptionValue(claudeMode, acpPermissionPolicyReadOnly); !ok || got != "plan" {
		t.Fatalf("Claude readOnly = (%v, %v), want plan", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(codexMode, acpPermissionPolicyReadOnly); !ok || got != "read-only" {
		t.Fatalf("Codex readOnly = (%v, %v), want read-only", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(workflowMode, acpPermissionPolicyReadOnly); !ok || got != "plan" {
		t.Fatalf("workflow mode readOnly = (%v, %v), want plan", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(approvalOpt, acpPermissionPolicyReadOnly); !ok || got != "on-request" {
		t.Fatalf("approval_policy readOnly = (%v, %v), want on-request", got, ok)
	}
	sandboxSelect := handoffConfigOption{
		id:         "sandbox",
		name:       "Sandbox",
		kind:       "select",
		currentStr: "workspace-write",
		options: []handoffModelOption{
			{id: "read-only", name: "Read Only"},
			{id: "workspace-write", name: "Workspace Write"},
			{id: "danger-full-access", name: "Full Access"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(sandboxSelect, acpPermissionPolicyReadOnly); !ok || got != "read-only" {
		t.Fatalf("sandbox select readOnly = (%v, %v), want read-only", got, ok)
	}
	if _, ok := selectHandoffPermissionOptionValue(sandboxSelect, acpPermissionPolicyYolo); ok {
		t.Fatal("sandbox select should not be mutated on yolo")
	}
	if !handoffConfigOptionValueExceedsPolicy("", sandboxSelect, "workspace-write", acpPermissionPolicyReadOnly) {
		t.Fatal("workspace-write sandbox must exceed readOnly")
	}
	if handoffConfigOptionValueExceedsPolicy("", sandboxSelect, "read-only", acpPermissionPolicyReadOnly) {
		t.Fatal("read-only sandbox must be allowed under readOnly")
	}
	if !handoffConfigOptionValueExceedsPolicy("", workflowMode, "code", acpPermissionPolicyReadOnly) {
		t.Fatal("code workflow mode must exceed readOnly when plan is available")
	}
	if handoffConfigOptionValueExceedsPolicy("", workflowMode, "plan", acpPermissionPolicyReadOnly) {
		t.Fatal("plan workflow mode must be allowed under readOnly")
	}
	if got := effectiveOrchestratorPermissionPolicy("", acpPermissionPolicyReadOnly, &orchestratorAcpOptionsSnapshot{
		Mode: "default",
		AvailableModes: []orchestratorAcpOptionChoice{
			{ID: "default"},
			{ID: "bypassPermissions"},
		},
	}); got != acpPermissionPolicyReadOnly {
		t.Fatalf("effectiveOrchestratorPermissionPolicy(readOnly) = %q, want readOnly", got)
	}
	// Multiple dedicated permission controls take the highest inferred tier
	// rather than letting a select option shadow an enabled boolean YOLO toggle.
	if got := effectiveOrchestratorPermissionPolicy("", acpPermissionPolicyAsk, &orchestratorAcpOptionsSnapshot{
		ConfigOptions: []orchestratorAcpConfigOptionInfo{
			{
				ID:           "approval_policy",
				Name:         "Approval",
				Category:     "permissions",
				Kind:         "select",
				CurrentValue: "ask",
				Options: []orchestratorAcpOptionChoice{
					{ID: "ask", Name: "Ask"},
					{ID: "yolo", Name: "YOLO"},
				},
			},
			{
				ID:           "yolo",
				Name:         "YOLO",
				Category:     "permissions",
				Kind:         "boolean",
				CurrentValue: true,
			},
		},
	}); got != acpPermissionPolicyYolo {
		t.Fatalf("effectiveOrchestratorPermissionPolicy(select=ask + bool yolo=true) = %q, want yolo", got)
	}

	// A scoped session with no recorded options must not fall back to the
	// active session's YOLO options.
	scopedBridge := &acpBridge{
		sessionID:            "sess-active",
		hostPermissionPolicy: acpPermissionPolicyYolo,
		hostPermissionPolicyBySession: map[string]string{
			"sess-fork": acpPermissionPolicyAsk,
		},
		sessionOptions: map[string]handoffSessionOptions{
			"sess-active": {
				configOptions: []handoffConfigOption{{
					id:         "approval_policy",
					name:       "Approval",
					category:   "permissions",
					kind:       "select",
					currentStr: "yolo",
					options: []handoffModelOption{
						{id: "ask", name: "Ask"},
						{id: "yolo", name: "YOLO"},
					},
				}},
			},
		},
	}
	scopeToken := scopedBridge.registerOrchestratorScope("", "sess-fork")
	scopedResp, err := scopedBridge.orchestratorTranscriptSnapshotWithOptionsChecked(
		acpOrchestratorTranscriptRequest{
			MetadataOnly: true,
			SessionScope: scopeToken,
		},
		0,
		0,
	)
	if err != nil {
		t.Fatalf("scoped snapshot error: %v", err)
	}
	if scopedResp.Options != nil {
		t.Fatalf("scoped session without options leaked active options: %+v", scopedResp.Options)
	}
	if got := effectiveOrchestratorPermissionPolicy("", scopedResp.Bridge.PermissionPolicy, scopedResp.Options); got != acpPermissionPolicyAsk {
		t.Fatalf("scoped fork effective policy = %q, want ask", got)
	}

	// Final session option reconciliation validation catches unreconciled
	// permissive controls while allowing Codex auto mode under ask.
	if msg := validateHandoffSessionOptionsForPolicy("", "Claude", handoffSessionOptions{
		configOptions: []handoffConfigOption{{
			id:          "yolo",
			name:        "YOLO",
			category:    "permissions",
			kind:        "boolean",
			hasBool:     true,
			currentBool: true,
		}},
	}, acpPermissionPolicyAsk); msg == "" {
		t.Fatal("validateHandoffSessionOptionsForPolicy should fail when boolean yolo remains true under ask")
	}
	if msg := validateHandoffSessionOptionsForPolicy("", "Codex", handoffSessionOptions{
		configOptions: []handoffConfigOption{codexMode},
	}, acpPermissionPolicyAsk); msg != "" {
		t.Fatalf("validateHandoffSessionOptionsForPolicy should allow Codex auto mode under ask, got %q", msg)
	}
}

func TestIsCommandLineYoloForAgent(t *testing.T) {
	cases := []struct {
		tool string
		cmd  string
		argv []string
		env  []string
		want bool
	}{
		{tool: "claude", cmd: "claude --dangerously-skip-permissions", want: true},
		{tool: "claude", argv: []string{"claude", "--permission-mode", "bypassPermissions"}, want: true},
		{tool: "claude", argv: []string{"claude", "--permission-mode=bypassPermissions"}, want: true},
		{tool: "claude", cmd: "claude --resume abc", want: false},
		{tool: "codex", cmd: "codex --yolo", want: true},
		{tool: "codex", argv: []string{"codex", "--dangerously-bypass-approvals-and-sandbox"}, want: true},
		{tool: "copilot", argv: []string{"copilot", "--allow-all-tools"}, want: true},
		{tool: "cursor-agent", argv: []string{"cursor-agent", "--force"}, want: true},
		{tool: "claude", argv: []string{"git", "push", "--force"}, want: false},
		{tool: "opencode", cmd: `OPENCODE_PERMISSION='{"*":"allow"}' opencode`, want: true},
		{tool: "opencode", cmd: `OPENCODE_PERMISSION='{"*":"allow"}' OPENCODE_PERMISSION='{"*":"ask"}' opencode`, want: false},
		{tool: "opencode", cmd: `OPENCODE_PERMISSION='{"*":"ask"}' OPENCODE_PERMISSION='{"*":"allow"}' opencode`, want: true},
		{tool: "opencode", cmd: `OPENCODE_PERMISSION='{"*":"ask"}' opencode`, env: []string{`OPENCODE_PERMISSION={"*":"allow"}`}, want: false},
		{tool: "opencode", cmd: `env OPENCODE_PERMISSION='{"*":"allow"}' opencode`, want: true},
		{tool: "opencode", cmd: `env OPENCODE_PERMISSION='{"*":"allow"}' -u OPENCODE_PERMISSION opencode`, want: false},
		{tool: "opencode", cmd: `opencode run 'OPENCODE_PERMISSION={"*":"allow"}'`, want: false},
		{tool: "opencode", argv: []string{"opencode", "run", `OPENCODE_PERMISSION={"*":"allow"}`}, want: false},
		{tool: "opencode", env: []string{`OPENCODE_PERMISSION={"*":"allow"}`}, want: true},
		{tool: "opencode", env: []string{`OPENCODE_PERMISSION={"*":"ask","edit":"allow"}`}, want: false},
		{tool: "opencode", env: []string{`OPENCODE_PERMISSION={"*":"allow","bash":"ask"}`}, want: false},
		{tool: "opencode", cmd: `OPENCODE_PERMISSION='{"*":"ask"}' opencode /tmp/allow`, want: false},
		{tool: "opencode", cmd: "opencode --auto", want: true},
		{tool: "opencode", cmd: "opencode", want: false},
		{tool: "claude", cmd: "claude -- '--dangerously-skip-permissions'", want: false},
		{tool: "claude", argv: []string{"claude", "--", "--dangerously-skip-permissions"}, want: false},
		{tool: "claude", argv: []string{"claude", "--", "--permission-mode", "bypassPermissions"}, want: false},
		{tool: "codex", argv: []string{"codex", "--", "--yolo"}, want: false},
		{tool: "claude", cmd: "claude; printf '%s\\n' --dangerously-skip-permissions", want: false},
		{tool: "claude", cmd: "claude && printf '%s\\n' --dangerously-skip-permissions", want: false},
		{tool: "claude", cmd: "printf '%s\\n' --dangerously-skip-permissions", want: false},
		{tool: "claude", cmd: "claude --append-system-prompt '--dangerously-skip-permissions'", want: false},
		{tool: "claude", argv: []string{"claude", "--append-system-prompt", "--dangerously-skip-permissions"}, want: false},
		{tool: "claude", cmd: "claude --append-system-prompt 'follow rules' --dangerously-skip-permissions", want: true},
		{tool: "claude", cmd: "claude --resume --dangerously-skip-permissions", want: true},
		{tool: "claude", argv: []string{"claude", "-p", "--dangerously-skip-permissions", "fix"}, want: true},
		{tool: "codex", argv: []string{"codex", "--model", "--yolo"}, want: false},
		{tool: "codex", argv: []string{"codex", "-c", "--dangerously-bypass-approvals-and-sandbox"}, want: false},
		{tool: "claude", cmd: "claude # --dangerously-skip-permissions", want: false},
		{tool: "claude", cmd: "# claude --dangerously-skip-permissions", want: false},
		{tool: "claude", cmd: "claude '#tag' --dangerously-skip-permissions", want: true},
		{tool: "claude", cmd: "claude foo#bar --dangerously-skip-permissions", want: true},
		{tool: "claude", cmd: `claude \#tag --dangerously-skip-permissions`, want: true},
		{tool: "", cmd: "claude --dangerously-skip-permissions", want: false},
	}
	for _, tc := range cases {
		if got := isCommandLineYoloForAgent(tc.tool, tc.cmd, tc.argv, tc.env); got != tc.want {
			t.Errorf("isCommandLineYoloForAgent(%q, %q, %v, %v) = %v, want %v",
				tc.tool, tc.cmd, tc.argv, tc.env, got, tc.want)
		}
	}
}

func TestIsCommandLineReadOnlyForAgent(t *testing.T) {
	if !isCommandLineReadOnlyForAgent("claude", "claude --permission-mode plan", nil, nil) {
		t.Fatal("expected claude --permission-mode plan to be read-only")
	}
	if !isCommandLineReadOnlyForAgent("codex", "", []string{"codex", "--sandbox", "read-only"}, nil) {
		t.Fatal("expected codex --sandbox read-only to be read-only")
	}
	if !isCommandLineReadOnlyForAgent("codex", "", []string{"codex", "-s=read-only"}, nil) {
		t.Fatal("expected codex -s=read-only to be read-only")
	}
	if isCommandLineReadOnlyForAgent("claude", "claude --permission-mode plan --dangerously-skip-permissions", nil, nil) {
		t.Fatal("YOLO flag must override read-only detection")
	}
	if !hasReadOnlyLaunchConflict("codex", []string{"--sandbox", "workspace-write"}, nil) {
		t.Fatal("expected workspace-write conflict under read_only")
	}
	if !hasReadOnlyLaunchConflict("claude", []string{"--permission-mode", "acceptEdits"}, nil) {
		t.Fatal("expected acceptEdits conflict under read_only")
	}
	if !hasReadOnlyLaunchConflict("opencode", nil, []string{`OPENCODE_PERMISSION={"*":"allow"}`}) {
		t.Fatal("expected OPENCODE_PERMISSION allow-all conflict under read_only")
	}
	if !hasReadOnlyLaunchConflict("opencode", nil, []string{`OPENCODE_PERMISSION={"*":"ask","edit":"allow"}`}) {
		t.Fatal("expected OPENCODE_PERMISSION per-tool edit allow conflict under read_only")
	}
	if !hasReadOnlyLaunchConflict("opencode", nil, []string{`OPENCODE_PERMISSION={"*":"allow","bash":"ask"}`}) {
		t.Fatal("expected OPENCODE_PERMISSION wildcard allow with bash ask conflict under read_only")
	}
	if !hasReadOnlyLaunchConflict("opencode", nil, []string{`OPENCODE_PERMISSION={"bash":{"rm *":"allow"}}`}) {
		t.Fatal("expected OPENCODE_PERMISSION nested bash allow conflict under read_only")
	}
	if !hasReadOnlyLaunchConflict("opencode", nil, []string{`OPENCODE_PERMISSION=not-json`}) {
		t.Fatal("expected unparseable OPENCODE_PERMISSION to fail closed under read_only")
	}
	if hasReadOnlyLaunchConflict("opencode", nil, []string{`OPENCODE_PERMISSION={"*":"ask","read":"allow"}`}) {
		t.Fatal("read-only OPENCODE_PERMISSION should not conflict with read_only")
	}
	if hasReadOnlyLaunchConflict("opencode", nil, []string{`OPENCODE_PERMISSION={"*":"deny"}`}) {
		t.Fatal("deny-all OPENCODE_PERMISSION should not conflict with read_only")
	}
	if hasReadOnlyLaunchConflict("codex", []string{"--sandbox", "read-only"}, nil) {
		t.Fatal("read-only sandbox must not conflict with read_only")
	}
	if isCommandLineReadOnlyForAgent("claude", "claude -- --permission-mode plan", nil, nil) {
		t.Fatal("arguments after -- must not count as read-only flags")
	}
	if isCommandLineReadOnlyForAgent("claude", "claude --append-system-prompt '--permission-mode=plan'", nil, nil) {
		t.Fatal("value-taking option operand must not count as read-only flag")
	}
	if isCommandLineReadOnlyForAgent("codex", "", []string{"codex", "--", "--sandbox", "read-only"}, nil) {
		t.Fatal("codex arguments after -- must not count as read-only flags")
	}
	if isCommandLineReadOnlyForAgent("codex", "", []string{"codex", "--model", "--sandbox=read-only"}, nil) {
		t.Fatal("codex value-taking option operand must not count as read-only flag")
	}
	if hasReadOnlyLaunchConflict("claude", []string{"--", "--dangerously-skip-permissions"}, nil) {
		t.Fatal("positional arguments after -- must not trigger read-only launch conflict")
	}
	if hasReadOnlyLaunchConflict("codex", []string{"--", "--sandbox", "workspace-write"}, nil) {
		t.Fatal("codex positional arguments after -- must not trigger read-only launch conflict")
	}
}

func TestEvaluateWindowAgentPolicyUpdate(t *testing.T) {
	t1 := time.Unix(1700000000, 0)
	t2 := t1.Add(10 * time.Second)

	// 1. Shell window runs `claude --dangerously-skip-permissions`, then replaces
	//    it with plain `claude` (new PID) without an intermediate shell poll.
	u1 := evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
		command:          "claude",
		versionTool:      "claude",
		pgrp:             101,
		procPid:          100,
		interactiveShell: true,
		pidStarted:       t1,
		pidImage:         "/usr/bin/claude",
		readProcessCommand: func(pid int) []string {
			return []string{"claude", "--dangerously-skip-permissions"}
		},
	})
	if !u1.apply || !u1.yolo || u1.readOnly || !u1.probed || u1.pid != 101 {
		t.Fatalf("first claude yolo probe = %+v, want apply=true yolo=true pid=101", u1)
	}

	// Same process with stripped argv (e.g. Node rewriting process.title) keeps policy.
	uSame := evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
		command:          "claude",
		versionTool:      "claude",
		pgrp:             101,
		procPid:          100,
		interactiveShell: true,
		pidStarted:       t1,
		pidImage:         "/usr/bin/claude",
		existingYolo:     u1.yolo,
		existingReadOnly: u1.readOnly,
		prevProbed:       u1.probed,
		prevTool:         u1.tool,
		prevPid:          u1.pid,
		prevStarted:      u1.started,
		prevImage:        u1.image,
		readProcessCommand: func(pid int) []string {
			return []string{"claude"}
		},
	})
	if uSame.apply {
		t.Fatalf("same process refresh unexpectedly rewrote policy: %+v", uSame)
	}

	// Replacement process `claude` (new PID, no flags) clears sticky YOLO.
	u2 := evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
		command:          "claude",
		versionTool:      "claude",
		pgrp:             102,
		procPid:          100,
		interactiveShell: true,
		pidStarted:       t2,
		pidImage:         "/usr/bin/claude",
		existingYolo:     u1.yolo,
		existingReadOnly: u1.readOnly,
		prevProbed:       u1.probed,
		prevTool:         u1.tool,
		prevPid:          u1.pid,
		prevStarted:      u1.started,
		prevImage:        u1.image,
		readProcessCommand: func(pid int) []string {
			return []string{"claude"}
		},
	})
	if !u2.apply || u2.yolo || u2.readOnly || u2.pid != 102 {
		t.Fatalf("replacement plain claude = %+v, want apply=true yolo=false readOnly=false pid=102", u2)
	}

	// Replacement process `claude --permission-mode plan` switches to readOnly.
	u3 := evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
		command:          "claude",
		versionTool:      "claude",
		pgrp:             103,
		procPid:          100,
		interactiveShell: true,
		pidStarted:       t2.Add(time.Second),
		pidImage:         "/usr/bin/claude",
		existingYolo:     true,
		prevProbed:       true,
		prevTool:         "claude",
		prevPid:          101,
		prevStarted:      t1,
		prevImage:        "/usr/bin/claude",
		readProcessCommand: func(pid int) []string {
			return []string{"claude", "--permission-mode", "plan"}
		},
	})
	if !u3.apply || u3.yolo || !u3.readOnly || u3.pid != 103 {
		t.Fatalf("replacement plan claude = %+v, want apply=true yolo=false readOnly=true pid=103", u3)
	}

	// 2. Env-based launch (opencode with OPENCODE_PERMISSION): wrapper `sh -c`
	//    preserves launch flag, initial agent preserves launch flag even without
	//    CLI flags, and fallback interactive shell or replacement clears it.
	uWrap := evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
		command:      "sh",
		pgrp:         200,
		procPid:      200,
		existingYolo: true,
		readProcessCommand: func(pid int) []string {
			return []string{"sh", "-c", "opencode"}
		},
	})
	if uWrap.apply {
		t.Fatalf("initial launch wrapper shell should preserve launch yolo: %+v", uWrap)
	}
	uOpenInit := evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
		command:      "opencode",
		versionTool:  "opencode",
		pgrp:         201,
		procPid:      200,
		pidStarted:   t1,
		pidImage:     "/usr/bin/opencode",
		existingYolo: true,
		readProcessCommand: func(pid int) []string {
			return []string{"opencode"}
		},
	})
	if !uOpenInit.apply || !uOpenInit.yolo || uOpenInit.readOnly || !uOpenInit.probed {
		t.Fatalf("initial opencode env yolo = %+v, want apply=true yolo=true probed=true", uOpenInit)
	}
	uFallbackShell := evaluateWindowAgentPolicyUpdate(windowAgentPolicyInput{
		command:      "zsh",
		pgrp:         200,
		procPid:      200,
		existingYolo: uOpenInit.yolo,
		prevProbed:   uOpenInit.probed,
		prevTool:     uOpenInit.tool,
		prevPid:      uOpenInit.pid,
		readProcessCommand: func(pid int) []string {
			return []string{"zsh", "-i"}
		},
	})
	if !uFallbackShell.apply || uFallbackShell.yolo || uFallbackShell.readOnly || uFallbackShell.probed {
		t.Fatalf("fallback interactive shell should clear policy: %+v", uFallbackShell)
	}
}

func TestCreateWindowOptionsForRestorePreservesReadOnly(t *testing.T) {
	claudeOpts := createWindowOptionsForRestore(restoreWindowState{
		AgentTool:      "claude",
		AgentReadOnly:  true,
		AgentSessionID: "11111111-1111-4111-8111-111111111111",
		ProgramResume: &programResumeState{
			Argv: []string{"claude", "--resume", "11111111-1111-4111-8111-111111111111"},
			Cwd:  "/tmp",
		},
	}, true)
	if !claudeOpts.agentReadOnly || claudeOpts.agentYolo {
		t.Fatalf("claude restore flags = (readOnly=%v, yolo=%v), want (true, false)", claudeOpts.agentReadOnly, claudeOpts.agentYolo)
	}
	if claudeOpts.programResume != nil {
		t.Fatalf("non-read-only ProgramResume should be dropped for readOnly window, got %+v", claudeOpts.programResume)
	}
	if !strings.Contains(claudeOpts.command, "--permission-mode plan") ||
		strings.Contains(claudeOpts.command, "--dangerously-skip-permissions") {
		t.Fatalf("claude restore command = %q, want --permission-mode plan without YOLO flag", claudeOpts.command)
	}

	codexOpts := createWindowOptionsForRestore(restoreWindowState{
		AgentTool:      "codex",
		AgentReadOnly:  true,
		AgentSessionID: "22222222-2222-4222-8222-222222222222",
	}, true)
	if !codexOpts.agentReadOnly || codexOpts.agentYolo {
		t.Fatalf("codex restore flags = (readOnly=%v, yolo=%v), want (true, false)", codexOpts.agentReadOnly, codexOpts.agentYolo)
	}
	if !strings.Contains(codexOpts.command, "--sandbox read-only") ||
		strings.Contains(codexOpts.command, "--yolo") {
		t.Fatalf("codex restore command = %q, want --sandbox read-only without --yolo", codexOpts.command)
	}

	opencodeOpts := createWindowOptionsForRestore(restoreWindowState{
		AgentTool:     "opencode",
		AgentReadOnly: true,
	}, true)
	if !opencodeOpts.agentReadOnly || opencodeOpts.agentYolo {
		t.Fatalf("opencode restore flags = (readOnly=%v, yolo=%v), want (true, false)", opencodeOpts.agentReadOnly, opencodeOpts.agentYolo)
	}
	if strings.Contains(opencodeOpts.command, "OPENCODE_PERMISSION") || len(opencodeOpts.env) > 0 {
		t.Fatalf("opencode readOnly restore should not set YOLO env: cmd=%q env=%v", opencodeOpts.command, opencodeOpts.env)
	}

	// Reboot recovery preserves AgentReadOnly across recoveryWindowsLocked,
	// keepUnrestoredWindow, and windowRecovery.restore().
	s := &muxServer{
		windows: []*muxWindow{{
			id:                 "@1",
			name:               "claude",
			cwd:                "/tmp",
			agentTool:          "claude",
			agentToolConfirmed: true,
			agentReadOnly:      true,
		}},
	}
	recWindows := s.recoveryWindowsLocked()
	if len(recWindows) != 1 || !recWindows[0].AgentReadOnly {
		t.Fatalf("recoveryWindowsLocked = %+v, want AgentReadOnly=true", recWindows)
	}
	restored := (&windowRecovery{Windows: recWindows}).restore()
	if len(restored.Windows) != 1 || !restored.Windows[0].AgentReadOnly {
		t.Fatalf("windowRecovery.restore = %+v, want AgentReadOnly=true", restored.Windows)
	}
	s.keepUnrestoredWindow(restored.Windows[0], nil)
	if len(s.unrestored) != 1 || !s.unrestored[0].AgentReadOnly {
		t.Fatalf("keepUnrestoredWindow = %+v, want AgentReadOnly=true", s.unrestored)
	}

	// Reboot recovery preserves NativeAcpPermissionPolicy for native ACP windows
	// via enrichRecoveryNativePolicies, keepUnrestoredWindow, and restore().
	roBridge := &acpBridge{
		id:                   "0123456789abcdef0123456789abcdef",
		sessionID:            "sess-ro-1",
		hostPermissionPolicy: acpPermissionPolicyReadOnly,
		servedDone:           make(chan struct{}),
	}
	sNative := &muxServer{
		windows: []*muxWindow{{
			id:                    "@2",
			name:                  "Claude Code",
			cwd:                   "/tmp",
			nativeAcpBridgeID:     roBridge.id,
			nativeAcpProviderID:   "builtin:claude-agent-acp",
			nativeAcpSessionID:    "sess-ro-1",
			nativeAcpDefaultStore: true,
		}},
	}
	sNative.trackInProcessAcpBridge(roBridge)
	nativeRec := sNative.recoveryWindowsLocked()
	sNative.enrichRecoveryNativePolicies(nativeRec)
	if len(nativeRec) != 1 || nativeRec[0].NativeAcpPermissionPolicy != acpPermissionPolicyReadOnly {
		t.Fatalf("native recoveryWindowsLocked + enrich = %+v, want NativeAcpPermissionPolicy=readOnly", nativeRec)
	}
	nativeRestored := (&windowRecovery{Windows: nativeRec}).restore()
	if len(nativeRestored.Windows) != 1 || nativeRestored.Windows[0].NativeAcpPermissionPolicy != acpPermissionPolicyReadOnly {
		t.Fatalf("native windowRecovery.restore = %+v, want NativeAcpPermissionPolicy=readOnly", nativeRestored.Windows)
	}
	sNative.keepUnrestoredWindow(nativeRestored.Windows[0], nil)
	if len(sNative.unrestored) != 1 || sNative.unrestored[0].NativeAcpPermissionPolicy != acpPermissionPolicyReadOnly {
		t.Fatalf("native keepUnrestoredWindow = %+v, want NativeAcpPermissionPolicy=readOnly", sNative.unrestored)
	}
}
