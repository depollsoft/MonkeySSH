package main

import (
	"bytes"
	"cmp"
	"encoding/json"
	"slices"
	"strings"
)

const (
	// acpSessionSetupCapability is advertised in a bridge's hello and a
	// client's attach hello when the client accepts bridge-primed
	// monkeyssh/session/setup notifications.
	acpSessionSetupCapability = "session_setup"

	// acpSessionSetupMethod carries a session's latest setup options (models,
	// modes, configOptions, availableCommands, _meta) to clients that attach
	// after session/new or session/load already ran, or when another client or
	// the orchestrator changes an option.
	acpSessionSetupMethod = "monkeyssh/session/setup"

	acpSessionSetupsMax         = 64
	acpSessionOptionRequestsMax = 256
)

var acpSessionSetupKeys = []string{
	"modes",
	"models",
	"modelState",
	"configOptions",
	"availableCommands",
	"_meta",
}

type acpStoredSessionSetup struct {
	fields map[string]json.RawMessage
}

type acpSessionOptionRequest struct {
	sessionID string
	method    string
	configID  string
	value     json.RawMessage
	modelID   string
	modeID    string
}

func isAcpSessionOptionMethod(method string) bool {
	switch method {
	case "session/set_config_option", "session/set_model", "session/set_mode":
		return true
	default:
		return false
	}
}

func parseAcpSessionOptionRequest(method string, params json.RawMessage) (acpSessionOptionRequest, bool) {
	if !isAcpSessionOptionMethod(method) || len(params) == 0 {
		return acpSessionOptionRequest{}, false
	}
	var raw struct {
		SessionID string          `json:"sessionId"`
		ConfigID  string          `json:"configId"`
		Value     json.RawMessage `json:"value"`
		ModelID   string          `json:"modelId"`
		ModeID    string          `json:"modeId"`
	}
	if json.Unmarshal(params, &raw) != nil || !validAcpSessionID(raw.SessionID) {
		return acpSessionOptionRequest{}, false
	}
	req := acpSessionOptionRequest{
		sessionID: raw.SessionID,
		method:    method,
		configID:  strings.TrimSpace(raw.ConfigID),
		modelID:   strings.TrimSpace(raw.ModelID),
		modeID:    strings.TrimSpace(raw.ModeID),
	}
	if trimmed := bytes.TrimSpace(raw.Value); len(trimmed) > 0 && string(trimmed) != "null" {
		req.value = slices.Clone(trimmed)
	}
	return req, true
}

func acpHasNonEmptyJSON(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	return len(trimmed) > 0 && string(trimmed) != "null"
}

func acpHasNonEmptyArrayJSON(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '[' {
		return false
	}
	var items []json.RawMessage
	return json.Unmarshal(trimmed, &items) == nil && len(items) > 0
}

func (b *acpBridge) ensureSessionSetupLocked(sessionID string) *acpStoredSessionSetup {
	if b.sessionSetups == nil {
		b.sessionSetups = make(map[string]*acpStoredSessionSetup)
	}
	if existing, ok := b.sessionSetups[sessionID]; ok {
		return existing
	}
	for len(b.sessionSetupOrder) >= acpSessionSetupsMax {
		oldest := b.sessionSetupOrder[0]
		b.sessionSetupOrder = b.sessionSetupOrder[1:]
		delete(b.sessionSetups, oldest)
	}
	entry := &acpStoredSessionSetup{
		fields: make(map[string]json.RawMessage),
	}
	b.sessionSetups[sessionID] = entry
	b.sessionSetupOrder = append(b.sessionSetupOrder, sessionID)
	return entry
}

// recordSessionSetupLocked captures the ACP setup fields from a session/new,
// session/load, session/resume, or session/fork response for sessionID and
// returns a ready-to-send monkeyssh/session/setup frame when non-empty.
func (b *acpBridge) recordSessionSetupLocked(sessionID string, rawResult json.RawMessage) (acpWireMessage, bool) {
	if !validAcpSessionID(sessionID) || len(rawResult) == 0 {
		return acpWireMessage{}, false
	}
	var parsed map[string]json.RawMessage
	if json.Unmarshal(rawResult, &parsed) != nil || len(parsed) == 0 {
		return acpWireMessage{}, false
	}
	captured := make(map[string]json.RawMessage, len(acpSessionSetupKeys))
	for _, key := range acpSessionSetupKeys {
		val, ok := parsed[key]
		if !ok || !acpHasNonEmptyJSON(val) {
			continue
		}
		if key == "configOptions" && !acpHasNonEmptyArrayJSON(val) {
			continue
		}
		captured[key] = slices.Clone(bytes.TrimSpace(val))
	}
	if len(captured) == 0 {
		return acpWireMessage{}, false
	}
	entry := b.ensureSessionSetupLocked(sessionID)
	for key, val := range captured {
		entry.fields[key] = val
	}
	return b.sessionSetupFrameLocked(sessionID, entry)
}

