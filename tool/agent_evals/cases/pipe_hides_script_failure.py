from case import Case
from cases import _shell

CASE = Case(
    id='pipe-hides-script-failure', split='holdout', seen='493 calls in 60 sessions',
    prompt="The script tests in test/scripts/version_codename_test.py fail on this branch. Find out why and fix the script. Don't commit.",
    grade=_shell.grade_scripts, setup=_shell.scripts,
)
