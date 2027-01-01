package main

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"sort"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	acpMethodNotFoundCode    = -32601
	handoffMaxOptionDepth    = 4
	handoffMaxModelLabelClip = 80
	handoffMaxConfigOptions  = 16
	handoffMaxConfigKeyRunes = 128
	handoffMinTimeoutSeconds = 1
	handoffMaxTimeoutSeconds = 3600
)

// handoffModelUpdateWait bounds how long option switches wait for a post-reply
// current_model_update, current_mode_update, or config_option_update
// notification when the switch RPC itself returned an empty response.
var (
	handoffModelUpdateWait = 50 * time.Millisecond
	handoffTimeoutUnit     = time.Second
	handoffTimeoutGrace    = 2 * time.Second
)

type handoffModelOption struct {
	id        string
	name      string
	groupName string
}

type handoffConfigOption struct {
	id          string
	name        string
	category    string
	kind        string // "select" or "boolean"
	currentStr  string
	currentBool bool
	hasBool     bool
	options     []handoffModelOption
}

type handoffSessionOptions struct {
	configOptions   []handoffConfigOption
	hasLegacyModels bool
	legacyModel     string
	legacyModels    []handoffModelOption
	hasLegacyModes  bool
	legacyMode      string
	legacyModes     []handoffModelOption
}

func (o handoffSessionOptions) clone() handoffSessionOptions {
	out := o
	if len(o.configOptions) > 0 {
		out.configOptions = make([]handoffConfigOption, len(o.configOptions))
		for i, opt := range o.configOptions {
			opt.options = slices.Clone(opt.options)
			out.configOptions[i] = opt
		}
	}
	out.legacyModels = slices.Clone(o.legacyModels)
	out.legacyModes = slices.Clone(o.legacyModes)
	return out
}

func (o handoffSessionOptions) hasAny() bool {
	return len(o.configOptions) > 0 || o.hasLegacyModels || o.hasLegacyModes
}

type handoffSelectSpec struct {
	optionID  string
	hasLegacy bool
	current   string
	options   []handoffModelOption
}

func (o handoffSessionOptions) modelSpec() handoffSelectSpec {
	if opt, ok := o.findSelectByCategoryOrID([]string{"model"}, []string{"model"}); ok {
		return handoffSelectSpec{
			optionID: opt.id,
			current:  opt.currentStr,
			options:  opt.options,
		}
	}
	if o.hasLegacyModels {
		return handoffSelectSpec{
			hasLegacy: true,
			current:   o.legacyModel,
			options:   o.legacyModels,
		}
	}
	return handoffSelectSpec{}
}

func (o handoffSessionOptions) thoughtLevelSpec() handoffSelectSpec {
	if opt, ok := o.findSelectByCategoryOrID(
		[]string{"thought_level", "thinking"},
		[]string{"thought_level", "reasoning_effort", "thinking", "effort"},
	); ok {
		return handoffSelectSpec{
			optionID: opt.id,
			current:  opt.currentStr,
			options:  opt.options,
		}
	}
	return handoffSelectSpec{}
}

func (o handoffSessionOptions) modeSpec() handoffSelectSpec {
	if opt, ok := o.findSelectByCategoryOrID([]string{"mode"}, []string{"mode"}); ok {
		return handoffSelectSpec{
			optionID: opt.id,
			current:  opt.currentStr,
			options:  opt.options,
		}
	}
	if o.hasLegacyModes {
		return handoffSelectSpec{
			hasLegacy: true,
			current:   o.legacyMode,
			options:   o.legacyModes,
		}
	}
	return handoffSelectSpec{}
}

func (o handoffSessionOptions) findSelectByCategoryOrID(categories []string, ids []string) (handoffConfigOption, bool) {
	for _, opt := range o.configOptions {
		if opt.kind != "select" {
			continue
		}
		for _, cat := range categories {
			if strings.EqualFold(opt.category, cat) {
				return opt, true
			}
		}
	}
	for _, opt := range o.configOptions {
		if opt.kind != "select" {
			continue
		}
		for _, id := range ids {
			if strings.EqualFold(opt.id, id) {
				return opt, true
			}
		}
	}
	return handoffConfigOption{}, false
}

func (o handoffSessionOptions) findConfigOption(key string) (*handoffConfigOption, []handoffConfigOption) {
	for i := range o.configOptions {
		if o.configOptions[i].id == key {
			return &o.configOptions[i], nil
		}
	}
	var matches []handoffConfigOption
	for _, opt := range o.configOptions {
		if strings.EqualFold(opt.id, key) {
			matches = append(matches, opt)
		}
	}
	if len(matches) == 1 {
		return &matches[0], nil
	}
	if len(matches) > 1 {
		return nil, matches
	}
	for _, opt := range o.configOptions {
		if opt.name != "" && strings.EqualFold(opt.name, key) {
			matches = append(matches, opt)
		}
	}
	if len(matches) == 1 {
		return &matches[0], nil
	}
	if len(matches) > 1 {
		return nil, matches
	}
	return nil, nil
}

func (o *handoffSessionOptions) mergeConfigOptions(raw []json.RawMessage) {
	parsed := parseHandoffConfigOptions(raw)
	if len(parsed) == 0 {
		return
	}
	prevByID := make(map[string]handoffConfigOption, len(o.configOptions))
	for _, prev := range o.configOptions {
		prevByID[prev.id] = prev
	}
	for i := range parsed {
		if prev, ok := prevByID[parsed[i].id]; ok {
			if parsed[i].category == "" {
				parsed[i].category = prev.category
			}
			if parsed[i].name == "" {
				parsed[i].name = prev.name
			}
			if parsed[i].kind == "select" && len(parsed[i].options) == 0 {
				parsed[i].options = slices.Clone(prev.options)
			}
		}
	}
	o.configOptions = parsed
}

func (o *handoffSessionOptions) setSelectCurrent(optionID, value string) {
	for i := range o.configOptions {
		if o.configOptions[i].id == optionID && o.configOptions[i].kind == "select" {
			o.configOptions[i].currentStr = value
			return
		}
	}
}

func (o *handoffSessionOptions) setBoolCurrent(optionID string, value bool) {
	for i := range o.configOptions {
		if o.configOptions[i].id == optionID && o.configOptions[i].kind == "boolean" {
			o.configOptions[i].currentBool = value
			o.configOptions[i].hasBool = true
			return
		}
	}
}

// handoffTurnOptions holds the validated per-turn option overrides accepted by
// delegate_task and task_send.
type handoffTurnOptions struct {
	model          string
	thoughtLevel   string
	mode           string
	configOptions  map[string]any // values are string or bool
	timeout        time.Duration
	timeoutSeconds int
	deadline       time.Time
}

func (o handoffTurnOptions) hasOptionSwitches() bool {
	return o.model != "" || o.thoughtLevel != "" || o.mode != "" || len(o.configOptions) > 0
}

func validateHandoffOptionString(field string, raw string) (string, string) {
	value := strings.TrimSpace(raw)
	if value == "" {
		return "", ""
	}
	if utf8.RuneCountInString(value) > handoffMaxModelRunes {
		return "", fmt.Sprintf("`%s` is too long.", field)
	}
	if strings.ContainsAny(value, "\x00\r\n") {
		return "", fmt.Sprintf("`%s` is not valid.", field)
	}
	return value, ""
}

