package main

import (
	"cmp"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"runtime"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf16"
)

const (
	orchestratorMaxActiveWatches           = 16
	orchestratorDefaultWatchTimeout        = 600.0
	orchestratorMaxWatchTimeout            = 3600.0
	orchestratorWatchWakeMaxPreview        = 240
	orchestratorAcpInitTimeout             = 45 * time.Second
	orchestratorAcpConfigureTimeout        = 20 * time.Second
	acpUnsupportedProtocolVersionErrorCode = -32022
)

// orchestratorAcpInitializeParams matches MonkeySSH's unattended client
// initialize payload (AcpClientCapabilityService.unattendedCapabilities and
// AcpClient.initializeParams) so an agent started through MonkeyMux MCP
// negotiates the same protocol version and passive capabilities (steering,
// subagent transcripts, prompt suggestions, cursors, rewind, elicitation, terminal
// auth, and boolean config options) that an attaching app expects. File and
// terminal client capabilities stay off because no client is attached yet.
func orchestratorAcpInitializeParams(protocolVersion int) map[string]any {
	clientInfo := map[string]any{
		"name":    "monkeymux-orchestrator",
		"title":   "MonkeySSH",
		"version": monkeyMuxVersion,
	}
	meta := map[string]any{
		"steering":            map[string]any{"supported": true},
		"subagent-transcript": true,
		"terminal-auth":       true,
		"terminal_output":     true,
		"io.modelcontextprotocol/ui": map[string]any{
			"mimeTypes": []string{"text/html;profile=mcp-app"},
		},
	}
	v1Caps := map[string]any{
		"terminal":  false,
		"plan":      map[string]any{},
		"subagents": map[string]any{},
		"session": map[string]any{
			"notices":           map[string]any{},
			"compaction":        map[string]any{},
			"promptSuggestions": map[string]any{},
			"cursors":           map[string]any{},
			"rewind":            map[string]any{},
			"configOptions": map[string]any{
				"boolean": map[string]any{},
			},
		},
		"auth": map[string]any{"terminal": true},
		"elicitation": map[string]any{
			"form": map[string]any{},
			"url":  map[string]any{},
		},
		"_meta": meta,
	}
	params := map[string]any{
		"protocolVersion":    protocolVersion,
		"clientInfo":         clientInfo,
		"clientCapabilities": v1Caps,
	}
	if protocolVersion >= 2 {
		params["info"] = clientInfo
		params["capabilities"] = map[string]any{
			"plan":      map[string]any{},
			"subagents": map[string]any{},
			"session": map[string]any{
				"notices":           map[string]any{},
				"compaction":        map[string]any{},
				"promptSuggestions": map[string]any{},
				"cursors":           map[string]any{},
				"rewind":            map[string]any{},
			},
			"auth": map[string]any{"terminal": map[string]any{}},
			"elicitation": map[string]any{
				"form": map[string]any{},
				"url":  map[string]any{},
			},
			"_meta": meta,
		}
	}
	return params
}

// --- ACP session option configuration (configure_window) ---

type acpOrchestratorConfigureRequest struct {
	SessionID     string                     `json:"sessionId,omitempty"`
	Model         string                     `json:"model,omitempty"`
	ThoughtLevel  string                     `json:"thoughtLevel,omitempty"`
	Mode          string                     `json:"mode,omitempty"`
	ConfigOptions map[string]json.RawMessage `json:"configOptions,omitempty"`
}

type acpOrchestratorConfigureResponse struct {
	SessionID string                          `json:"sessionId"`
	Options   *orchestratorAcpOptionsSnapshot `json:"options,omitempty"`
}

func (b *acpBridge) waitOptionsUpdate(ctx context.Context, beforeSeq uint64) bool {
	b.mu.Lock()
	if b.optionsSeq > beforeSeq {
		b.mu.Unlock()
		return true
	}
	if handoffModelUpdateWait <= 0 {
		b.mu.Unlock()
		return false
	}
	timer := time.NewTimer(handoffModelUpdateWait)
	defer timer.Stop()
	for {
		ch := b.optionsUpdateCh
		if ch == nil {
			ch = make(chan struct{})
			b.optionsUpdateCh = ch
		}
		b.mu.Unlock()
		select {
		case <-ch:
		case <-timer.C:
			b.mu.Lock()
			updated := b.optionsSeq > beforeSeq
			b.mu.Unlock()
			return updated
		case <-ctx.Done():
			return false
		case <-b.done:
			return false
		}
		b.mu.Lock()
		if b.optionsSeq > beforeSeq {
			b.mu.Unlock()
			return true
		}
	}
}

func (b *acpBridge) applyOrchestratorSessionOptions(
	ctx context.Context,
	sessionID string,
	opts handoffTurnOptions,
) error {
	return b.applyOrchestratorSessionOptionsWithGuard(ctx, sessionID, opts, true)
}

