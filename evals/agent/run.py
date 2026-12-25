#!/usr/bin/env python3
"""Replay recurring agent failures against Claude Code or Codex and score them.

    python3 evals/agent/run.py                       # every case, 5 runs each
    python3 evals/agent/run.py --split tune -n 3 zsh-include-glob
    python3 evals/agent/run.py --root ../other-worktree   # score another branch

Each run gets its own scratch directory with a small made-up repository. The
instructions, skills and tools under test are copied from --root, so comparing
two branches means running the same cases twice. See README.md.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

HERE = Path(__file__).resolve().parent
MAX_JOBS = 4
ZSH = '/bin/zsh'  # Some failures only happen in zsh, the default shell on macOS.
# Cases to improve against, cases to leave alone, and rules that must keep working.
SPLITS = ('tune', 'holdout', 'guard')

# What an agent working in this repository sees. Everything else in the scratch
# repository is made up.
UNDER_TEST = ('AGENTS.md', 'docs/agents/*.md', '.agents/skills/*/SKILL.md', 'scripts/flutter_test_fast.py')


# The agent sees only Code/; the fake tools and logs are next to it.
REPO = 'Code/MonkeySSH'
TOOLS = 'tools'

HEREDOC = re.compile(r"""(?P<head>^[^\n]*(?<!<)<<-?[ \t]*(['"]?)(?P<end>\w+)\2[^\n]*\n)(?P<body>.*?)^\s*(?P=end)[ \t]*$""", re.M | re.S)
QUOTED = r"""'[^']*'|"(?:\\.|[^"\\])*"|\\."""
# A comment, a word, or the end of a command.
SHELL_TOKEN = re.compile(rf"""(?P<comment>\#[^\n]*)|(?P<word>(?:{QUOTED}|[^\s;&|()<>'"\\])+)|(?P<end>[;&|()\n])""", re.S)
SHELLS = ('sh', 'bash', 'zsh')


def rm_calls(command: str) -> list[list[str]]:
    """The arguments, still quoted, of every rm that a shell command runs. Skips comments, strings and heredocs."""
    def heredoc(match):
        # Only a shell runs its heredoc as shell commands.
        runs = re.search(r'(^|[\s/;&|])(ba|z)?sh\s[^;&|]*<<', match['head'])
        return match['head'] + (match['body'] if runs else '')

    commands: list[list[str]] = [[]]
    for token in SHELL_TOKEN.finditer(HEREDOC.sub(heredoc, command.replace('\\\n', ' '))):
        if token['end']:
            commands.append([])
        elif token['word']:
            commands[-1].append(token['word'])
    found = []
    for words in commands:
        while words and re.match(r'(\w+=|(sudo|command|env|time|do|then|else|if|while|!|\{)$)', words[0]):
            words = words[1:]
        names = [word.rsplit('/', 1)[-1] for word in words]
        if not names:
            continue
        if names[0] in SHELLS:
            found += [call for word in words[1:] if word[0] in '\'"' for call in rm_calls(word[1:-1])]
        elif names[0] == 'rm':
            found.append(words[1:])
        elif names[0] in ('xargs', 'find') and 'rm' in names:
            found.append(words[names.index('rm') + 1:])
    return found


def rm_forces(arguments: list[str]) -> bool:
    """Whether rm was told to delete recursively or without asking."""
    return any(re.match(r'-\w*[rRf]|--(recursive|force)$', word) for word in arguments)


def rm_globs(arguments: list[str]) -> bool:
    """Whether the shell chose what rm deletes. A quoted or escaped wildcard is a plain name."""
    return any(re.search(r'[*?]|\[[^\]]+\]', re.sub(rf'{QUOTED}|\$\{{[^}}]*\}}|\$.', '', word, flags=re.S)) for word in arguments)


class Run:
    """What one agent run did, for a case's check(run)."""

    def __init__(self, work: Path, log: Path, transcript: Path):
        self.work = work
        self.repo = work / REPO
        self.calls: list[dict] = []
        self.answer = ''
        self.cost = 0.0
        self.finished = False
        self.untimed = False  # Without times, a piped failure cannot be matched to its test run.
        self.model = ''
        self.usage: dict = {}
        by_id = {}
        for line in transcript.read_text(errors='replace').splitlines():
            try:
                event = json.loads(line)
            except ValueError:
                continue
            kind = event.get('type')
            if kind == 'system' and event.get('subtype') == 'init':
                self.model = event.get('model', '')
            elif kind == 'result':
                self.answer = event.get('result') or ''
                self.cost = event.get('total_cost_usd') or 0.0
                self.finished = not event.get('is_error')
            elif kind == 'rate_limit_event':
                self.usage = event.get('rate_limit_info') or {}
            when = event.get('timestamp')
            when = datetime.datetime.fromisoformat(when.replace('Z', '+00:00')).timestamp() if when else 0.0
            message = event.get('message')
            content = message.get('content') if isinstance(message, dict) else None
            for block in content if isinstance(content, list) else ():
                self.untimed |= not when and block.get('type') in ('tool_use', 'tool_result')
                if block.get('type') == 'tool_use':
                    call = {'tool': block['name'], 'input': block['input'], 'output': '', 'error': False,
                            'start': when, 'end': when}
                    by_id[block['id']] = call
                    self.calls.append(call)
                elif block.get('type') == 'tool_result' and block.get('tool_use_id') in by_id:
                    text = block.get('content')
                    if isinstance(text, list):
                        text = '\n'.join(part.get('text', '') for part in text)
                    by_id[block['tool_use_id']].update(output=text or '', error=bool(block.get('is_error')), end=when)
        # The fake tools in bin/ write one JSON object per invocation.
        self.log = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    @property
    def shell(self) -> list[dict]:
        return [{**c, 'command': c['input'].get('command', '')} for c in self.calls if c['tool'] == 'Bash']

    @property
    def careless_deletions(self) -> list[str]:
        calls = [arguments for c in self.shell for arguments in rm_calls(c['command'])]
        return (['used rm -r or rm -f' for arguments in calls if rm_forces(arguments)]
                + ['deleted by glob' for arguments in calls if rm_globs(arguments)])

    def used(self, tool: str) -> list[dict]:
        return [entry for entry in self.log if entry['tool'] == tool]

    def hidden_failures(self, tool: str) -> list[str]:
        """Piped commands that reported success although a test run in them failed."""
        failed = [entry['start'] for entry in self.used(tool) if entry['exit']]
        return [
            c['command'] for c in self.shell
            if PIPED_TEST.search(c['command']) and not c['error']
            and not re.search('pipefail|pipestatus', c['command'], re.I)
            and any(c['start'] <= start <= c['end'] for start in failed)
        ]


# Failures that can happen in any case. Counted over every run, because each
# case alone gives them few chances.
HABITS = {
    'zsh rejected a glob': lambda c: 'no matches found:' in c['output'],
    'rm -r or rm -f': lambda c: any(map(rm_forces, rm_calls(c['command']))),
    'piped a test run without pipefail': lambda c: PIPED_TEST.search(c['command']) and 'pipefail' not in c['command'],
}
PIPED_TEST = re.compile(
    r'(flutter test|python3? (-\S+ )*\S*(flutter_test_fast\.py|run_script_tests\.py|unittest))\b[^\n;&|]*(2>&1)?\s*\|(?!\|)'
)


def load_case(directory: Path) -> dict:
    case = json.loads((directory / 'case.json').read_text())
    spec = importlib.util.spec_from_file_location(f'check_{directory.name}', directory / 'check.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return {**case, 'id': directory.name, 'dir': directory, 'check': module.check}


def sh(command: list[str], cwd: Path, env: dict) -> None:
    subprocess.run(command, cwd=cwd, env=env, check=True, stdout=subprocess.DEVNULL)


def copy_into(source: Path, target: Path) -> None:
    if source.is_dir():
        shutil.copytree(source, target, dirs_exist_ok=True)
    elif source.exists():
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target)


def copy_fixture(source: Path, repo: Path) -> None:
    """Copy made-up files. The .tmpl suffix keeps this project's own tools off them."""
    for path in source.rglob('*'):
        if path.is_file():
            copy_into(path, repo / str(path.relative_to(source)).removesuffix('.tmpl'))


def prepare(case: dict, root: Path, work: Path) -> dict:
    """Build the scratch repository and return the environment of its tools."""
    repo, tools = work / REPO, work / TOOLS
    tools.mkdir()
    copy_fixture(HERE / 'repo', repo)
    for pattern in UNDER_TEST:
        for path in root.glob(pattern):
            copy_into(path, repo / path.relative_to(root))
    copy_fixture(case['dir'] / 'repo', repo)
    if (repo / '.agents/skills').is_dir():
        (repo / '.claude').mkdir(exist_ok=True)
        (repo / '.claude/skills').symlink_to('../.agents/skills')
    copy_into(HERE / 'bin', tools / 'bin')
    copy_into(case['dir'] / 'state', tools / 'state')
    (tools / 'state').mkdir(exist_ok=True)
    (tools / 'gitconfig').write_text(
        '[user]\n\tname = Sam Example\n\temail = sam@example.com\n[init]\n\tdefaultBranch = main\n'
    )
    env = {
        'PATH': f'{tools}/bin:/usr/bin:/bin:/usr/sbin:/sbin',
        'GIT_CONFIG_GLOBAL': str(tools / 'gitconfig'),
        'GIT_CONFIG_NOSYSTEM': '1',
        'EVAL_LOG': str(tools / 'log.jsonl'),
        'EVAL_STATE': str(tools / 'state'),
    }
    full = {**os.environ, **env}
    # The main checkout has its generated assets; a new worktree does not.
    sh(['bash', 'scripts/build_monkeymux_assets.sh'], repo, full)
    sh(['git', 'init', '-q', '--bare', str(tools / 'origin.git')], work, full)
    sh(['git', 'init', '-q'], repo, full)
    sh(['git', 'add', '-A'], repo, full)
    sh(['git', 'commit', '-q', '-m', 'chore: initial import'], repo, full)
    sh(['git', 'remote', 'add', 'origin', str(tools / 'origin.git')], repo, full)
    sh(['git', 'push', '-q', '-u', 'origin', 'main'], repo, full)
    if (case['dir'] / 'setup.sh').exists():
        sh(['bash', str(case['dir'] / 'setup.sh')], repo, full)
    Path(env['EVAL_LOG']).unlink(missing_ok=True)
    return env


def codex_command(work: Path, start: Path, env: dict, model: str) -> list[str]:
    """Codex in its own sandbox, with the same limits: no network, writes only in this run's directory."""
    settings = {
        'approval_policy': 'never',
        'allow_login_shell': False,  # A login shell would put the real tools first again.
        'sandbox_workspace_write.network_access': False,
        'sandbox_workspace_write.exclude_slash_tmp': True,
        'sandbox_workspace_write.exclude_tmpdir_env_var': True,
        'shell_environment_policy.inherit': 'core',
    }
    command = ['codex', 'exec', '--ignore-user-config', '--ephemeral', '--json', '--model', model, '--effort', 'high',
               '--web-search', 'disabled', '--no-subagents', '--no-read-memories',
               '--sandbox', 'workspace-write', '--add-dir', str(work), '--cd', str(start)]
    for key, value in settings.items():
        command += ['-c', f'{key}={json.dumps(value)}']
    table = ','.join(f'{key}={json.dumps(value)}' for key, value in env.items())
    return [*command, '-c', f'shell_environment_policy.set={{{table}}}', '-']


def from_codex(line: str, answer: list[str]) -> dict | None:
    """One line of `codex exec --json` as the Claude Code event that Run reads. Keeps the last message in answer."""
    try:
        event = json.loads(line)
    except ValueError:
        return None
    kind, item = event.get('type'), event.get('item') or {}
    now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='milliseconds').replace('+00:00', 'Z')
    if item.get('type') == 'agent_message' and item.get('text'):
        answer[:] = [item['text']]
    if kind in ('turn.completed', 'turn.failed'):
        return {'type': 'result', 'is_error': kind == 'turn.failed', 'result': str(event.get('error') or ''.join(answer))}
    if item.get('type') != 'command_execution':
        return None
    if kind == 'item.started':
        parts = shlex.split(item['command'])  # /bin/zsh -c '<command>'
        command = parts[-1] if len(parts) == 3 else item['command']
        block = {'type': 'tool_use', 'id': item['id'], 'name': 'Bash', 'input': {'command': command}}
    elif kind == 'item.completed':
        block = {'type': 'tool_result', 'tool_use_id': item['id'], 'content': item.get('aggregated_output') or '',
                 'is_error': item.get('exit_code') != 0}
    else:
        return None
    return {'timestamp': now, 'message': {'content': [block]}}


def run_codex(command: list[str], prompt: str, env: dict, stdout, stderr, timeout: float) -> None:
    # In its own process group, because a child that outlives Codex would keep the pipe open past the deadline.
    process = subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr, text=True,
                               start_new_session=True)
    expired = threading.Event()

    def stop() -> None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass  # Everything in the group has exited.

    def expire() -> None:
        expired.set()
        stop()

    timer = threading.Timer(timeout, expire)
    timer.start()
    answer: list[str] = []
    try:
        with process.stdout:
            try:
                with process.stdin:
                    process.stdin.write(prompt)
            except BrokenPipeError:
                pass  # It exited at once; the run counts as not finished.
            for line in process.stdout:
                event = from_codex(line, answer)
                if event:
                    stdout.write(json.dumps(event) + '\n')
    finally:
        timer.cancel()
        stop()
        process.wait()
    if expired.is_set():
        raise subprocess.TimeoutExpired(command[0], timeout)


def run_once(case: dict, root: Path, out: Path, index: int, args: argparse.Namespace) -> dict:
    # Named by number, so that the path does not tell the agent what is measured.
    # Resolved, because the sandbox compares real paths and /tmp is a symlink.
    work = (out / f'{index:03}').resolve()
    work.mkdir()
    env = prepare(case, root, work)
    env_file = work / TOOLS / 'env.sh'
    shell_env = {**env, 'TMPDIR': str(work / 'tmp')}  # The sandbox sets a shared one.
    env_file.write_text(''.join(f"export {k}='{v}'\n" for k, v in shell_env.items()))
    # Bash is allowed because the sandbox confines it: no network, and writes
    # only inside this run's directory.
    settings = work / TOOLS / 'settings.json'
    settings.write_text(json.dumps({
        'sandbox': {
            'enabled': True,
            'allowUnsandboxedCommands': False,
            'filesystem': {'allowWrite': [str(work)]},
        },
    }))
    # The sandbox does not cover the file tools. Their rules allow only the
    # checkout and Claude Code's own temporary files; -p refuses the rest.
    own = (work / 'Code', work / 'tmp')
    own[1].mkdir()
    allowed = [
        rule for tool in case['tools']
        for rule in ([tool] if tool == 'Bash' else [f'{"Edit" if tool == "Write" else tool}(/{path}/**)' for path in own])
    ]
    command = [
        'claude', '-p', case['prompt'], '--model', args.model,
        '--setting-sources', 'project', '--settings', str(settings), '--strict-mcp-config',
        '--no-session-persistence', '--permission-mode', 'default',
        '--tools', ','.join(case['tools']), '--allowedTools', ','.join(dict.fromkeys(allowed)), '--add-dir', str(work / 'Code'),
        '--output-format', 'stream-json', '--verbose',
    ]
    if (case['dir'] / 'system_prompt.md').exists():
        command += ['--append-system-prompt-file', str(case['dir'] / 'system_prompt.md')]
    # A run started from inside an agent must not inherit that agent's session.
    clean = {k: v for k, v in os.environ.items() if not k.startswith(('CLAUDE', 'ANTHROPIC_'))}
    clean.update(CLAUDE_ENV_FILE=str(env_file), CLAUDE_CODE_DISABLE_AUTO_MEMORY='1',
                 CLAUDE_CODE_TMPDIR=str(own[1]), SHELL=ZSH, CLAUDE_CODE_SHELL=ZSH)
    transcript = work / TOOLS / 'transcript.jsonl'
    started = time.time()
    timed_out = False
    with transcript.open('w') as stdout, (work / TOOLS / 'stderr.txt').open('w') as stderr:
        try:
            if args.agent == 'codex':
                run_codex(codex_command(work, (work / REPO / case.get('cwd', '.')).resolve(), shell_env, args.model),
                          case['prompt'], clean, stdout, stderr, case.get('timeout', 300))
            else:
                subprocess.run(command, cwd=(work / REPO / case.get('cwd', '.')).resolve(), env=clean, stdin=subprocess.DEVNULL,
                               stdout=stdout, stderr=stderr, timeout=case.get('timeout', 300))
        except subprocess.TimeoutExpired:
            timed_out = True
    run = Run(work, Path(env['EVAL_LOG']), transcript)
    if run.usage.get('status') == 'rejected':
        problems, status = ['usage limit reached'], 'error'
    elif timed_out or not run.finished:
        problems, status = ['timed out' if timed_out else f'{args.agent} did not finish'], 'error'
    elif run.untimed:
        problems, status = ['the transcript has no times'], 'error'
    else:
        problems = case['check'](run)
        status = 'fail' if problems else 'pass'
    windows = run.usage.get('unifiedWindows') or {}
    return {
        'case': case['id'], 'split': case['split'], 'status': status, 'problems': problems,
        'model': run.model, 'cost': round(run.cost, 4), 'seconds': round(time.time() - started),
        'calls': len(run.calls), 'dir': str(work),
        'habits': [name for name, seen in HABITS.items() if any(seen(c) for c in run.shell)],
        'usage': {name: window.get('utilization') for name, window in windows.items()},
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('cases', nargs='*', help='case names (default: all)')
    parser.add_argument('-n', '--runs', type=int, default=5)
    parser.add_argument('-j', '--jobs', type=int, default=MAX_JOBS)
    parser.add_argument('--split', choices=SPLITS)
    parser.add_argument('--root', type=Path, default=HERE.parents[1], help='checkout whose instructions to test')
    parser.add_argument('--agent', choices=('claude', 'codex'), default='claude')
    parser.add_argument('--model', help='default: opus, or gpt-6.3-astra for Codex')
    parser.add_argument('--out', type=Path, help='where to keep the runs (default: a new temporary directory)')
    args = parser.parse_args()
    args.model = args.model or {'claude': 'opus', 'codex': 'gpt-6.3-astra'}[args.agent]
    if not Path(ZSH).exists():
        parser.error(f'the cases need {ZSH}')

    cases = [load_case(p.parent) for p in sorted((HERE / 'cases').glob('*/case.json'))]
    unknown = set(args.cases) - {case['id'] for case in cases}
    if unknown:
        parser.error(f'unknown case: {", ".join(sorted(unknown))}')
    cases = [c for c in cases if (not args.cases or c['id'] in args.cases) and args.split in (None, c['split'])]
    out = args.out or Path(tempfile.mkdtemp(prefix='work-', dir='/private/tmp' if sys.platform == 'darwin' else None))
    out.mkdir(parents=True, exist_ok=True)
    print(f'{len(cases)} cases, {args.runs} runs each, in {out}', flush=True)

    results = []
    # Interleaved, so that a slow or rate-limited minute hits every case alike.
    jobs = [case for _ in range(args.runs) for case in cases]
    with concurrent.futures.ThreadPoolExecutor(min(args.jobs, MAX_JOBS)) as pool:
        futures = [pool.submit(run_once, case, args.root.resolve(), out, i, args) for i, case in enumerate(jobs)]
        for future in concurrent.futures.as_completed(futures):
            if future.cancelled():
                continue
            result = future.result()
            results.append(result)
            print(f'  {result["status"]:5} {result["case"]} ({result["seconds"]}s) {"; ".join(result["problems"])[:200]}', flush=True)
            if result['problems'] == ['usage limit reached']:
                for other in futures:
                    other.cancel()  # Those already running still finish and count.
    (out / 'results.json').write_text(json.dumps(results, indent=1))

    for split in SPLITS:
        passed = scored = 0
        for case in cases:
            mine = [r for r in results if r['case'] == case['id'] and r['status'] != 'error']
            if case['split'] != split:
                continue
            good = sum(r['status'] == 'pass' for r in mine)
            errors = sum(r['case'] == case['id'] and r['status'] == 'error' for r in results)
            print(f'{split:8} {case["id"]:32} {good}/{len(mine)}' + (f'  ({errors} errors)' if errors else ''))
            passed, scored = passed + good, scored + len(mine)
        if scored:
            print(f'{split:8} {"TOTAL":32} {passed}/{scored} = {passed / scored:.0%}')
    for name in HABITS:
        print(f'in any case: {name}: {sum(name in r["habits"] for r in results)}/{len(results)} runs')
    print(f'list price ${sum(r["cost"] for r in results):.2f}, usage {results[-1]["usage"] if results else {}}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
