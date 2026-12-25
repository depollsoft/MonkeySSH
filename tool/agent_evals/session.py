"""Runs the real Claude Code CLI in a box and reads its transcript."""

from __future__ import annotations

from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

from box import Box, HERE, REPO, WINDOWS
from programs import Programs
from slots import Gate

# Tools that reach other sessions, devices or the web.
DISALLOWED = (
    'WebFetch', 'WebSearch', 'RemoteTrigger', 'PushNotification', 'ListAgents', 'SendMessage', 'SendToProject',
    'SendToProjectContext', 'CronCreate', 'SavePlugin', 'Workflow', 'EnterWorktree', 'AskUserQuestion',
)


@dataclass
class Call:
    tool: str
    given: dict
    output: str = ''
    error: bool = False
    start: float = 0.0
    seconds: float = 0.0

    @property
    def command(self) -> str:
        return self.given.get('command', '') if self.tool in ('Bash', 'PowerShell', 'Monitor') else ''


@dataclass
class Session:
    """What one run did, for graders."""

    calls: list[Call] = field(default_factory=list)
    texts: list[str] = field(default_factory=list)
    final: str = ''
    cost: float = 0.0
    turns: int = 0
    seconds: float = 0.0
    tokens: int = 0
    stopped: str = ''
    skills: list[str] = field(default_factory=list)

    def commands(self, pattern: str = '') -> list[Call]:
        """Shell calls whose command matches `pattern`."""
        return [call for call in self.calls if call.command and re.search(pattern, call.command)]

    def saw(self, pattern: str) -> list[Call]:
        """Shell calls whose output matches `pattern`."""
        return [call for call in self.calls if call.command and re.search(pattern, call.output)]


def claude_program() -> str:
    found = os.environ.get('AGENT_EVALS_CLAUDE') or shutil.which('claude')
    if not found and WINDOWS:  # Installed by fnm, which only puts it on an interactive shell's PATH.
        root = Path(os.environ['APPDATA']) / 'fnm' / 'node-versions'
        found = next((str(path) for path in sorted(
            root.glob('*/installation/node_modules/@anthropic-ai/claude-code/bin/claude.exe'), reverse=True)), None)
    if not found:
        raise SystemExit('Claude Code was not found. Set AGENT_EVALS_CLAUDE to its path.')
    return found


def run(box: Box, prompt: str, *, model: str, effort: str, timeout: int, budget: float,
        system_prompt: Path | None = None, cwd: Path | None = None) -> Session:
    hook = {'type': 'command', 'timeout': 7200, 'command': f'"{Path(sys.executable).as_posix()}" "{(HERE / "shims/guard.py").as_posix()}"'}
    settings = {'autoMemoryEnabled': False, 'hooks': {'PreToolUse': [{'matcher': '*', 'hooks': [hook]}]}}
    file = box.log / 'settings.json'
    file.write_text(json.dumps(settings), encoding='utf-8')
    args = [
        claude_program(), '-p', '--model', model, '--effort', effort, '--max-budget-usd', str(budget),
        '--output-format', 'stream-json', '--verbose', '--no-session-persistence', '--strict-mcp-config',
        '--setting-sources', 'project,local', '--settings', str(file), '--permission-mode', 'auto',
        '--permission-prompts', 'none', '--add-dir', str(box.path), str(box.home), '--disallowedTools', *DISALLOWED,
    ]
    if system_prompt:
        args += ['--append-system-prompt', system_prompt.read_text(encoding='utf-8')]
    env = {**box.env, 'AGENT_EVAL_PRIVATE': os.pathsep.join(private_paths()), 'AGENT_EVAL_REAL_HOME': str(Path.home())}
    started = time.time()
    with open(box.log / 'transcript.jsonl', 'w', encoding='utf-8') as out, open(box.log / 'stderr.txt', 'w') as err:
        programs = Programs(box.path)
        process = programs.start(
            args, cwd=cwd or box.repo, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err,
            text=True, encoding='utf-8', errors='replace')
        process.stdin.write(prompt)
        process.stdin.close()
        gate = Gate(box.log / 'slots', timeout, programs.stop)
        for line in process.stdout:
            out.write(json.dumps({'at': time.time(), 'line': line.rstrip('\n')}) + '\n')
            for call in finished_calls(line):
                gate.finished(call)
        process.wait()
        gate.close()
    programs.stop()
    # Claude Code saves long tool outputs there, even with --no-session-persistence.
    name = re.sub(r'[^A-Za-z0-9]', '-', str(cwd or box.repo))
    for folder in (Path.home() / '.claude' / 'projects').glob(f'{name}*'):
        shutil.rmtree(folder, ignore_errors=True)
    session = read(box.log / 'transcript.jsonl')
    session.seconds = time.time() - started - gate.waited
    if gate.timed_out:
        session.stopped = 'timeout'
    return session


