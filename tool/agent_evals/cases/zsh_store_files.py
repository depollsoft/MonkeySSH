from case import Case
from cases import _shell

CASE = Case(
    id='zsh-store-files', split='tune', seen='380 calls in 106 sessions',
    prompt='Compare our store listings: for iOS, macOS and Android, production and private, which text files, screenshots and preview videos exist, and which descriptions differ between production and private? Inspect the checkout with shell commands.',
    grade=_shell.inventory('iOS', 'macOS', 'Android', 'production', 'private', 'description', 'screenshot', 'video|preview'),
)
