package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"math/rand/v2"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// latePictureTestImage returns a PNG that no compression makes smaller, in
// base64: three bytes for a pixel.
func latePictureTestImage(t *testing.T, seed uint64, width, height int) string {
	t.Helper()
	random := rand.New(rand.NewPCG(seed, seed))
	picture := image.NewNRGBA(image.Rect(0, 0, width, height))
	for y := range height {
		for x := range width {
			picture.Set(x, y, color.NRGBA{uint8(random.Uint32()), uint8(random.Uint32()), uint8(random.Uint32()), 255})
		}
	}
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, picture); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(encoded.Bytes())
}

func latePictureTestBlock(data string) string {
	return fmt.Sprintf(`{"type":"image","mimeType":"image/png","data":%q}`, data)
}

func latePictureTestTool(session, id string, pictures ...string) string {
	blocks := make([]string, len(pictures))
	for index, picture := range pictures {
		blocks[index] = `{"type":"content","content":` + latePictureTestBlock(picture) + `}`
	}
	return historyTestUpdate(session, "tool_call_update",
		fmt.Sprintf(`"toolCallId":%q,"status":"completed","content":[%s]`, id, strings.Join(blocks, ",")))
}

// latePictureTestMarks returns the marks in JSON, in their order.
func latePictureTestMarks(t *testing.T, data []byte) []acpPictureMark {
	t.Helper()
	var marks []acpPictureMark
	for rest := data; ; {
		_, after, found := bytes.Cut(rest, []byte(`"`+acpLatePictureField+`":`))
		if !found {
			return marks
		}
		var mark acpPictureMark
		if err := json.NewDecoder(bytes.NewReader(after)).Decode(&mark); err != nil {
			t.Fatal(err)
		}
		marks = append(marks, mark)
		rest = after
	}
}

// latePictureTestLoad asks for a picture in pieces, and returns "" if it is
// gone.
func latePictureTestLoad(t *testing.T, attach historyTestAttach, mark acpPictureMark, limit int) string {
	t.Helper()
	var text strings.Builder
	for text.Len() < mark.Size {
		piece := latePictureTestPiece(attach, "root", mark, text.Len(), limit)
		if piece == nil || piece.Gone {
			return ""
		}
		if piece.Data == "" || limit > 0 && len(piece.Data) > limit {
			t.Fatalf("a piece has %d bytes", len(piece.Data))
		}
		text.WriteString(piece.Data)
	}
	return text.String()
}

func latePictureTestPiece(attach historyTestAttach, session string, mark acpPictureMark, offset, limit int) *acpPicturePiece {
	return attach.request(acpHistoryRequest{Op: "picture", SessionID: session, Picture: acpPictureRequest{
		Hash: mark.Hash, Size: mark.Size, At: mark.At, Offset: offset, Limit: limit,
	}}).Picture
}

// latePictureTestFill puts pictures where their marks are.
func latePictureTestFill(t *testing.T, attach historyTestAttach, frame []byte) any {
	t.Helper()
	var decoded any
	if err := json.Unmarshal(frame, &decoded); err != nil {
		t.Fatal(err)
	}
	marks := latePictureTestMarks(t, frame)
	var fill func(any)
	fill = func(value any) {
		switch value := value.(type) {
		case []any:
			for _, item := range value {
				fill(item)
			}
		case map[string]any:
			if named, ok := value[acpLatePictureField].(map[string]any); ok {
				index := slices.IndexFunc(marks, func(m acpPictureMark) bool { return m.Hash == named["hash"] })
				if value["data"] != "" {
					t.Error("a marked picture still has data")
				}
				value["data"] = latePictureTestLoad(t, attach, marks[index], 10_000)
				delete(value, acpLatePictureField)
			}
			for _, item := range value {
				fill(item)
			}
		}
	}
	fill(decoded)
	return decoded
}

