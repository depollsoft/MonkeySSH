package main

import (
	"bufio"
	"encoding/json"
	"net"
	"regexp"
	"strings"
	"time"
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
	ambiguous := false
	for _, r := range records {
		if r.DeviceID != device {
			continue
		}
		if r.HostRef != host {
			ambiguous = true
			continue
		}
		if match.DeviceID != "" || !r.wants(pushEventAttention) {
			return pushDeviceRecord{}, false
		}
		match = r
	}
	// Another alias or legacy registration can permit a generic alert,
	// but cannot identify a single explicit preview enrollment.
	if ambiguous || match.Events == nil {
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

// Positive vocabulary shared with the clients. Unknown words, code, paths,
// values, control characters and partial questions all require private review.
const questionWords = "a an the this that new next first second last main default current other preferred newest I we you it do does would should can is are be to as for from in on or and with of like want prefer choose pick select call use name label start keep try continue go proceed called named best more less long short light dark red green blue branch color colour theme project feature page button style language framework library approach option version format title design layout size direction test tests example examples section heading release milestone task plan priority target platform component module package order step summary detail details documentation interface screen view mode display font spacing icon variant draft build change changes before after update review add include show here instead"

func previewableQuestion(params json.RawMessage) string {
	var p struct {
		Session string `json:"sessionId"`
		Mode    string `json:"mode"`
		Message string `json:"message"`
		Schema  struct {
			Type       string                    `json:"type"`
			Properties map[string]map[string]any `json:"properties"`
			Required   []string                  `json:"required"`
			Additional bool                      `json:"additionalProperties"`
		} `json:"requestedSchema"`
	}
	// encoding/json matches struct fields case-insensitively. Insist on
	// the exact ACP keys before interpreting them, including nested schemas.
	var raw map[string]json.RawMessage
	if json.Unmarshal(params, &raw) != nil || len(raw) != 4 || raw["message"] == nil || raw["sessionId"] == nil || raw["mode"] == nil {
		return ""
	}
	var schema map[string]json.RawMessage
	if json.Unmarshal(raw["requestedSchema"], &schema) != nil || schema["type"] == nil || schema["properties"] == nil || schema["required"] == nil {
		return ""
	}
	if len(schema) != 3 && (len(schema) != 4 || string(schema["additionalProperties"]) != "false") {
		return ""
	}
	dec := json.NewDecoder(strings.NewReader(string(params)))
	dec.DisallowUnknownFields()
	if dec.Decode(&p) != nil || p.Mode != "form" || p.Session == "" || p.Schema.Type != "object" || p.Schema.Additional ||
		len(p.Schema.Properties) != 1 || len(p.Schema.Required) != 1 {
		return ""
	}
	field := p.Schema.Required[0]
	if field != "answer" && field != "response" && field != "note" && field != "text" && field != "name" {
		return ""
	}
	spec := p.Schema.Properties[field]
	if spec["type"] != "string" {
		return ""
	}
	minLen, maxLen := 0, 4000
	for k, v := range spec {
		if k == "type" {
			continue
		}
		n, ok := v.(float64)
		if !ok || (k != "minLength" && k != "maxLength") || n < 0 || n > 4000 || n != float64(int(n)) || (k == "maxLength" && n < 1) {
			return ""
		}
		if k == "minLength" {
			minLen = int(n)
		} else {
			maxLen = int(n)
		}
	}
	if minLen > maxLen {
		return ""
	}
	if len(p.Message) > 96 || !strings.HasSuffix(p.Message, "?") {
		return ""
	}
	words := strings.Split(strings.TrimSuffix(p.Message, "?"), " ")
	if len(words) < 3 || !strings.Contains(" What Which How Where When ", " "+words[0]+" ") {
		return ""
	}
	for _, word := range words[1:] {
		if word == "" || !strings.Contains(" "+questionWords+" ", " "+word+" ") {
			return ""
		}
	}
	return p.Message
}
