//go:build linux

package main

import (
	"cmp"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func processStartTime(pid int) time.Time {
	return inspectProcess(pid).started
}

// processExecutablePath returns the resolved executable path of pid from
// /proc/<pid>/exe, stripping Linux's " (deleted)" suffix when the binary was
// replaced on disk after launch.
func processExecutablePath(pid int) string {
	if pid <= 0 {
		return ""
	}
	target, err := os.Readlink(filepath.Join("/proc", strconv.Itoa(pid), "exe"))
	if err != nil {
		return ""
	}
	return strings.TrimSuffix(target, " (deleted)")
}

// processExecutableIdentity returns the executable path and kernel dev:ino of
// /proc/<pid>/exe so exec-in-place into a replaced binary at the same path
// invalidates cached version metadata while an on-disk upgrade of a running
// process keeps its inode unchanged.
func processExecutableIdentity(pid int) string {
	if pid <= 0 {
		return ""
	}
	exePath := filepath.Join("/proc", strconv.Itoa(pid), "exe")
	target, _ := os.Readlink(exePath)
	target = strings.TrimSuffix(target, " (deleted)")
	var stat syscall.Stat_t
	if err := syscall.Stat(exePath, &stat); err == nil {
		return fmt.Sprintf("%s\x00%d:%d", target, stat.Dev, stat.Ino)
	}
	return target
}

// processExecutableMatchesDiskPath reports whether resolvedDiskPath refers to
// the same file (dev/ino) as /proc/<pid>/exe, and whether the running image
// could be inspected.
func processExecutableMatchesDiskPath(pid int, resolvedDiskPath string) (matched bool, checked bool) {
	if pid <= 0 || resolvedDiskPath == "" {
		return false, false
	}
	exeLink := filepath.Join("/proc", strconv.Itoa(pid), "exe")
	rawTarget, readErr := os.Readlink(exeLink)
	procInfo, procErr := os.Stat(exeLink)
	if procErr != nil {
		if readErr == nil && strings.HasSuffix(rawTarget, " (deleted)") {
			return false, true
		}
		return false, false
	}
	diskInfo, diskErr := os.Stat(resolvedDiskPath)
	if diskErr != nil {
		return false, true
	}
	return os.SameFile(procInfo, diskInfo), true
}

// processExecutableDirectProbePath returns /proc/<pid>/exe when it can be
// stat'd so version detection can probe a replaced running image directly
// instead of reading the replacement file on disk.
func processExecutableDirectProbePath(pid int) string {
	if pid <= 0 {
		return ""
	}
	exeLink := filepath.Join("/proc", strconv.Itoa(pid), "exe")
	if _, err := os.Stat(exeLink); err != nil {
		return ""
	}
	return exeLink
}

// processCommandLine returns a process's argument vector as /proc records it,
// with every argument boundary, empty arguments included.
func processCommandLine(pid int) []string {
	if pid <= 0 {
		return nil
	}
	data, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(pid), "cmdline"))
	if err != nil || len(data) == 0 {
		return nil
	}
	return strings.Split(strings.TrimSuffix(string(data), "\x00"), "\x00")
}

// processEnvironment returns the environment a process was started with, as
// /proc records it, or nil when it cannot be read.
func processEnvironment(pid int) []string {
	if pid <= 0 {
		return nil
	}
	data, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(pid), "environ"))
	if err != nil {
		return nil
	}
	return strings.FieldsFunc(string(data), func(r rune) bool { return r == 0 })
}

// processGroupMembers returns the live processes in a process group, oldest
// first.
func processGroupMembers(group int) []int {
	if group <= 0 {
		return nil
	}
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	type member struct {
		pid     int
		started uint64
	}
	var members []member
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || !entry.IsDir() {
			continue
		}
		// Fields after the parenthesized command name: state, ppid, pgrp, ...,
		// starttime as the 20th.
		_, fields, ok := readProcStat(pid)
		if !ok || len(fields) < 20 || fields[0] == "Z" || fields[0] == "X" {
			continue
		}
		if memberGroup, err := strconv.Atoi(fields[2]); err != nil || memberGroup != group {
			continue
		}
		started, err := strconv.ParseUint(fields[19], 10, 64)
		if err != nil {
			continue
		}
		members = append(members, member{pid, started})
	}
	slices.SortStableFunc(members, func(a, b member) int {
		return cmp.Or(cmp.Compare(a.started, b.started), cmp.Compare(a.pid, b.pid))
	})
	pids := make([]int, 0, len(members))
	for _, member := range members {
		pids = append(pids, member.pid)
	}
	return pids
}
