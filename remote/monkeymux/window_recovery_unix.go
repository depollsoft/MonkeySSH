//go:build !windows

package main

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
)

// Syncing the file alone does not persist the directory entry changed by
// rename or unlink. Some filesystems do not implement directory fsync.
func syncRecoveryDirectory(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := f.Sync(); !errors.Is(err, syscall.EINVAL) && !errors.Is(err, syscall.ENOTSUP) {
		return err
	}
	return nil
}

func publishRecoveryFile(temp, path string) error {
	_, statErr := os.Lstat(path)
	if err := os.Rename(temp, path); err != nil {
		return err
	}
	dir := filepath.Dir(path)
	if err := syncRecoveryDirectory(dir); err != nil {
		return err
	}
	if errors.Is(statErr, os.ErrNotExist) {
		// The first save may have created the path from the home directory
		// through .monkeyssh/state/workspaces. Persist those entries too.
		for range 3 {
			dir = filepath.Dir(dir)
			if err := syncRecoveryDirectory(dir); err != nil {
				return err
			}
		}
	}
	return nil
}

func removeRecoveryFile(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return syncRecoveryDirectory(filepath.Dir(path))
}
