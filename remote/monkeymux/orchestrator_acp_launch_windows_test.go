//go:build windows

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestOrchestratorCodexAcpUsesHostCLI(t *testing.T) {
	bin := t.TempDir()
	adapter := filepath.Join(bin, "adapter.ps1")
	if err := os.WriteFile(adapter, []byte(`[Console]::Write("path=" + $env:CODEX_PATH + "|" + $env:NO_BROWSER)`), 0o644); err != nil {
		t.Fatal(err)
	}
	run := func(override, want string) {
		t.Helper()
		env := map[string]string{"PATH": bin}
		if override != "" {
			env["CODEX_PATH"] = override
		}
		command, err := orchestratorBuiltinAcpSpecs["codex"].shellCommandForOS("windows", []string{adapter}, env)
		if err != nil {
			t.Fatal(err)
		}
		cmd := newRunCommand(command)
		cmd.Env = withoutEnvironmentKeys(os.Environ(), "CODEX_PATH", "NO_BROWSER")
		if override != "" {
			cmd.Env = append(cmd.Env, "NO_BROWSER=custom")
		}
		if out, err := cmd.Output(); err != nil || !strings.EqualFold(string(out), "path="+want) {
			t.Fatalf("adapter output = %q, err %v, want CODEX_PATH %q", out, err, want)
		}
	}
	run("", "|1")
	// npm installs both shims. The adapter can spawn the .cmd directly.
	for _, name := range []string{"codex.ps1", "codex.cmd"} {
		if err := os.WriteFile(filepath.Join(bin, name), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	run("", filepath.Join(bin, "codex.cmd")+"|1")
	run("custom path", "custom path|custom")
}
