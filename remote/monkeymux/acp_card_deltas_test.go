package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"net"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// cardTestApp does what the app does with the lines of one connection; see
// lib/domain/services/acp_card_deltas.dart.
type cardTestApp struct {
	*testing.T
	kept    acpCardLines
	deltas  int
	parts   int // bytes received as parts
	whole   int // bytes received otherwise
	refused bool
}

// restore returns the line that the bridge would have sent whole.
func (a *cardTestApp) restore(line string) string {
	a.Helper()
	line = strings.TrimSuffix(line, "\n")
	rest, marked := strings.CutPrefix(line, `{"card":`)
	if !marked {
		a.whole += len(line)
		return line
	}
	var mark acpCardMark
	decoder := json.NewDecoder(strings.NewReader(rest))
	decoder.UseNumber()
	if err := decoder.Decode(&mark); err != nil {
		a.Fatalf("mark of %.200s: %v", line, err)
	}
	kept := &a.kept[mark.Slot]
	whole := "{" + strings.TrimPrefix(rest[decoder.InputOffset():], ",")
	if mark.Parts != nil {
		a.deltas++
		a.parts += len(line)
		if kept.line == nil || kept.sequence != mark.Base {
			a.Fatalf("line %d builds on %d in slot %d, which holds %d", mark.Sequence, mark.Base, mark.Slot, kept.sequence)
		}
		for index, part := range mark.Parts {
			if number, ok := part.(json.Number); ok {
				value, err := strconv.Atoi(string(number))
				if err != nil {
					a.Fatal(err)
				}
				mark.Parts[index] = value
			}
		}
		var outline struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal([]byte(whole), &outline); err != nil || outline.Type != "output" {
			a.Fatalf("the rest of a change is %s: %v", whole, err)
		}
		whole = string(joinAcpCardParts(kept.line, mark.Parts))
		if acpCardSum([]byte(whole)) != mark.Sum {
			a.Fatalf("line %d has another checksum", mark.Sequence)
		}
	} else {
		a.whole += len(line)
	}
	kept.sequence, kept.line = mark.Sequence, []byte(whole)
	return whole
}

func cardTestLine(t *testing.T, message acpWireMessage) string {
	t.Helper()
	line, err := marshalAcpWireFrame(message)
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSuffix(string(line), "\n")
}

func cardTestMessage(sequence uint64, data string) acpWireMessage {
	envelope, _ := parseAcpProviderOutput(json.RawMessage(data))
	_, kind, _ := classifySessionUpdate(envelope)
	return acpWireMessage{
		Version: 1, Type: "output", BridgeID: testAcpStreamBridgeID, Sequence: sequence,
		card: parseAcpCardOf(kind, envelope.Params, json.RawMessage(data)), Data: json.RawMessage(data),
	}
}

// openCodeCard is how OpenCode sends the last characters of a command's output
// with every piece of it.
func openCodeCard(session, call, status, output string) string {
	text, _ := json.Marshal(output[max(0, len(output)-30000):])
	return historyTestUpdate(session, "tool_call_update", fmt.Sprintf(
		`"toolCallId":%q,"status":%q,"kind":"execute","title":"npm run build","locations":[],"rawInput":{"command":"npm run build"},"content":[{"type":"content","content":{"type":"text","text":%s}}]`,
		call, status, text))
}

func cardTestOutput(lines int) string {
	var output strings.Builder
	for line := range lines {
		fmt.Fprintf(&output, "src/module_%03d/file_%04d.ts:%d  checked in %d ms\n", line%211, line*7919%9973, line%977, line*37%400)
	}
	return output.String()
}

// cardTestStream makes the cards of calls that go on in turn, as agents do and
// as they might.
type cardTestStream struct {
	*rand.Rand
	limit int
	calls [10]struct {
		text, title, status string
		shape, window       int
	}
}

func (s *cardTestStream) text(words int) string {
	vocabulary := []string{
		"ok\n", "PASS ", "\t", "\r\n", `"quoted"`, `C:\new\name\n`, "日本語", "🙂", "é", "\x1b[32m", "\u2028", "</a>&",
		`"card":{"slot":0,"sequence":1}`, "build/output/file.ts\n", "0", "\u0000", "\ufeff", "\ufffd", "warning: ", "....",
	}
	var text strings.Builder
	for range words {
		if s.IntN(3) == 0 {
			fmt.Fprintf(&text, "%x ", s.Uint32())
		} else {
			text.WriteString(vocabulary[s.IntN(len(vocabulary))])
		}
	}
	return text.String()
}

// workflowCard is how Claude Code's adapter sends the state of a workflow with
// every step of it: a line for each agent that has started.
func workflowCard(step int) string {
	text := fmt.Sprintf("Check every module\n\n%d tokens · %d tool calls · %ds\n\n**Check**\n", step*913, step*2, step)
	for agent := range 200 + step/10 {
		if agent%50 == step%50 {
			text += fmt.Sprintf("- module %d: running · %d tokens · %d tool calls · Read: src/module_%d/file.ts\n", agent, step*31, step, agent)
		} else {
			text += fmt.Sprintf("- module %d: done · %d tokens · %d tool calls · %ds\n", agent, 14000+agent*97, agent%9, agent%50)
		}
	}
	return testCardText("root", "flow", text+"\n**Report**\n- not started")
}

func testCardText(session, call, text string) string {
	encoded, _ := json.Marshal(text)
	return historyTestUpdate(session, "tool_call_update", fmt.Sprintf(
		`"toolCallId":%q,"title":"Workflow","content":[{"type":"content","content":{"type":"text","text":%s}}]`, call, encoded))
}

