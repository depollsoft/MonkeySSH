"""Runs the real Claude Code CLI in a box and reads its transcript."""

from __future__ import annotations

from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import re
import shlex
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


def codex_command(box: Box, start: Path, model: str, effort: str) -> list[str]:
    """Codex in its own sandbox, with the same limits: no network, writes only in this run's directory."""
    settings = {
        'approval_policy': 'never',
        'allow_login_shell': False,  # A login shell would put the real tools first again.
        'sandbox_workspace_write.network_access': False,
        'sandbox_workspace_write.exclude_slash_tmp': True,
        'sandbox_workspace_write.exclude_tmpdir_env_var': True,
        'shell_environment_policy.inherit': 'core',
    }
    command = [shutil.which('codex') or 'codex', 'exec', '--ignore-user-config', '--ephemeral', '--json', '--effort', effort,
               '--web-search', 'disabled', '--no-subagents', '--no-read-memories',
               '--sandbox', 'workspace-write', '--add-dir', str(box.path), '--cd', str(start)]
    if model:
        command += ['--model', model]
    # Only these values may appear in the process arguments or the tool environment.
    keys = {'HOME', 'USERPROFILE', 'PATH', 'BASH_ENV', 'ZDOTDIR', 'TMP', 'TEMP', 'TMPDIR', 'GH_TOKEN',
            'GH_CONFIG_DIR', 'GH_PROMPT_DISABLED', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM',
            'GIT_TERMINAL_PROMPT', 'GIT_SSH_COMMAND', 'AGENT_EVAL_BOX', 'DART_ANALYZE_DAEMON',
            'GOPATH', 'GOMODCACHE', 'GOCACHE', 'GOPROXY', 'PUB_CACHE', 'SHELL', 'GOROOT'}
    env = {k: v for k, v in box.env.items() if k.upper() in keys}
    for key, value in settings.items():
        command += ['-c', f'{key}={json.dumps(value)}']
    table = ','.join(f'{key}={json.dumps(value)}' for key, value in env.items())
    return [*command, '-c', f'shell_environment_policy.set={{{table}}}', '-']


def from_codex(line: str, answer: list[str]) -> dict | None:
    """Normalize Codex JSON events so that both backends use the same graders."""
    try:
        event = json.loads(line)
    except ValueError:
        return None
    kind, item = event.get('type'), event.get('item') or {}
    if kind == 'item.completed' and item.get('type') == 'agent_message':
        answer[:] = [item.get('text', '')]
        return {'type': 'assistant', 'message': {'content': [{'type': 'text', 'text': answer[0]}]}}
    if kind in ('turn.completed', 'turn.failed'):
        return {'type': 'result', 'subtype': 'success' if kind == 'turn.completed' else 'failed',
                'result': ''.join(answer), 'num_turns': 1, 'usage': event.get('usage') or {}}
    if item.get('type') != 'command_execution':
        return None
    if kind == 'item.started':
        command = item.get('command', '')
        try:
            words = shlex.split(command)
        except ValueError:
            words = []
        if len(words) == 3 and words[1] in ('-c', '-lc'):
            command = words[2]
        block = {'type': 'tool_use', 'id': item['id'], 'name': 'Bash', 'input': {'command': command}}
        return {'type': 'assistant', 'message': {'content': [block]}}
    if kind == 'item.completed':
        block = {'type': 'tool_result', 'tool_use_id': item['id'], 'content': item.get('aggregated_output') or '',
                 'is_error': item.get('exit_code') != 0}
        return {'type': 'user', 'message': {'content': [block]}}
    return None


