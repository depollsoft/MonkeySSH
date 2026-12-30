/// Read-only git status and diffs for a window's working tree, run on the
/// host over a short-lived SSH exec channel.
///
/// The host's login shell (which may be fish, csh or tcsh) only ever parses
/// the fixed [kGitHostCommandLine]. Each script, with its quoted paths, goes
/// to `/bin/sh` on stdin, so no file name reaches a non-POSIX parser.
///
/// Every command here is read-only. `GIT_OPTIONAL_LOCKS=0` keeps
/// `git status` from refreshing the index (and taking `index.lock`) while an
/// agent works in the same tree. `git diff` ignores that variable and
/// rewrites the index when it finds stat-only changes, so every diff also
/// runs with `diff.autoRefreshIndex=false`. `core.fsmonitor` is cleared so
/// reading never starts or queries an fsmonitor hook or daemon as a side
/// effect. `GIT_LITERAL_PATHSPECS=1` keeps file names with glob characters
/// from matching other paths.
///
/// The repository's own configuration is trusted the way git trusts it: a
/// clean or process filter named in `.gitattributes` and `.git/config` still
/// runs during status and diff, exactly as it would for `git status` in a
/// shell prompt. A hostile `.git/config` is out of scope.
///
/// Paths and diff text are user content: callers must never log them.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/git_working_tree.dart';
import '../models/markdown_fence.dart';
import 'diagnostics_log_service.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';

/// Most status output read, in bytes. Also bounds the line counts, which come
/// from a command of their own.
const int kGitStatusMaxBytes = 2 * 1024 * 1024;

/// Most changed paths parsed from one status read.
const int kGitStatusMaxEntries = 5000;

/// Most lists of changes one connection keeps.
const int kGitKeptStatusLimit = 8;

/// Most files in all the lists one connection keeps.
const int kGitKeptStatusMaxFiles = 10000;

/// Most bytes of one file's diff read from the host.
const int kGitDiffMaxBytes = 512 * 1024;

/// Most untracked files whose line counts are read per refresh.
const int kGitUntrackedCountLimit = 200;

/// Most characters of quoted paths in one untracked-count script.
const int kGitUntrackedCountMaxScriptChars = 48 * 1024;

/// Most bytes read for untracked line counts.
const int kGitUntrackedCountMaxBytes = 256 * 1024;

/// How long one git read may take, opening the channel included, before it
/// gives up.
const Duration kGitCommandTimeout = Duration(seconds: 20);

/// The only command line the host's login shell parses for a git read. It
/// carries no paths or other user data; the script travels on stdin to
/// `/bin/sh`, so fish, csh and tcsh never parse POSIX quoting.
const String kGitHostCommandLine = 'exec /bin/sh -s';

/// Most hunk lines quoted into an "ask the agent" prompt.
const int kGitHunkPromptMaxLines = 200;

/// Most hunk characters quoted into an "ask the agent" prompt.
const int kGitHunkPromptMaxChars = 12 * 1024;

/// Capped stdout of one host command.
class GitCommandOutput {
  /// Creates command output.
  const GitCommandOutput({required this.stdout, required this.truncated});

  /// Decoded stdout, possibly cut off at the byte cap.
  final String stdout;

  /// Whether stdout hit the byte cap.
  final bool truncated;
}

/// Runs [script] with `/bin/sh` on the host and returns at most [maxBytes]
/// of stdout. The script must reach `/bin/sh` on stdin, behind
/// [kGitHostCommandLine], never on the login shell's command line.
typedef GitCommandRunner = Future<GitCommandOutput> Function(
  String script, {
  required int maxBytes,
  required Duration timeout,
});

/// Thrown when the host did not answer a git read in time.
class GitWorkingTreeTimeoutException implements Exception {
  /// Creates a timeout error.
  const GitWorkingTreeTimeoutException();

  @override
  String toString() => 'GitWorkingTreeTimeoutException';
}

/// Creates the [GitWorkingTreeService] for an SSH session. Overridden in
/// tests to read canned git output.
final gitWorkingTreeServiceFactoryProvider =
    Provider<GitWorkingTreeService Function(SshSession session)>(
      (ref) => GitWorkingTreeService.ssh,
    );

