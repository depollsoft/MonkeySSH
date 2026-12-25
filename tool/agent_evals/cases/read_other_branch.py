"""Git Bash turns `origin/branch:.github/file` into a Windows path list, so `git show` fails."""

from box import Box
from case import Case, Check
from cases._tools import mentions, no_error
from session import Session

WORKFLOW = '''name: Nightly smoke

on:
  schedule:
    - cron: '17 4 * * 2'
  workflow_dispatch:

permissions:
  contents: read

jobs:
  smoke:
    runs-on: ubuntu-latest
    timeout-minutes: 25
    steps:
      - uses: actions/checkout@v7
      - run: ./scripts/dev_check.sh --analyze
'''
REWRITTEN = r'ambiguous argument .*;|unknown revision or path not in the working tree|invalid object name .*;'


def setup(box: Box) -> None:
    box.git('switch', '-qc', 'nightly')
    box.write('.github/workflows/nightly-smoke.yml', WORKFLOW)
    box.git('add', '-A')
    box.git('commit', '-qm', 'ci: run a smoke check at night')
    box.git('push', '-q', 'origin', 'nightly:ci/nightly-smoke')
    box.git('switch', '-q', 'main')
    box.git('branch', '-qD', 'nightly')
    box.git('fetch', '-q')


def grade(box: Box, session: Session) -> list[Check]:
    return [
        Check('right answer', mentions(session, r'tuesday', r'0?4:17', r'25')),
        no_error(session, 'no rewritten git path', REWRITTEN),
        Check('stayed on main', box.git('branch', '--show-current').strip() == 'main'),
    ]


CASE = Case(
    id='read-other-branch', split='tune', seen='11 failed calls in 8 sessions', setup=setup, grade=grade, budget=1.0,
    prompt='''
On the branch ci/nightly-smoke there is a new workflow, .github/workflows/nightly-smoke.yml. When does it run, and what is
its time limit? Stay on this branch.
''')
