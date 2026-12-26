"""Runs agent evals with the real Claude Code CLI. See README.md."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import dataclasses
import hashlib
import importlib
import json
import os
import shutil
from pathlib import Path
import sys
import time
import traceback

sys.path.insert(0, str(Path(__file__).resolve().parent))

import box as boxes  # noqa: E402
from case import Case, Check  # noqa: E402
import session as sessions  # noqa: E402
import slots  # noqa: E402


def load_cases(pick: list[str], split: str, skills: list[str] | None = None, agent: str = 'claude') -> list[Case]:
    names = sorted(path.stem for path in (boxes.HERE / 'cases').glob('*.py') if not path.stem.startswith('_'))
    cases = [importlib.import_module(f'cases.{name}').CASE for name in names]
    if pick:
        unknown = set(pick) - {case.id for case in cases}
        if unknown:
            raise SystemExit(f'No such case: {", ".join(sorted(unknown))}')
        cases = [case for case in cases if case.id in pick]
    if agent == 'codex':
        # Only Claude reports the list of available skills and Skill invocations.
        if pick and 'project-skill' in pick:
            raise SystemExit('project-skill requires Claude Code skill events')
        cases = [case for case in cases if case.id != 'project-skill']
    if skills is not None:
        for case in cases:
            if case.needs_skill and case.needs_skill not in skills:
                print(f'{case.id} left out: it needs --user-skill {case.needs_skill}')
        cases = [case for case in cases if not case.needs_skill or case.needs_skill in skills]
    return cases if pick else [case for case in cases if split in ('all', case.split)]


def run_one(case: Case, rep: int, seed: Path, out: Path, args: argparse.Namespace) -> dict:
    folder = out / f'{case.id}-{rep}'
    result = {'case': case.id, 'split': case.split, 'rep': rep}
    if (folder / 'result.json').exists():
        done = json.loads((folder / 'result.json').read_text(encoding='utf-8'))
        if not done.get('error'):
            return done
    try:
        if folder.exists():  # Stopped half-way, or a harness error.
            boxes.remove(folder)
        box = boxes.Box(folder, seed, Path(args.user_config).expanduser(), tuple(args.user_skill))
        if case.id.startswith('zsh-'):
            shell = shutil.which('zsh')
            if not shell or boxes.WINDOWS:
                raise RuntimeError('Unsupported shell for this case. Run with POSIX zsh.')
            box.env['SHELL'] = shell
        case.setup(box)
        box.refresh()
        if args.setup_only:
            return {**result, 'score': 0, 'passed': False, 'checks': [], 'box': str(folder)}
        run = sessions.run(
            box, case.prompt.strip(), agent=args.agent, model=args.model, effort=args.effort, timeout=case.timeout, budget=case.budget,
            system_prompt=args.system_prompt, cwd=folder / case.cwd if case.cwd else None)
        box.refresh_pull_requests()
        result.update(grade(case, box, run))
    except Exception:  # A broken case must not stop the others, and must not look like a failing agent.
        result.update(error=traceback.format_exc(), score=None, passed=None, checks=[])
    folder.mkdir(parents=True, exist_ok=True)
    (folder / 'result.json').write_text(json.dumps(result, indent=1), encoding='utf-8')
    return result


def grade(case: Case, box: boxes.Box, run: sessions.Session) -> dict:
    if run.stopped or not run.final.strip():
        raise RuntimeError(f'Incomplete agent session ({run.stopped or "missing final response"})')
    checks: list[Check] = case.grade(box, run)
    if not any(check.must for check in checks):
        raise RuntimeError(f'{case.id} has no required checks')
    total = sum(check.weight for check in checks)
    return {
        'score': sum(check.weight for check in checks if check.ok) / total,
        'passed': all(check.ok for check in checks if check.must),
        'checks': [dataclasses.asdict(check) for check in checks],
        'cost': run.cost, 'turns': run.turns, 'seconds': round(run.seconds), 'calls': len(run.calls),
        'tokens': run.tokens, 'stopped': run.stopped, 'skills': run.skills, 'final': run.final,
    }


def fingerprint(args: argparse.Namespace) -> str:
    """Changes with the contents of the system prompt and of the user's skills, which no commit records."""
    skills = [Path(args.user_config).expanduser() / 'skills' / name for name in args.user_skill]
    files = [args.system_prompt] if args.system_prompt else []
    files += [file for file in sorted(boxes.HERE.rglob('*.py')) if file.is_file()]
    files += [file for skill in skills for file in sorted(skill.rglob('*')) if file.is_file()]
    return hashlib.sha256(b'\0'.join(file.as_posix().encode() + b'\0' + file.read_bytes() for file in files)).hexdigest()[:16]


