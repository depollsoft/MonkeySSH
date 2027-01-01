package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"image"
	// For image.DecodeConfig.
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"slices"
	"strings"
)

// A picture is much more to send than the words around it. A view that says it
// takes pictures late gets, in the conversation that comes as it attaches and in
// pages, a mark in place of the data of each larger one. It shows the words at
// once and asks for the pictures afterwards, a piece at a time, so that what the
// agent says meanwhile does not have to wait for them.
//
// A mark names the picture by its hash. The view puts what it gets where the
// mark is, so nothing that happens to the conversation meanwhile can give a
// message another message's picture. Only what the user sent and what a tool
// call shows is marked. What an agent sends while the view is attached stays as
// it is.

const (
	acpLatePicturesCapability = "late_pictures"
	// acpLatePictureField is what an image content block has instead of its
	// data.
	acpLatePictureField = "latePicture"
	// acpLatePictureMinBytes is the size, in base64, from which on a picture
	// comes late. A request of its own would not pay for a smaller one.
	acpLatePictureMinBytes = 24 * 1024
	// acpLatePicturePieceBytes bounds a piece.
	acpLatePicturePieceBytes = 256 * 1024
)

// acpPictureMark says which picture belongs in its place.
type acpPictureMark struct {
	// Hash is the SHA-256 of the data, in base64 as the agent sent it, and
	// Size the length of that.
	Hash string `json:"hash"`
	Size int    `json:"size"`
	// At helps to find the picture: the sequence of the event that had it.
	At     uint64 `json:"at,omitempty"`
	Width  int    `json:"width,omitempty"`
	Height int    `json:"height,omitempty"`
}

// acpPicturePiece is part of the data of a picture.
type acpPicturePiece struct {
	Data string `json:"data,omitempty"`
	// Gone reports that the bridge has the picture no longer.
	Gone bool `json:"gone,omitempty"`
}

// acpPictureRequest is what a view asks for with a "picture" request.
type acpPictureRequest struct {
	Hash   string `json:"hash"`
	Size   int    `json:"size"`
	At     uint64 `json:"at"`
	Offset int    `json:"offset"`
	Limit  int    `json:"limit"`
}

// acpJSONSpan is where a value is in JSON text.
type acpJSONSpan struct{ start, end int }

func (s acpJSONSpan) of(data []byte) []byte { return data[s.start:s.end] }

// acpSkipJSON returns where the value ends that starts at or after at. The text
// is known to be valid. Strings, which can be megabytes, are searched and not
// decoded.
func acpSkipJSON(data []byte, at int) int {
	depth := 0
	for at < len(data) {
		switch c := data[at]; c {
		case '"':
			at++
			for at < len(data) {
				quote := bytes.IndexByte(data[at:], '"')
				if quote < 0 {
					return len(data)
				}
				at += quote + 1
				escapes := 0
				for at-2-escapes >= 0 && data[at-2-escapes] == '\\' {
					escapes++
				}
				if escapes%2 == 0 {
					break
				}
			}
		case '{', '[':
			depth++
			at++
			continue
		case '}', ']':
			depth--
			at++
		case ' ', '\t', '\n', '\r', ',', ':':
			at++
			continue
		default:
			for at < len(data) && strings.IndexByte(" \t\n\r,:}]", data[at]) < 0 {
				at++
			}
		}
		if depth <= 0 {
			return at
		}
	}
	return len(data)
}

// acpJSONParts returns the values of the object or list in span, with their
// keys if it is an object.
func acpJSONParts(data []byte, span acpJSONSpan) (keys []string, values []acpJSONSpan) {
	at := span.start
	next := func() (acpJSONSpan, bool) {
		for at < span.end && strings.IndexByte(" \t\n\r,:", data[at]) >= 0 {
			at++
		}
		if at >= span.end-1 {
			return acpJSONSpan{}, false
		}
		start := at
		at = acpSkipJSON(data, at)
		return acpJSONSpan{start, at}, at <= span.end
	}
	if at >= span.end {
		return nil, nil
	}
	object := data[at] == '{'
	if !object && data[at] != '[' {
		return nil, nil
	}
	at++
	for {
		value, ok := next()
		if !ok {
			return keys, values
		}
		if object {
			var key string
			if json.Unmarshal(value.of(data), &key) != nil {
				return keys, values
			}
			if value, ok = next(); !ok {
				return keys, values
			}
			keys = append(keys, key)
		}
		values = append(values, value)
	}
}

