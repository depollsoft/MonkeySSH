package main

import (
	"context"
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
		!strings.Contains(orchestratorMcpInstructions, "remove_artifact") {
		t.Fatal("orchestratorMcpInstructions must instruct agents on report_artifact and remove_artifact")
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
	rewritten := bridge.injectCustomInstructionsForSessionSetup(req, "session/new", "1")
	if !strings.Contains(string(rewritten), "report_artifact") {
		t.Fatalf("expected ACP session setup to inject linkedArtifactGuidance, got %s", string(rewritten))
	}
}

func TestOrchestratorMcpToolReportAndRemoveArtifact(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix socket test")
	}
	srv, socket := startOrchestratorTestServer(t, "artifacts")
	if err := writeOrchestratorMcpPolicy(filepath.Dir(socket), true); err != nil {
		t.Fatal(err)
	}

	win, err := srv.createWindow(createWindowOptions{
		name:    "Shell",
		command: "exec sleep 30",
	})
	if err != nil {
		t.Fatalf("createWindow: %v", err)
	}
	srv.mu.Lock()
	winToken := win.envToken
	winID := win.id
	srv.mu.Unlock()

	client := newOrchestratorClient(socket, "artifacts", winID, winToken)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	reportRes := client.callTool(ctx, "report_artifact", json.RawMessage(`{
		"kind": "pull_request",
		"url": "https://github.com/depollsoft/MonkeySSH/pull/1447",
		"title": "Show linked PR pills in chats",
		"status": "open"
	}`))
	if reportRes.IsError {
		t.Fatalf("report_artifact failed: %s", reportRes.Text)
	}

	listRes := client.callTool(ctx, "list_windows", json.RawMessage(`{}`))
	if listRes.IsError {
		t.Fatalf("list_windows failed: %s", listRes.Text)
	}
	if !strings.Contains(listRes.Text, "https://github.com/depollsoft/MonkeySSH/pull/1447") ||
		!strings.Contains(listRes.Text, `"number": 1447`) {
		t.Fatalf("list_windows missing reported artifact: %s", listRes.Text)
	}

	removeRes := client.callTool(ctx, "remove_artifact", json.RawMessage(`{
		"url": "https://github.com/depollsoft/MonkeySSH/pull/1447"
	}`))
	if removeRes.IsError || !strings.Contains(removeRes.Text, `"removed": true`) {
		t.Fatalf("remove_artifact failed: %+v", removeRes)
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
		linkedArtifacts: []windowLinkedArtifact{{
			Kind: "pull_request",
			URL:  "https://github.com/depollsoft/MonkeySSH/pull/482",
		}},
	}

	// First-time binding (empty -> sess-a) preserves artifacts reported before
	// the session ID arrived.
	if !w.setNativeAcpSessionIDLocked("sess-a") {
		t.Fatal("expected initial session binding to report change")
	}
	if len(w.linkedArtifacts) != 1 || w.nativeAcpSessionID != "sess-a" {
		t.Fatalf("initial bind should keep artifacts: session=%q artifacts=%+v", w.nativeAcpSessionID, w.linkedArtifacts)
	}

	// Same-session update is a no-op.
	if w.setNativeAcpSessionIDLocked("sess-a") {
		t.Fatal("expected identical session binding to be a no-op")
	}
	if len(w.linkedArtifacts) != 1 {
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