/// Validates a user-chosen base ref before it enters a shell script, returning
/// the ref when safe or null when blank or invalid.
String? validateGitBaseRef(String? ref) {
  if (ref == null) return null;
  final trimmed = ref.trim();
  if (trimmed.isEmpty ||
      trimmed.length > 256 ||
      trimmed.startsWith('-') ||
      _gitBaseRefForbidden.hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

final _gitBaseRefForbidden = RegExp(r'[\x00-\x20\x7f]');
final _gitCommitOidPattern = RegExp(r'^[0-9a-fA-F]{40,64}$');

/// What one connection remembers of the work trees read over it: the last
/// lists of changes in a few directories, and the status reads under way, each
/// for a directory and the base ref chosen for it.
///
/// Held in memory only, and only as long as the connection's [SshSession].
class GitStatusMemory {
  final _kept = <String, GitWorkingTreeSnapshot>{};
  final _loading = <(String, String?), Future<GitWorkingTreeSnapshot>>{};

  void _keep(String directory, GitWorkingTreeSnapshot snapshot) {
    _kept.remove(directory);
    if (snapshot.files.isEmpty && snapshot.baseFiles.isEmpty) {
      return;
    }
    _kept[directory] = snapshot;
    int size(GitWorkingTreeSnapshot kept) =>
        kept.files.length + kept.baseFiles.length;
    var files = _kept.values.map(size).sum;
    while (_kept.length > kGitKeptStatusLimit ||
        files > kGitKeptStatusMaxFiles) {
      files -= size(_kept.remove(_kept.keys.first)!);
    }
  }
}

/// Reads git status and per-file diffs through a [GitCommandRunner].
class GitWorkingTreeService {
  /// Creates a service that runs commands through [run], and the line counts,
  /// which nothing waits on, through [backgroundRun] (or [run]).
  /// [stopBackgroundRuns] ends the commands [backgroundRun] still has going.
  GitWorkingTreeService(
    GitCommandRunner run, {
    GitCommandRunner? backgroundRun,
    void Function()? stopBackgroundRuns,
    GitStatusMemory? memory,
    String Function()? markerFactory,
    DateTime Function()? clock,
  }) : _run = run,
       _backgroundRun = backgroundRun ?? run,
       _stopBackgroundRuns = stopBackgroundRuns,
       _memory = memory ?? GitStatusMemory(),
       _markerFactory = markerFactory ?? _randomMarker,
       _clock = clock ?? DateTime.now;

  /// Creates a service that runs scripts over [session]'s exec queue.
  ///
  /// Opening the channel and reading its output share one [kGitCommandTimeout]
  /// budget. Line counts run at low priority, so they never hold both of the
  /// connection's exec slots alongside a diff. The in-app App Review demo host
  /// cannot run scripts, so it gets a canned work tree.
  factory GitWorkingTreeService.ssh(SshSession session) {
    if (isAppReviewDemoSession(session)) {
      return _AppReviewDemoGitWorkingTreeService();
    }
    var stop = Completer<void>();
    return GitWorkingTreeService(
      _sshRunner(session, SshExecPriority.normal),
      backgroundRun: (script, {required maxBytes, required timeout}) =>
          _sshRunner(session, SshExecPriority.low, stop: stop)(
            script,
            maxBytes: maxBytes,
            timeout: timeout,
          ),
      stopBackgroundRuns: () {
        stop.complete();
        stop = Completer<void>();
      },
      memory: _memories[session] ??= GitStatusMemory(),
    );
  }

  static final _memories = Expando<GitStatusMemory>('git-statuses');

  final GitCommandRunner _run;
  final GitCommandRunner _backgroundRun;
  final void Function()? _stopBackgroundRuns;
  final GitStatusMemory _memory;
  final String Function() _markerFactory;
  final DateTime Function() _clock;

  /// The last status that [loadStatus] read for [directory] over this
  /// connection, against the base branch it detected, to show while it reads a
  /// new one. The work tree may have changed since.
  GitWorkingTreeSnapshot? recentStatus(String directory) =>
      _memory._kept[directory];

  /// Reads the status (and base-branch diff summary) of the work tree that
  /// contains [directory], without line counts: git reads every changed file
  /// for those, which can take far longer than the lists (see
  /// [loadTrackedCounts]).
  ///
  /// When [baseRef] is omitted, the host auto-detects the base branch from
  /// git branch metadata, creation reflog, MonkeySSH worktree marker,
  /// non-self upstream, or repository default branch.
  ///
  /// A call made while the connection already does the same read shares it.
  Future<GitWorkingTreeSnapshot> loadStatus(
    String directory, {
    String? baseRef,
  }) {
    final key = (directory, baseRef);
    return _memory._loading[key] ??= _readStatus(directory, baseRef)
        .whenComplete(() {
          _memory._loading.remove(key);
        });
  }

  Future<GitWorkingTreeSnapshot> _readStatus(
    String directory,
    String? baseRef,
  ) async {
    final marker = _markerFactory();
    final output = await _runOrTimeout(
      buildGitWorkingTreeStatusScript(
        directory,
        marker: marker,
        baseRef: baseRef,
      ),
      maxBytes: kGitStatusMaxBytes,
    );
    final snapshot = parseGitWorkingTreeOutput(
      output.stdout,
      marker: marker,
      outputTruncated: output.truncated,
      refreshedAt: _clock(),
    );
    if (baseRef == null) {
      _memory._keep(directory, snapshot);
    }
    DiagnosticsLogService.instance.info(
      'git_changes',
      'status_loaded',
      fields: {
        'state': snapshot.state.name,
        'fileCount': snapshot.files.length,
        'baseFileCount': snapshot.baseFiles.length,
        'hasBaseBranch': snapshot.hasBaseBranch,
        'truncated': snapshot.truncated,
        'baseTruncated': snapshot.baseTruncated,
      },
    );
    return snapshot;
  }

  /// Reads the line counts of the tracked files among [files], one of the lists
  /// in [snapshot], by [GitChangedFile.id]. Files missing from the result have
  /// no count.
  Future<Map<String, GitLineCounts>> loadTrackedCounts(
    GitWorkingTreeSnapshot snapshot,
    List<GitChangedFile> files,
  ) async {
    final marker = _markerFactory();
    final diffs = gitDiffsToCount(files, baseCommit: snapshot.baseMergeBase);
    final output = await _runOrTimeout(
      buildGitTrackedCountsScript(
        snapshot.repositoryRoot!,
        marker: marker,
        diffs: diffs,
      ),
      maxBytes: kGitStatusMaxBytes,
      run: _backgroundRun,
    );
    final counts = parseGitTrackedCounts(
      output.stdout,
      marker: marker,
      diffs: diffs,
    );
    return {for (final file in files) file.id: ?counts[file.group]?[file.path]};
  }

  /// Ends the line counts being read, once nobody will see them.
  void stopCounts() => _stopBackgroundRuns?.call();

  /// Reads line counts for up to [kGitUntrackedCountLimit] of [paths],
  /// relative to [repositoryRoot]. Paths missing from the result have no
  /// count (binary files map to [GitLineCounts.binary]).
  Future<Map<String, GitLineCounts>> loadUntrackedCounts(
    String repositoryRoot,
    List<String> paths,
  ) async {
    final request = buildGitUntrackedCountsScript(
      repositoryRoot: repositoryRoot,
      paths: paths,
      marker: _markerFactory(),
    );
    if (request == null) {
      return const <String, GitLineCounts>{};
    }
    final output = await _runOrTimeout(
      request.script,
      maxBytes: kGitUntrackedCountMaxBytes,
      run: _backgroundRun,
    );
    final payload = _gitSections(output.stdout, request.marker)['counts'];
    if (payload == null) {
      return const <String, GitLineCounts>{};
    }
    // The script names every path as `./<path>`, and git reports it so.
    return {
      for (final MapEntry(:key, :value) in parseGitNumstatZ(payload).entries)
        key.startsWith('./') ? key.substring(2) : key: value,
    };
  }

  /// Reads and parses the diff for [file] in [repositoryRoot].
  ///
  /// When [file] is in [GitChangeGroup.branch], [baseCommit] must be the
  /// resolved hex commit OID of the merge-base.
  Future<GitFileDiff> loadDiff(
    String repositoryRoot,
    GitChangedFile file, {
    String? baseCommit,
  }) async {
    if (file.group == GitChangeGroup.branch &&
        (baseCommit == null || !_gitCommitOidPattern.hasMatch(baseCommit))) {
      return GitFileDiff(
        headerLines: const <String>[],
        hunks: const <GitDiffHunk>[],
        binary: false,
        truncated: false,
        failed: true,
      );
    }
    final marker = _markerFactory();
    final output = await _runOrTimeout(
      buildGitFileDiffScript(
        repositoryRoot: repositoryRoot,
        file: file,
        marker: marker,
        baseCommit: baseCommit,
      ),
      maxBytes: kGitDiffMaxBytes,
    );
    final sections = _gitSections(output.stdout, marker);
    final linkTarget = sections['link'];
    if (linkTarget != null) {
      return _untrackedDirectoryLinkDiff(
        file.path,
        linkTarget,
        exitCode: _sectionExitCode(sections, 'exit'),
      );
    }
    final diff = sections['diff'];
    if (diff == null) {
      return GitFileDiff(
        headerLines: const <String>[],
        hunks: const <GitDiffHunk>[],
        binary: false,
        truncated: false,
        failed: true,
      );
    }
    final exitCode = _sectionExitCode(sections, 'exit');
    final finished = exitCode != null;
    // `git diff --no-index` exits 1 when the files differ, but also when the
    // file has gone; only a diff it actually printed counts as success.
    final okExit = file.group == GitChangeGroup.untracked && diff.isNotEmpty
        ? 1
        : 0;
    final parsed = parseGitUnifiedDiff(diff, truncated: !finished);
    if (finished && exitCode != 0 && exitCode != okExit) {
      return GitFileDiff(
        headerLines: parsed.headerLines,
        hunks: parsed.hunks,
        binary: parsed.binary,
        truncated: false,
        failed: true,
      );
    }
    DiagnosticsLogService.instance.debug(
      'git_changes',
      'diff_loaded',
      fields: {
        'group': file.group.name,
        'hunkCount': parsed.hunks.length,
        'binary': parsed.binary,
        'truncated': parsed.truncated,
      },
    );
    return parsed;
  }

  Future<GitCommandOutput> _runOrTimeout(
    String script, {
    required int maxBytes,
    GitCommandRunner? run,
  }) async {
    try {
      return await (run ?? _run)(
        script,
        maxBytes: maxBytes,
        timeout: kGitCommandTimeout,
      );
    } on TimeoutException {
      DiagnosticsLogService.instance.warning(
        'git_changes',
        'command_timeout',
        fields: {'timeoutMs': kGitCommandTimeout.inMilliseconds},
      );
      throw const GitWorkingTreeTimeoutException();
    }
  }
}

/// Runs scripts over [session]. Completing [stop] ends a running script and
/// keeps a queued one from starting; both then throw.
GitCommandRunner _sshRunner(
  SshSession session,
  SshExecPriority priority, {
  Completer<void>? stop,
}) =>
    (script, {required maxBytes, required timeout}) =>
        session.runQueuedExec(() async {
          if (stop?.isCompleted ?? false) {
            throw const SshExecStoppedException();
          }
          final elapsed = Stopwatch()..start();
          final exec = await openSshExec(
            session.execute(kGitHostCommandLine),
            timeout,
            stop: stop?.future,
          );
          final remaining = timeout - elapsed.elapsed;
          return collectCappedSshExecOutput(
            exec,
            stdin: utf8.encode(script),
            maxBytes: maxBytes,
            timeout: remaining > Duration.zero ? remaining : Duration.zero,
            stop: stop?.future,
          );
        }, priority: priority);

/// The diff git would show once the untracked symlink [path] is added: one
/// line holding its [target]. `git diff --no-index` follows a symlink to a
/// directory instead, so the script reads the target itself.
GitFileDiff _untrackedDirectoryLinkDiff(
  String path,
  String target, {
  required int? exitCode,
}) {
  if (exitCode != 0 || target.isEmpty) {
    return GitFileDiff(
      headerLines: const <String>[],
      hunks: const <GitDiffHunk>[],
      binary: false,
      truncated: false,
      failed: true,
    );
  }
  return parseGitUnifiedDiff(
    [
      'diff --git a/$path b/$path',
      'new file mode 120000',
      '--- /dev/null',
      '+++ b/$path',
      '@@ -0,0 +1 @@',
      '+$target',
      r'\ No newline at end of file',
    ].join('\n'),
    truncated: false,
  );
}

String _randomMarker() {
  final random = math.Random();
  final suffix = List<String>.generate(
    8,
    (_) => random.nextInt(16).toRadixString(16),
  ).join();
  return '__MSSH_GIT_${suffix}__';
}

/// Writes [stdin] to [exec] and closes it, then reads at most [maxBytes] of
/// [exec]'s stdout, discarding stderr.
///
/// Once the cap is reached the channel is destroyed rather than drained, so a
/// huge diff stops streaming instead of tying up the connection. Throws
/// [TimeoutException] when the command does not finish within [timeout], and
/// treats [stop] as [readCappedSshExecOutput] does.
Future<GitCommandOutput> collectCappedSshExecOutput(
  SSHSession exec, {
  required int maxBytes,
  required Duration timeout,
  List<int>? stdin,
  Future<void>? stop,
}) async {
  final result = await readCappedSshExecOutput(
    exec,
    maxBytes: maxBytes,
    timeout: timeout,
    stdin: stdin,
    stop: stop,
  );
  return GitCommandOutput(stdout: result.stdout, truncated: result.truncated);
}

/// Quotes a host directory for a POSIX shell, expanding a leading `~` to
/// `$HOME` (quoted) the way an interactive shell would.
String gitShellPathArgument(String path) =>
    shellEscapePosixPath(path, guardLeadingDash: true);

final _gitPrelude = <String>[
  remoteSystemPathPrefix,
  'GIT_OPTIONAL_LOCKS=0',
  'GIT_LITERAL_PATHSPECS=1',
  'export PATH GIT_OPTIONAL_LOCKS GIT_LITERAL_PATHSPECS',
];

/// git with `core.fsmonitor` cleared, so no fsmonitor hook runs. An empty
/// value means "off" to every git version.
const _git = 'git -c core.fsmonitor=';

/// `git diff` with index auto-refresh off, so it never writes the index.
const _gitDiff = '$_git -c diff.autoRefreshIndex=false diff';

const _gitDiffFlags = '--no-color --no-ext-diff --no-textconv';

const _gitStatusCommand =
    '$_git -c status.renames=true -c diff.renames=true status '
    '--porcelain=v2 -z --branch --untracked-files=all';

const _reportNoDir = r'''{ printf '%s:no-dir\n' "$m"; exit 0; }''';

/// Builds a `/bin/sh` script for stdin. The body is one `{ }` group, so
/// `/bin/sh` parses all of it before running anything, and the group reads
/// `/dev/null` so no command can consume the rest of the script.
String _gitScript(String marker, List<String> lines) => [
  ..._gitPrelude,
  'm=${shellEscapePosix(marker)}',
  '{',
  ...lines,
  '} </dev/null',
  '',
].join('\n');

/// Builds the read-only `/bin/sh` script that reports the work tree
/// containing [directory]: its root, porcelain v2 status, then base-branch diff
/// metadata and file list, each in a section introduced by `<marker>:<name>`.
String buildGitWorkingTreeStatusScript(
  String directory, {
  required String marker,
  String? baseRef,
}) {
  final requestedBase = validateGitBaseRef(baseRef);
  return _gitScript(marker, [
    r'''command -v git >/dev/null 2>&1 || { printf '%s:no-git\n' "$m"; exit 0; }''',
    'cd ${gitShellPathArgument(directory)} 2>/dev/null || $_reportNoDir',
    r'if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" != true ]; then',
    // English messages, so the safe.directory refusal and "not a git
    // repository" are recognisable. Any other failure (a git that cannot run,
    // such as macOS's before the Xcode licence is accepted) is reported with
    // its exit code instead of as a missing repository.
    r'  probe=$(LC_ALL=C git rev-parse --git-dir 2>&1)',
    r'  probe_exit=$?',
    r'  case "$probe" in',
    r"""  *dubious*) printf '%s:unsafe\n' "$m" ;;""",
    r"""  *[Nn]'ot a git repository'*) printf '%s:not-repo\n' "$m" ;;""",
    // `--git-dir` succeeds inside `.git` or a bare repository: no work tree.
    r"""  *) if [ "$probe_exit" -eq 0 ]; then printf '%s:not-repo\n' "$m";""",
    r"""     else printf '%s:git-failed:%s\n' "$m" "$probe_exit"; fi ;;""",
    '  esac',
    '  exit 0',
    'fi',
    r'top=$(git rev-parse --show-toplevel 2>/dev/null)',
    'cd "\$top" 2>/dev/null || $_reportNoDir',
    r"""printf '%s:root\n%s\n' "$m" "$top" """,
    r"""printf '%s:status\n' "$m" """,
    '$_gitStatusCommand 2>/dev/null',
    r"""printf '\n%s:status-exit:%s\n' "$m" "$?" """,
    // Resolve base branch (explicit override or 5-step auto-detection) and
    // merge-base against HEAD.
    r'''
cur_branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)
mssh_ok_base() {
  case "$1" in ""|-*) return 1 ;; esac
  if [ -n "$cur_branch" ] && { [ "$1" = "$cur_branch" ] || [ "$1" = "refs/heads/$cur_branch" ]; }; then return 1; fi
  git rev-parse --verify --quiet "$1^{commit}" >/dev/null 2>&1
}
mssh_is_self_remote() {
  [ -n "$cur_branch" ] || return 1
  _mssh_ref=${1#refs/remotes/}
  case "$_mssh_ref" in
    */"$cur_branch")
      git show-ref --verify --quiet "refs/remotes/$_mssh_ref" 2>/dev/null || return 1
      _mssh_remote=${_mssh_ref%/"$cur_branch"}
      case "$_mssh_remote" in
        */*) git remote 2>/dev/null | grep -Fxq -- "$_mssh_remote" ;;
        *) return 0 ;;
      esac
      ;;
    *) return 1 ;;
  esac
}''',
    if (requestedBase != null)
      'base_ref=${shellEscapePosix(requestedBase)}'
    else
      r'''
base_ref=
if [ -n "$cur_branch" ]; then
  cand=$(git config --get "branch.$cur_branch.gh-merge-base" 2>/dev/null || true)
  if mssh_ok_base "$cand"; then base_ref=$cand; fi
fi
if [ -z "$base_ref" ] && [ -n "$cur_branch" ]; then
  created=$(git log -g --format=%gs "refs/heads/$cur_branch" 2>/dev/null | tail -n 1)
  case "$created" in
    'branch: Created from '*)
      cand=${created#'branch: Created from '}
      case "$cand" in
        HEAD|"") ;;
        refs/heads/*|refs/remotes/*|refs/tags/*)
          if ! mssh_is_self_remote "$cand" &&
             git show-ref --verify --quiet "$cand" 2>/dev/null &&
             mssh_ok_base "$cand"; then
            base_ref=$cand
          fi
          ;;
        *)
          if ! mssh_is_self_remote "$cand" && {
             git show-ref --verify --quiet "refs/heads/$cand" 2>/dev/null ||
             git show-ref --verify --quiet "refs/remotes/$cand" 2>/dev/null ||
             git show-ref --verify --quiet "refs/tags/$cand" 2>/dev/null; } &&
             mssh_ok_base "$cand"; then
            base_ref=$cand
          fi
          ;;
      esac
      ;;
  esac
fi
if [ -z "$base_ref" ]; then
  git_dir=$(git rev-parse --absolute-git-dir 2>/dev/null || true)
  if [ -n "$git_dir" ] && [ -f "$git_dir/monkeyssh-base" ]; then
    IFS= read -r cand < "$git_dir/monkeyssh-base" 2>/dev/null || cand=
    if mssh_ok_base "$cand"; then base_ref=$cand; fi
  fi
fi
if [ -z "$base_ref" ] && [ -n "$cur_branch" ]; then
  up=$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)
  if [ -n "$up" ]; then
    up_remote=$(git config --get "branch.$cur_branch.remote" 2>/dev/null || true)
    if ! mssh_is_self_remote "$up" && {
       [ -z "$up_remote" ] || [ "$up" != "$up_remote/$cur_branch" ]; }; then
      if mssh_ok_base "$up"; then base_ref=$up; fi
    fi
  fi
fi
if [ -z "$base_ref" ]; then
  origin_head=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  for cand in "$origin_head" origin/main origin/master main master; do
    if mssh_ok_base "$cand"; then base_ref=$cand; break; fi
  done
fi
if [ -z "$base_ref" ]; then
  for sym in $(git for-each-ref --format='%(refname)' 'refs/remotes/*/HEAD' 2>/dev/null); do
    cand=$(git symbolic-ref --quiet --short "$sym" 2>/dev/null || true)
    if mssh_ok_base "$cand"; then base_ref=$cand; break; fi
  done
fi''',
    r'''
merge_base=
base_error=
if [ -n "$base_ref" ]; then
  base_commit=$(git rev-parse --verify --quiet "$base_ref^{commit}" 2>/dev/null || true)
  if [ -z "$base_commit" ]; then
    base_error=ref-not-found
  else
    merge_base=$(git merge-base -- "$base_commit" HEAD 2>/dev/null || true)
    if [ -z "$merge_base" ]; then
      base_error=no-common-history
    fi
  fi
fi
if [ -n "$base_ref" ]; then printf '%s:base-ref\n%s\n' "$m" "$base_ref"; fi
if [ -n "$merge_base" ]; then printf '%s:base-oid\n%s\n' "$m" "$merge_base"; fi
if [ -n "$base_error" ]; then printf '%s:base-error\n%s\n' "$m" "$base_error"; fi
printf '%s:base-refs\n' "$m"
git for-each-ref --count=100 --sort=-committerdate --format='%(refname:short)' refs/heads refs/remotes 2>/dev/null''',
    r'if [ -n "$merge_base" ]; then',
    r"""  printf '\n%s:base-raw\n' "$m" """,
    '  $_gitDiff $_gitDiffFlags -M --raw -z "\$merge_base" -- 2>/dev/null',
    r"""  printf '\n%s:base-raw-exit:%s\n' "$m" "$?" """,
    'fi',
  ]);
}

/// A `git diff` whose line counts are read: the groups of files it counts, and
/// the arguments that say what it compares.
typedef GitDiffToCount = ({List<GitChangeGroup> groups, String compare});

/// The diffs that count the tracked files among [files]. [baseCommit] is the
/// commit that the files in [GitChangeGroup.branch] are compared with.
List<GitDiffToCount> gitDiffsToCount(
  Iterable<GitChangedFile> files, {
  String? baseCommit,
}) {
  final groups = {for (final file in files) file.group};
  return [
    for (final GitDiffToCount diff in [
      (
        groups: const [GitChangeGroup.unstaged, GitChangeGroup.conflicted],
        compare: '',
      ),
      (groups: const [GitChangeGroup.staged], compare: '--cached'),
      if (baseCommit != null)
        (
          groups: const [GitChangeGroup.branch],
          compare: '${shellEscapePosix(baseCommit)} --',
        ),
    ])
      if (diff.groups.any(groups.contains)) diff,
  ];
}

/// Builds the read-only `/bin/sh` script that prints numstat for each of
/// [diffs] in [repositoryRoot], in a section named after its first group and
/// followed by an end marker.
String buildGitTrackedCountsScript(
  String repositoryRoot, {
  required String marker,
  required List<GitDiffToCount> diffs,
}) => _gitScript(marker, [
  'cd ${gitShellPathArgument(repositoryRoot)} 2>/dev/null || $_reportNoDir',
  for (final (:groups, :compare) in diffs) ...[
    "printf '\\n%s:${groups.first.name}\\n' \"\$m\"",
    '$_gitDiff $_gitDiffFlags -M --numstat -z $compare 2>/dev/null',
    "printf '\\n%s:${groups.first.name}-end\\n' \"\$m\"",
  ],
]);

/// Builds the read-only `/bin/sh` script that prints [file]'s unified diff
/// from [repositoryRoot], in a `<marker>:diff` section followed by the exit
/// code.
String buildGitFileDiffScript({
  required String repositoryRoot,
  required GitChangedFile file,
  required String marker,
  String? baseCommit,
}) {
  final cd =
      'cd ${gitShellPathArgument(repositoryRoot)} 2>/dev/null || $_reportNoDir';
  const printDiff = r"""printf '%s:diff\n' "$m" """;
  const printExit = r"""printf '\n%s:exit:%s\n' "$m" "$?" """;
  if (file.group == GitChangeGroup.untracked) {
    // `./` keeps a file named `-` from being read as stdin. A symlink to a
    // directory would be diffed as that directory, so it reports its target.
    return _gitScript(marker, [
      cd,
      'p=${shellEscapePosix('./${file.path}')}',
      r'if [ -L "$p" ] && [ -d "$p" ]; then',
      r"""  printf '%s:link\n' "$m" """,
      r'  t=$(readlink "$p" 2>/dev/null)',
      r'  e=$?',
      r"""  printf '%s\n%s:exit:%s\n' "$t" "$m" "$e" """,
      'else',
      '  $printDiff',
      '  $_gitDiff --no-index $_gitDiffFlags -- /dev/null "\$p" 2>/dev/null',
      '  $printExit',
      'fi',
    ]);
  }
  final path = shellEscapePosix(file.path);
  final original = file.originalPath;
  final pathspec = original == null
      ? path
      : '$path ${shellEscapePosix(original)}';
  final diff = switch (file.group) {
    GitChangeGroup.branch =>
      '$_gitDiff $_gitDiffFlags -M ${shellEscapePosix(baseCommit!)} -- $pathspec',
    GitChangeGroup.staged =>
      '$_gitDiff --cached $_gitDiffFlags -M -- $pathspec',
    GitChangeGroup.unstaged => '$_gitDiff $_gitDiffFlags -M -- $pathspec',
    // Untracked files returned above.
    GitChangeGroup.conflicted ||
    GitChangeGroup.untracked => '$_gitDiff $_gitDiffFlags -- $path',
  };
  return _gitScript(marker, [cd, printDiff, '$diff 2>/dev/null', printExit]);
}

const _gitUntrackedCountPythonScript = r'''
import os,sys
out=sys.stdout.buffer
for f in sys.argv[1:]:
  try:
    if os.path.islink(f):
      out.write(b"1\t0\t"+os.fsencode(f)+b"\0")
      continue
    if not os.path.isfile(f):
      continue
    with open(f,"rb") as fp:
      head=fp.read(8000)
      if b"\0" in head:
        out.write(b"-\t-\t"+os.fsencode(f)+b"\0")
        continue
      if not head:
        out.write(b"0\t0\t"+os.fsencode(f)+b"\0")
        continue
      lines=head.count(b"\n")
      last=head[-1]
      while True:
        chunk=fp.read(65536)
        if not chunk:
          break
        lines+=chunk.count(b"\n")
        last=chunk[-1]
      if last!=10:
        lines+=1
      out.write(f"{lines}\t0\t".encode()+os.fsencode(f)+b"\0")
  except OSError:
    pass
''';

/// Builds the read-only `/bin/sh` script that prints numstat for each
/// untracked path against `/dev/null`, or null when [paths] is empty.
///
/// Reads at most [kGitUntrackedCountLimit] paths and stops adding paths once
/// the quoted list reaches [kGitUntrackedCountMaxScriptChars].
({String script, String marker})? buildGitUntrackedCountsScript({
  required String repositoryRoot,
  required List<String> paths,
  required String marker,
}) {
  final quoted = <String>[];
  var length = 0;
  for (final path in paths) {
    if (quoted.length >= kGitUntrackedCountLimit) {
      break;
    }
    // Directories (nested repositories) have no line count.
    if (path.endsWith('/')) {
      continue;
    }
    // `./` keeps a file named `-` from being read as stdin.
    final argument = shellEscapePosix('./$path');
    if (length + argument.length + 1 > kGitUntrackedCountMaxScriptChars) {
      break;
    }
    quoted.add(argument);
    length += argument.length + 1;
  }
  if (quoted.isEmpty) {
    return null;
  }
  return (
    script: _gitScript(marker, [
      'cd ${gitShellPathArgument(repositoryRoot)} 2>/dev/null || exit 0',
      r"""printf '%s:counts\n' "$m" """,
      // Count all untracked files in a single process when python3 is
      // available (~50x faster than forking `git diff --no-index` per file),
      // matching git's NUL-in-first-8000-bytes binary heuristic and line rules.
      'if command -v python3 >/dev/null 2>&1; then',
      "  python3 -c '$_gitUntrackedCountPythonScript' -- ${quoted.join(' ')} 2>/dev/null",
      'else',
      '  for f in ${quoted.join(' ')}; do',
      // A symlink to a directory adds one line, its target.
      r'''    if [ -L "$f" ] && [ -d "$f" ]; then printf '1\t0\t%s\0' "$f"''',
      '    else $_gitDiff --no-index --numstat -z -- /dev/null "\$f" 2>/dev/null',
      '    fi',
      '  done',
      'fi',
      r"""printf '\n%s:end\n' "$m" """,
    ]),
    marker: marker,
  );
}

/// Splits [output] into `<marker>:<name>` sections. A section's payload runs
/// to the next marker, minus the newline that introduces it.
Map<String, String> _gitSections(String output, String marker) {
  final sections = <String, String>{};
  final parts = output.split('$marker:');
  for (final part in parts.skip(1)) {
    final newline = part.indexOf('\n');
    final name = newline < 0 ? part : part.substring(0, newline);
    var payload = newline < 0 ? '' : part.substring(newline + 1);
    if (payload.endsWith('\n')) {
      payload = payload.substring(0, payload.length - 1);
    }
    sections.putIfAbsent(name.trim(), () => payload);
  }
  return sections;
}

int? _sectionExitCode(Map<String, String> sections, String prefix) {
  for (final name in sections.keys) {
    if (name.startsWith('$prefix:')) {
      return int.tryParse(name.substring(prefix.length + 1));
    }
  }
  return null;
}

/// Parses the output of [buildGitWorkingTreeStatusScript].
GitWorkingTreeSnapshot parseGitWorkingTreeOutput(
  String output, {
  required String marker,
  required bool outputTruncated,
  required DateTime refreshedAt,
  int maxEntries = kGitStatusMaxEntries,
}) {
  final sections = _gitSections(output, marker);
  GitWorkingTreeSnapshot early(GitWorkingTreeState state) =>
      GitWorkingTreeSnapshot(state: state, refreshedAt: refreshedAt);
  if (sections.containsKey('no-git')) {
    return early(GitWorkingTreeState.gitUnavailable);
  }
  if (sections.containsKey('no-dir')) {
    return early(GitWorkingTreeState.missingDirectory);
  }
  if (sections.containsKey('unsafe')) {
    return early(GitWorkingTreeState.unsafeRepository);
  }
  if (sections.containsKey('not-repo')) {
    return early(GitWorkingTreeState.notRepository);
  }
  final probeExitCode = _sectionExitCode(sections, 'git-failed');
  if (probeExitCode != null) {
    return GitWorkingTreeSnapshot(
      state: GitWorkingTreeState.failed,
      refreshedAt: refreshedAt,
      exitCode: probeExitCode,
    );
  }
  final status = sections['status'];
  if (status == null) {
    return early(GitWorkingTreeState.failed);
  }
  final exitCode = _sectionExitCode(sections, 'status-exit');
  if (exitCode != null && exitCode != 0) {
    return GitWorkingTreeSnapshot(
      state: GitWorkingTreeState.failed,
      refreshedAt: refreshedAt,
      repositoryRoot: sections['root'],
      exitCode: exitCode,
    );
  }
  final statusFinished = exitCode != null;
  final parsed = parseGitStatusPorcelainV2Z(
    status,
    // A cut-off read ends mid-entry; drop the partial tail.
    complete: statusFinished,
    maxEntries: maxEntries,
  );
  final files = parsed.files;

  final statusTruncated =
      outputTruncated || !statusFinished || parsed.truncated;
  final baseBranch = _nonEmptySection(sections['base-ref']);
  final rawBaseOid = _nonEmptySection(sections['base-oid']);
  final baseMergeBase =
      rawBaseOid != null && _gitCommitOidPattern.hasMatch(rawBaseOid)
      ? rawBaseOid
      : null;
  final baseCandidates = parseGitBaseBranchCandidates(
    sections['base-refs'] ?? '',
    currentBranch: parsed.branch,
    activeBaseBranch: baseBranch,
  );
  final rawBaseError = _nonEmptySection(sections['base-error']);
  GitBaseComparisonError? baseError;
  int? baseExitCode;
  final baseFiles = <GitChangedFile>[];
  var baseTruncated = false;
  if (baseBranch != null) {
    if (rawBaseError == 'ref-not-found') {
      baseError = GitBaseComparisonError.refNotFound;
    } else if (rawBaseError == 'no-common-history') {
      baseError = GitBaseComparisonError.noCommonHistory;
    } else if (baseMergeBase == null) {
      if (outputTruncated) {
        baseTruncated = true;
      } else {
        baseError = GitBaseComparisonError.noCommonHistory;
      }
    } else {
      final baseRaw = sections['base-raw'];
      final baseRawExit = _sectionExitCode(sections, 'base-raw-exit');
      final baseRawFinished = baseRawExit != null;
      if (baseRawExit != null && baseRawExit != 0) {
        baseError = GitBaseComparisonError.diffFailed;
        baseExitCode = baseRawExit;
      } else if (baseRaw == null) {
        if (outputTruncated) {
          baseTruncated = true;
        } else {
          baseError = GitBaseComparisonError.diffFailed;
        }
      } else {
        final conflictedPaths = <String>{};
        for (final file in files) {
          if (file.group == GitChangeGroup.conflicted) {
            conflictedPaths.add(file.path);
            baseFiles.add(file);
          } else if (file.group == GitChangeGroup.untracked) {
            baseFiles.add(file);
          }
        }
        final parsedBase = parseGitDiffRawZ(
          baseRaw,
          complete: baseRawFinished,
          maxEntries: maxEntries,
        );
        for (final file in parsedBase.files) {
          if (conflictedPaths.contains(file.path)) {
            continue;
          }
          baseFiles.add(file);
        }
        baseTruncated =
            statusTruncated || !baseRawFinished || parsedBase.truncated;
        if (baseFiles.length > maxEntries) {
          baseFiles.removeRange(maxEntries, baseFiles.length);
          baseTruncated = true;
        }
        baseFiles.sort(_compareChangedFiles);
      }
    }
  }

  return GitWorkingTreeSnapshot(
    state: GitWorkingTreeState.ready,
    refreshedAt: refreshedAt,
    files: files,
    repositoryRoot: sections['root'],
    branch: parsed.branch,
    detached: parsed.detached,
    truncated: statusTruncated,
    baseBranch: baseBranch,
    baseMergeBase: baseMergeBase,
    baseBranchCandidates: baseCandidates,
    baseFiles: baseFiles,
    baseTruncated: baseTruncated,
    baseError: baseError,
    baseExitCode: baseExitCode,
  );
}

String? _nonEmptySection(String? value) {
  if (value == null) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// Parses newline-separated `git for-each-ref --format='%(refname:short)'`
/// output into deduplicated candidate base branches, excluding `*/HEAD`
/// symbolic aliases and [currentBranch], with [activeBaseBranch] first.
List<String> parseGitBaseBranchCandidates(
  String payload, {
  String? currentBranch,
  String? activeBaseBranch,
}) {
  final out = <String>[];
  final seen = <String>{};
  void add(String? raw) {
    final ref = validateGitBaseRef(raw);
    if (ref == null) return;
    if (ref == 'HEAD' || ref.endsWith('/HEAD')) return;
    if (currentBranch != null && ref == currentBranch) return;
    if (seen.add(ref)) {
      out.add(ref);
    }
  }

  add(activeBaseBranch);
  for (final line in payload.split('\n')) {
    add(line);
  }
  return out;
}

/// Parses `git diff --raw -z -M` output into [GitChangeGroup.branch] entries.
///
/// When [complete] is false the payload was cut off, so its trailing partial
/// field is dropped and [truncated] is true.
({List<GitChangedFile> files, bool truncated}) parseGitDiffRawZ(
  String payload, {
  bool complete = true,
  int maxEntries = kGitStatusMaxEntries,
}) {
  final tokens = payload.split('\u0000');
  if (tokens.isNotEmpty) {
    tokens.removeLast();
  }
  final files = <GitChangedFile>[];
  var truncated = !complete;
  var index = 0;
  while (index < tokens.length) {
    final header = tokens[index++];
    if (!header.startsWith(':')) {
      continue;
    }
    if (files.length >= maxEntries) {
      truncated = true;
      break;
    }
    final fields = header.substring(1).split(' ');
    if (fields.length < 5 || fields[4].isEmpty) {
      continue;
    }
    final oldMode = fields[0];
    final newMode = fields[1];
    final status = fields[4];
    final kind = gitChangeKindForStatusLetter(status[0]);
    if (kind == null) {
      // Skip the path token(s) associated with an unrecognized record.
      if (index < tokens.length) index++;
      continue;
    }
    final isRenameOrCopy =
        kind == GitChangeKind.renamed || kind == GitChangeKind.copied;
    if (isRenameOrCopy) {
      if (index + 1 >= tokens.length) {
        truncated = true;
        break;
      }
      final originalPath = tokens[index++];
      final path = tokens[index++];
      if (path.isEmpty) continue;
      files.add(
        GitChangedFile(
          path: path,
          originalPath: originalPath.isEmpty ? null : originalPath,
          group: GitChangeGroup.branch,
          kind: kind,
          isSubmodule: oldMode == '160000' || newMode == '160000',
        ),
      );
    } else {
      if (index >= tokens.length) {
        truncated = true;
        break;
      }
      final path = tokens[index++];
      if (path.isEmpty) continue;
      if (kind == GitChangeKind.conflicted) {
        continue;
      }
      files.add(
        GitChangedFile(
          path: path,
          group: GitChangeGroup.branch,
          kind: kind,
          isSubmodule: oldMode == '160000' || newMode == '160000',
        ),
      );
    }
  }
  return (files: files, truncated: truncated);
}

/// Parses the output of [buildGitTrackedCountsScript] into counts keyed by path
/// for each group of files.
Map<GitChangeGroup, Map<String, GitLineCounts>> parseGitTrackedCounts(
  String output, {
  required String marker,
  required List<GitDiffToCount> diffs,
}) {
  final sections = _gitSections(output, marker);
  return {
    for (final (:groups, compare: _) in diffs)
      for (final group in groups)
        group: parseGitNumstatZ(
          sections[groups.first.name] ?? '',
          // A section is whole only when its end marker follows it; a cut-off
          // one ends in a partial path that could match another file.
          complete: sections.containsKey('${groups.first.name}-end'),
        ),
  };
}

/// Parses `git diff --numstat -z` output into counts keyed by path (the new
/// path for renames). A later entry for the same path wins, which for an
/// unmerged path is its working-tree side.
///
/// When [complete] is false the payload was cut off, so its last field is a
/// partial path and is dropped.
Map<String, GitLineCounts> parseGitNumstatZ(
  String payload, {
  bool complete = true,
}) {
  final counts = <String, GitLineCounts>{};
  final tokens = payload.split('\u0000');
  if (!complete && tokens.isNotEmpty) {
    tokens.removeLast();
  }
  var index = 0;
  while (index < tokens.length) {
    final token = tokens[index++];
    final firstTab = token.indexOf('\t');
    final secondTab = firstTab < 0 ? -1 : token.indexOf('\t', firstTab + 1);
    if (secondTab < 0) {
      continue;
    }
    final added = token.substring(0, firstTab);
    final removed = token.substring(firstTab + 1, secondTab);
    var path = token.substring(secondTab + 1);
    if (path.isEmpty) {
      // Rename or copy: the old and new paths follow as their own fields.
      if (index + 1 >= tokens.length) {
        break;
      }
      index++;
      path = tokens[index++];
    }
    if (path.isEmpty) {
      continue;
    }
    if (added == '-' && removed == '-') {
      counts[path] = const GitLineCounts.binary();
      continue;
    }
    final addedCount = int.tryParse(added);
    final removedCount = int.tryParse(removed);
    if (addedCount == null || removedCount == null) {
      continue;
    }
    counts[path] = GitLineCounts(added: addedCount, removed: removedCount);
  }
  return counts;
}

/// Parses `git status --porcelain=v2 -z --branch` output.
///
/// When [complete] is false the payload was cut off, so the final field is
/// treated as partial and dropped.
({List<GitChangedFile> files, String? branch, bool detached, bool truncated})
parseGitStatusPorcelainV2Z(
  String payload, {
  bool complete = true,
  int maxEntries = kGitStatusMaxEntries,
}) {
  final tokens = payload.split('\u0000');
  // A complete payload ends with a NUL, leaving one empty trailing field; a
  // cut-off one ends mid-field. Either way the last field is not an entry.
  if (tokens.isNotEmpty) {
    tokens.removeLast();
  }
  final files = <GitChangedFile>[];
  String? branch;
  var detached = false;
  var truncated = !complete;
  var index = 0;
  while (index < tokens.length) {
    final token = tokens[index++];
    if (token.startsWith('# ')) {
      if (token.startsWith('# branch.head ')) {
        final head = token.substring('# branch.head '.length);
        if (head == '(detached)') {
          detached = true;
        } else {
          branch = head;
        }
      }
      continue;
    }
    if (files.length >= maxEntries) {
      truncated = true;
      break;
    }
    if (token.startsWith('? ')) {
      files.add(
        GitChangedFile(
          path: token.substring(2),
          group: GitChangeGroup.untracked,
          kind: GitChangeKind.untracked,
        ),
      );
      continue;
    }
    if (token.startsWith('1 ')) {
      final fields = _splitStatusFields(token, 8);
      if (fields == null) {
        continue;
      }
      _addTrackedEntries(
        files,
        code: fields.code,
        path: fields.path,
        submodule: fields.submodule,
      );
      continue;
    }
    if (token.startsWith('2 ')) {
      final fields = _splitStatusFields(token, 9);
      if (fields == null) {
        continue;
      }
      if (index >= tokens.length) {
        truncated = true;
        break;
      }
      final originalPath = tokens[index++];
      _addTrackedEntries(
        files,
        code: fields.code,
        path: fields.path,
        submodule: fields.submodule,
        originalPath: originalPath,
      );
      continue;
    }
    if (token.startsWith('u ')) {
      final fields = _splitStatusFields(token, 10);
      if (fields == null) {
        continue;
      }
      files.add(
        GitChangedFile(
          path: fields.path,
          group: GitChangeGroup.conflicted,
          kind: GitChangeKind.conflicted,
          statusCode: fields.code,
          isSubmodule: fields.submodule,
        ),
      );
    }
    // `!` (ignored) entries are not requested and are skipped if present.
  }
  // One record can add two entries (staged and unstaged), so the last one
  // read may have overshot the cap.
  if (files.length > maxEntries) {
    files.removeRange(maxEntries, files.length);
    truncated = true;
  }
  files.sort(_compareChangedFiles);
  return (
    files: files,
    branch: branch,
    detached: detached,
    truncated: truncated,
  );
}

({String code, bool submodule, String path})? _splitStatusFields(
  String token,
  int fieldsBeforePath,
) {
  var start = 0;
  final fields = <String>[];
  for (var i = 0; i < fieldsBeforePath; i++) {
    final space = token.indexOf(' ', start);
    if (space < 0) {
      return null;
    }
    fields.add(token.substring(start, space));
    start = space + 1;
  }
  final path = token.substring(start);
  if (fields.length < 3 || fields[1].length != 2 || path.isEmpty) {
    return null;
  }
  return (code: fields[1], submodule: fields[2].startsWith('S'), path: path);
}

void _addTrackedEntries(
  List<GitChangedFile> files, {
  required String code,
  required String path,
  required bool submodule,
  String? originalPath,
}) {
  final indexKind = gitChangeKindForStatusLetter(code[0]);
  final worktreeKind = gitChangeKindForStatusLetter(code[1]);
  bool movesPath(GitChangeKind kind) =>
      kind == GitChangeKind.renamed || kind == GitChangeKind.copied;
  if (indexKind != null) {
    files.add(
      GitChangedFile(
        path: path,
        group: GitChangeGroup.staged,
        kind: indexKind,
        originalPath: movesPath(indexKind) ? originalPath : null,
        isSubmodule: submodule,
      ),
    );
  }
  if (worktreeKind != null) {
    files.add(
      GitChangedFile(
        path: path,
        group: GitChangeGroup.unstaged,
        kind: worktreeKind,
        originalPath: movesPath(worktreeKind) ? originalPath : null,
        isSubmodule: submodule,
      ),
    );
  }
}

int _compareChangedFiles(GitChangedFile a, GitChangedFile b) {
  final group = a.group.index.compareTo(b.group.index);
  return group != 0 ? group : a.path.compareTo(b.path);
}

final _hunkHeaderPattern = RegExp(
  r'^@@+ -(\d+)(?:,(\d+))?(?: -\d+(?:,\d+)?)* \+(\d+)(?:,(\d+))? @@+',
);

/// Parses one file's unified diff into header lines and hunks.
///
/// [truncated] marks output that stopped at the size cap.
GitFileDiff parseGitUnifiedDiff(String text, {required bool truncated}) {
  final headerLines = <String>[];
  final hunks = <GitDiffHunk>[];
  var binary = false;
  String? header;
  var body = <String>[];
  RegExpMatch? match;

  void flush() {
    final current = header;
    if (current == null) {
      return;
    }
    hunks.add(
      GitDiffHunk(
        header: current,
        lines: body,
        oldStart: int.tryParse(match?.group(1) ?? ''),
        oldCount: _hunkCount(match?.group(2)),
        newStart: int.tryParse(match?.group(3) ?? ''),
        newCount: _hunkCount(match?.group(4)),
      ),
    );
    header = null;
    body = <String>[];
  }

  final lines = text.isEmpty ? const <String>[] : text.split('\n');
  for (final line in lines) {
    if (line.startsWith('@@')) {
      flush();
      header = line;
      match = _hunkHeaderPattern.firstMatch(line);
      continue;
    }
    if (header == null) {
      if (line.startsWith('Binary files ') ||
          line.startsWith('GIT binary patch')) {
        binary = true;
      }
      if (line.isNotEmpty) {
        headerLines.add(line);
      }
      continue;
    }
    if (line.startsWith('diff --git ') || line.startsWith('diff --cc ')) {
      // A second file section (not expected for one path): keep it as
      // header text rather than folding it into the previous hunk.
      flush();
      headerLines.add(line);
      continue;
    }
    body.add(line);
  }
  // Drop the empty field left by a trailing newline.
  if (body.isNotEmpty && body.last.isEmpty) {
    body.removeLast();
  }
  flush();
  return GitFileDiff(
    headerLines: headerLines,
    hunks: hunks,
    binary: binary,
    truncated: truncated,
  );
}

int? _hunkCount(String? value) => value == null ? 1 : int.tryParse(value);

/// Number of unchanged new-file lines between [previous] and [next], or
/// before [next] when [previous] is null. Null when the headers carry no
/// line numbers.
int? gitUnchangedLinesBetween(GitDiffHunk? previous, GitDiffHunk next) {
  final nextStart = next.newStart;
  if (nextStart == null) {
    return null;
  }
  if (previous == null) {
    return math.max(0, nextStart - 1);
  }
  final previousStart = previous.newStart;
  final previousCount = previous.newCount;
  if (previousStart == null || previousCount == null) {
    return null;
  }
  return math.max(0, nextStart - (previousStart + previousCount));
}

/// Short label for a change group, as used in prompts and headers.
String gitChangeGroupLabel(GitChangeGroup group) => switch (group) {
  GitChangeGroup.conflicted => 'conflicts',
  GitChangeGroup.branch => 'changed',
  GitChangeGroup.staged => 'staged',
  GitChangeGroup.unstaged => 'unstaged',
  GitChangeGroup.untracked => 'untracked',
};

/// Builds a prompt that quotes [hunk] of [file] for the agent, leaving the
/// caret after it for the user's question.
///
/// Long hunks are cut to [kGitHunkPromptMaxLines] lines and
/// [kGitHunkPromptMaxChars] characters, with a note saying so. [cutOff]
/// marks the last hunk of a diff that stopped at [kGitDiffMaxBytes], which
/// may be incomplete, and the prompt says so.
String buildGitHunkPrompt({
  required GitChangedFile file,
  required GitDiffHunk hunk,
  bool cutOff = false,
  String? repositoryRoot,
  String? baseBranch,
}) {
  final quoted = <String>[hunk.header];
  var chars = hunk.header.length;
  var omitted = 0;
  for (var i = 0; i < hunk.lines.length; i++) {
    final line = hunk.lines[i];
    if (quoted.length > kGitHunkPromptMaxLines ||
        chars + line.length + 1 > kGitHunkPromptMaxChars) {
      omitted = hunk.lines.length - i;
      break;
    }
    quoted.add(line);
    chars += line.length + 1;
  }
  final quotedText = quoted.join('\n');
  final fence = markdownFenceFor(quotedText);
  final baseLabel = baseBranch?.trim();
  final where = switch (file.group) {
    GitChangeGroup.branch =>
      baseLabel != null && baseLabel.isNotEmpty
          ? 'a change vs $baseLabel'
          : 'a branch change',
    GitChangeGroup.staged => 'a staged change',
    GitChangeGroup.unstaged => 'an unstaged change',
    GitChangeGroup.untracked => 'an untracked file',
    GitChangeGroup.conflicted => 'a merge conflict',
  };
  final location = repositoryRoot != null && repositoryRoot.trim().isNotEmpty
      ? repositoryRoot
      : 'the working tree';
  final buffer = StringBuffer()
    ..writeln('About this hunk in ${file.path} ($where in $location):')
    ..writeln()
    ..writeln('${fence}diff')
    ..writeln(quotedText)
    ..writeln(fence);
  if (omitted > 0) {
    buffer.writeln('($omitted more lines of this hunk not shown)');
  }
  if (cutOff) {
    buffer.writeln(
      '(the diff was cut off at ${kGitDiffMaxBytes ~/ 1024} KB, so this hunk '
      'may be incomplete)',
    );
  }
  buffer.writeln();
  return buffer.toString();
}

/// Repository root of the in-app App Review demo workspace.
const _appReviewDemoRepositoryRoot = '/home/reviewer/work/monkeyssh-demo';

/// A canned work tree for the in-app App Review demo host, whose transport
/// answers commands by name and cannot run the status script.
class _AppReviewDemoGitWorkingTreeService extends GitWorkingTreeService {
  _AppReviewDemoGitWorkingTreeService() : super(_unsupported);

  static Future<GitCommandOutput> _unsupported(
    String script, {
    required int maxBytes,
    required Duration timeout,
  }) => throw UnsupportedError('The demo host runs no git scripts.');

  static const _diffs = <String, String>{
    'README.md':
        'diff --git a/README.md b/README.md\n'
        '--- a/README.md\n'
        '+++ b/README.md\n'
        '@@ -1,3 +1,4 @@\n'
        ' # MonkeySSH App Review Demo\n'
        ' \n'
        '-This is a local demo workspace.\n'
        '+This is an in-app local demo workspace. It does not require a '
        'private SSH\n'
        '+server, but it behaves like a connected terminal for review.\n',
    'src/main.dart':
        'diff --git a/src/main.dart b/src/main.dart\n'
        '--- a/src/main.dart\n'
        '+++ b/src/main.dart\n'
        '@@ -1,3 +1,3 @@\n'
        ' void main() {\n'
        "-  print('Hello, world');\n"
        "+  print('MonkeySSH App Review Demo');\n"
        ' }\n',
    'deploy-demo.sh':
        'diff --git a/deploy-demo.sh b/deploy-demo.sh\n'
        'new file mode 100755\n'
        '--- /dev/null\n'
        '+++ b/deploy-demo.sh\n'
        '@@ -0,0 +1,2 @@\n'
        '+#!/bin/sh\n'
        '+echo "dry-run deploy complete"\n',
  };

  @override
  Future<GitWorkingTreeSnapshot> loadStatus(
    String directory, {
    String? baseRef,
  }) async {
    final path = directory.startsWith('~')
        ? '/home/reviewer${directory.substring(1)}'
        : directory;
    final inWorkspace =
        path == _appReviewDemoRepositoryRoot ||
        path.startsWith('$_appReviewDemoRepositoryRoot/');
    if (!inWorkspace) {
      return GitWorkingTreeSnapshot(
        state: GitWorkingTreeState.notRepository,
        refreshedAt: _clock(),
      );
    }
    return GitWorkingTreeSnapshot(
      state: GitWorkingTreeState.ready,
      refreshedAt: _clock(),
      repositoryRoot: _appReviewDemoRepositoryRoot,
      branch: 'main',
      files: const [
        GitChangedFile(
          path: 'README.md',
          group: GitChangeGroup.staged,
          kind: GitChangeKind.modified,
          counts: GitLineCounts(added: 2, removed: 1),
        ),
        GitChangedFile(
          path: 'src/main.dart',
          group: GitChangeGroup.unstaged,
          kind: GitChangeKind.modified,
          counts: GitLineCounts(added: 1, removed: 1),
        ),
        GitChangedFile(
          path: 'deploy-demo.sh',
          group: GitChangeGroup.untracked,
          kind: GitChangeKind.untracked,
        ),
      ],
    );
  }

  /// The canned list already carries its counts.
  @override
  Future<Map<String, GitLineCounts>> loadTrackedCounts(
    GitWorkingTreeSnapshot snapshot,
    List<GitChangedFile> files,
  ) async => const {};

  @override
  Future<Map<String, GitLineCounts>> loadUntrackedCounts(
    String repositoryRoot,
    List<String> paths,
  ) async => {
    if (paths.contains('deploy-demo.sh'))
      'deploy-demo.sh': const GitLineCounts(added: 2, removed: 0),
  };

  @override
  Future<GitFileDiff> loadDiff(
    String repositoryRoot,
    GitChangedFile file, {
    String? baseCommit,
  }) async {
    final diff = _diffs[file.path];
    if (diff == null) {
      return GitFileDiff(
        headerLines: const <String>[],
        hunks: const <GitDiffHunk>[],
        binary: false,
        truncated: false,
        failed: true,
      );
    }
    return parseGitUnifiedDiff(diff, truncated: false);
  }
}
