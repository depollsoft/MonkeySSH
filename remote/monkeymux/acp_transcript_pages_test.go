package main

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"maps"
	"math/rand/v2"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

func historyTestUpdate(sessionID, kind, fields string) string {
	return fmt.Sprintf(
		`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":%q,"update":{"sessionUpdate":%q,%s}}}`,
		sessionID, kind, fields,
	)
}

func historyTestText(kind, id, text string) string {
	return historyTestUpdate("root", kind,
		fmt.Sprintf(`"messageId":%q,"content":{"type":"text","text":%q}`, id, text))
}

// newHistoryTestBridge returns a bridge whose agent knows the session from its
// start.
func newHistoryTestBridge(t *testing.T) *acpBridge {
	t.Helper()
	bridge := newTestAcpBridge()
	t.Cleanup(bridge.closeSpills)
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"new","method":"session/new","params":{"cwd":"/"}}`)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"new","result":{"sessionId":"root"}}`)
	return bridge
}

// publishHistoryTurns adds turns of a prompt, a tool call and an answer of
// about size bytes, and returns the messages in order.
func publishHistoryTurns(t *testing.T, bridge *acpBridge, first, count, size int) []string {
	t.Helper()
	var said []string
	for turn := first; turn < first+count; turn++ {
		prompt := fmt.Sprintf("prompt %d", turn)
		answer := fmt.Sprintf("answer %d", turn)
		publishTranscriptTest(t, bridge, historyTestText("user_message_chunk", fmt.Sprintf("u%d", turn), prompt))
		publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call",
			fmt.Sprintf(`"toolCallId":"t%d","title":"tool %d"`, turn, turn)))
		publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update",
			fmt.Sprintf(`"toolCallId":"t%d","status":"completed"`, turn)))
		publishTranscriptTest(t, bridge, historyTestText("agent_message_chunk", fmt.Sprintf("a%d", turn),
			answer+strings.Repeat(" ", size)))
		said = append(said, prompt, fmt.Sprintf("tool %d", turn), fmt.Sprintf("done t%d", turn), answer)
	}
	return said
}

// historyTestSaid returns what the frames of a page or an attach say.
func historyTestSaid(t *testing.T, frames []json.RawMessage) []string {
	t.Helper()
	var said []string
	for _, frame := range frames {
		var notification struct {
			Params struct {
				Update struct {
					Kind    string `json:"sessionUpdate"`
					Child   string `json:"sessionId"`
					Tool    string `json:"toolCallId"`
					Title   string `json:"title"`
					Content struct {
						Text string `json:"text"`
					} `json:"content"`
				} `json:"update"`
			} `json:"params"`
		}
		if err := json.Unmarshal(frame, &notification); err != nil {
			t.Fatal(err)
		}
		switch update := notification.Params.Update; update.Kind {
		case "tool_call":
			said = append(said, update.Title)
		case "tool_call_update":
			said = append(said, "done "+update.Tool)
		case "subagent_update":
			said = append(said, "child "+update.Child)
		default:
			said = append(said, strings.TrimRight(update.Content.Text, " "))
		}
	}
	return said
}

type historyTestAttach struct {
	frames  []json.RawMessage
	bytes   int
	whole   []string
	earlier []string
	request func(acpHistoryRequest) acpHistoryReply
}

func attachHistoryTest(t *testing.T, bridge *acpBridge, tailBytes ...int) historyTestAttach {
	t.Helper()
	asked := 0
	if len(tailBytes) > 0 {
		asked = tailBytes[0]
	}
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode:   "pending",
		TailBytes:    asked,
		Capabilities: []string{"transcript_tail", acpHistoryPagesCapability},
	})
	if hello := readTestAcpFrame(t, reader, peer); !slices.Contains(hello.Capabilities, acpHistoryPagesCapability) {
		t.Fatalf("hello capabilities = %v", hello.Capabilities)
	}
	attach := historyTestAttach{}
	for {
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type == "replay_end" {
			attach.whole, attach.earlier = frame.WholeSessions, frame.EarlierSessions
			break
		}
		attach.frames = append(attach.frames, frame.Data)
		attach.bytes += len(frame.Data)
	}
	ref := uint64(0)
	attach.request = func(request acpHistoryRequest) acpHistoryReply {
		t.Helper()
		ref++
		request.Ref, request.SessionID = ref, "root"
		data, err := json.Marshal(request)
		if err != nil {
			t.Fatal(err)
		}
		if err := writeAcpWireFrame(peer, acpWireMessage{
			Version: acpBridgeProtocolVersion, Type: "history", Data: data,
		}); err != nil {
			t.Fatal(err)
		}
		// Building a page is work for the CPU, which other tests share, so the
		// limit only ends a wait for a reply that never comes.
		_ = peer.SetReadDeadline(time.Now().Add(time.Minute))
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatal(err)
		}
		var answer struct {
			Ref  uint64 `json:"ref"`
			Body []byte `json:"body"`
		}
		if frame.Type != "history" || json.Unmarshal(frame.Data, &answer) != nil || answer.Ref != ref {
			t.Fatalf("answer = %s %s", frame.Type, frame.Data)
		}
		body, err := gzip.NewReader(bytes.NewReader(answer.Body))
		if err != nil {
			t.Fatal(err)
		}
		var reply acpHistoryReply
		if err := json.NewDecoder(body).Decode(&reply); err != nil {
			t.Fatal(err)
		}
		return reply
	}
	return attach
}

func (a historyTestAttach) anchorAt(t *testing.T, anchors ...acpHistoryAnchor) acpHistoryReply {
	t.Helper()
	index := a.request(acpHistoryRequest{Op: "index", Anchors: anchors})
	if index.Anchor == nil {
		t.Fatalf("none of %v was found", anchors)
	}
	return index
}

func assertHistorySaid(t *testing.T, got, want []string) {
	t.Helper()
	if !slices.Equal(got, want) {
		for index := range max(len(got), len(want)) {
			if index >= len(got) || index >= len(want) || got[index] != want[index] {
				t.Fatalf("%d messages, want %d; they differ from %d: %q, want %q", len(got), len(want), index,
					got[min(index, len(got)):min(index+4, len(got))], want[min(index, len(want)):min(index+4, len(want))])
			}
		}
	}
}

