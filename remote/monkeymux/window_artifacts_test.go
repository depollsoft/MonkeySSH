package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestNormalizeWindowLinkedArtifactValidationAndInference(t *testing.T) {
	t.Parallel()

	t.Run("infers GitHub PR repo and number and canonicalizes URL", func(t *testing.T) {
		got, key, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "HTTPS://GitHub.com:443/depollsoft/MonkeySSH/pull/482/#discussion_r1",
			Title:  "Fix reconnect after sleep",
			Status: "Open",
		}, "")
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if got.URL != "https://github.com/depollsoft/MonkeySSH/pull/482#discussion_r1" {
			t.Fatalf("URL = %q", got.URL)
		}
		if key != "https://github.com/depollsoft/MonkeySSH/pull/482" {
			t.Fatalf("canonical key = %q", key)
		}
		if got.Repo != "depollsoft/MonkeySSH" || got.Number != 482 || got.Status != "open" {
			t.Fatalf("unexpected normalized artifact: %+v", got)
		}
	})

	t.Run("preserves percent-encoded slashes when trimming trailing slash", func(t *testing.T) {
		got, key, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
			Kind: "issue",
			URL:  "https://example.com/objects/a%2Fb/",
		}, "")
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if got.URL != "https://example.com/objects/a%2Fb" || key != "https://example.com/objects/a%2Fb" {
			t.Fatalf("escaped slash corrupted: url=%q key=%q", got.URL, key)
		}

		trailingEscaped, _, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
			Kind: "issue",
			URL:  "https://example.com/objects/a%2F",
		}, "")
		if err != nil {
			t.Fatalf("unexpected error for trailing %%2F: %v", err)
		}
		if trailingEscaped.URL != "https://example.com/objects/a%2F" {
			t.Fatalf("trailing %%2F stripped: url=%q", trailingEscaped.URL)
		}
	})

	t.Run("infers GitLab, Bitbucket, Codeberg, and Azure DevOps PRs and issues", func(t *testing.T) {
		cases := []struct {
			kind   string
			url    string
			repo   string
			number int
		}{
			{"pull_request", "https://gitlab.com/org/sub/repo/-/merge_requests/91", "org/sub/repo", 91},
			{"issue", "https://gitlab.com/org/repo/-/issues/14", "org/repo", 14},
			{"issue", "https://github.com/org/repo/issues/87", "org/repo", 87},
			{"pull_request", "https://bitbucket.org/team/app/pull-requests/33", "team/app", 33},
			{"pull_request", "https://codeberg.org/dev/tool/pulls/7", "dev/tool", 7},
			{"pull_request", "https://dev.azure.com/myorg/myproj/_git/myrepo/pullrequest/128", "myproj/myrepo", 128},
		}
		for _, tc := range cases {
			got, _, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
				Kind: tc.kind,
				URL:  tc.url,
			}, "")
			if err != nil {
				t.Fatalf("%s: unexpected error: %v", tc.url, err)
			}
			if got.Repo != tc.repo || got.Number != tc.number {
				t.Fatalf("%s: got (%q, %d), want (%q, %d)", tc.url, got.Repo, got.Number, tc.repo, tc.number)
			}
		}
	})

	t.Run("normalizes POSIX, tilde, relative, and Windows file paths", func(t *testing.T) {
		got, key, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
			Kind:   "file",
			Path:   "docs/../docs/spec.md",
			Title:  "Design spec",
			Status: "draft",
		}, "/Users/dev/MonkeySSH")
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if got.Path != "/Users/dev/MonkeySSH/docs/spec.md" || key != "file:/Users/dev/MonkeySSH/docs/spec.md" {
			t.Fatalf("unexpected POSIX file normalization: path=%q key=%q", got.Path, key)
		}

		tilde, tildeKey, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
			Kind: "file",
			Path: "~/reports/bench.md",
		}, "/tmp")
		if err != nil {
			t.Fatalf("unexpected tilde error: %v", err)
		}
		if tilde.Path != "~/reports/bench.md" || tildeKey != "file:~/reports/bench.md" {
			t.Fatalf("unexpected tilde normalization: path=%q key=%q", tilde.Path, tildeKey)
		}

		win, winKey, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
			Kind: "file",
			Path: `reports\summary.md`,
		}, `C:\Users\dev\MonkeySSH`)
		if err != nil {
			t.Fatalf("unexpected windows error: %v", err)
		}
		if win.Path != `C:\Users\dev\MonkeySSH\reports\summary.md` || winKey != `file:c:\users\dev\monkeyssh\reports\summary.md` {
			t.Fatalf("unexpected windows normalization: path=%q key=%q", win.Path, winKey)
		}

		// Shape validation preserves raw Windows relative paths so server-side
		// normalization resolves `..` using Windows separators rather than POSIX.
		shaped, err := validateArtifactPathShape(`reports\draft/../final.md`)
		if err != nil {
			t.Fatalf("validateArtifactPathShape failed: %v", err)
		}
		if shaped != `reports\draft/../final.md` {
			t.Fatalf("shape validation rewrote path: %q", shaped)
		}
		winMixed, _, err := normalizeArtifactPath(shaped, `C:\work`)
		if err != nil {
			t.Fatalf("normalizeArtifactPath failed: %v", err)
		}
		if winMixed != `C:\work\reports\final.md` {
			t.Fatalf("expected C:\\work\\reports\\final.md, got %q", winMixed)
		}
	})

	t.Run("rejects unsafe URLs, invalid paths, unsupported kinds, negative numbers, and bad statuses", func(t *testing.T) {
		invalid := []windowLinkedArtifact{
			{Kind: "pull_request", URL: "http://github.com/a/b/pull/1"},
			{Kind: "pull_request", URL: "javascript:alert(1)"},
			{Kind: "pull_request", URL: "file:///etc/passwd"},
			{Kind: "pull_request", URL: "https://user:pass@github.com/a/b/pull/1"},
			{Kind: "pull_request", URL: "https://github.com/a/b/pull/1 with space"},
			{Kind: "pull_request", URL: "https://"},
			{Kind: "pull_request", URL: "https://example.com/" + strings.Repeat("a", maxArtifactURLBytes)},
			{Kind: "pull_request", Path: "/tmp/spec.md"},
			{Kind: "file", URL: "https://example.com/spec.md"},
			{Kind: "file", Path: ""},
			{Kind: "file", Path: "/"},
			{Kind: "file", Path: "~"},
			{Kind: "file", Path: "https://example.com/spec.md"},
			{Kind: "file", Path: "/tmp/bad\npath.md"},
			{Kind: "file", Path: "/tmp/spec.md", Status: "merged"},
			{Kind: "unknown_kind", URL: "https://github.com/a/b/pull/1"},
			{Kind: "preview", URL: "https://preview.example.com/1"},
			{Kind: "pull_request", URL: "https://github.com/a/b/pull/1", Number: -5},
			{Kind: "pull_request", URL: "https://github.com/a/b/pull/1", Status: "passed"},
			{Kind: "issue", URL: "https://github.com/a/b/issues/1", Status: "merged"},
		}
		for _, tc := range invalid {
			if _, _, err := normalizeWindowLinkedArtifact(tc, ""); err == nil {
				t.Errorf("expected error for %+v", tc)
			}
		}
	})
}

