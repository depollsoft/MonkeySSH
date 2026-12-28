//go:build windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"slices"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// TestProcessEndTime only reports numbers. Go asks Windows for a notice when
// the PC wakes up, and some versions of Windows take 75 ms to drop that request
// when a process ends. The release build asks a second late for that reason, see
// GO_EDITS in scripts/verify_monkeymux_assets.py. This test runs without that
// change and shows whether a version of Windows is slow, also in the CI summary.
func TestProcessEndTime(t *testing.T) {
	if os.Getenv("MONKEYMUX_TEST_END_AT_ONCE") != "" {
		return
	}
	median := func(run func() time.Duration) time.Duration {
		var times []time.Duration
		for range 9 {
			times = append(times, run())
		}
		slices.Sort(times)
		return times[len(times)/2].Round(100 * time.Microsecond)
	}
	process := func(name string, args ...string) func() time.Duration {
		return func() time.Duration {
			cmd := exec.Command(name, args...)
			cmd.Env = append(os.Environ(), "MONKEYMUX_TEST_END_AT_ONCE=1")
			start := time.Now()
			if err := cmd.Run(); err != nil {
				t.Fatal(err)
			}
			return time.Since(start)
		}
	}
	power := windows.NewLazySystemDLL("powrprof.dll")
	params := [2]uintptr{windows.NewCallback(func(_, _, _ uintptr) uintptr { return 0 })}
	drop := func() time.Duration {
		var handle uintptr
		const callFunction = 2
		if code, _, _ := power.NewProc("PowerRegisterSuspendResumeNotification").Call(
			callFunction, uintptr(unsafe.Pointer(&params)), uintptr(unsafe.Pointer(&handle)),
		); code != 0 {
			t.Skipf("Windows gives no wake notices here: error %d", code)
		}
		start := time.Now()
		_, _, _ = power.NewProc("PowerUnregisterSuspendResumeNotification").Call(handle)
		return time.Since(start)
	}
	version := windows.RtlGetVersion()
	report := fmt.Sprintf(
		"Windows %d.%d.%d: a Go program takes %v from start to end, cmd takes %v, dropping one request for wake notices takes %v",
		version.MajorVersion, version.MinorVersion, version.BuildNumber,
		median(process(os.Args[0], "-test.run=^TestProcessEndTime$")),
		median(process("cmd.exe", "/c", "exit")), median(drop),
	)
	t.Log(report)
	if path := os.Getenv("GITHUB_STEP_SUMMARY"); path != "" {
		if file, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY|os.O_CREATE, 0o600); err == nil {
			_, _ = fmt.Fprintln(file, report)
			_ = file.Close()
		}
	}
}
