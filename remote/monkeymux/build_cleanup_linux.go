package main

import (
	"os"
	"path/filepath"
	"strconv"
	"syscall"
)

// Include servers and bridges from before lifetime locks were introduced.
func runningBuilds() map[buildIdentity]bool {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	result := map[buildIdentity]bool{}
	for _, entry := range entries {
		if _, err := strconv.Atoi(entry.Name()); err != nil {
			continue
		}
		info, err := os.Stat(filepath.Join("/proc", entry.Name(), "exe"))
		if err != nil {
			if os.IsNotExist(err) {
				continue
			}
			owner, statErr := entry.Info()
			if statErr != nil || int(owner.Sys().(*syscall.Stat_t).Uid) == os.Geteuid() {
				return nil
			}
			continue
		}
		result[buildID(info)] = true
	}
	if len(result) == 0 {
		return nil
	}
	return result
}
