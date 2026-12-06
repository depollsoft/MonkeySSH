//go:build windows

package main

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"strings"
	"testing"
)

func TestWindowsCmdRunCommandLine(t *testing.T) {
	t.Parallel()
	compactPS := `powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -Command "& ([scriptblock]::Create('Write-Output ok'))"`
	tests := []struct {
		name    string
		shell   string
		command string
		want    string
	}{
		{
			name:    "compact powershell command keeps double quotes unescaped",
			shell:   `C:\Windows\system32\cmd.exe`,
			command: compactPS,
			want:    `C:\Windows\system32\cmd.exe /s /c "` + compactPS + `"`,
		},
		{
			name:    "shell path with spaces is quoted",
			shell:   `C:\Custom Shell\cmd.exe`,
			command: `echo "a & b"`,
			want:    `"C:\Custom Shell\cmd.exe" /s /c "echo "a & b""`,
		},
		{
			name:    "trailing newlines are stripped before closing quote",
			shell:   "cmd.exe",
			command: "echo \"hello\"\r\n",
			want:    `cmd.exe /s /c "echo "hello""`,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := windowsCmdRunCommandLine(tc.shell, tc.command); got != tc.want {
				t.Fatalf("windowsCmdRunCommandLine(%q, %q) =\n  %q\nwant:\n  %q", tc.shell, tc.command, got, tc.want)
			}
		})
	}
}

func TestNewRunCommandPreservesDoubleQuotesThroughCmd(t *testing.T) {
	t.Setenv("ComSpec", "cmd.exe")

	// Build a gzipped PowerShell invocation identical to
	// buildCompactWindowsPowerShellCommand in Dart.
	var compressed bytes.Buffer
	gz := gzip.NewWriter(&compressed)
	if _, err := gz.Write([]byte("Write-Output '__monkeyssh_raw_cmd_ok__'\n")); err != nil {
		t.Fatalf("gzip write failed: %v", err)
	}
	if err := gz.Close(); err != nil {
		t.Fatalf("gzip close failed: %v", err)
	}
	payload := base64.StdEncoding.EncodeToString(compressed.Bytes())
	compactCommand := `powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -Command "& ([scriptblock]::Create([IO.StreamReader]::new([IO.Compression.GZipStream]::new([IO.MemoryStream]::new([Convert]::FromBase64String('` + payload + `')),[IO.Compression.CompressionMode]::Decompress)).ReadToEnd()))"`

	cmd := newRunCommand(compactCommand)
	output, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("newRunCommand failed: %v\noutput: %s", err, string(output))
	}
	if got := strings.TrimSpace(string(output)); got != "__monkeyssh_raw_cmd_ok__" {
		t.Fatalf("compact PowerShell output = %q, want %q", got, "__monkeyssh_raw_cmd_ok__")
	}

	echoCmd := newRunCommand(`echo "alpha & beta"`)
	echoOut, err := echoCmd.CombinedOutput()
	if err != nil {
		t.Fatalf("echo command failed: %v\noutput: %s", err, string(echoOut))
	}
	if got := strings.TrimSpace(string(echoOut)); got != `"alpha & beta"` {
		t.Fatalf("echo output = %q, want %q", got, `"alpha & beta"`)
	}
}