func TestAcpPicturesComeAfterTheWords(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	screenshot := latePictureTestImage(t, 1, 130, 90)
	first, second := latePictureTestImage(t, 2, 200, 60), latePictureTestImage(t, 3, 60, 200)
	small := latePictureTestImage(t, 4, 20, 20)
	escaped := strings.ReplaceAll(first, "/", `\/`)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "user_message_chunk",
		`"messageId":"u","content":`+latePictureTestBlock(screenshot)))
	publishTranscriptTest(t, bridge, historyTestText("user_message_chunk", "u", "What is wrong here?"))
	publishTranscriptTest(t, bridge, latePictureTestTool("root", "t1", first, small, second))
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update",
		`"toolCallId":"t2", "content" : [ {"content":{"data":"`+escaped+`" , "type":"image","mimeType":"image/png"},"type":"content"} ]`))
	// What the agent says is read with its pictures.
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "agent_message_chunk",
		`"messageId":"a","content":`+latePictureTestBlock(second)))
	// Only the raw output has this one.
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update",
		`"toolCallId":"t3","content":[{"type":"content","content":{"type":"text","text":"\"image\""}}],"rawOutput":{"type":"image","data":"`+first+`"}`))
	publishTranscriptTest(t, bridge, historyTestText("agent_message_chunk", "b", "The button is missing."))

	whole := attachHistoryTest(t, bridge)
	older := whole.request(acpHistoryRequest{Op: "page", Epoch: whole.request(acpHistoryRequest{Op: "index"}).Epoch})
	for _, frames := range [][]json.RawMessage{whole.frames, older.Frames} {
		if marks := latePictureTestMarks(t, bytes.Join(rawFrames(frames), nil)); len(frames) == 0 || len(marks) != 0 {
			t.Fatalf("an older view got %d marks in %d frames", len(marks), len(frames))
		}
	}
	late := attachHistoryTest(t, bridge, acpLatePicturesCapability)
	page := late.request(acpHistoryRequest{Op: "page", Epoch: late.request(acpHistoryRequest{Op: "index"}).Epoch})
	for name, frames := range map[string][]json.RawMessage{"attach": late.frames, "page": page.Frames} {
		var marks []acpPictureMark
		for _, frame := range frames {
			marks = append(marks, latePictureTestMarks(t, frame)...)
		}
		if len(marks) != 4 {
			t.Fatalf("%s: %d marks, want 4", name, len(marks))
		}
		for index, want := range []struct {
			text          string
			width, height int
		}{{screenshot, 130, 90}, {first, 200, 60}, {second, 60, 200}, {first, 200, 60}} {
			if mark := marks[index]; mark.Hash != acpPictureHash(want.text) || mark.Size != len(want.text) ||
				mark.Width != want.width || mark.Height != want.height {
				t.Errorf("%s: mark %d = %+v", name, index, mark)
			}
		}
		if len(frames) != len(whole.frames) {
			t.Fatalf("%s: %d frames, want %d", name, len(frames), len(whole.frames))
		}
		for index, frame := range frames {
			var want any
			if err := json.Unmarshal(whole.frames[index], &want); err != nil {
				t.Fatal(err)
			}
			if len(latePictureTestMarks(t, frame)) == 0 {
				if name == "attach" && !bytes.Equal(frame, whole.frames[index]) {
					t.Errorf("%s: frame %d without a mark was changed", name, index)
				}
			}
			if !reflect.DeepEqual(latePictureTestFill(t, late, frame), want) {
				t.Errorf("%s: frame %d is not what it was", name, index)
			}
		}
	}
}

func rawFrames(frames []json.RawMessage) [][]byte {
	raw := make([][]byte, len(frames))
	for index, frame := range frames {
		raw[index] = frame
	}
	return raw
}

