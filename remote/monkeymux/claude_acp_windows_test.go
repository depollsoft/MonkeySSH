//go:build windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// An npm install puts only claude.cmd on PATH, and the adapter can't spawn a
// batch file. The probe gives the adapter the package's claude.exe behind the
// shim once that binary reports a compatible version.
func TestCompatibleClaudeCLIFollowsNpmShimWindows(t *testing.T) {
	t.Setenv("PATHEXT", ".COM;.EXE;.BAT;.CMD")
	for _, tc := range []struct {
		name, version string
		placeholder   bool
		// fnm reaches each Node install through junctions, where
		// filepath.EvalSymlinks fails.
		junction bool
		want     bool
	}{
		{"current", "2.1.354", false, false, true},
		{"minimum", "2.1.327", false, false, true},
		{"old", "2.1.326", false, false, false},
		{"behind junction", "2.1.354", false, true, true},
		{"old behind junction", "2.1.326", false, true, false},
		// A skipped Claude Code postinstall leaves a text file at bin\claude.exe.
		{"placeholder", "", true, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			prefix := t.TempDir()
			shim := "@ECHO off\r\n\"%~dp0\\node_modules\\@anthropic-ai\\claude-code\\bin\\claude.exe\" %*\r\n"
			if err := os.WriteFile(filepath.Join(prefix, "claude.cmd"), []byte(shim), 0o700); err != nil {
				t.Fatal(err)
			}
			packageExe := filepath.Join("node_modules", "@anthropic-ai", "claude-code", "bin", "claude.exe")
			exe := filepath.Join(prefix, packageExe)
			if err := os.MkdirAll(filepath.Dir(exe), 0o700); err != nil {
				t.Fatal(err)
			}
			if tc.placeholder {
				if err := os.WriteFile(exe, []byte("placeholder"), 0o700); err != nil {
					t.Fatal(err)
				}
			} else {
				// Builds the fake with the go on the test's PATH, so narrow PATH after.
				writeFakeClaudeWindowsExe(t, exe, tc.version, "")
			}
			onPath := prefix
			if tc.junction {
				onPath = filepath.Join(t.TempDir(), "multishell")
				if out, err := exec.Command("cmd", "/c", "mklink", "/J", onPath, prefix).CombinedOutput(); err != nil {
					t.Fatalf("mklink /J: %v\n%s", err, out)
				}
			}
			t.Setenv("PATH", onPath)
			want := ""
			if tc.want {
				want = filepath.Join(onPath, packageExe)
			}
			if got := compatibleClaudeCLI(); got != want {
				t.Fatalf("compatibleClaudeCLI() = %q, want %q", got, want)
			}
		})
	}
}
