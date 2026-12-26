package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Pane restore tests launch os.Executable(), which is this test binary. Dispatch
// the wrapper just as main does instead of recursively running the test suite.
// programResumeTestEmitter runs the OSC 7577 emitter that the resume tests
// start in real windows. Only the platforms with those tests set it.
var programResumeTestEmitter func(args []string)

// nativeProgramResumeElevated is the platform's own check, which TestMain
// replaces for the rest of the suite.
var nativeProgramResumeElevated func() bool

func TestMain(m *testing.M) {
	// Workspace lifecycle tests re-exec the test binary as the CLI and its
	// detached server. Keep normal -test.run invocations in the test harness.
	if os.Getenv("MONKEYMUX_TEST_CLI") == "1" && len(os.Args) > 1 && !strings.HasPrefix(os.Args[1], "-") {
		main()
		os.Exit(0)
	}
	if len(os.Args) > 1 && os.Args[1] == "agent-launch" {
		runAgentLaunchWrapper(os.Args[2:])
		os.Exit(0)
	}
	// A window restored from an OSC 7577 report starts its program through
	// this executable.
	if len(os.Args) > 1 && os.Args[1] == "program-resume-exec" {
		programResumeExecCommand(os.Args[2:])
		os.Exit(0)
	}
	// A stand-in for a program that implements OSC 7577 on its own.
	if len(os.Args) > 2 && os.Args[1] == "osc7577-emitter" && programResumeTestEmitter != nil {
		programResumeTestEmitter(os.Args[2:])
		os.Exit(0)
	}
	// A restored Codex window runs its resume gate through this executable.
	// Without this branch the gate would run the whole suite again.
	if len(os.Args) > 1 && os.Args[1] == "wait-codex-session" {
		if len(os.Args) == 3 {
			waitForCodexSession(os.Args[2])
		}
		os.Exit(0)
	}
	// A stand-in for an agent process that tests inspect while it runs,
	// under whatever name they started this executable with.
	if os.Getenv("MONKEYMUX_TEST_STAND_IN") != "" {
		time.Sleep(30 * time.Second)
		os.Exit(0)
	}
	// Probes against real ps, lsof and sqlite3 must not fail a test because
	// the machine was busy (see processMetadataTimeout).
	processMetadataTimeout = 30 * time.Second
	// Tests keep Claude's sessions in a home directory of their own.
	_ = os.Unsetenv("CLAUDE_CONFIG_DIR")
	history, err := os.MkdirTemp("", "monkeymux-test-history-")
	if err != nil {
		panic(err)
	}
	acpSpillDirectory = func() (string, error) { return history, nil }
	// The resume tests must not depend on whether the suite runs as root.
	nativeProgramResumeElevated = programResumeElevated
	programResumeElevated = func() bool { return false }
	code := runWithEmptyHome(m)
	_ = os.RemoveAll(history)
	os.Exit(code)
}

// runWithEmptyHome keeps the developer's own files, such as
// ~/.agents/monkeymux.md, from changing what the tests see. A helper process
// that a test starts from this binary keeps the home the test gave it. Many
// helpers call os.Exit, so they could not remove one of their own.
func runWithEmptyHome(m *testing.M) int {
	const isolated = "MONKEYMUX_TEST_HOME_ISOLATED"
	if os.Getenv(isolated) != "" {
		return m.Run()
	}
	home, err := os.MkdirTemp("", "monkeymux-test-home-")
	if err != nil {
		panic(err)
	}
	defer os.RemoveAll(home)
	for name, value := range map[string]string{"HOME": home, "USERPROFILE": home, isolated: "1"} {
		if err := os.Setenv(name, value); err != nil {
			panic(err)
		}
	}
	return m.Run()
}

func TestAgentLaunchCommandRewriting(t *testing.T) {
	t.Parallel()
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	invocation, ok := shellExecutableCommand(executable)
	if !ok {
		t.Fatal("test executable cannot be shell quoted")
	}
	for _, tool := range []string{"claude", "codex", "opencode", "copilot", "cursor-agent"} {
		for _, prefix := range []string{"", "  ", "A=1 B='two words' ", "cd '/some project' && ", `cd "/project" && OPENCODE_PERMISSION='{"*":"allow"}' `} {
			for _, suffix := range []string{"", " --resume X", " --continue", " --dangerously-skip-permissions --resume 'a b'  ", "\t--flag='x y' > /tmp/output"} {
				command := prefix + tool + suffix
				want := prefix + invocation + " agent-launch " + tool + suffix
				if got := monkeyMuxAgentLaunchCommand(command); got != want {
					t.Errorf("rewrite %q = %q; want %q", command, got, want)
				}
				if got := monkeyMuxAgentLaunchCommand(want); got != want {
					t.Errorf("rewrapped %q as %q", want, got)
				}
			}
		}
	}
	for _, tc := range []struct{ command, want string }{
		{"codex resume 'id'", invocation + " agent-launch codex resume 'id'"},
		{`OPENCODE_PERMISSION='{"*":"allow"}' opencode`, `OPENCODE_PERMISSION='{"*":"allow"}' ` + invocation + " agent-launch opencode"},
		{"'/opt/agent tools/claude' --resume X", invocation + " agent-launch claude --executable " + shellQuote("/opt/agent tools/claude") + " --resume X"},
		{"/opt/bin/codex --yolo", invocation + " agent-launch codex --executable " + shellQuote("/opt/bin/codex") + " --yolo"},
		{"claude-code --resume X", invocation + " agent-launch claude --executable " + shellQuote("claude-code") + " --resume X"},
		{"opencode2 --session ses_123", invocation + " agent-launch opencode --executable " + shellQuote("opencode2") + " --session ses_123"},
		{"./bin/codex --yolo", invocation + " agent-launch codex --executable " + shellQuote("./bin/codex") + " --yolo"},
		{"pi --session saved", invocation + " pi-agent --session saved"},
		{"pi", invocation + " pi-agent"},
		{"cd '/repo' && pi --session abc", "cd '/repo' && " + invocation + " pi-agent --session abc"},
		{"cd '/repo' && PI_CODING_AGENT_SESSION_DIR='/tmp/s' pi --session abc", "cd '/repo' && PI_CODING_AGENT_SESSION_DIR='/tmp/s' " + invocation + " pi-agent --session abc"},
		{"A=1 pi", "A=1 " + invocation + " pi-agent"},
	} {
		if got := monkeyMuxAgentLaunchCommand(tc.command); got != tc.want {
			t.Errorf("rewrite %q = %q; want %q", tc.command, got, tc.want)
		}
		if got := monkeyMuxAgentLaunchCommand(tc.want); got != tc.want {
			t.Errorf("rewrapped %q as %q", tc.want, got)
		}
	}
	for _, command := range []string{"", "  ", "agy --conversation X", "unknown --resume X", "echo claude", "A=claude unknown", "cd /tmp && unknown codex", "monkeymux pi-agent --session X", "cd '/repo' && monkeymux pi-agent --session abc", "/opt/bin/pi --session abc", "~/bin/pi", "$HOME/bin/pi", "`pwd`/pi", "'unterminated claude", "~/bin/claude --resume X", "$HOME/bin/claude --resume X", "`pwd`/claude", "/opt/*/claude", `"$HOME/bin/claude"`} {
		if got := monkeyMuxAgentLaunchCommand(command); got != command {
			t.Errorf("changed unsupported command %q to %q", command, got)
		}
	}
}

