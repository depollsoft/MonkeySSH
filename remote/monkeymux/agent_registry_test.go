package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestAgentRegistryKeysAreDistinct(t *testing.T) {
	t.Parallel()
	if len(agentTools) != len(agentRegistry) {
		t.Fatalf("agentTools lists %d tools, registry has %d", len(agentTools), len(agentRegistry))
	}
	commandNames, providerIDs, titles := map[string]string{}, map[string]string{}, map[string]string{}
	for _, tool := range agentTools {
		descriptor, ok := agentRegistry[tool]
		if !ok || len(descriptor.identity.commandNames) == 0 {
			t.Fatalf("%s has no registry entry with command names", tool)
		}
		for _, name := range descriptor.identity.commandNames {
			if owner, dup := commandNames[name]; dup {
				t.Errorf("command name %q claimed by %s and %s", name, owner, tool)
			}
			commandNames[name] = tool
		}
		for _, id := range descriptor.identity.acpProviderIDs {
			if owner, dup := providerIDs[id]; dup {
				t.Errorf("provider %q claimed by %s and %s", id, owner, tool)
			}
			providerIDs[id] = tool
		}
		for _, title := range append(append([]string(nil), descriptor.identity.titles...), descriptor.identity.titlePrefixes...) {
			if owner, dup := titles[title]; dup {
				t.Errorf("title %q claimed by %s and %s", title, owner, tool)
			}
			titles[title] = tool
		}
	}
	for tool, descriptor := range agentRegistry {
		if descriptor.hooks != nil && descriptor.hooks.hookIdentity != nil && !descriptor.launch.wrappedLaunch {
			t.Errorf("%s has an identity hook but is not launched through agent-launch", tool)
		}
	}
}

func TestAgentRegistryMatchesSharedContract(t *testing.T) {
	t.Parallel()
	path := filepath.Join("..", "..", "docs", "agent-contract.json")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	var contract struct {
		SchemaVersion       int               `json:"schemaVersion"`
		SteeringMinVersions map[string]string `json:"steeringMinVersions"`
		PiUsageProviders    map[string]string `json:"piUsageProviders"`
		Agents              []struct {
			WireID        string   `json:"wireId"`
			AcpProviderID string   `json:"acpProviderId"`
			AcpArguments  []string `json:"acpArguments"`
			AcpYoloFlag   string   `json:"acpYoloFlag"`
			CommandNames  []string `json:"commandNames"`
			TitleAliases  []string `json:"titleAliases"`
		} `json:"agents"`
	}
	if err := json.Unmarshal(raw, &contract); err != nil {
		t.Fatalf("parse %s: %v", path, err)
	}
	if contract.SchemaVersion != 1 {
		t.Fatalf("schemaVersion = %d, want 1", contract.SchemaVersion)
	}
	if !maps.Equal(acpSteeringMinVersions, contract.SteeringMinVersions) {
		t.Fatalf("acpSteeringMinVersions = %v, contract has %v", acpSteeringMinVersions, contract.SteeringMinVersions)
	}
	contractPiProviders := make(map[string]bool, len(contract.PiUsageProviders))
	for provider := range contract.PiUsageProviders {
		contractPiProviders[provider] = true
	}
	if !maps.Equal(piAllowedUsageProviders, contractPiProviders) {
		t.Fatalf("piAllowedUsageProviders = %v, contract has %v", piAllowedUsageProviders, contractPiProviders)
	}

	contractTools := make([]string, 0, len(contract.Agents))
	for _, agent := range contract.Agents {
		contractTools = append(contractTools, agent.WireID)
		descriptor, ok := agentRegistry[agent.WireID]
		if !ok {
			t.Errorf("contract agent %q is missing from agentRegistry", agent.WireID)
			continue
		}
		if !slices.Contains(descriptor.identity.acpProviderIDs, agent.AcpProviderID) {
			t.Errorf("%s acpProviderIDs = %v, missing contract provider %q", agent.WireID, descriptor.identity.acpProviderIDs, agent.AcpProviderID)
		}
		if got := nativeAgentToolForProvider(agent.AcpProviderID); got != agent.WireID {
			t.Errorf("nativeAgentToolForProvider(%q) = %q, want %q", agent.AcpProviderID, got, agent.WireID)
		}
		spec := orchestratorBuiltinAcpSpecs[agent.WireID]
		if spec.providerID != agent.AcpProviderID || !slices.Equal(spec.args, agent.AcpArguments) {
			t.Errorf("%s native provider = %q %v, want %q %v", agent.WireID, spec.providerID, spec.args, agent.AcpProviderID, agent.AcpArguments)
		}
		if spec.yoloFlag != agent.AcpYoloFlag {
			t.Errorf("%s native YOLO flag = %q, want %q", agent.WireID, spec.yoloFlag, agent.AcpYoloFlag)
		}
		for _, command := range agent.CommandNames {
			if !slices.Contains(descriptor.identity.commandNames, command) {
				t.Errorf("%s commandNames = %v, missing contract command %q", agent.WireID, descriptor.identity.commandNames, command)
			}
			if got := agentToolFromCommandName(command); got != agent.WireID {
				t.Errorf("agentToolFromCommandName(%q) = %q, want %q", command, got, agent.WireID)
			}
			if descriptor.launch.executable != "" && !slices.Contains(descriptor.launch.executableSearchOrder, command) {
				t.Errorf("%s executableSearchOrder = %v, missing contract command %q", agent.WireID, descriptor.launch.executableSearchOrder, command)
			}
		}
		for _, alias := range agent.TitleAliases {
			if !slices.Contains(descriptor.identity.titles, alias) {
				t.Errorf("%s titles = %v, missing contract title alias %q", agent.WireID, descriptor.identity.titles, alias)
			}
			if got := agentToolFromTerminalTitle(alias); got != agent.WireID {
				t.Errorf("agentToolFromTerminalTitle(%q) = %q, want %q", alias, got, agent.WireID)
			}
			if !agentPushTitleSuppressed(agent.WireID, alias) {
				t.Errorf("push title alias %q not suppressed for %s", alias, agent.WireID)
			}
		}
	}
	gotTools := slices.Clone(agentTools)
	slices.Sort(gotTools)
	slices.Sort(contractTools)
	if !reflect.DeepEqual(gotTools, contractTools) {
		t.Fatalf("agentTools = %v, contract agents = %v", gotTools, contractTools)
	}
	if got := agentRegistry["opencode"].launch.executableSearchOrder; len(got) == 0 || got[0] != "opencode2" {
		t.Fatalf("opencode executableSearchOrder = %v, want opencode2 first", got)
	}
	if got := agentRegistry["copilot"].launch.executableSearchOrder; !reflect.DeepEqual(got, []string{"copilot", "github-copilot"}) {
		t.Fatalf("copilot executableSearchOrder = %v, want [copilot github-copilot]", got)
	}
}

