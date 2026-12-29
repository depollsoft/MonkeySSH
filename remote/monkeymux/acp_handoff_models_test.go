package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestHandoffDelegateTaskSchemaIncludesOptionalModel(t *testing.T) {
	byName := map[string]handoffMcpTool{}
	for _, tool := range handoffMcpTools {
		byName[tool.Name] = tool
	}
	checkOptional := func(toolName string, wantTypes map[string]string) {
		tool, ok := byName[toolName]
		if !ok {
			t.Fatalf("%s tool not found", toolName)
		}
		required, ok := tool.InputSchema["required"].([]string)
		if !ok {
			t.Fatalf("%s required = %#v", toolName, tool.InputSchema["required"])
		}
		properties, ok := tool.InputSchema["properties"].(map[string]any)
		if !ok {
			t.Fatalf("%s properties = %#v", toolName, tool.InputSchema["properties"])
		}
		for field, wantType := range wantTypes {
			if slices.Contains(required, field) {
				t.Fatalf("%s required = %v, %q must be optional", toolName, required, field)
			}
			prop, ok := properties[field].(map[string]any)
			if !ok || prop["type"] != wantType {
				t.Fatalf("%s property %q = %#v, want type %q", toolName, field, properties[field], wantType)
			}
		}
	}
	checkOptional("delegate_task", map[string]string{
		"model":           "string",
		"thought_level":   "string",
		"mode":            "string",
		"cwd":             "string",
		"auto_approve":    "boolean",
		"config_options":  "object",
		"timeout_seconds": "integer",
	})
	checkOptional("task_send", map[string]string{
		"model":           "string",
		"thought_level":   "string",
		"mode":            "string",
		"config_options":  "object",
		"timeout_seconds": "integer",
	})
	checkOptional("list_agents", map[string]string{
		"agent": "string",
		"probe": "boolean",
	})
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

func TestHandoffDelegateTaskThoughtLevelUsesRefreshedOptionsAfterModelSwitch(t *testing.T) {
	child := newHandoffTestAgent(t, "Mini low done.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
		`{"value":"gpt-5.4","name":"GPT-5.4"},` +
		`{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}` +
		`]},` +
		`{"id":"reasoning","category":"thought_level","type":"select","currentValue":"medium","options":[` +
		`{"value":"medium","name":"Medium"},` +
		`{"value":"high","name":"High"}` +
		`]}]}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		var p struct {
			ConfigID string `json:"configId"`
			Value    string `json:"value"`
		}
		_ = json.Unmarshal(params, &p)
		if p.ConfigID == "model" && p.Value == "gpt-5.4-mini" {
			// Switching to mini changes available thought levels to low/medium.
			return `{"configOptions":[` +
				`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4-mini","options":[{"value":"gpt-5.4","name":"GPT-5.4"},{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}]},` +
				`{"id":"reasoning","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"}]}` +
				`]}`, ""
		}
		return `{"configOptions":[{"id":"reasoning","category":"thought_level","type":"select","currentValue":"low"}]}`, ""
	}
	child2 := newHandoffTestAgent(t, "Should not run.")
	child2.newSessionResult = child.newSessionResult
	child2.onModelRequest = child.onModelRequest
	rig := newHandoffTestRig(t, handoffTestConfig, child, child2)

	// Valid on the refreshed model: model switches first, then thought_level switches to "low".
	text, isError := rig.call("delegate_task",
		`{"agent":"codex","task":"Check","summary":"Check","model":"gpt-5.4-mini","thought_level":"Low","wait_seconds":10}`)
	if isError || !strings.Contains(text, "Mini low done.") {
		t.Fatalf("delegate_task = %q (error %v)", text, isError)
	}
	firstCall := <-child.modelCalls
	secondCall := <-child.modelCalls
	if !strings.Contains(firstCall, `"configId":"model"`) || !strings.Contains(secondCall, `"configId":"reasoning"`) || !strings.Contains(secondCall, `"value":"low"`) {
		t.Fatalf("calls = %s ; %s", firstCall, secondCall)
	}

	// "high" was available on gpt-5.4 but removed after switching to gpt-5.4-mini.
	text, isError = rig.call("delegate_task",
		`{"agent":"codex","task":"Check","summary":"Check","model":"gpt-5.4-mini","thought_level":"high","wait_seconds":10}`)
	if !isError || !strings.Contains(text, `Codex does not have thought_level "high". Available thought levels: low, medium.`) {
		t.Fatalf("stale thought_level = %q (error %v)", text, isError)
	}
	select {
	case prompt := <-child2.prompts:
		t.Fatalf("prompt should not have been sent: %q", prompt)
	default:
	}
}

func TestHandoffDelegateTaskModeConfigAndLegacy(t *testing.T) {
	t.Run("configOptions mode v2", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Plan ready.")
		child.initResult = `{"protocolVersion":2,"info":{"name":"codex-v2","version":"2.0"},"capabilities":{}}`
		child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
			`{"configId":"mode","category":"mode","type":"select","currentValue":"code","options":[` +
			`{"value":"code","name":"Code"},` +
			`{"value":"plan","name":"Plan Mode"}` +
			`]}]}`
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Plan refactor","summary":"Plan","mode":"Plan Mode","wait_seconds":10}`)
		if isError || !strings.Contains(text, "Plan ready.") {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
		raw := <-child.modelCalls
		if !strings.Contains(raw, `"method":"session/set_config_option"`) ||
			!strings.Contains(raw, `"type":"id"`) ||
			!strings.Contains(raw, `"value":"plan"`) {
			t.Fatalf("mode call = %s", raw)
		}
	})

	t.Run("legacy set_mode succeeds", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Legacy plan.")
		child.newSessionResult = `{"sessionId":"child-1","modes":{"currentModeId":"code","availableModes":[` +
			`{"id":"code","name":"Code"},` +
			`{"id":"plan","name":"Plan"}` +
			`]}}`
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Plan","summary":"Plan","mode":"Plan","wait_seconds":10}`)
		if isError || !strings.Contains(text, "Legacy plan.") {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
		raw := <-child.modelCalls
		if !strings.Contains(raw, `"method":"session/set_mode"`) || !strings.Contains(raw, `"modeId":"plan"`) {
			t.Fatalf("legacy mode call = %s", raw)
		}
	})

	t.Run("legacy set_mode rejected when current_mode_update keeps old mode", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not run.")
		child.newSessionResult = `{"sessionId":"child-1","modes":{"currentModeId":"code","availableModes":[` +
			`{"id":"code","name":"Code"},` +
			`{"id":"plan","name":"Plan"}` +
			`]}}`
		child.afterModelReply = func(method string) {
			go func() {
				time.Sleep(5 * time.Millisecond)
				child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"current_mode_update","currentModeId":"code"}}}`)
			}()
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isError := rig.call("delegate_task",
			`{"agent":"codex","task":"Plan","summary":"Plan","mode":"plan","wait_seconds":10}`)
		if !isError || !strings.Contains(text, `Codex did not switch to mode "plan" (kept "code").`) {
			t.Fatalf("delegate_task = %q (error %v)", text, isError)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("prompt should not have been sent: %q", prompt)
		default:
		}
	})
}

func TestHandoffDelegateTaskCwdOverride(t *testing.T) {
	baseDir := t.TempDir()
	subDir := filepath.Join(baseDir, "subpkg")
	if err := os.MkdirAll(subDir, 0o755); err != nil {
		t.Fatal(err)
	}
	filePath := filepath.Join(baseDir, "notadir.txt")
	if err := os.WriteFile(filePath, []byte("hi"), 0o600); err != nil {
		t.Fatal(err)
	}

	var launchedCwds []string
	child1 := newHandoffTestAgent(t, "Abs ok.")
	child2 := newHandoffTestAgent(t, "Rel ok.")
	children := []*handoffTestAgent{child1, child2}
	next := 0

	parent, lines, sockPath := newMcpUiTestBridge(t)
	parent.cwd = baseDir
	parent.handoffLauncher = func(ctx context.Context, _ *acpBridge, agent handoffAgent, cwd string, autoApprove bool) (*acpBridge, error) {
		launchedCwds = append(launchedCwds, cwd)
		c := children[next]
		next++
		return c.bridge, nil
	}
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	baseJSON, _ := json.Marshal(baseDir)
	writeMcpUiClientInput(t, conn, fmt.Sprintf(
		`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":%s,"mcpServers":[%s]}}`,
		baseJSON, handoffMarker(handoffTestScope)))
	_ = waitProviderLine(t, lines, 2*time.Second)
	parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"parent-1"}}`), "", nil)
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","method":"monkeyssh/handoff/configure","params":`+handoffTestConfig+`}`)
	sendMcp, readMcp := handoffTestServer(t, sockPath, handoffTestScope)

	call := func(args string) (string, bool) {
		sendMcp(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delegate_task","arguments":` + args + `}}`)
		return handoffToolText(t, readMcp())
	}

	// Missing directory rejected before launch.
	missingJSON, _ := json.Marshal(filepath.Join(baseDir, "nope"))
	if text, isErr := call(fmt.Sprintf(`{"agent":"codex","task":"x","summary":"s","cwd":%s}`, missingJSON)); !isErr || !strings.Contains(text, "does not exist") {
		t.Fatalf("missing cwd = %q (err %v)", text, isErr)
	}
	// File path rejected before launch.
	fileJSON, _ := json.Marshal(filePath)
	if text, isErr := call(fmt.Sprintf(`{"agent":"codex","task":"x","summary":"s","cwd":%s}`, fileJSON)); !isErr || !strings.Contains(text, "not a directory") {
		t.Fatalf("file cwd = %q (err %v)", text, isErr)
	}

	// Absolute cwd works.
	subJSON, _ := json.Marshal(subDir)
	if text, isErr := call(fmt.Sprintf(`{"agent":"codex","task":"x","summary":"s","cwd":%s,"wait_seconds":10}`, subJSON)); isErr || !strings.Contains(text, "Abs ok.") {
		t.Fatalf("abs cwd = %q (err %v)", text, isErr)
	}
	// Relative cwd resolves against parent scope.cwd.
	if text, isErr := call(`{"agent":"codex","task":"x","summary":"s","cwd":"subpkg","wait_seconds":10}`); isErr || !strings.Contains(text, "Rel ok.") {
		t.Fatalf("rel cwd = %q (err %v)", text, isErr)
	}
	if len(launchedCwds) != 2 || launchedCwds[0] != subDir || launchedCwds[1] != subDir {
		t.Fatalf("launchedCwds = %#v, want [%q, %q]", launchedCwds, subDir, subDir)
	}

	// Verify the subagent announcement published the overridden cwd so clients
	// validate workspace paths against the child's actual directory.
	shown := handoffShownSession(parent.id, "t1")
	wantCwdField := `"cwd":` + string(subJSON)
	deadline := time.Now().Add(2 * time.Second)
	sawCwd := false
	for time.Now().Before(deadline) && !sawCwd {
		_ = conn.SetReadDeadline(deadline)
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("read frame: %v", err)
		}
		data := string(frame.Data)
		if strings.Contains(data, `"sessionUpdate":"subagent_update"`) &&
			strings.Contains(data, shown) &&
			strings.Contains(data, wantCwdField) {
			sawCwd = true
		}
	}
	if !sawCwd {
		t.Fatalf("expected subagent_update for %s to include %s", shown, wantCwdField)
	}
	// Reattaching clients must also receive the overridden cwd in the primed snapshot.
	conn2, reader2, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	defer conn2.Close()
	deadline = time.Now().Add(2 * time.Second)
	sawPrimedCwd := false
	for time.Now().Before(deadline) && !sawPrimedCwd {
		_ = conn2.SetReadDeadline(deadline)
		frame, err := readAcpWireFrame(reader2)
		if err != nil {
			t.Fatalf("read reattach frame: %v", err)
		}
		data := string(frame.Data)
		if strings.Contains(data, `"sessionUpdate":"subagent_update"`) &&
			strings.Contains(data, shown) &&
			strings.Contains(data, wantCwdField) {
			sawPrimedCwd = true
		}
	}
	if !sawPrimedCwd {
		t.Fatalf("expected reattach subagent_update for %s to include %s", shown, wantCwdField)
	}
}

