//go:build windows

package main

import (
	"math"
	"os"
	"sync"
	"sync/atomic"
	"unsafe"

	"golang.org/x/sys/windows"
)

// systemBasicProcessInformation asks Windows for the pid, parent and image name
// of every process and nothing else, which costs far less than a Toolhelp
// snapshot. Microsoft documents it from build 26100.4770 on (Windows 11 24H2
// and Windows Server 2025). Older versions refuse it.
// https://learn.microsoft.com/en-us/windows/win32/api/winternl/nf-winternl-ntquerysysteminformation
const systemBasicProcessInformation = 252

const (
	// 64 KB hold about 850 processes.
	basicProcessBufferSize  = 64 << 10
	basicProcessBufferSlack = 16 << 10
	basicProcessBufferLimit = 16 << 20
)

// basicProcessEntry is SYSTEM_BASICPROCESS_INFORMATION of winternl.h in a 64-bit
// process. The address of the name is not a Go pointer, because it proves
// nothing until parseBasicProcessTable has checked it.
type basicProcessEntry struct {
	next       uint32
	pid        uintptr
	ppid       uintptr
	_          uint64 // sequence number
	nameLength uint16 // in bytes
	nameLimit  uint16
	name       uintptr
}

const basicProcessEntrySize = 48

var (
	queryBasicProcesses  = windows.NtQuerySystemInformation
	toolhelpProcessTable = readToolhelpProcessTable
	// basicProcessTableRefused is set once this Windows does not know the query
	// or has answered it with something that is not a process list.
	basicProcessTableRefused atomic.Bool
)

// ownParentPID is this process's parent, or -1 if Windows does not say. It is
// not os.Getppid, which takes a Toolhelp snapshot of every process.
var ownParentPID = sync.OnceValue(func() int {
	var info windows.PROCESS_BASIC_INFORMATION
	if err := windows.NtQueryInformationProcess(
		windows.CurrentProcess(),
		windows.ProcessBasicInformation,
		unsafe.Pointer(&info),
		uint32(unsafe.Sizeof(info)),
		nil,
	); err != nil {
		return -1
	}
	return int(info.InheritedFromUniqueProcessId)
})

// readBasicProcessTable lists every process with systemBasicProcessInformation,
// or returns nil if that did not produce a list that can be trusted. Programs
// are terminated, and agents marked as ended, on the strength of this list.
func readBasicProcessTable() map[int]processInfo {
	if basicProcessTableRefused.Load() || unsafe.Sizeof(basicProcessEntry{}) != basicProcessEntrySize {
		return nil
	}
	size := uint32(basicProcessBufferSize)
	for attempt := 0; attempt < 4 && size <= basicProcessBufferLimit; attempt++ {
		// The answer holds addresses inside the buffer, so the buffer has to be
		// on the heap: a stack can move. It is, because its size is not a
		// constant and its address goes to a function variable.
		buffer := make([]uint64, size/8)
		var used uint32
		switch queryBasicProcesses(systemBasicProcessInformation, unsafe.Pointer(&buffer[0]), size, &used) {
		case nil:
			processes := parseBasicProcessTable(buffer, used)
			if own := processes[os.Getpid()]; own.comm != "" && own.ppid == ownParentPID() {
				return processes
			}
			basicProcessTableRefused.Store(true)
			return nil
		case windows.STATUS_INFO_LENGTH_MISMATCH:
			// More processes can start before the next attempt.
			size = (max(size, used) + basicProcessBufferSlack) &^ 7
		case windows.STATUS_INVALID_INFO_CLASS:
			basicProcessTableRefused.Store(true)
			return nil
		default:
			return nil
		}
	}
	return nil
}

// parseBasicProcessTable reads the list in the first used bytes of buffer. It
// returns nil if any part of it is damaged, since the rest would then be a
// partial list.
func parseBasicProcessTable(buffer []uint64, used uint32) map[int]processInfo {
	if used < basicProcessEntrySize || uint64(used) > uint64(len(buffer))*8 {
		return nil
	}
	base := uintptr(unsafe.Pointer(&buffer[0]))
	characters := unsafe.Slice((*uint16)(unsafe.Pointer(&buffer[0])), used/2)
	processes := map[int]processInfo{}
	for offset := uint32(0); offset <= used-basicProcessEntrySize; {
		entry := (*basicProcessEntry)(unsafe.Pointer(&buffer[offset/8]))
		if entry.pid > math.MaxUint32 || entry.ppid > math.MaxUint32 ||
			entry.nameLength%2 != 0 || entry.nameLength > entry.nameLimit {
			return nil
		}
		end := offset + basicProcessEntrySize
		comm := ""
		if entry.nameLength > 0 {
			start, length := entry.name-base, uintptr(entry.nameLength)
			if entry.name < base || start%2 != 0 || start > uintptr(used) || length > uintptr(used)-start {
				return nil
			}
			comm = windows.UTF16ToString(characters[start/2 : (start+length)/2])
			end = max(end, uint32(start+length))
		}
		if entry.pid == 0 {
			comm = "[System Process]" // as Toolhelp calls it
		}
		processes[int(entry.pid)] = processInfo{
			pid:  int(entry.pid),
			ppid: int(entry.ppid),
			pgid: int(entry.ppid),
			comm: comm,
			args: comm,
		}
		following := used
		if entry.next != 0 {
			if entry.next%8 != 0 || entry.next > used-offset {
				return nil
			}
			following = offset + entry.next
		}
		// The next entry, or the end of the list, comes right after the name.
		// Room for another entry in between means that one was left out.
		if following < end || following-end >= basicProcessEntrySize {
			return nil
		}
		if entry.next == 0 {
			return processes
		}
		offset = following
	}
	return nil
}