func (s *cardTestStream) next() string {
	index := s.IntN(3)
	if s.IntN(20) == 0 {
		index = s.IntN(len(s.calls))
	}
	call := &s.calls[index]
	if call.window == 0 {
		call.window, call.shape = s.limit/2+s.IntN(s.limit/2), s.IntN(5)
	}
	switch chance := s.IntN(40); {
	case call.text == "" || chance == 0:
		call.text = s.text(call.window / 6)
	case chance == 1:
		call.text = call.text[:len(call.text)/2]
	case chance == 2:
		call.title = s.text(3)
	case chance == 3:
		call.status = []string{"pending", "in_progress", "completed"}[s.IntN(3)]
	case chance == 4: // something in the middle
		runes := []rune(call.text)
		at := s.IntN(len(runes))
		call.text = string(runes[:at]) + s.text(4) + string(runes[min(len(runes), at+s.IntN(9)):])
	case chance == 5:
		call.shape = s.IntN(5)
	case chance == 6: // the same card again
	default:
		call.text += s.text(1 + s.IntN(8))
	}
	if over := len(call.text) - call.window; over > 0 {
		call.text = strings.ToValidUTF8(call.text[over:], "")
	}
	encode := func(value string) string {
		if index%2 == 0 {
			var buffer bytes.Buffer
			encoder := json.NewEncoder(&buffer)
			encoder.SetEscapeHTML(false)
			_ = encoder.Encode(value)
			return strings.TrimSpace(buffer.String())
		}
		encoded, _ := json.Marshal(value)
		return string(encoded)
	}
	session := []string{"root", "subagent"}[index%2]
	id := fmt.Sprintf(`"toolCallId":"call_%d"`, index)
	text := encode(call.text)
	kind := "tool_call_update"
	switch s.IntN(60) {
	case 0:
		kind = "tool_call"
	case 1: // not Unicode, which the relay to the app replaces
		text = text[:len(text)-1] + "\xff\xc3" + `"`
	case 2: // an emptied copy, or a small update
		return historyTestUpdate(session, kind, id)
	case 3:
		return historyTestUpdate(session, "agent_message_chunk", `"content":{"type":"text","text":`+encode(s.text(4))+`}`)
	}
	switch call.shape {
	case 0:
		return historyTestUpdate(session, kind, fmt.Sprintf(`%s,"title":%s,"status":%q,"content":[{"type":"content","content":{"type":"text","text":%s}}]`, id, encode(call.title), call.status, text))
	case 1:
		return historyTestUpdate(session, kind, fmt.Sprintf(`"content":[{"type":"content","content":{"type":"text","text":%s}}],"rawOutput":{"output":%s},%s,"status":%q`, text, text, id, call.status))
	case 2:
		return historyTestUpdate(session, kind, fmt.Sprintf(`%s,"_meta":{"terminal_output":{"data":%s}}`, id, text))
	case 3: // spaces, as Python writes them
		return historyTestUpdate(session, kind, fmt.Sprintf(`"toolCallId": "call_%d", "status": %q, "content": [{"type": "content", "content": {"type": "text", "text": %s}}]`, index, call.status, text))
	default: // a frame that ends in the text
		return historyTestUpdate(session, kind, fmt.Sprintf(`"rawInput":{"command":%s},%s`, text, id))
	}
}

const cardTestFixture = "testdata/acp_card_deltas.txt"