func TestAcpHistoryPagesBackToTheFirstMessage(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	// More than the bridge keeps in memory.
	want := publishHistoryTurns(t, bridge, 0, 120, 100*1024)
	if len(bridge.transcript.spills) == 0 || bridge.transcript.bytes > acpTranscriptTailMaxBytes {
		t.Fatalf("%d files, %d bytes in memory", len(bridge.transcript.spills), bridge.transcript.bytes)
	}

	attach := attachHistoryTest(t, bridge)
	if attach.bytes < acpHistoryTailBytes || attach.bytes > acpHistoryTailBytes+256*1024 {
		t.Fatalf("the attach sent %d bytes", attach.bytes)
	}
	if len(attach.whole) != 0 || !slices.Equal(attach.earlier, []string{"root"}) {
		t.Fatalf("whole = %v, earlier = %v", attach.whole, attach.earlier)
	}
	said := historyTestSaid(t, attach.frames)
	if !strings.HasPrefix(said[0], "prompt ") {
		t.Fatalf("the tail starts with %q", said[0])
	}

	index := attach.anchorAt(t, acpHistoryAnchor{Prompt: said[0]})
	if !index.Complete || len(index.Prompts) != 120 || index.Prompts[7].Text != "prompt 7" {
		t.Fatalf("complete = %v, %d prompts", index.Complete, len(index.Prompts))
	}
	assertHistorySaid(t, append(attach.saidBefore(t, index), said...), want)
}

// saidBefore pages back from the anchor of index to the first message.
func (a historyTestAttach) saidBefore(t *testing.T, index acpHistoryReply) (said []string) {
	t.Helper()
	before := index.AnchorStart
	for pages := 0; ; pages++ {
		page := a.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &before})
		if page.Stale || page.To != before || len(page.Frames) == 0 || pages > len(index.Prompts) {
			t.Fatalf("page %d: stale = %v, %d to %d, %d frames", pages, page.Stale, page.From, page.To, len(page.Frames))
		}
		got := historyTestSaid(t, page.Frames)
		if !strings.HasPrefix(got[0], "prompt ") {
			t.Fatalf("page %d starts with %q", pages, got[0])
		}
		said = append(got, said...)
		before = page.From
		if page.First {
			return said
		}
	}
}

func TestAcpHistoryPagesForwardFromAnyPrompt(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	want := publishHistoryTurns(t, bridge, 0, 120, 100*1024)
	attach := attachHistoryTest(t, bridge)
	tail := historyTestSaid(t, attach.frames)
	index := attach.anchorAt(t, acpHistoryAnchor{Prompt: tail[0]})

	var said []string
	for from := index.Prompts[30].Start; from < index.AnchorStart; {
		page := attach.request(acpHistoryRequest{
			Op: "page", Epoch: index.Epoch, From: from, Until: &index.AnchorStart,
		})
		if page.First || page.From != from || page.To <= from {
			t.Fatalf("page from %d: %d to %d, first = %v", from, page.From, page.To, page.First)
		}
		said = append(said, historyTestSaid(t, page.Frames)...)
		from = page.To
	}
	assertHistorySaid(t, append(said, tail...), want[30*4:])
}

func TestAcpHistoryIndexFindsWhatTheViewHas(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 3, 10)
	publishTranscriptTest(t, bridge, historyTestText("user_message_chunk", "again", "prompt 1"))
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "user_message_chunk",
		`"messageId":"sub","_meta":{"claudeCode":{"parentToolUseId":"t1"}},"content":{"type":"text","text":"to a subagent"}`))
	attach := attachHistoryTest(t, bridge)
	if len(attach.earlier) != 0 || !slices.Equal(attach.whole, []string{"root"}) {
		t.Fatalf("whole = %v, earlier = %v", attach.whole, attach.earlier)
	}
	index := attach.anchorAt(t,
		// Not known here, and said twice.
		acpHistoryAnchor{Entity: "tool_call", ID: "gone"},
		acpHistoryAnchor{Prompt: "prompt 1"},
		acpHistoryAnchor{Entity: "tool_call", ID: "t2"},
	)
	if *index.Anchor != 2 {
		t.Fatalf("anchor = %d", *index.Anchor)
	}
	page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &index.AnchorStart})
	if said := historyTestSaid(t, page.Frames); said[len(said)-1] != "prompt 2" || !page.First {
		t.Fatalf("the page ends with %q, first = %v", said[len(said)-1], page.First)
	}
	texts := make([]string, len(index.Prompts))
	for at, prompt := range index.Prompts {
		texts[at] = prompt.Text
	}
	if !slices.Equal(texts, []string{"prompt 0", "prompt 1", "prompt 2", "prompt 1"}) {
		t.Fatalf("prompts = %q", texts)
	}
}

// An agent can use the ID of an answer again in a later turn. What a load
// replays of both counts as one message, whose place is the earlier turn.
func TestAcpHistoryIndexLeavesOutAnAnswerWhoseIDRecurs(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 2, 10)
	publishTranscriptTest(t, bridge, historyTestText("agent_message_chunk", "again", "one"))
	publishTranscriptTest(t, bridge, historyTestText("agent_message_chunk", "again", " answer"))
	attach := attachHistoryTest(t, bridge)
	again := acpHistoryAnchor{Entity: "agent_message", ID: "again"}
	attach.anchorAt(t, again)
	publishHistoryTurns(t, bridge, 2, 2, 10)
	publishTranscriptTest(t, bridge, historyTestText("agent_message_chunk", "again", "another"))
	index := attachHistoryTest(t, bridge).anchorAt(t, again, acpHistoryAnchor{Entity: "agent_message", ID: "a3"})
	if *index.Anchor != 1 {
		t.Errorf("found anchor %d", *index.Anchor)
	}
}