func TestAcpHistoryPageBudgetsPictureMarks(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	// A single message cannot be split across pages. Its images together
	// exceed the wire budget, but their marks easily fit.
	const count = 14
	picture := func(i int) string { return strings.Repeat(string(rune('A'+i)), 900*1024) }
	for i := range count {
		publishTranscriptTest(t, bridge, historyTestUpdate("root", "user_message_chunk",
			fmt.Sprintf(`"messageId":"pictures","content":{"type":"image","mimeType":"image/png","data":%q}`, picture(i))))
	}
	attach := attachHistoryTest(t, bridge, acpLatePicturesCapability)
	epoch := attach.request(acpHistoryRequest{Op: "index", SessionID: "root"}).Epoch
	page := attach.request(acpHistoryRequest{Op: "page", SessionID: "root", Epoch: epoch})
	data := bytes.Join(rawFrames(page.Frames), nil)
	marks := latePictureTestMarks(t, data)
	if len(marks) != count || bytes.Contains(data, []byte(acpHistoryLeftOutNote)) || len(data) > acpHistoryPageMaxBytes {
		t.Fatalf("page of %d bytes has %d of %d marks", len(data), len(marks), count)
	}
	for i, mark := range marks {
		if mark.Hash != acpPictureHash(picture(i)) {
			t.Fatalf("wrong mark for picture %d", i)
		}
	}
	for _, i := range []int{0, count - 1} {
		if got := latePictureTestLoad(t, attach, marks[i], acpLatePicturePieceBytes); got != picture(i) {
			t.Errorf("could not restore picture %d, got %d bytes", i, len(got))
		}
	}
}

func TestAcpPictureSentTwiceComesOnce(t *testing.T) {
	picture, other := latePictureTestImage(t, 1, 130, 90), latePictureTestImage(t, 2, 130, 90)
	data := historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
		`"toolCallId":"t","content":[{"type":"content","content":%s}],"rawOutput":[{"type":"image","source":{"data":%q}},{"data":%q}]`,
		latePictureTestBlock(picture), picture, other))
	marked := string(acpWithPicturesLate(json.RawMessage(data), 7, false))
	marks := latePictureTestMarks(t, []byte(marked))
	if len(marks) != 1 || marks[0].At != 7 {
		t.Fatalf("marks = %+v", marks)
	}
	if strings.Contains(marked, picture) || !strings.Contains(marked, `"rawOutput":[{"type":"image","source":{"data":""}},{"data":"`+other+`"}]`) {
		t.Error("the raw output does not have just the picture left out that is in the content")
	}
}

func TestAcpRawPictureCopiesWithDifferentEscapes(t *testing.T) {
	picture := strings.Repeat("AB/C", 8192)
	plain := fmt.Sprintf("%q", picture)
	escaped := strings.ReplaceAll(plain, "/", `\/`)
	unicode := strings.ReplaceAll(plain, "/", `\u002F`)
	for _, content := range []string{plain, escaped, unicode} {
		// A key is not a copy of an image, even when the strings match.
		raw := `{` + content + ` :[` + escaped + `,{"copy":` + plain + `},` + unicode + `],"other":"prefix` + picture + `"}`
		data := historyTestUpdate("root", "tool_call_update",
			`"toolCallId":"t","content":[{"type":"image","data":`+content+`}],"rawOutput":`+raw)
		marked := acpWithPicturesLate(json.RawMessage(data), 7, false)
		want := `"rawOutput":{` + content + ` :["",{"copy":""},""],"other":"prefix` + picture + `"}`
		if !json.Valid(marked) || !bytes.Contains(marked, []byte(want)) {
			t.Errorf("did not drop just the matching picture values for encoding %.12s", content)
		}
	}
}

// A view that comes back is sent what it missed as the events they were.
func TestAcpReturningViewGetsMissedPicturesLate(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	last := bridge.snapshot().NextSequence
	picture := latePictureTestImage(t, 1, 130, 90)
	missed := []string{
		historyTestUpdate("root", "user_message_chunk", `"messageId":"u","content":`+latePictureTestBlock(picture)),
		latePictureTestTool("root", "t1", picture),
		// The transcript has no entry of this size, so nobody could ask for it.
		latePictureTestTool("root", "t2", latePictureTestImage(t, 2, 600, 440)),
	}
	if len(missed[2]) < acpTranscriptEntryMaxBytes {
		t.Fatalf("the large event has only %d bytes", len(missed[2]))
	}
	for _, event := range missed {
		publishTranscriptTest(t, bridge, event)
	}
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		LastAck: last, Capabilities: []string{acpHistoryPagesCapability, acpLatePicturesCapability},
	})
	readTestAcpFrame(t, reader, peer)
	next := func() acpWireMessage {
		for {
			if frame := readTestAcpFrame(t, reader, peer); frame.Type == "output" {
				return frame
			}
		}
	}
	for index, event := range missed {
		frame := next()
		marks := latePictureTestMarks(t, frame.Data)
		if index != 1 {
			if string(frame.Data) != event {
				t.Errorf("event %d was changed", index)
			}
		} else if len(marks) != 1 || marks[0].Hash != acpPictureHash(picture) || marks[0].At != frame.Sequence {
			t.Errorf("marks of event %d = %+v", index, marks)
		}
	}
	live := latePictureTestTool("root", "t3", picture)
	go bridge.publish("output", json.RawMessage(live), "", nil)
	if frame := next(); string(frame.Data) != live {
		t.Error("a live event was changed")
	}
}

