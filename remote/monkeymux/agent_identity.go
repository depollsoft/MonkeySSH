package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/term"
)

const monkeyMuxAgentIdentityOSCPrefix = "MonkeyMuxAgent="
const agentIdentityHookInputLimit = 64 * 1024

type agentIdentity struct {
	Tool   string `json:"tool"`
	ID     string `json:"id"`
	File   string `json:"file,omitempty"`
	Source string `json:"source,omitempty"`
}

func agentIdentityValid(identity agentIdentity) bool {
	return agentSessionIDValid(identity.Tool, identity.ID) &&
		(identity.File == "" || (filepath.IsAbs(identity.File) &&
			filepath.Clean(identity.File) == identity.File && !strings.ContainsRune(identity.File, '\x00')))
}

func encodeAgentIdentityMarker(identity agentIdentity) string {
	data, _ := json.Marshal(identity)
	return "\x1b]1337;" + monkeyMuxAgentIdentityOSCPrefix + base64.RawURLEncoding.EncodeToString(data) + "\x07"
}

func decodeAgentIdentityPayload(value string) (agentIdentity, bool) {
	var identity agentIdentity
	if !strings.HasPrefix(value, monkeyMuxAgentIdentityOSCPrefix) || len(value) > oscBufferLimitBytes {
		return identity, false
	}
	data, err := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(value, monkeyMuxAgentIdentityOSCPrefix))
	if err != nil || json.Unmarshal(data, &identity) != nil || !agentIdentityValid(identity) {
		return agentIdentity{}, false
	}
	return identity, true
}

// The OSC parser is window-local. Supply its server while processing output so
// identity markers can check other live windows under the same server lock.
func (s *muxServer) observeAgentIdentityMetadataLocked(w *muxWindow, chunk []byte) []string {
	previous := w.agentIdentityServer
	w.agentIdentityServer = s
	defer func() { w.agentIdentityServer = previous }()
	return w.observeTerminalMetadataLocked(chunk)
}

// Exact hooks and launch-assigned IDs both reserve a session while its pane
// is live. Keep this independent of the store watcher's ownership policy.
func (s *muxServer) agentSessionIDTakenLocked(tool, id string, except *muxWindow) bool {
	if id == "" {
		return false
	}
	if s.exactAgentSessionOwnerLocked(tool, id, except) {
		return true
	}
	for _, other := range s.windows {
		if other == except || other.closed || other.nativeAcpBridgeID != "" || (other.agentSessionWatch != nil && other.agentSessionWatch.exited) {
			continue
		}
		if other.agentSessionAssigned &&
			other.agentToolLocked() == tool && other.agentSessionID == id {
			return true
		}
	}
	return false
}

func (w *muxWindow) applyAgentIdentityPayloadLocked(value string) {
	identity, ok := decodeAgentIdentityPayload(value)
	if !ok || w.closed {
		return
	}
	// Only a pane known to run this tool may bind its identity: the foreground
	// command is the tool, or the window was created for it. Arbitrary output
	// in a shell pane (a file containing a marker being printed) must never
	// turn that pane into a restorable agent session.
	commandTool := agentToolFromCommandName(w.currentCommandLocked())
	confirmedTool := ""
	if w.agentToolConfirmed {
		confirmedTool = strings.TrimSpace(w.agentTool)
	}
	if commandTool != identity.Tool && confirmedTool != identity.Tool {
		return
	}
	assigned := identity.Source == "assigned"
	if assigned && w.agentSessionIdentityExact {
		return
	}
	if s := w.agentIdentityServer; s != nil && s.agentSessionIDTakenLocked(identity.Tool, identity.ID, w) {
		return
	}
	if w.task.SessionID != "" && w.task.SessionID != identity.ID {
		w.task = windowTask{}
		w.taskInput = 0
	}
	if w.agentSessionID != identity.ID || w.agentToolLocked() != identity.Tool {
		w.agentSessionPath, w.agentSessionDir = "", ""
	}
	w.agentTool, w.agentToolConfirmed = identity.Tool, true
	w.agentSessionID = identity.ID
	w.agentSessionIdentityExact, w.agentSessionAssigned = !assigned, assigned
	if !assigned && w.agentSessionWatch != nil {
		w.agentSessionWatch.done = true
	}
	if !assigned && identity.File != "" {
		w.agentSessionPath, w.agentSessionDir = identity.File, filepath.Dir(identity.File)
	}
	if s := w.agentIdentityServer; s != nil {
		s.scheduleWindowSessionWorktreeSyncLocked(w)
	}
}

// childRegularFileExists checks whether root/<child>/<relative> exists as a
// regular file. Using ReadDir avoids treating metacharacters in root as globs.
func childRegularFileExists(root, relative string) bool {
	entries, _ := os.ReadDir(root)
	for _, entry := range entries {
		info, err := os.Stat(filepath.Join(root, entry.Name(), relative))
		if err == nil && info.Mode().IsRegular() {
			return true
		}
	}
	return false
}

// os.UserHomeDir honors HOME (USERPROFILE on Windows), matching the existing
// discovery tests' setTestHomeDir override. A transcript need not exist at hook
// time; only provisional identities require this proof before restore.
func agentSessionExistsInStore(tool, id string) bool {
	if !agentSessionIDValid(tool, id) {
		return false
	}
	sessions := agentRegistry[tool].sessions
	if sessions == nil || sessions.existsInStore == nil {
		return false
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return false
	}
	return sessions.existsInStore(home, id)
}

