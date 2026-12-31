package main

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
)

// The transcript keeps its newest part in memory (acpTranscriptTailMaxBytes)
// and moves the data of older conversation entries to a file, so that a view
// can page back to the first message. The entries themselves stay in the
// transcript, and everything that removes some, such as a rewind or a load
// that replaces the history, works on them as before.
//
// The file is private to the bridge: only its user can read it, and it has no
// name once it is open, or goes when the bridge ends where that is impossible.

// Tests use smaller files.
var (
	// acpSpillMaxBytes bounds the files of one bridge. Past it the oldest
	// entries are lost, as they are when no file can be written.
	acpSpillMaxBytes int64 = 512 * 1024 * 1024
	// acpSpillFileMaxBytes is where the next file starts. A file is deleted as
	// a whole, once nothing in it is part of the transcript any more.
	acpSpillFileMaxBytes int64 = 64 * 1024 * 1024
)

const (
	// acpSpillStepBytes is how far below its budget the memory is brought at
	// once, so that not every message of a long turn walks the transcript.
	acpSpillStepBytes = 256 * 1024

	acpSpillFilePrefix = "monkeymux-history-"
)

var errAcpSpillFull = errors.New("the conversation history outgrew its files")

// acpSpillFile holds the data of older transcript entries.
type acpSpillFile struct {
	file interface {
		io.ReaderAt
		io.WriterAt
		io.Closer
	}
	// path is set where an open file cannot be deleted.
	path string
	size int64
	// refs counts the entries whose data is here, and reads under way.
	refs int
}

// acpSpilledData is where the data of one entry is.
type acpSpilledData struct {
	file   *acpSpillFile
	offset int64
	length int
}

func (s acpSpilledData) read() (json.RawMessage, error) {
	data := make(json.RawMessage, s.length)
	if _, err := s.file.file.ReadAt(data, s.offset); err != nil {
		return nil, err
	}
	return data, nil
}

// acpSpillDirectory is on disk where there is one: the runtime directory is
// often kept in memory. Tests use a directory of their own.
var acpSpillDirectory = func() (string, error) {
	if home, err := os.UserHomeDir(); err == nil {
		path := filepath.Join(home, ".monkeyssh", "history")
		if os.MkdirAll(path, 0o700) == nil {
			return path, nil
		}
	}
	return runtimeDirectory()
}

func newAcpSpillFile() (*acpSpillFile, error) {
	dir, err := acpSpillDirectory()
	if err != nil {
		return nil, err
	}
	// Left by bridges that did not end in an orderly way. The files of running
	// ones cannot be deleted, or have no name to be found by.
	if stale, err := filepath.Glob(filepath.Join(dir, acpSpillFilePrefix+"*")); err == nil {
		for _, path := range stale {
			_ = os.Remove(path)
		}
	}
	file, err := os.CreateTemp(dir, acpSpillFilePrefix+"*")
	if err != nil {
		return nil, err
	}
	spill := &acpSpillFile{file: file}
	if os.Remove(file.Name()) != nil {
		spill.path = file.Name()
	}
	return spill, nil
}

func (f *acpSpillFile) delete() {
	_ = f.file.Close()
	if f.path != "" {
		_ = os.Remove(f.path)
	}
}

// spillEntryLocked moves an entry's data out of memory, and reports whether it
// could.
func (b *acpBridge) spillEntryLocked(entry *acpTranscriptEntry) bool {
	if entry.spilled.file != nil {
		return true
	}
	// What a page or a rewind asks of every entry, read while the data is here.
	acpTranscriptUnitOf(entry)
	entry.promptText()
	entry.finish()
	spilled, err := b.writeSpillLocked(entry.data)
	if err != nil {
		return false
	}
	entry.spilled = spilled
	b.transcript.bytes -= entry.bytes
	entry.bytes = 0
	entry.data = nil
	return true
}

