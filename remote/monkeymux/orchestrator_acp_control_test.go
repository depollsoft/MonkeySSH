package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func TestOrchestratorSaysWhenAnAgentKeepsAnOptionsOldValue(t *testing.T) {
	const kept = `"configOptions":[{"id":"fast","name":"Fast","type":"boolean","currentValue":false}]`
	const modeChange = `{"sessionUpdate":"current_mode_update","currentModeId":"plan"}`
	for _, test := range []struct {
		name    string
		updates []string
		result  string
		refused bool
	}{
		{name: "in its answer", result: `{` + kept + `}`, refused: true},
		{name: "in an update", updates: []string{modeChange, `{"sessionUpdate":"config_option_update",` + kept + `}`}, result: `{}`, refused: true},
		{name: "not at all", updates: []string{modeChange}, result: `{}`},
	} {
		t.Run(test.name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			bridge.provider = "codex"
			bridge.providerDone = make(chan struct{})
			bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
				if request := parseAcpEnvelope(data); len(request.ID) > 0 {
					for _, update := range test.updates {
						bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"chat","update":`+update+`}}`), "", nil)
					}
					bridge.publish("output", json.RawMessage(fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"result":%s}`, request.ID, test.result)), "", nil)
				}
				return len(data), nil
			}}
			var options handoffSessionOptions
			var advertised struct {
				ConfigOptions []json.RawMessage `json:"configOptions"`
			}
			if err := json.Unmarshal([]byte(`{`+kept+`}`), &advertised); err != nil {
				t.Fatal(err)
			}
			options.mergeConfigOptions(advertised.ConfigOptions)
			bridge.sessionOptions = map[string]handoffSessionOptions{"chat": options}

			err := bridge.applyOrchestratorSessionOptions(t.Context(), "chat", handoffTurnOptions{
				configOptions: map[string]any{"fast": true},
			})
			if refused := err != nil && strings.Contains(err.Error(), `did not set config option "fast" to true (kept false)`); refused != test.refused || !refused && err != nil {
				t.Fatalf("error = %v, want a refusal: %t", err, test.refused)
			}
			if option, _ := bridge.sessionOptions["chat"].findConfigOption("fast"); option == nil || option.currentBool == test.refused {
				t.Fatalf("option = %#v, want the value the agent has", option)
			}
		})
	}
}
