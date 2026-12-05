//go:build windows

package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	consoleInputModeCommand   = "--internal-console-input-mode"
	consoleProcessListCommand = "--internal-console-processes"
)

// Attaching a console is process-wide. Keep one isolated, hidden reader per
// PTY, rather than launching and attaching a process for every mobile input
// batch. Each request still reads the current mode; it is never cached.
func init() {
	if len(os.Args) == 3 && os.Args[1] == consoleProcessListCommand {
		runConsoleProcessListHelper(os.Args[2])
	}
	if len(os.Args) != 3 || os.Args[1] != consoleInputModeCommand {
		return
	}
	pid, err := strconv.ParseUint(os.Args[2], 10, 32)
	if err != nil || pid == 0 {
		os.Exit(2)
	}
	kernel := windows.NewLazySystemDLL("kernel32.dll")
	_, _, _ = kernel.NewProc("FreeConsole").Call()
	attached, _, _ := kernel.NewProc("AttachConsole").Call(uintptr(pid))
	if attached == 0 {
		os.Exit(1)
	}
	input, err := windows.CreateFile(windows.StringToUTF16Ptr("CONIN$"), windows.GENERIC_READ,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, nil, windows.OPEN_EXISTING, 0, 0)
	if err != nil {
		os.Exit(1)
	}
	requests := bufio.NewReader(os.Stdin)
	for {
		if _, err := requests.ReadByte(); err != nil {
			break
		}
		var mode uint32
		if err := windows.GetConsoleMode(input, &mode); err != nil {
			break
		}
		if _, err := fmt.Fprintln(os.Stdout, mode); err != nil {
			break
		}
	}
	_ = windows.CloseHandle(input)
	_, _, _ = kernel.NewProc("FreeConsole").Call()
	os.Exit(0)
}

type consoleInputModeReader struct {
	cmd    *exec.Cmd
	pid    int
	input  io.WriteCloser
	output io.ReadCloser
	reader *bufio.Reader
}

var (
	consoleInputModeReaderPIDsMu sync.Mutex
	consoleInputModeReaderPIDs   = map[int]struct{}{}
)

func trackConsoleInputModeReaderPID(pid int) {
	if pid <= 0 {
		return
	}
	consoleInputModeReaderPIDsMu.Lock()
	consoleInputModeReaderPIDs[pid] = struct{}{}
	consoleInputModeReaderPIDsMu.Unlock()
}

func untrackConsoleInputModeReaderPID(pid int) {
	if pid <= 0 {
		return
	}
	consoleInputModeReaderPIDsMu.Lock()
	delete(consoleInputModeReaderPIDs, pid)
	consoleInputModeReaderPIDsMu.Unlock()
}

func isTrackedConsoleInputModeReaderPID(pid int) bool {
	if pid <= 0 {
		return false
	}
	consoleInputModeReaderPIDsMu.Lock()
	_, ok := consoleInputModeReaderPIDs[pid]
	consoleInputModeReaderPIDsMu.Unlock()
	return ok
}

func startConsoleInputModeReader(pid uint32) (*consoleInputModeReader, error) {
	if pid == 0 {
		return nil, fmt.Errorf("console process unavailable")
	}
	executable, err := os.Executable()
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(executable, consoleInputModeCommand, strconv.FormatUint(uint64(pid), 10))
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.DETACHED_PROCESS}
	input, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	output, err := cmd.StdoutPipe()
	if err != nil {
		_ = input.Close()
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		_ = input.Close()
		_ = output.Close()
		return nil, err
	}
	readerPID := 0
	if cmd.Process != nil {
		readerPID = cmd.Process.Pid
		trackConsoleInputModeReaderPID(readerPID)
	}
	return &consoleInputModeReader{cmd: cmd, pid: readerPID, input: input, output: output, reader: bufio.NewReader(output)}, nil
}

func (r *consoleInputModeReader) close() {
	_ = r.input.Close()
	_ = r.output.Close()
	_ = r.cmd.Process.Kill()
	_ = r.cmd.Wait()
	untrackConsoleInputModeReaderPID(r.pid)
}

