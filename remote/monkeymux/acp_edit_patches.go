package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"sync"
	"unicode/utf8"
)

// Some agents report an edit with the whole file as it was and as it is, so a
// change of two lines in a file of 50 KB takes 100 KB. A client that says so in
// its hello gets the changed lines instead, with three lines around them. The
// app shows no more than that of whole files either, and finds the same lines
// in them (_buildUnifiedDiff in lib/presentation/models/acp_timeline_mapper.dart;
// testdata/acp_edit_patches.json holds both to it).
//
// The bridge keeps what the agent sent, and every other client gets that. So
// does this one whenever the lines cannot stand for the files. A request for
// permission is never changed: it goes to people as the agent made it.

const (
	acpEditPatchesCapability = "edit_patches"
	// acpEditPatchFormat marks a patch made here, which has only hunks.
	acpEditPatchFormat = "monkeymux_hunks"
	acpEditMinBytes    = 4 * 1024
	// acpEditMaxLines bounds the lines of both files. How many changed ones the
	// search for them finds, and how many equal ones it passes, is as in the app,
	// which cuts a change of more than acpEditMaxHunks bytes and a line of more
	// than acpEditMaxContext around it. Lines that were only added or only taken
	// out in one place need no search, and the app shows them all too.
	acpEditMaxLines     = 100_000
	acpEditMaxChanges   = 256
	acpEditMaxEqual     = 500_000
	acpEditMaxHunks     = 128 * 1024
	acpEditMaxContext   = 16 * 1024
	acpEditContextLines = 3
	// What was made is kept for the next client, or the next attach.
	acpEditKeptEvents = 512
	acpEditKeptBytes  = 4 * 1024 * 1024
)

// acpEditPatches holds events with patches by the hash of what the agent sent,
// and nil for one that goes as it is.
type acpEditPatches struct {
	mu    sync.Mutex
	kept  map[[sha256.Size]byte]json.RawMessage
	order [][sha256.Size]byte
	bytes int
}

// patchEdits returns message as client takes it.
func (b *acpBridge) patchEdits(client *acpBridgeClient, message acpWireMessage) acpWireMessage {
	if client.editPatches {
		message.Data = b.edits.patched(message.Data)
	}
	return message
}

func (p *acpEditPatches) patched(data json.RawMessage) json.RawMessage {
	if len(data) < acpEditMinBytes || !bytes.Contains(data, []byte(`"oldText"`)) {
		return data
	}
	key := sha256.Sum256(data)
	p.mu.Lock()
	defer p.mu.Unlock()
	patched, known := p.kept[key]
	if !known {
		patched = patchAcpEdits(data)
		for len(p.order) > 0 && (len(p.order) >= acpEditKeptEvents || p.bytes+len(patched) > acpEditKeptBytes) {
			p.bytes -= len(p.kept[p.order[0]])
			delete(p.kept, p.order[0])
			p.order = p.order[1:]
		}
		if p.kept == nil {
			p.kept = make(map[[sha256.Size]byte]json.RawMessage)
		}
		if len(patched) <= acpEditKeptBytes {
			p.kept[key] = patched
			p.order = append(p.order, key)
			p.bytes += len(patched)
		}
	}
	if patched == nil {
		return data
	}
	return patched
}

// patchAcpEdits returns the tool call update in data with a patch in place of
// each pair of files, or nil if there is nothing to replace.
func patchAcpEdits(data json.RawMessage) json.RawMessage {
	frame := acpFields(data)
	params := acpFields(frame["params"])
	update := acpFields(params["update"])
	kind := string(update["sessionUpdate"])
	if string(frame["method"]) != `"session/update"` || kind != `"tool_call"` && kind != `"tool_call_update"` {
		return nil
	}
	var content []json.RawMessage
	if json.Unmarshal(update["content"], &content) != nil {
		return nil
	}
	found := false
	for index, item := range content {
		fields := acpFields(item)
		var oldText, newText string
		if string(fields["type"]) != `"diff"` || fields["changes"] != nil || fields["patch"] != nil ||
			json.Unmarshal(fields["oldText"], &oldText) != nil || json.Unmarshal(fields["newText"], &newText) != nil {
			continue
		}
		hunks := acpEditHunks(oldText, newText)
		if hunks == "" {
			continue
		}
		delete(fields, "oldText")
		delete(fields, "newText")
		fields["patch"] = encodeAcpEdit(map[string]string{"format": acpEditPatchFormat, "text": hunks})
		content[index], found = encodeAcpEdit(fields), true
	}
	if !found {
		return nil
	}
	update["content"] = encodeAcpEdit(content)
	params["update"] = encodeAcpEdit(update)
	frame["params"] = encodeAcpEdit(params)
	return encodeAcpEdit(frame)
}

