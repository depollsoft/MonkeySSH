//go:build !windows

package main

import (
	"os/exec"
	"syscall"
)

// newAnyBackendCommand runs an agent's command in the router's own process
// group. The bridge stops its provider's group as a whole, so the agents end
// with the router even when it is killed.
func newAnyBackendCommand(command string) *exec.Cmd {
	cmd := newRunCommand(command)
	cmd.SysProcAttr = nil
	return cmd
}

func terminateAnyBackendCommand(cmd *exec.Cmd) {
	_ = cmd.Process.Signal(syscall.SIGTERM)
}