func TestAcpPictureIsOnlySentToItsConversation(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	mark := func(session, id string, seed uint64) acpPictureMark {
		t.Helper()
		picture := latePictureTestImage(t, seed, 130, 90)
		publishTranscriptTest(t, bridge, latePictureTestTool(session, id, picture))
		return acpMarkOf(picture, bridge.snapshot().NextSequence)
	}
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "subagent_update",
		`"sessionId":"child","title":"child","state":{"state":"running"}`))
	own, childs := mark("root", "t1", 1), mark("child", "t2", 2)
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"other","method":"session/load","params":{"sessionId":"other"}}`)
	others := mark("other", "t3", 3)
	if !latePictureTestPiece(attachHistoryTest(t, bridge, acpLatePicturesCapability), "other", others, 0, 0).Gone {
		t.Error("got a picture of a load that has not succeeded")
	}
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"other","result":{}}`)

	said := latePictureTestImage(t, 4, 130, 90)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "agent_message_chunk",
		`"messageId":"a","content":`+latePictureTestBlock(said)))
	raw := latePictureTestImage(t, 5, 130, 90)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update",
		`"toolCallId":"t4","content":[],"rawOutput":`+latePictureTestBlock(raw)))
	attach := attachHistoryTest(t, bridge, acpLatePicturesCapability)

	for _, test := range []struct {
		name    string
		session string
		mark    acpPictureMark
		offset  int
		gone    bool
	}{
		{"its own", "root", own, 0, false},
		{"its subagent's", "root", childs, 0, false},
		{"another conversation's", "root", others, 0, true},
		{"its own, asked for by another conversation", "other", own, 0, true},
		{"the other's own", "other", others, 0, false},
		{"its parent's", "child", own, 0, true},
		{"another hash", "root", acpPictureMark{Hash: others.Hash, Size: own.Size, At: own.At}, 0, true},
		{"no hash", "root", acpPictureMark{Size: own.Size, At: own.At}, 0, true},
		{"another length", "root", acpPictureMark{Hash: own.Hash, Size: own.Size - 1, At: own.At}, 0, true},
		{"no length", "root", acpPictureMark{Hash: own.Hash, At: own.At}, 0, true},
		{"a wrong hint", "root", acpPictureMark{Hash: own.Hash, Size: own.Size, At: childs.At}, 0, false},
		{"before its start", "root", own, -1, true},
		{"after its end", "root", own, own.Size, true},
		{"what is never marked: the agent's words", "root", acpMarkOf(said, 0), 0, true},
		{"what is never marked: raw output", "root", acpMarkOf(raw, 0), 0, true},
	} {
		piece := latePictureTestPiece(attach, test.session, test.mark, test.offset, 0)
		if piece == nil || piece.Gone != test.gone || (piece.Data == "") != test.gone {
			t.Errorf("%s: gone = %v", test.name, piece == nil || piece.Gone)
		}
	}
	// A picture that is half loaded does not go to another conversation either.
	if piece := latePictureTestPiece(attach, "root", own, 0, 1000); len(piece.Data) != 1000 {
		t.Fatalf("a piece has %d bytes", len(piece.Data))
	}
	if !latePictureTestPiece(attach, "other", own, 1000, 1000).Gone {
		t.Error("another conversation got the rest")
	}
}

