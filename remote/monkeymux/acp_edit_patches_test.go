package main

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"net"
	"os"
	"slices"
	"strings"
	"testing"
)

type editTestCase struct {
	Name string `json:"name"`
	Old  string `json:"old"`
	New  string `json:"new"`
	// Hunks is empty where the whole texts go.
	Hunks string `json:"hunks"`
}

// editTestFixture is read by test/presentation/models/acp_edit_patch_test.dart
// too, which compares the hunks with those that the app finds itself.
const editTestFixture = "testdata/acp_edit_patches.json"

// editTestFile returns a file of lines, none of which is like another.
func editTestFile(lines int, end string) string {
	var file strings.Builder
	for line := range lines {
		fmt.Fprintf(&file, "line %d of the file%s", line, end)
	}
	return file.String()
}

func editTestCases() []editTestCase {
	file := editTestFile(40, "\n")
	windows := editTestFile(40, "\r\n")
	changed := func(text string, pairs ...string) string { return strings.NewReplacer(pairs...).Replace(text) }
	long := strings.Repeat("a word and ", 200)
	cases := []editTestCase{
		{Name: "one line", Old: file, New: changed(file, "line 20 of", "row 20 of")},
		{Name: "the first line", Old: file, New: "a new start\n" + file},
		{Name: "the first line is gone", Old: file, New: strings.TrimPrefix(file, "line 0 of the file\n")},
		{Name: "the last line", Old: file, New: file + "a new end\n"},
		{Name: "a last line without a line feed", Old: file, New: file + "a new end"},
		{Name: "the last line feed is gone", Old: file, New: strings.TrimSuffix(file, "\n")},
		{Name: "a last line feed is added", Old: strings.TrimSuffix(file, "\n"), New: file},
		{Name: "blank lines at the end", Old: file + "\n\n  \n", New: file + "\n\n\t\n"},
		{Name: "several hunks", Old: file, New: changed(file, "line 3 of", "row 3 of", "line 18 of the file\n", "", "line 33 of", "a\nb\nline 33 of")},
		{Name: "six lines between", Old: file, New: changed(file, "line 10 of", "row 10 of", "line 17 of", "row 17 of")},
		{Name: "seven lines between", Old: file, New: changed(file, "line 10 of", "row 10 of", "line 18 of", "row 18 of")},
		{Name: "carriage returns", Old: windows, New: changed(windows, "line 20 of", "row 20 of")},
		{Name: "a carriage return is gone", Old: windows, New: changed(windows, "line 20 of the file\r\n", "line 20 of the file\n")},
		{Name: "a carriage return in a line", Old: file, New: changed(file, "line 20 of", "one\rtwo\r+three")},
		{Name: "lines like headers", Old: changed(file, "line 20 of", "-- old", "line 21 of", "@@ -1,2 +3,4 @@"), New: changed(file, "line 20 of", "++ new", "line 21 of", "diff --git a/x b/x")},
		{Name: "lines that repeat", Old: file + strings.Repeat("{\n}\n\n", 6) + file, New: file + strings.Repeat("{\n}\n\n", 8) + "}\n" + file},
		{Name: "markup and other scripts", Old: file, New: changed(file, "line 20 of", "<a href=\"x\">\u00fc\u4e2d\U0001f600\u2028\\n</a> &", "line 30 of", "\t\x00\x1b[31m\x7f")},
		{Name: "a block is replaced", Old: file + editTestFile(5, " x\n") + file, New: file + "other\nlines\n" + file},
		{Name: "one line is long", Old: file + long + "\n" + file + file, New: file + "short\n" + file + file},
		// More lines than the search takes, but these need none.
		{Name: "many lines are added", Old: file + file, New: file + strings.Repeat("a\n", acpEditMaxChanges+44) + file},
		{Name: "many lines are gone", Old: file + strings.Repeat("a\n", acpEditMaxChanges+44) + file, New: file + file},
		{Name: "many lines are replaced", Old: file + strings.Repeat("a\n", acpEditMaxChanges) + file, New: file + "b\n" + file},

		{Name: "one huge line", Old: long + "a" + long, New: long + "b" + long},
		{Name: "a new file", Old: "", New: file},
		{Name: "an emptied file", Old: file, New: ""},
		{Name: "no change", Old: file, New: file},
		{Name: "another file", Old: file, New: strings.ToUpper(file)},
		{Name: "a small file", Old: "a\nb\n", New: "a\nc\n"},
	}
	// Few different lines, so that many answers are right.
	random := rand.New(rand.NewPCG(4, 390))
	for number := range 24 {
		var old, now []string
		for range 30 + random.IntN(40) {
			old = append(old, []string{"", "}", "\treturn nothing", "\tone more thing", "\tand another one"}[random.IntN(5)])
		}
		for _, line := range old {
			switch random.IntN(40) {
			case 0:
			case 1:
				now = append(now, line, "}")
			case 2:
				now = append(now, "\treturn nothing")
			default:
				now = append(now, line)
			}
		}
		cases = append(cases, editTestCase{
			Name: fmt.Sprintf("random %d", number), Old: strings.Join(old, "\n"), New: strings.Join(now, "\n"),
		})
	}
	return cases
}

