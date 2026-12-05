package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"
)

const (
	acpMethodNotFoundCode    = -32601
	handoffMaxOptionDepth    = 4
	handoffMaxModelLabelClip = 80
)

// handoffModelUpdateWait bounds how long applyHandoffModel waits for a
// post-reply current_model_update or config_option_update notification when
// the switch RPC itself returned an empty response.
var handoffModelUpdateWait = 50 * time.Millisecond

type handoffModelOption struct {
	id        string
	name      string
	groupName string
}

type handoffSessionModels struct {
	optionID        string
	hasLegacyModels bool
	current         string
	models          []handoffModelOption
}

// parseHandoffSessionModels reads the model configuration from a session/new
// result, preferring ACP configOptions over the legacy models object.
func parseHandoffSessionModels(raw json.RawMessage) handoffSessionModels {
	var setup struct {
		ConfigOptions []json.RawMessage `json:"configOptions"`
		Models        *struct {
			Available      []json.RawMessage `json:"availableModels"`
			Models         []json.RawMessage `json:"models"`
			CurrentModelID string            `json:"currentModelId"`
			ModelID        string            `json:"modelId"`
		} `json:"models"`
	}
	if json.Unmarshal(raw, &setup) != nil {
		return handoffSessionModels{}
	}
	if spec, ok := parseHandoffModelConfigOption(setup.ConfigOptions); ok {
		return spec
	}
	if setup.Models == nil {
		return handoffSessionModels{}
	}
	spec := handoffSessionModels{
		hasLegacyModels: true,
		current:         strings.TrimSpace(cmp.Or(setup.Models.CurrentModelID, setup.Models.ModelID)),
	}
	items := setup.Models.Available
	if len(items) == 0 {
		items = setup.Models.Models
	}
	for _, entry := range items {
		var model struct {
			ID      string `json:"id"`
			ModelID string `json:"modelId"`
			Name    string `json:"name"`
		}
		if json.Unmarshal(entry, &model) != nil {
			continue
		}
		id := cmp.Or(model.ModelID, model.ID)
		if strings.TrimSpace(id) == "" {
			continue
		}
		spec.models = append(spec.models, handoffModelOption{
			id:   id,
			name: strings.TrimSpace(model.Name),
		})
	}
	return spec
}

// parseHandoffModelConfigOption extracts the model select option from a
// configOptions array (supporting both ACP v2 configId/groupId and v1
// id/group). A select option with category "model" wins; otherwise a select
// option whose id is "model" is used.
func parseHandoffModelConfigOption(options []json.RawMessage) (handoffSessionModels, bool) {
	var fallback *handoffSessionModels
	for _, raw := range options {
		var opt struct {
			ID           string            `json:"id"`
			ConfigID     string            `json:"configId"`
			Category     string            `json:"category"`
			Type         string            `json:"type"`
			CurrentValue json.RawMessage   `json:"currentValue"`
			Options      []json.RawMessage `json:"options"`
		}
		if json.Unmarshal(raw, &opt) != nil || opt.Type != "select" {
			continue
		}
		optID := cmp.Or(strings.TrimSpace(opt.ConfigID), strings.TrimSpace(opt.ID))
		if optID == "" {
			continue
		}
		isCategory := strings.EqualFold(strings.TrimSpace(opt.Category), "model")
		isID := strings.EqualFold(optID, "model")
		if !isCategory && (!isID || fallback != nil) {
			continue
		}
		var current string
		_ = json.Unmarshal(opt.CurrentValue, &current)
		spec := handoffSessionModels{
			optionID: optID,
			current:  current,
			models:   parseHandoffSelectOptions(opt.Options, "", 0),
		}
		if isCategory {
			return spec, true
		}
		fallback = &spec
	}
	if fallback != nil {
		return *fallback, true
	}
	return handoffSessionModels{}, false
}