func encodeAcpEdit(value any) json.RawMessage {
	var buf bytes.Buffer
	encoder := json.NewEncoder(&buf)
	encoder.SetEscapeHTML(false)
	_ = encoder.Encode(value) // strings, and JSON that was just read
	return bytes.TrimSuffix(buf.Bytes(), []byte{'\n'})
}

// acpEditHunks returns the hunks of a unified diff that make newText out of
// oldText, or nothing where the whole texts should go: one of them is empty or
// not valid Unicode, too much changed to look for it, or the hunks are longer
// than half of both or than the app shows. A line ends before each line feed,
// so that a carriage return belongs to its line and a text that ends with a
// line feed has an empty last line.
func acpEditHunks(oldText, newText string) string {
	if oldText == "" || newText == "" || oldText == newText ||
		strings.Count(oldText, "\n")+strings.Count(newText, "\n") > acpEditMaxLines ||
		strings.ContainsRune(oldText, utf8.RuneError) || strings.ContainsRune(newText, utf8.RuneError) {
		return ""
	}
	oldLines, newLines := strings.Split(oldText, "\n"), strings.Split(newText, "\n")
	shorter := min(len(oldLines), len(newLines))
	before, after := 0, 0
	for before < shorter && oldLines[before] == newLines[before] {
		before++
	}
	for after < shorter-before && oldLines[len(oldLines)-1-after] == newLines[len(newLines)-1-after] {
		after++
	}
	changes, ok := acpEditSteps(oldLines[before:len(oldLines)-after], newLines[before:len(newLines)-after])
	if !ok {
		return ""
	}
	steps := strings.Repeat(" ", before) + changes + strings.Repeat(" ", after)

	var hunks strings.Builder
	oldAt, newAt := 0, 0
	for at := 0; ; {
		change := strings.IndexAny(steps[at:], "+-")
		if change < 0 {
			break
		}
		start, end := at+max(0, change-acpEditContextLines), at+change
		// Changes with little between them share a hunk.
		for next := 0; next >= 0 && next <= 2*acpEditContextLines; next = strings.IndexAny(steps[end:], "+-") {
			end += next + 1
		}
		end = min(end+acpEditContextLines, len(steps))
		oldAt, newAt = oldAt+start-at, newAt+start-at
		hunk := steps[start:end]
		oldCount, newCount := len(hunk)-strings.Count(hunk, "+"), len(hunk)-strings.Count(hunk, "-")
		// Neither count is 0, since a text has at least one line, which stands in
		// the hunk as context if nothing else.
		fmt.Fprintf(&hunks, "@@ -%d,%d +%d,%d @@\n", oldAt+1, oldCount, newAt+1, newCount)
		for _, step := range []byte(hunk) {
			line := ""
			if step != '+' {
				line = oldLines[oldAt]
				oldAt++
			}
			if step != '-' {
				line = newLines[newAt]
				newAt++
			}
			if step == ' ' && len(line) > acpEditMaxContext {
				return ""
			}
			hunks.WriteByte(step)
			hunks.WriteString(line)
			hunks.WriteByte('\n')
		}
		at = end
	}
	if hunks.Len() > min((len(oldText)+len(newText))/2, acpEditMaxHunks) {
		return ""
	}
	if made, ok := applyAcpEditHunks(oldText, hunks.String()); !ok || made != newText {
		return ""
	}
	return hunks.String()
}

