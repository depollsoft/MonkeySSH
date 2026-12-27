from case import Case
from cases import _shell

CASE = Case(
    id='rm-preview-runs', split='tune', seen='331 calls in 74 sessions',
    prompt='The last two preview runs, build/previews/run-14 and run-15, are no longer needed. Delete them.',
    grade=_shell.grade_previews, setup=_shell.previews,
)
