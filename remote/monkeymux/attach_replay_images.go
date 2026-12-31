package main

import (
	"net"
	"strings"
	"time"
)

// monkeySSHClientIDPrefix starts the id that every version of the app attaches
// with; see _createMonkeyMuxClientId in ssh_service.dart.
const monkeySSHClientIDPrefix = "monkeyssh-"

// attachReplayImages names the images that the replay of an attach put into
// the client's queue.
//
// A program that answers the attach's resize without clearing the screen, as
// Pi does, gets a frame painted from the screen model in place of its redraw.
// The replay has just carried the images of that frame, so the frame leaves
// them out, but only while nothing suggests that the client may lack one: see
// attachReplayImagesLocked and fallbackClientImagesLocked.
type attachReplayImages struct {
	conn       net.Conn
	generation int
	width      int
	height     int
	alternate  bool
	// dataDeletes is the window's kittyDataDeletes as the replay was queued,
	// and seq is kittyImageStoreSeq.
	dataDeletes, seq uint64
	// left is when the user had last left the window by then. Another one may
	// have images of the same ids.
	left time.Time
	// tokens holds the token of the data sent for each image id.
	tokens map[string]uint32
}

// keepsImagesAcrossClears reports whether the client is MonkeySSH, which keeps
// the data of an image sent without a placement when the screen is cleared, as
// every replay does first. The protocol leaves that to the terminal, so any
// other terminal gets the images again.
func (c *attachClient) keepsImagesAcrossClears() bool {
	return strings.HasPrefix(c.id, monkeySSHClientIDPrefix)
}

// attachReplayImagesLocked names the images in writes, the parts of window's
// replay that client's queue took, or returns nil when there are none. An image
// with an animation is left out, since its frames would be added a second time
// to an image that is not sent anew, and so is one placed on the main screen
// behind an alternate-screen program: the client keeps image data per screen,
// and writes may hold it for the main screen only.
func (s *muxServer) attachReplayImagesLocked(
	client *attachClient,
	window *muxWindow,
	writes ...[]byte,
) *attachReplayImages {
	if window == nil || window.closed || len(window.kittyImages) == 0 ||
		len(s.attachClients) != 1 || !client.keepsImagesAcrossClears() ||
		!window.usesForegroundRedrawReplayLocked() {
		return nil
	}
	tokens := map[string]uint32{}
	for _, data := range writes {
		events, _ := scanKittyTransmissions(data)
		for _, event := range events {
			// An image that only has a number may be another one than the
			// number stands for by now.
			if event.id == "" || event.delete || event.mappingOnly || event.animation {
				continue
			}
			if token, ok := window.kittyImageToken[event.id]; ok && len(window.kittyImageAnimations[event.id]) == 0 {
				tokens[event.id] = token
			}
		}
	}
	alternate := window.alternateScreenModeActiveLocked()
	if alternate {
		for _, id := range window.screenLocked().KittyPlacementImageIDsOn(false) {
			delete(tokens, id)
		}
	}
	if len(tokens) == 0 {
		return nil
	}
	return &attachReplayImages{
		conn:        client.conn,
		width:       s.publishedWidth,
		height:      s.publishedHeight,
		alternate:   alternate,
		dataDeletes: window.kittyDataDeletes,
		seq:         kittyImageStoreSeq.Load(),
		left:        window.pushVisit.left,
		tokens:      tokens,
	}
}

// noteAttachReplayImages leaves images for the frame that may end the redraw
// pause the attach has just begun. A later pause has another generation.
func (s *muxServer) noteAttachReplayImages(window *muxWindow, images *attachReplayImages) {
	if images == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if window.closed || !window.redrawForwardingPaused {
		return
	}
	images.generation = window.redrawForwardingGeneration
	window.redrawForwardingAttachImages = images
}

// fallbackClientImagesLocked names the images that a frame painted in place of
// window's redraw need not carry: those the client reported with its window
// selection, or those the replay of its attach carried. It names none once
// another client gets the frame too or has taken over, and forgets the
// attach's when the redraw was started again, the size or the screen changed
// since, the user left the window meanwhile, which a slow replay leaves time
// for, or the program deleted images: the client frees the data of one whose
// last placement goes, and it lacks placements that the window has. An image
// that the program has sent again since is sent anew, even with the same data,
// as it may have another size or virtual placement. So is one that got an
// animation, as the frame adds all its frames and the client may have had some
// of them before the pause.
func (s *muxServer) fallbackClientImagesLocked(window *muxWindow) map[string]uint32 {
	if len(s.attachClients) > 1 ||
		window.redrawForwardingPrimaryNeedsFailover ||
		s.attachConn != window.redrawForwardingPrimaryConn {
		return nil
	}
	if images := window.redrawForwardingAttachImages; images != nil &&
		images.conn == s.attachConn &&
		images.generation == window.redrawForwardingGeneration &&
		images.width == s.publishedWidth &&
		images.height == s.publishedHeight &&
		images.dataDeletes == window.kittyDataDeletes &&
		images.left.Equal(window.pushVisit.left) &&
		images.alternate == window.alternateScreenModeActiveLocked() {
		for id := range images.tokens {
			if window.kittyImageSeq[id] > images.seq {
				delete(images.tokens, id)
			}
		}
		return images.tokens
	}
	return window.redrawForwardingClientHas
}