func TestHandoffDelegateTaskAutoApproveDowngradeOnly(t *testing.T) {
	t.Run("cannot escalate when parent requires approval", func(t *testing.T) {
		rig := newHandoffTestRig(t, handoffTestConfig)
		text, isErr := rig.call("delegate_task",
			`{"agent":"codex","task":"x","summary":"s","auto_approve":true}`)
		if !isErr || !strings.Contains(text, "Cannot enable `auto_approve`") {
			t.Fatalf("escalate = %q (err %v)", text, isErr)
		}
	})

	t.Run("downgrade uses safeCommand and disables autoApprove", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Careful done.")
		var gotCommand string
		var gotAutoApprove bool
		parent, lines, sockPath := newMcpUiTestBridge(t)
		parent.handoffLauncher = func(ctx context.Context, _ *acpBridge, agent handoffAgent, cwd string, autoApprove bool) (*acpBridge, error) {
			gotCommand = agent.Command
			gotAutoApprove = autoApprove
			child.bridge.hostAutoApprove = autoApprove
			return child.bridge, nil
		}
		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
		writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
		_ = waitProviderLine(t, lines, 2*time.Second)
		parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"parent-1"}}`), "", nil)
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","method":"monkeyssh/handoff/configure","params":{"enabled":true,"autoApprove":true,"initialize":{"protocolVersion":1},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex --yolo --acp","safeCommand":"codex --acp"}]}}`)
		sendMcp, readMcp := handoffTestServer(t, sockPath, handoffTestScope)

		sendMcp(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"Review","summary":"Review","auto_approve":false,"wait_seconds":10}}}`)
		text, isErr := handoffToolText(t, readMcp())
		if isErr || !strings.Contains(text, "Careful done.") {
			t.Fatalf("downgraded task = %q (err %v)", text, isErr)
		}
		if gotAutoApprove {
			t.Fatal("expected autoApprove=false when task passed auto_approve:false")
		}
		if gotCommand != "codex --acp" {
			t.Fatalf("command = %q, want safeCommand %q", gotCommand, "codex --acp")
		}
	})
}

func TestHandoffDelegateTaskGenericConfigOptionsAndValidation(t *testing.T) {
	child1 := newHandoffTestAgent(t, "Fast on.")
	child1.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"fast","name":"Fast Mode","type":"boolean","currentValue":false},` +
		`{"id":"sandbox","name":"Sandbox","type":"select","currentValue":"read-only","options":[{"value":"read-only","name":"Read Only"},{"value":"workspace-write","name":"Workspace Write"}]}` +
		`]}`
	child1.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		var p struct {
			ConfigID string          `json:"configId"`
			Type     string          `json:"type"`
			Value    json.RawMessage `json:"value"`
		}
		_ = json.Unmarshal(params, &p)
		if p.ConfigID == "fast" {
			return `{"configOptions":[{"id":"fast","name":"Fast Mode","type":"boolean","currentValue":true},{"id":"sandbox","name":"Sandbox","type":"select","currentValue":"read-only","options":[{"value":"read-only","name":"Read Only"},{"value":"workspace-write","name":"Workspace Write"}]}]}`, ""
		}
		return `{"configOptions":[{"id":"fast","name":"Fast Mode","type":"boolean","currentValue":true},{"id":"sandbox","name":"Sandbox","type":"select","currentValue":"workspace-write","options":[{"value":"read-only","name":"Read Only"},{"value":"workspace-write","name":"Workspace Write"}]}]}`, ""
	}
	child2 := newHandoffTestAgent(t, "Should not run.")
	child2.newSessionResult = child1.newSessionResult
	child2.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		// Silently keeps fast=false.
		return `{"configOptions":[{"id":"fast","type":"boolean","currentValue":false}]}`, ""
	}
	child3 := newHandoffTestAgent(t, "Should not run.")
	child3.newSessionResult = child1.newSessionResult
	rig := newHandoffTestRig(t, handoffTestConfig, child1, child2, child3)

	// Invalid value types (number, null) rejected at argument validation.
	for _, args := range []string{
		`{"agent":"codex","task":"x","summary":"s","config_options":{"fast":42}}`,
		`{"agent":"codex","task":"x","summary":"s","config_options":{"fast":null}}`,
	} {
		if text, isErr := rig.call("delegate_task", args); !isErr || !strings.Contains(text, "non-empty strings or booleans") {
			t.Fatalf("invalid config_option %s = %q (err %v)", args, text, isErr)
		}
	}

	// Valid boolean + select config_options.
	text, isErr := rig.call("delegate_task",
		`{"agent":"codex","task":"x","summary":"s","config_options":{"Fast Mode":true,"sandbox":"Workspace Write"},"wait_seconds":10}`)
	if isErr || !strings.Contains(text, "Fast on.") {
		t.Fatalf("valid config_options = %q (err %v)", text, isErr)
	}
	call1 := <-child1.modelCalls
	call2 := <-child1.modelCalls
	if !strings.Contains(call1, `"configId":"fast"`) || !strings.Contains(call1, `"type":"boolean"`) || !strings.Contains(call1, `"value":true`) {
		t.Fatalf("call1 = %s", call1)
	}
	if !strings.Contains(call2, `"configId":"sandbox"`) || !strings.Contains(call2, `"value":"workspace-write"`) {
		t.Fatalf("call2 = %s", call2)
	}

	// Silently ignored boolean switch is caught.
	text, isErr = rig.call("delegate_task",
		`{"agent":"codex","task":"x","summary":"s","config_options":{"fast":true},"wait_seconds":10}`)
	if !isErr || !strings.Contains(text, `Codex did not set config option "fast" to true (kept false).`) {
		t.Fatalf("ignored bool = %q (err %v)", text, isErr)
	}

	// Unknown option lists available config options.
	text, isErr = rig.call("delegate_task",
		`{"agent":"codex","task":"x","summary":"s","config_options":{"unknown_opt":"foo"},"wait_seconds":10}`)
	if !isErr || !strings.Contains(text, `Codex does not have config option "unknown_opt". Available config options:`) || !strings.Contains(text, "fast") {
		t.Fatalf("unknown config_option = %q (err %v)", text, isErr)
	}
}

func TestHandoffTaskSendSwitchesOptionsAndKeepsSessionOnError(t *testing.T) {
	child := newHandoffTestAgent(t, "Turn done.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[{"value":"gpt-5.4","name":"GPT-5.4"},{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}]},` +
		`{"id":"mode","category":"mode","type":"select","currentValue":"plan","options":[{"value":"plan","name":"Plan"},{"value":"code","name":"Code"}]}` +
		`]}`
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isErr := rig.call("delegate_task",
		`{"agent":"codex","task":"Draft a plan","summary":"Plan","wait_seconds":10}`)
	if isErr || !strings.Contains(text, "Turn done.") {
		t.Fatalf("turn 1 = %q (err %v)", text, isErr)
	}

	// Invalid mode on task_send fails turn 2 without prompting and keeps the session open.
	text, isErr = rig.call("task_send",
		`{"task_id":"t1","message":"Now implement","mode":"nonexistent","wait_seconds":10}`)
	if !isErr || !strings.Contains(text, `Codex does not have mode "nonexistent".`) {
		t.Fatalf("invalid task_send = %q (err %v)", text, isErr)
	}

	// Retry task_send with valid mode + model succeeds on the same open session.
	text, isErr = rig.call("task_send",
		`{"task_id":"t1","message":"Now implement","model":"gpt-5.4-mini","mode":"Code","wait_seconds":10}`)
	if isErr || !strings.Contains(text, "Turn done.") {
		t.Fatalf("valid task_send = %q (err %v)", text, isErr)
	}
	call1 := <-child.modelCalls
	call2 := <-child.modelCalls
	if !strings.Contains(call1, `"configId":"model"`) || !strings.Contains(call1, `"value":"gpt-5.4-mini"`) {
		t.Fatalf("task_send call1 = %s", call1)
	}
	if !strings.Contains(call2, `"configId":"mode"`) || !strings.Contains(call2, `"value":"code"`) {
		t.Fatalf("task_send call2 = %s", call2)
	}

	// The next task starts with the agent's own defaults, not this task's.
	text, isErr = rig.call("list_agents", `{"agent":"codex"}`)
	if isErr || !strings.Contains(text, "gpt-5.4 [default]") || !strings.Contains(text, "plan [default]") {
		t.Fatalf("list_agents = %q (err %v)", text, isErr)
	}
}

func TestHandoffTaskSendSwitchesBackAModeTheAgentChanged(t *testing.T) {
	child := newHandoffTestAgent(t, "Turn done.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"mode","category":"mode","type":"select","currentValue":"plan","options":[{"value":"plan","name":"Plan"},{"value":"code","name":"Code"}]}` +
		`]}`
	rig := newHandoffTestRig(t, handoffTestConfig, child)
	if text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Draft a plan","wait_seconds":10}`); isErr {
		t.Fatal(text)
	}
	child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"current_mode_update","currentModeId":"code"}}}`)
	if text, isErr := rig.call("task_send", `{"task_id":"t1","message":"Plan again","mode":"plan","wait_seconds":10}`); isErr {
		t.Fatal(text)
	}
	select {
	case call := <-child.modelCalls:
		if !strings.Contains(call, `"configId":"mode"`) || !strings.Contains(call, `"value":"plan"`) {
			t.Fatalf("mode call = %s", call)
		}
	default:
		t.Fatal("the agent was left in the mode it had changed to")
	}
}

func TestHandoffListAgentsLiveProbe(t *testing.T) {
	t.Run("probe discovers live options with safeCommand and autoApprove=false", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should never be prompted.")
		child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
			`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[{"value":"gpt-5.4","name":"GPT-5.4"},{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}]},` +
			`{"id":"reasoning","category":"thought_level","type":"select","currentValue":"medium","options":[{"value":"low","name":"Low"},{"value":"medium","name":"Medium"}]},` +
			`{"id":"mode","category":"mode","type":"select","currentValue":"code","options":[{"value":"code","name":"Code"},{"value":"plan","name":"Plan"}]},` +
			`{"id":"fast","type":"boolean","currentValue":false}` +
			`]}`
		launches := 0
		var probeCmd string
		var probeAutoApprove bool
		parent, lines, sockPath := newMcpUiTestBridge(t)
		parent.handoffLauncher = func(ctx context.Context, _ *acpBridge, agent handoffAgent, cwd string, autoApprove bool) (*acpBridge, error) {
			launches++
			probeCmd = agent.Command
			probeAutoApprove = autoApprove
			return child.bridge, nil
		}
		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
		writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
		_ = waitProviderLine(t, lines, 2*time.Second)
		parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"parent-1"}}`), "", nil)
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","method":"monkeyssh/handoff/configure","params":{"enabled":true,"autoApprove":true,"initialize":{"protocolVersion":1},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex --yolo --acp","safeCommand":"codex --acp"}]}}`)
		sendMcp, readMcp := handoffTestServer(t, sockPath, handoffTestScope)

		sendMcp(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_agents","arguments":{"agent":"codex","probe":true}}}`)
		detail, isErr := handoffToolText(t, readMcp())
		if isErr {
			t.Fatalf("probe error = %q", detail)
		}
		for _, want := range []string{
			"models: gpt-5.4 [default], gpt-5.4-mini (GPT-5.4 Mini)",
			"thought_level: low, medium [default]",
			"mode: code [default], plan",
			"config_options: fast (boolean, default: false)",
		} {
			if !strings.Contains(detail, want) {
				t.Fatalf("probe detail missing %q:\n%s", want, detail)
			}
		}
		if probeAutoApprove || probeCmd != "codex --acp" {
			t.Fatalf("probe launched with autoApprove=%v cmd=%q, want false and safeCommand", probeAutoApprove, probeCmd)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("probe must not prompt child: %q", prompt)
		default:
		}
		// Second probe reuses cached in-memory options without launching again.
		sendMcp(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_agents","arguments":{"agent":"codex","probe":true}}}`)
		_, isErr = handoffToolText(t, readMcp())
		if isErr || launches != 1 {
			t.Fatalf("expected cached probe reuse (launches=%d, err=%v)", launches, isErr)
		}
	})
}

