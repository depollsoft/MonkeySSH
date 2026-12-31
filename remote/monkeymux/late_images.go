package main

import (
	"bytes"
	"cmp"
	"slices"
	"strconv"
)

// Images after the text of a window's frame.
//
// An image is a hundred times larger than the text of the screen it is on,
// and a client reads its output in order. Whatever stands behind an image
// waits for it, for many seconds on a slow link. So the images that the text
// does not need go after it: see splitLateImagesLocked for the frame painted
// from the screen model, and attachImages for a client that has just come.

// replayImage is a retained image as a replay sends it.
type replayImage struct {
	id string
	// root is its store-only transmission, nil when the client holds it.
	root []byte
	// numbers gives it the image numbers (I=) it has.
	numbers []byte
	// animation holds its other frames.
	animation []byte
}

func (image replayImage) size() int {
	return len(image.root) + len(image.numbers) + len(image.animation)
}

func (image replayImage) appendTo(out []byte) []byte {
	return append(append(append(out, image.root...), image.numbers...), image.animation...)
}

func replayImagesSize(images []replayImage) int {
	size := 0
	for _, image := range images {
		size += image.size()
	}
	return size
}

func replayImageIDs(images []replayImage) []string {
	ids := make([]string, 0, len(images))
	for _, image := range images {
		ids = append(ids, image.id)
	}
	return ids
}

func appendReplayImages(out []byte, images []replayImage) []byte {
	if len(images) == 0 {
		return out
	}
	out = slices.Grow(out, replayImagesSize(images))
	for _, image := range images {
		out = image.appendTo(out)
	}
	return out
}

// windowFrame is a frame painted from the screen model.
type windowFrame struct {
	// text paints the window. The cells of the images that come after it
	// stay empty until then.
	text []byte
	// images holds those images with their placements (appendLateImages).
	images []byte
	// imageIDs names every image that the frame sends, in text or in images.
	imageIDs []string
	// late reports that no image is in text, neither its data nor a placement.
	late bool
	// afterRedraw reports that images show the screen as the program's redraw
	// left it, so they go behind that as well.
	afterRedraw bool
}

// output is what a client gets: the frame between before and after, with the
// text shown at once, before the images have arrived.
func (frame windowFrame) output(before, after []byte) []byte {
	if len(frame.images) == 0 {
		return wrapSynchronizedTerminalOutput(nil, slices.Concat(before, frame.text, after))
	}
	if frame.afterRedraw {
		return append(wrapSynchronizedTerminalOutput(before, slices.Concat(frame.text, after)), frame.images...)
	}
	return slices.Concat(
		wrapSynchronizedTerminalOutput(before, frame.text),
		frame.images,
		wrapSynchronizedTerminalOutput(nil, after),
	)
}

// splitLateImagesLocked divides the images of a frame of screen into those
// to send before its text and those to send after it.
//
// Placeholder cells are text that shows an image, and a virtual placement
// needs its image. The client could show another window's image of the same id
// there, and asks for an image it lacks, so these images go first, as does
// one the client holds. The relative placements a window keeps all hang off
// virtual ones.
func (w *muxWindow) splitLateImagesLocked(
	screen *terminalScreen,
	images []replayImage,
) (first, late []replayImage) {
	if !screen.takesLateImages() {
		return images, nil
	}
	inText := append(screen.PlaceholderImageIDs(), w.kittyPlacementImageIDsLocked()...)
	for _, image := range images {
		// A cell may carry only the low 8 or 24 bits of the id.
		id, _ := strconv.ParseUint(image.id, 10, 32)
		shown := slices.ContainsFunc([]uint64{0xFF, 0xFFFFFF, 0xFFFFFFFF}, func(bits uint64) bool {
			return slices.Contains(inText, strconv.FormatUint(id&bits, 10))
		})
		if len(image.root) == 0 || shown {
			first = append(first, image)
		} else {
			late = append(late, image)
		}
	}
	return first, late
}