func (p *winPty) closeConsoleInputModeReader() {
	p.inputModeMu.Lock()
	defer p.inputModeMu.Unlock()
	if p.inputModeReader != nil {
		p.inputModeReader.close()
		p.inputModeReader = nil
	}
}

func (p *winPty) virtualTerminalInputEnabled() (bool, error) {
	p.inputModeMu.Lock()
	defer p.inputModeMu.Unlock()
	p.mu.Lock()
	closed := p.closed
	p.mu.Unlock()
	if closed {
		return false, os.ErrClosed
	}
	if p.inputModeReader == nil {
		reader, err := startConsoleInputModeReader(p.pid)
		if err != nil {
			return false, err
		}
		p.inputModeReader = reader
	}
	reader := p.inputModeReader
	type result struct {
		vt  bool
		err error
	}
	done := make(chan result, 1)
	go func() {
		if _, err := reader.input.Write([]byte{'?'}); err != nil {
			done <- result{err: err}
			return
		}
		line, err := reader.reader.ReadString('\n')
		if err != nil {
			done <- result{err: err}
			return
		}
		mode, err := strconv.ParseUint(strings.TrimSpace(line), 10, 32)
		done <- result{vt: mode&windows.ENABLE_VIRTUAL_TERMINAL_INPUT != 0, err: err}
	}()
	timer := time.NewTimer(time.Second)
	defer timer.Stop()
	var answer result
	select {
	case answer = <-done:
	case <-timer.C:
		answer.err = fmt.Errorf("console input mode query timed out")
	}
	if answer.err != nil {
		reader.close()
		p.inputModeReader = nil
	}
	return answer.vt, answer.err
}

func runConsoleProcessListHelper(pidArg string) {
	pid, err := strconv.ParseUint(pidArg, 10, 32)
	if err != nil || pid == 0 {
		os.Exit(2)
	}
	kernel := windows.NewLazySystemDLL("kernel32.dll")
	_, _, _ = kernel.NewProc("FreeConsole").Call()
	attached, _, _ := kernel.NewProc("AttachConsole").Call(uintptr(pid))
	if attached == 0 {
		os.Exit(1)
	}
	getList := kernel.NewProc("GetConsoleProcessList")
	pids := make([]uint32, 64)
	for {
		count, _, _ := getList.Call(uintptr(unsafe.Pointer(&pids[0])), uintptr(len(pids)))
		if count == 0 {
			_, _, _ = kernel.NewProc("FreeConsole").Call()
			os.Exit(1)
		}
		if int(count) <= len(pids) {
			pids = pids[:count]
			break
		}
		pids = make([]uint32, count)
	}
	self := uint32(os.Getpid())
	parts := make([]string, 0, len(pids))
	for _, member := range pids {
		if member == 0 || member == self {
			continue
		}
		parts = append(parts, strconv.FormatUint(uint64(member), 10))
	}
	_, _ = fmt.Fprintln(os.Stdout, strings.Join(parts, " "))
	_, _, _ = kernel.NewProc("FreeConsole").Call()
	os.Exit(0)
}

func queryWindowsConsoleProcessList(panePID int) []int {
	if panePID <= 0 {
		return nil
	}
	executable, err := os.Executable()
	if err != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, executable, consoleProcessListCommand, strconv.Itoa(panePID))
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.DETACHED_PROCESS}
	output, err := cmd.Output()
	if err != nil || ctx.Err() != nil {
		return nil
	}
	fields := strings.Fields(string(output))
	pids := make([]int, 0, len(fields))
	for _, field := range fields {
		if pid, err := strconv.Atoi(field); err == nil && pid > 0 {
			pids = append(pids, pid)
		}
	}
	return pids
}

func queryWindowsProcessExecutable(pid int) string {
	if pid <= 0 {
		return ""
	}
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return ""
	}
	defer windows.CloseHandle(handle)
	buf := make([]uint16, windows.MAX_PATH)
	for {
		size := uint32(len(buf))
		err := windows.QueryFullProcessImageName(handle, 0, &buf[0], &size)
		if err == nil {
			return windows.UTF16ToString(buf[:size])
		}
		if !errors.Is(err, windows.ERROR_INSUFFICIENT_BUFFER) || len(buf) >= 32768 {
			return ""
		}
		buf = make([]uint16, len(buf)*2)
	}
}