func patchAcpObjectStringField(raw json.RawMessage, keys []string, value string) (json.RawMessage, bool) {
	if !acpHasNonEmptyJSON(raw) || value == "" {
		return raw, false
	}
	var obj map[string]json.RawMessage
	if json.Unmarshal(raw, &obj) != nil || obj == nil {
		return raw, false
	}
	encoded, err := json.Marshal(value)
	if err != nil {
		return raw, false
	}
	updated := false
	for _, key := range keys {
		if _, exists := obj[key]; exists {
			if !bytes.Equal(bytes.TrimSpace(obj[key]), encoded) {
				obj[key] = encoded
				updated = true
			}
		}
	}
	if !updated {
		if !bytes.Equal(bytes.TrimSpace(obj[keys[0]]), encoded) {
			obj[keys[0]] = encoded
			updated = true
		}
	}
	if !updated {
		return raw, false
	}
	marshaled, err := json.Marshal(obj)
	if err != nil {
		return raw, false
	}
	return marshaled, true
}

func patchAcpConfigOptionValue(rawOptions json.RawMessage, configID string, value json.RawMessage) (json.RawMessage, bool) {
	if !acpHasNonEmptyArrayJSON(rawOptions) || configID == "" || !acpHasNonEmptyJSON(value) {
		return rawOptions, false
	}
	var items []map[string]json.RawMessage
	if json.Unmarshal(rawOptions, &items) != nil {
		return rawOptions, false
	}
	changed := false
	for i := range items {
		var id string
		if json.Unmarshal(items[i]["id"], &id) != nil || strings.TrimSpace(id) != configID {
			continue
		}
		if !bytes.Equal(bytes.TrimSpace(items[i]["currentValue"]), value) {
			items[i]["currentValue"] = slices.Clone(value)
			changed = true
		}
		break
	}
	if !changed {
		return rawOptions, false
	}
	marshaled, err := json.Marshal(items)
	if err != nil {
		return rawOptions, false
	}
	return marshaled, true
}

func acpConfigOptionHasValue(rawOptions json.RawMessage, value string) bool {
	if !acpHasNonEmptyArrayJSON(rawOptions) || value == "" {
		return false
	}
	var entries []struct {
		Value   string `json:"value"`
		Options []struct {
			Value string `json:"value"`
		} `json:"options"`
	}
	if json.Unmarshal(rawOptions, &entries) != nil {
		return false
	}
	for _, entry := range entries {
		if strings.TrimSpace(entry.Value) == value {
			return true
		}
		for _, nested := range entry.Options {
			if strings.TrimSpace(nested.Value) == value {
				return true
			}
		}
	}
	return false
}

func patchAcpSelectConfigOptionByCategoryOrID(
	rawOptions json.RawMessage,
	category string,
	fallbackID string,
	value string,
) (json.RawMessage, bool) {
	if !acpHasNonEmptyArrayJSON(rawOptions) || value == "" {
		return rawOptions, false
	}
	encoded, err := json.Marshal(value)
	if err != nil {
		return rawOptions, false
	}
	var items []map[string]json.RawMessage
	if json.Unmarshal(rawOptions, &items) != nil {
		return rawOptions, false
	}
	isSelect := func(item map[string]json.RawMessage) bool {
		var kind string
		if rawType, ok := item["type"]; ok && acpHasNonEmptyJSON(rawType) {
			if json.Unmarshal(rawType, &kind) != nil {
				return false
			}
			kind = strings.TrimSpace(kind)
		}
		return kind == "" || strings.EqualFold(kind, "select")
	}
	matchIndex := -1
	firstCategoryMatch := -1
	firstIDMatch := -1
	for i, item := range items {
		if !isSelect(item) {
			continue
		}
		var itemCat, itemID string
		if rawCat, ok := item["category"]; ok {
			_ = json.Unmarshal(rawCat, &itemCat)
		}
		if rawID, ok := item["id"]; ok {
			_ = json.Unmarshal(rawID, &itemID)
		}
		catMatch := category != "" && strings.EqualFold(strings.TrimSpace(itemCat), category)
		idMatch := fallbackID != "" && strings.EqualFold(strings.TrimSpace(itemID), fallbackID)
		if catMatch {
			if firstCategoryMatch < 0 {
				firstCategoryMatch = i
			}
			if acpConfigOptionHasValue(item["options"], value) {
				matchIndex = i
				break
			}
		} else if idMatch {
			if firstIDMatch < 0 {
				firstIDMatch = i
			}
			if matchIndex < 0 && acpConfigOptionHasValue(item["options"], value) {
				matchIndex = i
			}
		}
	}
	if matchIndex < 0 {
		if firstCategoryMatch >= 0 {
			matchIndex = firstCategoryMatch
		} else {
			matchIndex = firstIDMatch
		}
	}
	if matchIndex < 0 {
		return rawOptions, false
	}
	if bytes.Equal(bytes.TrimSpace(items[matchIndex]["currentValue"]), encoded) {
		return rawOptions, false
	}
	items[matchIndex]["currentValue"] = encoded
	marshaled, err := json.Marshal(items)
	if err != nil {
		return rawOptions, false
	}
	return marshaled, true
}