// redrawWithoutImages returns redraw without the commands that send and place
// images, those that come behind it instead, so that its text need not wait for
// them. It reports false when that would change more: images may lack one that
// redraw uses, placing an image may move the cursor, a placement may hang off
// another, the program may wait for the answer to a command, and an animation
// has to stay in order. The client gives an iTerm2 image an id of its own,
// which one of images could have too.
func redrawWithoutImages(redraw []byte, images []string) (text []byte, ok bool) {
	if bytes.Contains(redraw, []byte("\x1b]1337;File=")) {
		return nil, false
	}
	more := false
	for {
		start := bytes.Index(redraw, []byte("\x1b_G"))
		if start < 0 {
			return append(text, redraw...), !more
		}
		end, control, _ := kittyGraphicsControlAt(redraw, start)
		if end <= start {
			return nil, false
		}
		keys := parseKittyControl(control)
		quiet, _ := kittyNumber(keys["q"])
		switch action := cmp.Or(keys["a"], "t"); {
		case more:
			// The next part of an image's data, which may end the quiet. Any
			// other command abandons it.
			if !kittyBareContinuation(keys) || keys["q"] != "" && quiet <= 0 {
				return nil, false
			}
		case action == "d":
			text = append(text, redraw[:end]...)
			redraw = redraw[end:]
			continue
		case action != "t" && action != "T" && action != "p",
			!slices.Contains(images, kittyIDValue(keys["i"])),
			keys["P"] != "",
			quiet <= 0,
			action != "t" && keys["C"] != "1" && keys["U"] != "1":
			return nil, false
		}
		more = keys["m"] == "1"
		text = append(text, redraw[:start]...)
		redraw = redraw[end:]
	}
}

// placesImagesAfterRedraw reports whether s, the model after redraw, has the
// images where a client has them that applied redraw to frame, the text of the
// screen before it. It has not when redraw scrolled an image off the screen: the
// client crops that one, or keeps it in its scrollback. Nor has it when the size
// changed in between, unless redraw painted over all that this moved. The
// cursor goes to where s has it once the images are placed.
func (s *terminalScreen) placesImagesAfterRedraw(before *terminalScreen, frame, redraw []byte) bool {
	if s.kittyScrolledOff != before.kittyScrolledOff {
		return false
	}
	if s.width == before.width && s.height == before.height {
		return true
	}
	client := newTerminalScreen(s.width, s.height)
	client.Write(frame)
	client.Write(redraw)
	return vtRowsEqual(client.grid().rows, s.grid().rows)
}

// foregroundReplayPartsLocked returns what a window whose program redraws it
// needs before that redraw: the main screen behind an alternate-screen
// program, the images of the replay and those that follow it.
//
// The foreground app redraws its own cells on reattach (driven by a resize),
// so we must not replay the visible history or it would draw twice. We do,
// however, replay any retained Kitty graphics image transmissions:
// placeholder-protocol clients (e.g. Copilot CLI) transmit an image once and
// then only re-emit the placeholder cells, so without restoring the image
// bytes the redrawn placeholders would have nothing to composite and render
// blank. The retained transmissions survive eviction from the rolling visible
// history and are store-only (a=T downgraded to a=t) so they produce no
// visible output themselves.
func (w *muxWindow) foregroundReplayPartsLocked(
	clientHas map[string]uint32,
) (mainScreen []byte, images, followUp []replayImage) {
	images, replayed := w.kittySelectedImagesLocked(clientHas)
	// The images the main screen behind an alternate-screen application
	// places again have to reach it before its frame, inside the replay,
	// so they share what the replay may carry.
	mainScreen, mainImages := w.mainScreenReplayLocked(
		maxReplayedKittyImageBytes - replayImagesSize(images),
	)
	followUp, _ = w.kittyFrameImagesLocked(
		replayed,
		clientHas,
		maxKittyImageRepairBytes-replayImagesSize(images)-mainImages,
		w.screenLocked().KittyPlacementImageIDs(),
	)
	return mainScreen, images, followUp
}

// attachImages holds the images that a client which has just attached, or
// taken over from another, still lacks, with the kept placements that show
// some of them.
//
// Either asks the program to redraw and holds back its output for a
// moment (pauseAttachForwardingForRedrawLocked). Either a frame from the
// screen model takes the place of that redraw, and brings its images itself,
// or the redraw goes out as the program wrote it, and the images go before it,
// since it may place some that the program sent before the client came.
type attachImages struct {
	images     []replayImage
	placements []byte
}

// before returns the images to send before redraw, all but those it sends
// itself.
func (images attachImages) before(redraw map[string]struct{}) []byte {
	var out []byte
	for _, image := range images.images {
		if _, ok := redraw[image.id]; !ok {
			out = image.appendTo(out)
		}
	}
	return append(out, images.placements...)
}

