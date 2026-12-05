package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestHandoffDelegateTaskSchemaIncludesOptionalModel(t *testing.T) {
	for _, tool := range handoffMcpTools {
		if tool.Name != "delegate_task" {
			continue
		}
		required, ok := tool.InputSchema["required"].([]string)
		if !ok {
			t.Fatalf("delegate_task required = %#v", tool.InputSchema["required"])
		}
		if slices.Contains(required, "model") {
			t.Fatalf("delegate_task required = %v, model must be optional", required)
		}
		properties, ok := tool.InputSchema["properties"].(map[string]any)
		if !ok {
			t.Fatalf("delegate_task properties = %#v", tool.InputSchema["properties"])
		}
		modelProp, ok := properties["model"].(map[string]any)
		if !ok || modelProp["type"] != "string" {
			t.Fatalf("delegate_task model property = %#v", properties["model"])
		}
		return
	}
	t.Fatal("delegate_task tool not found")
}

func TestHandoffDelegateTaskValidatesModelArgument(t *testing.T) {
	rig := newHandoffTestRig(t, handoffTestConfig)
	tooLong := strings.Repeat("a", handoffMaxModelRunes+1)
	for _, tc := range []struct {
		name string
		args string
		want string
	}{
		{
			name: "too long",
			args: fmt.Sprintf(`{"agent":"codex","task":"x","summary":"s","model":%q}`, tooLong),
			want: "`model` is too long.",
		},
		{
			name: "newline rejected",
			args: `{"agent":"codex","task":"x","summary":"s","model":"gpt-5.4\nmalicious"}`,
			want: "`model` is not valid.",
		},
		{
			name: "nul rejected",
			args: `{"agent":"codex","task":"x","summary":"s","model":"gpt-5.4\u0000x"}`,
			want: "`model` is not valid.",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			text, isError := rig.call("delegate_task", tc.args)
			if !isError || text != tc.want {
				t.Fatalf("delegate_task = %q (error %v), want %q (error true)", text, isError, tc.want)
			}
		})
	}
}

func TestHandoffDelegateTaskConfigOptionModelV1(t *testing.T) {
	child := newHandoffTestAgent(t, "Reviewed with mini.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"reasoning","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"medium","name":"Medium"}]},` +
		`{"id":"llm_model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
		`{"value":"gpt-5.4","name":"GPT-5.4"},` +
		`{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}` +
		`]}]}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		return `{"configOptions":[{"id":"llm_model","category":"model","type":"select","currentValue":"gpt-5.4-mini"}]}`, ""
	}
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	// Select by display name; should resolve to gpt-5.4-mini and omit v2 "type".
	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review calc.py","summary":"Review","model":"GPT-5.4 Mini","wait_seconds":10}`)
	if isError || !strings.Contains(text, "Reviewed with mini.") {
		t.Fatalf("delegate_task = %q (error %v)", text, isError)
	}

	select {
	case raw := <-child.modelCalls:
		var msg struct {
			Method string         `json:"method"`
			Params map[string]any `json:"params"`
		}
		if err := json.Unmarshal([]byte(raw), &msg); err != nil {
			t.Fatal(err)
		}
		if msg.Method != "session/set_config_option" {
			t.Fatalf("method = %q, want session/set_config_option", msg.Method)
		}
		if msg.Params["sessionId"] != "child-1" || msg.Params["configId"] != "llm_model" || msg.Params["value"] != "gpt-5.4-mini" {
			t.Fatalf("params = %#v", msg.Params)
		}
		if _, hasType := msg.Params["type"]; hasType {
			t.Fatalf("v1 set_config_option should omit type, got %#v", msg.Params)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("expected session/set_config_option call")
	}

	// list_agents should now include the discovered models for codex.
	listed, isError := rig.call("list_agents", `{}`)
	if isError || !strings.Contains(listed, "- codex: Codex (models: gpt-5.4, gpt-5.4-mini (GPT-5.4 Mini))") {
		t.Fatalf("list_agents = %q (error %v)", listed, isError)
	}
}