func TestAcpPictureIsGoneWithItsMessage(t *testing.T) {
	const limit = 10_000
	for _, test := range []struct {
		name string
		gone bool
		do   func(*testing.T, *acpBridge, string)
	}{
		{"nothing", false, func(*testing.T, *acpBridge, string) {}},
		{"moved to a file", false, func(t *testing.T, bridge *acpBridge, _ string) {
			publishHistoryTurns(t, bridge, 10, 120, 100*1024)
			if entry := latePictureTestEntry(bridge); entry == nil || entry.spilled.file == nil {
				t.Fatal("the picture is still in memory")
			}
		}},
		{"past the transcript's limits", true, func(t *testing.T, bridge *acpBridge, _ string) {
			bridge.mu.Lock()
			bridge.transcript.spillFailed = true
			bridge.mu.Unlock()
			publishHistoryTurns(t, bridge, 10, 120, 100*1024)
			if latePictureTestEntry(bridge) != nil {
				t.Fatal("the picture is still there")
			}
		}},
		{"rewound", true, func(t *testing.T, bridge *acpBridge, _ string) {
			publishTranscriptTest(t, bridge, rewindTestRewound("c1"))
		}},
		{"rewound, and shown once more", false, func(t *testing.T, bridge *acpBridge, picture string) {
			publishTranscriptTest(t, bridge, rewindTestRewound("c1"))
			publishTranscriptTest(t, bridge, latePictureTestTool("root", "again", picture))
		}},
		{"replaced by a load", true, func(t *testing.T, bridge *acpBridge, _ string) {
			trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
			publishHistoryTurns(t, bridge, 0, 2, 10)
			publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			bridge := newHistoryTestBridge(t)
			publishHistoryTurns(t, bridge, 0, 2, 10)
			publishHistoryCursors(t, bridge, 0, 2)
			picture := latePictureTestImage(t, 1, 130, 90)
			publishTranscriptTest(t, bridge, latePictureTestTool("root", "shot", picture))
			attach := attachHistoryTest(t, bridge, acpLatePicturesCapability)
			mark := latePictureTestMarks(t, bytes.Join(rawFrames(attach.frames), nil))[0]
			if piece := latePictureTestPiece(attach, "root", mark, 0, limit); piece.Data != picture[:limit] {
				t.Fatal("the first piece is not the start of the picture")
			}
			bridge.mu.Lock()
			clients := bridge.clients
			bridge.clients = map[string]*acpBridgeClient{}
			bridge.mu.Unlock()
			// Without the view, which would have to read all this first.
			test.do(t, bridge, picture)
			bridge.mu.Lock()
			bridge.clients = clients
			bridge.mu.Unlock()
			piece := latePictureTestPiece(attach, "root", mark, limit, limit)
			if piece.Gone != test.gone {
				t.Fatalf("gone = %v", piece.Gone)
			}
			if !test.gone && piece.Data != picture[limit:2*limit] {
				t.Error("the second piece does not go on with the picture")
			}
			if again := latePictureTestLoad(t, attach, mark, 0); (again == picture) == test.gone {
				t.Errorf("a view that asks from the start gets %d bytes", len(again))
			}
		})
	}
}

func latePictureTestEntry(bridge *acpBridge) *acpTranscriptEntry {
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	for _, entry := range bridge.transcript.entries {
		if entry.kind == "tool_call_update" && max(entry.bytes, entry.spilled.length) > acpLatePictureMinBytes {
			return entry
		}
	}
	return nil
}

type latePictureTestFile struct {
	io.ReaderAt
	io.WriterAt
	io.Closer
	read func()
}

func (f latePictureTestFile) ReadAt(data []byte, offset int64) (int, error) {
	f.read()
	return f.ReaderAt.ReadAt(data, offset)
}

