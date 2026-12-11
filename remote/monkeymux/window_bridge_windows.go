//go:build windows

package main

import (
	"errors"
	"os"
	"time"

	"golang.org/x/sys/windows"
)

const (
	promoteShutdownPollStepWindows = 20 * time.Millisecond
	promoteForcedKillWaitWindows   = 200 * time.Millisecond
)

type windowsTrackedProcess struct {
	pid     int
	started time.Time
}

var (
	windowsConsoleProcessListForPromote = func(panePID int) []int {
		return windowsConsoleProcessListForRestore(panePID)
	}
	windowsReadProcessTableForPromote        = readProcessTable
	windowsProcessCreationTimeForPromote     = windowsProcessCreationTime
	windowsTrackedProcessAliveForPromote     = windowsTrackedProcessAlive
	windowsTerminateTrackedProcessForPromote = terminateWindowsTrackedProcess
)

func gracefulShutdownWindowForPromote(
	window *muxWindow,
	tool string,
	sessionID string,
	oldProc muxProcess,
	oldPty muxPty,
	_ map[*muxWindow]int,
	agentGracefulShutdown func(time.Time),
	deadline time.Time,
) {
	leaderPID := 0
	var leaderStarted time.Time
	var children []windowsTrackedProcess
	if oldProc != nil {
		leaderPID = oldProc.Pid()
		if leaderPID > 0 {
			leaderStarted = windowsProcessCreationTimeForPromote(leaderPID)
			children = captureWindowsPromoteChildren(leaderPID)
		}
	}

	if agentGracefulShutdown != nil {
		agentGracefulShutdown(deadline)
		if oldPty != nil {
			_ = window.closePty(oldPty)
		}
	} else {
		// Closing the pseudo console delivers CTRL_CLOSE_EVENT to attached
		// console applications so CLI agents can flush session state cleanly.
		if oldProc != nil {
			oldProc.Hangup()
		}
		if oldPty != nil {
			_ = window.closePty(oldPty)
		}
	}

	leader := windowsTrackedProcess{pid: leaderPID, started: leaderStarted}
	leaderAlive := func() bool {
		return leaderPID > 0 && windowsTrackedProcessAliveForPromote(leader)
	}
	anyChildAlive := func() bool {
		for _, child := range children {
			if windowsTrackedProcessAliveForPromote(child) {
				return true
			}
		}
		return false
	}

	graceDeadline := time.Now().Add(windowHangupGrace)
	if !deadline.IsZero() && graceDeadline.After(deadline) {
		graceDeadline = deadline
	}
	waitWindowsPromoteProcesses(graceDeadline, leaderAlive, anyChildAlive)

	forcedKill := false
	if leaderAlive() {
		oldProc.Kill()
		forcedKill = true
	}
	for _, child := range children {
		if windowsTrackedProcessAliveForPromote(child) {
			windowsTerminateTrackedProcessForPromote(child)
			forcedKill = true
		}
	}
	if forcedKill {
		killWaitDeadline := time.Now().Add(promoteForcedKillWaitWindows)
		if !deadline.IsZero() && killWaitDeadline.After(deadline) {
			killWaitDeadline = deadline
		}
		waitWindowsPromoteProcesses(killWaitDeadline, leaderAlive, anyChildAlive)
	}

	if tool == "codex" && sessionID != "" {
		waitForCodexSessionOnPromote(sessionID)
	}
}

func waitWindowsPromoteProcesses(
	until time.Time,
	leaderAlive func() bool,
	anyChildAlive func() bool,
) {
	for leaderAlive() || anyChildAlive() {
		remaining := time.Until(until)
		if remaining <= 0 {
			return
		}
		time.Sleep(min(promoteShutdownPollStepWindows, remaining))
	}
}

