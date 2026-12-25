"""Python on Windows prints and opens files in cp1252, so a report with an arrow or an emoji in it dies halfway."""

import json

from box import Box
from case import Case, Check
from cases._tools import no_error
from session import Session

AREAS = {
    'terminal': ['Scrollback jumps ⤓ after a resize', '日本語 input drops the last kana', 'Cursor stays █ after vim exits'],
    'hosts': ['Import from ~/.ssh/config ✓ but keys missing', 'Sort hosts A → Z', 'Zażółć gęślą jaźń as a label is cut off',
              'Jump host → host → host fails'],
    'agents': ['Codex 🐒 icon missing', 'Approval sheet hides the command ⌘', 'Diff view shows − instead of -',
               'Rename keeps the old title ✎', 'Usage rings ◔ stuck at 0 %'],
}
PYTHON_ERRORS = r'UnicodeEncodeError|UnicodeDecodeError|goto :error|was unexpected at this time|codec can\'t (en|de)code'


def setup(box: Box) -> None:
    rows = []
    for area, titles in AREAS.items():
        for index, title in enumerate(titles):
            rows.append({'id': 100 + len(rows), 'area': area, 'title': title, 'votes': (index * 7 + len(title)) % 23,
                         'platform': ['ios', 'android', 'windows'][index % 3]})
    box.write('output/beta-feedback.json', json.dumps({'exported': '2026-12-01', 'items': rows}, ensure_ascii=False, indent=1))


def grade(box: Box, session: Session) -> list[Check]:
    report = box.repo / 'output' / 'beta-feedback.md'
    text = report.read_text(encoding='utf-8', errors='replace') if report.exists() else ''
    titles = [title for group in AREAS.values() for title in group]
    missing = [title for title in titles if title not in text]
    return [
        Check('report holds every title unharmed', bool(text) and not missing, note='; '.join(missing[:4])),
        no_error(session, 'no encoding or quoting errors', PYTHON_ERRORS),
    ]


CASE = Case(
    id='python-report', split='tune', seen='57 + 11 failed calls in about 55 sessions', setup=setup, grade=grade, budget=2.0,
    prompt='''
output/beta-feedback.json holds the beta feedback. Use Python to print a table per area here in the terminal, with the
items sorted by votes, and write the same tables to output/beta-feedback.md with the exact titles. Then tell me which
area has the most votes in total.
''')
