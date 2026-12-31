package main

import (
	"encoding/base64"
	"fmt"
	"strings"
	"testing"
)

// heldTestImage is the data of an image of 30 by 100 pixels and what sends it, in parts as a
// program does. Its name is the one that the app gives the same data
// (test/domain/services/monkeymux_service_cases.dart).
func heldTestImage(seed byte) (data []byte, send func(keys string) string) {
	data = make([]byte, 9000)
	for i := range data {
		data[i] = byte(i)*7 + byte(i>>8) + seed
	}
	return data, func(keys string) string {
		var out strings.Builder
		encoded := base64.StdEncoding.EncodeToString(data)
		for at := 0; at < len(encoded); at += 4096 {
			more := 0
			if at+4096 < len(encoded) {
				more = 1
			}
			if at == 0 {
				fmt.Fprintf(&out, "\x1b_G%s,m=%d;%s\x1b\\", keys, more, encoded[:4096])
			} else {
				fmt.Fprintf(&out, "\x1b_Gm=%d;%s\x1b\\", more, encoded[at:min(at+4096, len(encoded))])
			}
		}
		return out.String()
	}
}

// named is the command that names an image instead of sending it.
func named(keys, name string) string {
	return "\x1b_G" + keys + ",t=h;" + base64.StdEncoding.EncodeToString([]byte(name)) + "\x1b\\"
}

func TestNameHeldImages(t *testing.T) {
	data, send := heldTestImage(0)
	_, sendOther := heldTestImage(1)
	name := heldImageName(data)
	if want := "5645a81c81e22cc05c962c16"; name != want {
		t.Errorf("the image is named %s, but %s by the app", name, want)
	}
	const keys = "a=T,f=100,i=5,c=2,r=1,C=1,q=2"
	quiet := strings.ReplaceAll(send(keys), "\x1b_Gm=", "\x1b_Gq=2,m=")
	for test, c := range map[string]struct{ sent, want string }{
		"nothing":              {"", ""},
		"text":                 {"text\x1b[2J", "text\x1b[2J"},
		"an image":             {send(keys), named(keys, name)},
		"between text":         {"one" + send(keys) + "two" + send("a=t,I=7") + "\x1b[m", "one" + named(keys, name) + "two" + named("a=t,I=7", name) + "\x1b[m"},
		"no action":            {send("i=5"), named("i=5", name)},
		"direct data by name":  {send("a=t,t=d,i=5"), named("a=t,i=5", name)},
		"the same quiet again": {quiet, named(keys, name)},
		"one of two":           {sendOther(keys) + send(keys), sendOther(keys) + named(keys, name)},
		// These go as they are.
		"another image":          {sendOther(keys), sendOther(keys)},
		"other quiet later":      {strings.ReplaceAll(send("a=T,i=5"), "\x1b_Gm=", "\x1b_Gq=2,m="), ""},
		"a query":                {send("a=q,i=5"), ""},
		"a frame":                {send("a=f,i=5"), ""},
		"a file":                 {send("a=t,t=f,i=5"), ""},
		"text between parts":     {strings.Replace(send(keys), "\x1b_Gm=", "text\x1b_Gm=", 1), ""},
		"another image in parts": {strings.Replace(send(keys), "\x1b_Gm=", "\x1b_Ga=p,i=6,m=1\x1b\\\x1b_Gm=", 1), ""},
		"without its end":        {strings.TrimSuffix(send(keys), "\x1b\\"), ""},
		"without its last part":  {send(keys)[:strings.LastIndex(send(keys), "\x1b_G")], ""},
		"without its first part": {send(keys)[strings.Index(send(keys), "\x1b_Gm="):], ""},
		"only its last part":     {"\x1b_Gm=0;" + base64.StdEncoding.EncodeToString(data) + "\x1b\\", ""},
		"a bell in it":           {strings.Replace(send(keys), ";", ";\a", 1), ""},
		"cancelled":              {strings.Replace(send(keys), ";", ";\x18", 1), ""},
	} {
		if c.want == "" {
			c.want = c.sent
		}
		if got := string(nameHeldImages([]byte(c.sent), []string{"unknown", name})); got != c.want {
			t.Errorf("%s: got %d bytes %.200q, want %d bytes %.200q", test, len(got), got, len(c.want), c.want)
		}
		if got := string(nameHeldImages([]byte(c.sent), nil)); got != c.sent {
			t.Errorf("%s: changed for a client that has nothing", test)
		}
	}
}

// TestAttachNamesHeldImages covers a client that comes back: it gets the very
// output of one that has nothing, but for the data it still has. An image that
// the program has replaced or never sent before is there in full, and another
// client gets everything.
func TestAttachNamesHeldImages(t *testing.T) {
	const count = maxReplayedKittyImages + 2
	var held []string
	stream := "\x1b[?1049h\x1b[2J\x1b[H"
	for id := 1; id <= count; id++ {
		data, send := heldTestImage(byte(id))
		held = append(held, heldImageName(data))
		stream += fmt.Sprintf("\x1b[%d;1Hrow %d", id, id) + send(fmt.Sprintf("a=T,f=24,s=30,v=100,i=%d,c=2,r=1,C=1,q=2", id))
	}
	replaced, send := heldTestImage(100)
	stream += "\x1b[2;1H" + send("a=T,f=24,s=30,v=100,i=2,c=2,r=1,C=1,q=2") + "\x1b[33;7H"
	painted, sendPainted := heldTestImage(3)
	for name, redraw := range map[string]string{
		"no redraw":                 "",
		"an update":                 "\x1b[30;1Hspinner tick",
		"a redraw that sends again": clearScreen + "\x1b[3;1H" + sendPainted("a=T,f=24,s=30,v=100,i=3,c=2,r=1,C=1,q=2") + "\x1b[?2026l",
	} {
		t.Run(name, func(t *testing.T) {
			outputs := map[bool]string{}
			for _, back := range []bool{false, true} {
				names := held
				if !back {
					names = nil
				}
				server, window, conn := attachDuringRedraw(t, stream, names...)
				beside := &recordingConn{}
				client := registerTestAttachClient(t, server, beside, "monkeyssh-2-0", 80, 40)
				server.holdAttachImages(client, window)
				server.handleWindowOutput(window.id, []byte(redraw))
				resumeHeldRedraw(t, server, window)
				server.handleWindowOutput(window.id, []byte("\x1b[8;1H"+sendPainted("a=T,f=24,s=30,v=100,i=9,c=2,r=1,C=1,q=2")))
				waitForTestAttachWrites(t, server)
				outputs[back] = conn.String()
				if got := beside.String(); strings.Contains(got, "t=h") || !strings.Contains(got, base64.StdEncoding.EncodeToString(painted)[:4096]) {
					t.Errorf("the client beside it did not get every image: %.300q", got)
				}
			}
			got := outputs[true]
			if want := string(nameHeldImages([]byte(outputs[false]), held)); got != want {
				t.Errorf("got %d bytes, want the %d bytes of a client that has nothing, with names", len(got), len(want))
			}
			sent := base64.StdEncoding.EncodeToString(replaced)[:4096]
			if strings.Count(got, sent) != 1 || len(got) > len(replaced)*4/3+4000 {
				t.Errorf("got %d bytes, want one image in full, the replaced one: %.300q", len(got), got)
			}
			for id := 1; id <= count; id++ {
				name := base64.StdEncoding.EncodeToString([]byte(held[id-1]))
				if times := strings.Count(got, name); (times > 0) != (id != 2) {
					t.Errorf("image %d was named %d times", id, times)
				}
			}
		})
	}
}
