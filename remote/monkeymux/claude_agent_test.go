package main

import (
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// claudeTranscript writes contents as a session file in the project directory
// called projectName and returns its path.
func claudeTranscript(t *testing.T, root, projectName, contents string) string {
	t.Helper()
	dir := filepath.Join(root, ".claude", "projects", projectName)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "4f1d2c3b-5a69-4788-9796-a5b4c3d2e1f0.jsonl")
	if err := os.WriteFile(path, []byte(contents), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// claudeRecords returns records naming cwd that fill at least size bytes.
func claudeRecords(cwd string, size int) string {
	record := fmt.Sprintf("{\"type\":\"user\",\"cwd\":%q,\"text\":%q}\n", cwd, strings.Repeat("x", 200))
	return strings.Repeat(record, size/len(record)+1)
}

func TestClaudeSessionInAnotherDirectoryIsReadUpToItsOwnName(t *testing.T) {
	path := claudeTranscript(t, t.TempDir(), "-work-other", claudeRecords("/work/other", 3*sessionFileScanChunkBytes))
	workingDirectory := normalizedMetadataPath("/work/project")
	// Every record read is copied and decoded, which takes several allocations,
	// and each end of this file holds over 900 records.
	allocs := testing.AllocsPerRun(5, func() {
		if claudeSessionMatchesWorkingDirectory(path, workingDirectory) {
			t.Fatal("session matched a directory it never recorded")
		}
	})
	if allocs > 200 {
		t.Fatalf("matching allocated %.0f times, want the scan to stop at the first record", allocs)
	}
}

func TestClaudeSessionThatMovedLeavesItsFirstDirectory(t *testing.T) {
	t.Parallel()
	start := normalizedMetadataPath("/work/project")
	moved := normalizedMetadataPath("/work/project/.claude/worktrees/feature")
	// Only the last record names the directory the session moved to, past the
	// first chunk and behind many records that match the first directory.
	path := claudeTranscript(t, t.TempDir(), claudeEncodedProjectDirName(moved),
		claudeRecords(start, 3*sessionFileScanChunkBytes)+claudeRecords(moved, 1))
	if claudeSessionMatchesWorkingDirectory(path, start) {
		t.Fatal("moved session matched the directory it left")
	}
	if !claudeSessionMatchesWorkingDirectory(path, moved) {
		t.Fatal("moved session did not match the directory it is in")
	}
}

// claudeMatchFromEveryRecord is the matching rule applied to all the recorded
// directories at once, with no early stop.
func claudeMatchFromEveryRecord(path, workingDirectory string) bool {
	if workingDirectory == "" {
		return false
	}
	projectDir := claudeEncodedProjectDirName(filepath.Base(filepath.Dir(path)))
	if projectDir == claudeEncodedProjectDirName(workingDirectory) {
		return true
	}
	recorded := slices.Collect(claudeRecordedWorkingDirectories(path))
	return !slices.ContainsFunc(recorded, func(dir string) bool {
		return claudeEncodedProjectDirName(dir) == projectDir
	}) && slices.ContainsFunc(recorded, func(dir string) bool {
		return normalizedMetadataPath(dir) == workingDirectory
	})
}

func TestClaudeSessionMatchAgreesWithReadingEveryRecord(t *testing.T) {
	t.Parallel()
	random := rand.New(rand.NewPCG(1, 2))
	pick := func(values []string) string { return values[random.IntN(len(values))] }
	directories := []string{
		"/work/project", "/work/project/", "/work/Project", "/work/project/server",
		"/work/a.b", "/work/a-b", "/work/a b", " /work/a_b ", "/", "", "  ",
		`C:\work\project`, `c:\work\project`, `C:/work/project`, `\\?\C:\work\project`, `\\server\share\project`,
	}
	projectNames := []string{"7f3a9c22e1", "proj_1"}
	for _, dir := range directories {
		if name := claudeEncodedProjectDirName(dir); name != "" && !slices.Contains(projectNames, name) {
			projectNames = append(projectNames, name)
		}
	}
	root := t.TempDir()
	answers := map[bool]int{}
	for file := range 200 {
		var contents strings.Builder
		for range random.IntN(12) {
			switch random.IntN(8) {
			case 0:
				contents.WriteString(`{"type":"mode","mode":"normal"}`)
			case 1:
				contents.WriteString(`{"type":"user","cwd":"/work/proj`)
			case 2:
				fmt.Fprintf(&contents, `{"message":{"cwd":%q}}`, pick(directories))
			case 3:
				// Now and then the file grows past one or both chunks.
				if random.IntN(4) == 0 {
					fmt.Fprintf(&contents, `{"text":%q}`, strings.Repeat("x", random.IntN(2*sessionFileScanChunkBytes)))
				}
			default:
				fmt.Fprintf(&contents, `{"type":"user","cwd":%q}`, pick(directories))
			}
			contents.WriteString(pick([]string{"\n", "\n", "\r\n"}))
		}
		path := claudeTranscript(t, root, pick(projectNames), contents.String())
		for _, dir := range directories {
			workingDirectory := normalizedMetadataPath(dir)
			want := claudeMatchFromEveryRecord(path, workingDirectory)
			if got := claudeSessionMatchesWorkingDirectory(path, workingDirectory); got != want {
				t.Fatalf("file %d in %s: match with %q = %v, want %v", file, filepath.Dir(path), workingDirectory, got, want)
			}
			answers[want]++
		}
	}
	if answers[true] < 100 || answers[false] < 100 {
		t.Fatalf("generated files gave too few of one answer: %v", answers)
	}
}