func TestAcpEditHunksMakeTheNewFile(t *testing.T) {
	t.Parallel()
	cases := editTestCases()
	whole := 0
	for index := range cases {
		test := &cases[index]
		test.Hunks = acpEditHunks(test.Old, test.New)
		if test.Hunks == "" {
			whole++
			continue
		}
		if made, ok := applyAcpEditHunks(test.Old, test.Hunks); !ok || made != test.New {
			t.Errorf("%s: %q does not make the new file", test.Name, test.Hunks)
		}
	}
	if whole > 9 {
		t.Errorf("%d of %d files go whole", whole, len(cases))
	}
	fixture, err := json.MarshalIndent(cases, "", " ")
	if err != nil {
		t.Fatal(err)
	}
	fixture = append(fixture, '\n')
	if os.Getenv("UPDATE_EDIT_FIXTURE") != "" {
		if err := os.WriteFile(editTestFixture, fixture, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	want, err := os.ReadFile(editTestFixture)
	if err != nil {
		t.Fatal(err)
	}
	if strings.ReplaceAll(string(want), "\r\n", "\n") != string(fixture) {
		t.Fatal("the hunks changed. Run this test with UPDATE_EDIT_FIXTURE=1, and then the app's.")
	}
}

func TestAcpEditHunksRefuseWhatDoesNotFit(t *testing.T) {
	t.Parallel()
	file := editTestFile(40, "\n")
	hunks := acpEditHunks(file, strings.Replace(file, "line 20 of", "row 20 of", 1))
	for name, bad := range map[string][2]string{
		"another file":    {strings.Replace(file, "line 19 of", "row 19 of", 1), hunks},
		"a moved change":  {"one line more\n" + file, hunks},
		"a wrong place":   {file, strings.Replace(hunks, "+18,7", "+19,7", 1)},
		"a missing line":  {file, strings.TrimSuffix(hunks, " line 23 of the file\n")},
		"past the end":    {"line 0 of the file\n", hunks},
		"no hunk at all":  {file, "something else\n"},
		"a wrong count":   {file, strings.Replace(hunks, "-18,7", "-18,9", 1)},
		"an empty string": {file, ""},
	} {
		if made, ok := applyAcpEditHunks(bad[0], bad[1]); ok {
			t.Errorf("%s made %q", name, made)
		}
	}
	lines := strings.Split(editTestFile(3000, "\n"), "\n")
	for changes, fits := range map[int]bool{acpEditMaxChanges / 2: true, acpEditMaxChanges/2 + 1: false} {
		now := slices.Clone(lines)
		for change := range changes {
			now[20*change] = "x"
		}
		if _, ok := acpEditSteps(lines, now); ok != fits {
			t.Errorf("%d lines that changed: %t", changes, ok)
		}
	}
	many := strings.Repeat("\n", acpEditMaxLines/2)
	if hunks := acpEditHunks(many+"a", many+"b"); hunks == "" {
		t.Error("a file of as many lines as are taken went whole")
	}
	if hunks := acpEditHunks(many+"a", many+"\nb"); hunks != "" {
		t.Errorf("a file of too many lines: %q", hunks)
	}
	// Lines that fit in many places, all of which the search tries.
	repeats := func(changed int) string {
		var file strings.Builder
		for line := range 40_000 {
			if line%800 == changed {
				fmt.Fprintf(&file, "changed %d\n", line)
			} else {
				fmt.Fprintf(&file, "%d\n", line%2)
			}
		}
		return file.String()
	}
	if hunks := acpEditHunks(repeats(0), repeats(400)); hunks != "" {
		t.Errorf("a long search ended with %.100q", hunks)
	}
	// What the app would cut goes whole, so that it says so.
	large := editTestFile(4000, "\n")
	for bytes, fits := range map[int]bool{acpEditMaxHunks - 200: true, acpEditMaxHunks: false} {
		if hunks := acpEditHunks(large+"a", large+strings.Repeat("x", bytes)); (hunks != "") != fits {
			t.Errorf("a changed line of %d bytes: %d bytes of hunks", bytes, len(hunks))
		}
	}
	for bytes, fits := range map[int]bool{acpEditMaxContext: true, acpEditMaxContext + 1: false} {
		beside := large + strings.Repeat("x", bytes) + "\n"
		if hunks := acpEditHunks(beside+"a", beside+"b"); (hunks != "") != fits {
			t.Errorf("a line of %d bytes beside a change: %d bytes of hunks", bytes, len(hunks))
		}
	}
	for name, text := range map[string]string{"half a character": "\xff", "a replaced character": "\ufffd"} {
		if hunks := acpEditHunks(file, file+text); hunks != "" {
			t.Errorf("%s: %q", name, hunks)
		}
	}
}

// editTestUpdate is an edit of a file of about 50 KB as an agent sends it.
func editTestUpdate(t testing.TB, number int) string {
	t.Helper()
	file := editTestFile(2000, "\n")
	return historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
		`"toolCallId":"t%d","rawOutput":{"ratio":1.50,"big":12345678901234567890},"status":"completed","content":[`+
			`{"type":"content","content":{"type":"text","text":"<done> & dusted"}},`+
			`{"type":"diff","path":"/src/file%d.go","_meta":{"kind":"update"},"oldText":%q,"newText":%q}]`,
		number, number, file, strings.Replace(file, "line 1000 of", fmt.Sprintf("row %d of", number), 1)))
}

