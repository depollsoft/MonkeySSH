package main

import (
	"context"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestRunCommandReturnsTheOutputOfACommandThatLeftABackgroundProcess(t *testing.T) {
	command := "sleep 3 & echo started"
	if runtime.GOOS == "windows" {
		t.Setenv("ComSpec", "cmd.exe")
		command = "start /b ping -n 3 127.0.0.1 & echo started"
	} else {
		t.Setenv("SHELL", "/bin/sh")
	}
	server := newMuxServer("test")
	t.Cleanup(server.close)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	output, exitCode, _, err := server.runShellCommandContextWithOptions(ctx, command, runCommandOptions{})
	if err != nil || exitCode != 0 || !strings.Contains(output, "started") {
		t.Fatalf("runShellCommandContextWithOptions() = %q, %d, %v; want the output and a zero exit", output, exitCode, err)
	}
}
