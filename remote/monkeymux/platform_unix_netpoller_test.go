//go:build !windows

package main

import (
	"os"
	"testing"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"
)

func TestUnixPtyCloseUnblocksReadAfterIoctls(t *testing.T) {
	t.Parallel()
	ptmx, tty, err := pty.Open()
	if err != nil {
		t.Fatalf("pty.Open: %v", err)
	}
	// Keep the slave tty open while closing the master so EOF/EIO is not what
	// unblocks Read — only netpoller Close() wakeup can unblock it promptly.
	defer tty.Close()

	ptmx = openPollablePty(ptmx)
	up := &unixPty{file: ptmx}
	if err := up.ResizePixels(100, 30, 1000, 600); err != nil {
		_ = up.Close()
		t.Fatalf("ResizePixels: %v", err)
	}
	_ = up.foregroundProcessGroup()

	readDone := make(chan error, 1)
	go func() {
		buf := make([]byte, 128)
		_, readErr := up.Read(buf)
		readDone <- readErr
	}()

	// Give the reader goroutine a moment to enter Read before closing.
	time.Sleep(25 * time.Millisecond)
	if err := up.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	select {
	case readErr := <-readDone:
		if readErr == nil {
			t.Fatal("Read returned nil error after Close")
		}
	case <-time.After(testHangGuard):
		t.Fatal("Read remained blocked after unixPty.Close() following ResizePixels/foregroundProcessGroup")
	}
}

func TestOpenPollablePtyFallbackRestoresBlockingMode(t *testing.T) {
	t.Parallel()
	// Darwin's kqueue accepts regular files wrapped by os.NewFile. A
	// directory rejects deadlines on both Darwin and Linux. Start with
	// O_NONBLOCK set so an early return before restoring it also fails.
	f, err := os.OpenFile(t.TempDir(), os.O_RDONLY|unix.O_NONBLOCK, 0)
	if err != nil {
		t.Fatalf("open directory: %v", err)
	}
	defer f.Close()
	fd := f.Fd()

	got := openPollablePty(f)
	if got != f {
		_ = got.Close()
		t.Fatal("expected fallback to the original non-pollable file")
	}
	flags, err := unix.FcntlInt(fd, unix.F_GETFL, 0)
	if err != nil {
		t.Fatalf("F_GETFL: %v", err)
	}
	if flags&unix.O_NONBLOCK != 0 {
		t.Fatalf("fallback file kept O_NONBLOCK set (flags=%#x)", flags)
	}
}
