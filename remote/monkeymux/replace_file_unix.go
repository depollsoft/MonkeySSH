//go:build !windows

package main

import "os"

// replaceFile moves temp to path, replacing the file there.
func replaceFile(temp, path string) error {
	return os.Rename(temp, path)
}
