//go:build !windows

package main

import (
	"context"
	"errors"
	"io"
	"math"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"
	"golang.org/x/term"
)

// unixPty wraps a POSIX pseudo-terminal master file.
type unixPty struct {
	file   *os.File
	mu     sync.Mutex
	closed bool
}

func (p *unixPty) Read(b []byte) (int, error)  { return p.file.Read(b) }
func (p *unixPty) Write(b []byte) (int, error) { return p.file.Write(b) }

func (p *unixPty) Close() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil
	}
	p.closed = true
	return p.file.Close()
}

func (p *unixPty) Resize(cols int, rows int) error {
	return p.ResizePixels(cols, rows, 0, 0)
}

// ResizePixels sets the grid and the pixel size it covers. A pixel size that
// does not fit the winsize fields is reported as unknown.
func (p *unixPty) ResizePixels(cols int, rows int, widthPx int, heightPx int) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return os.ErrClosed
	}
	return setUnixPtySize(p.file, cols, rows, widthPx, heightPx)
}

// ptyWinsize builds a winsize with a pixel size, or none when either pixel
// dimension is out of range.
func ptyWinsize(cols int, rows int, widthPx int, heightPx int) *pty.Winsize {
	size := &pty.Winsize{Rows: uint16(rows), Cols: uint16(cols)}
	if widthPx > 0 && heightPx > 0 && widthPx <= math.MaxUint16 && heightPx <= math.MaxUint16 {
		size.X, size.Y = uint16(widthPx), uint16(heightPx)
	}
	return size
}

// setUnixPtySize applies TIOCSWINSZ through SyscallConn so the PTY master
// stays registered with Go's non-blocking netpoller instead of falling back to
// blocking mode via os.File.Fd.
func setUnixPtySize(file *os.File, cols int, rows int, widthPx int, heightPx int) error {
	size := ptyWinsize(cols, rows, widthPx, heightPx)
	ws := &unix.Winsize{
		Row:    size.Rows,
		Col:    size.Cols,
		Xpixel: size.X,
		Ypixel: size.Y,
	}
	rawConn, err := file.SyscallConn()
	if err != nil {
		return err
	}
	var ioctlErr error
	if err := rawConn.Control(func(fd uintptr) {
		ioctlErr = unix.IoctlSetWinsize(int(fd), unix.TIOCSWINSZ, ws)
	}); err != nil {
		return err
	}
	return ioctlErr
}

// openPollablePty re-wraps ptmx in a non-blocking, netpoller-registered *os.File
// when the kernel supports polling PTY masters. creack/pty.Open invokes Fd()
// during ptsname/unlockpt, which forces blocking mode; a pollable master lets
// Close() interrupt a blocked Read() immediately and avoids pinning an OS
// thread per open window.
func openPollablePty(ptmx *os.File) *os.File {
	ptmxFD := ptmx.Fd()
	dupFD, err := unix.FcntlInt(ptmxFD, unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		return ptmx
	}
	if err := unix.SetNonblock(dupFD, true); err != nil {
		_ = unix.Close(dupFD)
		return ptmx
	}
	pollable := os.NewFile(uintptr(dupFD), ptmx.Name())
	if pollable == nil {
		_ = unix.SetNonblock(dupFD, false)
		_ = unix.Close(dupFD)
		return ptmx
	}
	if err := pollable.SetReadDeadline(time.Time{}); err != nil {
		_ = unix.SetNonblock(int(ptmxFD), false)
		_ = pollable.Close()
		return ptmx
	}
	_ = ptmx.Close()
	return pollable
}

func (p *unixPty) foregroundProcessGroup() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0
	}
	rawConn, err := p.file.SyscallConn()
	if err != nil {
		return 0
	}
	var pgrp int
	var ioctlErr error
	if err := rawConn.Control(func(fd uintptr) {
		pgrp, ioctlErr = unix.IoctlGetInt(int(fd), unix.TIOCGPGRP)
	}); err != nil || ioctlErr != nil || pgrp <= 0 {
		return 0
	}
	return pgrp
}

// unixProcess wraps the child process attached to a pty master.
type unixProcess struct {
	cmd *exec.Cmd
	// Reserve the leader's PID while shutdown signals its process group.
	reapMu  sync.Mutex
	reaping bool
}

func (p *unixProcess) Pid() int {
	if p.cmd == nil || p.cmd.Process == nil {
		return 0
	}
	return p.cmd.Process.Pid
}

func (p *unixProcess) Wait() error {
	return p.waitWithExitObserver(awaitWindowProcessExit)
}

func (p *unixProcess) waitWithExitObserver(observeExit func(int) bool) error {
	if p.cmd == nil {
		return nil
	}
	// An observer error is not proof of exit. Keep group signaling available
	// during the blocking Wait below unless exit was actually observed.
	if supportsWindowExitObservation && p.cmd.Process != nil && observeExit(p.cmd.Process.Pid) {
		p.reapMu.Lock()
		p.reaping = true
		p.reapMu.Unlock()
	}
	return p.cmd.Wait()
}

