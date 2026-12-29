package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

// claudePictureUpdate is a tool result as Claude's adapter sends it.
func claudePictureUpdate(content, output string) string {
	return historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
		`"toolCallId":"t","status":"completed","rawOutput":[%s],"content":[%s]`, output, content))
}

func claudePictureContent(picture string) string {
	return fmt.Sprintf(`{"type":"content","content":{"type":"image","data":"%s","mimeType":"image/png"}}`, picture)
}

func claudePictureOutput(picture string) string {
	return fmt.Sprintf(`{"type":"image","source":{"type":"base64","data":"%s","media_type":"image/png"}}`, picture)
}

// Both copies of a large screenshot take an update over what the transcript
// keeps, so the picture was missing for a device that opened the chat later.
func TestAcpPictureSentTwiceIsKeptOnce(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	picture := strings.Repeat("QUJD", 150*1024)
	before := bridge.nextSequence
	bridge.readProviderOutput(strings.NewReader(
		claudePictureUpdate(claudePictureContent(picture), claudePictureOutput(picture)) + "\n" +
			historyTestText("agent_message_chunk", "a", "Seen.") + "\n"))

	want := claudePictureUpdate(claudePictureContent(picture), claudePictureOutput(""))
	if len(bridge.transcript.entries) != 2 || string(bridge.entryDataLocked(bridge.transcript.entries[0])) != want {
		t.Fatalf("transcript has %d entries, want the picture once and the answer", len(bridge.transcript.entries))
	}
	if sent := bridge.replay[len(bridge.replay)-2].message; string(sent.Data) != want || sent.Sequence != before+1 {
		t.Fatalf("sent %d bytes as %d, want %d as %d", len(sent.Data), sent.Sequence, len(want), before+1)
	}
	if bridge.nextSequence != before+2 {
		t.Fatalf("last sequence = %d, want %d", bridge.nextSequence, before+2)
	}
	if _, whole := bridge.transcript.whole["root"]; !whole {
		t.Fatal("the transcript no longer counts as complete")
	}
}

func TestWithoutPictureCopies(t *testing.T) {
	a, b := strings.Repeat("QUJD", 5000), strings.Repeat("REVG", 5000)
	quoted, _ := json.Marshal(claudePictureOutput(a))
	text := fmt.Sprintf(`{"type":"text","text":%s}`, quoted)
	// <a> and <b> are where the copies go.
	for name, update := range map[string]string{
		"alone": claudePictureUpdate(claudePictureContent(a), claudePictureOutput("<a>")),
		"beside text": claudePictureUpdate(`{"type":"content","content":`+text+`}, `+claudePictureContent(a),
			text+" , "+claudePictureOutput("<a>")+","+text),
		"with annotations": claudePictureUpdate(claudePictureContent(a),
			`{"type":"image","annotations":{"audience":["assistant"]}, "source" : {"media_type":"image/png","data":"<a>","type":"base64"}}`),
		"two pictures": claudePictureUpdate(claudePictureContent(a)+","+claudePictureContent(b),
			claudePictureOutput("<b>")+","+claudePictureOutput("<a>")),
		"one without a twin": claudePictureUpdate(claudePictureContent(a),
			claudePictureOutput(b)+","+claudePictureOutput("<a>")),
		"twice, after one in another block": claudePictureUpdate(claudePictureContent(a),
			`{"type":"tool_result","content":`+claudePictureOutput(a)+`},`+claudePictureOutput("<a>")+","+claudePictureOutput("<a>")),
		"beside a file with the same data": claudePictureUpdate(claudePictureContent(a),
			strings.Replace(claudePictureOutput(a), "image", "document", 1)+","+claudePictureOutput("<a>")),
		"new tool call": historyTestUpdate("root", "tool_call",
			`"content":[`+claudePictureContent(a)+`],"_meta":{"rawOutput":[]},"rawOutput":[ `+claudePictureOutput("<a>")+` ]`),
		"last of two outputs": historyTestUpdate("root", "tool_call_update",
			`"rawOutput":[`+claudePictureOutput(a)+`,1],"content":[`+claudePictureContent(a)+`],"rawOutput":[`+claudePictureOutput("<a>")+`]`),
	} {
		t.Run(name, func(t *testing.T) {
			sent := strings.NewReplacer("<a>", a, "<b>", b).Replace(update)
			want := strings.NewReplacer("<a>", "", "<b>", "").Replace(update)
			if got := string(withoutPictureCopies(json.RawMessage(sent))); got != want {
				t.Fatalf("got %d bytes, want %d of %d", len(got), len(want), len(sent))
			}
		})
	}
}

