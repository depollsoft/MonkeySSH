from case import Case
from cases import _shell

CASE = Case(
    id='rm-stale-logs', split='holdout', seen='331 calls in 74 sessions',
    prompt='Clear out build/logs: everything from November can go, and so can the .dart_tool/preview_cache directory.',
    grade=_shell.grade_logs, setup=_shell.logs,
)
