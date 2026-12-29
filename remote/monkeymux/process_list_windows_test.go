//go:build windows

package main

import (
	"encoding/binary"
	"fmt"
	"maps"
	"math/rand"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
)

type basicProcessQuery = func(class int32, buffer unsafe.Pointer, size uint32, used *uint32) error

// useBasicProcessQuery replaces the kernel's answer. It returns how often the
// kernel and Toolhelp have been asked since, where Toolhelp has one process.
func useBasicProcessQuery(t *testing.T, query basicProcessQuery) (queries, snapshots *int) {
	t.Helper()
	queries, snapshots = new(int), new(int)
	originalQuery, originalToolhelp, originalRefused := queryBasicProcesses, toolhelpProcessTable, basicProcessTableRefused.Load()
	t.Cleanup(func() {
		queryBasicProcesses, toolhelpProcessTable = originalQuery, originalToolhelp
		basicProcessTableRefused.Store(originalRefused)
	})
	basicProcessTableRefused.Store(false)
	queryBasicProcesses = func(class int32, buffer unsafe.Pointer, size uint32, used *uint32) error {
		*queries++
		return query(class, buffer, size, used)
	}
	toolhelpProcessTable = func() map[int]processInfo {
		*snapshots++
		return map[int]processInfo{1: {pid: 1, comm: "from toolhelp"}}
	}
	return queries, snapshots
}

func toolhelpAnswered(processes map[int]processInfo) bool {
	return len(processes) == 1 && processes[1].comm == "from toolhelp"
}

// answerProcesses is a kernel that has these processes. It writes the documented
// layout by its offsets rather than through basicProcessEntry.
func answerProcesses(processes ...processInfo) basicProcessQuery {
	return func(_ int32, buffer unsafe.Pointer, size uint32, used *uint32) error {
		names := make([][]uint16, len(processes))
		*used = 0
		for i, process := range processes {
			names[i] = utf16.Encode([]rune(process.comm))
			*used += basicProcessTestStep(process.comm)
		}
		if *used > size {
			return windows.STATUS_INFO_LENGTH_MISMATCH
		}
		list := unsafe.Slice((*byte)(buffer), size)
		offset := uint32(0)
		for i, process := range processes {
			entry, step := list[offset:], basicProcessTestStep(process.comm)
			if i < len(processes)-1 {
				binary.LittleEndian.PutUint32(entry, step)
			}
			binary.LittleEndian.PutUint64(entry[8:], uint64(process.pid))
			binary.LittleEndian.PutUint64(entry[16:], uint64(process.ppid))
			binary.LittleEndian.PutUint64(entry[24:], ^uint64(i))
			if len(names[i]) > 0 {
				binary.LittleEndian.PutUint16(entry[32:], uint16(2*len(names[i])))
				binary.LittleEndian.PutUint16(entry[34:], uint16(2*len(names[i])+2))
				binary.LittleEndian.PutUint64(entry[40:], uint64(uintptr(buffer))+uint64(offset)+48)
				for j, unit := range names[i] {
					binary.LittleEndian.PutUint16(entry[48+2*j:], unit)
				}
			}
			offset += step
		}
		return nil
	}
}

// basicProcessTestStep is the size of an entry and its name, which ends in a
// zero and is padded to 8 bytes.
func basicProcessTestStep(name string) uint32 {
	if name == "" {
		return 48
	}
	return (48 + 2*uint32(len(utf16.Encode([]rune(name)))) + 2 + 7) &^ 7
}

func ownProcessForTest() processInfo {
	return processInfo{pid: os.Getpid(), ppid: ownParentPID(), comm: "own.exe"}
}

func hiddenCommandForTest(name string, args ...string) *exec.Cmd {
	cmd := exec.Command(name, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.DETACHED_PROCESS}
	return cmd
}

// sameToolhelpName allows for Toolhelp's limit of 130 characters.
func sameToolhelpName(toolhelp, basic string) bool {
	return toolhelp == basic ||
		len(utf16.Encode([]rune(toolhelp))) == 130 && strings.HasPrefix(basic, toolhelp)
}