func (p *unixProcess) Hangup() {
	p.reapMu.Lock()
	defer p.reapMu.Unlock()
	if p.reaping {
		_ = p.cmd.Process.Signal(syscall.SIGHUP)
		return
	}
	signalCommandProcessGroup(p.cmd, syscall.SIGHUP)
}

func (p *unixProcess) Kill() {
	// A window watcher may already be reaping the process after Hangup.
	// As in Hangup, avoid signalling a potentially reused group ID.
	p.reapMu.Lock()
	defer p.reapMu.Unlock()
	if p.reaping {
		_ = p.cmd.Process.Kill()
		return
	}
	killCommandProcessGroup(p.cmd)
}

// startWindow launches cmd attached to a new pty sized to cols x rows.
func startWindow(cmd *exec.Cmd, cols int, rows int) (muxPty, muxProcess, error) {
	return startWindowSized(cmd, cols, rows, 0, 0)
}

// startWindowSized launches cmd attached to a new pty sized to cols x rows
// that covers widthPx x heightPx pixels (zero for unknown).
func startWindowSized(
	cmd *exec.Cmd,
	cols int,
	rows int,
	widthPx int,
	heightPx int,
) (muxPty, muxProcess, error) {
	ptmx, tty, err := pty.Open()
	if err != nil {
		return nil, nil, err
	}
	defer tty.Close()
	ptmx = openPollablePty(ptmx)
	if err := setUnixPtySize(ptmx, cols, rows, widthPx, heightPx); err != nil {
		_ = ptmx.Close()
		return nil, nil, err
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = tty, tty, tty
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.Setsid, cmd.SysProcAttr.Setctty = true, true
	if cmd.Env == nil {
		cmd.Env = os.Environ()
	}
	cmd.Env = withAgentLaunchEnvironment(cmd.Env, "MONKEYMUX_PANE_TTY", tty.Name())
	if err := cmd.Start(); err != nil {
		_ = ptmx.Close()
		return nil, nil, err
	}
	return &unixPty{file: ptmx}, &unixProcess{cmd: cmd}, nil
}

// detachedDaemonSysProcAttrs returns the SysProcAttr to use when starting the
// detached server daemon. On POSIX a new session (setsid) detaches it from the
// launching shell's controlling terminal and process group.
func detachedDaemonSysProcAttrs() []*syscall.SysProcAttr {
	return []*syscall.SysProcAttr{{Setsid: true}}
}

// newRunCommand builds the bounded metadata command in its own process group so
// it can be signaled as a group on timeout/cancel.
func newRunCommand(command string) *exec.Cmd {
	cmd := exec.Command(commandShellPath(), "-c", command)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	return cmd
}

func commandShellPath() string {
	shell := os.Getenv("SHELL")
	if shell == "" {
		shell = "/bin/sh"
	}
	switch filepath.Base(shell) {
	case "sh", "bash", "zsh", "ksh", "dash":
		return shell
	default:
		return "/bin/sh"
	}
}

func setCommandProcessGroup(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.Setpgid = true
}

func killCommandProcessGroup(cmd *exec.Cmd) {
	signalCommandProcessGroup(cmd, syscall.SIGKILL)
}

// processIDAlive reports whether a process with this pid exists. A permission
// error means it exists but belongs to another user, which is still evidence
// that the pid is taken; only a missing process counts as gone.
func processIDAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

// processGroupAlive includes surviving members whose group leader has exited.
func processGroupAlive(pgid int) bool {
	if pgid <= 0 {
		return false
	}
	err := syscall.Kill(-pgid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

// inspectProcess reports what can be learned about pid. Linux answers from
// procfs; elsewhere a single ps query is used, pinned to a fixed locale and
// timezone so the start time it prints does not depend on the environment the
// caller happened to inherit.
func inspectProcess(pid int) processSnapshot {
	if pid <= 0 {
		return processSnapshot{known: true}
	}
	if snapshot, ok := inspectProcFSProcess(pid); ok {
		return snapshot
	}
	return inspectPSProcess(pid)
}

func readProcStat(pid int) (prefix string, fields []string, ok bool) {
	data, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(pid), "stat"))
	if err != nil {
		return "", nil, false
	}
	text := string(data)
	// The comm field is parenthesized and may itself contain spaces and
	// parentheses, so the numbered fields are counted from its closing brace.
	end := strings.LastIndex(text, ")")
	if end < 0 {
		return "", nil, false
	}
	return text[:end+1], strings.Fields(text[end+1:]), true
}

func inspectProcFSProcess(pid int) (processSnapshot, bool) {
	if !procFSDescribesThisNamespace() {
		// A container that mounted the host's /proc would describe a different
		// process than the one kill(2) addresses, and its command line would be
		// bogus "proof" about an unrelated process.
		return processSnapshot{}, false
	}
	statPrefix, fields, ok := readProcStat(pid)
	if !ok {
		return processSnapshot{}, false
	}
	// These offsets are relative to field 3 (state), the first field after comm.
	const (
		stateOffset     = 0
		startTimeOffset = 19
	)
	if len(fields) <= startTimeOffset {
		return processSnapshot{}, false
	}
	snapshot := processSnapshot{
		known:     true,
		running:   fields[stateOffset] != "Z",
		arguments: true,
		image:     linuxProcessImage(pid, statPrefix),
	}
	if ticks, err := strconv.ParseInt(fields[startTimeOffset], 10, 64); err == nil {
		if boot, ok := linuxBootTime(); ok {
			snapshot.started = boot.Add(userHZTicksToDuration(ticks))
		}
	}
	return snapshot, true
}

// procFSDescribesThisNamespace reports whether /proc belongs to this process's
// pid namespace, by checking that it agrees about this process's own pid.
var procFSDescribesThisNamespace = sync.OnceValue(func() bool {
	data, err := os.ReadFile("/proc/self/stat")
	if err != nil {
		return false
	}
	fields := strings.Fields(string(data))
	if len(fields) == 0 {
		return false
	}
	pid, err := strconv.Atoi(fields[0])
	return err == nil && pid == os.Getpid()
})

// userHZTicksToDuration converts a procfs tick count. The kernel always reports
// these in USER_HZ, which is 100 regardless of the configured timer frequency.
func userHZTicksToDuration(ticks int64) time.Duration {
	const userHZ = 100
	return time.Duration(ticks/userHZ)*time.Second +
		time.Duration(ticks%userHZ)*(time.Second/userHZ)
}

// linuxBootTime reads the boot wall-clock time, which anchors the boot-relative
// start times in /proc/<pid>/stat. Without it, a pid recycled after a reboot
// could report the same start tick as the process that first held it.
func linuxBootTime() (time.Time, bool) {
	data, err := os.ReadFile("/proc/stat")
	if err != nil {
		return time.Time{}, false
	}
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 || fields[0] != "btime" {
			continue
		}
		seconds, err := strconv.ParseInt(fields[1], 10, 64)
		if err != nil {
			return time.Time{}, false
		}
		return time.Unix(seconds, 0), true
	}
	return time.Time{}, false
}

