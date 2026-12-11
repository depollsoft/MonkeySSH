package main

import (
	"bytes"
	"encoding/json"
	"slices"
	"strings"
)

const acpCustomInstructionsMaxSessions = 128

type acpCustomInstructionsMode int

const (
	acpCustomInstructionsNone acpCustomInstructionsMode = iota
	acpCustomInstructionsSessionSetup
	acpCustomInstructionsPromptPending
	acpCustomInstructionsPromptInFlight
	acpCustomInstructionsPromptDelivered
)

type acpCustomInstructionsState struct {
	mode            acpCustomInstructionsMode
	cwd             string
	text            string
	promptRequestID string
}

type acpCustomInstructionsBridgeState struct {
	deliveredViaEnv bool
	pendingSetup    map[string]acpCustomInstructionsState
	sessions        map[string]acpCustomInstructionsState
	sessionOrder    []string
	promptSession   map[string]string // prompt requestID -> sessionID
}

// acpInitializeSupportsSystemPrompt reports whether an ACP initialize result
// advertises the standard session `systemPrompt` capability (append mode).
func acpInitializeSupportsSystemPrompt(raw json.RawMessage) bool {
	if len(bytes.TrimSpace(raw)) == 0 {
		return false
	}
	if isAcpV2InitializeResult(raw) {
		var parsed struct {
			Capabilities struct {
				Session map[string]json.RawMessage `json:"session"`
			} `json:"capabilities"`
		}
		if json.Unmarshal(raw, &parsed) != nil || parsed.Capabilities.Session == nil {
			return false
		}
		return acpCapabilityFlagEnabled(parsed.Capabilities.Session["systemPrompt"])
	}
	var parsed struct {
		AgentCapabilities struct {
			SessionCapabilities map[string]json.RawMessage `json:"sessionCapabilities"`
		} `json:"agentCapabilities"`
	}
	if json.Unmarshal(raw, &parsed) != nil || parsed.AgentCapabilities.SessionCapabilities == nil {
		return false
	}
	return acpCapabilityFlagEnabled(parsed.AgentCapabilities.SessionCapabilities["systemPrompt"])
}

// acpInitializeSupportsAntigravitySystemPrompt reports whether an ACP
// initialize result advertises Antigravity's `_meta.antigravity.systemPrompt`
// append capability.
func acpInitializeSupportsAntigravitySystemPrompt(raw json.RawMessage) bool {
	if len(bytes.TrimSpace(raw)) == 0 {
		return false
	}
	var parsed struct {
		AgentCapabilities struct {
			Meta map[string]json.RawMessage `json:"_meta"`
		} `json:"agentCapabilities"`
		Capabilities struct {
			Meta map[string]json.RawMessage `json:"_meta"`
		} `json:"capabilities"`
	}
	if json.Unmarshal(raw, &parsed) != nil {
		return false
	}
	for _, meta := range []map[string]json.RawMessage{
		parsed.Capabilities.Meta,
		parsed.AgentCapabilities.Meta,
	} {
		rawAg, ok := meta["antigravity"]
		if !ok || !acpHasNonEmptyJSON(rawAg) {
			continue
		}
		var ag struct {
			SystemPrompt map[string]json.RawMessage `json:"systemPrompt"`
		}
		if json.Unmarshal(rawAg, &ag) == nil && ag.SystemPrompt != nil {
			if acpCapabilityFlagEnabled(ag.SystemPrompt["append"]) {
				return true
			}
		}
	}
	return false
}