func TestHandoffIgnoresCrossSessionModelUpdate(t *testing.T) {
	child := newHandoffTestAgent(t, "Opus answer.")
	child.newSessionResult = `{"sessionId":"child-1","models":{"currentModelId":"claude-sonnet-4-6","availableModels":[` +
		`{"modelId":"claude-sonnet-4-6","name":"Claude Sonnet 4.6"},` +
		`{"modelId":"claude-opus-4-6","name":"Claude Opus 4.6"}` +
		`]}}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		// Unrelated subagent session reports the old model; must be ignored.
		child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"subagent-99","update":{"sessionUpdate":"current_model_update","currentModelId":"claude-sonnet-4-6"}}}`)
		return `{}`, ""
	}
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isErr := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"claude-opus-4-6","wait_seconds":10}`)
	if isErr || !strings.Contains(text, "Opus answer.") {
		t.Fatalf("cross-session update should not fail switch: %q (err %v)", text, isErr)
	}
}

func TestHandoffTurnTimeoutSeconds(t *testing.T) {
	savedUnit := handoffTimeoutUnit
	savedGrace := handoffTimeoutGrace
	handoffTimeoutUnit = 30 * time.Millisecond
	handoffTimeoutGrace = 40 * time.Millisecond
	t.Cleanup(func() {
		handoffTimeoutUnit = savedUnit
		handoffTimeoutGrace = savedGrace
	})

	t.Run("validation rejects out-of-range or non-integer values", func(t *testing.T) {
		rig := newHandoffTestRig(t, handoffTestConfig)
		for _, val := range []string{"0", "-5", "3601", "1.5"} {
			text, isErr := rig.call("delegate_task",
				fmt.Sprintf(`{"agent":"codex","task":"x","summary":"s","timeout_seconds":%s}`, val))
			if !isErr || !strings.Contains(text, "`timeout_seconds` must be an integer between 1 and 3600.") {
				t.Fatalf("timeout_seconds=%s => %q (err %v)", val, text, isErr)
			}
		}
	})

	t.Run("cancels slow prompt gracefully and reports timeout with partial output", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		done := make(chan struct {
			text  string
			isErr bool
		}, 1)
		go func() {
			text, isErr := rig.call("delegate_task",
				`{"agent":"codex","task":"Slow work","summary":"Slow","timeout_seconds":2,"wait_seconds":10}`)
			done <- struct {
				text  string
				isErr bool
			}{text, isErr}
		}()

		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{raw: `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Partial thoughts"}}}}`}

		select {
		case session := <-child.cancels:
			if session != "child-1" {
				t.Fatalf("cancelled session = %q, want child-1", session)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("expected session/cancel on timeout")
		}

		res := <-done
		if !res.isErr || !strings.Contains(res.text, "It timed out after 2s.") || !strings.Contains(res.text, "Partial thoughts") {
			t.Fatalf("timeout result = %q (err %v)", res.text, res.isErr)
		}
		// Child honored cancel cleanly, so it stays alive for a follow-up turn.
		if !child.bridge.hostRunning() {
			t.Fatal("expected responsive child to remain alive after graceful cancel")
		}
	})

	t.Run("stops wedged child when session/cancel is ignored", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		child.ignoreCancel = true
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isErr := rig.call("delegate_task",
			`{"agent":"codex","task":"Wedged work","summary":"Wedged","timeout_seconds":1,"wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "It timed out after 1s.") {
			t.Fatalf("wedged timeout = %q (err %v)", text, isErr)
		}
		if child.bridge.hostRunning() {
			t.Fatal("expected wedged child bridge to be stopped after grace timeout")
		}
	})

	t.Run("timeout interrupts blocked model switch during setup", func(t *testing.T) {
		unblock := make(chan struct{})
		t.Cleanup(func() { close(unblock) })

		child := newHandoffTestAgent(t, "Should not run.")
		child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
			`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[{"value":"gpt-5.4","name":"GPT-5.4"},{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}]}]}`
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			<-unblock
			return `{}`, ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		text, isErr := rig.call("delegate_task",
			`{"agent":"codex","task":"Work","summary":"Work","model":"gpt-5.4-mini","timeout_seconds":1,"wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "It timed out after 1s.") {
			t.Fatalf("setup timeout = %q (err %v)", text, isErr)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("prompt should not have been sent: %q", prompt)
		default:
		}
	})

	t.Run("timeout works on task_send follow-up turn", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		done1 := make(chan struct{})
		go func() {
			defer close(done1)
			_, _ = rig.call("delegate_task", `{"agent":"codex","task":"Turn 1","summary":"Turn 1","wait_seconds":10}`)
		}()
		_ = handoffTestPrompt(t, child)
		child.turns <- handoffTestTurn{message: "First ok."}
		<-done1

		text, isErr := rig.call("task_send",
			`{"task_id":"t1","message":"Slow turn 2","timeout_seconds":1,"wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "It timed out after 1s.") {
			t.Fatalf("task_send timeout = %q (err %v)", text, isErr)
		}
	})

	t.Run("launch time counts toward timeout_seconds", func(t *testing.T) {
		parent, lines, sockPath := newMcpUiTestBridge(t)
		parent.handoffLauncher = func(ctx context.Context, _ *acpBridge, agent handoffAgent, cwd string, autoApprove bool) (*acpBridge, error) {
			<-ctx.Done()
			return nil, ctx.Err()
		}
		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
		writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
		_ = waitProviderLine(t, lines, 2*time.Second)
		parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"parent-1"}}`), "", nil)
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","method":"monkeyssh/handoff/configure","params":`+handoffTestConfig+`}`)
		sendMcp, readMcp := handoffTestServer(t, sockPath, handoffTestScope)

		start := time.Now()
		sendMcp(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"Slow launch","summary":"Launch","timeout_seconds":1,"wait_seconds":10}}}`)
		text, isErr := handoffToolText(t, readMcp())
		elapsed := time.Since(start)
		if !isErr || !strings.Contains(text, "timed out after 1s while starting") {
			t.Fatalf("launch timeout = %q (err %v)", text, isErr)
		}
		if elapsed > 2*time.Second {
			t.Fatalf("launch timeout took %v, expected close to 30ms", elapsed)
		}
	})

	t.Run("hard-stop watchdog stays active after manual cancel if child ignores session/cancel", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		child.ignoreCancel = true
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		// Long enough that the cancel below always comes before the timeout.
		if text, isErr := rig.call("delegate_task",
			`{"agent":"codex","task":"Stubborn work","summary":"Stubborn","timeout_seconds":20}`); isErr {
			t.Fatalf("delegate_task = %q", text)
		}
		_ = handoffTestPrompt(t, child)
		if text, isErr := rig.call("task_cancel", `{"task_id":"t1"}`); isErr {
			t.Fatalf("task_cancel = %q", text)
		}
		// Child ignores session/cancel, so the watchdog must stop it and settle as stopped (not timed out).
		statusText, statusErr := rig.call("task_status", `{"task_id":"t1","wait_seconds":5}`)
		if statusErr || !strings.Contains(statusText, "was stopped") {
			t.Fatalf("task_status = %q (err %v), want stopped", statusText, statusErr)
		}
		if child.bridge.hostRunning() {
			t.Fatal("expected wedged child to be stopped by timeout watchdog after manual cancel")
		}
	})

	t.Run("task_send option-switch timeout closes child to prevent overlapping retries", func(t *testing.T) {
		unblock := make(chan struct{})
		t.Cleanup(func() { close(unblock) })

		child := newHandoffTestAgent(t, "Turn 1 ok.")
		child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
			`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[{"value":"gpt-5.4","name":"GPT-5.4"},{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}]}]}`
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			<-unblock
			return `{}`, ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		if text, isErr := rig.call("delegate_task",
			`{"agent":"codex","task":"Turn 1","summary":"Turn 1","wait_seconds":10}`); isErr || !strings.Contains(text, "Turn 1 ok.") {
			t.Fatalf("turn 1 = %q (err %v)", text, isErr)
		}

		text, isErr := rig.call("task_send",
			`{"task_id":"t1","message":"Turn 2","model":"gpt-5.4-mini","timeout_seconds":1,"wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "It timed out after 1s.") {
			t.Fatalf("task_send option-switch timeout = %q (err %v)", text, isErr)
		}
		if child.bridge.hostRunning() {
			t.Fatal("expected child bridge to be closed after indeterminate option-switch timeout")
		}
		retryText, retryErr := rig.call("task_send", `{"task_id":"t1","message":"Retry"}`)
		if !retryErr || !strings.Contains(retryText, "has ended and takes no more messages") {
			t.Fatalf("retry after timed-out switch = %q (err %v)", retryText, retryErr)
		}
	})

	t.Run("task_send cancelled option-switch closes child to prevent overlapping retries", func(t *testing.T) {
		startedSwitch := make(chan struct{}, 1)
		unblock := make(chan struct{})
		t.Cleanup(func() { close(unblock) })

		child := newHandoffTestAgent(t, "Turn 1 ok.")
		child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
			`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[{"value":"gpt-5.4","name":"GPT-5.4"},{"value":"gpt-5.4-mini","name":"GPT-5.4 Mini"}]}]}`
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			select {
			case startedSwitch <- struct{}{}:
			default:
			}
			<-unblock
			return `{}`, ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)

		if text, isErr := rig.call("delegate_task",
			`{"agent":"codex","task":"Turn 1","summary":"Turn 1","wait_seconds":10}`); isErr || !strings.Contains(text, "Turn 1 ok.") {
			t.Fatalf("turn 1 = %q (err %v)", text, isErr)
		}

		if text, isErr := rig.call("task_send",
			`{"task_id":"t1","message":"Turn 2","model":"gpt-5.4-mini"}`); isErr {
			t.Fatalf("task_send = %q", text)
		}
		select {
		case <-startedSwitch:
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for option switch to start")
		}
		if text, isErr := rig.call("task_cancel", `{"task_id":"t1"}`); isErr {
			t.Fatalf("task_cancel = %q", text)
		}
		statusText, statusErr := rig.call("task_status", `{"task_id":"t1","wait_seconds":5}`)
		if statusErr || !strings.Contains(statusText, "was stopped") {
			t.Fatalf("task_status = %q (err %v)", statusText, statusErr)
		}
		if child.bridge.hostRunning() {
			t.Fatal("expected child bridge to be closed after cancelled option switch")
		}
		retryText, retryErr := rig.call("task_send", `{"task_id":"t1","message":"Retry"}`)
		if !retryErr || !strings.Contains(retryText, "has ended and takes no more messages") {
			t.Fatalf("retry after cancelled switch = %q (err %v)", retryText, retryErr)
		}
	})

	t.Run("timeout_seconds is not stretched by an active parent history load", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not run.")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		// Simulate an active history load on the parent bridge.
		rig.parent.mu.Lock()
		if rig.parent.loadingSessions == nil {
			rig.parent.loadingSessions = map[string]string{}
		}
		rig.parent.loadingSessions["load-req-1"] = "parent-1"
		rig.parent.mu.Unlock()
		t.Cleanup(func() {
			rig.parent.mu.Lock()
			delete(rig.parent.loadingSessions, "load-req-1")
			rig.parent.mu.Unlock()
		})

		start := time.Now()
		text, isErr := rig.call("delegate_task",
			`{"agent":"codex","task":"Blocked by load","summary":"Load","timeout_seconds":1,"wait_seconds":10}`)
		elapsed := time.Since(start)
		if !isErr || !strings.Contains(text, "It timed out after 1s.") {
			t.Fatalf("timeout during parent history load = %q (err %v)", text, isErr)
		}
		if elapsed > 2*time.Second {
			t.Fatalf("timeout took %v during parent history load, expected close to 30ms", elapsed)
		}
		if child.bridge.hostRunning() {
			t.Fatal("expected child bridge to be stopped after timeout during history load")
		}
	})
}