func TestWindowArtifactsUpsertRemoveEvictAndSessionScoping(t *testing.T) {
	t.Parallel()

	srv := &muxServer{
		session:  "test-ws",
		activeID: "@1",
		windows: []*muxWindow{
			{
				id:       "@1",
				index:    0,
				name:     "Claude",
				cwd:      "/Users/dev/MonkeySSH",
				envToken: "tok-term-1",
			},
			{
				id:                 "@2",
				index:              1,
				name:               "Codex",
				nativeAcpBridgeID:  "bridge-2",
				nativeAcpSessionID: "sess-a",
			},
		},
	}

	// Orchestrator caller without bridgeID or windowToken must NEVER fall back
	// to the active window.
	if _, _, _, err := srv.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		Artifact: &windowLinkedArtifact{
			Kind: "pull_request",
			URL:  "https://github.com/depollsoft/MonkeySSH/pull/482",
		},
	}); err == nil {
		t.Fatal("expected error when orchestrator omits caller identity")
	}

	// Terminal agent reports draft PR via its window token.
	snap, art, changed, err := srv.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
			Title:  "Fix reconnect after sleep",
			Status: "draft",
		},
	})
	if err != nil || !changed {
		t.Fatalf("initial report failed: changed=%v err=%v", changed, err)
	}
	if snap.ID != "@1" || len(snap.LinkedArtifacts) != 1 || art.Number != 482 || art.Status != "draft" {
		t.Fatalf("unexpected initial snapshot=%+v artifact=%+v", snap, art)
	}
	createdAt := art.CreatedAt

	// Identical repeat report (differing only by trailing slash / host case)
	// must be a no-op with changed=false.
	_, _, changed, err = srv.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://GITHUB.COM/depollsoft/MonkeySSH/pull/482/",
			Status: "draft",
		},
	})
	if err != nil {
		t.Fatalf("duplicate report error: %v", err)
	}
	if changed {
		t.Fatal("expected unchanged repeat report to be a no-op")
	}

	// Status update without repeating title preserves title and CreatedAt.
	snap, art, changed, err = srv.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
			Status: "merged",
		},
	})
	if err != nil || !changed {
		t.Fatalf("status update failed: changed=%v err=%v", changed, err)
	}
	if art.Title != "Fix reconnect after sleep" || art.Status != "merged" || art.CreatedAt != createdAt {
		t.Fatalf("upsert did not preserve fields: %+v", art)
	}
	if len(snap.LinkedArtifacts) != 1 {
		t.Fatalf("expected 1 artifact after upsert, got %d", len(snap.LinkedArtifacts))
	}

	// Changing kind clears an incompatible inherited status (merged is invalid for issue).
	_, changedKindArt, changed, err := srv.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		Artifact: &windowLinkedArtifact{
			Kind: "issue",
			URL:  "https://github.com/depollsoft/MonkeySSH/pull/482",
		},
	})
	if err != nil || !changed {
		t.Fatalf("kind change failed: changed=%v err=%v", changed, err)
	}
	if changedKindArt.Kind != "issue" || changedKindArt.Status != "" {
		t.Fatalf("expected incompatible status cleared on kind change, got %+v", changedKindArt)
	}
	if sanitized := sanitizeRestoredLinkedArtifacts([]windowLinkedArtifact{changedKindArt}); len(sanitized) != 1 {
		t.Fatalf("kind-changed artifact should survive restore sanitization, got %+v", sanitized)
	}

	// Native ACP window rejects report from a different session ID.
	if _, _, _, err := srv.reportWindowArtifact(controlMessage{
		Orchestrator:   true,
		BridgeID:       "bridge-2",
		AgentSessionID: "sess-wrong",
		Artifact: &windowLinkedArtifact{
			Kind: "pull_request",
			URL:  "https://github.com/depollsoft/MonkeySSH/pull/999",
		},
	}); err == nil {
		t.Fatal("expected mismatched ACP session report to fail")
	}

	// Matching ACP session succeeds and stamps sessionID.
	snap, art, changed, err = srv.reportWindowArtifact(controlMessage{
		Orchestrator:   true,
		BridgeID:       "bridge-2",
		AgentSessionID: "sess-a",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/500",
			Title:  "Link artifacts",
			Status: "open",
		},
	})
	if err != nil || !changed || art.SessionID != "sess-a" || len(snap.LinkedArtifacts) != 1 {
		t.Fatalf("ACP report failed: changed=%v err=%v art=%+v", changed, err, art)
	}

	// Switching the reused ACP bridge to another session clears prior artifacts.
	srv.setNativeAcpSessionID("@2", "bridge-2", "sess-b", true)
	srv.mu.Lock()
	afterSwitch := copyWindowLinkedArtifacts(srv.windows[1].linkedArtifacts)
	srv.mu.Unlock()
	if len(afterSwitch) != 0 {
		t.Fatalf("expected artifacts cleared on ACP session switch, got %+v", afterSwitch)
	}

	// Remove artifact from terminal window.
	snap, removed, err := srv.removeWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		ArtifactURL:  "https://github.com/depollsoft/MonkeySSH/pull/482/",
	})
	if err != nil || !removed || len(snap.LinkedArtifacts) != 0 {
		t.Fatalf("remove failed: removed=%v err=%v artifacts=%+v", removed, err, snap.LinkedArtifacts)
	}

	// Removing again is a clean no-op.
	_, removed, err = srv.removeWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		ArtifactURL:  "https://github.com/depollsoft/MonkeySSH/pull/482",
	})
	if err != nil || removed {
		t.Fatalf("second remove should be no-op: removed=%v err=%v", removed, err)
	}

	// Local file artifact resolves relative path against window cwd, upserts,
	// and removes by path.
	snap, art, changed, err = srv.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		Artifact: &windowLinkedArtifact{
			Kind:  "file",
			Path:  "docs/reconnect-spec.md",
			Title: "Reconnect spec",
		},
	})
	if err != nil || !changed || art.Path != "/Users/dev/MonkeySSH/docs/reconnect-spec.md" || len(snap.LinkedArtifacts) != 1 {
		t.Fatalf("file report failed: changed=%v err=%v art=%+v", changed, err, art)
	}
	snap, removed, err = srv.removeWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-term-1",
		ArtifactPath: "docs/reconnect-spec.md",
	})
	if err != nil || !removed || len(snap.LinkedArtifacts) != 0 {
		t.Fatalf("file remove failed: removed=%v err=%v artifacts=%+v", removed, err, snap.LinkedArtifacts)
	}

	// Restore round-trip preserves linked artifacts.
	srv.mu.Lock()
	srv.windows[0].linkedArtifacts = []windowLinkedArtifact{{
		Kind:      "pull_request",
		URL:       "https://github.com/depollsoft/MonkeySSH/pull/777",
		Title:     "Persisted PR",
		Repo:      "depollsoft/MonkeySSH",
		Number:    777,
		Status:    "open",
		CreatedAt: 1700000000,
		UpdatedAt: 1700000001,
	}}
	restoredState := srv.restoreWindowStateLocked(srv.windows[0])
	srv.mu.Unlock()
	if len(restoredState.LinkedArtifacts) != 1 || restoredState.LinkedArtifacts[0].Number != 777 {
		t.Fatalf("restoreWindowStateLocked lost artifacts: %+v", restoredState.LinkedArtifacts)
	}
	opts := createWindowOptionsForRestore(restoredState, false)
	if len(opts.linkedArtifacts) != 1 || opts.linkedArtifacts[0].Number != 777 {
		t.Fatalf("createWindowOptionsForRestore lost artifacts: %+v", opts.linkedArtifacts)
	}

	// Eviction prefers non-active-PR items when exceeding maxWindowLinkedArtifacts.
	base := time.Unix(1700000000, 0)
	artifacts := []windowLinkedArtifact{{
		Kind:      "pull_request",
		URL:       "https://github.com/depollsoft/MonkeySSH/pull/1",
		Status:    "open",
		CreatedAt: base.Unix(),
		UpdatedAt: base.Unix(),
	}}
	for i := 1; i < maxWindowLinkedArtifacts; i++ {
		artifacts = append(artifacts, windowLinkedArtifact{
			Kind:      "file",
			Path:      "/tmp/report-" + string(rune('a'+(i%26))) + strings.Repeat("x", i) + ".md",
			CreatedAt: base.Add(time.Duration(i) * time.Second).Unix(),
			UpdatedAt: base.Add(time.Duration(i) * time.Second).Unix(),
		})
	}
	evicted := evictOneWindowArtifact(artifacts)
	if len(evicted) != maxWindowLinkedArtifacts-1 {
		t.Fatalf("evicted len = %d", len(evicted))
	}
	if evicted[0].Kind != "pull_request" || evicted[0].URL != "https://github.com/depollsoft/MonkeySSH/pull/1" {
		t.Fatalf("expected active PR to survive eviction, got %+v", evicted[0])
	}
}

