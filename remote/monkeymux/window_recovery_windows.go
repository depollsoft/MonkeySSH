package main

import (
	"errors"
	"os"

	"golang.org/x/sys/windows"
)

// Windows does not provide directory fsync. Request a write-through move
// when making a checkpoint visible and when retiring it.
func publishRecoveryFile(temp, path string) error {
	from, err := windows.UTF16PtrFromString(temp)
	if err != nil {
		return err
	}
	to, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	return windows.MoveFileEx(from, to, windows.MOVEFILE_REPLACE_EXISTING|windows.MOVEFILE_WRITE_THROUGH)
}

func removeRecoveryFile(path string) error {
	retired := path + ".retired"
	if err := publishRecoveryFile(path, retired); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := os.Remove(retired); !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}