func (s *muxServer) snapshotAgentIdentityLocked(w *muxWindow, state *restoreWindowState) {
	state.AgentSessionAssigned = w.agentSessionAssigned && !w.agentSessionIdentityExact
	if state.AgentSessionAssigned && (!agentSessionExistsInStore(state.AgentTool, state.AgentSessionID) ||
		s.agentSessionIDTakenLocked(state.AgentTool, state.AgentSessionID, w)) {
		state.AgentSessionID, state.AgentSessionPath, state.AgentSessionDir = "", "", ""
	}
}

// Run after exact-binding protection. Inference can replace a provisional ID,
// but cannot resurrect an uncreated --session-id or duplicate another owner.
func protectProvisionalAgentSessionBindings(restore *serverRestore) func() {
	originals := append([]restoreWindowState(nil), restore.Windows...)
	return func() {
		for i := range restore.Windows {
			w, original := &restore.Windows[i], originals[i]
			if !original.AgentSessionAssigned || original.AgentSessionIdentityExact || w.AgentSessionIdentityExact {
				continue
			}
			if w.AgentSessionID == "" {
				w.AgentSessionID = original.AgentSessionID
			}
			if !agentSessionExistsInStore(agentToolCandidateForRestore(*w), w.AgentSessionID) {
				w.AgentSessionID, w.AgentSessionPath, w.AgentSessionDir = "", "", ""
			}
		}
		owners := map[string]int{}
		// Exact identities take precedence, then assigned IDs, then inference.
		for _, priority := range []int{0, 1, 2} {
			for i := range restore.Windows {
				w := &restore.Windows[i]
				rank := 2
				if w.AgentSessionIdentityExact {
					rank = 0
				} else if w.AgentSessionAssigned {
					rank = 1
				}
				if rank != priority || w.AgentSessionID == "" {
					continue
				}
				key := agentToolCandidateForRestore(*w) + "\x00" + w.AgentSessionID
				if _, exists := owners[key]; exists {
					w.AgentSessionID, w.AgentSessionPath, w.AgentSessionDir = "", "", ""
					w.AgentSessionIdentityExact = false
				} else {
					owners[key] = i
				}
			}
		}
	}
}

// agentHookPayload is the JSON an agent passes its SessionStart (or
// equivalent) hook on stdin; each agent's descriptor reads the fields it sets.
type agentHookPayload struct {
	Event            string          `json:"hook_event_name"`
	AgentID          string          `json:"agent_id"`
	SessionID        string          `json:"session_id"`
	ConversationID   string          `json:"conversation_id"`
	CopilotSessionID string          `json:"sessionId"`
	TranscriptPath   string          `json:"transcript_path"`
	Source           string          `json:"source"`
	Background       json.RawMessage `json:"is_background_agent"`
}

func agentIdentityFromHookPayload(tool string, payload []byte, notifyArgument string) (agentIdentity, bool) {
	hooks := agentRegistry[tool].hooks
	identity := agentIdentity{Tool: tool}
	if hooks == nil || hooks.hookIdentity == nil || len(notifyArgument) > agentIdentityHookInputLimit {
		return agentIdentity{}, false
	}
	if hooks.hookNotifyArgument && notifyArgument != "" {
		var notify struct {
			Type     string `json:"type"`
			ThreadID string `json:"thread-id"`
		}
		if json.Unmarshal([]byte(notifyArgument), &notify) != nil || notify.Type != "agent-turn-complete" {
			return agentIdentity{}, false
		}
		identity.ID, identity.Source = notify.ThreadID, "turn"
		return identity, agentIdentityValid(identity)
	}
	if len(payload) > agentIdentityHookInputLimit {
		return agentIdentity{}, false
	}
	var hook agentHookPayload
	if json.Unmarshal(payload, &hook) != nil {
		return agentIdentity{}, false
	}
	identity.ID, identity.File, identity.Source = hook.SessionID, hook.TranscriptPath, hook.Source
	if !hooks.hookIdentity(hook, &identity) {
		return agentIdentity{}, false
	}
	return identity, agentIdentityValid(identity)
}

func agentIdentityHookAncestryMatches() bool {
	value, set := os.LookupEnv("MONKEYMUX_AGENT_PID")
	if !set {
		return true
	}
	pid, err := strconv.Atoi(value)
	if err != nil || pid <= 0 {
		return false
	}
	parent := os.Getppid()
	if pid == parent {
		return true
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, "ps", "-o", "ppid=", "-p", strconv.Itoa(parent)).Output()
	if err != nil {
		return false
	}
	grandparent, err := strconv.Atoi(strings.TrimSpace(string(output)))
	return err == nil && pid == grandparent
}

func agentIdentityHookCommand(args []string) {
	defer fmt.Fprintln(os.Stdout, "{}")
	flags := flag.NewFlagSet("agent-identity-hook", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	tool := flags.String("tool", "", "agent tool")
	if flags.Parse(args) != nil {
		return
	}
	hooks := agentRegistry[*tool].hooks
	if hooks == nil || hooks.hookIdentity == nil {
		return
	}
	if !agentIdentityHookAncestryMatches() {
		return
	}
	notifyArgument := ""
	if flags.NArg() > 0 {
		notifyArgument = flags.Arg(0)
	}
	var payload []byte
	if !(hooks.hookNotifyArgument && notifyArgument != "") && !term.IsTerminal(int(os.Stdin.Fd())) {
		var err error
		payload, err = io.ReadAll(io.LimitReader(os.Stdin, agentIdentityHookInputLimit))
		if err != nil {
			return
		}
	}
	identity, ok := agentIdentityFromHookPayload(*tool, payload, notifyArgument)
	if !ok {
		return
	}
	writeAgentIdentityMarker(encodeAgentIdentityMarker(identity))
}