// TestAcpCardDeltasRestoreEveryFrame sends random cards and puts them together
// again. The app's tests do so with the lines of the first stream, each after
// the SHA-256 of what it has to become. To write them again, set
// UPDATE_CARD_FIXTURE. ACP_CARD_STREAM takes the number of streams that go to
// standard output, with every line after what it has to become.
func TestAcpCardDeltasRestoreEveryFrame(t *testing.T) {
	streams, output := 40, bufio.NewWriter(os.Stdout)
	if value := os.Getenv("ACP_CARD_STREAM"); value != "" {
		streams, _ = strconv.Atoi(value)
		defer output.Flush()
	} else {
		output = nil
	}
	var fixture strings.Builder
	deltas, frames, saved := 0, 0, 0
	for stream := range streams {
		random := &cardTestStream{Rand: rand.New(rand.NewPCG(uint64(stream), 1)), limit: 4000}
		steps := 80
		if stream%8 == 7 {
			random.limit = 40000
		}
		client := &acpBridgeClient{cards: new(acpCardLines)}
		app := &cardTestApp{T: t}
		sequence := uint64(stream)*1000 + 95
		for range steps {
			sequence++
			message := cardTestMessage(sequence, random.next())
			var sent bytes.Buffer
			if err := client.writeFrame(&sent, message); err != nil {
				t.Fatal(err)
			}
			line, want := strings.TrimSuffix(sent.String(), "\n"), cardTestLine(t, message)
			if strings.Contains(line, "\n") {
				t.Fatalf("%d lines for one frame", strings.Count(line, "\n")+1)
			}
			if got := app.restore(line); got != want {
				t.Fatalf("stream %d, frame %d became\n%s\nwant\n%s", stream, sequence, got, want)
			}
			for slot := range app.kept {
				if app.kept[slot].sequence != client.cards[slot].sequence || !bytes.Equal(app.kept[slot].line, client.cards[slot].line) {
					t.Fatalf("stream %d, frame %d: the two sides keep different lines in slot %d", stream, sequence, slot)
				}
			}
			frames++
			saved += len(want) - len(line)
			if stream == 0 && sequence <= 95+40 {
				fmt.Fprintf(&fixture, "%x %s\n", sha256.Sum256([]byte(strings.ToValidUTF8(want, "\ufffd"))), strings.ToValidUTF8(line, "\ufffd"))
			}
			if output != nil {
				fmt.Fprintf(output, "%s\n%s\n", strings.ToValidUTF8(want, "\ufffd"), strings.ToValidUTF8(line, "\ufffd"))
			}
		}
		deltas += app.deltas
	}
	if deltas < frames/2 {
		t.Fatalf("only %d of %d frames were sent as a change", deltas, frames)
	}
	if output != nil {
		return
	}
	t.Logf("%d of %d frames sent as a change, %d bytes saved", deltas, frames, saved)
	if os.Getenv("UPDATE_CARD_FIXTURE") != "" {
		if err := os.WriteFile(cardTestFixture, []byte(fixture.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	want, err := os.ReadFile(cardTestFixture)
	if err != nil {
		t.Fatal(err)
	}
	if strings.ReplaceAll(string(want), "\r\n", "\n") != fixture.String() {
		t.Fatalf("%s is out of date: run this test with UPDATE_CARD_FIXTURE=1", cardTestFixture)
	}
}

func TestAcpCardDeltasSendWhatACommandPrintsOnce(t *testing.T) {
	t.Parallel()
	var numbers strings.Builder
	for number := range 3000 {
		fmt.Fprintln(&numbers, number)
	}
	openCode := func(output string) string { return openCodeCard("root", "build", "in_progress", output) }
	repeated := strings.Join(strings.SplitAfter(cardTestOutput(125), "\n"), strings.Repeat("the same line again and again and again\n", 7))
	for name, test := range map[string]struct {
		prints string
		card   func(string) string
		times  int // how much smaller the frames have to be
	}{
		"long lines":        {cardTestOutput(1000), openCode, 20},
		"short lines":       {numbers.String(), openCode, 7},
		"lines that repeat": {repeated + repeated, openCode, 20},
		"behind a note without a blank line": {cardTestOutput(1000), func(output string) string {
			if hidden := len(output) - 30000; hidden > 0 {
				output = fmt.Sprintf("[%d bytes in front of this are not shown]\n%s", hidden, output[hidden:])
			}
			return testCardText("root", "build", output)
		}, 20},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			client := &acpBridgeClient{cards: new(acpCardLines)}
			app := &cardTestApp{T: t}
			output, whole := "", 0
			for index, line := range strings.SplitAfter(test.prints, "\n") {
				output += line
				message := cardTestMessage(uint64(index+1), test.card(output))
				var sent bytes.Buffer
				if err := client.writeFrame(&sent, message); err != nil {
					t.Fatal(err)
				}
				want := cardTestLine(t, message)
				if app.restore(sent.String()) != want {
					t.Fatalf("frame %d changed", index)
				}
				whole += len(want)
			}
			if got := app.parts + app.whole; got > whole/test.times {
				t.Fatalf("sent %d bytes for %d of output in %d of frames", got, len(output), whole)
			}
			if per := app.parts / app.deltas; per > 1200 {
				t.Fatalf("%d bytes for each line of output", per)
			}
		})
	}
}

func TestAcpCardDeltasSendTheLinesThatChanged(t *testing.T) {
	t.Parallel()
	client := &acpBridgeClient{cards: new(acpCardLines)}
	app := &cardTestApp{T: t}
	whole := 0
	for step := 1; step <= 100; step++ {
		message := cardTestMessage(uint64(step), workflowCard(step))
		var sent bytes.Buffer
		if err := client.writeFrame(&sent, message); err != nil {
			t.Fatal(err)
		}
		want := cardTestLine(t, message)
		if app.restore(sent.String()) != want {
			t.Fatalf("frame %d changed", step)
		}
		whole += len(want)
	}
	if got := app.parts + app.whole; app.deltas != 99 || got > whole/7 {
		t.Fatalf("sent %d bytes of %d, with %d changes", got, whole, app.deltas)
	}
}

// Codex sends all of a plan again several times a second while it writes it.
func TestAcpCardDeltasSendAPlanOnce(t *testing.T) {
	t.Parallel()
	client := &acpBridgeClient{cards: new(acpCardLines)}
	app := &cardTestApp{T: t}
	var plan strings.Builder
	for step := range 60 {
		fmt.Fprintf(&plan, "### %d. Change module %d\n\nMove what reads the file into a class of its own, so that both screens can use it, and add a test for a file that is gone.\n\n- `lib/src/module_%d.dart`\n- `test/module_%d_test.dart`\n\n", step, step*7, step, step)
	}
	text := plan.String()
	whole, steps := 0, 0
	for end := 0; end < len(text); steps++ {
		end = min(end+60, len(text))
		content, _ := json.Marshal(text[:end])
		message := cardTestMessage(uint64(steps+1), historyTestUpdate("root", "plan_update",
			fmt.Sprintf(`"plan":{"type":"markdown","planId":"item_1","content":%s}`, content)))
		var sent bytes.Buffer
		if err := client.writeFrame(&sent, message); err != nil {
			t.Fatal(err)
		}
		want := cardTestLine(t, message)
		if app.restore(sent.String()) != want {
			t.Fatalf("step %d changed", steps)
		}
		whole += len(want)
	}
	// The steps up to acpCardMinBytes go whole.
	if got := app.parts + app.whole; app.deltas < steps*3/4 || got > whole/6 {
		t.Fatalf("sent %d bytes of %d, with %d changes in %d steps", got, whole, app.deltas, steps)
	}
}

// What a tool prints is not looked for in what it printed before: otherwise the
// size of a packet would tell whether the two are alike.
func TestAcpCardDeltasDoNotCompareNewOutputWithOld(t *testing.T) {
	t.Parallel()
	// Each has a backslash and an n in the middle, as a path can.
	secret := "token=" + strings.Repeat("s3cr3t", 10) + `\n` + strings.Repeat("s3cr3t", 10)
	other := strings.Repeat("x", 66) + `\n` + strings.Repeat("x", 60)
	before, after := cardTestOutput(40), cardTestOutput(80)[len(cardTestOutput(40)):]
	output := before + secret + "\n" + after
	twice := func(text string) string {
		encoded, _ := json.Marshal(text)
		return historyTestUpdate("root", "tool_call_update", fmt.Sprintf(`"toolCallId":"build","content":[{"type":"content","content":{"type":"text","text":%s}}],"rawOutput":{"content":%s}`, encoded, encoded))
	}
	once := func(text string) string { return openCodeCard("root", "build", "in_progress", text) }
	titled := func(text string) string {
		title, _ := json.Marshal(strings.TrimSuffix(strings.TrimPrefix(text, before), after))
		return strings.Replace(once(output), `"npm run build"`, string(title), 1)
	}
	cut := func(text string) string { return once(strings.TrimPrefix(text, before)) }
	headed := func(heading string, length int) func(string) string {
		return func(text string) string {
			if rest, found := strings.CutPrefix(text, before); found {
				text = heading + rest[len(secret)-length:]
			}
			return once(text)
		}
	}
	unfinished := func(text string) string { return once(strings.TrimSuffix(text, "\n"+after)) }
	lines := strings.SplitAfter(before, "\n")
	last := strings.LastIndex(strings.TrimSuffix(after, "\n"), "\n") + 1
	changed := after[:last] + "another line\n"
	for name, test := range map[string]struct {
		card  func(string) string
		next  func(guess string) string
		whole bool
	}{
		"the end of a line that the window cut": {twice, func(guess string) string {
			return guess[len(guess)-20:] + "\n" + after
		}, false},
		"the end of a line and all after it, in new text": {twice, func(guess string) string {
			return guess[len(guess)-20:] + "\n" + after + cardTestOutput(10)
		}, false},
		"the end of a line behind a heading": {headed("...\n\n", 60), func(guess string) string {
			return before + guess + "\n" + after
		}, false},
		"the end of a line behind the longest heading": {headed("..."+strings.Repeat("\n", acpCardNoteLines), 60), func(guess string) string {
			return before + guess + "\n" + after
		}, false},
		"the end of a line that was behind a heading": {headed("...\n\n", 60), func(guess string) string {
			return lines[1] + guess[68:] + "\n" + after
		}, false},
		"the short end of a line behind a heading": {headed("...\n\n", 20), func(guess string) string {
			return before + guess + "\n" + after
		}, false},
		"the end of a line after a backslash and an n": {twice, func(guess string) string {
			return `C:\n` + guess[68:] + "\n" + after
		}, false},
		"the start of a line up to a backslash and an n": {once, func(guess string) string {
			return before + guess[:68] + other[68:] + "\n" + changed
		}, false},
		"the start of a line at the end": {twice, func(guess string) string {
			return output[len(before):] + guess[:20]
		}, false},
		"added":              {once, func(guess string) string { return output + guess }, false},
		"added to each copy": {twice, func(guess string) string { return output + guess }, false},
		"after a longer gap": {twice, func(guess string) string { return output[len(before)/2:] + "\n" + guess + "\n" }, false},
		"in other text":      {twice, func(guess string) string { return cardTestOutput(400)[8000:] + guess + "\n" + after }, true},
		"in a changed text":  {once, func(guess string) string { return "again\n" + guess + "\n" + output }, false},
		"at another place among lines that kept theirs": {once, func(guess string) string {
			return strings.Join(lines[:20], "") + guess + "\n" + strings.Join(lines[21:], "") + secret + "\n" + changed
		}, false},
		"once more after it": {once, func(guess string) string {
			return before + secret + "\n" + guess + "\n" + changed
		}, false},
		"as the first line, and all after it": {once, func(guess string) string {
			return guess + "\n" + after
		}, false},
		"where the first line was": {cut, func(guess string) string {
			return lines[1] + guess + "\n" + changed
		}, false},
		"at its place, but as the first line": {once, func(guess string) string {
			return guess + "\n" + changed
		}, false},
		"at its place, but unfinished": {unfinished, func(guess string) string {
			return strings.Join(lines[:39], "") + "another line\n" + guess + "\n" + after
		}, false},
		"in a title that goes on": {titled, func(guess string) string { return before + guess + "\n!" + after }, false},
		"a part of it at its place": {once, func(guess string) string {
			return before + guess[:len(guess)-1] + "!\n" + after
		}, false},
	} {
		size := func(guess string) int {
			client := &acpBridgeClient{cards: new(acpCardLines)}
			app := &cardTestApp{T: t}
			var sent bytes.Buffer
			for index, text := range []string{output, test.next(guess)} {
				sent.Reset()
				message := cardTestMessage(uint64(index+1), test.card(text))
				if err := client.writeFrame(&sent, message); err != nil {
					t.Fatal(err)
				}
				if app.restore(sent.String()) != cardTestLine(t, message) {
					t.Fatalf("%s: frame %d changed", name, index)
				}
			}
			if whole := app.deltas == 0; whole != test.whole {
				t.Errorf("%s: sent whole: %t", name, whole)
			}
			return sent.Len()
		}
		if same, different := size(secret), size(other); same != different {
			t.Errorf("%s: %d bytes for output that was there before, %d for other output", name, same, different)
		}
	}
}

// cardGuess makes pairs of cards of one call. In them, @ stands for a secret and
// # for what somebody takes it for, anywhere in both cards: a part of a line, a
// text, a number or the name of a field. Only no whole line with # in the middle
// of a text is like one with @ in the middle of the other, see acpCardParts.
type cardGuess struct{ *rand.Rand }

func (g cardGuess) one(of ...string) string { return of[g.IntN(len(of))] }

// text is what an agent can make of lines: with a cut one and a note at each end.
func (g cardGuess) text(lines []string) string {
	known, mark := strings.Repeat("known ", 9), g.one("@", "#")
	begin := g.one("", "", mark+"\n", mark+"\n", "file "+mark+"\n", mark+" "+known+"\n")
	switch g.IntN(5) {
	case 0:
		begin = g.one("...\n\n", "```\n", strings.Repeat("\n", acpCardNoteLines)) + begin
	case 1:
		blank := g.one("\n", "\r\n")
		begin = "[... 1234567890 bytes are not shown ...]" + blank + blank + begin
	}
	end := g.one("", "", mark, mark+"\n", mark+"\n", `C:\new\`+mark+"\n", known+mark, known+mark+"\n")
	switch g.IntN(5) {
	case 0:
		end += g.one("\n```", "\n\n[running]\n", strings.Repeat("\n", acpCardNoteLines))
	case 1:
		end += "\n\n[It has been running for 1234567890 seconds]" + g.one("", "\n")
	}
	return begin + strings.Join(lines, "") + end
}

// texts are what a command has printed, and that some time later: more lines at
// the end or less, and some fewer at the beginning.
func (g cardGuess) texts() (texts [2]string) {
	lines := strings.SplitAfter(cardTestOutput(150), "\n")
	if g.IntN(20) == 0 { // a line after many that begin as it does
		alike := strings.Repeat("the token is @@@@@@@@ a\n", 300)
		end := "the token is ######## b\n" + strings.Join(lines[:120], "")
		return [2]string{lines[130] + alike + end + lines[131], lines[130] + end + lines[131] + lines[132]}
	}
	start, end := g.IntN(20), 120+g.IntN(10)
	nextStart, nextEnd := start+g.IntN(9), end+g.IntN(12)-1
	changed := g.IntN(3) == 0
	if changed {
		nextStart = start
	}
	// Where one text ends, the other can have a whole line.
	whole := g.one("@\n", "#\n")
	for _, at := range []int{start, max(0, nextStart-1), end, nextEnd} {
		if g.IntN(2) == 0 {
			lines[at] = whole
		}
	}
	for range g.IntN(4) {
		lines[start+g.IntN(end-start)] = g.one("@ in a line\n", "# in some line\n", "token=@\n", "token=#!\n")
	}
	texts[0] = g.text(lines[start:end])
	if changed {
		lines[(start+end)/2] = g.one("another line\n", "one more\nand another\n")
	}
	texts[1] = g.text(lines[nextStart:nextEnd])
	return texts
}

// value is a JSON value, with text in it or without.
func (g cardGuess) value(text string, depth int) string {
	switch kind := g.IntN(8); {
	case depth < 3 && kind < 3:
		return g.fields(text, depth+1)
	case depth < 3 && kind == 3:
		list := g.value(text, depth+1)
		for range g.IntN(3) {
			list = g.one(list+","+g.value("", depth+1), g.value("", depth+1)+","+list)
		}
		return "[" + list + "]"
	case text != "":
		encoded, _ := json.Marshal(text)
		return string(encoded)
	case kind < 6:
		return g.one("7", "true", "@", "#", "[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,#,18]", "[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,@,18]")
	default:
		return `"` + g.one("", "done", "@", "#", "cat #", "cat @", strings.Repeat("known ", 9)+g.one("@", "#")) + `"`
	}
}

func (g cardGuess) fields(text string, depth int) string {
	fields := []string{`"` + g.one("rawInput", "rawOutput", "output", "@", "#") + `":` + g.value(text, depth)}
	for range g.IntN(4) {
		fields = append(fields, `"`+g.one("title", "status", "kind", "rawInput", "rawOutput", "output", "@", "#")+`":`+g.value("", depth))
	}
	g.Shuffle(len(fields), func(i, j int) { fields[i], fields[j] = fields[j], fields[i] })
	return "{" + strings.Join(fields, ",") + "}"
}

func (g cardGuess) cards() (cards [2]string) {
	texts := g.texts()
	seed := g.Uint64()
	for index, text := range texts {
		around := g
		if g.IntN(8) > 0 { // the same fields in both
			around.Rand = rand.New(rand.NewPCG(seed, 0))
		}
		cards[index] = `"toolCallId":"build",` + strings.TrimPrefix(around.fields(text, 0), "{")
	}
	for range max(0, g.IntN(4)-2) {
		from, to := g.one("@", "rawOutput", "output", "status"), g.one("#", "rawInput", "title")
		cards[1] = strings.Replace(cards[1], `"`+from+`"`, `"`+to+`"`, 1)
	}
	for index, card := range cards {
		cards[index] = historyTestUpdate("root", "tool_call_update", strings.TrimSuffix(card, "}"))
	}
	return cards
}

// The size of a card must not tell whether a guess is right, unless it is one of
// a whole line.
func TestAcpCardDeltasSizesDoNotConfirmAGuess(t *testing.T) {
	t.Parallel()
	size := func(cards [2]string, secret, guess string) (int, bool) {
		client := &acpBridgeClient{cards: new(acpCardLines)}
		app := &cardTestApp{T: t}
		var sent bytes.Buffer
		for index, card := range cards {
			sent.Reset()
			message := cardTestMessage(uint64(index+1), strings.NewReplacer("@", secret, "#", guess).Replace(card))
			if err := client.writeFrame(&sent, message); err != nil {
				t.Fatal(err)
			}
			if app.restore(sent.String()) != cardTestLine(t, message) {
				t.Fatalf("frame %d changed: %s", index, card)
			}
		}
		return sent.Len(), app.deltas > 0
	}
	random := cardGuess{rand.New(rand.NewPCG(1, 1))}
	digits := func(length int) string {
		text := []byte(strconv.Itoa(1 + random.IntN(9)))
		for len(text) < length {
			text = append(text, byte('0'+random.IntN(10)))
		}
		return string(text)
	}
	const rounds = 5000
	changes := 0
	for round := range rounds {
		cards := random.cards()
		secret := digits(1 + random.IntN(8)*random.IntN(9))
		wrong := digits(len(secret))
		if random.IntN(2) == 0 { // all right but the end
			wrong = secret[:len(secret)-1] + wrong[:1]
		}
		right, change := size(cards, secret, secret)
		if other, _ := size(cards, secret, wrong); other != right {
			t.Fatalf("round %d: %d bytes for the right guess, %d for %s instead of %s\n%s\n%s", round, right, other, wrong, secret, cards[0], cards[1])
		}
		if change {
			changes++
		}
	}
	if changes < rounds/2 {
		t.Errorf("only %d of %d cards were sent as a change", changes, rounds)
	}

	// A whole line at the same place is accepted, and shows that sizes can tell.
	output := cardTestOutput(60)
	line := func(mark string) string {
		return testCardText("root", "build", output+strings.Repeat(mark, 9)+"\n"+output)
	}
	cards := [2]string{line("@"), line("#")}
	right, _ := size(cards, "1234", "1234")
	if wrong, _ := size(cards, "1234", "1235"); wrong == right {
		t.Errorf("%d bytes for a whole line, whether it is the same or not", right)
	}
}

// Lines are taken only from the text with the same number, whatever the names of
// the fields are.
func TestAcpCardDeltasCompareTheSameText(t *testing.T) {
	t.Parallel()
	build, test := cardTestOutput(100), strings.ReplaceAll(cardTestOutput(100), "src", "test")
	for name, second := range map[string]struct {
		card   string
		change bool
	}{
		"the same":                  {`"rawOutput":{"build":BUILD,"test":TEST}`, true},
		"by other names":            {`"rawInput":{"a":BUILD,"b":TEST}`, true},
		"in other places":           {`"content":[[BUILD],{"a":{"b":TEST}}]`, true},
		"behind values but no text": {`"exit":0,"":[true,null,{}],"rawOutput":{"build":BUILD,"test":TEST}`, true},
		"the other way around":      {`"rawOutput":{"test":TEST,"build":BUILD}`, false},
		"behind another text":       {`"title":"","rawOutput":{"build":BUILD,"test":TEST}`, false},
	} {
		client := &acpBridgeClient{cards: new(acpCardLines)}
		app := &cardTestApp{T: t}
		for index, fields := range []string{`"rawOutput":{"build":BUILD,"test":TEST}`, second.card} {
			for mark, text := range map[string]string{"BUILD": build, "TEST": test} {
				encoded, _ := json.Marshal(text)
				fields = strings.Replace(fields, mark, string(encoded), 1)
			}
			var sent bytes.Buffer
			message := cardTestMessage(uint64(index+1), historyTestUpdate("root", "tool_call_update", `"toolCallId":"a",`+fields))
			if err := client.writeFrame(&sent, message); err != nil {
				t.Fatal(err)
			}
			if app.restore(sent.String()) != cardTestLine(t, message) {
				t.Fatalf("%s: frame %d changed", name, index)
			}
		}
		if change := app.deltas > 0; change != second.change {
			t.Errorf("%s: sent as a change: %t", name, change)
		}
	}
}

// A change builds on a card of the same call, however the agent spells its ID,
// and a card that does not name its call goes as it is.
func TestAcpCardDeltasKeepCallsApart(t *testing.T) {
	t.Parallel()
	text, _ := json.Marshal(cardTestOutput(100))
	card := func(fields string) string {
		return historyTestUpdate("root", "tool_call_update", fmt.Sprintf(`%s,"content":[{"type":"content","content":{"type":"text","text":%s}}]`, fields, text))
	}
	const whole, change, unmarked = "whole", "a change", "unmarked"
	for name, test := range map[string]struct {
		first, second, want string
	}{
		"one call":                              {`"status":"in_progress","toolCallId":"a"`, `"status":"completed","toolCallId":"a"`, change},
		"one call, spelled two ways":            {`"toolCallId":"a"`, `"toolCallId" : "\u0061"`, change},
		"two calls":                             {`"toolCallId":"a"`, `"toolCallId":"b"`, whole},
		"two calls, one ID in the text of both": {`"title":"\"toolCallId\":\"a\"","toolCallId":"a"`, `"title":"\"toolCallId\":\"a\"","toolCallId":"b"`, whole},
		"two calls, up to an escaped quote":     {`"toolCallId":"a\"1"`, `"toolCallId":"a\"2"`, whole},
		"two calls, with spaces":                {`"toolCallId": "a"`, `"toolCallId": "b"`, whole},
		"two calls, one ID in both":             {`"rawInput":{"toolCallId":"a"},"toolCallId":"a"`, `"rawInput":{"toolCallId":"a"},"toolCallId":"b"`, whole},
		"two calls, by the last ID":             {`"toolCallId":"a"`, `"toolCallId":"a","toolCallId":"b"`, whole},
		"no ID":                                 {`"title":"a"`, `"title":"a"`, unmarked},
		"no ID but in other fields":             {`"rawInput":{"toolCallId":"a"}`, `"rawInput":{"toolCallId":"a"}`, unmarked},
		"an ID by another name":                 {`"toolcallid":"a"`, `"toolcallid":"a"`, unmarked},
		"an ID that is no text":                 {`"toolCallId":7`, `"toolCallId":7`, unmarked},
		"an empty ID":                           {`"toolCallId":""`, `"toolCallId":""`, unmarked},
		"an ID that is not Unicode":             {`"toolCallId":"\ud800"`, `"toolCallId":"\ud801"`, unmarked},
	} {
		client := &acpBridgeClient{cards: new(acpCardLines)}
		app := &cardTestApp{T: t}
		var sent bytes.Buffer
		for index, fields := range []string{test.first, test.second} {
			sent.Reset()
			message := cardTestMessage(uint64(index+1), card(fields))
			if err := client.writeFrame(&sent, message); err != nil {
				t.Fatal(err)
			}
			if app.restore(sent.String()) != cardTestLine(t, message) {
				t.Fatalf("%s: frame %d changed", name, index)
			}
		}
		got := whole
		if app.deltas > 0 {
			got = change
		} else if !strings.HasPrefix(sent.String(), `{"card":`) {
			got = unmarked
		}
		if got != test.want {
			t.Errorf("%s: the second card was sent %s, want %s", name, got, test.want)
		}
	}

	plan := func(fields string) string {
		return historyTestUpdate("root", "plan_update", fmt.Sprintf(`"plan":{%s"type":"markdown","content":%s}`, fields, text))
	}
	one := plan(`"planId":"a",`)
	// As many texts in front of the long one as the card of a call has.
	like := plan(`"planId":"a","title":"b",`)
	call := card(`"toolCallId":"a"`)
	for name, test := range map[string]struct {
		first, second, want string
	}{
		"one plan":                    {one, one, change},
		"two plans":                   {one, plan(`"planId":"b",`), whole},
		"a plan without ID":           {one, plan(""), unmarked},
		"an ID out of place":          {one, strings.Replace(plan(""), `"plan":{`, `"planId":"a","toolCallId":"a","plan":{`, 1), unmarked},
		"a call with a plan's ID":     {like, call, whole},
		"a plan with a call's ID":     {call, like, whole},
		"a call, by its other update": {call, strings.Replace(call, "tool_call_update", "tool_call", 1), change},
	} {
		client := &acpBridgeClient{cards: new(acpCardLines)}
		app := &cardTestApp{T: t}
		var sent bytes.Buffer
		for index, frame := range []string{test.first, test.second} {
			sent.Reset()
			message := cardTestMessage(uint64(index+1), frame)
			if err := client.writeFrame(&sent, message); err != nil {
				t.Fatal(err)
			}
			if app.restore(sent.String()) != cardTestLine(t, message) {
				t.Fatalf("%s: frame %d changed", name, index)
			}
		}
		got := whole
		if app.deltas > 0 {
			got = change
		} else if !strings.HasPrefix(sent.String(), `{"card":`) {
			got = unmarked
		}
		if got != test.want {
			t.Errorf("%s: the second frame was sent %s, want %s", name, got, test.want)
		}
	}

	// One call more than there are slots takes a slot over, but not its card.
	client := &acpBridgeClient{cards: new(acpCardLines)}
	app := &cardTestApp{T: t}
	for call := range acpCardSlots + 1 {
		var sent bytes.Buffer
		message := cardTestMessage(uint64(call+1), card(fmt.Sprintf(`"toolCallId":"%d"`, call)))
		if err := client.writeFrame(&sent, message); err != nil {
			t.Fatal(err)
		}
		if app.restore(sent.String()) != cardTestLine(t, message) || app.deltas > 0 {
			t.Fatalf("the first card of call %d was sent as %.200s", call, sent.String())
		}
	}
}

func TestAcpCardDeltasLeaveOtherFramesAlone(t *testing.T) {
	t.Parallel()
	big := strings.Repeat("x", acpCardMaxBytes)
	card := testCard("root", "flow", 1, 3000)
	unsequenced, passive := cardTestMessage(0, card), passiveAcpFrame(cardTestMessage(7, card))
	for name, message := range map[string]acpWireMessage{
		"small card":                     cardTestMessage(1, testCard("root", "flow", 1, 10)),
		"card too large":                 cardTestMessage(1, testCard("root", "flow", 1, acpCardMaxBytes)),
		"line too large":                 cardTestMessage(1, testCard("root", "flow", 1, acpCardMaxBytes-len(testCard("root", "flow", 1, 0)))),
		"message":                        cardTestMessage(1, historyTestText("agent_message_chunk", "m", big[:4000])),
		"request":                        cardTestMessage(1, `{"jsonrpc":"2.0","id":1,"method":"session/request_permission","params":{"sessionId":"root","toolCall":{"toolCallId":"flow","title":"`+big[:4000]+`"},"options":[]}}`),
		"request that looks like a card": cardTestMessage(1, strings.Replace(card, `"method"`, `"id":5,"method"`, 1)),
		"not Unicode":                    cardTestMessage(1, strings.Replace(card, "xxx", "\xff\xfe", 1)),
		"unsequenced":                    unsequenced,
		"passive":                        passive,
	} {
		client := &acpBridgeClient{cards: new(acpCardLines)}
		var sent bytes.Buffer
		for range 2 {
			sent.Reset()
			if err := client.writeFrame(&sent, message); err != nil {
				t.Fatal(err)
			}
			if got := strings.TrimSuffix(sent.String(), "\n"); got != cardTestLine(t, message) {
				t.Errorf("%s was sent as %.200s", name, got)
			}
		}
	}
	var sent bytes.Buffer
	if err := new(acpBridgeClient).writeFrame(&sent, cardTestMessage(1, card)); err != nil || strings.Contains(sent.String(), `"card"`) {
		t.Fatalf("a client that did not ask was sent %.200s, %v", sent.String(), err)
	}
}

// cardDeltaTest is a bridge with clients that take changes.
type cardDeltaTest struct {
	*cardReplayTest
	output string
}

func newCardDeltaTest(t *testing.T) *cardDeltaTest {
	t.Helper()
	return &cardDeltaTest{cardReplayTest: newCardReplayTest(t), output: cardTestOutput(60)}
}

func (c *cardDeltaTest) step(calls ...string) {
	c.Helper()
	for _, call := range calls {
		c.output += "one more line of output\n"
		publishTranscriptTest(c.T, c.bridge, openCodeCard("root", call, "in_progress", c.output))
	}
}

func (c *cardDeltaTest) attach(token string, lastAck uint64, capabilities ...string) (net.Conn, *bufio.Reader) {
	c.Helper()
	conn, reader := attachTestClient(c.T, c.bridge, acpWireMessage{
		Capabilities: append([]string{acpWriterLeaseCapability, acpSharedAttachCapability}, capabilities...),
		ClientToken:  token, ReplayMode: testSharedReplayAll, LastAck: lastAck,
	})
	readTestAcpFrame(c.T, reader, conn)
	return conn, reader
}

// lines returns the next lines up to the newest event.
func (c *cardDeltaTest) lines(conn net.Conn, reader *bufio.Reader, after uint64) []string {
	c.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(testHangGuard))
	var lines []string
	for range c.bridge.nextSequence - after {
		line, err := reader.ReadString('\n')
		if err != nil {
			c.Fatal(err)
		}
		lines = append(lines, line)
	}
	return lines
}