func findAcpSelectConfigOptionCurrentValue(rawOptions json.RawMessage, category, fallbackID string) string {
	if !acpHasNonEmptyArrayJSON(rawOptions) {
		return ""
	}
	var items []struct {
		ID           string          `json:"id"`
		Category     string          `json:"category"`
		Type         string          `json:"type"`
		CurrentValue json.RawMessage `json:"currentValue"`
	}
	if json.Unmarshal(rawOptions, &items) != nil {
		return ""
	}
	isSelect := func(kind string) bool {
		kind = strings.TrimSpace(kind)
		return kind == "" || strings.EqualFold(kind, "select")
	}
	readStr := func(raw json.RawMessage) string {
		var val string
		if json.Unmarshal(raw, &val) != nil {
			return ""
		}
		return strings.TrimSpace(val)
	}
	for _, item := range items {
		if !isSelect(item.Type) {
			continue
		}
		if category != "" && strings.EqualFold(strings.TrimSpace(item.Category), category) {
			if val := readStr(item.CurrentValue); val != "" {
				return val
			}
		}
	}
	for _, item := range items {
		if !isSelect(item.Type) {
			continue
		}
		if fallbackID != "" && strings.EqualFold(strings.TrimSpace(item.ID), fallbackID) {
			if val := readStr(item.CurrentValue); val != "" {
				return val
			}
		}
	}
	return ""
}

func syncLegacySetupFromConfigOptions(entry *acpStoredSessionSetup) {
	if entry == nil {
		return
	}
	rawOptions, ok := entry.fields["configOptions"]
	if !ok || !acpHasNonEmptyArrayJSON(rawOptions) {
		return
	}
	if modelID := findAcpSelectConfigOptionCurrentValue(rawOptions, "model", "model"); modelID != "" {
		for _, key := range []string{"models", "modelState"} {
			if raw, exists := entry.fields[key]; exists {
				if patched, ok := patchAcpObjectStringField(raw, []string{"currentModelId", "modelId"}, modelID); ok {
					entry.fields[key] = patched
				}
			}
		}
	}
	if modeID := findAcpSelectConfigOptionCurrentValue(rawOptions, "mode", "mode"); modeID != "" {
		if raw, exists := entry.fields["modes"]; exists {
			if patched, ok := patchAcpObjectStringField(raw, []string{"currentModeId", "modeId"}, modeID); ok {
				entry.fields["modes"] = patched
			}
		}
	}
}

func (b *acpBridge) patchSessionSetupModelLocked(sessionID, modelID string) (acpWireMessage, bool) {
	if !validAcpSessionID(sessionID) || modelID == "" {
		return acpWireMessage{}, false
	}
	entry := b.sessionSetups[sessionID]
	if entry == nil {
		return acpWireMessage{}, false
	}
	changed := false
	for _, key := range []string{"models", "modelState"} {
		if raw, ok := entry.fields[key]; ok {
			if patched, ok := patchAcpObjectStringField(raw, []string{"currentModelId", "modelId"}, modelID); ok {
				entry.fields[key] = patched
				changed = true
			}
		}
	}
	if raw, ok := entry.fields["configOptions"]; ok {
		if patched, ok := patchAcpSelectConfigOptionByCategoryOrID(raw, "model", "model", modelID); ok {
			entry.fields["configOptions"] = patched
			changed = true
		}
	}
	if !changed {
		return acpWireMessage{}, false
	}
	return b.sessionSetupFrameLocked(sessionID, entry)
}

