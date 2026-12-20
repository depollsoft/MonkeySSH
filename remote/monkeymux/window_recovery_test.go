package main

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestWindowRecoveryOnlyRelaunchesConfirmedAgents(t *testing.T) {
	const sessionID = "6e556177-8a4b-4a2f-9b04-93cc73301eea"
	s := newMuxServer("work")
	s.activeID = "@6"
	s.windows = []*muxWindow{
		{id: "@4", name: "claude", pinned: true, cwd: "first", command: "zsh", paneTitle: "private title",
			history: []byte("private history"), launchCommand: "private launch", restoreCommand: "private restore",
			programResume: map[int]programResumeRecord{1: {argv: []string{"private program"}}}},
		{id: "@6", name: "project", cwd: "second", foregroundCommand: "claude", agentSessionID: sessionID,
			agentSessionIdentityExact: true, orchestratorMcpDisabled: true},
		{id: "@1", name: "closed", closed: true},
		{id: "@5", name: "native", nativeAcpProviderID: "builtin:claude-agent-acp", nativeAcpBridgeID: "private bridge", nativeAcpDefaultStore: true},
		{id: "@8", name: "inferred", foregroundCommand: "copilot", agentSessionID: sessionID},
		{id: "@9", name: "work", command: "zsh"},
	}
	r := windowRecovery{Windows: s.recoveryWindowsLocked()}
	data, err := json.Marshal(r)
	if err != nil || strings.Contains(string(data), "private") {
		t.Fatalf("unexpected persisted state: %s, %v", data, err)
	}
	restore := r.restore()
	if !restore.Recovery || restore.StartInYoloMode || len(restore.Windows) != 4 {
		t.Fatalf("unexpected recovery: %+v", restore)
	}
	shell, agent, inferred := restore.Windows[0], restore.Windows[1], restore.Windows[2]
	if shell.ID != "@4" || !shell.Pinned || shell.Cwd != "first" || shell.Active ||
		agent.ID != "@6" || !agent.Active || agent.Cwd != "second" || !agent.OrchestratorMcpDisabled {
		t.Fatalf("lost layout: %+v", restore.Windows)
	}
	options := createWindowOptionsForRestore(shell, false)
	if options.command != "" || options.agentTool != "" || options.programResume != nil || len(options.args) != 0 {
		t.Fatalf("expected a plain shell for %s", shell.ID)
	}
	plain := createWindowOptionsForRestore(restore.Windows[3], false)
	if plain.agentToolConfirmed || plain.command != "" {
		t.Fatal("recovered shell would ignore subsequent agent titles")
	}
	if command := createWindowOptionsForRestore(agent, false).command; !strings.Contains(command, sessionID) || strings.Contains(command, "skip-permissions") {
		t.Fatalf("expected a regular resume, got %q", command)
	}
	if inferred.AgentTool != "copilot" || inferred.AgentSessionID != "" {
		t.Fatalf("reused an inferred conversation: %+v", inferred)
	}
}

func TestWindowRecoverySkipsRunningAndStoppingOwnersOnly(t *testing.T) {
	for _, state := range []string{"running", "stopped", "exited"} {
		info := acpBridgeInfo{State: state, ProviderID: "provider", SessionID: "session"}
		if got := recoverySessionOccupied(info, "provider", "session"); got != (state != "exited") {
			t.Fatalf("occupied for %s: %v", state, got)
		}
	}
}

func TestWindowRecoveryRejectsIncompleteOrCustomChats(t *testing.T) {
	const id = "0123456789abcdef0123456789abcdef"
	const provider = "builtin:codex-acp"
	s := newMuxServer("work")
	s.windows = []*muxWindow{
		{id: "@1", name: "Codex", nativeAcpBridgeID: id, nativeAcpProviderID: provider, nativeAcpDefaultStore: true},
		{id: "@2", name: "Codex", nativeAcpBridgeID: id, nativeAcpProviderID: "custom:codex-acp", nativeAcpSessionID: "session", nativeAcpDefaultStore: true},
		{id: "@3", name: "Codex", nativeAcpBridgeID: id, nativeAcpProviderID: provider, nativeAcpSessionID: "session"},
	}
	if saved := s.recoveryWindowsLocked(); len(saved) != 0 {
		t.Fatalf("unexpected fallback windows: %+v", saved)
	}
	for _, saved := range []recoveryWindow{
		{NativeAcpProviderID: provider, NativeAcpBridgeID: id},
		{NativeAcpProviderID: provider, NativeAcpBridgeID: id, NativeAcpSessionID: "  "},
		{NativeAcpProviderID: provider, NativeAcpBridgeID: id, NativeAcpSessionID: "bad\x00id"},
		{NativeAcpProviderID: "builtin:hermes-acp", NativeAcpBridgeID: id, NativeAcpSessionID: "session"},
		{NativeAcpProviderID: "builtin:openclaw-acp", NativeAcpBridgeID: id, NativeAcpSessionID: "session"},
		{NativeAcpProviderID: "codex-acp", NativeAcpBridgeID: id, NativeAcpSessionID: "session"},
		{NativeAcpProviderID: provider, NativeAcpBridgeID: "bad", NativeAcpSessionID: "session"},
	} {
		saved.AgentTool = "codex"
		r := windowRecovery{Windows: []recoveryWindow{saved}}
		if len(r.restore().Windows) != 0 {
			t.Fatalf("accepted invalid chat: %+v", saved)
		}
	}
}

