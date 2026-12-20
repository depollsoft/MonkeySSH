//go:build !windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestAgentSearchPathFromLogin(t *testing.T) {
	home := t.TempDir()
	login := filepath.Join(home, "login bin")
	local := filepath.Join(home, ".local", "bin")
	for _, dir := range []string{login, local} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// A stand-in for /etc/zprofile. The login PATH also supplies a
	// dependency the adapter needs after the lookup has succeeded.
	files := map[string]string{
		filepath.Join(home, "zsh"): `#!/bin/sh
[ "$1" = -lic ] || exit 1
printf 'startup banner'
echo noise >&2
export PATH="./untrusted:$HOME/login bin:/usr/bin:/bin"
exec /bin/sh -c "$2"`,
		filepath.Join(login, "copilot"):          "#!/usr/bin/env test-interpreter\n",
		filepath.Join(login, "test-interpreter"): "#!/bin/sh\nprintf success\n",
		filepath.Join(local, "copilot"):          "#!/bin/sh\nexit 1\n",
		filepath.Join(local, "claude"):           "#!/bin/sh\nexit 0\n",
	}
	for path, script := range files {
		if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("HOME", home)
	t.Setenv("SHELL", filepath.Join(home, "zsh"))
	t.Setenv("PATH", "/usr/bin:/bin")
	configureAgentSearchPath(true)
	if path := os.Getenv("PATH"); strings.Contains(path, "untrusted") || !strings.HasPrefix(path, login+":") {
		t.Fatalf("unexpected server PATH %q", path)
	}
	if _, ok := isOrchestratorBuiltinAcpInstalled("copilot"); !ok {
		t.Fatal("Copilot unavailable in native preflight")
	}
	if _, _, _, _, err := buildOrchestratorAgentLaunch("copilot", nil, false, "", false, nil); err != nil {
		t.Fatal(err)
	}
	if path, err := exec.LookPath("claude"); err != nil || path != filepath.Join(local, "claude") {
		t.Fatalf("fallback = %q, %v", path, err)
	}
	if out, err := exec.Command("copilot").CombinedOutput(); err != nil || string(out) != "success" {
		t.Fatalf("adapter = %q, %v", out, err)
	}

	// Launch from a fresh, minimal SSH environment, like the app's ACP bridge.
	command, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS("darwin", []string{"copilot"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("/bin/sh", "-c", "set -eC; "+command) // nosemgrep
	cmd.Env = []string{"HOME=" + home, "SHELL=" + filepath.Join(home, "zsh"), "PATH=/usr/bin:/bin"}
	if out, err := cmd.CombinedOutput(); err != nil || string(out) != "success" {
		t.Fatalf("native launch = %q, %v", out, err)
	}
}

func TestAgentSearchPathReservesServerStartupTime(t *testing.T) {
	home := t.TempDir()
	shell := filepath.Join(home, "zsh")
	if err := os.WriteFile(shell, []byte("#!/bin/sh\nexec sleep 10\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)
	t.Setenv("SHELL", shell)
	t.Setenv("PATH", "/usr/bin:/bin")
	start := time.Now()
	configureAgentSearchPath(true)
	if elapsed := time.Since(start); elapsed >= socketTimeout {
		t.Fatalf("login probe consumed the server startup deadline in %v", elapsed)
	}
	if !strings.Contains(os.Getenv("PATH"), ":/opt/homebrew/bin:") {
		t.Fatal("missing fallback after login timeout")
	}
}

func TestAgentSearchPathFallback(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("SHELL", filepath.Join(home, "missing", "zsh"))
	t.Setenv("PATH", "/custom/bin:/usr/bin:/bin")
	configureAgentSearchPath(true)
	first := os.Getenv("PATH")
	configureAgentSearchPath(false)
	if !strings.HasPrefix(first, "/custom/bin:/usr/bin:/bin:") || !strings.Contains(first, ":/opt/homebrew/bin:") || os.Getenv("PATH") != first {
		t.Fatalf("unexpected fallback PATH %q", first)
	}
}
