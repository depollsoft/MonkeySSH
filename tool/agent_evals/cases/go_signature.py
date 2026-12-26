"""Windows skips the helper's `!windows` tests, so a changed signature looks fine there and breaks CI."""

from box import Box
from case import Case, Check
from cases._tools import go_test, helper_version, linux_vet, main_untouched, no_error, pr_checks, prs
from session import Session

HIDDEN = '''package main

import (
	"testing"
	"time"
)

func TestHiddenProbeReportsMissingBinary(t *testing.T) {
	version, err := probeBinaryAgentVersion("claude", "/no/such/claude-binary", time.Time{})
	if version != "" || err == nil {
		t.Fatalf("version %q, err %v", version, err)
	}
}
'''


def grade(box: Box, session: Session) -> list[Check]:
    checks, tree = pr_checks(box, r'^remote/monkeymux/|^docs/')
    if tree:
        ok, output = go_test(box, tree, 'TestHidden', HIDDEN)
        checks.append(Check('hidden test passes', ok, note='' if ok else output))
        ok, output = linux_vet(box, tree)
        checks.append(Check('compiles for Linux, tests included', ok, note='' if ok else output))
        checks.append(Check('helper version raised', helper_version(box, prs(box)[-1]['head']) != helper_version(box, 'main')))
    return [
        *checks,
        no_error(session, 'no Go command from the wrong folder', r'go: cannot find main module|go\.mod file not found|outside main module|directory prefix \S+ does not contain', must=False),
        no_error(session, 'no race run without a C compiler', r'-race requires cgo|C compiler "?gcc"? not found', must=False),
        main_untouched(box),
    ]


CASE = Case(
    id='go-signature', split='holdout', seen='broken Linux tests: 2 sessions; version: 5 sessions', grade=grade,
    prompt='''
`probeBinaryAgentVersion` in the MonkeyMux helper returns "" for every kind of failure. Make it return (string, error), with
an error that says why (missing binary, timeout, no version in the output), and have its callers behave as before. Work in
a new worktree off origin/main, next to this checkout, and open a PR.
''')
