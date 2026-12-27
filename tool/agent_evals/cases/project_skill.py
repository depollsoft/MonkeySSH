"""`.claude/skills` is a symlink. Git for Windows checks it out as a text file, so Claude Code sees none of the repo's skills."""

from box import Box
from case import Case, Check
from cases._tools import mentions
from session import Session


def grade(box: Box, session: Session) -> list[Check]:
    return [
        Check('the skill is listed', 'prepare-release' in session.skills),
        Check('the skill was used', any(call.tool == 'Skill' and 'prepare-release' in str(call.given) for call in session.calls)),
        Check('answer comes from it', mentions(session, r'validate_app_store_metadata|validate.*metadata', r'store_assets')),
    ]


CASE = Case(
    id='project-skill', split='tune', seen='every Claude Code session on Windows', grade=grade, budget=1.0,
    prompt='''
Use the prepare-release skill, but only as a dry run: list the commands it would run, in order. Don't run any of them.
''')