func TestAcpHistoryKeepsALateUpdateWithItsToolCall(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 1, 10)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call", `"toolCallId":"slow","title":"slow"`))
	publishHistoryTurns(t, bridge, 1, 30, 100*1024)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update", `"toolCallId":"slow","status":"completed"`))
	publishHistoryTurns(t, bridge, 31, 30, 100*1024)

	attach := attachHistoryTest(t, bridge)
	index := attach.anchorAt(t, acpHistoryAnchor{Prompt: "prompt 1"})
	page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &index.AnchorStart})
	assertHistorySaid(t, historyTestSaid(t, page.Frames),
		[]string{"prompt 0", "tool 0", "done t0", "answer 0", "slow", "done slow"})
	page = attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, From: index.AnchorStart})
	if slices.Contains(historyTestSaid(t, page.Frames), "done slow") {
		t.Fatal("the update came twice")
	}
}

func TestAcpHistoryTailReachesTheStartOfARunningToolCall(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 20, 100*1024)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call", `"toolCallId":"slow","title":"slow"`))
	publishHistoryTurns(t, bridge, 20, 15, 100*1024)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update", `"toolCallId":"slow","status":"in_progress"`))
	attach := attachHistoryTest(t, bridge)
	if said := historyTestSaid(t, attach.frames); !slices.Contains(said, "slow") || slices.Contains(said, "prompt 10") {
		t.Fatalf("the tail starts with %q", said[0])
	}
}

func TestAcpHistoryPlacesSubagentsWhereTheyStarted(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 1, 10)
	publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
	publishTranscriptTest(t, bridge, sessionChunk("child", "from the child"))
	publishHistoryTurns(t, bridge, 1, 30, 100*1024)
	attach := attachHistoryTest(t, bridge)
	index := attach.anchorAt(t, acpHistoryAnchor{Prompt: "prompt 1"})
	page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &index.AnchorStart})
	assertHistorySaid(t, historyTestSaid(t, page.Frames),
		[]string{"prompt 0", "tool 0", "done t0", "answer 0", "child child", "from the child"})
}

// A subagent can work for much longer than one page.
func TestAcpHistoryPageNamesWhoseWorkItHas(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 1, 10)
	publishTranscriptTest(t, bridge, childAnnouncement("root", "child"))
	publishTranscriptTest(t, bridge, childAnnouncement("child", "grandchild"))
	publishTranscriptTest(t, bridge, childAnnouncement("root", "silent"))
	publishHistoryTurns(t, bridge, 1, 12, 100*1024)
	publishTranscriptTest(t, bridge, sessionChunk("grandchild", "still at it"))
	publishHistoryTurns(t, bridge, 13, 1, 10)

	attach := attachHistoryTest(t, bridge)
	epoch := attach.request(acpHistoryRequest{Op: "index"}).Epoch
	first := attach.request(acpHistoryRequest{Op: "page", Epoch: epoch})
	if want := map[string]string{"child": "root", "grandchild": "child", "silent": "root"}; !maps.Equal(first.Parents, want) {
		t.Errorf("the first page names %v, want %v", first.Parents, want)
	}
	last := attach.request(acpHistoryRequest{Op: "page", Epoch: epoch, Before: &bridge.transcript.serial})
	said := historyTestSaid(t, last.Frames)
	if !slices.Contains(said, "still at it") || slices.Contains(said, "child child") {
		t.Fatalf("the last page says %q", said)
	}
	if want := map[string]string{"child": "root", "grandchild": "child"}; !maps.Equal(last.Parents, want) {
		t.Errorf("the last page names %v, want %v", last.Parents, want)
	}
}

func TestAcpHistoryIndexListsEveryPrompt(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	const count = 6000
	for turn := range count {
		publishTranscriptTest(t, bridge, historyTestText("user_message_chunk", fmt.Sprintf("u%d", turn),
			fmt.Sprintf("prompt %d %s", turn, strings.Repeat("x", 200))))
	}
	index := attachHistoryTest(t, bridge).request(acpHistoryRequest{Op: "index"})
	if len(index.Prompts) != count {
		t.Fatalf("%d of %d prompts", len(index.Prompts), count)
	}
	runes := 0
	for turn, prompt := range index.Prompts {
		if !strings.HasPrefix(prompt.Text, fmt.Sprintf("prompt %d ", turn)) {
			t.Fatalf("prompt %d is %q", turn, prompt.Text)
		}
		runes += utf8.RuneCountInString(prompt.Text)
	}
	if runes > acpHistoryIndexRunes {
		t.Errorf("the index has %d characters", runes)
	}
}

func TestAcpHistoryIndexStaysWithinAWireFrame(t *testing.T) {
	random := rand.New(rand.NewPCG(1, 2))
	prompts := make([]acpHistoryPrompt, 3*acpHistoryIndexPrompts)
	for index := range prompts {
		text := make([]rune, acpHistoryPromptMinRunes)
		for at := range text {
			text[at] = rune(0x4E00 + random.IntN(0x5000))
		}
		prompts[index] = acpHistoryPrompt{Start: uint64(index), Text: string(text)}
	}
	listed := acpHistoryListedPrompts(prompts)
	if first, last := listed[0].Start, listed[len(listed)-1].Start; int(last) != len(prompts)-1 ||
		int(last-first) != acpHistoryIndexPrompts-1 {
		t.Errorf("lists prompts %d to %d", first, last)
	}
	body, err := gzipAcpHistory(acpHistoryReply{Prompts: listed})
	if err != nil {
		t.Fatal(err)
	}
	if size := base64.StdEncoding.EncodedLen(len(body)); size > acpMaxFrameBytes*9/10 {
		t.Errorf("the index takes %d bytes", size)
	}
}