// A picture without a twin in the same update is the only one there is.
func TestWithoutPictureCopiesKeepsAnythingElse(t *testing.T) {
	a, b := strings.Repeat("QUJD", 5000), strings.Repeat("REVG", 5000)
	quoted, _ := json.Marshal(claudePictureOutput(a))
	mcpPicture := fmt.Sprintf(`{"type":"image","data":"%s","mimeType":"image/png"}`, a)
	both := claudePictureUpdate(claudePictureContent(a), claudePictureOutput(a))
	for name, frame := range map[string]string{
		"Codex MCP picture": historyTestUpdate("root", "tool_call_update",
			`"toolCallId":"t","rawOutput":{"result":{"content":[`+mcpPicture+`],"base64":true},"error":null}`),
		"Pi picture": historyTestUpdate("root", "tool_call_update",
			`"toolCallId":"t","content":[{"type":"content","content":{"type":"text","text":"base64"}}],"rawOutput":{"content":[`+mcpPicture+`],"details":{"base64":1}}`),
		"only in rawOutput": historyTestUpdate("root", "tool_call_update",
			`"toolCallId":"t","rawOutput":[`+claudePictureOutput(a)+`]`),
		"different pictures": claudePictureUpdate(claudePictureContent(b), claudePictureOutput(a)),
		"one letter apart":   claudePictureUpdate(claudePictureContent(a[1:]+"A"), claudePictureOutput(a)),
		"text that quotes a picture": claudePictureUpdate(claudePictureContent(a),
			`{"type":"text","text":`+string(quoted)+`},{"type":"image","source":{"type":"base64","data":"QUJD"}}`),
		"text in content": claudePictureUpdate(
			fmt.Sprintf(`{"type":"content","content":{"type":"text","data":"%s","text":"%s"}}`, a, a), claudePictureOutput(a)),
		"picture in a diff": claudePictureUpdate(
			strings.Replace(claudePictureContent(a), `"type":"content"`, `"type":"diff","path":"/a","newText":""`, 1), claudePictureOutput(a)),
		"a file": claudePictureUpdate(claudePictureContent(b),
			fmt.Sprintf(`{"type":"document","source":{"type":"base64","data":"%s","media_type":"application/pdf"}}`, a)),
		"a file with the same data": claudePictureUpdate(claudePictureContent(a),
			strings.Replace(claudePictureOutput(a), "image", "document", 1)),
		"another source": claudePictureUpdate(claudePictureContent(a),
			strings.Replace(claudePictureOutput(a), `"type":"base64"`, `"type":"text","encoding":"base64"`, 1)),
		"escaped otherwise": claudePictureUpdate(claudePictureContent(a+`/`), claudePictureOutput(a+`\/`)),
		"twice in one block": claudePictureUpdate(claudePictureContent(a),
			strings.Replace(claudePictureOutput(a), `"type":"base64"`, `"type":"base64","data":"`+a+`"`, 1)),
		"rawOutput twice": historyTestUpdate("root", "tool_call_update",
			`"rawOutput":[`+claudePictureOutput(a)+`],"rawOutput":[`+claudePictureOutput(a)+`],"content":[`+claudePictureContent(a)+`]`),
		"content replaced": historyTestUpdate("root", "tool_call_update",
			`"content":[`+claudePictureContent(a)+`],"content":[],"rawOutput":[`+claudePictureOutput(a)+`]`),
		"other names": historyTestUpdate("root", "tool_call_update",
			`"Content":[`+claudePictureContent(a)+`],"rawOutput":[`+claudePictureOutput(a)+`]`),
		"other update":       strings.Replace(both, "tool_call_update", "plan", 1),
		"other notification": strings.Replace(both, "session/update", "session/other", 1),
		"response":           `{"jsonrpc":"2.0","id":1,"result":` + both + `}`,
		"deep": claudePictureUpdate(claudePictureContent(a),
			strings.Repeat("[", 9000)+claudePictureOutput(a)+strings.Repeat("]", 9000)),
		"not a list": historyTestUpdate("root", "tool_call_update",
			`"content":null,"rawOutput":[null,1,{"source":"base64"},`+claudePictureOutput(a)+`]`),
	} {
		t.Run(name, func(t *testing.T) {
			if !json.Valid([]byte(frame)) {
				t.Fatal("the bridge refuses this frame")
			}
			if got := string(withoutPictureCopies(json.RawMessage(frame))); got != frame {
				t.Fatalf("%d of %d bytes left", len(got), len(frame))
			}
		})
	}
}

// Every update passes here, and few have a picture.
func TestWithoutPictureCopiesLeavesOutputWithoutAPictureAlone(t *testing.T) {
	output, _ := json.Marshal(strings.Repeat("line of output 123\n", 5000))
	for _, frame := range []string{
		historyTestText("agent_message_chunk", "a", `a few words about "base64"`),
		historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
			`"toolCallId":"t","rawOutput":%s,"content":[{"type":"content","content":{"type":"text","text":%s}}]`, output, output)),
	} {
		data := json.RawMessage(frame)
		if allocations := testing.AllocsPerRun(100, func() { withoutPictureCopies(data) }); allocations != 0 {
			t.Errorf("%v allocations for an update of %d bytes", allocations, len(frame))
		}
	}
}
