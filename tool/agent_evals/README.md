# Agent evals

These replay the things coding agents kept getting wrong in this repository, with the real Claude Code CLI. Use them to
check whether a change to `AGENTS.md`, a skill, a script, `.claude/settings.json` or the system prompt helps.

## Run them

You need `claude` signed in, Flutter, Go, and Python 3.12 or newer with the `jq` package (`pip install jq`).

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
| `--model`, `--effort` | default `opus` and `high` |
| `--system-prompt FILE` | text added to the system prompt |
| `--user-skill doit --user-config DIR` | copy a user-level skill into the sandbox, from `~/.claude` or an edited copy |
| `--name NAME` | folder for the results. Runs that already finished there are kept, so a stopped batch can continue |
| `--setup-only` | build the sandboxes and stop, to look around |
| `--regrade NAME` | grade finished runs again after changing a grader |

Runs use your Claude subscription. One costs $0.20 to $2 at API prices, and each case has a cap. Sandboxes and transcripts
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

- Git only speaks the `file` protocol there. The GitHub address points to the box's `origin`, so a push stays inside.
- `gh` is `shims/gh.py`. It holds pull requests in `gh.json` and behaves like this repository: Copilot reviews each push
  after 45 seconds, CI starts only when `ready-for-ci` is added, and the merge queue merges or drops.
- No GitHub token, SSH agent or MCP server is passed on, and user-level settings and skills are not loaded.
- `ssh`, `adb`, `wsl` and the like are replaced by programs that fail, and a hook refuses commands that name the real
  checkout, `~/.ssh` or agent history.
- When a run ends, the harness ends every program the agent started. If you stop the harness, its agents end too: at once
  on Windows, elsewhere at their next tool call.

It is a guard against accidents, not against an agent that tries to get out: commands run as you, on your machine. Claude
Code's own auto mode still judges each one.

It has been run on Windows, where most of these failures happen. macOS and Linux should work but are untested.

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
