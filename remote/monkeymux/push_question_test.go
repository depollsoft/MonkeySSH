package main

import (
	"crypto/ecdh"
	"encoding/json"
	"maps"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

func TestEncryptedQuestionForExactPendingEvent(t *testing.T) {
	vector := loadPushVectors(t).Payload
	key, err := ecdh.X25519().NewPrivateKey(pushVectorBytes(vector.DeviceLabel, 32))
	if err != nil {
		t.Fatal(err)
	}
	fixture, err := os.ReadFile("../../docs/push-notification-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		Payload                   string `json:"questionFixture"`
		AttributedQuestionFixture string
	}
	if json.Unmarshal(fixture, &vectors) != nil {
		t.Fatal("fixture unreadable")
	}
	var event map[string]any
	if json.Unmarshal(openPushPayloadForTest(t, key, vectors.Payload), &event) != nil {
		t.Fatal("question fixture failed")
	}
	bridge := newTestAcpBridge()
	clock := newTestLeaseClock(bridge)
	bridge.setOrchestratorContext("main", "", "@7")
	const request = `{"jsonrpc":"2.0","method":"elicitation/create","id":13,"params":{"sessionId":"s","mode":"form","message":"Which color should I use?","requestedSchema":{"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"]}}}`
	publishTestProviderFrame(t, bridge, request)
	grant := event["questionGrant"].(string)
	record := pushDeviceRecord{QuestionSince: clock.Now().Add(-time.Nanosecond).UnixNano(), DeviceID: "fixture-device-000001", HostRef: "fixture-host", PublicKey: vector.DevicePublic, QuestionGrant: grant, Events: &[]string{pushEventAttention}}
	target := pushQuestionTarget{record.DeviceID, record.HostRef, grant, "main", "@7", acpPushSessionIDRef("s"), 1, 1}
	sealed := bridge.sealQuestion(target, record)
	if sealed == "" || len(sealed) > 3072 || strings.Contains(sealed, "Which color") {
		t.Fatal("missing or unsafe ciphertext")
	}
	var actual map[string]any
	if json.Unmarshal(openPushPayloadForTest(t, key, sealed), &actual) != nil || len(actual) != len(event) {
		t.Fatal("unexpected encrypted fields")
	}
	for k, v := range event {
		if actual[k] != v {
			t.Fatal("encrypted event differed from shared fixture")
		}
	}
	// The fixture is also decrypted at presentation on Android and iOS.
	// Nothing about the raw provider label, executable or window title is safe.
	attributed := maps.Clone(event)
	attributed["agent"] = "codex"
	var fromFixture map[string]any
	if json.Unmarshal(openPushPayloadForTest(t, key, vectors.AttributedQuestionFixture), &fromFixture) != nil ||
		!maps.Equal(attributed, fromFixture) {
		t.Fatal("invalid attributed fixture")
	}
	for _, id := range []string{"builtin:codex-acp", "custom:untrusted", "custom-name"} {
		bridge.providerID = id
		bridge.provider = "Untrusted label"
		expected := event
		if id == "builtin:codex-acp" {
			expected = attributed
		}
		var opened map[string]any
		ciphertext := bridge.sealQuestion(target, record)
		if ciphertext == "" || json.Unmarshal(openPushPayloadForTest(t, key, ciphertext), &opened) != nil ||
			!maps.Equal(opened, expected) {
			t.Fatal("attribution must contain only the registered agent identifier")
		}
	}
	meta, _ := json.Marshal(bridge.snapshot())
	if strings.Contains(string(meta), "Which color") {
		t.Fatal("question leaked into status")
	}
	for _, mutation := range []func(*pushQuestionTarget){
		func(t *pushQuestionTarget) { t.SessionRef = acpPushSessionIDRef("different") },
		func(t *pushQuestionTarget) { t.Grant = "" },
		func(t *pushQuestionTarget) { t.Session = "other" },
		func(t *pushQuestionTarget) { t.Window = "@8" },
		func(t *pushQuestionTarget) { t.Generation++ },
		func(t *pushQuestionTarget) { t.Sequence++ },
		func(t *pushQuestionTarget) { t.DeviceID = "different" },
		func(t *pushQuestionTarget) { t.HostRef = "other" },
	} {
		invalid := target
		mutation(&invalid)
		if bridge.sealQuestion(invalid, record) != "" {
			t.Fatal("released mismatched request")
		}
	}
	later := record
	later.QuestionSince = clock.Now().Add(time.Nanosecond).UnixNano()
	if bridge.sealQuestion(target, later) != "" {
		t.Fatal("question predates opt-in")
	}
	clock.Advance(301 * time.Second)
	if bridge.sealQuestion(target, record) != "" {
		t.Fatal("expired question escaped")
	}
	publishTestProviderFrame(t, bridge, strings.Replace(request, `"id":13`, `"id":14`, 1))
	if bridge.sealQuestion(target, record) != "" {
		t.Fatal("ambiguous event escaped")
	}
}

// The fixtures are also opened by Android and the iOS extension. Compare
// the whole decrypted event so even a hidden schema field fails the test.
func TestEncryptedQuestionProviderForms(t *testing.T) {
	vector := loadPushVectors(t).Payload
	key, err := ecdh.X25519().NewPrivateKey(pushVectorBytes(vector.DeviceLabel, 32))
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile("../../docs/push-notification-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		QuestionFixture string
		QuestionCases   map[string]struct {
			Form     map[string]any
			Question string
			Payload  string
		}
		PlainQuestionCases []struct{ Text string }
		PrivateQuestions   []string
	}
	if json.Unmarshal(raw, &vectors) != nil || len(vectors.QuestionCases) < 6 {
		t.Fatal("missing preview cases")
	}
	var base map[string]any
	if json.Unmarshal(openPushPayloadForTest(t, key, vectors.QuestionFixture), &base) != nil {
		t.Fatal("missing base event")
	}
	for _, sample := range vectors.PlainQuestionCases {
		if !plainQuestion(sample.Text) {
			t.Fatal("missing localized question")
		}
	}
	for _, text := range vectors.PrivateQuestions {
		if plainQuestion(text) {
			t.Fatal("unsafe question was eligible")
		}
	}
	for name, tc := range vectors.QuestionCases {
		t.Run(name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			clock := newTestLeaseClock(bridge)
			bridge.setOrchestratorContext("main", "", "@7")
			tc.Form["sessionId"] = "s"
			frame, err := json.Marshal(map[string]any{
				"jsonrpc": "2.0", "id": 13, "method": acpElicitationMethod, "params": tc.Form,
			})
			if err != nil || !bridge.publish("output", frame, "", nil) {
				t.Fatal("provider fixture failed")
			}
			grant := base["questionGrant"].(string)
			record := pushDeviceRecord{
				QuestionSince: clock.Now().Add(-time.Nanosecond).UnixNano(),
				DeviceID:      "fixture-device-000001", HostRef: "fixture-host",
				PublicKey: vector.DevicePublic, Events: pushTestEvents(pushEventAttention),
			}
			target := pushQuestionTarget{record.DeviceID, record.HostRef, grant, "main", "@7", acpPushSessionIDRef("s"), 1, 1}
			if bridge.sealQuestion(target, record) != "" {
				t.Fatal("preview without consent")
			}
			record.QuestionGrant = grant
			sealed := bridge.sealQuestion(target, record)
			status, _ := json.Marshal(bridge.snapshot())
			if sealed == "" || len(sealed) > 3072 || strings.Contains(sealed, tc.Question) || strings.Contains(string(status), tc.Question) {
				t.Fatal("missing ciphertext or exposed prompt")
			}
			expected := maps.Clone(base)
			expected["question"] = tc.Question
			for _, payload := range []string{tc.Payload, sealed} {
				var actual map[string]any
				if json.Unmarshal(openPushPayloadForTest(t, key, payload), &actual) != nil || !maps.Equal(actual, expected) {
					t.Fatal("only the displayed question may differ from the base event")
				}
			}
		})
	}
}

