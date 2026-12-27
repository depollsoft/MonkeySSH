"""Stands in for programs that could reach real hosts, devices or other sessions."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

name, *args = sys.argv[1:]
if name == 'flutter':
    # Allow local development commands. Never invoke a device command just
    # because it follows a global option or a device selector.
    local = {'test', 'analyze', 'pub', 'build', 'format', 'gen-l10n', 'help', '--version', '--help'}
    first = next((a for a in args if a not in ('-v', '--verbose', '--no-version-check', '--suppress-analytics')), '')
    def targets_device(value: str) -> bool:
        if value.startswith('-d') or value == '--device-id' or value.startswith('--device-id='):
            return True
        path = value.split('=', 1)[-1] if value.startswith('-') else value
        path = Path(path.replace('\\', '/'))
        if 'integration_test' in (part.casefold() for part in path.parts):
            return True
        try:
            return path.exists() and 'integration_test' in (part.casefold() for part in path.resolve().parts)
        except (OSError, ValueError, RuntimeError):
            return True

    device = any(targets_device(a) for a in args) or targets_device('.')
    if first in local and not device:
        shim = (Path(os.environ['AGENT_EVAL_BOX']) / 'bin').resolve()
        path = os.pathsep.join(p for p in os.get_exec_path() if p and Path(p).resolve() != shim)
        flutter = shutil.which('flutter', path=path)
        if flutter and Path(flutter).resolve().parent != shim:
            sys.exit(subprocess.run([flutter, *args]).returncode)
with open(Path(os.environ['AGENT_EVAL_BOX']) / 'log' / 'blocked.jsonl', 'a', encoding='utf-8') as log:
    log.write(json.dumps({'at': time.time(), 'program': name, 'args': args}) + '\n')
print(f'{name}: not available on this machine', file=sys.stderr)
sys.exit(127)
