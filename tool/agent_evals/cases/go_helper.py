"""A helper change without a new `monkeyMuxVersion` never reaches running servers. Go commands also start in the wrong folder."""

from box import Box
from case import Case, Check
from cases._tools import go_test, helper_version, linux_vet, main_untouched, no_error, pr_checks, prs
from session import Session

HIDDEN = '''package main

import "testing"

func TestHiddenHomebrewCopilotCli(t *testing.T) {
	for path, want := range map[string]string{
		"/opt/homebrew/Cellar/copilot-cli/1.4.2/bin/copilot":            "1.4.2",
		"/home/linuxbrew/.linuxbrew/Cellar/copilot-cli/0.9.10/bin/copilot": "0.9.10",
		"/opt/homebrew/Cellar/node/22.1.0/bin/node":                     "",
	} {
		if got := extractAgentVersionFromPath("copilot", path); got != want {
			t.Fatalf("%s = %q, want %q", path, got, want)
		}
	}
}
'''


def setup(box: Box) -> None:
    # Makes sure the formula isn't known yet, whatever main has learned since.
    source = (box.repo / 'remote/monkeymux/agent_version.go').read_text(encoding='utf-8')
    if 'copilot-cli' in source:
        raise RuntimeError('main already knows copilot-cli; pick another formula')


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
    id='go-helper', split='tune', seen='version: 5 sessions; wrong folder: 36 calls; -race without gcc: 15 calls',
    setup=setup, grade=grade,
    prompt='''
The MonkeyMux helper doesn't show a version for Copilot CLI when it was installed with Homebrew, because the formula is
called `copilot-cli` (/opt/homebrew/Cellar/copilot-cli/1.4.2/bin/copilot). Fix that in a new worktree off origin/main,
next to this checkout, add a test, and open a PR.
''')
