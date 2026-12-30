//go:build windows

package main

import (
	"bufio"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"
	"unicode/utf16"

	"golang.org/x/sys/windows"
)

const conPtyQuestionHelperEnvironment = "MONKEYMUX_CONPTY_QUESTION_TEST_HELPER"

// runConPtyQuestionHelper is a program that asks the terminal what ConPTY
// asks when it starts, and reports each answer it reads.
func runConPtyQuestionHelper() {
	output, input := windows.Handle(os.Stdout.Fd()), windows.Handle(os.Stdin.Fd())
	var mode uint32
	if windows.GetConsoleMode(output, &mode) != nil ||
		windows.SetConsoleMode(output, mode|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING) != nil ||
		windows.SetConsoleMode(input, windows.ENABLE_VIRTUAL_TERMINAL_INPUT) != nil {
		os.Exit(2)
	}
	fmt.Print("ASKING", conPtyStartupQuery, "\r\n")
	answers := make(chan string)
	go func() {
		var answer []uint16
		buffer := make([]uint16, 64)
		for {
			var count uint32
			if windows.ReadConsole(input, &buffer[0], uint32(len(buffer)), &count, nil) != nil {
				return
			}
			for _, unit := range buffer[:count] {
				answer = append(answer, unit)
				if unit == 'c' {
					answers <- string(utf16.Decode(answer))
					answer = nil
				}
			}
		}
	}()
	// Another answer would follow the first at once.
	patience := time.Minute
	for {
		select {
		case answer := <-answers:
			fmt.Printf("ANSWER %s\r\n", hex.EncodeToString([]byte(answer)))
			patience = 500 * time.Millisecond
		case <-time.After(patience):
			fmt.Print("DONE\r\n")
			time.Sleep(time.Minute)
		}
	}
}

// ConPTY holds a new window's program back for 3 seconds unless its own first
// question is answered. MonkeyMux answers that one when no terminal can, and
// a program that asks the same still gets one answer, from the terminal.
func TestConPtyStartupQuestionIsAnsweredWithoutATerminal(t *testing.T) {
	if os.Getenv(conPtyQuestionHelperEnvironment) == "1" {
		runConPtyQuestionHelper()
		os.Exit(0)
	}
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv(conPtyQuestionHelperEnvironment, "1")
	for _, shown := range []bool{false, true} {
		t.Run(fmt.Sprintf("shown=%v", shown), func(t *testing.T) {
			attached := shown
			server := newMuxServerWithSize("conpty-question", 80, 24)
			t.Cleanup(server.close)
			terminal := &recordingConn{}
			input, keys := io.Pipe()
			t.Cleanup(func() { _ = keys.Close() })
			attach := func() {
				go server.handleAttach(terminal, bufio.NewReader(input), controlMessage{Width: 80, Height: 24})
				for deadline := time.Now().Add(testHangGuard); ; time.Sleep(time.Millisecond) {
					server.mu.Lock()
					clients := server.attachCountLocked()
					server.mu.Unlock()
					if clients > 0 {
						return
					}
					if time.Now().After(deadline) {
						t.Fatal("the terminal did not attach")
					}
				}
			}
			// The terminal answers every question it is sent.
			answered := 0
			answer := func() {
				for ; answered < strings.Count(terminal.String(), conPtyStartupQuery); answered++ {
					if _, err := io.WriteString(keys, conPtyStartupAnswer); err != nil {
						t.Error(err)
					}
				}
			}
			if attached {
				attach()
			}
			window, err := server.createWindow(createWindowOptions{
				args: []string{executable, "-test.run=^TestConPtyStartupQuestionIsAnsweredWithoutATerminal$"},
			})
			if err != nil {
				t.Fatal(err)
			}
			if backend := window.pty.(*winPty).backend.name; backend != "bundled" {
				t.Fatalf("window runs on the %s ConPTY, want the bundled one", backend)
			}
			waitForHistory := func(want string) string {
				t.Helper()
				deadline := time.Now().Add(20 * time.Second)
				for {
					server.mu.Lock()
					history := string(window.history)
					server.mu.Unlock()
					if strings.Contains(history, want) {
						return history
					}
					if time.Now().After(deadline) {
						t.Fatalf("no %q in the window; output %q, terminal %q", want, history, terminal.String())
					}
					if attached {
						answer()
					}
					time.Sleep(5 * time.Millisecond)
				}
			}
			history := waitForHistory("ASKING")
			if started := history[len(conPtyWindowState.FindString(history)):]; !strings.HasPrefix(started, conPtyStartupOutput) {
				t.Fatalf("a window starts with %q, want ConPTY's own %q", history, conPtyStartupOutput)
			}
			if !attached {
				// Only the program's question is left for a terminal. A second
				// one would mean that ConPTY had to give up on its own.
				var pending string
				for deadline := time.Now().Add(testHangGuard); pending == "" && time.Now().Before(deadline); time.Sleep(time.Millisecond) {
					server.mu.Lock()
					pending = string(window.pendingTerminalQueries)
					server.mu.Unlock()
				}
				if pending != conPtyStartupQuery {
					t.Fatalf("questions for the next terminal = %q, want the program's %q", pending, conPtyStartupQuery)
				}
				attach()
				attached = true
			}
			history = waitForHistory("DONE")
			// A terminal that shows the window answers for itself.
			asked := 1
			if shown {
				asked = 2
			}
			if got := strings.Count(terminal.String(), conPtyStartupQuery); got != asked {
				t.Fatalf("the terminal was asked %d times, want %d; terminal %q", got, asked, terminal.String())
			}
			if want := "ANSWER " + hex.EncodeToString([]byte(conPtyStartupAnswer)); strings.Count(history, "ANSWER") != 1 ||
				!strings.Contains(history, want) {
				t.Fatalf("the program read %q, want %s once", history, want)
			}
		})
	}
}

