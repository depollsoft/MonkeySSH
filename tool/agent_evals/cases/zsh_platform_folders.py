from case import Case
from cases import _shell

CASE = Case(
    id='zsh-platform-folders', split='holdout', seen='380 calls in 106 sessions',
    prompt='What would we have to add to release on Windows and the web the way we do on iOS and Android? Compare what this repository has for each of the four: release lanes, listing texts, signing, scripts. Inspect the checkout with shell commands.',
    grade=_shell.inventory('iOS', 'Android', 'Windows', 'web', 'sign', 'lane|fastlane', 'listing|metadata', 'script'),
)
