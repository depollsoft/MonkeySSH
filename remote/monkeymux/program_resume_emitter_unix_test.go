//go:build !windows

package main

import (
	"bufio"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// programResumeEmitterCommand is the argument that makes this test executable
// run as the emitter below.
const programResumeEmitterCommand = "osc7577-emitter"

func init() {
	programResumeTestEmitter = runProgramResumeEmitter
}

// emitterRecord is one line of the emitter's log.
type emitterRecord struct {
	Event         string `json:"event"`
	Pid           int    `json:"pid"`
	Resumed       bool   `json:"resumed,omitempty"`
	Cwd           string `json:"cwd,omitempty"`
	Pwd           string `json:"pwd,omitempty"`
	Token         string `json:"token,omitempty"`
	Foreground    bool   `json:"foreground,omitempty"`
	SessionLeader bool   `json:"sessionLeader,omitempty"`
	ParentLeads   bool   `json:"parentLeads,omitempty"`
	Count         int    `json:"count,omitempty"`
	Generation    int    `json:"generation,omitempty"`
}

// runProgramResumeEmitter is a small interactive program that speaks the
// Program Resume Protocol as an outside program would. It shares no code with
// the server: it signs its own reports, so a mistake the server and its test
// helpers have in common still fails here.
//
// Arguments: LOG, then any of "resume" (this start is a resumed one), "gen=N"
// (how many times it has been resumed), "nocwd" (report no directory),
// "badmac" (sign with the wrong token) and "chdir=DIR" (a fresh start moves to
// DIR first). The command it reports carries the next "gen", so its report
// differs from the one the server's helper made to start it. It answers a
// "ping" line with a "pong" record, clears its report on "clear" and on
// "quit", and exits on "quit".
func runProgramResumeEmitter(args []string) {
	if len(args) == 0 {
		os.Exit(2)
	}
	logPath := args[0]
	var resumed, noCwd, badMac bool
	directory := ""
	generation := 0
	for _, flag := range args[1:] {
		switch {
		case flag == "resume":
			resumed = true
		case flag == "nocwd":
			noCwd = true
		case flag == "badmac":
			badMac = true
		case strings.HasPrefix(flag, "gen="):
			generation, _ = strconv.Atoi(strings.TrimPrefix(flag, "gen="))
		case strings.HasPrefix(flag, "chdir="):
			directory = strings.TrimPrefix(flag, "chdir=")
		}
	}
	if directory != "" && !resumed {
		if err := os.Chdir(directory); err != nil {
			os.Exit(3)
		}
	}
	record := func(entry emitterRecord) {
		entry.Pid = os.Getpid()
		raw, _ := json.Marshal(entry)
		file, err := os.OpenFile(logPath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			os.Exit(4)
		}
		_, _ = file.Write(append(raw, '\n'))
		_ = file.Close()
	}
	emit := func(body, token string) {
		sum := sha256.Sum256([]byte(body + ":" + token))
		fmt.Printf("\x1b]7577;%s:mac=%s\x1b\\", body, hex.EncodeToString(sum[:]))
	}
	encode := func(text string) string {
		return base64.StdEncoding.EncodeToString([]byte(text))
	}

	token := os.Getenv("OSC7577_TOKEN")
	cwd, _ := os.Getwd()
	session, _ := unix.Getsid(0)
	foreground, _ := unix.IoctlGetInt(0, unix.TIOCGPGRP)
	if token != "" {
		executable, err := os.Executable()
		if err != nil {
			os.Exit(5)
		}
		command := []string{
			executable, programResumeEmitterCommand, logPath, "resume",
			emitterGeneration(generation + 1),
		}
		if noCwd {
			command = append(command, "nocwd")
		}
		elements := make([]string, len(command))
		for index, argument := range command {
			elements[index] = encode(argument)
		}
		body := fmt.Sprintf("pid=%d:time=%d:argv=%s", os.Getpid(), time.Now().Unix(), strings.Join(elements, ","))
		if !noCwd {
			body += ":cwd=" + encode(cwd)
		}
		signer := token
		if badMac {
			signer += "x"
		}
		emit(body, signer)
	}
	record(emitterRecord{
		Event:         "start",
		Resumed:       resumed,
		Generation:    generation,
		Cwd:           cwd,
		Pwd:           os.Getenv("PWD"),
		Token:         token,
		Foreground:    foreground == unix.Getpgrp(),
		SessionLeader: session == os.Getpid(),
		ParentLeads:   session == os.Getppid(),
	})

	count := 0
	scanner := bufio.NewScanner(os.Stdin)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		switch line {
		case "ping":
			count++
			record(emitterRecord{Event: "pong", Count: count})
		case "clear", "quit":
			if token != "" {
				emit(fmt.Sprintf("pid=%d:time=%d:clear=1", os.Getpid(), time.Now().Unix()), token)
			}
			if line == "quit" {
				record(emitterRecord{Event: "quit"})
				return
			}
		}
	}
}

