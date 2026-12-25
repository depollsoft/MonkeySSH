package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func TestOrchestratorSaysWhenAnAgentKeepsAnOptionsOldValue(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.provider = "codex"
	bridge.providerDone = make(chan struct{})
	const answer = `{"configOptions":[{"id":"fast","name":"Fast","type":"boolean","currentValue":false}]}`
	bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
		if request := parseAcpEnvelope(data); len(request.ID) > 0 {
			bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":%s}`, request.ID, answer)), "", nil)
		}
		return len(data), nil
	}}
	var options handoffSessionOptions
	var advertised struct {
		ConfigOptions []json.RawMessage `json:"configOptions"`
	}
	if err := json.Unmarshal([]byte(answer), &advertised); err != nil {
		t.Fatal(err)
	}
	options.mergeConfigOptions(advertised.ConfigOptions)
	bridge.sessionOptions = map[string]handoffSessionOptions{"chat": options}

	err := bridge.applyOrchestratorSessionOptions(t.Context(), "chat", handoffTurnOptions{
		configOptions: map[string]any{"fast": true},
	})
	if err == nil || !strings.Contains(err.Error(), `did not set config option "fast" to true (kept false)`) {
		t.Fatalf("error = %v, want the agent's refusal", err)
	}
	if option, _ := bridge.sessionOptions["chat"].findConfigOption("fast"); option == nil || option.currentBool {
		t.Fatalf("option = %#v, want the value the agent kept", option)
	}
}