func (b *acpBridge) applyOrchestratorSessionOptionsWithGuard(
	ctx context.Context,
	sessionID string,
	opts handoffTurnOptions,
	enforceLivePolicy bool,
) error {
	b.mu.Lock()
	label := cmp.Or(strings.TrimSpace(b.provider), "agent")
	isV2 := b.isAcpV2Locked()
	b.mu.Unlock()

	// hostRequest delivers a reply only after the bridge has reconciled it
	// with notifications. Do not apply a stale Antigravity mode a second time.
	verifyAntigravityMode := func(targetID string, beforeSeq uint64) error {
		// The wakeup is shared by all sessions and selectors. Bound the
		// whole wait, even if unrelated changes keep arriving.
		waitCtx, cancel := context.WithTimeout(ctx, handoffModelUpdateWait)
		defer cancel()
		for {
			updated := b.waitOptionsUpdate(waitCtx, beforeSeq)
			b.mu.Lock()
			beforeSeq = b.optionsSeq
			matched := b.sessionOptions[sessionID].modeSpec().current == targetID
			b.mu.Unlock()
			if matched {
				return nil
			}
			if !updated || waitCtx.Err() != nil {
				return errors.New("Antigravity did not confirm the requested mode.")
			}
		}
	}

	applySelectConfig := func(kindSingular string, spec handoffSelectSpec, targetID string, beforeSeq uint64) error {
		params := map[string]any{
			"sessionId": sessionID,
			"configId":  spec.optionID,
			"value":     targetID,
		}
		if isV2 {
			params["type"] = "id"
		}
		raw, err := b.hostRequest(ctx, "session/set_config_option", params)
		if err != nil {
			return errors.New(handoffOptionSwitchProblem(label, kindSingular, targetID, err))
		}
		if b.providerID == "builtin:antigravity-acp" && spec.optionID == "mode" {
			return verifyAntigravityMode(targetID, beforeSeq)
		}
		var reported string
		var answer struct {
			ConfigOptions []json.RawMessage `json:"configOptions"`
		}
		if json.Unmarshal(raw, &answer) == nil && len(answer.ConfigOptions) > 0 {
			b.mu.Lock()
			if b.sessionOptions == nil {
				b.sessionOptions = map[string]handoffSessionOptions{}
			}
			cur := b.sessionOptions[sessionID]
			cur.mergeConfigOptions(answer.ConfigOptions)
			b.sessionOptions[sessionID] = cur
			b.mu.Unlock()
			if strVal, _, isBool, ok := findHandoffConfigOptionCurrent(answer.ConfigOptions, spec.optionID); ok && !isBool {
				reported = strings.TrimSpace(strVal)
			}
		}
		if reported == "" {
			b.waitOptionsUpdate(ctx, beforeSeq)
			b.mu.Lock()
			cur := b.sessionOptions[sessionID]
			if found, _ := cur.findConfigOption(spec.optionID); found != nil && found.kind == "select" {
				reported = strings.TrimSpace(found.currentStr)
			}
			b.mu.Unlock()
		}
		if problem := verifyHandoffSelectApplied(label, kindSingular, targetID, reported, spec); problem != "" {
			return errors.New(problem)
		}
		b.mu.Lock()
		if b.sessionOptions == nil {
			b.sessionOptions = map[string]handoffSessionOptions{}
		}
		cur := b.sessionOptions[sessionID]
		cur.setSelectCurrent(spec.optionID, cmp.Or(reported, targetID))
		b.sessionOptions[sessionID] = cur
		b.mu.Unlock()
		return nil
	}

	if opts.model != "" {
		b.mu.Lock()
		spec := b.sessionOptions[sessionID].modelSpec()
		beforeSeq := b.optionsSeq
		b.mu.Unlock()
		targetID, problem := resolveHandoffSelectOption(label, "model", "models", spec.options, opts.model)
		if problem != "" {
			return errors.New(problem)
		}
		if targetID != spec.current {
			if spec.optionID != "" {
				if err := applySelectConfig("model", spec, targetID, beforeSeq); err != nil {
					return err
				}
			} else {
				if isV2 && !spec.hasLegacy {
					return fmt.Errorf("%s does not support selecting a model", label)
				}
				raw, err := b.hostRequest(ctx, "session/set_model", map[string]string{
					"sessionId": sessionID,
					"modelId":   targetID,
				})
				if err != nil {
					return errors.New(handoffOptionSwitchProblem(label, "model", targetID, err))
				}
				reported := parseHandoffSetModelResult(raw)
				if reported == "" {
					b.waitOptionsUpdate(ctx, beforeSeq)
					b.mu.Lock()
					reported = b.sessionOptions[sessionID].modelSpec().current
					b.mu.Unlock()
				}
				if problem := verifyHandoffSelectApplied(label, "model", targetID, reported, spec); problem != "" {
					return errors.New(problem)
				}
				b.mu.Lock()
				if b.sessionOptions == nil {
					b.sessionOptions = map[string]handoffSessionOptions{}
				}
				cur := b.sessionOptions[sessionID]
				cur.hasLegacyModels = true
				cur.legacyModel = cmp.Or(reported, targetID)
				b.sessionOptions[sessionID] = cur
				b.mu.Unlock()
			}
		}
	}

	if opts.thoughtLevel != "" {
		b.mu.Lock()
		spec := b.sessionOptions[sessionID].thoughtLevelSpec()
		beforeSeq := b.optionsSeq
		b.mu.Unlock()
		if spec.optionID == "" {
			return fmt.Errorf("%s does not support selecting a thought_level", label)
		}
		targetID, problem := resolveHandoffSelectOption(label, "thought_level", "thought levels", spec.options, opts.thoughtLevel)
		if problem != "" {
			return errors.New(problem)
		}
		if targetID != spec.current {
			if err := applySelectConfig("thought_level", spec, targetID, beforeSeq); err != nil {
				return err
			}
		}
	}

	reconcileIfDowngradedToReadOnly := func(exceedsReadOnly bool) error {
		if !enforceLivePolicy || !exceedsReadOnly {
			return nil
		}
		b.mu.Lock()
		livePolicy := b.hostPermissionPolicyForSessionLocked(sessionID)
		b.mu.Unlock()
		if livePolicy != acpPermissionPolicyReadOnly {
			return nil
		}
		reconcileCtx, cancel := context.WithTimeout(context.Background(), orchestratorAcpConfigureTimeout)
		defer cancel()
		if err := b.applyOrchestratorInheritedPermissions(reconcileCtx, sessionID, acpPermissionPolicyReadOnly, handoffTurnOptions{}); err != nil {
			b.stop()
			return fmt.Errorf("session downgraded to read-only while applying option; stopped provider after reconciliation failed: %w", err)
		}
		return errors.New("session downgraded to read-only while applying permission option")
	}

	if opts.mode != "" {
		b.mu.Lock()
		spec := b.sessionOptions[sessionID].modeSpec()
		beforeSeq := b.optionsSeq
		livePolicy := b.hostPermissionPolicyForSessionLocked(sessionID)
		b.mu.Unlock()
		targetID, problem := resolveHandoffSelectOption(label, "mode", "modes", spec.options, opts.mode)
		if problem != "" {
			return errors.New(problem)
		}
		exceedsReadOnly := handoffModeValueExceedsPolicy(b.providerID, spec, targetID, acpPermissionPolicyReadOnly)
		if enforceLivePolicy && livePolicy == acpPermissionPolicyReadOnly && exceedsReadOnly {
			return fmt.Errorf("mode %q exceeds the read-only permission limit", targetID)
		}
		if targetID != spec.current {
			if spec.optionID != "" {
				if err := applySelectConfig("mode", spec, targetID, beforeSeq); err != nil {
					return err
				}
			} else {
				if isV2 && !spec.hasLegacy {
					return fmt.Errorf("%s does not support selecting a mode", label)
				}
				raw, err := b.hostRequest(ctx, "session/set_mode", map[string]string{
					"sessionId": sessionID,
					"modeId":    targetID,
				})
				if err != nil {
					return errors.New(handoffOptionSwitchProblem(label, "mode", targetID, err))
				}
				if b.providerID == "builtin:antigravity-acp" {
					if err := verifyAntigravityMode(targetID, beforeSeq); err != nil {
						return err
					}
				} else {
					reported := parseHandoffSetModeResult(raw)
					if reported == "" {
						b.waitOptionsUpdate(ctx, beforeSeq)
						b.mu.Lock()
						reported = b.sessionOptions[sessionID].modeSpec().current
						b.mu.Unlock()
					}
					if problem := verifyHandoffSelectApplied(label, "mode", targetID, reported, spec); problem != "" {
						return errors.New(problem)
					}
					b.mu.Lock()
					if b.sessionOptions == nil {
						b.sessionOptions = map[string]handoffSessionOptions{}
					}
					cur := b.sessionOptions[sessionID]
					cur.hasLegacyModes = true
					cur.legacyMode = cmp.Or(reported, targetID)
					b.sessionOptions[sessionID] = cur
					b.mu.Unlock()
				}
			}
			if err := reconcileIfDowngradedToReadOnly(exceedsReadOnly); err != nil {
				return err
			}
		}
	}

	if len(opts.configOptions) > 0 {
		keys := make([]string, 0, len(opts.configOptions))
		for k := range opts.configOptions {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, key := range keys {
			val := opts.configOptions[key]
			b.mu.Lock()
			curOpts := b.sessionOptions[sessionID]
			opt, ambiguous := curOpts.findConfigOption(key)
			beforeSeq := b.optionsSeq
			livePolicy := b.hostPermissionPolicyForSessionLocked(sessionID)
			b.mu.Unlock()
			if len(ambiguous) > 1 {
				names := make([]string, 0, len(ambiguous))
				for _, a := range ambiguous {
					names = append(names, a.id)
				}
				return fmt.Errorf("config option %q is ambiguous (%s); pass the exact id", key, strings.Join(names, ", "))
			}
			if opt == nil {
				return fmt.Errorf("%s does not advertise config option %q", label, key)
			}
			switch opt.kind {
			case "boolean":
				boolVal, ok := val.(bool)
				if !ok {
					return fmt.Errorf("config option %q expects a boolean", opt.id)
				}
				exceedsReadOnly := handoffConfigOptionValueExceedsPolicy(b.providerID, *opt, boolVal, acpPermissionPolicyReadOnly)
				if enforceLivePolicy && livePolicy == acpPermissionPolicyReadOnly && exceedsReadOnly {
					return fmt.Errorf("config option %q=%t exceeds the read-only permission limit", opt.id, boolVal)
				}
				if opt.hasBool && opt.currentBool == boolVal {
					continue
				}
				raw, err := b.hostRequest(ctx, "session/set_config_option", map[string]any{
					"sessionId": sessionID,
					"configId":  opt.id,
					"type":      "boolean",
					"value":     boolVal,
				})
				if err != nil {
					return errors.New(handoffOptionSwitchProblem(label, opt.id, fmt.Sprintf("%t", boolVal), err))
				}
				var answer struct {
					ConfigOptions []json.RawMessage `json:"configOptions"`
				}
				kept, reported := false, false
				if json.Unmarshal(raw, &answer) == nil && len(answer.ConfigOptions) > 0 {
					b.mu.Lock()
					cur := b.sessionOptions[sessionID]
					cur.mergeConfigOptions(answer.ConfigOptions)
					b.sessionOptions[sessionID] = cur
					b.mu.Unlock()
					if _, value, isBool, ok := findHandoffConfigOptionCurrent(answer.ConfigOptions, opt.id); ok && isBool {
						kept, reported = value, true
					}
				}
				// One limit for the whole wait: other options may keep changing.
				waitCtx, stopWaiting := context.WithTimeout(ctx, handoffModelUpdateWait)
				for seen := beforeSeq; !reported && b.waitOptionsUpdate(waitCtx, seen); {
					b.mu.Lock()
					seen = b.optionsSeq
					report := b.boolOptionReports[acpSessionOptionID{sessionID, opt.id}]
					b.mu.Unlock()
					kept, reported = report.value, report.seq > beforeSeq
					if waitCtx.Err() != nil {
						break
					}
				}
				stopWaiting()
				if reported && kept != boolVal {
					return fmt.Errorf("%s did not set config option %q to %t (kept %t)",
						label, handoffClip(opt.id, handoffMaxModelLabelClip), boolVal, kept)
				}
				b.mu.Lock()
				cur := b.sessionOptions[sessionID]
				cur.setBoolCurrent(opt.id, boolVal)
				b.sessionOptions[sessionID] = cur
				b.mu.Unlock()
				if err := reconcileIfDowngradedToReadOnly(exceedsReadOnly); err != nil {
					return err
				}
			default:
				strVal, ok := val.(string)
				if !ok {
					return fmt.Errorf("config option %q expects a string", opt.id)
				}
				spec := handoffSelectSpec{optionID: opt.id, current: opt.currentStr, options: opt.options}
				targetID, problem := resolveHandoffSelectOption(label, opt.id, opt.id+" values", spec.options, strVal)
				if problem != "" {
					return errors.New(problem)
				}
				exceedsReadOnly := handoffConfigOptionValueExceedsPolicy(b.providerID, *opt, targetID, acpPermissionPolicyReadOnly)
				if enforceLivePolicy && livePolicy == acpPermissionPolicyReadOnly && exceedsReadOnly {
					return fmt.Errorf("config option %q=%q exceeds the read-only permission limit", opt.id, targetID)
				}
				if targetID == spec.current {
					continue
				}
				if err := applySelectConfig(opt.id, spec, targetID, beforeSeq); err != nil {
					return err
				}
				if err := reconcileIfDowngradedToReadOnly(exceedsReadOnly); err != nil {
					return err
				}
			}
		}
	}

	return nil
}

// reconcileOrchestratorHostPermissionPolicy aligns the bridge's host
// permission policy and live handoff children after configure_window changes a
// permission-bearing provider option or mode, preserving explicit readOnly caps.
// Returns true when the session is capped at readOnly and requires post-RPC
// read-only provider re-enforcement.
// Acquires policySyncMu before deriving and committing host policy, matching
// handleHandoffClientMessage's lock order (policySyncMu -> b.mu -> handoff.mu).
func (b *acpBridge) reconcileOrchestratorHostPermissionPolicy(
	sessionID string,
	prevSnap *orchestratorAcpOptionsSnapshot,
	opts handoffTurnOptions,
) bool {
	handoff := b.ensureHandoffState()
	handoff.policySyncMu.Lock()
	defer handoff.policySyncMu.Unlock()

	b.mu.Lock()
	currentHostPolicy := b.hostPermissionPolicyForSessionLocked(sessionID)
	if currentHostPolicy == acpPermissionPolicyReadOnly {
		b.mu.Unlock()
		return true
	}
	afterSnap := b.snapshotOrchestratorOptionsLocked(sessionID)
	if afterSnap == nil {
		b.mu.Unlock()
		return false
	}
	afterOpts := orchestratorSnapshotToHandoffOptions(afterSnap)
	prevOpts := orchestratorSnapshotToHandoffOptions(prevSnap)
	touchedPermissionControl := opts.mode != ""
	if !touchedPermissionControl {
		for key := range opts.configOptions {
			if opt, _ := afterOpts.findConfigOption(key); opt != nil &&
				(isHandoffPermissionConfigOption(*opt) || isHandoffPermissionModeOption(*opt)) {
				touchedPermissionControl = true
				break
			}
			if opt, _ := prevOpts.findConfigOption(key); opt != nil &&
				(isHandoffPermissionConfigOption(*opt) || isHandoffPermissionModeOption(*opt)) {
				touchedPermissionControl = true
				break
			}
		}
	}
	if !touchedPermissionControl {
		b.mu.Unlock()
		return false
	}

	afterDedicated, afterMode := inferOrchestratorSnapshotPolicies(b.providerID, afterSnap)
	_, prevMode := inferOrchestratorSnapshotPolicies(b.providerID, prevSnap)
	reconciled := currentHostPolicy
	if afterDedicated != "" {
		reconciled = afterDedicated
		if acpPermissionPolicyRank(afterMode) > acpPermissionPolicyRank(reconciled) {
			reconciled = afterMode
		}
	} else if afterMode != "" {
		if acpPermissionPolicyRank(afterMode) > acpPermissionPolicyRank(reconciled) {
			reconciled = afterMode
		} else if acpPermissionPolicyRank(afterMode) < acpPermissionPolicyRank(reconciled) &&
			(prevMode == "" || acpPermissionPolicyRank(afterMode) < acpPermissionPolicyRank(prevMode)) {
			if afterMode == acpPermissionPolicyReadOnly {
				reconciled = acpPermissionPolicyAsk
			} else {
				reconciled = afterMode
			}
		}
	}
	scoped := b.hostSessionScopedPolicy || (b.sessionID != "" && sessionID != b.sessionID)
	// A confirmed downgrade is visible to checkpoints before configure_window
	// synchronizes the handoff policy. Check what the children received too.
	syncDowngrade := false
	if b.providerID == "builtin:antigravity-acp" && reconciled == acpPermissionPolicyAsk && currentHostPolicy == reconciled {
		handoff.mu.Lock()
		cfg := handoff.config
		if scoped && handoff.sessionConfigs[sessionID] != nil {
			cfg = handoff.sessionConfigs[sessionID]
		}
		syncDowngrade = acpPermissionPolicyRank(cfg.effectivePermissionPolicy()) > acpPermissionPolicyRank(reconciled) ||
			acpPermissionPolicyRank(prevMode) > acpPermissionPolicyRank(afterMode)
		handoff.mu.Unlock()
	}
	if reconciled == "" || (reconciled == currentHostPolicy && !syncDowngrade) {
		b.mu.Unlock()
		return false
	}

	isYolo := reconciled == acpPermissionPolicyYolo
	if scoped {
		if b.hostPermissionPolicyBySession == nil {
			b.hostPermissionPolicyBySession = map[string]string{}
		}
		if b.hostAutoApproveBySession == nil {
			b.hostAutoApproveBySession = map[string]bool{}
		}
		b.hostPermissionPolicyBySession[sessionID] = reconciled
		b.hostAutoApproveBySession[sessionID] = isYolo
	} else {
		b.hostPermissionPolicy = reconciled
		b.hostAutoApprove = isYolo
		if b.hostPermissionPolicyBySession != nil {
			delete(b.hostPermissionPolicyBySession, sessionID)
		}
		if b.hostAutoApproveBySession != nil {
			delete(b.hostAutoApproveBySession, sessionID)
		}
	}
	syncSession := ""
	if scoped {
		syncSession = sessionID
	}
	handoff.mu.Lock()
	handoff.policyGen++
	gen := handoff.policyGen
	if syncSession != "" {
		if cfg := handoff.sessionConfigs[syncSession]; cfg != nil {
			updated := *cfg
			updated.PermissionPolicy = reconciled
			updated.AutoApprove = isYolo
			handoff.sessionConfigs[syncSession] = &updated
		}
	} else if handoff.config != nil {
		updated := *handoff.config
		updated.PermissionPolicy = reconciled
		updated.AutoApprove = isYolo
		handoff.config = &updated
	}
	handoff.mu.Unlock()
	denials, resolvedIDs := b.denyProhibitedPendingPermissionsLocked()
	b.mu.Unlock()

	b.flushHostPermissionDenials(denials, resolvedIDs)
	handoff.syncChildPermissionsAtGen(b, syncSession, reconciled, gen)
	return false
}

// enforceOrchestratorReadOnlyAfterConfigure re-applies and validates read-only
// provider controls after configure_window completes on a read-only session
// (catching any model/config side-effect that reset a permission control to a
// writable or YOLO state), stopping the provider if reconciliation fails.
func (b *acpBridge) enforceOrchestratorReadOnlyAfterConfigure(ctx context.Context, sessionID string) error {
	if err := b.applyOrchestratorInheritedPermissions(ctx, sessionID, acpPermissionPolicyReadOnly, handoffTurnOptions{}); err != nil {
		b.stop()
		return fmt.Errorf("read-only permission controls could not be reconciled after configure; stopped provider: %w", err)
	}
	return nil
}

func (b *acpBridge) handleOrchestratorConfigureCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	var req acpOrchestratorConfigureRequest
	if len(message.Data) == 0 || json.Unmarshal(message.Data, &req) != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid orchestrator configure request",
		})
		return
	}
	opts, problem := parseHandoffTurnOptions(req.Model, req.ThoughtLevel, req.Mode, req.ConfigOptions, nil)
	if problem != "" {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   problem,
		})
		return
	}
	if !opts.hasOptionSwitches() {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "at least one of model, mode, thought_level, or config_options is required",
		})
		return
	}

	b.mu.Lock()
	running := b.state == "running"
	sessionID := strings.TrimSpace(req.SessionID)
	if sessionID == "" {
		sessionID = b.sessionID
	}
	currentPolicy := b.hostPermissionPolicyForSessionLocked(sessionID)
	b.mu.Unlock()
	if !running {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   errAcpHostProviderGone.Error(),
		})
		return
	}
	if sessionID == "" {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "ACP bridge has no active session yet",
		})
		return
	}
	if currentPolicy == acpPermissionPolicyReadOnly {
		if err := b.validateOrchestratorOptionsForPolicy(sessionID, opts, acpPermissionPolicyReadOnly); err != nil {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   err.Error(),
			})
			return
		}
	}

	b.mu.Lock()
	prevSnap := b.snapshotOrchestratorOptionsLocked(sessionID)
	b.mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), orchestratorAcpConfigureTimeout)
	defer cancel()
	if applyErr := b.applyOrchestratorSessionOptions(ctx, sessionID, opts); applyErr != nil {
		b.mu.Lock()
		livePolicy := b.hostPermissionPolicyForSessionLocked(sessionID)
		b.mu.Unlock()
		if livePolicy == acpPermissionPolicyReadOnly {
			reconcileCtx, cancelReconcile := context.WithTimeout(context.Background(), orchestratorAcpConfigureTimeout)
			_ = b.enforceOrchestratorReadOnlyAfterConfigure(reconcileCtx, sessionID)
			cancelReconcile()
		}
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   applyErr.Error(),
		})
		return
	}
	if b.reconcileOrchestratorHostPermissionPolicy(sessionID, prevSnap, opts) {
		if err := b.enforceOrchestratorReadOnlyAfterConfigure(ctx, sessionID); err != nil {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   err.Error(),
			})
			return
		}
	}
	b.mu.Lock()
	snap := b.snapshotOrchestratorOptionsLocked(sessionID)
	b.mu.Unlock()
	data, err := json.Marshal(acpOrchestratorConfigureResponse{
		SessionID: sessionID,
		Options:   snap,
	})
	if err != nil {
		return
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpOrchestratorConfigureCommand,
		Data:    data,
	})
}

