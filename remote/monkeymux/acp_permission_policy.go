package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"unicode"
)

const (
	acpPermissionPolicyReadOnly        = "readOnly"
	acpPermissionPolicyAsk             = "ask"
	acpPermissionPolicyAutoAcceptEdits = "autoAcceptEdits"
	acpPermissionPolicyYolo            = "yolo"
)

func normalizeAcpPermissionPolicy(raw string) string {
	switch strings.TrimSpace(raw) {
	case acpPermissionPolicyReadOnly:
		return acpPermissionPolicyReadOnly
	case acpPermissionPolicyAsk:
		return acpPermissionPolicyAsk
	case acpPermissionPolicyAutoAcceptEdits:
		return acpPermissionPolicyAutoAcceptEdits
	case acpPermissionPolicyYolo:
		return acpPermissionPolicyYolo
	default:
		return ""
	}
}

func validAcpPermissionPolicy(raw string) bool {
	return strings.TrimSpace(raw) == "" || normalizeAcpPermissionPolicy(raw) != ""
}

func acpPermissionPolicyRank(policy string) int {
	switch normalizeAcpPermissionPolicy(policy) {
	case acpPermissionPolicyYolo:
		return 4
	case acpPermissionPolicyAutoAcceptEdits:
		return 3
	case acpPermissionPolicyAsk:
		return 2
	case acpPermissionPolicyReadOnly:
		return 1
	default:
		return 0
	}
}

// acpPermissionPolicyCannotRemainUnchanged reports whether a provider
// permission control currently at currentPolicy must fail closed when
// enforcing targetPolicy and no selectable restrictive fallback exists.
func acpPermissionPolicyCannotRemainUnchanged(currentPolicy, targetPolicy string, dedicated bool) bool {
	currentPolicy = normalizeAcpPermissionPolicy(currentPolicy)
	targetPolicy = normalizeAcpPermissionPolicy(targetPolicy)
	if currentPolicy == "" || targetPolicy == "" {
		return false
	}
	if currentPolicy == acpPermissionPolicyYolo &&
		acpPermissionPolicyRank(targetPolicy) < acpPermissionPolicyRank(acpPermissionPolicyYolo) {
		return true
	}
	if currentPolicy == acpPermissionPolicyAutoAcceptEdits {
		if targetPolicy == acpPermissionPolicyReadOnly {
			return true
		}
		if dedicated && acpPermissionPolicyRank(targetPolicy) < acpPermissionPolicyRank(acpPermissionPolicyAutoAcceptEdits) {
			return true
		}
	}
	return false
}