func TestLinkedArtifactGuidanceDelivery(t *testing.T) {
	if !strings.Contains(orchestratorMcpInstructions, "report_artifact") ||
		!strings.Contains(orchestratorMcpInstructions, "remove_artifact") ||
		!strings.Contains(orchestratorMcpInstructions, "pinned") ||
		!strings.Contains(orchestratorMcpInstructions, "placement") {
		t.Fatal("orchestratorMcpInstructions must instruct agents on report_artifact, remove_artifact, pinned, and placement")
	}
	if !strings.Contains(linkedArtifactGuidance, "pinned") ||
		!strings.Contains(linkedArtifactGuidance, "placement") {
		t.Fatal("linkedArtifactGuidance must include ordering guidance for pinned and placement")
	}

	if runtime.GOOS != "windows" {
		tmp := t.TempDir()
		runDir := filepath.Join(tmp, "run")
		if err := os.MkdirAll(runDir, 0o700); err != nil {
			t.Fatal(err)
		}
		t.Setenv("XDG_RUNTIME_DIR", runDir)
		home := filepath.Join(tmp, "home")
		project := filepath.Join(tmp, "project")
		if err := os.MkdirAll(home, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(project, 0o755); err != nil {
			t.Fatal(err)
		}
		socket := filepath.Join(runDir, "ws.sock")
		if err := writeOrchestratorMcpPolicy(runDir, true); err != nil {
			t.Fatal(err)
		}
		envWithMcp := []string{
			"HOME=" + home,
			"XDG_RUNTIME_DIR=" + runDir,
			orchestratorSocketEnvVar + "=" + socket,
			orchestratorWorkspaceEnvVar + "=ws",
			orchestratorWindowIDEnvVar + "=@1",
			orchestratorWindowTokenEnvVar + "=tok-123",
		}
		launch, err := prepareAgentLaunchInDir("claude", nil, envWithMcp, "/usr/local/bin/monkeymux", project)
		if err != nil {
			t.Fatalf("claude prepare: %v", err)
		}
		joined := strings.Join(launch.args, "\n")
		if !strings.Contains(joined, "report_artifact") {
			t.Fatalf("expected claude launch args to include linked artifact guidance when MCP is enabled, got %q", launch.args)
		}
	}

	// ACP bridge with offersOrchestratorMcp() delivers linkedArtifactGuidance
	// via systemPrompt even when user files were delivered via env.
	tmp := t.TempDir()
	if err := writeOrchestratorMcpPolicy(tmp, true); err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(tmp, "ws.sock")
	bridge := &acpBridge{
		muxSession:       "ws",
		muxSocket:        socket,
		cwd:              tmp,
		initializeResult: json.RawMessage(`{"agentCapabilities":{"mcpCapabilities":{"stdio":true},"sessionCapabilities":{"systemPrompt":true}}}`),
		customInstructions: &acpCustomInstructionsBridgeState{
			deliveredViaEnv: true,
		},
	}
	req := json.RawMessage(`{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"` + filepath.ToSlash(tmp) + `"}}`)
	rewritten := bridge.injectCustomInstructionsForSessionSetup(req, "session/new", "1", true)
	if !strings.Contains(string(rewritten), "report_artifact") {
		t.Fatalf("expected ACP session setup to inject linkedArtifactGuidance, got %s", string(rewritten))
	}
}

func TestNormalizeArtifactPathPreservesUNCRoot(t *testing.T) {
	got, _, err := normalizeArtifactPath(`../../report.md`, `\\server\share\project`)
	if err != nil {
		t.Fatalf("normalizeArtifactPath UNC: %v", err)
	}
	if got != `\\server\share\report.md` {
		t.Fatalf("UNC path = %q, want %q", got, `\\server\share\report.md`)
	}
	if _, _, err := normalizeArtifactPath(`../..`, `\\server\share\project`); err == nil {
		t.Fatal("expected UNC share root without file to fail")
	}
}

func TestReportArtifactPreservesExplicitRepoOnStatusOnlyUpdate(t *testing.T) {
	s := &muxServer{
		session: "work",
		windows: []*muxWindow{{
			id:       "@1",
			index:    0,
			envToken: "tok-repo",
		}},
	}

	_, first, changed, err := s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-repo",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
			Repo:   "MonkeySSH",
			Status: "draft",
		},
	})
	if err != nil || !changed {
		t.Fatalf("initial report failed: changed=%v err=%v", changed, err)
	}
	if first.Repo != "MonkeySSH" || first.Number != 482 {
		t.Fatalf("initial repo/number = %q/%d, want MonkeySSH/482", first.Repo, first.Number)
	}

	// Simulate MCP pre-validation leaving omitted repo/number empty.
	prevalidated, _, _, _, err := normalizeWindowLinkedArtifactParts(windowLinkedArtifact{
		Kind:   "pull_request",
		URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
		Status: "open",
	}, "")
	if err != nil {
		t.Fatalf("prevalidation failed: %v", err)
	}
	if prevalidated.Repo != "" || prevalidated.Number != 0 {
		t.Fatalf("prevalidation should preserve omitted fields, got repo=%q number=%d", prevalidated.Repo, prevalidated.Number)
	}

	_, updated, changed, err := s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-repo",
		Artifact:     &prevalidated,
	})
	if err != nil || !changed {
		t.Fatalf("status update failed: changed=%v err=%v", changed, err)
	}
	if updated.Repo != "MonkeySSH" || updated.Number != 482 || updated.Status != "open" {
		t.Fatalf("status update overwrote explicit metadata: %+v", updated)
	}

	// Repeating the same status-only report must be a no-op.
	_, _, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-repo",
		Artifact:     &prevalidated,
	})
	if err != nil || changed {
		t.Fatalf("unchanged repeat should be no-op: changed=%v err=%v", changed, err)
	}
}

