//go:build darwin || linux

package main

import (
	"syscall"
	"time"
)

const promoteWindowToAcpSupportedOnOS = true

const (
	promoteShutdownTermGrace   = 500 * time.Millisecond
	promoteShutdownHangupGrace = 150 * time.Millisecond
	promoteShutdownPollStep    = 20 * time.Millisecond
)

func gracefulShutdownWindowForPromote(
	window *muxWindow,
	tool string,
	sessionID string,
	oldProc muxProcess,
	oldPty muxPty,
	foregroundGroups map[*muxWindow]int,
	agentGracefulShutdown func(time.Time),
	deadline time.Time,
) {
	if agentGracefulShutdown != nil {
		agentGracefulShutdown(deadline)
		if oldPty != nil {
			_ = window.closePty(oldPty)
		}
	} else if unixProc, ok := oldProc.(*unixProcess); ok {
		unixProc.shutdownForPromote(window, deadline)
		if oldPty != nil {
			_ = window.closePty(oldPty)
		}
		killSurvivingWindowProcesses([]*muxWindow{window}, foregroundGroups, promoteShutdownHangupGrace)
	} else {
		if oldProc != nil {
			oldProc.Hangup()
		}
		if oldPty != nil {
			_ = window.closePty(oldPty)
		}
		killSurvivingWindowProcesses([]*muxWindow{window}, foregroundGroups, windowHangupGrace)
	}
	if tool == "codex" && sessionID != "" {
		waitForCodexSessionOnPromote(sessionID)
	}
}

// shutdownForPromote generalizes Codex's lock-releasing shutdown sequence for
// any CLI agent promoted to a native ACP bridge: freeze any wrapping shell so
// fallback `|| launch` or hold shells cannot fire, send SIGTERM and poll for
// clean exit, then escalate to SIGHUP and SIGKILL.
func (p *unixProcess) shutdownForPromote(window *muxWindow, deadline time.Time) {
	p.shutdownForPromoteWithCommand(window, deadline, windowProcessCommand)
}

func (p *unixProcess) shutdownForPromoteWithCommand(
	window *muxWindow,
	deadline time.Time,
	lookup func(int) (string, bool),
) {
	p.reapMu.Lock()
	defer p.reapMu.Unlock()
	if p.cmd == nil || p.cmd.Process == nil {
		return
	}
	if p.reaping {
		_ = p.cmd.Process.Kill()
		return
	}
	pid := p.cmd.Process.Pid
	foreground := foregroundProcessGroupForWindow(window)
	command, known := lookup(pid)
	if !known {
		if err := p.cmd.Process.Signal(syscall.SIGSTOP); err == nil {
			if foreground > 0 && foreground != pid {
				_ = syscall.Kill(-foreground, syscall.SIGKILL)
			}
		}
		signalCommandProcessGroup(p.cmd, syscall.SIGKILL)
		return
	}
	shell := codexProcessIsShell(command, p.cmd)
	if shell {
		_ = p.cmd.Process.Signal(syscall.SIGSTOP)
	}
	signalTargets := func(sig syscall.Signal) {
		if shell && foreground > 0 && foreground != pid {
			_ = syscall.Kill(-foreground, sig)
		}
		signalCommandProcessGroup(p.cmd, sig)
	}
	targetsAlive := func() bool {
		if shell && foreground > 0 && foreground != pid {
			return processGroupAlive(foreground)
		}
		return processGroupAlive(pid) || processIDAlive(pid)
	}
	waitStage := func(grace time.Duration) bool {
		stageDeadline := time.Now().Add(grace)
		if stageDeadline.After(deadline) {
			stageDeadline = deadline
		}
		for time.Now().Before(stageDeadline) {
			if !targetsAlive() {
				return true
			}
			remaining := time.Until(stageDeadline)
			if remaining <= 0 {
				break
			}
			time.Sleep(min(promoteShutdownPollStep, remaining))
		}
		return !targetsAlive()
	}

	signalTargets(syscall.SIGTERM)
	if !waitStage(promoteShutdownTermGrace) {
		signalTargets(syscall.SIGHUP)
		if !waitStage(promoteShutdownHangupGrace) {
			signalTargets(syscall.SIGKILL)
		}
	}
	if shell {
		signalCommandProcessGroup(p.cmd, syscall.SIGKILL)
	}
}