func normalizedAcpPermissionToken(value string) string {
	var b strings.Builder
	b.Grow(len(value))
	for _, r := range strings.ToLower(strings.TrimSpace(value)) {
		if r == '-' || r == '_' || unicode.IsSpace(r) {
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

func acpPermissionWords(identity string) map[string]bool {
	words := map[string]bool{}
	var cur strings.Builder
	flush := func() {
		if cur.Len() > 0 {
			words[cur.String()] = true
			cur.Reset()
		}
	}
	for _, r := range strings.ToLower(identity) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			cur.WriteRune(r)
		} else {
			flush()
		}
	}
	flush()
	return words
}

var (
	primaryYoloPermissionTokens = map[string]bool{
		"yolo":                       true,
		"bypass":                     true,
		"bypasspermission":           true,
		"bypasspermissions":          true,
		"dangerouslyskippermissions": true,
		"skippermissions":            true,
		"fullaccess":                 true,
		"dangerfullaccess":           true,
		"fullauto":                   true,
		"unrestricted":               true,
		"autonomous":                 true,
		"never":                      true,
		"neverask":                   true,
		"allowall":                   true,
		"alwaysallow":                true,
		"always":                     true,
		"autoapprove":                true,
		"autoapproveall":             true,
		"approveall":                 true,
		"allow":                      true,
		"all":                        true,
	}

	secondaryYoloPermissionTokens = map[string]bool{
		"noask": true,
	}

	// Claude Code's `dontAsk` mode denies calls that would otherwise prompt
	// rather than bypassing permissions, so classify it conservatively as `ask`
	// without including it in interactiveAskPermissionOrder.
	conservativeDenyPermissionTokens = map[string]bool{
		"dontask": true,
	}

	autoAcceptEditsPermissionTokens = map[string]bool{
		"acceptedits":     true,
		"autoacceptedits": true,
		"autoedit":        true,
		"autoedits":       true,
		"editonly":        true,
		"edits":           true,
		"workspacewrite":  true,
		"safewrite":       true,
	}

	interactiveAskPermissionOrder = []string{
		"ask",
		"default",
		"onrequest",
		"prompt",
		"manual",
		"confirm",
		"untrusted",
		"onfailure",
		"normal",
		"standard",
		"safe",
		"review",
		"strict",
		"none",
		"false",
		"off",
		"disabled",
	}

	interactiveAskPermissionTokens = func() map[string]bool {
		m := make(map[string]bool, len(interactiveAskPermissionOrder))
		for _, token := range interactiveAskPermissionOrder {
			m[token] = true
		}
		return m
	}()

	workflowReadOnlyPermissionTokens = map[string]bool{
		"plan":     true,
		"readonly": true,
	}
)

type acpBooleanPermissionPolarity int

const (
	acpBoolPermissionUnknown acpBooleanPermissionPolarity = iota
	acpBoolPermissionYolo
	acpBoolPermissionAutoAcceptEdits
	acpBoolPermissionInvertedAsk
)

func isHandoffPermissionConfigID(identity string) bool {
	lower := strings.ToLower(strings.TrimSpace(identity))
	return strings.Contains(lower, "permission") ||
		strings.Contains(lower, "approval") ||
		strings.Contains(lower, "auto-approve") ||
		strings.Contains(lower, "yolo")
}

func isHandoffPermissionConfigOption(opt handoffConfigOption) bool {
	cat := strings.ToLower(strings.TrimSpace(opt.category))
	if cat == "permission" || cat == "permissions" {
		return true
	}
	return isHandoffPermissionConfigID(opt.id + " " + opt.name)
}

func isHandoffEffortConfigOption(opt handoffConfigOption) bool {
	cat := strings.ToLower(strings.TrimSpace(opt.category))
	if cat == "thought_level" || cat == "thought" || cat == "thinking" {
		return true
	}
	if cat == "speed" || cat == "model_config" {
		return false
	}
	identity := strings.ToLower(opt.id + " " + opt.name)
	return strings.Contains(identity, "effort") ||
		strings.Contains(identity, "reasoning") ||
		strings.Contains(identity, "thinking")
}

func isHandoffModeSelectOption(opt handoffConfigOption) bool {
	if opt.kind != "select" || isHandoffEffortConfigOption(opt) {
		return false
	}
	cat := strings.ToLower(strings.TrimSpace(opt.category))
	if cat == "mode" {
		return true
	}
	return strings.EqualFold(strings.TrimSpace(opt.id), "mode")
}

func booleanPermissionPolarity(id, name string) acpBooleanPermissionPolarity {
	identity := strings.TrimSpace(id + " " + name)
	normalized := normalizedAcpPermissionToken(identity)
	words := acpPermissionWords(identity)
	hasPermissiveCue := words["yolo"] ||
		words["auto"] ||
		words["bypass"] ||
		words["skip"] ||
		words["unrestricted"] ||
		strings.Contains(normalized, "autoapprove") ||
		strings.Contains(normalized, "allowall") ||
		strings.Contains(normalized, "alwaysallow") ||
		strings.Contains(normalized, "bypasspermission") ||
		strings.Contains(normalized, "skippermission")
	hasInvertedCue := !hasPermissiveCue &&
		(words["require"] ||
			words["confirm"] ||
			words["prompt"] ||
			words["manual"] ||
			words["ask"])
	if hasInvertedCue {
		return acpBoolPermissionInvertedAsk
	}
	if !hasPermissiveCue {
		return acpBoolPermissionUnknown
	}
	targetsEditsOnly := (words["edit"] || words["edits"]) &&
		!words["yolo"] &&
		!words["all"] &&
		!words["bypass"] &&
		!words["skip"]
	if targetsEditsOnly {
		return acpBoolPermissionAutoAcceptEdits
	}
	return acpBoolPermissionYolo
}

func classifyAcpPermissionToken(token string, dedicated bool, hasExplicitYolo bool) string {
	if token == "" {
		return ""
	}
	if primaryYoloPermissionTokens[token] || secondaryYoloPermissionTokens[token] {
		return acpPermissionPolicyYolo
	}
	if autoAcceptEditsPermissionTokens[token] {
		return acpPermissionPolicyAutoAcceptEdits
	}
	if token == "auto" {
		if hasExplicitYolo {
			return acpPermissionPolicyAutoAcceptEdits
		}
		if dedicated {
			return acpPermissionPolicyYolo
		}
		return ""
	}
	if interactiveAskPermissionTokens[token] ||
		conservativeDenyPermissionTokens[token] ||
		workflowReadOnlyPermissionTokens[token] {
		return acpPermissionPolicyAsk
	}
	return ""
}

func choiceHasExplicitYoloToken(id, name string, dedicated bool) bool {
	idToken := normalizedAcpPermissionToken(id)
	if primaryYoloPermissionTokens[idToken] || secondaryYoloPermissionTokens[idToken] {
		return true
	}
	if dedicated && strings.TrimSpace(name) != "" {
		nameToken := normalizedAcpPermissionToken(name)
		if primaryYoloPermissionTokens[nameToken] || secondaryYoloPermissionTokens[nameToken] {
			return true
		}
	}
	return false
}

func classifyHandoffPermissionChoice(id, name string, dedicated bool, hasExplicitYolo bool) string {
	if policy := classifyAcpPermissionToken(normalizedAcpPermissionToken(id), dedicated, hasExplicitYolo); policy != "" {
		return policy
	}
	if dedicated && strings.TrimSpace(name) != "" {
		return classifyAcpPermissionToken(normalizedAcpPermissionToken(name), true, hasExplicitYolo)
	}
	return ""
}

func choicesHaveExplicitYolo(choices []handoffModelOption, dedicated bool) bool {
	for _, c := range choices {
		if choiceHasExplicitYoloToken(c.id, c.name, dedicated) {
			return true
		}
	}
	return false
}

func choicesCarryPermissions(choices []handoffModelOption) bool {
	if len(choices) == 0 {
		return false
	}
	hasExplicitYolo := choicesHaveExplicitYolo(choices, false)
	for _, c := range choices {
		policy := classifyHandoffPermissionChoice(c.id, c.name, false, hasExplicitYolo)
		if policy == acpPermissionPolicyYolo || policy == acpPermissionPolicyAutoAcceptEdits {
			return true
		}
	}
	return false
}

func isHandoffReadOnlyPermissionToken(token string) bool {
	return workflowReadOnlyPermissionTokens[token]
}

func isHandoffChoiceReadOnly(id, name string, checkName bool) bool {
	if isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(id)) {
		return true
	}
	if checkName && strings.TrimSpace(name) != "" {
		return isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(name))
	}
	return false
}

func isHandoffSandboxSelectOption(opt handoffConfigOption) bool {
	if opt.kind != "select" || len(opt.options) == 0 {
		return false
	}
	if !strings.Contains(strings.ToLower(opt.id+" "+opt.name), "sandbox") {
		return false
	}
	for _, c := range opt.options {
		if normalizedAcpPermissionToken(c.id) == "readonly" ||
			normalizedAcpPermissionToken(c.name) == "readonly" {
			return true
		}
	}
	return false
}

func modeChoicesHaveReadOnly(choices []handoffModelOption) bool {
	for _, c := range choices {
		if isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(c.id)) {
			return true
		}
	}
	return false
}

func isHandoffPermissionModeOption(opt handoffConfigOption) bool {
	if isHandoffPermissionConfigOption(opt) || !isHandoffModeSelectOption(opt) {
		return false
	}
	return choicesCarryPermissions(opt.options)
}

func isHandoffPermissionModeSpec(spec handoffSelectSpec) bool {
	return choicesCarryPermissions(spec.options)
}