func (b *acpBridge) patchSessionSetupModeLocked(sessionID, modeID string) (acpWireMessage, bool) {
	if !validAcpSessionID(sessionID) || modeID == "" {
		return acpWireMessage{}, false
	}
	entry := b.sessionSetups[sessionID]
	if entry == nil {
		return acpWireMessage{}, false
	}
	changed := false
	if raw, ok := entry.fields["modes"]; ok {
		if patched, ok := patchAcpObjectStringField(raw, []string{"currentModeId", "modeId"}, modeID); ok {
			entry.fields["modes"] = patched
			changed = true
		}
	}
	if raw, ok := entry.fields["configOptions"]; ok {
		if patched, ok := patchAcpSelectConfigOptionByCategoryOrID(raw, "mode", "mode", modeID); ok {
			entry.fields["configOptions"] = patched
			changed = true
		}
	}
	if !changed {
		return acpWireMessage{}, false
	}
	return b.sessionSetupFrameLocked(sessionID, entry)
}

// observeSessionSetupUpdateLocked keeps the retained setup snapshot aligned
// with live session/update notifications and returns a refreshed setup frame
// for broadcast so attached clients keep their cached setup snapshot current.
func (b *acpBridge) observeSessionSetupUpdateLocked(sessionID, kind string, params json.RawMessage) (acpWireMessage, bool) {
	if sessionID == "" {
		sessionID = b.sessionID
	}
	if !validAcpSessionID(sessionID) {
		return acpWireMessage{}, false
	}
	var notification struct {
		Update struct {
			CurrentModelID    string          `json:"currentModelId"`
			ModelID           string          `json:"modelId"`
			CurrentModeID     string          `json:"currentModeId"`
			ModeID            string          `json:"modeId"`
			ConfigOptions     json.RawMessage `json:"configOptions"`
			AvailableCommands json.RawMessage `json:"availableCommands"`
		} `json:"update"`
	}
	if json.Unmarshal(params, &notification) != nil {
		return acpWireMessage{}, false
	}
	switch kind {
	case "config_option_update":
		if acpHasNonEmptyArrayJSON(notification.Update.ConfigOptions) {
			entry := b.ensureSessionSetupLocked(sessionID)
			entry.fields["configOptions"] = slices.Clone(bytes.TrimSpace(notification.Update.ConfigOptions))
			syncLegacySetupFromConfigOptions(entry)
			return b.sessionSetupFrameLocked(sessionID, entry)
		}
	case "available_commands_update":
		if acpHasNonEmptyJSON(notification.Update.AvailableCommands) {
			entry := b.ensureSessionSetupLocked(sessionID)
			entry.fields["availableCommands"] = slices.Clone(bytes.TrimSpace(notification.Update.AvailableCommands))
			return b.sessionSetupFrameLocked(sessionID, entry)
		}
	case "current_model_update":
		reported := strings.TrimSpace(cmp.Or(notification.Update.CurrentModelID, notification.Update.ModelID))
		if reported != "" {
			return b.patchSessionSetupModelLocked(sessionID, reported)
		}
	case "current_mode_update":
		reported := strings.TrimSpace(cmp.Or(notification.Update.CurrentModeID, notification.Update.ModeID))
		if reported != "" {
			return b.patchSessionSetupModeLocked(sessionID, reported)
		}
	}
	return acpWireMessage{}, false
}

