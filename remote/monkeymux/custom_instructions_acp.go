package main

import (
	"bytes"
	"encoding/json"
	"regexp"
	"slices"
	"strings"
	"sync"
)

// acpSlashCommand matches a prompt that opens with an agent's own slash command.
var acpSlashCommand = regexp.MustCompile(`^\s*/([^\s/]+)(?:\s|$)`)

// acpFreshCommands are slash commands that start the conversation afresh.
var acpFreshCommands = []string{"clear", "new", "reset"}

const (
	acpCustomInstructionsMaxSessions      = 128
	acpCustomInstructionsFilterMaxStreams = 128
	acpCustomInstructionsFilterMaxBlock   = customInstructionsMaxTotalBytes + 16*1024
)

type acpCustomInstructionsMode int

const (
	acpCustomInstructionsNone acpCustomInstructionsMode = iota
	acpCustomInstructionsSessionSetup
	acpCustomInstructionsPromptPending
	acpCustomInstructionsPromptInFlight
	acpCustomInstructionsPromptDelivered
)

type acpCustomInstructionsState struct {
	orchestratorAdded bool
	mode              acpCustomInstructionsMode
	cwd               string
	text              string
	promptRequestID   string
}

type acpCustomInstructionsBridgeState struct {
	deliveredViaEnv    bool
	pendingSetup       map[string]acpCustomInstructionsState
	sessions           map[string]acpCustomInstructionsState
	sessionOrder       []string
	promptSession      map[string]string // prompt requestID -> sessionID
	resetPromptSession map[string]string // /clear|/new|/reset requestID -> sessionID
	outputFilter       *acpCustomInstructionsOutputFilter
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
		dir, err := runtimeDirectory()
		if err != nil {
			return env, false
		}
		merged, err := withOpenCodeCustomInstructionsEnv(env, dir, bundle)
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

// Environment-based providers read the user's files at subprocess startup,
// before the bridge knows whether this session will get our MCP server.
// Deliver only built-in rules at setup or on the first prompt in that case.
func acpSessionInstructions(cwd string, deliveredViaEnv, orchestratorAdded bool) customInstructionsBundle {
	env := osEnvironSlice()
	var bundle customInstructionsBundle
	if !deliveredViaEnv {
		bundle = resolveCustomInstructions(cwd, env)
	}
	if orchestratorAdded {
		bundle = bundle.withBuiltinInstruction(orchestratorWorktreeSystemPrompt)
		bundle = bundle.withLinkedArtifacts(env).withTaskStatus(env)
	}
	return bundle
}

// injectCustomInstructionsForSessionSetup attaches MonkeyMux custom
// instructions to ACP session setup requests when the provider advertises
// native systemPrompt (or Antigravity _meta.antigravity.systemPrompt) support,
// and otherwise arms first-prompt fallback delivery for that session.
func (b *acpBridge) injectCustomInstructionsForSessionSetup(
	raw json.RawMessage,
	method string,
	requestID string,
	orchestratorAdded bool,
) json.RawMessage {
	b.mu.Lock()
	deliveredViaEnv := b.customInstructions != nil && b.customInstructions.deliveredViaEnv
	initResult := b.initializeResult
	bridgeCwd := b.cwd
	b.mu.Unlock()
	if deliveredViaEnv && !orchestratorAdded {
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

	bundle := acpSessionInstructions(cwd, deliveredViaEnv, orchestratorAdded)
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
				mode:              acpCustomInstructionsPromptPending,
				orchestratorAdded: orchestratorAdded,
				cwd:               cwd,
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
				mode:              acpCustomInstructionsPromptPending,
				orchestratorAdded: orchestratorAdded,
				cwd:               cwd,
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

func acpPromptSlashCommandName(blocks []json.RawMessage) string {
	for _, raw := range blocks {
		var block struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(raw, &block) != nil {
			continue
		}
		if block.Type == "text" {
			if match := acpSlashCommand.FindStringSubmatch(block.Text); match != nil {
				return strings.ToLower(match[1])
			}
			return ""
		}
	}
	return ""
}

// injectCustomInstructionsForPrompt prepends MonkeyMux custom instructions to
// the first non-slash prompt when native system instructions are unavailable.
// File instructions that already arrived via the environment stay there.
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
	if b.customInstructions == nil {
		b.mu.Unlock()
		return raw
	}
	deliveredViaEnv := b.customInstructions.deliveredViaEnv
	state, ok := b.customInstructions.sessions[sessionID]
	b.mu.Unlock()
	if deliveredViaEnv && !b.offersOrchestratorMcp() {
		return raw
	}
	if !ok || (state.mode != acpCustomInstructionsPromptPending && state.mode != acpCustomInstructionsPromptDelivered) {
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
	slashCmd := acpPromptSlashCommandName(blocks)
	if state.mode == acpCustomInstructionsPromptDelivered {
		if requestID != "" && slices.Contains(acpFreshCommands, slashCmd) {
			b.mu.Lock()
			if cur, exists := b.customInstructions.sessions[sessionID]; exists && cur.mode == acpCustomInstructionsPromptDelivered {
				if b.customInstructions.resetPromptSession == nil {
					b.customInstructions.resetPromptSession = make(map[string]string)
				}
				b.customInstructions.resetPromptSession[requestID] = sessionID
			}
			b.mu.Unlock()
		}
		return raw
	}
	if slashCmd != "" {
		return raw
	}

	bundle := acpSessionInstructions(state.cwd, deliveredViaEnv, state.orchestratorAdded && b.offersOrchestratorMcp())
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

	claimed := false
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
		claimed = true
	}
	b.mu.Unlock()
	if !claimed {
		return raw
	}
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
	delete(b.customInstructions.resetPromptSession, requestID)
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
	failed := len(envelope.Error) > 0 && string(bytes.TrimSpace(envelope.Error)) != "null"
	if sessionID, ok := b.customInstructions.resetPromptSession[requestID]; ok {
		delete(b.customInstructions.resetPromptSession, requestID)
		if !failed {
			if cur, exists := b.customInstructions.sessions[sessionID]; exists && cur.mode == acpCustomInstructionsPromptDelivered {
				cur.mode = acpCustomInstructionsPromptPending
				b.customInstructions.sessions[sessionID] = cur
			}
		}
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
	if failed {
		cur.mode = acpCustomInstructionsPromptPending
	} else {
		cur.mode = acpCustomInstructionsPromptDelivered
	}
	b.customInstructions.sessions[sessionID] = cur
}

type acpCustomInstructionsStreamState int

const (
	ciStreamPendingHeader acpCustomInstructionsStreamState = iota
	ciStreamInBlock
	ciStreamTrimSeparator
	ciStreamPassthrough
)

type acpCustomInstructionsStream struct {
	state          acpCustomInstructionsStreamState
	messageID      string
	headerBuf      string
	bufferedFrames []json.RawMessage
	footerTail     string
	inBlockBytes   int
	sepNewlines    int
	sepPendingCR   bool
}

func (s *acpCustomInstructionsStream) consumeText(text string) (outText string, emit bool, stillPending bool, mismatch bool) {
	switch s.state {
	case ciStreamPassthrough:
		return text, true, false, false
	case ciStreamPendingHeader:
		s.headerBuf += text
		header := customInstructionsPromptHeader
		if len(s.headerBuf) <= len(header) {
			if strings.HasPrefix(header, s.headerBuf) {
				return "", false, true, false
			}
			s.state = ciStreamPassthrough
			return "", false, false, true
		}
		if !strings.HasPrefix(s.headerBuf, header) {
			s.state = ciStreamPassthrough
			return "", false, false, true
		}
		afterHeader := s.headerBuf[len(header):]
		if afterHeader == "\r" {
			return "", false, true, false
		}
		if !strings.HasPrefix(afterHeader, "\n") && !strings.HasPrefix(afterHeader, "\r\n") {
			s.state = ciStreamPassthrough
			return "", false, false, true
		}
		s.bufferedFrames = nil
		s.headerBuf = ""
		s.state = ciStreamInBlock
		return s.consumeInBlock(afterHeader)
	case ciStreamInBlock:
		return s.consumeInBlock(text)
	case ciStreamTrimSeparator:
		return s.consumeTrimSeparator(text)
	default:
		return text, true, false, false
	}
}

func (s *acpCustomInstructionsStream) consumeInBlock(text string) (outText string, emit bool, stillPending bool, mismatch bool) {
	footer := customInstructionsPromptFooter
	combined := s.footerTail + text
	if idx := strings.Index(combined, footer); idx >= 0 {
		afterFooter := combined[idx+len(footer):]
		s.footerTail = ""
		s.state = ciStreamTrimSeparator
		s.sepNewlines = 0
		s.sepPendingCR = false
		return s.consumeTrimSeparator(afterFooter)
	}
	tailMax := len(footer) - 1
	if len(combined) > tailMax {
		s.footerTail = combined[len(combined)-tailMax:]
	} else {
		s.footerTail = combined
	}
	s.inBlockBytes += len(text)
	if s.inBlockBytes > acpCustomInstructionsFilterMaxBlock {
		s.footerTail = ""
		s.state = ciStreamPassthrough
	}
	return "", false, false, false
}

func (s *acpCustomInstructionsStream) consumeTrimSeparator(text string) (outText string, emit bool, stillPending bool, mismatch bool) {
	pos := 0
	for pos < len(text) && s.sepNewlines < 2 {
		if s.sepPendingCR {
			if text[pos] == '\n' {
				s.sepPendingCR = false
				s.sepNewlines++
				pos++
				continue
			}
			s.sepPendingCR = false
			s.state = ciStreamPassthrough
			return "\r" + text[pos:], true, false, false
		}
		if text[pos] == '\n' {
			s.sepNewlines++
			pos++
			continue
		}
		if text[pos] == '\r' {
			s.sepPendingCR = true
			pos++
			continue
		}
		s.state = ciStreamPassthrough
		return text[pos:], true, false, false
	}
	if s.sepNewlines >= 2 {
		s.state = ciStreamPassthrough
		if pos >= len(text) {
			return "", false, false, false
		}
		return text[pos:], true, false, false
	}
	return "", false, false, false
}

// acpCustomInstructionsOutputFilter strips MonkeyMux custom instructions
// prompt blocks from provider `user_message` and streamed `user_message_chunk`
// updates, even when the provider splits the header, body, footer, or trailing
// separator across multiple chunks.
type acpCustomInstructionsOutputFilter struct {
	mu      sync.Mutex
	streams map[string]*acpCustomInstructionsStream
	order   []string
}

func newAcpCustomInstructionsOutputFilter() *acpCustomInstructionsOutputFilter {
	return &acpCustomInstructionsOutputFilter{}
}

func (f *acpCustomInstructionsOutputFilter) flushAll() []json.RawMessage {
	if f == nil {
		return nil
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.flushAllLocked()
}

func (f *acpCustomInstructionsOutputFilter) flushAllLocked() []json.RawMessage {
	if len(f.streams) == 0 {
		return nil
	}
	var flushed []json.RawMessage
	for _, sessionID := range f.order {
		if stream := f.streams[sessionID]; stream != nil && len(stream.bufferedFrames) > 0 {
			flushed = append(flushed, stream.bufferedFrames...)
		}
	}
	f.streams = nil
	f.order = nil
	return flushed
}

func (f *acpCustomInstructionsOutputFilter) flushSessionLocked(sessionID string) []json.RawMessage {
	if len(f.streams) == 0 {
		return nil
	}
	stream, ok := f.streams[sessionID]
	if !ok {
		return nil
	}
	delete(f.streams, sessionID)
	if idx := slices.Index(f.order, sessionID); idx >= 0 {
		f.order = slices.Delete(f.order, idx, idx+1)
	}
	if stream == nil || len(stream.bufferedFrames) == 0 {
		return nil
	}
	return stream.bufferedFrames
}

func (f *acpCustomInstructionsOutputFilter) getOrCreateStreamLocked(sessionID, messageID string) (*acpCustomInstructionsStream, []json.RawMessage) {
	var flushed []json.RawMessage
	if existing, ok := f.streams[sessionID]; ok {
		if existing.messageID == messageID || (existing.messageID == "" && messageID == "") {
			return existing, nil
		}
		flushed = append(flushed, f.flushSessionLocked(sessionID)...)
	}
	if f.streams == nil {
		f.streams = make(map[string]*acpCustomInstructionsStream)
	}
	for len(f.order) >= acpCustomInstructionsFilterMaxStreams {
		oldest := f.order[0]
		flushed = append(flushed, f.flushSessionLocked(oldest)...)
	}
	stream := &acpCustomInstructionsStream{
		state:     ciStreamPendingHeader,
		messageID: messageID,
	}
	f.streams[sessionID] = stream
	f.order = append(f.order, sessionID)
	return stream, flushed
}

// filter processes one provider output frame. It returns any previously held
// frames that must be emitted before this frame, an optional rewritten copy of
// data, and whether the current frame should be dropped.
func (f *acpCustomInstructionsOutputFilter) filter(
	envelope acpEnvelope,
	data json.RawMessage,
) (flushed []json.RawMessage, rewritten json.RawMessage, drop bool) {
	return f.filterForResponseSession(envelope, data, "")
}

// filterForResponseSession behaves like filter, and when data is a JSON-RPC
// response correlated with responseSessionID (such as a `session/load` or
// `session/prompt` reply), flushes only that session's active stream while
// preserving streams belonging to other sessions or unrelated requests.
// acpUpdateEndsUserMessageStream reports whether a `session/update` kind marks
// the end of a streamed user message rather than an interleaved metadata or
// status update.
func acpUpdateEndsUserMessageStream(kind string) bool {
	switch kind {
	case "config_option_update",
		"current_mode_update",
		"available_commands_update",
		"usage_update",
		"session_info_update",
		"plan":
		return false
	default:
		return true
	}
}

func (f *acpCustomInstructionsOutputFilter) filterForResponseSession(
	envelope acpEnvelope,
	data json.RawMessage,
	responseSessionID string,
) (flushed []json.RawMessage, rewritten json.RawMessage, drop bool) {
	if f == nil {
		rewritten, drop = filterCustomInstructionsProviderOutput(envelope, data)
		return nil, rewritten, drop
	}
	f.mu.Lock()
	defer f.mu.Unlock()

	if len(f.streams) == 0 {
		if envelope.method != "session/update" || len(envelope.ID) > 0 {
			return nil, nil, false
		}
		if !bytes.Contains(data, []byte(`"user_message_chunk"`)) && !bytes.Contains(data, []byte(`"user_message"`)) {
			return nil, nil, false
		}
	} else {
		if len(envelope.ID) > 0 && len(envelope.Method) == 0 {
			if responseSessionID != "" {
				return f.flushSessionLocked(responseSessionID), nil, false
			}
			return nil, nil, false
		}
		if envelope.method != "session/update" || len(envelope.ID) > 0 {
			return nil, nil, false
		}
	}

	var msg map[string]json.RawMessage
	if json.Unmarshal(data, &msg) != nil {
		return nil, nil, false
	}
	var params map[string]json.RawMessage
	if json.Unmarshal(msg["params"], &params) != nil || params == nil {
		return nil, nil, false
	}
	var update map[string]json.RawMessage
	if json.Unmarshal(params["update"], &update) != nil || update == nil {
		return nil, nil, false
	}
	var kind string
	if json.Unmarshal(update["sessionUpdate"], &kind) != nil {
		return nil, nil, false
	}
	sessionID := acpSessionID(msg["params"])
	if kind != "user_message_chunk" {
		if !acpUpdateEndsUserMessageStream(kind) {
			return nil, nil, false
		}
		flushed = f.flushSessionLocked(sessionID)
		if kind == "user_message" && bytes.Contains(data, []byte(customInstructionsPromptHeader)) {
			rewritten, drop = filterSingleCustomInstructionsUserMessage(msg, params, update)
			return flushed, rewritten, drop
		}
		return flushed, nil, false
	}

	var messageID string
	if rawMsgID, ok := update["messageId"]; ok && acpHasNonEmptyJSON(rawMsgID) {
		_ = json.Unmarshal(rawMsgID, &messageID)
	}
	stream, priorFlushed := f.getOrCreateStreamLocked(sessionID, messageID)
	flushed = append(flushed, priorFlushed...)
	if stream.state == ciStreamPassthrough {
		return flushed, nil, false
	}

	rawContent := bytes.TrimSpace(update["content"])
	if len(rawContent) == 0 {
		return flushed, nil, false
	}

	if rawContent[0] == '{' {
		var block map[string]json.RawMessage
		if json.Unmarshal(rawContent, &block) != nil || block == nil {
			return flushed, nil, false
		}
		var blockType string
		if json.Unmarshal(block["type"], &blockType) != nil || blockType != "text" {
			if stream.state == ciStreamPendingHeader {
				flushed = append(flushed, stream.bufferedFrames...)
				stream.bufferedFrames = nil
				stream.headerBuf = ""
			}
			stream.state = ciStreamPassthrough
			return flushed, nil, false
		}
		var text string
		if json.Unmarshal(block["text"], &text) != nil {
			return flushed, nil, false
		}
		outText, emit, stillPending, mismatch := stream.consumeText(text)
		if stillPending {
			stream.bufferedFrames = append(stream.bufferedFrames, slices.Clone(data))
			return flushed, nil, true
		}
		if mismatch {
			flushed = append(flushed, stream.bufferedFrames...)
			stream.bufferedFrames = nil
			stream.headerBuf = ""
			return flushed, nil, false
		}
		if !emit {
			return flushed, nil, true
		}
		if outText == text {
			return flushed, nil, false
		}
		encodedText, err := json.Marshal(outText)
		if err != nil {
			return flushed, nil, false
		}
		block["text"] = encodedText
		encodedBlock, err := json.Marshal(block)
		if err != nil {
			return flushed, nil, false
		}
		update["content"] = encodedBlock
		encoded, ok := marshalUpdatedSessionUpdate(msg, params, update)
		if !ok {
			return flushed, nil, false
		}
		return flushed, encoded, false
	}

	if rawContent[0] == '[' {
		var blocks []json.RawMessage
		if json.Unmarshal(rawContent, &blocks) != nil {
			return flushed, nil, false
		}
		changed := false
		mismatchedFromPending := false
		kept := make([]json.RawMessage, 0, len(blocks))
		for _, rawBlock := range blocks {
			if stream.state == ciStreamPassthrough {
				kept = append(kept, rawBlock)
				continue
			}
			var block map[string]json.RawMessage
			if json.Unmarshal(rawBlock, &block) != nil || block == nil {
				if stream.state == ciStreamPendingHeader {
					mismatchedFromPending = true
					stream.state = ciStreamPassthrough
					break
				}
				stream.state = ciStreamPassthrough
				kept = append(kept, rawBlock)
				continue
			}
			var blockType string
			if json.Unmarshal(block["type"], &blockType) != nil || blockType != "text" {
				if stream.state == ciStreamPendingHeader {
					mismatchedFromPending = true
					stream.state = ciStreamPassthrough
					break
				}
				stream.state = ciStreamPassthrough
				kept = append(kept, rawBlock)
				continue
			}
			var text string
			if json.Unmarshal(block["text"], &text) != nil {
				if stream.state == ciStreamPendingHeader {
					mismatchedFromPending = true
					stream.state = ciStreamPassthrough
					break
				}
				stream.state = ciStreamPassthrough
				kept = append(kept, rawBlock)
				continue
			}
			outText, emit, stillPending, mismatch := stream.consumeText(text)
			if mismatch {
				mismatchedFromPending = true
				break
			}
			if stillPending {
				changed = true
				continue
			}
			if !emit {
				changed = true
				continue
			}
			if outText == text {
				kept = append(kept, rawBlock)
				continue
			}
			encodedText, err := json.Marshal(outText)
			if err != nil {
				kept = append(kept, rawBlock)
				continue
			}
			block["text"] = encodedText
			encodedBlock, err := json.Marshal(block)
			if err != nil {
				kept = append(kept, rawBlock)
				continue
			}
			changed = true
			kept = append(kept, encodedBlock)
		}
		if mismatchedFromPending {
			flushed = append(flushed, stream.bufferedFrames...)
			stream.bufferedFrames = nil
			stream.headerBuf = ""
			return flushed, nil, false
		}
		if stream.state == ciStreamPendingHeader {
			stream.bufferedFrames = append(stream.bufferedFrames, slices.Clone(data))
			return flushed, nil, true
		}
		if !changed {
			return flushed, nil, false
		}
		if len(kept) == 0 {
			return flushed, nil, true
		}
		encodedBlocks, err := json.Marshal(kept)
		if err != nil {
			return flushed, nil, false
		}
		update["content"] = encodedBlocks
		encoded, ok := marshalUpdatedSessionUpdate(msg, params, update)
		if !ok {
			return flushed, nil, false
		}
		return flushed, encoded, false
	}

	return flushed, nil, false
}

func (b *acpBridge) filterCustomInstructionsOutput(
	envelope acpEnvelope,
	data json.RawMessage,
) ([]json.RawMessage, json.RawMessage, bool) {
	responseSessionID := ""
	b.mu.Lock()
	ci := b.ensureCustomInstructionsLocked()
	if ci.outputFilter == nil {
		ci.outputFilter = newAcpCustomInstructionsOutputFilter()
	}
	filter := ci.outputFilter
	if len(envelope.ID) > 0 && len(envelope.Method) == 0 {
		respID := acpRequestKey(envelope.ID)
		if sid, ok := b.loadingSessions[respID]; ok && sid != "" {
			responseSessionID = sid
		} else if sid, ok := b.inFlightPromptSessions[respID]; ok && sid != "" {
			responseSessionID = sid
		} else if sid, ok := ci.promptSession[respID]; ok && sid != "" {
			responseSessionID = sid
		}
	}
	b.mu.Unlock()
	return filter.filterForResponseSession(envelope, data, responseSessionID)
}

func (b *acpBridge) flushCustomInstructionsOutput() []json.RawMessage {
	b.mu.Lock()
	var filter *acpCustomInstructionsOutputFilter
	if b.customInstructions != nil {
		filter = b.customInstructions.outputFilter
	}
	b.mu.Unlock()
	return filter.flushAll()
}

func rawMessagesToBytes(frames []json.RawMessage) [][]byte {
	out := make([][]byte, 0, len(frames))
	for _, frame := range frames {
		out = append(out, []byte(frame))
	}
	return out
}

func marshalUpdatedSessionUpdate(
	msg map[string]json.RawMessage,
	params map[string]json.RawMessage,
	update map[string]json.RawMessage,
) (json.RawMessage, bool) {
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
	return slices.Clone(encoded), true
}

func filterSingleCustomInstructionsUserMessage(
	msg map[string]json.RawMessage,
	params map[string]json.RawMessage,
	update map[string]json.RawMessage,
) (rewritten json.RawMessage, drop bool) {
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
	encoded, ok := marshalUpdatedSessionUpdate(msg, params, update)
	if !ok {
		return nil, false
	}
	return encoded, false
}

// filterCustomInstructionsProviderOutput drops or strips MonkeyMux custom
// instructions prompt blocks if a provider echoes them back or replays them
// in a single frame.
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
	return filterSingleCustomInstructionsUserMessage(msg, params, update)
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