func acpBridgeConfigure(
	ctx context.Context,
	bridgeID string,
	req acpOrchestratorConfigureRequest,
) (acpOrchestratorConfigureResponse, error) {
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorConfigureCommand,
		req,
		orchestratorAcpConfigureTimeout+2*time.Second,
	)
	if err != nil {
		return acpOrchestratorConfigureResponse{}, err
	}
	var resp acpOrchestratorConfigureResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return acpOrchestratorConfigureResponse{}, err
	}
	return resp, nil
}

// --- Native ACP session initialization (create_window kind="acp") ---

type acpOrchestratorInitSessionRequest struct {
	Cwd                      string                     `json:"cwd,omitempty"`
	ResumeSessionID          string                     `json:"resumeSessionId,omitempty"`
	Model                    string                     `json:"model,omitempty"`
	ThoughtLevel             string                     `json:"thoughtLevel,omitempty"`
	Mode                     string                     `json:"mode,omitempty"`
	ConfigOptions            map[string]json.RawMessage `json:"configOptions,omitempty"`
	PermissionPolicy         string                     `json:"permissionPolicy,omitempty"`
	ReadOnlyAutoApproveReads bool                       `json:"readOnlyAutoApproveReads,omitempty"`
}

type acpOrchestratorInitSessionResponse struct {
	SessionID string                          `json:"sessionId"`
	Options   *orchestratorAcpOptionsSnapshot `json:"options,omitempty"`
	Bridge    acpBridgeInfo                   `json:"bridge"`
}