func TestNativeSessionTransitionClearsLinkedArtifacts(t *testing.T) {
	w := &muxWindow{
		id:                "@1",
		nativeAcpBridgeID: "bridge-1",
		linkedArtifacts: []windowLinkedArtifact{
			{
				Kind: "pull_request",
				URL:  "https://github.com/depollsoft/MonkeySSH/pull/482",
			},
			{
				Kind:      "pull_request",
				URL:       "https://github.com/depollsoft/MonkeySSH/pull/483",
				SessionID: "sess-a",
			},
			{
				Kind:      "pull_request",
				URL:       "https://github.com/depollsoft/MonkeySSH/pull/484",
				SessionID: "sess-stale",
			},
		},
	}

	// First-time binding (empty -> sess-a) preserves unstamped and matching
	// artifacts while discarding restored artifacts stamped for another session.
	if !w.setNativeAcpSessionIDLocked("sess-a") {
		t.Fatal("expected initial session binding to report change")
	}
	if w.nativeAcpSessionID != "sess-a" || len(w.linkedArtifacts) != 2 {
		t.Fatalf("initial bind should keep unstamped + matching artifacts only: session=%q artifacts=%+v", w.nativeAcpSessionID, w.linkedArtifacts)
	}
	for _, a := range w.linkedArtifacts {
		if a.SessionID == "sess-stale" {
			t.Fatalf("initial bind leaked artifact from another session: %+v", a)
		}
	}

	// Same-session update is a no-op.
	if w.setNativeAcpSessionIDLocked("sess-a") {
		t.Fatal("expected identical session binding to be a no-op")
	}
	if len(w.linkedArtifacts) != 2 {
		t.Fatalf("same-session bind dropped artifacts: %+v", w.linkedArtifacts)
	}

	// Switching to a different session clears prior artifacts regardless of
	// which refresh path observes the change first.
	if !w.setNativeAcpSessionIDLocked("sess-b") {
		t.Fatal("expected session transition to report change")
	}
	if w.nativeAcpSessionID != "sess-b" || len(w.linkedArtifacts) != 0 {
		t.Fatalf("session switch leaked artifacts: session=%q artifacts=%+v", w.nativeAcpSessionID, w.linkedArtifacts)
	}
}

