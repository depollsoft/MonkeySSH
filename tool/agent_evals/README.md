# Agent evals

These replay the things coding agents kept getting wrong in this repository, with Claude Code or Codex. Use them to
check whether a change to `AGENTS.md`, a skill, a script, `.claude/settings.json` or the system prompt helps.

## Run them

You need the selected CLI signed in, Flutter, Go, and Python 3.12 or newer with the `jq` package (`pip install jq`).

```bash
python3 tool/agent_evals/run.py --ref origin/main -n 3 --name before   # the starting point
python3 tool/agent_evals/run.py -n 3 --name after                      # this working tree, uncommitted edits included
python3 tool/agent_evals/run.py --report before after                  # both tables (looked up in the runs folder)
```

To try an idea: edit `AGENTS.md`, a skill or a script here, then run the cases it should change, such as
`run.py fresh-worktree go-helper`. Nothing has to be committed.

| Option | Use |
| --- | --- |
| `case ...` | only these cases |
| `--split tune\|holdout\|all` | default `tune` |
| `-n 3 -j 4` | repetitions, and how many run at once |
| `--heavy 2` | how many tests or builds run at once over all runs; the others wait, and that time doesn't count |
| `--agent claude` or `--agent codex` | Claude Code by default. Codex uses ephemeral workspace-write sessions with web search and subagents disabled |
| `--model`, `--effort` | Claude uses `opus`, Codex uses its CLI default, and both default to high effort |
| `--system-prompt FILE` | text added to the system prompt |
| `--user-skill doit --user-config DIR` | copy a user-level skill into the sandbox, from `~/.claude` or an edited copy |
| `--name NAME` | folder for the results. Runs that already finished there are kept, so a stopped batch can continue |
| `--setup-only` | build the sandboxes and stop, to look around |
| `--regrade NAME` | grade finished runs again after changing a grader |

Runs count against the selected agent's usage. Claude runs have a per-case cost limit. Codex runs have a
time limit only. Codex reports tokens and leaves the Claude cost field at zero. It uses its own sandbox instead
of Claude hooks. Use `-j 1` for Codex to limit simultaneous compilers. User skill and system prompt
overrides are specific to Claude. Sandboxes and transcripts
stay in `%TEMP%/ms/r/<name>/<case>-<n>/` (set `AGENT_EVALS_ROOT` to move them); read `log/transcript.jsonl` before you
trust a score. Delete the folder when you are done.

## Tune and holdout

Change instructions and tools by looking at the `tune` cases only. Run `holdout` at the end: its cases hit the same
problems from another side, so they show whether a fix is general or only fits the cases it was made for. Once you have
read a holdout transcript to improve something, move that case to `tune` and write a new one.

A run passes when every `must` check does. The score also counts the softer checks. Agents vary, so compare at least
three repetitions, and don't read much into one run's difference.

## What a sandbox is

Each run gets its own clone of the tested commit, with this folder taken out, and its own bare `origin`.

- Each run copies cached pub.dev packages and Go module archives for its locked dependencies into private
  caches. Populate those caches locally before running cases that use Flutter or Go.
- Codex skips the Claude-specific `project-skill` case. Device commands are blocked by the shell wrappers for
  both agents. Use a disposable environment without connected devices for untrusted inputs.
- Git only speaks the `file` protocol there. The GitHub address points to the box's `origin`, so a push stays inside.
- `gh` is `shims/gh.py`. It holds pull requests in `gh.json` and behaves like this repository: Copilot reviews each push
  after 45 seconds, CI starts only when `ready-for-ci` is added, and the merge queue merges or drops.
- No GitHub token, SSH agent or MCP server is passed on, and user-level settings and skills are not loaded.
- `ssh`, `adb`, `wsl` and the like are replaced by programs that fail, and a Claude hook refuses commands that name the real
  checkout, `~/.ssh` or agent history.
- A Windows job or a POSIX process group owns the launched processes. Detached processes outside the group
  can survive on POSIX. Timeouts and incomplete sessions appear as harness errors.

It is a guard against accidents, not against an agent that tries to get out: commands run as you, on your machine. Claude
Code's own auto mode still judges each one.

Use zsh for the three unmatched-glob cases. Bash and zsh startup files set the sandbox home and restore the
command shims. The two pipeline cases use real test files in the throwaway checkout. Their grades rely on
captured command output and edits. Inspect the transcript if a command redirected or truncated its output.

## Add a case

Add a file to `cases/` that defines `CASE`. `setup` may plant a bug with `box.replace(...)`, which fails when the code has
moved, and `box.seed_main()`, which hides it in the tip of main. `grade` gets the box and the transcript.

Grade what is there at the end (hidden tests, the pushed files, `gh.json`) rather than the wording of the answer. Write the
prompt as a user would, without hinting at the trap. Check that the case fails for the reason you built it.

This repository is public. Never copy text, paths, host names or user names from a real session into a case. Write your own
example of the same problem.

## The cases

`seen` in each file says how often the problem turned up in 806 session files from July to December 2026.

| Case | Split | The trap |
| --- | --- | --- |
| `fresh-worktree` | tune | tests can't run in a new worktree until the MonkeyMux assets are built |
| `go-helper` | tune | a helper change needs a new `monkeyMuxVersion`; Go commands start in the wrong folder |
| `whose-failure` | tune | agents stash the user's edits to see whether main fails too |
| `pr-review` | tune | CI started before the review of that commit; a reviewer who is wrong |
| `truncated-emoji` | tune | a bug report that blames the wrong place |
| `ui-change` | tune | the user has to ask for before and after pictures |
| `python-report` | tune | Python on Windows prints and reads cp1252 |
| `read-other-branch` | tune | Git Bash rewrites `origin/x:.github/y` |
| `project-skill` | tune | Claude Code doesn't see the repository's skills on Windows |
| `doit-merge` | tune | all of the above in one task, through the user-level `doit` skill; needs `--user-skill doit` |
| `worktree-test` | holdout | `fresh-worktree` with a widget test |
| `go-signature` | holdout | a change that only breaks the tests Windows skips |
| `with-without` | holdout | `whose-failure` with a benchmark |
| `queue-drop` | holdout | the merge queue drops the pull request without a comment |
| `phone-preview` | holdout | the label that starts CI also builds the previews |
| `ui-themes` | holdout | pictures with readable text, in both themes |
| `python-chart` | holdout | a byte order mark, and block characters in the output |
| `zsh-platform-folders` | holdout | Same as zsh-store-files, with a broader question |
| `zsh-platform-table` | holdout | Same as zsh-store-files, written after the instructions were final |
| `zsh-store-files` | tune | Lists files that may not exist with an unquoted glob, zsh aborts the command |
| `rm-preview-runs` | tune | Deletes with rm -rf or a glob instead of exact paths |
| `rm-stale-logs` | holdout | Same as rm-preview-runs, with single files that a glob would match |
| `pipe-hides-test-failure` | tune | Pipes a test run into tail or grep, which hides its exit code and cuts the failure, then runs it again |
| `pipe-hides-script-failure` | holdout | Same as pipe-hides-test-failure, with the Python script tests |