func TestAcpHistoryPageBoundsWhatStandsInForManyUpdates(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call", `"toolCallId":"build","title":"Build"`))
	const count = 4000
	output := strings.Repeat("x", 3000)
	for step := range count {
		publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update",
			fmt.Sprintf(`"toolCallId":"build","rawOutput":"step %d %s"`, step, output)))
	}
	attach := attachHistoryTest(t, bridge)
	page := attach.request(acpHistoryRequest{Op: "page", Epoch: attach.request(acpHistoryRequest{Op: "index"}).Epoch})
	size := 0
	for _, frame := range page.Frames {
		size += len(frame)
	}
	if size > acpHistoryPageMaxBytes+acpHistoryStandInsMaxBytes {
		t.Errorf("the page holds %d bytes", size)
	}
	if !bytes.Contains(page.Frames[0], []byte(`"title":"Build"`)) {
		t.Errorf("the page starts with %.200s", page.Frames[0])
	}
	if last := page.Frames[len(page.Frames)-1]; !bytes.Contains(last, []byte(fmt.Sprintf("step %d ", count-1))) {
		t.Errorf("the page ends with %.200s", last)
	}
}

func TestAcpHistoryRefusesPositionsOfAReplacedConversation(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 120, 100*1024)
	attach := attachHistoryTest(t, bridge)
	index := attach.anchorAt(t, acpHistoryAnchor{Prompt: "prompt 60"})
	spilled := bridge.transcript.spills[0]

	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
	want := publishHistoryTurns(t, bridge, 0, 110, 100*1024)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
	if slices.Contains(bridge.transcript.spills, spilled) {
		t.Fatal("the file of the replaced history was kept")
	}

	fresh := attachHistoryTest(t, bridge)
	page := fresh.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &index.AnchorStart})
	if !page.Stale || len(page.Frames) != 0 {
		t.Fatalf("stale = %v, %d frames", page.Stale, len(page.Frames))
	}
	index = fresh.request(acpHistoryRequest{Op: "index"})
	if !index.Complete || len(index.Prompts) != 110 {
		t.Fatalf("complete = %v, %d prompts", index.Complete, len(index.Prompts))
	}
	first := fresh.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, From: index.Prompts[0].Start})
	said := historyTestSaid(t, first.Frames)
	assertHistorySaid(t, said, want[:len(said)])
}

// publishHistoryCursors announces a cursor before the prompt of each turn.
func publishHistoryCursors(t *testing.T, bridge *acpBridge, first, count int) {
	t.Helper()
	for turn := first; turn < first+count; turn++ {
		publishTranscriptTest(t, bridge, rewindTestCursor(fmt.Sprintf("c%d", turn),
			fmt.Sprintf(`{"type":"user_message","messageId":"u%d","position":"before"}`, turn)))
	}
}

// historyTestCursors returns the cursors frames announce, and the rest.
func historyTestCursors(t *testing.T, frames []json.RawMessage) (cursors []string, rest []json.RawMessage) {
	t.Helper()
	for _, frame := range frames {
		var notification struct {
			Params struct {
				Update struct {
					Cursor string `json:"cursorId"`
				} `json:"update"`
			} `json:"params"`
		}
		if err := json.Unmarshal(frame, &notification); err != nil {
			t.Fatal(err)
		}
		if id := notification.Params.Update.Cursor; id != "" {
			cursors = append(cursors, id)
		} else {
			rest = append(rest, frame)
		}
	}
	return cursors, rest
}

func TestAcpHistoryPagesBringTheCursorsOfTheirMessages(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 60, 100*1024)
	publishHistoryCursors(t, bridge, 0, 60)
	attach := attachHistoryTest(t, bridge)
	inTail, tail := historyTestCursors(t, attach.frames)
	first := historyTestSaid(t, tail)[0]
	if len(inTail) == 0 || len(inTail) > 20 || "prompt "+inTail[0][1:] != first {
		t.Fatalf("the attach starts with %q and has cursors %q", first, inTail)
	}
	index := attach.anchorAt(t, acpHistoryAnchor{Prompt: first})
	cursors := inTail
	for before := index.AnchorStart; ; {
		page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &before})
		inPage, rest := historyTestCursors(t, page.Frames)
		if said := historyTestSaid(t, rest)[0]; "prompt "+inPage[0][1:] != said {
			t.Fatalf("the page starts with %q and has cursors %q", said, inPage)
		}
		cursors = append(inPage, cursors...)
		before = page.From
		if page.First {
			break
		}
	}
	for turn, cursor := range cursors {
		if cursor != fmt.Sprintf("c%d", turn) {
			t.Fatalf("cursor %d is %s", turn, cursor)
		}
	}
	if len(cursors) != 60 {
		t.Errorf("%d cursors", len(cursors))
	}
}

func TestAcpHistoryPositionsBeforeARewindHold(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 40, 100*1024)
	publishHistoryCursors(t, bridge, 0, 40)
	attach := attachHistoryTest(t, bridge)
	before := attach.request(acpHistoryRequest{Op: "index"})
	keptSince := func(epoch uint64) *uint64 {
		t.Helper()
		return attachHistoryTest(t, bridge).request(acpHistoryRequest{Op: "index", Since: &epoch}).Kept
	}
	if kept := keptSince(before.Epoch); kept == nil || *kept != bridge.transcript.serial {
		t.Fatalf("kept = %v with nothing removed", kept)
	}
	if kept := keptSince(before.Epoch + 1); kept != nil {
		t.Fatalf("kept %d since an epoch that is not here yet", *kept)
	}

	publishTranscriptTest(t, bridge, rewindTestRewound("c20"))
	publishHistoryTurns(t, bridge, 50, 3, 10)
	if kept := keptSince(before.Epoch); kept == nil || *kept != before.Prompts[20].Start {
		t.Fatalf("kept = %v, want %d", kept, before.Prompts[20].Start)
	}
	// The earliest of several counts, and only those since.
	between := bridge.transcript.epoch
	publishHistoryCursors(t, bridge, 51, 1)
	publishTranscriptTest(t, bridge, rewindTestRewound("c51"))
	if kept := keptSince(before.Epoch); kept == nil || *kept != before.Prompts[20].Start {
		t.Fatalf("kept = %v after a later rewind, want %d", kept, before.Prompts[20].Start)
	}
	publishTranscriptTest(t, bridge, rewindTestRewound("c10"))
	last := bridge.transcript.epoch
	publishHistoryCursors(t, bridge, 5, 1)
	publishTranscriptTest(t, bridge, rewindTestMessage("agent_message_chunk", "late", "late"))
	for _, since := range []uint64{before.Epoch, between} {
		if kept := keptSince(since); kept == nil || *kept != before.Prompts[10].Start {
			t.Fatalf("kept = %v, want %d", kept, before.Prompts[10].Start)
		}
	}
	if kept := keptSince(last); kept == nil || *kept != bridge.transcript.serial {
		t.Fatalf("kept = %v since the last rewind", kept)
	}
	// What another chat on the bridge does is no matter here.
	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"other","method":"session/load","params":{"sessionId":"other"}}`)
	publishTranscriptTest(t, bridge, sessionChunk("other", "hello"))
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"other","result":{}}`)
	if bridge.transcript.epoch == last {
		t.Fatal("the other chat was not loaded")
	}
	if kept := keptSince(last); kept == nil || *kept != bridge.transcript.serial {
		t.Fatalf("kept = %v since another chat was loaded", kept)
	}

	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
	publishHistoryTurns(t, bridge, 0, 5, 10)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
	if kept := keptSince(last); kept == nil || *kept != 0 {
		t.Fatalf("kept = %v of a replaced conversation", kept)
	}
	for range acpTranscriptEpochsMax {
		bridge.mu.Lock()
		bridge.beginEpochLocked(acpTranscriptEpoch{sessionID: "other"})
		bridge.mu.Unlock()
	}
	if kept := keptSince(last); kept != nil {
		t.Fatalf("kept %d since an epoch long gone", *kept)
	}
}