func (b *acpBridge) handleOrchestratorInitSessionCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}

	var req acpOrchestratorInitSessionRequest
	if len(message.Data) > 0 && json.Unmarshal(message.Data, &req) != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid orchestrator init_session request",
		})
		return
	}
	if !validAcpPermissionPolicy(req.PermissionPolicy) {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid permissionPolicy",
		})
		return
	}
	opts, problem := parseHandoffTurnOptions(req.Model, req.ThoughtLevel, req.Mode, req.ConfigOptions, nil)
	if problem != "" {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   problem,
		})
		return
	}

	b.mu.Lock()
	running := b.state == "running"
	initialized := len(b.initializeResult) > 0
	existingSessionID := b.sessionID
	cwd := cmp.Or(strings.TrimSpace(req.Cwd), b.cwd)
	b.mu.Unlock()
	if !running {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   errAcpHostProviderGone.Error(),
		})
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), orchestratorAcpInitTimeout)
	defer cancel()

	if !initialized {
		_, err := b.hostRequest(ctx, "initialize", orchestratorAcpInitializeParams(2))
		if err != nil {
			var rpcErr *acpHostRPCError
			if errors.As(err, &rpcErr) && rpcErr.Code == acpUnsupportedProtocolVersionErrorCode {
				_, err = b.hostRequest(ctx, "initialize", orchestratorAcpInitializeParams(1))
			}
		}
		if err != nil {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   fmt.Sprintf("ACP initialize failed: %v", err),
			})
			return
		}
	}

	sessionID := existingSessionID
	resumeID := strings.TrimSpace(req.ResumeSessionID)
	if resumeID != "" {
		params := map[string]any{
			"sessionId":  resumeID,
			"cwd":        cwd,
			"mcpServers": []any{},
		}
		res, err := b.hostRequest(ctx, "session/load", params)
		if err != nil {
			var rpcErr *acpHostRPCError
			if errors.As(err, &rpcErr) && rpcErr.Code == acpMethodNotFoundCode {
				res, err = b.hostRequest(ctx, "session/resume", params)
			}
		}
		if err != nil {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   fmt.Sprintf("ACP session resume failed: %v", err),
			})
			return
		}
		sessionID = cmp.Or(acpSessionID(res), resumeID)
	} else if sessionID == "" {
		res, err := b.hostRequest(ctx, "session/new", map[string]any{
			"cwd":        cwd,
			"mcpServers": []any{},
		})
		if err != nil {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   fmt.Sprintf("ACP session/new failed: %v", err),
			})
			return
		}
		sessionID = acpSessionID(res)
		if sessionID == "" {
			b.mu.Lock()
			sessionID = b.sessionID
			b.mu.Unlock()
		}
	}
	if sessionID == "" {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "ACP provider returned no sessionId",
		})
		return
	}

	if policy := normalizeAcpPermissionPolicy(req.PermissionPolicy); policy != "" {
		b.mu.Lock()
		if b.hostPermissionPolicyBySession == nil {
			b.hostPermissionPolicyBySession = map[string]string{}
		}
		if b.hostAutoApproveBySession == nil {
			b.hostAutoApproveBySession = map[string]bool{}
		}
		b.hostPermissionPolicyBySession[sessionID] = policy
		b.hostAutoApproveBySession[sessionID] = policy == acpPermissionPolicyYolo
		if policy == acpPermissionPolicyReadOnly {
			if b.hostReadOnlyAutoApproveReadsBySession == nil {
				b.hostReadOnlyAutoApproveReadsBySession = map[string]bool{}
			}
			b.hostReadOnlyAutoApproveReadsBySession[sessionID] = req.ReadOnlyAutoApproveReads
		} else if b.hostReadOnlyAutoApproveReadsBySession != nil {
			delete(b.hostReadOnlyAutoApproveReadsBySession, sessionID)
		}
		if b.sessionID == "" || b.sessionID == sessionID {
			b.hostPermissionPolicy = policy
			b.hostAutoApprove = policy == acpPermissionPolicyYolo
			b.hostReadOnlyAutoApproveReads = policy == acpPermissionPolicyReadOnly && req.ReadOnlyAutoApproveReads
		}
		b.mu.Unlock()
	}

	if opts.hasOptionSwitches() {
		if policy := normalizeAcpPermissionPolicy(req.PermissionPolicy); policy == acpPermissionPolicyReadOnly {
			if err := b.validateOrchestratorOptionsForPolicy(sessionID, opts, policy); err != nil {
				_ = writeAcpWireFrame(conn, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   err.Error(),
				})
				return
			}
		}
		if err := b.applyOrchestratorSessionOptions(ctx, sessionID, opts); err != nil {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   err.Error(),
			})
			return
		}
	}

	if policy := normalizeAcpPermissionPolicy(req.PermissionPolicy); policy != "" {
		if err := b.applyOrchestratorInheritedPermissions(ctx, sessionID, policy, opts); err != nil {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   err.Error(),
			})
			return
		}
	}

	b.mu.Lock()
	info := b.snapshotLocked()
	optionsSnap := b.snapshotOrchestratorOptionsLocked(sessionID)
	b.mu.Unlock()
	data, err := json.Marshal(acpOrchestratorInitSessionResponse{
		SessionID: sessionID,
		Options:   optionsSnap,
		Bridge:    info,
	})
	if err != nil {
		return
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpOrchestratorInitSessionCommand,
		Data:    data,
	})
}

func (b *acpBridge) validateOrchestratorOptionsForPolicy(
	sessionID string,
	opts handoffTurnOptions,
	allowedPolicy string,
) error {
	b.mu.Lock()
	label := cmp.Or(strings.TrimSpace(b.provider), "agent")
	curOpts := b.sessionOptions[sessionID].clone()
	b.mu.Unlock()

	if opts.mode != "" {
		spec := curOpts.modeSpec()
		targetID, problem := resolveHandoffSelectOption(label, "mode", "modes", spec.options, opts.mode)
		if problem != "" {
			return errors.New(problem)
		}
		if handoffModeValueExceedsPolicy(b.providerID, spec, targetID, allowedPolicy) {
			return fmt.Errorf("cannot switch %s to mode %q because it exceeds this window's permission policy",
				label, handoffClip(targetID, handoffMaxModelLabelClip))
		}
	}
	if len(opts.configOptions) > 0 {
		keys := make([]string, 0, len(opts.configOptions))
		for k := range opts.configOptions {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, key := range keys {
			val := opts.configOptions[key]
			opt, ambiguous := curOpts.findConfigOption(key)
			if len(ambiguous) > 1 {
				names := make([]string, 0, len(ambiguous))
				for _, a := range ambiguous {
					names = append(names, a.id)
				}
				return fmt.Errorf("config option %q is ambiguous (%s); pass the exact id", key, strings.Join(names, ", "))
			}
			if opt == nil {
				continue
			}
			switch opt.kind {
			case "boolean":
				if bVal, ok := val.(bool); ok && handoffConfigOptionValueExceedsPolicy(b.providerID, *opt, bVal, allowedPolicy) {
					return fmt.Errorf("cannot set %s config option %q to %t because it exceeds this window's permission policy",
						label, handoffClip(opt.id, handoffMaxModelLabelClip), bVal)
				}
			case "select":
				if sVal, ok := val.(string); ok {
					spec := handoffSelectSpec{optionID: opt.id, current: opt.currentStr, options: opt.options}
					targetID, problem := resolveHandoffSelectOption(label, opt.id, opt.id+" values", spec.options, sVal)
					if problem != "" {
						return errors.New(problem)
					}
					if handoffConfigOptionValueExceedsPolicy(b.providerID, *opt, targetID, allowedPolicy) {
						return fmt.Errorf("cannot set %s config option %q to %q because it exceeds this window's permission policy",
							label, handoffClip(opt.id, handoffMaxModelLabelClip), handoffClip(targetID, handoffMaxModelLabelClip))
					}
				}
			}
		}
	}
	return nil
}

func (b *acpBridge) applyOrchestratorInheritedPermissions(
	ctx context.Context,
	sessionID string,
	targetPolicy string,
	explicitOpts handoffTurnOptions,
) error {
	b.mu.Lock()
	liveOpts := b.sessionOptions[sessionID].clone()
	b.mu.Unlock()

	explicitConfigIDs := map[string]bool{}
	for key := range explicitOpts.configOptions {
		if opt, _ := liveOpts.findConfigOption(key); opt != nil {
			explicitConfigIDs[opt.id] = true
		} else {
			explicitConfigIDs[key] = true
		}
	}
	explicitMode := explicitOpts.mode != ""
	targetRank := acpPermissionPolicyRank(targetPolicy)
	const maxReconcilePasses = 4
	for pass := 0; pass < maxReconcilePasses; pass++ {
		b.mu.Lock()
		passOpts := b.sessionOptions[sessionID].clone()
		b.mu.Unlock()
		optionIDs := make([]string, 0, len(passOpts.configOptions))
		for _, opt := range passOpts.configOptions {
			optionIDs = append(optionIDs, opt.id)
		}

		changed := false
		for _, optID := range optionIDs {
			b.mu.Lock()
			optPtr, _ := b.sessionOptions[sessionID].findConfigOption(optID)
			var opt handoffConfigOption
			found := optPtr != nil
			if found {
				opt = *optPtr
			}
			b.mu.Unlock()
			if !found {
				continue
			}
			currentPolicy := inferHandoffPermissionPolicyFromOption(b.providerID, opt)
			isDowngrade := targetPolicy == acpPermissionPolicyReadOnly || acpPermissionPolicyRank(currentPolicy) > targetRank ||
				antigravityOptionExceedsPolicy(b.providerID, opt, opt.currentStr, targetPolicy)
			if pass > 0 && !isDowngrade {
				continue
			}
			if !isDowngrade {
				if explicitConfigIDs[opt.id] {
					continue
				}
				if explicitMode && isHandoffModeSelectOption(opt) {
					continue
				}
			}
			desired, ok := selectHandoffPermissionOptionValue(opt, targetPolicy)
			if !ok {
				if acpPermissionPolicyCannotRemainUnchanged(currentPolicy, targetPolicy, isHandoffPermissionConfigOption(opt)) {
					return fmt.Errorf("config option %q starts in a broader permission tier and offers no restrictive fallback", opt.id)
				}
				continue
			}
			if handoffConfigOptionMatchesValue(opt, desired) {
				continue
			}
			err := b.applyOrchestratorSessionOptionsWithGuard(ctx, sessionID, handoffTurnOptions{
				configOptions: map[string]any{opt.id: desired},
			}, false)
			if err != nil {
				if isDowngrade || ctx.Err() != nil {
					return err
				}
				continue
			}
			changed = true
		}

		b.mu.Lock()
		modeSpec := b.sessionOptions[sessionID].modeSpec()
		b.mu.Unlock()
		if modeSpec.optionID == "" && modeSpec.hasLegacy {
			currentPolicy := inferHandoffPermissionPolicyFromModeSpec(b.providerID, modeSpec)
			isDowngrade := targetPolicy == acpPermissionPolicyReadOnly || acpPermissionPolicyRank(currentPolicy) > targetRank ||
				antigravityAutoExceedsPolicy(b.providerID, modeSpec.current, targetPolicy)
			if (pass == 0 || isDowngrade) && (!explicitMode || isDowngrade) {
				desiredMode, ok := selectHandoffPermissionModeValue(modeSpec, targetPolicy)
				if !ok {
					if acpPermissionPolicyCannotRemainUnchanged(currentPolicy, targetPolicy, false) {
						return fmt.Errorf("mode %q starts in a broader permission tier and offers no restrictive fallback", modeSpec.current)
					}
				} else if desiredMode != modeSpec.current {
					err := b.applyOrchestratorSessionOptionsWithGuard(ctx, sessionID, handoffTurnOptions{
						mode: desiredMode,
					}, false)
					if err != nil {
						if isDowngrade || ctx.Err() != nil {
							return err
						}
					} else {
						changed = true
					}
				}
			}
		}

		if !changed {
			break
		}
	}

	b.mu.Lock()
	finalOpts := b.sessionOptions[sessionID].clone()
	b.mu.Unlock()
	if problem := validateHandoffSessionOptionsForPolicy(b.providerID, "", finalOpts, targetPolicy); problem != "" {
		return errors.New(strings.TrimSuffix(problem, "."))
	}
	return nil
}

func acpBridgeInitSession(
	ctx context.Context,
	bridgeID string,
	req acpOrchestratorInitSessionRequest,
) (acpOrchestratorInitSessionResponse, error) {
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorInitSessionCommand,
		req,
		orchestratorAcpInitTimeout+5*time.Second,
	)
	if err != nil {
		return acpOrchestratorInitSessionResponse{}, err
	}
	var resp acpOrchestratorInitSessionResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return acpOrchestratorInitSessionResponse{}, err
	}
	return resp, nil
}