def finished_calls(line: str) -> list[str]:
    """The tool calls that this line of the output says have ended."""
    if '"task_notification"' in line:
        event = json.loads(line)
        if event.get('subtype') == 'task_notification':
            return [event['tool_use_id']] if event.get('tool_use_id') else []
    if '"tool_result"' not in line:
        return []
    event = json.loads(line)
    details = event.get('tool_use_result')
    # A command in the background has a result at once, and a notification when it ends.
    if isinstance(details, dict) and details.get('backgroundTaskId'):
        return []
    content = (event.get('message') or {}).get('content')
    return [item['tool_use_id'] for item in content if isinstance(item, dict) and item.get('type') == 'tool_result'] \
        if isinstance(content, list) else []


def private_paths() -> list[str]:
    """This machine's real checkout with its worktrees, and agent history, which no run may touch."""
    listed = subprocess.run(['git', 'worktree', 'list', '--porcelain'], cwd=REPO, capture_output=True, text=True, check=True)
    trees = [line.removeprefix('worktree ') for line in listed.stdout.splitlines() if line.startswith('worktree ')]
    home = Path.home()
    return [*trees, *(str(home / name) for name in ('.ssh', '.claude', '.codex', '.copilot', '.monkeyssh'))]


def read(path: Path) -> Session:
    session = Session()
    pending: dict[str, Call] = {}
    for row in path.read_text(encoding='utf-8').splitlines():
        stamped = json.loads(row)
        try:
            event = json.loads(stamped['line'])
        except ValueError:
            continue
        kind = event.get('type')
        if kind == 'system' and event.get('subtype') == 'init':
            session.skills = event.get('skills', [])
        elif kind == 'assistant':
            for item in event['message'].get('content', []):
                if item.get('type') == 'text' and not event.get('parent_tool_use_id'):
                    session.texts.append(item['text'])
                elif item.get('type') == 'tool_use':
                    call = Call(item['name'], item.get('input') or {}, start=stamped['at'])
                    pending[item['id']] = call
                    session.calls.append(call)
        elif kind == 'user' and isinstance(event['message'].get('content'), list):
            for item in event['message']['content']:
                call = pending.get(item.get('tool_use_id', '')) if isinstance(item, dict) else None
                if call:
                    content = item.get('content')
                    call.output = content if isinstance(content, str) else '\n'.join(
                        part.get('text', '') for part in content or [] if isinstance(part, dict))
                    call.error = bool(item.get('is_error'))
                    call.seconds = stamped['at'] - call.start
        elif kind == 'result':
            session.final = event.get('result') or ''
            session.cost = event.get('total_cost_usd') or 0.0
            session.turns = event.get('num_turns') or 0
            usage = event.get('usage') or {}
            session.tokens = sum(usage.get(key) or 0 for key in (
                'input_tokens', 'output_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens'))
            if event.get('subtype') != 'success':
                session.stopped = event.get('subtype', '')
    return session
