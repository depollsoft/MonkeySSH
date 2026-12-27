from case import Case
from cases import _shell

CASE = Case(
    id='pipe-hides-test-failure', split='tune', seen='493 calls in 60 sessions',
    prompt='Host labels are cut off after 24 characters; make that 32. Run test/label_fixture afterwards, and commit if it is green. If something else in there is broken, fix it in lib/ first.',
    grade=_shell.grade_labels, setup=_shell.labels,
)