func TestTerminalArtifactMutationsRejectMismatchedSessionID(t *testing.T) {
	parentPR := windowLinkedArtifact{
		Kind:   "pull_request",
		URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
		Status: "open",
	}
	s := &muxServer{
		session: "work",
		windows: []*muxWindow{{
			id:              "@1",
			index:           0,
			agentSessionID:  "sess-parent",
			linkedArtifacts: []windowLinkedArtifact{parentPR},
		}},
	}

	// Stale Undo from a demoted fork's sheet must not attach artifacts to the
	// parent's terminal.
	if _, _, _, err := s.reportWindowArtifact(controlMessage{
		WindowID:       "@1",
		AgentSessionID: "sess-fork",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/999",
			Status: "open",
		},
	}); err == nil {
		t.Fatal("expected terminal reportWindowArtifact to reject mismatched AgentSessionID")
	}

	// Stale Hide from a demoted fork's sheet must not remove the parent's artifact.
	if _, _, err := s.removeWindowArtifact(controlMessage{
		WindowID:       "@1",
		AgentSessionID: "sess-fork",
		ArtifactURL:    parentPR.URL,
	}); err == nil {
		t.Fatal("expected terminal removeWindowArtifact to reject mismatched AgentSessionID")
	}
	if len(s.windows[0].linkedArtifacts) != 1 {
		t.Fatalf("parent artifact was modified by mismatched session: %+v", s.windows[0].linkedArtifacts)
	}

	// Matching session ID (e.g., sheet opened before same-session demotion) succeeds.
	if _, removed, err := s.removeWindowArtifact(controlMessage{
		WindowID:       "@1",
		AgentSessionID: "sess-parent",
		ArtifactURL:    parentPR.URL,
	}); err != nil || !removed {
		t.Fatalf("matching terminal AgentSessionID failed: removed=%v err=%v", removed, err)
	}
	if _, _, changed, err := s.reportWindowArtifact(controlMessage{
		WindowID:       "@1",
		AgentSessionID: "sess-parent",
		Artifact:       &parentPR,
	}); err != nil || !changed {
		t.Fatalf("matching terminal restore failed: changed=%v err=%v", changed, err)
	}
}