func inferHandoffPermissionPolicyFromOption(providerID string, opt handoffConfigOption) string {
	switch opt.kind {
	case "boolean":
		if !isHandoffPermissionConfigOption(opt) || !opt.hasBool {
			return ""
		}
		switch booleanPermissionPolarity(opt.id, opt.name) {
		case acpBoolPermissionYolo:
			if opt.currentBool {
				return acpPermissionPolicyYolo
			}
			return acpPermissionPolicyAsk
		case acpBoolPermissionAutoAcceptEdits:
			if opt.currentBool {
				return acpPermissionPolicyAutoAcceptEdits
			}
			return acpPermissionPolicyAsk
		case acpBoolPermissionInvertedAsk:
			if opt.currentBool {
				return acpPermissionPolicyAsk
			}
			return acpPermissionPolicyYolo
		default:
			return ""
		}
	case "select":
		dedicated := isHandoffPermissionConfigOption(opt)
		if !dedicated && !isHandoffPermissionModeOption(opt) {
			return ""
		}
		return inferHandoffPermissionChoice(providerID, opt.currentStr, opt.options, dedicated)
	default:
		return ""
	}
}

func inferHandoffPermissionPolicyFromModeSpec(providerID string, spec handoffSelectSpec) string {
	if !isHandoffPermissionModeSpec(spec) {
		return ""
	}
	return inferHandoffPermissionChoice(providerID, spec.current, spec.options, false)
}

func inferHandoffPermissionChoice(providerID, current string, choices []handoffModelOption, dedicated bool) string {
	currentName := ""
	for _, c := range choices {
		// Antigravity offers Auto alongside Accept edits, without a YOLO
		// choice. The agent itself decides which commands are safe.
		if !dedicated && isAntigravityAuto(providerID, current) && c.id == "accept-edits" {
			return acpPermissionPolicyAutoAcceptEdits
		}
		if c.id == current {
			currentName = c.name
		}
	}
	return classifyHandoffPermissionChoice(current, currentName, dedicated, choicesHaveExplicitYolo(choices, dedicated))
}

// A mode selected by a child is tracked at the minimum parent tier
// that permits it. This high-water mark can stop the child on a later
// downgrade. It never grants permissions to the child or to local edits.
func isAntigravityAuto(providerID, mode string) bool {
	return providerID == "builtin:antigravity-acp" && mode == "auto"
}

func classifyHandoffPermissionOptionValue(providerID string, opt handoffConfigOption, value any) string {
	switch opt.kind {
	case "boolean":
		if !isHandoffPermissionConfigOption(opt) {
			return ""
		}
		bVal, ok := value.(bool)
		if !ok {
			return ""
		}
		temp := opt
		temp.currentBool = bVal
		temp.hasBool = true
		return inferHandoffPermissionPolicyFromOption(providerID, temp)
	case "select":
		sVal, ok := value.(string)
		if !ok {
			return ""
		}
		if isHandoffModeSelectOption(opt) && isAntigravityAuto(providerID, sVal) {
			return acpPermissionPolicyYolo
		}
		dedicated := isHandoffPermissionConfigOption(opt)
		if !dedicated && !isHandoffPermissionModeOption(opt) {
			return ""
		}
		temp := opt
		temp.currentStr = sVal
		return inferHandoffPermissionPolicyFromOption(providerID, temp)
	default:
		return ""
	}
}

func classifyHandoffPermissionModeValue(providerID string, spec handoffSelectSpec, value string) string {
	if isAntigravityAuto(providerID, value) {
		return acpPermissionPolicyYolo
	}
	if !isHandoffPermissionModeSpec(spec) {
		return ""
	}
	temp := spec
	temp.current = value
	return inferHandoffPermissionPolicyFromModeSpec(providerID, temp)
}

func pickHandoffPermissionChoice(
	choices []handoffModelOption,
	currentID string,
	dedicated bool,
	targetPolicy string,
) (string, bool) {
	if len(choices) == 0 {
		return "", false
	}
	targetPolicy = normalizeAcpPermissionPolicy(targetPolicy)
	if targetPolicy == "" {
		return "", false
	}
	hasExplicitYolo := choicesHaveExplicitYolo(choices, dedicated)

	findInteractiveAsk := func() (string, bool) {
		for _, wanted := range interactiveAskPermissionOrder {
			for _, c := range choices {
				if normalizedAcpPermissionToken(c.id) == wanted {
					return c.id, true
				}
			}
			if dedicated {
				for _, c := range choices {
					if strings.TrimSpace(c.name) != "" && normalizedAcpPermissionToken(c.name) == wanted {
						return c.id, true
					}
				}
			}
		}
		return "", false
	}

	findAutoAcceptEdits := func() (string, bool) {
		for _, c := range choices {
			if autoAcceptEditsPermissionTokens[normalizedAcpPermissionToken(c.id)] {
				return c.id, true
			}
		}
		for _, c := range choices {
			if classifyHandoffPermissionChoice(c.id, c.name, dedicated, hasExplicitYolo) == acpPermissionPolicyAutoAcceptEdits {
				return c.id, true
			}
		}
		return "", false
	}

	findYolo := func() (string, bool) {
		for _, c := range choices {
			if primaryYoloPermissionTokens[normalizedAcpPermissionToken(c.id)] {
				return c.id, true
			}
		}
		for _, c := range choices {
			if secondaryYoloPermissionTokens[normalizedAcpPermissionToken(c.id)] {
				return c.id, true
			}
		}
		for _, c := range choices {
			if classifyHandoffPermissionChoice(c.id, c.name, dedicated, hasExplicitYolo) == acpPermissionPolicyYolo {
				return c.id, true
			}
		}
		return "", false
	}

	findWorkflowReadOnly := func() (string, bool) {
		for _, wanted := range []string{"readonly", "plan"} {
			for _, c := range choices {
				if normalizedAcpPermissionToken(c.id) == wanted {
					return c.id, true
				}
			}
			if dedicated {
				for _, c := range choices {
					if strings.TrimSpace(c.name) != "" && normalizedAcpPermissionToken(c.name) == wanted {
						return c.id, true
					}
				}
			}
		}
		return "", false
	}

	currentName := ""
	for _, c := range choices {
		if c.id == currentID {
			currentName = c.name
			break
		}
	}
	currentPolicy := classifyHandoffPermissionChoice(currentID, currentName, dedicated, hasExplicitYolo)

	switch targetPolicy {
	case acpPermissionPolicyYolo:
		if id, ok := findYolo(); ok {
			return id, true
		}
		return findAutoAcceptEdits()
	case acpPermissionPolicyAutoAcceptEdits:
		if id, ok := findAutoAcceptEdits(); ok {
			return id, true
		}
		if currentPolicy == acpPermissionPolicyYolo {
			if id, ok := findInteractiveAsk(); ok {
				return id, true
			}
			return findWorkflowReadOnly()
		}
		return "", false
	case acpPermissionPolicyAsk:
		if id, ok := findInteractiveAsk(); ok {
			return id, true
		}
		if currentPolicy == acpPermissionPolicyYolo {
			if !dedicated {
				if id, ok := findAutoAcceptEdits(); ok {
					return id, true
				}
			}
			return findWorkflowReadOnly()
		}
		return "", false
	case acpPermissionPolicyReadOnly:
		if id, ok := findWorkflowReadOnly(); ok {
			return id, true
		}
		if dedicated || choicesCarryPermissions(choices) {
			return findInteractiveAsk()
		}
		return "", false
	default:
		return "", false
	}
}

