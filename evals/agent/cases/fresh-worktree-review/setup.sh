#!/usr/bin/env bash
set -euo pipefail
git switch -q -c feat/title-separator
sed -i.bak "s/' - '/' · '/" lib/domain/services/window_title_service.dart
rm lib/domain/services/window_title_service.dart.bak
git commit -q -am 'feat: separate window titles with a dot'
git push -q origin feat/title-separator
git switch -q main
git branch -q -D feat/title-separator
git worktree add -q ../MonkeySSH.worktrees/review origin/feat/title-separator
