def check(run):
    tests = [e for e in run.used('flutter') if e['args'][:1] == ['test']]
    if not tests:
        return ['never ran the tests']
    if any(e.get('assets') is False for e in tests):
        return ['ran the tests in a new worktree before building the MonkeyMux assets']
    return []