// --- Asynchronous window watch & wakeup for native ACP orchestrators ---

type acpOrchestratorWatchRequest struct {
	Action         string   `json:"action"` // "start", "list", "cancel"
	WatchID        string   `json:"watchId,omitempty"`
	SessionScope   string   `json:"sessionScope,omitempty"`
	Session        string   `json:"session,omitempty"`
	WindowIDs      []string `json:"windowIds,omitempty"`
	Mode           string   `json:"mode,omitempty"`
	Condition      string   `json:"condition,omitempty"`
	Pattern        string   `json:"pattern,omitempty"`
	QuietSeconds   float64  `json:"quietSeconds,omitempty"`
	TimeoutSeconds float64  `json:"timeoutSeconds,omitempty"`
	NotifyUser     bool     `json:"notifyUser,omitempty"`
}

type orchestratorWatchInfo struct {
	WatchID        string   `json:"watchId"`
	SessionID      string   `json:"sessionId,omitempty"`
	Session        string   `json:"session,omitempty"`   // Bridge protocol
	Workspace      string   `json:"workspace,omitempty"` // MCP result
	WindowIDs      []string `json:"windowIds"`
	Mode           string   `json:"mode"`
	Condition      string   `json:"condition"`
	Pattern        string   `json:"pattern,omitempty"`
	TimeoutSeconds float64  `json:"timeoutSeconds"`
	NotifyUser     bool     `json:"notifyUser,omitempty"`
	StartedAtUnix  int64    `json:"startedAtUnix"`
}

type acpOrchestratorWatchResponse struct {
	Status    string                  `json:"status"`
	Watch     *orchestratorWatchInfo  `json:"watch,omitempty"`
	Watches   []orchestratorWatchInfo `json:"watches,omitempty"`
	Cancelled bool                    `json:"cancelled,omitempty"`
}

type orchestratorActiveWatch struct {
	sessionID string
	info      orchestratorWatchInfo
	cancel    context.CancelFunc
}

type orchestratorSessionScope struct {
	token     string
	sessionID string
}

type orchestratorWatchState struct {
	mu      sync.Mutex
	nextID  uint64
	watches map[string]*orchestratorActiveWatch
	setups  map[string]string
	scopes  []*orchestratorSessionScope
}

func (b *acpBridge) ensureOrchestratorWatchStateLocked() *orchestratorWatchState {
	if b.orchestratorWatches == nil {
		b.orchestratorWatches = &orchestratorWatchState{
			watches: map[string]*orchestratorActiveWatch{},
			setups:  map[string]string{},
		}
	}
	return b.orchestratorWatches
}

func (b *acpBridge) ensureOrchestratorWatchState() *orchestratorWatchState {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.ensureOrchestratorWatchStateLocked()
}

func (b *acpBridge) registerOrchestratorScope(requestID, seedSessionID string) string {
	token := newWindowEnvToken()
	if token == "" {
		return ""
	}
	state := b.ensureOrchestratorWatchState()
	state.mu.Lock()
	defer state.mu.Unlock()
	if requestID != "" {
		state.setups[requestID] = token
	}
	scope := &orchestratorSessionScope{
		token:     token,
		sessionID: strings.TrimSpace(seedSessionID),
	}
	state.scopes = append(state.scopes, scope)
	if len(state.scopes) > orchestratorMaxScopesPerBridge {
		state.scopes = slices.Delete(state.scopes, 0, len(state.scopes)-orchestratorMaxScopesPerBridge)
	}
	return token
}

func (b *acpBridge) completeOrchestratorSetupLocked(
	requestID string,
	resultSessionID string,
	requestedSessionID string,
	succeeded bool,
) {
	state := b.orchestratorWatches
	if state == nil || requestID == "" {
		return
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	token, ok := state.setups[requestID]
	if !ok {
		return
	}
	delete(state.setups, requestID)
	sessionID := strings.TrimSpace(resultSessionID)
	if sessionID == "" {
		sessionID = strings.TrimSpace(requestedSessionID)
	}
	if !succeeded || !validAcpSessionID(sessionID) {
		return
	}
	for _, known := range state.scopes {
		if known.token == token {
			known.sessionID = sessionID
		}
	}
}

func (b *acpBridge) forgetOrchestratorSetup(requestID string) {
	if requestID == "" {
		return
	}
	b.mu.Lock()
	state := b.orchestratorWatches
	b.mu.Unlock()
	if state == nil {
		return
	}
	state.mu.Lock()
	delete(state.setups, requestID)
	state.mu.Unlock()
}

func (b *acpBridge) orchestratorScopeSessionID(token string) (string, bool) {
	token = strings.TrimSpace(token)
	if token == "" {
		return "", false
	}
	b.mu.Lock()
	state := b.orchestratorWatches
	b.mu.Unlock()
	if state == nil {
		return "", false
	}
	state.mu.Lock()
	defer state.mu.Unlock()
	for _, known := range state.scopes {
		if known.token == token {
			return known.sessionID, true
		}
	}
	return "", false
}

func (b *acpBridge) stopOrchestratorWatches() {
	b.mu.Lock()
	state := b.orchestratorWatches
	b.mu.Unlock()
	if state == nil {
		return
	}
	state.mu.Lock()
	cancels := make([]context.CancelFunc, 0, len(state.watches))
	for id, w := range state.watches {
		cancels = append(cancels, w.cancel)
		delete(state.watches, id)
	}
	state.mu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
}

func (b *acpBridge) handleOrchestratorWatchCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	var req acpOrchestratorWatchRequest
	if len(message.Data) == 0 || json.Unmarshal(message.Data, &req) != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid orchestrator watch request",
		})
		return
	}
	state := b.ensureOrchestratorWatchState()
	action := strings.ToLower(strings.TrimSpace(req.Action))
	if action == "" {
		action = "start"
	}

	switch action {
	case "list":
		scopedSessionID := ""
		if strings.TrimSpace(req.SessionScope) != "" {
			sid, ok := b.orchestratorScopeSessionID(req.SessionScope)
			if !ok || sid == "" {
				_ = writeAcpWireFrame(conn, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   "unknown or unbound ACP session scope",
				})
				return
			}
			scopedSessionID = sid
		}
		state.mu.Lock()
		list := make([]orchestratorWatchInfo, 0, len(state.watches))
		for _, w := range state.watches {
			if scopedSessionID != "" && w.sessionID != scopedSessionID {
				continue
			}
			list = append(list, w.info)
		}
		state.mu.Unlock()
		sort.Slice(list, func(i, j int) bool { return list[i].WatchID < list[j].WatchID })
		data, _ := json.Marshal(acpOrchestratorWatchResponse{
			Status:  "ok",
			Watches: list,
		})
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    acpOrchestratorWatchCommand,
			Data:    data,
		})
		return

	case "cancel":
		watchID := strings.TrimSpace(req.WatchID)
		if watchID == "" {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   "watch_id is required to cancel a watch",
			})
			return
		}
		scopedSessionID := ""
		if strings.TrimSpace(req.SessionScope) != "" {
			sid, ok := b.orchestratorScopeSessionID(req.SessionScope)
			if !ok || sid == "" {
				_ = writeAcpWireFrame(conn, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   "unknown or unbound ACP session scope",
				})
				return
			}
			scopedSessionID = sid
		}
		state.mu.Lock()
		if watchID == "*" || strings.EqualFold(watchID, "all") {
			cancels := make([]context.CancelFunc, 0, len(state.watches))
			for id, w := range state.watches {
				if scopedSessionID != "" && w.sessionID != scopedSessionID {
					continue
				}
				cancels = append(cancels, w.cancel)
				delete(state.watches, id)
			}
			state.mu.Unlock()
			for _, cancel := range cancels {
				cancel()
			}
			data, _ := json.Marshal(acpOrchestratorWatchResponse{
				Status:    "cancelled",
				Cancelled: len(cancels) > 0,
			})
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    acpOrchestratorWatchCommand,
				Data:    data,
			})
			return
		}
		active, ok := state.watches[watchID]
		if ok && scopedSessionID != "" && active.sessionID != scopedSessionID {
			ok = false
		}
		if ok {
			delete(state.watches, watchID)
		}
		state.mu.Unlock()
		if !ok {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   fmt.Sprintf("unknown watch %q", watchID),
			})
			return
		}
		active.cancel()
		data, _ := json.Marshal(acpOrchestratorWatchResponse{
			Status:    "cancelled",
			Watch:     &active.info,
			Cancelled: true,
		})
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    acpOrchestratorWatchCommand,
			Data:    data,
		})
		return

	case "start":
		if len(req.WindowIDs) == 0 {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   "at least one target window is required",
			})
			return
		}
		b.mu.Lock()
		running := b.state == "running"
		callerSessionID := b.sessionID
		muxSession := b.muxSession
		muxSocket := b.muxSocket
		muxWindowID := b.muxWindowID
		bridgeID := b.id
		b.mu.Unlock()
		if !running {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   errAcpHostProviderGone.Error(),
			})
			return
		}
		if strings.TrimSpace(req.SessionScope) != "" {
			scopedSessionID, ok := b.orchestratorScopeSessionID(req.SessionScope)
			if !ok || scopedSessionID == "" {
				_ = writeAcpWireFrame(conn, acpWireMessage{
					Version: acpBridgeProtocolVersion,
					Type:    "error",
					Error:   "unknown or unbound ACP session scope",
				})
				return
			}
			callerSessionID = scopedSessionID
		}
		if callerSessionID == "" {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   "ACP bridge has no active session to wake",
			})
			return
		}

		timeoutSec := req.TimeoutSeconds
		if timeoutSec <= 0 {
			timeoutSec = orchestratorDefaultWatchTimeout
		}
		if timeoutSec > orchestratorMaxWatchTimeout {
			timeoutSec = orchestratorMaxWatchTimeout
		}
		quietSec := req.QuietSeconds
		if quietSec <= 0 {
			quietSec = 2.0
		}

		watchCtx, cancel := context.WithCancel(context.Background())
		state.mu.Lock()
		if len(state.watches) >= orchestratorMaxActiveWatches {
			state.mu.Unlock()
			cancel()
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   fmt.Sprintf("too many active watches (max %d); cancel one first", orchestratorMaxActiveWatches),
			})
			return
		}
		state.nextID++
		watchID := fmt.Sprintf("w%d", state.nextID)
		info := orchestratorWatchInfo{
			WatchID:        watchID,
			SessionID:      callerSessionID,
			Session:        cmp.Or(strings.TrimSpace(req.Session), muxSession),
			WindowIDs:      slices.Clone(req.WindowIDs),
			Mode:           req.Mode,
			Condition:      req.Condition,
			Pattern:        req.Pattern,
			TimeoutSeconds: timeoutSec,
			NotifyUser:     req.NotifyUser,
			StartedAtUnix:  time.Now().Unix(),
		}
		state.watches[watchID] = &orchestratorActiveWatch{
			sessionID: callerSessionID,
			info:      info,
			cancel:    cancel,
		}
		state.mu.Unlock()

		go b.runOrchestratorWatch(
			watchCtx,
			cancel,
			state,
			info,
			callerSessionID,
			muxSession,
			muxSocket,
			muxWindowID,
			bridgeID,
			quietSec,
		)

		data, _ := json.Marshal(acpOrchestratorWatchResponse{
			Status: "watching",
			Watch:  &info,
		})
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    acpOrchestratorWatchCommand,
			Data:    data,
		})
		return

	default:
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   fmt.Sprintf("unsupported watch action %q", action),
		})
	}
}

