package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net"
	"regexp"
	"slices"
	"strings"
	"time"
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
	// A legacy registration can permit a generic alert only.
	if match.Events == nil {
		match.QuestionGrant = ""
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
		data, err := json.Marshal(map[string]any{
			"v": 1, "hostRef": t.HostRef, "window": t.Window, "sessionId": t.Session, "bridgeId": b.id, "acpSessionRef": t.SessionRef,
			"kind": pushKindInput, "ts": now.Unix(), "requestSequence": t.Sequence, "question": question, "questionGrant": t.Grant, "asked": req.requestedAt.Unix(),
		})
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

// Only complete, bounded questions. Keep these expressions in sync with
// Dart and the extension. No prefix, field label or truncated fallback.
const questionSubject = `(?:(?:new|next|first|default|current|preferred|main|other|target) )?(?:branch|colou?r|theme|project|feature|page|button|style|language|framework|library|approach|version|format|title|design|layout|size|test|tests|section|heading|release|milestone|task|priority|platform|component|module|package|summary|documentation|interface|screen|font|spacing|icon|draft|build|environment|deployment|store|database|migration|strategy|name|label|direction|mode|directory|target|workspace|repository|region|time zone|template|architecture|pattern|service|plan|order|scope|destination|endpoint|table|model|implementation|configuration|path|file|folder|output format|test suite|testing framework)`

var questionPatterns = []*regexp.Regexp{
	regexp.MustCompile(`^(?:What|Which) (?:is (?:the |your )?)?` + questionSubject + `(?: (?:do you (?:want|prefer|like)|would you (?:like|prefer)|should (?:I|we) (?:use|choose|pick|select|keep|test|build|update|deploy to|start with|work on)))?(?: (?:for|on|in) (?:the |this )?` + questionSubject + `)?\?$`),
	regexp.MustCompile(`^(?:How|What|When|Where) (?:should|can|do) (?:I|we) (?:run|name|call|label|test|build|start|use|order|format|organize|deploy|update|design) (?:the |a |our |this |my )?` + questionSubject + `\?$`),
	regexp.MustCompile(`^(?:Which|What) (?:port|interface) should (?:the|this|our) (?:server|service|client|app|application) (?:use|listen on|bind to)\?$`),
	regexp.MustCompile(`^¿?(?:Qué|Cuál|Cuáles) (?:es (?:el |la )?)?(?:rama|nombre|color|tema|estilo|versión|entorno|formato|plataforma|idioma|proyecto|opción|tamaño|diseño|base de datos)(?: (?:prefieres|quieres|te gusta|debo usar|usamos|uso|elegimos|quieres usar|elegir))?\?$`),
	regexp.MustCompile(`^(?:Quel|Quelle) (?:nom|branche|couleur|version|thème|langue|style|format|environnement)(?: (?:préférez-vous|choisir|utiliser|dois-je utiliser))?[ \x{00a0}\x{202f}]?\?$`),
	regexp.MustCompile(`^(?:Welche|Welchen|Welches) (?:Farbe|Version|Sprache|Design|Namen|Branch|Format|Umgebung)(?: (?:soll ich (?:verwenden|wählen)|bevorzugst du|möchtest du))?\?$`),
	regexp.MustCompile(`^(?:Qual|Que) (?:cor|nome|ramo|versão|idioma|tema|formato|ambiente)(?: (?:você prefere|devo usar|usar))?\?$`),
	regexp.MustCompile(`^(?:どの|どんな)(?:色|テーマ|名前|言語|ブランチ|環境|バージョン)(?:を使いますか|を使用しますか|にしますか|がいいですか|にします|を選びますか)[？?]$`),
	regexp.MustCompile(`^(?:你想|你希望|您希望|应该|要|你|请)?(?:选择|使用|用|喜欢|想用|選擇|喜歡)?(?:哪个|哪种|哪個|哪種|什么|什麼)(?:分支|颜色|顏色|主题|主題|版本|环境|環境|名字|名称|语言|語言|格式)[？?]$`),
}

var (
	questionFieldName = regexp.MustCompile(`^[a-z][a-z0-9_]{0,39}$`)
	questionHeader    = regexp.MustCompile(`^[\p{L}][\p{L}\p{N} ,-]{0,63}$`)
	questionChoice    = regexp.MustCompile(`^[\p{L}\p{N}][\p{L}\p{N} _().-]{0,79}$`)
	questionSensitive = regexp.MustCompile(`(?i)passw|passcode|passphrase|credential|secret|token|private|auth|pwd|(?:^|[^a-z])key(?:$|[^a-z])|(?:private|access|api|auth|public|signing|secret)key|keychain|ssh|otp|(?:^|[^a-z])pin(?:$|[^a-z])|pincode|(?:bank|device|user|access|numeric)pin|mfa|login|sign[ -]?in|security|verification|recovery|challenge|certificate|username|account|credit|(?:^|[^a-z])card(?:$|[^a-z])|(?:debit|payment)card|email|payment|wallet|identity|signature|biometric|contraseña|senha|passwort|mot de passe|密码|密碼|パスワード|permissão|permitir|rechazar|eliminar|borrar|excluir|autorizar|ausführen|löschen|erlauben|ablehnen|autoriser|supprimer|exécuter|rejeitar|許可|拒否|削除|実行|允许|允許|拒绝|删除|執行|执行|permission|approv|allow|den(y|ial)|grant|reject|execute|command|delete|destructive|terminal|shell|^yes$|^no$`)
	claudeQuestionID  = regexp.MustCompile(`^question_[0-9]+$`)
)

func plainQuestion(value string) bool {
	if utf8.RuneCountInString(value) > 96 {
		return false
	}
	for _, pattern := range questionPatterns {
		if pattern.MatchString(value) {
			return true
		}
	}
	return false
}

func onlyQuestionKeys(value map[string]any, keys ...string) bool {
	for key := range value {
		if !slices.Contains(keys, key) {
			return false
		}
	}
	return true
}

func questionLabel(value any, shape *regexp.Regexp) bool {
	s, ok := value.(string)
	return ok && s == strings.TrimSpace(s) && shape.MatchString(s) && !questionSensitive.MatchString(s)
}

func validQuestionChoices(raw any, titled bool) bool {
	choices, ok := raw.([]any)
	if !ok || len(choices) < 2 || len(choices) > 100 {
		return false
	}
	seen := make(map[any]bool)
	for _, choice := range choices {
		if !titled {
			if !questionLabel(choice, questionChoice) || seen[choice] {
				return false
			}
			seen[choice] = true
			continue
		}
		entry, ok := choice.(map[string]any)
		if !ok || len(entry) != 2 || !questionLabel(entry["const"], questionChoice) ||
			!questionLabel(entry["title"], questionChoice) || seen[entry["const"]] {
			return false
		}
		seen[entry["const"]] = true
	}
	return true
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
		if !questionLabel(name, questionFieldName) || field["type"] != "string" ||
			!validQuestionChoices(field["oneOf"], true) {
			return ""
		}
		if claudeQuestionID.MatchString(name) && len(required) == 0 {
			custom, _ := properties[name+"_custom"].(map[string]any)
			if len(custom) != 2 || custom["type"] != "string" || custom["title"] != "Other" ||
				len(field) != 3 || !questionLabel(field["title"], questionHeader) {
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
		if label, exists := field["description"]; exists && !questionLabel(label, questionHeader) {
			return ""
		}
		return title
	}
	return ""
}

func previewableQuestion(params json.RawMessage) string {
	// Maps enforce exact key spelling, unlike encoding/json struct matching.
	var raw map[string]any
	if len(params) > 65536 || !json.Valid(params) {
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
	if session == "" || message == "" || !ok || schema["type"] != "object" ||
		!onlyQuestionKeys(schema, "type", "properties", "required", "additionalProperties") {
		return ""
	}
	if extra, exists := schema["additionalProperties"]; exists && extra != false {
		return ""
	}
	if len(properties) == 2 {
		question := providerChoicePrompt(message, properties, required)
		if plainQuestion(question) {
			return question
		}
		return ""
	}
	if len(properties) != 1 || len(required) != 1 || !plainQuestion(message) {
		return ""
	}
	name, _ := required[0].(string)
	spec, _ := properties[name].(map[string]any)
	if !questionLabel(name, questionFieldName) || spec["type"] != "string" ||
		!onlyQuestionKeys(spec, "type", "title", "description", "minLength", "maxLength", "oneOf", "enum") {
		return ""
	}
	for _, key := range []string{"title", "description"} {
		if label, exists := spec[key]; exists && !questionLabel(label, questionHeader) {
			return ""
		}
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
	minLen, maxLen := int64(0), int64(4000)
	for _, key := range []string{"minLength", "maxLength"} {
		if value, exists := spec[key]; exists {
			n, ok := value.(json.Number)
			bound, err := n.Int64()
			if !ok || err != nil || bound < 0 || bound > 4000 {
				return ""
			}
			if key == "minLength" {
				minLen = bound
			} else {
				maxLen = bound
			}
		}
	}
	if maxLen < 1 || minLen > maxLen {
		return ""
	}
	return message
}