func TestAgentLaunchWrapperDetection(t *testing.T) {
	t.Parallel()
	for _, tool := range []string{"claude", "codex", "opencode", "copilot", "cursor-agent"} {
		for _, prefix := range []string{"", "monkeymux ", "/opt/bin/monkeymux ", "'/opt/with spaces/monkeymux' ", "cd /tmp && A=1 monkeymux "} {
			for _, args := range []string{" --resume X", " --executable '/opt/agent tools/" + tool + "' --resume X"} {
				command := prefix + "agent-launch " + tool + args
				for name, detect := range map[string]func(string) string{
					"wrapper": agentLaunchToolFromCommand, "name": agentToolFromCommandName, "process": agentCommandNameFromProcessArgs,
					"text": agentToolFromCommandText, "first word": firstShellWord,
				} {
					if got := detect(command); got != tool {
						t.Errorf("%s(%q) = %q; want %q", name, command, got, tool)
					}
				}
			}
		}
	}
	for _, command := range []string{"agent-launch", "monkeymux agent-launch", "monkeymux agent-launch unknown", "monkeymux pi-agent"} {
		if got := agentLaunchToolFromCommand(command); got != "" {
			t.Errorf("detected unsupported wrapper %q as %q", command, got)
		}
	}
}

func TestAgentLaunchSessionIDArguments(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		tool, flag string
		blockers   []string
	}{
		{"claude", "--session-id", []string{"--resume", "-r", "--continue", "-c", "--session-id", "--fork-session"}},
		{"copilot", "--session-id", []string{"--resume", "--continue", "--session-id"}},
		{"cursor-agent", "--new-session-id", []string{"--resume", "--continue", "--new-session-id"}},
	} {
		for _, args := range [][]string{nil, {"--yolo"}, {"--", "--resume"}, {"--resume-other"}} {
			if got := agentLaunchSessionIDFlag(tc.tool, args); got != tc.flag {
				t.Errorf("fresh %s %q = %q; want %q", tc.tool, args, got, tc.flag)
			}
		}
		for _, blocker := range tc.blockers {
			for _, args := range [][]string{{blocker}, {"--yolo", blocker, "id"}, {blocker + "=id"}} {
				if got := agentLaunchSessionIDFlag(tc.tool, args); got != "" {
					t.Errorf("resume %s %q got assignment flag %q", tc.tool, args, got)
				}
			}
		}
	}
	for _, args := range [][]string{{"-rid"}, {"-cfoo"}} {
		if got := agentLaunchSessionIDFlag("claude", args); got != "" {
			t.Errorf("attached short option %q assigned ID", args)
		}
	}
	for _, tool := range []string{"codex", "opencode", "agy", "pi", "unknown"} {
		if got := agentLaunchSessionIDFlag(tool, nil); got != "" {
			t.Errorf("%s got assignment flag %q", tool, got)
		}
	}
}

func TestPrepareAgentLaunch(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	directory, err := runtimeDirectory()
	if err != nil {
		t.Fatal(err)
	}
	executable := filepath.Join(t.TempDir(), `monkey mux's "binary"`)
	for _, tool := range []string{"claude", "codex", "opencode", "copilot", "cursor-agent", "unknown", "agy", "pi"} {
		for _, resume := range []bool{false, true} {
			args := []string{"--user-option", "unchanged value"}
			if resume {
				if tool == "codex" {
					args = append(args, "resume", "saved")
				} else {
					args = append(args, "--resume", "saved")
				}
			}
			env := []string{"A=1", "OPENCODE_TUI_CONFIG=custom", "OPENCODE_TUI_CONFIG=duplicate"}
			originalArgs, originalEnv := append([]string(nil), args...), append([]string(nil), env...)
			launch, err := prepareAgentLaunch(tool, args, env, executable)
			if err != nil {
				t.Fatal(err)
			}
			var prefix []string
			switch tool {
			case "claude":
				prefix = []string{"--settings", filepath.Join(directory, "monkeymux-claude-hooks.json")}
			case "copilot":
				prefix = []string{"--plugin-dir", filepath.Join(directory, "monkeymux-copilot-plugin")}
			case "cursor-agent":
				prefix = []string{"--plugin-dir", filepath.Join(directory, "monkeymux-cursor-plugin")}
			case "codex":
				hook := shellQuote(executable) + " agent-identity-hook --tool codex"
				prefix = []string{
					"-c", codexIdentityHookConfig(hook),
					"-c", codexIdentityHookTrustConfig(hook),
					"-c", "features.daemon_auto_start=false",
				}
			}
			assignFlag := agentLaunchSessionIDFlag(tool, args)
			if assignFlag != "" {
				id := launch.assigned.ID
				if !agentSessionIDValid(tool, id) || id[14] != '4' || !strings.ContainsRune("89ab", rune(id[19])) {
					t.Fatalf("not a UUIDv4: %q", id)
				}
				if launch.assigned.Tool != tool || launch.assigned.Source != "assigned" || launch.assigned.File != "" {
					t.Fatalf("bad assignment: %+v", launch.assigned)
				}
				marker := encodeAgentIdentityMarker(launch.assigned)
				payload := strings.TrimSuffix(strings.TrimPrefix(marker, "\x1b]1337;"), "\x07")
				if got, ok := decodeAgentIdentityPayload(payload); !ok || got != launch.assigned {
					t.Fatalf("assignment marker did not decode: %q", marker)
				}
				prefix = append(prefix, assignFlag, id)
			} else if launch.assigned != (agentIdentity{}) {
				t.Fatalf("unexpected assignment for %s %q: %+v", tool, args, launch.assigned)
			}
			if want := append(prefix, args...); !reflect.DeepEqual(launch.args, want) {
				t.Errorf("%s args = %q; want %q", tool, launch.args, want)
			}
			wantEnv := env
			switch tool {
			case "opencode":
				wantEnv = []string{"A=1", "OPENCODE_TUI_CONFIG=" + filepath.Join(directory, "monkeymux-opencode-tui.json")}
			case "claude":
				wantEnv = append(append([]string(nil), env...), "CLAUDE_CODE_SCROLL_SPEED=1")
			}
			compareEnv := launch.env
			if tool == "opencode" {
				compareEnv = nil
				for _, entry := range launch.env {
					if !strings.HasPrefix(entry, "OPENCODE_CLI_CONFIG_CONTENT=") {
						compareEnv = append(compareEnv, entry)
					}
				}
			}
			if !reflect.DeepEqual(compareEnv, wantEnv) || (len(launch.warnings) > 0) != (tool == "opencode") {
				t.Errorf("%s environment = %q, warnings = %q", tool, launch.env, launch.warnings)
			}
			if !reflect.DeepEqual(args, originalArgs) || !reflect.DeepEqual(env, originalEnv) {
				t.Fatal("preparation mutated caller input")
			}
		}
	}
	launch, err := prepareAgentLaunch("opencode", nil, []string{"A=1"}, executable)
	if err != nil || len(launch.warnings) > 0 {
		t.Fatalf("reported nonexistent TUI config replacement: %+v, %v", launch, err)
	}
}