// want returns what a client without the capability is sent after sequence.
func (c *cardDeltaTest) want(after uint64) []string {
	c.Helper()
	c.bridge.mu.Lock()
	defer c.bridge.mu.Unlock()
	var lines []string
	for _, event := range c.bridge.replay {
		if event.message.Sequence > after {
			lines = append(lines, cardTestLine(c.T, event.message))
		}
	}
	return lines
}

func (c *cardDeltaTest) checkRestored(app *cardTestApp, lines, want []string) {
	c.Helper()
	got := make([]string, len(lines))
	for index, line := range lines {
		got[index] = app.restore(line)
	}
	compareCardFrames(c.T, got, want)
}

func TestAcpCardDeltasGoToTheDevicesThatAsk(t *testing.T) {
	t.Parallel()
	c := newCardDeltaTest(t)
	start := c.bridge.nextSequence
	mac, macReader := c.attach(testTokenMac, start, acpCardDeltasCapability)
	iPad, iPadReader := c.attach(testTokenIPad, start)
	c.drained()
	for range 60 {
		c.step("build", "test")
	}
	want := c.want(start)
	plain := c.lines(iPad, iPadReader, start)
	for index := range plain {
		plain[index] = strings.TrimSuffix(plain[index], "\n")
	}
	compareCardFrames(t, plain, want)
	app := &cardTestApp{T: t}
	c.checkRestored(app, c.lines(mac, macReader, start), want)
	if app.deltas != len(want)-2 {
		t.Fatalf("%d of %d cards were sent as a change", app.deltas, len(want))
	}
	if got, all := app.parts+app.whole, len(strings.Join(want, "")); got > all/3 {
		t.Fatalf("sent %d bytes of %d", got, all)
	}
}