func parseHandoffSelectOptions(rawOptions []json.RawMessage, group string, depth int) []handoffModelOption {
	if depth > handoffMaxOptionDepth {
		return nil
	}
	var values []handoffModelOption
	for _, raw := range rawOptions {
		var item struct {
			Value   string            `json:"value"`
			Name    string            `json:"name"`
			Group   *string           `json:"group"`
			GroupID *string           `json:"groupId"`
			Options []json.RawMessage `json:"options"`
		}
		if json.Unmarshal(raw, &item) != nil {
			continue
		}
		if item.Group != nil || item.GroupID != nil {
			var fallbackGroup string
			if item.GroupID != nil {
				fallbackGroup = *item.GroupID
			}
			if fallbackGroup == "" && item.Group != nil {
				fallbackGroup = *item.Group
			}
			nextGroup := strings.TrimSpace(cmp.Or(item.Name, fallbackGroup))
			if group != "" && nextGroup != "" {
				nextGroup = group + " · " + nextGroup
			} else if nextGroup == "" {
				nextGroup = group
			}
			values = append(values, parseHandoffSelectOptions(item.Options, nextGroup, depth+1)...)
			continue
		}
		if strings.TrimSpace(item.Value) == "" {
			continue
		}
		values = append(values, handoffModelOption{
			id:        item.Value,
			name:      strings.TrimSpace(item.Name),
			groupName: group,
		})
	}
	return values
}

// resolveHandoffModel matches wanted against the models advertised by the
// agent, returning the canonical model id or a user-facing error message.
func resolveHandoffModel(label string, spec handoffSessionModels, wanted string) (string, string) {
	if len(spec.models) == 0 {
		return wanted, ""
	}
	for _, m := range spec.models {
		if m.id == wanted {
			return m.id, ""
		}
	}
	matchTier := func(pred func(handoffModelOption) bool) (string, string, bool) {
		var matches []handoffModelOption
		seen := map[string]struct{}{}
		for _, m := range spec.models {
			if !pred(m) {
				continue
			}
			if _, ok := seen[m.id]; ok {
				continue
			}
			seen[m.id] = struct{}{}
			matches = append(matches, m)
		}
		switch len(matches) {
		case 0:
			return "", "", false
		case 1:
			return matches[0].id, "", true
		default:
			return "", fmt.Sprintf("Model %q matches more than one %s model: %s. Pass the exact model id.",
				handoffClip(wanted, handoffMaxModelLabelClip), label,
				formatHandoffModelList(matches, handoffMaxListedModels)), true
		}
	}

	if id, problem, done := matchTier(func(m handoffModelOption) bool {
		return strings.EqualFold(m.id, wanted)
	}); done {
		return id, problem
	}

	if id, problem, done := matchTier(func(m handoffModelOption) bool {
		if m.name != "" && strings.EqualFold(m.name, wanted) {
			return true
		}
		if m.groupName != "" {
			if m.name != "" && strings.EqualFold(m.groupName+" · "+m.name, wanted) {
				return true
			}
			if strings.EqualFold(m.groupName+"/"+m.id, wanted) {
				return true
			}
		}
		return false
	}); done {
		return id, problem
	}

	if id, problem, done := matchTier(func(m handoffModelOption) bool {
		after := handoffModelIDAfterSlash(m.id)
		return after != "" && strings.EqualFold(after, wanted)
	}); done {
		return id, problem
	}

	if normWanted := normalizeHandoffModelKey(wanted); normWanted != "" {
		if id, problem, done := matchTier(func(m handoffModelOption) bool {
			if normalizeHandoffModelKey(m.id) == normWanted {
				return true
			}
			if m.name != "" && normalizeHandoffModelKey(m.name) == normWanted {
				return true
			}
			if after := handoffModelIDAfterSlash(m.id); after != "" &&
				normalizeHandoffModelKey(after) == normWanted {
				return true
			}
			if m.groupName != "" && m.name != "" &&
				normalizeHandoffModelKey(m.groupName+" "+m.name) == normWanted {
				return true
			}
			return false
		}); done {
			return id, problem
		}
	}

	return "", fmt.Sprintf("%s does not have model %q. Available models: %s.",
		label, handoffClip(wanted, handoffMaxModelLabelClip),
		formatHandoffModelList(spec.models, handoffMaxListedModels))
}

func handoffModelIDAfterSlash(id string) string {
	idx := strings.LastIndexByte(id, '/')
	if idx < 0 || idx+1 >= len(id) {
		return ""
	}
	return id[idx+1:]
}

func normalizeHandoffModelKey(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	lastSep := true
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		if r == '-' || r == '_' || r == '.' || unicode.IsSpace(r) {
			if !lastSep {
				b.WriteByte('-')
				lastSep = true
			}
			continue
		}
		b.WriteRune(r)
		lastSep = false
	}
	return strings.TrimSuffix(b.String(), "-")
}