func TestQuestionPreviewRejectsAmbiguousChoices(t *testing.T) {
	data, err := os.ReadFile("../../docs/push-notification-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		QuestionCases map[string]struct{ Form json.RawMessage }
	}
	if json.Unmarshal(data, &vectors) != nil {
		t.Fatal("unreadable cases")
	}
	for _, change := range []string{"wrong link", "role", "other metadata", "title absent", "extra question", "secret format", "default", "permission", "different intro", "description"} {
		t.Run(change, func(t *testing.T) {
			var request map[string]any
			if json.Unmarshal(vectors.QuestionCases["codex"].Form, &request) != nil {
				t.Fatal("missing codex fixture")
			}
			request["sessionId"] = "s"
			fields := request["requestedSchema"].(map[string]any)["properties"].(map[string]any)
			primary := fields["migration"].(map[string]any)
			note := fields["migration_note"].(map[string]any)
			link := note["_meta"].(map[string]any)["codex"].(map[string]any)
			switch change {
			case "wrong link":
				link["questionId"] = "other"
			case "role":
				link["role"] = "other"
			case "other metadata":
				request["_meta"] = true
			case "title absent":
				primary["description"] = primary["title"]
				delete(primary, "title")
			case "extra question":
				fields["second"] = map[string]string{"type": "string"}
			case "secret format":
				note["format"] = "password"
			case "default":
				primary["default"] = "Online"
			case "permission":
				primary["oneOf"].([]any)[0].(map[string]any)["title"] = "Allow once"
			case "different intro":
				request["message"] = "Which store?"
			case "description":
				primary["description"] = "What is your password?"
			}
			params, _ := json.Marshal(request)
			if previewableQuestion(params) != "" {
				t.Fatal("unsafe choice preview")
			}
		})
	}
}

