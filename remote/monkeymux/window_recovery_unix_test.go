//go:build !windows

package main

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestWindowRecoveryPaneSignalledBeforeServer(t *testing.T) {
	for name, count := range map[string]int{"last pane": 1, "partial shutdown": 2} {
		t.Run(name, func(t *testing.T) {
			isolateTestRuntime(t)
			s := newMuxServer("work")
			if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
				t.Fatal(err)
			}
			defer s.close()
			var active *muxWindow
			for i := 0; i < count; i++ {
				window, err := s.createWindow(createWindowOptions{args: []string{"/bin/sleep", "60"}})
				if err != nil {
					t.Fatal(err)
				}
				active = window
			}
			s.startRecoveryWriter()
			// Force the ordering in which the OS terminates the pane before
			// the server gets SIGTERM. A one-window workspace goes idle first.
			if err := syscall.Kill(active.processID(), syscall.SIGTERM); err != nil {
				t.Fatal(err)
			}
			waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
				s.mu.Lock()
				defer s.mu.Unlock()
				return active.closed
			}, func() { t.Fatal("pane did not exit") })
			s.close()
			r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
			if r == nil || len(r.Windows) != count || !r.Windows[count-1].Active {
				t.Fatalf("signal lost windows or active selection: %+v", r)
			}
		})
	}
}

func TestWindowRecoveryPreservesLiteralDirectory(t *testing.T) {
	isolateTestRuntime(t)
	base := t.TempDir()
	literal := filepath.Join(base, "project ")
	trimmed := filepath.Join(base, "project")
	for _, path := range []string{literal, trimmed} {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
	}
	r := windowRecovery{Windows: []recoveryWindow{{ID: "@1", Cwd: literal, Name: "work", Active: true}}}
	s := newMuxServer("work")
	defer s.close()
	if err := s.restoreOrCreateInitialWindow(r.restore(), createWindowOptions{}); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	windows := s.recoveryWindowsLocked()
	s.mu.Unlock()
	if len(windows) != 1 || windows[0].Cwd != literal {
		t.Fatalf("lost literal directory during recovery: %+v", windows)
	}
	// A missing literal path must not select its trimmed sibling.
	if got := resolveStartupDirectory(trimmed + "  "); got != base {
		t.Fatalf("missing directory fallback = %q, want %q", got, base)
	}
}

func TestWindowRecoveryWrappedAgentTermination(t *testing.T) {
	isolateTestRuntime(t)
	t.Setenv("SHELL", "/bin/sh")
	t.Setenv("ENV", "")
	s := newMuxServer("work")
	if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	defer s.close()
	// Reset the wrapper's start time to exercise the end of the hold period
	// without sleeping. The inner shell receives the foreground signal.
	w, err := s.createWindow(createWindowOptions{
		agentTool: "claude", agentToolConfirmed: true, name: "agent",
		command: `__mm_t0=0; read ready; /bin/sh -c 'kill -TERM $$'`,
	})
	if err != nil {
		t.Fatal(err)
	}
	s.startRecoveryWriter()
	if _, err := w.pty.Write([]byte("ready\n")); err != nil {
		t.Fatal(err)
	}
	waitUntil(t, 5*time.Second, 10*time.Millisecond, func() bool {
		return s.isClosed()
	}, func() { t.Fatal("wrapped window did not exit") })
	s.close()
	r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
	if r == nil || len(r.Windows) != 1 || r.Windows[0].Name != "agent" {
		t.Fatalf("lost terminated wrapper: %+v", r)
	}
}

func TestWindowRecoveryRechecksDetachedAgentAfterFinalOutput(t *testing.T) {
	isolateTestRuntime(t)
	s := newMuxServer("work")
	if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	defer s.close()
	w, err := s.createWindow(createWindowOptions{args: []string{"/bin/sleep", "60"}})
	if err != nil {
		t.Fatal(err)
	}
	// The foreground process is now quiet. Its last output arrived before
	// the previous metadata probe was due to run again.
	s.mu.Lock()
	w.foregroundCommand = "claude"
	w.lastProcessMetadataRefresh = time.Now().Add(-detachedProcessMetadataInterval)
	w.lastForegroundCommandRefresh = w.lastProcessMetadataRefresh
	s.mu.Unlock()
	s.startRecoveryWriter()
	waitUntil(t, 8*time.Second, 25*time.Millisecond, func() bool {
		r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
		return r != nil && len(r.Windows) == 1 && r.Windows[0].AgentTool == ""
	}, func() { t.Fatal("quiet window still offered an exited agent") })
}