// acpJSONField returns the value of a field of the object in span.
func acpJSONField(data []byte, span acpJSONSpan, name string) (acpJSONSpan, bool) {
	keys, values := acpJSONParts(data, span)
	if index := slices.Index(keys, name); index >= 0 {
		return values[index], true
	}
	return acpJSONSpan{}, false
}

// acpLateKind reports whether pictures in an update of that kind come late.
// Those in what the agent says do not: a view reads them with the text.
func acpLateKind(kind string) bool {
	return strings.HasPrefix(kind, "user_message") || strings.HasPrefix(kind, "tool_call")
}

// acpLargePictures returns where the data of each larger picture is in the
// content of a notification, where its update is, and whether that is something
// the user said.
func acpLargePictures(data []byte) (pictures []acpJSONSpan, update acpJSONSpan, said bool) {
	if len(data) < acpLatePictureMinBytes || !bytes.Contains(data, []byte(`"image"`)) {
		return nil, update, false
	}
	whole := acpJSONSpan{0, len(data)}
	for whole.start < len(data) && data[whole.start] != '{' {
		whole.start++
	}
	params, ok := acpJSONField(data, whole, "params")
	if !ok {
		return nil, update, false
	}
	if update, ok = acpJSONField(data, params, "update"); !ok {
		return nil, update, false
	}
	value, ok := acpJSONField(data, update, "sessionUpdate")
	kind := strings.Trim(string(value.of(data)), `"`)
	if !ok || !acpLateKind(kind) {
		return nil, update, false
	}
	said = strings.HasPrefix(kind, "user_message")
	content, ok := acpJSONField(data, update, "content")
	if !ok {
		return nil, update, false
	}
	blocks := []acpJSONSpan{content}
	if data[content.start] == '[' {
		_, blocks = acpJSONParts(data, content)
	}
	for _, block := range blocks {
		keys, values := acpJSONParts(data, block)
		field := func(name string) []byte {
			if index := slices.Index(keys, name); index >= 0 {
				return values[index].of(data)
			}
			return nil
		}
		if string(field("type")) == `"content"` {
			index := slices.Index(keys, "content")
			if index < 0 {
				continue
			}
			keys, values = acpJSONParts(data, values[index])
		}
		if string(field("type")) != `"image"` {
			continue
		}
		if index := slices.Index(keys, "data"); index >= 0 {
			if span := values[index]; data[span.start] == '"' && span.end-span.start > acpLatePictureMinBytes {
				pictures = append(pictures, span)
			}
		}
	}
	return pictures, update, said
}

// acpPictureText returns the data of a picture as a view would have it, or ""
// if it is not what a picture has.
func acpPictureText(quoted []byte) string {
	var text string
	if bytes.IndexByte(quoted, '\\') < 0 {
		text = string(quoted[1 : len(quoted)-1])
	} else if json.Unmarshal(quoted, &text) != nil {
		return ""
	}
	for index := range len(text) {
		if c := text[index]; c <= ' ' || c >= 0x7f || c == '"' || c == '\\' {
			return ""
		}
	}
	return text
}

func acpPictureHash(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}

func acpMarkOf(text string, at uint64) acpPictureMark {
	mark := acpPictureMark{Hash: acpPictureHash(text), Size: len(text), At: at}
	encoded := text
	if strings.HasPrefix(encoded, "data:") {
		_, encoded, _ = strings.Cut(encoded, ",")
	}
	header := base64.NewDecoder(base64.StdEncoding, strings.NewReader(encoded))
	if config, _, err := image.DecodeConfig(header); err == nil {
		mark.Width, mark.Height = config.Width, config.Height
	}
	return mark
}