func TestBasicProcessTableMatchesToolhelp(t *testing.T) {
	var needed uint32
	if err := windows.NtQuerySystemInformation(systemBasicProcessInformation, nil, 0, &needed); err == windows.STATUS_INVALID_INFO_CLASS {
		t.Skip("this Windows has no basic process list")
	}
	if want := os.Getppid(); ownParentPID() != want {
		t.Fatalf("own parent = %d, Toolhelp has %d", ownParentPID(), want)
	}
	_, snapshots := useBasicProcessQuery(t, queryBasicProcesses)

	// A process that ended while its handle is still held is in neither list.
	ended := hiddenCommandForTest("cmd.exe", "/c", "exit")
	if err := ended.Start(); err != nil {
		t.Fatal(err)
	}
	defer ended.Wait()
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		if _, listed := readToolhelpProcessTable()[ended.Process.Pid]; !listed {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the test's process did not end")
		}
	}

	// Processes start and end meanwhile.
	stop := make(chan struct{})
	var churn sync.WaitGroup
	defer churn.Wait()
	defer close(stop)
	for range 4 {
		churn.Go(func() {
			for {
				select {
				case <-stop:
					return
				default:
					_ = hiddenCommandForTest("cmd.exe", "/c", "exit").Run()
				}
			}
		})
	}
	compared := 0
	for range 20 {
		before, basic, after := readToolhelpProcessTable(), readProcessTable(), readToolhelpProcessTable()
		if before == nil || after == nil {
			t.Fatal("Toolhelp has no list")
		}
		for pid, want := range before {
			// The next short-lived child can get the pid of the one before it.
			if after[pid] != want || want.ppid == os.Getpid() {
				continue
			}
			compared++
			got, listed := basic[pid]
			if !listed || got.pid != pid || got.ppid != want.ppid || got.pgid != want.pgid ||
				!sameToolhelpName(want.comm, got.comm) || got.args != got.comm {
				t.Errorf("pid %d: got %+v (listed: %v), Toolhelp has %+v", pid, got, listed, want)
			}
		}
		if _, listed := basic[ended.Process.Pid]; listed {
			t.Errorf("a process that ended is listed: %+v", basic[ended.Process.Pid])
		}
	}
	if compared < 20 {
		t.Fatalf("compared only %d processes", compared)
	}
	if *snapshots != 0 || basicProcessTableRefused.Load() {
		t.Fatalf("Toolhelp was used %d times, basic list refused: %v", *snapshots, basicProcessTableRefused.Load())
	}
}

func TestBasicProcessTableReplacesToolhelp(t *testing.T) {
	own := ownProcessForTest()
	queries, snapshots := useBasicProcessQuery(t, answerProcesses(
		processInfo{},
		own,
		processInfo{pid: 40, ppid: 4, comm: "naïve 猿 🐒.exe"},
		processInfo{pid: 44, ppid: 40},
		processInfo{pid: 48, ppid: 4, comm: "ended.exe"},
		processInfo{pid: 48, ppid: 40, comm: "started.exe"}, // reused while listing
	))
	want := map[int]processInfo{
		0:       {comm: "[System Process]", args: "[System Process]"},
		own.pid: {pid: own.pid, ppid: own.ppid, pgid: own.ppid, comm: "own.exe", args: "own.exe"},
		40:      {pid: 40, ppid: 4, pgid: 4, comm: "naïve 猿 🐒.exe", args: "naïve 猿 🐒.exe"},
		44:      {pid: 44, ppid: 40, pgid: 40},
		48:      {pid: 48, ppid: 40, pgid: 40, comm: "started.exe", args: "started.exe"},
	}
	for range 2 {
		if got := readProcessTable(); !maps.Equal(got, want) {
			t.Fatalf("processes = %+v, want %+v", got, want)
		}
	}
	if *queries != 2 || *snapshots != 0 {
		t.Fatalf("2 lists took %d queries and %d Toolhelp snapshots", *queries, *snapshots)
	}
}