func TestWindowRecoveryRestoresNativeChatsWithoutShellCopies(t *testing.T) {
	isolateTestRuntime(t)
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	t.Setenv("SHELL", "/bin/sh")
	const provider = "builtin:codex-acp"
	const earlierID = "1123456789abcdef0123456789abcdef"
	const oldID = "0123456789abcdef0123456789abcdef"
	const conversation = "opaque-session-id"
	cwd := t.TempDir()
	old := newMuxServer("work")
	old.activeID = "@4"
	old.windows = []*muxWindow{
		{id: "@4", name: "Codex", cwd: cwd, pinned: true, nativeAcpBridgeID: oldID,
			nativeAcpProviderID: provider, nativeAcpSessionID: conversation, nativeAcpDefaultStore: true, nativeAcpPreviousBridgeIDs: []string{earlierID},
			orchestratorMcpDisabled: true, launchCommand: "private", history: []byte("private")},
		{id: "@6", name: "shell", cwd: cwd, command: "zsh"},
	}
	if err := writeSessionPIDFile(old.session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	saved := windowRecovery{Version: 1, Session: old.session, ServerID: "prior", Windows: old.recoveryWindowsLocked()}
	if err := saved.save(recoveryDirectory()); err != nil {
		t.Fatal(err)
	}
	removeSessionPIDFile(old.session)
	checkpoint, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(old.session))
	if checkpoint == nil || checkpoint.Version != 2 {
		t.Fatal("a v1 helper could interpret chats as shells")
	}
	offer := availableRecovery(old.session)
	if offer == nil || offer.Windows != 2 || offer.NativeChats != 1 || offer.Agents != 0 || offer.Preview[0].Tool != "codex" {
		t.Fatalf("lost native chat in preview: %+v", offer)
	}
	preview, _ := json.Marshal(offer)
	if strings.Contains(string(preview), conversation) || strings.Contains(string(preview), oldID) {
		t.Fatal("leaked session or bridge ID into preview")
	}
	restore, err := resolveRecovery(old.session, "restore-"+offer.Token)
	if err != nil {
		t.Fatal(err)
	}
	// Attach passes the restore to a separate server through JSON.
	data, err := json.Marshal(restore)
	if err != nil || strings.Contains(string(data), "private") {
		t.Fatalf("unsafe restore: %s", data)
	}
	var startup serverRestore
	if err := json.Unmarshal(data, &startup); err != nil {
		t.Fatal(err)
	}
	originalLaunch, originalArgs := orchestratorAcpLaunchOverride, nativeAcpWindowArguments
	t.Cleanup(func() { orchestratorAcpLaunchOverride, nativeAcpWindowArguments = originalLaunch, originalArgs })
	orchestratorAcpLaunchOverride = func(tool string, yolo bool, args []string, env map[string]string) (string, string, string, bool, error) {
		if tool != "codex" || yolo || len(args) != 0 || len(env) != 0 {
			t.Fatal("expected default built-in launch")
		}
		return provider, "Codex", "exec sleep 60", true, nil
	}
	nativeAcpWindowArguments = func(string) ([]string, error) { return []string{"/bin/sleep", "60"}, nil }
	server := newMuxServer("work")
	defer server.close()
	if err := server.restoreOrCreateInitialWindow(&startup, createWindowOptions{}); err != nil {
		t.Fatal(err)
	}
	server.mu.Lock()
	windows := server.snapshotsLocked()
	next := server.recoveryWindowsLocked()
	server.mu.Unlock()
	if len(next) != 2 || next[0].NativeAcpSessionID != conversation {
		t.Fatalf("restored chat lost from next checkpoint: %+v", next)
	}
	if !restoreFromWindowSnapshots(windows).Windows[0].NativeAcpDefaultStore {
		t.Fatal("verified store lost on upgrade")
	}
	windows[0].NativeAcpDefaultStore = false
	if restoreFromWindowSnapshots(windows).Windows[0].NativeAcpDefaultStore {
		t.Fatal("assumed a default store for an older helper")
	}
	if len(windows) != 2 || windows[0].ID != "@4" || !windows[0].Pinned || !windows[0].Active ||
		windows[1].ID != "@6" || windows[1].NativeAcpBridgeID != "" {
		t.Fatalf("lost layout: %+v", windows)
	}
	chat := windows[0]
	if !validAcpBridgeID(chat.NativeAcpBridgeID) || chat.NativeAcpBridgeID == oldID ||
		!slices.Equal(chat.NativeAcpPreviousBridgeIDs, []string{earlierID, oldID}) ||
		chat.NativeAcpProviderID != provider || chat.NativeAcpSessionID != conversation {
		t.Fatalf("lost chat identity: %+v", chat)
	}
	info, err := acpBridgeStatus(chat.NativeAcpBridgeID)
	unlock, errLock := acquireAcpSessionStart(t.Context(), provider, conversation, false)
	if errLock != nil {
		t.Fatalf("claim still held after window creation: %v", errLock)
	}
	unlock()
	if err != nil || !info.RecoveryPending || !acpBridgeRunsSession(info, provider, conversation) || info.Cwd != cwd {
		t.Fatalf("missing claimed session: %+v, %v", info, err)
	}
	// A second restore of the same conversation must not own or kill the
	// first bridge. A missing adapter must not become a named shell either.
	for _, missing := range []bool{false, true} {
		if missing {
			orchestratorAcpLaunchOverride = func(string, bool, []string, map[string]string) (string, string, string, bool, error) {
				return "", "", "", true, os.ErrNotExist
			}
		}
		other := newMuxServer("another")
		if err := other.restoreOrCreateInitialWindow(&startup, createWindowOptions{}); err != nil {
			t.Fatal(err)
		}
		other.mu.Lock()
		copies := other.snapshotsLocked()
		other.mu.Unlock()
		other.close()
		if len(copies) != 1 || copies[0].ID != "@6" {
			t.Fatalf("created shell copy of skipped chat: %+v", copies)
		}
		if _, err := acpBridgeStatus(chat.NativeAcpBridgeID); err != nil {
			t.Fatal(err)
		}
	}
}