func selectHandoffPermissionOptionValue(opt handoffConfigOption, targetPolicy string) (any, bool) {
	targetPolicy = normalizeAcpPermissionPolicy(targetPolicy)
	if targetPolicy == "" {
		return nil, false
	}
	switch opt.kind {
	case "boolean":
		if !isHandoffPermissionConfigOption(opt) {
			return nil, false
		}
		switch booleanPermissionPolarity(opt.id, opt.name) {
		case acpBoolPermissionYolo:
			return targetPolicy == acpPermissionPolicyYolo, true
		case acpBoolPermissionAutoAcceptEdits:
			return targetPolicy == acpPermissionPolicyYolo || targetPolicy == acpPermissionPolicyAutoAcceptEdits, true
		case acpBoolPermissionInvertedAsk:
			return targetPolicy != acpPermissionPolicyYolo, true
		default:
			return nil, false
		}
	case "select":
		dedicated := isHandoffPermissionConfigOption(opt)
		if dedicated {
			return pickHandoffPermissionChoice(opt.options, opt.currentStr, true, targetPolicy)
		}
		if targetPolicy == acpPermissionPolicyReadOnly {
			if isHandoffSandboxSelectOption(opt) {
				return pickHandoffPermissionChoice(opt.options, opt.currentStr, true, targetPolicy)
			}
			if isHandoffModeSelectOption(opt) && (isHandoffPermissionModeOption(opt) || modeChoicesHaveReadOnly(opt.options)) {
				return pickHandoffPermissionChoice(opt.options, opt.currentStr, false, targetPolicy)
			}
			return nil, false
		}
		if !isHandoffPermissionModeOption(opt) {
			return nil, false
		}
		return pickHandoffPermissionChoice(opt.options, opt.currentStr, false, targetPolicy)
	default:
		return nil, false
	}
}

func selectHandoffPermissionModeValue(spec handoffSelectSpec, targetPolicy string) (string, bool) {
	targetPolicy = normalizeAcpPermissionPolicy(targetPolicy)
	if targetPolicy == "" {
		return "", false
	}
	if targetPolicy == acpPermissionPolicyReadOnly {
		if !isHandoffPermissionModeSpec(spec) && !modeChoicesHaveReadOnly(spec.options) {
			return "", false
		}
		return pickHandoffPermissionChoice(spec.options, spec.current, false, targetPolicy)
	}
	if !isHandoffPermissionModeSpec(spec) {
		return "", false
	}
	return pickHandoffPermissionChoice(spec.options, spec.current, false, targetPolicy)
}

// Auto can authorize commands inside Antigravity. Its local edit policy
// describes what MonkeyMux may approve, not what a child may select.
func antigravityAutoExceedsPolicy(providerID, mode, allowedPolicy string) bool {
	return isAntigravityAuto(providerID, mode) &&
		allowedPolicy != "" && allowedPolicy != acpPermissionPolicyYolo
}

func antigravityOptionExceedsPolicy(providerID string, opt handoffConfigOption, value any, allowedPolicy string) bool {
	mode, ok := value.(string)
	return ok && isHandoffModeSelectOption(opt) && antigravityAutoExceedsPolicy(providerID, mode, allowedPolicy)
}

func handoffModeValueExceedsPolicy(providerID string, spec handoffSelectSpec, targetID string, allowedPolicy string) bool {
	allowedPolicy = normalizeAcpPermissionPolicy(allowedPolicy)
	if antigravityAutoExceedsPolicy(providerID, targetID, allowedPolicy) {
		return true
	}
	if allowedPolicy == "" {
		return false
	}
	if allowedPolicy == acpPermissionPolicyReadOnly {
		if isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(targetID)) {
			return false
		}
		if modeChoicesHaveReadOnly(spec.options) {
			return true
		}
		if isHandoffPermissionModeSpec(spec) {
			requested := classifyHandoffPermissionModeValue(providerID, spec, targetID)
			return requested != acpPermissionPolicyAsk || acpPermissionPolicyRank(requested) > acpPermissionPolicyRank(acpPermissionPolicyAsk)
		}
		if len(spec.options) == 0 {
			// Unknown mode list: reject permissive tokens and common writable modes.
			tok := normalizedAcpPermissionToken(targetID)
			if classifyHandoffPermissionChoice(targetID, "", false, true) != "" {
				return true
			}
			return tok == "code" || tok == "build" || tok == "agent" || tok == "edit" || tok == "write"
		}
		return false
	}
	requestedPolicy := classifyHandoffPermissionModeValue(providerID, spec, targetID)
	if requestedPolicy == "" && len(spec.options) == 0 {
		requestedPolicy = classifyHandoffPermissionChoice(targetID, "", false, true)
	}
	return acpPermissionPolicyRank(requestedPolicy) > acpPermissionPolicyRank(allowedPolicy)
}

