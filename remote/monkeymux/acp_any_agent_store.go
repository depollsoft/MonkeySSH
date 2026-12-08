package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// An any-agent chat is answered by several agents, so none of them holds the
// whole conversation. The router keeps it: every session update it sent the
// client, in order, in one file per session. A history load replays that
// file, and the text of it is what an agent that joins later is told.

var anySessionIDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func newAnySessionID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

// anyAdoptedSession reads the id of a chat that takes over a conversation
// one agent had on its own: the agent's id and the id the agent knows the
// conversation by, joined by "~". A client asks for such a chat by loading
// that id, and the chat keeps it.
func anyAdoptedSession(id string) (agent string, native string, ok bool) {
	agent, native, ok = strings.Cut(id, "~")
	return agent, native, ok && agent != "" && native != "" && len(id) <= 512
}

// anyBackendMeta is the session an agent holds its part of a chat in, and
// how much of the chat it has been told, as a count of the chat's updates.
type anyBackendMeta struct {
	SessionID string `json:"sessionId"`
	Seen      int    `json:"seen"`
}

// anySessionMeta is what a stored session needs besides its updates.
type anySessionMeta struct {
	Cwd   string `json:"cwd"`
	Title string `json:"title,omitempty"`
	Agent string `json:"agent,omitempty"`
	Model string `json:"model,omitempty"`
	// Byline names who answered a conversation the chat took over, before
	// any line of the router's said so.
	Byline string `json:"byline,omitempty"`
	// Backends are the agents' own sessions, which they go on in after the
	// chat is opened again.
	Backends  map[string]anyBackendMeta `json:"backends,omitempty"`
	UpdatedAt time.Time                 `json:"updatedAt"`
}

// anyModel is one model an agent offers.
type anyModel struct {
	ID          string `json:"id"`
	Name        string `json:"name,omitempty"`
	Description string `json:"description,omitempty"`
}

// anyAgentModels is what an agent offered the last time it started, and why
// it did not start when it was last tried, if it did not.
type anyAgentModels struct {
	Models  []anyModel `json:"models"`
	Current string     `json:"current,omitempty"`
	Problem string     `json:"problem,omitempty"`
	At      time.Time  `json:"at"`
}

// anyModelCache lists every agent's models without starting it, and
// remembers the model the user picked last, which a new chat starts with.
type anyModelCache struct {
	Agents    map[string]anyAgentModels `json:"agents,omitempty"`
	LastAgent string                    `json:"lastAgent,omitempty"`
	LastModel string                    `json:"lastModel,omitempty"`
}

type anyStore struct {
	dir string
	mu  sync.Mutex
	// logs holds the open update files of this process's sessions.
	logs map[string]*os.File
	// closed makes every later write a no-op: work the router started
	// before it stopped may still finish afterwards.
	closed bool
}