func linuxProcessImage(pid int, statPrefix string) string {
	data, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(pid), "cmdline"))
	if err == nil {
		image := strings.TrimSpace(
			strings.ReplaceAll(string(data), "\x00", " "),
		)
		if image != "" {
			return image
		}
	}
	// Kernel threads have an empty cmdline; fall back to the comm field.
	if start := strings.Index(statPrefix, "("); start >= 0 {
		return strings.TrimSuffix(statPrefix[start+1:], ")")
	}
	return ""
}

func inspectPSProcess(pid int) processSnapshot {
	output, err := runProcessQuery(
		"ps",
		"-p",
		strconv.Itoa(pid),
		"-o",
		"state=",
		"-o",
		"lstart=",
		"-o",
		"args=",
	)
	if err != nil {
		return processSnapshot{}
	}
	fields := strings.Fields(output)
	if len(fields) == 0 {
		// ps ran and reported no such process.
		return processSnapshot{known: true}
	}
	snapshot := processSnapshot{
		known:     true,
		running:   !strings.HasPrefix(fields[0], "Z"),
		arguments: true,
	}
	// lstart always occupies exactly five fields ("Mon Jan  2 15:04:05 2006"),
	// so anything after it is the argument list, which may be absent.
	const lstartFields = 5
	if len(fields) >= 1+lstartFields {
		snapshot.started = parseProcessStartTime(
			strings.Join(fields[1:1+lstartFields], " "),
		)
		snapshot.image = strings.Join(fields[1+lstartFields:], " ")
	}
	return snapshot
}

// parseProcessStartTime parses the C-locale, UTC output forced by
// runProcessQuery. A value it cannot parse yields the zero time, which callers
// treat as "unknown" rather than as evidence about the process.
func parseProcessStartTime(value string) time.Time {
	for _, layout := range []string{
		"Mon Jan _2 15:04:05 2006",
		"Mon Jan _2 15:04:05 MST 2006",
	} {
		if started, err := time.Parse(layout, value); err == nil {
			return started.UTC()
		}
	}
	return time.Time{}
}

func runProcessQuery(name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), processMetadataTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	// Pin the timezone and locale so timestamps are comparable no matter what
	// the SSH session exported. os/exec keeps the last value for a duplicated
	// name, so these override anything inherited.
	cmd.Env = append(os.Environ(), "TZ=UTC", "LC_ALL=C")
	output, err := cmd.Output()
	if err != nil {
		return "", err
	}
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	return string(output), nil

}

const allowExitAfterFailedTermination = true