// acpRawPictureCopies finds string values, never object keys, that repeat a
// picture in the tool's content. Walk the quoted strings once, at any nesting
// depth. The two copies can spell the same base64 differently in JSON.
func acpRawPictureCopies(data []byte, raw acpJSONSpan, pictures map[string]bool) []acpJSONSpan {
	shortest := raw.end - raw.start + 1
	for text := range pictures {
		shortest = min(shortest, len(text)+2)
	}
	var copies []acpJSONSpan
	for pos := raw.start; raw.end-pos >= shortest; {
		quote := bytes.IndexByte(data[pos:raw.end], '"')
		if quote < 0 {
			break
		}
		start := pos + quote
		end := acpSkipJSON(data[:raw.end], start)
		pos = end
		if end-start < shortest {
			continue
		}
		for pos < raw.end && strings.IndexByte(" \t\n\r", data[pos]) >= 0 {
			pos++
		}
		if pos < raw.end && data[pos] == ':' {
			continue
		}
		// Avoid copying a large unescaped string just to look it up.
		value := data[start+1 : end-1]
		if bytes.IndexByte(value, '\\') < 0 {
			if !pictures[string(value)] {
				continue
			}
		} else if !pictures[acpPictureText(data[start:end])] {
			continue
		}
		copies = append(copies, acpJSONSpan{start, end})
	}
	return copies
}

// acpWithPicturesLate returns the notification in data with a mark in place of
// each larger picture, or data itself if it has none. The rest stays byte for
// byte as the agent sent it.
//
// Some agents send a picture twice in one update of a tool call, in its content
// and in its raw output. The second is left out then: the content has it.
//
// With mayEcho, what the user said stays as it is.
func acpWithPicturesLate(data json.RawMessage, at uint64, mayEcho bool) json.RawMessage {
	pictures, update, said := acpLargePictures(data)
	if len(pictures) == 0 || mayEcho && said {
		return data
	}
	type edit struct {
		span acpJSONSpan
		text string
	}
	var edits []edit
	raw, hasRaw := acpJSONField(data, update, "rawOutput")
	markedPictures := make(map[string]bool)
	for _, span := range pictures {
		text := acpPictureText(span.of(data))
		if text == "" {
			continue
		}
		mark, err := json.Marshal(acpMarkOf(text, at))
		if err != nil {
			continue
		}
		edits = append(edits, edit{span, `"","` + acpLatePictureField + `":` + string(mark)})
		if hasRaw {
			markedPictures[text] = true
		}
	}
	for _, span := range acpRawPictureCopies(data, raw, markedPictures) {
		edits = append(edits, edit{span, `""`})
	}
	if len(edits) == 0 {
		return data
	}
	slices.SortFunc(edits, func(x, y edit) int { return x.span.start - y.span.start })
	var marked bytes.Buffer
	from := 0
	for _, edit := range edits {
		marked.Write(data[from:edit.span.start])
		marked.WriteString(edit.text)
		from = edit.span.end
	}
	marked.Write(data[from:])
	return marked.Bytes()
}

// withPicturesLate returns message as it is sent to c while c catches up with a
// conversation.
func (c *acpBridgeClient) withPicturesLate(message acpWireMessage) acpWireMessage {
	switch {
	case !c.latePictures:
	case message.Type == "pending":
		message.Data = acpWithPicturesLate(message.Data, message.entrySequence, false)
	case message.Type == "output" && acpKeepsEvent(message.Data):
		// A view that was away tells the echo of its own prompt by the content.
		message.Data = acpWithPicturesLate(message.Data, message.Sequence, true)
	}
	return message
}

// acpKeepsEvent reports whether the transcript has a retained event too. A
// larger one is only in the replay buffer, where a view cannot ask for it.
func acpKeepsEvent(data []byte) bool {
	return len(data)+acpReplayEventOverheadBytes <= acpTranscriptEntryMaxBytes
}

