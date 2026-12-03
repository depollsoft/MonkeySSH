//go:build !windows

package main

import (
	"os/exec"
	"syscall"
)

// newAnyBackendCommand runs each backend in its own process group so idle
// eviction, /clear, and permission downgrades terminate the backend's entire
// process tree rather than only its immediate process.
func newAnyBackendCommand(command string) *exec.Cmd {
	return newRunCommand(command)
}

func terminateAnyBackendCommand(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil || cmd.Process.Pid <= 0 {
		return
	}
	if err := syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM); err != nil {
		_ = cmd.Process.Signal(syscall.SIGTERM)
	}
}