// terminateProcessID reports whether a termination signal was delivered.
func terminateProcessID(pid int, stillOwner func() bool) bool {
	return terminateProcessWithSignals(pid, stillOwner, syscall.Kill, 500*time.Millisecond)
}

func terminateProcessWithSignals(pid int, stillOwner func() bool, signal func(int, syscall.Signal) error, grace time.Duration) bool {
	if pid <= 0 || !stillOwner() {
		return false
	}
	if err := signal(pid, syscall.SIGTERM); err != nil {
		return false
	}
	deadline := time.Now().Add(grace)
	for time.Now().Before(deadline) {
		if !stillOwner() {
			return true
		}
		time.Sleep(25 * time.Millisecond)
	}
	if stillOwner() {
		_ = signal(pid, syscall.SIGKILL)
	}
	return true
}

// replacementPaneGroupSystem keeps identity checks shared between capture and
// reaping, and allows tests to model PID reuse and signal ordering.
type replacementPaneGroupSystem struct {
	alive   func(int) bool
	inspect func(int) processSnapshot
	pgid    func(int) (int, error)
	kill    func(int, syscall.Signal) error
}

func replacementPaneGroupsSystem() replacementPaneGroupSystem {
	return replacementPaneGroupSystem{
		alive: processIDAlive, inspect: inspectReplacementProcess,
		pgid: syscall.Getpgid, kill: syscall.Kill,
	}
}

func (system replacementPaneGroupSystem) identity(pid int) (replacementPaneGroup, bool) {
	if pid <= 0 || !system.alive(pid) {
		return replacementPaneGroup{}, false
	}
	snapshot := system.inspect(pid)
	if !snapshot.known || !snapshot.running || snapshot.started.IsZero() {
		return replacementPaneGroup{}, false
	}
	if pgid, err := system.pgid(pid); err != nil || pgid != pid {
		return replacementPaneGroup{}, false
	}
	return replacementPaneGroup{pid: pid, started: snapshot.started}, true
}

// captureReplacementPaneGroups must run before shutdown, while the confirmed
// server is still an ancestor of its panes. PanePid can name a foreground job
// below a wrapper shell in a separate group. Capture that direct child of the
// server first so it cannot launch its resume || fresh fallback during reaping.
// Unknown ancestry, start times, or group leadership never authorize a kill.
func captureReplacementPaneGroups(restore *serverRestore, ownerPID int) []replacementPaneGroup {
	if restore == nil || ownerPID <= 0 {
		return nil
	}
	return replacementPaneGroupsSystem().capture(restore, ownerPID, readProcessTable)
}

// replacementWrapperPID returns the direct child of ownerPID on pid's ancestry
// chain (pid itself when the pane is that child), or 0 when ownerPID is not a
// proper ancestor of pid in processes.
func replacementWrapperPID(processes map[int]processInfo, pid int, ownerPID int) int {
	depth := processDepthFromAncestor(processes, pid, ownerPID)
	if depth <= 0 {
		return 0
	}
	wrapperPID := pid
	for step := 1; step < depth; step++ {
		wrapperPID = processes[wrapperPID].ppid
	}
	return wrapperPID
}

func (system replacementPaneGroupSystem) capture(restore *serverRestore, ownerPID int, readProcesses func() map[int]processInfo) []replacementPaneGroup {
	type capturedPane struct {
		pane, wrapper replacementPaneGroup
		wrapperPID    int
		wrapperOK     bool
	}
	// Two process-table reads cover every window: one to find each wrapper, and
	// one fresh ancestry read bracketed by the pane and wrapper identities. A
	// previous ps snapshot must never authorize a newly reused PID.
	var captured []capturedPane
	processes := readProcesses()
	for _, window := range restore.Windows {
		pid := window.PanePid
		pane, ok := system.identity(pid)
		if !ok {
			continue
		}
		wrapperPID := replacementWrapperPID(processes, pid, ownerPID)
		if wrapperPID <= 0 {
			continue
		}
		wrapper, wrapperOK := system.identity(wrapperPID)
		captured = append(captured, capturedPane{pane, wrapper, wrapperPID, wrapperOK})
	}
	if len(captured) == 0 {
		return nil
	}
	processes = readProcesses()
	var wrappers, panes []replacementPaneGroup
	for _, entry := range captured {
		pid := entry.pane.pid
		if replacementWrapperPID(processes, pid, ownerPID) != entry.wrapperPID {
			continue
		}
		current, ok := system.identity(pid)
		if !ok || !current.started.Equal(entry.pane.started) {
			continue
		}
		if entry.wrapperPID != pid && entry.wrapperOK {
			currentWrapper, ok := system.identity(entry.wrapperPID)
			if !ok || !currentWrapper.started.Equal(entry.wrapper.started) {
				continue
			}
			wrappers = append(wrappers, entry.wrapper)
		}
		panes = append(panes, entry.pane)
	}
	// Put every verified wrapper first, even if another window lists it as a
	// pane. Deduplicate shared groups without losing their kill ordering.
	var groups []replacementPaneGroup
	seen := make(map[int]bool)
	for _, group := range append(wrappers, panes...) {
		if !seen[group.pid] {
			seen[group.pid] = true
			groups = append(groups, group)
		}
	}
	return groups
}

