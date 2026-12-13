//go:build !darwin && !linux

package main

// Windows uses its managed launcher and the OS lock on a loaded image.
func holdRunningBuild() func() { return func() {} }
func pruneInstalledBuilds()    {}

func markBuildUsed(string) bool { return false }