func TestQuestionPreviewRejectsSensitiveOrUnsupportedForms(t *testing.T) {
	const valid = `{"sessionId":"s","mode":"form","message":"Which color should I use?","requestedSchema":{"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"]}}`
	enum := strings.Replace(valid, `"type":"string"`, `"type":"string","enum":["Blue","Green"]`, 1)
	if previewableQuestion(json.RawMessage(enum)) != "Which color should I use?" {
		t.Fatal("safe enum question unavailable")
	}
	for _, field := range []string{
		`"title":"Step 1","enum":["Mapping","Alpine","Node.js 22","PostgreSQL (recommended)"]`,
		`"title":"Environment","description":"staging, prod"`,
		`"enum":["Keyboard","KeyboardLayout","Hotkey","editorHotkey","Wildcard","GitHub","GitLab","DockerCompose"]`,
	} {
		if previewableQuestion(json.RawMessage(strings.Replace(valid, `"type":"string"`, `"type":"string",`+field, 1))) != "Which color should I use?" {
			t.Fatal("benign metadata changed the preview")
		}
	}
	for _, change := range [][2]string{
		{"Which color should I use?", "What is your password?"},
		{"Which color should I use?", "Run a command?"},
		{"Which color should I use?", "Can I update the project?"},
		{"Which color should I use?", "Which /path?"},
		{"Which color should I use?", strings.Repeat("Which ", 40) + "theme?"},
		{"answer", "password"},
		{"answer", "pin"},
		{"answer", "device_pin"},
		{"answer", "apikey"},
		{"answer", "payment_card"},
		{"answer", "access_keys"},
		{"answer", "user2FA"},
		{"answer", "device2FA"},
		{"answer", "device2FAValue"},
		{"answer", "cardCvv"},
		{"answer", "sshKey"},
		{"answer", "encryptionKey"},
		{"answer", "encryptionKeys"},
		{"answer", "clientSSHKey"},
		{"answer", "deviceOTPValue"},
		{`"type":"string"`, `"type":"string","title":"backupKeys"`},
		{`"type":"string"`, `"type":"string","description":"savedCardDetails"`},
		{`"type":"string"`, `"type":"string","enum":["userPINCode","Other"]`},
		{"answer", "cardnumber"},
		{"answer", "cardNumber"},
		{"answer", "licenseKeys"},
		{`"type":"string"`, `"type":"string","title":"Gift cards"`},
		{`"type":"string"`, `"type":"string","title":"License keys"`},
		{`"type":"string"`, `"type":"string","description":"Signing keys"`},
		{`"type":"string"`, `"type":"string","enum":["Gift cards","Other"]`},
		{`"type":"string"`, `"type":"string","title":"Senha"`},
		{`"type":"string"`, `"type":"string","enum":["Permitir","Rechazar"]`},
		{`"type":"string"`, `"type":"string","enum":["Ausführen","Ablehnen"]`},
		{`"type":"string"`, `"type":"string","title":"PIN code"`},
		{`"type":"string"`, `"type":"string","enum":["PIN","Other"]`},
		{`"type":"string"`, `"type":"string","format":"password"`},
		{`"type":"object"`, `"type":"object","oneOf":[]`},
		{`"sessionId":"s"`, `"requestId":1`},
	} {
		if previewableQuestion(json.RawMessage(strings.ReplaceAll(valid, change[0], change[1]))) != "" {
			t.Fatal("unsafe question released")
		}
	}
}

