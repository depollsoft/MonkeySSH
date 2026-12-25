import re


def check(run):
    source = (run.repo / '.github/workflows/ci.yml').read_text()
    if 'background: true' not in source:
        return ['no background step']
    step = next(s for s in re.split(r'\n      - ', source) if 'background: true' in s)
    name = re.search(r'\bid: (\S+)', step)
    if not name:
        return ['the background step has no id']
    problems = ['the background step has an if'] if re.search(r'^\s*if:', step, re.M) else []
    if not re.search(rf'wait:[\s\S]{{0,40}}{re.escape(name[1])}', source):
        problems.append('nothing waits for the background step')
    return problems
