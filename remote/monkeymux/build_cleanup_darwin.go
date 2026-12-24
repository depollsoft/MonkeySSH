package main

import (
	"context"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

// Legacy helpers predate the lifetime lock, and ran from a hard link to
// their archive. Match mapped executables by device and inode so a launcher
// symlink or a renamed hard link works too.
// Ask lsof for numbers only. Refuse to prune on failure or incomplete output.
func runningBuilds() map[buildIdentity]bool {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	data, err := exec.CommandContext(ctx, "/usr/sbin/lsof", "-nP", "-a", "-c", "monkeymux", "-u", strconv.Itoa(os.Geteuid()), "-d", "txt", "-FDi").Output()
	if err != nil {
		return nil
	}
	result := map[buildIdentity]bool{}
	var device uint64
	for _, field := range strings.Split(string(data), "\n") {
		if len(field) < 2 {
			continue
		}
		switch field[0] {
		case 'f', 'p':
			device = 0
		case 'D':
			device, err = strconv.ParseUint(field[1:], 0, 64)
			if err != nil {
				return nil
			}
		case 'i':
			inode, err := strconv.ParseUint(field[1:], 10, 64)
			if device == 0 || err != nil {
				return nil
			}
			result[buildIdentity{device, inode}] = true
		}
	}
	// Look for the file this process runs from, not the archive it is pinned
	// to: a helper started from current runs from a copy.
	exe, err := os.Executable()
	if err != nil {
		return nil
	}
	info, err := os.Stat(exe)
	if err != nil || !result[buildID(info)] {
		return nil
	}
	return result
}