func formatHandoffModelList(models []handoffModelOption, limit int) string {
	shown := models
	extra := 0
	if limit > 0 && len(models) > limit {
		shown = models[:limit]
		extra = len(models) - limit
	}
	parts := make([]string, 0, len(shown)+1)
	for _, m := range shown {
		display := m.name
		if m.groupName != "" && display != "" {
			display = m.groupName + " · " + display
		}
		if display != "" && !strings.EqualFold(display, m.id) {
			parts = append(parts, fmt.Sprintf("%s (%s)", m.id, display))
		} else {
			parts = append(parts, m.id)
		}
	}
	if extra > 0 {
		parts = append(parts, fmt.Sprintf("... (+%d more)", extra))
	}
	return strings.Join(parts, ", ")
}

// findHandoffConfigOptionCurrent returns the currentValue of the option with
// id or configId equal to optionID, even when the reply omits category.
func findHandoffConfigOptionCurrent(options []json.RawMessage, optionID string) (string, bool) {
	for _, raw := range options {
		var opt struct {
			ID           string          `json:"id"`
			ConfigID     string          `json:"configId"`
			CurrentValue json.RawMessage `json:"currentValue"`
		}
		if json.Unmarshal(raw, &opt) != nil {
			continue
		}
		id := cmp.Or(strings.TrimSpace(opt.ConfigID), strings.TrimSpace(opt.ID))
		if id != optionID {
			continue
		}
		var current string
		if json.Unmarshal(opt.CurrentValue, &current) == nil {
			return current, true
		}
		return "", true
	}
	return "", false
}

// observeHandoffModelUpdate records model state reported by a child agent's
// session/update notifications (current_model_update or config_option_update)
// so applyHandoffModel can detect silently ignored switches.
func (s *handoffBridgeState) observeHandoffModelUpdate(task *handoffTask, params json.RawMessage) {
	var notification struct {
		Update struct {
			Kind           string            `json:"sessionUpdate"`
			CurrentModelID string            `json:"currentModelId"`
			ModelID        string            `json:"modelId"`
			ConfigOptions  []json.RawMessage `json:"configOptions"`
		} `json:"update"`
	}
	if json.Unmarshal(params, &notification) != nil {
		return
	}
	var reported string
	switch notification.Update.Kind {
	case "current_model_update":
		reported = strings.TrimSpace(cmp.Or(notification.Update.CurrentModelID, notification.Update.ModelID))
	case "config_option_update":
		s.mu.Lock()
		optionID := task.modelOptionID
		s.mu.Unlock()
		if optionID != "" {
			if current, ok := findHandoffConfigOptionCurrent(notification.Update.ConfigOptions, optionID); ok {
				reported = strings.TrimSpace(current)
			}
		}
		if reported == "" {
			if updated, ok := parseHandoffModelConfigOption(notification.Update.ConfigOptions); ok {
				reported = strings.TrimSpace(updated.current)
			}
		}
	default:
		return
	}
	if reported == "" {
		return
	}
	s.mu.Lock()
	task.observedModel = reported
	task.observedModelSeq++
	if task.observedModelCh != nil {
		close(task.observedModelCh)
		task.observedModelCh = nil
	}
	s.mu.Unlock()
}