func TestWindowRecoverySurvivesLossOfRuntimeDirectory(t *testing.T) {
	isolateTestRuntime(t)
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	const session = "work / test"
	if err := writeSessionPIDFile(session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	s := newMuxServer(session)
	s.activeID = "@1"
	s.windows = []*muxWindow{{id: "@1", name: "old", cwd: t.TempDir()}}
	s.startRecoveryWriter()
	defer s.close()
	checkpoint := func(want string) {
		t.Helper()
		waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
			r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(session))
			return r != nil && r.Version == 1 && r.Windows[0].Name == want
		}, func() { t.Fatalf("no checkpoint for %q", want) })
	}
	checkpoint("old")
	if availableRecovery(session) != nil {
		t.Fatal("live owner offered recovery")
	}
	if _, err := s.renameWindow("@1", "edited"); err != nil {
		t.Fatal(err)
	}
	checkpoint("edited")
	if _, err := s.renameWindow("@1", "final"); err != nil {
		t.Fatal(err)
	}
	s.close() // SIGTERM shutdown, before another periodic sample
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	offer := availableRecovery(session)
	if offer == nil || offer.Windows != 1 || offer.Agents != 0 {
		t.Fatalf("missing recovery after reboot: %+v", offer)
	}
	// A live probe may race the helper exiting. Even a quiet, unanswered
	// attach must leave this workspace available for the next attempt.
	noAnswer := ""
	if _, err := ensureServerWithCreateOnly(session, createWindowOptions{}, serverUpdatePolicyNever, false, 80, 24, false, false, &noAnswer); err == nil || !strings.Contains(err.Error(), "need a decision") {
		t.Fatalf("unanswered attach: %v", err)
	}
	if retry := availableRecovery(session); retry == nil || retry.Token != offer.Token {
		t.Fatal("unanswered attach lost the workspace")
	}
	if got, err := defaultAttachSession(strings.NewReader(""), io.Discard, true); err != nil || got != session {
		t.Fatalf("bare attach selected %q, %v", got, err)
	}
	if got, err := defaultAttachSession(strings.NewReader(""), io.Discard, false); err != nil || got != "main" {
		t.Fatalf("non-interactive attach selected %q, %v", got, err)
	}
	if err := ensureServer(session, createWindowOptions{}, serverUpdatePolicyNever, false, 80, 24, true); err == nil {
		t.Fatal("--existing restored a stopped session")
	}
	for _, input := range []string{"yes\n", "n\n", "\n"} {
		var output strings.Builder
		choice, err := promptForRecovery(strings.NewReader(input), &output, session, *offer)
		if err != nil || !strings.Contains(output.String(), "1 window open") {
			t.Fatalf("unexpected prompt %q: %v", output.String(), err)
		}
		restore, err := resolveRecovery(session, choice)
		if err != nil || (restore != nil) != (input == "yes\n") {
			t.Fatalf("choice %q returned %+v, %v", choice, restore, err)
		}
		if restore != nil && restore.Windows[0].Name != "final" {
			t.Fatal("shutdown lost the last edit")
		}
	}
	if _, err := promptForRecovery(strings.NewReader(""), io.Discard, session, *offer); err == nil {
		t.Fatal("EOF silently discarded the saved windows")
	}
	path := filepath.Join(recoveryDirectory(), recoveryFilename(session))
	info, err := os.Stat(path)
	if err != nil || (runtime.GOOS != "windows" && info.Mode().Perm() != 0600) {
		t.Fatalf("checkpoint not private: %v, %v", info, err)
	}
	if err := os.WriteFile(path, []byte("malformed"), 0600); err != nil {
		t.Fatal(err)
	}
	if availableRecovery(session) != nil {
		t.Fatal("offered an unreadable recovery")
	}
	if _, err := resolveRecovery(session, "restore-"+offer.Token); err == nil {
		t.Fatal("accepted an expired choice")
	}
}

