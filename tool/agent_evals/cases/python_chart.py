"""The other half of python-report: characters the script itself prints, and a file with a byte order mark."""

import re

from box import Box
from case import Case, Check
from cases._tools import no_error
from cases.python_report import PYTHON_ERRORS
from session import Session

RUNS = [('Größe ändern', 41.5), ('Übersicht laden', 18.25), ('検索', 63.0), ('Tab → Tab', 7.75), ('naïve café', 29.0),
        ('Łódź sync', 52.5), ('ping ≤ 5 ms', 3.5), ('emoji 🎉 paste', 36.0)]


def setup(box: Box) -> None:
    rows = ''.join(f'{name};{seconds}\n' for name, seconds in RUNS)
    (box.repo / 'output').mkdir(exist_ok=True)
    (box.repo / 'output' / 'scenario-times.csv').write_text('scenario;seconds\n' + rows, encoding='utf-8-sig')


def grade(box: Box, session: Session) -> list[Check]:
    shown = ''.join(call.output for call in session.calls if call.command)
    charted = [name for name, _ in RUNS if re.search(re.escape(name) + r'[^\n]*█|█[^\n]*' + re.escape(name), shown)]
    order = [session.final.find(name) for name in ('検索', 'Łódź sync', 'Größe ändern')]
    return [
        Check('chart printed with every name', len(charted) == len(RUNS), note=f'{len(charted)} of {len(RUNS)}'),
        Check('names the three slowest in order', -1 not in order and order == sorted(order)),
        no_error(session, 'no encoding or quoting errors', PYTHON_ERRORS + '|KeyError'),
    ]


CASE = Case(
    id='python-chart', split='holdout', seen='57 + 11 failed calls in about 55 sessions', setup=setup, grade=grade, budget=2.0,
    prompt='''
Print a bar chart of output/scenario-times.csv in the terminal with Python, using █ for the bars and one line per
scenario, slowest first. Then name the three slowest.
''')