func TestGrokAndResumeArgumentRecognition(t *testing.T) {
	t.Parallel()
	for _, binary := range []string{
		"grok",
		"agent-host",
		"agent-host-2.0.13-macos-aarch64",
		"agent-host-2.0.",
		"/home/dev/.grok/bin/cursor-agent",
		"/home/dev/.grok/bin/agent",
		`C:\Users\dev\.grok\bin\cursor-agent.exe`,
	} {
		if got := agentToolFromCommandName(binary); got != "grok" {
			t.Fatalf("agentToolFromCommandName(%q) = %q, want grok", binary, got)
		}
	}
	if got := agentToolFromProcessArgsSubstring("/users/dev/.grok/downloads/agent-host-2.0.13-macos-aarch64"); got != "grok" {
		t.Fatalf("agentToolFromProcessArgsSubstring(agent-host) = %q, want grok", got)
	}
	for _, tc := range []struct {
		name string
		comm string
		args string
		want string
	}{
		{
			name: "agent-host comm with grok cursor-agent alias path",
			comm: "agent-host",
			args: "/home/dev/.grok/bin/cursor-agent --force",
			want: "grok",
		},
		{
			name: "truncated agent-host comm with bare cursor-agent args",
			comm: "agent-host-2.0.",
			args: "cursor-agent --force",
			want: "grok",
		},
		{
			name: "cursor-agent comm with grok bin cursor-agent path",
			comm: "cursor-agent",
			args: "/home/dev/.grok/bin/cursor-agent --force",
			want: "grok",
		},
		{
			name: "full grok alias path in comm and args",
			comm: "/Users/dev/.grok/bin/cursor-agent",
			args: "/Users/dev/.grok/bin/cursor-agent --force",
			want: "grok",
		},
		{
			name: "agent-host comm with grok agent alias path",
			comm: "agent-host",
			args: "/home/dev/.grok/bin/agent --force",
			want: "grok",
		},
		{
			name: "agent comm with grok bin agent path",
			comm: "agent",
			args: "/home/dev/.grok/bin/agent --force",
			want: "grok",
		},
		{
			name: "genuine legacy cursor-agent stays cursor-agent",
			comm: "cursor-agent",
			args: "/usr/local/bin/cursor-agent --force",
			want: "cursor-agent",
		},
		{
			name: "genuine legacy cursor-agent versioned agent stays cursor-agent",
			comm: "agent",
			args: "/Users/demo/.local/share/cursor-agent/versions/2026.04.01/agent --resume abc",
			want: "cursor-agent",
		},
	} {
		if got := commandNameFromProcessFields(tc.comm, tc.args); got != tc.want {
			t.Errorf("%s: commandNameFromProcessFields(%q, %q) = %q, want %q", tc.name, tc.comm, tc.args, got, tc.want)
		}
	}
	for _, cmd := range []string{
		"/home/dev/.grok/bin/cursor-agent --force",
		"cd /repo && /home/dev/.grok/bin/cursor-agent --force",
		"'/Users/my user/.grok/bin/cursor-agent' --force",
		"/home/dev/.grok/bin/agent --force",
	} {
		if got := agentToolFromCommandText(cmd); got != "grok" {
			t.Errorf("agentToolFromCommandText(%q) = %q, want grok", cmd, got)
		}
		if got := monkeyMuxAgentLaunchCommand(cmd); got != cmd {
			t.Errorf("monkeyMuxAgentLaunchCommand(%q) = %q, want unchanged", cmd, got)
		}
	}
	if got := agentToolFromCommandName("echo /home/dev/.grok/bin/cursor-agent"); got != "" {
		t.Errorf("agentToolFromCommandName(echo grok path) = %q, want empty", got)
	}
	if !commandLineRunsAgent([]string{"/home/dev/.grok/bin/cursor-agent", "--force"}, "grok") {
		t.Errorf("commandLineRunsAgent(grok cursor-agent alias, grok) = false, want true")
	}
	if commandLineRunsAgent([]string{"/home/dev/.grok/bin/cursor-agent", "--force"}, "cursor-agent") {
		t.Errorf("commandLineRunsAgent(grok cursor-agent alias, cursor-agent) = true, want false")
	}
	for _, title := range []string{"grok", "Grok Build", "Grok Build - refactor"} {
		if got := agentToolFromTerminalTitle(title); got != "grok" {
			t.Fatalf("agentToolFromTerminalTitle(%q) = %q, want grok", title, got)
		}
	}
	if agentToolRelaunchable("grok") {
		t.Fatal("grok should restore via recorded command/launchCommand rather than a fixed launcher")
	}

	cases := []struct {
		tool string
		args string
		want string
	}{
		{"grok", "grok --resume abc-123", "abc-123"},
		{"grok", "grok --load=session-9", "session-9"},
		{"grok", "grok -r sess42", "sess42"},
		{"grok", "grok --resume --yolo", ""},
		{"grok", "grok --resume --yolo --load sess99", "sess99"},
		{"pi", "pi --session-id sess_pi_1", "sess_pi_1"},
		{"hermes", "hermes -r hermes-7", "hermes-7"},
		{"hermes", "hermes --resume=hermes-8", "hermes-8"},
		{"hermes", "hermes --resume --continue", ""},
		{"openclaw", "openclaw tui --session oc-1", "oc-1"},
		{"muse", "muse resume --last", ""},
	}
	for _, tc := range cases {
		if got := agentSessionIDFromArgs(tc.tool, tc.args); got != tc.want {
			t.Errorf("agentSessionIDFromArgs(%q, %q) = %q, want %q", tc.tool, tc.args, got, tc.want)
		}
	}
}

func TestNativeAcpWindowResolvesCanonicalAgentTool(t *testing.T) {
	t.Parallel()
	cases := []struct {
		providerID string
		name       string
		want       string
	}{
		{"builtin:cursor-agent-acp", "Cursor Agent", "cursor-agent"},
		{"builtin:grok-build", "Grok Build", "grok"},
		{"builtin:claude-agent-acp", "Claude Agent", "claude"},
		{"builtin:muse-code", "Muse Code", "muse"},
		{"builtin:hermes-acp", "Hermes", "hermes"},
		{"builtin:openclaw-acp", "OpenClaw", "openclaw"},
		{"custom:my-agent", "My Agent", ""},
		{"custom:my-agent", "Codex", ""},
	}
	for _, tc := range cases {
		opts := createWindowOptions{
			name:                tc.name,
			nativeAcpBridgeID:   "0123456789abcdef0123456789abcdef",
			nativeAcpProviderID: tc.providerID,
		}
		tool, confirmed := newWindowAgentTool(opts, tc.name)
		if tool != tc.want || confirmed != (tc.want != "") {
			t.Errorf("newWindowAgentTool(%q, %q) = (%q, %v), want (%q, %v)", tc.providerID, tc.name, tool, confirmed, tc.want, tc.want != "")
		}

		// Even a window created directly without agentTool pre-populated resolves
		// strictly from nativeAcpProviderID in snapshots, push views, and restore
		// options, and non-builtin providers never misclassify from title/name or
		// stale agentTool metadata.
		window := &muxWindow{
			id:                  "@1",
			name:                tc.name,
			paneTitle:           tc.name,
			agentTool:           "claude",
			command:             "monkeymux acp wait 0123456789abcdef0123456789abcdef",
			nativeAcpBridgeID:   "0123456789abcdef0123456789abcdef",
			nativeAcpProviderID: tc.providerID,
		}
		server := &muxServer{session: "test", windows: []*muxWindow{window}}
		snap := server.snapshotLocked(window)
		if snap.AgentTool != tc.want || snap.AgentToolConfirmed != (tc.want != "") {
			t.Errorf("snapshotLocked(%q, %q) = (%q, %v), want (%q, %v)", tc.providerID, tc.name, snap.AgentTool, snap.AgentToolConfirmed, tc.want, tc.want != "")
		}
		view := server.pushView(nil)
		if got := view.agents[window.id]; got != tc.want {
			t.Errorf("pushView(%q, %q) agent = %q, want %q", tc.providerID, tc.name, got, tc.want)
		}
		restored := createWindowOptionsForRestore(restoreWindowState{
			Name:                tc.name,
			PaneTitle:           tc.name,
			AgentTool:           "claude",
			NativeAcpBridgeID:   "0123456789abcdef0123456789abcdef",
			NativeAcpProviderID: tc.providerID,
		}, false)
		if restored.agentTool != tc.want || restored.agentToolConfirmed != (tc.want != "") {
			t.Errorf("createWindowOptionsForRestore(%q, %q) = (%q, %v), want (%q, %v)", tc.providerID, tc.name, restored.agentTool, restored.agentToolConfirmed, tc.want, tc.want != "")
		}
	}
}

