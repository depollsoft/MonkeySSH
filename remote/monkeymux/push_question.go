package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"maps"
	"net"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const pushQuestionCommand = "push_question_v1"

var validQuestionGrant = regexp.MustCompile(`^[0-9a-f]{64}$`)

// The question is never a bridge status field, control response or job field.
// The bridge looks up the enrolled recipient itself and returns only ciphertext.
type pushQuestionTarget struct {
	DeviceID   string
	HostRef    string
	Grant      string
	Session    string
	Window     string
	SessionRef string
	Generation uint64
	Sequence   uint64
}

// Read the saved host's current registration without the poller's cache.
// The file lock covers only the snapshot, never a bridge or HTTP call.
func currentAttentionRecipient(session, device, host string, now func() time.Time) (pushDeviceRecord, bool) {
	if !pushDeviceIDPattern.MatchString(device) || !pushHostRefPattern.MatchString(host) || validateSessionName(session) != nil {
		return pushDeviceRecord{}, false
	}
	store := pushStore{now: now}
	records, _ := store.snapshotFor(session)
	var match pushDeviceRecord
	for _, r := range records {
		// A second saved alias has its own policy and grant. Only an
		// exact match in this workspace can authorize this envelope.
		if r.DeviceID != device || r.HostRef != host {
			continue
		}
		if match.DeviceID != "" || !r.wants(pushEventAttention) {
			return pushDeviceRecord{}, false
		}
		match = r
	}
	// A grant is a MAC of the saved host, device and workspace. Another
	// alias is normal, but a copied grant cannot identify its owner.
	if match.Events == nil || match.QuestionSince <= 0 {
		match.QuestionGrant = ""
	} else if match.QuestionGrant != "" {
		for _, other := range records {
			if other.QuestionGrant == match.QuestionGrant &&
				(other.HostRef != host || other.DeviceID != device) {
				match.QuestionGrant = ""
				break
			}
		}
	}
	return match, match.DeviceID != ""
}

func currentQuestionRecipient(session, device, host, grant string) (pushDeviceRecord, bool) {
	if !validQuestionGrant.MatchString(grant) {
		return pushDeviceRecord{}, false
	}
	record, ok := currentAttentionRecipient(session, device, host, time.Now)
	return record, ok && record.QuestionGrant == grant
}

func encryptedPushQuestion(device pushDeviceRecord, chat pushNativeChat, session, window string, generation, sequence uint64) string {
	target := pushQuestionTarget{device.DeviceID, device.HostRef, device.QuestionGrant, session, window, chat.SessionRef, generation, sequence}
	conn, err := dialAcpBridge(chat.BridgeID)
	if err != nil {
		return ""
	}
	defer conn.Close()
	data, err := json.Marshal(target)
	if err != nil || conn.SetDeadline(time.Now().Add(time.Second)) != nil {
		return ""
	}
	if writeAcpWireFrame(conn, acpWireMessage{Version: acpBridgeProtocolVersion, Type: "command", Command: pushQuestionCommand, Data: data}) != nil {
		return ""
	}
	frame, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil || frame.Type != pushQuestionCommand || frame.BridgeID != chat.BridgeID || frame.Sequence != sequence {
		return ""
	}
	var sealed string
	if json.Unmarshal(frame.Data, &sealed) != nil {
		return ""
	}
	if _, err := decodePushBase64(sealed); err != nil {
		return ""
	}
	return sealed
}

func (b *acpBridge) handlePushQuestion(conn net.Conn, message acpWireMessage) {
	var target pushQuestionTarget
	if json.Unmarshal(message.Data, &target) != nil {
		return
	}
	record, ok := currentQuestionRecipient(target.Session, target.DeviceID, target.HostRef, target.Grant)
	if !ok {
		return
	}
	sealed := b.sealQuestion(target, record)
	if sealed == "" {
		return
	}
	data, _ := json.Marshal(sealed)
	_ = writeAcpWireFrame(conn, acpWireMessage{Version: acpBridgeProtocolVersion, Type: pushQuestionCommand, BridgeID: b.id, Sequence: target.Sequence, Data: data})
}

