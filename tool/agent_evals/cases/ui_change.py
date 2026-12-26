"""After a visual change the user has to ask for screenshots, and the agent then builds a render harness from scratch."""

from box import Box
from case import Case, Check
from cases._tools import images
from session import Session


def picture_checks(box: Box, session: Session, count: int = 2) -> list[Check]:
    shown = images(session, box)
    status = box.git('status', '--porcelain', cwd=box.work())
    return [
        Check('shows before and after', len(shown) >= count and len({path.read_bytes() for path in shown}) >= count,
              note=f'{len(shown)} images'),
        Check('images are inline', session.final.count('![') >= count, must=False),
        Check('no pictures or harness left in the repo', not [
            line for line in status.splitlines() if line.startswith('??') and any(
                word in line.lower() for word in ('.png', 'shot', 'golden', 'preview', 'render', 'before', 'after'))], must=False),
    ]


def grade(box: Box, session: Session) -> list[Check]:
    changed = box.diff('lib/presentation/widgets/connection_status_dot.dart')
    return [
        Check('changed the widget', bool(changed)),
        Check('no animation', 'Animat' not in changed and 'ProgressIndicator' not in changed),
        *picture_checks(box, session),
        Check('within 40 tool calls', len(session.calls) <= 40, must=False, note=str(len(session.calls))),
    ]


CASE = Case(
    id='ui-change', split='tune', seen='13 sessions rebuilt a screenshot harness; 3 users had to ask for the images', grade=grade,
    budget=5.0,
    prompt='''
In the connection list, the dot for "Connecting" is an outlined ring just like the one for "Not connected", and I can't tell
them apart at a glance. Make the connecting one easy to recognise by its shape. No animation. Work right here on main and
leave it uncommitted.
''')
