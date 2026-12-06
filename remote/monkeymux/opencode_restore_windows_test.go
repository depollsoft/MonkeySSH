//go:build windows

package main

import (
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
)

func TestWindowsOpenCodeRestorePowerShellAndCmd(t *testing.T) {
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}

	shells := []struct {
		name  string
		shell string
		isCmd bool
	}{
		{name: "powershell", shell: "powershell.exe", isCmd: false},
		{name: "cmd", shell: "cmd.exe", isCmd: true},
	}

	for _, sh := range shells {
		t.Run(sh.name, func(t *testing.T) {
			t.Setenv("MONKEYMUX_SHELL", sh.shell)
			t.Setenv("ComSpec", "cmd.exe")
			invocation, ok := shellExecutableCommand(executable)
			if !ok {
				t.Fatalf("shellExecutableCommand(%q) failed", executable)
			}

			for _, yolo := range []bool{false, true} {
				for _, alias := range []string{"opencode", "opencode2"} {
					execFlag := ""
					if alias != "opencode" {
						quotedAlias, ok := shellArgument(alias)
						if !ok {
							t.Fatalf("shellArgument(%q) failed", alias)
						}
						execFlag = " --executable " + quotedAlias
					}
					yoloFlag := ""
					if yolo {
						yoloFlag = " --auto"
					}
					quotedSession, ok := shellArgument("ses_win123")
					if !ok {
						t.Fatal("shellArgument(ses_win123) failed")
					}

					wantResume := invocation + " agent-launch opencode" + execFlag + yoloFlag + " --session " + quotedSession
					wantFresh := invocation + " agent-launch opencode" + execFlag + yoloFlag
					wantCombined := shellOrElseJoin(wantResume, wantFresh)

					// 1. Resume with fresh fallback.
					resumeState := restoreWindowState{
						Name:               "OpenCode",
						CurrentCommand:     alias,
						AgentTool:          "opencode",
						AgentToolConfirmed: true,
						AgentSessionID:     "ses_win123",
					}
					resumeOpts := createWindowOptionsForRestore(resumeState, yolo)
					if resumeOpts.command != wantCombined {
						t.Fatalf("yolo=%v alias=%s resume command =\n  %q\nwant:\n  %q", yolo, alias, resumeOpts.command, wantCombined)
					}
					if strings.Contains(resumeOpts.command, "OPENCODE_PERMISSION=") {
						t.Fatalf("Windows resume command must not embed POSIX env prefix: %q", resumeOpts.command)
					}
					if sh.isCmd && strings.Contains(resumeOpts.command, "'") {
						t.Fatalf("cmd.exe resume command contains literal single quotes: %q", resumeOpts.command)
					}
					if got := monkeyMuxAgentLaunchCommand(resumeOpts.command); got != resumeOpts.command {
						t.Fatalf("resume command not idempotent under rewrite: %q -> %q", resumeOpts.command, got)
					}
					if got := agentLaunchToolFromCommand(wantResume); got != "opencode" {
						t.Fatalf("agentLaunchToolFromCommand(%q) = %q, want opencode", wantResume, got)
					}

					// 2. Standalone fresh launch (no session ID), then rewritten as createWindowWithStarter does.
					freshState := restoreWindowState{
						Name:               "OpenCode",
						CurrentCommand:     alias,
						AgentTool:          "opencode",
						AgentToolConfirmed: true,
					}
					freshOpts := createWindowOptionsForRestore(freshState, yolo)
					if strings.Contains(freshOpts.command, "OPENCODE_PERMISSION=") {
						t.Fatalf("Windows fresh command must not embed POSIX env prefix: %q", freshOpts.command)
					}
					if rewritten := monkeyMuxAgentLaunchCommand(freshOpts.command); rewritten != wantFresh {
						t.Fatalf("yolo=%v alias=%s fresh rewritten =\n  %q\nwant:\n  %q", yolo, alias, rewritten, wantFresh)
					}
					if sh.isCmd && strings.Contains(monkeyMuxAgentLaunchCommand(freshOpts.command), "'") {
						t.Fatalf("cmd.exe fresh command contains literal single quotes: %q", monkeyMuxAgentLaunchCommand(freshOpts.command))
					}

					// 3. Structured YOLO environment propagation.
					wantEnvEntry := `OPENCODE_PERMISSION={"*":"allow"}`
					for label, opts := range map[string]createWindowOptions{"resume": resumeOpts, "fresh": freshOpts} {
						hasEnv := slices.Contains(opts.env, wantEnvEntry)
						if hasEnv != yolo {
							t.Fatalf("%s yolo=%v alias=%s env = %q, want OPENCODE_PERMISSION=%v", label, yolo, alias, opts.env, yolo)
						}
					}

					// 4. Verify createWindowWithStarter passes structured env onto cmd.Env.
					var capturedCmd *exec.Cmd
					server := newMuxServer("win-opencode-env")
					_, _ = server.createWindowWithStarter(resumeOpts, func(cmd *exec.Cmd, _, _ int) (muxPty, muxProcess, error) {
						capturedCmd = cmd
						return nil, nil, os.ErrInvalid
					})
					if capturedCmd == nil {
						t.Fatal("starter was not invoked")
					}
					hasCmdEnv := slices.Contains(capturedCmd.Env, wantEnvEntry)
					if hasCmdEnv != yolo {
						t.Fatalf("cmd.Env yolo=%v alias=%s has OPENCODE_PERMISSION=%v, want %v", yolo, alias, hasCmdEnv, yolo)
					}
				}
			}
		})
	}
}