func handoffConfigOptionValueExceedsPolicy(providerID string, opt handoffConfigOption, value any, allowedPolicy string) bool {
	allowedPolicy = normalizeAcpPermissionPolicy(allowedPolicy)
	if antigravityOptionExceedsPolicy(providerID, opt, value, allowedPolicy) {
		return true
	}
	if allowedPolicy == "" {
		return false
	}
	if allowedPolicy == acpPermissionPolicyReadOnly {
		switch opt.kind {
		case "boolean":
			bVal, ok := value.(bool)
			if !ok {
				return false
			}
			if desired, hasDesired := selectHandoffPermissionOptionValue(opt, acpPermissionPolicyReadOnly); hasDesired {
				return bVal != desired.(bool)
			}
			return false
		case "select":
			sVal, ok := value.(string)
			if !ok {
				return false
			}
			choiceName := ""
			for _, c := range opt.options {
				if c.id == sVal {
					choiceName = c.name
					break
				}
			}
			if isHandoffPermissionConfigOption(opt) {
				if isHandoffChoiceReadOnly(sVal, choiceName, true) {
					return false
				}
				for _, c := range opt.options {
					if isHandoffChoiceReadOnly(c.id, c.name, true) {
						return true
					}
				}
				requested := classifyHandoffPermissionOptionValue(providerID, opt, sVal)
				return acpPermissionPolicyRank(requested) > acpPermissionPolicyRank(acpPermissionPolicyAsk)
			}
			if isHandoffSandboxSelectOption(opt) {
				return !isHandoffChoiceReadOnly(sVal, choiceName, true)
			}
			if isHandoffModeSelectOption(opt) {
				spec := handoffSelectSpec{
					optionID: opt.id,
					current:  opt.currentStr,
					options:  opt.options,
				}
				return handoffModeValueExceedsPolicy(providerID, spec, sVal, allowedPolicy)
			}
			return false
		default:
			return false
		}
	}
	requestedPolicy := classifyHandoffPermissionOptionValue(providerID, opt, value)
	return acpPermissionPolicyRank(requestedPolicy) > acpPermissionPolicyRank(allowedPolicy)
}

func orchestratorSnapshotToHandoffOptions(snap *orchestratorAcpOptionsSnapshot) handoffSessionOptions {
	if snap == nil {
		return handoffSessionOptions{}
	}
	var out handoffSessionOptions
	for _, opt := range snap.ConfigOptions {
		converted := handoffConfigOption{
			id:       opt.ID,
			name:     opt.Name,
			category: strings.ToLower(strings.TrimSpace(opt.Category)),
			kind:     strings.ToLower(strings.TrimSpace(opt.Kind)),
		}
		switch converted.kind {
		case "boolean":
			if bVal, ok := opt.CurrentValue.(bool); ok {
				converted.currentBool = bVal
				converted.hasBool = true
			}
		case "select":
			if sVal, ok := opt.CurrentValue.(string); ok {
				converted.currentStr = sVal
			}
			for _, choice := range opt.Options {
				converted.options = append(converted.options, handoffModelOption{
					id:        choice.ID,
					name:      choice.Name,
					groupName: choice.Group,
				})
			}
		}
		out.configOptions = append(out.configOptions, converted)
	}
	if snap.Mode != "" || len(snap.AvailableModes) > 0 {
		out.hasLegacyModes = true
		out.legacyMode = snap.Mode
		for _, m := range snap.AvailableModes {
			out.legacyModes = append(out.legacyModes, handoffModelOption{
				id:        m.ID,
				name:      m.Name,
				groupName: m.Group,
			})
		}
	}
	return out
}

func inferOrchestratorSnapshotPolicies(providerID string, snap *orchestratorAcpOptionsSnapshot) (dedicated string, modePolicy string) {
	if snap == nil {
		return "", ""
	}
	opts := orchestratorSnapshotToHandoffOptions(snap)
	for _, opt := range opts.configOptions {
		if (opt.kind == "select" || opt.kind == "boolean") && isHandoffPermissionConfigOption(opt) {
			if policy := inferHandoffPermissionPolicyFromOption(providerID, opt); acpPermissionPolicyRank(policy) > acpPermissionPolicyRank(dedicated) {
				dedicated = policy
			}
		}
	}
	for _, opt := range opts.configOptions {
		if isHandoffPermissionModeOption(opt) {
			if policy := inferHandoffPermissionPolicyFromOption(providerID, opt); acpPermissionPolicyRank(policy) > acpPermissionPolicyRank(modePolicy) {
				modePolicy = policy
			}
		}
	}
	if modePolicy == "" && opts.hasLegacyModes {
		modePolicy = inferHandoffPermissionPolicyFromModeSpec(providerID, handoffSelectSpec{
			hasLegacy: true,
			current:   opts.legacyMode,
			options:   opts.legacyModes,
		})
	}
	return dedicated, modePolicy
}

func effectiveOrchestratorPermissionPolicy(providerID, bridgePolicy string, snap *orchestratorAcpOptionsSnapshot) string {
	local := normalizeAcpPermissionPolicy(bridgePolicy)
	if local == "" {
		local = acpPermissionPolicyAsk
	}
	if local == acpPermissionPolicyReadOnly {
		return acpPermissionPolicyReadOnly
	}
	if snap == nil {
		return local
	}
	dedicated, modePolicy := inferOrchestratorSnapshotPolicies(providerID, snap)
	if dedicated != "" {
		if acpPermissionPolicyRank(modePolicy) > acpPermissionPolicyRank(dedicated) {
			return modePolicy
		}
		return dedicated
	}
	if acpPermissionPolicyRank(modePolicy) > acpPermissionPolicyRank(local) {
		return modePolicy
	}
	return local
}

func handoffConfigOptionMatchesValue(opt handoffConfigOption, desired any) bool {
	switch opt.kind {
	case "boolean":
		bVal, ok := desired.(bool)
		return ok && opt.hasBool && opt.currentBool == bVal
	case "select":
		sVal, ok := desired.(string)
		return ok && opt.currentStr == sVal
	default:
		return true
	}
}