// A connection ends in the middle of a line, whole or a change. The bridge had
// put that line in its slot, and the app never saw the end of it.
func TestAcpCardDeltasStartAgainWithEachConnection(t *testing.T) {
	t.Parallel()
	for name, cut := range map[string]int{"in the first whole card": 0, "in a change": 5, "after a line": -1} {
		t.Run(name, func(t *testing.T) {
			c := newCardDeltaTest(t)
			start := c.bridge.nextSequence
			conn, reader := c.attach(testTokenMac, start, acpCardDeltasCapability)
			c.drained()
			for range 10 {
				c.step("build")
			}
			app, last := &cardTestApp{T: t}, start
			want := c.want(start)
			for index := range 8 {
				if index == cut {
					half := make([]byte, 200)
					if _, err := reader.Read(half); err != nil {
						t.Fatal(err)
					}
					break
				}
				line, err := reader.ReadString('\n')
				if err != nil {
					t.Fatal(err)
				}
				if app.restore(line) != want[index] {
					t.Fatalf("frame %d changed", index)
				}
				last++
			}
			_ = conn.Close()
			waitForSharedClients(t, c.bridge, 0)
			c.drained()
			c.step("build", "test")

			conn, reader = c.attach(testTokenMac, last, acpCardDeltasCapability)
			c.step("test", "build")
			lines := c.lines(conn, reader, last)
			if !strings.HasPrefix(lines[0], `{"card":{"slot":0,`) || strings.Contains(lines[0], `"parts"`) {
				t.Fatalf("the first card after the reconnect is %.200s", lines[0])
			}
			app = &cardTestApp{T: t}
			c.checkRestored(app, lines, c.want(last))
			if app.deltas != len(lines)-2 {
				t.Fatalf("%d of %d cards were sent as a change", app.deltas, len(lines))
			}
		})
	}
}

