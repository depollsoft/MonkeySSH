package main

import (
	"crypto/ecdh"
	"encoding/json"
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
		Payload string `json:"questionFixture"`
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

func TestQuestionPreviewRejectsSensitiveOrUnsupportedForms(t *testing.T) {
	const valid = `{"sessionId":"s","mode":"form","message":"Which color should I use?","requestedSchema":{"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"]}}`
	for _, change := range [][2]string{
		{"Which color should I use?", "What is your password?"},
		{"Which color should I use?", "Run a command?"},
		{"Which color should I use?", "Can I update the project?"},
		{"Which color should I use?", "Which /path?"},
		{"Which color should I use?", strings.Repeat("Which ", 40) + "theme?"},
		{"answer", "password"},
		{`"type":"string"`, `"type":"string","format":"password"`},
		{`"type":"object"`, `"type":"object","oneOf":[]`},
		{`"sessionId":"s"`, `"requestId":1`},
	} {
		if previewableQuestion(json.RawMessage(strings.ReplaceAll(valid, change[0], change[1]))) != "" {
			t.Fatal("unsafe question released")
		}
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
	pushBridgeStatus = func(id string) (acpBridgeInfo, error) { return acpBridgeInfo{PendingInput: 1, InputSequence: 3}, nil }
	job := pushJob{deviceID: record.DeviceID, ticket: record.Ticket, hostRef: record.HostRef, session: "work", kind: pushKindInput,
		payload: "private-ciphertext", questionPayload: "question-ciphertext", questionKey: record.PublicKey, questionGrant: grant, questionSequence: 3}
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
	for _, change := range []string{"disable", "other events only", "unregister", "ticket", "key", "preview off", "preview rotated"} {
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
				job := pushJob{
					deviceID: device.id, session: "work", hostRef: device.record.HostRef, ticket: device.record.Ticket,
					kind: pushKindInput, payload: "generic", questionPayload: "sealed", questionKey: device.record.PublicKey,
					questionGrant: request.Push.QuestionGrant, questionSequence: 3,
				}

				// Use an independent store. The sending notifier's cache must
				// not observe the change without an uncached read.
				other, _ := newPushTestSessionServer(t, h, "work")
				old := pushBridgeStatus
				t.Cleanup(func() { pushBridgeStatus = old })
				reads := 0
				pushBridgeStatus = func(string) (acpBridgeInfo, error) {
					reads++
					info := acpBridgeInfo{PendingInput: 1, InputSequence: job.questionSequence}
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
				if change == "preview off" || change == "preview rotated" {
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