// checkEditTestPatch checks that frame is editTestUpdate(number) with a patch.
func checkEditTestPatch(t *testing.T, frame json.RawMessage, number int) {
	t.Helper()
	want := historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
		`"toolCallId":"t%d","rawOutput":{"ratio":1.50,"big":12345678901234567890},"status":"completed","content":[`+
			`{"type":"content","content":{"type":"text","text":"<done> & dusted"}},`+
			`{"type":"diff","path":"/src/file%d.go","_meta":{"kind":"update"},"patch":{"format":"monkeymux_hunks","text":%q}}]`,
		number, number, "@@ -998,7 +998,7 @@\n line 997 of the file\n line 998 of the file\n line 999 of the file\n"+
			fmt.Sprintf("-line 1000 of the file\n+row %d of the file\n", number)+
			" line 1001 of the file\n line 1002 of the file\n line 1003 of the file\n"))
	if got := editTestSorted(t, string(frame)); got != editTestSorted(t, want) {
		t.Fatalf("frame = %.3000s\nwant %s", got, want)
	}
	if strings.Contains(string(frame), `\u003c`) || !strings.Contains(string(frame), "1.50") {
		t.Fatalf("other fields changed: %s", frame)
	}
}

// editTestSorted returns a JSON text with its fields in order.
func editTestSorted(t *testing.T, text string) string {
	t.Helper()
	decoder := json.NewDecoder(strings.NewReader(text))
	decoder.UseNumber()
	var value any
	if err := decoder.Decode(&value); err != nil {
		t.Fatalf("%v: %.300s", err, text)
	}
	sorted, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return string(sorted)
}

func attachEditTest(t *testing.T, bridge *acpBridge, token string, lastAck uint64, capabilities ...string) (net.Conn, *bufio.Reader) {
	t.Helper()
	conn, reader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: append([]string{acpWriterLeaseCapability, acpSharedAttachCapability}, capabilities...),
		ClientToken:  token, ReplayMode: testSharedReplayAll, LastAck: lastAck,
	})
	readTestAcpFrame(t, reader, conn)
	return conn, reader
}