// acpEditSteps returns what makes newLines out of oldLines, a byte for each
// line: '-' takes one out, '+' adds one and ' ' keeps one. It is Myers'
// algorithm just as the app has it in _buildMyersDiff, since several answers can
// be right, and says false for more than acpEditMaxChanges or acpEditMaxEqual.
// Where one side has no lines there is nothing to search, here and there.
func acpEditSteps(oldLines, newLines []string) (string, bool) {
	limit := min(len(oldLines)+len(newLines), acpEditMaxChanges)
	if len(oldLines) == 0 || len(newLines) == 0 {
		return strings.Repeat("-", len(oldLines)) + strings.Repeat("+", len(newLines)), true
	}
	// reached[offset+d] is how far in oldLines the path got on diagonal d.
	offset := limit + 1
	reached := slices.Repeat([]int{-1}, 2*limit+3)
	reached[offset+1] = 0
	added := func(reached []int, offset, distance, diagonal int) bool {
		return diagonal == -distance ||
			diagonal != distance && reached[offset+diagonal-1] < reached[offset+diagonal+1]
	}
	equal := 0
	var trace [][]int
	for distance := 0; distance <= limit; distance++ {
		trace = append(trace, slices.Clone(reached[offset-distance-1:offset+distance+2]))
		for diagonal := -distance; diagonal <= distance; diagonal += 2 {
			oldAt := reached[offset+diagonal-1] + 1
			if added(reached, offset, distance, diagonal) {
				oldAt = reached[offset+diagonal+1]
			}
			newAt := oldAt - diagonal
			for oldAt < len(oldLines) && newAt < len(newLines) && oldLines[oldAt] == newLines[newAt] {
				oldAt++
				newAt++
				equal++
			}
			if equal > acpEditMaxEqual {
				return "", false
			}
			reached[offset+diagonal] = oldAt
			if oldAt < len(oldLines) || newAt < len(newLines) {
				continue
			}
			// Back from the end, which has the steps in reverse.
			var steps []byte
			for ; distance > 0; distance-- {
				diagonal := oldAt - newAt
				step, from := byte('-'), diagonal-1
				if added(trace[distance], distance+1, distance, diagonal) {
					step, from = '+', diagonal+1
				}
				oldFrom := trace[distance][distance+1+from]
				for kept := min(oldAt-oldFrom, newAt-(oldFrom-from)); kept > 0; kept-- {
					steps = append(steps, ' ')
				}
				steps = append(steps, step)
				oldAt, newAt = oldFrom, oldFrom-from
			}
			steps = append(steps, bytes.Repeat([]byte{' '}, oldAt)...)
			slices.Reverse(steps)
			return string(steps), true
		}
	}
	return "", false
}

// applyAcpEditHunks returns what hunks make of text. It says false if a line
// that they keep or take out is not in its place.
func applyAcpEditHunks(text, hunks string) (string, bool) {
	oldLines, lines := strings.Split(text, "\n"), strings.Split(strings.TrimSuffix(hunks, "\n"), "\n")
	var made []string
	at := 0
	for next := 0; next < len(lines); {
		var oldStart, oldCount, newStart, newCount int
		if _, err := fmt.Sscanf(lines[next], "@@ -%d,%d +%d,%d @@",
			&oldStart, &oldCount, &newStart, &newCount); err != nil {
			return "", false
		}
		next++
		start := oldStart - 1
		if start < at || start > len(oldLines) {
			return "", false
		}
		made = append(made, oldLines[at:start]...)
		at = start
		if len(made) != newStart-1 {
			return "", false
		}
		for ; oldCount > 0 || newCount > 0; next++ {
			if next == len(lines) || lines[next] == "" {
				return "", false
			}
			step, line := lines[next][0], lines[next][1:]
			if step != '+' {
				if at == len(oldLines) || oldLines[at] != line {
					return "", false
				}
				at++
				oldCount--
			}
			if step != '-' {
				made = append(made, line)
				newCount--
			}
		}
	}
	return strings.Join(append(made, oldLines[at:]...), "\n"), true
}