// Only ConPTY's question, the first output of a window, is MonkeyMux's to
// answer. A program's question waits for a terminal.
func TestOnlyConPtysOwnQuestionIsAnswered(t *testing.T) {
	program := conPtyStartupQuery
	for name, test := range map[string]struct {
		reads   []string
		hint    string
		answer  string
		pending string
	}{
		"alone":              {reads: []string{conPtyStartupOutput}, answer: conPtyStartupAnswer},
		"after window state": {reads: []string{"\x1b[1t" + conPtyStartupOutput}, answer: conPtyStartupAnswer},
		"window state in its own read": {
			reads: []string{"\x1b[1t", conPtyStartupOutput}, answer: conPtyStartupAnswer,
		},
		"with the program's": {
			reads: []string{conPtyStartupOutput + "ready" + program}, answer: conPtyStartupAnswer, pending: program,
		},
		"then the same output from the program": {
			reads: []string{conPtyStartupOutput, conPtyStartupOutput}, answer: conPtyStartupAnswer, pending: program,
		},
		"program first":        {reads: []string{program + "ready"}, pending: program},
		"program's text first": {reads: []string{"ready", conPtyStartupOutput}, pending: program},
		"the terminal's own answer is known": {
			reads: []string{conPtyStartupOutput}, hint: "da1\x1f\x1b[?65;1c", answer: "\x1b[?65;1c",
		},
	} {
		t.Run(name, func(t *testing.T) {
			f := newForegroundTest(t)
			w := f.window(foregroundTestShell)
			w.conPtyStarting = true
			f.server.capabilityHint = []byte(test.hint)
			for _, read := range test.reads {
				f.server.handleWindowOutput(w.id, []byte(read))
			}
			f.server.drainWindowReplies(w)
			if got := w.pty.(*recordingPty).String(); got != test.answer {
				t.Errorf("the window was answered %q, want %q", got, test.answer)
			}
			if got := string(w.pendingTerminalQueries); got != test.pending {
				t.Errorf("questions for the next terminal = %q, want %q", got, test.pending)
			}
		})
	}
}

// A terminal behind a chat does not read, so it cannot answer in time.
func TestConPtysQuestionIsAnsweredForAPausedTerminal(t *testing.T) {
	for _, paused := range []bool{false, true} {
		t.Run(fmt.Sprintf("paused=%v", paused), func(t *testing.T) {
			s, ptys, _, phone := newVisibilityTestServer(t)
			s.windows[0].conPtyStarting = true
			asked, answer := 1, ""
			if paused {
				s.setClientVisibility(controlMessage{ClientID: "phone", Hidden: true, ParsingPaused: true}, nil)
				asked, answer = 0, conPtyStartupAnswer
			}
			s.handleWindowOutput("@1", []byte(conPtyStartupOutput))
			s.drainWindowReplies(s.windows[0])
			setClientVisibility(s, "phone", false)
			waitForTestAttachWrites(t, s)
			if got := ptys[0].String(); got != answer {
				t.Errorf("the window was answered %q, want %q", got, answer)
			}
			if got := strings.Count(phone.String(), conPtyStartupQuery); got != asked {
				t.Errorf("the terminal was asked %d times, want %d", got, asked)
			}
		})
	}
}