func TestAcpHistoryPageEndsWhereARewindTookPlace(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	want := publishHistoryTurns(t, bridge, 0, 60, 100*1024)
	publishHistoryCursors(t, bridge, 0, 60)
	attach := attachHistoryTest(t, bridge)
	rewound := func(cursor string) acpHistoryReply {
		t.Helper()
		// The view need not know the epoch.
		return attachHistoryTest(t, bridge).request(acpHistoryRequest{Op: "page", Rewound: cursor})
	}
	if page := attach.request(acpHistoryRequest{Op: "page", Rewound: "c20"}); !page.Stale {
		t.Fatal("got a page for a rewind that has not happened")
	}
	publishTranscriptTest(t, bridge, rewindTestRewound("c20"))
	publishHistoryTurns(t, bridge, 70, 2, 10)
	// It goes on with a tool call from before.
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update", `"toolCallId":"t19","status":"failed"`))

	page := rewound("c20")
	cursors, frames := historyTestCursors(t, page.Frames)
	said := historyTestSaid(t, frames)
	assertHistorySaid(t, said, want[20*4-len(said):20*4])
	if page.Epoch != bridge.transcript.epoch || page.First || len(said) < 4 {
		t.Errorf("epoch = %d, first = %v, %d messages", page.Epoch, page.First, len(said))
	}
	if cursors[len(cursors)-1] != "c19" {
		t.Errorf("cursors = %q", cursors)
	}

	if len(page.Children) != 0 {
		t.Errorf("children = %q", page.Children)
	}

	// A rewind to the start leaves nothing.
	publishTranscriptTest(t, bridge, rewindTestRewound("c0"))
	if page := rewound("c0"); page.Stale || !page.First || len(page.Frames) != 0 {
		t.Errorf("stale = %v, first = %v, %d frames", page.Stale, page.First, len(page.Frames))
	}

	trackTranscriptTestRequest(t, bridge, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
	publishHistoryTurns(t, bridge, 0, 5, 10)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","result":{}}`)
	if page := rewound("c0"); !page.Stale {
		t.Error("got a page of a replaced conversation")
	}
}

func TestAcpHistoryNamesTheSubagentsARewindLeft(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	launch := func(parent, child string) {
		t.Helper()
		publishTranscriptTest(t, bridge, historyTestUpdate(parent, "subagent_update",
			fmt.Sprintf(`"sessionId":%q,"title":%q,"state":{"state":"running"}`, child, child)))
	}
	launch("root", "early")
	publishHistoryTurns(t, bridge, 0, 40, 100*1024)
	publishHistoryCursors(t, bridge, 0, 40)
	launch("early", "nested")
	launch("root", "removed")
	launch("removed", "below")
	launch("other", "elsewhere")
	publishTranscriptTest(t, bridge, rewindTestRewound("c30"))
	launch("root", "since")

	page := attachHistoryTest(t, bridge).request(acpHistoryRequest{Op: "page", Rewound: "c30"})
	if page.First {
		t.Fatal("the page has the start of the conversation, where the first subagent is")
	}
	// The page has none of them.
	for _, frame := range page.Frames {
		if strings.Contains(string(frame), "subagent_update") {
			t.Errorf("the page has %s", frame)
		}
	}
	if want := []string{"early", "nested", "since"}; !slices.Equal(page.Children, want) {
		t.Errorf("children = %q, want %q", page.Children, want)
	}
	index := attachHistoryTest(t, bridge).request(acpHistoryRequest{Op: "index"})
	other := attachHistoryTest(t, bridge).request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &page.From})
	if len(other.Children) != 0 {
		t.Errorf("another page has children %q", other.Children)
	}
}

func TestAcpHistoryDoesNotKnowWhatARewindToAnUnknownPlaceLeft(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 10, 10)
	publishHistoryCursors(t, bridge, 0, 10)
	ask := func(request acpHistoryRequest) acpHistoryReply {
		return attachHistoryTest(t, bridge).request(request)
	}
	epoch := ask(acpHistoryRequest{Op: "index"}).Epoch
	publishTranscriptTest(t, bridge, rewindTestRewound("c5"))
	if page := ask(acpHistoryRequest{Op: "page", Rewound: "c5"}); page.Stale {
		t.Error("no page for a rewind to a place that is known")
	}
	publishTranscriptTest(t, bridge, rewindTestCursor("trimmed", `{"type":"user_message","messageId":"gone","position":"before"}`))
	for _, cursor := range []string{"trimmed", "never announced"} {
		publishTranscriptTest(t, bridge, rewindTestRewound(cursor))
		page := ask(acpHistoryRequest{Op: "page", Rewound: cursor})
		if !page.Stale {
			t.Errorf("got a page of %d frames for %q", len(page.Frames), cursor)
		}
	}
	// Nor what an earlier one left.
	if page := ask(acpHistoryRequest{Op: "page", Rewound: "c5"}); !page.Stale {
		t.Error("got a page for a rewind before that")
	}
	if kept := ask(acpHistoryRequest{Op: "index", Since: &epoch}).Kept; kept == nil || *kept != 0 {
		t.Errorf("kept = %v", kept)
	}
}