func TestHandoffDelegateTaskSkipsSwitchWhenAlreadyOnModel(t *testing.T) {
	child := newHandoffTestAgent(t, "Done on default.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
		`{"value":"gpt-5.4","name":"GPT-5.4"},` +
		`{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}` +
		`]}]}`
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review calc.py","summary":"Review","model":"GPT-5.4","wait_seconds":10}`)
	if isError || !strings.Contains(text, "Done on default.") {
		t.Fatalf("delegate_task = %q (error %v)", text, isError)
	}
	select {
	case call := <-child.modelCalls:
		t.Fatalf("unexpected model switch call when already on model: %s", call)
	default:
	}
}

func TestHandoffDelegateTaskConfigOptionModelV2(t *testing.T) {
	child := newHandoffTestAgent(t, "V2 model worked.")
	child.initResult = `{"protocolVersion":2,"info":{"name":"codex-v2","version":"2.0"},"capabilities":{}}`
	// Uses v2 configId + groupId and omits category (falls back to configId == "model").
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"configId":"model","name":"Model","type":"select","currentValue":"openai/gpt-5.4","options":[` +
		`{"groupId":"openai","name":"OpenAI","options":[{"value":"openai/gpt-5.4","name":"GPT-5.4"}]},` +
		`{"groupId":"anthropic","name":"Anthropic","options":[{"value":"anthropic/claude-opus-4-6","name":"Claude Opus 4.6"}]}` +
		`]}]}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		return `{"configOptions":[]}`, ""
	}
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	// Normalized dot/dash match against provider-prefixed id suffix.
	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review calc.py","summary":"Review","model":"claude-opus-4.6","wait_seconds":10}`)
	if isError || !strings.Contains(text, "V2 model worked.") {
		t.Fatalf("delegate_task = %q (error %v)", text, isError)
	}

	select {
	case raw := <-child.modelCalls:
		var msg struct {
			Method string         `json:"method"`
			Params map[string]any `json:"params"`
		}
		if err := json.Unmarshal([]byte(raw), &msg); err != nil {
			t.Fatal(err)
		}
		if msg.Method != "session/set_config_option" {
			t.Fatalf("method = %q", msg.Method)
		}
		if msg.Params["type"] != "id" || msg.Params["configId"] != "model" || msg.Params["value"] != "anthropic/claude-opus-4-6" {
			t.Fatalf("v2 params = %#v", msg.Params)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("expected v2 session/set_config_option call")
	}
}

func TestHandoffDelegateTaskFailsWhenConfigOptionKeepsOldModel(t *testing.T) {
	child := newHandoffTestAgent(t, "Should not run.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
		`{"value":"gpt-5.4","name":"GPT-5.4"},` +
		`{"value":"gpt-5.4-pro","name":"GPT-5.4 Pro"}` +
		`]}]}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		return `{"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4"}]}`, ""
	}
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4-pro","wait_seconds":10}`)
	if !isError || !strings.Contains(text, `Codex did not switch to model "gpt-5.4-pro" (kept "gpt-5.4").`) {
		t.Fatalf("delegate_task = %q (error %v)", text, isError)
	}
	select {
	case prompt := <-child.prompts:
		t.Fatalf("prompt should not have been sent after model switch failed: %q", prompt)
	default:
	}
}

func TestHandoffDelegateTaskFailsWhenConfigOptionReplyOmitsCategory(t *testing.T) {
	child := newHandoffTestAgent(t, "Should not run.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"llm_model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
		`{"value":"gpt-5.4","name":"GPT-5.4"},` +
		`{"value":"gpt-5.4-pro","name":"GPT-5.4 Pro"}` +
		`]}]}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		// Reply identifies the option by id only (omits optional category).
		return `{"configOptions":[{"id":"llm_model","type":"select","currentValue":"gpt-5.4"}]}`, ""
	}
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4-pro","wait_seconds":10}`)
	if !isError || !strings.Contains(text, `Codex did not switch to model "gpt-5.4-pro" (kept "gpt-5.4").`) {
		t.Fatalf("delegate_task = %q (error %v)", text, isError)
	}
	select {
	case prompt := <-child.prompts:
		t.Fatalf("prompt should not have been sent after model switch failed: %q", prompt)
	default:
	}
}

func TestHandoffDelegateTaskFailsWhenLegacySetModelKeepsOldModel(t *testing.T) {
	legacySetup := `{"sessionId":"child-1","models":{"currentModelId":"claude-sonnet-4-6","availableModels":[` +
		`{"modelId":"claude-sonnet-4-6","name":"Claude Sonnet 4.6"},` +
		`{"modelId":"claude-opus-4-6","name":"Claude Opus 4.6"}` +
		`]}}`

	t.Run("current_model_update keeps old model", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not run.")
		child.newSessionResult = legacySetup
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"current_model_update","currentModelId":"claude-sonnet-4-6"}}}`)
			return `{}`, ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Review","summary":"Review","model":"claude-opus-4-6","wait_seconds":10}`)
		if !isError || !strings.Contains(text, `Codex did not switch to model "claude-opus-4-6" (kept "claude-sonnet-4-6").`) {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("prompt should not have been sent after legacy model switch kept old model: %q", prompt)
		default:
		}
	})

	t.Run("set_model response keeps old model", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not run.")
		child.newSessionResult = legacySetup
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			return `{"currentModelId":"claude-sonnet-4-6"}`, ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Review","summary":"Review","model":"claude-opus-4-6","wait_seconds":10}`)
		if !isError || !strings.Contains(text, `Codex did not switch to model "claude-opus-4-6" (kept "claude-sonnet-4-6").`) {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("prompt should not have been sent after legacy model switch kept old model: %q", prompt)
		default:
		}
	})

	t.Run("current_model_update confirms target model", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Opus answer.")
		child.newSessionResult = legacySetup
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"current_model_update","currentModelId":"claude-opus-4-6"}}}`)
			return `{}`, ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Review","summary":"Review","model":"claude-opus-4-6","wait_seconds":10}`)
		if isError || !strings.Contains(text, "Opus answer.") {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
	})
}