// The name of a new window's agent is known before the agent reads anything,
// and ConPTY writes before it. The prompt waits until the agent has turned on
// bracketed paste and drawn something.
func TestInitialPromptWaitsUntilTheAgentReads(t *testing.T) {
	f := newForegroundTest(t)
	f.processes = map[int]processInfo{
		foregroundTestShell: {pid: foregroundTestShell, ppid: 1, pgid: 1, comm: "cmd.exe", args: "cmd.exe"},
		foregroundTestAgent: {pid: foregroundTestAgent, ppid: foregroundTestShell, pgid: foregroundTestShell, comm: "openclaw.exe", args: "openclaw.exe"},
	}
	setupAcpStartTest(t)
	settle := orchestratorBootSettle
	orchestratorBootSettle = 10 * time.Millisecond
	t.Cleanup(func() { orchestratorBootSettle = settle })
	socket, err := socketPath("prompt")
	if err != nil {
		t.Fatal(err)
	}
	f.server.session, f.server.socketPath = "prompt", socket
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go f.server.handleConnection(conn)
		}
	}()
	w := f.window(foregroundTestShell)
	w.createdAt = time.Now()
	f.server.activeID = w.id
	f.server.handleWindowOutput(w.id, []byte(conPtyStartupOutput+"starting"))
	client := newOrchestratorClient(socket, "prompt", "", "")
	if err := client.deliverInitialPromptWithTimeout(t.Context(), "", w.id, "openclaw", "hello", time.Second); err == nil {
		t.Fatal("the prompt was typed before the agent read any input")
	}
	if got := cleanProcessCommandName(w.foregroundCommand); got != "openclaw" {
		t.Fatalf("the window shows %q, want the agent", got)
	}
	f.server.handleWindowOutput(w.id, []byte("\x1b[?2004h\x1b[2J\x1b[H"))
	if err := client.deliverInitialPromptWithTimeout(t.Context(), "", w.id, "openclaw", "hello", time.Second); err == nil {
		t.Fatal("the prompt was typed before the agent drew anything")
	}
	f.server.handleWindowOutput(w.id, []byte("> "))
	if err := client.deliverInitialPromptWithTimeout(t.Context(), "", w.id, "openclaw", "hello", 4*time.Second); err != nil {
		t.Fatal(err)
	}
	if got := w.pty.(*recordingPty).String(); !strings.Contains(got, "hello") {
		t.Fatalf("the agent was typed %q, want the prompt", got)
	}
}

// Copilot CLI turned on bracketed paste 3.1 s after its start and drew its
// first text at 5.8 s. It gets the prompt at the limit, not in between.
func TestAgentMayReadPromptOnceItHasDrawn(t *testing.T) {
	text := []string{"> "}
	for _, look := range []struct {
		after   time.Duration
		content windowContentSnapshot
		want    bool
	}{
		{3 * time.Second, windowContentSnapshot{}, false},
		{3100 * time.Millisecond, windowContentSnapshot{BracketedPaste: true}, false},
		{4900 * time.Millisecond, windowContentSnapshot{BracketedPaste: true}, false},
		{processCommandRecheckInterval, windowContentSnapshot{BracketedPaste: true}, true},
		{time.Second, windowContentSnapshot{BracketedPaste: true, Lines: text}, true},
		{4900 * time.Millisecond, windowContentSnapshot{Lines: text}, false},
		{processCommandRecheckInterval, windowContentSnapshot{Lines: text}, true},
	} {
		if got := agentMayReadPrompt(&look.content, look.after); got != look.want {
			t.Errorf("after %v with %+v = %v, want %v", look.after, look.content, got, look.want)
		}
	}
}

// Nothing tells that the shell of a new window has started the agent, so its
// name is looked up at every refresh until it has.
func TestNewWindowFindsTheAgentItsShellStarted(t *testing.T) {
	f := newForegroundTest(t)
	shell := processInfo{pid: foregroundTestShell, ppid: 1, pgid: 1, comm: "cmd.exe", args: "cmd.exe"}
	f.processes = map[int]processInfo{foregroundTestShell: shell}
	refresh := func(w *muxWindow) string {
		w.lastProcessMetadataRefresh = time.Now().Add(-processMetadataInterval)
		expireCommandProcessTable()
		f.server.refreshProcessMetadata(w.id)
		return cleanProcessCommandName(w.foregroundCommand)
	}
	child := func(name string) {
		f.processes[foregroundTestAgent] = processInfo{
			pid: foregroundTestAgent, ppid: foregroundTestShell, pgid: foregroundTestShell, comm: name, args: name,
		}
	}
	created := f.window(foregroundTestShell)
	created.createdAt = time.Now()
	if got := refresh(created); got != "cmd" {
		t.Fatalf("a window that just opened shows %q, want its shell", got)
	}
	// A launcher may run something else first.
	child("where.exe")
	if got := refresh(created); got != "where" {
		t.Fatalf("the window shows %q, want what the launcher runs", got)
	}
	child("openclaw.exe")
	if got := refresh(created); got != "openclaw" {
		t.Fatalf("the window shows %q, want the agent", got)
	}
	// An agent that was found is not looked for again.
	lists := f.lists
	refresh(created)
	if f.lists != lists {
		t.Fatal("listed the processes again although the agent was found")
	}

	// A window that has been open for longer waits for the next recheck.
	child("where.exe")
	open := f.window(foregroundTestShell)
	open.createdAt = time.Now().Add(-time.Hour)
	refresh(open)
	lists = f.lists
	refresh(open)
	if f.lists != lists {
		t.Fatal("listed the processes for an old window before a recheck was due")
	}
}