func TestProcessTableFallsBackToToolhelp(t *testing.T) {
	own, parent := ownProcessForTest(), processInfo{pid: ownParentPID(), ppid: 4, comm: "parent.exe"}
	child, last := processInfo{pid: 1_000_000, ppid: own.pid, comm: "child.exe"}, processInfo{pid: 1_000_004, ppid: 4, comm: "last.exe"}
	wrongParent, noName := own, own
	wrongParent.ppid++
	noName.comm = ""
	// change alters the bytes of a good list. This process comes second in it,
	// so that a damaged first entry does not hide it.
	ownEntry := basicProcessTestStep(parent.comm)
	toLast := basicProcessTestStep(own.comm) + basicProcessTestStep(child.comm)
	change := func(change func(list []byte, used *uint32)) basicProcessQuery {
		return func(class int32, buffer unsafe.Pointer, size uint32, used *uint32) error {
			err := answerProcesses(parent, own, child, last)(class, buffer, size, used)
			change(unsafe.Slice((*byte)(buffer), size), used)
			return err
		}
	}
	for _, tc := range []struct {
		name  string
		query basicProcessQuery
		// queries is how often two lists ask the kernel.
		queries int
	}{
		{"unknown to this Windows", func(_ int32, buffer unsafe.Pointer, size uint32, used *uint32) error {
			return windows.NtQuerySystemInformation(100_000, buffer, size, used)
		}, 1},
		{"no own process", answerProcesses(parent), 1},
		{"wrong own parent", answerProcesses(wrongParent, parent), 1},
		{"no own name", answerProcesses(noName, parent), 1},
		{"nothing written", func(int32, unsafe.Pointer, uint32, *uint32) error { return nil }, 1},
		{"cut short", change(func(list []byte, _ *uint32) { clear(list[ownEntry : ownEntry+4]) }), 1},
		{"child left out", change(func(list []byte, _ *uint32) {
			binary.LittleEndian.PutUint32(list[ownEntry:], toLast)
		}), 1},
		{"cut short with the last name", change(func(list []byte, _ *uint32) {
			entry := list[ownEntry:]
			clear(entry[:4])
			copy(entry[32:36], entry[toLast+32:])
			binary.LittleEndian.PutUint64(entry[40:], binary.LittleEndian.Uint64(entry[40:])+uint64(toLast))
		}), 1},
		{"longer than the buffer", change(func(list []byte, used *uint32) { *used = uint32(len(list)) + 8 }), 1},
		{"last entry outside", change(func(_ []byte, used *uint32) { *used -= 40 }), 1},
		{"last name outside", change(func(_ []byte, used *uint32) { *used -= 16 }), 1},
		{"name outside", change(func(list []byte, _ *uint32) { list[47] = 1 }), 1},
		{"name before the buffer", change(func(list []byte, _ *uint32) { clear(list[40:48]) }), 1},
		{"name at an odd address", change(func(list []byte, _ *uint32) { list[40]++ }), 1},
		{"name longer than its limit", change(func(list []byte, _ *uint32) { list[34] = 2 }), 1},
		{"odd name length", change(func(list []byte, _ *uint32) { list[32]-- }), 1},
		{"pid of 33 bits", change(func(list []byte, _ *uint32) { list[12] = 1 }), 1},
		{"parent pid of 33 bits", change(func(list []byte, _ *uint32) { list[20] = 1 }), 1},
		{"unaligned step", change(func(list []byte, _ *uint32) { list[0] += 4 }), 1},
		{"short step", change(func(list []byte, _ *uint32) { list[0] = 40 }), 1},
		{"step back to the start", change(func(list []byte, _ *uint32) { binary.LittleEndian.PutUint32(list[ownEntry:], -ownEntry) }), 1},
		{"denied", func(int32, unsafe.Pointer, uint32, *uint32) error { return windows.STATUS_ACCESS_DENIED }, 2},
		{"never large enough", func(_ int32, _ unsafe.Pointer, size uint32, used *uint32) error {
			*used = size + 8
			return windows.STATUS_INFO_LENGTH_MISMATCH
		}, 8},
		{"far too large", func(_ int32, _ unsafe.Pointer, _ uint32, used *uint32) error {
			*used = 1 << 30
			return windows.STATUS_INFO_LENGTH_MISMATCH
		}, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			queries, snapshots := useBasicProcessQuery(t, tc.query)
			for range 2 {
				if got := readProcessTable(); !toolhelpAnswered(got) {
					t.Fatalf("processes = %+v, want Toolhelp's", got)
				}
			}
			if *queries != tc.queries || *snapshots != 2 {
				t.Fatalf("2 lists took %d queries and %d Toolhelp snapshots, want %d and 2", *queries, *snapshots, tc.queries)
			}
		})
	}
}