func defaultAnyStoreDir() (string, error) {
	if dir := strings.TrimSpace(os.Getenv("XDG_STATE_HOME")); dir != "" {
		return filepath.Join(dir, "monkeyssh", "any-agent"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".monkeyssh", "state", "any-agent"), nil
}

func newAnyStore(dir string) (*anyStore, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	return &anyStore{dir: dir, logs: map[string]*os.File{}}, nil
}

func (s *anyStore) path(session string, suffix string) (string, error) {
	if !anySessionIDPattern.MatchString(session) {
		if _, _, ok := anyAdoptedSession(session); !ok {
			return "", errors.New("invalid session id")
		}
		// Another program chose the id, so it is not used as a file name.
		sum := sha256.Sum256([]byte(session))
		session = "adopted-" + hex.EncodeToString(sum[:16])
	}
	return filepath.Join(s.dir, session+suffix), nil
}

// transcriptPath is the file a session's conversation is written to for the
// agents to read, or "".
func (s *anyStore) transcriptPath(session string) string {
	path, _ := s.path(session, ".transcript.md")
	return path
}

// saveTranscript writes that file and reports whether it is there.
func (s *anyStore) saveTranscript(session string, text string) bool {
	path, err := s.path(session, ".transcript.md")
	if err != nil {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.closed && s.writeBytes(path, []byte(text)) == nil
}

// forget removes what is stored of a session.
func (s *anyStore) forget(session string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if file := s.logs[session]; file != nil {
		_ = file.Close()
		delete(s.logs, session)
	}
	for _, suffix := range []string{".jsonl", ".json", ".transcript.md"} {
		if path, err := s.path(session, suffix); err == nil {
			_ = os.Remove(path)
		}
	}
}

func (s *anyStore) writeFile(path string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return s.writeBytes(path, data)
}

// writeBytes replaces a file in one step, so a reader never sees half of it.
func (s *anyStore) writeBytes(path string, data []byte) error {
	temp, err := os.CreateTemp(s.dir, ".write-*")
	if err != nil {
		return err
	}
	_, err = temp.Write(data)
	if closeErr := temp.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Chmod(temp.Name(), 0o600)
	}
	if err == nil {
		err = os.Rename(temp.Name(), path)
	}
	if err != nil {
		_ = os.Remove(temp.Name())
	}
	return err
}

func (s *anyStore) saveMeta(session string, meta anySessionMeta) {
	if path, err := s.path(session, ".json"); err == nil {
		s.mu.Lock()
		defer s.mu.Unlock()
		if !s.closed {
			_ = s.writeFile(path, meta)
		}
	}
}

func (s *anyStore) loadMeta(session string) (anySessionMeta, bool) {
	var meta anySessionMeta
	path, err := s.path(session, ".json")
	if err != nil {
		return meta, false
	}
	data, err := os.ReadFile(path)
	return meta, err == nil && json.Unmarshal(data, &meta) == nil
}

// appendUpdate adds one session/update notification to a session's file.
func (s *anyStore) appendUpdate(session string, frame []byte) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	file := s.logs[session]
	if file == nil {
		path, err := s.path(session, ".jsonl")
		if err != nil {
			return
		}
		file, err = os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_RDWR, 0o600)
		if err != nil {
			return
		}
		// Terminate a crash-truncated trailing line so the next update is
		// written on its own line rather than concatenated onto damaged JSON.
		if info, err := file.Stat(); err == nil && info.Size() > 0 {
			var tail [1]byte
			if n, err := file.ReadAt(tail[:], info.Size()-1); err == nil && n == 1 && tail[0] != '\n' {
				_, _ = file.Write([]byte{'\n'})
			}
		}
		s.logs[session] = file
	}
	_, _ = file.Write(append(bytes.TrimSpace(frame), '\n'))
}

func anyFrameUserMessageID(line []byte) string {
	var frame struct {
		Params struct {
			Update struct {
				Kind      string `json:"sessionUpdate"`
				MessageID string `json:"messageId"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(line, &frame) != nil || frame.Params.Update.Kind != "user_message_chunk" {
		return ""
	}
	return frame.Params.Update.MessageID
}

// removeMessage atomically drops all stored user_message_chunk lines carrying
// messageID from a session's log file.
func (s *anyStore) removeMessage(session string, messageID string) {
	if messageID == "" {
		return
	}
	path, err := s.path(session, ".jsonl")
	if err != nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	if file := s.logs[session]; file != nil {
		_ = file.Close()
		delete(s.logs, session)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return
	}
	var out bytes.Buffer
	changed := false
	for _, raw := range bytes.Split(data, []byte{'\n'}) {
		line := bytes.TrimSpace(raw)
		if len(line) == 0 {
			continue
		}
		if anyFrameUserMessageID(line) == messageID {
			changed = true
			continue
		}
		out.Write(line)
		out.WriteByte('\n')
	}
	if !changed {
		return
	}
	_ = s.writeBytes(path, out.Bytes())
}

// updates reads a session's stored notifications, oldest first.
func (s *anyStore) updates(session string) ([][]byte, error) {
	path, err := s.path(session, ".jsonl")
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	var frames [][]byte
	reader := bufio.NewReaderSize(file, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		// A line cut short by a crash is not valid JSON and is left out.
		if line = bytes.TrimSpace(line); len(line) > 0 && json.Valid(line) {
			frames = append(frames, line)
		}
		if err != nil {
			return frames, nil
		}
	}
}

func (s *anyStore) loadModels() anyModelCache {
	var cache anyModelCache
	if data, err := os.ReadFile(filepath.Join(s.dir, "models.json")); err == nil {
		_ = json.Unmarshal(data, &cache)
	}
	if cache.Agents == nil {
		cache.Agents = map[string]anyAgentModels{}
	}
	return cache
}

// updateModels applies change to the stored cache. Chats run in separate
// processes, so a cross-process file lock serializes the read-modify-write.
func (s *anyStore) updateModels(change func(*anyModelCache)) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	path := filepath.Join(s.dir, "models.json")
	unlock, err := lockPushState(path)
	if err != nil {
		return
	}
	defer unlock()
	cache := s.loadModels()
	change(&cache)
	_ = s.writeFile(path, cache)
}

func (s *anyStore) close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed = true
	for id, file := range s.logs {
		_ = file.Close()
		delete(s.logs, id)
	}
}