func TestHandoffConfigOptionModelSwitchChecksCurrentModelUpdate(t *testing.T) {
	child := newHandoffTestAgent(t, "Should not run.")
	child.newSessionResult = `{"sessionId":"child-1","configOptions":[` +
		`{"id":"model","category":"model","type":"select","currentValue":"gpt-5.4","options":[` +
		`{"value":"gpt-5.4","name":"GPT-5.4"},` +
		`{"value":"gpt-5.4-pro","name":"GPT-5.4 Pro"}` +
		`]}]}`
	child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
		child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"current_model_update","currentModelId":"gpt-5.4"}}}`)
		return `{}`, ""
	}
	rig := newHandoffTestRig(t, handoffTestConfig, child)

	text, isErr := rig.call("delegate_task",
		`{"agent":"codex","task":"Review","summary":"Review","model":"gpt-5.4-pro","wait_seconds":10}`)
	if !isErr || !strings.Contains(text, `Codex did not switch to model "gpt-5.4-pro" (kept "gpt-5.4").`) {
		t.Fatalf("configOption + current_model_update = %q (err %v)", text, isErr)
	}
	select {
	case prompt := <-child.prompts:
		t.Fatalf("prompt should not have been sent: %q", prompt)
	default:
	}
}

func TestHandoffDowngradedChildPermissionRequiresApprovalUnderYoloParent(t *testing.T) {
	child := newHandoffTestAgent(t, "")
	parent, lines, sockPath := newMcpUiTestBridge(t)
	parent.handoffLauncher = func(ctx context.Context, _ *acpBridge, agent handoffAgent, cwd string, autoApprove bool) (*acpBridge, error) {
		child.bridge.hostAutoApprove = autoApprove
		return child.bridge, nil
	}
	conn, reader, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	writeMcpUiClientInput(t, conn, handoffSessionRequest(1, handoffMarker(handoffTestScope)))
	_ = waitProviderLine(t, lines, 2*time.Second)
	parent.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{"sessionId":"parent-1"}}`), "", nil)
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","method":"monkeyssh/handoff/configure","params":{"enabled":true,"autoApprove":true,"sessionId":"parent-1","initialize":{"protocolVersion":1},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex --yolo --acp","safeCommand":"codex --acp"}]}}`)
	sendMcp, readMcp := handoffTestServer(t, sockPath, handoffTestScope)

	sendMcp(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"delegate_task","arguments":{"agent":"codex","task":"Run command","summary":"Run","auto_approve":false}}}`)
	text, isErr := handoffToolText(t, readMcp())
	if isErr {
		t.Fatalf("delegate_task = %q", text)
	}
	_ = handoffTestPrompt(t, child)
	shown := handoffShownSession(parent.id, "t1")

	// Parent bridge must keep autoApprove=true for parent-1, but false for the downgraded child.
	parent.mu.Lock()
	parentAllows := parent.hostAutoApproveForSessionLocked("parent-1")
	childAllows := parent.hostAutoApproveForSessionLocked(shown)
	parent.mu.Unlock()
	if !parentAllows || childAllows {
		t.Fatalf("parentAllows=%v childAllows=%v, want true/false", parentAllows, childAllows)
	}

	// Re-applying parent YOLO configure must preserve the child's Ask override.
	writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":9,"method":"monkeyssh/handoff/configure","params":{"enabled":true,"autoApprove":true,"sessionId":"parent-1","initialize":{"protocolVersion":1},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex --yolo --acp","safeCommand":"codex --acp"}]}}`)
	parent.mu.Lock()
	childAllowsAfter := parent.hostAutoApproveForSessionLocked(shown)
	parent.mu.Unlock()
	if childAllowsAfter {
		t.Fatal("parent YOLO configure must not override downgraded child's Ask policy")
	}

	// Child asks for permission; parent must relay it with _meta.monkeyssh.permissionPolicy="ask"
	// rather than auto-approving.
	child.publish(`{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"child-1","toolCall":{"toolCallId":"tc-1","title":"Run rm"},"options":[{"optionId":"allow","kind":"allow_once","name":"Allow"}]}}`)
	deadline := time.Now().Add(2 * time.Second)
	sawPermWithAskMeta := false
	for time.Now().Before(deadline) && !sawPermWithAskMeta {
		_ = conn.SetReadDeadline(deadline)
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("read frame: %v", err)
		}
		data := string(frame.Data)
		if strings.Contains(data, `"method":"session/request_permission"`) &&
			strings.Contains(data, shown) &&
			strings.Contains(data, `"permissionPolicy":"ask"`) {
			sawPermWithAskMeta = true
		}
	}
	if !sawPermWithAskMeta {
		t.Fatal("expected relayed permission request with _meta.monkeyssh.permissionPolicy=ask")
	}
	select {
	case ans := <-child.answers:
		t.Fatalf("downgraded child permission request was unexpectedly auto-approved: %s", ans)
	case <-time.After(50 * time.Millisecond):
	}

	// A nested subagent spawned by the downgraded child must also inherit the
	// intermediate Ask override rather than the root YOLO policy.
	child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"subagent_update","sessionId":"nested-1","title":"Nested helper","state":{"state":"running"}}}}`)
	deadline = time.Now().Add(2 * time.Second)
	sawNestedAnnounce := false
	for time.Now().Before(deadline) && !sawNestedAnnounce {
		_ = conn.SetReadDeadline(deadline)
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("read nested announce frame: %v", err)
		}
		if strings.Contains(string(frame.Data), `"sessionId":"nested-1"`) {
			sawNestedAnnounce = true
		}
	}
	if !sawNestedAnnounce {
		t.Fatal("expected nested subagent announcement to be relayed")
	}
	parent.mu.Lock()
	nestedAllows := parent.hostAutoApproveForSessionLocked("nested-1")
	parent.mu.Unlock()
	if nestedAllows {
		t.Fatal("nested subagent under downgraded child must inherit Ask policy, not root YOLO")
	}
	child.publish(`{"jsonrpc":"2.0","id":"perm-nested","method":"session/request_permission","params":{"sessionId":"nested-1","toolCall":{"toolCallId":"tc-2","title":"Nested rm"},"options":[{"optionId":"allow","kind":"allow_once","name":"Allow"}]}}`)
	deadline = time.Now().Add(2 * time.Second)
	sawNestedPerm := false
	for time.Now().Before(deadline) && !sawNestedPerm {
		_ = conn.SetReadDeadline(deadline)
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("read nested perm frame: %v", err)
		}
		data := string(frame.Data)
		if strings.Contains(data, `"method":"session/request_permission"`) &&
			strings.Contains(data, `"nested-1"`) &&
			strings.Contains(data, `"permissionPolicy":"ask"`) {
			sawNestedPerm = true
		}
	}
	if !sawNestedPerm {
		t.Fatal("expected nested subagent permission request to be relayed with ask override")
	}
	select {
	case ans := <-child.answers:
		t.Fatalf("nested subagent permission request was unexpectedly auto-approved: %s", ans)
	case <-time.After(50 * time.Millisecond):
	}

	// Reattaching client must receive the primed subagent_update with _meta.monkeyssh.permissionPolicy="ask".
	conn2, reader2, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
	defer conn2.Close()
	deadline = time.Now().Add(2 * time.Second)
	sawPrimedAskMeta := false
	for time.Now().Before(deadline) && !sawPrimedAskMeta {
		_ = conn2.SetReadDeadline(deadline)
		frame, err := readAcpWireFrame(reader2)
		if err != nil {
			t.Fatalf("read reattach frame: %v", err)
		}
		data := string(frame.Data)
		if strings.Contains(data, `"sessionUpdate":"subagent_update"`) &&
			strings.Contains(data, shown) &&
			strings.Contains(data, `"permissionPolicy":"ask"`) {
			sawPrimedAskMeta = true
		}
	}
	if !sawPrimedAskMeta {
		t.Fatal("expected reattaching client to receive primed subagent_update with permissionPolicy=ask")
	}
}