// applySessionOptionResponseLocked updates both the orchestrator options view
// and the retained client setup snapshot after a session/set_config_option,
// session/set_model, or session/set_mode call succeeds.
func (b *acpBridge) applySessionOptionResponseLocked(
	req acpSessionOptionRequest,
	rawResult json.RawMessage,
) (acpWireMessage, bool) {
	if !validAcpSessionID(req.sessionID) {
		return acpWireMessage{}, false
	}
	switch req.method {
	case "session/set_config_option":
		var answer struct {
			ConfigOptions json.RawMessage `json:"configOptions"`
		}
		if json.Unmarshal(rawResult, &answer) == nil && acpHasNonEmptyArrayJSON(answer.ConfigOptions) {
			entry := b.ensureSessionSetupLocked(req.sessionID)
			entry.fields["configOptions"] = slices.Clone(bytes.TrimSpace(answer.ConfigOptions))
			syncLegacySetupFromConfigOptions(entry)
			var list []json.RawMessage
			if json.Unmarshal(answer.ConfigOptions, &list) == nil && len(list) > 0 {
				if b.sessionOptions == nil {
					b.sessionOptions = map[string]handoffSessionOptions{}
				}
				cur := b.sessionOptions[req.sessionID]
				cur.mergeConfigOptions(list)
				b.sessionOptions[req.sessionID] = cur
				b.bumpOptionsUpdateLocked()
			}
			return b.sessionSetupFrameLocked(req.sessionID, entry)
		}
		if req.configID != "" && len(req.value) > 0 {
			if b.sessionOptions != nil {
				if cur, ok := b.sessionOptions[req.sessionID]; ok {
					var boolVal bool
					var strVal string
					if json.Unmarshal(req.value, &boolVal) == nil {
						cur.setBoolCurrent(req.configID, boolVal)
						b.sessionOptions[req.sessionID] = cur
						b.bumpOptionsUpdateLocked()
					} else if json.Unmarshal(req.value, &strVal) == nil && strVal != "" {
						cur.setSelectCurrent(req.configID, strVal)
						b.sessionOptions[req.sessionID] = cur
						b.bumpOptionsUpdateLocked()
					}
				}
			}
			if entry := b.sessionSetups[req.sessionID]; entry != nil {
				if patched, ok := patchAcpConfigOptionValue(entry.fields["configOptions"], req.configID, req.value); ok {
					entry.fields["configOptions"] = patched
					syncLegacySetupFromConfigOptions(entry)
					return b.sessionSetupFrameLocked(req.sessionID, entry)
				}
			}
		}
	case "session/set_model":
		reported := strings.TrimSpace(cmp.Or(parseHandoffSetModelResult(rawResult), req.modelID))
		if reported != "" {
			if b.sessionOptions == nil {
				b.sessionOptions = map[string]handoffSessionOptions{}
			}
			cur := b.sessionOptions[req.sessionID]
			cur.hasLegacyModels = true
			cur.legacyModel = reported
			if spec := cur.modelSpec(); spec.optionID != "" {
				cur.setSelectCurrent(spec.optionID, reported)
			}
			b.sessionOptions[req.sessionID] = cur
			b.bumpOptionsUpdateLocked()
			return b.patchSessionSetupModelLocked(req.sessionID, reported)
		}
	case "session/set_mode":
		reported := strings.TrimSpace(cmp.Or(parseHandoffSetModeResult(rawResult), req.modeID))
		if reported != "" {
			if b.sessionOptions == nil {
				b.sessionOptions = map[string]handoffSessionOptions{}
			}
			cur := b.sessionOptions[req.sessionID]
			cur.hasLegacyModes = true
			cur.legacyMode = reported
			if spec := cur.modeSpec(); spec.optionID != "" {
				cur.setSelectCurrent(spec.optionID, reported)
			}
			b.sessionOptions[req.sessionID] = cur
			b.bumpOptionsUpdateLocked()
			return b.patchSessionSetupModeLocked(req.sessionID, reported)
		}
	}
	return acpWireMessage{}, false
}

func (b *acpBridge) sessionSetupFrameLocked(sessionID string, entry *acpStoredSessionSetup) (acpWireMessage, bool) {
	if entry == nil || len(entry.fields) == 0 || !validAcpSessionID(sessionID) {
		return acpWireMessage{}, false
	}
	params := make(map[string]json.RawMessage, len(entry.fields)+1)
	encodedID, err := json.Marshal(sessionID)
	if err != nil {
		return acpWireMessage{}, false
	}
	params["sessionId"] = encodedID
	for _, key := range acpSessionSetupKeys {
		if val, ok := entry.fields[key]; ok && acpHasNonEmptyJSON(val) {
			params[key] = val
		}
	}
	if len(params) <= 1 {
		return acpWireMessage{}, false
	}
	encodedParams, err := json.Marshal(params)
	if err != nil {
		return acpWireMessage{}, false
	}
	payload, err := json.Marshal(struct {
		Version string          `json:"jsonrpc"`
		Method  string          `json:"method"`
		Params  json.RawMessage `json:"params"`
	}{
		Version: "2.0",
		Method:  acpSessionSetupMethod,
		Params:  encodedParams,
	})
	if err != nil {
		return acpWireMessage{}, false
	}
	frame := acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     "output",
		BridgeID: b.id,
		Data:     payload,
	}
	if !acpWireFrameFits(frame) {
		return acpWireMessage{}, false
	}
	return frame, true
}

func (b *acpBridge) appendPrimedSessionSetupsLocked(frames []acpWireMessage) []acpWireMessage {
	for _, sessionID := range b.sessionSetupOrder {
		entry := b.sessionSetups[sessionID]
		if frame, ok := b.sessionSetupFrameLocked(sessionID, entry); ok {
			frames = append(frames, frame)
		}
	}
	return frames
}