// acpKeptPicture is a picture that a client is getting: its data, and the entry
// that has it.
type acpKeptPicture struct {
	hash  string
	text  string
	entry *acpTranscriptEntry
}

// sendsPictureLocked reports whether the bridge would send a view of the
// session the pictures in entry: it is still part of that conversation.
func (b *acpBridge) sendsPictureLocked(entry *acpTranscriptEntry, sessionID string) bool {
	return acpLateKind(entry.kind) &&
		b.stagedLoadLocked(entry) == nil &&
		b.sessionInTreeLocked(entry.sessionID, sessionID)
}

// keptPicture finds the picture that a view of the session asks for. Its entry
// is nil if the conversation has it no longer.
func (b *acpBridge) keptPicture(sessionID string, wanted acpPictureRequest) acpKeptPicture {
	type place struct {
		entry   *acpTranscriptEntry
		data    json.RawMessage
		spilled acpSpilledData
	}
	var likely, others []place
	b.mu.Lock()
	for _, entry := range b.transcript.entries {
		if max(entry.bytes, entry.spilled.length) < wanted.Size || !b.sendsPictureLocked(entry, sessionID) {
			continue
		}
		place := place{entry: entry, data: entry.data, spilled: entry.spilled}
		if place.spilled.file != nil {
			place.spilled.file.refs++
		}
		if entry.sequence == wanted.At {
			likely = append(likely, place)
		} else {
			others = append(others, place)
		}
	}
	b.mu.Unlock()
	places := append(likely, others...)
	defer func() {
		b.mu.Lock()
		for _, place := range places {
			b.releaseSpillLocked(place.spilled.file)
		}
		b.mu.Unlock()
	}()
	for _, place := range places {
		if place.spilled.file != nil {
			// Without the lock: it reads a file.
			place.data, _ = place.spilled.read()
		}
		pictures, _, _ := acpLargePictures(place.data)
		for _, span := range pictures {
			// Escapes only make it longer.
			if span.end-span.start-2 < wanted.Size {
				continue
			}
			text := acpPictureText(span.of(place.data))
			if len(text) == wanted.Size && acpPictureHash(text) == wanted.Hash {
				return acpKeptPicture{hash: wanted.Hash, text: text, entry: place.entry}
			}
		}
	}
	return acpKeptPicture{}
}

// stillSends reports whether the conversation still has the picture. A rewind,
// a load or the transcript's limits can have removed it since the last piece.
func (b *acpBridge) stillSends(picture acpKeptPicture, sessionID string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return slices.Contains(b.transcript.entries, picture.entry) &&
		b.sendsPictureLocked(picture.entry, sessionID)
}

// picturePiece answers a view's request for part of a picture. Only the
// goroutine that reads what client sends calls it.
func (b *acpBridge) picturePiece(client *acpBridgeClient, sessionID string, wanted acpPictureRequest) *acpPicturePiece {
	if wanted.Size <= 0 || wanted.Offset < 0 || wanted.Offset >= wanted.Size {
		return &acpPicturePiece{Gone: true}
	}
	picture := client.picture
	client.picture = acpKeptPicture{}
	if picture.hash != wanted.Hash || len(picture.text) != wanted.Size || !b.stillSends(picture, sessionID) {
		// Another entry can have the same picture.
		picture = b.keptPicture(sessionID, wanted)
	}
	if picture.entry == nil || !b.stillSends(picture, sessionID) {
		return &acpPicturePiece{Gone: true}
	}
	limit := acpLatePicturePieceBytes
	if wanted.Limit > 0 {
		limit = min(limit, wanted.Limit)
	}
	end := min(wanted.Offset+limit, len(picture.text))
	if end < len(picture.text) {
		// The view asks for the last piece last.
		client.picture = picture
	}
	return &acpPicturePiece{Data: picture.text[wanted.Offset:end]}
}