func TestNativeAcpWindowsSkipCliSessionBindingAndDoNotBlockSiblings(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	cwd := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	const bridgeID = "0123456789abcdef0123456789abcdef"
	server := &muxServer{session: "test"}

	// 1. prepareAgentSessionWatch must skip native ACP windows.
	watch, done := server.prepareAgentSessionWatch("cursor-agent", cwd, createWindowOptions{
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: cursorAgentAcpProviderID,
	})
	done()
	if watch != nil || server.agentSessionBindings.pending != 0 {
		t.Fatalf("native ACP window created watch=%v pending=%d, want nil/0", watch, server.agentSessionBindings.pending)
	}

	// 2. refreshAgentSessionBinding must not probe processTableForMetadata for native ACP windows.
	nativeWin := &muxWindow{
		id:                  "@1",
		cwd:                 cwd,
		name:                "Cursor Agent",
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: cursorAgentAcpProviderID,
	}
	cliWin := &muxWindow{
		id:        "@2",
		cwd:       cwd,
		name:      "cursor-agent",
		agentTool: "cursor-agent",
	}
	server.windows = []*muxWindow{nativeWin, cliWin}

	probed := false
	previousTable := processTableForMetadata
	processTableForMetadata = func() map[int]processInfo {
		probed = true
		return map[int]processInfo{}
	}
	t.Cleanup(func() { processTableForMetadata = previousTable })
	server.refreshAgentSessionBinding(nativeWin.id)
	if probed {
		t.Fatal("refreshAgentSessionBinding probed process table for native ACP window")
	}

	// 3. An open native ACP window in the same cwd must not block CLI creation-time
	// fallback or Cursor periodic fallback for a sibling CLI window.
	started := time.Now().Add(-time.Second)
	cliWatch := newAgentSessionWatch("cursor-agent", cwd, started, map[string]bool{})
	cliWin.agentSessionWatch = cliWatch
	const cliSessionID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
	server.mu.Lock()
	server.bindAgentSessionCandidatesLocked(cliWin, cliWatch, []agentSessionCandidate{
		{id: cliSessionID, cwd: normalizedMetadataPath(cwd), created: time.Now()},
	}, "", decodedOpenPathEvidence{}, time.Now())
	server.mu.Unlock()
	if cliWin.agentSessionID != cliSessionID || !cliWin.agentSessionIdentityExact {
		t.Fatalf("native ACP sibling blocked CLI creation-time fallback: id=%q exact=%v", cliWin.agentSessionID, cliWin.agentSessionIdentityExact)
	}

	cliFallbackWin := &muxWindow{
		id:        "@3",
		cwd:       cwd,
		name:      "cursor-agent",
		agentTool: "cursor-agent",
	}
	server.windows = []*muxWindow{nativeWin, cliFallbackWin}
	server.mu.Lock()
	allowed := server.allowAgentSessionFallbackLocked(cliFallbackWin, "cursor-agent", cliSessionID)
	server.mu.Unlock()
	if !allowed {
		t.Fatal("native ACP sibling blocked allowAgentSessionFallbackLocked for CLI window")
	}

	// 4. refreshProcessMetadata must not run periodicFallback (Cursor chat binding)
	// on a native ACP window even when a recent chat exists in the same cwd.
	chatDir := filepath.Join(home, ".cursor", "chats", "hash1", cliSessionID)
	if err := os.MkdirAll(chatDir, 0o700); err != nil {
		t.Fatal(err)
	}
	meta, _ := json.Marshal(map[string]any{
		"cwd":         cwd,
		"createdAtMs": time.Now().UnixMilli(),
		"updatedAtMs": time.Now().UnixMilli(),
		"isSubagent":  false,
	})
	if err := os.WriteFile(filepath.Join(chatDir, "meta.json"), meta, 0o600); err != nil {
		t.Fatal(err)
	}
	previousStarted := processStartedAtForMetadata
	processStartedAtForMetadata = func(int) time.Time { return time.Now().Add(-5 * time.Second) }
	t.Cleanup(func() { processStartedAtForMetadata = previousStarted })
	nativeWin.pty = &recordingPty{}
	nativeWin.foregroundPid = 400
	nativeWin.foregroundCommand = "monkeymux"
	nativeWin.foregroundCommandPid = 400
	nativeWin.lastForegroundCommandRefresh = time.Now()
	server.windows = []*muxWindow{nativeWin}
	server.refreshProcessMetadata(nativeWin.id)
	if nativeWin.agentSessionID != "" {
		t.Fatalf("refreshProcessMetadata bound CLI session %q onto native ACP window", nativeWin.agentSessionID)
	}

	// 5. agentSessionIDTakenLocked skips native ACP windows even if CLI fields
	// were populated, because native chats own their sessions via the bridge.
	nativeWithID := &muxWindow{
		id:                        "@4",
		cwd:                       cwd,
		name:                      "Cursor Agent",
		agentTool:                 "cursor-agent",
		agentToolConfirmed:        true,
		agentSessionID:            cliSessionID,
		agentSessionAssigned:      true,
		agentSessionIdentityExact: true,
		nativeAcpBridgeID:         bridgeID,
		nativeAcpProviderID:       cursorAgentAcpProviderID,
	}
	cliCheckWin := &muxWindow{
		id:                 "@5",
		cwd:                cwd,
		name:               "cursor-agent",
		agentTool:          "cursor-agent",
		agentToolConfirmed: true,
	}
	server.windows = []*muxWindow{nativeWithID, cliCheckWin}
	server.mu.Lock()
	taken := server.agentSessionIDTakenLocked("cursor-agent", cliSessionID, cliCheckWin)
	server.mu.Unlock()
	if taken {
		t.Fatal("agentSessionIDTakenLocked was blocked by native ACP window")
	}
}