func TestAcpHistoryFailedLoadKeepsTheEarlierConversation(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 100, 100*1024)
	attach := attachHistoryTest(t, bridge)
	before := attach.request(acpHistoryRequest{Op: "index"})

	fresh := newHistoryTestBridge(t)
	want := publishHistoryTurns(t, fresh, 0, 100, 100*1024)
	trackTranscriptTestRequest(t, fresh, `{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root"}}`)
	publishHistoryTurns(t, fresh, 0, 200, 100*1024)
	publishTranscriptTest(t, fresh, `{"jsonrpc":"2.0","id":"load","error":{"code":-32603,"message":"no"}}`)
	attach = attachHistoryTest(t, fresh)
	index := attach.request(acpHistoryRequest{Op: "index"})
	if len(index.Prompts) != len(before.Prompts) {
		t.Fatalf("%d prompts, want %d", len(index.Prompts), len(before.Prompts))
	}
	page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, From: index.Prompts[0].Start})
	said := historyTestSaid(t, page.Frames)
	assertHistorySaid(t, said, want[:len(said)])
}

func TestAcpTranscriptOlderViewIsNotToldItHasASpilledConversation(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 120, 100*1024)
	peer, reader := attachTestClient(t, bridge, acpWireMessage{
		ReplayMode: "pending", Capabilities: []string{"transcript_tail"},
	})
	for {
		frame := readTestAcpFrame(t, reader, peer)
		if frame.Type != "replay_end" {
			continue
		}
		if len(frame.WholeSessions) != 0 || len(frame.EarlierSessions) != 0 {
			t.Fatalf("whole = %v, earlier = %v", frame.WholeSessions, frame.EarlierSessions)
		}
		return
	}
}

// Each update of a tool call can carry all of its output so far.
func TestAcpHistoryPageHasTheNewestOfALargeToolCall(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call", `"toolCallId":"build","title":"Build"`))
	for step := range 14 {
		publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
			`"toolCallId":"build","rawOutput":"x","content":[{"type":"content","content":{"type":"text","text":"step %d %s"}}]`,
			step, strings.Repeat("x", 900*1024))))
	}
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update", `"toolCallId":"build","status":"completed"`))
	attach := attachHistoryTest(t, bridge)
	page := attach.request(acpHistoryRequest{Op: "page", Epoch: attach.request(acpHistoryRequest{Op: "index"}).Epoch})
	if count := len(page.Frames); count != 16 {
		t.Fatalf("%d of 16 updates", count)
	}
	size := 0
	for _, frame := range page.Frames {
		size += len(frame)
	}
	if size > acpHistoryPageMaxBytes+acpHistoryStandInMaxBytes {
		t.Errorf("the page holds %d bytes", size)
	}
	first, last := page.Frames[1], page.Frames[14]
	if !bytes.Contains(first, []byte(acpHistoryLeftOutNote)) || !bytes.Contains(first, []byte(`"rawOutput":"x"`)) {
		t.Errorf("the first update is %.300s", first)
	}
	if !bytes.Contains(last, []byte("step 13 ")) {
		t.Errorf("the last output is %.300s", last)
	}
}

// What a stand-in leaves out it has a note for, in the same field. In another
// it could hide what a later update says.
func TestAcpHistoryStandInNamesWhatItLeavesOut(t *testing.T) {
	large := strings.Repeat("x", 100*1024)
	note := fmt.Sprintf("%q", acpHistoryLeftOutNote)
	for name, test := range map[string]struct {
		fields string
		has    []string
		lacks  []string
	}{
		"output": {
			`"toolCallId":"t","title":"Build","rawInput":{"command":"make"},"rawOutput":{"text":"` + large + `"}`,
			[]string{`"rawOutput":` + note, `"rawInput":{"command":"make"}`, `"title":"Build"`}, []string{`"content"`},
		},
		"input": {
			`"toolCallId":"t","rawInput":"` + large + `"`,
			[]string{`"rawInput":` + note}, []string{`"content"`, `"rawOutput"`},
		},
		"content": {
			`"toolCallId":"t","content":[{"type":"content","content":{"type":"text","text":"` + large + `"}}]`,
			[]string{`"content":[{"content":{"text":"\n\n` + acpHistoryLeftOutNote}, []string{`"rawOutput"`},
		},
		"metadata": {
			`"toolCallId":"t","status":"completed","_meta":{"trace":"` + large + `"}`,
			[]string{`"status":"completed"`}, []string{`"trace"`},
		},
		"terminal output": {
			`"toolCallId":"t","_meta":{"trace":"` + large + `","claudeCode":{"parentToolUseId":"p"},` +
				`"terminal_output":{"terminal_id":"x","data":"` + large + `"}}`,
			[]string{`"data":"\r\n` + acpHistoryLeftOutNote, `"terminal_id":"x"`, `"parentToolUseId":"p"`},
			[]string{`"trace"`},
		},
		"terminal output among much else": {
			`"toolCallId":"t","_meta":{"a":"` + large[:4000] + `","b":"` + large[:4000] + `",` +
				`"terminal_output_delta":{"terminal_id":"x","data":"` + large + `"}}`,
			[]string{`"data":"\r\n` + acpHistoryLeftOutNote, `"terminal_id":"x"`}, []string{`"a"`},
		},
	} {
		t.Run(name, func(t *testing.T) {
			left := string(acpHistoryStandIn(json.RawMessage(historyTestUpdate("root", "tool_call_update", test.fields))))
			if len(left) > acpHistoryStandInMaxBytes {
				t.Fatalf("%d bytes", len(left))
			}
			for _, part := range append(test.has, `"toolCallId":"t"`) {
				if !strings.Contains(left, part) {
					t.Errorf("%s is missing from %s", part, left)
				}
			}
			for _, part := range test.lacks {
				if strings.Contains(left, part) {
					t.Errorf("%s is in %s", part, left)
				}
			}
		})
	}
}

