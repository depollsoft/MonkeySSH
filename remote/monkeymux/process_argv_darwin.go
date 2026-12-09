//go:build darwin

package main

import (
	"bytes"
	"encoding/binary"
	"time"

	"golang.org/x/sys/unix"
)

// processStartTime reads a process's start timestamp directly from the kernel
// via kern.proc.pid, avoiding a ps subprocess on every metadata lookup.
func processStartTime(pid int) time.Time {
	return inspectReplacementProcess(pid).started
}

// processCommandLine returns a process's argument vector from
// kern.procargs2, with every argument boundary, empty arguments included. The
// process table that ps prints joins the arguments with spaces, which cannot
// be split back into them.
func processCommandLine(pid int) []string {
	if pid <= 0 {
		return nil
	}
	data, err := unix.SysctlRaw("kern.procargs2", pid)
	if err != nil {
		return nil
	}
	return parseProcArgs2(data)
}

// processExecutablePath returns the executable path recorded in kern.procargs2.
func processExecutablePath(pid int) string {
	if pid <= 0 {
		return ""
	}
	data, err := unix.SysctlRaw("kern.procargs2", pid)
	if err != nil {
		return ""
	}
	return parseProcArgs2ExecPath(data)
}

func processExecutableIdentity(pid int) string {
	return processExecutablePath(pid)
}

func processExecutableMatchesDiskPath(pid int, resolvedDiskPath string) (bool, bool) {
	return false, false
}

func processExecutableDirectProbePath(pid int) string {
	return ""
}

// parseProcArgs2ExecPath reads the NUL-terminated executable path right after
// argc in a kern.procargs2 buffer.
func parseProcArgs2ExecPath(data []byte) string {
	if len(data) < 4 {
		return ""
	}
	rest := data[4:]
	end := bytes.IndexByte(rest, 0)
	if end <= 0 {
		return ""
	}
	return string(rest[:end])
}

// parseProcArgs2 reads the argument vector out of a kern.procargs2 buffer:
// argc, the executable path, the NULs that pad it, then argc NUL-terminated
// arguments, followed by the environment.
func parseProcArgs2(data []byte) []string {
	if len(data) < 4 {
		return nil
	}
	argc := int(binary.NativeEndian.Uint32(data))
	rest := data[4:]
	end := bytes.IndexByte(rest, 0)
	if end < 0 {
		return nil
	}
	rest = bytes.TrimLeft(rest[end:], "\x00")
	argv := make([]string, 0, argc)
	for len(argv) < argc {
		end := bytes.IndexByte(rest, 0)
		if end < 0 {
			return nil
		}
		argv = append(argv, string(rest[:end]))
		rest = rest[end+1:]
	}
	return argv
}