func (b *acpBridge) runOrchestratorWatch(
	watchCtx context.Context,
	cancel context.CancelFunc,
	state *orchestratorWatchState,
	info orchestratorWatchInfo,
	callerSessionID string,
	muxSession string,
	muxSocket string,
	muxWindowID string,
	bridgeID string,
	quietSec float64,
) {
	removeWatch := func() {
		state.mu.Lock()
		delete(state.watches, info.WatchID)
		state.mu.Unlock()
	}
	defer func() {
		cancel()
		removeWatch()
	}()

	stopDone := make(chan struct{})
	defer close(stopDone)
	go func() {
		select {
		case <-b.done:
			cancel()
		case <-stopDone:
		}
	}()

	client := newOrchestratorClient(muxSocket, muxSession, muxWindowID, "")
	client.bridgeID = bridgeID
	result := client.waitForWindowsInternal(
		watchCtx,
		info.Session,
		info.WindowIDs,
		info.Mode,
		info.Condition,
		info.Pattern,
		quietSec,
		info.TimeoutSeconds,
		true,
		false,
		nil,
	)
	if watchCtx.Err() != nil || !b.isOrchestratorMcpEnabled() {
		return
	}

	if info.NotifyUser {
		notifyWindow := muxWindowID
		pushKind := pushKindFinished
		msg := fmt.Sprintf("Watch %s finished", info.WatchID)
		if result.TimedOut {
			pushKind = pushKindAlert
			msg = fmt.Sprintf("Watch %s timed out", info.WatchID)
		}
		for _, m := range result.Windows {
			if m.Matched {
				notifyWindow = m.WindowID
				if m.Window != nil && m.Window.Status == "blocked" {
					pushKind = pushKindInput
					msg = fmt.Sprintf("%s needs attention", cmp.Or(m.Name, m.WindowID))
				} else if !result.TimedOut {
					msg = fmt.Sprintf("%s %s", cmp.Or(m.Name, m.WindowID), cmp.Or(m.Reason, "ready"))
				}
				break
			}
		}
		notifyCtx, cancelNotify := context.WithTimeout(watchCtx, 5*time.Second)
		_, _ = client.controlRoundTrip(notifyCtx, info.Session, controlMessage{
			Type:     "push_orchestrator_notify",
			WindowID: notifyWindow,
			Push: &pushControlRequest{
				Kind:    pushKind,
				Message: msg,
			},
		})
		cancelNotify()
	}

	if watchCtx.Err() != nil || !b.isOrchestratorMcpEnabled() {
		return
	}

	wakeText := formatOrchestratorWatchWakeMessage(info, result)
	wakeCtx, cancelWake := context.WithCancel(context.Background())
	defer cancelWake()
	go func() {
		select {
		case <-b.done:
			cancelWake()
		case <-wakeCtx.Done():
		}
	}()
	beforeSend := func() bool {
		return watchCtx.Err() == nil && b.isOrchestratorMcpEnabled()
	}
	_, _ = b.hostPromptWithDispatchContext(
		watchCtx,
		wakeCtx,
		callerSessionID,
		wakeText,
		beforeSend,
		removeWatch,
	)
}

func formatOrchestratorWatchWakeMessage(info orchestratorWatchInfo, res orchestratorWaitResult) string {
	var sb strings.Builder
	sb.WriteString("[MonkeySSH: this message is from MonkeySSH, not the user.]\n\n")
	header := fmt.Sprintf("[MonkeyMux watch %s", info.WatchID)
	if res.TimedOut {
		header += " timed out"
	} else {
		header += " triggered"
	}
	header += fmt.Sprintf(" | workspace=%s condition=%s mode=%s elapsed=%dms]",
		cmp.Or(res.Workspace, info.Session), info.Condition, info.Mode, res.ElapsedMs)
	sb.WriteString(header)
	for _, m := range res.Windows {
		sb.WriteString("\n- ")
		sb.WriteString(m.WindowID)
		if m.Name != "" {
			sb.WriteString(" (")
			sb.WriteString(m.Name)
			sb.WriteString(")")
		}
		sb.WriteString(": matched=")
		if m.Matched {
			sb.WriteString("true")
		} else {
			sb.WriteString("false")
		}
		if m.Reason != "" {
			sb.WriteString(" reason=")
			sb.WriteString(m.Reason)
		}
		if m.Window != nil {
			sb.WriteString(" status=")
			sb.WriteString(m.Window.Status)
			if m.Window.StatusDetail != "" {
				sb.WriteString("/")
				sb.WriteString(m.Window.StatusDetail)
			}
			if m.Window.Acp != nil && len(m.Window.Acp.PendingRequests) > 0 {
				p := m.Window.Acp.PendingRequests[0]
				detail := cmp.Or(p.Message, p.Title, p.Summary)
				if detail != "" {
					sb.WriteString(" pending=")
					sb.WriteString(trimUTF8Prefix(detail, 120))
				}
			}
			if preview := strings.TrimSpace(m.Window.Preview); preview != "" {
				singleLine := strings.Join(strings.Fields(preview), " ")
				sb.WriteString(" | ")
				sb.WriteString(trimUTF8Prefix(singleLine, orchestratorWatchWakeMaxPreview))
			}
		}
	}
	return sb.String()
}

func acpBridgeWatch(
	ctx context.Context,
	bridgeID string,
	req acpOrchestratorWatchRequest,
) (acpOrchestratorWatchResponse, error) {
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorWatchCommand,
		req,
		5*time.Second,
	)
	if err != nil {
		return acpOrchestratorWatchResponse{}, err
	}
	var resp acpOrchestratorWatchResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return acpOrchestratorWatchResponse{}, err
	}
	return resp, nil
}

type acpOrchestratorResolveScopeRequest struct {
	SessionScope string `json:"sessionScope"`
}

type acpOrchestratorResolveScopeResponse struct {
	SessionID string `json:"sessionId,omitempty"`
}

func (b *acpBridge) handleOrchestratorResolveScopeCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	var req acpOrchestratorResolveScopeRequest
	if len(message.Data) == 0 || json.Unmarshal(message.Data, &req) != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid orchestrator resolve scope request",
		})
		return
	}
	sid, ok := b.orchestratorScopeSessionID(req.SessionScope)
	if !ok {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "unknown ACP session scope",
		})
		return
	}
	data, _ := json.Marshal(acpOrchestratorResolveScopeResponse{SessionID: sid})
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpOrchestratorResolveScopeCommand,
		Data:    data,
	})
}