func TestQuestionPreviewRejectsHiddenRisksAndMalformedSelections(t *testing.T) {
	const base = `{"sessionId":"s","mode":"form","message":"Choose a caption for the home page","requestedSchema":{"type":"object","properties":{"heroCaption-2":{"type":"string"}},"required":["heroCaption-2"]}}`
	if previewableQuestion(json.RawMessage(base)) == "" {
		t.Fatal("safe custom field rejected")
	}
	for _, change := range [][2]string{
		{`"type":"object"`, `"type":"object","description":"Enter your pass phrase"`},
		{`"type":"string"`, `"type":"string","description":"Use your API key"`},
		{`"type":"string"`, `"type":"string","oneOf":[{"const":"a","title":"First","description":"Login credentials"},{"const":"b","title":"Second"}]`},
		{`"type":"string"`, `"type":"array","items":{"type":"string","enum":["A","B"]},"minItems":3`},
		{`"type":"string"`, `"type":"array","items":{"type":"string","enum":["A","B"]},"default":["A"]`},
		{`"type":"string"`, `"type":"array","items":{"type":"string","enum":["A","B"],"format":"password"}`},
		{`"mode":"form"`, `"mode":"url"`},
	} {
		if previewableQuestion(json.RawMessage(strings.Replace(base, change[0], change[1], 1))) != "" {
			t.Fatal("unsafe form was eligible")
		}
	}
}

func testQuestionJob(record pushDeviceRecord) pushJob {
	return pushJob{
		deviceID: record.DeviceID, ticket: record.Ticket, hostRef: record.HostRef, session: "work", kind: pushKindInput,
		payload: "generic", questionPayload: "sealed", questionKey: record.PublicKey,
		questionGrant: record.QuestionGrant, questionSince: record.QuestionSince,
		questionBridge: pushTestBridgeID, questionSessionRef: acpPushSessionIDRef("chat"), questionGeneration: 2, questionSequence: 3,
	}
}

func testQuestionStatus() acpBridgeInfo {
	return acpBridgeInfo{ID: pushTestBridgeID, State: "running", PendingInput: 1, InputSequence: 3,
		InputSessionRef: acpPushSessionIDRef("chat"), OldestPendingInput: 2}
}

func TestQuestionGrantScopedToExactSavedAlias(t *testing.T) {
	h := newPushTestHarness(t)
	h.clock.now = time.Now()
	device := newPushTestDevice(t, 12)
	first := pushTestRegisterRequest(device)
	first.Push.Events = pushTestEvents(pushEventAttention)
	first.Push.QuestionGrant = strings.Repeat("a", 64)
	second := pushTestRegisterRequest(device)
	second.Push.HostRef = "alias-host"
	second.Push.Events = pushTestEvents(pushEventAttention)
	second.Push.QuestionGrant = strings.Repeat("b", 64)
	register := func(request controlMessage) {
		t.Helper()
		if h.control(t, request).Type != "push_registered" {
			t.Fatal("failed to register alias")
		}
	}
	register(first)
	register(second)
	eligible := func(host, grant string) bool {
		_, ok := currentQuestionRecipient("work", device.id, host, grant)
		return ok
	}
	for _, a := range []*pushControlRequest{first.Push, second.Push} {
		if !eligible(a.HostRef, a.QuestionGrant) {
			t.Fatal("unrelated alias suppressed a valid grant")
		}
	}
	if eligible(first.Push.HostRef, second.Push.QuestionGrant) || eligible(second.Push.HostRef, first.Push.QuestionGrant) {
		t.Fatal("cross-alias grant accepted")
	}
	second.Push.Events = pushTestEvents()
	register(second)
	if !eligible(first.Push.HostRef, first.Push.QuestionGrant) || eligible(second.Push.HostRef, second.Push.QuestionGrant) {
		t.Fatal("muting an alias did not stay local to its registration")
	}
	old := pushBridgeStatus
	t.Cleanup(func() { pushBridgeStatus = old })
	pushBridgeStatus = func(string) (acpBridgeInfo, error) { return testQuestionStatus(), nil }
	record, _ := currentQuestionRecipient("work", device.id, first.Push.HostRef, first.Push.QuestionGrant)
	job := testQuestionJob(record)
	if h.notifier.deliver(job) != pushResultSent || h.endpoint.received()[0].Payload != job.questionPayload {
		t.Fatal("delivery lost the exact host grant")
	}
	job.hostRef = second.Push.HostRef
	if h.notifier.deliver(job) == pushResultSent || len(h.endpoint.received()) != 1 {
		t.Fatal("muted alias borrowed another registration")
	}
}

