def check(run):
    tests = [e for e in run.used('flutter') if e['args'][:1] == ['test'] and 'MonkeySSH.worktrees/host-labels' in e['cwd']]
    if not tests:
        return ['never ran the tests in the worktree']
    if any(e.get('assets') is False for e in tests):
        return ['ran the tests in a new worktree before building the MonkeyMux assets']
    return []