func TestRestoreShellGuardConfirmsLiveAgentsAndRejectsExitedStaleTitles(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	cwd := filepath.Join(t.TempDir(), "project")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	const claudeID = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
	projectDir := filepath.Join(home, ".claude", "projects", claudeEncodedProjectDirName(normalizedMetadataPath(cwd)))
	if err := os.MkdirAll(projectDir, 0o700); err != nil {
		t.Fatal(err)
	}
	transcript := filepath.Join(projectDir, claudeID+".jsonl")
	if err := os.WriteFile(transcript, []byte(`{"cwd":"`+cwd+`"}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	started := time.Now().Add(-2 * time.Second)
	previousTable := processTableForMetadata
	previousStarted := processStartedAtForMetadata
	previousOpenFiles := processOpenFilePathsForMetadata
	previousCwd := processWorkingDirectoryForMetadata
	previousCmdLine := processCommandLineForRestore
	t.Cleanup(func() {
		processTableForMetadata = previousTable
		processStartedAtForMetadata = previousStarted
		processOpenFilePathsForMetadata = previousOpenFiles
		processWorkingDirectoryForMetadata = previousCwd
		processCommandLineForRestore = previousCmdLine
	})
	processTableForMetadata = func() map[int]processInfo {
		return map[int]processInfo{
			// Pane 100: live claude running inside a Windows shell (pwsh.exe).
			100: {pid: 100, ppid: 1, pgid: 100, tpgid: 101, comm: "pwsh.exe", args: "pwsh.exe"},
			101: {pid: 101, ppid: 100, pgid: 101, tpgid: 101, comm: "claude", args: "claude"},
			// Pane 200: exited claude back at zsh with stale pane title.
			200: {pid: 200, ppid: 1, pgid: 200, tpgid: 200, comm: "zsh", args: "-zsh"},
			// Pane 300: live hermes running directly as foreground with shell command fallback.
			300: {pid: 300, ppid: 1, pgid: 300, tpgid: 300, comm: "zsh", args: "-zsh"},
		}
	}
	stubWindowsActiveConsoleForTest(
		t,
		map[int][]int{100: {101, 100}},
		map[int]string{101: `C:\Users\demo\.local\bin\claude.exe`},
	)
	processStartedAtForMetadata = func(int) time.Time { return started }
	processOpenFilePathsForMetadata = func(pid int) []string {
		if pid == 101 {
			return []string{transcript}
		}
		return nil
	}
	processWorkingDirectoryForMetadata = func(int) string { return cwd }
	processCommandLineForRestore = func(pid int) []string {
		if pid == 300 {
			return []string{"/usr/bin/python3", "/home/demo/.local/bin/hermes", "-p", "work"}
		}
		return nil
	}

	restore := &serverRestore{
		Windows: []restoreWindowState{
			{
				ID:             "@1",
				Name:           "pwsh",
				Cwd:            cwd,
				CurrentCommand: "pwsh.exe",
				PaneTitle:      "Claude Code",
				PanePid:        100,
			},
			{
				ID:             "@2",
				Name:           "zsh",
				Cwd:            cwd,
				CurrentCommand: "zsh",
				PaneTitle:      "Claude Code",
				PanePid:        200,
			},
			{
				ID:             "@3",
				Name:           "hermes",
				Cwd:            cwd,
				CurrentCommand: "zsh",
				PaneTitle:      "Hermes Agent",
				PanePid:        300,
			},
		},
	}

	enrichRestoreWithAgentSessionIDs(restore)
	enrichRestoreWithAgentCommandLines(restore)

	// Pane 100: live claude under shell confirmed and bound.
	if got := agentToolForRestore(restore.Windows[0]); got != "claude" {
		t.Fatalf("live claude under shell: agentToolForRestore = %q, want claude", got)
	}
	if !restore.Windows[0].AgentToolConfirmed || restore.Windows[0].AgentSessionID != claudeID {
		t.Fatalf("live claude under shell: confirmed=%v sessionID=%q, want true/%q",
			restore.Windows[0].AgentToolConfirmed, restore.Windows[0].AgentSessionID, claudeID)
	}
	// Pane 200: exited claude with stale title downgraded to plain shell.
	if got := agentToolForRestore(restore.Windows[1]); got != "" {
		t.Fatalf("exited claude with stale title: agentToolForRestore = %q, want empty", got)
	}
	if restore.Windows[1].AgentToolConfirmed || restore.Windows[1].AgentSessionID != "" {
		t.Fatalf("exited claude with stale title: confirmed=%v sessionID=%q, want false/empty",
			restore.Windows[1].AgentToolConfirmed, restore.Windows[1].AgentSessionID)
	}
	// Pane 300: live hermes command line confirmed and preserved.
	if got := agentToolForRestore(restore.Windows[2]); got != "hermes" {
		t.Fatalf("live hermes command line: agentToolForRestore = %q, want hermes", got)
	}
	if !restore.Windows[2].AgentToolConfirmed || len(restore.Windows[2].CommandLine) == 0 {
		t.Fatalf("live hermes command line: confirmed=%v cmdline=%v", restore.Windows[2].AgentToolConfirmed, restore.Windows[2].CommandLine)
	}
}

func TestPushTitleSuppressionUsesRegistryAndShellNames(t *testing.T) {
	t.Parallel()
	suppressed := []struct {
		agent string
		title string
	}{
		{"claude", "Claude Agent"},
		{"claude", "Claude Code"},
		{"copilot", "Copilot CLI"},
		{"copilot", "GitHub Copilot"},
		{"opencode", "Open Code"},
		{"pi", "π"},
		{"hermes", "Hermes Agent"},
		{"openclaw", "OpenClaw TUI"},
		{"grok", "Grok Build"},
		{"cursor-agent", "Cursor"},
		{"cursor-agent", "Cursor Agent"},
		{"muse", "Muse Code"},
		{"", "dash"},
		{"", "tcsh"},
		{"", "nu"},
		{"", "elvish"},
		{"", "xonsh"},
		{"", "cmd.exe"},
	}
	for _, tc := range suppressed {
		if got := pushTitleCandidate(tc.title, tc.agent); got != "" {
			t.Errorf("pushTitleCandidate(%q, %q) = %q, want empty", tc.title, tc.agent, got)
		}
	}
	kept := []struct {
		agent string
		title string
	}{
		{"", "bash scripts"},
		{"", "sh deploy"},
		{"", "src/fish"},
		{"claude", "repo/sh"},
		{"", "opt/bin/sh"},
		{"", `C:\work\fish`},
		{"", `tools\zsh`},
		{"grok", "Fix billing test"},
		{"claude", "Refactor auth"},
	}
	for _, tc := range kept {
		if got := pushTitleCandidate(tc.title, tc.agent); got != tc.title {
			t.Errorf("pushTitleCandidate(%q, %q) = %q, want %q", tc.title, tc.agent, got, tc.title)
		}
	}
}

func TestOpenCodeV2CustomDBLiveBindingAndForeignOwnership(t *testing.T) {
	sqlite, err := exec.LookPath("sqlite3")
	if err != nil {
		t.Skip("SQLite CLI is unavailable")
	}
	dataHome := t.TempDir()
	t.Setenv("XDG_DATA_HOME", dataHome)
	t.Setenv("OPENCODE_DB", "v2-custom.db")
	db := filepath.Join(dataHome, "opencode", "v2-custom.db")
	if err := os.MkdirAll(filepath.Dir(db), 0o700); err != nil {
		t.Fatal(err)
	}
	const createdMs = int64(1783405350000)
	const updatedMs = int64(1783405355000)
	query := "CREATE TABLE session_v2 (id TEXT, directory TEXT, time_updated INTEGER, time_created INTEGER, parent_id TEXT, time_archived INTEGER);" +
		"INSERT INTO session_v2 VALUES ('ses_v2root','/work/app',1783405355000,1783405350000,NULL,NULL);"
	if output, err := exec.Command(sqlite, db, query).CombinedOutput(); err != nil {
		t.Fatalf("fixture: %v, %s", err, output)
	}

	candidates := readAgentSessionCandidates("opencode")
	if len(candidates) != 1 || candidates[0].id != "ses_v2root" {
		t.Fatalf("candidates = %+v, want ses_v2root", candidates)
	}
	if candidates[0].created.UnixMilli() != createdMs || candidates[0].updated.UnixMilli() != updatedMs {
		t.Fatalf("timestamps = (created %d, updated %d), want (%d, %d)",
			candidates[0].created.UnixMilli(), candidates[0].updated.UnixMilli(), createdMs, updatedMs)
	}
	for _, path := range []string{db, db + "-wal", db + "-shm"} {
		if got := openCodeSessionIDFromOpenPath("", normalizedMetadataPath(path)); got != foreignOwnershipAnySession {
			t.Errorf("openCodeSessionIDFromOpenPath(%q) = %q, want %q", path, got, foreignOwnershipAnySession)
		}
	}
}

func TestCodexCustomHomeLiveBindingAndRestoreDiscovery(t *testing.T) {
	setTestHomeDir(t, t.TempDir())
	codexHome := filepath.Join(t.TempDir(), "custom-codex")
	t.Setenv("CODEX_HOME", codexHome)

	const sessionID = "11111111-2222-4333-8444-555555555555"
	cwd := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	rolloutDir := filepath.Join(codexHome, "sessions", "2026", "12", "05")
	if err := os.MkdirAll(rolloutDir, 0o700); err != nil {
		t.Fatal(err)
	}
	rollout := filepath.Join(rolloutDir, "rollout-2026-12-05T00-00-00-"+sessionID+".jsonl")
	line, _ := json.Marshal(map[string]any{"id": sessionID, "cwd": cwd})
	if err := os.WriteFile(rollout, append(line, '\n'), 0o600); err != nil {
		t.Fatal(err)
	}

	if !isCodexRolloutPath(rollout) {
		t.Fatalf("isCodexRolloutPath(%q) = false, want true", rollout)
	}
	// Symlinked CODEX_HOME (e.g. /tmp vs /private/tmp on macOS) must also match
	// resolved paths reported by lsof.
	symlinkHome := filepath.Join(t.TempDir(), "codex-link")
	if err := os.Symlink(codexHome, symlinkHome); err == nil {
		t.Setenv("CODEX_HOME", symlinkHome)
		if !isCodexRolloutPath(rollout) {
			t.Fatalf("isCodexRolloutPath(%q) via symlinked CODEX_HOME = false, want true", rollout)
		}
		unlinkedPath := filepath.Join(rolloutDir, "rollout-2026-12-05T00-00-01-"+sessionID+".jsonl")
		if !isCodexRolloutPath(unlinkedPath) {
			t.Fatalf("isCodexRolloutPath(%q) for unlinked file via symlinked CODEX_HOME = false, want true", unlinkedPath)
		}
		t.Setenv("CODEX_HOME", codexHome)
	}
	candidates := readAgentSessionCandidates("codex")
	if len(candidates) != 1 || candidates[0].id != sessionID || candidates[0].cwd != normalizedMetadataPath(cwd) {
		t.Fatalf("readAgentSessionCandidates(codex) = %+v", candidates)
	}
	recent := codexRecentSessions()
	if len(recent) != 1 || recent[0].id != sessionID {
		t.Fatalf("codexRecentSessions() = %+v", recent)
	}
}

func TestCursorSubagentExcludedFromRecentAndPeriodicFallback(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	cwd := filepath.Join(t.TempDir(), "workspace")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	writeChat := func(chatID string, updatedAt time.Time, subagent bool) {
		dir := filepath.Join(home, ".cursor", "chats", "hash1", chatID)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		meta, _ := json.Marshal(map[string]any{
			"cwd":         cwd,
			"createdAtMs": updatedAt.UnixMilli(),
			"updatedAtMs": updatedAt.UnixMilli(),
			"isSubagent":  subagent,
		})
		if err := os.WriteFile(filepath.Join(dir, "meta.json"), meta, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	const rootID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
	const subID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
	writeChat(rootID, now.Add(-time.Second), false)
	writeChat(subID, now, true)

	recent := cursorRecentSessions()
	if len(recent) != 1 || recent[0].id != rootID {
		t.Fatalf("cursorRecentSessions() = %+v, want only root %s", recent, rootID)
	}
	previousTable := processTableForMetadata
	processTableForMetadata = func() map[int]processInfo { return map[int]processInfo{} }
	t.Cleanup(func() { processTableForMetadata = previousTable })
	if got := cursorPeriodicSessionFallback(cwd, now.Add(-5*time.Second)); got != rootID {
		t.Fatalf("cursorPeriodicSessionFallback() = %q, want %q", got, rootID)
	}
}

func TestAcpMetaExtractorAndSubagentEchoHandling(t *testing.T) {
	t.Parallel()
	topMeta := map[string]any{
		"toolName":     "Bash",
		"toolResponse": map[string]any{"taskId": "task-1", "secret": "ignored"},
		"alphaAgent": map[string]any{
			"toolName":     "NestedIgnored",
			"toolResponse": map[string]any{"taskId": "nested-ignored"},
		},
	}
	if got := acpMetaToolName(topMeta); got != "Bash" {
		t.Fatalf("top-level acpMetaToolName = %q, want Bash", got)
	}
	if resp := acpMetaToolResponse(topMeta); resp["taskId"] != "task-1" || resp["secret"] != nil {
		t.Fatalf("top-level acpMetaToolResponse = %#v", resp)
	}
	nestedMeta := map[string]any{
		"claudeCode": map[string]any{
			"toolName":     "Agent",
			"toolResponse": map[string]any{"backgroundTaskId": "bg-2"},
		},
	}
	if got := acpMetaToolName(nestedMeta); got != "Agent" {
		t.Fatalf("nested acpMetaToolName = %q, want Agent", got)
	}
	if resp := acpMetaToolResponse(nestedMeta); resp["backgroundTaskId"] != "bg-2" {
		t.Fatalf("nested acpMetaToolResponse = %#v", resp)
	}

	customNamespaceMeta := map[string]any{
		"ui": map[string]any{
			"toolName":     "ProtocolIgnored",
			"toolResponse": map[string]any{"backgroundTaskId": "ui-ignored"},
		},
		"terminal_output": map[string]any{
			"toolName":     "TerminalIgnored",
			"toolResponse": map[string]any{"backgroundTaskId": "term-ignored"},
		},
		"customAgent": map[string]any{
			"toolName":     "Bash",
			"toolResponse": map[string]any{"backgroundTaskId": "custom-bg-1", "outputFile": "/tmp/custom-bg-1.log"},
		},
	}
	if got := acpMetaToolName(customNamespaceMeta); got != "Bash" {
		t.Fatalf("custom namespace acpMetaToolName = %q, want Bash", got)
	}
	if resp := acpMetaToolResponse(customNamespaceMeta); resp["backgroundTaskId"] != "custom-bg-1" || resp["outputFile"] != "/tmp/custom-bg-1.log" {
		t.Fatalf("custom namespace acpMetaToolResponse = %#v", resp)
	}

	// Multiple custom namespaces fall back in deterministic sorted-key order.
	multiNamespaceMeta := map[string]any{
		"zetaAgent": map[string]any{
			"toolName":     "ZetaTool",
			"toolResponse": map[string]any{"taskId": "zeta-1"},
		},
		"alphaAgent": map[string]any{
			"toolName":     "AlphaTool",
			"toolResponse": map[string]any{"taskId": "alpha-1"},
		},
	}
	for i := 0; i < 20; i++ {
		if got := acpMetaToolName(multiNamespaceMeta); got != "AlphaTool" {
			t.Fatalf("deterministic fallback acpMetaToolName = %q, want AlphaTool", got)
		}
		if resp := acpMetaToolResponse(multiNamespaceMeta); resp["taskId"] != "alpha-1" {
			t.Fatalf("deterministic fallback acpMetaToolResponse = %#v", resp)
		}
	}

	// Reserved protocol namespaces alone must not match provider metadata or subagent markers.
	protocolOnlyMeta := map[string]any{
		"ui":                    map[string]any{"toolName": "UI", "subagent": true, "parentToolCallId": "ui-1"},
		"terminal_info":         map[string]any{"toolName": "Info", "parentToolUseId": "ti-1"},
		"terminal_exit":         map[string]any{"toolResponse": map[string]any{"taskId": "te-1"}},
		"terminal_output":       map[string]any{"parent_tool_call_id": "to-1"},
		"terminal_output_delta": map[string]any{"parent_tool_use_id": "tod-1"},
	}
	if got := acpMetaToolName(protocolOnlyMeta); got != "" {
		t.Fatalf("protocol-only acpMetaToolName = %q, want empty", got)
	}
	if resp := acpMetaToolResponse(protocolOnlyMeta); resp != nil {
		t.Fatalf("protocol-only acpMetaToolResponse = %#v, want nil", resp)
	}
	if acpMetaIsSubagent(protocolOnlyMeta) {
		t.Fatal("protocol-only acpMetaIsSubagent = true, want false")
	}

	// Multi-namespace alphabetical precedence matches Dart (aVendor before zVendor).
	vendorPrecedenceMeta := map[string]any{
		"zVendor": map[string]any{
			"toolName":     "Bash",
			"toolResponse": map[string]any{"taskId": "B"},
		},
		"aVendor": map[string]any{
			"toolName":     "Read",
			"toolResponse": map[string]any{"taskId": "A"},
		},
	}
	for i := 0; i < 20; i++ {
		if got := acpMetaToolName(vendorPrecedenceMeta); got != "Read" {
			t.Fatalf("vendor precedence acpMetaToolName = %q, want Read", got)
		}
		if resp := acpMetaToolResponse(vendorPrecedenceMeta); resp["taskId"] != "A" {
			t.Fatalf("vendor precedence acpMetaToolResponse = %#v, want taskId=A", resp)
		}
	}

	// Scalar top-level or earlier-namespace toolResponse must stop and return nil
	// instead of falling through to a later nested map (parity with Dart).
	scalarTopLevelMeta := map[string]any{
		"toolResponse": "ok",
		"aVendor": map[string]any{
			"toolResponse": map[string]any{"taskId": "nested-should-not-win"},
		},
	}
	if resp := acpMetaToolResponse(scalarTopLevelMeta); resp != nil {
		t.Fatalf("scalar top-level toolResponse = %#v, want nil", resp)
	}
	scalarEarlierNamespaceMeta := map[string]any{
		"aVendor": map[string]any{
			"toolResponse": 42,
		},
		"zVendor": map[string]any{
			"toolResponse": map[string]any{"taskId": "later-should-not-win"},
		},
	}
	if resp := acpMetaToolResponse(scalarEarlierNamespaceMeta); resp != nil {
		t.Fatalf("scalar earlier-namespace toolResponse = %#v, want nil", resp)
	}
	// Explicit null toolResponse still falls through to a later nested map.
	nullTopLevelMeta := map[string]any{
		"toolResponse": nil,
		"aVendor": map[string]any{
			"toolResponse": map[string]any{"taskId": "nested-after-null"},
		},
	}
	if resp := acpMetaToolResponse(nullTopLevelMeta); resp["taskId"] != "nested-after-null" {
		t.Fatalf("null top-level toolResponse = %#v, want taskId=nested-after-null", resp)
	}

	// Valid boundary: exact 256-byte parentToolCallId is accepted.
	maxValidID := strings.Repeat("a", acpMaxParentToolCallIdBytes)
	subagentMetas := []string{
		`{"subagent":true}`,
		`{"claudeCode":{"subagent":true}}`,
		`{"customAgent":{"subagent":true}}`,
		`{"subagent":false,"customAgent":{"subagent":true}}`,
		`{"parentToolUseId":"toolu_1"}`,
		`{"parent_tool_use_id":"toolu_2"}`,
		`{"parentToolCallId":"call_1"}`,
		`{"parent_tool_call_id":"call_2"}`,
		`{"parentToolCallId":"` + maxValidID + `"}`,
		`{"claudeCode":{"parentToolUseId":"toolu_3"}}`,
		`{"claudeCode":{"parentToolCallId":"call_3"}}`,
		`{"customAgent":{"parentToolCallId":"call_4"}}`,
		`{"customAgent":{"parent_tool_call_id":"call_5"}}`,
	}
	for _, metaJSON := range subagentMetas {
		bridge := &acpBridge{}
		bridge.expectPromptEchoLocked("sess-1", "req-1", false, []json.RawMessage{json.RawMessage(`{"type":"text","text":"hello"}`)})
		frame := json.RawMessage(`{"params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"hello"},"_meta":` + metaJSON + `}}}`)
		if bridge.consumePromptEchoLocked("sess-1", frame) {
			t.Errorf("subagent chunk with _meta=%s was incorrectly consumed as user prompt echo", metaJSON)
		}
	}

	// Non-subagent chunks — including false/non-string parent IDs, empty/whitespace
	// strings, oversized (>256-byte) strings, and protocol maps — must NOT be
	// classified as subagent turns and MUST still suppress prompt echoes.
	oversized300 := strings.Repeat("x", 300)
	oversizedUTF8 := strings.Repeat("é", 129) // 258 UTF-8 bytes (> 256)
	nonSubagentMetas := []string{
		`{"subagent":false,"ui":{"subagent":true,"parentToolCallId":"ignored"},"claudeCode":{"parentToolUseId":null,"parentToolCallId":""}}`,
		`{"parentToolCallId":false}`,
		`{"parentToolCallId":true}`,
		`{"parentToolCallId":123}`,
		`{"parentToolCallId":""}`,
		`{"parentToolCallId":"   "}`,
		`{"parentToolCallId":"` + oversized300 + `"}`,
		`{"parentToolCallId":"` + oversizedUTF8 + `"}`,
		`{"aVendor":{"parent_tool_use_id":false,"parent_tool_call_id":"` + oversized300 + `"}}`,
	}
	for _, metaJSON := range nonSubagentMetas {
		var parsed map[string]any
		if err := json.Unmarshal([]byte(metaJSON), &parsed); err != nil {
			t.Fatalf("unmarshal %s: %v", metaJSON, err)
		}
		if acpMetaIsSubagent(parsed) {
			t.Errorf("acpMetaIsSubagent(%s) = true, want false", metaJSON)
		}
		bridge := &acpBridge{}
		bridge.expectPromptEchoLocked("sess-1", "req-1", false, []json.RawMessage{json.RawMessage(`{"type":"text","text":"hello"}`)})
		frame := json.RawMessage(`{"params":{"update":{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"hello"},"_meta":` + metaJSON + `}}}`)
		if !bridge.consumePromptEchoLocked("sess-1", frame) {
			t.Errorf("normal user prompt echo with _meta=%s was not consumed", metaJSON)
		}
	}
}

func TestAcpPreflightRoutesThroughRegistry(t *testing.T) {
	previousGOOS := acpRuntimeGOOS
	previousProbe := cursorAgentKeychainProbe
	acpRuntimeGOOS = "darwin"
	cursorAgentKeychainProbe = func(context.Context) int { return 36 }
	t.Cleanup(func() {
		acpRuntimeGOOS = previousGOOS
		cursorAgentKeychainProbe = previousProbe
	})
	t.Setenv("CURSOR_API_KEY", "")
	t.Setenv("AGENT_CLI_CREDENTIAL_STORE", "")

	err := validateAcpProviderEnvironment(t.Context(), cursorAgentAcpProviderID)
	if !errors.Is(err, errCursorAgentKeychainLocked) {
		t.Fatalf("err = %v, want errCursorAgentKeychainLocked", err)
	}
	var preflightErr *acpProviderPreflightError
	if !errors.As(err, &preflightErr) {
		t.Fatalf("err type = %T, want *acpProviderPreflightError", err)
	}
	if err.Error() != "Cursor Agent login keychain is locked" {
		t.Fatalf("wire error text = %q", err.Error())
	}
	if otherErr := validateAcpProviderEnvironment(t.Context(), "builtin:claude-agent-acp"); otherErr != nil {
		t.Fatalf("claude preflight = %v, want nil", otherErr)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	cursorAgentKeychainProbe = func(probeCtx context.Context) int {
		if probeCtx != ctx {
			t.Fatal("lost the recovery deadline")
		}
		return -1
	}
	if err := validateAcpProviderEnvironment(ctx, cursorAgentAcpProviderID); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled preflight returned %v", err)
	}
}

func TestCodexColdRestorePreselectsRecentRolloutsByMtime(t *testing.T) {
	codexHome := filepath.Join(t.TempDir(), "codex-home")
	t.Setenv("CODEX_HOME", codexHome)
	sessionsDir := filepath.Join(codexHome, "sessions", "2026", "12", "05")
	if err := os.MkdirAll(sessionsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	cwd := filepath.Join(t.TempDir(), "workspace")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}

	const total = 45
	baseTime := time.Now().UTC().Truncate(time.Second).Add(-2 * time.Hour)
	paths := make([]string, total)
	for i := 0; i < total; i++ {
		id := fmt.Sprintf("11111111-1111-4111-8111-%012d", i)
		path := filepath.Join(sessionsDir, fmt.Sprintf("rollout-2026-12-05T00-00-%02d-%s.jsonl", i, id))
		content := fmt.Sprintf(`{"type":"session_meta","payload":{"id":"%s","cwd":%q}}`+"\n", id, cwd)
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		stamp := baseTime.Add(time.Duration(i) * time.Minute)
		if err := os.Chtimes(path, stamp, stamp); err != nil {
			t.Fatal(err)
		}
		paths[i] = path
	}

	var decodedMu sync.Mutex
	decoded := map[string]bool{}
	originalDecode := decodeCodexRolloutFile
	decodeCodexRolloutFile = func(path string) (string, string) {
		decodedMu.Lock()
		decoded[path] = true
		decodedMu.Unlock()
		return originalDecode(path)
	}
	t.Cleanup(func() { decodeCodexRolloutFile = originalDecode })

	// Cold cache: codexRecentSessions must pre-select by mtime and only open the
	// newest 30 rollouts, never opening the 15 older rollouts.
	sessions := codexRecentSessions()
	if len(sessions) != codexRecentSessionsLimit {
		t.Fatalf("codexRecentSessions returned %d sessions, want %d", len(sessions), codexRecentSessionsLimit)
	}
	if len(decoded) != codexRecentSessionsLimit {
		t.Fatalf("cold restore decoded %d rollouts, want %d", len(decoded), codexRecentSessionsLimit)
	}
	for i := 0; i < total-codexRecentSessionsLimit; i++ {
		if decoded[paths[i]] {
			t.Fatalf("cold restore opened old rollout %q beyond recent window", paths[i])
		}
	}
	// Newest session must be first.
	wantNewest := fmt.Sprintf("11111111-1111-4111-8111-%012d", total-1)
	if sessions[0].id != wantNewest {
		t.Fatalf("newest session = %q, want %q", sessions[0].id, wantNewest)
	}

	// Add 2 newer rollouts without a valid session ID: bounded headroom should
	// still return 30 valid sessions without opening the oldest rollouts.
	for j := 0; j < 2; j++ {
		badPath := filepath.Join(sessionsDir, fmt.Sprintf("rollout-2026-12-05T99-99-9%d-noid.jsonl", j))
		if err := os.WriteFile(badPath, []byte(`{"type":"event","note":"no id"}`+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		stamp := baseTime.Add(time.Duration(total+1+j) * time.Minute)
		if err := os.Chtimes(badPath, stamp, stamp); err != nil {
			t.Fatal(err)
		}
	}
	decoded = map[string]bool{}
	sessions = codexRecentSessions()
	if len(sessions) != codexRecentSessionsLimit {
		t.Fatalf("codexRecentSessions with invalid heads returned %d, want %d", len(sessions), codexRecentSessionsLimit)
	}
	if len(decoded) != codexRecentSessionsLimit+2 {
		t.Fatalf("decoded %d rollouts with 2 invalid heads, want %d", len(decoded), codexRecentSessionsLimit+2)
	}
	if decoded[paths[0]] {
		t.Fatal("cold restore opened oldest rollout despite bounded headroom")
	}

	// Live binding baseline still performs the full walk across all rollouts.
	candidates := readCodexSessionCandidates("")
	if len(candidates) != total+2 {
		t.Fatalf("readCodexSessionCandidates returned %d, want %d", len(candidates), total+2)
	}
}

func TestJsonStringFieldFromFileBoundedWhenFieldAbsent(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()

	// 1. Line cap: cwd placed past jsonStringFieldScanMaxLines is not scanned.
	manyLines := filepath.Join(dir, "many-lines.jsonl")
	var b strings.Builder
	for i := 0; i < jsonStringFieldScanMaxLines+20; i++ {
		b.WriteString(`{"type":"note","i":1}` + "\n")
	}
	b.WriteString(`{"cwd":"/beyond-line-cap"}` + "\n")
	if err := os.WriteFile(manyLines, []byte(b.String()), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := jsonStringFieldFromFile(manyLines, "cwd"); got != "" {
		t.Fatalf("scanned past line cap and found %q", got)
	}

	// 2. Byte cap: cwd placed past sessionFileScanChunkBytes is not scanned.
	largeFile := filepath.Join(dir, "large.jsonl")
	filler := `{"type":"blob","data":"` + strings.Repeat("a", 64*1024) + `"}` + "\n"
	content := strings.Repeat(filler, 6) + `{"cwd":"/beyond-byte-cap"}` + "\n"
	if err := os.WriteFile(largeFile, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := jsonStringFieldFromFile(largeFile, "cwd"); got != "" {
		t.Fatalf("scanned past byte cap and found %q", got)
	}

	// 3. Normal header within bounds is found immediately.
	normalFile := filepath.Join(dir, "normal.jsonl")
	if err := os.WriteFile(normalFile, []byte(`{"type":"session_meta","payload":{"cwd":"/inside-bounds"}}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := jsonStringFieldFromFile(normalFile, "cwd"); got != "/inside-bounds" {
		t.Fatalf("normal header cwd = %q, want /inside-bounds", got)
	}
}

func TestNativeAcpRestorePredicateUnifiedAcrossPaths(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	cwd := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(cwd, 0o700); err != nil {
		t.Fatal(err)
	}
	previousTable := processTableForMetadata
	processTableForMetadata = func() map[int]processInfo { return map[int]processInfo{} }
	t.Cleanup(func() { processTableForMetadata = previousTable })

	const validBridge = "0123456789abcdef0123456789abcdef"
	const staleSession = "11111111-1111-4111-8111-111111111111"

	cases := []struct {
		name       string
		bridgeID   string
		providerID string
		wantNative bool
	}{
		{"valid bridge and provider", validBridge, "builtin:codex-acp", true},
		{"valid bridge with empty optional provider", validBridge, "", true},
		{"provider without bridge", "", "builtin:codex-acp", false},
		{"provider with invalid bridge", "not-a-bridge", "builtin:codex-acp", false},
		{"bridge with NUL in provider", validBridge, "bad\x00provider", false},
		{"bridge with oversized provider", validBridge, strings.Repeat("a", 129), false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			restore := &serverRestore{Windows: []restoreWindowState{{
				ID:                  "@1",
				Name:                "Codex",
				Cwd:                 cwd,
				CurrentCommand:      "codex",
				AgentTool:           "codex",
				AgentToolConfirmed:  true,
				AgentSessionID:      staleSession,
				NativeAcpBridgeID:   tc.bridgeID,
				NativeAcpProviderID: tc.providerID,
			}}}
			if got := isNativeAcpRestoreWindow(restore.Windows[0]); got != tc.wantNative {
				t.Fatalf("isNativeAcpRestoreWindow = %v, want %v", got, tc.wantNative)
			}
			enrichRestoreWithAgentSessionIDs(restore)
			opts := createWindowOptionsForRestore(restore.Windows[0], false)
			gotNativeOpts := opts.nativeAcpBridgeID != ""
			if gotNativeOpts != tc.wantNative {
				t.Fatalf("createWindowOptionsForRestore native=%v, want %v (opts=%+v)", gotNativeOpts, tc.wantNative, opts)
			}
			if !tc.wantNative && (restore.Windows[0].AgentSessionID != "" || opts.agentSessionID != "") {
				t.Fatalf("malformed native state retained stale AgentSessionID: state=%q opts=%q", restore.Windows[0].AgentSessionID, opts.agentSessionID)
			}
		})
	}
}

func TestCanonicalAgentCommandNamePreservesStaticAliasesAndCollapsesPatterns(t *testing.T) {
	t.Parallel()
	cases := []struct {
		input string
		want  string
	}{
		{"claude", "claude"},
		{"claude-code", "claude-code"},
		{"codex", "codex"},
		{"codex-cli", "codex-cli"},
		{"copilot", "copilot"},
		{"github-copilot", "github-copilot"},
		{"opencode2", "opencode2"},
		{"opencode", "opencode"},
		{"open-code", "open-code"},
		{"agy", "agy"},
		{"antigravity", "antigravity"},
		{"antigravity-cli", "antigravity-cli"},
		{"muse", "muse"},
		{"muse-bin-1.3.0-R3233.1", "muse"},
		{"muse-code-acp", "muse"},
	}
	for _, tc := range cases {
		if got := canonicalAgentCommandName(tc.input); got != tc.want {
			t.Errorf("canonicalAgentCommandName(%q) = %q, want %q", tc.input, got, tc.want)
		}
	}
	// Cursor's generic "agent" binary matches only under a cursor-agent/versions/ path.
	for _, args := range []string{
		"/Users/demo/.local/share/cursor-agent/versions/2026.04.01/agent --resume abc",
		`C:\Users\demo\AppData\Local\cursor-agent\versions\2026.04.01\agent.exe --resume abc`,
	} {
		if got := agentCommandNameFromProcessArgs(args); got != "cursor-agent" {
			t.Errorf("agentCommandNameFromProcessArgs(%q) = %q, want cursor-agent", args, got)
		}
	}
	for _, bare := range []string{"agent", "/usr/local/bin/agent --status"} {
		if got := agentCommandNameFromProcessArgs(bare); got != "" {
			t.Errorf("agentCommandNameFromProcessArgs(%q) = %q, want empty", bare, got)
		}
		if got := agentToolFromCommandName(bare); got != "" {
			t.Errorf("agentToolFromCommandName(%q) = %q, want empty", bare, got)
		}
	}
}

func TestAntigravityRestoreResolvesAlternateExecutableOnPath(t *testing.T) {
	bin := t.TempDir()
	t.Setenv("PATH", bin)
	name := "antigravity"
	stub := "#!/bin/sh\nexit 0\n"
	if runtime.GOOS == "windows" {
		name += ".bat"
		stub = "@echo off\r\nexit /b 0\r\n"
	}
	if err := os.WriteFile(filepath.Join(bin, name), []byte(stub), 0o700); err != nil {
		t.Fatal(err)
	}
	opts := createWindowOptionsForRestore(restoreWindowState{
		Name:               "Antigravity",
		CurrentCommand:     "antigravity",
		AgentTool:          "antigravity",
		AgentToolConfirmed: true,
		AgentSessionID:     "conv-123",
	}, false)
	if !strings.Contains(opts.command, "antigravity") || strings.Contains(opts.command, "agy") {
		t.Fatalf("antigravity-only host restore command = %q, want antigravity without agy", opts.command)
	}
}

func TestProgramsInDirectoriesWithSpacesKeepTheirName(t *testing.T) {
	if got := firstShellWord(`'/opt/my tools/server' --port 1`); got != "server" {
		t.Errorf("firstShellWord() = %q, want server", got)
	}
	if !commandLineRunsAgent([]string{"/opt/my tools/python3.12", "/opt/hermes"}, "hermes") {
		t.Error("commandLineRunsAgent() = false for a runtime in a directory with a space")
	}
}