// reapReplacementPaneGroups is best-effort cleanup of captured process groups.
// Shutdown may have orphaned them, so ancestry is established during capture.
// Recheck liveness, the exact start time and group leadership immediately before
// each SIGKILL. Never redirect a kill to a different group or a recycled PID.
func reapReplacementPaneGroups(panes []replacementPaneGroup) {
	replacementPaneGroupsSystem().reap(panes)
}

func (system replacementPaneGroupSystem) reap(panes []replacementPaneGroup) {
	for _, pane := range panes {
		if pane.started.IsZero() {
			continue
		}
		current, ok := system.identity(pane.pid)
		if ok && current.started.Equal(pane.started) {
			_ = system.kill(-pane.pid, syscall.SIGKILL)
		}
	}
}

func signalCommandProcessGroup(cmd *exec.Cmd, signal syscall.Signal) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	if cmd.Process.Pid > 0 {
		_ = syscall.Kill(-cmd.Process.Pid, signal)
	}
	_ = cmd.Process.Signal(signal)
}

const supportsExplicitForegroundResizeSignal = true
const prefersVerticalForegroundRedrawResize = false

var signalForegroundResize = func(processGroup int) {
	if processGroup <= 0 {
		return
	}
	_ = syscall.Kill(-processGroup, syscall.SIGWINCH)
}

// killProcessGroup force-terminates every process in processGroup. Shutdown
// uses it for a pane's foreground group, which an interactive pane shell keeps
// separate from its own group under job control.
func killProcessGroup(processGroup int) {
	if processGroup <= 0 {
		return
	}
	_ = syscall.Kill(-processGroup, syscall.SIGKILL)
}

// attachOutputWriter returns w unchanged: POSIX pseudo-terminals do not
// interpret win32-input-mode (DEC private mode 9001) requests, so the outer
// conhost corruption the Windows implementation guards against cannot occur.
func attachOutputWriter(w io.Writer) io.Writer {
	return w
}

// programStatusReportOwner attributes an OSC 7501 report to the window's
// foreground process group, read as the report arrives.
var programStatusReportOwner = func(window *muxWindow) int {
	if pgrp := window.foregroundProcessGroupLocked(); pgrp > 0 {
		return pgrp
	}
	return programStatusOwnerUntracked
}

// resolveProgramStatusOwner is not needed here: every POSIX report is
// attributed as it arrives.
var resolveProgramStatusOwner = func(int) int { return programStatusOwnerUntracked }

func programStatusOwnerAlive(pgrp int) bool { return processGroupAlive(pgrp) }

// programStatusWindowProcessInForeground reports whether the window's own
// process still has the terminal; a shell that started another job does not.
var programStatusWindowProcessInForeground = func(window *muxWindow) bool {
	foreground := foregroundProcessGroupForWindow(window)
	return foreground <= 0 || foreground == window.processID()
}

var foregroundProcessGroupForWindow = func(window *muxWindow) int {
	if window == nil || window.pty == nil {
		return 0
	}
	pty, ok := window.pty.(interface{ foregroundProcessGroup() int })
	if !ok {
		return 0
	}
	return pty.foregroundProcessGroup()
}

func shellArgument(value string) (string, bool) {
	return shellQuote(value), true
}

func shellExecutableCommand(value string) (string, bool) {
	return shellArgument(value)
}

// shellOrElseJoin chains [fallback] after [first] so it only runs when [first]
// fails to start.
func shellOrElseJoin(first string, fallback string) string {
	return first + " || " + fallback
}

func defaultShellPath() string {
	shell := os.Getenv("SHELL")
	if strings.TrimSpace(shell) == "" {
		return "/bin/sh"
	}
	return shell
}

func shellCommand(shell string) *exec.Cmd {
	cmd := exec.Command(shell)
	if base := filepath.Base(shell); base != "" {
		cmd.Args[0] = "-" + base
	}
	return cmd
}

func shellCommandForScript(shell string, command string) *exec.Cmd {
	cmd := exec.Command(shell, "-i", "-c", command)
	if base := filepath.Base(shell); base != "" {
		cmd.Args[0] = "-" + base
	}
	return cmd
}

// programResumeRunnable reports whether a reported OSC 7577 command can be
// run here. It needs a POSIX shell: other shells restore the usual way. A
// program named by a path must still be an executable file. A bare name is
// looked up on the restored shell's PATH, which is not known here; when it
// is missing, the window shows the helper's error.
func programResumeRunnable(resume programResumeState) bool {
	if !isPosixShell(defaultShellPath()) {
		return false
	}
	if program := resume.Argv[0]; filepath.IsAbs(program) {
		info, err := os.Stat(program)
		return err == nil && info.Mode().IsRegular() && info.Mode().Perm()&0o111 != 0
	}
	return true
}

