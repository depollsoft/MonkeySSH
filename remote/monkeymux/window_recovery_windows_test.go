//go:build windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestRecoveryWindowsMuseShim(t *testing.T) {
	dir := t.TempDir()
	shim := filepath.Join(dir, "muse.cmd")
	version := filepath.Join(dir, ".muse-version")
	binary := filepath.Join(dir, "muse-bin-1.2.3-R4.exe")
	for path, body := range map[string]string{shim: "@exit /b 1", version: "1.2.3-R4", binary: "test"} {
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	// Resolve the selected binary without invoking the shim or updater.
	script := "$ProgressPreference='SilentlyContinue';$env:MUSE_CODE_EXECUTABLE=$null;$env:Path=" + psSingleQuote(dir) + ";" + museWindowsPreamble + "[Console]::Write($env:MUSE_CODE_EXECUTABLE)"
	command := func() *exec.Cmd {
		return exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", encodePowerShellCommandUTF16LE(script))
	}
	// PowerShell can emit module-loading CLIXML on stderr. Only stdout
	// contains the resolved path.
	if output, err := command().Output(); err != nil || !strings.EqualFold(strings.TrimSpace(string(output)), binary) {
		t.Fatalf("Muse resolution = %q, %v", output, err)
	}
	if err := os.WriteFile(version, []byte("../invalid"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := command().Run(); err == nil {
		t.Fatal("invalid shim version accepted")
	}
}
