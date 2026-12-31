package main

import (
	"bytes"
	"encoding/json"
	"slices"
)

// Claude's adapter sends a picture that a tool returns twice in one update: in
// content, which clients show, and in rawOutput, the result as the model got
// it. A screenshot is some 500 KB, so the second copy doubles what every device
// downloads, and it can make the update too large for the transcript. Other
// agents send a picture only in rawOutput, where it must stay.

// acpPictureCopyMinBytes is the smallest frame searched for a second copy.
const acpPictureCopyMinBytes = 16 * 1024

// withoutPictureCopies empties the data of each picture in the rawOutput of a
// tool call that is also the data of a picture in the content of the same
// update, and keeps every other byte of frame, which is valid JSON. Where it
// cannot be sure of the place, the copy stays.
func withoutPictureCopies(frame json.RawMessage) json.RawMessage {
	if len(frame) < acpPictureCopyMinBytes || !bytes.Contains(frame, []byte(`"base64"`)) {
		return frame
	}
	message := acpFields(frame)
	update := acpFields(acpFields(message["params"])["update"])
	if string(message["method"]) != `"session/update"` ||
		!slices.Contains([]string{`"tool_call"`, `"tool_call_update"`}, string(update["sessionUpdate"])) {
		return frame
	}
	var content []map[string]json.RawMessage
	var output []json.RawMessage
	if json.Unmarshal(update["content"], &content) != nil || json.Unmarshal(update["rawOutput"], &output) != nil {
		return frame
	}
	shown := map[string]bool{}
	for _, item := range content {
		block := acpFields(item["content"])
		if string(item["type"]) == `"content"` && string(block["type"]) == `"image"` {
			shown[string(block["data"])] = true
		}
	}
	end := onlyIndex(frame, update["rawOutput"])
	if end < 0 || len(shown) == 0 {
		return frame
	}
	var parts [][]byte
	kept := 0
	for _, raw := range output {
		// Only commas and spaces lie between two blocks, so the next match is
		// this block.
		next := bytes.Index(frame[end:], raw)
		if next < 0 {
			return frame
		}
		start := end + next
		end = start + len(raw)
		block := acpFields(raw)
		source := acpFields(block["source"])
		if string(block["type"]) != `"image"` || string(source["type"]) != `"base64"` || !shown[string(source["data"])] {
			continue
		}
		if at := onlyIndex(raw, source["data"]); at >= 0 {
			parts = append(parts, frame[kept:start+at], []byte(`""`))
			kept = start + at + len(source["data"])
		}
	}
	if len(parts) == 0 {
		return frame
	}
	return slices.Concat(append(parts, frame[kept:])...)
}

// onlyIndex returns where part is in data, or -1 if it is not there or there
// more than once.
func onlyIndex(data, part []byte) int {
	at := bytes.Index(data, part)
	if len(part) == 0 || at < 0 || bytes.Contains(data[at+1:], part) {
		return -1
	}
	return at
}