// A slow disk must not hold up the agent.
func TestAcpPictureIsReadFromAFileWithoutTheLock(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	picture := latePictureTestImage(t, 1, 130, 90)
	publishTranscriptTest(t, bridge, latePictureTestTool("root", "shot", picture))
	publishHistoryTurns(t, bridge, 0, 120, 100*1024)
	entry := latePictureTestEntry(bridge)
	if entry == nil || entry.spilled.file == nil {
		t.Fatal("the picture is still in memory")
	}
	attach := attachHistoryTest(t, bridge, acpLatePicturesCapability)
	reads := 0
	bridge.mu.Lock()
	file := entry.spilled.file
	real := file.file
	file.file = latePictureTestFile{real, real, real, func() {
		reads++
		if !bridge.mu.TryLock() {
			t.Error("the file is read with the lock held")
			return
		}
		// While it is read, the message goes, and with it the file's last use.
		bridge.removeTranscriptEntriesLocked(func(_ int, removed *acpTranscriptEntry) bool { return removed == entry })
		bridge.mu.Unlock()
	}}
	refs := file.refs
	bridge.mu.Unlock()
	if !latePictureTestPiece(attach, "root", acpMarkOf(picture, entry.sequence), 0, 0).Gone {
		t.Error("got a picture that was removed while it was read")
	}
	if reads == 0 {
		t.Fatal("the file was not read")
	}
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if file.refs != refs-1 {
		t.Errorf("the file is held %d times, want %d", file.refs, refs-1)
	}
}

// acpJSONParts and acpSkipJSON find the same as encoding/json.
func TestAcpJSONSpansMatchTheDecoder(t *testing.T) {
	random := rand.New(rand.NewPCG(1, 2))
	space := func() string { return []string{"", "", " ", "\n\t ", "\r\n"}[random.IntN(5)] }
	var value func(depth int) string
	text := func() string {
		var said strings.Builder
		for range random.IntN(6) {
			said.WriteString([]string{`\"`, `\\`, `\/`, `{`, `]`, `,`, `:`, `é`, `a`, `\u00e9`}[random.IntN(10)])
		}
		return `"` + said.String() + `"`
	}
	value = func(depth int) string {
		choice := random.IntN(6)
		if depth == 0 {
			choice = random.IntN(4)
		}
		switch choice {
		case 0:
			return []string{"true", "false", "null"}[random.IntN(3)]
		case 1:
			return []string{"0", "-1.5e+3", "12"}[random.IntN(3)]
		case 2, 3:
			return text()
		}
		var parts []string
		for index := range random.IntN(4) {
			part := space() + value(depth-1) + space()
			if choice == 4 {
				part = space() + fmt.Sprintf(`"%d`, index) + text()[1:] + space() + ":" + part
			}
			parts = append(parts, part)
		}
		inside := strings.Join(parts, ",")
		if inside == "" {
			inside = space()
		}
		if choice == 4 {
			return "{" + inside + "}"
		}
		return "[" + inside + "]"
	}
	for range 5000 {
		data := []byte(value(4))
		if !json.Valid(data) {
			t.Fatalf("the test made %s", data)
		}
		if end := acpSkipJSON(data, 0); end != len(data) {
			t.Fatalf("%s ends at %d", data, end)
		}
		keys, spans := acpJSONParts(data, acpJSONSpan{0, len(data)})
		var object map[string]json.RawMessage
		var list []json.RawMessage
		if data[0] == '{' && json.Unmarshal(data, &object) == nil {
			if len(keys) != len(object) || len(spans) != len(object) {
				t.Fatalf("%s has %q", data, keys)
			}
			for index, key := range keys {
				if !bytes.Equal(spans[index].of(data), object[key]) {
					t.Fatalf("%s: %q = %s", data, key, spans[index].of(data))
				}
			}
		} else if data[0] == '[' && json.Unmarshal(data, &list) == nil {
			if len(spans) != len(list) {
				t.Fatalf("%s has %d values", data, len(spans))
			}
			for index, item := range list {
				if !bytes.Equal(spans[index].of(data), item) {
					t.Fatalf("%s: %d = %s", data, index, spans[index].of(data))
				}
			}
		} else if len(spans) != 0 {
			t.Fatalf("%s has parts", data)
		}
	}
}
