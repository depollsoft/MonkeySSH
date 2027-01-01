import 'dart:async';

import 'package:collection/collection.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/git_working_tree.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/git_working_tree_service.dart';
import '../../domain/services/ssh_service.dart';
import '../models/acp_timeline.dart';
import 'acp_diff.dart';
import 'brand_empty_state.dart';
import 'brand_error_state.dart';
import 'cursor_block.dart';
import 'terminal_overlay_focus.dart';

/// Opens the read-only "Working tree changes" sheet for [directory].
///
/// [service] is null when the window has no connection that can run git;
/// [unavailableMessage] then explains why. When [canAskAgent] is true each
/// hunk offers "Ask agent", and the future completes with the quoted prompt
/// for the caller to insert. It completes with null otherwise.
Future<String?> showWorkingTreeChangesSheet({
  required BuildContext context,
  required GitWorkingTreeService? service,
  required String? directory,
  List<String> directories = const <String>[],
  String? unavailableMessage,
  bool canAskAgent = false,
}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  useSafeArea: true,
  requestFocus: terminalOverlayRouteRequestFocus(context),
  builder: (context) => DraggableScrollableSheet(
    initialChildSize: 0.75,
    minChildSize: 0.4,
    maxChildSize: 0.95,
    expand: false,
    builder: (context, scrollController) => WorkingTreeChangesSheet(
      service: service,
      directory: directory,
      directories: directories,
      unavailableMessage: unavailableMessage,
      canAskAgent: canAskAgent,
      scrollController: scrollController,
    ),
  ),
);

/// Why the working tree cannot be read through [session], or null when it
/// can. [session] is null when the window has no live connection.
String? workingTreeChangesUnavailableReason(SshSession? session) {
  if (session == null) {
    return 'Connect to the host to read its working tree.';
  }
  if (session.remoteIsWindows) {
    return 'Working tree changes need a POSIX shell on the host, so Windows '
        'hosts are not supported yet.';
  }
  return null;
}