func TestAgentLaunchGeneratedFiles(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	directory, err := runtimeDirectory()
	if err != nil {
		t.Fatal(err)
	}
	executable := filepath.Join(t.TempDir(), `monkey mux's "binary"`)
	for _, tool := range []string{"claude", "copilot", "cursor-agent", "opencode"} {
		if _, err := prepareAgentLaunch(tool, nil, nil, executable); err != nil {
			t.Fatal(err)
		}
	}
	commandJSON := func(tool string) string {
		data, _ := json.Marshal(shellQuote(executable) + " agent-identity-hook --tool " + tool)
		return string(data)
	}
	pluginURL := (&url.URL{Scheme: "file", Path: filepath.ToSlash(filepath.Join(directory, "monkeymux-opencode-identity.mjs"))}).String()
	urlJSON, _ := json.Marshal(pluginURL)
	for relative, want := range map[string]string{
		"monkeymux-claude-hooks.json":                        `{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":` + commandJSON("claude") + `,"timeout":5}]}]},"wheelScrollAccelerationEnabled":false}`,
		"monkeymux-copilot-plugin/plugin.json":               `{"name":"monkeymux-identity","version":"1.0.0"}`,
		"monkeymux-copilot-plugin/hooks/hooks.json":          `{"hooks":{"sessionStart":[{"type":"command","bash":` + commandJSON("copilot") + `,"powershell":"exit 0","timeoutSec":5}]}}`,
		"monkeymux-cursor-plugin/.cursor-plugin/plugin.json": `{"name":"monkeymux-identity","version":"1.0.0"}`,
		"monkeymux-cursor-plugin/hooks/hooks.json":           `{"version":1,"hooks":{"sessionStart":[{"command":` + commandJSON("cursor-agent") + `,"timeout":5}]}}`,
		"monkeymux-opencode-tui.json":                        `{"plugin":[` + string(urlJSON) + `],"scroll_acceleration":{"enabled":false},"scroll_speed":1}`,
		"monkeymux-opencode-identity/package.json":           `{"name":"monkeymux-identity","version":"1.0.0","type":"module"}`,
	} {
		data, err := os.ReadFile(filepath.Join(directory, filepath.FromSlash(relative)))
		if err != nil {
			t.Fatal(err)
		}
		var gotValue, wantValue any
		if err := json.Unmarshal(data, &gotValue); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal([]byte(want), &wantValue); err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(gotValue, wantValue) {
			t.Errorf("%s = %s; want %s", relative, data, want)
		}
	}
	plugin, err := os.ReadFile(filepath.Join(directory, "monkeymux-opencode-identity.mjs"))
	if err != nil || string(plugin) != openCodeIdentityPluginSource {
		t.Fatalf("OpenCode source differs, error %v", err)
	}
	old := time.Unix(1000000000, 0)
	err = filepath.Walk(directory, func(path string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		wantMode := os.FileMode(0o600)
		if info.IsDir() {
			wantMode = 0o700
		}
		if runtime.GOOS != "windows" && info.Mode().Perm() != wantMode {
			t.Errorf("%s mode = %o; want %o", path, info.Mode().Perm(), wantMode)
		}
		if !info.IsDir() {
			return os.Chtimes(path, old, old)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, tool := range []string{"claude", "copilot", "cursor-agent", "opencode"} {
		if _, err := prepareAgentLaunch(tool, nil, nil, executable); err != nil {
			t.Fatal(err)
		}
	}
	if err := filepath.Walk(directory, func(path string, info os.FileInfo, err error) error {
		if err == nil && !info.IsDir() && !info.ModTime().Equal(old) {
			t.Errorf("unchanged file rewritten: %s", path)
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(directory, "monkeymux-claude-hooks.json")
	if err := os.WriteFile(path, []byte("stale"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := prepareAgentLaunch("claude", nil, nil, executable); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(path); err != nil || !json.Valid(data) {
		t.Fatalf("stale file not replaced: %s, %v", data, err)
	}
}

func TestCodexIdentityHookConfig(t *testing.T) {
	t.Parallel()
	for _, command := range []string{"'/opt/monkeymux' agent-identity-hook --tool codex", shellQuote(`/path/with spaces/quote'and"slash\monkeymux`) + " agent-identity-hook --tool codex"} {
		value := codexIdentityHookConfig(command)
		const prefix = `hooks.SessionStart=[{hooks=[{type="command",command=`
		const suffix = `,timeout=5}]}]`
		if !strings.HasPrefix(value, prefix) || !strings.HasSuffix(value, suffix) {
			t.Fatalf("wrong TOML shape: %s", value)
		}
		quoted := strings.TrimSuffix(strings.TrimPrefix(value, prefix), suffix)
		if got, err := strconv.Unquote(quoted); err != nil || got != command {
			t.Errorf("TOML string %s decodes to %q, %v; want %q", quoted, got, err, command)
		}
		if strings.Contains(value, "dangerously-bypass-hook-trust") || strings.Contains(value, "notify=") {
			t.Fatalf("unexpected trust override or notify hook: %s", value)
		}
	}
}

// Vectors come from values Codex itself persisted to config.toml after the
// user trusted the hook in the pane; the second is the wrapper's real command.
func TestCodexIdentityHookTrustedHash(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ command, want string }{
		{"bash /private/tmp/claude-501/-Users-depoll-Code-MonkeySSH/fc8e760a-62cf-4a6a-9ffa-a526bc6e6e8c/scratchpad/spike/hook.sh",
			"sha256:10c8523ececf61dd6235483ae3c8af5e0661cadd54b6ba35fbdbade8fbcce932"},
		{"'/Users/depoll/.monkeyssh/bin/monkeymux/0.1.192/darwin-arm64/monkeymux' agent-identity-hook --tool codex",
			"sha256:1e2a689776af941f16481cfd33f791e07e2b6652dd631b7a5186fa89593e89ea"},
	} {
		if got := codexIdentityHookTrustedHash(tc.command, 5); got != tc.want {
			t.Errorf("hash(%q) = %s, want %s", tc.command, got, tc.want)
		}
	}
	// Characters serde_json leaves literal must not be HTML-escaped, and a
	// different timeout is a different identity.
	identity := `{"event_name":"session_start","hooks":[{"async":false,"command":"a<b>&c","timeout":5,"type":"command"}]}`
	want := fmt.Sprintf("sha256:%x", sha256.Sum256([]byte(identity)))
	if got := codexIdentityHookTrustedHash("a<b>&c", 5); got != want {
		t.Errorf("hash of a command with <, > and & = %s, want %s", got, want)
	}
	if codexIdentityHookTrustedHash("x", 5) == codexIdentityHookTrustedHash("x", 6) {
		t.Fatal("timeout is not part of the trust identity")
	}
}

func TestCodexIdentityHookTrustConfig(t *testing.T) {
	t.Parallel()
	command := "'/opt/monkeymux' agent-identity-hook --tool codex"
	value := codexIdentityHookTrustConfig(command)
	want := `hooks.state={"/<session-flags>/config.toml:session_start:0:0"={trusted_hash="` +
		codexIdentityHookTrustedHash(command, codexIdentityHookTimeoutSec) + `"}}`
	if value != want {
		t.Fatalf("trust override = %s, want %s", value, want)
	}
	if strings.Contains(value, "dangerously-bypass-hook-trust") {
		t.Fatal("trust override must not bypass review for other hooks")
	}
	// Both overrides must describe the same command and the same timeout.
	hooks := codexIdentityHookConfig(command)
	if !strings.Contains(hooks, ",timeout="+strconv.Itoa(codexIdentityHookTimeoutSec)+"}") {
		t.Fatalf("hooks override timeout drifted from the hashed one: %s", hooks)
	}
}

func TestWithAgentLaunchEnvironment(t *testing.T) {
	t.Parallel()
	for _, key := range []string{"MONKEYMUX_AGENT_PID", "OPENCODE_TUI_CONFIG"} {
		for _, env := range [][]string{nil, {"A=a=b"}, {key + "=old", "A=1", key + "=duplicate", key + "_OTHER=keep"}} {
			original := append([]string(nil), env...)
			got := withAgentLaunchEnvironment(env, key, "new")
			count := 0
			for _, entry := range got {
				if strings.HasPrefix(entry, key+"=") {
					count++
					if entry != key+"=new" {
						t.Errorf("stale environment entry %q", entry)
					}
				}
			}
			if count != 1 || !reflect.DeepEqual(env, original) {
				t.Fatalf("bad environment result %q, original %q", got, env)
			}
			for _, entry := range original {
				if !strings.HasPrefix(entry, key+"=") {
					found := false
					for _, result := range got {
						found = found || result == entry
					}
					if !found {
						t.Errorf("lost environment entry %q", entry)
					}
				}
			}
		}
	}
}

func TestAgentLaunchPaneTTYOverride(t *testing.T) {
	t.Setenv("MONKEYMUX_PANE_TTY", "/dev/test-pane")
	if got := resolveAgentLaunchPaneTTY(); got != "/dev/test-pane" {
		t.Fatalf("pane tty = %q", got)
	}
}

func TestAgentLaunchPreparationErrors(t *testing.T) {
	root := t.TempDir()
	file := filepath.Join(root, "not-a-directory")
	if err := os.WriteFile(file, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("XDG_RUNTIME_DIR", file)
	if _, err := prepareAgentLaunch("claude", nil, nil, "/monkeymux"); err == nil {
		t.Fatal("ignored runtime directory error")
	}
	for _, tool := range []string{"unknown", "codex"} {
		if _, err := prepareAgentLaunch(tool, nil, nil, "/monkeymux"); err != nil {
			t.Errorf("%s unnecessarily required runtime files: %v", tool, err)
		}
	}
}

func TestAgentLaunchWrapperExec(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix exec and shell stub")
	}
	bin := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	t.Setenv("PATH", bin)
	t.Setenv("MONKEYMUX_PANE_TTY", "/dev/test-pane")
	// The wrapper only defaults this for Claude and passes an inherited value
	// through for every tool, so a test run from inside a MonkeyMux-launched
	// Claude session (which exports it) must start without it to observe the
	// default-only behaviour.
	unsetenvForTest(t, "CLAUDE_CODE_SCROLL_SPEED")
	t.Setenv("MONKEYMUX_AGENT_PID", "stale")
	t.Setenv("OPENCODE_TUI_CONFIG", "custom")
	stub := "#!/bin/sh\n" +
		"printf '%s\\n' \"$$\" \"$MONKEYMUX_AGENT_PID\" \"$MONKEYMUX_PANE_TTY\" \"$OPENCODE_TUI_CONFIG\" \"${CLAUDE_CODE_SCROLL_SPEED-unset}\" \"$@\"\n" +
		"/bin/cat\nexit 23\n"
	for _, tool := range []string{"claude", "codex", "opencode", "copilot", "cursor-agent", "unknown"} {
		if err := os.WriteFile(filepath.Join(bin, tool), []byte(stub), 0o700); err != nil {
			t.Fatal(err)
		}
		for _, resume := range []bool{false, true} {
			args := []string{"agent-launch", tool}
			if resume {
				args = append(args, "--resume", "existing")
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			cmd := exec.CommandContext(ctx, os.Args[0], args...)
			cmd.Stdin = strings.NewReader("inherited stdin\n")
			var stdout, stderr bytes.Buffer
			cmd.Stdout, cmd.Stderr = &stdout, &stderr
			err := cmd.Run()
			cancel()
			if exitError, ok := err.(*exec.ExitError); !ok || exitError.ExitCode() != 23 {
				t.Fatalf("%s exit = %v, stderr %q", tool, err, stderr.String())
			}
			output := stdout.String()
			if agentLaunchSessionIDFlag(tool, args[2:]) != "" {
				end := strings.IndexByte(output, '\x07')
				if end < 0 || !strings.HasPrefix(output, "\x1b]1337;") {
					t.Fatalf("missing assigned marker: %q", output)
				}
				identity, ok := decodeAgentIdentityPayload(strings.TrimPrefix(output[:end], "\x1b]1337;"))
				if !ok || identity.Tool != tool || identity.Source != "assigned" || !strings.Contains(output[end+1:], "\n"+identity.ID+"\n") {
					t.Fatalf("assigned marker disagrees with argv: %q", output)
				}
				output = output[end+1:]
			}
			lines := strings.Split(output, "\n")
			pid := strconv.Itoa(cmd.Process.Pid)
			if len(lines) < 6 || lines[0] != pid || lines[1] != pid || lines[2] != "/dev/test-pane" || !strings.HasSuffix(output, "inherited stdin\n") {
				t.Fatalf("%s failed to inherit PID, environment, or stdio: %q", tool, output)
			}
			if tool == "opencode" {
				if !strings.HasSuffix(lines[3], "monkeymux-opencode-tui.json") || !strings.Contains(stderr.String(), "replaced OPENCODE_TUI_CONFIG") || strings.Count(stderr.String(), "\n") != 1 {
					t.Fatalf("OpenCode config replacement: stdout %q, stderr %q", output, stderr.String())
				}
			} else if lines[3] != "custom" || stderr.Len() != 0 {
				t.Fatalf("%s changed TUI config or wrote stderr: %q, %q", tool, output, stderr.String())
			}
			wantSpeed := "unset"
			if tool == "claude" {
				wantSpeed = "1"
			}
			if lines[4] != wantSpeed {
				t.Fatalf("%s scroll speed = %q, want %q", tool, lines[4], wantSpeed)
			}
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "agent-launch", "missing-agent")
	output, err := cmd.CombinedOutput()
	if exitError, ok := err.(*exec.ExitError); !ok || exitError.ExitCode() != 127 || len(output) == 0 {
		t.Fatalf("missing executable exit = %v, output %q", err, output)
	}
}

func TestPrepareClaudeLaunchScrollSpeed(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	for _, tc := range []struct {
		name string
		env  []string
		want []string
	}{
		{name: "absent", env: []string{"A=1"}, want: []string{"A=1", "CLAUDE_CODE_SCROLL_SPEED=1"}},
		{name: "explicit", env: []string{"CLAUDE_CODE_SCROLL_SPEED=4", "A=1"}, want: []string{"CLAUDE_CODE_SCROLL_SPEED=4", "A=1"}},
		{name: "explicitly empty", env: []string{"CLAUDE_CODE_SCROLL_SPEED="}, want: []string{"CLAUDE_CODE_SCROLL_SPEED="}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			launch, err := prepareAgentLaunch("claude", nil, tc.env, "/monkeymux")
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(launch.env, tc.want) {
				t.Fatalf("environment = %q, want %q", launch.env, tc.want)
			}
		})
	}
	// Other tools must not inherit the Claude-specific default.
	for _, tool := range []string{"codex", "opencode", "copilot", "cursor-agent"} {
		launch, err := prepareAgentLaunch(tool, nil, []string{"A=1"}, "/monkeymux")
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range launch.env {
			if strings.HasPrefix(entry, "CLAUDE_CODE_SCROLL_SPEED=") {
				t.Fatalf("%s environment = %q", tool, launch.env)
			}
		}
	}
}

func TestPrepareOpenCodeTUIConfig(t *testing.T) {
	for _, tc := range []struct {
		name, source string
		set, merged  bool
		wantSpeed    string
	}{
		{name: "unset", wantSpeed: "1"},
		{name: "merged", set: true, merged: true, wantSpeed: "1", source: `{"theme":"custom","keybinds":{"leader":"ctrl+a"},"large":9007199254740993,"plugin":["user-plugin",["configured-plugin",{"enabled":true}]]}`},
		{name: "scrolling configured", set: true, merged: true, wantSpeed: "5", source: `{"scroll_speed":5,"scroll_acceleration":{"enabled":true},"plugin":["user-plugin",["configured-plugin",{"enabled":true}]]}`},
		{name: "unreadable", set: true, wantSpeed: "1"},
		{name: "array", set: true, wantSpeed: "1", source: `[]`},
		{name: "null", set: true, wantSpeed: "1", source: `null`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
			var env []string
			source := filepath.Join(t.TempDir(), "custom.json")
			if tc.source != "" {
				if err := os.WriteFile(source, []byte(tc.source), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if tc.set {
				env = []string{"OPENCODE_TUI_CONFIG=" + source}
			}
			launch, err := prepareAgentLaunch("opencode", nil, env, "/monkeymux")
			if err != nil {
				t.Fatal(err)
			}
			if (len(launch.warnings) > 0) != (tc.set && !tc.merged) {
				t.Fatalf("warnings = %q", launch.warnings)
			}
			path := strings.TrimPrefix(launch.env[0], "OPENCODE_TUI_CONFIG=")
			if !tc.merged && filepath.Base(path) != "monkeymux-opencode-tui.json" {
				t.Fatalf("unexpected config path: %q", path)
			}
			data, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			var config map[string]json.RawMessage
			if err := json.Unmarshal(data, &config); err != nil {
				t.Fatal(err)
			}
			var plugins []json.RawMessage
			if err := json.Unmarshal(config["plugin"], &plugins); err != nil {
				t.Fatal(err)
			}
			wantCount := 1
			if tc.merged {
				wantCount = 3
				var original map[string]json.RawMessage
				_ = json.Unmarshal([]byte(tc.source), &original)
				for key, value := range original {
					// scroll_acceleration is deliberately overridden.
					if key != "plugin" && key != "scroll_acceleration" && !bytes.Equal(config[key], value) {
						t.Errorf("changed %s: got %s, want %s", key, config[key], value)
					}
				}
				var originalPlugins []json.RawMessage
				_ = json.Unmarshal(original["plugin"], &originalPlugins)
				if len(plugins) < 2 || !reflect.DeepEqual(plugins[:2], originalPlugins) {
					t.Fatalf("lost caller plugins: %s", config["plugin"])
				}
			}
			if len(plugins) != wantCount {
				t.Fatalf("plugin count = %d, want %d", len(plugins), wantCount)
			}
			if got := string(config["scroll_acceleration"]); got != `{"enabled":false}` {
				t.Errorf("scroll_acceleration = %s; want {\"enabled\":false}", got)
			}
			if got := string(config["scroll_speed"]); got != tc.wantSpeed {
				t.Errorf("scroll_speed = %s; want %s", got, tc.wantSpeed)
			}
			var pluginURL string
			_ = json.Unmarshal(plugins[len(plugins)-1], &pluginURL)
			if want := (&url.URL{Scheme: "file", Path: filepath.ToSlash(filepath.Join(filepath.Dir(path), "monkeymux-opencode-identity.mjs"))}).String(); pluginURL != want {
				t.Fatalf("plugin URL = %q, want %q", pluginURL, want)
			}
			// Reusing the merged config must not add the plugin a second time.
			again, err := prepareAgentLaunch("opencode", nil, launch.env, "/monkeymux")
			if err != nil || len(again.warnings) > 0 {
				t.Fatalf("repeated merge: %v, warnings=%q", err, again.warnings)
			}
			repeated, err := os.ReadFile(path)
			if err != nil || !bytes.Equal(data, repeated) {
				t.Fatalf("repeated merge changed config: %s, %v", repeated, err)
			}
			if tc.source != "" {
				original, err := os.ReadFile(source)
				if err != nil || string(original) != tc.source {
					t.Fatal("modified caller's config file")
				}
			}
		})
	}
}

func TestAgentLaunchWrapperExecutable(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix exec and shell stub")
	}
	bin := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	stub := filepath.Join(bin, "claude-code")
	if err := os.WriteFile(stub, []byte("#!/bin/sh\nprintf '%s\\n' \"$@\"\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	// A different canonical executable must never be selected.
	if err := os.WriteFile(filepath.Join(bin, "claude"), []byte("#!/bin/sh\nexit 99\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	for _, executable := range []string{"claude-code", stub, "./claude-code"} {
		t.Run(executable, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0], "agent-launch", "claude", "--executable", executable, "--resume", "saved", "--executable", "agent-argument")
			cmd.Dir = bin
			output, err := cmd.CombinedOutput()
			if err != nil || !strings.HasPrefix(string(output), "--settings\n") || !strings.HasSuffix(string(output), "--resume\nsaved\n--executable\nagent-argument\n") {
				t.Fatalf("wrapper executable/args: %v, %q", err, output)
			}
		})
	}
	for _, args := range [][]string{{"--executable"}, {"--executable", ""}} {
		cmd := exec.Command(os.Args[0], append([]string{"agent-launch", "claude"}, args...)...)
		output, err := cmd.CombinedOutput()
		if exitErr, ok := err.(*exec.ExitError); !ok || exitErr.ExitCode() != 2 || !strings.Contains(string(output), "requires a command") {
			t.Fatalf("invalid executable flag: %v, %q", err, output)
		}
	}
}

func TestPrepareOpenCodeTUIConfigsPersistIndependently(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	paths := make([]string, 2)
	for i, theme := range []string{"light", "dark"} {
		source := filepath.Join(t.TempDir(), "custom.json")
		if err := os.WriteFile(source, []byte(fmt.Sprintf(`{"theme":%q}`, theme)), 0o600); err != nil {
			t.Fatal(err)
		}
		launch, err := prepareAgentLaunch("opencode", nil, []string{"OPENCODE_TUI_CONFIG=" + source}, "/monkeymux")
		if err != nil {
			t.Fatal(err)
		}
		paths[i] = strings.TrimPrefix(launch.env[0], "OPENCODE_TUI_CONFIG=")
	}
	if paths[0] == paths[1] {
		t.Fatal("different configurations share a launch file")
	}
	for i, theme := range []string{"light", "dark"} {
		data, err := os.ReadFile(paths[i])
		if err != nil {
			t.Fatal(err)
		}
		var config struct {
			Theme string `json:"theme"`
		}
		if err := json.Unmarshal(data, &config); err != nil || config.Theme != theme {
			t.Fatalf("persisted config = %s, error %v; want theme %q", data, err, theme)
		}
		digest := sha256.Sum256(data)
		if want := fmt.Sprintf("monkeymux-opencode-tui-%x.json", digest[:8]); filepath.Base(paths[i]) != want {
			t.Fatalf("config path = %q, want %q", paths[i], want)
		}
	}
}

func TestRestoreWrapsBothAgentLaunchLegs(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ tool, marker string }{
		{"claude", " agent-launch claude"},
		{"copilot", " agent-launch copilot"},
		{"codex", " agent-launch codex"},
		{"opencode", " agent-launch opencode"},
		{"cursor-agent", " agent-launch cursor-agent"},
		{"pi", " pi-agent"},
		{"antigravity", "agy"},
	} {
		t.Run(tc.tool, func(t *testing.T) {
			options := createWindowOptionsForRestore(restoreWindowState{AgentTool: tc.tool, AgentSessionID: "saved"}, false)
			if got := strings.Count(options.command, tc.marker); got != 2 {
				t.Fatalf("restore command = %q, want each leg to contain %q", options.command, tc.marker)
			}
			if tc.tool == "antigravity" && strings.Contains(options.command, "agent-launch") {
				t.Fatalf("unsupported agy command wrapped: %q", options.command)
			}
			if got := monkeyMuxAgentLaunchCommand(options.command); got != options.command {
				t.Fatalf("restore command rewrapped: %q", got)
			}
		})
	}
}

// unsetenvForTest removes a variable for the test's duration; t.Setenv can
// only set values, and an empty value is not the same as absence to a child.
func unsetenvForTest(t *testing.T, key string) {
	t.Helper()
	value, ok := os.LookupEnv(key)
	if !ok {
		return
	}
	if err := os.Unsetenv(key); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Setenv(key, value) })
}

func TestCopilotAgentLaunchFallbackExecutableSearchOrder(t *testing.T) {
	wantOrder := []string{"copilot", "github-copilot"}
	if got := agentRegistry["copilot"].launch.executableSearchOrder; !reflect.DeepEqual(got, wantOrder) {
		t.Fatalf("copilot executableSearchOrder = %q, want %q", got, wantOrder)
	}

	bin := t.TempDir()
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	t.Setenv("PATH", bin)

	aliasName := "github-copilot"
	primaryName := "copilot"
	if runtime.GOOS == "windows" {
		aliasName += ".bat"
		primaryName += ".bat"
	}
	stub := "#!/bin/sh\nprintf 'ran:%s:%s\\n' \"$0\" \"$*\"\n"
	if runtime.GOOS == "windows" {
		stub = "@echo off\r\necho ran\r\n"
	}
	aliasPath := filepath.Join(bin, aliasName)
	if err := os.WriteFile(aliasPath, []byte(stub), 0o700); err != nil {
		t.Fatal(err)
	}

	// Only github-copilot installed -> resolves github-copilot.
	name, resolved, err := resolveAgentExecutableFromOrder(agentRegistry["copilot"].launch.executableSearchOrder, "copilot")
	if err != nil {
		t.Fatalf("resolveAgentExecutableFromOrder(github-copilot-only): %v", err)
	}
	if name != "github-copilot" || resolved != aliasPath {
		t.Fatalf("resolved = (%q, %q), want (github-copilot, %q)", name, resolved, aliasPath)
	}

	if runtime.GOOS != "windows" {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		cmd := exec.CommandContext(ctx, os.Args[0], "agent-launch", "copilot", "--resume", "abc")
		output, runErr := cmd.CombinedOutput()
		cancel()
		if runErr != nil {
			t.Fatalf("agent-launch copilot on github-copilot-only host failed: %v\noutput: %s", runErr, output)
		}
		if !strings.Contains(string(output), "ran:"+aliasPath+":") || !strings.Contains(string(output), "--resume abc") {
			t.Fatalf("unexpected github-copilot output: %q", output)
		}
	}

	// When copilot is also installed, copilot takes precedence.
	primaryPath := filepath.Join(bin, primaryName)
	if err := os.WriteFile(primaryPath, []byte(stub), 0o700); err != nil {
		t.Fatal(err)
	}
	name, resolved, err = resolveAgentExecutableFromOrder(agentRegistry["copilot"].launch.executableSearchOrder, "copilot")
	if err != nil {
		t.Fatalf("resolveAgentExecutableFromOrder(both): %v", err)
	}
	if name != "copilot" || resolved != primaryPath {
		t.Fatalf("resolved with both = (%q, %q), want (copilot, %q)", name, resolved, primaryPath)
	}
}

func TestCreateWindowWithStarterAppliesOptionsEnv(t *testing.T) {
	t.Parallel()
	server := newMuxServer("options-env-test")
	var captured *exec.Cmd
	opts := createWindowOptions{
		name:    "OpenCode",
		command: "opencode --auto",
		env:     []string{`OPENCODE_PERMISSION={"*":"allow"}`},
	}
	_, _ = server.createWindowWithStarter(opts, func(cmd *exec.Cmd, _, _ int) (muxPty, muxProcess, error) {
		captured = cmd
		return nil, nil, os.ErrInvalid
	})
	if captured == nil {
		t.Fatal("starter was not called")
	}
	if !slices.Contains(captured.Env, `OPENCODE_PERMISSION={"*":"allow"}`) {
		t.Fatalf("cmd.Env missing structured OPENCODE_PERMISSION: %q", captured.Env)
	}
}

func TestAgentLaunchFallbackExecutableSearchOrderForCodexCliAndClaudeCode(t *testing.T) {
	cases := []struct {
		tool       string
		primary    string
		alias      string
		resumeArgs []string
		wantOrder  []string
	}{
		{
			tool:       "codex",
			primary:    "codex",
			alias:      "codex-cli",
			resumeArgs: []string{"resume", "sess-codex"},
			wantOrder:  []string{"codex", "codex-cli"},
		},
		{
			tool:       "claude",
			primary:    "claude",
			alias:      "claude-code",
			resumeArgs: []string{"--resume", "sess-claude"},
			wantOrder:  []string{"claude", "claude-code"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.tool, func(t *testing.T) {
			if got := agentRegistry[tc.tool].launch.executableSearchOrder; !reflect.DeepEqual(got, tc.wantOrder) {
				t.Fatalf("%s executableSearchOrder = %q, want %q", tc.tool, got, tc.wantOrder)
			}

			bin := t.TempDir()
			t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
			t.Setenv("PATH", bin)

			aliasFile := tc.alias
			primaryFile := tc.primary
			stub := "#!/bin/sh\nprintf 'ran:%s:%s\\n' \"$0\" \"$*\"\n"
			if runtime.GOOS == "windows" {
				aliasFile += ".bat"
				primaryFile += ".bat"
				stub = "@echo off\r\necho ran\r\n"
			}
			aliasPath := filepath.Join(bin, aliasFile)
			if err := os.WriteFile(aliasPath, []byte(stub), 0o700); err != nil {
				t.Fatal(err)
			}

			// Alias-only host resolves the alternate executable.
			name, resolved, err := resolveAgentExecutableFromOrder(agentRegistry[tc.tool].launch.executableSearchOrder, tc.primary)
			if err != nil {
				t.Fatalf("resolveAgentExecutableFromOrder(%s-only): %v", tc.alias, err)
			}
			if name != tc.alias || resolved != aliasPath {
				t.Fatalf("resolved = (%q, %q), want (%q, %q)", name, resolved, tc.alias, aliasPath)
			}

			// Process detection preserves the alias into restore options.
			current := commandNameFromProcessFields(tc.alias, filepath.Join(bin, tc.alias)+" "+strings.Join(tc.resumeArgs, " "))
			if current != tc.alias {
				t.Fatalf("commandNameFromProcessFields lost %s alias: got %q", tc.alias, current)
			}
			restoreOpts := createWindowOptionsForRestore(restoreWindowState{
				Name:               tc.tool,
				CurrentCommand:     current,
				AgentTool:          tc.tool,
				AgentToolConfirmed: true,
				AgentSessionID:     tc.resumeArgs[1],
			}, false)
			quotedAlias, ok := shellArgument(tc.alias)
			if !ok {
				t.Fatalf("shellArgument(%q) failed", tc.alias)
			}
			if !strings.Contains(restoreOpts.command, "--executable "+quotedAlias) {
				t.Fatalf("restore command = %q, want --executable %s", restoreOpts.command, quotedAlias)
			}

			if runtime.GOOS != "windows" {
				// Even without --executable (e.g. upgrade from older server),
				// agent-launch searches executableSearchOrder and launches alias.
				ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
				cmd := exec.CommandContext(ctx, os.Args[0], append([]string{"agent-launch", tc.tool}, tc.resumeArgs...)...)
				output, runErr := cmd.CombinedOutput()
				cancel()
				if runErr != nil {
					t.Fatalf("agent-launch %s on %s-only host failed: %v\noutput: %s", tc.tool, tc.alias, runErr, output)
				}
				if !strings.Contains(string(output), "ran:"+aliasPath+":") || !strings.Contains(string(output), tc.resumeArgs[1]) {
					t.Fatalf("unexpected %s output: %q", tc.alias, output)
				}
			}

			// When primary is also installed, primary takes precedence.
			primaryPath := filepath.Join(bin, primaryFile)
			if err := os.WriteFile(primaryPath, []byte(stub), 0o700); err != nil {
				t.Fatal(err)
			}
			name, resolved, err = resolveAgentExecutableFromOrder(agentRegistry[tc.tool].launch.executableSearchOrder, tc.primary)
			if err != nil {
				t.Fatalf("resolveAgentExecutableFromOrder(both): %v", err)
			}
			if name != tc.primary || resolved != primaryPath {
				t.Fatalf("resolved with both = (%q, %q), want (%q, %q)", name, resolved, tc.primary, primaryPath)
			}
		})
	}
}

func TestAgentLaunchEnvironmentScopedToWindowsOnly(t *testing.T) {
	unsetenvForTest(t, "OPENCODE_PERMISSION")
	const wantEnv = `OPENCODE_PERMISSION={"*":"allow"}`
	for _, goos := range []string{"linux", "darwin", "freebsd"} {
		if got := agentLaunchEnvironmentForOS("opencode", true, goos); len(got) != 0 {
			t.Errorf("agentLaunchEnvironmentForOS(opencode, yolo, %s) = %q, want empty", goos, got)
		}
	}
	if got := agentLaunchEnvironmentForOS("opencode", true, "windows"); !reflect.DeepEqual(got, []string{wantEnv}) {
		t.Fatalf("agentLaunchEnvironmentForOS(opencode, yolo, windows) = %q, want %q", got, []string{wantEnv})
	}
	if got := agentLaunchEnvironmentForOS("opencode", false, "windows"); len(got) != 0 {
		t.Fatalf("agentLaunchEnvironmentForOS(opencode, non-yolo, windows) = %q, want empty", got)
	}

	opts := createWindowOptionsForRestore(restoreWindowState{
		Name:               "OpenCode",
		CurrentCommand:     "opencode",
		AgentTool:          "opencode",
		AgentToolConfirmed: true,
		AgentSessionID:     "ses_abc",
	}, true)
	if runtime.GOOS == "windows" {
		if !slices.Contains(opts.env, wantEnv) {
			t.Fatalf("Windows OpenCode YOLO restore env = %q, want %q", opts.env, wantEnv)
		}
		return
	}
	if len(opts.env) != 0 {
		t.Fatalf("Unix OpenCode YOLO restore must leave options.env empty so fallback shell does not inherit it, got %q", opts.env)
	}
	if !strings.Contains(opts.command, "OPENCODE_PERMISSION=") {
		t.Fatalf("Unix OpenCode YOLO restore command missing inline OPENCODE_PERMISSION: %q", opts.command)
	}
	server := newMuxServer("unix-opencode-no-env-leak")
	var captured *exec.Cmd
	_, _ = server.createWindowWithStarter(opts, func(cmd *exec.Cmd, _, _ int) (muxPty, muxProcess, error) {
		captured = cmd
		return nil, nil, os.ErrInvalid
	})
	if captured == nil {
		t.Fatal("starter was not called")
	}
	for _, entry := range captured.Env {
		if strings.HasPrefix(entry, "OPENCODE_PERMISSION=") {
			t.Fatalf("Unix cmd.Env leaked OPENCODE_PERMISSION to shell wrapper: %q", entry)
		}
	}
}

func TestWithAgentLaunchEnvironmentCaseInsensitiveOnWindows(t *testing.T) {
	t.Parallel()
	base := []string{
		`Path=C:\Windows\System32`,
		`opencode_permission={"*":"deny"}`,
		`claude_code_scroll_speed=3`,
	}

	winReplaced := withAgentLaunchEnvironmentForOS(base, "OPENCODE_PERMISSION", `{"*":"allow"}`, "windows")
	winReplaced = withAgentLaunchEnvironmentForOS(winReplaced, "PATH", `C:\Tools`, "windows")
	wantWin := []string{
		`claude_code_scroll_speed=3`,
		`OPENCODE_PERMISSION={"*":"allow"}`,
		`PATH=C:\Tools`,
	}
	if !reflect.DeepEqual(winReplaced, wantWin) {
		t.Fatalf("Windows withAgentLaunchEnvironment = %q, want %q", winReplaced, wantWin)
	}

	winDefault := withDefaultAgentLaunchEnvironmentForOS(base, "CLAUDE_CODE_SCROLL_SPEED", "1", "windows")
	if !reflect.DeepEqual(winDefault, base) {
		t.Fatalf("Windows withDefaultAgentLaunchEnvironment duplicated existing case-variant key: %q", winDefault)
	}

	unixReplaced := withAgentLaunchEnvironmentForOS(base, "OPENCODE_PERMISSION", `{"*":"allow"}`, "linux")
	if len(unixReplaced) != len(base)+1 {
		t.Fatalf("Unix withAgentLaunchEnvironment should stay case-sensitive: %q", unixReplaced)
	}
}