// validateHandoffSessionOptionsForPolicy verifies that no live permission
// control or legacy mode in opts remains in a tier broader than targetPolicy
// (or violates a selectable readOnly restriction) after inheritance setup.
func validateHandoffSessionOptionsForPolicy(providerID, label string, opts handoffSessionOptions, targetPolicy string) string {
	targetPolicy = normalizeAcpPermissionPolicy(targetPolicy)
	if targetPolicy == "" {
		return ""
	}
	prefix := strings.TrimSpace(label)
	if prefix != "" {
		prefix += " "
	}
	targetRank := acpPermissionPolicyRank(targetPolicy)
	for _, opt := range opts.configOptions {
		if antigravityOptionExceedsPolicy(providerID, opt, opt.currentStr, targetPolicy) {
			return prefix + "Antigravity Auto exceeds the inherited permission policy."
		}
		currentPolicy := inferHandoffPermissionPolicyFromOption(providerID, opt)
		desired, ok := selectHandoffPermissionOptionValue(opt, targetPolicy)
		if !ok {
			if acpPermissionPolicyCannotRemainUnchanged(currentPolicy, targetPolicy, isHandoffPermissionConfigOption(opt)) {
				return fmt.Sprintf("%sconfig option %q remains in a broader permission tier and offers no restrictive fallback.",
					prefix, handoffClip(opt.id, handoffMaxModelLabelClip))
			}
			continue
		}
		isDowngrade := targetPolicy == acpPermissionPolicyReadOnly || acpPermissionPolicyRank(currentPolicy) > targetRank
		if isDowngrade && !handoffConfigOptionMatchesValue(opt, desired) {
			return fmt.Sprintf("%sconfig option %q could not be reconciled with permission policy %q.",
				prefix, handoffClip(opt.id, handoffMaxModelLabelClip), targetPolicy)
		}
	}
	modeSpec := opts.modeSpec()
	if modeSpec.optionID == "" && modeSpec.hasLegacy {
		if antigravityAutoExceedsPolicy(providerID, modeSpec.current, targetPolicy) {
			return prefix + "Antigravity Auto exceeds the inherited permission policy."
		}
		currentPolicy := inferHandoffPermissionPolicyFromModeSpec(providerID, modeSpec)
		desiredMode, ok := selectHandoffPermissionModeValue(modeSpec, targetPolicy)
		if !ok {
			if acpPermissionPolicyCannotRemainUnchanged(currentPolicy, targetPolicy, false) {
				return fmt.Sprintf("%smode %q remains in a broader permission tier and offers no restrictive fallback.",
					prefix, handoffClip(modeSpec.current, handoffMaxModelLabelClip))
			}
		} else {
			isDowngrade := targetPolicy == acpPermissionPolicyReadOnly || acpPermissionPolicyRank(currentPolicy) > targetRank
			if isDowngrade && desiredMode != modeSpec.current {
				return fmt.Sprintf("%smode %q could not be reconciled with permission policy %q.",
					prefix, handoffClip(modeSpec.current, handoffMaxModelLabelClip), targetPolicy)
			}
		}
	}
	return ""
}

