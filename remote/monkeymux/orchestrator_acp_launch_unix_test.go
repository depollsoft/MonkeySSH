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
	command, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS("linux", []string{"/bin/agent"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	want := orchestratorPosixSaveDirectory + fixture.PosixLaunchPrefix +
		orchestratorPosixRestoreDirectory + "exec '/bin/agent'"
	if command != want {
		t.Fatalf("command = %q, want %q", command, want)
	}
}

func TestOrchestratorCodexAcpUsesHostCLI(t *testing.T) {
	home := t.TempDir()
	bin := filepath.Join(home, ".local", "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	cli := filepath.Join(bin, "codex")
	adapter := filepath.Join(bin, "codex-acp")
	if err := os.WriteFile(cli, []byte("#!/bin/sh\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(adapter, []byte("#!/bin/sh\nprintf %s \"${CODEX_PATH-unset}|${NO_BROWSER-unset}\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin)
	run := func(env map[string]string, want string) {
		t.Helper()
		_, _, _, command, _, err := resolveOrchestratorBuiltinAcpLaunch("codex", false, nil, env)
		if err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command("/bin/sh", "-c", command) // nosemgrep
		cmd.Env = []string{"HOME=" + home, "PATH=/usr/bin:/bin", "SHELL=/bin/sh"}
		if out, err := cmd.CombinedOutput(); err != nil || string(out) != want {
			t.Fatalf("CODEX_PATH|NO_BROWSER = %q, err %v, want %q", out, err, want)
		}
	}
	run(nil, cli+"|1")
	run(map[string]string{"PATH": home}, "unset|1")
	if err := os.WriteFile(filepath.Join(home, ".profile"), []byte("CODEX_PATH='profile override'\nNO_BROWSER=\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	run(nil, "profile override|")
	run(map[string]string{"CODEX_PATH": "explicit override", "NO_BROWSER": "custom"}, "explicit override|custom")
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
			command, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS("darwin", []string{adapter}, nil)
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

// newAcpBridge starts the command in the window's working directory. A
// startup file that changes directory must not move the provider out of it.
func TestOrchestratorAcpPosixLaunchKeepsWorkingDirectory(t *testing.T) {
	cases := []struct {
		name        string
		shell       string
		startupFile string
	}{
		{name: "sh .profile", shell: "/bin/sh", startupFile: ".profile"},
		{name: "zsh .zshrc", shell: "/bin/zsh", startupFile: ".zshrc"},
		{name: "bash .bashrc", shell: "/bin/bash", startupFile: ".bashrc"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := os.Stat(tc.shell); err != nil {
				t.Skipf("%s not installed", tc.shell)
			}
			home := t.TempDir()
			// A name the shell must quote, and macOS temp directories are
			// symlinks: compare resolved paths.
			project := filepath.Join(t.TempDir(), "my project")
			if err := os.MkdirAll(project, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(home, tc.startupFile), []byte("cd \"$HOME\"\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			command, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS("linux", []string{"/bin/pwd", "-P"}, nil)
			if err != nil {
				t.Fatal(err)
			}
			run := func(dir string) (string, error) {
				cmd := exec.Command(tc.shell, "-c", command) // nosemgrep
				cmd.Dir = dir
				cmd.Env = []string{
					"HOME=" + home,
					"PATH=/usr/bin:/bin:/usr/sbin:/sbin",
					"SHELL=" + tc.shell,
				}
				out, err := cmd.CombinedOutput()
				return strings.TrimSpace(string(out)), err
			}
			got, err := run(project)
			if err != nil {
				t.Fatalf("launch failed: %v\n%s", err, got)
			}
			want, err := filepath.EvalSymlinks(project)
			if err != nil {
				t.Fatal(err)
			}
			if got != want {
				t.Fatalf("provider started in %q, want %q", got, want)
			}

			// A directory that cannot be entered again ends the launch
			// instead of starting the provider where the profile left it.
			gone := filepath.Join(t.TempDir(), "gone")
			if err := os.Mkdir(gone, 0o755); err != nil {
				t.Fatal(err)
			}
			remove := "rmdir \"" + gone + "\"\ncd \"$HOME\"\n"
			if err := os.WriteFile(filepath.Join(home, tc.startupFile), []byte(remove), 0o644); err != nil {
				t.Fatal(err)
			}
			if out, err := run(gone); err == nil {
				t.Fatalf("launch from a removed directory ran the provider: %q", out)
			}
		})
	}
}

// The restore cd runs after startup files are sourced. A profile-defined cd
// wrapper or zsh chpwd hook that writes to stdout or stderr must be silenced so
// non-JSON output never reaches the ACP provider stream.
func TestOrchestratorAcpPosixLaunchSilencesDirectoryChangeHooks(t *testing.T) {
	cases := []struct {
		name        string
		shell       string
		startupFile string
		startup     string
	}{
		{
			name:        "sh cd wrapper",
			shell:       "/bin/sh",
			startupFile: ".profile",
			startup: "cd() {\n" +
				"  command cd \"$@\" || return\n" +
				"  printf 'noisy-cd-stdout\\n'\n" +
				"  printf 'noisy-cd-stderr\\n' >&2\n" +
				"}\n" +
				"cd \"$HOME\"\n",
		},
		{
			name:        "bash cd wrapper",
			shell:       "/bin/bash",
			startupFile: ".bashrc",
			startup: "cd() {\n" +
				"  builtin cd \"$@\" || return\n" +
				"  printf 'noisy-cd-stdout\\n'\n" +
				"  printf 'noisy-cd-stderr\\n' >&2\n" +
				"}\n" +
				"cd \"$HOME\"\n",
		},
		{
			name:        "zsh chpwd hook and cd wrapper",
			shell:       "/bin/zsh",
			startupFile: ".zshrc",
			startup: "chpwd() {\n" +
				"  printf 'noisy-chpwd-stdout\\n'\n" +
				"  printf 'noisy-chpwd-stderr\\n' >&2\n" +
				"}\n" +
				"cd() {\n" +
				"  builtin cd \"$@\" || return\n" +
				"  printf 'noisy-cd-stdout\\n'\n" +
				"  printf 'noisy-cd-stderr\\n' >&2\n" +
				"}\n" +
				"cd \"$HOME\"\n",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := os.Stat(tc.shell); err != nil {
				t.Skipf("%s not installed", tc.shell)
			}
			home := t.TempDir()
			project := filepath.Join(t.TempDir(), "hook project")
			if err := os.MkdirAll(project, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(home, tc.startupFile), []byte(tc.startup), 0o644); err != nil {
				t.Fatal(err)
			}
			command, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS("linux", []string{"/bin/pwd", "-P"}, nil)
			if err != nil {
				t.Fatal(err)
			}
			cmd := exec.Command(tc.shell, "-c", command) // nosemgrep
			cmd.Dir = project
			cmd.Env = []string{
				"HOME=" + home,
				"PATH=/usr/bin:/bin:/usr/sbin:/sbin",
				"SHELL=" + tc.shell,
			}
			out, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("launch failed: %v\n%s", err, out)
			}
			want, err := filepath.EvalSymlinks(project)
			if err != nil {
				t.Fatal(err)
			}
			if got := strings.TrimSpace(string(out)); got != want {
				t.Fatalf("provider output = %q, want clean %q", got, want)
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
	command, err := (orchestratorBuiltinAcpSpec{}).shellCommandForOS(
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

func TestOrchestratorNativeLaunchFlags(t *testing.T) {
	original := orchestratorLookPath
	orchestratorLookPath = func(name string) (string, error) { return "/bin/" + name, nil }
	t.Cleanup(func() { orchestratorLookPath = original })
	for _, tc := range []struct{ tool, normal, yolo string }{
		{"opencode", "exec '/bin/opencode' 'acp'", `OPENCODE_PERMISSION='{"*":"allow"}' exec '/bin/opencode' 'acp'`},
		{"grok", "exec '/bin/grok' 'agent' 'stdio'", "exec '/bin/grok' '--yolo' 'agent' 'stdio'"},
		{"hermes", "exec '/bin/hermes' 'acp'", "exec '/bin/hermes' '--yolo' 'acp'"},
	} {
		for _, enabled := range []bool{false, true} {
			_, _, _, command, warnings, err := resolveOrchestratorBuiltinAcpLaunch(tc.tool, enabled, nil, nil)
			want := tc.normal
			if enabled {
				want = tc.yolo
			}
			if err != nil || len(warnings) > 0 || !strings.HasSuffix(command, want) {
				t.Errorf("%s yolo=%t: got %q, warnings %v, err %v, want %q", tc.tool, enabled, command, warnings, err, want)
			}
		}
	}
}