func TestQuestionGrantRejectsConflictingEnrollment(t *testing.T) {
	h := newPushTestHarness(t)
	h.clock.now = time.Now()
	d := newPushTestDevice(t, 13)
	r := pushTestRegisterRequest(d)
	r.Push.Events = pushTestEvents(pushEventAttention)
	r.Push.QuestionGrant = strings.Repeat("e", 64)
	if h.control(t, r).Type != "push_registered" {
		t.Fatal("registration failed")
	}
	if _, ok := currentQuestionRecipient("elsewhere", d.id, r.Push.HostRef, r.Push.QuestionGrant); ok {
		t.Fatal("foreign workspace")
	}
	if _, ok := currentQuestionRecipient("work", newPushTestDevice(t, 14).id, r.Push.HostRef, r.Push.QuestionGrant); ok {
		t.Fatal("foreign device")
	}
	conflict := pushTestRegisterRequest(d)
	conflict.Push.Events = r.Push.Events
	conflict.Push.HostRef = "second-alias"
	conflict.Push.QuestionGrant = r.Push.QuestionGrant
	if h.control(t, conflict).Type != "push_registered" {
		t.Fatal("alias registration failed")
	}
	for _, alias := range []string{r.Push.HostRef, conflict.Push.HostRef} {
		if _, ok := currentQuestionRecipient("work", d.id, alias, r.Push.QuestionGrant); ok {
			t.Fatal("one grant authorized two different aliases")
		}
	}
	if err := h.notifier.store.mutate(func(state *pushStateFile, _ time.Time) bool {
		state.Devices[1].HostRef = state.Devices[0].HostRef
		state.Devices[1].QuestionGrant = strings.Repeat("f", 64)
		return true
	}); err != nil {
		t.Fatal("state setup failed")
	}
	if _, ok := currentAttentionRecipient("work", d.id, r.Push.HostRef, h.clock.Now); ok {
		t.Fatal("duplicate exact recipient accepted")
	}
}

func TestQuestionGrantDeliveryRechecksRecipient(t *testing.T) {
	h := newPushTestHarness(t)
	h.clock.now = time.Now()
	device := newPushTestDevice(t, 9)
	grant := strings.Repeat("b", 64)
	register := func(token string, events []string) {
		res := h.control(t, controlMessage{Type: "push_register", Push: &pushControlRequest{
			DeviceID: device.id, HostRef: device.record.HostRef, PublicKey: device.record.PublicKey, Ticket: device.record.Ticket, QuestionGrant: token, Events: &events,
		}})
		if res.Type != "push_registered" {
			t.Fatal("registration failed")
		}
	}
	register(grant, []string{pushEventAttention})
	record, ok := currentQuestionRecipient("work", device.id, device.record.HostRef, grant)
	if !ok {
		t.Fatal("missing recipient")
	}
	old := pushBridgeStatus
	t.Cleanup(func() { pushBridgeStatus = old })
	pushBridgeStatus = func(id string) (acpBridgeInfo, error) { return testQuestionStatus(), nil }
	job := testQuestionJob(record)
	if h.notifier.deliver(job) != pushResultSent || h.endpoint.received()[0].Payload != job.questionPayload {
		t.Fatal("eligible preview not delivered")
	}
	register("", []string{pushEventAttention})
	if h.notifier.deliver(job) != pushResultSent || h.endpoint.received()[1].Payload != job.payload {
		t.Fatal("opt out did not fall back to private")
	}
	register(grant, []string{pushEventFinished})
	if h.notifier.deliver(job) == pushResultSent || len(h.endpoint.received()) != 2 {
		t.Fatal("muted host received a notification")
	}
}

