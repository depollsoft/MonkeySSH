//go:build windows

package main

import "os/exec"

func newAnyBackendCommand(command string) *exec.Cmd {
	return newRunCommand(command)
}

func terminateAnyBackendCommand(cmd *exec.Cmd) {
	killCommandProcessGroup(cmd)
}