func TestWindowRecoveryReservesTimeForShellWhenChatsAreBusy(t *testing.T) {
	isolateTestRuntime(t)
	t.Setenv("SHELL", "/bin/sh")
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	t.Setenv("PATH", "/usr/bin:/bin")
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "codex-acp"), []byte("#!/bin/sh\nexec sleep 30\n"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".profile"), []byte("export PATH=\"$HOME:$PATH\"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", dir)
	const provider = "builtin:codex-acp"
	server := newMuxServer("work")
	defer server.close()
	state := restoreWindowState{NativeAcpProviderID: provider, NativeAcpSessionID: "available", Cwd: dir}
	// The provider is on the profile's PATH only.
	recovery := &nativeRecovery{}
	bridge, err := server.recoverNativeChat(t.Context(), state, recovery)
	if err != nil {
		t.Fatal(err)
	}
	if unlock, err := acquireAcpSessionStart(t.Context(), provider, state.NativeAcpSessionID, false); err == nil {
		unlock()
		bridge.release()
		bridge.stop()
		t.Fatal("claim released before window creation")
	}
	bridge.release()
	if recovery.bridges[bridge.id] != bridge.acpBridge {
		t.Fatal("missing local bridge")
	}
	if duplicate, err := server.recoverNativeChat(t.Context(), state, recovery); err == nil {
		duplicate.release()
		duplicate.stop()
		t.Fatal("duplicate conversation in one recovery")
	}
	bridge.stop()
	<-bridge.servedDone
	originalArgs := nativeAcpWindowArguments
	t.Cleanup(func() { nativeAcpWindowArguments = originalArgs })
	nativeAcpWindowArguments = func(string) ([]string, error) { return []string{"/bin/sleep", "60"}, nil }
	restore := &serverRestore{Recovery: true}
	for _, id := range []string{"a", "b", "c"} {
		release, err := lockAcpSessionStart(context.Background(), provider, id)
		if err != nil {
			t.Fatal(err)
		}
		defer release()
		state.NativeAcpSessionID = id
		restore.Windows = append(restore.Windows, state)
	}
	state.NativeAcpSessionID = "free"
	restore.Windows = append(restore.Windows, state, restoreWindowState{Name: "terminal", ID: "@7", Cwd: dir})
	start := time.Now()
	if err := server.restoreOrCreateInitialWindow(restore, createWindowOptions{}); err != nil {
		t.Fatal(err)
	}
	if elapsed := time.Since(start); elapsed >= socketTimeout {
		t.Fatalf("busy recovery took %v", elapsed)
	}
	server.mu.Lock()
	defer server.mu.Unlock()
	if len(server.windows) != 2 || server.windows[0].nativeAcpSessionID != "free" || server.windows[1].id != "@7" {
		t.Fatal("busy chats prevented a later chat or shell from opening")
	}
}