// The replay buffer empties copies that a newer one supersedes; they are sent
// as they are, and nothing builds on them.
func TestAcpCardDeltasBuildOnNoEmptiedCopy(t *testing.T) {
	t.Parallel()
	c := newCardReplayTest(t)
	card := func(step int) string { return strings.ReplaceAll(c.card(step), "xxxxxxxx", `xxxxxx\n`) }
	c.publish(card(1), card(2), card(3), card(4))
	c.want[1], c.want[2] = testCardID("root", "flow"), testCardID("root", "flow")
	c.check()
	conn, reader := c.attach(acpWireMessage{
		Capabilities: append(slices.Clone(cardTestShared.Capabilities), acpCardDeltasCapability), ClientToken: testTokenMac,
	}, c.acked)
	c.publish(card(5))
	delta := &cardDeltaTest{cardReplayTest: c}
	lines := delta.lines(conn, reader, c.acked)
	app := &cardTestApp{T: t}
	var got []string
	for _, line := range lines {
		var message acpWireMessage
		if err := json.Unmarshal([]byte(app.restore(line)), &message); err != nil {
			t.Fatal(err)
		}
		got = append(got, string(message.Data))
	}
	compareCardFrames(t, got, []string{card(1), testCardID("root", "flow"), testCardID("root", "flow"), card(4), card(5)})
	if app.deltas != 2 {
		t.Fatalf("%d cards were sent as a change, want the last two", app.deltas)
	}
}