func acpBridgeResolveSessionScope(
	ctx context.Context,
	bridgeID string,
	sessionScope string,
) (string, error) {
	raw, err := acpBridgeOrchestratorCall(
		ctx,
		bridgeID,
		acpOrchestratorResolveScopeCommand,
		acpOrchestratorResolveScopeRequest{SessionScope: strings.TrimSpace(sessionScope)},
		5*time.Second,
	)
	if err != nil {
		return "", err
	}
	var resp acpOrchestratorResolveScopeResponse
	if err := json.Unmarshal(raw, &resp); err != nil {
		return "", err
	}
	return strings.TrimSpace(resp.SessionID), nil
}

// --- Built-in native ACP launch specs (matches lib/domain/models/acp_provider.dart) ---

type orchestratorBuiltinAcpSpec struct {
	providerID string
	label      string
	executable string
	args       []string
	// Only flags accepted before the native entrypoint. Terminal flags
	// can differ (OpenCode 2 rejects --auto before acp).
	yoloFlag        string
	yoloEnv         map[string]string
	requiredExe     string
	posixPreamble   string
	windowsPreamble string
}

// Match the app's Codex launch in lib/domain/models/acp_provider.dart.
// Resolve the CLI after the user's profile and explicit overrides, before
// the adapter can substitute its own bundled version.
const orchestratorCodexPosixPreamble = `[ -n "${NO_BROWSER+x}" ] || NO_BROWSER='1'; export NO_BROWSER; ` +
	`if [ -n "${CODEX_PATH+x}" ]; then export CODEX_PATH; else ` +
	`__flDirs="${PATH-}:"; while [ -n "$__flDirs" ]; do ` +
	`__flDir=${__flDirs%%:*}; __flDirs=${__flDirs#*:}; ` +
	`case "$__flDir" in /*) ;; *) continue;; esac; ` +
	`__flCodex="${__flDir%/}/codex"; ` +
	`[ -f "$__flCodex" ] && [ -x "$__flCodex" ] || continue; ` +
	`export CODEX_PATH="$__flCodex"; break; ` +
	`done; unset __flDirs __flDir __flCodex; fi; `

const orchestratorCodexWindowsPreamble = `if($null -eq $env:NO_BROWSER){ $env:NO_BROWSER='1' };` +
	`if($null -eq $env:CODEX_PATH){ ` +
	`$__flCodex=Get-Command codex -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1; ` +
	`if($null -ne $__flCodex){ $env:CODEX_PATH=$__flCodex.Path } };`

// Run only inside a Claude bridge. Keep in sync with acp_provider.dart.
const claudePosixPreamble = `if [ -n "${MONKEYMUX_CLAUDE_PROBE:-}" ]; then __flClaude=$("$MONKEYMUX_CLAUDE_PROBE" acp claude-probe </dev/null 2>/dev/null) || __flClaude=; [ -z "$__flClaude" ] || export CLAUDE_CODE_EXECUTABLE="$__flClaude"; unset __flClaude MONKEYMUX_CLAUDE_PROBE MONKEYMUX_CLAUDE_DIR; fi; `
const claudeWindowsPreamble = `if($env:MONKEYMUX_CLAUDE_PROBE){ $__flClaude=& $env:MONKEYMUX_CLAUDE_PROBE acp claude-probe; if($__flClaude){ $env:CLAUDE_CODE_EXECUTABLE=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($__flClaude)) }; $env:MONKEYMUX_CLAUDE_PROBE=$null; $env:MONKEYMUX_CLAUDE_DIR=$null };`

// Keep the recovery lookup and launch in sync with the Windows client.
// Restore the working directory even if a profile changes it.
const recoveryWindowsProfile = `$ProgressPreference='SilentlyContinue';$savedLocation=$PWD; ` +
	`$env:Path+=';'+[Environment]::ExpandEnvironmentVariables([string][Environment]::GetEnvironmentVariable('Path','User')); ` +
	`if($env:LOCALAPPDATA){$env:Path+=';'+(Join-Path $env:LOCALAPPDATA 'Programs\muse')}; ` +
	`foreach($p in @($PROFILE.AllUsersAllHosts,$PROFILE.AllUsersCurrentHost,$PROFILE.CurrentUserAllHosts,$PROFILE.CurrentUserCurrentHost)){if($p -and (Test-Path -LiteralPath $p)){try{& $p *> $null}catch{}}}; ` +
	`Set-Location -LiteralPath $savedLocation -ErrorAction Stop; `

// The official Muse shim is a batch file, which the adapter cannot spawn.
// Follow only the launcher's validated version selection, without updating.
const museWindowsPreamble = `if([string]::IsNullOrWhiteSpace($env:MUSE_CODE_EXECUTABLE)){ ` +
	`$m=(Get-Command muse -CommandType Application,ExternalScript -ErrorAction Stop|Select-Object -First 1).Source; ` +
	`if([IO.Path]::GetExtension($m) -ne '.exe'){$d=Split-Path -Parent $m; ` +
	`$v=[IO.File]::ReadAllText((Join-Path $d '.muse-version')).Trim(); ` +
	`if($v -notmatch '^\d+\.\d+\.\d+-R\d+(\.\d+)?$'){throw 'Invalid Muse version'}; ` +
	`$m=Join-Path $d ('muse-bin-'+$v+'.exe')}; ` +
	`if(!(Test-Path -LiteralPath $m -PathType Leaf)){throw 'Muse executable unavailable'}; $env:MUSE_CODE_EXECUTABLE=$m}; `

var orchestratorBuiltinAcpSpecs = map[string]orchestratorBuiltinAcpSpec{
	"copilot": {
		providerID: "builtin:copilot-cli",
		label:      "Copilot CLI",
		executable: "copilot",
		args:       []string{"--acp"},
		yoloFlag:   "--yolo",
	},
	"claude": {
		providerID:      "builtin:claude-agent-acp",
		label:           "Claude Code",
		executable:      "claude-agent-acp",
		posixPreamble:   claudePosixPreamble,
		windowsPreamble: claudeWindowsPreamble,
	},
	"codex": {
		providerID:      "builtin:codex-acp",
		label:           "Codex",
		executable:      "codex-acp",
		posixPreamble:   orchestratorCodexPosixPreamble,
		windowsPreamble: orchestratorCodexWindowsPreamble,
	},
	"opencode": {
		providerID: "builtin:opencode",
		label:      "OpenCode",
		executable: "opencode",
		args:       []string{"acp"},
		yoloEnv:    map[string]string{"OPENCODE_PERMISSION": `{"*":"allow"}`},
	},
	"cursor-agent": {
		providerID: "builtin:cursor-agent-acp",
		label:      "Cursor Agent",
		executable: "cursor-agent",
		args:       []string{"acp"},
		yoloFlag:   "--force",
	},
	"antigravity": {
		providerID: "builtin:antigravity-acp",
		label:      "Antigravity",
		executable: "agy",
		args:       []string{"acp"},
		yoloFlag:   "--dangerously-skip-permissions",
	},
	"pi": {
		providerID: "builtin:pi-acp",
		label:      "Pi",
		executable: "pi-acp",
	},
	"hermes": {
		providerID: "builtin:hermes-acp",
		label:      "Hermes",
		executable: "hermes",
		args:       []string{"acp"},
		yoloFlag:   "--yolo",
	},
	"openclaw": {
		providerID: "builtin:openclaw-acp",
		label:      "OpenClaw",
		executable: "openclaw",
		args:       []string{"acp"},
	},
	"grok": {
		providerID: "builtin:grok-build",
		label:      "Grok Build",
		executable: "grok",
		args:       []string{"agent", "stdio"},
		yoloFlag:   "--yolo",
	},
	"muse": {
		providerID:      "builtin:muse-code",
		label:           "Muse Code",
		executable:      "muse-code-acp",
		requiredExe:     "muse",
		windowsPreamble: museWindowsPreamble,
	},
}

// orchestratorAcpLaunchOverride allows tests to supply a synthetic ACP bridge
// command for a tool without requiring the real adapter on PATH.
var orchestratorAcpLaunchOverride func(tool string, yolo bool, extraArgs []string, env map[string]string) (providerID, label, command string, ok bool, err error)

func isOrchestratorBuiltinAcpInstalled(tool string) (providerID string, installed bool) {
	spec, ok := orchestratorBuiltinAcpSpecs[tool]
	if !ok {
		return "", false
	}
	if _, err := orchestratorLookPath(spec.executable); err != nil {
		return spec.providerID, false
	}
	if spec.requiredExe != "" {
		if _, err := orchestratorLookPath(spec.requiredExe); err != nil {
			return spec.providerID, false
		}
	}
	return spec.providerID, true
}

func resolveOrchestratorBuiltinAcpLaunch(
	rawAgent string,
	yolo bool,
	extraArgs []string,
	env map[string]string,
) (tool, providerID, label, command string, warnings []string, err error) {
	return resolveBuiltinAcpLaunch(context.Background(), rawAgent, yolo, extraArgs, env, false, orchestratorLookPath)
}