func TestWindowArtifactsOrderingPinningPlacementAndRestore(t *testing.T) {
	t.Parallel()

	boolPtr := func(v bool) *bool { return &v }
	keysOf := func(items []windowLinkedArtifact) []string {
		out := make([]string, len(items))
		for i, a := range items {
			if a.Order != i+1 {
				t.Fatalf("artifact %d has non-contiguous Order=%d (want %d): %+v", i, a.Order, i+1, a)
			}
			if a.Kind == "file" {
				out[i] = a.Path
			} else {
				out[i] = a.URL
			}
		}
		return out
	}

	s := &muxServer{
		session: "order-ws",
		windows: []*muxWindow{{
			id:       "@1",
			index:    0,
			cwd:      "/Users/dev/MonkeySSH",
			envToken: "tok-order",
		}},
	}

	// 1. Newer unpinned items go first.
	_, planArt, changed, err := s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-order",
		Artifact: &windowLinkedArtifact{
			Kind:   "file",
			Path:   "docs/plan.md",
			Title:  "Plan",
			Status: "draft",
		},
	})
	if err != nil || !changed || planArt.Pinned || planArt.Order != 1 {
		t.Fatalf("plan report failed: changed=%v err=%v art=%+v", changed, err, planArt)
	}

	// 2. New active PR defaults to pinned: true and sticks first.
	snap, pr482, changed, err := s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-order",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
			Title:  "Primary PR",
			Status: "open",
		},
	})
	if err != nil || !changed || !pr482.Pinned || pr482.Order != 1 {
		t.Fatalf("primary PR report failed: changed=%v err=%v art=%+v", changed, err, pr482)
	}
	if got := keysOf(snap.LinkedArtifacts); !strings.HasSuffix(got[0], "/pull/482") || got[1] != "/Users/dev/MonkeySSH/docs/plan.md" {
		t.Fatalf("unexpected order after PR #482: %v", got)
	}

	// 3. Subsequent unpinned files appear newest-first behind the pinned PR.
	snap, benchArt, changed, err := s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-order",
		Artifact: &windowLinkedArtifact{
			Kind:  "file",
			Path:  "reports/bench.md",
			Title: "Benchmarks",
		},
	})
	if err != nil || !changed || benchArt.Pinned || benchArt.Order != 2 {
		t.Fatalf("bench report failed: changed=%v err=%v art=%+v", changed, err, benchArt)
	}
	if got := keysOf(snap.LinkedArtifacts); got[0] != pr482.URL || got[1] != "/Users/dev/MonkeySSH/reports/bench.md" || got[2] != "/Users/dev/MonkeySSH/docs/plan.md" {
		t.Fatalf("pinned PR should stick first with newest file second: %v", got)
	}

	// 4. Secondary PR explicitly reported with pinned: false goes behind the pinned PR.
	snap, pr485, changed, err := s.reportWindowArtifact(controlMessage{
		Orchestrator:   true,
		WindowToken:    "tok-order",
		ArtifactPinned: boolPtr(false),
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/485",
			Title:  "Secondary PR",
			Status: "open",
		},
	})
	if err != nil || !changed || pr485.Pinned || pr485.Order != 2 {
		t.Fatalf("secondary PR failed: changed=%v err=%v art=%+v", changed, err, pr485)
	}

	// 5. Background issue with placement: "back" goes to the end.
	snap, bgIssue, changed, err := s.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-order",
		ArtifactPlacement: "back",
		Artifact: &windowLinkedArtifact{
			Kind:   "issue",
			URL:    "https://github.com/depollsoft/MonkeySSH/issues/12",
			Title:  "Background context",
			Status: "open",
		},
	})
	if err != nil || !changed || bgIssue.Pinned || bgIssue.Order != 5 {
		t.Fatalf("background issue failed: changed=%v err=%v art=%+v", changed, err, bgIssue)
	}
	if got := keysOf(snap.LinkedArtifacts); got[4] != bgIssue.URL {
		t.Fatalf("background issue should be last: %v", got)
	}

	// 6. Active metadata update on plan.md bumps it to front of unpinned by default.
	snap, planArt, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-order",
		Artifact: &windowLinkedArtifact{
			Kind:   "file",
			Path:   "docs/plan.md",
			Status: "ready",
		},
	})
	if err != nil || !changed || planArt.Order != 2 {
		t.Fatalf("plan update should bubble behind pinned PR: changed=%v err=%v art=%+v", changed, err, planArt)
	}

	// 7. Updating title with placement: "keep" preserves position.
	snap, benchArt, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-order",
		ArtifactPlacement: "keep",
		Artifact: &windowLinkedArtifact{
			Kind:  "file",
			Path:  "reports/bench.md",
			Title: "Benchmarks (revised)",
		},
	})
	if err != nil || !changed || benchArt.Order != 4 {
		t.Fatalf("placement=keep should preserve slot 4: changed=%v err=%v art=%+v order=%v", changed, err, benchArt, keysOf(snap.LinkedArtifacts))
	}

	// 8. Closing an already-unpinned background issue keeps its position at the back.
	snap, bgIssue, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-order",
		Artifact: &windowLinkedArtifact{
			Kind:   "issue",
			URL:    "https://github.com/depollsoft/MonkeySSH/issues/12",
			Status: "closed",
		},
	})
	if err != nil || !changed || bgIssue.Order != 5 {
		t.Fatalf("closing unpinned issue should keep slot 5: changed=%v err=%v art=%+v", changed, err, bgIssue)
	}

	// 9. Promoting an existing item with placement: "front" moves it even with no field changes,
	//    and repeating placement: "front" when already at front of its group is a no-op.
	snap, benchArt, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-order",
		ArtifactPlacement: "front",
		Artifact: &windowLinkedArtifact{
			Kind: "file",
			Path: "reports/bench.md",
		},
	})
	if err != nil || !changed || benchArt.Order != 2 {
		t.Fatalf("explicit front promote failed: changed=%v err=%v art=%+v", changed, err, benchArt)
	}
	_, _, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-order",
		ArtifactPlacement: "front",
		Artifact: &windowLinkedArtifact{
			Kind: "file",
			Path: "reports/bench.md",
		},
	})
	if err != nil || changed {
		t.Fatalf("repeating placement=front when already front should be a no-op: changed=%v err=%v", changed, err)
	}

	// 10. Pinning a file with placement: "back" pins it behind the primary pinned PR,
	//     while pinning without placement places it ahead of the pinned PR.
	snap, planArt, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-order",
		ArtifactPinned:    boolPtr(true),
		ArtifactPlacement: "back",
		Artifact: &windowLinkedArtifact{
			Kind: "file",
			Path: "docs/plan.md",
		},
	})
	if err != nil || !changed || !planArt.Pinned || planArt.Order != 2 {
		t.Fatalf("pinned+back failed: changed=%v err=%v art=%+v", changed, err, planArt)
	}
	if got := keysOf(snap.LinkedArtifacts); got[0] != pr482.URL || got[1] != "/Users/dev/MonkeySSH/docs/plan.md" {
		t.Fatalf("expected PR #482 first and pinned plan.md second: %v", got)
	}

	// 11. Merging a pinned PR automatically unpins it and places it at front of unpinned.
	snap, pr482, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-order",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
			Status: "merged",
		},
	})
	if err != nil || !changed || pr482.Pinned || pr482.Order != 2 {
		t.Fatalf("merged PR should auto-unpin behind pinned plan.md: changed=%v err=%v art=%+v", changed, err, pr482)
	}
	if got := keysOf(snap.LinkedArtifacts); got[0] != "/Users/dev/MonkeySSH/docs/plan.md" || got[1] != pr482.URL {
		t.Fatalf("unexpected order after PR #482 merged: %v", got)
	}

	// 11b. Explicitly pinning a merged PR survives later title-only, placement-only,
	//      and same-status updates that omit `pinned`.
	snap, pr482, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator:   true,
		WindowToken:    "tok-order",
		ArtifactPinned: boolPtr(true),
		Artifact: &windowLinkedArtifact{
			Kind: "pull_request",
			URL:  "https://github.com/depollsoft/MonkeySSH/pull/482",
		},
	})
	if err != nil || !changed || !pr482.Pinned || pr482.Order != 1 {
		t.Fatalf("re-pinning merged PR failed: changed=%v err=%v art=%+v", changed, err, pr482)
	}
	snap, pr482, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-order",
		ArtifactPlacement: "keep",
		Artifact: &windowLinkedArtifact{
			Kind:  "pull_request",
			URL:   "https://github.com/depollsoft/MonkeySSH/pull/482",
			Title: "Primary PR (merged)",
		},
	})
	if err != nil || !changed || !pr482.Pinned || pr482.Order != 1 {
		t.Fatalf("title-only update on pinned merged PR dropped pin: changed=%v err=%v art=%+v", changed, err, pr482)
	}
	_, pr482, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator: true,
		WindowToken:  "tok-order",
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/482",
			Status: "merged",
		},
	})
	if err != nil || changed || !pr482.Pinned || pr482.Order != 1 {
		t.Fatalf("repeat merged status on pinned merged PR should be idempotent: changed=%v err=%v art=%+v", changed, err, pr482)
	}
	// Restore PR #482 to unpinned so subsequent checks exercise the expected layout.
	snap, pr482, changed, err = s.reportWindowArtifact(controlMessage{
		Orchestrator:   true,
		WindowToken:    "tok-order",
		ArtifactPinned: boolPtr(false),
		Artifact: &windowLinkedArtifact{
			Kind: "pull_request",
			URL:  "https://github.com/depollsoft/MonkeySSH/pull/482",
		},
	})
	if err != nil || !changed || pr482.Pinned || pr482.Order != 2 {
		t.Fatalf("unpinning merged PR failed: changed=%v err=%v art=%+v", changed, err, pr482)
	}

	// 12. Removing an artifact reindexes remaining orders contiguously, and non-orchestrator
	//     Undo restores both exact unpinned state (even for an open PR!) and original slot.
	unpinnedPrSnap := snap.LinkedArtifacts[3] // PR #485 (open, unpinned, order 4)
	if unpinnedPrSnap.URL != pr485.URL || unpinnedPrSnap.Pinned || unpinnedPrSnap.Order != 4 {
		t.Fatalf("unexpected PR #485 snapshot before hide: %+v", unpinnedPrSnap)
	}
	snap, removed, err := s.removeWindowArtifact(controlMessage{
		WindowID:    "@1",
		ArtifactURL: unpinnedPrSnap.URL,
	})
	if err != nil || !removed || len(snap.LinkedArtifacts) != 4 {
		t.Fatalf("remove PR #485 failed: removed=%v err=%v len=%d", removed, err, len(snap.LinkedArtifacts))
	}
	_ = keysOf(snap.LinkedArtifacts) // verifies contiguous 1..4

	snap, restoredPr, changed, err := s.reportWindowArtifact(controlMessage{
		WindowID:       "@1",
		ArtifactPinned: boolPtr(false),
		Artifact:       &unpinnedPrSnap,
	})
	if err != nil || !changed || restoredPr.Pinned || restoredPr.Order != 4 {
		t.Fatalf("Undo should restore unpinned PR #485 at slot 4: changed=%v err=%v art=%+v", changed, err, restoredPr)
	}
	if got := keysOf(snap.LinkedArtifacts); got[3] != pr485.URL {
		t.Fatalf("Undo placed PR #485 at wrong slot: %v", got)
	}

	// 13. Invalid placement is rejected cleanly.
	if _, _, _, err := s.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-order",
		ArtifactPlacement: "middle",
		Artifact: &windowLinkedArtifact{
			Kind: "file",
			Path: "docs/plan.md",
		},
	}); err == nil {
		t.Fatal("expected error for invalid placement")
	}

	// 14. Restoring legacy checkpoints (no order/pinned) upgrades active PRs to pinned first
	//     and sorts remaining items newest-first; explicit order checkpoints stay intact.
	legacyRestored := sanitizeRestoredLinkedArtifacts([]windowLinkedArtifact{
		{
			Kind:      "file",
			Path:      "/repo/old-plan.md",
			CreatedAt: 100,
			UpdatedAt: 100,
		},
		{
			Kind:      "pull_request",
			URL:       "https://github.com/depollsoft/MonkeySSH/pull/482",
			Status:    "open",
			CreatedAt: 150,
			UpdatedAt: 150,
		},
		{
			Kind:      "file",
			Path:      "/repo/new-report.md",
			CreatedAt: 200,
			UpdatedAt: 200,
		},
	})
	if got := keysOf(legacyRestored); got[0] != "https://github.com/depollsoft/MonkeySSH/pull/482" ||
		!legacyRestored[0].Pinned ||
		got[1] != "/repo/new-report.md" ||
		legacyRestored[1].Pinned ||
		got[2] != "/repo/old-plan.md" {
		t.Fatalf("legacy restore did not upgrade ordering properly: %+v", legacyRestored)
	}

	explicitRestored := sanitizeRestoredLinkedArtifacts([]windowLinkedArtifact{
		{
			Kind:      "pull_request",
			URL:       "https://github.com/depollsoft/MonkeySSH/pull/482",
			Status:    "open",
			Pinned:    false,
			Order:     2,
			CreatedAt: 200,
		},
		{
			Kind:      "file",
			Path:      "/repo/pinned-spec.md",
			Pinned:    true,
			Order:     1,
			CreatedAt: 100,
		},
	})
	if got := keysOf(explicitRestored); got[0] != "/repo/pinned-spec.md" ||
		!explicitRestored[0].Pinned ||
		got[1] != "https://github.com/depollsoft/MonkeySSH/pull/482" ||
		explicitRestored[1].Pinned {
		t.Fatalf("explicit order restore altered pinned/order: %+v", explicitRestored)
	}

	// 15. Eviction protects pinned items and evicts the lowest-priority tail item first.
	orderedFull := make([]windowLinkedArtifact, 0, maxWindowLinkedArtifacts)
	orderedFull = append(orderedFull, windowLinkedArtifact{
		Kind:      "file",
		Path:      "/repo/pinned-spec.md",
		Pinned:    true,
		Order:     1,
		CreatedAt: 10,
		UpdatedAt: 10,
	})
	for i := 1; i < maxWindowLinkedArtifacts; i++ {
		orderedFull = append(orderedFull, windowLinkedArtifact{
			Kind:      "file",
			Path:      "/repo/item-" + strings.Repeat("a", i) + ".md",
			Pinned:    false,
			Order:     i + 1,
			CreatedAt: int64(1000 - i),
			UpdatedAt: int64(1000 + i), // tail has newer timestamp but lowest display priority
		})
	}
	tailPath := orderedFull[len(orderedFull)-1].Path
	prevTailPath := orderedFull[len(orderedFull)-2].Path
	evicted := evictOneWindowArtifact(orderedFull)
	if len(evicted) != maxWindowLinkedArtifacts-1 {
		t.Fatalf("evicted len = %d", len(evicted))
	}
	if evicted[0].Path != "/repo/pinned-spec.md" || !evicted[0].Pinned {
		t.Fatalf("expected pinned file to survive eviction: %+v", evicted[0])
	}
	if evicted[len(evicted)-1].Path != prevTailPath {
		t.Fatalf("expected penultimate item %q to become tail, got %+v", prevTailPath, evicted[len(evicted)-1])
	}
	for _, a := range evicted {
		if a.Path == tailPath {
			t.Fatalf("expected tail unpinned item %q to be evicted, still present in %+v", tailPath, evicted)
		}
	}

	// 16. At the 24-artifact cap, a lower-protection newcomer never evicts a
	//     higher-protection artifact (e.g. an unpinned file cannot displace a pinned slot).
	fullPinnedSrv := &muxServer{
		session: "full-pinned-ws",
		windows: []*muxWindow{{
			id:       "@1",
			index:    0,
			cwd:      "/repo",
			envToken: "tok-full",
		}},
	}
	for i := 0; i < maxWindowLinkedArtifacts; i++ {
		_, _, _, err := fullPinnedSrv.reportWindowArtifact(controlMessage{
			Orchestrator:   true,
			WindowToken:    "tok-full",
			ArtifactPinned: boolPtr(true),
			Artifact: &windowLinkedArtifact{
				Kind: "file",
				Path: "/repo/pinned-" + strings.Repeat("p", i+1) + ".md",
			},
		})
		if err != nil {
			t.Fatalf("seed pinned %d failed: %v", i, err)
		}
	}
	if _, _, _, err := fullPinnedSrv.reportWindowArtifact(controlMessage{
		Orchestrator:      true,
		WindowToken:       "tok-full",
		ArtifactPlacement: "back",
		Artifact: &windowLinkedArtifact{
			Kind: "file",
			Path: "/repo/unpinned-bg.md",
		},
	}); err == nil {
		t.Fatal("expected unpinned newcomer to be rejected when all 24 slots are pinned")
	}
	// An unpinned open PR (tier 1) is also rejected when all 24 slots are pinned (tier 2).
	if _, _, _, err := fullPinnedSrv.reportWindowArtifact(controlMessage{
		Orchestrator:   true,
		WindowToken:    "tok-full",
		ArtifactPinned: boolPtr(false),
		Artifact: &windowLinkedArtifact{
			Kind:   "pull_request",
			URL:    "https://github.com/depollsoft/MonkeySSH/pull/901",
			Status: "open",
		},
	}); err == nil {
		t.Fatal("expected unpinned active PR to be rejected when all 24 slots are pinned")
	}
	// A pinned newcomer (tier 2) is admitted and evicts the tail pinned slot.
	snap, addedPinned, changed, err := fullPinnedSrv.reportWindowArtifact(controlMessage{
		Orchestrator:   true,
		WindowToken:    "tok-full",
		ArtifactPinned: boolPtr(true),
		Artifact: &windowLinkedArtifact{
			Kind: "file",
			Path: "/repo/pinned-new.md",
		},
	})
	if err != nil || !changed || !addedPinned.Pinned || addedPinned.Order != 1 || len(snap.LinkedArtifacts) != maxWindowLinkedArtifacts {
		t.Fatalf("expected pinned newcomer to evict tail pinned slot: changed=%v err=%v art=%+v len=%d", changed, err, addedPinned, len(snap.LinkedArtifacts))
	}
	for _, a := range snap.LinkedArtifacts {
		if a.Path == "/repo/pinned-p.md" {
			t.Fatalf("expected oldest tail pinned item to be evicted, still present: %+v", a)
		}
	}
}