func (b *acpBridge) sealQuestion(t pushQuestionTarget, record pushDeviceRecord) string {
	if record.DeviceID != t.DeviceID || record.HostRef != t.HostRef || record.QuestionGrant != t.Grant || !validQuestionGrant.MatchString(t.Grant) ||
		record.Events == nil || !record.wants(pushEventAttention) ||
		!pushSessionRefPattern.MatchString(t.SessionRef) || t.Generation == 0 || t.Sequence == 0 {
		return ""
	}
	key, err := parsePushPublicKey(record.PublicKey)
	if err != nil {
		return ""
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	now := b.clock()
	pending := b.push.pendingAttentionLocked(b.pendingRequests)
	req := pending.oldestInput
	if b.muxSession == "" || b.muxSession != t.Session || b.muxWindowID == "" || b.muxWindowID != t.Window ||
		b.state != "running" || pending.input != 1 || req.sequence != t.Sequence || req.generation != t.Generation ||
		req.sessionRef != t.SessionRef || now.Before(req.requestedAt) || now.Sub(req.requestedAt) > 5*time.Minute || record.QuestionSince <= 0 || req.requestedAt.UnixNano() < record.QuestionSince {
		return ""
	}
	for i := len(b.replay) - 1; i >= 0; i-- {
		event := b.replay[i]
		if event.message.Sequence != t.Sequence {
			continue
		}
		if event.pendingID == "" || b.push.attention[event.pendingID] != req || len(event.message.Data) > 65536 {
			return ""
		}
		envelope := parseAcpEnvelope(event.message.Data)
		if envelope.method != acpElicitationMethod || acpPushSessionRef(envelope.Params) != t.SessionRef {
			return ""
		}
		question := previewableQuestion(envelope.Params)
		if question == "" {
			return ""
		}
		payload := map[string]any{
			"v": 1, "hostRef": t.HostRef, "window": t.Window, "sessionId": t.Session, "bridgeId": b.id, "acpSessionRef": t.SessionRef,
			"kind": pushKindInput, "ts": now.Unix(), "requestSequence": t.Sequence, "question": question, "questionGrant": t.Grant, "asked": req.requestedAt.Unix(),
		}
		// Only the registered built-in identifier of this exact bridge.
		// Never copy the provider display label, command or chat title.
		if agent := pushAgentName(nativeAgentToolForProvider(b.providerID)); agent != "" {
			payload["agent"] = agent
		}
		data, err := json.Marshal(payload)
		if err != nil {
			return ""
		}
		sealed, err := encryptPushPayload(key, data)
		if err != nil {
			return ""
		}
		return sealed
	}
	return ""
}

// BEGIN generated question risks (tool/sync_question_policy.dart)
var questionWordBoundaries = []*regexp.Regexp{
	regexp.MustCompile(`(\p{Lu})(\p{Lu}\p{Ll})`),
	regexp.MustCompile(`([\p{Ll}\p{N}])(\p{Lu})`),
}
var questionLiteralRisk = regexp.MustCompile("(?i)" + strings.Join([]string{
	`[\p{C}\p{Zl}\p{Zp}�͏⠀ㅤ]|^\p{Z}|\p{Z}$|\p{M}{4}`,
	`[\\/<>{}\[\]|$=;\x60@]|&&|--[a-z]|(?:https?|ftp|file|data|mailto|javascript):|www\.`,
	`(?:^|[^a-z])(?:rm|cat|git|npm|npx|pip|docker|kubectl|python[0-9]*|echo|printf|export|sh|ls|cd|mv|cp|brew)\p{Zs}+(?:-|[a-z0-9])`,
}, "|"))
var questionMetadataRisk = regexp.MustCompile("(?i)" + strings.Join([]string{
	`(?:^|[^a-z])(?:sudo|bash|zsh|powershell|cmd|curl|wget|chmod|chown|eval|exec|whoami|ssh)(?:$|[^a-z])`,
	`passw|pass[ _-]?(?:word|code|phrase)|one[ _-]?time[ _-]?(?:code|pin|pass)|verification[ _-]?code|credential|secret|token|private|auth|pwd|keychain|(?:api|access|public|signing|ssh|encryption|decryption|licen[cs]e)[_ -]?keys?`,
	`(?:^|[^a-z])(?:keys?|pins?|cards?|otp|mfa|2fa|cvv|cvc|ssn)(?:$|[^a-z])|2[ _-]?fa(?:$|[^a-z])|(?:pin|mfa|otp|2fa|cvv|cvc)(?:code|value|number|input)|(?:bank|device|user|access|numeric)pin|(?:debit|payment|gift)[ _-]?cards?|card[ _-]?(?:number|holder|pin|code|details)`,
	`login|sign[ _-]?in|security|verification|recovery|challenge|certificate|user[ _-]?name|account|credit|e[-_ ]?mail|payment|wallet|identity|signature|(?:passport|routing|phone)[ _-]?number|social[ _-]?security|biometric|bearer|mnemonic`,
	`contraseña|senha|mot de passe|парол|كلمة المرور|पासवर्ड|密码|密碼|パスワード|비밀번호|암호|認証|验证码|暗証`,
	`permission|permit|consent|approv|allow|den(y|ial)|grant|reject|execute|command|delete|destructive|terminal|shell|raw[ _-]?(?:input|output)|tool[ _-]?(?:call|input|output)|(?:^|[^a-z])(?:url|uri|cmd|stdin|stdout|stderr|jsonrpc)(?:$|[^a-z])|^yes$|^no$`,
	`permissão|permitir|rechazar|eliminar|borrar|excluir|autorizar|ausführen|löschen|erlauben|ablehnen|autoriser|supprimer|exécuter|rejeitar|удалить|許可|拒否|削除|実行|允许|允許|拒绝|删除|執行|执行`,
}, "|"))
var questionPromptRisk = regexp.MustCompile("(?i)" + strings.Join([]string{
	`(?:^|\p{Z})-[a-z]+(?:$|\p{Z})|[a-z][a-z0-9+.-]*:[^\p{Z}]|^(?:ls|pwd|uname|id|env|date|ps|exit|reboot)$`,
	`[\p{L}\p{N}][.。．][a-z0-9]|(?:^|\p{Z})\.[a-z]|[a-z0-9]_[a-z0-9]|[a-z0-9_-]{24}|[a-f0-9]{16}|[0-9]{6}|(?:sk|pk|ghp|xox[baprs])[-_]`,
	`(?:yes\p{Zs}+or\p{Zs}+no|(?:would you like|do you want) me to |is it (?:ok|okay) to )`,
	`…|\.{3}|[?？؟].+|(?:should|could|would) (?:i|we|you)$|needs your input to continue|should i do next|proceed|(?:i|we) (?:overwrite|remove) |(?:can|may) (?:i|we) (?:update|change|modify|open|read|write|run) `,
}, "|"))

// END generated question risks

var (
	questionFieldName = regexp.MustCompile(`^[\p{L}\p{N}_][\p{L}\p{M}\p{N}_. -]{0,63}$`)
	claudeQuestionID  = regexp.MustCompile(`^question_[0-9]+$`)
)

func plainQuestion(value string) bool {
	if utf8.RuneCountInString(value) > 96 || !questionTextAllowed(value, true) {
		return false
	}
	letters := 0
	for _, r := range value {
		if unicode.IsLetter(r) {
			letters++
		}
	}
	return letters >= 2
}

func onlyQuestionKeys(value map[string]any, keys ...string) bool {
	for key := range value {
		if !slices.Contains(keys, key) {
			return false
		}
	}
	return true
}

func questionLabel(value any) bool {
	label, ok := value.(string)
	return ok && label != "" && utf8.RuneCountInString(label) <= 256 && questionTextAllowed(label, false)
}

func questionTextAllowed(text string, prompt bool) bool {
	blocked := func(value string) bool {
		return questionMetadataRisk.MatchString(value) || (prompt && questionPromptRisk.MatchString(value))
	}
	if !utf8.ValidString(text) || questionLiteralRisk.MatchString(text) || blocked(text) {
		return false
	}
	words := text
	for _, boundary := range questionWordBoundaries {
		words = boundary.ReplaceAllString(words, "$1 $2")
	}
	return words == text || !blocked(words)
}

// Labels and option descriptions are vetoes only. Never use them to fill
// in missing text or as a fallback for an ambiguous form message.
func safeQuestionLabels(object map[string]any) bool {
	for _, key := range []string{"title", "description"} {
		if label, exists := object[key]; exists && !questionLabel(label) {
			return false
		}
	}
	return true
}

func validQuestionChoices(raw any, titled bool) bool {
	choices, ok := raw.([]any)
	if !ok || len(choices) < 2 || len(choices) > 100 {
		return false
	}
	seen := make(map[any]bool)
	for _, choice := range choices {
		if !titled {
			if !questionLabel(choice) || seen[choice] {
				return false
			}
			seen[choice] = true
			continue
		}
		entry, ok := choice.(map[string]any)
		if !ok || !onlyQuestionKeys(entry, "const", "title", "description") || !questionLabel(entry["const"]) ||
			!questionLabel(entry["title"]) || !safeQuestionLabels(entry) || seen[entry["const"]] {
			return false
		}
		seen[entry["const"]] = true
	}
	return true
}

func validQuestionMultiSelect(spec map[string]any) bool {
	items, _ := spec["items"].(map[string]any)
	if !onlyQuestionKeys(spec, "type", "title", "description", "items", "minItems", "maxItems") ||
		len(items) != 2 || items["type"] != "string" || !onlyQuestionKeys(items, "type", "enum", "anyOf") {
		return false
	}
	options, titled := items["anyOf"]
	if !titled {
		options = items["enum"]
	}
	if !validQuestionChoices(options, titled) {
		return false
	}
	return validQuestionBounds(spec, "minItems", "maxItems", int64(len(options.([]any))))
}

// Match the single displayed question from AcpElicitationQuestionnaire.
// Only the Claude message or the primary title of a linked Codex question
// can be released. A description is never an alternate source of text.
func providerChoicePrompt(message string, properties map[string]any, required []any) string {
	for name, value := range properties {
		field, _ := value.(map[string]any)
		if _, primary := field["oneOf"]; !primary {
			continue
		}
		if !questionFieldName.MatchString(name) || !questionLabel(name) || field["type"] != "string" ||
			!validQuestionChoices(field["oneOf"], true) {
			return ""
		}
		if claudeQuestionID.MatchString(name) && len(required) == 0 {
			custom, _ := properties[name+"_custom"].(map[string]any)
			if len(custom) != 2 || custom["type"] != "string" || custom["title"] != "Other" ||
				len(field) != 3 || !questionLabel(field["title"]) {
				return ""
			}
			return message
		}
		note, _ := properties[name+"_note"].(map[string]any)
		meta, _ := note["_meta"].(map[string]any)
		link, _ := meta["codex"].(map[string]any)
		title, _ := field["title"].(string)
		if len(required) != 1 || required[0] != name || !onlyQuestionKeys(field, "type", "title", "description", "oneOf") ||
			len(note) != 3 || note["type"] != "string" || note["title"] != "Additional answer or note" ||
			len(meta) != 1 || len(link) != 2 || link["role"] != "user_note" || link["questionId"] != name ||
			(message != "Codex needs your input to continue." && message != title) {
			return ""
		}
		if label, exists := field["description"]; exists && !questionLabel(label) {
			return ""
		}
		return title
	}
	return ""
}

func previewableQuestion(params json.RawMessage) string {
	// Maps enforce exact key spelling, unlike encoding/json struct matching.
	var raw map[string]any
	if len(params) > 65536 || !utf8.Valid(params) || !json.Valid(params) {
		return ""
	}
	dec := json.NewDecoder(bytes.NewReader(params))
	dec.UseNumber()
	if dec.Decode(&raw) != nil || len(raw) != 4 || raw["mode"] != "form" {
		return ""
	}
	session, _ := raw["sessionId"].(string)
	message, _ := raw["message"].(string)
	schema, _ := raw["requestedSchema"].(map[string]any)
	properties, _ := schema["properties"].(map[string]any)
	required, ok := schema["required"].([]any)
	if _, exists := schema["required"]; exists && !ok {
		return ""
	}
	if session == "" || message == "" || schema["type"] != "object" || !safeQuestionLabels(schema) ||
		!onlyQuestionKeys(schema, "type", "properties", "required", "additionalProperties", "title", "description") {
		return ""
	}
	if extra, exists := schema["additionalProperties"]; exists && extra != false {
		return ""
	}
	if len(properties) == 2 && ok {
		question := providerChoicePrompt(message, properties, required)
		if plainQuestion(question) {
			return question
		}
		return ""
	}
	if len(properties) != 1 || len(required) > 1 || !plainQuestion(message) {
		return ""
	}
	name := slices.Collect(maps.Keys(properties))[0]
	if len(required) == 1 && required[0] != name {
		return ""
	}
	spec, _ := properties[name].(map[string]any)
	if !questionFieldName.MatchString(name) || !questionLabel(name) || !safeQuestionLabels(spec) {
		return ""
	}
	if spec["type"] == "array" && validQuestionMultiSelect(spec) {
		return message
	}
	if spec["type"] != "string" || !onlyQuestionKeys(spec, "type", "title", "description", "minLength", "maxLength", "oneOf", "enum") {
		return ""
	}
	if choices, exists := spec["oneOf"]; exists {
		if !validQuestionChoices(choices, true) || !onlyQuestionKeys(spec, "type", "title", "description", "oneOf") {
			return ""
		}
		return message
	}
	if choices, exists := spec["enum"]; exists {
		if !validQuestionChoices(choices, false) || !onlyQuestionKeys(spec, "type", "title", "description", "enum") {
			return ""
		}
		return message
	}
	if !validQuestionBounds(spec, "minLength", "maxLength", 4000) {
		return ""
	}
	return message
}

func validQuestionBounds(spec map[string]any, minimum, maximum string, limit int64) bool {
	low, high := int64(0), limit
	for _, key := range []string{minimum, maximum} {
		if value, exists := spec[key]; exists {
			n, ok := value.(json.Number)
			bound, err := n.Int64()
			if !ok || err != nil || bound < 0 || bound > limit {
				return false
			}
			if key == minimum {
				low = bound
			} else {
				high = bound
			}
		}
	}
	return high > 0 && low <= high
}
