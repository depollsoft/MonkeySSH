//go:build race

package main

// Iteration and payload budgets for CPU-heavy deterministic fuzz and byte-split
// tests when running under -race. The VT fuzz loops are pure single-goroutine
// state-machine checks with zero shared state, and the kitty clipboard write
// test still splits multi-packet >4 KiB OSC 5522 streams past both
// oscBufferLimitBytes and kittyClipboardPacketLimitBytes; non-race builds run
// the full counts.
const (
	vtRandomClustersRuns            = 400
	vtPromptMarksRandomClustersRuns = 400
	vtPromptMarksRandomEditsRuns    = 600
	kittyClipboardLargeWriteBytes   = 64 << 10
)
