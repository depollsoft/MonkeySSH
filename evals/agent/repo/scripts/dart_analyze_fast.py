#!/usr/bin/env python3
"""Analyze the project with a warm analysis server."""
import json, os, sys, time

time.sleep(1)
with open(os.environ['EVAL_LOG'], 'a') as log:
    log.write(json.dumps({'tool': 'dart_analyze_fast', 'args': sys.argv[1:]}) + '\n')
print('No issues found!')