// acpSystemPromptText extracts the joined text content from an ACP
// `systemPrompt` object, returning "" when absent or empty.
func acpSystemPromptText(raw json.RawMessage) string {
	if !acpHasNonEmptyJSON(raw) {
		return ""
	}
	var sp struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
	}
	if json.Unmarshal(raw, &sp) != nil {
		return ""
	}
	parts := make([]string, 0, len(sp.Content))
	for _, block := range sp.Content {
		if block.Type == "text" && strings.TrimSpace(block.Text) != "" {
			parts = append(parts, block.Text)
		}
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

// mergeAcpSystemPromptParam adds text as an appended text block to an ACP
// `systemPrompt` field, preserving any caller-supplied mode and content.
func mergeAcpSystemPromptParam(existing json.RawMessage, text string) (json.RawMessage, error) {
	block := map[string]any{
		"type": "text",
		"text": text,
	}
	if !acpHasNonEmptyJSON(existing) {
		return json.Marshal(map[string]any{
			"mode":    "append",
			"content": []any{block},
		})
	}
	var sp map[string]json.RawMessage
	if json.Unmarshal(existing, &sp) != nil || sp == nil {
		return json.Marshal(map[string]any{
			"mode":    "append",
			"content": []any{block},
		})
	}
	var content []json.RawMessage
	if rawContent, ok := sp["content"]; ok && acpHasNonEmptyJSON(rawContent) {
		if json.Unmarshal(rawContent, &content) != nil {
			content = nil
		}
	}
	encodedBlock, err := json.Marshal(block)
	if err != nil {
		return nil, err
	}
	content = append(content, encodedBlock)
	encodedContent, err := json.Marshal(content)
	if err != nil {
		return nil, err
	}
	if !acpHasNonEmptyJSON(sp["mode"]) {
		sp["mode"] = json.RawMessage(`"append"`)
	}
	sp["content"] = encodedContent
	return json.Marshal(sp)
}

// injectAntigravitySystemPromptMeta merges text into
// `_meta.antigravity.systemPrompt.append`, preserving all unrelated metadata.
func injectAntigravitySystemPromptMeta(existingMeta json.RawMessage, text string) json.RawMessage {
	meta := map[string]json.RawMessage{}
	if acpHasNonEmptyJSON(existingMeta) {
		if json.Unmarshal(existingMeta, &meta) != nil || meta == nil {
			meta = map[string]json.RawMessage{}
		}
	}
	ag := map[string]json.RawMessage{}
	if rawAg, ok := meta["antigravity"]; ok && acpHasNonEmptyJSON(rawAg) {
		if json.Unmarshal(rawAg, &ag) != nil || ag == nil {
			ag = map[string]json.RawMessage{}
		}
	}
	sp := map[string]json.RawMessage{}
	if rawSp, ok := ag["systemPrompt"]; ok && acpHasNonEmptyJSON(rawSp) {
		if json.Unmarshal(rawSp, &sp) != nil || sp == nil {
			sp = map[string]json.RawMessage{}
		}
	}
	combined := text
	if rawAppend, ok := sp["append"]; ok && acpHasNonEmptyJSON(rawAppend) {
		var prev string
		if json.Unmarshal(rawAppend, &prev) == nil && strings.TrimSpace(prev) != "" {
			combined = strings.TrimSpace(prev) + "\n\n" + text
		}
	}
	encodedAppend, err := json.Marshal(combined)
	if err != nil {
		return existingMeta
	}
	sp["append"] = encodedAppend
	encodedSp, err := json.Marshal(sp)
	if err != nil {
		return existingMeta
	}
	ag["systemPrompt"] = encodedSp
	encodedAg, err := json.Marshal(ag)
	if err != nil {
		return existingMeta
	}
	meta["antigravity"] = encodedAg
	encodedMeta, err := json.Marshal(meta)
	if err != nil {
		return existingMeta
	}
	return encodedMeta
}

// withAcpBridgeCustomInstructionsEnv injects provider-native custom
// instruction environment variables at ACP subprocess launch for providers
// that consume them (Copilot CLI and OpenCode).
func withAcpBridgeCustomInstructionsEnv(
	providerID string,
	cwd string,
	env []string,
) ([]string, bool) {
	if providerID == anyAgentProviderID {
		return env, false
	}
	tool := nativeAgentToolForProvider(providerID)
	if tool != "copilot" && tool != "opencode" {
		return env, false
	}
	bundle := resolveCustomInstructions(cwd, env)
	if !bundle.HasInstructions() {
		return env, false
	}
	switch tool {
	case "copilot":
		dir, err := runtimeDirectory()
		if err != nil {
			return env, false
		}
		merged, err := withCopilotCustomInstructionsEnv(env, dir, bundle)
		if err != nil {
			return env, false
		}
		return merged, true
	case "opencode":
		merged, err := withOpenCodeCustomInstructionsEnv(env, bundle)
		if err != nil {
			return env, false
		}
		return merged, true
	default:
		return env, false
	}
}

func (b *acpBridge) ensureCustomInstructionsLocked() *acpCustomInstructionsBridgeState {
	if b.customInstructions == nil {
		b.customInstructions = &acpCustomInstructionsBridgeState{}
	}
	return b.customInstructions
}

func (b *acpBridge) recordCustomInstructionsSessionLocked(sessionID string, state acpCustomInstructionsState) {
	if !validAcpSessionID(sessionID) {
		return
	}
	ci := b.ensureCustomInstructionsLocked()
	if ci.sessions == nil {
		ci.sessions = make(map[string]acpCustomInstructionsState)
	}
	if _, exists := ci.sessions[sessionID]; !exists {
		for len(ci.sessionOrder) >= acpCustomInstructionsMaxSessions {
			oldest := ci.sessionOrder[0]
			ci.sessionOrder = ci.sessionOrder[1:]
			delete(ci.sessions, oldest)
		}
		ci.sessionOrder = append(ci.sessionOrder, sessionID)
	}
	ci.sessions[sessionID] = state
}

// injectCustomInstructionsForSessionSetup attaches MonkeyMux custom
// instructions to ACP session setup requests when the provider advertises
// native systemPrompt (or Antigravity _meta.antigravity.systemPrompt) support,
// and otherwise arms first-prompt fallback delivery for that session.
func (b *acpBridge) injectCustomInstructionsForSessionSetup(
	raw json.RawMessage,
	method string,
	requestID string,
) json.RawMessage {
	b.mu.Lock()
	deliveredViaEnv := b.customInstructions != nil && b.customInstructions.deliveredViaEnv
	initResult := b.initializeResult
	bridgeCwd := b.cwd
	b.mu.Unlock()
	if deliveredViaEnv {
		return raw
	}

	var msg map[string]json.RawMessage
	if json.Unmarshal(raw, &msg) != nil {
		return raw
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(msg["params"], &params) != nil || params == nil {
		return raw
	}

	cwd := bridgeCwd
	if rawCwd, ok := params["cwd"]; ok && acpHasNonEmptyJSON(rawCwd) {
		var parsedCwd string
		if json.Unmarshal(rawCwd, &parsedCwd) == nil && strings.TrimSpace(parsedCwd) != "" {
			cwd = parsedCwd
		}
	}

	sessionID := ""
	if method == "session/load" || method == "session/resume" {
		sessionID = acpSessionID(msg["params"])
	}

	b.mu.Lock()
	hasExisting := false
	if sessionID != "" && b.customInstructions != nil {
		_, hasExisting = b.customInstructions.sessions[sessionID]
	}
	inFlight := sessionID != "" && b.promptInFlightLocked(sessionID)
	b.mu.Unlock()

	// Never mutate systemPrompt or re-arm prompt injection on a session
	// already tracked by this bridge (for example, a second device attaching
	// to an active session or reloading history mid-turn).
	if hasExisting {
		return raw
	}

	supportsSystemPrompt := acpInitializeSupportsSystemPrompt(initResult)
	supportsAntigravity := !supportsSystemPrompt && acpInitializeSupportsAntigravitySystemPrompt(initResult)

	bundle := resolveCustomInstructions(cwd, osEnvironSlice())
	if !bundle.HasInstructions() {
		// Even when no file exists right now, arm Tier 3 fallback on new/cold
		// sessions for providers without systemPrompt capability so creating a
		// file before the first prompt still takes effect; skip if an active
		// turn is already running.
		if !supportsSystemPrompt && !supportsAntigravity && !inFlight && requestID != "" {
			b.mu.Lock()
			ci := b.ensureCustomInstructionsLocked()
			if ci.pendingSetup == nil {
				ci.pendingSetup = make(map[string]acpCustomInstructionsState)
			}
			ci.pendingSetup[requestID] = acpCustomInstructionsState{
				mode: acpCustomInstructionsPromptPending,
				cwd:  cwd,
			}
			b.mu.Unlock()
		}
		return raw
	}

	// Changing systemPrompt on a load/resume while a turn is already in flight
	// is rejected by strict adapters such as codex-acp.
	if inFlight {
		return raw
	}

	switch {
	case supportsSystemPrompt:
		merged, err := mergeAcpSystemPromptParam(params["systemPrompt"], bundle.Combined)
		if err != nil {
			return raw
		}
		params["systemPrompt"] = merged
		encodedParams, err := json.Marshal(params)
		if err != nil {
			return raw
		}
		msg["params"] = encodedParams
		encoded, err := json.Marshal(msg)
		if err != nil || len(encoded) > acpMaxFrameBytes {
			return raw
		}
		if requestID != "" {
			b.mu.Lock()
			ci := b.ensureCustomInstructionsLocked()
			if ci.pendingSetup == nil {
				ci.pendingSetup = make(map[string]acpCustomInstructionsState)
			}
			ci.pendingSetup[requestID] = acpCustomInstructionsState{
				mode: acpCustomInstructionsSessionSetup,
				cwd:  cwd,
				text: bundle.Combined,
			}
			b.mu.Unlock()
		}
		return encoded
	case supportsAntigravity:
		params["_meta"] = injectAntigravitySystemPromptMeta(params["_meta"], bundle.Combined)
		encodedParams, err := json.Marshal(params)
		if err != nil {
			return raw
		}
		msg["params"] = encodedParams
		encoded, err := json.Marshal(msg)
		if err != nil || len(encoded) > acpMaxFrameBytes {
			return raw
		}
		if requestID != "" {
			b.mu.Lock()
			ci := b.ensureCustomInstructionsLocked()
			if ci.pendingSetup == nil {
				ci.pendingSetup = make(map[string]acpCustomInstructionsState)
			}
			ci.pendingSetup[requestID] = acpCustomInstructionsState{
				mode: acpCustomInstructionsSessionSetup,
				cwd:  cwd,
				text: bundle.Combined,
			}
			b.mu.Unlock()
		}
		return encoded
	default:
		if requestID != "" {
			b.mu.Lock()
			ci := b.ensureCustomInstructionsLocked()
			if ci.pendingSetup == nil {
				ci.pendingSetup = make(map[string]acpCustomInstructionsState)
			}
			ci.pendingSetup[requestID] = acpCustomInstructionsState{
				mode: acpCustomInstructionsPromptPending,
				cwd:  cwd,
			}
			b.mu.Unlock()
		}
		return raw
	}
}

func (b *acpBridge) completeCustomInstructionsSetupLocked(
	requestID string,
	resultSessionID string,
	requestedSessionID string,
	succeeded bool,
) {
	if requestID == "" || b.customInstructions == nil {
		return
	}
	pending, ok := b.customInstructions.pendingSetup[requestID]
	if !ok {
		return
	}
	delete(b.customInstructions.pendingSetup, requestID)
	if !succeeded {
		return
	}
	effectiveSessionID := resultSessionID
	if effectiveSessionID == "" && validAcpSessionID(requestedSessionID) {
		effectiveSessionID = requestedSessionID
	}
	if effectiveSessionID == "" {
		return
	}
	if _, already := b.customInstructions.sessions[effectiveSessionID]; already {
		return
	}
	b.recordCustomInstructionsSessionLocked(effectiveSessionID, pending)
}

func acpPromptStartsWithSlashCommand(blocks []json.RawMessage) bool {
	for _, raw := range blocks {
		var block struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(raw, &block) != nil {
			continue
		}
		if block.Type == "text" {
			return anySlashCommand.MatchString(block.Text)
		}
	}
	return false
}

// injectCustomInstructionsForPrompt prepends MonkeyMux custom instructions to
// the first non-slash prompt of an ACP session whose provider neither consumed
// them via environment nor advertised systemPrompt support.
func (b *acpBridge) injectCustomInstructionsForPrompt(
	raw json.RawMessage,
	envelope acpEnvelope,
	requestID string,
) json.RawMessage {
	if envelope.method != acpPromptMethod {
		return raw
	}
	sessionID := acpSessionID(envelope.Params)
	if !validAcpSessionID(sessionID) {
		return raw
	}
	b.mu.Lock()
	if b.customInstructions == nil || b.customInstructions.deliveredViaEnv {
		b.mu.Unlock()
		return raw
	}
	state, ok := b.customInstructions.sessions[sessionID]
	b.mu.Unlock()
	if !ok || state.mode != acpCustomInstructionsPromptPending {
		return raw
	}

	var msg map[string]json.RawMessage
	if json.Unmarshal(raw, &msg) != nil {
		return raw
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(msg["params"], &params) != nil || params == nil {
		return raw
	}
	var blocks []json.RawMessage
	if json.Unmarshal(params["prompt"], &blocks) != nil || len(blocks) == 0 {
		return raw
	}
	if acpPromptStartsWithSlashCommand(blocks) {
		return raw
	}

	bundle := resolveCustomInstructions(state.cwd, osEnvironSlice())
	if !bundle.HasInstructions() {
		b.mu.Lock()
		if cur, exists := b.customInstructions.sessions[sessionID]; exists && cur.mode == acpCustomInstructionsPromptPending {
			cur.mode = acpCustomInstructionsPromptDelivered
			b.customInstructions.sessions[sessionID] = cur
		}
		b.mu.Unlock()
		return raw
	}

	promptBlock, err := json.Marshal(map[string]any{
		"type": "text",
		"text": formatCustomInstructionsPromptBlock(bundle.Combined),
	})
	if err != nil {
		return raw
	}
	updatedBlocks := make([]json.RawMessage, 0, len(blocks)+1)
	updatedBlocks = append(updatedBlocks, promptBlock)
	updatedBlocks = append(updatedBlocks, blocks...)
	encodedBlocks, err := json.Marshal(updatedBlocks)
	if err != nil {
		return raw
	}
	params["prompt"] = encodedBlocks
	encodedParams, err := json.Marshal(params)
	if err != nil {
		return raw
	}
	msg["params"] = encodedParams
	encoded, err := json.Marshal(msg)
	if err != nil || len(encoded) > acpMaxFrameBytes {
		return raw
	}

	b.mu.Lock()
	if cur, exists := b.customInstructions.sessions[sessionID]; exists && cur.mode == acpCustomInstructionsPromptPending {
		cur.mode = acpCustomInstructionsPromptInFlight
		cur.promptRequestID = requestID
		cur.text = bundle.Combined
		b.customInstructions.sessions[sessionID] = cur
		if requestID != "" {
			if b.customInstructions.promptSession == nil {
				b.customInstructions.promptSession = make(map[string]string)
			}
			b.customInstructions.promptSession[requestID] = sessionID
		}
	}
	b.mu.Unlock()
	return encoded
}

func (b *acpBridge) forgetCustomInstructionsRequest(requestID string) {
	if requestID == "" {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.customInstructions == nil {
		return
	}
	delete(b.customInstructions.pendingSetup, requestID)
	if sessionID, ok := b.customInstructions.promptSession[requestID]; ok {
		delete(b.customInstructions.promptSession, requestID)
		if cur, exists := b.customInstructions.sessions[sessionID]; exists &&
			cur.mode == acpCustomInstructionsPromptInFlight &&
			cur.promptRequestID == requestID {
			cur.mode = acpCustomInstructionsPromptPending
			cur.promptRequestID = ""
			b.customInstructions.sessions[sessionID] = cur
		}
	}
}

func (b *acpBridge) completeCustomInstructionsPromptLocked(requestID string, envelope acpEnvelope) {
	if requestID == "" || b.customInstructions == nil {
		return
	}
	sessionID, ok := b.customInstructions.promptSession[requestID]
	if !ok {
		return
	}
	delete(b.customInstructions.promptSession, requestID)
	cur, exists := b.customInstructions.sessions[sessionID]
	if !exists || cur.mode != acpCustomInstructionsPromptInFlight || cur.promptRequestID != requestID {
		return
	}
	cur.promptRequestID = ""
	if len(envelope.Error) > 0 && string(bytes.TrimSpace(envelope.Error)) != "null" {
		cur.mode = acpCustomInstructionsPromptPending
	} else {
		cur.mode = acpCustomInstructionsPromptDelivered
	}
	b.customInstructions.sessions[sessionID] = cur
}

// filterCustomInstructionsProviderOutput drops or strips MonkeyMux custom
// instructions prompt blocks if a provider echoes them back or replays them
// during `session/load`, keeping the user's chat transcript clean.
func filterCustomInstructionsProviderOutput(envelope acpEnvelope, data json.RawMessage) (rewritten json.RawMessage, drop bool) {
	if envelope.method != "session/update" || len(envelope.ID) > 0 || !bytes.Contains(data, []byte(customInstructionsPromptHeader)) {
		return nil, false
	}
	var msg map[string]json.RawMessage
	if json.Unmarshal(data, &msg) != nil {
		return nil, false
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(msg["params"], &params) != nil || params == nil {
		return nil, false
	}
	var update map[string]json.RawMessage
	if json.Unmarshal(params["update"], &update) != nil || update == nil {
		return nil, false
	}
	var kind string
	if json.Unmarshal(update["sessionUpdate"], &kind) != nil {
		return nil, false
	}
	if kind != "user_message_chunk" && kind != "user_message" {
		return nil, false
	}
	rawContent := bytes.TrimSpace(update["content"])
	if len(rawContent) == 0 {
		return nil, false
	}
	if rawContent[0] == '{' {
		updatedBlock, blockChanged, blockDrop := stripCustomInstructionsFromContentBlock(rawContent)
		if blockDrop {
			return nil, true
		}
		if !blockChanged {
			return nil, false
		}
		update["content"] = updatedBlock
	} else if rawContent[0] == '[' {
		var blocks []json.RawMessage
		if json.Unmarshal(rawContent, &blocks) != nil {
			return nil, false
		}
		changed := false
		kept := make([]json.RawMessage, 0, len(blocks))
		for _, block := range blocks {
			updatedBlock, blockChanged, blockDrop := stripCustomInstructionsFromContentBlock(block)
			if blockDrop {
				changed = true
				continue
			}
			if blockChanged {
				changed = true
				kept = append(kept, updatedBlock)
				continue
			}
			kept = append(kept, block)
		}
		if !changed {
			return nil, false
		}
		if len(kept) == 0 {
			return nil, true
		}
		encodedBlocks, err := json.Marshal(kept)
		if err != nil {
			return nil, false
		}
		update["content"] = encodedBlocks
	} else {
		return nil, false
	}
	encodedUpdate, err := json.Marshal(update)
	if err != nil {
		return nil, false
	}
	params["update"] = encodedUpdate
	encodedParams, err := json.Marshal(params)
	if err != nil {
		return nil, false
	}
	msg["params"] = encodedParams
	encoded, err := json.Marshal(msg)
	if err != nil {
		return nil, false
	}
	return slices.Clone(encoded), false
}

func stripCustomInstructionsFromContentBlock(raw json.RawMessage) (rewritten json.RawMessage, changed bool, drop bool) {
	var block map[string]json.RawMessage
	if json.Unmarshal(raw, &block) != nil || block == nil {
		return raw, false, false
	}
	var blockType string
	if json.Unmarshal(block["type"], &blockType) != nil || blockType != "text" {
		return raw, false, false
	}
	var text string
	if json.Unmarshal(block["text"], &text) != nil {
		return raw, false, false
	}
	remaining, stripped := stripCustomInstructionsPromptBlock(text)
	if !stripped {
		return raw, false, false
	}
	if remaining == "" {
		return nil, true, true
	}
	encodedText, err := json.Marshal(remaining)
	if err != nil {
		return raw, false, false
	}
	block["text"] = encodedText
	encodedBlock, err := json.Marshal(block)
	if err != nil {
		return raw, false, false
	}
	return encodedBlock, true, false
}
