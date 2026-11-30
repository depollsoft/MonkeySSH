//go:build windows

package main

import (
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

const conPtyCursorResyncHelperEnvironment = "MONKEYMUX_CONPTY_CURSOR_RESYNC_TEST_HELPER"

// conPtyCursorResyncPassthrough is what Codex writes before it reads the
// console cursor after a resize: sequences ConPTY passes through without
// interpreting, so it must ask the terminal where the cursor ended up.
const conPtyCursorResyncPassthrough = "\x1b]7501;state=idle:app=codex\x1b\\\x1b[0 q" +
	"\x1b[?2026h\x1b[?2026l"

// The bundled ConPTY waits half a second for the terminal's answer.
const conPtyCursorResyncTimeout = 500 * time.Millisecond

// A native console reader like Codex: it reads its console cursor after output
// ConPTY passed through, which makes ConPTY ask the terminal (CSI 6 n) and
// wait for the report.
func runConPtyCursorResyncHelper() {
	output, err := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
	if err != nil {
		os.Exit(2)
	}
	var mode uint32
	if windows.GetConsoleMode(output, &mode) == nil {
		_ = windows.SetConsoleMode(output, mode|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
	}
	// Like Codex, place the cursor absolutely before reading it.
	_, _ = os.Stdout.WriteString("\x1b[2J\x1b[3;1Hhello\x1b[3;6H\x1b[?25h")
	var slowest time.Duration
	var info windows.ConsoleScreenBufferInfo
	for range 3 {
		_, _ = os.Stdout.WriteString(conPtyCursorResyncPassthrough)
		start := time.Now()
		if err := windows.GetConsoleScreenBufferInfo(output, &info); err != nil {
			os.Exit(3)
		}
		slowest = max(slowest, time.Since(start))
	}
	fmt.Printf("\r\nRESULT slowestMs=%d x=%d y=%d\r\n",
		slowest.Milliseconds(), info.CursorPosition.X, info.CursorPosition.Y)
	time.Sleep(time.Second)
}

// ConPTY's cursor queries are answered at once from the screen model, so an
// answer can never come after ConPTY stops waiting and reach the program as
// input, where it showed up as "[28;35R" in Codex's composer.
func TestConPtyCursorResyncIsAnsweredLocally(t *testing.T) {
	if os.Getenv(conPtyCursorResyncHelperEnvironment) == "1" {
		runConPtyCursorResyncHelper()
		os.Exit(0)
	}
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv(conPtyCursorResyncHelperEnvironment, "1")
	server := newMuxServerWithSize("conpty-cursor-resync", 80, 24)
	t.Cleanup(server.close)
	window, err := server.createWindow(createWindowOptions{
		args: []string{executable, "-test.run=^" + t.Name() + "$"},
	})
	if err != nil {
		t.Fatal(err)
	}
	// The system ConPTY, which createWindow falls back to, does not resync.
	if backend := window.pty.(*winPty).backend.name; backend != "bundled" {
		t.Fatalf("window runs on the %s ConPTY, want the bundled one", backend)
	}
	var result string
	var history string
	deadline := time.Now().Add(15 * time.Second)
	for result == "" && time.Now().Before(deadline) {
		server.mu.Lock()
		history = string(window.history)
		server.mu.Unlock()
		if start := strings.Index(history, "RESULT "); start >= 0 {
			if end := strings.Index(history[start:], "\r\n"); end >= 0 {
				result = history[start : start+end]
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	if result == "" {
		t.Fatal("helper did not report its cursor reads")
	}
	// ConPTY asked once per read, and each answer came from MonkeyMux.
	if queries := strings.Count(history, cursorPositionQuery); queries < 3 {
		t.Fatalf("ConPTY asked for the cursor %d times, want once per read", queries)
	}
	var slowestMs, x, y int
	if _, err := fmt.Sscanf(result, "RESULT slowestMs=%d x=%d y=%d", &slowestMs, &x, &y); err != nil {
		t.Fatalf("parse %q: %v", result, err)
	}
	if time.Duration(slowestMs)*time.Millisecond >= conPtyCursorResyncTimeout*3/4 {
		t.Errorf("slowest console cursor read took %dms; ConPTY waited for an answer that did not come", slowestMs)
	}
	// The cursor was placed after "hello" on row 3.
	if x != 5 || y != 2 {
		t.Errorf("console cursor = (%d, %d), want (5, 2)", x, y)
	}
}
