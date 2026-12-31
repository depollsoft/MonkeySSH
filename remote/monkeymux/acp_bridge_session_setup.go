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

	acpSessionSetupsMax          = 64
	acpSessionOptionRequestsMax  = 256
	acpConfigObservedSeqsPerSess = 64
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
	fields             map[string]json.RawMessage
	modelObservedSeq   uint64
	modeObservedSeq    uint64
	configClearedSeq   uint64
	configObservedSeqs map[string]uint64
}

type acpSessionOptionRequest struct {
	sessionID       string
	method          string
	configID        string
	value           json.RawMessage
	modelID         string
	modeID          string
	observedSeq     uint64
	observedModeSeq uint64
	carriedMode     bool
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
		ID        string          `json:"id"`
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
		configID:  strings.TrimSpace(cmp.Or(raw.ConfigID, raw.ID)),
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

func acpIsArrayJSON(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '[' {
		return false
	}
	var items []json.RawMessage
	return json.Unmarshal(trimmed, &items) == nil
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
		// A view that attaches has only a load to learn them from.
		delete(b.transcript.whole, oldest)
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
		if key == "configOptions" && !acpIsArrayJSON(val) {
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

func acpConfigOptionItemID(item map[string]json.RawMessage) string {
	for _, key := range []string{"configId", "id"} {
		if raw, ok := item[key]; ok {
			var id string
			if json.Unmarshal(raw, &id) == nil {
				if trimmed := strings.TrimSpace(id); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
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
		if acpConfigOptionItemID(items[i]) != configID {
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

func acpIsPermissionLikeModeID(id string) bool {
	lower := strings.ToLower(strings.TrimSpace(id))
	return strings.Contains(lower, "permission") || strings.Contains(lower, "approval")
}

func acpLegacyObjectContainsID(raw json.RawMessage, listKey string, idKeys []string, target string) (hasList bool, found bool) {
	if !acpHasNonEmptyJSON(raw) || target == "" {
		return false, false
	}
	var obj map[string]json.RawMessage
	if json.Unmarshal(raw, &obj) != nil {
		return false, false
	}
	rawList, ok := obj[listKey]
	if !ok || !acpHasNonEmptyArrayJSON(rawList) {
		return false, false
	}
	var entries []map[string]json.RawMessage
	if json.Unmarshal(rawList, &entries) != nil || len(entries) == 0 {
		return false, false
	}
	for _, entry := range entries {
		for _, key := range idKeys {
			var id string
			if rawID, ok := entry[key]; ok && json.Unmarshal(rawID, &id) == nil {
				if strings.TrimSpace(id) == target {
					return true, true
				}
			}
		}
	}
	return true, false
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
	firstOpenCategoryMatch := -1
	firstOpenIDMatch := -1
	for i, item := range items {
		if !isSelect(item) {
			continue
		}
		var itemCat string
		if rawCat, ok := item["category"]; ok {
			_ = json.Unmarshal(rawCat, &itemCat)
		}
		itemID := acpConfigOptionItemID(item)
		catMatch := category != "" && strings.EqualFold(strings.TrimSpace(itemCat), category)
		idMatch := fallbackID != "" && strings.EqualFold(strings.TrimSpace(itemID), fallbackID)
		if !catMatch && !idMatch {
			continue
		}
		if acpHasNonEmptyArrayJSON(item["options"]) {
			if acpConfigOptionHasValue(item["options"], value) {
				if catMatch {
					matchIndex = i
					break
				}
				if matchIndex < 0 {
					matchIndex = i
				}
			}
			continue
		}
		if category == "mode" && acpIsPermissionLikeModeID(itemID) {
			continue
		}
		if catMatch && firstOpenCategoryMatch < 0 {
			firstOpenCategoryMatch = i
		} else if idMatch && firstOpenIDMatch < 0 {
			firstOpenIDMatch = i
		}
	}
	if matchIndex < 0 {
		if firstOpenCategoryMatch >= 0 {
			matchIndex = firstOpenCategoryMatch
		} else {
			matchIndex = firstOpenIDMatch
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

type acpSelectConfigCandidate struct {
	id    string
	value string
}

func findAcpSelectConfigOptionValues(rawOptions json.RawMessage, category, fallbackID string) []acpSelectConfigCandidate {
	if !acpHasNonEmptyArrayJSON(rawOptions) {
		return nil
	}
	var items []struct {
		ConfigID     string          `json:"configId"`
		ID           string          `json:"id"`
		Category     string          `json:"category"`
		Type         string          `json:"type"`
		CurrentValue json.RawMessage `json:"currentValue"`
	}
	if json.Unmarshal(rawOptions, &items) != nil {
		return nil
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
	var byCat, byID []acpSelectConfigCandidate
	for _, item := range items {
		if !isSelect(item.Type) {
			continue
		}
		val := readStr(item.CurrentValue)
		if val == "" {
			continue
		}
		itemID := strings.TrimSpace(cmp.Or(item.ConfigID, item.ID))
		if category != "" && strings.EqualFold(strings.TrimSpace(item.Category), category) {
			byCat = append(byCat, acpSelectConfigCandidate{id: itemID, value: val})
		} else if fallbackID != "" && strings.EqualFold(itemID, fallbackID) {
			byID = append(byID, acpSelectConfigCandidate{id: itemID, value: val})
		}
	}
	return append(byCat, byID...)
}

func syncLegacySetupFromConfigOptions(entry *acpStoredSessionSetup) (matchedModel bool, matchedMode bool) {
	if entry == nil {
		return false, false
	}
	rawOptions, ok := entry.fields["configOptions"]
	if !ok || !acpHasNonEmptyArrayJSON(rawOptions) {
		return false, false
	}
	modelCandidates := findAcpSelectConfigOptionValues(rawOptions, "model", "model")
	if len(modelCandidates) > 0 {
		hasLegacyModelField := false
		for _, key := range []string{"models", "modelState"} {
			raw, exists := entry.fields[key]
			if !exists {
				continue
			}
			hasLegacyModelField = true
			for _, candidate := range modelCandidates {
				hasList, found := acpLegacyObjectContainsID(raw, "availableModels", []string{"modelId", "id"}, candidate.value)
				if hasList && !found {
					continue
				}
				matchedModel = true
				if patched, ok := patchAcpObjectStringField(raw, []string{"currentModelId", "modelId"}, candidate.value); ok {
					entry.fields[key] = patched
				}
				break
			}
		}
		if !hasLegacyModelField {
			matchedModel = true
		}
	}
	modeCandidates := findAcpSelectConfigOptionValues(rawOptions, "mode", "mode")
	if len(modeCandidates) > 0 {
		if raw, exists := entry.fields["modes"]; exists {
			for _, candidate := range modeCandidates {
				hasList, found := acpLegacyObjectContainsID(raw, "availableModes", []string{"id"}, candidate.value)
				if hasList {
					if !found {
						continue
					}
				} else if acpIsPermissionLikeModeID(candidate.id) {
					continue
				}
				matchedMode = true
				if patched, ok := patchAcpObjectStringField(raw, []string{"currentModeId", "modeId"}, candidate.value); ok {
					entry.fields["modes"] = patched
				}
				break
			}
		} else {
			for _, candidate := range modeCandidates {
				if !acpIsPermissionLikeModeID(candidate.id) {
					matchedMode = true
					break
				}
			}
		}
	}
	return matchedModel, matchedMode
}

func patchAcpProviderMetaMode(rawMeta json.RawMessage, modeID string) (json.RawMessage, bool) {
	if !acpHasNonEmptyJSON(rawMeta) || modeID == "" {
		return rawMeta, false
	}
	var meta map[string]json.RawMessage
	if json.Unmarshal(rawMeta, &meta) != nil {
		return rawMeta, false
	}
	rawConfig, ok := meta["x.ai/sessionConfig"]
	if !ok || !acpHasNonEmptyJSON(rawConfig) {
		return rawMeta, false
	}
	var config map[string]json.RawMessage
	if json.Unmarshal(rawConfig, &config) != nil {
		return rawMeta, false
	}
	rawOptions, ok := config["options"]
	if !ok || !acpHasNonEmptyArrayJSON(rawOptions) {
		return rawMeta, false
	}
	var options []map[string]json.RawMessage
	if json.Unmarshal(rawOptions, &options) != nil {
		return rawMeta, false
	}
	hasTarget := false
	for _, option := range options {
		var cat, id string
		_ = json.Unmarshal(option["category"], &cat)
		_ = json.Unmarshal(option["id"], &id)
		if strings.TrimSpace(cat) == "mode" && strings.TrimSpace(id) == modeID {
			hasTarget = true
			break
		}
	}
	if !hasTarget {
		return rawMeta, false
	}
	trueJSON := json.RawMessage(`true`)
	falseJSON := json.RawMessage(`false`)
	changed := false
	for i := range options {
		var cat, id string
		_ = json.Unmarshal(options[i]["category"], &cat)
		if strings.TrimSpace(cat) != "mode" {
			continue
		}
		_ = json.Unmarshal(options[i]["id"], &id)
		want := falseJSON
		if strings.TrimSpace(id) == modeID {
			want = trueJSON
		}
		if !bytes.Equal(bytes.TrimSpace(options[i]["selected"]), want) {
			options[i]["selected"] = want
			changed = true
		}
	}
	if !changed {
		return rawMeta, false
	}
	marshaledOptions, err := json.Marshal(options)
	if err != nil {
		return rawMeta, false
	}
	config["options"] = marshaledOptions
	marshaledConfig, err := json.Marshal(config)
	if err != nil {
		return rawMeta, false
	}
	meta["x.ai/sessionConfig"] = marshaledConfig
	marshaledMeta, err := json.Marshal(meta)
	if err != nil {
		return rawMeta, false
	}
	return marshaledMeta, true
}

func (e *acpStoredSessionSetup) markConfigObserved(configID string) {
	if e == nil {
		return
	}
	key := strings.ToLower(strings.TrimSpace(configID))
	if key == "" {
		return
	}
	if e.configObservedSeqs == nil {
		e.configObservedSeqs = make(map[string]uint64)
	}
	if _, exists := e.configObservedSeqs[key]; !exists && len(e.configObservedSeqs) >= acpConfigObservedSeqsPerSess {
		return
	}
	e.configObservedSeqs[key]++
}

func markConfigOptionsObserved(entry *acpStoredSessionSetup, rawOptions json.RawMessage, carriedMode bool) {
	if entry == nil || !acpIsArrayJSON(rawOptions) {
		return
	}
	var items []map[string]json.RawMessage
	if json.Unmarshal(rawOptions, &items) != nil {
		return
	}
	if len(items) == 0 {
		entry.configClearedSeq++
		return
	}
	for _, item := range items {
		if id := acpConfigOptionItemID(item); id != "" && !(carriedMode && id == "mode") {
			entry.markConfigObserved(id)
		}
	}
}

func acpMatchingSelectConfigOptionID(
	rawOptions json.RawMessage,
	category string,
	fallbackID string,
	value string,
) string {
	if !acpHasNonEmptyArrayJSON(rawOptions) || value == "" {
		return ""
	}
	var items []map[string]json.RawMessage
	if json.Unmarshal(rawOptions, &items) != nil {
		return ""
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
	matchID := ""
	firstOpenCategoryID := ""
	firstOpenFallbackID := ""
	for _, item := range items {
		if !isSelect(item) {
			continue
		}
		var itemCat string
		if rawCat, ok := item["category"]; ok {
			_ = json.Unmarshal(rawCat, &itemCat)
		}
		itemID := acpConfigOptionItemID(item)
		if itemID == "" {
			continue
		}
		catMatch := category != "" && strings.EqualFold(strings.TrimSpace(itemCat), category)
		idMatch := fallbackID != "" && strings.EqualFold(itemID, fallbackID)
		if !catMatch && !idMatch {
			continue
		}
		if acpHasNonEmptyArrayJSON(item["options"]) {
			if acpConfigOptionHasValue(item["options"], value) {
				if catMatch {
					return itemID
				}
				if matchID == "" {
					matchID = itemID
				}
			}
			continue
		}
		if category == "mode" && acpIsPermissionLikeModeID(itemID) {
			continue
		}
		if catMatch && firstOpenCategoryID == "" {
			firstOpenCategoryID = itemID
		} else if idMatch && firstOpenFallbackID == "" {
			firstOpenFallbackID = itemID
		}
	}
	if matchID != "" {
		return matchID
	}
	if firstOpenCategoryID != "" {
		return firstOpenCategoryID
	}
	return firstOpenFallbackID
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
	if raw, ok := entry.fields["_meta"]; ok {
		if patched, ok := patchAcpProviderMetaMode(raw, modeID); ok {
			entry.fields["_meta"] = patched
			changed = true
		}
	}
	if !changed {
		return acpWireMessage{}, false
	}
	return b.sessionSetupFrameLocked(sessionID, entry)
}

func (b *acpBridge) sessionSetupObservedSeqLocked(sessionID, method, configID string) uint64 {
	entry := b.sessionSetups[sessionID]
	if entry == nil {
		return 0
	}
	switch method {
	case "session/set_model":
		return entry.modelObservedSeq
	case "session/set_mode":
		return entry.modeObservedSeq
	case "session/set_config_option":
		key := strings.ToLower(strings.TrimSpace(configID))
		return entry.configClearedSeq + entry.configObservedSeqs[key]
	default:
		return 0
	}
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
		if acpIsArrayJSON(notification.Update.ConfigOptions) {
			entry := b.ensureSessionSetupLocked(sessionID)
			rawOpts := slices.Clone(bytes.TrimSpace(notification.Update.ConfigOptions))
			markConfigOptionsObserved(entry, rawOpts, false)
			entry.fields["configOptions"] = rawOpts
			matchedModel, matchedMode := syncLegacySetupFromConfigOptions(entry)
			if matchedModel {
				entry.modelObservedSeq++
			}
			if matchedMode {
				entry.modeObservedSeq++
			}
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
			entry := b.ensureSessionSetupLocked(sessionID)
			entry.modelObservedSeq++
			if raw, ok := entry.fields["configOptions"]; ok {
				if id := acpMatchingSelectConfigOptionID(raw, "model", "model", reported); id != "" {
					entry.markConfigObserved(id)
				}
			}
			return b.patchSessionSetupModelLocked(sessionID, reported)
		}
	case "current_mode_update":
		reported := strings.TrimSpace(cmp.Or(notification.Update.CurrentModeID, notification.Update.ModeID))
		if reported != "" {
			entry := b.ensureSessionSetupLocked(sessionID)
			entry.modeObservedSeq++
			if raw, ok := entry.fields["configOptions"]; ok {
				if id := acpMatchingSelectConfigOptionID(raw, "mode", "mode", reported); id != "" {
					entry.markConfigObserved(id)
				}
			}
			return b.patchSessionSetupModeLocked(sessionID, reported)
		}
	}
	return acpWireMessage{}, false
}

func handoffSelectSpecAllowsValue(spec handoffSelectSpec, value string, isMode bool) bool {
	if spec.optionID == "" || value == "" {
		return false
	}
	if len(spec.options) > 0 {
		for _, opt := range spec.options {
			if strings.TrimSpace(opt.id) == value {
				return true
			}
		}
		return false
	}
	return !isMode || !acpIsPermissionLikeModeID(spec.optionID)
}

// A reply to any selector can include an older mode. Reconcile once, before
// sharing it with peers, retaining it for reattach or waking a host request.
func (b *acpBridge) reconcileConfigModeLocked(req acpSessionOptionRequest, result json.RawMessage) (json.RawMessage, bool) {
	if b.providerID != "builtin:antigravity-acp" || req.method != acpSetConfigOptionMethod {
		return result, false
	}
	var answer map[string]json.RawMessage
	var options []map[string]json.RawMessage
	if json.Unmarshal(result, &answer) != nil || json.Unmarshal(answer["configOptions"], &options) != nil || len(options) == 0 {
		return result, false
	}
	// A newer live report supersedes this reply's mode. An unrelated
	// partial reply must also keep the selector, even without a live update.
	stale := b.sessionSetupObservedSeqLocked(req.sessionID, "session/set_mode", "") != req.observedModeSeq
	index := slices.IndexFunc(options, func(item map[string]json.RawMessage) bool {
		return acpConfigOptionItemID(item) == "mode"
	})
	if index >= 0 {
		if !stale {
			return result, false
		}
		mode := b.sessionOptions[req.sessionID].modeSpec().current
		options[index]["currentValue"], _ = json.Marshal(mode)
	} else {
		entry := b.sessionSetups[req.sessionID]
		if req.configID == "mode" || entry == nil {
			return result, false
		}
		var retained []map[string]json.RawMessage
		if json.Unmarshal(entry.fields["configOptions"], &retained) != nil {
			return result, false
		}
		previous := slices.IndexFunc(retained, func(item map[string]json.RawMessage) bool {
			return acpConfigOptionItemID(item) == "mode"
		})
		if previous < 0 {
			return result, false
		}
		options = append(options, retained[previous])
	}
	answer["configOptions"], _ = json.Marshal(options)
	patched, _ := json.Marshal(answer)
	return patched, true
}

// A recovery checkpoint can run before the app sends its updated policy.
// Drop the session grant atomically with a confirmed downgrade, without
// changing an older client's local edit grant on an initial Default setup.
func (b *acpBridge) noteAntigravityDowngradeLocked(sessionID, previous string) {
	if (previous != "auto" && previous != "accept-edits") || b.providerID != "builtin:antigravity-acp" {
		return
	}
	mode := b.sessionOptions[sessionID].modeSpec().current
	if (mode == "default" || mode == "plan") && b.hostPermissionPolicyForSessionLocked(sessionID) == acpPermissionPolicyAutoAcceptEdits {
		if b.hostPermissionPolicyBySession == nil {
			b.hostPermissionPolicyBySession = make(map[string]string)
		}
		b.hostPermissionPolicyBySession[sessionID] = acpPermissionPolicyAsk
	}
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
	if b.providerID == "builtin:antigravity-acp" {
		if req.method == "session/set_mode" && b.sessionSetupObservedSeqLocked(req.sessionID, req.method, "") != req.observedSeq {
			return acpWireMessage{}, false
		}
		defer b.noteAntigravityDowngradeLocked(req.sessionID, b.sessionOptions[req.sessionID].modeSpec().current)
	}
	switch req.method {
	case "session/set_config_option":
		// An empty Antigravity reply only acknowledges the request. Keep
		// the last reported mode until an authoritative update arrives.
		if b.providerID == "builtin:antigravity-acp" && req.configID == "mode" {
			var result struct {
				ConfigOptions []json.RawMessage
			}
			if json.Unmarshal(rawResult, &result) != nil {
				return acpWireMessage{}, false
			}
			if current, _, _, _ := findHandoffConfigOptionCurrent(result.ConfigOptions, "mode"); current == "" {
				return acpWireMessage{}, false
			}
		}
		var answer struct {
			ConfigOptions json.RawMessage `json:"configOptions"`
		}
		if json.Unmarshal(rawResult, &answer) == nil && acpIsArrayJSON(answer.ConfigOptions) {
			entry := b.ensureSessionSetupLocked(req.sessionID)
			rawOpts := slices.Clone(bytes.TrimSpace(answer.ConfigOptions))
			markConfigOptionsObserved(entry, rawOpts, req.carriedMode)
			entry.fields["configOptions"] = rawOpts
			matchedModel, matchedMode := syncLegacySetupFromConfigOptions(entry)
			if matchedModel {
				entry.modelObservedSeq++
			}
			if matchedMode && !req.carriedMode {
				entry.modeObservedSeq++
			}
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
		// Only synthesize the requested value when no authoritative update
		// targeting this config option arrived since the request was sent.
		if b.sessionSetupObservedSeqLocked(req.sessionID, req.method, req.configID) != req.observedSeq {
			return acpWireMessage{}, false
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
		explicit := strings.TrimSpace(parseHandoffSetModelResult(rawResult))
		reported := explicit
		if reported == "" {
			// Only fall back to the requested model when no authoritative
			// current_model_update arrived while this RPC was in flight.
			if b.sessionSetupObservedSeqLocked(req.sessionID, req.method, "") != req.observedSeq {
				return acpWireMessage{}, false
			}
			reported = strings.TrimSpace(req.modelID)
		} else if entry := b.ensureSessionSetupLocked(req.sessionID); entry != nil {
			entry.modelObservedSeq++
			if raw, ok := entry.fields["configOptions"]; ok {
				if id := acpMatchingSelectConfigOptionID(raw, "model", "model", reported); id != "" {
					entry.markConfigObserved(id)
				}
			}
		}
		if reported != "" {
			if b.sessionOptions == nil {
				b.sessionOptions = map[string]handoffSessionOptions{}
			}
			cur := b.sessionOptions[req.sessionID]
			cur.hasLegacyModels = true
			cur.legacyModel = reported
			if spec := cur.modelSpec(); handoffSelectSpecAllowsValue(spec, reported, false) {
				cur.setSelectCurrent(spec.optionID, reported)
			}
			b.sessionOptions[req.sessionID] = cur
			b.bumpOptionsUpdateLocked()
			return b.patchSessionSetupModelLocked(req.sessionID, reported)
		}
	case "session/set_mode":
		explicit := strings.TrimSpace(parseHandoffSetModeResult(rawResult))
		reported := explicit
		if reported == "" {
			// Only fall back to the requested mode when no authoritative
			// current_mode_update arrived while this RPC was in flight.
			if b.sessionSetupObservedSeqLocked(req.sessionID, req.method, "") != req.observedSeq {
				return acpWireMessage{}, false
			}
			reported = strings.TrimSpace(req.modeID)
		}
		if reported != "" && (explicit != "" || b.providerID == "builtin:antigravity-acp") {
			entry := b.ensureSessionSetupLocked(req.sessionID)
			entry.modeObservedSeq++
			if raw, ok := entry.fields["configOptions"]; ok {
				if id := acpMatchingSelectConfigOptionID(raw, "mode", "mode", reported); id != "" {
					entry.markConfigObserved(id)
				}
			}
		}
		if reported != "" {
			if b.sessionOptions == nil {
				b.sessionOptions = map[string]handoffSessionOptions{}
			}
			cur := b.sessionOptions[req.sessionID]
			cur.hasLegacyModes = true
			cur.legacyMode = reported
			if spec := cur.modeSpec(); handoffSelectSpecAllowsValue(spec, reported, true) {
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