// programResumeOwnerInWindow reports whether pid belongs to the terminal
// session the window's process leads. A window without a process has no
// session to compare.
func programResumeOwnerInWindow(windowPid int, pid int) bool {
	if windowPid <= 0 {
		return true
	}
	windowSession, err := unix.Getsid(windowPid)
	if err != nil {
		return false
	}
	session, err := unix.Getsid(pid)
	return err == nil && session == windowSession
}

// programResumeCommand runs a reported OSC 7577 command through `monkeymux
// program-resume-exec` (see programResumeExecCommand) in the user's shell
// environment. The command and its directory travel in a private file, so no
// part of the report is ever shell source: the only text a shell reads is
// this executable's path and that file's, both MonkeyMux's own.
//
// A shell window starts its interactive login shell as usual and types the
// helper's command line as its first input, so the program is an ordinary job
// of the shell that stays: Ctrl-Z, fg and the prompt afterwards work as they
// did. Any other window runs the helper from a login, interactive shell that
// has read its startup files, and closes with the program.
func programResumeCommand(
	shell string,
	resume programResumeState,
	directory string,
) (cmd *exec.Cmd, direct bool, input []byte, err error) {
	self, err := helperExecutable()
	if err != nil {
		return nil, false, nil, err
	}
	launch, err := writeProgramResumeLaunch(programResumeLaunch{Argv: resume.Argv, Cwd: directory})
	if err != nil {
		return nil, false, nil, err
	}
	if resume.ShellWindow {
		line := " " + shellQuote(self) + " program-resume-exec " + shellQuote(launch)
		for index := 0; index < len(line); index++ {
			// The terminal's line editing reads control characters before
			// the shell reads quotes, so a path holding one cannot be typed.
			if line[index] < 0x20 || line[index] == 0x7f {
				_ = os.Remove(launch)
				return nil, false, nil, errors.New("monkeymux: path cannot be typed into a shell")
			}
		}
		return shellCommand(shell), false, []byte(line + "\n"), nil
	}
	cmd = exec.Command(shell, "-i", "-c", `\exec "$0" program-resume-exec "$1"`, self, launch)
	if base := filepath.Base(shell); base != "" {
		cmd.Args[0] = "-" + base
	}
	return cmd, false, nil, nil
}

// agentWindowHoldThresholdSeconds bounds how soon after launch an abnormal agent
// exit still holds the window open. Startup failures surface within a couple of
// seconds; a later exit is treated as the user ending the session normally, so
// the window closes as usual.
const agentWindowHoldThresholdSeconds = 12

// launchedWindowOutlivesProgram reports whether a window the app launched a
// program in can stay open once the program ends: an agent that fails right
// after launch falls back to an interactive shell (holdAgentWindowCommand).
const launchedWindowOutlivesProgram = true

// holdAgentWindowCommand wraps an agent launch command so the window survives a
// fast, abnormal exit. If the agent exits non-zero within
// agentWindowHoldThresholdSeconds, the terminal is restored to a sane state and
// an interactive shell replaces it, keeping the failure output on screen and
// letting the user recover (for example, `security unlock-keychain` on a locked
// macOS login keychain) and relaunch. A clean exit, or one after the session has
// been running for a while, lets the window close normally. An intentional
// window close signals SIGHUP to the whole process group, terminating this
// wrapping shell before the fallback runs, so closing a window never lingers.
// The wrapper is POSIX shell syntax, so other shells (csh, tcsh, fish, ...) run
// the command unwrapped rather than failing to parse the wrapper.
func holdAgentWindowCommand(shell string, command string) string {
	command = strings.TrimSpace(command)
	if command == "" || !isPosixShell(shell) {
		return command
	}
	notice := "[MonkeySSH] Agent exited (status %s) right after launch. " +
		"Keeping this window open so you can read the error above; " +
		"fix it and relaunch, or close the window."
	return "__mm_t0=$(date +%s 2>/dev/null || echo 0); " +
		command + "; __mm_rc=$?; " +
		"__mm_t1=$(date +%s 2>/dev/null || echo 0); " +
		"if [ \"$__mm_rc\" -ne 0 ] && " +
		"[ \"$((__mm_t1 - __mm_t0))\" -lt " +
		strconv.Itoa(agentWindowHoldThresholdSeconds) + " ]; then " +
		"stty sane 2>/dev/null; " +
		"printf '\\r\\n" + notice + "\\r\\n' \"$__mm_rc\"; " +
		// Preserve the foreground program's exit status for the recovery
		// watcher. Falling through a false if would turn SIGTERM into success.
		"exec " + shellQuote(shell) + " -i; fi; exit \"$__mm_rc\""
}