// heldImagesOutsideLocked returns the held images that frame does not send, to
// send before it, as they are now: the program may have deleted or replaced
// some since. The kept placements are in the frame.
func (w *muxWindow) heldImagesOutsideLocked(held attachImages, frame windowFrame) []byte {
	ids := slices.DeleteFunc(replayImageIDs(held.images), func(id string) bool {
		return slices.Contains(frame.imageIDs, id)
	})
	return appendReplayImages(nil, w.kittyReplayImagesOntoLocked(
		ids, 0, maxKittyImageRepairBytes, w.alternateScreenModeActiveLocked(),
	))
}

// attachReplayLocked returns the replay of window, the active one, for a
// client that attaches or takes over, and the images to queue behind it. The
// window of a program that answers a resize has its images held instead, for
// holdAttachImages once that resize is asked for.
func (s *muxServer) attachReplayLocked(window *muxWindow) (replay, followUp []byte, hold bool) {
	if window == nil || window.closed || !window.usesForegroundRedrawReplayLocked() {
		replay, followUp = s.activeReplayWithImageFollowUpLocked()
		return replay, followUp, false
	}
	mainScreen, _ := window.mainScreenReplayLocked(maxReplayedKittyImageBytes)
	return buildWindowReplay(window, mainScreen, nil, s.keyboardModesUsed), nil, true
}

// holdAttachImages keeps the images of window, as they are now, for client
// until the redraw pause that has just begun ends, or sends them at once when
// none has. The pause ends by its own timer, whatever the program does. A
// window that is closed or left before that needs them no longer: the one
// shown instead brings its own.
func (s *muxServer) holdAttachImages(client *attachClient, window *muxWindow) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if window.closed {
		return
	}
	_, images, more := window.foregroundReplayPartsLocked(nil)
	held := attachImages{images: append(images, more...), placements: window.kittyPlacementReplayLocked()}
	switch {
	case window.redrawForwardingPaused:
		if window.redrawForwardingAttachImages == nil {
			window.redrawForwardingAttachImages = map[*attachClient]attachImages{}
		}
		window.redrawForwardingAttachImages[client] = held
	case s.activeID == window.id:
		client.enqueueAttachImages(held.before(nil), 0)
	}
}

// imagesInRedrawLocked names the images that redraw sends itself before it uses
// them. It names none when redraw changes the screen, as the client keeps the
// images of each screen apart, or names an image by its number alone, which may
// have stood for another image then than it does now.
func (w *muxWindow) imagesInRedrawLocked(redraw []byte) map[string]struct{} {
	if len(kittyScreenModeChanges(redraw)) > 0 {
		return nil
	}
	images := w.kittyImageIDsTransmittedInLocked(redraw)
	var sent []string
	for len(images) > 0 {
		start := bytes.Index(redraw, []byte("\x1b_G"))
		if start < 0 {
			break
		}
		end, control, _ := kittyGraphicsControlAt(redraw, start)
		redraw = redraw[max(end, start+1):]
		keys := parseKittyControl(control)
		id := kittyIDValue(keys["i"])
		if id == "" && kittyIDValue(keys["I"]) != "" {
			return nil
		}
		switch cmp.Or(keys["a"], "t") {
		case "d":
			continue
		case "t", "T":
			sent = append(sent, id)
		}
		// It uses the image, or the one of its parent, before redraw sent it.
		for _, used := range []string{id, kittyIDValue(keys["P"])} {
			if !slices.Contains(sent, used) {
				delete(images, used)
			}
		}
	}
	return images
}

// enqueueAttachImages queues images before output of the size the caller
// queues next. Nothing would send an image again that was left out for want of
// room, so a queue too full for both counts only the part that fits: the limit
// then neither drops an image nor closes the client over it. It does so for one
// batch at a time. A client too slow to take that before the next is closed at
// the limit, as it is for other output.
func (c *attachClient) enqueueAttachImages(images []byte, output int) {
	if len(images) == 0 {
		return
	}
	c.queueMu.Lock()
	room := attachWriteQueueLimitBytes - c.queuedBytes - output
	if c.uncountedBytes > 0 {
		room = len(images)
	}
	c.queueMu.Unlock()
	counted := max(0, min(len(images), room))
	c.queueWrite(attachWrite{data: images, reservedBytes: counted, uncountedBytes: len(images) - counted})
}