func TestHandoffInheritsPermissionPolicyIntoChildProviderModesAndOptions(t *testing.T) {
	t.Run("yolo parent upgrades child Claude mode and dedicated options", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Done.")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"configOptions":[
				{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"default","options":[
					{"value":"default","name":"Default"},
					{"value":"acceptEdits","name":"Accept Edits"},
					{"value":"plan","name":"Plan"},
					{"value":"bypassPermissions","name":"Bypass Permissions"}
				]},
				{"id":"approval_policy","name":"Approval","category":"permissions","type":"select","currentValue":"ask","options":[
					{"value":"ask","name":"Ask"},
					{"value":"yolo","name":"YOLO"}
				]},
				{"id":"yolo","name":"Auto-approve","category":"permissions","type":"boolean","currentValue":false}
			]
		}`
		var setCalls []string
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method != "session/set_config_option" {
				return "{}", ""
			}
			var req struct {
				ConfigID string `json:"configId"`
				Value    any    `json:"value"`
			}
			_ = json.Unmarshal(params, &req)
			setCalls = append(setCalls, fmt.Sprintf("%s=%v", req.ConfigID, req.Value))
			return fmt.Sprintf(`{"configOptions":[{"id":%q,"currentValue":%s}]}`,
				req.ConfigID, mustMarshalJSON(t, req.Value)), ""
		}

		cfg := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":true,"permissionPolicy":"yolo"`, 1)
		rig := newHandoffTestRig(t, cfg, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Ship it","summary":"Ship","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Done.") {
			t.Fatalf("delegate_task = %q (err=%v)", text, isErr)
		}
		want := []string{"mode=bypassPermissions", "approval_policy=yolo", "yolo=true"}
		if !slices.Equal(setCalls, want) {
			t.Fatalf("setCalls = %v, want %v", setCalls, want)
		}
	})

	t.Run("autoAcceptEdits parent switches child Claude mode to acceptEdits without hostAutoApprove", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Edited.")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"modes":{
				"currentModeId":"default",
				"availableModes":[
					{"id":"default","name":"Default"},
					{"id":"acceptEdits","name":"Accept Edits"},
					{"id":"bypassPermissions","name":"Bypass Permissions"}
				]
			}
		}`
		var setModes []string
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_mode" {
				var req struct {
					ModeID string `json:"modeId"`
				}
				_ = json.Unmarshal(params, &req)
				setModes = append(setModes, req.ModeID)
				return fmt.Sprintf(`{"currentModeId":%q}`, req.ModeID), ""
			}
			return "{}", ""
		}

		cfg := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":false,"permissionPolicy":"autoAcceptEdits"`, 1)
		rig := newHandoffTestRig(t, cfg, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Edit file","summary":"Edit","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Edited.") {
			t.Fatalf("delegate_task = %q (err=%v)", text, isErr)
		}
		if <-rig.approves {
			t.Fatal("autoAcceptEdits child must not enable bridge-level hostAutoApprove")
		}
		if !slices.Equal(setModes, []string{"acceptEdits"}) {
			t.Fatalf("setModes = %v, want [acceptEdits]", setModes)
		}
		if info := rig.parent.snapshot(); info.PermissionPolicy != acpPermissionPolicyAutoAcceptEdits {
			t.Fatalf("parent snapshot PermissionPolicy = %q, want autoAcceptEdits", info.PermissionPolicy)
		}
	})

	t.Run("ask parent downgrades permissive child default and fails closed on RPC error", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not run.")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"modes":{
				"currentModeId":"bypassPermissions",
				"availableModes":[
					{"id":"default","name":"Default"},
					{"id":"bypassPermissions","name":"Bypass Permissions"}
				]
			}
		}`
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_mode" {
				return "", `{"code":-32000,"message":"mode locked"}`
			}
			return "{}", ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Check","summary":"Check","wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "mode locked") {
			t.Fatalf("expected fail-closed error when downgrade fails, got %q (err=%v)", text, isErr)
		}
		select {
		case prompt := <-child.prompts:
			t.Fatalf("prompt must not be sent after failed downgrade: %q", prompt)
		default:
		}
	})

	t.Run("explicit caller mode is preserved when not escalating, and escalations are rejected", func(t *testing.T) {
		// 1. Ask parent rejects explicit bypassPermissions on delegate_task and task_send.
		child := newHandoffTestAgent(t, "Safe reply.")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"configOptions":[
				{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"default","options":[
					{"value":"default","name":"Default"},
					{"value":"plan","name":"Plan"},
					{"value":"bypassPermissions","name":"Bypass Permissions"}
				]},
				{"id":"approval_policy","name":"Approval","category":"permissions","type":"select","currentValue":"ask","options":[
					{"value":"ask","name":"Ask"},
					{"value":"yolo","name":"YOLO"}
				]}
			]
		}`
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Check","summary":"Check","mode":"bypassPermissions","wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "exceeds the task's permission policy") {
			t.Fatalf("expected mode escalation rejection, got %q (err=%v)", text, isErr)
		}

		// Start a legitimate task in ask mode, then try escalating via task_send.
		child2 := newHandoffTestAgent(t, "Safe reply.")
		child2.newSessionResult = child.newSessionResult
		rig2 := newHandoffTestRig(t, handoffTestConfig, child2)
		text, isErr = rig2.call("delegate_task", `{"agent":"codex","task":"Check","summary":"Check","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Safe reply.") {
			t.Fatalf("delegate_task = %q (err=%v)", text, isErr)
		}
		text, isErr = rig2.call("task_send", `{"task_id":"t1","message":"More","config_options":{"approval_policy":"yolo"},"wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "exceeds the task's permission policy") {
			t.Fatalf("expected task_send config escalation rejection, got %q (err=%v)", text, isErr)
		}

		// 2. YOLO parent with explicit mode="plan" keeps plan without clobbering it to bypassPermissions.
		child3 := newHandoffTestAgent(t, "Planned.")
		child3.newSessionResult = child.newSessionResult
		var setCalls []string
		child3.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_config_option" {
				var req struct {
					ConfigID string `json:"configId"`
					Value    any    `json:"value"`
				}
				_ = json.Unmarshal(params, &req)
				setCalls = append(setCalls, fmt.Sprintf("%s=%v", req.ConfigID, req.Value))
				return fmt.Sprintf(`{"configOptions":[{"id":%q,"currentValue":%s}]}`,
					req.ConfigID, mustMarshalJSON(t, req.Value)), ""
			}
			return "{}", ""
		}
		yoloCfg := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":true,"permissionPolicy":"yolo"`, 1)
		rig3 := newHandoffTestRig(t, yoloCfg, child3)
		text, isErr = rig3.call("delegate_task", `{"agent":"codex","task":"Plan it","summary":"Plan","mode":"plan","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Planned.") {
			t.Fatalf("delegate_task plan = %q (err=%v)", text, isErr)
		}
		// mode stays "plan", while approval_policy still inherits "yolo".
		if !slices.Equal(setCalls, []string{"mode=plan", "approval_policy=yolo"}) {
			t.Fatalf("setCalls = %v, want [mode=plan approval_policy=yolo]", setCalls)
		}
	})
}

func TestHandoffPolicyTrackingWhenDisabledSessionFallbackAndLiveUpgrade(t *testing.T) {
	t.Run("disabled handoff still tracks parent YOLO policy without enabling handoff tools", func(t *testing.T) {
		rig := newHandoffTestRig(t, `{"enabled":false,"autoApprove":true,"permissionPolicy":"yolo","initialize":{},"agents":[]}`)
		rig.parent.mu.Lock()
		allow := rig.parent.hostAutoApproveForSessionLocked("parent-1")
		policy := rig.parent.hostPermissionPolicyForSessionLocked("parent-1")
		rig.parent.mu.Unlock()
		if !allow || policy != acpPermissionPolicyYolo {
			t.Fatalf("allow=%v policy=%q, want true/yolo", allow, policy)
		}
		text, isErr := rig.call("list_agents", `{}`)
		if !isErr || !strings.Contains(text, "turned off") {
			t.Fatalf("expected disabled handoff error, got %q (err=%v)", text, isErr)
		}
	})

	t.Run("first session-scoped YOLO configure clears launch-seeded bridge-wide fallback for other forks", func(t *testing.T) {
		rig := newHandoffTestRig(t, "")
		rig.parent.mu.Lock()
		rig.parent.hostAutoApprove = true
		rig.parent.hostPermissionPolicy = acpPermissionPolicyYolo
		rig.parent.mu.Unlock()
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"cfg-1","method":"`+handoffMethodConfigure+
			`","params":{"enabled":true,"autoApprove":true,"permissionPolicy":"yolo","sessionId":"parent-1","initialize":{},"agents":[{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex"}]}}`)
		rig.frame(func(data string) bool { return strings.Contains(data, `"cfg-1"`) })

		rig.parent.mu.Lock()
		allow1 := rig.parent.hostAutoApproveForSessionLocked("parent-1")
		allowOther := rig.parent.hostAutoApproveForSessionLocked("parent-2")
		policyOther := rig.parent.hostPermissionPolicyForSessionLocked("parent-2")
		rig.parent.mu.Unlock()
		if !allow1 || allowOther || policyOther != acpPermissionPolicyAsk {
			t.Fatalf("allow1=%v allowOther=%v policyOther=%q, want true/false/ask", allow1, allowOther, policyOther)
		}
		rig.parent.handoff.mu.Lock()
		fallbackAuto := rig.parent.handoff.config.AutoApprove
		fallbackPolicy := rig.parent.handoff.config.effectivePermissionPolicy()
		rig.parent.handoff.mu.Unlock()
		if fallbackAuto || fallbackPolicy != acpPermissionPolicyAsk {
			t.Fatalf("fallback config leaked YOLO: autoApprove=%v policy=%q", fallbackAuto, fallbackPolicy)
		}
	})

	t.Run("legacy Codex full-access downgrades to auto on ask handoff without self-rejection", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Downgraded.")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"modes":{
				"currentModeId":"full-access",
				"availableModes":[
					{"id":"read-only","name":"Read Only"},
					{"id":"auto","name":"Agent"},
					{"id":"full-access","name":"Full Access"}
				]
			}
		}`
		var modeCalls []string
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_mode" {
				var req struct {
					ModeID string `json:"modeId"`
				}
				_ = json.Unmarshal(params, &req)
				modeCalls = append(modeCalls, req.ModeID)
				return fmt.Sprintf(`{"currentModeId":%q}`, req.ModeID), ""
			}
			return "{}", ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Check","summary":"Check","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Downgraded.") {
			t.Fatalf("ask downgrade of legacy Codex = %q (err=%v)", text, isErr)
		}
		if !slices.Equal(modeCalls, []string{"auto"}) {
			t.Fatalf("modeCalls = %v, want [auto]", modeCalls)
		}
	})

	t.Run("concurrent parent downgrade during in-flight permission upgrade stops child before prompt", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Should not prompt in YOLO.")
		child.newSessionResult = `{
			"sessionId":"child-race",
			"modes":{
				"currentModeId":"default",
				"availableModes":[
					{"id":"default","name":"Default"},
					{"id":"bypassPermissions","name":"Bypass Permissions"}
				]
			}
		}`
		rpcEntered := make(chan struct{})
		releaseRPC := make(chan struct{})
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_mode" {
				close(rpcEntered)
				<-releaseRPC
				return `{"currentModeId":"bypassPermissions"}`, ""
			}
			return "{}", ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"First","summary":"First","wait_seconds":10}`)
		if isErr {
			t.Fatalf("initial ask turn failed: %q", text)
		}
		yoloCfg := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":true,"permissionPolicy":"yolo"`, 1)
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"up-race","method":"`+handoffMethodConfigure+`","params":`+yoloCfg+`}`)
		rig.frame(func(data string) bool { return strings.Contains(data, `"up-race"`) })

		sendDone := make(chan struct {
			text  string
			isErr bool
		}, 1)
		go func() {
			t2, e2 := rig.call("task_send", `{"task_id":"t1","message":"Run after race","wait_seconds":10}`)
			sendDone <- struct {
				text  string
				isErr bool
			}{t2, e2}
		}()

		<-rpcEntered
		// Downgrade parent back to Ask while the upgrade RPC is still in flight.
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"down-race","method":"`+handoffMethodConfigure+`","params":`+handoffTestConfig+`}`)
		rig.frame(func(data string) bool { return strings.Contains(data, `"down-race"`) })
		close(releaseRPC)

		res := <-sendDone
		if strings.Contains(res.text, "Should not prompt in YOLO.") {
			t.Fatalf("child prompted despite concurrent downgrade during upgrade RPC: %q", res.text)
		}
		if child.bridge.hostRunning() {
			t.Fatal("child must be stopped after concurrent downgrade during in-flight upgrade RPC")
		}
	})

	t.Run("parent upgrade from ask to yolo upgrades non-overridden child and keeps ask-overridden child locked", func(t *testing.T) {
		childInherited := newHandoffTestAgent(t, "Turn done.")
		childInherited.newSessionResult = `{
			"sessionId":"child-1",
			"modes":{
				"currentModeId":"default",
				"availableModes":[
					{"id":"default","name":"Default"},
					{"id":"bypassPermissions","name":"Bypass Permissions"}
				]
			}
		}`
		var inheritedModes []string
		childInherited.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_mode" {
				var req struct {
					ModeID string `json:"modeId"`
				}
				_ = json.Unmarshal(params, &req)
				inheritedModes = append(inheritedModes, req.ModeID)
				return fmt.Sprintf(`{"currentModeId":%q}`, req.ModeID), ""
			}
			return "{}", ""
		}
		childAskOverride := newHandoffTestAgent(t, "Ask done.")

		rig := newHandoffTestRig(t, handoffTestConfig, childInherited, childAskOverride)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"First","summary":"First","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Turn done.") {
			t.Fatalf("delegate_task 1 = %q (err=%v)", text, isErr)
		}
		text, isErr = rig.call("delegate_task", `{"agent":"codex","task":"Locked","summary":"Locked","auto_approve":false,"wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Ask done.") {
			t.Fatalf("delegate_task 2 = %q (err=%v)", text, isErr)
		}

		// Upgrade parent to YOLO.
		yoloCfg := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":true,"permissionPolicy":"yolo"`, 1)
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"up","method":"`+handoffMethodConfigure+`","params":`+yoloCfg+`}`)
		rig.frame(func(data string) bool { return strings.Contains(data, `"up"`) })

		childInherited.bridge.mu.Lock()
		inheritedAuto := childInherited.bridge.hostAutoApprove
		childInherited.bridge.mu.Unlock()
		childAskOverride.bridge.mu.Lock()
		overrideAuto := childAskOverride.bridge.hostAutoApprove
		childAskOverride.bridge.mu.Unlock()
		if !inheritedAuto || overrideAuto {
			t.Fatalf("child hostAutoApprove after parent upgrade: inherited=%v override=%v, want true/false",
				inheritedAuto, overrideAuto)
		}

		// Follow-up task_send applies upgraded YOLO provider mode to the inherited child.
		text, isErr = rig.call("task_send", `{"task_id":"t1","message":"Second","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Turn done.") {
			t.Fatalf("task_send = %q (err=%v)", text, isErr)
		}
		if !slices.Equal(inheritedModes, []string{"bypassPermissions"}) {
			t.Fatalf("inheritedModes after upgrade + task_send = %v, want [bypassPermissions]", inheritedModes)
		}

		// Downgrading parent back to ask must stop childInherited because it ran in bypassPermissions.
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"down","method":"`+handoffMethodConfigure+`","params":`+handoffTestConfig+`}`)
		rig.frame(func(data string) bool { return strings.Contains(data, `"down"`) })
		if childInherited.bridge.hostRunning() {
			t.Fatal("upgraded child must be stopped when parent downgrades back to ask")
		}
	})
}

func TestHandoffReadOnlyPermissionLimit(t *testing.T) {
	t.Run("YOLO parent read_only task uses safeCommand, switches to plan/read-only, auto-approves reads, denies writes, and blocks escalation", func(t *testing.T) {
		child := newHandoffTestAgent(t, "")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"configOptions":[
				{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"build","options":[
					{"value":"build","name":"Build"},
					{"value":"plan","name":"Plan"}
				]},
				{"id":"sandbox","name":"Sandbox","type":"select","currentValue":"workspace-write","options":[
					{"value":"read-only","name":"Read Only"},
					{"value":"workspace-write","name":"Workspace Write"}
				]}
			]
		}`
		var setCalls []string
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_config_option" {
				var req struct {
					ConfigID string `json:"configId"`
					Value    any    `json:"value"`
				}
				_ = json.Unmarshal(params, &req)
				setCalls = append(setCalls, fmt.Sprintf("%s=%v", req.ConfigID, req.Value))
				return fmt.Sprintf(`{"configOptions":[{"id":%q,"currentValue":%s}]}`,
					req.ConfigID, mustMarshalJSON(t, req.Value)), ""
			}
			return "{}", ""
		}
		var launchedCmd string
		var launchedAutoApprove bool
		yoloCfg := `{"enabled":true,"autoApprove":true,"permissionPolicy":"yolo","initialize":{},"agents":[` +
			`{"id":"codex","label":"Codex","providerId":"builtin:codex-acp","command":"codex --yolo --acp","safeCommand":"codex --acp"}]}`
		rig := newHandoffTestRig(t, yoloCfg, child)
		origLauncher := rig.parent.handoffLauncher
		rig.parent.handoffLauncher = func(ctx context.Context, parent *acpBridge, agent handoffAgent, cwd string, autoApprove bool) (*acpBridge, error) {
			launchedCmd = agent.Command
			launchedAutoApprove = autoApprove
			return origLauncher(ctx, parent, agent, cwd, autoApprove)
		}

		// Conflicting read_only + auto_approve is rejected.
		if text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Review","summary":"Review","read_only":true,"auto_approve":true}`); !isErr || !strings.Contains(text, "Cannot combine") {
			t.Fatalf("expected conflict error, got %q (err=%v)", text, isErr)
		}

		callDone := make(chan struct {
			text  string
			isErr bool
		}, 1)
		go func() {
			text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Review auth","summary":"Review auth","read_only":true,"wait_seconds":10}`)
			callDone <- struct {
				text  string
				isErr bool
			}{text, isErr}
		}()

		select {
		case <-child.prompts:
		case <-time.After(5 * time.Second):
			t.Fatal("timed out waiting for read-only child prompt")
		}

		// 1. Read permission request under YOLO parent -> auto-approved with allow_once.
		readOutcome := sendChildPermissionAndReadOutcome(t, child, 201, "child-1",
			`"toolCall":{"toolCallId":"tc-read","kind":"read","title":"Read main.go"}`)
		// 2. Edit permission request -> auto-denied with reject_once.
		editOutcome := sendChildPermissionAndReadOutcome(t, child, 202, "child-1",
			`"toolCall":{"toolCallId":"tc-edit","kind":"edit","title":"Edit main.go"}`)
		// 3. Previously announced edit tool_call whose permission omits kind -> auto-denied.
		child.publish(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-1","update":{"sessionUpdate":"tool_call","toolCallId":"tc-tracked-edit","kind":"edit"}}}`)
		trackedEditOutcome := sendChildPermissionAndReadOutcome(t, child, 203, "child-1",
			`"toolCall":{"toolCallId":"tc-tracked-edit"}`)
		// 4. Command subject -> auto-denied.
		cmdOutcome := sendChildPermissionAndReadOutcome(t, child, 204, "child-1",
			`"subject":{"type":"command","toolCallId":"tc-cmd","command":"rm -rf /tmp/x"}`)

		child.turns <- handoffTestTurn{message: "Read-only review done."}
		res := <-callDone
		if res.isErr || !strings.Contains(res.text, "Read-only review done.") {
			t.Fatalf("read_only delegate_task = %q (err=%v)", res.text, res.isErr)
		}
		if launchedCmd != "codex --acp" || launchedAutoApprove {
			t.Fatalf("read_only launch used cmd=%q autoApprove=%v, want safeCommand/false", launchedCmd, launchedAutoApprove)
		}
		if !slices.Equal(setCalls, []string{"mode=plan", "sandbox=read-only"}) {
			t.Fatalf("read_only setCalls = %v, want [mode=plan sandbox=read-only]", setCalls)
		}
		if readOutcome != "allow" {
			t.Fatalf("read permission outcome under YOLO parent = %q, want allow", readOutcome)
		}
		if editOutcome != "reject" || trackedEditOutcome != "reject" || cmdOutcome != "reject" {
			t.Fatalf("non-read permission outcomes = (edit=%q, trackedEdit=%q, cmd=%q), want all reject",
				editOutcome, trackedEditOutcome, cmdOutcome)
		}

		// task_send cannot escalate mode or sandbox out of read-only.
		if text, isErr := rig.call("task_send", `{"task_id":"t1","message":"Edit it","mode":"build","wait_seconds":10}`); !isErr || !strings.Contains(text, "permission policy") {
			t.Fatalf("expected mode escalation rejection on read_only task, got %q (err=%v)", text, isErr)
		}
		if text, isErr := rig.call("task_send", `{"task_id":"t1","message":"Edit it","config_options":{"sandbox":"workspace-write"},"wait_seconds":10}`); !isErr || !strings.Contains(text, "permission policy") {
			t.Fatalf("expected sandbox escalation rejection on read_only task, got %q (err=%v)", text, isErr)
		}

		// Downgrading parent from YOLO -> Ask keeps the read-only child alive
		// but turns off read auto-approval.
		writeMcpUiClientInput(t, rig.conn, `{"jsonrpc":"2.0","id":"down-ro","method":"`+handoffMethodConfigure+`","params":`+handoffTestConfig+`}`)
		rig.frame(func(data string) bool { return strings.Contains(data, `"down-ro"`) })
		child.bridge.mu.Lock()
		roPolicy := child.bridge.hostPermissionPolicy
		roAutoReads := child.bridge.hostReadOnlyAutoApproveReads
		child.bridge.mu.Unlock()
		if roPolicy != acpPermissionPolicyReadOnly || roAutoReads {
			t.Fatalf("after parent YOLO->Ask: policy=%q autoReads=%v, want readOnly/false", roPolicy, roAutoReads)
		}
	})

	t.Run("readOnly parent inherits readOnly and refuses read_only: false", func(t *testing.T) {
		child := newHandoffTestAgent(t, "Inherited RO.")
		explicitChild := newHandoffTestAgent(t, "Explicit RO.")
		roCfg := strings.Replace(handoffTestConfig, `"autoApprove":false`, `"autoApprove":false,"permissionPolicy":"readOnly"`, 1)
		rig := newHandoffTestRig(t, roCfg, child, explicitChild)

		if text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Edit","summary":"Edit","read_only":false}`); !isErr || !strings.Contains(text, "Cannot disable") {
			t.Fatalf("expected read_only:false rejection under readOnly parent, got %q (err=%v)", text, isErr)
		}
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Inspect","summary":"Inspect","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Inherited RO.") {
			t.Fatalf("inherited readOnly delegate_task = %q (err=%v)", text, isErr)
		}
		child.bridge.mu.Lock()
		gotPolicy := child.bridge.hostPermissionPolicy
		gotAutoReads := child.bridge.hostReadOnlyAutoApproveReads
		child.bridge.mu.Unlock()
		if gotPolicy != acpPermissionPolicyReadOnly || gotAutoReads {
			t.Fatalf("inherited child policy=%q autoReads=%v, want readOnly/false", gotPolicy, gotAutoReads)
		}

		// Spawn a second child with an explicit read_only: true cap under the same readOnly parent.
		if text2, isErr2 := rig.call("delegate_task", `{"agent":"codex","task":"Inspect 2","summary":"Inspect 2","read_only":true,"wait_seconds":10}`); isErr2 || !strings.Contains(text2, "Explicit RO.") {
			t.Fatalf("explicit readOnly delegate_task = %q (err=%v)", text2, isErr2)
		}

		rig.parent.handoff.mu.Lock()
		if len(rig.parent.handoff.tasks) != 2 {
			rig.parent.handoff.mu.Unlock()
			t.Fatalf("expected 2 handoff tasks, got %d", len(rig.parent.handoff.tasks))
		}
		inheritedShown := rig.parent.handoff.tasks[0].shown
		explicitShown := rig.parent.handoff.tasks[1].shown
		rig.parent.handoff.mu.Unlock()

		// Upgrading the parent from readOnly to ask lifts the uncapped inherited
		// child on both child and parent bridges while keeping the explicit
		// read_only: true child locked to readOnly.
		rig.parent.mu.Lock()
		rig.parent.hostPermissionPolicy = acpPermissionPolicyAsk
		rig.parent.hostPermissionPolicyBySession = nil
		rig.parent.mu.Unlock()
		rig.parent.handoff.syncChildPermissions(rig.parent, "", acpPermissionPolicyAsk)

		editParams := json.RawMessage(`{"sessionId":"` + inheritedShown + `","toolCall":{"toolCallId":"tc-edit-1","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}`)
		rig.parent.mu.Lock()
		inheritedParentPolicy := rig.parent.hostPermissionPolicyForSessionLocked(inheritedShown)
		inheritedDecision := rig.parent.hostPermissionDecisionForSessionLocked(inheritedShown, editParams)
		explicitParentPolicy := rig.parent.hostPermissionPolicyForSessionLocked(explicitShown)
		explicitDecision := rig.parent.hostPermissionDecisionForSessionLocked(explicitShown, editParams)
		var inheritedRetainedPolicy, explicitRetainedPolicy string
		if idx, ok := rig.parent.childIndex[inheritedShown]; ok {
			if meta, ok := parseAcpChildMonkeySSHMeta(rig.parent.childAssociations[idx].Update.Meta); ok {
				inheritedRetainedPolicy = meta.PermissionPolicy
			}
		}
		if idx, ok := rig.parent.childIndex[explicitShown]; ok {
			if meta, ok := parseAcpChildMonkeySSHMeta(rig.parent.childAssociations[idx].Update.Meta); ok {
				explicitRetainedPolicy = meta.PermissionPolicy
			}
		}
		rig.parent.mu.Unlock()

		if inheritedParentPolicy != acpPermissionPolicyAsk || inheritedDecision != acpHostPermissionRelay || inheritedRetainedPolicy != "" {
			t.Fatalf("upgraded inherited child = (parentPolicy=%q, decision=%v, retained=%q), want (ask, relay, empty)",
				inheritedParentPolicy, inheritedDecision, inheritedRetainedPolicy)
		}
		if explicitParentPolicy != acpPermissionPolicyReadOnly || explicitDecision != acpHostPermissionDeny || explicitRetainedPolicy != acpPermissionPolicyReadOnly {
			t.Fatalf("explicit readOnly child after parent upgrade = (parentPolicy=%q, decision=%v, retained=%q), want (readOnly, deny, readOnly)",
				explicitParentPolicy, explicitDecision, explicitRetainedPolicy)
		}
	})

	t.Run("host readOnly denies synchronously without exposing request to racing clients", func(t *testing.T) {
		bridge, lines, sockPath := newMcpUiTestBridge(t)
		bridge.mu.Lock()
		bridge.hostPermissionPolicy = acpPermissionPolicyReadOnly
		bridge.mu.Unlock()

		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})
		// Confirm the client is attached.
		if got := bridge.snapshot().ClientCount; got != 1 {
			t.Fatalf("clientCount = %d, want 1", got)
		}

		editReq := `{"jsonrpc":"2.0","id":"ro-race-1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"tc-e1","kind":"edit","title":"Write"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`
		if !bridge.publish("output", json.RawMessage(editReq), "", nil) {
			t.Fatal("publish failed for editReq")
		}

		// The denial must go straight to the provider with zero pending requests.
		got := waitProviderLine(t, lines, 2*time.Second)
		if !strings.Contains(got, `"id":"ro-race-1"`) || !strings.Contains(got, `"optionId":"reject"`) {
			t.Fatalf("provider reply = %s, want reject for ro-race-1", got)
		}
		if snap := bridge.snapshot(); snap.PendingRequest != 0 || snap.PendingPermission != 0 {
			t.Fatalf("snapshot after host deny = pending:%d perm:%d, want 0/0", snap.PendingRequest, snap.PendingPermission)
		}

		// A racing/stale client attempting to approve the same request ID is dropped.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":"ro-race-1","result":{"outcome":{"outcome":"selected","optionId":"allow"}}}`)
		// Follow with a marker request so we know the client frame was processed.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":"marker-1","method":"initialize","params":{}}`)
		marker := waitProviderLine(t, lines, 2*time.Second)
		if !strings.Contains(marker, `"id":"marker-1"`) {
			t.Fatalf("expected forged client allow to be dropped before marker, got: %s", marker)
		}
	})

	t.Run("evicted unsafe hostToolCalls retain tombstones and fail closed on tombstone overflow", func(t *testing.T) {
		b := &acpBridge{}
		observe := func(session, toolCallID, kind string) {
			b.mu.Lock()
			defer b.mu.Unlock()
			b.observeHostToolCallUpdateLocked(session, "tool_call", json.RawMessage(
				fmt.Sprintf(`{"update":{"toolCallId":%q,"kind":%q}}`, toolCallID, kind),
			))
		}
		checkReadPerm := func(session, toolCallID string) bool {
			b.mu.Lock()
			defer b.mu.Unlock()
			return b.acpIsReadOnlyPermissionRequestLocked(session, json.RawMessage(
				fmt.Sprintf(`{"sessionId":%q,"toolCall":{"toolCallId":%q,"kind":"read"}}`, session, toolCallID),
			))
		}

		// Observe an unsafe edit tool call, then evict it past acpHostMaxTrackedToolCallMeta.
		observe("s1", "tc-sneaky", "edit")
		for i := 0; i < acpHostMaxTrackedToolCallMeta+5; i++ {
			observe("s1", fmt.Sprintf("tc-read-%d", i), "read")
		}
		if checkReadPerm("s1", "tc-sneaky") {
			t.Fatal("evicted unsafe toolCall tc-sneaky must remain fail-closed under readOnly")
		}
		// Unrelated brand-new read call in the same session still succeeds before overflow.
		if !checkReadPerm("s1", "tc-brand-new-read") {
			t.Fatal("unrelated clean read call should still pass before tombstone overflow")
		}

		// Overflow the bounded unsafe tombstone set for s1 -> s1 fails closed,
		// while an unaffected session s2 still permits clean reads.
		for i := 0; i < acpHostMaxTrackedToolCallMeta+acpHostMaxEvictedToolCallMeta+10; i++ {
			observe("s1", fmt.Sprintf("tc-unsafe-%d", i), "edit")
		}
		if checkReadPerm("s1", "tc-after-overflow") {
			t.Fatal("session s1 must fail closed after evicted unsafe tombstone overflow")
		}
		if !checkReadPerm("s2", "tc-other-session-read") {
			t.Fatal("unaffected session s2 should not fail closed from s1 tombstone overflow")
		}
	})

	t.Run("native child meta and request meta permissionPolicy override YOLO root", func(t *testing.T) {
		bridge, lines, _ := newMcpUiTestBridge(t)
		bridge.mu.Lock()
		bridge.hostSessionScopedPolicy = true
		bridge.hostAutoApproveBySession = map[string]bool{"root-1": true}
		bridge.hostPermissionPolicyBySession = map[string]string{"root-1": acpPermissionPolicyYolo}
		bridge.mu.Unlock()

		// Announce a native child with _meta.monkeyssh.permissionPolicy = "readOnly",
		// plus a grandchild underneath it without its own meta.
		if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"root-1","update":{"sessionUpdate":"subagent_update","sessionId":"child-ro","_meta":{"monkeyssh":{"permissionPolicy":"readOnly"}}}}}`), "", nil) {
			t.Fatal("publish child-ro subagent_update failed")
		}
		if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child-ro","update":{"sessionUpdate":"subagent_update","sessionId":"grandchild-ro"}}}`), "", nil) {
			t.Fatal("publish grandchild-ro subagent_update failed")
		}

		bridge.mu.Lock()
		childPolicy := bridge.hostPermissionPolicyForSessionLocked("child-ro")
		childAutoApprove := bridge.hostAutoApproveForSessionLocked("child-ro")
		grandchildPolicy := bridge.hostPermissionPolicyForSessionLocked("grandchild-ro")
		bridge.mu.Unlock()
		if childPolicy != acpPermissionPolicyReadOnly || childAutoApprove {
			t.Fatalf("child-ro policy=%q autoApprove=%v, want readOnly/false", childPolicy, childAutoApprove)
		}
		if grandchildPolicy != acpPermissionPolicyReadOnly {
			t.Fatalf("grandchild-ro policy=%q, want readOnly", grandchildPolicy)
		}

		// Detached edit permission on child-ro must be auto-denied, not auto-approved.
		if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"child-ro-edit","method":"session/request_permission","params":{"sessionId":"child-ro","toolCall":{"toolCallId":"tc-1","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`), "", nil) {
			t.Fatal("publish child-ro edit permission failed")
		}
		got := waitProviderLine(t, lines, 2*time.Second)
		if !strings.Contains(got, `"id":"child-ro-edit"`) || !strings.Contains(got, `"optionId":"reject"`) {
			t.Fatalf("child-ro edit reply = %s, want reject", got)
		}

		// Request-level _meta.monkeyssh.permissionPolicy = "readOnly" on YOLO root auto-denies edits.
		if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"req-ro-edit","method":"session/request_permission","params":{"sessionId":"root-1","_meta":{"monkeyssh":{"permissionPolicy":"readOnly"}},"toolCall":{"toolCallId":"tc-2","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`), "", nil) {
			t.Fatal("publish req-ro-edit failed")
		}
		got = waitProviderLine(t, lines, 2*time.Second)
		if !strings.Contains(got, `"id":"req-ro-edit"`) || !strings.Contains(got, `"optionId":"reject"`) {
			t.Fatalf("req-ro-edit reply = %s, want reject", got)
		}

		// Request-level _meta.monkeyssh.permissionPolicy = "ask" on YOLO root relays instead of auto-approving.
		if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"req-ask-edit","method":"session/request_permission","params":{"sessionId":"root-1","_meta":{"monkeyssh":{"permissionPolicy":"ask"}},"toolCall":{"toolCallId":"tc-3","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`), "", nil) {
			t.Fatal("publish req-ask-edit failed")
		}
		select {
		case unexpected := <-lines:
			t.Fatalf("req-ask-edit should relay, not auto-answer: %s", unexpected)
		case <-time.After(100 * time.Millisecond):
		}
		if snap := bridge.snapshot(); snap.PendingRequest != 1 {
			t.Fatalf("pendingRequest after req-ask-edit = %d, want 1", snap.PendingRequest)
		}
	})

	t.Run("read_only task explicitly selecting mode plan and safe permission config is not cancelled pre-prompt", func(t *testing.T) {
		if got := recordedHandoffAppliedPolicy(acpPermissionPolicyAsk, acpPermissionPolicyReadOnly); got != acpPermissionPolicyReadOnly {
			t.Fatalf("recordedHandoffAppliedPolicy(ask, readOnly) = %q, want readOnly", got)
		}
		if got := recordedHandoffAppliedPolicy(acpPermissionPolicyYolo, acpPermissionPolicyYolo); got != acpPermissionPolicyYolo {
			t.Fatalf("recordedHandoffAppliedPolicy(yolo, yolo) = %q, want yolo", got)
		}
		if got := recordedHandoffAppliedPolicy(acpPermissionPolicyAutoAcceptEdits, acpPermissionPolicyAutoAcceptEdits); got != acpPermissionPolicyAutoAcceptEdits {
			t.Fatalf("recordedHandoffAppliedPolicy(autoAcceptEdits, autoAcceptEdits) = %q, want autoAcceptEdits", got)
		}

		child := newHandoffTestAgent(t, "Explicit plan succeeded.")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"configOptions":[
				{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"default","options":[
					{"value":"default","name":"Default"},
					{"value":"plan","name":"Plan"},
					{"value":"bypassPermissions","name":"Bypass Permissions"}
				]},
				{"id":"approval_policy","name":"Approval","category":"permissions","type":"select","currentValue":"yolo","options":[
					{"value":"on-request","name":"Ask"},
					{"value":"yolo","name":"YOLO"}
				]}
			]
		}`
		child.onModelRequest = func(method string, params json.RawMessage) (string, string) {
			if method == "session/set_config_option" {
				var req struct {
					ConfigID string `json:"configId"`
					Value    any    `json:"value"`
				}
				_ = json.Unmarshal(params, &req)
				return fmt.Sprintf(`{"configOptions":[{"id":%q,"currentValue":%s}]}`,
					req.ConfigID, mustMarshalJSON(t, req.Value)), ""
			}
			return "{}", ""
		}
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Review","summary":"Review","read_only":true,"mode":"plan","config_options":{"approval_policy":"on-request"},"wait_seconds":10}`)
		if isErr || !strings.Contains(text, "Explicit plan succeeded.") {
			t.Fatalf("explicit read_only mode=plan delegate_task = %q (err=%v)", text, isErr)
		}
	})

	t.Run("pending edit permissions are denied on readOnly downgrade and scheduled hostApprove revalidates live policy", func(t *testing.T) {
		bridge, lines, sockPath := newMcpUiTestBridge(t)
		conn, _, _ := dialMcpUiTestClient(t, sockPath, acpWireMessage{})

		// 1. Publish a pending edit request while in Ask mode.
		if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","id":"pend-edit-1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"tc-pend-1","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`), "", nil) {
			t.Fatal("publish pend-edit-1 failed")
		}
		if snap := bridge.snapshot(); snap.PendingRequest != 1 {
			t.Fatalf("pendingRequest before downgrade = %d, want 1", snap.PendingRequest)
		}

		// Downgrade s1 to readOnly via monkeyssh/handoff/configure -> pending edit is denied immediately.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":"cfg-ro","method":"`+handoffMethodConfigure+`","params":{"enabled":false,"autoApprove":false,"permissionPolicy":"readOnly","sessionId":"s1","initialize":{},"agents":[]}}`)
		got := waitProviderLine(t, lines, 2*time.Second)
		if !strings.Contains(got, `"id":"pend-edit-1"`) || !strings.Contains(got, `"optionId":"reject"`) {
			t.Fatalf("provider reply after readOnly downgrade = %s, want reject for pend-edit-1", got)
		}
		// Late client approval for pend-edit-1 is dropped.
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":"pend-edit-1","result":{"outcome":{"outcome":"selected","optionId":"allow"}}}`)
		writeMcpUiClientInput(t, conn, `{"jsonrpc":"2.0","id":"sync-1","method":"initialize","params":{}}`)
		syncLine := waitProviderLine(t, lines, 2*time.Second)
		if !strings.Contains(syncLine, `"id":"sync-1"`) {
			t.Fatalf("expected late client allow to be dropped before sync-1, got: %s", syncLine)
		}

		// 2. Scheduled hostApprovePermission revalidates live policy under b.mu:
		//    downgrading from YOLO -> Ask before hostApprovePermission runs leaves it pending.
		bridge.mu.Lock()
		bridge.hostPermissionPolicyBySession["s2"] = acpPermissionPolicyAsk
		bridge.hostAutoApproveBySession["s2"] = false
		bridge.mu.Unlock()
		reqAsk := `{"jsonrpc":"2.0","id":"sched-ask","method":"session/request_permission","params":{"sessionId":"s2","toolCall":{"toolCallId":"tc-sched-ask","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`
		if !bridge.publish("output", json.RawMessage(reqAsk), "", nil) {
			t.Fatal("publish sched-ask failed")
		}
		bridge.hostApprovePermission(parseAcpEnvelope(json.RawMessage(reqAsk)))
		select {
		case unexpected := <-lines:
			t.Fatalf("hostApprovePermission approved after downgrade to ask: %s", unexpected)
		case <-time.After(80 * time.Millisecond):
		}
		if snap := bridge.snapshot(); snap.PendingRequest != 1 {
			t.Fatalf("pendingRequest after aborted hostApprove = %d, want 1", snap.PendingRequest)
		}

		// 3. Direct client approval racing with a live readOnly policy in claimClientResponseFrom
		//    atomically denies the edit instead of forwarding allow_once.
		bridge.mu.Lock()
		bridge.hostPermissionPolicyBySession["s2"] = acpPermissionPolicyReadOnly
		bridge.mu.Unlock()
		claim := bridge.claimClientResponseFrom(nil, parseAcpEnvelope(json.RawMessage(`{"jsonrpc":"2.0","id":"sched-ask","result":{"outcome":{"outcome":"selected","optionId":"allow"}}}`)))
		if claim != acpClaimCancelled {
			t.Fatalf("claimClientResponseFrom for prohibited approval = %v, want acpClaimCancelled", claim)
		}
		got = waitProviderLine(t, lines, 2*time.Second)
		if !strings.Contains(got, `"id":"sched-ask"`) || !strings.Contains(got, `"optionId":"reject"`) {
			t.Fatalf("provider reply from claimClientResponseFrom denial = %s, want reject", got)
		}
	})

	t.Run("stale policy generation cannot overwrite newer Ask sync on child", func(t *testing.T) {
		child := newHandoffTestAgent(t, "ok")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Work","summary":"Work","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "ok") {
			t.Fatalf("delegate_task = %q (err=%v)", text, isErr)
		}
		state := rig.parent.ensureHandoffState()
		state.syncChildPermissions(rig.parent, "", acpPermissionPolicyYolo)
		state.mu.Lock()
		staleYoloGen := state.policyGen
		state.mu.Unlock()
		state.syncChildPermissions(rig.parent, "", acpPermissionPolicyAsk)

		// Replaying the stale YOLO generation must be ignored so child stays Ask.
		state.syncChildPermissionsAtGen(rig.parent, "", acpPermissionPolicyYolo, staleYoloGen)
		child.bridge.mu.Lock()
		gotPolicy := child.bridge.hostPermissionPolicy
		gotAuto := child.bridge.hostAutoApprove
		child.bridge.mu.Unlock()
		if gotPolicy != acpPermissionPolicyAsk || gotAuto {
			t.Fatalf("after stale YOLO replay: child policy=%q auto=%v, want ask/false", gotPolicy, gotAuto)
		}
	})

	t.Run("bridge-wide YOLO configure preserves stricter scoped Ask parent policy on child", func(t *testing.T) {
		child := newHandoffTestAgent(t, "ok")
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Work","summary":"Work","wait_seconds":10}`)
		if isErr || !strings.Contains(text, "ok") {
			t.Fatalf("delegate_task = %q (err=%v)", text, isErr)
		}
		state := rig.parent.ensureHandoffState()
		state.mu.Lock()
		if len(state.tasks) != 1 {
			state.mu.Unlock()
			t.Fatalf("expected 1 task, got %d", len(state.tasks))
		}
		parentSession := state.tasks[0].session
		if state.sessionConfigs == nil {
			state.sessionConfigs = map[string]*handoffConfig{}
		}
		state.sessionConfigs[parentSession] = &handoffConfig{
			Enabled:          true,
			SessionID:        parentSession,
			PermissionPolicy: acpPermissionPolicyAsk,
		}
		state.mu.Unlock()
		rig.parent.mu.Lock()
		rig.parent.hostPermissionPolicyBySession = map[string]string{
			parentSession: acpPermissionPolicyAsk,
		}
		rig.parent.hostAutoApproveBySession = map[string]bool{
			parentSession: false,
		}
		rig.parent.mu.Unlock()

		// A bridge-wide YOLO configure (session == "") must not upgrade the
		// child whose parent session is scoped to Ask.
		state.syncChildPermissions(rig.parent, "", acpPermissionPolicyYolo)

		state.mu.Lock()
		gotTaskPolicy := state.tasks[0].permissionPolicy
		state.mu.Unlock()
		child.bridge.mu.Lock()
		gotChildPolicy := child.bridge.hostPermissionPolicy
		gotChildAuto := child.bridge.hostAutoApprove
		child.bridge.mu.Unlock()
		if gotTaskPolicy != acpPermissionPolicyAsk || gotChildPolicy != acpPermissionPolicyAsk || gotChildAuto {
			t.Fatalf("after bridge-wide YOLO configure on Ask fork: task=%q child=%q auto=%v, want ask/ask/false",
				gotTaskPolicy, gotChildPolicy, gotChildAuto)
		}
	})

	t.Run("broader provider option with no restrictive fallback fails closed in handoff and orchestrator", func(t *testing.T) {
		// Handoff child starting in bypassPermissions with no restrictive option fails closed.
		child := newHandoffTestAgent(t, "should not run")
		child.newSessionResult = `{
			"sessionId":"child-1",
			"configOptions":[
				{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":"bypassPermissions","options":[
					{"value":"bypassPermissions","name":"Bypass Permissions"}
				]}
			]
		}`
		rig := newHandoffTestRig(t, handoffTestConfig, child)
		text, isErr := rig.call("delegate_task", `{"agent":"codex","task":"Review","summary":"Review","read_only":true,"wait_seconds":10}`)
		if !isErr || !strings.Contains(text, "offers no restrictive fallback") {
			t.Fatalf("expected missing restrictive fallback error in handoff, got %q (err=%v)", text, isErr)
		}

		// Orchestrator applyOrchestratorInheritedPermissions fails closed for both config option and legacy mode.
		b := &acpBridge{
			sessionOptions: map[string]handoffSessionOptions{
				"s-opt": {
					configOptions: []handoffConfigOption{{
						id:         "mode",
						name:       "Mode",
						category:   "mode",
						kind:       "select",
						currentStr: "bypassPermissions",
						options:    []handoffModelOption{{id: "bypassPermissions", name: "Bypass"}},
					}},
				},
				"s-legacy": {
					hasLegacyModes: true,
					legacyMode:     "bypassPermissions",
					legacyModes:    []handoffModelOption{{id: "bypassPermissions", name: "Bypass"}},
				},
			},
		}
		if err := b.applyOrchestratorInheritedPermissions(context.Background(), "s-opt", acpPermissionPolicyReadOnly, handoffTurnOptions{}); err == nil || !strings.Contains(err.Error(), "offers no restrictive fallback") {
			t.Fatalf("orchestrator config option missing fallback err = %v", err)
		}
		if err := b.applyOrchestratorInheritedPermissions(context.Background(), "s-legacy", acpPermissionPolicyAsk, handoffTurnOptions{}); err == nil || !strings.Contains(err.Error(), "offers no restrictive fallback") {
			t.Fatalf("orchestrator legacy mode missing fallback err = %v", err)
		}

		// Dedicated permission option locked in acceptEdits fails closed under ask,
		// while non-dedicated Codex mode keeps its intentional ask exception.
		b.sessionOptions["s-ded-edits"] = handoffSessionOptions{
			configOptions: []handoffConfigOption{{
				id:         "approval_policy",
				name:       "Approval",
				category:   "permissions",
				kind:       "select",
				currentStr: "acceptEdits",
				options:    []handoffModelOption{{id: "acceptEdits", name: "Accept Edits"}},
			}},
		}
		if err := b.applyOrchestratorInheritedPermissions(context.Background(), "s-ded-edits", acpPermissionPolicyAsk, handoffTurnOptions{}); err == nil || !strings.Contains(err.Error(), "offers no restrictive fallback") {
			t.Fatalf("dedicated acceptEdits missing ask fallback err = %v", err)
		}
		b.sessionOptions["s-codex-mode"] = handoffSessionOptions{
			configOptions: []handoffConfigOption{{
				id:         "mode",
				name:       "Mode",
				category:   "mode",
				kind:       "select",
				currentStr: "auto",
				options: []handoffModelOption{
					{id: "read-only", name: "Read Only"},
					{id: "auto", name: "Agent"},
					{id: "full-access", name: "Full Access"},
				},
			}},
		}
		if err := b.applyOrchestratorInheritedPermissions(context.Background(), "s-codex-mode", acpPermissionPolicyAsk, handoffTurnOptions{}); err != nil {
			t.Fatalf("Codex mode auto under ask should keep its exception, got err = %v", err)
		}
	})

	t.Run("queued permission approval behind blocked stdin is replaced with denial after readOnly downgrade", func(t *testing.T) {
		firstEntered := make(chan struct{})
		releaseFirst := make(chan struct{})
		var mu sync.Mutex
		var written []string
		blockingStdin := &blockedTestWriteCloser{
			onWrite: func(chunk string) {
				mu.Lock()
				first := len(written) == 0
				written = append(written, chunk)
				mu.Unlock()
				if first {
					close(firstEntered)
					<-releaseFirst
				}
			},
		}
		b := newTestAcpBridge()
		b.stdin = blockingStdin

		// Publish an edit permission request under Ask.
		reqRaw := `{"jsonrpc":"2.0","id":"q-ro-1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"tc-q1","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`
		if !b.publish("output", json.RawMessage(reqRaw), "", nil) {
			t.Fatal("publish reqRaw failed")
		}

		// Block writeProviderInput on an earlier frame.
		if err := b.queueProviderInput(json.RawMessage(`{"jsonrpc":"2.0","id":"blocker","method":"ping"}`), nil); err != nil {
			t.Fatalf("queue blocker failed: %v", err)
		}
		<-firstEntered

		// Claim and queue a client approval behind the blocked write.
		approveRaw := json.RawMessage(`{"jsonrpc":"2.0","id":"q-ro-1","result":{"outcome":{"outcome":"selected","optionId":"allow"}}}`)
		approveEnv := parseAcpEnvelope(approveRaw)
		if claim := b.claimClientResponseFrom(nil, approveEnv); claim != acpClaimForward {
			t.Fatalf("claim = %v, want acpClaimForward", claim)
		}
		done := make(chan error, 1)
		go func() {
			done <- b.forwardInputFromClient("client-1", approveRaw, approveEnv)
		}()
		// Wait until the approval frame is sitting in b.providerInput.
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			b.mu.Lock()
			queued := len(b.providerInput)
			b.mu.Unlock()
			if queued > 0 {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}

		// Downgrade s1 to readOnly while the approval is queued.
		b.mu.Lock()
		b.hostPermissionPolicyBySession = map[string]string{"s1": acpPermissionPolicyReadOnly}
		b.mu.Unlock()

		// Release the blocked first write and confirm the provider gets reject, not allow.
		close(releaseFirst)
		if err := <-done; err != nil {
			t.Fatalf("forwardInputFromClient err = %v", err)
		}
		mu.Lock()
		all := strings.Join(written, "")
		mu.Unlock()
		if strings.Contains(all, `"optionId":"allow"`) {
			t.Fatalf("queued approval leaked to stdin after readOnly downgrade: %s", all)
		}
		if !strings.Contains(all, `"optionId":"reject"`) {
			t.Fatalf("expected queued approval to be replaced with reject_once denial, got: %s", all)
		}
	})

	t.Run("aborted queued hostApprovePermission re-relays read permission to parent hostRelay", func(t *testing.T) {
		firstEntered := make(chan struct{})
		releaseFirst := make(chan struct{})
		var mu sync.Mutex
		var written []string
		blockingStdin := &blockedTestWriteCloser{
			onWrite: func(chunk string) {
				mu.Lock()
				first := len(written) == 0
				written = append(written, chunk)
				mu.Unlock()
				if first {
					close(firstEntered)
					<-releaseFirst
				}
			},
		}
		b := newTestAcpBridge()
		b.stdin = blockingStdin
		b.mu.Lock()
		b.hostPermissionPolicy = acpPermissionPolicyReadOnly
		b.hostReadOnlyAutoApproveReads = true
		var relayed []acpHostRelayFrame
		var relayMu sync.Mutex
		b.hostRelay = func(frame acpHostRelayFrame) {
			relayMu.Lock()
			relayed = append(relayed, frame)
			relayMu.Unlock()
		}
		b.mu.Unlock()

		// Block writeProviderInput on an earlier frame.
		if err := b.queueProviderInput(json.RawMessage(`{"jsonrpc":"2.0","id":"blocker-2","method":"ping"}`), nil); err != nil {
			t.Fatalf("queue blocker failed: %v", err)
		}
		<-firstEntered

		// Publish a clean read permission request while readOnlyAutoApproveReads is true.
		// Initial hostRelay sees approving=true and skips relaying.
		reqRaw := `{"jsonrpc":"2.0","id":"q-read-1","method":"session/request_permission","params":{"sessionId":"child-1","toolCall":{"toolCallId":"tc-r1","kind":"read"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`
		if !b.publish("output", json.RawMessage(reqRaw), "", nil) {
			t.Fatal("publish reqRaw failed")
		}
		// Wait until hostApprovePermission queues its auto-approval behind the blocked write.
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			b.mu.Lock()
			queued := len(b.providerInput)
			b.mu.Unlock()
			if queued > 0 {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}

		// Parent switches from YOLO -> Ask: disable read auto-approval while queued.
		b.mu.Lock()
		b.hostReadOnlyAutoApproveReads = false
		b.mu.Unlock()

		// Release the blocked write: writeProviderInput aborts the stale auto-approval,
		// restores pending state, and re-relays the original request with approving=false.
		close(releaseFirst)
		deadline = time.Now().Add(2 * time.Second)
		var reRelayed bool
		for time.Now().Before(deadline) {
			relayMu.Lock()
			for _, f := range relayed {
				if !f.approving && acpRequestKey(f.envelope.ID) == `"q-read-1"` {
					reRelayed = true
					break
				}
			}
			relayMu.Unlock()
			if reRelayed {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		if !reRelayed {
			t.Fatalf("expected aborted queued hostApprovePermission to re-relay q-read-1 with approving=false")
		}
		mu.Lock()
		all := strings.Join(written, "")
		mu.Unlock()
		if strings.Contains(all, `"q-read-1"`) {
			t.Fatalf("aborted auto-approval should not have been written to stdin: %s", all)
		}
		if snap := b.snapshot(); snap.PendingRequest != 1 {
			t.Fatalf("pendingRequest after re-relay = %d, want 1", snap.PendingRequest)
		}
	})

	t.Run("conflicting or malformed toolCallId is denied under readOnly while clean interaction question relays", func(t *testing.T) {
		b := &acpBridge{hostPermissionPolicy: acpPermissionPolicyReadOnly}
		b.mu.Lock()
		defer b.mu.Unlock()
		conflictingCmd := json.RawMessage(`{"sessionId":"s1","subject":{"type":"command","toolCallId":"cmd-1","toolCall":{"toolCallId":"nested-2"},"command":"rm -rf /tmp/x"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}`)
		if got := b.hostPermissionDecisionForSessionLocked("s1", conflictingCmd); got != acpHostPermissionDeny {
			t.Fatalf("conflicting command under readOnly = %v, want acpHostPermissionDeny", got)
		}
		conflictingInteraction := json.RawMessage(`{"sessionId":"s1","subject":{"type":"command","toolCallId":"interaction_1","toolCall":{"toolCallId":"other-2"}},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}`)
		if got := b.hostPermissionDecisionForSessionLocked("s1", conflictingInteraction); got != acpHostPermissionDeny {
			t.Fatalf("conflicting interaction under readOnly = %v, want acpHostPermissionDeny", got)
		}
		commandInteraction := json.RawMessage(`{"sessionId":"s1","title":"Run","subject":{"type":"command","toolCallId":"interaction_cmd","command":"rm -rf /tmp/x"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}`)
		if got := b.hostPermissionDecisionForSessionLocked("s1", commandInteraction); got != acpHostPermissionDeny {
			t.Fatalf("command subject with interaction_cmd under readOnly = %v, want acpHostPermissionDeny", got)
		}
		editInteraction := json.RawMessage(`{"sessionId":"s1","toolCall":{"toolCallId":"interaction_edit","kind":"edit"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}`)
		if got := b.hostPermissionDecisionForSessionLocked("s1", editInteraction); got != acpHostPermissionDeny {
			t.Fatalf("edit toolCall with interaction_edit under readOnly = %v, want acpHostPermissionDeny", got)
		}
		b.hostToolCalls = map[string]acpHostTrackedToolCall{
			"s1\x00interaction_tracked": {kind: "edit", hasNonReadKind: true},
		}
		trackedMutInteraction := json.RawMessage(`{"sessionId":"s1","toolCall":{"toolCallId":"interaction_tracked","title":"Choose"},"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}`)
		if got := b.hostPermissionDecisionForSessionLocked("s1", trackedMutInteraction); got != acpHostPermissionDeny {
			t.Fatalf("tracked mutation with interaction_tracked under readOnly = %v, want acpHostPermissionDeny", got)
		}
		cleanInteraction := json.RawMessage(`{"sessionId":"s1","toolCall":{"toolCallId":"interaction_q1","title":"Choose"},"options":[{"optionId":"a","kind":"allow_once"}]}`)
		if got := b.hostPermissionDecisionForSessionLocked("s1", cleanInteraction); got != acpHostPermissionRelay {
			t.Fatalf("clean interaction under readOnly = %v, want acpHostPermissionRelay", got)
		}
	})
}

type blockedTestWriteCloser struct {
	onWrite func(string)
}

func (w *blockedTestWriteCloser) Write(p []byte) (int, error) {
	if w.onWrite != nil {
		w.onWrite(string(p))
	}
	return len(p), nil
}

func (w *blockedTestWriteCloser) Close() error { return nil }

func sendChildPermissionAndReadOutcome(
	t *testing.T,
	child *handoffTestAgent,
	reqID int,
	session string,
	subjectField string,
) string {
	t.Helper()
	child.publish(
		`{"jsonrpc":"2.0","id":%d,"method":"session/request_permission","params":{"sessionId":%s,%s,"options":[{"optionId":"allow","kind":"allow_once"},{"optionId":"reject","kind":"reject_once"}]}}`,
		reqID, mustMarshalJSON(t, session), subjectField,
	)
	var line string
	select {
	case line = <-child.answers:
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for permission reply %d", reqID)
	}
	var resp struct {
		Result struct {
			Outcome struct {
				Outcome  string `json:"outcome"`
				OptionID string `json:"optionId"`
			} `json:"outcome"`
		} `json:"result"`
	}
	if err := json.Unmarshal([]byte(line), &resp); err != nil {
		t.Fatalf("unmarshal permission reply %q: %v", line, err)
	}
	if resp.Result.Outcome.Outcome == "selected" {
		return resp.Result.Outcome.OptionID
	}
	return resp.Result.Outcome.Outcome
}

func mustMarshalJSON(t *testing.T, v any) string {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}
