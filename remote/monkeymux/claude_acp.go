package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
)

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
