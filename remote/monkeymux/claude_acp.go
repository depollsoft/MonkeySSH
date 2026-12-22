package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

// The provider shell can change PATH, HOME and CLAUDE_CONFIG_DIR after the
// bridge starts. Run our probe there, just before the adapter. The presence
// of an empty directory carries the opt-in back to this launch alone. No
// profile data goes into the ACP stream or on disk.
type claudeAcpLaunch string

func prepareClaudeAcpLaunch(cmd *exec.Cmd, providerID string) claudeAcpLaunch {
	if nativeAgentToolForProvider(providerID) != "claude" {
		return ""
	}
	exe, err := helperExecutable()
	if err != nil {
		return ""
	}
	dir, err := os.MkdirTemp("", "monkeymux-claude-*")
	if err != nil {
		return ""
	}
	cmd.Env = withAgentLaunchEnvironment(cmd.Env, "MONKEYMUX_CLAUDE_DIR", dir)
	cmd.Env = withAgentLaunchEnvironment(cmd.Env, "MONKEYMUX_CLAUDE_PROBE", exe)
	return claudeAcpLaunch(dir)
}

func (l claudeAcpLaunch) chromeEnabled() bool {
	if l == "" {
		return false
	}
	info, err := os.Stat(filepath.Join(string(l), "chrome"))
	return err == nil && info.IsDir()
}

func (l claudeAcpLaunch) close() {
	if l != "" {
		_ = os.Remove(filepath.Join(string(l), "chrome"))
		_ = os.Remove(string(l))
	}
}

func claudeAcpProbe() {
	dir := os.Getenv("MONKEYMUX_CLAUDE_DIR")
	if !filepath.IsAbs(dir) {
		return
	}
	if claudeChromeDefaultEnabled() {
		_ = os.Mkdir(filepath.Join(dir, "chrome"), 0o700)
	}
	if _, set := os.LookupEnv("CLAUDE_CODE_EXECUTABLE"); set {
		return
	}
	path := compatibleClaudeCLI()
	// Windows PowerShell decodes native output using the console code page.
	if runtime.GOOS == "windows" {
		path = base64.StdEncoding.EncodeToString([]byte(path))
	}
	fmt.Print(path)
}

// claude-agent-acp needs at least 2.1.327 to send settings and MCP servers
// over stdin. Leave it to use the bundled CLI on older or adapter-only hosts.
func compatibleClaudeCLI() string {
	path, err := exec.LookPath("claude")
	if err != nil || !filepath.IsAbs(path) || strings.ContainsAny(path, "\r\n") {
		return ""
	}
	if runtime.GOOS == "windows" {
		if path = windowsClaudeExecutable(path); path == "" {
			return ""
		}
	}
	// A failed npm postinstall can leave an executable placeholder next
	// to a current package.json. Verify unversioned launchers directly.
	// EvalSymlinks fails through a Windows junction, which fnm puts in front
	// of every Node install; a broken link still fails the --version run.
	version := ""
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		version = extractAgentVersionFromPath("claude", resolved)
	}
	if version == "" {
		version, _ = runAgentVersionProbeCommand("claude", path, "")
	}
	if !anyVersionAtLeast(version, "2.1.327") {
		return ""
	}
	return path
}

// windowsClaudeExecutable returns the claude.exe that the adapter can spawn
// for path, the `claude` found on PATH. Node can't spawn a batch file, and an
// npm install puts only npm's claude.cmd shim on PATH. The shim runs the
// package's bin\claude.exe from a fixed place: node_modules\ beside a global
// shim, or ..\ from a project's node_modules\.bin\. claude-agent-acp follows
// the shim the same way. Another batch file may set up the environment or
// choose a different CLI, so it gives "".
func windowsClaudeExecutable(path string) string {
	if strings.EqualFold(filepath.Ext(path), ".exe") {
		return path
	}
	if !strings.EqualFold(filepath.Base(path), "claude.cmd") {
		return ""
	}
	for _, modules := range []string{"node_modules", ".."} {
		exe := filepath.Join(filepath.Dir(path), modules, "@anthropic-ai", "claude-code", "bin", "claude.exe")
		if info, err := os.Stat(exe); err == nil && info.Mode().IsRegular() {
			return exe
		}
	}
	return ""
}

// The Claude SDK runs in print mode, where the interactive /chrome default
// alone doesn't start the browser tools. Only carry over a saved opt-in.
// Only the flag reaches the adapter. The config stays on the host.
func claudeChromeDefaultEnabled() bool {
	dir := os.Getenv("CLAUDE_CONFIG_DIR")
	settingsDir := dir
	if dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return false
		}
		dir, settingsDir = home, filepath.Join(home, ".claude")
	}
	if !filepath.IsAbs(dir) {
		return false
	}
	// Older installations keep the global config inside the settings directory.
	path := filepath.Join(settingsDir, ".config.json")
	info, err := os.Stat(path)
	if os.IsNotExist(err) {
		path = filepath.Join(dir, ".claude.json")
		info, err = os.Stat(path)
	}
	const maxBytes = 16 << 20
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxBytes {
		return false
	}
	file, err := os.Open(path)
	if err != nil {
		return false
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, maxBytes+1))
	if err != nil || len(data) > maxBytes {
		return false
	}
	var config struct {
		Enabled bool `json:"claudeInChromeDefaultEnabled"`
	}
	return json.Unmarshal(data, &config) == nil && config.Enabled
}

// claude-agent-acp forwards options.extraArgs to the SDK on new, load,
// resume and fork. A null argument is a valueless CLI flag (--chrome).
func addClaudeChromeOption(params map[string]json.RawMessage) bool {
	meta := map[string]any{}
	if raw, ok := params["_meta"]; ok {
		decoder := json.NewDecoder(bytes.NewReader(raw))
		decoder.UseNumber()
		if decoder.Decode(&meta) != nil || meta == nil {
			return false
		}
	}
	args := meta
	for _, key := range []string{"claudeCode", "options", "extraArgs"} {
		if _, ok := args[key]; !ok {
			args[key] = map[string]any{}
		}
		child, ok := args[key].(map[string]any)
		if !ok {
			return false
		}
		args = child
	}
	if _, ok := args["no-chrome"]; ok {
		return false
	}
	if _, ok := args["chrome"]; ok {
		return false
	}
	args["chrome"] = nil
	encoded, err := json.Marshal(meta)
	if err != nil {
		return false
	}
	params["_meta"] = encoded
	return true
}

func withClaudeChrome(raw json.RawMessage) json.RawMessage {
	var msg, params map[string]json.RawMessage
	if json.Unmarshal(raw, &msg) != nil || json.Unmarshal(msg["params"], &params) != nil || params == nil {
		return raw
	}
	if !addClaudeChromeOption(params) {
		return raw
	}
	var err error
	msg["params"], err = json.Marshal(params)
	if err != nil {
		return raw
	}
	updated, err := json.Marshal(msg)
	if err != nil || len(updated) > acpMaxFrameBytes {
		return raw
	}
	return updated
}