/// Resolves all candidate host directories "Working tree changes" can inspect,
/// ordered with the active MonkeyMux worktrees first (most recent first) and
/// the window's base directory last.
///
/// When [paneContext] comes from a fresh server query it is authoritative
/// (including after worktrees are cleared); otherwise [cachedWorktreePaths]
/// and [cachedWorktreePath] apply.
List<String> resolveWorkingTreeChangesDirectories({
  required TmuxPaneContext? paneContext,
  List<String> cachedWorktreePaths = const <String>[],
  String? cachedWorktreePath,
  String? nativeSessionCwd,
  String? fallbackDirectory,
}) {
  String? nonEmpty(String? value) {
    if (value == null) return null;
    return value.trim().isEmpty ? null : value;
  }

  String dedupeKey(String path) {
    var normalized = path;
    while (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  final out = <String>[];
  final seen = <String>{};
  void add(String? candidate) {
    final value = nonEmpty(candidate);
    if (value == null) return;
    if (seen.add(dedupeKey(value))) {
      out.add(value);
    }
  }

  if (paneContext != null) {
    for (final path in paneContext.effectiveWorktreePaths) {
      add(path);
    }
  } else {
    for (final path in cachedWorktreePaths) {
      add(path);
    }
    add(cachedWorktreePath);
  }
  add(
    nonEmpty(nativeSessionCwd) ??
        nonEmpty(paneContext?.currentPath) ??
        nonEmpty(fallbackDirectory),
  );
  return out;
}

/// Resolves the primary host directory "Working tree changes" should inspect.
String? resolveWorkingTreeChangesDirectory({
  required TmuxPaneContext? paneContext,
  List<String> cachedWorktreePaths = const <String>[],
  String? cachedWorktreePath,
  String? nativeSessionCwd,
  String? fallbackDirectory,
}) => resolveWorkingTreeChangesDirectories(
  paneContext: paneContext,
  cachedWorktreePaths: cachedWorktreePaths,
  cachedWorktreePath: cachedWorktreePath,
  nativeSessionCwd: nativeSessionCwd,
  fallbackDirectory: fallbackDirectory,
).firstOrNull;

/// Computes compact, unique display labels for [directories] in the switcher.
List<String> workingTreeDirectoryLabels(List<String> directories) {
  List<String> segmentsOf(String path) {
    final trimmed = path.trim();
    final parts = trimmed.split('/').where((part) => part.isNotEmpty).toList();
    return parts.isEmpty ? [trimmed] : parts;
  }

  final segmented = [for (final dir in directories) segmentsOf(dir)];
  final depths = List<int>.filled(directories.length, 1);

  String labelAt(int index) {
    final parts = segmented[index];
    final take = depths[index].clamp(1, parts.length);
    return parts.sublist(parts.length - take).join('/');
  }

  var changed = true;
  while (changed) {
    changed = false;
    final groups = <String, List<int>>{};
    for (var i = 0; i < directories.length; i++) {
      groups.putIfAbsent(labelAt(i), () => <int>[]).add(i);
    }
    for (final indices in groups.values) {
      if (indices.length <= 1) continue;
      for (final index in indices) {
        if (depths[index] < segmented[index].length) {
          depths[index]++;
          changed = true;
        }
      }
    }
  }

  return [for (var i = 0; i < directories.length; i++) labelAt(i)];
}

/// Formats [time] as a clock time with seconds, such as `14:03:12` or
/// `2:03:12 PM`.
String formatWorkingTreeRefreshTime(
  DateTime time, {
  required bool use24HourFormat,
}) {
  String two(int value) => value.toString().padLeft(2, '0');
  final minutes = two(time.minute);
  final seconds = two(time.second);
  if (use24HourFormat) {
    return '${two(time.hour)}:$minutes:$seconds';
  }
  final hour = time.hour % 12 == 0 ? 12 : time.hour % 12;
  final period = time.hour < 12 ? 'AM' : 'PM';
  return '$hour:$minutes:$seconds $period';
}

/// The contents of the "Working tree changes" sheet: a grouped list of
/// changed files that opens into per-file, per-hunk diffs.
///
/// This shows what git sees in the directory, not who made the change, so it
/// never claims authorship.
class WorkingTreeChangesSheet extends StatefulWidget {
  /// Creates the sheet contents.
  const WorkingTreeChangesSheet({
    required this.service,
    required this.directory,
    required this.scrollController,
    super.key,
    this.directories = const <String>[],
    this.unavailableMessage,
    this.canAskAgent = false,
  });

  /// Reads git on the host, or null when no connection can.
  final GitWorkingTreeService? service;

  /// The window's primary working directory on the host, when known.
  final String? directory;

  /// Ordered candidate directories (for example active worktrees plus the base
  /// repository) shown in a switcher when more than one is available.
  final List<String> directories;

  /// Why changes cannot be read here, shown instead of loading.
  final String? unavailableMessage;

  /// Whether hunks offer "Ask agent".
  final bool canAskAgent;

  /// The sheet's scroll controller, shared by the file list and the diff.
  final ScrollController scrollController;

  @override
  State<WorkingTreeChangesSheet> createState() =>
      _WorkingTreeChangesSheetState();
}

class _WorkingTreeChangesSheetState extends State<WorkingTreeChangesSheet> {
  late List<String> _directories;
  String? _activeDirectory;
  GitChangesScope? _scope;
  String? _selectedBaseRef;
  GitWorkingTreeSnapshot? _snapshot;

  /// Whether this sheet read [_snapshot] itself, rather than an earlier one.
  bool _snapshotRead = false;
  bool _loading = false;
  String? _loadError;
  Map<String, GitLineCounts> _untrackedCounts = const {};

  /// Line counts of the tracked files in each scope's list, by file id.
  final _trackedCounts = <GitChangesScope, Map<String, GitLineCounts>>{};

  /// Whether [_trackedCounts] is in for a scope of [_snapshot]: false while it
  /// is being read, when the counts on screen are missing or from an earlier
  /// list, and absent for a scope that has not been on screen.
  final _countsRead = <GitChangesScope, bool>{};
  bool _untrackedCountsRead = false;

  /// Counts the times that reading counts was stopped. What comes in for an
  /// earlier number is not used.
  int _countsRun = 0;
  int _generation = 0;

  GitChangedFile? _selected;
  GitFileDiff? _diff;
  bool _diffLoading = false;
  String? _diffError;
  int _diffGeneration = 0;

  List<String> _computeDirectories() {
    final result = <String>[];
    final seen = <String>{};
    void add(String? candidate) {
      if (candidate == null || candidate.trim().isEmpty) return;
      var key = candidate;
      while (key.length > 1 && key.endsWith('/')) {
        key = key.substring(0, key.length - 1);
      }
      if (seen.add(key)) {
        result.add(candidate);
      }
    }

    for (final dir in widget.directories) {
      add(dir);
    }
    if (result.isEmpty) {
      add(widget.directory);
    }
    return result;
  }

  @override
  void initState() {
    super.initState();
    _directories = _computeDirectories();
    _activeDirectory = _directories.firstOrNull;
    _snapshot = _recentStatus();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    widget.service?.stopCounts();
    super.dispose();
  }

  /// The last status read of the active directory, shown while [_refresh] reads
  /// it again.
  GitWorkingTreeSnapshot? _recentStatus() =>
      _canLoad ? widget.service!.recentStatus(_activeDirectory!) : null;

  @override
  void didUpdateWidget(covariant WorkingTreeChangesSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _computeDirectories();
    if (!const ListEquality<String>().equals(_directories, next)) {
      _directories = next;
      if (_activeDirectory == null ||
          !_directories.contains(_activeDirectory)) {
        _selectDirectory(_directories.firstOrNull);
      }
    }
  }

  void _selectDirectory(String? directory) {
    if (directory == _activeDirectory) return;
    _diffGeneration++;
    setState(() {
      _activeDirectory = directory;
      _scope = null;
      _selectedBaseRef = null;
      _snapshot = _recentStatus();
      _snapshotRead = false;
      _loadError = null;
      _untrackedCounts = const {};
      _trackedCounts.clear();
      _selected = null;
      _diff = null;
      _diffError = null;
      _diffLoading = false;
    });
    unawaited(_refresh());
  }

  GitChangesScope _effectiveScope(GitWorkingTreeSnapshot? snapshot) {
    if (snapshot == null || !snapshot.hasBaseBranch) {
      return GitChangesScope.uncommitted;
    }
    return _scope ?? GitChangesScope.baseBranch;
  }

  List<GitChangedFile> _visibleFiles(GitWorkingTreeSnapshot snapshot) =>
      _effectiveScope(snapshot) == GitChangesScope.baseBranch
      ? snapshot.baseFiles
      : snapshot.files;

  bool _isVisibleTruncated(GitWorkingTreeSnapshot snapshot) =>
      _effectiveScope(snapshot) == GitChangesScope.baseBranch
      ? snapshot.baseTruncated
      : snapshot.truncated;

  void _selectScope(GitChangesScope next) {
    if (_scope == next) return;
    // The connection counts for one list at a time.
    _stopCounts();
    setState(() => _scope = next);
    _loadCounts();
  }

  Future<void> _pickBaseBranch() async {
    final snapshot = _snapshot;
    if (snapshot == null || snapshot.state != GitWorkingTreeState.ready) {
      return;
    }
    final picked = await showModalBottomSheet<_BaseBranchChoice>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      requestFocus: terminalOverlayRouteRequestFocus(context),
      builder: (context) => _BaseBranchPickerSheet(
        candidates: snapshot.baseBranchCandidates,
        activeBaseBranch: snapshot.baseBranch,
        hasManualOverride: _selectedBaseRef != null,
      ),
    );
    if (!mounted || picked == null) {
      return;
    }
    final nextBase = picked.useAuto ? null : picked.ref;
    if (nextBase == _selectedBaseRef &&
        _effectiveScope(snapshot) == GitChangesScope.baseBranch) {
      return;
    }
    setState(() {
      _selectedBaseRef = nextBase;
      _scope = GitChangesScope.baseBranch;
    });
    unawaited(_refresh());
  }

  bool get _canLoad =>
      widget.unavailableMessage == null &&
      widget.service != null &&
      (_activeDirectory?.trim().isNotEmpty ?? false);

  Future<void> _refresh() async {
    // Counts still being read belong to the list this replaces.
    _stopCounts();
    if (!_canLoad) {
      return;
    }
    final service = widget.service!;
    final directory = _activeDirectory!;
    final baseRef = _selectedBaseRef;
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _countsRead.clear();
      _loadError = null;
    });
    try {
      // Trim only to test for emptiness: a real directory name may begin or
      // end with a space.
      final snapshot = await service.loadStatus(directory, baseRef: baseRef);
      if (!mounted || generation != _generation) {
        return;
      }
      final previous = _snapshot;
      final sameRepository =
          previous?.repositoryRoot == snapshot.repositoryRoot;
      final selected = _selected;
      final visible = _visibleFiles(snapshot);
      final stillSelected = selected == null || !sameRepository
          ? null
          : visible.firstWhereOrNull((file) => file.id == selected.id);
      setState(() {
        _snapshot = snapshot;
        _snapshotRead = true;
        _loading = false;
        // Counts on screen stay until the new ones are in, unless they are
        // another comparison's.
        if (!sameRepository) {
          _trackedCounts.clear();
        } else if (previous?.baseBranch != snapshot.baseBranch) {
          _trackedCounts.remove(GitChangesScope.baseBranch);
        }
        _untrackedCounts = const {};
        _untrackedCountsRead = false;
        if (selected != null && stillSelected == null) {
          _diffGeneration++;
          _selected = null;
          _diff = null;
          _diffError = null;
          _diffLoading = false;
        } else if (stillSelected != null) {
          _selected = stillSelected;
        }
      });
      if (stillSelected != null && !_isUntrackedDirectory(stillSelected)) {
        unawaited(_loadDiff(stillSelected));
      }
      _loadCounts();
    } on Object catch (error) {
      if (!mounted || generation != _generation) {
        return;
      }
      DiagnosticsLogService.instance.warning(
        'git_changes',
        'status_failed',
        fields: {'errorType': error.runtimeType},
      );
      setState(() {
        _loading = false;
        _loadError = error is GitWorkingTreeTimeoutException
            ? 'The host took too long to answer. Check the connection and '
                  'try again.'
            : 'The connection could not run git. Check the connection and '
                  'try again.';
      });
    }
  }

  /// Stops reading line counts. [_loadCounts] reads those still missing.
  void _stopCounts() {
    widget.service?.stopCounts();
    _countsRun++;
    _countsRead.removeWhere((_, read) => !read);
  }

  void _loadCounts() {
    unawaited(_loadTrackedCounts());
    unawaited(_loadUntrackedCounts());
  }

  /// Reads the line counts of the tracked files on screen, unless that was
  /// done for this list. Each scope has a read of its own, so that one that
  /// fails or takes long costs the other nothing.
  Future<void> _loadTrackedCounts() async {
    final snapshot = _snapshot;
    if (snapshot?.repositoryRoot == null || _loading) {
      return;
    }
    final scope = _effectiveScope(snapshot);
    final files = _visibleFiles(snapshot!);
    if (_countsRead.containsKey(scope) ||
        files.every((file) => file.group == GitChangeGroup.untracked)) {
      return;
    }
    final run = _countsRun;
    setState(() => _countsRead[scope] = false);
    // If this fails, the list goes without counts: those on screen are from an
    // earlier read.
    var counts = const <String, GitLineCounts>{};
    try {
      counts = await widget.service!.loadTrackedCounts(snapshot, files);
    } on Object catch (error) {
      if (mounted && run == _countsRun) {
        DiagnosticsLogService.instance.debug(
          'git_changes',
          'tracked_counts_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
    }
    if (!mounted || run != _countsRun) {
      return;
    }
    setState(() {
      _trackedCounts[scope] = counts;
      _countsRead[scope] = true;
    });
  }

  Future<void> _loadUntrackedCounts() async {
    final root = _snapshot?.repositoryRoot;
    final untracked = _snapshot?.filesIn(GitChangeGroup.untracked) ?? const [];
    if (root == null || untracked.isEmpty || _loading || _untrackedCountsRead) {
      return;
    }
    final run = _countsRun;
    try {
      final counts = await widget.service!.loadUntrackedCounts(root, [
        for (final file in untracked) file.path,
      ]);
      if (!mounted || run != _countsRun) {
        return;
      }
      setState(() {
        _untrackedCounts = counts;
        _untrackedCountsRead = true;
      });
    } on Object catch (error) {
      if (!mounted || run != _countsRun) {
        return;
      }
      DiagnosticsLogService.instance.debug(
        'git_changes',
        'untracked_counts_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  Future<void> _loadDiff(GitChangedFile file) async {
    final root = _snapshot?.repositoryRoot;
    final service = widget.service;
    if (root == null || service == null) {
      return;
    }
    final generation = ++_diffGeneration;
    setState(() {
      _diffLoading = true;
      _diffError = null;
    });
    try {
      final diff = await service.loadDiff(
        root,
        file,
        baseCommit: file.group == GitChangeGroup.branch
            ? _snapshot?.baseMergeBase
            : null,
      );
      if (!mounted || generation != _diffGeneration) {
        return;
      }
      setState(() {
        _diffLoading = false;
        if (diff.failed) {
          _diff = null;
          _diffError = 'git could not produce a diff for this file.';
        } else {
          _diff = diff;
        }
      });
    } on Object catch (error) {
      if (!mounted || generation != _diffGeneration) {
        return;
      }
      DiagnosticsLogService.instance.warning(
        'git_changes',
        'diff_failed',
        fields: {'errorType': error.runtimeType},
      );
      setState(() {
        _diffLoading = false;
        _diff = null;
        _diffError = error is GitWorkingTreeTimeoutException
            ? 'The host took too long to answer.'
            : 'The connection could not run git.';
      });
    }
  }

  void _openFile(GitChangedFile file) {
    setState(() {
      _selected = file;
      _diff = null;
      _diffError = null;
    });
    if (!_isUntrackedDirectory(file)) {
      unawaited(_loadDiff(file));
    }
  }

  void _closeFile() {
    _diffGeneration++;
    setState(() {
      _selected = null;
      _diff = null;
      _diffError = null;
      _diffLoading = false;
    });
  }

  void _askAboutHunk(
    GitChangedFile file,
    GitDiffHunk hunk, {
    required bool cutOff,
  }) {
    Navigator.of(context).pop(
      buildGitHunkPrompt(
        file: file,
        hunk: hunk,
        cutOff: cutOff,
        repositoryRoot: _directories.length > 1
            ? _snapshot?.repositoryRoot
            : null,
        baseBranch: file.group == GitChangeGroup.branch
            ? _snapshot?.baseBranch
            : null,
      ),
    );
  }

  GitLineCounts? _countsFor(GitChangedFile file) =>
      file.counts ??
      _trackedCounts[_effectiveScope(_snapshot)]?[file.id] ??
      (file.group == GitChangeGroup.untracked
          ? _untrackedCounts[file.path]
          : null);

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    return PopScope(
      canPop: selected == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selected != null) {
          _closeFile();
        }
      },
      child: Column(
        children: [
          _buildHeader(context, selected),
          if (selected == null &&
              _directories.length > 1 &&
              widget.unavailableMessage == null &&
              widget.service != null)
            _buildDirectorySwitcher(context),
          const Divider(height: 1),
          Expanded(
            child: selected == null
                ? _buildFileListBody(context)
                : _buildDiffBody(context, selected),
          ),
        ],
      ),
    );
  }

  Widget _buildScopeBar(BuildContext context, GitWorkingTreeSnapshot snapshot) {
    final scheme = Theme.of(context).colorScheme;
    final scope = _effectiveScope(snapshot);
    final baseBranch = snapshot.baseBranch;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingXs,
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Wrap(
          spacing: FluttyTheme.spacingXs,
          runSpacing: FluttyTheme.spacingXs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (baseBranch != null) ...[
              ChoiceChip(
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                label: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: Text(
                    'vs $baseBranch',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.monoStyle.copyWith(fontSize: 12),
                  ),
                ),
                selected: scope == GitChangesScope.baseBranch,
                onSelected: (selected) {
                  if (selected) {
                    _selectScope(GitChangesScope.baseBranch);
                  }
                },
              ),
              ChoiceChip(
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                label: Text(
                  'Uncommitted',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FluttyTheme.monoStyle.copyWith(fontSize: 12),
                ),
                selected: scope == GitChangesScope.uncommitted,
                onSelected: (selected) {
                  if (selected) {
                    _selectScope(GitChangesScope.uncommitted);
                  }
                },
              ),
            ],
            ActionChip(
              tooltip: 'Change base branch',
              visualDensity: VisualDensity.compact,
              labelPadding: const EdgeInsets.only(right: 4),
              avatar: Icon(
                Icons.call_split_rounded,
                size: 15,
                color: scheme.onSurfaceVariant,
              ),
              label: Text(
                baseBranch != null ? 'Base' : 'Compare base',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.monoStyle.copyWith(fontSize: 12),
              ),
              onPressed: _loading ? null : _pickBaseBranch,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDirectorySwitcher(BuildContext context) {
    final labels = workingTreeDirectoryLabels(_directories);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        0,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (var i = 0; i < _directories.length; i++) ...[
                if (i > 0) const SizedBox(width: FluttyTheme.spacingXs),
                ChoiceChip(
                  label: Text(
                    labels[i],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.monoStyle.copyWith(fontSize: 12),
                  ),
                  selected: _directories[i] == _activeDirectory,
                  onSelected: (selected) {
                    if (selected) {
                      _selectDirectory(_directories[i]);
                    }
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// The "Refresh failed" notice, when a refresh failed after an earlier
  /// read. It is the first item of whichever body scrolls, so a large text
  /// size can push it off screen but never squeeze the results out.
  Widget? _refreshFailedBanner(BuildContext context, EdgeInsets margin) {
    final snapshot = _snapshot;
    final error = _loadError;
    if (snapshot == null || error == null || _loading) {
      return null;
    }
    return _RefreshFailedBanner(
      message: error,
      shownAt: formatWorkingTreeRefreshTime(
        snapshot.refreshedAt,
        use24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
      ),
      onRetry: _refresh,
      margin: margin,
    );
  }

  Widget _buildHeader(BuildContext context, GitChangedFile? selected) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final subtitleStyle = FluttyTheme.monoStyle.copyWith(
      fontSize: 12,
      color: scheme.onSurfaceVariant,
    );
    final snapshot = _snapshot;
    final String title;
    final List<String> subtitles;
    if (selected == null) {
      title = 'Working tree changes';
      subtitles = _listSubtitles(context, snapshot);
    } else {
      title = _displayName(selected.path);
      subtitles = [_fileSubtitle(selected)];
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingSm,
        0,
        FluttyTheme.spacingSm,
        FluttyTheme.spacingSm,
      ),
      child: Row(
        children: [
          if (selected != null)
            IconButton(
              tooltip: 'Back to changed files',
              onPressed: _closeFile,
              icon: const Icon(Icons.arrow_back),
            )
          else
            const SizedBox(width: FluttyTheme.spacingSm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.displayMono(
                      fontSize: 18,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                if (subtitles.isNotEmpty)
                  const SizedBox(height: FluttyTheme.spacingXs),
                for (final subtitle in subtitles)
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: subtitleStyle,
                  ),
              ],
            ),
          ),
          if (_canLoad)
            SizedBox.square(
              dimension: 48,
              child: _loading || _diffLoading
                  ? Center(
                      child: Semantics(
                        label: 'Refreshing',
                        child: const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  : IconButton(
                      tooltip: 'Refresh',
                      onPressed: _refresh,
                      icon:
                          selected == null &&
                              _countsRead[_effectiveScope(snapshot)] == false
                          ? const _CountingIcon()
                          : const Icon(Icons.refresh),
                    ),
            ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }

  List<String> _listSubtitles(
    BuildContext context,
    GitWorkingTreeSnapshot? snapshot,
  ) {
    if (snapshot == null) {
      return const [];
    }
    final lines = <String>[];
    final root = snapshot.repositoryRoot;
    if (snapshot.state == GitWorkingTreeState.ready && root != null) {
      final head = snapshot.detached ? 'detached HEAD' : snapshot.branch;
      lines.add(head == null ? _baseName(root) : '${_baseName(root)} · $head');
    }
    final time = formatWorkingTreeRefreshTime(
      snapshot.refreshedAt,
      use24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    lines.add('refreshed $time');
    return lines;
  }

  String _fileSubtitle(GitChangedFile file) {
    final baseBranch = _snapshot?.baseBranch;
    final groupLabel = file.group == GitChangeGroup.branch && baseBranch != null
        ? 'vs $baseBranch'
        : gitChangeGroupLabel(file.group);
    final parts = <String>[groupLabel];
    final original = file.originalPath;
    if (original != null) {
      parts.add('from $original');
    } else {
      final directory = _directoryName(file.path);
      if (directory.isNotEmpty) {
        parts.add(directory);
      }
    }
    return parts.join(' · ');
  }

  Widget _buildFileListBody(BuildContext context) {
    final unavailable = widget.unavailableMessage;
    if (unavailable != null || widget.service == null) {
      return _scrollableState(
        BrandErrorState(
          icon: Icons.link_off_rounded,
          title: 'changes unavailable',
          message:
              unavailable ?? 'Connect to the host to read its working tree.',
        ),
      );
    }
    if (!_canLoad) {
      return _scrollableState(
        const BrandErrorState(
          icon: Icons.folder_off_outlined,
          title: 'no working directory',
          message:
              "This window hasn't reported its directory yet. Run a command "
              'in it, then try again.',
        ),
      );
    }
    final snapshot = _snapshot;
    final loadError = _loadError;
    if (snapshot == null) {
      if (loadError != null) {
        return _scrollableState(
          BrandErrorState(
            title: "couldn't read git status",
            message: loadError,
            onRetry: _refresh,
          ),
        );
      }
      return _scrollableState(const _WorkingTreeLoading(label: 'git status'));
    }
    switch (snapshot.state) {
      case GitWorkingTreeState.notRepository:
        return _scrollableState(
          BrandEmptyState(
            title: 'not a git repository',
            message:
                "This window's directory isn't inside a git work tree, so "
                'there is nothing to diff.',
            primaryLabel: 'Refresh',
            primaryIcon: Icons.refresh,
            onPrimary: _refresh,
          ),
        );
      case GitWorkingTreeState.missingDirectory:
        return _scrollableState(
          BrandErrorState(
            icon: Icons.folder_off_outlined,
            title: 'directory not found',
            message: "The window's directory no longer exists on the host.",
            onRetry: _refresh,
          ),
        );
      case GitWorkingTreeState.gitUnavailable:
        return _scrollableState(
          BrandErrorState(
            icon: Icons.terminal_rounded,
            title: 'git not found',
            message:
                'Install git on the host, or put it on the PATH that SSH '
                'commands use.',
            onRetry: _refresh,
          ),
        );
      case GitWorkingTreeState.unsafeRepository:
        return _scrollableState(
          BrandErrorState(
            icon: Icons.gpp_maybe_outlined,
            title: 'repository not trusted',
            message:
                'git refuses this repository because another user owns it. '
                "Add it to git's safe.directory on the host.",
            onRetry: _refresh,
          ),
        );
      case GitWorkingTreeState.failed:
        final exitCode = snapshot.exitCode;
        return _scrollableState(
          BrandErrorState(
            title: 'git status failed',
            message: switch (exitCode) {
              null => 'git stopped before reporting status.',
              // git's usage error, which a git older than 2.11 gives for
              // `--porcelain=v2`.
              129 =>
                'git exited with status 129, which usually means it is older '
                    'than 2.11. Working tree changes need git 2.11 or newer '
                    'on the host.',
              _ => 'git exited with status $exitCode.',
            },
            onRetry: _refresh,
          ),
        );
      case GitWorkingTreeState.ready:
        break;
    }
    final scope = _effectiveScope(snapshot);
    final scopeBar = _buildScopeBar(context, snapshot);
    final visibleFiles = _visibleFiles(snapshot);
    final visibleTruncated = _isVisibleTruncated(snapshot);
    if (scope == GitChangesScope.baseBranch && snapshot.hasBaseBranch) {
      final baseBranch = snapshot.baseBranch!;
      final baseError =
          snapshot.baseError ??
          (snapshot.baseMergeBase == null && !snapshot.baseTruncated
              ? GitBaseComparisonError.noCommonHistory
              : null);
      if (baseError != null) {
        return switch (baseError) {
          GitBaseComparisonError.refNotFound => _scrollableState(
            BrandErrorState(
              title: 'base branch not found',
              message:
                  '$baseBranch could not be resolved to a commit. Pick '
                  'another base branch or switch to Uncommitted.',
              onRetry: _refresh,
            ),
            topWidget: scopeBar,
          ),
          GitBaseComparisonError.noCommonHistory => _scrollableState(
            BrandEmptyState(
              title: 'no common history',
              message: 'HEAD shares no common ancestor with $baseBranch.',
              primaryLabel: 'Refresh',
              primaryIcon: Icons.refresh,
              onPrimary: _refresh,
            ),
            topWidget: scopeBar,
          ),
          GitBaseComparisonError.diffFailed => _scrollableState(
            BrandErrorState(
              title: 'base diff failed',
              message: snapshot.baseExitCode == null
                  ? 'git stopped before reporting changes against $baseBranch. '
                        'Switch to Uncommitted or try again.'
                  : 'git diff against $baseBranch exited with status '
                        '${snapshot.baseExitCode}. Switch to Uncommitted or '
                        'try again.',
              onRetry: _refresh,
            ),
            topWidget: scopeBar,
          ),
        };
      }
    }
    if (visibleFiles.isEmpty && !visibleTruncated) {
      if (scope == GitChangesScope.baseBranch && snapshot.hasBaseBranch) {
        final baseBranch = snapshot.baseBranch!;
        return _scrollableState(
          BrandEmptyState(
            title: 'no changes vs $baseBranch',
            message: 'Branch and working tree match $baseBranch.',
            primaryLabel: 'Refresh',
            primaryIcon: Icons.refresh,
            onPrimary: _refresh,
          ),
          topWidget: scopeBar,
        );
      }
      return _scrollableState(
        BrandEmptyState(
          title: 'nothing to commit',
          message: 'Working tree clean. Enjoy it while it lasts.',
          primaryLabel: 'Refresh',
          primaryIcon: Icons.refresh,
          onPrimary: _refresh,
        ),
        topWidget: scopeBar,
      );
    }
    final banner = _refreshFailedBanner(
      context,
      const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
        FluttyTheme.spacingMd,
        0,
      ),
    );
    final items = <Object>[
      scopeBar,
      ?banner,
      if (visibleTruncated) const _TruncatedNotice(),
    ];
    final groups = scope == GitChangesScope.baseBranch
        ? const [
            GitChangeGroup.conflicted,
            GitChangeGroup.branch,
            GitChangeGroup.untracked,
          ]
        : const [
            GitChangeGroup.conflicted,
            GitChangeGroup.staged,
            GitChangeGroup.unstaged,
            GitChangeGroup.untracked,
          ];
    for (final group in groups) {
      final files = scope == GitChangesScope.baseBranch
          ? snapshot.baseFilesIn(group)
          : snapshot.filesIn(group);
      if (files.isNotEmpty) {
        items
          ..add((group: group, count: files.length))
          ..addAll(files);
      }
    }
    return ListView.builder(
      key: const PageStorageKey<String>('working-tree-files'),
      controller: widget.scrollController,
      padding: const EdgeInsets.only(bottom: FluttyTheme.spacingLg),
      itemCount: items.length,
      itemBuilder: (context, index) => switch (items[index]) {
        final Widget notice => notice,
        (group: final GitChangeGroup group, count: final int count) =>
          _GroupHeader(group: group, count: count),
        final GitChangedFile file => _ChangedFileTile(
          file: file,
          counts: _countsFor(file),
          onTap: () => _openFile(file),
        ),
        _ => const SizedBox.shrink(),
      },
    );
  }

  Widget _buildDiffBody(BuildContext context, GitChangedFile file) {
    if (_isUntrackedDirectory(file)) {
      return _scrollableState(
        const BrandErrorState(
          icon: Icons.folder_outlined,
          title: 'untracked directory',
          message:
              'git lists this directory as a whole, usually because it holds '
              'its own repository, so it has no diff to show.',
        ),
      );
    }
    final diffError = _diffError;
    if (diffError != null) {
      return _scrollableState(
        BrandErrorState(
          title: "couldn't read this diff",
          message: diffError,
          onRetry: () => _loadDiff(file),
        ),
      );
    }
    final diff = _diff;
    if (diff == null) {
      return _scrollableState(const _WorkingTreeLoading(label: 'git diff'));
    }
    final meta = diff.headerLines.where(_isDescriptiveHeaderLine).toList();
    if (diff.binary) {
      return _scrollableState(
        BrandErrorState(
          icon: Icons.insert_drive_file_outlined,
          title: 'binary file',
          message: file.isSubmodule
              ? 'This submodule changed. Its commits have no text diff here.'
              : 'git reports a binary change, so there is no text diff to '
                    'show.',
        ),
      );
    }
    final items = <Widget>[
      ?_refreshFailedBanner(
        context,
        const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
      ),
      if (meta.isNotEmpty) _DiffMetaLines(lines: meta),
      if (diff.hunks.isEmpty)
        Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingMd),
          child: Text(
            meta.isEmpty
                ? 'No text changes in this file.'
                : 'No text changes beyond the lines above.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
    ];
    final hunkCount = diff.hunks.length;
    return LayoutBuilder(
      builder: (context, constraints) => _buildHunkList(
        file: file,
        diff: diff,
        items: items,
        hunkCount: hunkCount,
        // Below this width a labelled button would cut the hunk header's
        // function name short.
        compactActions: constraints.maxWidth < 420,
      ),
    );
  }

  Widget _buildHunkList({
    required GitChangedFile file,
    required GitFileDiff diff,
    required List<Widget> items,
    required int hunkCount,
    required bool compactActions,
  }) => ListView.builder(
    key: ValueKey<String>('working-tree-diff-${file.id}'),
    controller: widget.scrollController,
    padding: const EdgeInsets.fromLTRB(
      FluttyTheme.spacingSm,
      FluttyTheme.spacingSm,
      FluttyTheme.spacingSm,
      FluttyTheme.spacingLg,
    ),
    itemCount: items.length + hunkCount + (diff.truncated ? 1 : 0),
    itemBuilder: (context, index) {
      if (index < items.length) {
        return items[index];
      }
      final hunkIndex = index - items.length;
      if (hunkIndex >= hunkCount) {
        return const _DiffTruncatedFooter();
      }
      final hunk = diff.hunks[hunkIndex];
      final previous = hunkIndex == 0 ? null : diff.hunks[hunkIndex - 1];
      final unchanged = gitUnchangedLinesBetween(previous, hunk);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (unchanged != null && unchanged > 0)
            _UnchangedLines(count: unchanged)
          else if (hunkIndex > 0)
            const SizedBox(height: FluttyTheme.spacingSm),
          AcpDiffView(
            diff: AcpDiff(path: hunk.header, unifiedDiff: hunk.body),
            bodyOnly: true,
            semanticsLabel:
                'Hunk ${hunkIndex + 1} of $hunkCount, '
                '${hunk.lines.length} lines',
            headerTrailing: widget.canAskAgent
                ? _AskAgentButton(
                    compact: compactActions,
                    // A refresh is rereading the list or this diff; what is
                    // on screen may already be stale.
                    onPressed: _loading || _diffLoading || !_snapshotRead
                        ? null
                        : () => _askAboutHunk(
                            file,
                            hunk,
                            cutOff:
                                diff.truncated && hunkIndex == hunkCount - 1,
                          ),
                  )
                : null,
          ),
        ],
      );
    },
  );

  Widget _scrollableState(Widget child, {Widget? topWidget}) {
    final banner = _refreshFailedBanner(
      context,
      const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
        FluttyTheme.spacingMd,
        0,
      ),
    );
    if (banner != null) {
      return SingleChildScrollView(
        controller: widget.scrollController,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ?topWidget,
            banner,
            Padding(
              padding: const EdgeInsets.all(FluttyTheme.spacingLg),
              child: child,
            ),
          ],
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        controller: widget.scrollController,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: topWidget == null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(FluttyTheme.spacingLg),
                    child: child,
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    topWidget,
                    Padding(
                      padding: const EdgeInsets.all(FluttyTheme.spacingLg),
                      child: child,
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

/// Untracked entries ending in `/` are directories git did not descend
/// into, such as a nested repository; `git diff --no-index` cannot read them.
bool _isUntrackedDirectory(GitChangedFile file) =>
    file.group == GitChangeGroup.untracked && file.path.endsWith('/');

bool _isDescriptiveHeaderLine(String line) =>
    !line.startsWith('diff ') &&
    !line.startsWith('index ') &&
    !line.startsWith('--- ') &&
    !line.startsWith('+++ ') &&
    !line.startsWith('Binary files ');

String _baseName(String path) {
  final trimmed = path.endsWith('/') && path.length > 1
      ? path.substring(0, path.length - 1)
      : path;
  final slash = trimmed.lastIndexOf('/');
  if (slash < 0) {
    return trimmed;
  }
  final name = trimmed.substring(slash + 1);
  // A repository rooted at `/` is named `/`.
  return name.isEmpty ? trimmed : name;
}

/// [path]'s last segment, keeping the trailing `/` that marks an untracked
/// directory so it never reads as a file.
String _displayName(String path) => path.endsWith('/') && path.length > 1
    ? '${_baseName(path)}/'
    : _baseName(path);

String _directoryName(String path) {
  final trimmed = path.endsWith('/') && path.length > 1
      ? path.substring(0, path.length - 1)
      : path;
  final slash = trimmed.lastIndexOf('/');
  return slash < 0 ? '' : trimmed.substring(0, slash);
}

Color _additionColor(ThemeData theme) => theme.brightness == Brightness.dark
    ? const Color(0xFF3FB950)
    : const Color(0xFF1A7F37);

/// A status hue adjusted to stay readable as small text on the sheet.
Color _statusTextColor(ThemeData theme, Color color) => legibleDiffColor(
  color,
  background: theme.colorScheme.surface,
  ink: theme.colorScheme.onSurface,
);

class _WorkingTreeLoading extends StatelessWidget {
  const _WorkingTreeLoading({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      label: 'Running $label',
      child: ExcludeSemantics(
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: label,
                style: FluttyTheme.monoStyle.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                child: Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: CursorBlock(size: 14, color: scheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The Refresh icon in a turning ring, while line counts are being read.
class _CountingIcon extends StatelessWidget {
  const _CountingIcon();

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Counting lines',
    child: const RepaintBoundary(
      child: Stack(
        alignment: Alignment.center,
        children: [
          Icon(Icons.refresh, size: 18),
          SizedBox.square(
            dimension: 28,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ],
      ),
    ),
  );
}

/// Shown when a refresh fails after an earlier read succeeded, so the
/// retained list is never mistaken for the current state.
class _RefreshFailedBanner extends StatelessWidget {
  const _RefreshFailedBanner({
    required this.message,
    required this.shownAt,
    required this.onRetry,
    required this.margin,
  });

  final String message;
  final String shownAt;
  final VoidCallback onRetry;
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Semantics(
      liveRegion: true,
      container: true,
      child: Container(
        margin: margin,
        padding: const EdgeInsets.fromLTRB(
          FluttyTheme.spacingSm,
          FluttyTheme.spacingXs,
          FluttyTheme.spacingXs,
          FluttyTheme.spacingXs,
        ),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          children: [
            Icon(Icons.sync_problem_rounded, size: 20, color: scheme.error),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Refresh failed',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: scheme.onSurface,
                    ),
                  ),
                  Text(
                    '$message Showing results from $shownAt.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}

class _TruncatedNotice extends StatelessWidget {
  const _TruncatedNotice();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
        FluttyTheme.spacingMd,
        0,
      ),
      child: Row(
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: FluttyTheme.spacingSm),
          Expanded(
            child: Text(
              'Too many changes to read in full, so some files or line '
              'counts are missing.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({required this.group, required this.count});

  final GitChangeGroup group;
  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingXs,
      ),
      child: Semantics(
        header: true,
        label:
            '${gitChangeGroupLabel(group)}, $count '
            '${count == 1 ? 'file' : 'files'}',
        child: ExcludeSemantics(
          child: Text(
            '${gitChangeGroupLabel(group)} · $count',
            style: FluttyTheme.displayMono(
              fontSize: 13,
              letterSpacing: 0,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

String _kindLetter(GitChangedFile file) => switch (file.kind) {
  GitChangeKind.modified => 'M',
  GitChangeKind.added => 'A',
  GitChangeKind.deleted => 'D',
  GitChangeKind.renamed => 'R',
  GitChangeKind.copied => 'C',
  GitChangeKind.typeChanged => 'T',
  GitChangeKind.untracked => '?',
  GitChangeKind.conflicted => 'U',
};

String _kindLabel(GitChangedFile file) => switch (file.kind) {
  GitChangeKind.modified => 'modified',
  GitChangeKind.added => 'added',
  GitChangeKind.deleted => 'deleted',
  GitChangeKind.renamed => 'renamed',
  GitChangeKind.copied => 'copied',
  GitChangeKind.typeChanged => 'type changed',
  GitChangeKind.untracked => 'untracked',
  GitChangeKind.conflicted => 'conflict ${file.statusCode ?? ''}'.trim(),
};

class _ChangedFileTile extends StatelessWidget {
  const _ChangedFileTile({
    required this.file,
    required this.counts,
    required this.onTap,
  });

  final GitChangedFile file;
  final GitLineCounts? counts;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final kindColor = switch (file.kind) {
      GitChangeKind.added ||
      GitChangeKind.untracked => _statusTextColor(theme, _additionColor(theme)),
      GitChangeKind.deleted ||
      GitChangeKind.conflicted => _statusTextColor(theme, scheme.error),
      _ => scheme.onSurfaceVariant,
    };
    final original = file.originalPath;
    final directory = _directoryName(file.path);
    final detail = original != null ? 'from $original' : directory;
    final counts = this.counts;
    final countsLabel = counts == null
        ? ''
        : counts.binary
        ? ', binary'
        : [
            if (counts.added > 0) ', ${counts.added} added',
            if (counts.removed > 0) ', ${counts.removed} removed',
          ].join();
    // A path changed both in the index and the work tree has two tiles; the
    // group tells them apart when moving between controls.
    final groupLabel = switch (file.group) {
      GitChangeGroup.staged ||
      GitChangeGroup.unstaged => ', ${gitChangeGroupLabel(file.group)}',
      GitChangeGroup.branch ||
      GitChangeGroup.conflicted ||
      GitChangeGroup.untracked => '',
    };
    final semanticsLabel =
        '${file.path}$groupLabel, ${_kindLabel(file)}'
        '${original == null ? '' : ' from $original'}'
        '${file.isSubmodule ? ', submodule' : ''}$countsLabel';
    return Semantics(
      button: true,
      label: semanticsLabel,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingMd,
              vertical: FluttyTheme.spacingSm,
            ),
            child: Row(
              children: [
                Container(
                  width: 24,
                  height: 24,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: kindColor.withValues(alpha: 0.6)),
                  ),
                  child: Text(
                    _kindLetter(file),
                    style: FluttyTheme.displayMono(
                      fontSize: 12,
                      letterSpacing: 0,
                      color: kindColor,
                    ),
                  ),
                ),
                const SizedBox(width: FluttyTheme.spacingSm + 4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _displayName(file.path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: FluttyTheme.monoStyle.copyWith(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: scheme.onSurface,
                        ),
                      ),
                      if (detail.isNotEmpty)
                        Text(
                          detail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                if (counts != null) _LineCounts(counts: counts),
                Icon(
                  Icons.chevron_right,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LineCounts extends StatelessWidget {
  const _LineCounts({required this.counts});

  final GitLineCounts counts;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final style = FluttyTheme.monoStyle.copyWith(fontSize: 12);
    if (counts.binary) {
      return Text('bin', style: style.copyWith(color: scheme.onSurfaceVariant));
    }
    // A zero side says nothing, and a rename with no edits shows no counts.
    final spans = <InlineSpan>[
      if (counts.added > 0)
        TextSpan(
          text: '+${counts.added}',
          style: style.copyWith(
            color: _statusTextColor(theme, _additionColor(theme)),
          ),
        ),
      if (counts.added > 0 && counts.removed > 0) const TextSpan(text: ' '),
      if (counts.removed > 0)
        TextSpan(
          text: '\u2212${counts.removed}',
          style: style.copyWith(color: _statusTextColor(theme, scheme.error)),
        ),
    ];
    if (spans.isEmpty) {
      return const SizedBox.shrink();
    }
    return Text.rich(TextSpan(children: spans));
  }
}

class _AskAgentButton extends StatelessWidget {
  const _AskAgentButton({required this.onPressed, required this.compact});

  /// Null while the diff reloads.
  final VoidCallback? onPressed;

  /// Icon only, so a narrow sheet keeps room for the hunk header.
  final bool compact;

  static const tooltip = 'Ask the agent about this hunk';

  @override
  Widget build(BuildContext context) {
    // Neutral, not Signal Teal: every hunk carries one, so it must recede.
    final foreground = Theme.of(context).colorScheme.onSurface;
    const icon = Icon(Icons.forum_outlined, size: 18);
    if (compact) {
      return IconButton(
        tooltip: tooltip,
        onPressed: onPressed,
        style: IconButton.styleFrom(
          foregroundColor: foreground,
          minimumSize: const Size(44, 44),
        ),
        icon: icon,
      );
    }
    return Tooltip(
      message: tooltip,
      child: TextButton.icon(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          foregroundColor: foreground,
          minimumSize: const Size(44, 44),
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingSm,
          ),
        ),
        icon: icon,
        label: const Text('Ask agent'),
      ),
    );
  }
}

class _UnchangedLines extends StatelessWidget {
  const _UnchangedLines({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final label = count == 1 ? '1 unchanged line' : '$count unchanged lines';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingXs),
      child: Row(
        children: [
          Expanded(child: Divider(color: scheme.outlineVariant)),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingSm,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.unfold_less_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: FluttyTheme.spacingXs),
                Text(
                  label,
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: Divider(color: scheme.outlineVariant)),
        ],
      ),
    );
  }
}

class _DiffMetaLines extends StatelessWidget {
  const _DiffMetaLines({required this.lines});

  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in lines)
            Text(
              line,
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: 12,
                color: scheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

class _DiffTruncatedFooter extends StatelessWidget {
  const _DiffTruncatedFooter();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: FluttyTheme.spacingSm),
      child: Row(
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: FluttyTheme.spacingSm),
          Expanded(
            child: Text(
              'Diff cut off at ${kGitDiffMaxBytes ~/ 1024} KB. Later hunks '
              'are not shown.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BaseBranchChoice {
  const _BaseBranchChoice.auto() : ref = null, useAuto = true;
  const _BaseBranchChoice.ref(this.ref) : useAuto = false;

  final String? ref;
  final bool useAuto;
}

class _BaseBranchPickerSheet extends StatefulWidget {
  const _BaseBranchPickerSheet({
    required this.candidates,
    required this.activeBaseBranch,
    required this.hasManualOverride,
  });

  final List<String> candidates;
  final String? activeBaseBranch;
  final bool hasManualOverride;

  @override
  State<_BaseBranchPickerSheet> createState() => _BaseBranchPickerSheetState();
}

class _BaseBranchPickerSheetState extends State<_BaseBranchPickerSheet> {
  final TextEditingController _filterController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  void _submitCustomRef(String raw) {
    final valid = validateGitBaseRef(raw);
    if (valid == null) {
      return;
    }
    Navigator.of(context).pop(_BaseBranchChoice.ref(valid));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final keyboardVisible = viewInsets.bottom > 0;
    final trimmed = _query.trim();
    final query = trimmed.toLowerCase();
    final filtered = query.isEmpty
        ? widget.candidates
        : [
            for (final candidate in widget.candidates)
              if (candidate.toLowerCase().contains(query)) candidate,
          ];
    final customRef = validateGitBaseRef(trimmed);
    final hasExactMatch =
        customRef != null && widget.candidates.contains(customRef);
    final showCustomRefOption = customRef != null && !hasExactMatch;
    return LayoutBuilder(
      builder: (context, constraints) {
        final availableHeight = constraints.maxHeight > viewInsets.bottom
            ? constraints.maxHeight - viewInsets.bottom
            : constraints.maxHeight;
        return AnimatedPadding(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          padding: EdgeInsets.only(bottom: viewInsets.bottom),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: availableHeight),
            child: DraggableScrollableSheet(
              initialChildSize: keyboardVisible ? 0.85 : 0.6,
              minChildSize: keyboardVisible ? 0.6 : 0.4,
              maxChildSize: 0.95,
              expand: false,
              builder: (context, scrollController) => Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      FluttyTheme.spacingMd,
                      0,
                      FluttyTheme.spacingSm,
                      FluttyTheme.spacingSm,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              'Base branch',
                              style: FluttyTheme.displayMono(
                                fontSize: 18,
                                color: scheme.onSurface,
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: MaterialLocalizations.of(context)
                              .closeButtonTooltip,
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      FluttyTheme.spacingMd,
                      0,
                      FluttyTheme.spacingMd,
                      FluttyTheme.spacingSm,
                    ),
                    child: TextField(
                      controller: _filterController,
                      onChanged: (value) => setState(() => _query = value),
                      onSubmitted: (value) {
                        if (filtered.length == 1 && !showCustomRefOption) {
                          Navigator.of(context)
                              .pop(_BaseBranchChoice.ref(filtered.single));
                        } else {
                          _submitCustomRef(value);
                        }
                      },
                      textInputAction: TextInputAction.done,
                      autocorrect: false,
                      enableSuggestions: false,
                      style: FluttyTheme.monoStyle.copyWith(fontSize: 13),
                      decoration: InputDecoration(
                        hintText: 'Filter or enter branch / ref',
                        isDense: true,
                        prefixIcon: const Icon(Icons.search, size: 18),
                        suffixIcon: _query.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Clear filter',
                                onPressed: () {
                                  _filterController.clear();
                                  setState(() => _query = '');
                                },
                                icon: const Icon(Icons.close, size: 18),
                              ),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: ListView(
                      controller: scrollController,
                      padding: const EdgeInsets.only(
                        bottom: FluttyTheme.spacingLg,
                      ),
                      children: [
                        if (widget.hasManualOverride && query.isEmpty) ...[
                          ListTile(
                            leading: Icon(
                              Icons.auto_awesome_outlined,
                              size: 18,
                              color: scheme.onSurfaceVariant,
                            ),
                            title: Text(
                              'Auto-detect base branch',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: scheme.onSurface,
                              ),
                            ),
                            onTap: () =>
                                Navigator.of(context)
                                    .pop(const _BaseBranchChoice.auto()),
                          ),
                          const Divider(height: 1),
                        ],
                        if (showCustomRefOption) ...[
                          ListTile(
                            leading: Icon(
                              Icons.call_split_rounded,
                              size: 18,
                              color: scheme.primary,
                            ),
                            title: Text(
                              'Use "$customRef"',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: FluttyTheme.monoStyle.copyWith(
                                fontSize: 13,
                                color: scheme.primary,
                              ),
                            ),
                            onTap: () => _submitCustomRef(customRef),
                          ),
                          if (filtered.isNotEmpty) const Divider(height: 1),
                        ],
                        if (filtered.isEmpty && !showCustomRefOption)
                          Padding(
                            padding: const EdgeInsets.all(
                              FluttyTheme.spacingLg,
                            ),
                            child: Text(
                              query.isEmpty
                                  ? 'Enter a branch, tag, or commit ref.'
                                  : 'No matching branches.',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          )
                        else
                          for (final branch in filtered)
                            ListTile(
                              title: Text(
                                branch,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: FluttyTheme.monoStyle.copyWith(
                                  fontSize: 13,
                                  color: scheme.onSurface,
                                ),
                              ),
                              trailing: branch == widget.activeBaseBranch
                                  ? Icon(
                                      Icons.check_rounded,
                                      size: 18,
                                      color: scheme.primary,
                                    )
                                  : null,
                              onTap: () =>
                                  Navigator.of(context)
                                      .pop(_BaseBranchChoice.ref(branch)),
                            ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
