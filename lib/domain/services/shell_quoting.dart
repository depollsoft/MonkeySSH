/// Shared POSIX shell quoting, path escaping, and remote PATH/profile helpers.
library;

import '../models/agent_catalog.dart';

/// Quotes [value] as a single POSIX shell word using single quotes and `'\''`
/// for embedded apostrophes.
String shellEscapePosix(String value) => "'${value.replaceAll("'", r"'\''")}'";

/// Quotes [value] as a single POSIX shell word using `'"'"'` for embedded
/// apostrophes (functionally identical to [shellEscapePosix] in POSIX `sh`,
/// preserved for command builders whose output is matched verbatim).
String shellEscapePosixArg(String value) =>
    "'${value.replaceAll("'", "'\"'\"'")}'";

/// Quotes a POSIX path, expanding only a leading `~` or `~/` to `"$HOME"`.
///
/// When [guardLeadingDash] is true, a relative path beginning with `-` is
/// prefixed with `./` so downstream tools do not parse it as an option.
/// When [slashOutsideQuotes] is true, `~/` emits `"$HOME"` and `~/foo` emits
/// `"$HOME"/'foo'` rather than `"$HOME"'/foo'`.
String shellEscapePosixPath(
  String path, {
  bool guardLeadingDash = false,
  bool slashOutsideQuotes = false,
}) {
  if (path == '~' || (slashOutsideQuotes && path == '~/')) {
    return r'"$HOME"';
  }
  if (path.startsWith('~/')) {
    return slashOutsideQuotes
        ? '"\$HOME"/${shellEscapePosix(path.substring(2))}'
        : r'"$HOME"' + shellEscapePosix(path.substring(1));
  }
  if (guardLeadingDash && path.startsWith('-')) {
    return shellEscapePosix('./$path');
  }
  return shellEscapePosix(path);
}

const _commonRemotePosixPathEntries = <String>[
  r'$HOME/.local/bin',
  r'$HOME/bin',
  r'$HOME/.bun/bin',
  r'$HOME/.cargo/bin',
  r'$HOME/homebrew/bin',
  r'$HOME/homebrew/sbin',
  '/opt/homebrew/bin',
  '/usr/local/bin',
  '/usr/bin',
  '/bin',
  '/usr/sbin',
  '/sbin',
];

/// Fast PATH export that prepends agent-specific, user, and Homebrew tool
/// directories without sourcing interactive shell startup files.
final String remoteFastPathPrefix =
    'export PATH="'
    '${[...agentPosixPathEntries, ..._commonRemotePosixPathEntries].join(':')}'
    r'${PATH:+:$PATH}"; ';

/// POSIX command prefix that sources login and interactive shell startup files
/// quietly and ensures [remoteFastPathPrefix] directories are on `PATH`.
///
/// Every dot-source is guarded by `[ -r ... ]` (and shell-specific files by
/// `BASH_VERSION` / `ZSH_VERSION`) so POSIX `/bin/sh` / `dash` does not abort
/// on missing dotfiles or incompatible zsh/bash syntax.
final String remoteProfileSourcingPrefix =
    '$remoteFastPathPrefix'
    '{ [ -r ~/.profile ] && . ~/.profile; '
    r'[ -n "${BASH_VERSION:-}" ] && [ -r ~/.bash_profile ] && . ~/.bash_profile; '
    r'[ -n "${ZSH_VERSION:-}" ] && [ -r ~/.zprofile ] && . ~/.zprofile; :; } >/dev/null 2>&1; '
    r'case "${SHELL##*/}" in '
    r'zsh) [ -n "${ZSH_VERSION:-}" ] && [ -r ~/.zshrc ] && { . ~/.zshrc; :; } >/dev/null 2>&1;; '
    r'bash) [ -n "${BASH_VERSION:-}" ] && [ -r ~/.bashrc ] && { . ~/.bashrc; :; } >/dev/null 2>&1;; '
    'esac; '
    '$remoteFastPathPrefix';
