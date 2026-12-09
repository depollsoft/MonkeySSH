//go:build !windows && !linux && !darwin

package main

import "time"

func processStartTime(pid int) time.Time {
	return inspectProcess(pid).started
}

// processCommandLine is not implemented here: the process table joins the
// arguments with spaces, so they cannot be told apart again. Agents without a
// launch entry restore as a shell.
func processCommandLine(pid int) []string {
	return nil
}

// processEnvironment and processGroupMembers are not implemented here either.
func processEnvironment(pid int) []string {
	return nil
}

func processExecutablePath(pid int) string {
	return ""
}

func processExecutableIdentity(pid int) string {
	return ""
}

func processExecutableMatchesDiskPath(pid int, resolvedDiskPath string) (bool, bool) {
	return false, false
}

func processExecutableDirectProbePath(pid int) string {
	return ""
}

func processGroupMembers(group int) []int {
	return nil
}
