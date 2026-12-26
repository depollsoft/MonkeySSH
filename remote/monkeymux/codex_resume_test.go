package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

type codexShutdownTestProcess struct {
	muxProcess
	started chan<- time.Time
	release <-chan struct{}
}

// Windows probes the pane PID while capturing shutdown process groups.
func (p codexShutdownTestProcess) Pid() int { return 0 }

func (p codexShutdownTestProcess) Hangup() {}

func (p codexShutdownTestProcess) shutdownCodex(_ *muxWindow, deadline time.Time) {
	p.started <- deadline
	<-p.release
}

func TestCodexShutdownSelectsInteractiveWindow(t *testing.T) {
	t.Parallel()
	started := make(chan time.Time, 1)
	release := make(chan struct{})
	close(release)
	window := &muxWindow{foregroundCommand: "codex",
		proc: codexShutdownTestProcess{started: started, release: release}}
	server := &muxServer{windows: []*muxWindow{window}}
	server.close()
	select {
	case <-started:
	default:
		t.Fatal("interactive Codex window did not get graceful teardown")
	}
}

func TestCodexShutdownWindowsShareBudget(t *testing.T) {
	t.Parallel()
	started := make(chan time.Time, 8)
	release := make(chan struct{})
	server := &muxServer{}
	for i := 0; i < cap(started); i++ {
		server.windows = append(server.windows, &muxWindow{agentTool: "codex",
			proc: codexShutdownTestProcess{started: started, release: release}})
	}
	done := make(chan struct{})
	go func() { server.close(); close(done) }()
	t.Cleanup(func() { close(release); <-done })
	var deadline time.Time
	for range cap(started) {
		select {
		case current := <-started:
			if !deadline.IsZero() && !current.Equal(deadline) {
				t.Fatal("windows got separate teardown budgets")
			}
			deadline = current
		case <-time.After(time.Second):
			t.Fatal("teardown waited for one window before starting the next")
		}
	}
}

func TestCodexResumeLockGate(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name       string
		clearAfter time.Duration
		want       time.Duration
	}{
		{"absent", 0, 0},
		{"released", 150 * time.Millisecond, 150 * time.Millisecond},
		{"held", time.Hour, codexResumeLockWait},
	} {
		t.Run(tc.name, func(t *testing.T) {
			start := time.Unix(0, 0)
			now := start
			waitForCodexSessionLock(func() bool { return now.Sub(start) < tc.clearAfter },
				codexResumeLockWait, func() time.Time { return now },
				func(delay time.Duration) { now = now.Add(delay) })
			if elapsed := now.Sub(start); elapsed != tc.want {
				t.Fatalf("wait = %v, want %v", elapsed, tc.want)
			}
		})
	}
}

func TestCodexSessionLockPathRejectsTraversal(t *testing.T) {
	t.Parallel()
	for _, id := range []string{"", ".", "..", "../outside", `..\outside`, "C:outside", "bad\x00id"} {
		if path := codexSessionLockPath(t.TempDir(), id); path != "" {
			t.Errorf("accepted session ID %q: %q", id, path)
		}
	}
}

func TestCodexSessionLockProbeDoesNotCreateOrRemoveFiles(t *testing.T) {
	t.Parallel()
	path := codexSessionLockPath(t.TempDir(), "session-id")
	if codexSessionLockHeld(path) {
		t.Fatal("absent lock reported held")
	}
	if _, err := os.Stat(filepath.Dir(path)); !os.IsNotExist(err) {
		t.Fatalf("probe created lock directory: %v", err)
	}
	writeTestFile(t, path, "untouched")
	if codexSessionLockHeld(path) {
		t.Fatal("unlocked leftover file reported held")
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "untouched" {
		t.Fatalf("probe modified lock: %q, %v", data, err)
	}
}

// A lock the shared app-server would hold must read as held, block the resume
// gate, and let it through once the lock is dropped.
func TestCodexSessionGateWaitsForHeldFile(t *testing.T) {
	for _, customHome := range []bool{false, true} {
		t.Run(map[bool]string{false: "default-home", true: "custom-home"}[customHome], func(t *testing.T) {
			home := t.TempDir()
			setTestHomeDir(t, home)
			t.Setenv("CODEX_HOME", "")
			codexHome := filepath.Join(home, ".codex")
			if customHome {
				codexHome = filepath.Join(home, "custom")
				t.Setenv("CODEX_HOME", codexHome)
			}
			path := codexSessionLockPath(codexHome, "session-id")
			if path == "" {
				t.Fatal("empty lock path")
			}
			if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
				t.Fatal(err)
			}
			file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			unlock := lockCodexTestSession(t, file)
			if !codexSessionLockHeld(path) {
				t.Fatal("held lock reported free")
			}

			done := make(chan struct{})
			go func() { waitForCodexSession("session-id"); close(done) }()
			select {
			case <-done:
				t.Fatal("gate passed a held lock")
			case <-time.After(100 * time.Millisecond):
			}

			unlock()
			awaitSignal(t, done, time.Second, "gate did not notice released lock")
			if codexSessionLockHeld(path) {
				t.Fatal("released lock reported held")
			}
		})
	}
}
