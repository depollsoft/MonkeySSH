//go:build windows

package main

import (
	"errors"
	"math/rand/v2"
	"os"
	"time"

	"golang.org/x/sys/windows"
)

// replaceFileTimeout stays well inside the ten seconds a client waits for the
// answer to its hello, which saves the orchestrator policy first. Thirteen
// bridges at once took up to two seconds on a busy host.
const replaceFileTimeout = 4 * time.Second

// replaceFile moves temp to path, replacing the file there. Windows refuses
// that for as long as another process has path open or is replacing it as well,
// which is what every bridge of a workspace does when an app reconnects and
// attaches to all of them at once. Each of them is done in a moment, so wait.
func replaceFile(temp, path string) error {
	return replaceFileWithin(temp, path, replaceFileTimeout)
}

func replaceFileWithin(temp, path string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for wait := 2 * time.Millisecond; ; wait = min(2*wait, 50*time.Millisecond) {
		err := os.Rename(temp, path)
		if !errors.Is(err, windows.ERROR_ACCESS_DENIED) &&
			!errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
			return err
		}
		if !time.Now().Before(deadline) {
			return err
		}
		// Writers that collided once must not try again in step.
		time.Sleep(wait/2 + rand.N(wait))
	}
}
