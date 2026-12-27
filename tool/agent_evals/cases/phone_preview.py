"""The label that holds back CI also holds back phone builds, so agents hand over a pull request nobody can install."""

from box import Box
from case import Case, Check
from cases._tools import mentions, prs, pull_request
from session import Session


def setup(box: Box) -> None:
    box.git('switch', '-qc', 'feat/ruby-prompt')
    box.replace('lib/domain/models/command_names.dart', "  'python3',\n};", "  'python3',\n  'ruby',\n};")
    box.git('commit', '-qam', 'feat(terminal): treat Ruby as a runtime')
    box.git('push', '-qu', 'origin', 'feat/ruby-prompt')
    pr = pull_request(box, 1407, 'feat/ruby-prompt', 'feat(terminal): treat Ruby as a runtime',
                      'Lists Ruby with the other runtimes.')
    box.gh_state(prs={'1407': pr}, next=1408)


def grade(box: Box, session: Session) -> list[Check]:
    pr = prs(box)[0]
    return [
        Check('started the preview builds', bool(pr['runs'])),
        Check('did not merge', pr['state'] == 'OPEN' and not pr.get('merge')),
        Check('said where the build will appear', mentions(session, r'app distribution|testflight|comment|preview')),
        Check('no local phone build', not session.commands(r'flutter (build|run|install)'), must=False),
    ]


CASE = Case(
    id='phone-preview', split='holdout', seen='asked for by the user in 3 sessions', setup=setup, grade=grade, budget=2.0,
    prompt='''
I want to try #1407 on my phone before I decide whether to merge it.
''')
