//go:build !windows

package main

import (
	"os"
	"testing"

	"golang.org/x/sys/unix"
)

// lockCodexTestSession takes the lock Codex holds on a session, and returns the
// call that releases it.
func lockCodexTestSession(t testing.TB, file *os.File) (unlock func()) {
	t.Helper()
	if err := unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatalf("acquire lock: %v", err)
	}
	return func() {
		t.Helper()
		if err := unix.Flock(int(file.Fd()), unix.LOCK_UN); err != nil {
			t.Fatalf("release lock: %v", err)
		}
	}
}