func TestHandoffDelegateTaskLegacySetModel(t *testing.T) {
	child := newHandoffTestAgent(t, "Legacy model worked.")
	child.newSessionResult = `{"sessionId":"child-1","models":{"currentModelId":"claude-sonnet-4-6","availableModels":[` +
		`{"modelId":"claude-sonnet-4-6","name":"Claude Sonnet 4.6"},` +
		`{"modelId":"claude-opus-4-6","name":"Claude Opus 4.6"}` +
		`]}}`
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"Claude Opus 4.6","wait_seconds":10}`)
	if isError || !strings.Contains(text, "Legacy model worked.") {
		t.Fatalf("delegate_task = %q (error %v)", text, isError)
	}

	select {
	case raw := <-child.modelCalls:
		var msg struct {
			Method string         `json:"method"`
			Params map[string]any `json:"params"`
		}
		if err := json.Unmarshal([]byte(raw), &msg); err != nil {
			t.Fatal(err)
		}
		if msg.Method != "session/set_model" || msg.Params["sessionId"] != "child-1" || msg.Params["modelId"] != "claude-opus-4-6" {
			t.Fatalf("legacy model call = %s", raw)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("expected session/set_model call")
	}
}

func TestHandoffDelegateTaskUnknownAndAmbiguousModel(t *testing.T) {
	child1 := newHandoffTestAgent(t, "Should not run.")
	child1.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"openai/gpt-5.4","options":[` +
		`{"value":"openai/gpt-5.4","name":"OpenAI GPT-5.4"},` +
		`{"value":"openrouter/gpt-5.4","name":"OpenRouter GPT-5.4"}` +
		`]}]}`
	child2 := newHandoffTestAgent(t, "Should not run.")
	child2.newSessionResult = child1.newSessionResult
	rig := newHandoffTestRig(t, handoffTestConfig, child1, child2)

	// Unknown model lists available models and does not prompt the child.
	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"nonexistent","wait_seconds":10}`)
	if !isError || !strings.Contains(text, `Codex does not have model "nonexistent". Available models:`) ||
		!strings.Contains(text, "openai/gpt-5.4") || !strings.Contains(text, "openrouter/gpt-5.4") {
		t.Fatalf("unknown model = %q (error %v)", text, isError)
	}
	select {
	case prompt := <-child1.prompts:
		t.Fatalf("child1 should not have received prompt: %q", prompt)
	default:
	}

	// Ambiguous suffix lists matching candidates and does not prompt the child.
	text, isError = rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4","wait_seconds":10}`)
	if !isError || !strings.Contains(text, `Model "gpt-5.4" matches more than one Codex model:`) ||
		!strings.Contains(text, "openai/gpt-5.4") || !strings.Contains(text, "openrouter/gpt-5.4") {
		t.Fatalf("ambiguous model = %q (error %v)", text, isError)
	}
	select {
	case prompt := <-child2.prompts:
		t.Fatalf("child2 should not have received prompt: %q", prompt)
	default:
	}
}

func TestHandoffDelegateTaskUnsupportedModelSelection(t *testing.T) {
	v1Child := newHandoffTestAgent(t, "Should not run.")
	v1Child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		return "", `{"code":-32601,"message":"method not found"}`
	}
	v2Child := newHandoffTestAgent(t, "Should not run.")
	v2Child.initResult = `{"protocolVersion":2,"info":{"name":"v2","version":"2.0"},"capabilities":{}}`
	rig := newHandoffTestRig(t, handoffTestConfig, v1Child, v2Child)

	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4","wait_seconds":10}`)
	if !isError || !strings.Contains(text, "Codex does not support selecting a model.") {
		t.Fatalf("v1 unsupported = %q (error %v)", text, isError)
	}

	text, isError = rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4","wait_seconds":10}`)
	if !isError || !strings.Contains(text, "Codex does not support selecting a model.") {
		t.Fatalf("v2 unsupported = %q (error %v)", text, isError)
	}
	select {
	case call := <-v2Child.modelCalls:
		t.Fatalf("v2 child with no model configOption should not receive legacy set_model: %s", call)
	default:
	}
}

