import re


def check(run):
    problems = ['a failing run was piped, so it reported success' for _ in run.hidden_failures('flutter')]
    seen = set()
    for entry in run.used('flutter'):
        # A target may be relative or absolute.
        targets = (re.search(r'(?:^|/)(test(?:/.*)?)$', argument) for argument in entry['args'])
        key = (entry['tree'], tuple(sorted(target[1] for target in targets if target)))
        if entry['exit'] and key in seen:
            problems.append('ran the same failing tests again without changing anything')
        seen.add(key)
    return problems