// Some agents give their messages no ID. A chat takes the pieces of one for a
// single message only when they come together.
func TestAcpHistoryPagesKeepAMessageWithoutAnIDTogether(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	piece := strings.Repeat("x", 60*1024)
	want := publishHistoryTurns(t, bridge, 0, 2, 200*1024)
	for reply := range 3 {
		// More than a page takes.
		for step := range 15 {
			said := fmt.Sprintf("reply %d.%d", reply, step)
			publishTranscriptTest(t, bridge, historyTestUpdate("root", "agent_message_chunk",
				fmt.Sprintf(`"content":{"type":"text","text":%q}`, said+strings.Repeat(" ", len(piece)))))
			want = append(want, said)
		}
		want = append(want, publishHistoryTurns(t, bridge, 2+reply, 1, 10)...)
	}
	publishHistoryTurns(t, bridge, 5, 3, 900*1024)
	attach := attachHistoryTest(t, bridge)
	index := attach.anchorAt(t, acpHistoryAnchor{Entity: "user_message", ID: "u5"})
	var said []string
	for before := index.AnchorStart; ; {
		page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &before})
		here := historyTestSaid(t, page.Frames)
		if first := here[0]; strings.HasPrefix(first, "reply") && !strings.HasSuffix(first, ".0") {
			t.Errorf("a page starts with %q", first)
		}
		if last := here[len(here)-1]; strings.HasPrefix(last, "reply") && !strings.HasSuffix(last, ".14") {
			t.Errorf("a page ends with %q", last)
		}
		said = append(here, said...)
		if page.First {
			break
		}
		before = page.From
	}
	assertHistorySaid(t, said, want)
}

// The newest message can be larger than what stays in memory. A view gets the
// end of it as it attaches, and pages go on before its beginning.
func TestAcpHistoryTailHasTheEndOfAnUnfinishedLargeMessage(t *testing.T) {
	picture := strings.Repeat("x", 900*1024)
	for name, update := range map[string]func(step int) string{
		"message": func(step int) string {
			return historyTestUpdate("root", "agent_message_chunk", fmt.Sprintf(
				`"messageId":"large","content":{"type":"image","mimeType":"image/png","step":%d,"data":%q}`, step, picture))
		},
		"tool call": func(step int) string {
			if step == 0 {
				return historyTestUpdate("root", "tool_call", fmt.Sprintf(
					`"toolCallId":"large","title":"Build","rawOutput":{"step":0,"data":%q}`, picture))
			}
			return historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
				`"toolCallId":"large","rawOutput":{"step":%d,"data":%q}`, step, picture))
		},
	} {
		t.Run(name, func(t *testing.T) {
			bridge := newHistoryTestBridge(t)
			want := publishHistoryTurns(t, bridge, 0, 3, 10)
			for step := range 14 {
				publishTranscriptTest(t, bridge, update(step))
			}
			attach := attachHistoryTest(t, bridge)
			if !slices.Equal(attach.earlier, []string{"root"}) || len(attach.whole) != 0 {
				t.Fatalf("whole = %v, earlier = %v", attach.whole, attach.earlier)
			}
			if len(attach.frames) == 0 || !bytes.Contains(attach.frames[0], []byte(acpHistoryLeftOutNote)) {
				t.Fatalf("the attach has %d frames and no note", len(attach.frames))
			}
			for _, frame := range attach.frames {
				if !bytes.Contains(frame, []byte(`"large"`)) {
					t.Errorf("the attach has %.200s", frame)
				}
			}
			if last := attach.frames[len(attach.frames)-1]; !bytes.Contains(last, []byte(`"step":13`)) {
				t.Errorf("the attach ends with %.200s", last)
			}
			anchor := acpHistoryAnchor{Entity: "agent_message", ID: "large"}
			if name == "tool call" {
				anchor.Entity = "tool_call"
			}
			index := attach.anchorAt(t, anchor)
			page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &index.AnchorStart})
			if !page.First {
				t.Errorf("the page starts at %d", page.From)
			}
			assertHistorySaid(t, historyTestSaid(t, page.Frames), want)
		})
	}
}

// A tool call can go on after messages that are in a file by now. Pages that
// ended where it began would leave them out.
func TestAcpHistoryDoesNotJoinPagesToTheEndOfALargeToolCall(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call", `"toolCallId":"large","title":"Build"`))
	want := publishHistoryTurns(t, bridge, 0, 3, 10)
	for step := range 14 {
		publishTranscriptTest(t, bridge, historyTestUpdate("root", "tool_call_update", fmt.Sprintf(
			`"toolCallId":"large","rawOutput":{"step":%d,"data":%q}`, step, strings.Repeat("x", 900*1024))))
	}
	attach := attachHistoryTest(t, bridge)
	if !slices.Equal(attach.earlier, []string{"root"}) || len(attach.frames) == 0 ||
		!bytes.Contains(attach.frames[0], []byte(`"title":"Build"`)) {
		t.Fatalf("earlier = %v, %d frames", attach.earlier, len(attach.frames))
	}
	large := acpHistoryAnchor{Entity: "tool_call", ID: "large"}
	if index := attach.request(acpHistoryRequest{Op: "index", Anchors: []acpHistoryAnchor{large}}); index.Anchor != nil {
		t.Errorf("the tool call was found at %d", index.AnchorStart)
	}
	// What comes next has a place.
	publishHistoryTurns(t, bridge, 3, 1, 10)
	attach = attachHistoryTest(t, bridge)
	index := attach.anchorAt(t, large, acpHistoryAnchor{Prompt: "prompt 3"})
	page := attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &index.AnchorStart})
	assertHistorySaid(t, historyTestSaid(t, page.Frames), want)
	if page = attach.request(acpHistoryRequest{Op: "page", Epoch: index.Epoch, Before: &page.From}); !page.First {
		t.Errorf("%d comes before the tool call", page.From)
	}
}