func TestAcpEditPatchesGoToTheDevicesThatAsk(t *testing.T) {
	t.Parallel()
	bridge := newHistoryTestBridge(t)
	start := bridge.nextSequence
	mac, macReader := attachEditTest(t, bridge, testTokenMac, start, acpEditPatchesCapability)
	iPad, iPadReader := attachEditTest(t, bridge, testTokenIPad, start)
	const permission = `{"jsonrpc":"2.0","id":"ask","method":"session/request_permission","params":{"sessionId":"root","options":[],"toolCall":`
	whole := make([]string, 0, 7)
	for number := range 6 {
		whole = append(whole, editTestUpdate(t, number))
	}
	update := acpFields(acpFields(json.RawMessage(whole[0]))["params"])["update"]
	whole = append(whole, permission+string(update)+"}}")
	sent := 0
	for number, raw := range whole {
		publishTranscriptTest(t, bridge, raw)
		if got := readTestAcpFrame(t, iPadReader, iPad); string(got.Data) != raw {
			t.Fatalf("a device that did not ask was sent %.300s", got.Data)
		}
		got := readTestAcpFrame(t, macReader, mac)
		if number == 6 {
			if string(got.Data) != raw {
				t.Fatalf("a request for permission was changed: %.300s", got.Data)
			}
			break
		}
		checkEditTestPatch(t, got.Data, number)
		sent += len(got.Data)
	}
	if all := len(whole[0]) * 6; sent > all/50 {
		t.Fatalf("sent %d bytes of %d", sent, all)
	}

	// What the bridge keeps is what the agent sent.
	bridge.mu.Lock()
	for index, event := range bridge.replay[len(bridge.replay)-7:] {
		if string(event.message.Data) != whole[index] {
			t.Errorf("the buffer has %.300s", event.message.Data)
		}
	}
	bridge.mu.Unlock()

	// A device that comes back gets the patches that were already made.
	made := len(bridge.edits.order)
	first := &bridge.edits.patched(json.RawMessage(whole[0]))[0]
	back, backReader := attachEditTest(t, bridge, "phone-process-token-0009", start, acpEditPatchesCapability)
	for number := range 6 {
		checkEditTestPatch(t, readTestAcpFrame(t, backReader, back).Data, number)
	}
	if again := &bridge.edits.patched(json.RawMessage(whole[0]))[0]; again != first || made != len(whole) || len(bridge.edits.order) != made {
		t.Fatalf("%d patches were made, and %d after a replay", made, len(bridge.edits.order))
	}
}

// The bridge writes several messages at once to a client without writer_lease.
func TestAcpEditPatchesGoToAClientWithoutLease(t *testing.T) {
	t.Parallel()
	bridge := newHistoryTestBridge(t)
	conn, reader := attachTestClient(t, bridge, acpWireMessage{
		Capabilities: []string{acpEditPatchesCapability}, LastAck: bridge.nextSequence,
	})
	readTestAcpFrame(t, reader, conn)
	// The first is not read before the others wait in the queue.
	for number := range 6 {
		publishTranscriptTest(t, bridge, editTestUpdate(t, number))
	}
	for number := range 6 {
		checkEditTestPatch(t, readTestAcpFrame(t, reader, conn).Data, number)
	}
}

func TestAcpEditPatchesGoWithTheHistory(t *testing.T) {
	t.Parallel()
	bridge := newHistoryTestBridge(t)
	publishTranscriptTest(t, bridge, historyTestText("user_message_chunk", "u", "edit"))
	const edits = 40
	for number := range edits {
		publishTranscriptTest(t, bridge, editTestUpdate(t, number))
	}
	for _, takes := range []bool{false, true} {
		capabilities := []string{"transcript_tail", acpHistoryPagesCapability}
		if takes {
			capabilities = append(capabilities, acpEditPatchesCapability)
		}
		conn, reader := attachTestClient(t, bridge, acpWireMessage{ReplayMode: "pending", Capabilities: capabilities})
		readTestAcpFrame(t, reader, conn)
		var frames []json.RawMessage
		for frame := readTestAcpFrame(t, reader, conn); frame.Type != "replay_end"; frame = readTestAcpFrame(t, reader, conn) {
			frames = append(frames, frame.Data)
		}
		request := func(fields string) acpHistoryReply {
			t.Helper()
			if err := writeAcpWireFrame(conn, acpWireMessage{Version: acpBridgeProtocolVersion, Type: "history",
				Data: json.RawMessage(`{"ref":1,"sessionId":"root",` + fields + `}`)}); err != nil {
				t.Fatal(err)
			}
			var answer struct{ Body []byte }
			var reply acpHistoryReply
			if err := json.Unmarshal(readTestAcpFrame(t, reader, conn).Data, &answer); err != nil {
				t.Fatal(err)
			}
			body, err := gzip.NewReader(bytes.NewReader(answer.Body))
			if err != nil || json.NewDecoder(body).Decode(&reply) != nil {
				t.Fatalf("no answer: %v", err)
			}
			return reply
		}
		index := request(`"op":"index"`)
		atOnce, pages := len(frames), 0
		for before, first := index.Prompts[0].Start+uint64(edits+1-atOnce), false; !first; pages++ {
			page := request(fmt.Sprintf(`"op":"page","epoch":%d,"before":%d`, index.Epoch, before))
			frames = append(page.Frames, frames...)
			before, first = page.From, page.First
		}
		if len(frames) != edits+1 || atOnce < 2 || pages < 2 {
			t.Fatalf("%d frames, %d of them at once, and %d pages", len(frames), atOnce, pages)
		}
		for number, frame := range frames[1:] {
			if takes {
				checkEditTestPatch(t, frame, number)
			} else if string(frame) != editTestUpdate(t, number) {
				t.Fatalf("frame %d = %.300s", number, frame)
			}
		}
	}
}

