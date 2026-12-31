package main

import (
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"slices"
	"strings"
)

// Images a client still has from before it reconnected.
//
// An app that lost its connection has the image data the last one brought. It
// names that data when it attaches again, by its content, so that a name can
// mean nothing else: not another window's image of the same id, nor what a
// program sent under that id since. A transmission of such data then goes to
// that client with the name in place of the data, and is the same command to
// it in every other way. So what gets sent, when, and in which order stays as
// it is for a client that has nothing.

// heldImageName names image data, as decoded from its base64, by the first 24
// hex digits of its SHA-256.
func heldImageName(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:12])
}

// nameHeldImages returns data with the name in place of the data in each
// transmission of an image in held: t=h, a medium of ours, and the name as the
// payload. One that is not all in data, or not in one piece, stays as it is.
func nameHeldImages(data []byte, held []string) []byte {
	if len(held) == 0 {
		return data
	}
	var out []byte
	kept := 0
	for at := 0; ; {
		next := bytes.Index(data[at:], []byte("\x1b_G"))
		if next < 0 {
			break
		}
		start := at + next
		end, control, payload := kittyTransmissionAt(data, start)
		if end < 0 {
			at = start + 1
			continue
		}
		at = end
		name := heldImageName(payload)
		if !slices.Contains(held, name) {
			continue
		}
		out = append(append(out, data[kept:start]...), "\x1b_G"...)
		for _, key := range strings.Split(control, ",") {
			if !strings.HasPrefix(key, "m=") && !strings.HasPrefix(key, "t=") {
				out = append(append(out, key...), ',')
			}
		}
		out = append(append(out, "t=h;"...), base64.StdEncoding.EncodeToString([]byte(name))...)
		out = append(out, "\x1b\\"...)
		kept = end
	}
	if kept == 0 {
		return data
	}
	return append(out, data[kept:]...)
}

// kittyTransmissionAt returns the end of the image transmission that starts at
// start, the keys of its first command and its data, or an end of -1 when
// there is none or not all of it follows in one piece.
func kittyTransmissionAt(data []byte, start int) (end int, control string, payload []byte) {
	var keys map[string]string
	for at := start; bytes.HasPrefix(data[at:], []byte("\x1b_G")); at = end {
		var part string
		end, part, _ = kittyGraphicsControlAt(data, at)
		if end <= at {
			return -1, "", nil
		}
		partKeys := parseKittyControl(part)
		if at == start {
			control, keys = part, partKeys
			if !slices.Contains([]string{"t", "T"}, cmp.Or(keys["a"], "t")) ||
				cmp.Or(keys["t"], "d") != "d" || kittyBareContinuation(keys) {
				return -1, "", nil
			}
		} else if !kittyBareContinuation(partKeys) || cmp.Or(partKeys["q"], keys["q"]) != keys["q"] {
			// A later part may only change how much is answered.
			return -1, "", nil
		}
		body, ended := bytes.CutSuffix(data[at+len("\x1b_G"):end], []byte("\x1b\\"))
		if !ended || slices.ContainsFunc(body, func(c byte) bool { return c < ' ' || c > '~' }) {
			// The client may end the command elsewhere.
			return -1, "", nil
		}
		_, body, _ = bytes.Cut(body, []byte(";"))
		payload = append(payload, decodeLenientBase64(body)...)
		if partKeys["m"] != "1" {
			return end, control, payload
		}
	}
	return -1, "", nil
}
