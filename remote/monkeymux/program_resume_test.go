package main

import (
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

const programResumeTestToken = "dummy-token-replace-me"

// oscText encodes a free-text value of an OSC 7501 or OSC 7577 report.
func oscText(text string) string {
	return base64.StdEncoding.EncodeToString([]byte(text))
}

func programResumeArgv(arguments ...string) string {
	encoded := make([]string, len(arguments))
	for index, argument := range arguments {
		encoded[index] = oscText(argument)
	}
	return "argv=" + strings.Join(encoded, ",")
}

// signedProgramResume appends the mac a program holding token would send.
func signedProgramResume(body string, token string) string {
	return body + ":mac=" + programResumeMac(body, token)
}

func programResumeOsc(body string) string {
	return "\x1b]7577;" + body + "\x1b\\"
}

func noProgramResumeHistory(int, int64, string) (older, repeated bool) { return false, false }

func TestProgramResumeMacMatchesSpecVector(t *testing.T) {
	got := programResumeMac("pid=74877:time=1795543200:clear=1", programResumeTestToken)
	want := "c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93"
	if got != want {
		t.Fatalf("mac = %s, want the spec's %s", got, want)
	}
}

func TestParseProgramResumeBody(t *testing.T) {
	now := time.Unix(1795543200, 0)
	directory := t.TempDir()
	program := filepath.Join(directory, "nvim")
	base := "pid=74877:time=1795543200"
	for _, test := range []struct {
		name    string
		body    string
		verdict programResumeVerdict
		argv    []string
		cwd     string
	}{
		{
			name:    "command with a directory",
			body:    signedProgramResume(base+":"+programResumeArgv("lazygit")+":cwd="+oscText(directory), programResumeTestToken),
			verdict: programResumeAccepted,
			argv:    []string{"lazygit"},
			cwd:     directory,
		},
		{
			name: "keys in any order, absolute program, empty and odd arguments",
			body: signedProgramResume(
				programResumeArgv(program, "-S", "", "a b", "$(x)")+":time=1795543200:pid=74877",
				programResumeTestToken,
			),
			verdict: programResumeAccepted,
			argv:    []string{program, "-S", "", "a b", "$(x)"},
		},
		{
			name: "base64 without padding",
			body: signedProgramResume(
				base+":argv="+base64.RawStdEncoding.EncodeToString([]byte("vi")),
				programResumeTestToken,
			),
			verdict: programResumeAccepted,
			argv:    []string{"vi"},
		},
		{
			name:    "clear",
			body:    signedProgramResume(base+":clear=1", programResumeTestToken),
			verdict: programResumeAccepted,
		},
		{
			name:    "unknown key is ignored",
			body:    signedProgramResume(base+":future=x:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeAccepted,
			argv:    []string{"vi"},
		},
		{
			name:    "value outside the protocol's characters",
			body:    signedProgramResume(base+":future=hello world:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "need naming known keys",
			body:    signedProgramResume(base+":need=argv,cwd:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeAccepted,
			argv:    []string{"vi"},
		},
		{
			name:    "time at the edge of the window",
			body:    signedProgramResume("pid=74877:time=1795543140:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeAccepted,
			argv:    []string{"vi"},
		},
		// The spec's table of invalid reports.
		{
			name:    "wrong mac",
			body:    signedProgramResume(base+":"+programResumeArgv("vi"), "another-token-0123456789"),
			verdict: programResumeIgnored,
		},
		{
			name:    "no mac",
			body:    base + ":" + programResumeArgv("vi"),
			verdict: programResumeIgnored,
		},
		{
			name: "mac not last",
			body: "pid=74877:mac=" + programResumeMac(base+":"+programResumeArgv("vi"), programResumeTestToken) +
				":time=1795543200:" + programResumeArgv("vi"),
			verdict: programResumeIgnored,
		},
		{
			name:    "time far from the clock",
			body:    signedProgramResume("pid=74877:time=1795543100:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeIgnored,
		},
		{
			name:    "time ahead of the clock",
			body:    signedProgramResume("pid=74877:time=1795543261:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeIgnored,
		},
		{
			name:    "no time",
			body:    signedProgramResume("pid=74877:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeIgnored,
		},
		{
			name:    "time too large to represent",
			body:    signedProgramResume("pid=74877:time=99999999999999999999:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeIgnored,
		},
		{
			name:    "relative program path",
			body:    signedProgramResume(base+":"+programResumeArgv("./run.sh"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "argv and clear together",
			body:    signedProgramResume(base+":"+programResumeArgv("vi")+":clear=1", programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "relative cwd",
			body:    signedProgramResume(base+":"+programResumeArgv("vi")+":cwd="+oscText("src/project"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "need names a key this terminal lacks",
			body:    signedProgramResume(base+":need=env:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		// Other strict-parsing rules.
		{
			name:    "program that is an option",
			body:    signedProgramResume(base+":"+programResumeArgv("-c", "id"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "empty argv",
			body:    signedProgramResume(base+":argv=", programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "neither argv nor clear",
			body:    signedProgramResume(base, programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "clear with another value",
			body:    signedProgramResume(base+":clear=0", programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "repeated key",
			body:    signedProgramResume(base+":"+programResumeArgv("vi")+":"+programResumeArgv("id"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "pair without a value",
			body:    signedProgramResume(base+":stray:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "argument that is not base64",
			body:    signedProgramResume(base+":argv=dmk,!!!", programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "wrong base64 padding",
			body:    signedProgramResume(base+":argv=dmk==", programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "control character in an argument",
			body:    signedProgramResume(base+":"+programResumeArgv("vi", "a\x1bb"), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name:    "invalid UTF-8 in an argument",
			body:    signedProgramResume(base+":argv=dmk,"+base64.StdEncoding.EncodeToString([]byte{0xff, 0xfe}), programResumeTestToken),
			verdict: programResumeRejected,
		},
		{
			name: "too many arguments",
			body: signedProgramResume(
				base+":"+programResumeArgv(append([]string{"vi"}, make([]string, programResumeMaxArgvElements)...)...),
				programResumeTestToken,
			),
			verdict: programResumeRejected,
		},
		{
			name:    "pid that is not a positive integer",
			body:    signedProgramResume("pid=0:time=1795543200:"+programResumeArgv("vi"), programResumeTestToken),
			verdict: programResumeIgnored,
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			pid, record, verdict := parseProgramResumeBody(test.body, programResumeTestToken, now, noProgramResumeHistory)
			if verdict != test.verdict {
				t.Fatalf("verdict = %d, want %d", verdict, test.verdict)
			}
			if verdict == programResumeIgnored {
				return
			}
			if pid != 74877 {
				t.Fatalf("pid = %d, want 74877", pid)
			}
			if !reflect.DeepEqual(record.argv, test.argv) || record.cwd != test.cwd {
				t.Fatalf("record = %q in %q, want %q in %q", record.argv, record.cwd, test.argv, test.cwd)
			}
		})
	}
}

func TestParseProgramResumeBodyNeedsAToken(t *testing.T) {
	body := signedProgramResume("pid=74877:time=1795543200:clear=1", "")
	if _, _, verdict := parseProgramResumeBody(body, "", time.Unix(1795543200, 0), noProgramResumeHistory); verdict != programResumeIgnored {
		t.Fatalf("a window without a token accepted a report: %d", verdict)
	}
}

func TestProgramResumeTokensAreUniqueAndWellFormed(t *testing.T) {
	seen := map[string]bool{}
	for range 64 {
		token := newProgramResumeToken()
		if len(token) < 22 || len(token) > 64 {
			t.Fatalf("token %q is not 22 to 64 characters", token)
		}
		for _, char := range token {
			if !strings.ContainsRune("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-", char) {
				t.Fatalf("token %q has a character outside [A-Za-z0-9_-]", token)
			}
		}
		if seen[token] {
			t.Fatalf("token %q was issued twice", token)
		}
		seen[token] = true
	}
}

func TestProgramResumeTokenReplacesAnInheritedOne(t *testing.T) {
	env := withProgramResumeToken([]string{"A=1", "OSC7577_TOKEN=outer", "B=2"}, "inner")
	if want := []string{"A=1", "B=2", "OSC7577_TOKEN=inner"}; !reflect.DeepEqual(env, want) {
		t.Fatalf("environment = %q, want %q", env, want)
	}
	env = withProgramResumeToken([]string{"OSC7577_TOKEN=outer"}, "")
	if len(env) != 0 {
		t.Fatalf("the outer terminal's token was passed on: %q", env)
	}
	// Windows reads osc7577_token as the same variable.
	env = withProgramResumeTokenFor("windows", []string{"osc7577_token=outer", "A=1"}, "")
	if want := []string{"A=1"}; !reflect.DeepEqual(env, want) {
		t.Fatalf("environment = %q, want %q", env, want)
	}
	env = withProgramResumeTokenFor("linux", []string{"osc7577_token=other", "A=1"}, "inner")
	if want := []string{"osc7577_token=other", "A=1", "OSC7577_TOKEN=inner"}; !reflect.DeepEqual(env, want) {
		t.Fatalf("environment = %q, want %q", env, want)
	}
}

// reportProgramResume sends a report through the window's output scan in two
// reads, as a PTY may deliver it.
func reportProgramResume(window *muxWindow, body string) {
	sequence := programResumeOsc(signedProgramResume(body, window.programResumeToken))
	window.observeTerminalMetadataLocked([]byte(sequence[:len(sequence)/2]))
	window.observeTerminalMetadataLocked([]byte(sequence[len(sequence)/2:]))
}

func programResumeBodyNow(pid int, offset int, rest string) string {
	return programResumeBodyAt(time.Now().Unix(), pid, offset, rest)
}

// programResumeBodyAt times a report from one reading of the clock, for tests
// that depend on the order of several reports.
func programResumeBodyAt(base int64, pid int, offset int, rest string) string {
	return fmt.Sprintf("pid=%d:time=%d:%s", pid, base+int64(offset), rest)
}

func TestWindowKeepsProgramResumeRecords(t *testing.T) {
	self := os.Getpid()
	base := time.Now().Unix()
	window := &muxWindow{programResumeToken: programResumeTestToken}
	command := func() []string {
		candidates := window.programResumeCandidatesLocked()
		if len(candidates) == 0 {
			return nil
		}
		return candidates[0].state.Argv
	}

	reportProgramResume(window, programResumeBodyAt(base, self, 0, programResumeArgv("nvim", "-S", "one")))
	if got := command(); !reflect.DeepEqual(got, []string{"nvim", "-S", "one"}) {
		t.Fatalf("command = %q after the first report", got)
	}

	// A later report replaces the command; an older one cannot come back.
	reportProgramResume(window, programResumeBodyAt(base, self, 5, programResumeArgv("nvim", "-S", "two")))
	reportProgramResume(window, programResumeBodyAt(base, self, 1, programResumeArgv("nvim", "-S", "one")))
	if got := command(); !reflect.DeepEqual(got, []string{"nvim", "-S", "two"}) {
		t.Fatalf("command = %q, want the newer report's", got)
	}

	// Output that does not hold the token changes nothing.
	forged := programResumeBodyAt(base, self, 9, programResumeArgv("sh", "-c", "id"))
	window.observeTerminalMetadataLocked([]byte(programResumeOsc(signedProgramResume(forged, "guess"))))
	if got := command(); !reflect.DeepEqual(got, []string{"nvim", "-S", "two"}) {
		t.Fatalf("command = %q after a forged report", got)
	}

	// A rejected report removes the owner's command rather than keeping the
	// old one, and the old report still cannot be replayed.
	reportProgramResume(window, programResumeBodyAt(base, self, 6, programResumeArgv("./relative")))
	if got := command(); got != nil {
		t.Fatalf("command = %q after a rejected report", got)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 5, programResumeArgv("nvim", "-S", "two")))
	if got := command(); got != nil {
		t.Fatalf("command = %q: an older report was replayed", got)
	}

	reportProgramResume(window, programResumeBodyAt(base, self, 7, programResumeArgv("nvim")))
	reportProgramResume(window, programResumeBodyAt(base, self, 8, "clear=1"))
	if got := command(); got != nil {
		t.Fatalf("command = %q after clear", got)
	}
	// Output that is shown again must not undo the clear: neither the older
	// report nor one already taken in the clear's own second.
	reportProgramResume(window, programResumeBodyAt(base, self, 7, programResumeArgv("nvim")))
	if got := command(); got != nil {
		t.Fatalf("command = %q: an older report undid the clear", got)
	}
	// Times are whole seconds, so a program can clear and report its next
	// command with the same time. Reports apply in the order of the stream.
	reportProgramResume(window, programResumeBodyAt(base, self, 8, programResumeArgv("nvim", "-S", "three")))
	if got := command(); !reflect.DeepEqual(got, []string{"nvim", "-S", "three"}) {
		t.Fatalf("command = %q, want the one reported in the clear's second", got)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 8, programResumeArgv("nvim", "-S", "four")))
	reportProgramResume(window, programResumeBodyAt(base, self, 8, programResumeArgv("nvim", "-S", "three")))
	if got := command(); !reflect.DeepEqual(got, []string{"nvim", "-S", "four"}) {
		t.Fatalf("command = %q: a report already taken in the same second replaced a newer one", got)
	}
	// A clear sent again is still a clear, and what it removed stays removed.
	reportProgramResume(window, programResumeBodyAt(base, self, 8, "clear=1"))
	if got := command(); got != nil {
		t.Fatalf("command = %q after a second clear in the same second", got)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 8, programResumeArgv("nvim", "-S", "four")))
	if got := command(); got != nil {
		t.Fatalf("command = %q: a report already taken undid the second clear", got)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 9, programResumeArgv("nvim")))
	if got := command(); got == nil {
		t.Fatal("a later report did not set a command after clear")
	}
}

func TestProgramResumeRecordEndsWithItsOwner(t *testing.T) {
	window := &muxWindow{programResumeToken: programResumeTestToken}
	dead := exitedProcessID(t)

	reportProgramResume(window, programResumeBodyNow(dead, 0, programResumeArgv("nvim")))
	if got := window.programResumeCandidatesLocked(); len(got) != 0 {
		t.Fatalf("a process that is not running got a command: %+v", got)
	}

	reportProgramResume(window, programResumeBodyNow(os.Getpid(), 0, programResumeArgv("nvim")))
	window.programResume[dead] = programResumeRecord{argv: []string{"gone"}, time: 1, accepted: 99}
	window.dropExitedProgramResumeLocked()
	if _, kept := window.programResume[dead]; kept {
		t.Fatal("the exited owner's record was kept")
	}
	if got := window.programResumeCandidatesLocked(); len(got) != 1 {
		t.Fatalf("the running owner's record was dropped: %+v", got)
	}
}

func TestWindowKeepsABoundedNumberOfProgramResumeOwners(t *testing.T) {
	window := &muxWindow{programResumeToken: programResumeTestToken}
	self := os.Getpid()
	reportProgramResume(window, programResumeBodyNow(self, 0, programResumeArgv("nvim")))
	// Short-lived children that reported and ended must not push out the
	// owner that still runs.
	for index := 1; index <= programResumeMaxRecords*2; index++ {
		window.programResumeClock++
		window.programResume[2000000000+index] = programResumeRecord{
			argv: []string{"gone"}, accepted: window.programResumeClock,
		}
	}
	reportProgramResume(window, programResumeBodyNow(os.Getppid(), 0, programResumeArgv("parent")))
	if len(window.programResume) != 2 {
		t.Fatalf("window keeps %d owners, want the two that run", len(window.programResume))
	}
	if _, kept := window.programResume[self]; !kept {
		t.Fatal("the running owner's command was evicted in favour of exited ones")
	}
}

// Evicting or clearing a command must not let an older report of the same
// owner back in.
func TestProgramResumeReplayProtectionOutlivesTheRecord(t *testing.T) {
	window := &muxWindow{programResumeToken: programResumeTestToken}
	self, base := os.Getpid(), time.Now().Unix()
	original := programResumeBodyAt(base, self, 0, programResumeArgv("nvim"))
	reportProgramResume(window, original)
	reportProgramResume(window, programResumeBodyAt(base, self, 1, "clear=1"))
	for index := 1; index <= programResumeMaxRecords*2; index++ {
		reportProgramResume(window, programResumeBodyAt(base, 2000000000+index, 2, "clear=1"))
	}
	reportProgramResume(window, original)
	if got := window.programResumeCandidatesLocked(); len(got) != 0 {
		t.Fatalf("a cleared command came back from a replayed report: %+v", got)
	}

	// An owner evicted by the cap on commands cannot report its way back
	// with the report that was evicted.
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	window = &muxWindow{programResumeToken: programResumeTestToken}
	reportProgramResume(window, original)
	for range programResumeMaxRecords {
		standIn := exec.Command(executable)
		standIn.Env = append(os.Environ(), "MONKEYMUX_TEST_STAND_IN=1")
		if err := standIn.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			_ = standIn.Process.Kill()
			_ = standIn.Wait()
		})
		reportProgramResume(window, programResumeBodyAt(base, standIn.Process.Pid, 1, programResumeArgv("other")))
	}
	if _, kept := window.programResume[self]; kept || len(window.programResume) != programResumeMaxRecords {
		t.Fatalf("the least recent of %d owners was not evicted", len(window.programResume))
	}
	reportProgramResume(window, original)
	if _, back := window.programResume[self]; back {
		t.Fatal("an evicted command came back from its own replayed report")
	}

	// Past the cap on remembered times, the oldest becomes a floor for all.
	window = &muxWindow{programResumeToken: programResumeTestToken}
	reportProgramResume(window, original)
	reportProgramResume(window, programResumeBodyAt(base, self, 1, "clear=1"))
	for index := 1; index <= programResumeMaxTimes; index++ {
		window.noteProgramResumeTimeLocked(2000000000+index, programResumeTime{time: base + 2}, time.Unix(base, 0))
	}
	if _, remembered := window.programResumeTimes[self]; remembered {
		t.Fatal("the oldest time was not the one forgotten")
	}
	reportProgramResume(window, original)
	if got := window.programResumeCandidatesLocked(); len(got) != 0 {
		t.Fatalf("a forgotten time let a replayed report in: %+v", got)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 3, programResumeArgv("nvim")))
	if got := window.programResumeCandidatesLocked(); len(got) != 1 {
		t.Fatal("a later report was refused")
	}
}

// A command that named no directory runs where its owner was, read from the
// system, never where an unsigned OSC 7 says the window is.
func TestProgramResumeDirectoryIgnoresOsc7(t *testing.T) {
	previousInspect, previousDirectory := inspectProgramResumeOwner, inspectProgramResumeOwnerDirectory
	t.Cleanup(func() {
		inspectProgramResumeOwner, inspectProgramResumeOwnerDirectory = previousInspect, previousDirectory
	})
	ownerDirectory, elsewhere := t.TempDir(), t.TempDir()
	started := time.Unix(1795543200, 0)
	inspectProgramResumeOwner = func(int) processSnapshot {
		return processSnapshot{known: true, running: true, started: started}
	}
	inspectProgramResumeOwnerDirectory = func(int) string { return ownerDirectory }

	window := &muxWindow{id: "@1", programResumeToken: programResumeTestToken}
	server := &muxServer{windows: []*muxWindow{window}}
	reportProgramResume(window, programResumeBodyNow(os.Getpid(), 0, programResumeArgv("make")))
	window.observeTerminalMetadataLocked([]byte("\x1b]7;file://localhost" + filepath.ToSlash(elsewhere) + "\x1b\\"))
	server.identifyProgramResumeOwners()

	chosen := chooseProgramResume(window.programResumeCandidatesLocked())
	if chosen == nil || chosen.Cwd != ownerDirectory {
		t.Fatalf("chose %+v, want the owner's directory %q", chosen, ownerDirectory)
	}

	// With no directory known at all, the command starts where a new shell
	// would, and the old process's terminal modes are not carried over.
	home := t.TempDir()
	setTestHomeDir(t, home)
	program, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if !programResumeRunnable(programResumeState{Argv: []string{program}}) {
		t.Skip("the default shell cannot run a reported command")
	}
	options := createWindowOptionsForRestore(restoreWindowState{
		Cwd:                   elsewhere,
		CursorVisibilityKnown: true,
		PrivateModes:          map[string]bool{"1049": true, "7": false},
		ProgramResume:         &programResumeState{Argv: []string{program}},
	}, false)
	if options.programResume == nil || options.cwd != home {
		t.Fatalf("directory = %q, want the home directory %q", options.cwd, home)
	}
	if options.cursorVisibilityKnown || len(options.privateModes) != 0 {
		t.Fatalf("the old process's modes were carried over: %+v", options.privateModes)
	}
}

func TestChooseProgramResumePrefersAnAncestor(t *testing.T) {
	previous, previousInspect := processTableForProgramResume, inspectProgramResumeOwner
	t.Cleanup(func() {
		processTableForProgramResume, inspectProgramResumeOwner = previous, previousInspect
	})
	started := time.Unix(1795543200, 0)
	inspectProgramResumeOwner = func(pid int) processSnapshot {
		switch pid {
		case 50: // a zombie
			return processSnapshot{known: true, started: started}
		case 60: // a later process with the owner's pid
			return processSnapshot{known: true, running: true, started: started.Add(time.Hour)}
		case 70: // nothing can be learned
			return processSnapshot{}
		}
		return processSnapshot{known: true, running: true, started: started}
	}
	processTableForProgramResume = func() map[int]processInfo {
		return map[int]processInfo{
			10: {pid: 10, ppid: 1},
			20: {pid: 20, ppid: 10},
			30: {pid: 30, ppid: 20},
			40: {pid: 40, ppid: 10},
		}
	}
	candidate := func(pid int, accepted uint64, name string) programResumeCandidate {
		return programResumeCandidate{pid: pid, accepted: accepted, state: programResumeState{Argv: []string{name}}}
	}

	if got := chooseProgramResume(nil); got != nil {
		t.Fatalf("chose %+v from nothing", got)
	}
	// An agent and the editor it started: the agent brings the editor back.
	got := chooseProgramResume([]programResumeCandidate{candidate(30, 9, "editor"), candidate(20, 1, "agent")})
	if got == nil || got.Argv[0] != "agent" {
		t.Fatalf("chose %+v, want the ancestor", got)
	}
	// Two jobs of one shell: the more recent report wins.
	got = chooseProgramResume([]programResumeCandidate{candidate(20, 3, "first"), candidate(40, 4, "second")})
	if got == nil || got.Argv[0] != "second" {
		t.Fatalf("chose %+v, want the most recent report", got)
	}
	// An owner that is a zombie, or whose pid now names another process, has
	// exited; one that cannot be inspected is taken at kill(2)'s word.
	identified := func(pid int, name string) programResumeCandidate {
		entry := candidate(pid, 9, name)
		entry.started, entry.identified = started, true
		return entry
	}
	got = chooseProgramResume([]programResumeCandidate{
		identified(50, "zombie"), identified(60, "reused"), candidate(20, 1, "running"),
	})
	if got == nil || got.Argv[0] != "running" {
		t.Fatalf("chose %+v, want the owner that still runs", got)
	}
	if got = chooseProgramResume([]programResumeCandidate{identified(60, "reused")}); got != nil {
		t.Fatalf("chose %+v for a pid that names another process", got)
	}
	if got = chooseProgramResume([]programResumeCandidate{identified(70, "unknown")}); got == nil {
		t.Fatal("dropped an owner that could not be inspected")
	}
}

// One owner cannot grow the window's memory of a second without bound: past
// the limit nothing more is taken at that time except a clear.
func TestProgramResumeBoundsReportsPerSecond(t *testing.T) {
	self := os.Getpid()
	base := time.Now().Unix()
	window := &muxWindow{programResumeToken: programResumeTestToken}
	for index := 1; index <= programResumeMaxReportsPerSecond; index++ {
		if kept := window.programResumeTimes[self]; kept.exclusive {
			t.Fatalf("the second closed after %d reports, want %d", index-1, programResumeMaxReportsPerSecond)
		}
		reportProgramResume(window, programResumeBodyAt(base, self, 0, programResumeArgv("nvim", strconv.Itoa(index))))
	}
	last := strconv.Itoa(programResumeMaxReportsPerSecond)
	if got := window.programResumeCandidatesLocked(); len(got) != 1 || got[0].state.Argv[1] != last {
		t.Fatalf("candidates = %+v, want the command reported last", got)
	}
	if kept := window.programResumeTimes[self]; !kept.exclusive || len(kept.seen) != 0 {
		t.Fatalf("remembered %+v, want the second closed", kept)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 0, programResumeArgv("nvim", "more")))
	if got := window.programResumeCandidatesLocked(); len(got) != 1 || got[0].state.Argv[1] != last {
		t.Fatalf("candidates = %+v: a report past the limit was taken", got)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 0, "clear=1"))
	if got := window.programResumeCandidatesLocked(); len(got) != 0 {
		t.Fatalf("candidates = %+v after a clear past the limit", got)
	}
	reportProgramResume(window, programResumeBodyAt(base, self, 1, programResumeArgv("nvim", "next")))
	if got := window.programResumeCandidatesLocked(); len(got) != 1 || got[0].state.Argv[1] != "next" {
		t.Fatalf("candidates = %+v, want the next second's command", got)
	}
}

// A report as long as the limit allows survives every way a PTY can split it.
func TestProgramResumeLongestReportSurvivesAnySplit(t *testing.T) {
	self := os.Getpid()
	now := time.Now().Unix()
	prefix := fmt.Sprintf("pid=%d:time=%d:argv=%s:pad=", self, now, oscText("nvim"))
	room := programResumeMaxBodyBytes - len(prefix) - len(":mac=") - programResumeMacHexSize
	signed := signedProgramResume(prefix+strings.Repeat("A", room), programResumeTestToken)
	if len(signed) != programResumeMaxBodyBytes {
		t.Fatalf("test body is %d bytes, want %d", len(signed), programResumeMaxBodyBytes)
	}
	sequence := programResumeOsc(signed)
	for _, split := range []int{1, 2, len(sequence) / 2, len(sequence) - 2, len(sequence) - 1} {
		window := &muxWindow{programResumeToken: programResumeTestToken}
		window.observeTerminalMetadataLocked([]byte(sequence[:split]))
		window.observeTerminalMetadataLocked([]byte(sequence[split:]))
		if got := window.programResumeCandidatesLocked(); len(got) != 1 {
			t.Fatalf("split at %d of %d: the report was lost", split, len(sequence))
		}
	}
	over := signedProgramResume(prefix+strings.Repeat("A", room+1), programResumeTestToken)
	window := &muxWindow{programResumeToken: programResumeTestToken}
	window.observeTerminalMetadataLocked([]byte(programResumeOsc(over)))
	if got := window.programResumeCandidatesLocked(); len(got) != 0 {
		t.Fatal("a report over the limit was taken")
	}
}

// A command is taken only when the helper that starts it again can report it
// too, whatever pid the helper gets and with or without padding.
func TestProgramResumeCommandsFitTheHelpersReport(t *testing.T) {
	self := os.Getpid()
	const longestPid = 1<<31 - 1
	later := time.Unix(99999999999, 0)
	fixed := programResumeLongestReportBytes([]string{"nvim", ""}, "")
	// The second argument's unpadded base64 fills the body exactly.
	fits := []string{"nvim", strings.Repeat("a", (programResumeMaxBodyBytes-fixed)/4*3)}
	if size := programResumeLongestReportBytes(fits, ""); size > programResumeMaxBodyBytes || size < programResumeMaxBodyBytes-3 {
		t.Fatalf("test command needs %d bytes, want just under %d", size, programResumeMaxBodyBytes)
	}
	tooLong := []string{"nvim", fits[1] + "aaa"}
	report := func(arguments []string) []programResumeCandidate {
		raw := make([]string, len(arguments))
		for index, argument := range arguments {
			raw[index] = base64.RawStdEncoding.EncodeToString([]byte(argument))
		}
		window := &muxWindow{programResumeToken: programResumeTestToken}
		reportProgramResume(window, programResumeBodyNow(self, 0, "argv="+strings.Join(raw, ",")))
		return window.programResumeCandidatesLocked()
	}
	if got := report(fits); len(got) != 1 {
		t.Fatal("a command the helper can report was not taken")
	}
	if programResumeReport(longestPid, later, programResumeLaunch{Argv: fits}, programResumeTestToken) == "" {
		t.Fatal("the helper could not report a command that was taken")
	}
	// With this pid the program's own report is within the limit, but the
	// helper's could be over it.
	if got := report(tooLong); len(got) != 0 {
		t.Fatal("a command the helper might not be able to report was taken")
	}
	if programResumeReport(longestPid, later, programResumeLaunch{Argv: tooLong}, programResumeTestToken) != "" {
		t.Fatal("the test's longer command still fits the helper's report")
	}

	// Restore adds the owner's directory to a command reported without
	// one. When the two no longer fit together the helper must send nothing,
	// so that it falls back to the command alone, which the window takes.
	directory := string(filepath.Separator) + "work"
	if programResumeReport(self, time.Now(), programResumeLaunch{Argv: fits, Cwd: directory}, programResumeTestToken) != "" {
		t.Fatal("the helper sent a report with a directory that the window would refuse")
	}
	alone := programResumeReport(self, time.Now(), programResumeLaunch{Argv: fits}, programResumeTestToken)
	window := &muxWindow{programResumeToken: programResumeTestToken}
	window.observeTerminalMetadataLocked([]byte(alone))
	if got := window.programResumeCandidatesLocked(); len(got) != 1 || !reflect.DeepEqual(got[0].state.Argv, fits) {
		t.Fatal("the helper's report of the command alone was not taken")
	}

	// 255 ten-byte arguments fit; with padding they would not.
	arguments := []string{"nvim"}
	for index := 0; index < 255; index++ {
		arguments = append(arguments, fmt.Sprintf("argument%02d", index%100))
	}
	if got := report(arguments); len(got) != 1 || !reflect.DeepEqual(got[0].state.Argv, arguments) {
		t.Fatal("a long command was not taken")
	}
	again := programResumeReport(longestPid, later, programResumeLaunch{Argv: arguments}, programResumeTestToken)
	if again == "" {
		t.Fatal("the helper could not report a command that a program could")
	}
}

// A server with elevated privileges takes no reports and resumes nothing
// unless it is told to.
func TestProgramResumeNeedsOptInWhenElevated(t *testing.T) {
	previous := programResumeElevated
	t.Cleanup(func() { programResumeElevated = previous })
	program, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	state := restoreWindowState{ProgramResume: &programResumeState{Argv: []string{program}}}
	// Without a shell that can run a command, only the switch is checked.
	runnable := programResumeRunnable(*state.ProgramResume)
	for _, test := range []struct {
		elevated bool
		setting  string
		want     bool
	}{
		{false, "", true},
		{false, "0", false},
		{false, "1", true},
		{true, "", false},
		{true, "0", false},
		{true, "1", true},
		{true, "yes", false},
	} {
		programResumeElevated = func() bool { return test.elevated }
		t.Setenv(programResumeDisableEnv, test.setting)
		if got := programResumeEnabled(); got != test.want {
			t.Errorf("elevated %v, setting %q: enabled = %v, want %v", test.elevated, test.setting, got, test.want)
		}
		if got := programResumeForRestore(state, "") != nil; runnable && got != test.want {
			t.Errorf("elevated %v, setting %q: restore resumes = %v, want %v", test.elevated, test.setting, got, test.want)
		}
	}
}

func TestRestoreRunsTheReportedProgramResumeCommand(t *testing.T) {
	// The test binary is a program every platform can find.
	program, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if !programResumeRunnable(programResumeState{Argv: []string{program}}) {
		t.Skip("the default shell cannot run a reported command")
	}
	directory := t.TempDir()
	resume := &programResumeState{Argv: []string{program, "-S", "session file.vim"}, Cwd: directory}

	options := createWindowOptionsForRestore(restoreWindowState{
		CurrentCommand: "nvim",
		Cwd:            t.TempDir(),
		LaunchCommand:  "nvim",
		ProgramResume:  resume,
	}, false)
	if options.programResume != resume || options.command != "" || options.cwd != directory {
		t.Fatalf("options = %+v, want the reported command in its directory", options)
	}

	// An agent MonkeyMux has no session for comes back the way it reported.
	options = createWindowOptionsForRestore(restoreWindowState{
		AgentTool:     "claude",
		ProgramResume: &programResumeState{Argv: []string{program, "--resume", "abc"}},
	}, false)
	if options.programResume == nil || options.command != "" || options.agentTool != "claude" {
		t.Fatalf("options = %+v, want the agent's reported command", options)
	}

	// With a known session MonkeyMux's own resume keeps its flags and binding.
	options = createWindowOptionsForRestore(restoreWindowState{
		AgentTool:      "claude",
		AgentSessionID: "saved",
		ProgramResume:  &programResumeState{Argv: []string{"claude", "--resume", "abc"}},
	}, false)
	if options.programResume != nil || !strings.Contains(options.command, "saved") {
		t.Fatalf("options = %+v, want MonkeyMux's own agent resume", options)
	}

	for name, state := range map[string]*programResumeState{
		"directory that is gone": {Argv: []string{"nvim"}, Cwd: filepath.Join(directory, "missing")},
		"relative program":       {Argv: []string{"./nvim"}},
		"program that is a flag": {Argv: []string{"-c", "id"}},
		"no command":             {},
		"NUL in an argument":     {Argv: []string{"nvim", "a\x00b"}},
	} {
		options := createWindowOptionsForRestore(restoreWindowState{
			CurrentCommand: "nvim",
			LaunchCommand:  "nvim",
			ProgramResume:  state,
		}, false)
		if options.programResume != nil {
			t.Fatalf("%s: restored %+v", name, options.programResume)
		}
	}
}

// exitedProcessID returns the pid of a process that has already exited.
func exitedProcessID(t *testing.T) int {
	t.Helper()
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	command := exec.Command(executable, "-test.run=^$")
	if err := command.Run(); err != nil {
		t.Fatal(err)
	}
	return command.Process.Pid
}

// A smoke call of the platform's own elevation check, which the rest of the
// suite replaces: it must run without failing. Its answer is logged, not
// judged: nothing here knows it independently on Windows, and on Unix the
// comparison below only restates the check.
func TestProgramResumeNativeElevationCheck(t *testing.T) {
	elevated := nativeProgramResumeElevated()
	t.Logf("this process is elevated: %v", elevated)
	if runtime.GOOS != "windows" && elevated != (os.Geteuid() == 0) {
		t.Fatalf("elevated = %v with effective uid %d", elevated, os.Geteuid())
	}
}

// A time the window has forgotten still bounds what it takes: if the clock
// steps back, a report from before a cleared command's clear cannot return.
func TestProgramResumeForgottenTimesStillRefuseOlderReports(t *testing.T) {
	self := os.Getpid()
	base := time.Now().Unix()
	window := &muxWindow{programResumeToken: programResumeTestToken}
	reportProgramResume(window, programResumeBodyAt(base, self, 0, programResumeArgv("nvim")))
	reportProgramResume(window, programResumeBodyAt(base, self, 1, "clear=1"))
	// Another owner's report, long after, expires the first owner's time.
	later := time.Unix(base+10*int64(programResumeTimeWindow/time.Second), 0)
	window.noteProgramResumeTimeLocked(self+1, programResumeTime{time: later.Unix()}, later)
	if _, remembered := window.programResumeTimes[self]; remembered {
		t.Fatal("the first owner's time was not forgotten")
	}
	// The clock is back at base (time.Now), and the first report is shown again.
	reportProgramResume(window, programResumeBodyAt(base, self, 0, programResumeArgv("nvim")))
	if got := window.programResumeCandidatesLocked(); len(got) != 0 {
		t.Fatalf("candidates = %+v: a report from before a forgotten clear came back", got)
	}
}
