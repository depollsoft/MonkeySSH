//go:build windows

package main

import (
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

// An app that reconnects attaches to every chat at once, and each bridge saves
// the shared policy before it answers. A save that failed refused the attach.
func TestOrchestratorPolicySavedByManyBridgesAtOnce(t *testing.T) {
	dir := t.TempDir()
	const bridges = 13
	for range 5 {
		start := make(chan struct{})
		errs := make([]error, bridges)
		var wg sync.WaitGroup
		for i := range bridges {
			wg.Go(func() {
				<-start
				errs[i] = persistOrchestratorPolicy(dir, true, false)
			})
		}
		close(start)
		wg.Wait()
		if err := errors.Join(errs...); err != nil {
			t.Fatalf("save the policy: %v", err)
		}
	}
	if policy, err := loadOrchestratorMcpPolicy(dir); err != nil || !policy.Enabled {
		t.Fatalf("policy = %+v, %v; want it enabled", policy, err)
	}
}

func TestReplaceFileWaitsForAnOpenFile(t *testing.T) {
	dir := t.TempDir()
	if err := persistOrchestratorPolicy(dir, false, false); err != nil {
		t.Fatal(err)
	}
	name, err := windows.UTF16PtrFromString(filepath.Join(dir, orchestratorMcpPolicyFileName))
	if err != nil {
		t.Fatal(err)
	}
	open := func() windows.Handle {
		t.Helper()
		handle, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ,
			nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
		if err != nil {
			t.Fatal(err)
		}
		return handle
	}

	released := open()
	time.AfterFunc(150*time.Millisecond, func() { _ = windows.CloseHandle(released) })
	if err := persistOrchestratorPolicy(dir, true, false); err != nil {
		t.Fatalf("save the policy once the file is closed: %v", err)
	}
	if policy, err := loadOrchestratorMcpPolicy(dir); err != nil || !policy.Enabled {
		t.Fatalf("policy = %+v, %v; want it enabled", policy, err)
	}

	// A file that stays open is still an error, not a hang.
	kept := open()
	defer func() { _ = windows.CloseHandle(kept) }()
	temp := filepath.Join(dir, "temp")
	if err := os.WriteFile(temp, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, orchestratorMcpPolicyFileName)
	if err := replaceFileWithin(temp, path, 100*time.Millisecond); !errors.Is(err, windows.ERROR_ACCESS_DENIED) &&
		!errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
		t.Fatalf("replace a file that stays open: %v", err)
	}
}