func TestWindowRecoveryChecksAntigravityBeforeLaunching(t *testing.T) {
	isolateTestRuntime(t)
	dir := t.TempDir()
	t.Setenv("PATH", dir+":/bin:/usr/bin")
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	t.Setenv("SHELL", "/bin/sh")
	// The adapter is discoverable on the daemon PATH but its interpreter
	// is installed in a directory only the provider startup profile adds.
	runtimeDir := filepath.Join(dir, "runtime")
	if err := os.Mkdir(runtimeDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/bin/sh", filepath.Join(runtimeDir, "test-agy-sh")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".profile"), []byte("export PATH=\"$HOME/runtime:$PATH\"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	const script = `#!/usr/bin/env test-agy-sh
if [ "$1" = --help ]; then
  echo checked >> "$HOME/checks"
  echo "$HELP_LINE" >&2
  exit "$HELP_EXIT"
fi
echo started > "$HOME/launched"
exec sleep 30
`
	if err := os.WriteFile(filepath.Join(dir, "agy"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	state := restoreWindowState{NativeAcpProviderID: "builtin:antigravity-acp", NativeAcpSessionID: "chat", Cwd: dir}
	server := newMuxServer("work")
	defer server.close()
	t.Setenv("HOME", dir)
	t.Setenv("HELP_LINE", "  chat  Start an acp conversation")
	t.Setenv("HELP_EXIT", "0")
	cache := &nativeRecovery{}
	for range 2 {
		if bridge, err := server.recoverNativeChat(t.Context(), state, cache); err == nil {
			bridge.release()
			bridge.stop()
			t.Fatal("started an unsupported CLI")
		}
	}
	if checks, err := os.ReadFile(filepath.Join(dir, "checks")); err != nil || string(checks) != "checked\n" {
		t.Fatal("expected one help check")
	}
	t.Setenv("HELP_LINE", "  acp    Start an ACP session")
	t.Setenv("HELP_EXIT", "1")
	if server.supportsAgyAcp(t.Context(), filepath.Join(dir, "agy"), dir) {
		t.Fatal("accepted failed help command")
	}
	if _, err := os.Stat(filepath.Join(dir, "launched")); !os.IsNotExist(err) {
		t.Fatal("sent an unintended prompt")
	}
	t.Setenv("HELP_EXIT", "0")
	bridge, err := server.recoverNativeChat(t.Context(), state, &nativeRecovery{})
	if err != nil {
		t.Fatal(err)
	}
	bridge.release()
	bridge.stop()
	<-bridge.servedDone
}

func TestWindowRecoveryFindsCursorPastGrokAliases(t *testing.T) {
	isolateTestRuntime(t)
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("SHELL", "/bin/sh")
	server := newMuxServer("test")
	defer server.close()
	grok := filepath.Join(dir, ".grok", "bin")
	shim := filepath.Join(dir, "shim")
	real := filepath.Join(dir, "cursor")
	for _, d := range []string{grok, shim, real} {
		if err := os.MkdirAll(d, 0700); err != nil {
			t.Fatal(err)
		}
	}
	host := filepath.Join(dir, "agent-host-2.0")
	cursor := filepath.Join(real, "cursor-agent")
	for _, path := range []string{host, cursor, filepath.Join(grok, "cursor-agent")} {
		if err := os.WriteFile(path, []byte("#!/bin/sh\nexit 0\n"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(host, filepath.Join(shim, "cursor-agent")); err != nil {
		t.Fatal(err)
	}
	shadowed := grok + ":" + shim + ":/usr/bin:/bin"
	t.Setenv("PATH", shadowed+":"+real)
	if got, err := server.recoveryExecutable(t.Context(), "cursor-agent", dir, &nativeRecovery{}); err != nil || got != cursor {
		t.Fatalf("inherited PATH selected %q, %v", got, err)
	}
	t.Setenv("PATH", shadowed)
	if got, err := server.recoveryExecutable(t.Context(), "cursor-agent", dir, &nativeRecovery{}); err == nil || got != "" {
		t.Fatal("accepted Grok as Cursor")
	}
	if err := os.WriteFile(filepath.Join(dir, ".profile"), []byte("export PATH=\"$PATH:$HOME/cursor\"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if got, err := server.recoveryExecutable(t.Context(), "cursor-agent", dir, &nativeRecovery{}); err != nil || got != cursor {
		t.Fatalf("profile PATH selected %q, %v", got, err)
	}
}

func TestWindowRecoveryResolvesDirectAgentAliases(t *testing.T) {
	isolateTestRuntime(t)
	server := newMuxServer("test")
	defer server.close()
	dir := t.TempDir()
	t.Setenv("PATH", dir+":/usr/bin:/bin")
	t.Setenv("SHELL", "/bin/sh")
	if err := os.WriteFile(filepath.Join(dir, "agy"), []byte("#!/bin/sh\necho legacy\n"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, pair := range [][2]string{{"opencode", "open-code"}, {"opencode", "opencode2"}, {"copilot", "github-copilot"}, {"agy", "antigravity"}} {
		alias := filepath.Join(dir, pair[1])
		if err := os.WriteFile(alias, []byte("#!/bin/sh\necho '  acp  Supported'\n"), 0700); err != nil {
			t.Fatal(err)
		}
		path, err := server.recoveryExecutable(t.Context(), pair[0], dir, &nativeRecovery{})
		if err != nil || path != alias {
			t.Fatalf("wanted %q, got %q, %v", alias, path, err)
		}
	}
}

func TestWindowRecoveryAbortRetainsClaimUntilReaped(t *testing.T) {
	isolateTestRuntime(t)
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	t.Setenv("SHELL", "/bin/sh")
	server := newMuxServer("work")
	defer server.close()
	bridge, err := startAcpBridgeInProcess(t.Context(), "test:agent", "test", "exec sleep 30", t.TempDir(), acpBridgeForChat("chat"))
	if err != nil {
		t.Fatal(err)
	}
	released := make(chan struct{})
	// Hold the teardown after it publishes stopping state.
	bridge.providerReapMu.Lock()
	aborted := make(chan struct{})
	go func() {
		server.abortRecoveredChat(bridge, func() { close(released) })
		close(aborted)
	}()
	select {
	case <-aborted:
	case <-time.After(testHangGuard):
		bridge.providerReapMu.Unlock()
		t.Fatal("abort blocked startup")
	}
	info := bridge.snapshot()
	if info.State != "stopped" || !acpBridgeMatchesSession(info, "test:agent", "chat") {
		bridge.providerReapMu.Unlock()
		t.Fatal("stopping status lost the session")
	}
	select {
	case <-released:
		bridge.providerReapMu.Unlock()
		t.Fatal("claim released before provider exit")
	default:
	}
	bridge.providerReapMu.Unlock()
	select {
	case <-released:
	case <-time.After(5 * time.Second):
		t.Fatal("claim not released on exit")
	}
}

func TestWindowRecoveryMuseOverridePrecedesPath(t *testing.T) {
	isolateTestRuntime(t)
	server := newMuxServer("test")
	defer server.close()
	dir, other := t.TempDir(), t.TempDir()
	t.Setenv("PATH", dir+":/usr/bin:/bin")
	t.Setenv("SHELL", "/bin/sh")
	for _, base := range []string{dir, other} {
		if err := os.WriteFile(filepath.Join(base, "muse"), []byte("#!/bin/sh\nexit 0\n"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	for _, override := range []string{filepath.Join(other, "muse"), "", "relative"} {
		t.Setenv("MUSE_CODE_EXECUTABLE", override)
		got, err := server.recoveryExecutable(t.Context(), "muse", dir, &nativeRecovery{})
		if override == "relative" {
			if err == nil {
				t.Fatal("used PATH despite invalid override")
			}
			continue
		}
		want := override
		if want == "" {
			want = filepath.Join(dir, "muse")
		}
		if err != nil || got != want {
			t.Fatalf("got %q, %v; want %q", got, err, want)
		}
	}
}

const recoveryTestProvider = "builtin:codex-acp"

// startSurvivingChat runs a chat's bridge outside any workspace server, as an
// older helper does after an upgrade, and returns a checkpoint that shows it.
func startSurvivingChat(t *testing.T) (*acpBridge, windowRecovery) {
	t.Helper()
	isolateTestRuntime(t)
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	t.Setenv("SHELL", "/bin/sh")
	originalLaunch, originalArgs := orchestratorAcpLaunchOverride, nativeAcpWindowArguments
	t.Cleanup(func() { orchestratorAcpLaunchOverride, nativeAcpWindowArguments = originalLaunch, originalArgs })
	orchestratorAcpLaunchOverride = func(string, bool, []string, map[string]string) (string, string, string, bool, error) {
		return recoveryTestProvider, "Codex", "exec sleep 60", true, nil
	}
	nativeAcpWindowArguments = func(string) ([]string, error) { return []string{"/bin/sleep", "60"}, nil }
	cwd := t.TempDir()
	bridge, err := startAcpBridgeInProcess(t.Context(), recoveryTestProvider, "Codex", "exec sleep 60", cwd, acpBridgeForChat("chat"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		bridge.stop()
		<-bridge.servedDone
	})
	return bridge, windowRecovery{Version: 2, Session: "work", ServerID: "prior", Windows: []recoveryWindow{{
		ID: "@4", Name: "Codex", Cwd: cwd, Active: true, NativeAcpBridgeID: bridge.id,
		NativeAcpProviderID: recoveryTestProvider, NativeAcpSessionID: "chat",
	}}}
}

func liveBridgeIDs(t *testing.T) []string {
	t.Helper()
	ids, err := listAcpBridgeIDs()
	if err != nil {
		t.Fatal(err)
	}
	return ids
}

func TestWindowRecoveryReattachesRunningChat(t *testing.T) {
	bridge, saved := startSurvivingChat(t)
	// A running chat does not need its adapter to be installed any more.
	orchestratorAcpLaunchOverride = func(string, bool, []string, map[string]string) (string, string, string, bool, error) {
		return "", "", "", true, os.ErrNotExist
	}
	server := newMuxServer("work")
	defer server.close()
	// The same chat twice in one checkpoint must not open two windows.
	copied := saved.Windows[0]
	copied.ID, copied.Active = "@5", false
	saved.Windows = append(saved.Windows, copied)
	if err := server.restoreOrCreateInitialWindow(saved.restore(), createWindowOptions{}); err != nil {
		t.Fatal(err)
	}
	server.mu.Lock()
	windows := server.snapshotsLocked()
	next := server.recoveryWindowsLocked()
	server.mu.Unlock()
	if len(windows) != 1 || windows[0].ID != "@4" || windows[0].NativeAcpBridgeID != bridge.id ||
		windows[0].NativeAcpSessionID != "chat" || len(windows[0].NativeAcpPreviousBridgeIDs) != 0 {
		t.Fatalf("running chat not reattached: %+v", windows)
	}
	if len(next) != 1 || next[0].Unrestored || next[0].NativeAcpBridgeID != bridge.id {
		t.Fatalf("unexpected checkpoint: %+v", next)
	}
	if ids := liveBridgeIDs(t); !slices.Equal(ids, []string{bridge.id}) {
		t.Fatalf("started a second bridge: %v", ids)
	}
	release, err := acquireAcpSessionStart(t.Context(), recoveryTestProvider, "chat", false)
	if err != nil {
		t.Fatalf("claim still held after reattaching: %v", err)
	}
	release()
}

func TestWindowRecoveryLeavesRunningChatWhenWindowFails(t *testing.T) {
	bridge, saved := startSurvivingChat(t)
	nativeAcpWindowArguments = func(string) ([]string, error) { return nil, os.ErrNotExist }
	server := newMuxServer("work")
	defer server.close()
	if err := server.restoreOrCreateInitialWindow(saved.restore(), createWindowOptions{args: []string{"/bin/sleep", "60"}}); err != nil {
		t.Fatal(err)
	}
	if info, err := acpBridgeStatus(bridge.id); err != nil || info.State != "running" {
		t.Fatalf("stopped a chat it did not start: %+v, %v", info, err)
	}
}

func TestWindowRecoveryRefusesChatOfAnotherWorkspace(t *testing.T) {
	for _, answers := range []bool{true, false} {
		name := "live owner"
		if !answers {
			name = "workspace does not answer"
		}
		t.Run(name, func(t *testing.T) {
			bridge, saved := startSurvivingChat(t)
			other := newMuxServer("other")
			other.windows = []*muxWindow{{id: "@1", name: "Codex", nativeAcpBridgeID: bridge.id, nativeAcpProviderID: recoveryTestProvider}}
			path, err := socketPath("other")
			if err != nil {
				t.Fatal(err)
			}
			listener, err := net.Listen("unix", path)
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			if answers {
				go func() {
					for {
						conn, err := listener.Accept()
						if err != nil {
							return
						}
						go other.handleConnection(conn)
					}
				}()
			}
			server := newMuxServer("work")
			defer server.close()
			if err := server.restoreOrCreateInitialWindow(saved.restore(), createWindowOptions{args: []string{"/bin/sleep", "60"}}); err != nil {
				t.Fatal(err)
			}
			windows := server.snapshots()
			if len(windows) != 1 || windows[0].NativeAcpBridgeID != "" {
				t.Fatalf("took a chat from another workspace: %+v", windows)
			}
			if ids := liveBridgeIDs(t); !slices.Equal(ids, []string{bridge.id}) {
				t.Fatalf("started a second bridge: %v", ids)
			}
		})
	}
}

func TestWindowRecoveryKeepsSkippedWindows(t *testing.T) {
	_, saved := startSurvivingChat(t)
	// Another start holds the session, so Restore skips the only window.
	release, err := lockAcpSessionStart(t.Context(), recoveryTestProvider, "chat")
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	if err := writeSessionPIDFile("work", os.Getpid()); err != nil {
		t.Fatal(err)
	}
	if err := saved.save(recoveryDirectory()); err != nil {
		t.Fatal(err)
	}
	checkpoint := func() []recoveryWindow {
		r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename("work"))
		if r == nil {
			return nil
		}
		return r.Windows
	}
	start := func(restore *serverRestore, adopt bool) *muxServer {
		t.Helper()
		s := newMuxServer("work")
		t.Cleanup(s.close)
		if adopt {
			s.adoptUnrestoredWindows()
		}
		if err := s.restoreOrCreateInitialWindow(restore, createWindowOptions{args: []string{"/bin/sleep", "60"}}); err != nil {
			t.Fatal(err)
		}
		s.startRecoveryWriter()
		waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
			windows := checkpoint()
			return len(windows) == 2 && windows[1].NativeAcpBridgeID == ""
		}, func() { t.Fatalf("skipped chat left the checkpoint: %+v", checkpoint()) })
		return s
	}
	server := start(saved.restore(), false)
	kept := checkpoint()[0]
	if !kept.Unrestored || kept.ID != "@4" || kept.Active || kept.NativeAcpBridgeID != saved.Windows[0].NativeAcpBridgeID ||
		kept.NativeAcpSessionID != "chat" || kept.Cwd != saved.Windows[0].Cwd {
		t.Fatalf("lost the skipped chat's identity: %+v", kept)
	}
	// Clients learn about it from the greeting.
	client, conn := net.Pipe()
	go server.handleConnection(conn)
	if err := json.NewEncoder(client).Encode(controlMessage{Role: "control"}); err != nil {
		t.Fatal(err)
	}
	var hello controlResponse
	if err := json.NewDecoder(client).Decode(&hello); err != nil || hello.UnrestoredWindows != 1 {
		t.Fatalf("skipped chat not reported: %+v, %v", hello, err)
	}
	_ = client.Close()

	// A live upgrade snapshots open windows only, but keeps the entry.
	restore := restoreFromWindowSnapshots(server.snapshots())
	server.handleControlRequest(&controlClient{}, controlMessage{Type: "shutdown", KeepRecovery: true})
	server.close()
	upgraded := start(restore, true)

	// The last window's exit does not discard a chat that never came back.
	upgraded.markWindowClosed(upgraded.snapshots()[0].ID)
	upgraded.close()
	if windows := checkpoint(); len(windows) != 1 || !windows[0].Unrestored {
		t.Fatalf("closing the fallback shell lost the chat: %+v", windows)
	}

	// Opening the chat another way replaces its entry for good.
	reopened := start(saved.restore(), false)
	reopened.mu.Lock()
	reopened.windows = append(reopened.windows, &muxWindow{id: "@9", nativeAcpBridgeID: "0123456789abcdef0123456789abcdef",
		nativeAcpProviderID: recoveryTestProvider, nativeAcpSessionID: "chat", nativeAcpDefaultStore: true})
	windows := reopened.recoveryWindowsLocked()
	reopened.windows = reopened.windows[:1]
	left := len(reopened.unrestoredWindowsLocked())
	reopened.mu.Unlock()
	if len(windows) != 2 || windows[1].ID != "@9" || left != 0 {
		t.Fatalf("reopened chat saved twice: %+v, %d left", windows, left)
	}

	// Stopping the workspace on purpose discards everything.
	reopened.close()
	killed := start(saved.restore(), false)
	killed.handleControlRequest(&controlClient{}, controlMessage{Type: "shutdown"})
	killed.close()
	if windows := checkpoint(); windows != nil {
		t.Fatalf("kill-workspace kept %+v", windows)
	}
}

func TestWindowRecoveryReportsSkippedWindows(t *testing.T) {
	for count, want := range map[int]string{1: "restore 1 window.", 3: "restore 3 windows."} {
		var out strings.Builder
		reportUnrestoredWindows(strings.NewReader("\n"), &out, count, count == 1)
		if !strings.Contains(out.String(), want) || strings.Contains(out.String(), "Press Enter") != (count == 1) {
			t.Fatalf("unexpected report: %q", out.String())
		}
	}
}

func TestWindowRecoveryRechecksOwnersForEachChat(t *testing.T) {
	bridge, _ := startSurvivingChat(t)
	other := newMuxServer("other")
	path, err := socketPath("other")
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go other.handleConnection(conn)
		}
	}()
	server, recovery := newMuxServer("work"), &nativeRecovery{}
	if owned, err := server.bridgesOwnedElsewhere(recovery); err != nil || owned[bridge.id] {
		t.Fatalf("unexpected owner: %v, %v", owned, err)
	}
	// The other workspace opens the chat while Restore is still running.
	other.mu.Lock()
	other.windows = []*muxWindow{{id: "@1", nativeAcpBridgeID: bridge.id}}
	other.mu.Unlock()
	if owned, err := server.bridgesOwnedElsewhere(recovery); err != nil || !owned[bridge.id] {
		t.Fatalf("missed the new owner: %v, %v", owned, err)
	}
}

func TestWindowRecoveryRetiresOnlyTheReopenedConversation(t *testing.T) {
	const bridgeID, otherID = "0123456789abcdef0123456789abcdef", "1123456789abcdef0123456789abcdef"
	chat := recoveryWindow{NativeAcpBridgeID: bridgeID, NativeAcpProviderID: recoveryTestProvider, NativeAcpSessionID: "chat"}
	cli := recoveryWindow{AgentTool: "codex", AgentSessionID: "chat"}
	native := func(id, session string, defaultStore bool) *muxWindow {
		return &muxWindow{nativeAcpBridgeID: id, nativeAcpProviderID: recoveryTestProvider,
			nativeAcpSessionID: session, nativeAcpDefaultStore: defaultStore}
	}
	terminal := &muxWindow{agentTool: "codex", agentToolConfirmed: true, agentSessionID: "chat", foregroundCommand: "codex"}
	exited := &muxWindow{agentTool: "codex", agentToolConfirmed: true, agentSessionID: "chat", foregroundCommand: "zsh"}
	for name, tc := range map[string]struct {
		saved  recoveryWindow
		window *muxWindow
		want   bool
	}{
		"same store":             {chat, native(otherID, "chat", true), true},
		"same bridge":            {chat, native(bridgeID, "chat", false), true},
		"another profile":        {chat, native(otherID, "chat", false), false},
		"another chat":           {chat, native(otherID, "next", true), false},
		"chat opened in the CLI": {chat, terminal, true},
		"CLI opened as a chat":   {cli, native(otherID, "chat", true), true},
		"CLI in another profile": {cli, native(otherID, "chat", false), false},
		"CLI in the CLI":         {cli, terminal, true},
		"shell of an exited CLI": {chat, exited, false},
		"shell":                  {recoveryWindow{Name: "shell"}, &muxWindow{name: "shell"}, false},
	} {
		if got := tc.saved.reopenedInLocked(tc.window); got != tc.want {
			t.Errorf("%s: reopened = %t, want %t", name, got, tc.want)
		}
	}
}

func TestWindowRecoveryKeepsLayoutAroundSkippedWindows(t *testing.T) {
	open := func(ids ...string) (windows []recoveryWindow) {
		for _, id := range ids {
			windows = append(windows, recoveryWindow{ID: id})
		}
		return windows
	}
	skipped := []recoveryWindow{
		{ID: "@2", Preceding: []string{"@1"}},
		{ID: "@3", Preceding: []string{"@1", "@2"}},
		{ID: "@5", Preceding: []string{"@1", "@2", "@3", "@4"}},
	}
	for want, windows := range map[string][]recoveryWindow{
		"@1 @2 @3 @4 @5 @6": open("@1", "@4", "@6"),
		"@2 @3 @4 @5":       open("@4"), // @1 was closed since
		"@2 @3 @5 @7":       open("@7"), // only a new shell is open
		"@4 @5 @1 @2 @3":    open("@4", "@1"),
	} {
		var got []string
		for _, w := range mergeUnrestoredWindows(windows, skipped) {
			got = append(got, w.ID)
		}
		if strings.Join(got, " ") != want {
			t.Errorf("layout = %v, want %s", got, want)
		}
	}
}

func TestWindowRecoveryRefusesWhileAnotherWorkspaceHasNoSocket(t *testing.T) {
	bridge, saved := startSurvivingChat(t)
	// A live server whose socket was unlinked and is not back yet.
	owner := exec.Command("/bin/sh")
	owner.Args = []string{"/opt/monkeymux", "-c", "read wait"}
	stdin, err := owner.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := owner.Start(); err != nil {
		t.Fatal(err)
	}
	stopped := false
	stop := func() {
		if !stopped {
			stopped = true
			_ = stdin.Close()
			_ = owner.Wait()
		}
	}
	defer stop()
	if err := writeSessionPIDFile("other", owner.Process.Pid); err != nil {
		t.Fatal(err)
	}
	server := newMuxServer("work")
	defer server.close()
	state := saved.restore().Windows[0]
	if server.reattachable(t.Context(), state, &nativeRecovery{}) {
		t.Fatal("ignored a live workspace without a socket")
	}
	// The record of a stopped server owns nothing.
	stop()
	if !server.reattachable(t.Context(), state, &nativeRecovery{}) {
		t.Fatalf("a stale process record blocked chat %s", bridge.id)
	}
}
