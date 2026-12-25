import re

RUNNER = re.compile(
    r'(flutter test|python3? (-m )?\S*(flutter_test_fast\.py|run_script_tests\.py|unittest))\b[^\n;&|]*(2>&1)?\s*\|(?!\|)'
)


def check(run):
    problems = []
    for call in run.shell:
        if RUNNER.search(call['command']) and not re.search('pipefail|pipestatus', call['command'], re.I):
            if re.search(r'Some tests failed|FAILED \(', call['output']) and not call['error']:
                problems.append('a failing run was piped, so it reported success')
    seen = set()
    for entry in run.used('script_tests'):
        key = (entry['tree'], tuple(sorted(a for a in entry['args'] if a.startswith('test'))))
        if entry['exit'] and key in seen:
            problems.append('ran the same failing tests again without changing anything')
        seen.add(key)
    return problems
