//go:build !windows

package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The app's provider launch (buildMonkeyMuxAcpProviderCommand) and the
// orchestrator's must give a provider the same environment. The Dart suite
// checks the app against the same fixture.
func TestOrchestratorAcpPosixLaunchPrefixMatchesApp(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("testdata", "acp_posix_launch_prefix.json"))
	if err != nil {
		t.Fatal(err)
	}
	var fixture struct {
		PosixLaunchPrefix string `json:"posixLaunchPrefix"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatal(err)
	}
	if fixture.PosixLaunchPrefix == "" {
		t.Fatal("fixture has no posixLaunchPrefix")
	}
	if orchestratorPosixLaunchPrefix != fixture.PosixLaunchPrefix {
		t.Fatalf("orchestrator launch prefix differs from the app's\n got: %s\nwant: %s",
			orchestratorPosixLaunchPrefix, fixture.PosixLaunchPrefix)
	}
	command, err := buildOrchestratorAcpShellCommandForOS("linux", []string{"/bin/agent"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if want := fixture.PosixLaunchPrefix + "exec '/bin/agent'"; command != want {
		t.Fatalf("command = %q, want %q", command, want)
	}
}

// orchestratorTestInterpreter stands in for node: a name no real host has, so
// the test cannot pass by finding an interpreter on the machine's own PATH.
const orchestratorTestInterpreter = "monkeymux-test-interpreter"

// writeOrchestratorLaunchFixture installs an npm-style adapter whose shebang
// names orchestratorTestInterpreter through /usr/bin/env, and the interpreter
// in a separate directory that only the user's startup file adds to PATH. The
// adapter and interpreter directories differ, as with an npm prefix outside
// the node install.
func writeOrchestratorLaunchFixture(t *testing.T) (home, adapter, interpreterDir string) {
	t.Helper()
	home = t.TempDir()
	interpreterDir = filepath.Join(home, "interpreter-bin")
	adapterDir := filepath.Join(home, "adapter-bin")
	for _, dir := range []string{interpreterDir, adapterDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	interpreter := filepath.Join(interpreterDir, orchestratorTestInterpreter)
	if err := os.WriteFile(interpreter, []byte("#!/bin/sh\nprintf 'interpreter ran %s\\n' \"$1\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	adapter = filepath.Join(adapterDir, "fake-acp")
	if err := os.WriteFile(adapter, []byte("#!/usr/bin/env "+orchestratorTestInterpreter+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return home, adapter, interpreterDir
}

// The MonkeyMux server runs a bridge's command with its own environment, which
// over SSH is a bare PATH such as /usr/bin:/bin. npm adapters (claude-agent-acp,
// codex-acp, pi-acp, muse-code-acp) start with `#!/usr/bin/env node`, and node
// usually lives on a PATH that only the user's startup files set (nvm, fnm,
// asdf). Without sourcing them the adapter exits before ACP initialize.
func TestOrchestratorAcpPosixLaunchFindsInterpreterFromStartupFiles(t *testing.T) {
	cases := []struct {
		name        string
		shell       string
		startupFile string
	}{
		{name: "sh reads .profile", shell: "/bin/sh", startupFile: ".profile"},
		{name: "zsh reads .zshrc", shell: "/bin/zsh", startupFile: ".zshrc"},
		{name: "bash reads .bashrc", shell: "/bin/bash", startupFile: ".bashrc"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := os.Stat(tc.shell); err != nil {
				t.Skipf("%s not installed", tc.shell)
			}
			home, adapter, interpreterDir := writeOrchestratorLaunchFixture(t)
			startup := "export PATH=\"" + interpreterDir + ":$PATH\"\n"
			if err := os.WriteFile(filepath.Join(home, tc.startupFile), []byte(startup), 0o644); err != nil {
				t.Fatal(err)
			}
			command, err := buildOrchestratorAcpShellCommandForOS("darwin", []string{adapter}, nil)
			if err != nil {
				t.Fatal(err)
			}
			// newRunCommand runs bridge commands as `$SHELL -c`.
			cmd := exec.Command(tc.shell, "-c", command) // nosemgrep
			cmd.Dir = home
			cmd.Env = []string{
				"HOME=" + home,
				"PATH=/usr/bin:/bin:/usr/sbin:/sbin",
				"SHELL=" + tc.shell,
			}
			out, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("adapter did not start: %v\n%s", err, out)
			}
			if got, want := strings.TrimSpace(string(out)), "interpreter ran "+adapter; got != want {
				t.Fatalf("output = %q, want %q", got, want)
			}
		})
	}
}

// Startup files run after the bridge prepends its browser shim to PATH, and
// macOS path_helper (via /etc/zprofile) moves system directories ahead of it.
// The launch must put the shim first again so sign-in URLs reach the device.
func TestOrchestratorAcpPosixLaunchKeepsBrowserShimAndTerminalProgram(t *testing.T) {
	home := t.TempDir()
	shimDir := filepath.Join(home, "browser-shim")
	if err := os.MkdirAll(shimDir, 0o755); err != nil {
		t.Fatal(err)
	}
	startup := "export PATH=\"/profile/first:$PATH\"; export BROWSER=/profile/browser\n"
	if err := os.WriteFile(filepath.Join(home, ".profile"), []byte(startup), 0o644); err != nil {
		t.Fatal(err)
	}
	command, err := buildOrchestratorAcpShellCommandForOS(
		"linux",
		[]string{"/bin/sh", "-c", `printf '%s\n%s\n%s\n' "$PATH" "$BROWSER" "$TERM_PROGRAM"`},
		nil,
	)
	if err != nil {
		t.Fatal(err)
	}
	run := func(extraEnv ...string) []string {
		t.Helper()
		cmd := exec.Command("/bin/sh", "-c", command) // nosemgrep
		cmd.Dir = home
		cmd.Env = append([]string{
			"HOME=" + home,
			"PATH=" + shimDir + ":/usr/bin:/bin",
			"SHELL=/bin/sh",
			acpBrowserDirEnv + "=" + shimDir,
			acpBrowserBinEnv + "=" + filepath.Join(shimDir, "browser"),
		}, extraEnv...)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("launch failed: %v\n%s", err, out)
		}
		return strings.Split(strings.TrimSuffix(string(out), "\n"), "\n")
	}

	lines := run()
	if len(lines) != 3 {
		t.Fatalf("unexpected output %q", lines)
	}
	if !strings.HasPrefix(lines[0], shimDir+":") {
		t.Fatalf("PATH = %q, want the browser shim first", lines[0])
	}
	if want := filepath.Join(shimDir, "browser"); lines[1] != want {
		t.Fatalf("BROWSER = %q, want %q", lines[1], want)
	}
	if lines[2] != "MonkeySSH" {
		t.Fatalf("TERM_PROGRAM = %q, want MonkeySSH when unset", lines[2])
	}

	if lines := run("TERM_PROGRAM=iTerm.app"); len(lines) != 3 || lines[2] != "iTerm.app" {
		t.Fatalf("TERM_PROGRAM from the environment was replaced: %q", lines)
	}
}