func TestAcpEditPatchesLeaveOtherFramesAlone(t *testing.T) {
	t.Parallel()
	edit := editTestUpdate(t, 1)
	changed := func(old, now string) string {
		t.Helper()
		if strings.Count(edit, old) != 1 {
			t.Fatalf("%d of %q", strings.Count(edit, old), old)
		}
		return strings.Replace(edit, old, now, 1)
	}
	for name, raw := range map[string]string{
		"another method": changed(`"session/update"`, `"session/other"`),
		"another update": changed(`"tool_call_update"`, `"tool_call_content_chunk"`),
		"another type":   changed(`"type":"diff"`, `"type":"other"`),
		"a patch":        changed(`"type":"diff"`, `"type":"diff","patch":{"text":"@@"}`),
		"changes":        changed(`"type":"diff"`, `"type":"diff","changes":[]`),
		"no list":        changed(`"content":[`, `"content":1,"other":[`),
		"no old text":    changed(`"oldText":"`, `"oldText":null,"was":"`),
		"no new text":    changed(`"newText":"`, `"newText":7,"is":"`),
		"not JSON":       edit + "}",
	} {
		var edits acpEditPatches
		data := json.RawMessage(raw)
		if got := edits.patched(data); &got[0] != &data[0] {
			t.Errorf("%s: %.300s", name, got)
		}
	}
	// Every pair in one update is looked at by itself.
	var edits acpEditPatches
	two := changed(`{"type":"diff"`, `{"type":"diff","path":"/new","oldText":null,"newText":"all\nnew"},{"type":"diff"`)
	got := edits.patched(json.RawMessage(two))
	if len(got) > len(two)/50 || !strings.Contains(string(got), `"newText":"all\nnew"`) {
		t.Fatalf("two files: %.500s", got)
	}
}

func TestAcpEditPatchesKeepABoundedNumber(t *testing.T) {
	t.Parallel()
	var edits acpEditPatches
	file := editTestFile(800, "\n")
	for number := range acpEditKeptEvents + 20 {
		text, _ := json.Marshal(strings.Replace(file, "line 400 of", fmt.Sprintf("row %d %s", number, strings.Repeat("x", 9000)), 1))
		was, _ := json.Marshal(file)
		edits.patched(json.RawMessage(historyTestUpdate("root", "tool_call", fmt.Sprintf(
			`"toolCallId":"t","content":[{"type":"diff","path":"/f","oldText":%s,"newText":%s}]`, was, text))))
		size := 0
		for _, data := range edits.kept {
			size += len(data)
		}
		if len(edits.kept) != len(edits.order) || size != edits.bytes || size > acpEditKeptBytes {
			t.Fatalf("%d kept, %d in order, %d bytes for %d", len(edits.kept), len(edits.order), edits.bytes, size)
		}
	}
	if len(edits.kept) < 100 || len(edits.kept) > acpEditKeptBytes/9000 {
		t.Fatalf("%d are kept", len(edits.kept))
	}
	for number := range acpEditKeptEvents + 20 {
		edits.patched(json.RawMessage(fmt.Sprintf(`{"oldText":%d,"x":%q}`, number, strings.Repeat("x", acpEditMinBytes))))
	}
	if len(edits.kept) != acpEditKeptEvents || edits.bytes != 0 {
		t.Fatalf("%d are kept, with %d bytes", len(edits.kept), edits.bytes)
	}
}

func BenchmarkAcpEditPatch(b *testing.B) {
	repeats := func(changed int) string {
		var file strings.Builder
		for line := range acpEditMaxLines/2 - 1 {
			if line%1000 == changed {
				fmt.Fprintf(&file, "changed %d\n", line)
			} else {
				fmt.Fprintf(&file, "%d\n", line%2)
			}
		}
		return file.String()
	}
	for name, pair := range map[string][2]string{
		"50KB":  {editTestFile(2000, "\n"), strings.Replace(editTestFile(2000, "\n"), "line 1000 of", "row", 1)},
		"1MB":   {editTestFile(40000, "\n"), strings.Replace(editTestFile(40000, "\n"), "line 1000 of", "row", 1)},
		"worst": {repeats(0), repeats(500)},
	} {
		b.Run(name, func(b *testing.B) {
			for b.Loop() {
				acpEditHunks(pair[0], pair[1])
			}
		})
	}
}