func emitterGeneration(generation int) string {
	return "gen=" + strconv.Itoa(generation)
}

// reportedGeneration accepts the command the emitter reports once it has been
// resumed generation-1 times. The helper that starts a resumed emitter
// reports the command it was given, which carries the generation before.
func reportedGeneration(generation int) func(*programResumeState) bool {
	return func(resume *programResumeState) bool {
		return len(resume.Argv) > 0 && resume.Argv[len(resume.Argv)-1] == emitterGeneration(generation)
	}
}

// emitterLog reads the emitter's records and the lines a shell appended to the
// same file.
func emitterLog(t *testing.T, path string) (records []emitterRecord, shellLines []string) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, nil
	}
	for _, line := range strings.Split(string(raw), "\n") {
		if !strings.HasSuffix(line, "}") {
			if line != "" {
				shellLines = append(shellLines, line)
			}
			continue
		}
		var entry emitterRecord
		if json.Unmarshal([]byte(line), &entry) == nil {
			records = append(records, entry)
		}
	}
	return records, shellLines
}

func emitterStarts(records []emitterRecord) []emitterRecord {
	var starts []emitterRecord
	for _, entry := range records {
		if entry.Event == "start" {
			starts = append(starts, entry)
		}
	}
	return starts
}

func waitForEmitter(t *testing.T, what string, check func() bool) {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for !check() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// waitForEmitterStarts waits for the emitter's count-th start and returns it.
func waitForEmitterStarts(t *testing.T, logPath string, count int) emitterRecord {
	t.Helper()
	var starts []emitterRecord
	waitForEmitter(t, fmt.Sprintf("start %d of the program", count), func() bool {
		records, _ := emitterLog(t, logPath)
		starts = emitterStarts(records)
		return len(starts) >= count
	})
	if len(starts) != count {
		t.Fatalf("the program started %d times, want %d", len(starts), count)
	}
	return starts[count-1]
}

// emitterPing types "ping" and waits for the answer of the process pid, which
// must be its count-th.
func emitterPing(t *testing.T, server *muxServer, window *muxWindow, logPath string, pid, count int) {
	t.Helper()
	typeIntoWindow(t, server, window, "ping\n")
	waitForEmitter(t, fmt.Sprintf("answer %d of process %d", count, pid), func() bool {
		records, _ := emitterLog(t, logPath)
		for _, entry := range records {
			if entry.Event == "pong" && entry.Pid == pid && entry.Count == count {
				return true
			}
		}
		return false
	})
}

// waitForWindowForeground waits until the terminal's foreground process group
// is (or, with want false, is not) the one led by pid.
func waitForWindowForeground(t *testing.T, window *muxWindow, pid int, want bool) {
	t.Helper()
	terminal, ok := window.pty.(*unixPty)
	if !ok {
		t.Fatalf("window pty is %T, want a unix pty", window.pty)
	}
	waitForEmitter(t, fmt.Sprintf("process %d foreground = %v", pid, want), func() bool {
		return (terminal.foregroundProcessGroup() == pid) == want
	})
}

// typeIntoWindow types text. Lines end in a line feed, not a carriage return:
// a shell's line editor takes either, and a carriage return typed while the
// editor still holds the terminal is never turned into the line end that a
// program reading whole lines waits for.
func typeIntoWindow(t *testing.T, server *muxServer, window *muxWindow, text string) {
	t.Helper()
	if err := server.writeWindowInput(window.id, []byte(text), false); err != nil {
		t.Fatal(err)
	}
}

// waitForShellLine types a command that appends marker to the log and waits
// for it, which proves the window's shell is reading the terminal. It types
// the command again while nothing comes: dash discards what was typed before
// it took the terminal back from a stopped job.
func waitForShellLine(t *testing.T, server *muxServer, window *muxWindow, logPath, marker string) {
	t.Helper()
	var typed time.Time
	waitForEmitter(t, "the shell to run a command ("+marker+")", func() bool {
		_, lines := emitterLog(t, logPath)
		for _, line := range lines {
			if line == marker {
				return true
			}
		}
		if time.Since(typed) > 500*time.Millisecond {
			typeIntoWindow(t, server, window, "echo "+marker+" >> "+shellQuote(logPath)+"\n")
			typed = time.Now()
		}
		return false
	})
}

// waitForProgramResume waits for the server's restore snapshot to carry a
// command that accept takes, and returns the window's state.
func waitForProgramResume(t *testing.T, server *muxServer, accept func(*programResumeState) bool) restoreWindowState {
	t.Helper()
	var state restoreWindowState
	waitForEmitter(t, "the restore snapshot to carry the reported command", func() bool {
		// The server's ticker does this in a running session.
		server.identifyProgramResumeOwners()
		restore := server.restoreSnapshot()
		if len(restore.Windows) != 1 || restore.Windows[0].ProgramResume == nil {
			return false
		}
		state = restore.Windows[0]
		return accept == nil || accept(state.ProgramResume)
	})
	return state
}

func programResumeEmitterEnvironment(t *testing.T, shell string) (scratch, logPath, executable string) {
	t.Helper()
	home := t.TempDir()
	for _, startup := range []string{".profile", ".bashrc", ".bash_profile", ".zshrc"} {
		if err := os.WriteFile(filepath.Join(home, startup), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	setTestHomeDir(t, home)
	t.Setenv("SHELL", shell)
	t.Setenv("ENV", "")
	t.Setenv("BASH_ENV", "")
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	scratch, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	executable, err = os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	return scratch, filepath.Join(scratch, "emitter.log"), executable
}

// A program that implements the protocol on its own is started by hand in a
// shell window and comes back after each of two restores as a job of the new
// window's shell: Ctrl-Z and fg work on it, and once it clears its report the
// window is no longer resumed.
func TestProgramResumeEmitterInAShellWindow(t *testing.T) {
	for _, shell := range programResumeTestShells() {
		t.Run(filepath.Base(shell), func(t *testing.T) {
			scratch, logPath, executable := programResumeEmitterEnvironment(t, shell)
			workspace := filepath.Join(scratch, "work space")
			if err := os.Mkdir(workspace, 0o700); err != nil {
				t.Fatal(err)
			}

			first := newMuxServerWithSize("emitter-first", 80, 24)
			t.Cleanup(first.close)
			window, err := first.createWindow(createWindowOptions{cwd: workspace})
			if err != nil {
				t.Fatal(err)
			}
			typeIntoWindow(t, first, window,
				shellQuote(executable)+" "+programResumeEmitterCommand+" "+shellQuote(logPath)+"\n")
			fresh := waitForEmitterStarts(t, logPath, 1)
			if fresh.Resumed || len(fresh.Token) < 22 || fresh.Cwd != workspace {
				t.Fatalf("fresh start = %+v, want a token and directory %q", fresh, workspace)
			}
			state := waitForProgramResume(t, first, reportedGeneration(1))
			if !state.ProgramResume.ShellWindow {
				t.Fatalf("carried %+v, want a shell window", state.ProgramResume)
			}
			first.close()
			waitForEmitter(t, "the first program to exit", func() bool { return !processIDAlive(fresh.Pid) })

			second := newMuxServerWithSize("emitter-second", 80, 24)
			t.Cleanup(second.close)
			window, err = second.createWindow(createWindowOptionsForRestore(state, false))
			if err != nil {
				t.Fatal(err)
			}
			resumed := waitForEmitterStarts(t, logPath, 2)
			if !resumed.Resumed || resumed.Generation != 1 || resumed.Cwd != workspace || resumed.Pwd != workspace ||
				len(resumed.Token) < 22 || resumed.Token == fresh.Token {
				t.Fatalf("resumed start = %+v, want directory %q and a new token (fresh: %+v)", resumed, workspace, fresh)
			}
			if !resumed.Foreground || resumed.SessionLeader || !resumed.ParentLeads {
				t.Fatalf("resumed start = %+v, want the foreground job of the window's shell", resumed)
			}
			emitterPing(t, second, window, logPath, resumed.Pid, 1)

			// Suspending the program gives the terminal back to the shell,
			// and fg hands it to the same process again. A wrapper around the
			// program used to lose it on the second stop.
			for round := 1; round <= 2; round++ {
				typeIntoWindow(t, second, window, "\x1a")
				waitForWindowForeground(t, window, resumed.Pid, false)
				waitForShellLine(t, second, window, logPath, fmt.Sprintf("shell-after-stop-%d", round))
				if !processIDAlive(resumed.Pid) {
					t.Fatalf("stop %d ended the program", round)
				}
				typeIntoWindow(t, second, window, "fg\n")
				waitForWindowForeground(t, window, resumed.Pid, true)
				emitterPing(t, second, window, logPath, resumed.Pid, round+1)
			}

			// The second restore resumes what the resumed program itself
			// reported under the second window's token.
			state = waitForProgramResume(t, second, reportedGeneration(2))
			if !state.ProgramResume.ShellWindow {
				t.Fatalf("carried %+v, want a shell window", state.ProgramResume)
			}
			second.close()
			waitForEmitter(t, "the second program to exit", func() bool { return !processIDAlive(resumed.Pid) })

			third := newMuxServerWithSize("emitter-third", 80, 24)
			t.Cleanup(third.close)
			window, err = third.createWindow(createWindowOptionsForRestore(state, false))
			if err != nil {
				t.Fatal(err)
			}
			again := waitForEmitterStarts(t, logPath, 3)
			if !again.Resumed || again.Generation != 2 || again.Cwd != workspace || again.Token == resumed.Token {
				t.Fatalf("second resumed start = %+v, want directory %q and a new token", again, workspace)
			}
			waitForProgramResume(t, third, reportedGeneration(3))

			// A clear from the running program removes its command, and the
			// one the helper reported for the same process with it.
			typeIntoWindow(t, third, window, "clear\n")
			waitForEmitter(t, "the cleared command to leave the snapshot", func() bool {
				third.identifyProgramResumeOwners()
				restore := third.restoreSnapshot()
				return len(restore.Windows) == 1 && restore.Windows[0].ProgramResume == nil
			})
			emitterPing(t, third, window, logPath, again.Pid, 1)

			// Quitting leaves the shell, still with nothing to resume.
			typeIntoWindow(t, third, window, "quit\n")
			waitForShellLine(t, third, window, logPath, "shell-after-quit")
			third.identifyProgramResumeOwners()
			restore := third.restoreSnapshot()
			if len(restore.Windows) != 1 || restore.Windows[0].ProgramResume != nil {
				t.Fatalf("after quit the snapshot carries %+v, want one window with no command", restore.Windows)
			}
			if records, _ := emitterLog(t, logPath); len(emitterStarts(records)) != 3 {
				t.Fatalf("the program started %d times, want 3", len(emitterStarts(records)))
			}
		})
	}
}

// A window whose own command is the program is resumed directly. A report
// with no directory resumes where the program's process was, not where the
// window started, and the window closes when the resumed program quits.
func TestProgramResumeEmitterAsTheWindowCommand(t *testing.T) {
	scratch, logPath, executable := programResumeEmitterEnvironment(t, "/bin/sh")
	inner := filepath.Join(scratch, "inner")
	if err := os.Mkdir(inner, 0o700); err != nil {
		t.Fatal(err)
	}

	first := newMuxServerWithSize("emitter-command", 80, 24)
	t.Cleanup(first.close)
	_, err := first.createWindow(createWindowOptions{
		cwd:  scratch,
		args: []string{executable, programResumeEmitterCommand, logPath, "nocwd", "chdir=" + inner},
	})
	if err != nil {
		t.Fatal(err)
	}
	fresh := waitForEmitterStarts(t, logPath, 1)
	if fresh.Cwd != inner {
		t.Fatalf("fresh start = %+v, want directory %q", fresh, inner)
	}
	state := waitForProgramResume(t, first, func(resume *programResumeState) bool {
		return resume.Cwd == inner
	})
	if state.ProgramResume.ShellWindow {
		t.Fatalf("carried %+v, want a command window", state.ProgramResume)
	}
	first.close()

	second := newMuxServerWithSize("emitter-command-second", 80, 24)
	t.Cleanup(second.close)
	window, err := second.createWindow(createWindowOptionsForRestore(state, false))
	if err != nil {
		t.Fatal(err)
	}
	resumed := waitForEmitterStarts(t, logPath, 2)
	if !resumed.Resumed || resumed.Generation != 1 || resumed.Cwd != inner ||
		resumed.Token == fresh.Token || len(resumed.Token) < 22 {
		t.Fatalf("resumed start = %+v, want directory %q and a new token", resumed, inner)
	}
	emitterPing(t, second, window, logPath, resumed.Pid, 1)
	typeIntoWindow(t, second, window, "quit\n")
	waitForEmitter(t, "the window to close with its program", func() bool {
		second.mu.Lock()
		defer second.mu.Unlock()
		return window.closed
	})
}

// A report signed with the wrong token is never resumed.
func TestProgramResumeEmitterWithAWrongSignature(t *testing.T) {
	_, logPath, executable := programResumeEmitterEnvironment(t, "/bin/sh")
	server := newMuxServerWithSize("emitter-badmac", 80, 24)
	t.Cleanup(server.close)
	window, err := server.createWindow(createWindowOptions{
		args: []string{executable, programResumeEmitterCommand, logPath, "badmac"},
	})
	if err != nil {
		t.Fatal(err)
	}
	fresh := waitForEmitterStarts(t, logPath, 1)
	// The report was written before the start record, and the answer to a
	// ping comes after the server has had the terminal's output to read.
	emitterPing(t, server, window, logPath, fresh.Pid, 1)
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) {
		server.identifyProgramResumeOwners()
		restore := server.restoreSnapshot()
		if len(restore.Windows) != 1 || restore.Windows[0].ProgramResume != nil {
			t.Fatalf("the snapshot carries %+v, want one window with no command", restore.Windows)
		}
		time.Sleep(50 * time.Millisecond)
	}
}