func (b *acpBridge) writeSpillLocked(data json.RawMessage) (acpSpilledData, error) {
	if b.transcript.spillFailed || b.spillClosed {
		return acpSpilledData{}, os.ErrClosed
	}
	var total int64
	for _, file := range b.transcript.spills {
		total += file.size
	}
	if total+int64(len(data)) > acpSpillMaxBytes {
		return acpSpilledData{}, errAcpSpillFull
	}
	var current *acpSpillFile
	if count := len(b.transcript.spills); count > 0 {
		current = b.transcript.spills[count-1]
	}
	if current == nil || current.size >= acpSpillFileMaxBytes {
		fresh, err := newAcpSpillFile()
		if err != nil {
			b.transcript.spillFailed = true
			return acpSpilledData{}, err
		}
		b.transcript.spills = append(b.transcript.spills, fresh)
		current = fresh
	}
	if _, err := current.file.WriteAt(data, current.size); err != nil {
		// Such as a full disk. The next attempt overwrites what was written.
		return acpSpilledData{}, err
	}
	spilled := acpSpilledData{file: current, offset: current.size, length: len(data)}
	current.size += int64(len(data))
	current.refs++
	return spilled, nil
}

// forgetOldestSpillLocked removes the oldest entries of the transcript, up to
// the last one whose data is in the oldest file, and returns them. With staged
// they are those of a load that is under way, and of the rest otherwise: a load
// never costs the history that it would replace.
func (b *acpBridge) forgetOldestSpillLocked(staged bool) []*acpTranscriptEntry {
	var oldest *acpSpillFile
	last := -1
	for index, entry := range b.transcript.entries {
		file := entry.spilled.file
		if file == nil || (b.stagedLoadLocked(entry) != nil) != staged {
			continue
		}
		if oldest == nil {
			oldest = file
		}
		if file == oldest {
			last = index
		}
	}
	var forgotten []*acpTranscriptEntry
	b.removeTranscriptEntriesLocked(func(index int, entry *acpTranscriptEntry) bool {
		if index > last || acpSessionStateKind(entry.kind) || (b.stagedLoadLocked(entry) != nil) != staged {
			return false
		}
		forgotten = append(forgotten, entry)
		return true
	})
	if len(forgotten) > 0 {
		// There can be room for a file now.
		b.transcript.spillFailed = false
	}
	return forgotten
}

// releaseSpillLocked gives up one hold on a file, and deletes the file with
// the last one.
func (b *acpBridge) releaseSpillLocked(file *acpSpillFile) {
	if file == nil {
		return
	}
	file.refs--
	if file.refs > 0 {
		return
	}
	for index, known := range b.transcript.spills {
		if known == file {
			b.transcript.spills = append(b.transcript.spills[:index:index], b.transcript.spills[index+1:]...)
			break
		}
	}
	file.delete()
}

// startSpillFileLocked has a history load write to a file of its own. The
// history it replaces then goes as a whole.
func (b *acpBridge) startSpillFileLocked() {
	if count := len(b.transcript.spills); count == 0 || b.transcript.spills[count-1].size == 0 {
		return
	}
	if fresh, err := newAcpSpillFile(); err == nil {
		// Held until something else follows it, so that it is not deleted
		// while still empty.
		b.transcript.spills = append(b.transcript.spills, fresh)
	}
}

// entryDataLocked returns an entry's data wherever it is, or nil.
func (b *acpBridge) entryDataLocked(entry *acpTranscriptEntry) json.RawMessage {
	if entry.spilled.file == nil {
		return entry.encoded()
	}
	data, err := entry.spilled.read()
	if err != nil {
		return nil
	}
	return data
}

// unspillEntryLocked brings an entry's data back into memory to be changed.
func (b *acpBridge) unspillEntryLocked(entry *acpTranscriptEntry) {
	if entry.spilled.file == nil {
		return
	}
	data, err := entry.spilled.read()
	if err != nil {
		return
	}
	b.releaseSpillLocked(entry.spilled.file)
	entry.spilled = acpSpilledData{}
	entry.data = data
	entry.bytes = len(data) + acpReplayEventOverheadBytes
	b.transcript.bytes += entry.bytes
}

// closeSpills deletes the files when the bridge ends.
func (b *acpBridge) closeSpills() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.spillClosed = true
	for _, file := range b.transcript.spills {
		file.delete()
	}
	b.transcript.spills = nil
}