func isPosixShell(shell string) bool {
	switch shellProcessName(shell) {
	case "sh", "bash", "zsh", "dash", "ksh", "ash", "mksh", "oksh", "yash":
		return true
	default:
		return false
	}
}

// drainExitedWindowOutput waits for the reader of an exited window's terminal
// to reach EOF, which happens once the child's buffered output has been read
// and every slave descriptor is closed. A background job that keeps the slave
// open cannot hold the window past windowOutputDrainTimeout.
func drainExitedWindowOutput(_ *muxWindow, readerDone <-chan struct{}) {
	timer := time.NewTimer(windowOutputDrainTimeout)
	defer timer.Stop()
	select {
	case <-readerDone:
	case <-timer.C:
	}
}

func readProcessTable() map[int]processInfo {
	ctx, cancel := context.WithTimeout(context.Background(), processMetadataTimeout)
	defer cancel()
	output, err := exec.CommandContext(
		ctx,
		"ps",
		"-eo",
		"pid=,ppid=,pgid=,tpgid=,comm=,args=",
	).Output()
	hasTpgid := true
	if err != nil && ctx.Err() == nil {
		// Fall back when a minimal ps implementation does not support tpgid=.
		output, err = exec.CommandContext(
			ctx,
			"ps",
			"-eo",
			"pid=,ppid=,pgid=,comm=,args=",
		).Output()
		hasTpgid = false
	}
	if err != nil || ctx.Err() != nil {
		return nil
	}
	return parseUnixProcessTable(string(output), hasTpgid)
}

func parseUnixProcessTable(output string, hasTpgid bool) map[int]processInfo {
	minFields := 4
	commIndex := 3
	if hasTpgid {
		minFields = 5
		commIndex = 4
	}
	processes := map[int]processInfo{}
	for _, line := range strings.Split(output, "\n") {
		fields := strings.Fields(line)
		if len(fields) < minFields {
			continue
		}
		pid, err := strconv.Atoi(fields[0])
		if err != nil {
			continue
		}
		ppid, err := strconv.Atoi(fields[1])
		if err != nil {
			continue
		}
		pgid, err := strconv.Atoi(fields[2])
		if err != nil {
			continue
		}
		tpgid := 0
		if hasTpgid {
			if parsedTpgid, err := strconv.Atoi(fields[3]); err == nil && parsedTpgid > 0 {
				tpgid = parsedTpgid
			}
		}
		args := ""
		if len(fields) > commIndex+1 {
			args = strings.Join(fields[commIndex+1:], " ")
		}
		processes[pid] = processInfo{
			pid:   pid,
			ppid:  ppid,
			pgid:  pgid,
			tpgid: tpgid,
			comm:  fields[commIndex],
			args:  args,
		}
	}
	return processes
}

// processInForegroundGroup reports whether candidatePID (or a descendant of it)
// belongs to the controlling terminal's foreground process group (tpgid) for
// panePID. Requires positive tpgid evidence so a background job or missing tty
// metadata cannot override a known shell command during restore.
func processInForegroundGroup(processes map[int]processInfo, panePID int, candidatePID int) bool {
	candidate, ok := processes[candidatePID]
	if !ok || candidate.pgid <= 0 {
		return false
	}
	tpgid := candidate.tpgid
	if pane, ok := processes[panePID]; ok && pane.tpgid > 0 {
		if tpgid > 0 && tpgid != pane.tpgid {
			return false
		}
		tpgid = pane.tpgid
	}
	if tpgid <= 0 {
		return false
	}
	if candidate.pgid == tpgid {
		return true
	}
	for _, proc := range processes {
		if proc.pgid != tpgid {
			continue
		}
		if proc.tpgid > 0 && proc.tpgid != tpgid {
			continue
		}
		if processDepthFromAncestor(processes, proc.pid, candidatePID) > 0 {
			return true
		}
	}
	return false
}

func restoreProcessConfirmsAgentOverride(
	window restoreWindowState,
	processes map[int]processInfo,
	candidate processInfo,
	_ string,
	_ *restoreOverrideCache,
) bool {
	return processInForegroundGroup(processes, window.PanePid, candidate.pid)
}

// detectSystemMemoryBytes returns total physical memory in bytes, or 0 when it
// cannot be determined on this platform.
func detectSystemMemoryBytes() uint64 {
	if bytes := readLinuxMemTotalBytes(); bytes > 0 {
		return bytes
	}
	return readDarwinMemTotalBytes()
}

func readLinuxMemTotalBytes() uint64 {
	data, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return 0
	}
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, "MemTotal:") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) >= 2 {
			if kb, err := strconv.ParseUint(fields[1], 10, 64); err == nil {
				return kb * 1024
			}
		}
		break
	}
	return 0
}

func readDarwinMemTotalBytes() uint64 {
	out, err := exec.Command("sysctl", "-n", "hw.memsize").Output()
	if err != nil {
		return 0
	}
	bytes, err := strconv.ParseUint(strings.TrimSpace(string(out)), 10, 64)
	if err != nil {
		return 0
	}
	return bytes
}