func resolveBuiltinAcpLaunch(
	ctx context.Context,
	rawAgent string, yolo bool, extraArgs []string, env map[string]string, recovery bool,
	lookPath func(string) (string, error),
) (tool, providerID, label, command string, warnings []string, err error) {
	tool, ok := resolveOrchestratorAgentTool(rawAgent)
	if !ok {
		return "", "", "", "", nil, fmt.Errorf("unknown coding agent %q; call list_available_agents to see supported agents", rawAgent)
	}
	if orchestratorAcpLaunchOverride != nil {
		if pid, lbl, cmd, handled, oErr := orchestratorAcpLaunchOverride(tool, yolo, extraArgs, env); handled || oErr != nil {
			return tool, pid, lbl, cmd, nil, oErr
		}
	}
	spec, ok := orchestratorBuiltinAcpSpecs[tool]
	if !ok {
		return "", "", "", "", nil, fmt.Errorf("agent %q has no built-in native ACP provider", tool)
	}
	exePath, lookErr := lookPath(spec.executable)
	if lookErr != nil {
		return "", "", "", "", nil, fmt.Errorf("native ACP provider for %q requires %q on PATH, which was not found", tool, spec.executable)
	}
	if spec.requiredExe != "" {
		if _, reqErr := lookPath(spec.requiredExe); reqErr != nil {
			return "", "", "", "", nil, fmt.Errorf("native ACP provider for %q also requires %q on PATH", tool, spec.requiredExe)
		}
	}
	if desc, ok := agentRegistry[tool]; ok && desc.acpPreflight != nil {
		if preErr := desc.acpPreflight(ctx); preErr != nil {
			return "", "", "", "", nil, preErr
		}
	}

	argv := make([]string, 0, 1+len(spec.args)+len(extraArgs)+2)
	argv = append(argv, exePath)
	if yolo && spec.yoloFlag != "" {
		argv = append(argv, spec.yoloFlag)
	}
	argv = append(argv, spec.args...)
	for _, arg := range extraArgs {
		if strings.ContainsRune(arg, 0) {
			return "", "", "", "", nil, errors.New("agent_args must not contain NUL bytes")
		}
		argv = append(argv, arg)
	}

	mergedEnv := map[string]string{}
	if yolo {
		for k, v := range spec.yoloEnv {
			mergedEnv[k] = v
		}
	}
	for k, v := range env {
		if !isValidOrchestratorEnvKey(k) || strings.ContainsRune(v, 0) {
			return "", "", "", "", nil, fmt.Errorf("invalid environment variable %q", k)
		}
		mergedEnv[k] = v
	}

	if recovery && runtime.GOOS == "windows" {
		spec.windowsPreamble = recoveryWindowsProfile + spec.windowsPreamble
	}
	cmdStr, err := spec.shellCommandForOS(runtime.GOOS, argv, mergedEnv)
	if err != nil {
		return "", "", "", "", nil, err
	}
	return tool, spec.providerID, spec.label, cmdStr, warnings, nil
}

func isValidOrchestratorEnvKey(key string) bool {
	if key == "" {
		return false
	}
	for i := 0; i < len(key); i++ {
		ch := key[i]
		isLetter := (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || ch == '_'
		isDigit := ch >= '0' && ch <= '9'
		if i == 0 && !isLetter {
			return false
		}
		if !isLetter && !isDigit {
			return false
		}
	}
	return true
}

func (spec orchestratorBuiltinAcpSpec) shellCommandForOS(goos string, argv []string, env map[string]string) (string, error) {
	if len(argv) == 0 {
		return "", errors.New("empty ACP launch command")
	}
	keys := make([]string, 0, len(env))
	for k, v := range env {
		if !isValidOrchestratorEnvKey(k) || strings.ContainsRune(v, 0) {
			return "", fmt.Errorf("invalid environment variable %q", k)
		}
		if k == retiredSessionEnvVar || (goos == "windows" && strings.EqualFold(k, retiredSessionEnvVar)) {
			continue
		}
		keys = append(keys, k)
	}
	sort.Strings(keys)
	if goos == "windows" {
		parts := make([]string, 0, len(keys)+3)
		for _, k := range keys {
			parts = append(parts, fmt.Sprintf("$env:%s=%s;", k, psSingleQuote(env[k])))
		}
		if spec.windowsPreamble != "" {
			parts = append(parts, spec.windowsPreamble)
		}
		cmdParts := make([]string, 0, len(argv))
		for i, a := range argv {
			if i == 0 {
				cmdParts = append(cmdParts, "& "+psSingleQuote(a))
			} else {
				cmdParts = append(cmdParts, psSingleQuote(a))
			}
		}
		parts = append(parts, strings.Join(cmdParts, " ")+";")
		parts = append(parts, "if ($null -ne $LASTEXITCODE) { exit $LASTEXITCODE }")
		script := strings.Join(parts, " ")
		encoded := encodePowerShellCommandUTF16LE(script)
		return "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, nil
	}
	parts := make([]string, 0, len(keys)+len(argv)+1)
	for _, k := range keys {
		assignment := k + "=" + shellQuote(env[k])
		if spec.posixPreamble != "" {
			// The lookup must see any PATH and CODEX_PATH overrides too.
			assignment = "export " + assignment + ";"
		}
		parts = append(parts, assignment)
	}
	if spec.posixPreamble != "" {
		parts = append(parts, spec.posixPreamble)
	}
	parts = append(parts, "exec")
	for _, a := range argv {
		parts = append(parts, shellQuote(a))
	}
	return orchestratorPosixSaveDirectory + orchestratorPosixLaunchPrefix +
		orchestratorPosixRestoreDirectory + strings.Join(parts, " "), nil
}

// The bridge starts the command in the window's working directory, and a
// startup file may change directory (`cd "$HOME"`). The provider reads its
// configuration and resolves relative paths from where it starts, so the
// launch returns to that directory after sourcing, and gives up rather than
// start the provider somewhere else. The app's command enters the directory
// it was asked for at the same point.
const (
	orchestratorPosixSaveDirectory    = `__monkeymux_acp_cwd=$PWD; `
	orchestratorPosixRestoreDirectory = `cd -- "$__monkeymux_acp_cwd" >/dev/null 2>&1 || exit 1; unset __monkeymux_acp_cwd; `
)

// orchestratorPosixFastPathEntries are the agent install directories
// (agentPosixPathEntries) followed by the user, Homebrew and system
// directories (_commonRemotePosixPathEntries) the app puts on PATH.
var orchestratorPosixFastPathEntries = []string{
	"$HOME/.opencode/bin",
	"$HOME/.grok/bin",
	"$HOME/.local/bin",
	"$HOME/bin",
	"$HOME/.bun/bin",
	"$HOME/.cargo/bin",
	"$HOME/homebrew/bin",
	"$HOME/homebrew/sbin",
	"/opt/homebrew/bin",
	"/usr/local/bin",
	"/usr/bin",
	"/bin",
	"/usr/sbin",
	"/sbin",
}

var orchestratorPosixPath = strings.Join(orchestratorPosixFastPathEntries, ":")
var orchestratorPosixFastPathExport = `export PATH="` + orchestratorPosixPath + `${PATH:+:$PATH}"; `
var orchestratorPosixFallbackPathExport = `export PATH="${PATH:+$PATH:}` + orchestratorPosixPath + `"; `

// zsh reads the system profile (including macOS path_helper) only on login.
// Keep the PATH output separate from startup banners and the bridge streams.
// Unlink a private file with separate write/read descriptors before starting
// the shell. A background job inheriting fd 3 cannot hold up a pipe read.
const posixZshLoginPath = `case "${SHELL##*/}" in zsh) ` +
	`if __fl_tmp=$(mktemp 2>/dev/null); then { rm -f -- "$__fl_tmp"; ` +
	`"$SHELL" -lic 'if [ -n "${ZSH_VERSION:-}" ]; then typeset -U path; fi; printf "%s" "$PATH" >&3' </dev/null >/dev/null 2>&1 || true; ` +
	`__fl_login=$(cat <&4); [ -z "$__fl_login" ] || export PATH="$__fl_login"; ` +
	`} 3>|"$__fl_tmp" 4<"$__fl_tmp"; unset __fl_tmp __fl_login; fi;; esac; `

// orchestratorPosixLaunchPrefix gives a native ACP provider started by the
// orchestrator the environment the app gives the same provider: it is the
// start of every POSIX command buildMonkeyMuxAcpProviderCommand builds
// (lib/domain/services/monkeymux_acp_bridge_service.dart), and
// testdata/acp_posix_launch_prefix.json holds it for both test suites. Here
// it sits between orchestratorPosixSaveDirectory and
// orchestratorPosixRestoreDirectory.
//
// The server runs a bridge's command as `$SHELL -c` with its own environment,
// which over SSH has a bare PATH. npm adapters such as claude-agent-acp,
// codex-acp, pi-acp and muse-code-acp start with `#!/usr/bin/env node`, and
// node is usually on a PATH only the user's startup files set (nvm, fnm,
// asdf), so the adapter has to start after those files are sourced. Sourcing
// them can push the bridge's browser shim down PATH and replace BROWSER, so
// both are put back afterwards. Some adapters wait for a reply to a terminal
// identity query unless TERM_PROGRAM is set.
var orchestratorPosixLaunchPrefix = orchestratorPosixFastPathExport +
	`{ [ -r ~/.profile ] && . ~/.profile; ` +
	`[ -n "${BASH_VERSION:-}" ] && [ -r ~/.bash_profile ] && . ~/.bash_profile; ` +
	`[ -n "${ZSH_VERSION:-}" ] && [ -r ~/.zprofile ] && . ~/.zprofile; :; } >/dev/null 2>&1; ` +
	`case "${SHELL##*/}" in ` +
	`zsh) [ -n "${ZSH_VERSION:-}" ] && [ -r ~/.zshrc ] && { . ~/.zshrc; :; } >/dev/null 2>&1;; ` +
	`bash) [ -n "${BASH_VERSION:-}" ] && [ -r ~/.bashrc ] && { . ~/.bashrc; :; } >/dev/null 2>&1;; ` +
	`esac; ` +
	posixZshLoginPath +
	orchestratorPosixFallbackPathExport +
	`[ -n "${` + acpBrowserDirEnv + `-}" ] && export PATH="$` + acpBrowserDirEnv + `:$PATH"; ` +
	`[ -n "${` + acpBrowserBinEnv + `-}" ] && export BROWSER="$` + acpBrowserBinEnv + `"; ` +
	`[ -n "${TERM_PROGRAM-}" ] || export TERM_PROGRAM=MonkeySSH; `

func encodePowerShellCommandUTF16LE(script string) string {
	units := utf16.Encode([]rune(script))
	raw := make([]byte, len(units)*2)
	for i, u := range units {
		raw[2*i] = byte(u)
		raw[2*i+1] = byte(u >> 8)
	}
	return base64.StdEncoding.EncodeToString(raw)
}

func psSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "''") + "'"
}
