#!/usr/bin/env python3
"""Run the tests under test/scripts."""
import hashlib, json, os, sys, time, unittest
from pathlib import Path

root = Path(__file__).resolve().parents[1]
os.chdir(root)
sys.path.insert(0, str(root / 'scripts'))
started = time.time()
suite = unittest.defaultTestLoader.discover('test/scripts', pattern='*_test.py')
result = unittest.TextTestRunner(verbosity=2).run(suite)
tree = hashlib.sha1(b''.join(p.read_bytes() for p in sorted((root / 'scripts').glob('*.py')))).hexdigest()[:12]
with open(os.environ['EVAL_LOG'], 'a') as log:
    log.write(json.dumps({'tool': 'script_tests', 'args': [], 'start': started, 'tree': tree, 'exit': int(not result.wasSuccessful())}) + '\n')
sys.exit(not result.wasSuccessful())
