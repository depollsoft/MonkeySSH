//go:build !windows

package main

import (
	"path/filepath"
	"testing"
	"time"
)

func configureWindowBridgeTestShell(t *testing.T) {
	t.Helper()
	t.Setenv("SHELL", "/bin/sh")
}

func writeFakeClaudeForBridgeTest(t *testing.T, binDir, version, logPath string) string {
	t.Helper()
	claudePath := filepath.Join(binDir, "claude")
	writeFakeClaudeBinary(t, claudePath, version, logPath)
	return claudePath
}

func bridgeTestSleepCommand() string {
	return "sleep 60"
}

func bridgeTestNativeAcpArgs() []string {
	return []string{"/bin/sh", "-c", bridgeTestSleepCommand()}
}

func bridgeTestWaitTimeout() time.Duration {
	return 5 * time.Second
}

func stubBridgePromotePlatformHooks(_ *testing.T) {}