func (s *handoffBridgeState) waitObservedModelAfter(
	ctx context.Context,
	task *handoffTask,
	beforeSeq uint64,
) (string, error) {
	s.mu.Lock()
	if task.observedModelSeq > beforeSeq {
		reported := task.observedModel
		s.mu.Unlock()
		return reported, nil
	}
	if handoffModelUpdateWait <= 0 {
		s.mu.Unlock()
		return "", ctx.Err()
	}
	ch := task.observedModelCh
	if ch == nil {
		ch = make(chan struct{})
		task.observedModelCh = ch
	}
	s.mu.Unlock()
	timer := time.NewTimer(handoffModelUpdateWait)
	defer timer.Stop()
	select {
	case <-ch:
	case <-timer.C:
	case <-ctx.Done():
		return "", ctx.Err()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if task.observedModelSeq > beforeSeq {
		return task.observedModel, nil
	}
	return "", nil
}

func parseHandoffSetModelResult(raw json.RawMessage) string {
	var answer struct {
		CurrentModelID string `json:"currentModelId"`
		ModelID        string `json:"modelId"`
		Models         *struct {
			CurrentModelID string `json:"currentModelId"`
			ModelID        string `json:"modelId"`
		} `json:"models"`
	}
	if json.Unmarshal(raw, &answer) != nil {
		return ""
	}
	if id := strings.TrimSpace(cmp.Or(answer.CurrentModelID, answer.ModelID)); id != "" {
		return id
	}
	if answer.Models != nil {
		return strings.TrimSpace(cmp.Or(answer.Models.CurrentModelID, answer.Models.ModelID))
	}
	return ""
}

func verifyHandoffModelApplied(label, targetID, reported string, spec handoffSessionModels) string {
	if reported == "" || reported == targetID {
		return ""
	}
	if len(spec.models) > 0 || (spec.current != "" && reported == spec.current) {
		return fmt.Sprintf("%s did not switch to model %q (kept %q).",
			label, handoffClip(targetID, handoffMaxModelLabelClip),
			handoffClip(reported, handoffMaxModelLabelClip))
	}
	return ""
}

// applyHandoffModel switches a newly created child session to wanted,
// returning a non-empty error description when the model cannot be selected.
func (s *handoffBridgeState) applyHandoffModel(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	spec handoffSessionModels,
	wanted string,
) string {
	targetID, problem := resolveHandoffModel(label, spec, wanted)
	if problem != "" {
		return problem
	}
	if targetID == spec.current {
		return ""
	}
	s.mu.Lock()
	task.modelOptionID = spec.optionID
	beforeSeq := task.observedModelSeq
	s.mu.Unlock()

	if spec.optionID != "" {
		params := map[string]any{
			"sessionId": session,
			"configId":  spec.optionID,
			"value":     targetID,
		}
		if isV2 {
			params["type"] = "id"
		}
		raw, err := child.hostRequest(ctx, "session/set_config_option", params)
		if err != nil {
			return handoffModelSwitchProblem(label, targetID, err)
		}
		var reported string
		var answer struct {
			ConfigOptions []json.RawMessage `json:"configOptions"`
		}
		if json.Unmarshal(raw, &answer) == nil && len(answer.ConfigOptions) > 0 {
			if current, ok := findHandoffConfigOptionCurrent(answer.ConfigOptions, spec.optionID); ok {
				reported = strings.TrimSpace(current)
			} else if updated, ok := parseHandoffModelConfigOption(answer.ConfigOptions); ok {
				reported = strings.TrimSpace(updated.current)
			}
		}
		if reported == "" {
			reported, err = s.waitObservedModelAfter(ctx, task, beforeSeq)
			if err != nil {
				return handoffModelSwitchProblem(label, targetID, err)
			}
		}
		return verifyHandoffModelApplied(label, targetID, reported, spec)
	}
	if isV2 && !spec.hasLegacyModels {
		return fmt.Sprintf("%s does not support selecting a model.", label)
	}
	raw, err := child.hostRequest(ctx, "session/set_model", map[string]string{
		"sessionId": session,
		"modelId":   targetID,
	})
	if err != nil {
		return handoffModelSwitchProblem(label, targetID, err)
	}
	reported := parseHandoffSetModelResult(raw)
	if reported == "" {
		reported, err = s.waitObservedModelAfter(ctx, task, beforeSeq)
		if err != nil {
			return handoffModelSwitchProblem(label, targetID, err)
		}
	}
	return verifyHandoffModelApplied(label, targetID, reported, spec)
}

func handoffModelSwitchProblem(label string, model string, err error) string {
	var rpcError *acpHostRPCError
	switch {
	case errors.As(err, &rpcError) && rpcError.Code == acpMethodNotFoundCode:
		return fmt.Sprintf("%s does not support selecting a model.", label)
	case errors.As(err, &rpcError):
		msg := handoffClip(strings.TrimSpace(rpcError.Message), 300)
		if msg == "" {
			return fmt.Sprintf("%s could not switch to model %q.",
				label, handoffClip(model, handoffMaxModelLabelClip))
		}
		return fmt.Sprintf("%s could not switch to model %q: %s.",
			label, handoffClip(model, handoffMaxModelLabelClip), msg)
	case errors.Is(err, context.DeadlineExceeded):
		return label + " did not switch models in time."
	}
	return label + " stopped before switching models."
}