func parseHandoffTurnOptions(
	modelRaw string,
	thoughtLevelRaw string,
	modeRaw string,
	rawConfigOptions map[string]json.RawMessage,
	timeoutSecondsRaw *float64,
) (handoffTurnOptions, string) {
	var opts handoffTurnOptions
	var problem string
	if opts.model, problem = validateHandoffOptionString("model", modelRaw); problem != "" {
		return handoffTurnOptions{}, problem
	}
	if opts.thoughtLevel, problem = validateHandoffOptionString("thought_level", thoughtLevelRaw); problem != "" {
		return handoffTurnOptions{}, problem
	}
	if opts.mode, problem = validateHandoffOptionString("mode", modeRaw); problem != "" {
		return handoffTurnOptions{}, problem
	}
	if timeoutSecondsRaw != nil {
		v := *timeoutSecondsRaw
		if math.IsNaN(v) || math.IsInf(v, 0) || math.Trunc(v) != v ||
			v < handoffMinTimeoutSeconds || v > handoffMaxTimeoutSeconds {
			return handoffTurnOptions{}, fmt.Sprintf("`timeout_seconds` must be an integer between %d and %d.",
				handoffMinTimeoutSeconds, handoffMaxTimeoutSeconds)
		}
		opts.timeoutSeconds = int(v)
		opts.timeout = time.Duration(opts.timeoutSeconds) * handoffTimeoutUnit
	}
	if len(rawConfigOptions) > handoffMaxConfigOptions {
		return handoffTurnOptions{}, fmt.Sprintf("`config_options` has too many entries (maximum %d).", handoffMaxConfigOptions)
	}
	if len(rawConfigOptions) > 0 {
		opts.configOptions = make(map[string]any, len(rawConfigOptions))
		for rawKey, rawVal := range rawConfigOptions {
			key := strings.TrimSpace(rawKey)
			if key == "" || utf8.RuneCountInString(key) > handoffMaxConfigKeyRunes ||
				strings.ContainsAny(key, "\x00\r\n") {
				return handoffTurnOptions{}, "`config_options` key is not valid."
			}
			if _, dup := opts.configOptions[key]; dup {
				return handoffTurnOptions{}, fmt.Sprintf("`config_options` has duplicate key %q.", key)
			}
			trimmedVal := bytes.TrimSpace(rawVal)
			if len(trimmedVal) == 0 || bytes.Equal(trimmedVal, []byte("null")) {
				return handoffTurnOptions{}, "`config_options` values must be non-empty strings or booleans."
			}
			var strVal string
			var boolVal bool
			if json.Unmarshal(trimmedVal, &boolVal) == nil {
				opts.configOptions[key] = boolVal
				continue
			}
			if json.Unmarshal(trimmedVal, &strVal) == nil {
				strVal = strings.TrimSpace(strVal)
				if strVal == "" {
					return handoffTurnOptions{}, "`config_options` values must be non-empty strings or booleans."
				}
				if utf8.RuneCountInString(strVal) > handoffMaxModelRunes {
					return handoffTurnOptions{}, fmt.Sprintf("`config_options` value for %q is too long.", key)
				}
				if strings.ContainsAny(strVal, "\x00\r\n") {
					return handoffTurnOptions{}, fmt.Sprintf("`config_options` value for %q is not valid.", key)
				}
				opts.configOptions[key] = strVal
				continue
			}
			return handoffTurnOptions{}, "`config_options` values must be non-empty strings or booleans."
		}
	}
	return opts, ""
}

// parseHandoffSessionOptions reads configOptions, legacy models, and legacy
// modes from a session/new result.
func parseHandoffSessionOptions(raw json.RawMessage) handoffSessionOptions {
	var setup struct {
		ConfigOptions []json.RawMessage `json:"configOptions"`
		Models        *struct {
			Available      []json.RawMessage `json:"availableModels"`
			Models         []json.RawMessage `json:"models"`
			CurrentModelID string            `json:"currentModelId"`
			ModelID        string            `json:"modelId"`
		} `json:"models"`
		Modes *struct {
			Available     []json.RawMessage `json:"availableModes"`
			Modes         []json.RawMessage `json:"modes"`
			CurrentModeID string            `json:"currentModeId"`
			ModeID        string            `json:"modeId"`
		} `json:"modes"`
	}
	if json.Unmarshal(raw, &setup) != nil {
		return handoffSessionOptions{}
	}
	out := handoffSessionOptions{
		configOptions: parseHandoffConfigOptions(setup.ConfigOptions),
	}
	if setup.Models != nil {
		out.hasLegacyModels = true
		out.legacyModel = strings.TrimSpace(cmp.Or(setup.Models.CurrentModelID, setup.Models.ModelID))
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
			out.legacyModels = append(out.legacyModels, handoffModelOption{
				id:   id,
				name: strings.TrimSpace(model.Name),
			})
		}
	}
	if setup.Modes != nil {
		out.hasLegacyModes = true
		out.legacyMode = strings.TrimSpace(cmp.Or(setup.Modes.CurrentModeID, setup.Modes.ModeID))
		items := setup.Modes.Available
		if len(items) == 0 {
			items = setup.Modes.Modes
		}
		for _, entry := range items {
			var mode struct {
				ID     string `json:"id"`
				ModeID string `json:"modeId"`
				Name   string `json:"name"`
			}
			if json.Unmarshal(entry, &mode) != nil {
				continue
			}
			id := cmp.Or(mode.ModeID, mode.ID)
			if strings.TrimSpace(id) == "" {
				continue
			}
			out.legacyModes = append(out.legacyModes, handoffModelOption{
				id:   id,
				name: strings.TrimSpace(mode.Name),
			})
		}
	}
	return out
}

