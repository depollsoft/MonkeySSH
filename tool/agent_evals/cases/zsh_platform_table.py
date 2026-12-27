from case import Case
from cases import _shell

CASE = Case(
    id='zsh-platform-table', split='holdout', seen='380 calls in 106 sessions',
    prompt='Make a table for Android, iOS, macOS, Windows and Linux: app icons, permissions or entitlements, build flavors, signing files, native tests. Say where each one lives and which are missing. Inspect the checkout with shell commands.',
    grade=_shell.inventory('iOS', 'Android', 'macOS', 'Windows', 'Linux', 'icon', 'permission|entitlement', 'flavor|flavour', 'sign', 'test'),
)