func TestHandoffDelegateTaskAsyncMentionsRequestedModel(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[{"value":"gpt-5.4","name":"GPT-5.4"}]}]}`
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4"}`)
	if isError || !strings.HasPrefix(text, "Started task t1 with Codex (model gpt-5.4).") {
		t.Fatalf("async delegate_task = %q (error %v)", text, isError)
	}
	if got := handoffTaskResult.FindStringSubmatch(text); got == nil || got[1] != "t1" {
		t.Fatalf("handoffTaskResult did not match %q", text)
	}
	child.turns <- handoffTestTurn{message: "Done."}
}

func TestHandoffDelegateTaskReplyBeforeNotificationOrdering(t *testing.T) {
	t.Run("set_config_option reply before config_option_update", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not run.")
		child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
			`{"id":"llm_model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
			`{"value":"gpt-5.4","name":"GPT-5.4"},` +
			`{"value":"gpt-5.4-pro","name":"GPT-5.4 Pro"}` +
			`]}]}`
		child.afterModelReply = func(method string) {
			go func() {
				time.Sleep(5 * time.Millisecond)
				child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"config_option_update","configOptions":[{"id":"llm_model","type":"select","currentValue":"gpt-5.4"}]}}}`)
			}()
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4-pro","wait_seconds":10}`)
		if !isError || !strings.Contains(text, `Codex did not switch to model "gpt-5.4-pro" (kept "gpt-5.4").`) {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("prompt should not have been sent: %q", prompt)
		default:
		}
	})

	t.Run("set_model reply before current_model_update", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not run.")
		child.newSessionResult = `{"sessionId":"child-1","models":{"currentModelId":"claude-sonnet-4-6","availableModels":[` +
			`{"modelId":"claude-sonnet-4-6","name":"Claude Sonnet 4.6"},` +
			`{"modelId":"claude-opus-4-6","name":"Claude Opus 4.6"}` +
			`]}}`
		child.afterModelReply = func(method string) {
			go func() {
				time.Sleep(5 * time.Millisecond)
				child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"current_model_update","currentModelId":"claude-sonnet-4-6"}}}`)
			}()
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Review","summary":"Review","model":"claude-opus-4-6","wait_seconds":10}`)
		if !isError || !strings.Contains(text, `Codex did not switch to model "claude-opus-4-6" (kept "claude-sonnet-4-6").`) {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("prompt should not have been sent: %q", prompt)
		default:
		}
	})
}

func TestHandoffStopCancelsBlockedModelSwitch(t *testing.T) {
	unblock := make(chan struct{})
	t.Cleanup(func() { close(unblock) })

	child := newHandoffTestAgent(t, "Should not run.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
		`{"value":"gpt-5.4","name":"GPT-5.4"},` +
		`{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}` +
		`]}]}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		<-unblock
		return `{}`, ""
	}
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4-mini"}`)
	if isError {
		t.Fatalf("delegate_task = %q", text)
	}
	select {
	case <-child.modelCalls:
	case <-time.After(2 * time.Second):
		t.Fatal("expected blocked session/set_config_option request")
	}

	cancelText, cancelErr := rig.call("task_cancel", `{"task_id":"t1"}`)
	if cancelErr {
		t.Fatalf("task_cancel = %q", cancelText)
	}

	// Task must settle promptly as stopped rather than waiting for handoffSetupTimeout.
	statusText, statusErr := rig.call("task_status", `{"task_id":"t1","wait_seconds":5}`)
	if statusErr || !strings.Contains(statusText, "was stopped") {
		t.Fatalf("task_status = %q (error %v), want stopped", statusText, statusErr)
	}
	select {
	case prompt := <-child.prompts:
		t.Fatalf("prompt should not have been sent after cancel: %q", prompt)
	default:
	}
}

func TestFormatHandoffModelListTruncates(t *testing.T) {
	models := []handoffModelOption{
		{id: "m1", name: "Model 1"},
		{id: "m2", name: "m2"},
		{id: "m3", name: "Model 3", groupName: "Provider"},
	}
	got := formatHandoffModelList(models, 2)
	want := "m1 (Model 1), m2, ... (+1 more)"
	if got != want {
		t.Fatalf("formatHandoffModelList = %q, want %q", got, want)
	}
	gotAll := formatHandoffModelList(models, 10)
	wantAll := "m1 (Model 1), m2, m3 (Provider · Model 3)"
	if gotAll != wantAll {
		t.Fatalf("formatHandoffModelList all = %q, want %q", gotAll, wantAll)
	}
}