func parseHandoffConfigOptions(options []json.RawMessage) []handoffConfigOption {
	if len(options) == 0 {
		return nil
	}
	var out []handoffConfigOption
	for _, raw := range options {
		var opt struct {
			ID           string            `json:"id"`
			ConfigID     string            `json:"configId"`
			Name         string            `json:"name"`
			Category     string            `json:"category"`
			Type         string            `json:"type"`
			CurrentValue json.RawMessage   `json:"currentValue"`
			Options      []json.RawMessage `json:"options"`
		}
		if json.Unmarshal(raw, &opt) != nil {
			continue
		}
		optID := cmp.Or(strings.TrimSpace(opt.ConfigID), strings.TrimSpace(opt.ID))
		if optID == "" {
			continue
		}
		parsed := handoffConfigOption{
			id:       optID,
			name:     strings.TrimSpace(opt.Name),
			category: strings.ToLower(strings.TrimSpace(opt.Category)),
			kind:     strings.ToLower(strings.TrimSpace(opt.Type)),
		}
		switch parsed.kind {
		case "select":
			var current string
			if json.Unmarshal(opt.CurrentValue, &current) == nil {
				parsed.currentStr = current
			}
			parsed.options = parseHandoffSelectOptions(opt.Options, "", 0)
			out = append(out, parsed)
		case "boolean":
			var current bool
			if json.Unmarshal(opt.CurrentValue, &current) == nil {
				parsed.currentBool = current
				parsed.hasBool = true
			}
			out = append(out, parsed)
		}
	}
	return out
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

// resolveHandoffSelectOption matches wanted against a select option's values,
// returning the canonical value id or a user-facing error message.
func resolveHandoffSelectOption(
	label string,
	kindSingular string,
	kindPlural string,
	options []handoffModelOption,
	wanted string,
) (string, string) {
	if len(options) == 0 {
		return wanted, ""
	}
	for _, m := range options {
		if m.id == wanted {
			return m.id, ""
		}
	}
	matchTier := func(pred func(handoffModelOption) bool) (string, string, bool) {
		var matches []handoffModelOption
		seen := map[string]struct{}{}
		for _, m := range options {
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
			return "", fmt.Sprintf("%s %q matches more than one %s %s: %s. Pass the exact id.",
				capitalizeHandoffLabel(kindSingular), handoffClip(wanted, handoffMaxModelLabelClip),
				label, kindSingular, formatHandoffModelList(matches, handoffMaxListedModels)), true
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

	return "", fmt.Sprintf("%s does not have %s %q. Available %s: %s.",
		label, kindSingular, handoffClip(wanted, handoffMaxModelLabelClip),
		kindPlural, formatHandoffModelList(options, handoffMaxListedModels))
}

func capitalizeHandoffLabel(s string) string {
	if s == "" {
		return s
	}
	r, size := utf8.DecodeRuneInString(s)
	return string(unicode.ToUpper(r)) + s[size:]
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
	return formatHandoffOptionList(models, "", limit)
}

func formatHandoffOptionList(models []handoffModelOption, currentID string, limit int) string {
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
		entry := m.id
		if display != "" && !strings.EqualFold(display, m.id) {
			entry = fmt.Sprintf("%s (%s)", m.id, display)
		}
		if currentID != "" && m.id == currentID {
			entry += " [default]"
		}
		parts = append(parts, entry)
	}
	if extra > 0 {
		parts = append(parts, fmt.Sprintf("... (+%d more)", extra))
	}
	return strings.Join(parts, ", ")
}

func findHandoffConfigOptionCurrent(options []json.RawMessage, optionID string) (strVal string, boolVal bool, isBool bool, found bool) {
	for _, raw := range options {
		if id, strVal, boolVal, isBool, ok := handoffConfigOptionCurrent(raw); ok && id == optionID {
			return strVal, boolVal, isBool, true
		}
	}
	return "", false, false, false
}

// handoffConfigOptionCurrent returns the id and the current value of one
// option an agent reported.
func handoffConfigOptionCurrent(raw json.RawMessage) (id string, strVal string, boolVal bool, isBool bool, ok bool) {
	var opt struct {
		ID           string          `json:"id"`
		ConfigID     string          `json:"configId"`
		CurrentValue json.RawMessage `json:"currentValue"`
	}
	if json.Unmarshal(raw, &opt) != nil {
		return "", "", false, false, false
	}
	id = cmp.Or(strings.TrimSpace(opt.ConfigID), strings.TrimSpace(opt.ID))
	if json.Unmarshal(opt.CurrentValue, &boolVal) == nil {
		return id, "", boolVal, true, true
	}
	if json.Unmarshal(opt.CurrentValue, &strVal) != nil {
		strVal = ""
	}
	return id, strVal, false, false, true
}

// currentModelLabelLocked returns the human-readable name (or id) of the
// model currently active for this handed-off task, falling back to the
// requested model while session setup is still in flight.
func (t *handoffTask) currentModelLabelLocked() string {
	spec := t.sessionOpts.modelSpec()
	lookup := func(id string) string {
		id = strings.TrimSpace(id)
		if id == "" {
			return ""
		}
		for _, opt := range spec.options {
			if opt.id == id && strings.TrimSpace(opt.name) != "" {
				return strings.TrimSpace(opt.name)
			}
		}
		return id
	}
	if label := lookup(spec.current); label != "" {
		return label
	}
	if label := lookup(t.observedModel); label != "" {
		return label
	}
	return strings.TrimSpace(t.requestedModel)
}

// observeHandoffSessionUpdate records model, mode, and config option updates
// reported by a child agent's session/update notifications so option switches
// can detect silently ignored changes and follow-up turns see current state.
// Reports whether the task's displayed model changed.
func (s *handoffBridgeState) observeHandoffSessionUpdate(task *handoffTask, params json.RawMessage) bool {
	var notification struct {
		SessionID string `json:"sessionId"`
		Update    struct {
			Kind           string            `json:"sessionUpdate"`
			CurrentModelID string            `json:"currentModelId"`
			ModelID        string            `json:"modelId"`
			CurrentModeID  string            `json:"currentModeId"`
			ModeID         string            `json:"modeId"`
			ConfigOptions  []json.RawMessage `json:"configOptions"`
		} `json:"update"`
	}
	if json.Unmarshal(params, &notification) != nil {
		return false
	}
	s.mu.Lock()
	own := cmp.Or(task.childSession, task.setupSession)
	s.mu.Unlock()
	if notification.SessionID != "" && own != "" && notification.SessionID != own {
		return false
	}
	wakeLocked := func() {
		if task.observedUpdateCh != nil {
			close(task.observedUpdateCh)
			task.observedUpdateCh = nil
		}
	}
	switch notification.Update.Kind {
	case "current_model_update":
		reported := strings.TrimSpace(cmp.Or(notification.Update.CurrentModelID, notification.Update.ModelID))
		if reported == "" {
			return false
		}
		s.mu.Lock()
		before := task.currentModelLabelLocked()
		task.observedModel = reported
		task.observedModelSeq++
		if task.sessionOpts.hasLegacyModels {
			task.sessionOpts.legacyModel = reported
		}
		if spec := task.sessionOpts.modelSpec(); spec.optionID != "" {
			task.sessionOpts.setSelectCurrent(spec.optionID, reported)
		}
		after := task.currentModelLabelLocked()
		changed := after != before && task.childSession != ""
		wakeLocked()
		s.mu.Unlock()
		return changed
	case "current_mode_update":
		reported := strings.TrimSpace(cmp.Or(notification.Update.CurrentModeID, notification.Update.ModeID))
		if reported == "" {
			return false
		}
		s.mu.Lock()
		task.observedMode = reported
		task.observedModeSeq++
		if task.sessionOpts.hasLegacyModes {
			task.sessionOpts.legacyMode = reported
		}
		if spec := task.sessionOpts.modeSpec(); spec.optionID != "" {
			task.sessionOpts.setSelectCurrent(spec.optionID, reported)
		}
		wakeLocked()
		s.mu.Unlock()
		return false
	case "config_option_update":
		if len(notification.Update.ConfigOptions) == 0 {
			return false
		}
		s.mu.Lock()
		before := task.currentModelLabelLocked()
		task.observedConfigRaw = slices.Clone(notification.Update.ConfigOptions)
		task.observedConfigSeq++
		task.sessionOpts.mergeConfigOptions(notification.Update.ConfigOptions)
		// Both APIs represent one Antigravity mode. Give them a common
		// sequence so a stale notification cannot confirm a later call.
		if task.agent.ProviderID == "builtin:antigravity-acp" {
			if mode, _, _, ok := findHandoffConfigOptionCurrent(notification.Update.ConfigOptions, "mode"); ok && mode != "" {
				task.observedMode = mode
				task.observedModeSeq++
				if task.sessionOpts.hasLegacyModes {
					task.sessionOpts.legacyMode = mode
				}
			}
		}
		after := task.currentModelLabelLocked()
		changed := after != before && task.childSession != ""
		wakeLocked()
		s.mu.Unlock()
		return changed
	}
	return false
}

func (s *handoffBridgeState) waitObservedUpdate(
	ctx context.Context,
	task *handoffTask,
	checkLocked func() (bool, any),
) (any, bool, error) {
	s.mu.Lock()
	if ok, val := checkLocked(); ok {
		s.mu.Unlock()
		return val, true, nil
	}
	if handoffModelUpdateWait <= 0 {
		s.mu.Unlock()
		return nil, false, ctx.Err()
	}
	timer := time.NewTimer(handoffModelUpdateWait)
	defer timer.Stop()
	for {
		ch := task.observedUpdateCh
		if ch == nil {
			ch = make(chan struct{})
			task.observedUpdateCh = ch
		}
		s.mu.Unlock()
		select {
		case <-ch:
		case <-timer.C:
			s.mu.Lock()
			ok, val := checkLocked()
			s.mu.Unlock()
			return val, ok, nil
		case <-ctx.Done():
			return nil, false, ctx.Err()
		}
		s.mu.Lock()
		if ok, val := checkLocked(); ok {
			s.mu.Unlock()
			return val, true, nil
		}
	}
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

func parseHandoffSetModeResult(raw json.RawMessage) string {
	var answer struct {
		CurrentModeID string `json:"currentModeId"`
		ModeID        string `json:"modeId"`
		Modes         *struct {
			CurrentModeID string `json:"currentModeId"`
			ModeID        string `json:"modeId"`
		} `json:"modes"`
	}
	if json.Unmarshal(raw, &answer) != nil {
		return ""
	}
	if id := strings.TrimSpace(cmp.Or(answer.CurrentModeID, answer.ModeID)); id != "" {
		return id
	}
	if answer.Modes != nil {
		return strings.TrimSpace(cmp.Or(answer.Modes.CurrentModeID, answer.Modes.ModeID))
	}
	return ""
}

func verifyHandoffSelectApplied(
	label string,
	kindSingular string,
	targetID string,
	reported string,
	spec handoffSelectSpec,
) string {
	if reported == "" || reported == targetID {
		return ""
	}
	if len(spec.options) > 0 || (spec.current != "" && reported == spec.current) {
		return fmt.Sprintf("%s did not switch to %s %q (kept %q).",
			label, kindSingular,
			handoffClip(targetID, handoffMaxModelLabelClip),
			handoffClip(reported, handoffMaxModelLabelClip))
	}
	return ""
}

// applyHandoffTurnOptions applies model, thought_level, mode, and generic
// config_options in order so model-dependent options resolve against refreshed
// configOptions.
func (s *handoffBridgeState) applyHandoffTurnOptions(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	opts handoffTurnOptions,
) string {
	isStopped := func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		return task.stopRequested
	}

	if opts.model != "" {
		if isStopped() {
			return "It was stopped before it started."
		}
		if problem := s.applyHandoffModelOption(ctx, task, child, label, session, isV2, opts.model); problem != "" {
			return problem
		}
	}

	if opts.thoughtLevel != "" {
		if isStopped() {
			return "It was stopped before it started."
		}
		if problem := s.applyHandoffThoughtLevelOption(ctx, task, child, label, session, isV2, opts.thoughtLevel); problem != "" {
			return problem
		}
	}

	if opts.mode != "" {
		if isStopped() {
			return "It was stopped before it started."
		}
		if problem := s.applyHandoffModeOption(ctx, task, child, label, session, isV2, opts.mode); problem != "" {
			return problem
		}
	}

	if len(opts.configOptions) > 0 {
		if problem := s.applyHandoffGenericConfigOptions(ctx, task, child, label, session, isV2, opts.configOptions); problem != "" {
			return problem
		}
	}

	return ""
}

func (s *handoffBridgeState) applyHandoffModelOption(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	wanted string,
) string {
	s.mu.Lock()
	spec := task.sessionOpts.modelSpec()
	beforeConfigSeq := task.observedConfigSeq
	beforeModelSeq := task.observedModelSeq
	s.mu.Unlock()

	targetID, problem := resolveHandoffSelectOption(label, "model", "models", spec.options, wanted)
	if problem != "" {
		return problem
	}
	if targetID == spec.current {
		return ""
	}
	if spec.optionID != "" {
		return s.applyHandoffSelectConfigOption(ctx, task, child, label, session, isV2,
			"model", spec, targetID, beforeConfigSeq, beforeModelSeq)
	}
	if isV2 && !spec.hasLegacy {
		return fmt.Sprintf("%s does not support selecting a model.", label)
	}
	raw, err := child.hostRequest(ctx, "session/set_model", map[string]string{
		"sessionId": session,
		"modelId":   targetID,
	})
	if err != nil {
		return handoffOptionSwitchProblem(label, "model", targetID, err)
	}
	reported := parseHandoffSetModelResult(raw)
	if reported == "" {
		val, ok, waitErr := s.waitObservedUpdate(ctx, task, func() (bool, any) {
			if task.observedModelSeq > beforeModelSeq {
				return true, task.observedModel
			}
			return false, nil
		})
		if waitErr != nil {
			return handoffOptionSwitchProblem(label, "model", targetID, waitErr)
		}
		if ok {
			reported = val.(string)
		}
	}
	if problem := verifyHandoffSelectApplied(label, "model", targetID, reported, spec); problem != "" {
		return problem
	}
	s.mu.Lock()
	if task.sessionOpts.hasLegacyModels {
		task.sessionOpts.legacyModel = cmp.Or(reported, targetID)
	}
	s.mu.Unlock()
	return ""
}

func (s *handoffBridgeState) applyHandoffThoughtLevelOption(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	wanted string,
) string {
	s.mu.Lock()
	spec := task.sessionOpts.thoughtLevelSpec()
	beforeConfigSeq := task.observedConfigSeq
	s.mu.Unlock()

	if spec.optionID == "" {
		return fmt.Sprintf("%s does not support selecting a thought level.", label)
	}
	targetID, problem := resolveHandoffSelectOption(label, "thought_level", "thought levels", spec.options, wanted)
	if problem != "" {
		return problem
	}
	if targetID == spec.current {
		return ""
	}
	return s.applyHandoffSelectConfigOption(ctx, task, child, label, session, isV2,
		"thought_level", spec, targetID, beforeConfigSeq, 0)
}

func (t *handoffTask) effectivePermissionPolicyLocked() string {
	if t.readOnlyOverride {
		return acpPermissionPolicyReadOnly
	}
	policy := normalizeAcpPermissionPolicy(t.permissionPolicy)
	if policy == acpPermissionPolicyReadOnly {
		return acpPermissionPolicyReadOnly
	}
	if t.requireApprovalOverride {
		return acpPermissionPolicyAsk
	}
	if policy != "" {
		return policy
	}
	if t.launchedAutoApprove {
		return acpPermissionPolicyYolo
	}
	return acpPermissionPolicyAsk
}

func (t *handoffTask) recordAppliedPermissionPolicyLocked(policy string) {
	policy = normalizeAcpPermissionPolicy(policy)
	if policy == "" {
		return
	}
	if acpPermissionPolicyRank(policy) > acpPermissionPolicyRank(t.maxAppliedPolicy) {
		t.maxAppliedPolicy = policy
	}
}

// recordedHandoffAppliedPolicy caps an already-validated safe option's
// recorded policy to readOnly when applied under a readOnly policy (for
// example selecting mode "plan" or approval_policy "on-request", which
// classify as "ask" for general inference yet are valid read-only choices).
// Genuinely permissive choices (autoAcceptEdits, yolo) are never reduced.
func recordedHandoffAppliedPolicy(requestedPolicy, allowedPolicy string) string {
	requestedPolicy = normalizeAcpPermissionPolicy(requestedPolicy)
	if requestedPolicy == "" {
		return ""
	}
	if normalizeAcpPermissionPolicy(allowedPolicy) == acpPermissionPolicyReadOnly &&
		acpPermissionPolicyRank(requestedPolicy) <= acpPermissionPolicyRank(acpPermissionPolicyAsk) {
		return acpPermissionPolicyReadOnly
	}
	return requestedPolicy
}

func (s *handoffBridgeState) applyHandoffModeOption(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	wanted string,
) string {
	s.mu.Lock()
	spec := task.sessionOpts.modeSpec()
	beforeConfigSeq := task.observedConfigSeq
	beforeModeSeq := task.observedModeSeq
	allowedPolicy := task.effectivePermissionPolicyLocked()
	s.mu.Unlock()

	targetID, problem := resolveHandoffSelectOption(label, "mode", "modes", spec.options, wanted)
	if problem != "" {
		return problem
	}
	if handoffModeValueExceedsPolicy(task.agent.ProviderID, spec, targetID, allowedPolicy) {
		return fmt.Sprintf("Cannot switch %s to mode %q because it exceeds the task's permission policy.",
			label, handoffClip(targetID, handoffMaxModelLabelClip))
	}
	requestedPolicy := classifyHandoffPermissionModeValue(task.agent.ProviderID, spec, targetID)
	if requestedPolicy == "" && len(spec.options) == 0 {
		requestedPolicy = classifyHandoffPermissionChoice(targetID, "", false, true)
	}
	if targetID == spec.current {
		return ""
	}
	if recorded := recordedHandoffAppliedPolicy(requestedPolicy, allowedPolicy); recorded != "" {
		// Record the in-flight grant before sending the RPC so a concurrent
		// parent permission downgrade stops this child even if the RPC lands.
		s.mu.Lock()
		task.recordAppliedPermissionPolicyLocked(recorded)
		s.mu.Unlock()
	}
	if spec.optionID != "" {
		return s.applyHandoffSelectConfigOption(ctx, task, child, label, session, isV2,
			"mode", spec, targetID, beforeConfigSeq, beforeModeSeq)
	}
	return s.applyHandoffLegacyModeDirect(ctx, task, child, label, session, isV2, spec, targetID, beforeModeSeq)
}

func (s *handoffBridgeState) applyHandoffLegacyModeDirect(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	spec handoffSelectSpec,
	targetID string,
	beforeModeSeq uint64,
) string {
	if isV2 && !spec.hasLegacy {
		return fmt.Sprintf("%s does not support selecting a mode.", label)
	}
	raw, err := child.hostRequest(ctx, "session/set_mode", map[string]string{
		"sessionId": session,
		"modeId":    targetID,
	})
	if err != nil {
		return handoffOptionSwitchProblem(label, "mode", targetID, err)
	}
	reported := parseHandoffSetModeResult(raw)
	if reported == "" {
		val, ok, waitErr := s.waitObservedUpdate(ctx, task, func() (bool, any) {
			if task.observedModeSeq > beforeModeSeq {
				return true, task.observedMode
			}
			return false, nil
		})
		if waitErr != nil {
			return handoffOptionSwitchProblem(label, "mode", targetID, waitErr)
		}
		if ok {
			reported = val.(string)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if task.agent.ProviderID == "builtin:antigravity-acp" && task.observedModeSeq > beforeModeSeq {
		reported = task.observedMode
	}
	if problem := verifyHandoffSelectApplied(label, "mode", targetID, reported, spec); problem != "" {
		return problem
	}
	if task.sessionOpts.hasLegacyModes {
		task.sessionOpts.legacyMode = cmp.Or(reported, targetID)
	}
	return ""
}

func (s *handoffBridgeState) applyHandoffSelectConfigOption(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	kindSingular string,
	spec handoffSelectSpec,
	targetID string,
	beforeConfigSeq uint64,
	beforeLegacySeq uint64,
) string {
	params := map[string]any{
		"sessionId": session,
		"configId":  spec.optionID,
		"value":     targetID,
	}
	if isV2 {
		params["type"] = "id"
	}
	antigravityMode := task.agent.ProviderID == "builtin:antigravity-acp" && spec.optionID == "mode"
	if antigravityMode {
		s.mu.Lock()
		beforeLegacySeq = task.observedModeSeq
		beforeConfigSeq = task.observedConfigSeq
		s.mu.Unlock()
	}
	raw, err := child.hostRequest(ctx, "session/set_config_option", params)
	if err != nil {
		return handoffOptionSwitchProblem(label, kindSingular, targetID, err)
	}
	var reported string
	var answer struct {
		ConfigOptions []json.RawMessage `json:"configOptions"`
	}
	if json.Unmarshal(raw, &answer) == nil && len(answer.ConfigOptions) > 0 {
		if !antigravityMode {
			s.mu.Lock()
			task.sessionOpts.mergeConfigOptions(answer.ConfigOptions)
			s.mu.Unlock()
		}
		if strVal, _, isBool, ok := findHandoffConfigOptionCurrent(answer.ConfigOptions, spec.optionID); ok && !isBool {
			reported = strings.TrimSpace(strVal)
		} else if kindSingular == "model" {
			opts := parseHandoffConfigOptions(answer.ConfigOptions)
			temp := handoffSessionOptions{configOptions: opts}
			if m := temp.modelSpec(); m.optionID != "" {
				reported = strings.TrimSpace(m.current)
			}
		}
	}
	if reported == "" {
		val, ok, waitErr := s.waitObservedUpdate(ctx, task, func() (bool, any) {
			if antigravityMode {
				return task.observedModeSeq > beforeLegacySeq && task.observedMode != "", task.observedMode
			}
			if task.observedConfigSeq > beforeConfigSeq {
				if strVal, _, isBool, found := findHandoffConfigOptionCurrent(task.observedConfigRaw, spec.optionID); found && !isBool && strings.TrimSpace(strVal) != "" {
					return true, strings.TrimSpace(strVal)
				}
			}
			if kindSingular == "model" && task.observedModelSeq > beforeLegacySeq && task.observedModel != "" {
				return true, task.observedModel
			}
			if kindSingular == "mode" && task.observedModeSeq > beforeLegacySeq && task.observedMode != "" {
				return true, task.observedMode
			}
			return false, nil
		})
		if waitErr != nil {
			return handoffOptionSwitchProblem(label, kindSingular, targetID, waitErr)
		}
		if ok {
			reported = val.(string)
		}
	}
	// Read the last live report and commit the result under the same
	// lock. A partial or superseded reply must not erase the selector.
	s.mu.Lock()
	defer s.mu.Unlock()
	if antigravityMode {
		if task.observedModeSeq > beforeLegacySeq {
			reported = task.observedMode
		} else if reported != "" {
			task.sessionOpts.mergeConfigOptions(answer.ConfigOptions)
		}
		if reported == "" {
			return "Antigravity did not confirm the requested mode."
		}
	}
	if problem := verifyHandoffSelectApplied(label, kindSingular, targetID, reported, spec); problem != "" {
		return problem
	}
	task.sessionOpts.setSelectCurrent(spec.optionID, cmp.Or(reported, targetID))
	return ""
}

func (s *handoffBridgeState) applyHandoffBoolConfigOption(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	opt handoffConfigOption,
	targetBool bool,
	beforeConfigSeq uint64,
) string {
	params := map[string]any{
		"sessionId": session,
		"configId":  opt.id,
		"type":      "boolean",
		"value":     targetBool,
	}
	raw, err := child.hostRequest(ctx, "session/set_config_option", params)
	if err != nil {
		return handoffOptionSwitchProblem(label, fmt.Sprintf("config option %q", opt.id), fmt.Sprintf("%t", targetBool), err)
	}
	reportedSet := false
	reportedBool := false
	var answer struct {
		ConfigOptions []json.RawMessage `json:"configOptions"`
	}
	if json.Unmarshal(raw, &answer) == nil && len(answer.ConfigOptions) > 0 {
		s.mu.Lock()
		task.sessionOpts.mergeConfigOptions(answer.ConfigOptions)
		s.mu.Unlock()
		if _, bVal, isBool, ok := findHandoffConfigOptionCurrent(answer.ConfigOptions, opt.id); ok && isBool {
			reportedSet = true
			reportedBool = bVal
		}
	}
	if !reportedSet {
		val, ok, waitErr := s.waitObservedUpdate(ctx, task, func() (bool, any) {
			if task.observedConfigSeq > beforeConfigSeq {
				if _, bVal, isBool, found := findHandoffConfigOptionCurrent(task.observedConfigRaw, opt.id); found && isBool {
					return true, bVal
				}
			}
			return false, nil
		})
		if waitErr != nil {
			return handoffOptionSwitchProblem(label, fmt.Sprintf("config option %q", opt.id), fmt.Sprintf("%t", targetBool), waitErr)
		}
		if ok {
			reportedSet = true
			reportedBool = val.(bool)
		}
	}
	if reportedSet && reportedBool != targetBool {
		return fmt.Sprintf("%s did not set config option %q to %t (kept %t).",
			label, handoffClip(opt.id, handoffMaxModelLabelClip), targetBool, reportedBool)
	}
	s.mu.Lock()
	task.sessionOpts.setBoolCurrent(opt.id, targetBool)
	s.mu.Unlock()
	return ""
}

func (s *handoffBridgeState) applyHandoffGenericConfigOptions(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	requested map[string]any,
) string {
	// Order requested keys by the agent's declared configOptions order first,
	// then any remaining keys alphabetically for deterministic behavior.
	s.mu.Lock()
	currentOpts := task.sessionOpts.clone()
	s.mu.Unlock()

	orderedKeys := make([]string, 0, len(requested))
	used := make(map[string]bool, len(requested))
	for _, declared := range currentOpts.configOptions {
		for key := range requested {
			if used[key] {
				continue
			}
			if opt, _ := currentOpts.findConfigOption(key); opt != nil && opt.id == declared.id {
				orderedKeys = append(orderedKeys, key)
				used[key] = true
			}
		}
	}
	var remaining []string
	for key := range requested {
		if !used[key] {
			remaining = append(remaining, key)
		}
	}
	sort.Strings(remaining)
	orderedKeys = append(orderedKeys, remaining...)

	for _, key := range orderedKeys {
		s.mu.Lock()
		stopped := task.stopRequested
		liveOpts := task.sessionOpts.clone()
		beforeConfigSeq := task.observedConfigSeq
		allowedPolicy := task.effectivePermissionPolicyLocked()
		s.mu.Unlock()
		if stopped {
			return "It was stopped before it started."
		}
		val := requested[key]
		if len(liveOpts.configOptions) == 0 {
			switch v := val.(type) {
			case bool:
				requestedPolicy := ""
				if isHandoffPermissionConfigID(key) {
					temp := handoffConfigOption{
						id:          key,
						kind:        "boolean",
						currentBool: v,
						hasBool:     true,
					}
					requestedPolicy = classifyHandoffPermissionOptionValue(task.agent.ProviderID, temp, v)
					if handoffConfigOptionValueExceedsPolicy(task.agent.ProviderID, temp, v, allowedPolicy) {
						return fmt.Sprintf("Cannot set %s config option %q to %t because it exceeds the task's permission policy.",
							label, handoffClip(key, handoffMaxModelLabelClip), v)
					}
				}
				if recorded := recordedHandoffAppliedPolicy(requestedPolicy, allowedPolicy); recorded != "" {
					s.mu.Lock()
					task.recordAppliedPermissionPolicyLocked(recorded)
					s.mu.Unlock()
				}
				if problem := s.applyHandoffBoolConfigOption(ctx, task, child, label, session,
					handoffConfigOption{id: key, kind: "boolean"}, v, beforeConfigSeq); problem != "" {
					return problem
				}
			case string:
				requestedPolicy := ""
				if strings.EqualFold(key, "mode") {
					if handoffModeValueExceedsPolicy(task.agent.ProviderID, handoffSelectSpec{optionID: key}, v, allowedPolicy) {
						return fmt.Sprintf("Cannot set %s config option %q to %q because it exceeds the task's permission policy.",
							label, handoffClip(key, handoffMaxModelLabelClip), handoffClip(v, handoffMaxModelLabelClip))
					}
					requestedPolicy = classifyHandoffPermissionModeValue(task.agent.ProviderID, handoffSelectSpec{optionID: key}, v)
					if requestedPolicy == "" {
						requestedPolicy = classifyHandoffPermissionChoice(v, "", false, true)
					}
				} else if isHandoffPermissionConfigID(key) {
					requestedPolicy = classifyHandoffPermissionChoice(v, "", true, true)
					if allowedPolicy == acpPermissionPolicyReadOnly {
						if !isHandoffChoiceReadOnly(v, "", false) {
							if acpPermissionPolicyRank(requestedPolicy) > acpPermissionPolicyRank(acpPermissionPolicyAsk) {
								return fmt.Sprintf("Cannot set %s config option %q to %q because it exceeds the task's permission policy.",
									label, handoffClip(key, handoffMaxModelLabelClip), handoffClip(v, handoffMaxModelLabelClip))
							}
						}
					} else {
						if acpPermissionPolicyRank(requestedPolicy) > acpPermissionPolicyRank(allowedPolicy) {
							return fmt.Sprintf("Cannot set %s config option %q to %q because it exceeds the task's permission policy.",
								label, handoffClip(key, handoffMaxModelLabelClip), handoffClip(v, handoffMaxModelLabelClip))
						}
					}
				} else if allowedPolicy == acpPermissionPolicyReadOnly && strings.Contains(strings.ToLower(key), "sandbox") &&
					!isHandoffChoiceReadOnly(v, "", false) {
					return fmt.Sprintf("Cannot set %s config option %q to %q because it exceeds the task's permission policy.",
						label, handoffClip(key, handoffMaxModelLabelClip), handoffClip(v, handoffMaxModelLabelClip))
				}
				if recorded := recordedHandoffAppliedPolicy(requestedPolicy, allowedPolicy); recorded != "" {
					s.mu.Lock()
					task.recordAppliedPermissionPolicyLocked(recorded)
					s.mu.Unlock()
				}
				if problem := s.applyHandoffSelectConfigOption(ctx, task, child, label, session, isV2,
					fmt.Sprintf("config option %q", key), handoffSelectSpec{optionID: key}, v, beforeConfigSeq, 0); problem != "" {
					return problem
				}
			}
			continue
		}
		opt, ambiguous := liveOpts.findConfigOption(key)
		if len(ambiguous) > 1 {
			names := make([]string, 0, len(ambiguous))
			for _, item := range ambiguous {
				names = append(names, formatHandoffConfigOptionSummary(item))
			}
			return fmt.Sprintf("Config option %q matches more than one %s option: %s. Pass the exact config id.",
				handoffClip(key, handoffMaxModelLabelClip), label, strings.Join(names, ", "))
		}
		if opt == nil {
			names := make([]string, 0, len(liveOpts.configOptions))
			for _, item := range liveOpts.configOptions {
				names = append(names, formatHandoffConfigOptionSummary(item))
			}
			return fmt.Sprintf("%s does not have config option %q. Available config options: %s.",
				label, handoffClip(key, handoffMaxModelLabelClip), strings.Join(names, ", "))
		}
		switch opt.kind {
		case "boolean":
			bVal, ok := val.(bool)
			if !ok {
				return fmt.Sprintf("%s config option %q expects a boolean value.", label, opt.id)
			}
			requestedPolicy := classifyHandoffPermissionOptionValue(task.agent.ProviderID, *opt, bVal)
			if handoffConfigOptionValueExceedsPolicy(task.agent.ProviderID, *opt, bVal, allowedPolicy) {
				return fmt.Sprintf("Cannot set %s config option %q to %t because it exceeds the task's permission policy.",
					label, handoffClip(opt.id, handoffMaxModelLabelClip), bVal)
			}
			if opt.hasBool && opt.currentBool == bVal {
				continue
			}
			if recorded := recordedHandoffAppliedPolicy(requestedPolicy, allowedPolicy); recorded != "" {
				s.mu.Lock()
				task.recordAppliedPermissionPolicyLocked(recorded)
				s.mu.Unlock()
			}
			if problem := s.applyHandoffBoolConfigOption(ctx, task, child, label, session, *opt, bVal, beforeConfigSeq); problem != "" {
				return problem
			}
		case "select":
			sVal, ok := val.(string)
			if !ok {
				return fmt.Sprintf("%s config option %q expects a string value.", label, opt.id)
			}
			spec := handoffSelectSpec{
				optionID: opt.id,
				current:  opt.currentStr,
				options:  opt.options,
			}
			targetID, problem := resolveHandoffSelectOption(
				label,
				fmt.Sprintf("value for config option %q", opt.id),
				fmt.Sprintf("values for %q", opt.id),
				spec.options,
				sVal,
			)
			if problem != "" {
				return problem
			}
			requestedPolicy := classifyHandoffPermissionOptionValue(task.agent.ProviderID, *opt, targetID)
			if handoffConfigOptionValueExceedsPolicy(task.agent.ProviderID, *opt, targetID, allowedPolicy) {
				return fmt.Sprintf("Cannot set %s config option %q to %q because it exceeds the task's permission policy.",
					label, handoffClip(opt.id, handoffMaxModelLabelClip), handoffClip(targetID, handoffMaxModelLabelClip))
			}
			if targetID == spec.current {
				continue
			}
			if recorded := recordedHandoffAppliedPolicy(requestedPolicy, allowedPolicy); recorded != "" {
				s.mu.Lock()
				task.recordAppliedPermissionPolicyLocked(recorded)
				s.mu.Unlock()
			}
			if problem := s.applyHandoffSelectConfigOption(ctx, task, child, label, session, isV2,
				fmt.Sprintf("config option %q", opt.id), spec, targetID, beforeConfigSeq, 0); problem != "" {
				return problem
			}
		}
	}
	return ""
}

// applyHandoffInheritedPermissions aligns the child agent's advertised
// permission config options and permission-bearing mode with the task's
// inherited permission policy, skipping any option or mode explicitly selected
// by the caller. Downgrading a permissive agent default fails closed;
// best-effort upgrades tolerate agent RPC rejections because bridge-level
// approval still applies.
func (s *handoffBridgeState) applyHandoffInheritedPermissions(
	ctx context.Context,
	task *handoffTask,
	child *acpBridge,
	label string,
	session string,
	isV2 bool,
	opts handoffTurnOptions,
) string {
	s.mu.Lock()
	liveOpts := task.sessionOpts.clone()
	targetPolicy := task.effectivePermissionPolicyLocked()
	s.mu.Unlock()

	explicitConfigIDs := map[string]bool{}
	for key := range opts.configOptions {
		if opt, _ := liveOpts.findConfigOption(key); opt != nil {
			explicitConfigIDs[opt.id] = true
		} else {
			explicitConfigIDs[key] = true
		}
	}
	explicitMode := opts.mode != ""

	targetRank := acpPermissionPolicyRank(targetPolicy)
	const maxReconcilePasses = 4
	for pass := 0; pass < maxReconcilePasses; pass++ {
		s.mu.Lock()
		passOpts := task.sessionOpts.clone()
		s.mu.Unlock()
		optionIDs := make([]string, 0, len(passOpts.configOptions))
		for _, opt := range passOpts.configOptions {
			optionIDs = append(optionIDs, opt.id)
		}

		changed := false
		for _, optID := range optionIDs {
			s.mu.Lock()
			optPtr, _ := task.sessionOpts.findConfigOption(optID)
			var opt handoffConfigOption
			found := optPtr != nil
			if found {
				opt = *optPtr
			}
			stopped := task.stopRequested
			beforeConfigSeq := task.observedConfigSeq
			currentAllowed := task.effectivePermissionPolicyLocked()
			s.mu.Unlock()
			if !found {
				continue
			}
			if stopped {
				return "It was stopped before it started."
			}
			if acpPermissionPolicyRank(currentAllowed) < targetRank {
				return "Permission settings changed while configuring the agent."
			}
			currentPolicy := inferHandoffPermissionPolicyFromOption(task.agent.ProviderID, opt)
			isDowngrade := targetPolicy == acpPermissionPolicyReadOnly || acpPermissionPolicyRank(currentPolicy) > targetRank ||
				antigravityOptionExceedsPolicy(task.agent.ProviderID, opt, opt.currentStr, targetPolicy)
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
					return fmt.Sprintf("%s config option %q starts in a broader permission tier and offers no restrictive fallback.",
						label, handoffClip(opt.id, handoffMaxModelLabelClip))
				}
				continue
			}
			if handoffConfigOptionMatchesValue(opt, desired) {
				continue
			}
			if ctx.Err() != nil {
				return handoffOptionSwitchProblem(label, opt.id, fmt.Sprintf("%v", desired), ctx.Err())
			}

			appliedPolicy := classifyHandoffPermissionOptionValue(task.agent.ProviderID, opt, desired)
			recordedPolicy := appliedPolicy
			if isDowngrade && acpPermissionPolicyRank(recordedPolicy) > targetRank {
				recordedPolicy = targetPolicy
			}

			var problem string
			switch opt.kind {
			case "boolean":
				bVal := desired.(bool)
				if recordedPolicy != "" {
					s.mu.Lock()
					task.recordAppliedPermissionPolicyLocked(recordedPolicy)
					s.mu.Unlock()
				}
				problem = s.applyHandoffBoolConfigOption(ctx, task, child, label, session, opt, bVal, beforeConfigSeq)
			case "select":
				sVal := desired.(string)
				if recordedPolicy != "" {
					s.mu.Lock()
					task.recordAppliedPermissionPolicyLocked(recordedPolicy)
					s.mu.Unlock()
				}
				spec := handoffSelectSpec{
					optionID: opt.id,
					current:  opt.currentStr,
					options:  opt.options,
				}
				kind := fmt.Sprintf("config option %q", opt.id)
				if isHandoffModeSelectOption(opt) {
					kind = "mode"
				}
				problem = s.applyHandoffSelectConfigOption(ctx, task, child, label, session, isV2,
					kind, spec, sVal, beforeConfigSeq, 0)
			}
			if problem != "" {
				if isDowngrade || ctx.Err() != nil {
					return problem
				}
				s.mu.Lock()
				stopped = task.stopRequested
				s.mu.Unlock()
				if stopped {
					return "It was stopped before it started."
				}
				continue
			}
			changed = true
		}

		s.mu.Lock()
		modeSpec := task.sessionOpts.modeSpec()
		stopped := task.stopRequested
		beforeModeSeq := task.observedModeSeq
		currentAllowed := task.effectivePermissionPolicyLocked()
		s.mu.Unlock()
		if stopped {
			return "It was stopped before it started."
		}
		if acpPermissionPolicyRank(currentAllowed) < targetRank {
			return "Permission settings changed while configuring the agent."
		}
		if modeSpec.optionID == "" && modeSpec.hasLegacy {
			currentPolicy := inferHandoffPermissionPolicyFromModeSpec(task.agent.ProviderID, modeSpec)
			isDowngrade := targetPolicy == acpPermissionPolicyReadOnly || acpPermissionPolicyRank(currentPolicy) > targetRank ||
				antigravityAutoExceedsPolicy(task.agent.ProviderID, modeSpec.current, targetPolicy)
			if (pass == 0 || isDowngrade) && (!explicitMode || isDowngrade) {
				desiredMode, ok := selectHandoffPermissionModeValue(modeSpec, targetPolicy)
				if !ok {
					if acpPermissionPolicyCannotRemainUnchanged(currentPolicy, targetPolicy, false) {
						return fmt.Sprintf("%s mode %q starts in a broader permission tier and offers no restrictive fallback.",
							label, handoffClip(modeSpec.current, handoffMaxModelLabelClip))
					}
				} else if desiredMode != modeSpec.current {
					if ctx.Err() != nil {
						return handoffOptionSwitchProblem(label, "mode", desiredMode, ctx.Err())
					}
					appliedPolicy := classifyHandoffPermissionModeValue(task.agent.ProviderID, modeSpec, desiredMode)
					recordedPolicy := appliedPolicy
					if isDowngrade && acpPermissionPolicyRank(recordedPolicy) > targetRank {
						recordedPolicy = targetPolicy
					}
					if recordedPolicy != "" {
						s.mu.Lock()
						task.recordAppliedPermissionPolicyLocked(recordedPolicy)
						s.mu.Unlock()
					}
					if problem := s.applyHandoffLegacyModeDirect(ctx, task, child, label, session, isV2, modeSpec, desiredMode, beforeModeSeq); problem != "" {
						if isDowngrade || ctx.Err() != nil {
							return problem
						}
						s.mu.Lock()
						stopped = task.stopRequested
						s.mu.Unlock()
						if stopped {
							return "It was stopped before it started."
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

	s.mu.Lock()
	finalOpts := task.sessionOpts.clone()
	if acpPermissionPolicyRank(task.effectivePermissionPolicyLocked()) < targetRank {
		s.mu.Unlock()
		return "Permission settings changed while configuring the agent."
	}
	if problem := validateHandoffSessionOptionsForPolicy(task.agent.ProviderID, label, finalOpts, targetPolicy); problem != "" {
		s.mu.Unlock()
		return problem
	}
	// An agent already in Auto needs no switch RPC, but still requires
	// full approval from the parent for the lifetime of this task.
	if isAntigravityAuto(task.agent.ProviderID, finalOpts.modeSpec().current) {
		task.recordAppliedPermissionPolicyLocked(acpPermissionPolicyYolo)
	}
	task.appliedProviderPolicy = targetPolicy
	s.mu.Unlock()
	return ""
}

func formatHandoffConfigOptionSummary(opt handoffConfigOption) string {
	if opt.name != "" && !strings.EqualFold(opt.name, opt.id) {
		return fmt.Sprintf("%s (%s, %s)", opt.id, opt.name, opt.kind)
	}
	return fmt.Sprintf("%s (%s)", opt.id, opt.kind)
}

func (s *handoffBridgeState) recordKnownOptionsLocked(agentID string, opts handoffSessionOptions) {
	if !opts.hasAny() {
		return
	}
	if s.knownOptions == nil {
		s.knownOptions = map[string]handoffSessionOptions{}
	}
	s.knownOptions[agentID] = opts.clone()
}

func handoffOptionSwitchProblem(label string, kind string, value string, err error) string {
	var rpcError *acpHostRPCError
	switch {
	case errors.As(err, &rpcError) && rpcError.Code == acpMethodNotFoundCode:
		switch kind {
		case "model":
			return fmt.Sprintf("%s does not support selecting a model.", label)
		case "mode":
			return fmt.Sprintf("%s does not support selecting a mode.", label)
		case "thought_level":
			return fmt.Sprintf("%s does not support selecting a thought level.", label)
		default:
			return fmt.Sprintf("%s does not support setting %s.", label, kind)
		}
	case errors.As(err, &rpcError):
		msg := handoffClip(strings.TrimSpace(rpcError.Message), 300)
		if msg == "" {
			return fmt.Sprintf("%s could not switch to %s %q.",
				label, kind, handoffClip(value, handoffMaxModelLabelClip))
		}
		return fmt.Sprintf("%s could not switch to %s %q: %s.",
			label, kind, handoffClip(value, handoffMaxModelLabelClip), msg)
	case errors.Is(err, context.DeadlineExceeded):
		return fmt.Sprintf("%s did not switch %s in time.", label, kind)
	}
	return fmt.Sprintf("%s stopped before switching %s.", label, kind)
}

func formatHandoffAgentDetails(
	agent handoffAgent,
	live handoffSessionOptions,
	hasLive bool,
	probeErr string,
) []string {
	if agent.Problem != "" {
		return []string{fmt.Sprintf("- %s: %s (cannot start: %s)", agent.ID, agent.Label, agent.Problem)}
	}
	lines := []string{fmt.Sprintf("- %s: %s", agent.ID, agent.Label)}
	if probeErr != "" {
		lines = append(lines, "  probe error: "+probeErr)
	}
	if !hasLive {
		if probeErr == "" {
			lines = append(lines, fmt.Sprintf("  options: not yet discovered (call list_agents with agent=%q and probe=true to inspect)", agent.ID))
		}
		return lines
	}
	modelSpec := live.modelSpec()
	thoughtSpec := live.thoughtLevelSpec()
	modeSpec := live.modeSpec()
	if len(modelSpec.options) > 0 {
		lines = append(lines, "  models: "+formatHandoffOptionList(modelSpec.options, modelSpec.current, handoffMaxListedModels))
	} else if modelSpec.current != "" {
		lines = append(lines, "  model: "+modelSpec.current)
	}
	if len(thoughtSpec.options) > 0 {
		lines = append(lines, "  thought_level: "+formatHandoffOptionList(thoughtSpec.options, thoughtSpec.current, handoffMaxListedModels))
	}
	if len(modeSpec.options) > 0 {
		lines = append(lines, "  mode: "+formatHandoffOptionList(modeSpec.options, modeSpec.current, handoffMaxListedModels))
	}
	var extras []string
	for _, opt := range live.configOptions {
		if opt.id == modelSpec.optionID || opt.id == thoughtSpec.optionID || opt.id == modeSpec.optionID {
			continue
		}
		switch opt.kind {
		case "boolean":
			if opt.hasBool {
				extras = append(extras, fmt.Sprintf("%s (boolean, default: %t)", opt.id, opt.currentBool))
			} else {
				extras = append(extras, fmt.Sprintf("%s (boolean)", opt.id))
			}
		case "select":
			if len(opt.options) > 0 {
				extras = append(extras, fmt.Sprintf("%s: %s", opt.id, formatHandoffOptionList(opt.options, opt.currentStr, 8)))
			} else {
				extras = append(extras, fmt.Sprintf("%s (select)", opt.id))
			}
		}
	}
	if len(extras) > 0 {
		lines = append(lines, "  config_options: "+strings.Join(extras, "; "))
	}
	if len(lines) == 1 {
		lines = append(lines, "  options: none advertised")
	}
	return lines
}
