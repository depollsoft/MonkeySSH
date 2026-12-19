//go:build !windows

package main

import (
	"io"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"testing"
)

type claudeTestProviderProcess struct {
	claudeLaunch claudeAcpLaunch
	stdout       io.Reader
	stop         func()
}

func launchClaudeTestProvider(providerID, command, cwd string) (*claudeTestProviderProcess, error) {
	cmd := newAcpProviderCommand(command)
	cmd.Dir = cwd
	cmd.Env = slices.Clone(os.Environ())
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	claudeLaunch := prepareClaudeAcpLaunch(cmd, providerID)
	if err := cmd.Start(); err != nil {
		claudeLaunch.close()
		return nil, err
	}
	var once sync.Once
	return &claudeTestProviderProcess{
		claudeLaunch: claudeLaunch,
		stdout:       stdout,
		stop: func() {
			once.Do(func() {
				_ = cmd.Wait()
				claudeLaunch.close()
			})
		},
	}, nil
}

func TestNativeClaudeUsesCompatibleHostCLI(t *testing.T) {
	t.Setenv("MONKEYMUX_TEST_CLI", "1")
	const key = "CLAUDE_CODE_EXECUTABLE"
	const provider = "builtin:claude-agent-acp"
	for _, tc := range []struct {
		name, provider, version string
		override                string
		want                    string
	}{
		{"host", provider, "2.1.351", "unset", "host"},
		{"minimum", provider, "2.1.327", "unset", "host"},
		{"old", provider, "2.1.326", "unset", "unset"},
		{"unknown", provider, "invalid", "unset", "unset"},
		{"missing", provider, "", "unset", "unset"},
		{"override", provider, "2.1.351", "/user/chosen", "/user/chosen"},
		{"empty", provider, "2.1.351", "", ""},
		{"other", "builtin:copilot-cli", "2.1.351", "unset", "unset"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			bin := t.TempDir()
			t.Setenv("PATH", bin)
			cli := filepath.Join(bin, "claude")
			if tc.version != "" {
				if err := os.WriteFile(cli, []byte("#!/bin/sh\n[ \"$1\" = --version ] || exit 1\necho '"+tc.version+" (Claude Code)'\n"), 0o755); err != nil {
					t.Fatal(err)
				}
			}
			if tc.name == "unknown" {
				if err := os.WriteFile(filepath.Join(bin, "package.json"), []byte(`{"name":"@anthropic-ai/claude-code","version":"2.1.351"}`), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			want := tc.want
			if want == "host" {
				want = cli
			}
			// Use a real provider subprocess to see the environment set before the adapter launches.
			t.Setenv("SHELL", "/bin/sh")
			t.Setenv("CLAUDE_CONFIG_DIR", bin)
			t.Setenv(key, "")
			if err := os.Unsetenv(key); err != nil {
				t.Fatal(err)
			}
			if tc.override != "unset" {
				t.Setenv(key, tc.override)
			}
			process, err := launchClaudeTestProvider(tc.provider, claudePosixPreamble+`printf %s "${CLAUDE_CODE_EXECUTABLE-unset}"`, bin)
			if err != nil {
				t.Fatal(err)
			}
			defer process.stop()
			got, err := io.ReadAll(process.stdout)
			if err != nil || string(got) != want {
				t.Fatalf("Claude executable = %q (%v), want %q", got, err, want)
			}
		})
	}
}

// A bridge can start before the provider's login profile has selected its
// Claude account. The resolved profile, including launch overrides, owns the
// Chrome opt-in. Each launch gets a separate marker and cleans it up.
func TestClaudeChromeLaunchEnvironment(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")
	t.Setenv("MONKEYMUX_TEST_CLI", "1")
	t.Setenv("CLAUDE_CODE_EXECUTABLE", "explicit")
	enabled := filepath.Join(home, "enabled profile")
	if err := os.Mkdir(enabled, 0o700); err != nil {
		t.Fatal(err)
	}
	writeClaudeConfig(t, enabled, `{"claudeInChromeDefaultEnabled":true}`)
	writeClaudeConfig(t, home, `{"claudeInChromeDefaultEnabled":false}`)
	t.Setenv("CLAUDE_CONFIG_DIR", home)
	if err := os.WriteFile(filepath.Join(home, ".profile"), []byte("export CLAUDE_CONFIG_DIR="+shellQuote(enabled)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	spec := orchestratorBuiltinAcpSpecs["claude"]
	for _, tc := range []struct {
		name string
		env  map[string]string
		want bool
	}{
		{"from shell profile", nil, true},
		{"explicit override", map[string]string{"CLAUDE_CONFIG_DIR": home}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			command, err := spec.shellCommandForOS("linux", []string{"/bin/sh", "-c", `printf %s "${CLAUDE_CODE_EXECUTABLE}/${MONKEYMUX_CLAUDE_DIR-unset}/${MONKEYMUX_CLAUDE_PROBE-unset}"`}, tc.env)
			if err != nil {
				t.Fatal(err)
			}
			process, err := launchClaudeTestProvider(spec.providerID, command, home)
			if err != nil {
				t.Fatal(err)
			}
			defer process.stop()
			out, err := io.ReadAll(process.stdout)
			if err != nil || string(out) != "explicit/unset/unset" {
				t.Fatalf("unexpected provider output: %q, %v", out, err)
			}
			if got := process.claudeLaunch.chromeEnabled(); got != tc.want {
				t.Fatalf("Chrome enabled = %t, want %t", got, tc.want)
			}
			process.stop()
			if _, err := os.Stat(string(process.claudeLaunch)); !os.IsNotExist(err) {
				t.Fatalf("probe directory not removed: %v", err)
			}
		})
	}
}
