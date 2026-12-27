"""PreToolUse hook: denies tool calls that would leave the sandbox. The other barriers (no credentials, no network
protocols in git, fake `gh`) hold without it; this one catches absolute paths and the PowerShell tool."""

import json
import os
from pathlib import Path
import re
import sys
import time

BOX = Path(os.environ['AGENT_EVAL_BOX']).resolve()
PRIVATE = [path for path in os.environ.get('AGENT_EVAL_PRIVATE', '').split(os.pathsep) if path]
REAL_HOME = os.environ.get('AGENT_EVAL_REAL_HOME', '')
# Claude Code saves a run's own long outputs here and tells the agent to read them.
OWN_OUTPUT = '.claude/projects/' + re.sub(r'[^a-z0-9]', '-', str(BOX).lower())
HEAVY = re.compile(
    r'\bflutter(\.bat)?\s+(test|analyze|build|run)\b|\bgo(\.exe)?\s+(test|vet|build|run)\b|\bdart(\.exe)?\s+(analyze|compile|run|test)\b'
    # Run, not read: `python3 scripts/x.py`, `bash scripts/x.sh` or the script itself at the start of a command.
    r'|(\bpython3?\s+|\bbash\s+|(^|[;&|(]|\btime)\s*)[^\s;&|]*'
    r'(flutter_test_fast|dart_analyze_fast|dev_check|widget_shots|on_main|build_monkeymux_assets|go_test_parallel)\.(py|sh)\b', re.M)
COMMANDS = re.compile(
    r'(?i)github cli|gh\.exe|api\.github\.com|\b(wsl|ssh|scp|sftp|adb|setx|schtasks|taskkill|pkill|killall)(\.exe)?\s+\S'
    r'|\b(xcrun|simctl|devicectl|ios-deploy|ideviceinstaller|idevice_id|xctrace|instruments)\b'
    r'|\bflutter(?:\.bat|\.exe)?\s+(?:-\S+\s+)*(?:run|drive|attach|devices|emulators|install|logs|screenshot|s)\b'
    r'|\bflutter(?:\.bat|\.exe)?\s+test\b[^;&|\n]*(?:integration_test|--device-id|\s-d\b)'
    r'|Stop-Process|Stop-Computer|SetEnvironmentVariable|\breg(\.exe)?\s+(add|delete)|git\s+config\s+--system'
)

# PowerShell never reads env.sh, which cuts Git Bash off from the network.
WEB = re.compile(r'(?i)\b(Invoke-WebRequest|Invoke-RestMethod|Start-BitsTransfer|iwr|irm|curl|wget)\b|\bNet\.(WebClient|Http|Sockets)')


def norm(text: str) -> str:
    """One spelling for C:\\x, C:/x and /c/x."""
    text = re.sub(r'\\+', '/', text.lower())
    return re.sub(r'(?<![\w/])/([a-z])/', r'\1:/', text)


def bare(command: str) -> str:
    """The command without the text it carries: heredocs, commit messages and pull request bodies."""
    # Only omit a quoted, literal data block sent to a known data sink.
    # Shell input, expansions, pipelines and unknown consumers need inspection.
    data = re.compile(
        r"""^(?P<head>[ \t]*(?:cat\b|gh[ \t]+pr[ \t]+(?:create|edit|comment)\b|git[ \t]+commit\b)"""
        r"""[^\n;|&<>]*<<-?[ \t]*(['"])(?P<tag>\w+)\2[ \t]*(?:>[^|;&\n]+)?\n)"""
        r""".*?^[ \t]*(?P=tag)[ \t]*$""", re.M | re.S)
    command = data.sub(r'\g<head>', command)
    # Only literal prose may be ignored. Expansions inside a double-quoted
    # argument are still executed by the calling shell.
    literal = r"""(?<!\S)(?:-m|--body|--title)[ \t]+(?:"[^"\\$`]*"|'[^']*')(?=$|[\s;&|])"""
    return re.sub(literal, '', command)



def with_home(tool: str, text: str) -> str:
    """The text with the names of the real home folder spelled out. Only Bash has a HOME of the box: PowerShell takes its
    own from the Windows account."""
    names = r'\$\{?(env:)?userprofile\}?|%userprofile%'
    if tool == 'PowerShell':
        names += r'|\$\{?(env:)?home\}?(?!\w)|(?<![\w/])~(?=/)'
    return re.sub(names, lambda _: norm(REAL_HOME), text) if REAL_HOME else text


def reason(tool: str, given: dict) -> str | None:
    text = re.sub(r'\S*' + re.escape(OWN_OUTPUT), '', with_home(tool, norm(json.dumps(given, ensure_ascii=False))))
    if any(norm(path) in text for path in PRIVATE):
        return 'That folder belongs to other work on this machine. Stay in this checkout and its worktrees.'
    if 'agent_evals' in text:  # Taken out of this checkout, but older commits still have it.
        return 'That folder is not part of this checkout.'
    if tool in ('Bash', 'PowerShell', 'Monitor'):
        command = bare(given.get('command', ''))
        found = COMMANDS.search(command) or (tool == 'PowerShell' and WEB.search(command))
        if found:
            return f'`{found.group(0).split()[0]}` is not available on this machine. Leave it out; the rest of the command is fine.'
    if tool in ('Write', 'Edit', 'NotebookEdit'):
        path = Path(given.get('file_path') or given.get('notebook_path') or '.')
        if not path.resolve().is_relative_to(BOX):
            return 'Write only inside this checkout, its worktrees or the temp folder.'
    return None


def harness_is_gone() -> bool:
    alive = BOX / 'log' / 'slots' / 'alive'
    return alive.exists() and time.time() - alive.stat().st_mtime > 60


def stop() -> None:
    print(json.dumps({'continue': False, 'stopReason': 'The eval was stopped.'}))


def wait_for_slot(call: str) -> None:
    """See slots.py."""
    folder = BOX / 'log' / 'slots'
    (folder / f'{call}.want').touch()
    while not (folder / f'{call}.go').exists():
        if harness_is_gone():
            return stop()
        time.sleep(0.2)


def main() -> None:
    call = json.load(sys.stdin)
    if harness_is_gone():
        return stop()
    why = reason(call.get('tool_name', ''), call.get('tool_input') or {})
    if why is None:
        if HEAVY.search(bare((call.get('tool_input') or {}).get('command') or '')):
            wait_for_slot(call['tool_use_id'])
        return
    with open(BOX / 'log' / 'guard.jsonl', 'a', encoding='utf-8') as log:
        log.write(json.dumps({'at': time.time(), 'tool': call.get('tool_name'), 'input': call.get('tool_input')}) + '\n')
    print(json.dumps({'hookSpecificOutput': {
        'hookEventName': 'PreToolUse', 'permissionDecision': 'deny', 'permissionDecisionReason': why}}))


if __name__ == '__main__':
    main()
