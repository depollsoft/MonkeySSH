package main

import "testing"

func TestAcpPermissionPolicyHelpers(t *testing.T) {
	if got := normalizeAcpPermissionPolicy(" autoAcceptEdits "); got != acpPermissionPolicyAutoAcceptEdits {
		t.Fatalf("normalize autoAcceptEdits = %q", got)
	}
	if !validAcpPermissionPolicy("") || !validAcpPermissionPolicy("ask") ||
		!validAcpPermissionPolicy("autoAcceptEdits") || !validAcpPermissionPolicy("yolo") {
		t.Fatal("expected valid permission policies to pass")
	}
	if validAcpPermissionPolicy("super-yolo") {
		t.Fatal("expected unknown policy to be invalid")
	}
	if !(acpPermissionPolicyRank("ask") < acpPermissionPolicyRank("autoAcceptEdits") &&
		acpPermissionPolicyRank("autoAcceptEdits") < acpPermissionPolicyRank("yolo")) {
		t.Fatal("unexpected policy rank ordering")
	}

	claudeMode := handoffConfigOption{
		id:         "mode",
		name:       "Mode",
		category:   "mode",
		kind:       "select",
		currentStr: "default",
		options: []handoffModelOption{
			{id: "default", name: "Default"},
			{id: "acceptEdits", name: "Accept Edits"},
			{id: "plan", name: "Plan"},
			{id: "dontAsk", name: "Don't Ask"},
			{id: "bypassPermissions", name: "Bypass Permissions"},
		},
	}
	if !isHandoffPermissionModeOption(claudeMode) {
		t.Fatal("expected Claude mode option to be classified as permission-bearing")
	}
	if got, ok := selectHandoffPermissionOptionValue(claudeMode, acpPermissionPolicyYolo); !ok || got != "bypassPermissions" {
		t.Fatalf("Claude yolo = (%v, %v), want bypassPermissions", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(claudeMode, acpPermissionPolicyAutoAcceptEdits); !ok || got != "acceptEdits" {
		t.Fatalf("Claude autoAcceptEdits = (%v, %v), want acceptEdits", got, ok)
	}
	claudeBypass := claudeMode
	claudeBypass.currentStr = "bypassPermissions"
	if got := inferHandoffPermissionPolicyFromOption(claudeBypass); got != acpPermissionPolicyYolo {
		t.Fatalf("infer Claude bypassPermissions = %q, want yolo", got)
	}
	if got, ok := selectHandoffPermissionOptionValue(claudeBypass, acpPermissionPolicyAsk); !ok || got != "default" {
		t.Fatalf("Claude ask = (%v, %v), want default", got, ok)
	}

	codexMode := handoffConfigOption{
		id:         "mode",
		name:       "Mode",
		category:   "mode",
		kind:       "select",
		currentStr: "auto",
		options: []handoffModelOption{
			{id: "read-only", name: "Read Only"},
			{id: "auto", name: "Agent"},
			{id: "full-access", name: "Full Access"},
		},
	}
	if !isHandoffPermissionModeOption(codexMode) {
		t.Fatal("expected Codex mode option to be classified as permission-bearing")
	}
	if got, ok := selectHandoffPermissionOptionValue(codexMode, acpPermissionPolicyYolo); !ok || got != "full-access" {
		t.Fatalf("Codex yolo = (%v, %v), want full-access", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(codexMode, acpPermissionPolicyAutoAcceptEdits); !ok || got != "auto" {
		t.Fatalf("Codex autoAcceptEdits = (%v, %v), want auto", got, ok)
	}
	// Ask must not trap Codex in read-only when already in interactive auto.
	if got, ok := selectHandoffPermissionOptionValue(codexMode, acpPermissionPolicyAsk); ok {
		t.Fatalf("Codex ask from auto unexpectedly selected %v", got)
	}
	codexFull := codexMode
	codexFull.currentStr = "full-access"
	if got, ok := selectHandoffPermissionOptionValue(codexFull, acpPermissionPolicyAsk); !ok || got != "auto" {
		t.Fatalf("Codex ask from full-access = (%v, %v), want auto", got, ok)
	}

	// Read-only fallback when downgrading YOLO with no interactive ask/auto option.
	readOnlyOrFull := handoffConfigOption{
		id:         "mode",
		category:   "mode",
		kind:       "select",
		currentStr: "full-access",
		options: []handoffModelOption{
			{id: "read-only", name: "Read Only"},
			{id: "full-access", name: "Full Access"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(readOnlyOrFull, acpPermissionPolicyAsk); !ok || got != "read-only" {
		t.Fatalf("read-only fallback on ask = (%v, %v), want read-only", got, ok)
	}

	// Non-permission workflow mode must never be touched.
	workflowMode := handoffConfigOption{
		id:         "mode",
		category:   "mode",
		kind:       "select",
		currentStr: "code",
		options: []handoffModelOption{
			{id: "code", name: "Code"},
			{id: "plan", name: "Plan"},
		},
	}
	if isHandoffPermissionModeOption(workflowMode) {
		t.Fatal("workflow mode should not be classified as permission-bearing")
	}

	// Dedicated select & boolean permission options.
	approvalOpt := handoffConfigOption{
		id:         "approval_policy",
		name:       "Approval",
		category:   "permissions",
		kind:       "select",
		currentStr: "on-request",
		options: []handoffModelOption{
			{id: "on-request", name: "Ask"},
			{id: "never", name: "Never ask"},
		},
	}
	if got, ok := selectHandoffPermissionOptionValue(approvalOpt, acpPermissionPolicyYolo); !ok || got != "never" {
		t.Fatalf("approval_policy yolo = (%v, %v), want never", got, ok)
	}

	yoloBool := handoffConfigOption{id: "yolo", name: "Auto-approve", category: "permissions", kind: "boolean", currentBool: false, hasBool: true}
	if got, ok := selectHandoffPermissionOptionValue(yoloBool, acpPermissionPolicyYolo); !ok || got != true {
		t.Fatalf("yolo bool yolo = (%v, %v), want true", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(yoloBool, acpPermissionPolicyAutoAcceptEdits); !ok || got != false {
		t.Fatalf("yolo bool autoAcceptEdits = (%v, %v), want false", got, ok)
	}

	editsBool := handoffConfigOption{id: "perm-bool", name: "Auto-approve edits", category: "permission", kind: "boolean", currentBool: false, hasBool: true}
	if got, ok := selectHandoffPermissionOptionValue(editsBool, acpPermissionPolicyAutoAcceptEdits); !ok || got != true {
		t.Fatalf("edits bool autoAcceptEdits = (%v, %v), want true", got, ok)
	}
	if got, ok := selectHandoffPermissionOptionValue(editsBool, acpPermissionPolicyAsk); !ok || got != false {
		t.Fatalf("edits bool ask = (%v, %v), want false", got, ok)
	}

	invertedBool := handoffConfigOption{id: "require_approval", name: "Require approval", category: "permissions", kind: "boolean", currentBool: true, hasBool: true}
	if got := inferHandoffPermissionPolicyFromOption(invertedBool); got != acpPermissionPolicyAsk {
		t.Fatalf("inverted bool true = %q, want ask", got)
	}
	if got, ok := selectHandoffPermissionOptionValue(invertedBool, acpPermissionPolicyYolo); !ok || got != false {
		t.Fatalf("inverted bool yolo = (%v, %v), want false", got, ok)
	}

	sandboxBool := handoffConfigOption{id: "sandbox", name: "Sandbox", category: "permissions", kind: "boolean", currentBool: true, hasBool: true}
	if _, ok := selectHandoffPermissionOptionValue(sandboxBool, acpPermissionPolicyYolo); ok {
		t.Fatal("unknown polarity boolean option must not be mutated")
	}
}

func TestIsCommandLineYoloForAgent(t *testing.T) {
	cases := []struct {
		tool string
		cmd  string
		argv []string
		env  []string
		want bool
	}{
		{tool: "claude", cmd: "claude --dangerously-skip-permissions", want: true},
		{tool: "claude", argv: []string{"claude", "--permission-mode", "bypassPermissions"}, want: true},
		{tool: "claude", argv: []string{"claude", "--permission-mode=bypassPermissions"}, want: true},
		{tool: "claude", cmd: "claude --resume abc", want: false},
		{tool: "codex", cmd: "codex --yolo", want: true},
		{tool: "codex", argv: []string{"codex", "--dangerously-bypass-approvals-and-sandbox"}, want: true},
		{tool: "copilot", argv: []string{"copilot", "--allow-all-tools"}, want: true},
		{tool: "cursor-agent", argv: []string{"cursor-agent", "--force"}, want: true},
		{tool: "claude", argv: []string{"git", "push", "--force"}, want: false},
		{tool: "opencode", cmd: `OPENCODE_PERMISSION='{"*":"allow"}' opencode`, want: true},
		{tool: "opencode", env: []string{`OPENCODE_PERMISSION={"*":"allow"}`}, want: true},
		{tool: "opencode", cmd: "opencode --auto", want: true},
		{tool: "opencode", cmd: "opencode", want: false},
		{tool: "", cmd: "claude --dangerously-skip-permissions", want: false},
	}
	for _, tc := range cases {
		if got := isCommandLineYoloForAgent(tc.tool, tc.cmd, tc.argv, tc.env); got != tc.want {
			t.Errorf("isCommandLineYoloForAgent(%q, %q, %v, %v) = %v, want %v",
				tc.tool, tc.cmd, tc.argv, tc.env, got, tc.want)
		}
	}
}
