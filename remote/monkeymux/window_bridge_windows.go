//go:build windows

package main

import "time"

const promoteWindowToAcpSupportedOnOS = false

func gracefulShutdownWindowForPromote(
	window *muxWindow,
	_ string,
	_ string,
	oldProc muxProcess,
	oldPty muxPty,
	foregroundGroups map[*muxWindow]int,
	_ func(time.Time),
	_ time.Time,
) {
	if oldProc != nil {
		oldProc.Hangup()
	}
	if oldPty != nil {
		_ = window.closePty(oldPty)
	}
	killSurvivingWindowProcesses([]*muxWindow{window}, foregroundGroups, windowHangupGrace)
}