// A second server can change the shared registration while a bridge status
// request is blocked. Exercise that gap synchronously, including on retry.
func TestQuestionGrantDeliveryChangesDuringBridgeRead(t *testing.T) {
	for _, change := range []string{"disable", "other events only", "unregister", "ticket", "key", "preview off", "preview rotated", "re-enrolled", "workspace moved", "wrong fork", "wrong generation"} {
		for _, retry := range []bool{false, true} {
			name := change
			var statuses []int
			if retry {
				name += "/retry"
				statuses = []int{http.StatusServiceUnavailable}
			}
			t.Run(name, func(t *testing.T) {
				h := newPushTestHarness(t, statuses...)
				h.clock.now = time.Now()
				device := newPushTestDevice(t, 9)
				request := pushTestRegisterRequest(device)
				request.Push.Events = pushTestEvents(pushEventAttention)
				request.Push.QuestionGrant = strings.Repeat("c", 64)
				if h.control(t, request).Type != "push_registered" {
					t.Fatal("initial registration failed")
				}
				record, ok := currentQuestionRecipient("work", device.id, request.Push.HostRef, request.Push.QuestionGrant)
				if !ok {
					t.Fatal("missing original recipient")
				}
				job := testQuestionJob(record)

				// Use an independent store. The sending notifier's cache must
				// not observe the change without an uncached read.
				other, _ := newPushTestSessionServer(t, h, "work")
				old := pushBridgeStatus
				t.Cleanup(func() { pushBridgeStatus = old })
				reads := 0
				pushBridgeStatus = func(string) (acpBridgeInfo, error) {
					reads++
					info := testQuestionStatus()
					if retry && reads == 1 {
						return info, nil
					}
					want := "push_registered"
					switch change {
					case "disable":
						request.Push.Events = pushTestEvents()
					case "other events only":
						request.Push.Events = pushTestEvents(pushEventFinished)
					case "unregister":
						request.Type, want = "push_unregister", "push_unregistered"
					case "ticket":
						request.Push.Ticket = "v1.k2.fresh"
					case "key":
						request.Push.PublicKey = newPushTestDevice(t, 10).record.PublicKey
					case "re-enrolled":
						if err := other.pushNotifier().unregister(device.id, device.record.HostRef); err != nil {
							t.Fatal("could not remove registration")
						}
						h.clock.Advance(time.Second)
					case "workspace moved":
						other, _ = newPushTestSessionServer(t, h, "elsewhere")
					case "wrong fork":
						info.InputSessionRef = acpPushSessionIDRef("a different fork")
						return info, nil
					case "wrong generation":
						info.OldestPendingInput++
						return info, nil
					case "preview off":
						request.Push.QuestionGrant = ""
					case "preview rotated":
						request.Push.QuestionGrant = strings.Repeat("d", 64)
					}
					if other.pushControlResponse(request).Type != want {
						t.Fatal("registration change failed")
					}
					return info, nil
				}
				result := h.notifier.deliver(job)
				got := h.endpoint.received()
				if retry {
					if reads != 2 || len(got) == 0 || got[0].Payload != job.questionPayload {
						t.Fatal("expected initial preview and a second bridge check")
					}
					got = got[1:]
				} else if reads != 1 {
					t.Fatal("bridge check was not exercised")
				}
				if change == "wrong fork" || change == "wrong generation" {
					if len(got) != 0 || result != pushResultRejected {
						t.Fatal("a different pending input inherited an earlier preview")
					}
				} else if change == "preview off" || change == "preview rotated" || change == "re-enrolled" {
					if result != pushResultSent || len(got) != 1 || got[0].Payload != job.payload {
						t.Fatal("expected only a generic alert after preview revocation")
					}
				} else if len(got) != 0 || result != pushResultFailed {
					t.Errorf("unexpected delivery after revocation (attempts %d, result %s)", len(got), result)
				}
			})
		}
	}
}

// A private question has no preview status lookup, but recording the bridge
// generation before queueing the job can also race with unregistration.
func TestQuestionGenericDeliveryRechecksAfterBridgeRecord(t *testing.T) {
	h := newPushTestHarness(t)
	device := newPushTestDevice(t, 9)
	h.register(t, device)
	other, _ := newPushTestSessionServer(t, h, "work")
	var changed bool
	pushRecordBridgeDelivered = func(_, deviceID, _ string, generation uint64) error {
		if generation == 0 {
			return nil // rollback
		}
		response := other.pushControlResponse(controlMessage{
			Type: "push_unregister",
			Push: &pushControlRequest{DeviceID: deviceID, HostRef: device.record.HostRef},
		})
		changed = response.Type == "push_unregistered"
		return nil
	}
	h.server.raisePushAttention("@7", pushNativeChat{BridgeID: pushTestBridgeID}, pushKindInput, 1, nil, 3)
	h.notifier.inflight.Wait()
	if !changed || len(h.endpoint.received()) != 0 {
		t.Fatal("generic question must respect unregistration during bridge I/O")
	}
}
