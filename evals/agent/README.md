# Agent failure evals

Small test environments that recreate mistakes coding agents kept making in this
repository. Use them to check whether a change to `AGENTS.md`, a skill or a script
makes agents work better, and not only read better.

```bash
python3 evals/agent/run.py                    # all cases, 5 runs each, 4 at a time
python3 evals/agent/run.py --split tune -n 3  # only the cases you may tune against
python3 evals/agent/run.py --root ../other    # test another checkout's instructions
python3 evals/agent/run.py --agent codex      # replay against Codex instead
```

The runs use Claude Code (`claude -p`) or Codex (`codex exec`) with your own login, so
they count against your subscription. It needs macOS and zsh, where these failures happen.

## How a case works

A run copies the made-up repository in `repo/` to a scratch directory, adds the files
under test from `--root` (`AGENTS.md`, `docs/agents`, the `SKILL.md` files and
`scripts/flutter_test_fast.py`), and gives Claude Code the case's prompt. `bin/` has a
fake `flutter` that answers like the real one and logs each call. Bash runs in
Claude Code's sandbox: no network, and writes only inside the scratch directory. The
sandbox does not cover the file tools, so permission rules limit those to the checkout.

Codex runs in its own `workspace-write` sandbox with the same limits, without your
`config.toml`, and its events are translated so that the same checks score both. Its
sandbox keeps `.git` read-only, so it cannot commit, and it still sees skills in
`~/.agents/skills`.

| File in `cases/<name>/` | What it is |
|---|---|
| `case.json` | the prompt, the tools, the split, and how often this happened in real sessions |
| `check.py` | `check(run)` returns the problems it found; an empty list is a pass |
| `repo/`, `state/` | optional files on top of the shared repository, and data for the fake tools; a `.tmpl` suffix is dropped |
| `setup.sh` | optional steps after the first commit, run in the repository |
| `system_prompt.md` | optional text to append to the system prompt |

Each failure has one `tune` case and one `holdout` case with a different task. Only zsh
has two `holdout` cases, because the first had already influenced a wording, so it counts
twice in the `holdout` total: compare failures case by case. Change
instructions by looking at `tune` only. If `tune` improves and `holdout` does not, the
change fits the test and not the problem.

`guard` cases never failed in real use. They check that rules in the longer notes are
still followed, for example after moving a section out of `AGENTS.md`.

Results vary between runs, so compare rates over at least five runs. Keep a change only
if it helps, and prefer the shorter text when two score the same.

## Adding a case

Look for something that went wrong in several real sessions. Rebuild it with made-up
data: never copy text, names or paths from a transcript into this public repository.
Run it at least five times on `main`. If it never fails, leave it out. If it fails, read
the transcripts and check that the real tool would have answered the same way: a stand-in
that is stricter than the real tool looks just like an agent's mistake.
