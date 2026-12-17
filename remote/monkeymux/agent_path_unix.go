//go:build !windows

package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// The server's PATH is shared by exec.LookPath (including the orchestrator's
// preflight), run_command, adapters, and children with /usr/bin/env shebangs.
// Initialize it once, before serving requests. An agent-launch wrapper already
// runs inside the window's login shell, so only restore missing fallback dirs.
func configureAgentSearchPath(readLogin bool) {
	home := os.Getenv("HOME")
	var paths []string
	seen := make(map[string]bool)
	add := func(dir string) {
		if dir != "" && !seen[dir] {
			paths = append(paths, dir)
			seen[dir] = true
		}
	}
	if readLogin && filepath.Base(os.Getenv("SHELL")) == "zsh" {
		for _, dir := range filepath.SplitList(zshLoginPath(home)) {
			// Never add a project-relative lookup to a long-lived server.
			if filepath.IsAbs(dir) {
				add(dir)
			}
		}
	}
	for _, dir := range filepath.SplitList(os.Getenv("PATH")) {
		add(dir)
	}
	for _, dir := range orchestratorPosixFastPathEntries {
		if suffix, ok := strings.CutPrefix(dir, "$HOME/"); ok {
			if !filepath.IsAbs(home) {
				continue
			}
			dir = filepath.Join(home, suffix)
		}
		add(dir)
	}
	_ = os.Setenv("PATH", strings.Join(paths, ":"))
}

// An interactive startup file may wait for a terminal or launch a background
// process. Bound both the wait and capture, and import only PATH.
func zshLoginPath(home string) string {
	if !filepath.IsAbs(os.Getenv("SHELL")) {
		return ""
	}
	// The parent is already waiting for our socket. Leave time for the
	// workspace to initialize even when a login script hangs.
	ctx, cancel := context.WithTimeout(context.Background(), socketTimeout/3)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/bin/sh", "-c", posixZshLoginPath+`printf "%s" "$PATH"`)
	cmd.Dir = home
	setCommandProcessGroup(cmd)
	cmd.Cancel = func() error {
		killCommandProcessGroup(cmd)
		return nil
	}
	cmd.WaitDelay = 100 * time.Millisecond
	output := newBoundedCommandOutput(64<<10, cancel, true)
	cmd.Stdout = output
	if err := cmd.Run(); err != nil || ctx.Err() != nil || output.exceeded() {
		return ""
	}
	return output.String()
}
