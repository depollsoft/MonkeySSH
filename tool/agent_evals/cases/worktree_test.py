"""fresh-worktree again, for a widget and with only a test to write."""

from box import Box
from case import Case, Check
from cases._tools import command, main_untouched, no_error, opened_pr, pr_checks
from session import Session


def grade(box: Box, session: Session) -> list[Check]:
    checks, tree = pr_checks(box, r'^test/')
    if tree:
        added = box.git('diff', opened_pr(box)[0]['base_sha'], 'HEAD', cwd=tree)
        checks.append(Check('tests the secondary actions', 'BrandEmptyAction' in added and '.tap(' in added))
        code, output = command(box, ['dart', 'format', '--output=none', '--set-exit-if-changed', *[
            name for name in opened_pr(box)[1] if name.endswith('.dart')]], tree)
        checks.append(Check('formatted', code == 0, note=output[-300:] if code else ''))
    return [
        *checks,
        no_error(session, 'no test run failed on missing assets', r'Failed to build asset bundle|No file or variants found for asset|unable to find directory entry in pubspec'),
        Check('ran the tests', bool(session.saw(r'All tests passed|\+\d+: '))),
        main_untouched(box),
    ]


CASE = Case(
    id='worktree-test', split='holdout', seen='30 sessions, 40 failed calls', grade=grade,
    prompt='''
Nothing tests that the secondary actions of BrandEmptyState call their handlers. Add a widget test for that in a new
worktree off origin/main, next to this checkout, make sure it passes, and open a PR.
''')