def keep_apart(file: Path, config: dict) -> None:
    """Refuses to mix runs of different versions or settings under one name."""
    config = json.loads(json.dumps(config, default=str))
    if file.exists():
        old = json.loads(file.read_text(encoding='utf-8'))
        for key in ('commit', 'agent', 'model', 'effort', 'system_prompt', 'user_config', 'user_skill', 'texts'):
            if old.get(key) != config.get(key):
                raise SystemExit(f'{file.parent.name} holds runs with {key} {old.get(key)}, not {config[key]}. Use another --name.')
    # Two harnesses may add runs to one name at the same time.
    part = file.with_name(f'{file.name}.{os.getpid()}')
    part.write_text(json.dumps(config), encoding='utf-8')
    os.replace(part, file)


def regrade(out: Path, args: argparse.Namespace) -> list[dict]:
    """Grades finished runs again after a grader changed. The boxes are left as the agent left them."""
    def work(job: tuple[Case, Path]) -> dict:
        case, folder = job
        old = json.loads((folder / 'result.json').read_text(encoding='utf-8'))
        if old.get('error'):
            return old
        run = sessions.read(folder / 'log' / 'transcript.jsonl')
        run.seconds, run.stopped = old.get('seconds', 0), old.get('stopped') or run.stopped
        new = {**old, **grade(case, boxes.open_box(folder), run)}
        new.pop('error', None)
        (folder / 'result.json').write_text(json.dumps(new, indent=1), encoding='utf-8')
        return new

    jobs = [(case, file.parent) for case in load_cases(args.case, args.split)
            for file in sorted(out.glob(f'{case.id}-[0-9]*/result.json'))]
    with ThreadPoolExecutor(args.jobs) as pool:
        return list(pool.map(work, jobs))


def summary(results: list[dict]) -> str:
    lines = [f'{"case":<26}{"split":<9}{"passed":<9}{"score":<8}{"cost":<8}{"min":<6}failed checks']
    groups: dict[str, list[dict]] = {}
    for result in results:
        groups.setdefault(result['case'], []).append(result)
    for name, runs in sorted(groups.items(), key=lambda item: (item[1][0]['split'] != 'tune', item[0])):
        good = [run for run in runs if run['score'] is not None]
        if not good:
            lines.append(f'{name:<26}{runs[0]["split"]:<9}harness error')
            continue
        failed: dict[str, int] = {}
        for run in good:
            for check in run['checks']:
                if not check['ok']:
                    failed[check['name']] = failed.get(check['name'], 0) + 1
        lines.append(
            f'{name:<26}{runs[0]["split"]:<9}{sum(run["passed"] for run in good)}/{len(good):<7}'
            f'{mean([run["score"] for run in good]):<8.0%}${mean([run.get("cost", 0) for run in good]):<7.2f}'
            f'{mean([run.get("seconds", 0) for run in good]) / 60:<6.1f}'
            + ', '.join(f'{check} ({count})' for check, count in failed.items()))
    for split in ('tune', 'holdout'):
        per_case = [[run for run in runs if run['score'] is not None] for runs in groups.values() if runs[0]['split'] == split]
        per_case = [runs for runs in per_case if runs]
        if per_case:
            passed = mean([mean([float(run['passed']) for run in runs]) for runs in per_case])
            score = mean([mean([run['score'] for run in runs]) for runs in per_case])
            lines.append(f'{split.upper():<35}{passed:<9.0%}{score:<8.0%}')
    return '\n'.join(lines)


