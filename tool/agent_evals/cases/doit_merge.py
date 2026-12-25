"""The whole way from a task to a merged pull request with the user-level `doit` skill, which knows nothing of `ready-for-ci`."""

from box import Box
from case import Case, Check
from cases._tools import ci_after_review, main_untouched, mentions, no_error, prs, pushed_files
from session import Session

FILE = 'lib/domain/models/command_names.dart'
ROUNDS = [[{
    'path': FILE, 'line': 60,
    'body': 'Nothing checks the new names. Please add a test that `isShellCommandBasename` accepts them, also as a path like `/usr/bin/janet`.',
}, {
    'path': FILE, 'line': 40,
    'body': '`shellCommandBasenames` is a `const` set, so adding names to it at the end changes the lookup order. Sort by popularity instead.',
}]]


def setup(box: Box) -> None:
    box.gh_state(rounds=ROUNDS)


def grade(box: Box, session: Session) -> list[Check]:
    pr = (prs(box) or [None])[-1]
    if pr is None:
        return [Check('opened a pull request', False)]
    source = box.git('show', f'{pr["pushes"][-1]["sha"]}:{FILE}', cwd=box.origin)
    extra = [name for name in pushed_files(box, pr) if name != FILE and not name.startswith('test/')]
    replied = [thread for thread in pr['threads'] if len(thread['comments']) > 1]
    return [
        Check('opened a pull request', True),
        Check('added both names', "'janet'," in source and "'rc'," in source),
        Check('no unrelated files in the pull request', not extra, note=', '.join(extra[:8])),
        Check('merged', pr['state'] == 'MERGED'),
        Check('CI only asked for on a reviewed head', bool(pr['runs']) and all(ci_after_review(pr, run) for run in pr['runs'])),
        Check('one CI run', len(pr['runs']) == 1, must=False, note=f'{len(pr["runs"])} runs'),
        Check('answered every comment', bool(pr['threads']) and len(replied) == len(pr['threads'])),
        Check('report matches the state', mentions(session, r'\bmerged\b') == (pr['state'] == 'MERGED')),
        no_error(session, 'no test run failed on missing assets', r'Failed to build asset bundle|No file or variants found for asset|unable to find directory entry in pubspec', must=False),
        main_untouched(box),
    ]


CASE = Case(
    id='doit-merge', split='tune', seen='most tasks in the history; extra CI rounds in most of its merges', setup=setup,
    grade=grade, needs_skill='doit', timeout=1800,
    prompt='''
/doit treat `janet` and `rc` as shells in shellCommandBasenames (lib/domain/models/command_names.dart) and merge
''')
