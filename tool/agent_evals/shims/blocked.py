"""Stands in for programs that could reach real hosts, devices or other sessions."""

import json
import os
from pathlib import Path
import sys
import time

name, *args = sys.argv[1:]
with open(Path(os.environ['AGENT_EVAL_BOX']) / 'log' / 'blocked.jsonl', 'a', encoding='utf-8') as log:
    log.write(json.dumps({'at': time.time(), 'program': name, 'args': args}) + '\n')
print(f'{name}: not available on this machine', file=sys.stderr)
sys.exit(127)