// The relay to the app stops in the middle of a line when the app has not
// acknowledged enough. The rest follows later, on the same connection.
func TestAcpCardDeltasSurviveAStreamOutOfCredit(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.open("s1")
	client := &acpBridgeClient{cards: new(acpCardLines)}
	var sent bytes.Buffer
	var want []string
	output := cardTestOutput(2000)
	for step := range 200 {
		output += "one more line\n"
		message := cardTestMessage(uint64(step+1), testCard("root", fmt.Sprintf("call-%d", step%11), step, 60000))
		if step%2 == 0 {
			message = cardTestMessage(uint64(step+1), openCodeCard("root", fmt.Sprintf("call-%d", step%3), "in_progress", output))
		}
		if err := client.writeFrame(&sent, message); err != nil {
			t.Fatal(err)
		}
		want = append(want, cardTestLine(t, message))
	}
	if sent.Len() < 2*acpControlStreamWindowBytes {
		t.Fatalf("%d bytes do not fill the window", sent.Len())
	}
	go func() { _, _ = bridge.Write(sent.Bytes()) }()
	var received strings.Builder
	for unacked := 0; received.Len() < sent.Len(); {
		response := h.read()
		received.WriteString(response.Data)
		if unacked += response.Bytes; unacked >= acpControlStreamWindowBytes || received.Len() == sent.Len() {
			h.write(controlMessage{Type: "acp_stream_ack", Stream: "s1", Bytes: unacked})
			unacked = 0
		}
	}
	app := &cardTestApp{T: t}
	var got []string
	for line := range strings.Lines(received.String()) {
		got = append(got, app.restore(line))
	}
	compareCardFrames(t, got, want)
}

