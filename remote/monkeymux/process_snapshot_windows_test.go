//go:build windows

package main

import (
	"os"
	"os/exec"
	"testing"

	"golang.org/x/sys/windows"
)

func TestProcessStartTimeListsNoProcesses(t *testing.T) {
	list, lists := processTableForCommandNames, 0
	t.Cleanup(func() {
		processTableForCommandNames = list
		expireCommandProcessTable()
	})
	processTableForCommandNames = func() map[int]processInfo {
		lists++
		return list()
	}

	expireCommandProcessTable()
	if processStartTime(os.Getpid()).IsZero() {
		t.Fatal("no start time for a running process")
	}
	if lists != 0 {
		t.Fatalf("reading a start time listed all processes %d times", lists)
	}

	// Ownership checks need the image, and only the list has it.
	if inspectProcess(os.Getpid()).image == "" {
		t.Fatal("no image for a running process")
	}
	if lists != 1 {
		t.Fatalf("inspecting a process listed all processes %d times, want 1", lists)
	}
}

func TestProcessStartTimeMatchesInspectProcess(t *testing.T) {
	// An ended process keeps its pid and start time while a handle to it is open.
	child := exec.Command("cmd.exe", "/c", "exit 0")
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	ended := child.Process.Pid
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(ended))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = windows.CloseHandle(handle) })
	if err := child.Wait(); err != nil {
		t.Fatal(err)
	}

	for _, test := range []struct {
		name    string
		pid     int
		started bool
	}{
		{name: "running", pid: os.Getpid(), started: true},
		{name: "ended with an open handle", pid: ended, started: true},
		{name: "zero", pid: 0},
		{name: "negative", pid: -1},
		{name: "missing", pid: 99999999},
	} {
		t.Run(test.name, func(t *testing.T) {
			snapshot, started := inspectProcess(test.pid), processStartTime(test.pid)
			if !started.Equal(snapshot.started) {
				t.Fatalf("start time = %v, inspectProcess reports %v", started, snapshot.started)
			}
			if started.IsZero() == test.started {
				t.Fatalf("start time = %v, want one: %t", started, test.started)
			}
			if running := test.pid == os.Getpid(); snapshot.running != running {
				t.Fatalf("running = %t, want %t", snapshot.running, running)
			}
		})
	}
}