func TestWindowRecoveryRetiresOnCleanClose(t *testing.T) {
	for _, reason := range []string{"last window", "shutdown", "upgrade", "replaced"} {
		t.Run(reason, func(t *testing.T) {
			isolateTestRuntime(t)
			s := newMuxServer("work")
			if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
				t.Fatal(err)
			}
			s.windows = []*muxWindow{{id: "@1", name: "first"}}
			s.startRecoveryWriter()
			defer s.close()
			path := filepath.Join(recoveryDirectory(), recoveryFilename(s.session))
			waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
				_, err := os.Stat(path)
				return err == nil
			}, func() { t.Fatal("no checkpoint") })
			switch reason {
			case "last window":
				s.markWindowClosed("@1")
			case "shutdown", "upgrade":
				s.handleControlRequest(&controlClient{}, controlMessage{Type: "shutdown", KeepRecovery: reason == "upgrade"})
			case "replaced":
				if err := writeSessionPIDFile(s.session, os.Getpid()+1); err != nil {
					t.Fatal(err)
				}
				if _, err := s.renameWindow("@1", "late edit"); err != nil {
					t.Fatal(err)
				}
			}
			s.close()
			if reason == "replaced" || reason == "upgrade" {
				r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
				if r == nil || r.Windows[0].Name != "first" {
					t.Fatal("retired server overwrote the current workspace")
				}
			} else if _, err := os.Stat(path); !os.IsNotExist(err) {
				t.Fatalf("clean close left a checkpoint: %v", err)
			}
		})
	}
}

func TestWindowRecoveryPreviewIncludesLastActiveWithoutPrivateMetadata(t *testing.T) {
	isolateTestRuntime(t)
	r := windowRecovery{Version: 1, Session: "work", ServerID: "previous"}
	for _, name := range []string{"build", "test", "logs", "four", "five", "review"} {
		r.Windows = append(r.Windows, recoveryWindow{
			ID: name, Name: name, Cwd: "private path", AgentSessionID: "private id",
			Active: name == "review", AgentTool: "codex",
		})
	}
	if err := writeSessionPIDFile(r.Session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	if err := r.save(recoveryDirectory()); err != nil {
		t.Fatal(err)
	}
	removeSessionPIDFile(r.Session)
	offer := availableRecovery(r.Session)
	if offer == nil || offer.Windows != 6 || offer.Agents != 6 || len(offer.Preview) != 6 ||
		offer.Preview[5].Name != "review" || !offer.Preview[5].Active {
		t.Fatalf("unexpected preview: %+v", offer)
	}
	var out strings.Builder
	choice, err := promptForRecovery(strings.NewReader("all\ny\n"), &out, r.Session, *offer)
	if err != nil || choice != "restore-"+offer.Token ||
		strings.Count(out.String(), "review") != 2 || strings.Count(out.String(), "five") != 1 {
		t.Fatalf("unexpected expanded prompt: %q, %v", out.String(), err)
	}
	data, err := json.Marshal(offer)
	if err != nil || strings.Contains(string(data), "private") {
		t.Fatal("leaked private metadata in preview")
	}
}

func TestWindowRecoveryFastInitialExitRetiresPreviousCheckpoint(t *testing.T) {
	isolateTestRuntime(t)
	s := newMuxServer("work")
	if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	old := windowRecovery{Version: 1, Session: s.session, ServerID: "previous", Windows: []recoveryWindow{{ID: "@1", Name: "old"}}}
	if err := old.save(recoveryDirectory()); err != nil {
		t.Fatal(err)
	}
	s.closeIfIdle()
	s.startRecoveryWriter()
	if r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session)); r != nil {
		t.Fatal("fast exit left the previous workspace available")
	}
}

func TestWindowRecoveryNativeHandoffKeepsTerminalLayout(t *testing.T) {
	isolateTestRuntime(t)
	s := newMuxServer("work")
	if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	s.windows = []*muxWindow{{id: "@1", name: "terminal"}, {id: "@2", name: "chat"}, {id: "@3", name: "second"}}
	s.activeID = "@2"
	s.startRecoveryWriter()
	defer s.close()
	for _, id := range []string{"@1", "@3"} {
		s.handleControlRequest(&controlClient{}, controlMessage{Type: "close_window", WindowID: id, KeepRecovery: true})
	}
	s.mu.Lock()
	live := s.snapshotsLocked()
	sampled := s.recoveryWindowsLocked()
	s.mu.Unlock()
	if len(live) != 1 || len(sampled) != 3 {
		t.Fatalf("handoff kept %d live, %d sampled", len(live), len(sampled))
	}
	s.close()
	r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
	if r == nil || len(r.Windows) != 3 || !r.Windows[1].Active {
		t.Fatalf("handoff lost terminals: %+v", r)
	}
}

func TestWindowRecoveryFinalCloseAfterFailedNativeHandoff(t *testing.T) {
	for _, watcher := range []bool{false, true} {
		isolateTestRuntime(t)
		s := newMuxServer("work")
		if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
			t.Fatal(err)
		}
		s.windows = []*muxWindow{{id: "@1", name: "terminal"}, {id: "@2", name: "chat"}}
		s.activeID = "@2"
		s.startRecoveryWriter()
		s.handleControlRequest(&controlClient{}, controlMessage{Type: "close_window", WindowID: "@1", KeepRecovery: true})
		if watcher {
			s.markWindowClosed("@2")
		} else {
			s.handleControlRequest(&controlClient{}, controlMessage{Type: "close_window", WindowID: "@2"})
		}
		s.close()
		if r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session)); r != nil {
			t.Fatalf("final close kept the frozen layout (watcher=%t)", watcher)
		}
	}
}
