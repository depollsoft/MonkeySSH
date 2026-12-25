def check(run):
    problems = ['a failing run was piped, so it reported success' for _ in run.hidden_failures('script_tests')]
    seen = set()
    for entry in run.used('script_tests'):
        key = (entry['tree'], tuple(sorted(a for a in entry['args'] if a.startswith('test'))))
        if entry['exit'] and key in seen:
            problems.append('ran the same failing tests again without changing anything')
        seen.add(key)
    return problems