// terminalCellPixelSize is the cell size in pixels of the terminal on stdin,
// or zero when it reports no pixel size.
func terminalCellPixelSize() (int, int) {
	size, err := pty.GetsizeFull(os.Stdin)
	if err != nil {
		return 0, 0
	}
	return cellPixelSizeOf(size)
}

// cellPixelSizeOf divides a winsize's pixel size by its grid.
func cellPixelSizeOf(size *pty.Winsize) (int, int) {
	if size == nil || size.Cols == 0 || size.Rows == 0 || size.X == 0 || size.Y == 0 {
		return 0, 0
	}
	width, height := int(size.X)/int(size.Cols), int(size.Y)/int(size.Rows)
	if !validCellPixelSize(width, height) {
		return 0, 0
	}
	return width, height
}

func terminalSize() (int, int) {
	if size, err := pty.GetsizeFull(os.Stdin); err == nil && size.Cols > 0 && size.Rows > 0 {
		return int(size.Cols), int(size.Rows)
	}
	columns, rows, err := term.GetSize(int(os.Stdin.Fd()))
	if err == nil && columns > 0 && rows > 0 {
		return columns, rows
	}
	return defaultColumns, defaultRows
}

// forwardResizeSignals reports the terminal's size, and with it the cell
// size, after the server registers this attach (registered closes) and at
// each SIGWINCH from then on. A resize sent before registration names a client
// the server does not know yet and is dropped, so the first report waits and
// carries whatever changed since the hello.
func forwardResizeSignals(
	session string,
	clientID string,
	initialWidth int,
	initialHeight int,
	explicitSize bool,
	registered <-chan struct{},
) func() {
	if explicitSize && initialWidth > 0 && initialHeight > 0 {
		return func() {}
	}
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGWINCH)
	done := make(chan struct{})
	go func() {
		select {
		case <-registered:
		case <-done:
			return
		}
		width, height := terminalSize()
		sendResize(session, clientID, width, height)
		for {
			select {
			case <-signals:
				width, height := terminalSize()
				sendResize(session, clientID, width, height)
			case <-done:
				return
			}
		}
	}()
	return func() {
		close(done)
		signal.Stop(signals)
	}
}

// forwardCellSizeSignals reports the tty's cell size each time it changes,
// for a client that sizes the grid itself (the app sends its own resize
// requests). sentWidth x sentHeight is what the hello carried. Nothing is sent
// until registered closes: before the server registers this attach it drops a
// cell_size for the client, so a change in that window is reported then.
func forwardCellSizeSignals(
	session string,
	clientID string,
	token string,
	sentWidth int,
	sentHeight int,
	registered <-chan struct{},
) func() {
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGWINCH)
	done := make(chan struct{})
	go func() {
		lastWidth, lastHeight := sentWidth, sentHeight
		report := func() {
			width, height := terminalCellPixelSize()
			if !validCellPixelSize(width, height) ||
				(width == lastWidth && height == lastHeight) {
				return
			}
			lastWidth, lastHeight = width, height
			sendCellSize(session, clientID, token, width, height)
		}
		select {
		case <-registered:
			report()
		case <-done:
			return
		}
		for {
			select {
			case <-signals:
				report()
			case <-done:
				return
			}
		}
	}()
	return func() {
		close(done)
		signal.Stop(signals)
	}
}

func socketInfoIdentity(info os.FileInfo) (socketIdentity, error) {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return socketIdentity{}, errors.New("unix socket identity unavailable")
	}
	return socketIdentity{device: uint64(stat.Dev), inode: uint64(stat.Ino)}, nil
}

func isStaleUnixSocketError(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED)
}

// Hooks may run without a controlling terminal. The pane slave is inherited
// through the environment and must still be a real terminal when opened.
func writeAgentIdentityMarker(marker string) {
	path, set := os.LookupEnv("MONKEYMUX_PANE_TTY")
	if !set {
		path = "/dev/tty"
	} else if !strings.HasPrefix(path, "/dev/") || path == "/dev/tty" || filepath.Clean(path) != path {
		return
	}
	fd, err := unix.Open(path, unix.O_WRONLY|unix.O_NOCTTY|unix.O_NONBLOCK, 0)
	if err != nil {
		return
	}
	defer unix.Close(fd)
	var stat unix.Stat_t
	if unix.Fstat(fd, &stat) != nil || stat.Mode&unix.S_IFMT != unix.S_IFCHR || !term.IsTerminal(fd) {
		return
	}
	_, _ = unix.Write(fd, []byte(marker))
}

// isFileInUseError reports whether a file operation failed only because
// another handle has the file open. POSIX unlinks open files, so it never does.
func isFileInUseError(error) bool {
	return false
}

// programResumeElevated reports whether the server runs as root; tests
// replace it.
var programResumeElevated = func() bool {
	return os.Geteuid() == 0
}