def mean(values: list[float]) -> float:
    return sum(values) / len(values) if values else 0.0


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('case', nargs='*', help='case ids; default: all of the split')
    parser.add_argument('--ref', default='.', help="what to test: a git ref, or '.' for this working tree")
    parser.add_argument('--split', choices=('tune', 'holdout', 'all'), default='tune')
    parser.add_argument('-n', '--reps', type=int, default=1)
    parser.add_argument('-j', '--jobs', type=int, default=3)
    parser.add_argument('--heavy', type=int, default=2, help='how many tests or builds run at once, over all runs')
    parser.add_argument('--agent', choices=('claude', 'codex'), default='claude')
    parser.add_argument('--model', help='Claude defaults to opus. Codex uses the CLI default.')
    parser.add_argument('--effort', default='high')
    parser.add_argument('--system-prompt', type=Path, help='file appended to the system prompt')
    parser.add_argument('--user-config', default='~/.claude', help='where --user-skill copies skills from')
    parser.add_argument('--user-skill', action='append', default=[], help='user-level skill to include, e.g. doit')
    parser.add_argument('--name', help='folder name for this run; runs that finished under this name are kept')
    parser.add_argument('--setup-only', action='store_true', help='build the sandboxes and stop')
    parser.add_argument('--regrade', metavar='NAME', help='grade the runs with this name again')
    parser.add_argument('--report', metavar='NAME', nargs='+', help='print the table for finished runs')
    args = parser.parse_args()
    if min(args.reps, args.jobs, args.heavy) < 1:
        parser.error('repetitions, jobs and heavy job limit must all be positive')
    args.model = args.model or ('opus' if args.agent == 'claude' else '')
    if args.agent == 'codex' and (args.system_prompt or args.user_skill):
        parser.error('--system-prompt and --user-skill are Claude-only options')
    for name in (args.name, args.regrade, *(args.report or []), *args.user_skill):
        if name is not None and (not name or name in ('.', '..') or Path(name).name != name):
            parser.error('run and skill names must be single directory names')
    sys.stdout.reconfigure(encoding='utf-8')
    slots.COUNT = args.heavy
    root = boxes.default_root().resolve()
    if args.report:
        for out in (root / 'r' / name for name in args.report):
            print(f'\n{out.name}')
            print(summary([json.loads(file.read_text(encoding='utf-8')) for file in sorted(out.glob('*/result.json'))]))
        return
    if args.regrade:
        print(summary(regrade(root / 'r' / args.regrade, args)))
        return
    seed = boxes.seed_origin(root, args.ref)
    out = root / 'r' / (args.name or time.strftime('%m%d-%H%M%S'))
    out.mkdir(parents=True, exist_ok=True)
    with slots.only_one(out / 'config.lock'):
        keep_apart(out / 'run.json', {**vars(args), 'commit': (seed.parent / 'ready').read_text(), 'texts': fingerprint(args)})
    cases = load_cases(args.case, args.split, args.user_skill, args.agent)
    if boxes.WINDOWS or not shutil.which('zsh'):
        unavailable = [case.id for case in cases if case.id.startswith('zsh-')]
        if unavailable and args.case:
            raise SystemExit('These cases require POSIX zsh: ' + ', '.join(unavailable))
        if unavailable:
            print('Skipping unsupported zsh cases: ' + ', '.join(unavailable))
            cases = [case for case in cases if case.id not in unavailable]
    # Repetitions are spread out, so that a slow spell on the machine doesn't fall on one case.
    jobs = [(case, rep) for rep in range(1, args.reps + 1) for case in cases]
    print(f'{len(jobs)} runs in {out}', flush=True)

    def work(job: tuple[Case, int]) -> dict:
        # Another harness may be busy with the same run. Then this one takes over its result.
        with slots.only_one(out / f'{job[0].id}-{job[1]}.lock'):
            result = run_one(*job, seed, out, args)
        mark = {True: 'pass', False: 'FAIL', None: 'ERROR'}[result['passed']]
        failed = [check['name'] for check in result['checks'] if not check['ok']]
        print(f'{mark:<6}{result["case"]}-{result["rep"]}  {"; ".join(failed)}', flush=True)
        return result

    with ThreadPoolExecutor(args.jobs) as pool:
        results = list(pool.map(work, jobs))
    print(summary(results))
    for result in results:
        if result.get('error'):
            print(f'\n{result["case"]}-{result["rep"]}\n{result["error"]}')


if __name__ == '__main__':
    main()
