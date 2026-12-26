package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestOrchestratorSaysWhenAnAgentKeepsAnOptionsOldValue(t *testing.T) {
	const kept = `"configOptions":[{"id":"fast","name":"Fast","type":"boolean","currentValue":false}]`
	const refusal = `"sessionId":"chat","update":{"sessionUpdate":"config_option_update",` + kept + `}`
	const modeChange = `"sessionId":"chat","update":{"sessionUpdate":"current_mode_update","currentModeId":"plan"}`
	const otherChat = `"sessionId":"other","update":{"sessionUpdate":"config_option_update",` + kept + `}`
	for _, test := range []struct {
		name    string
		updates []string
		result  string
		refused bool
		chatty  bool
	}{
		{name: "in its answer", result: `{` + kept + `}`, refused: true},
		{name: "in an update", updates: []string{modeChange, refusal}, result: `{}`, refused: true},
		{name: "in an earlier update", updates: []string{refusal, modeChange, otherChat}, result: `{}`, refused: true},
		{name: "not at all", updates: []string{modeChange, otherChat}, result: `{}`},
		{name: "not at all, while its mode keeps changing", updates: []string{modeChange}, result: `{}`, chatty: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			bridge := newTestAcpBridge()
			bridge.provider = "codex"
			bridge.providerDone = make(chan struct{})
			sendUpdates := func() {
				for _, update := range test.updates {
					bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{`+update+`}}`), "", nil)
				}
			}
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			bridge.stdin = auditAcpWriteCloser{write: func(data []byte) (int, error) {
				if request := parseAcpEnvelope(data); len(request.ID) > 0 {
					sendUpdates()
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
			if test.chatty {
				go func() {
					for ctx.Err() == nil {
						sendUpdates()
						time.Sleep(handoffModelUpdateWait / 10)
					}
				}()
			}

			err := bridge.applyOrchestratorSessionOptions(ctx, "chat", handoffTurnOptions{
				configOptions: map[string]any{"fast": true},
			})
			if ctx.Err() != nil {
				t.Fatal("the switch waited for as long as its caller allowed")
			}
			if refused := err != nil && strings.Contains(err.Error(), `did not set config option "fast" to true (kept false)`); refused != test.refused || !refused && err != nil {
				t.Fatalf("error = %v, want a refusal: %t", err, test.refused)
			}
			bridge.mu.Lock()
			defer bridge.mu.Unlock()
			if option, _ := bridge.sessionOptions["chat"].findConfigOption("fast"); option == nil || option.currentBool == test.refused {
				t.Fatalf("option = %#v, want the value the agent has", option)
			}
		})
	}
}