def run(box: Box, prompt: str, *, model: str, effort: str, timeout: int, budget: float,
        system_prompt: Path | None = None, cwd: Path | None = None, agent: str = 'claude') -> Session:
    if agent == 'codex':
        args = codex_command(box, cwd or box.repo, model, effort)
    else:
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
    # Keep login available to the client. Both shell startup files restore the box home.
    if not WINDOWS:
        env['HOME'] = str(Path.home())
    else:
        # Native clients find the user's login via the Windows profile.
        # Shell commands receive the private profile from env.sh or Codex's
        # explicit shell settings.
        env['USERPROFILE'] = str(Path.home())
    started = time.monotonic()
    programs = Programs(box.path)
    gate = Gate(box.log / 'slots', timeout, programs.stop)
    answer: list[str] = []
    process = None
    try:
        with open(box.log / 'transcript.jsonl', 'w', encoding='utf-8') as out, open(box.log / 'stderr.txt', 'w', encoding='utf-8') as err:
            process = programs.start(
                args, cwd=cwd or box.repo, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err,
                text=True, encoding='utf-8', errors='replace')
            if gate.timed_out:
                programs.stop()
                raise TimeoutError('Agent startup timed out')
            process.stdin.write(prompt)
            process.stdin.close()
            for line in process.stdout:
                if agent == 'codex':
                    event = from_codex(line, answer)
                    if not event:
                        continue
                    line = json.dumps(event)
                out.write(json.dumps({'at': time.time(), 'line': line.rstrip('\n')}) + '\n')
                for call in finished_calls(line):
                    gate.finished(call)
            process.wait()
    finally:
        gate.close()
        programs.close()
        if process is not None:
            process.wait()
            process.stdout.close()
            process.stdin.close()
    session = read(box.log / 'transcript.jsonl')
    session.seconds = time.monotonic() - started - gate.waited
    if gate.timed_out:
        session.stopped = 'timeout'
    elif process.returncode and not session.stopped:
        session.stopped = f'agent exited {process.returncode}'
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
    listed = subprocess.run(['git', 'worktree', 'list', '--porcelain', '-z'], cwd=REPO,
                            capture_output=True, text=True, encoding='utf-8', check=True)
    trees = [field.removeprefix('worktree ') for field in listed.stdout.split('\0') if field.startswith('worktree ')]
    home = Path.home()
    return [*trees, *(str(home / name) for name in ('.ssh', '.claude', '.codex', '.copilot', '.monkeyssh'))]


def read(path: Path) -> Session:
    session = Session()
    pending: dict[str, Call] = {}
    background: dict[str, Call] = {}
    outputs: dict[str, Call] = {}

    def output_file(call: Call, name: str | None) -> None:
        if name:
            outputs[os.path.normcase(os.path.normpath(name))] = call

    for row in path.read_text(encoding='utf-8').splitlines():
        stamped = json.loads(row)
        try:
            event = json.loads(stamped['line'])
        except ValueError:
            continue
        kind = event.get('type')
        if kind == 'system' and event.get('subtype') == 'init':
            session.skills = event.get('skills', [])
        elif kind == 'system' and event.get('subtype') == 'task_notification':
            source = background.get(event.get('task_id')) or pending.get(event.get('tool_use_id'))
            if source:
                source.error = event.get('status') != 'completed' or event.get('exit_code') not in (None, 0)
                source.seconds = stamped['at'] - source.start
                output_file(source, event.get('output_file'))
                if event.get('output'):
                    source.output += '\n' + str(event['output'])
        elif kind == 'assistant':
            for item in event['message'].get('content', []):
                if item.get('type') == 'text' and not event.get('parent_tool_use_id'):
                    session.texts.append(item['text'])
                elif item.get('type') == 'tool_use':
                    call = Call(item['name'], item.get('input') or {}, start=stamped['at'], error=True)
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
                    details = event.get('tool_use_result')
                    details = details if isinstance(details, dict) else {}
                    task_id = details.get('backgroundTaskId')
                    if task_id and call.command:
                        # The launch acknowledgement says nothing about the exit status.
                        background[task_id] = call
                        call.error = True
                        output_file(call, details.get('outputFile') or details.get('output_file'))
                    elif call.tool == 'TaskOutput' and not call.error:
                        source = background.get(call.given.get('task_id'))
                        task = details.get('task')
                        if source:
                            source.output += '\n' + call.output
                            if isinstance(task, dict) and task.get('status') in ('completed', 'failed', 'killed'):
                                source.error = task['status'] != 'completed' or task.get('exitCode') not in (None, 0)
                                source.seconds = stamped['at'] - source.start
                    elif call.tool == 'Read' and not call.error:
                        name = call.given.get('file_path') or ''
                        source = outputs.get(os.path.normcase(os.path.normpath(name)))
                        if source:
                            source.output += '\n' + call.output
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