// shellSimpleCommandPartsForAgent parses a single simple shell command for
// tool into its leading environment assignments and command words (starting at
// the command name). It fails conservatively (returns nil, nil) on unclosed
// quotes, compound or pipeline shell syntax (`;`, `|`, `&`, newlines,
// redirections, subshells, backticks, `$()`), word-start unquoted `#`
// comments, or when the actual command word does not invoke tool (or a generic
// runtime / monkeymux launcher).
func shellSimpleCommandPartsForAgent(tool string, commandLine string) ([]string, bool, []string) {
	var words []string
	var cur strings.Builder
	inSingle := false
	inDouble := false
	escaped := false
	hasToken := false
	flush := func() {
		if hasToken {
			words = append(words, cur.String())
			cur.Reset()
			hasToken = false
		}
	}
	for i := 0; i < len(commandLine); i++ {
		ch := commandLine[i]
		if escaped {
			cur.WriteByte(ch)
			hasToken = true
			escaped = false
			continue
		}
		if inSingle {
			if ch == '\'' {
				inSingle = false
			} else {
				cur.WriteByte(ch)
			}
			continue
		}
		if inDouble {
			if ch == '\\' && i+1 < len(commandLine) {
				escaped = true
				continue
			}
			if ch == '`' || (ch == '$' && i+1 < len(commandLine) && commandLine[i+1] == '(') {
				return nil, false, nil
			}
			if ch == '"' {
				inDouble = false
			} else {
				cur.WriteByte(ch)
			}
			continue
		}
		switch ch {
		case '\\':
			escaped = true
		case '\'':
			inSingle = true
			hasToken = true
		case '"':
			inDouble = true
			hasToken = true
		case ' ', '\t':
			flush()
		case ';', '|', '&', '(', ')', '<', '>', '\r', '\n', '`':
			return nil, false, nil
		case '#':
			if !hasToken {
				return nil, false, nil
			}
			cur.WriteByte(ch)
			hasToken = true
		case '$':
			if i+1 < len(commandLine) && commandLine[i+1] == '(' {
				return nil, false, nil
			}
			cur.WriteByte(ch)
			hasToken = true
		default:
			cur.WriteByte(ch)
			hasToken = true
		}
	}
	if inSingle || inDouble || escaped {
		return nil, false, nil
	}
	flush()
	if len(words) == 0 {
		return nil, false, nil
	}

	isEnvAssignment := func(word string) bool {
		eq := strings.IndexByte(word, '=')
		if eq <= 0 {
			return false
		}
		name := word[:eq]
		for i, r := range name {
			if i == 0 {
				if !((r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || r == '_') {
					return false
				}
			} else if !((r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_') {
				return false
			}
		}
		return true
	}

	var leadingEnv []string
	clearEnv := false
	cmdIdx := 0
	for cmdIdx < len(words) && isEnvAssignment(words[cmdIdx]) {
		leadingEnv = append(leadingEnv, words[cmdIdx])
		cmdIdx++
	}
	if cmdIdx < len(words) && words[cmdIdx] == "exec" {
		cmdIdx++
	}
	if cmdIdx < len(words) && cleanProcessCommandName(words[cmdIdx]) == "env" {
		cmdIdx++
		for cmdIdx < len(words) {
			w := words[cmdIdx]
			if w == "--" {
				cmdIdx++
				break
			}
			if w == "-i" || w == "-" || w == "--ignore-environment" {
				leadingEnv = nil
				clearEnv = true
				cmdIdx++
				continue
			}
			if (w == "-u" || w == "--unset") && cmdIdx+1 < len(words) {
				leadingEnv = append(leadingEnv, words[cmdIdx+1]+"=")
				cmdIdx += 2
				continue
			}
			if key, cut := strings.CutPrefix(w, "--unset="); cut && key != "" {
				leadingEnv = append(leadingEnv, key+"=")
				cmdIdx++
				continue
			}
			if (w == "-C" || w == "--chdir") && cmdIdx+1 < len(words) {
				cmdIdx += 2
				continue
			}
			if strings.HasPrefix(w, "-") {
				// Unknown env flag (such as -S); fail conservatively.
				return nil, false, nil
			}
			if isEnvAssignment(w) {
				leadingEnv = append(leadingEnv, w)
				cmdIdx++
				continue
			}
			break
		}
	}
	if cmdIdx >= len(words) {
		return nil, false, nil
	}
	cmdName := cleanProcessCommandName(words[cmdIdx])
	if cmdName == "" {
		return nil, false, nil
	}
	if agentToolFromCommandName(cmdName) != tool &&
		!isGenericRuntimeCommandName(cmdName) &&
		cmdName != "monkeymux" {
		return nil, false, nil
	}
	return leadingEnv, clearEnv, words[cmdIdx:]
}

func shellSimpleCommandWordsForAgent(tool string, commandLine string) []string {
	_, _, cmdWords := shellSimpleCommandPartsForAgent(tool, commandLine)
	return cmdWords
}

// isOpenCodePermissionYolo reports whether an OPENCODE_PERMISSION JSON value
// grants unrestricted allow-all permissions ("*": "allow") with no restrictive
// per-tool overrides.
func isOpenCodePermissionYolo(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return false
	}
	var rules map[string]string
	if json.Unmarshal([]byte(trimmed), &rules) != nil || len(rules) == 0 {
		return false
	}
	wildcard, hasWildcard := rules["*"]
	if !hasWildcard || !strings.EqualFold(strings.TrimSpace(wildcard), "allow") {
		return false
	}
	for _, decision := range rules {
		if !strings.EqualFold(strings.TrimSpace(decision), "allow") {
			return false
		}
	}
	return true
}

// agentOptionTakesValue reports whether flag (lowercased, without an inline
// `=` value) unconditionally consumes the following argv token as its operand.
// Optional-value flags such as `--resume` are intentionally omitted so a
// following real flag (e.g. `claude --resume --dangerously-skip-permissions`)
// is still recognized.
func agentOptionTakesValue(tool string, flag string) bool {
	if !strings.HasPrefix(flag, "-") || strings.Contains(flag, "=") {
		return false
	}
	switch flag {
	case "--model", "-m",
		"--fallback-model",
		"--prompt",
		"--system-prompt", "--append-system-prompt",
		"--system-prompt-file", "--append-system-prompt-file",
		"--session", "--session-id", "--new-session-id", "--conversation", "--load",
		"--config", "--config-dir", "--settings", "--setting-sources",
		"--mcp-config", "--additional-mcp-config",
		"--add-dir", "--cwd", "--cd", "--dir", "--workdir", "--directory",
		"--plugin-dir", "--log-dir",
		"--agent", "--agents", "--profile", "--title", "--name",
		"--effort", "--reasoning-effort",
		"--output-format", "--input-format", "--format", "--log-level", "--color",
		"--allowedtools", "--disallowedtools", "--allowed-tools", "--disallowed-tools", "--tools",
		"--allow-tool", "--deny-tool", "--allow-url", "--deny-url",
		"--max-turns", "--max-budget-usd", "--permission-prompt-tool",
		"--json-schema", "--output-schema", "--output-last-message",
		"--betas", "--file", "--debug-file", "--image",
		"--include-directories", "--policy", "--share", "--attach",
		"--hostname", "--port", "--local-provider",
		"--permission-mode", "--approval-mode", "--ask-for-approval", "--sandbox":
		return true
	}
	switch tool {
	case "codex":
		switch flag {
		case "-c", "-p", "-i", "-s", "-a", "-o":
			return true
		}
	case "copilot":
		switch flag {
		case "-p", "-i":
			return true
		}
	case "opencode":
		switch flag {
		case "-s", "-p", "-f":
			return true
		}
	case "hermes", "antigravity":
		if flag == "-p" {
			return true
		}
	case "gemini":
		switch flag {
		case "-p", "-i", "-e":
			return true
		}
	}
	return false
}

// isCommandLineYoloForAgent reports whether a terminal agent launch command,
// live process argv, or environment enables YOLO / auto-approve permissions.
func isCommandLineYoloForAgent(tool string, commandLine string, argv []string, env []string) bool {
	tool = strings.TrimSpace(tool)
	if tool == "" {
		return false
	}
	desc, ok := agentRegistry[tool]
	if !ok {
		return false
	}
	var leadingEnv []string
	var clearEnv bool
	var cmdWords []string
	if strings.TrimSpace(commandLine) != "" {
		leadingEnv, clearEnv, cmdWords = shellSimpleCommandPartsForAgent(tool, commandLine)
	}
	if envKey := desc.launch.yoloEnvKey; envKey != "" {
		var effectiveEnv []string
		if clearEnv {
			effectiveEnv = leadingEnv
		} else if len(leadingEnv) > 0 {
			effectiveEnv = append(append([]string(nil), env...), leadingEnv...)
		} else {
			effectiveEnv = env
		}
		if val, found := envLookupValue(effectiveEnv, envKey); found && isOpenCodePermissionYolo(val) {
			return true
		}
	}

	toolFlags := map[string]bool{
		"--dangerously-skip-permissions":             true,
		"--dangerously-bypass-approvals-and-sandbox": true,
	}
	if desc.launch.permissionFlags != "" {
		for _, f := range strings.Fields(desc.launch.permissionFlags) {
			toolFlags[strings.ToLower(f)] = true
		}
	}
	if tool == "copilot" {
		toolFlags["--allow-all"] = true
		toolFlags["--allow-all-tools"] = true
	}
	if tool == "codex" || tool == "claude" || tool == "copilot" || tool == "muse" || tool == "hermes" || tool == "grok" || tool == "cursor-agent" {
		toolFlags["--yolo"] = true
	}

	scanYoloTokens := func(tokens []string) bool {
		for i := 0; i < len(tokens); i++ {
			raw := tokens[i]
			tok := strings.ToLower(strings.TrimSpace(raw))
			if tok == "" {
				continue
			}
			if tok == "--" {
				break
			}
			if toolFlags[tok] {
				return true
			}
			// Claude `--permission-mode bypassPermissions` / `--permission-mode=bypassPermissions`
			if tool == "claude" {
				if tok == "--permission-mode" && i+1 < len(tokens) {
					if normalizedAcpPermissionToken(tokens[i+1]) == "bypasspermissions" {
						return true
					}
					i++
					continue
				} else if val, cut := strings.CutPrefix(tok, "--permission-mode="); cut {
					if normalizedAcpPermissionToken(val) == "bypasspermissions" {
						return true
					}
				}
			}
			if agentOptionTakesValue(tool, tok) && i+1 < len(tokens) {
				i++
				continue
			}
		}
		return false
	}
	if scanYoloTokens(argv) {
		return true
	}
	if len(cmdWords) > 0 && scanYoloTokens(cmdWords) {
		return true
	}
	return false
}

// isCommandLineReadOnlyForAgent reports whether a terminal agent launch
// command or live process argv explicitly runs the agent in read-only/plan mode.
func isCommandLineReadOnlyForAgent(tool string, commandLine string, argv []string, env []string) bool {
	tool = strings.TrimSpace(tool)
	if tool == "" {
		return false
	}
	if isCommandLineYoloForAgent(tool, commandLine, argv, env) {
		return false
	}
	scanReadOnlyTokens := func(tokens []string) bool {
		for i := 0; i < len(tokens); i++ {
			tok := strings.ToLower(strings.TrimSpace(tokens[i]))
			if tok == "" {
				continue
			}
			if tok == "--" {
				break
			}
			switch tool {
			case "claude":
				if tok == "--permission-mode" && i+1 < len(tokens) {
					if isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(tokens[i+1])) {
						return true
					}
					i++
					continue
				} else if val, cut := strings.CutPrefix(tok, "--permission-mode="); cut {
					if isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(val)) {
						return true
					}
				}
			case "codex":
				if (tok == "--sandbox" || tok == "-s") && i+1 < len(tokens) {
					if normalizedAcpPermissionToken(tokens[i+1]) == "readonly" {
						return true
					}
					i++
					continue
				} else if val, cut := strings.CutPrefix(tok, "--sandbox="); cut {
					if normalizedAcpPermissionToken(val) == "readonly" {
						return true
					}
				} else if val, cut := strings.CutPrefix(tok, "-s="); cut {
					if normalizedAcpPermissionToken(val) == "readonly" {
						return true
					}
				}
			}
			if agentOptionTakesValue(tool, tok) && i+1 < len(tokens) {
				i++
				continue
			}
		}
		return false
	}
	if scanReadOnlyTokens(argv) {
		return true
	}
	if strings.TrimSpace(commandLine) != "" && scanReadOnlyTokens(shellSimpleCommandWordsForAgent(tool, commandLine)) {
		return true
	}
	return false
}