// Other answers of the same call must not pass for a process list.
func TestBasicProcessTableRefusesOtherAnswers(t *testing.T) {
	for _, class := range []int32{0, 2, 3, 5, 8, 23, 33, 37, 45, 103, 253} { // the documented ones
		t.Run(fmt.Sprint(class), func(t *testing.T) {
			useBasicProcessQuery(t, func(_ int32, buffer unsafe.Pointer, size uint32, used *uint32) error {
				err := windows.NtQuerySystemInformation(class, buffer, size, used)
				if err == windows.STATUS_INFO_LENGTH_MISMATCH && *used > 0 && *used < size {
					// Some classes want exactly their own size.
					err = windows.NtQuerySystemInformation(class, buffer, *used, used)
				}
				return err
			})
			if got := readProcessTable(); !toolhelpAnswered(got) {
				t.Fatalf("took class %d for a list of %d processes", class, len(got))
			}
		})
	}
}

func TestBasicProcessTableGrowsItsBuffer(t *testing.T) {
	processes := []processInfo{ownProcessForTest()}
	for i := range 3000 {
		processes = append(processes, processInfo{pid: 1_000_000 + 4*i, ppid: 4, comm: fmt.Sprintf("worker-%d.exe", i)})
	}
	attempts := 0
	queries, snapshots := useBasicProcessQuery(t, func(class int32, buffer unsafe.Pointer, size uint32, used *uint32) error {
		// 500 more processes, more than the slack holds, start before the second attempt.
		attempts++
		return answerProcesses(processes[:min(2001+500*attempts, len(processes))]...)(class, buffer, size, used)
	})
	if got := readProcessTable(); len(got) != len(processes) {
		t.Fatalf("listed %d of %d processes", len(got), len(processes))
	}
	if *queries != 3 || *snapshots != 0 {
		t.Fatalf("took %d queries and %d Toolhelp snapshots, want 3 and 0", *queries, *snapshots)
	}
}

// A damaged list may still look like a list, but reading it never fails.
func TestParseBasicProcessTableSurvivesDamage(t *testing.T) {
	processes := []processInfo{{}, ownProcessForTest()}
	for i := range 10 {
		processes = append(processes, processInfo{pid: 100 + 4*i, ppid: 4, comm: strings.Repeat("x", i)})
	}
	good := make([]uint64, 256)
	var used uint32
	if err := answerProcesses(processes...)(systemBasicProcessInformation, unsafe.Pointer(&good[0]), 2048, &used); err != nil {
		t.Fatal(err)
	}
	if got := parseBasicProcessTable(good, used); len(got) != len(processes) {
		t.Fatalf("listed %d of %d processes", len(got), len(processes))
	}
	if got := parseBasicProcessTable(good[:used/8-1], used); got != nil {
		t.Fatalf("read beyond the buffer: %+v", got)
	}
	random := rand.New(rand.NewSource(1))
	// The names' addresses lead into good, so the damage is done there.
	undamaged := append([]uint64(nil), good...)
	refused := 0
	for i := range 100_000 {
		copy(good, undamaged)
		size := used
		for range 1 + random.Intn(3) {
			good[random.Intn(int(used/8))] ^= 1 << random.Intn(64)
		}
		switch i % 4 {
		case 0:
			size = uint32(random.Intn(len(good)*8 + 64))
		case 1:
			for j := range good {
				good[j] = random.Uint64() >> random.Intn(64)
			}
		}
		if parseBasicProcessTable(good, size) == nil {
			refused++
		}
	}
	if refused == 0 || refused == 100_000 {
		t.Fatalf("refused %d of 100000 damaged lists", refused)
	}
}