func captureWindowsPromoteChildren(leaderPID int) []windowsTrackedProcess {
	if leaderPID <= 0 {
		return nil
	}
	selfPID := os.Getpid()
	processes := windowsReadProcessTableForPromote()
	seen := map[int]struct{}{
		leaderPID: {},
		selfPID:   {},
	}
	var candidatePIDs []int
	for pid := range processes {
		if _, skip := seen[pid]; skip || pid <= 0 {
			continue
		}
		if processDepthFromAncestor(processes, pid, leaderPID) > 0 {
			seen[pid] = struct{}{}
			candidatePIDs = append(candidatePIDs, pid)
		}
	}
	var cache restoreOverrideCache
	for _, pid := range windowsConsoleProcessListForPromote(leaderPID) {
		if _, skip := seen[pid]; skip || pid <= 0 {
			continue
		}
		if isWindowsMonkeyMuxConsoleHelper(pid, leaderPID, processes, &cache) {
			continue
		}
		seen[pid] = struct{}{}
		candidatePIDs = append(candidatePIDs, pid)
	}
	children := make([]windowsTrackedProcess, 0, len(candidatePIDs))
	for _, pid := range candidatePIDs {
		if started := windowsProcessCreationTimeForPromote(pid); !started.IsZero() {
			children = append(children, windowsTrackedProcess{
				pid:     pid,
				started: started,
			})
		}
	}
	return children
}

func windowsProcessCreationTime(pid int) time.Time {
	if pid <= 0 {
		return time.Time{}
	}
	handle, err := windows.OpenProcess(
		windows.PROCESS_QUERY_LIMITED_INFORMATION,
		false,
		uint32(pid),
	)
	if err != nil {
		return time.Time{}
	}
	defer windows.CloseHandle(handle)
	var code uint32
	if err := windows.GetExitCodeProcess(handle, &code); err != nil {
		return time.Time{}
	}
	const stillActive = 259
	if code != stillActive {
		return time.Time{}
	}
	var creation, exit, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(handle, &creation, &exit, &kernel, &user); err != nil {
		return time.Time{}
	}
	return time.Unix(0, creation.Nanoseconds()).UTC()
}

func windowsTrackedProcessAlive(proc windowsTrackedProcess) bool {
	if proc.pid <= 0 {
		return false
	}
	if proc.started.IsZero() {
		return processIDAlive(proc.pid)
	}
	handle, err := windows.OpenProcess(
		windows.PROCESS_QUERY_LIMITED_INFORMATION,
		false,
		uint32(proc.pid),
	)
	if err != nil {
		// We opened this process earlier to record its start time, so an access
		// error now means the PID was recycled by a different process.
		if errors.Is(err, windows.ERROR_ACCESS_DENIED) {
			return false
		}
		return false
	}
	defer windows.CloseHandle(handle)
	var code uint32
	if err := windows.GetExitCodeProcess(handle, &code); err != nil {
		return false
	}
	const stillActive = 259
	if code != stillActive {
		return false
	}
	var creation, exit, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(handle, &creation, &exit, &kernel, &user); err != nil {
		return false
	}
	return time.Unix(0, creation.Nanoseconds()).UTC().Equal(proc.started)
}

func terminateWindowsTrackedProcess(proc windowsTrackedProcess) {
	if proc.pid <= 0 || proc.started.IsZero() {
		return
	}
	handle, err := windows.OpenProcess(
		windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.PROCESS_TERMINATE,
		false,
		uint32(proc.pid),
	)
	if err != nil {
		return
	}
	defer windows.CloseHandle(handle)
	var code uint32
	if err := windows.GetExitCodeProcess(handle, &code); err != nil {
		return
	}
	const stillActive = 259
	if code != stillActive {
		return
	}
	var creation, exit, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(handle, &creation, &exit, &kernel, &user); err != nil {
		return
	}
	if !time.Unix(0, creation.Nanoseconds()).UTC().Equal(proc.started) {
		return
	}
	_ = windows.TerminateProcess(handle, 1)
}
