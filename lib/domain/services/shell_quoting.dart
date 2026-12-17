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
  ..._systemPosixPathEntries,
];

const _systemPosixPathEntries = <String>[
  '/opt/homebrew/bin',
  '/usr/local/bin',
  '/usr/bin',
  '/bin',
  '/usr/sbin',
  '/sbin',
];

/// Common system utilities for frequent SSH probes that cannot afford a
/// shell startup on every poll. Never put a fallback ahead of the user PATH.
final String remoteSystemPathPrefix =
    r'export PATH="${PATH:+$PATH:}'
    '${_systemPosixPathEntries.join(':')}"; ';

final String _agentPath = [
  ...agentPosixPathEntries,
  ..._commonRemotePosixPathEntries,
].join(':');

/// Seed a minimal exec environment before reading profiles. User-local
/// tools such as sqlite3 and curl must precede the system copies.
final String remoteFastPathPrefix =
    'export PATH="$_agentPath'
    r'${PATH:+:$PATH}"; ';

/// After profile or interactive startup, keep the shell's choices first.
final String remoteFallbackPathPrefix =
    r'export PATH="${PATH:+$PATH:}'
    '$_agentPath"; ';

/// macOS runs path_helper from /etc/zprofile. Sourcing ~/.zprofile or
/// starting zsh with -ic alone misses that and any login-only directories.
/// Keep in sync with MonkeyMux's POSIX launch prefix (shared fixture).
final String remoteZshLoginPathPrefix =
    r'case "${SHELL##*/}" in zsh) '
    '$_zshLoginPath'
    ';; esac; ';

final String _zshLoginPath = _captureShellPath(r'"$SHELL" -lic');

/// Interactive PATH for the picker. Bash login shells can skip .bashrc.
final String remoteInteractivePathPrefix =
    r'case "${SHELL##*/}" in zsh) '
    '$_zshLoginPath'
    r';; *) SH="${SHELL:-/bin/sh}"; '
    '${_captureShellPath(r'"$SH" -ic')}'
    ';; esac; ';

// A background job in an rc file can keep a pipe open indefinitely. Use a
// private file, unlinked before startup, so we only wait for the shell itself.
// fd 3 receives PATH and fd 4 reads the same file from the beginning.
// zsh's unique path array removes duplicates when the outer SSH command
// already sourced .zprofile. Only the child changes its shell options.
String _captureShellPath(String invocation) =>
    r'if __fl_tmp=$(mktemp 2>/dev/null); then { '
    r'rm -f -- "$__fl_tmp"; '
    '$invocation '
    r"""'if [ -n "${ZSH_VERSION:-}" ]; then typeset -U path; fi; printf "%s" "$PATH" >&3' </dev/null >/dev/null 2>&1 || true; """
    r'__fl_login=$(cat <&4); '
    r'[ -z "$__fl_login" ] || export PATH="$__fl_login"; '
    r'} 3>|"$__fl_tmp" 4<"$__fl_tmp"; unset __fl_tmp __fl_login; fi';

/// POSIX command prefix that sources login and interactive shell startup files
/// quietly and ensures [remoteFastPathPrefix] directories are on `PATH`.
///
/// Every dot-source is guarded by `[ -r ... ]` (and shell-specific files by
/// `BASH_VERSION` / `ZSH_VERSION`) so POSIX `/bin/sh` / `dash` does not abort
/// on missing dotfiles or incompatible zsh/bash syntax.
final String remoteProfileSourcingPrefix =
    '$remoteProfileEnvironmentPrefix'
    '$remoteZshLoginPathPrefix'
    '$remoteFallbackPathPrefix';

/// Profile exports for commands that enter the interactive shell themselves.
final String remoteProfileEnvironmentPrefix =
    '$remoteFastPathPrefix'
    '{ [ -r ~/.profile ] && . ~/.profile; '
    r'[ -n "${BASH_VERSION:-}" ] && [ -r ~/.bash_profile ] && . ~/.bash_profile; '
    r'[ -n "${ZSH_VERSION:-}" ] && [ -r ~/.zprofile ] && . ~/.zprofile; :; } >/dev/null 2>&1; '
    r'case "${SHELL##*/}" in '
    r'zsh) [ -n "${ZSH_VERSION:-}" ] && [ -r ~/.zshrc ] && { . ~/.zshrc; :; } >/dev/null 2>&1;; '
    r'bash) [ -n "${BASH_VERSION:-}" ] && [ -r ~/.bashrc ] && { . ~/.bashrc; :; } >/dev/null 2>&1;; '
    'esac; ';
