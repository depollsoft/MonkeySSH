//go:build !race

package main

const (
	vtRandomClustersRuns            = 3000
	vtPromptMarksRandomClustersRuns = 3000
	vtPromptMarksRandomEditsRuns    = 5000
	kittyClipboardLargeWriteBytes   = 256 << 10
)