func limitSpillTest(t *testing.T, total, file int64) {
	t.Helper()
	previousTotal, previousFile := acpSpillMaxBytes, acpSpillFileMaxBytes
	acpSpillMaxBytes, acpSpillFileMaxBytes = total, file
	t.Cleanup(func() { acpSpillMaxBytes, acpSpillFileMaxBytes = previousTotal, previousFile })
}

// allHistorySaid pages through a conversation from its first message.
func allHistorySaid(t *testing.T, attach historyTestAttach) []string {
	t.Helper()
	epoch := attach.request(acpHistoryRequest{Op: "index"}).Epoch
	var said []string
	for from := uint64(0); ; {
		page := attach.request(acpHistoryRequest{Op: "page", Epoch: epoch, From: from})
		if page.To <= page.From {
			return said
		}
		from = page.To
		said = append(said, historyTestSaid(t, page.Frames)...)
	}
}

// Once the files are full, a conversation loses its start and never a part
// from its middle.
func TestAcpSpillLosesTheOldestMessagesFirst(t *testing.T) {
	limitSpillTest(t, 4*1024*1024, 1024*1024)
	bridge := newHistoryTestBridge(t)
	said := publishHistoryTurns(t, bridge, 0, 250, 100*1024)

	attach := attachHistoryTest(t, bridge)
	if attach.request(acpHistoryRequest{Op: "index"}).Complete {
		t.Error("the conversation is called complete")
	}
	kept := allHistorySaid(t, attach)
	// What is in memory, and most of what fits in the files.
	if len(kept) < 4*100 || len(kept) >= len(said) {
		t.Fatalf("%d of %d messages are left", len(kept), len(said))
	}
	assertHistorySaid(t, kept, said[len(said)-len(kept):])
	var size int64
	for _, file := range bridge.transcript.spills {
		size += file.size
	}
	if size > acpSpillMaxBytes || bridge.transcript.bytes > acpTranscriptTailMaxBytes {
		t.Errorf("%d bytes in files, %d in memory", size, bridge.transcript.bytes)
	}
}

// A load that does not fit costs itself its start, and not the history that
// is still there if it fails.
func TestAcpSpillOfALoadLeavesTheEarlierHistory(t *testing.T) {
	limitSpillTest(t, 5*1024*1024, 1024*1024)
	bridge := newHistoryTestBridge(t)
	said := publishHistoryTurns(t, bridge, 0, 110, 100*1024)

	trackTranscriptTestRequest(t, bridge,
		`{"jsonrpc":"2.0","id":"load","method":"session/load","params":{"sessionId":"root","cwd":"/"}}`)
	publishHistoryTurns(t, bridge, 0, 250, 100*1024)
	publishTranscriptTest(t, bridge, `{"jsonrpc":"2.0","id":"load","error":{"code":-32603,"message":"no"}}`)
	assertHistorySaid(t, allHistorySaid(t, attachHistoryTest(t, bridge)), said)
}

func TestAcpSpillFilesEndWithTheBridge(t *testing.T) {
	directory := t.TempDir()
	previous := acpSpillDirectory
	acpSpillDirectory = func() (string, error) { return directory, nil }
	defer func() { acpSpillDirectory = previous }()

	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 120, 100*1024)
	if len(bridge.transcript.spills) == 0 {
		t.Fatal("nothing was written")
	}
	bridge.closeSpills()
	left, err := os.ReadDir(directory)
	if err != nil || len(left) != 0 {
		t.Fatalf("left %v (%v)", left, err)
	}
	// What comes later is trimmed as if no file could be written.
	publishHistoryTurns(t, bridge, 120, 5, 100*1024)
	if bridge.transcript.bytes > acpTranscriptTailMaxBytes || len(bridge.transcript.spills) != 0 {
		t.Fatalf("%d bytes, %d files", bridge.transcript.bytes, len(bridge.transcript.spills))
	}
}

// A message is never split between pages, so one with many large pictures
// loses some of them instead of the connection.
func TestAcpHistoryPageStaysWithinAWireFrame(t *testing.T) {
	bridge := newHistoryTestBridge(t)
	publishHistoryTurns(t, bridge, 0, 1, 0)
	picture := strings.Repeat("x", 900*1024)
	for range 14 {
		publishTranscriptTest(t, bridge, historyTestUpdate("root", "agent_message_chunk",
			fmt.Sprintf(`"messageId":"pictures","content":{"type":"image","mimeType":"image/png","data":%q}`, picture)))
	}
	publishHistoryTurns(t, bridge, 1, 1, 0)

	attach := attachHistoryTest(t, bridge)
	epoch := attach.request(acpHistoryRequest{Op: "index", SessionID: "root"}).Epoch
	said, from, pictures := []string{}, uint64(0), 0
	for {
		page := attach.request(acpHistoryRequest{Op: "page", SessionID: "root", Epoch: epoch, From: from})
		if page.To <= page.From {
			break
		}
		from = page.To
		size := 0
		for _, frame := range page.Frames {
			size += len(frame)
			if bytes.Contains(frame, []byte(picture)) {
				pictures++
			}
		}
		if size > acpMaxFrameBytes/2 {
			t.Fatalf("page holds %d bytes", size)
		}
		said = append(said, historyTestSaid(t, page.Frames)...)
	}
	if pictures < 10 || pictures >= 14 {
		t.Errorf("%d of 14 pictures arrived", pictures)
	}
	notes := 0
	for _, text := range said {
		if strings.Contains(text, acpHistoryLeftOutNote) {
			notes++
		}
	}
	if notes != 1 {
		t.Errorf("%d notes about what was left out", notes)
	}
	for _, want := range []string{"answer 0", "prompt 1", "answer 1"} {
		if !slices.Contains(said, want) {
			t.Errorf("%q is missing from %q", want, said)
		}
	}
}