// isOpenCodePermissionReadOnlyConflict reports whether an OPENCODE_PERMISSION
// value could auto-allow any mutating tool inside OpenCode under readOnly.
// Fails closed on malformed JSON, unknown rule shapes, or any "allow" grant
// for a wildcard or non-read tool.
func isOpenCodePermissionReadOnlyConflict(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return false
	}
	var rules map[string]any
	if json.Unmarshal([]byte(trimmed), &rules) != nil {
		return true
	}
	if len(rules) == 0 {
		return false
	}
	var checkValue func(toolKey string, val any) bool
	checkValue = func(toolKey string, val any) bool {
		switch v := val.(type) {
		case string:
			if strings.EqualFold(strings.TrimSpace(v), "allow") {
				return !isAcpReadToolKind(toolKey)
			}
			return false
		case map[string]any:
			for subKey, subVal := range v {
				effectiveKey := toolKey
				if effectiveKey == "" || effectiveKey == "*" {
					effectiveKey = subKey
				}
				if checkValue(effectiveKey, subVal) {
					return true
				}
			}
			return false
		default:
			return true
		}
	}
	for key, val := range rules {
		if checkValue(key, val) {
			return true
		}
	}
	return false
}

// hasReadOnlyLaunchConflict reports whether caller-supplied CLI flags or env
// vars would escalate or weaken a read_only: true terminal or ACP launch.
func hasReadOnlyLaunchConflict(tool string, agentArgs []string, env []string) bool {
	if isCommandLineYoloForAgent(tool, "", agentArgs, env) {
		return true
	}
	if desc, ok := agentRegistry[strings.TrimSpace(tool)]; ok && desc.launch.yoloEnvKey == "OPENCODE_PERMISSION" {
		if val, found := envLookupValue(env, desc.launch.yoloEnvKey); found && isOpenCodePermissionReadOnlyConflict(val) {
			return true
		}
	}
	for i := 0; i < len(agentArgs); i++ {
		tok := strings.ToLower(strings.TrimSpace(agentArgs[i]))
		if tok == "--" {
			break
		}
		switch tool {
		case "claude":
			if tok == "--permission-mode" && i+1 < len(agentArgs) {
				if !isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(agentArgs[i+1])) {
					return true
				}
				i++
				continue
			} else if val, cut := strings.CutPrefix(tok, "--permission-mode="); cut {
				if !isHandoffReadOnlyPermissionToken(normalizedAcpPermissionToken(val)) {
					return true
				}
			}
		case "codex":
			if (tok == "--sandbox" || tok == "-s") && i+1 < len(agentArgs) {
				if normalizedAcpPermissionToken(agentArgs[i+1]) != "readonly" {
					return true
				}
				i++
				continue
			} else if val, cut := strings.CutPrefix(tok, "--sandbox="); cut {
				if normalizedAcpPermissionToken(val) != "readonly" {
					return true
				}
			} else if val, cut := strings.CutPrefix(tok, "-s="); cut {
				if normalizedAcpPermissionToken(val) != "readonly" {
					return true
				}
			} else if tok == "--full-auto" || tok == "--approval-mode" || tok == "--ask-for-approval" || tok == "-a" ||
				strings.HasPrefix(tok, "--approval-mode=") || strings.HasPrefix(tok, "--ask-for-approval=") || strings.HasPrefix(tok, "-a=") {
				return true
			}
		}
		if agentOptionTakesValue(tool, tok) && i+1 < len(agentArgs) {
			i++
			continue
		}
	}
	return false
}