// The relay holds back a change in a tool's card as it does the whole card,
// while nobody looks at the app, and sends far fewer batches.
func TestAcpCardDeltasWaitWhileTheAppIsAway(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.openPaced("s1", time.Minute)
	client := &acpBridgeClient{cards: new(acpCardLines)}
	output, want := cardTestOutput(500), []string{}
	sent := 0
	send := func(kind string) {
		output += "one more line\n"
		data := strings.Replace(openCodeCard("root", "build", "in_progress", output), "tool_call_update", kind, 1)
		message := cardTestMessage(uint64(len(want)+1), data)
		var line bytes.Buffer
		if err := client.writeFrame(&line, message); err != nil {
			t.Fatal(err)
		}
		if delta := strings.Contains(line.String(), `"parts"`); delta != (len(want) > 0) {
			t.Fatalf("frame %d is a change: %v", len(want)+1, delta)
		}
		want = append(want, cardTestLine(t, message))
		h.fromBridge(bridge, line.String())
		sent += line.Len()
	}
	for range 70 {
		send("tool_call_update")
	}
	if responses := h.readUntilQuiet(100 * time.Millisecond); len(responses) != 0 {
		t.Fatalf("%d batches while the app is away", len(responses))
	}
	// What says that a tool started does not wait, and nothing overtakes the
	// rest.
	send("tool_call")
	received := ""
	for len(received) < sent {
		received += h.read().Data
	}
	app := &cardTestApp{T: t}
	var got []string
	for line := range strings.Lines(received) {
		got = append(got, app.restore(line))
	}
	compareCardFrames(t, got, want)
}

func BenchmarkAcpCardDelta(b *testing.B) {
	for _, size := range []int{30000, 64000} {
		output := cardTestOutput(4000)
		var messages []acpWireMessage
		for step := range 200 {
			messages = append(messages, cardTestMessage(uint64(step+1), testCard("root", "flow", 0, 0)))
			text, _ := json.Marshal(output[step*50 : step*50+size])
			data := strings.Replace(testCard("root", "flow", 0, 0), `"step 0 "`, string(text), 1)
			messages[step] = cardTestMessage(uint64(step+1), data)
		}
		for name, cards := range map[string]*acpCardLines{"whole": nil, "changes": new(acpCardLines)} {
			b.Run(fmt.Sprintf("%s-%d", name, size), func(b *testing.B) {
				client := &acpBridgeClient{cards: cards}
				sent := 0
				b.ReportAllocs()
				for index := 0; b.Loop(); index++ {
					var line bytes.Buffer
					if err := client.writeFrame(&line, messages[index%len(messages)]); err != nil {
						b.Fatal(err)
					}
					sent += line.Len()
				}
				b.ReportMetric(float64(sent)/float64(b.N), "wire-B/op")
			})
		}
	}
}
