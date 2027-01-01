import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_provider.dart';
import '../models/agent_catalog.dart';
import '../models/agent_launch_preset.dart';
import '../models/tmux_state.dart';
import '../models/utf16_prefix.dart';
import 'acp_ssh_exec_transport.dart';
import 'agent_list_command_channel.dart';
import 'agent_session_discovery/agent_discovery_constants.dart';
import 'command_output_marker_reader.dart';
import 'diagnostics_log_service.dart';
import 'remote_shell_awk_helpers.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'terminal_connection_backend_service.dart';
import 'windows_remote_powershell.dart';

part 'agent_session_discovery/antigravity_session_adapter.dart';
part 'agent_session_discovery/claude_session_adapter.dart';
part 'agent_session_discovery/codex_session_adapter.dart';
part 'agent_session_discovery/copilot_session_adapter.dart';
part 'agent_session_discovery/cursor_session_adapter.dart';
part 'agent_session_discovery/grok_session_adapter.dart';
part 'agent_session_discovery/hermes_session_adapter.dart';
part 'agent_session_discovery/muse_session_adapter.dart';
part 'agent_session_discovery/opencode_session_adapter.dart';
part 'agent_session_discovery/pi_session_adapter.dart';
part 'agent_session_discovery/session_discovery_adapter.dart';

const _genericSessionSummaries = <String>{
  'untitled',
  'unnamed',
  'untitled session',
  'new session',
  'empty session',
  'session',
};

const _remoteFileSnapshotBatchSize = 40;

/// Line-limited snapshot reads also stop at a byte ceiling, because one JSONL
/// record can carry a whole image or tool result. A Windows batch returns at
/// most [_snapshotBatchMaxBytes] before base64, and one file at most
/// [_snapshotFileMaxBytes], split between its head and tail. Base64 adds a
/// third, which keeps the batch under the 8 MiB a MonkeyMux `run_command`
/// may return.
const _snapshotBatchMaxBytes = 5 * 1024 * 1024;
const _snapshotFileMaxBytes = 512 * 1024;

/// Byte ceiling for each line-limited segment of a [fileCount]-file Windows
/// batch.
@visibleForTesting
int snapshotSegmentMaxBytes(int fileCount, {required bool withTail}) =>
    math.min(_snapshotFileMaxBytes, _snapshotBatchMaxBytes ~/ fileCount) ~/
    (withTail ? 2 : 1);

/// How much a filtered Windows batch sends before each further segment stops
/// at [_posixSnapshotSegmentMaxBytes], which keeps [_remoteFileSnapshotBatchSize]
/// files under [_snapshotBatchMaxBytes]. Filtered transcripts come nowhere near
/// it, so each file keeps the whole window a small batch would give it.
const _windowsFilteredBatchBytes = 3 * 1024 * 1024;

/// The most file content one POSIX snapshot command returns before base64,
/// which keeps its output near 1 MB on a phone network. Files are split into
/// as many commands as that takes.
const _posixSnapshotBatchMaxBytes = 720 * 1024;

/// Byte ceiling for a line-limited POSIX segment whose caller names none.
/// These reads fetch headers and small metadata files.
const _posixSnapshotSegmentMaxBytes = 16 * 1024;

/// Byte ceiling for a whole-file POSIX snapshot read; these are small
/// metadata documents.
const _posixSnapshotWholeFileMaxBytes = 16 * 1024;

/// How a POSIX snapshot read of [fileCount] files is split and bounded.
///
/// [perFileBytes] is the most one file can return across its segments. A
/// batch holds as many files as fit [_posixSnapshotBatchMaxBytes], and at most
/// [_remoteFileSnapshotBatchSize].
@visibleForTesting
({int batchSize, int batchCount}) posixSnapshotBatches(
  int fileCount, {
  required int perFileBytes,
}) {
  final batchSize = (_posixSnapshotBatchMaxBytes ~/ math.max(1, perFileBytes))
      .clamp(1, _remoteFileSnapshotBatchSize);
  return (
    batchSize: batchSize,
    batchCount: (fileCount + batchSize - 1) ~/ batchSize,
  );
}

/// Decodes the JSON object at the start of [text] when a byte limit cut the
/// record short.
///
/// The cut value is dropped, except a string value, which keeps the text read
/// so far. Returns null when [text] does not start an object or nothing in it
/// can be kept.
@visibleForTesting
Map<String, dynamic>? decodeTruncatedJsonObject(String text) {
  final source = text.trimLeft();
  if (!source.startsWith('{')) return null;

  // Closers for the containers still open, innermost last.
  final closers = <String>[];
  // Whether the innermost open container is an object waiting for a key.
  final awaitingKey = <bool>[];
  var inString = false;
  var stringIsKey = false;
  // Start of an escape sequence that is not finished yet, or -1.
  var escapeStart = -1;
  var unicodeDigitsLeft = 0;
  var inScalar = false;
  // The last point where closing every open container yields valid JSON.
  var safeEnd = -1;
  var safeClosers = '';

  void markSafe(int end) {
    safeEnd = end;
    safeClosers = closers.reversed.join();
  }

  for (var index = 0; index < source.length; index++) {
    final char = source[index];
    if (inString) {
      if (unicodeDigitsLeft > 0) {
        if (--unicodeDigitsLeft == 0) escapeStart = -1;
      } else if (escapeStart >= 0) {
        if (char == 'u') {
          unicodeDigitsLeft = 4;
        } else {
          escapeStart = -1;
        }
      } else if (char == r'\') {
        escapeStart = index;
      } else if (char == '"') {
        inString = false;
        if (!stringIsKey) markSafe(index + 1);
      }
      continue;
    }
    if (inScalar) {
      if (char != ',' && char != '}' && char != ']' && char.trim().isNotEmpty) {
        continue;
      }
      inScalar = false;
      markSafe(index);
    }
    switch (char) {
      case '"':
        inString = true;
        stringIsKey = awaitingKey.isNotEmpty && awaitingKey.last;
        if (stringIsKey) awaitingKey[awaitingKey.length - 1] = false;
      case '{' || '[':
        closers.add(char == '{' ? '}' : ']');
        awaitingKey.add(char == '{');
        markSafe(index + 1);
      case '}' || ']':
        if (closers.isEmpty || closers.last != char) return null;
        closers.removeLast();
        awaitingKey.removeLast();
        if (closers.isEmpty) {
          return _tryDecodeJsonObject(source.substring(0, index + 1));
        }
        markSafe(index + 1);
      case ',':
        if (awaitingKey.isNotEmpty && closers.last == '}') {
          awaitingKey[awaitingKey.length - 1] = true;
        }
      case ':':
        break;
      default:
        if (char.trim().isNotEmpty) inScalar = true;
    }
  }

  if (inString && !stringIsKey) {
    // Keep the text read so far, without a half-written escape or character.
    var end = escapeStart >= 0 ? escapeStart : source.length;
    while (end > 0 && source.codeUnitAt(end - 1) == 0xFFFD) {
      end--;
    }
    final repaired = _tryDecodeJsonObject(
      '${source.substring(0, end)}"${closers.reversed.join()}',
    );
    if (repaired != null) return repaired;
  }
  if (safeEnd < 0) return null;
  return _tryDecodeJsonObject('${source.substring(0, safeEnd)}$safeClosers');
}

/// The most transcript metadata records kept between discoveries.
const _transcriptMetadataCacheMaxEntries = 1024;
const _sessionJsonMetadataMaxBytes = 64 * 1024;

const _sessionDiscoveryCacheFreshTtl = Duration(seconds: 15);

/// How long a finished discovery stays available as the list a reopened
/// picker shows at once. Past [_sessionDiscoveryCacheFreshTtl] a new
/// discovery always runs behind it.
const _sessionDiscoveryCacheRetentionTtl = Duration(minutes: 30);
const _relatedWorkingDirectoriesCacheTtl = Duration(minutes: 1);

/// How long a captured login environment is reused, and when a use of it
/// starts a background refresh. A failed capture is retried after
/// [_profileEnvironmentRetryAfter].
const _profileEnvironmentMaxAge = Duration(hours: 1);
const _profileEnvironmentRefreshAfter = Duration(minutes: 10);
const _profileEnvironmentRetryAfter = Duration(minutes: 1);

const _baseProfileEnvironmentVariables = <String>[
  'PATH',
  'XDG_DATA_HOME',
  'XDG_CONFIG_HOME',
  'XDG_STATE_HOME',
  'XDG_CACHE_HOME',
];

/// The variables discovery commands read from the login environment: `PATH`
/// for the tools and agent CLIs they start (`sqlite3`, `node`, `opencode`),
/// XDG base directories, and each registered discovery adapter's declared
/// store-location variables. Nothing else is read from the remote environment,
/// so no credential kept there reaches the app.
final List<String> _profileEnvironmentVariables = List<String>.unmodifiable({
  ..._baseProfileEnvironmentVariables,
  ..._adapterRequiredLoginEnvVars,
});
const _profileEnvironmentMarker = '__flutty_agent_discovery_env__';

/// Prints each set variable of [_profileEnvironmentVariables] as
/// `<marker>:<name>=<base64 value>`, then `<marker>:done`.
final String _profileEnvironmentCaptureCommand =
    r'BASE64_BIN=/usr/bin/base64; [ -x "$BASE64_BIN" ] || BASE64_BIN=base64; '
    r'TR_BIN=/usr/bin/tr; [ -x "$TR_BIN" ] || TR_BIN=tr; '
    'for __fl_name in ${_profileEnvironmentVariables.join(' ')}; do '
    r'eval "__fl_set=\${$__fl_name+1}"; [ -n "$__fl_set" ] || continue; '
    r'eval "__fl_value=\$$__fl_name"; '
    "printf '$_profileEnvironmentMarker:%s=' "
    r'"$__fl_name"; '
    r"""printf '%s' "$__fl_value" | $BASE64_BIN | $TR_BIN -d '\n'; """
    r"printf '\n'; done; "
    "printf '$_profileEnvironmentMarker:done\\n'";

/// Builds the `export` prefix for a completed capture of
/// [_profileEnvironmentCaptureCommand], or null when [output] is cut short
/// or carries no `PATH`.
@visibleForTesting
String? parseProfileEnvironmentCapture(String output) {
  const prefix = '$_profileEnvironmentMarker:';
  final values = <String, String>{};
  var done = false;
  for (final line in const LineSplitter().convert(output)) {
    if (!line.startsWith(prefix)) continue;
    final record = line.substring(prefix.length).trim();
    if (record == 'done') {
      done = true;
      continue;
    }
    final separator = record.indexOf('=');
    if (separator <= 0) continue;
    final name = record.substring(0, separator);
    if (!_profileEnvironmentVariables.contains(name)) continue;
    try {
      final value = utf8.decode(base64Decode(record.substring(separator + 1)));
      // A NUL cannot be exported; no shell variable holds one.
      if (!value.contains('\x00')) values[name] = value;
    } on FormatException {
      continue;
    }
  }
  if (!done || (values['PATH'] ?? '').isEmpty) return null;
  return [
    for (final name in _profileEnvironmentVariables)
      if (values[name] case final value?)
        'export $name=${shellEscapePosix(value)}; ',
  ].join();
}

/// Where a transcript record is cut on the remote. The fields discovery
/// reads sit at the start of a record; the rest is a prompt or tool payload
/// of which a label needs only the opening.
const _transcriptSnapshotMaxLineBytes = 2048;

/// Transcript fields a parser takes from the first record that has them, of
/// whatever kind. A filtered Windows read keeps that record too, so it finds
/// what whole lines would show.
const _transcriptFirstRecordMarkers = <String>[
  '"cwd":"',
  '"isSidechain":true',
  '"parent_thread_id":"',
  '"subagent',
];

/// Zone key of the [_ToolDiscoveryRun] a tool's discovery commands report to.
final Object _toolDiscoveryRunZoneKey = Object();

/// What one tool's discovery commands observed beyond their output.
class _ToolDiscoveryRun {
  _ToolDiscoveryRun(this.channel);

  /// Runs the tools' commands side by side, on a host without a control
  /// channel.
  final AgentListCommandChannel? channel;

  /// Whether a command's output stalled and was read only in part.
  bool outputTimedOut = false;
}

const _acpResponseTimeout = Duration(seconds: 2);
const _defaultExecOutputTimeout = Duration(seconds: 10);
const _execDoneMarker = agentSessionDiscoveryExecDoneMarker;
final RegExp _execDoneMarkerLinePattern = RegExp(
  '(?:^|\\n)${RegExp.escape(_execDoneMarker)}:([0-9]+)\\n',
);
const _windowsUserProfileRootEnvironmentVariables = <String>['USERPROFILE'];
const _windowsUserDataRootEnvironmentVariables = <String>[
  'USERPROFILE',
  'LOCALAPPDATA',
  'APPDATA',
];

/// Filters noisy discovered sessions and fills in a better display summary
/// when the tool only exposes a working directory.
@visibleForTesting
ToolSessionInfo? normalizeDiscoveredSessionInfo(
  ToolSessionInfo info, {
  String? activeWorkingDirectory,
}) {
  final normalizedSummary = _normalizeDiscoveredSessionSummary(
    info,
    activeWorkingDirectory: activeWorkingDirectory,
  );
  if (normalizedSummary == null) return null;
  return ToolSessionInfo(
    toolName: info.toolName,
    sessionId: info.sessionId,
    workingDirectory: info.workingDirectory,
    originWorkingDirectory: info.originWorkingDirectory,
    lastActive: info.lastActive,
    summary: normalizedSummary,
    additionalDirectories: info.additionalDirectories,
  );
}

/// Orders sessions from most to least recently updated, leaving untimestamped
/// items at the end.
@visibleForTesting
int compareDiscoveredSessionsByRecency(ToolSessionInfo a, ToolSessionInfo b) {
  final aTime = a.lastActive;
  final bTime = b.lastActive;
  if (aTime != null && bTime != null) {
    final compare = bTime.compareTo(aTime);
    if (compare != 0) return compare;
  } else if (aTime != null) {
    return -1;
  } else if (bTime != null) {
    return 1;
  }

  final toolCompare = a.toolName.compareTo(b.toolName);
  if (toolCompare != 0) return toolCompare;
  return (a.summary ?? '').compareTo(b.summary ?? '');
}

/// Known discovery provider labels derived from [AgentLaunchTool.uiDisplayOrder].
final List<String> _knownDiscoveredSessionTools = AgentLaunchTool.uiDisplayOrder
    .map((tool) => tool.discoveredSessionToolName)
    .whereType<String>()
    .toList(growable: false);

/// Orders discovered-session providers for UI rendering in a stable list.
///
/// The known provider rows stay visible in a fixed order so incremental
/// streaming updates do not insert or remove rows while the menu is open. Any
/// unexpected provider names are appended alphabetically after the known set.
List<String> orderedDiscoveredSessionTools(
  Map<String, List<ToolSessionInfo>> grouped,
  Iterable<String> attemptedTools, {
  String? preferredToolName,
}) {
  final knownTools = _knownDiscoveredSessionTools.toSet();
  final ordered = List<String>.of(_knownDiscoveredSessionTools);
  final extraTools = <String>{
    ...grouped.keys,
    ...attemptedTools,
  }.where((tool) => !knownTools.contains(tool)).toList()..sort();
  if (preferredToolName case final preferred? when preferred.isNotEmpty) {
    if (ordered.remove(preferred)) {
      ordered.insert(0, preferred);
    } else if (extraTools.remove(preferred)) {
      ordered.insert(0, preferred);
    }
  }
  ordered.addAll(extraTools);
  return ordered;
}

/// Discovered session results plus any tool histories that could not be read.
class DiscoveredSessionsResult {
  /// Creates a new [DiscoveredSessionsResult].
  factory DiscoveredSessionsResult({
    required Iterable<ToolSessionInfo> sessions,
    Iterable<String> failedTools = const <String>[],
    Iterable<String> attemptedTools = const <String>[],
    Iterable<String> incompleteTools = const <String>[],
  }) {
    final sessionList = List<ToolSessionInfo>.unmodifiable(sessions);
    return DiscoveredSessionsResult._(
      sessions: sessionList,
      sessionTools: sessionList.map((session) => session.toolName).toSet(),
      failedTools: Set<String>.unmodifiable(failedTools),
      attemptedTools: Set<String>.unmodifiable(attemptedTools),
      incompleteTools: Set<String>.unmodifiable(incompleteTools),
    );
  }

  DiscoveredSessionsResult._({
    required this.sessions,
    required Set<String> sessionTools,
    required this.failedTools,
    required this.attemptedTools,
    required this.incompleteTools,
  }) : sessionTools = Set<String>.unmodifiable(sessionTools);

  /// The sessions that were discovered successfully.
  final List<ToolSessionInfo> sessions;

  /// Tool names represented by [sessions].
  final Set<String> sessionTools;

  /// Tool names whose session history could not be loaded.
  final Set<String> failedTools;

  /// Tool names that the discovery service attempted to query during this
  /// stream tick, regardless of whether any sessions were ultimately returned.
  ///
  /// The UI uses this to render a placeholder row for tools that completed
  /// without errors but produced no matching sessions, so users can see at a
  /// glance which providers were checked.
  final Set<String> attemptedTools;

  /// Tool names whose history was read only in part because the host stopped
  /// answering in time. Their [sessions] are real, but more may exist.
  final Set<String> incompleteTools;

  /// Whether any tool histories failed to load.
  bool get hasFailures => failedTools.isNotEmpty;

  /// Whether a listed tool may have more sessions than [sessions] shows.
  bool get isIncomplete => incompleteTools.isNotEmpty;

  /// A human-readable failure message for the UI.
  String? get failureMessage {
    if (failedTools.isEmpty) return null;
    final orderedTools = failedTools.toList()..sort();
    if (orderedTools.length == 1) {
      return 'Could not load ${orderedTools.first} sessions.';
    }
    final lastTool = orderedTools.removeLast();
    return 'Could not load ${orderedTools.join(', ')} and $lastTool sessions.';
  }
}

/// Whether a tool-level discovery issue should be surfaced to the UI.
///
/// Partial parse issues should stay silent when the tool still yielded usable
/// sessions, so users only see a failure banner when a tool's history could not
/// be loaded at all.
@visibleForTesting
bool shouldSurfaceDiscoveryFailure({
  required bool hadError,
  required int loadedSessionCount,
}) => hadError && loadedSessionCount == 0;

/// Replaces line breaks and Unit Separators in a text [expression] with spaces,
/// so each `sqlite3 -separator` row stays one line that
/// [parseSeparatedSessionRows] can split.
String _sqlSingleLineText(String expression) =>
    'REPLACE(REPLACE(REPLACE($expression, '
    "char(10), ' '), char(13), ' '), char(31), ' ')";

/// Builds the SQL predicate used to scope session directories to the active
/// project root or its descendants without relying on `LIKE` wildcards.
String? buildSqlWorkingDirectoryScopeClause(
  Iterable<String> directories, {
  required String columnName,
}) {
  final scopedDirectories = directories
      .map(_trimWorkingDirectory)
      .whereType<String>()
      .toSet()
      .toList(growable: false);
  if (scopedDirectories.isEmpty) {
    return null;
  }

  return scopedDirectories
      .map(
        (directory) => _buildSqlWorkingDirectoryPrefixPredicate(
          directory,
          columnName: columnName,
        ),
      )
      .join(' OR ');
}

String? _normalizeDiscoveredSessionSummary(
  ToolSessionInfo info, {
  String? activeWorkingDirectory,
}) {
  final normalizedSummary = _sanitizeSessionSummary(
    info.summary,
    sessionId: info.sessionId,
    workingDirectory: info.workingDirectory,
  );
  if (normalizedSummary != null) return normalizedSummary;
  return _directorySummaryFallback(
    info.workingDirectory,
    activeWorkingDirectory: activeWorkingDirectory,
  );
}

String? _sanitizeSessionSummary(
  String? value, {
  required String sessionId,
  String? workingDirectory,
}) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;

  var unquoted = trimmed.replaceAll(RegExp(r'\s+'), ' ').trim();
  // Only remove enclosing pairs; a quote at one edge may belong to the title.
  while (unquoted.length >= 2 &&
      (unquoted[0] == '"' || unquoted[0] == "'" || unquoted[0] == '`') &&
      unquoted.endsWith(unquoted[0])) {
    unquoted = unquoted.substring(1, unquoted.length - 1).trim();
  }
  if (unquoted.isEmpty) return null;

  final lowered = unquoted.toLowerCase();
  if (_genericSessionSummaries.contains(lowered) ||
      lowered == sessionId.toLowerCase()) {
    return null;
  }

  final workingDirectorySummary = _directorySummaryFallback(workingDirectory);
  if (workingDirectorySummary != null &&
      lowered == workingDirectorySummary.toLowerCase()) {
    return null;
  }

  final strippedSeparators = unquoted.replaceAll(
    RegExp(r'''[\s\-_./\\[\](){}:;,*"'`~]+'''),
    '',
  );
  if (strippedSeparators.isEmpty) return null;
  return unquoted;
}

String? _directorySummaryFallback(
  String? workingDirectory, {
  String? activeWorkingDirectory,
}) {
  final trimmed = workingDirectory?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (activeWorkingDirectory != null &&
      activeWorkingDirectory.isNotEmpty &&
      AgentSessionDiscoveryService._matchesWorkingDirectory(
        activeWorkingDirectory,
        trimmed,
      )) {
    return null;
  }
  final segment = _pathLastSegment(trimmed);
  if (segment.isEmpty || segment == '.' || segment == '~') return null;
  return segment;
}

String _pathLastSegment(String path) =>
    path
        .split(RegExp(r'[/\\]'))
        .where((segment) => segment.isNotEmpty)
        .lastOrNull ??
    path;

AgentLaunchTool? _agentLaunchToolForSessionToolName(String toolName) {
  final normalizedToolName = toolName.trim();
  for (final tool in AgentLaunchTool.values) {
    if (tool.discoveredSessionToolName == normalizedToolName) {
      return tool;
    }
  }
  return null;
}

String _truncateSessionIdValue(String id) {
  if (id.length <= 12) return id;
  return '${id.substring(0, 8)}…';
}

bool _isLikelyToolStateWorkingDirectory(String directory) {
  if (directory == '/tmp' ||
      directory.startsWith('/tmp/') ||
      directory.startsWith('/private/tmp/') ||
      directory.startsWith('/var/folders/')) {
    return true;
  }
  for (final subpath in agentStateDirectorySubpaths) {
    if (directory.endsWith('/$subpath') || directory.contains('/$subpath/')) {
      return true;
    }
  }
  return false;
}

/// Chooses the best working directory to scope AI session discovery.
///
/// Tmux panes can temporarily report tool-state or temp directories while the
/// user is still effectively working in a project. Tmux window metadata can
/// also lag behind the active pane's live OSC 7 working directory, especially
/// after changing directories inside an existing tmux window. In those cases,
/// prefer the terminal session's working directory when it is more specific or
/// conflicts with the pane snapshot, or skip scoping entirely instead of
/// hiding project sessions behind a stale or transient tool path.
String? resolveAgentSessionScopeWorkingDirectory({
  String? activeWorkingDirectory,
  Uri? sessionWorkingDirectory,
}) {
  final trimmedActive = _trimWorkingDirectory(activeWorkingDirectory);
  final fallbackWorkingDirectory = _trimWorkingDirectory(
    resolveTerminalWorkingDirectoryPath(sessionWorkingDirectory),
  );
  if (trimmedActive == null) {
    return fallbackWorkingDirectory;
  }
  if (fallbackWorkingDirectory == null) {
    return _isLikelyToolStateWorkingDirectory(trimmedActive)
        ? null
        : trimmedActive;
  }
  if (_isLikelyToolStateWorkingDirectory(trimmedActive)) {
    return fallbackWorkingDirectory;
  }
  if (_isLikelyToolStateWorkingDirectory(fallbackWorkingDirectory)) {
    return trimmedActive;
  }

  final comparableActive = normalizeWorkingDirectoryForComparison(
    trimmedActive,
  );
  final comparableFallback = normalizeWorkingDirectoryForComparison(
    fallbackWorkingDirectory,
  );
  if (!_workingDirectoriesOverlap(comparableActive, comparableFallback)) {
    return fallbackWorkingDirectory;
  }
  if (comparableFallback.startsWith('$comparableActive/')) {
    return fallbackWorkingDirectory;
  }
  return trimmedActive;
}

/// Chooses the best tmux AI-session scope, preferring the focused native chat
/// cwd when a native window is active, then the live terminal cwd, and using
/// tmux metadata only as a last resort when no live cwd is available.
String? resolveTmuxAiSessionScopeWorkingDirectory({
  String? activeNativeWorkingDirectory,
  String? liveTerminalWorkingDirectory,
  String? tmuxWorkingDirectory,
  Uri? sessionWorkingDirectory,
}) {
  // Focused native chats report their explicit workspace directory rather than
  // a transient shell pane path, so trust non-empty paths directly (including
  // workspaces under /tmp).
  final nativeScope = _trimWorkingDirectory(activeNativeWorkingDirectory);
  if (nativeScope != null) return nativeScope;

  final liveScope = resolveAgentSessionScopeWorkingDirectory(
    activeWorkingDirectory: liveTerminalWorkingDirectory,
    sessionWorkingDirectory: sessionWorkingDirectory,
  );
  if (liveScope != null) return liveScope;

  final trimmedTmuxWorkingDirectory = _trimWorkingDirectory(
    tmuxWorkingDirectory,
  );
  if (trimmedTmuxWorkingDirectory == null) return null;
  return resolveAgentSessionScopeWorkingDirectory(
    activeWorkingDirectory: trimmedTmuxWorkingDirectory,
    sessionWorkingDirectory: sessionWorkingDirectory,
  );
}

String _summarizeSessionText(String value, {int maxLength = 80}) {
  final firstMeaningfulLine = value
      .split('\n')
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => value.trim());
  final collapsed = firstMeaningfulLine.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length <= maxLength) return collapsed;
  return '${collapsed.substring(0, maxLength - 3)}...';
}

String? _extractPlanSummary(String raw) {
  for (final line in const LineSplitter().convert(raw)) {
    final cleaned = line.replaceAll(RegExp(r'^#+\s*'), '').trim();
    if (cleaned.isNotEmpty && cleaned.length > 3) {
      return _summarizeSessionText(cleaned);
    }
  }
  return null;
}

int _calculateDiscoveryScanLimit(
  int maxPerTool, {
  int multiplier = 5,
  int minimum = 60,
  int maximum = 180,
}) {
  final scaledLimit = maxPerTool * multiplier;
  if (scaledLimit < minimum) return minimum;
  if (scaledLimit > maximum) return maximum;
  return scaledLimit;
}

Iterable<String> _nonEmptyLines(String output) => output
    .trim()
    .split('\n')
    .map((line) => line.trim())
    .where((line) => line.isNotEmpty);

/// A file from [posixListNewestFilesCommand] or [windowsListNewestFilesScript]
/// with the mtime that listing already computed.
typedef _ListedFile = ({String path, DateTime? modifiedAt, int? size});

final _listedSizePattern = RegExp(r'^(\d+)\t');

/// Parses `<epoch>\t[<size>\t]<path>` listing lines; a line without a leading
/// epoch is taken as a bare path. Listed paths are absolute, so a numeric
/// second field is a size. Duplicate paths keep their first position.
List<_ListedFile> _parseListedFiles(String output) {
  final seen = <String>{};
  final files = <_ListedFile>[];
  for (final line in _nonEmptyLines(output)) {
    final tab = line.indexOf('\t');
    final epoch = tab < 0 ? null : int.tryParse(line.substring(0, tab));
    var path = epoch == null ? line : line.substring(tab + 1).trim();
    final sizeMatch = epoch == null
        ? null
        : _listedSizePattern.firstMatch(path);
    if (sizeMatch != null) path = path.substring(sizeMatch.end);
    if (path.isEmpty || !seen.add(path)) continue;
    files.add((
      path: path,
      modifiedAt: epoch == null || epoch <= 0
          ? null
          : _dateTimeFromEpochValue(epoch),
      size: sizeMatch == null ? null : int.parse(sizeMatch[1]!),
    ));
  }
  return files;
}

int _sessionScanLimit(
  int max, {
  required bool previewOnly,
  int previewMultiplier = 8,
  int previewMinimum = 24,
  int previewMaximum = 40,
  int multiplier = 10,
  int minimum = 60,
  int maximum = 120,
}) => _calculateDiscoveryScanLimit(
  max,
  multiplier: previewOnly ? previewMultiplier : multiplier,
  minimum: previewOnly ? previewMinimum : minimum,
  maximum: previewOnly ? previewMaximum : maximum,
);

int _sessionMetadataReadLimit(int max, {required bool previewOnly}) =>
    previewOnly
    ? _calculateDiscoveryScanLimit(max, multiplier: 4, minimum: 6, maximum: 12)
    : calculateRecentSessionMetadataReadLimit(max);

/// Parses `sqlite3`-separated session rows (Hermes, OpenCode) into metadata.
///
/// Columns are id, title, cwd, and the epoch last-activity time, delimited by
/// ASCII Unit Separator so titles may contain any printable text. A line that
/// does not have exactly those four columns, a single-token id, and an empty
/// or numeric time is not a row: it is shell or sqlite3 noise, or part of a
/// row that a line break split.
@visibleForTesting
List<ToolSessionInfo> parseSeparatedSessionRows(
  String output, {
  required String toolName,
}) {
  final sessions = <ToolSessionInfo>[];
  for (final line in output.trim().split('\n')) {
    if (line.trim().isEmpty) continue;
    final parts = line.split('\x1f');
    if (parts.length != 4) continue;

    final id = parts[0].trim();
    if (id.isEmpty || id.contains(RegExp(r'\s'))) continue;
    final title = parts[1].trim();
    final directory = parts[2].trim();
    final rawEpoch = parts[3].trim();
    final parsedEpoch = num.tryParse(rawEpoch);
    final epoch = parsedEpoch != null && parsedEpoch.isFinite
        ? parsedEpoch.toInt()
        : null;
    if (rawEpoch.isNotEmpty && epoch == null) continue;

    sessions.add(
      ToolSessionInfo(
        toolName: toolName,
        sessionId: id,
        workingDirectory: directory.isNotEmpty ? directory : null,
        // A time past DateTime's range keeps the row, without a time.
        lastActive: epoch == null || epoch <= 0 || epoch > _maxEpochMillis
            ? null
            : _dateTimeFromEpochValue(epoch),
        summary: title.isNotEmpty ? title : null,
      ),
    );
  }
  return sessions;
}

/// Reads top-level JSON fields from [decoded], or straight from the [raw] text
/// when the file is a truncated prefix that no longer parses.
Object? Function(String key) _jsonFieldReader(
  Map<String, dynamic>? decoded,
  String raw,
) => decoded != null
    ? (key) => decoded[key]
    : (key) =>
          _readJsonStringFromRaw(raw, key) ?? _readJsonNumberFromRaw(raw, key);

String? _decodeJsonStringCapture(String? rawCapture) {
  if (rawCapture == null) return null;
  try {
    final decoded = jsonDecode('"$rawCapture"');
    return decoded is String ? decoded : null;
  } on FormatException {
    return null;
  }
}

String? _readJsonStringFromRaw(String raw, String key) {
  final pattern = RegExp(
    '"${RegExp.escape(key)}"\\s*:\\s*"((?:\\\\.|[^"\\\\])*)"',
    multiLine: true,
  );
  return _decodeJsonStringCapture(pattern.firstMatch(raw)?.group(1));
}

int? _readJsonNumberFromRaw(String raw, String key) {
  final pattern = RegExp(
    '"${RegExp.escape(key)}"\\s*:\\s*(-?\\d+)',
    multiLine: true,
  );
  final match = pattern.firstMatch(raw);
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

String? _trimWorkingDirectory(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final withoutTrailingSlash = trimmed.length > 1 && trimmed.endsWith('/')
      ? trimmed.replaceFirst(RegExp(r'/+$'), '')
      : trimmed;
  return withoutTrailingSlash.replaceAll(RegExp('/+'), '/');
}

/// Matches a Windows-style absolute path (`C:\...`, `C:/...`, or the OSC/file
/// URI `/C:/...` form).
final _windowsWorkingDirectoryPattern = RegExp(r'^/?[A-Za-z]:[\\/]');

/// Matches a single backslash.
final _backslashPattern = RegExp(r'\\');

/// Whether [path] looks like a Windows path (drive-letter root or containing a
/// backslash separator) rather than a POSIX path.
bool _looksLikeWindowsPath(String path) {
  final trimmed = path.trim();
  return _windowsWorkingDirectoryPattern.hasMatch(trimmed) ||
      _backslashPattern.hasMatch(trimmed);
}

/// Normalizes a Windows working directory to a canonical comparable form:
/// forward slashes, the `/C:/…` URI form reduced to `C:/…`, and lower-cased
/// (Windows paths are case-insensitive). POSIX paths pass through unchanged.
String _normalizeWindowsWorkingDirectory(String value) {
  var result = value.trim().replaceFirstMapped(
    RegExp('^/([A-Za-z]:)'),
    (match) => match[1]!,
  );
  if (_looksLikeWindowsPath(result)) {
    result = result.replaceAll(_backslashPattern, '/').toLowerCase();
  }
  return result;
}

/// Normalizes a working directory for cross-worktree comparisons.
///
/// Paths under `repo.worktrees/<branch>/...` are normalized to `repo/...` so
/// sessions from sibling checkouts can still match the active project scope.
/// Windows paths are canonicalized (forward slashes, lower-cased, `/C:/`→`C:/`)
/// so backslash/drive-case/URI variants of the same directory still match.
String normalizeWorkingDirectoryForComparison(String value) {
  final windowsNormalized = _normalizeWindowsWorkingDirectory(value);
  final trimmed = _trimWorkingDirectory(windowsNormalized);
  if (trimmed == null) return windowsNormalized;

  final segments = trimmed.split('/');
  final normalizedSegments = <String>[];
  for (var index = 0; index < segments.length; index++) {
    final segment = segments[index];
    if (segment.endsWith('.worktrees') && index + 1 < segments.length) {
      normalizedSegments.add(
        segment.substring(0, segment.length - '.worktrees'.length),
      );
      index += 1;
      continue;
    }
    normalizedSegments.add(segment);
  }

  final normalized = normalizedSegments.join('/');
  return trimmed.startsWith('/') && !normalized.startsWith('/')
      ? '/$normalized'
      : normalized;
}

String _workingDirectoryPrefix(String path) =>
    path.endsWith('/') ? path : '$path/';

String? _relativeWorkingDirectoryPath(String child, String root) {
  if (child == root) return '';
  final prefix = _workingDirectoryPrefix(root);
  if (!child.startsWith(prefix)) return null;
  return child.substring(prefix.length);
}

String _joinWorkingDirectoryPath(String root, String relativePath) =>
    relativePath.isEmpty
    ? root
    : '${_workingDirectoryPrefix(root)}$relativePath';

bool _workingDirectoriesOverlap(String a, String b) =>
    a == b ||
    a.startsWith(_workingDirectoryPrefix(b)) ||
    b.startsWith(_workingDirectoryPrefix(a));

/// Parses `git worktree list --porcelain` output into root paths.
@visibleForTesting
List<String> parseGitWorktreeRoots(String raw) {
  final roots = <String>[];
  for (final line in const LineSplitter().convert(raw)) {
    if (!line.startsWith('worktree ')) continue;
    final root = _trimWorkingDirectory(line.substring('worktree '.length));
    if (root != null) roots.add(root);
  }
  return roots;
}

/// Builds all directories that should be treated as the active project scope.
///
/// This includes the active directory itself, the normalized `.worktrees`
/// equivalent, the git worktree roots when available, and corresponding
/// subdirectories across sibling worktrees.
@visibleForTesting
List<String> buildRelatedWorkingDirectories(
  String activeWorkingDirectory, {
  String? gitRoot,
  Iterable<String> gitWorktreeRoots = const <String>[],
}) {
  final trimmedActive = _trimWorkingDirectory(activeWorkingDirectory);
  if (trimmedActive == null) return const <String>[];

  final directories = <String>{};

  void addDirectory(String? directory) {
    final trimmed = _trimWorkingDirectory(directory);
    if (trimmed == null) return;
    directories
      ..add(trimmed)
      ..add(normalizeWorkingDirectoryForComparison(trimmed));
  }

  addDirectory(trimmedActive);

  final trimmedGitRoot = _trimWorkingDirectory(gitRoot);
  final relativePath = trimmedGitRoot == null
      ? null
      : _relativeWorkingDirectoryPath(trimmedActive, trimmedGitRoot);

  addDirectory(trimmedGitRoot);

  if (relativePath != null && relativePath.isNotEmpty) {
    for (final root in gitWorktreeRoots) {
      final trimmedRoot = _trimWorkingDirectory(root);
      if (trimmedRoot == null) continue;
      addDirectory(_joinWorkingDirectoryPath(trimmedRoot, relativePath));
    }
  }

  for (final root in gitWorktreeRoots) {
    addDirectory(root);
  }

  return directories.toList(growable: false);
}

/// Whether a discovered session belongs to the active project scope.
///
/// A session Pi relocated into another directory keeps the directory it started
/// in on [ToolSessionInfo.originWorkingDirectory], so both are checked. Every
/// scope filter must use this predicate: discovery scopes per provider, the
/// aggregate scopes again, and the incremental preview scopes a third time, so
/// a filter that only looks at the recorded directory silently drops the row.
bool discoveredSessionMatchesScope(
  ToolSessionInfo info,
  String workingDirectory, {
  Iterable<String> relatedWorkingDirectories = const <String>[],
}) =>
    matchesDiscoveredSessionWorkingDirectory(
      workingDirectory,
      info.workingDirectory,
      relatedWorkingDirectories: relatedWorkingDirectories,
    ) ||
    matchesDiscoveredSessionWorkingDirectory(
      workingDirectory,
      info.originWorkingDirectory,
      relatedWorkingDirectories: relatedWorkingDirectories,
    );

/// Whether a discovered session directory belongs to the active project scope.
@visibleForTesting
bool matchesDiscoveredSessionWorkingDirectory(
  String expectedWorkingDirectory,
  String? sessionDirectory, {
  Iterable<String> relatedWorkingDirectories = const <String>[],
}) {
  final trimmedSessionDirectory = _trimWorkingDirectory(sessionDirectory);
  if (trimmedSessionDirectory == null) return false;
  final comparableSessionDirectory = normalizeWorkingDirectoryForComparison(
    trimmedSessionDirectory,
  );
  final candidates = relatedWorkingDirectories.isNotEmpty
      ? relatedWorkingDirectories
      : <String>[expectedWorkingDirectory];
  for (final candidate in candidates) {
    final trimmedCandidate = _trimWorkingDirectory(candidate);
    if (trimmedCandidate == null) continue;
    final comparableCandidate = normalizeWorkingDirectoryForComparison(
      trimmedCandidate,
    );
    if (_workingDirectoriesOverlap(
      comparableCandidate,
      comparableSessionDirectory,
    )) {
      return true;
    }
  }
  return false;
}

/// Reads the Claude history working directory using only string-typed fields.
@visibleForTesting
String? readClaudeHistoryWorkingDirectory(Map<String, dynamic> entry) =>
    _readStringField(entry, 'directory') ?? _readStringField(entry, 'project');

/// Limits how many recent session files should be metadata-read after the
/// provider has already listed candidates in descending update order.
@visibleForTesting
int calculateRecentSessionMetadataReadLimit(int maxPerTool) =>
    _calculateDiscoveryScanLimit(
      maxPerTool,
      multiplier: 3,
      minimum: 24,
      maximum: 48,
    );

/// Sorts merged discovery sessions by recency before applying a scan cap.
@visibleForTesting
List<ToolSessionInfo> sortAndLimitDiscoveredSessions(
  Iterable<ToolSessionInfo> sessions,
  int limit,
) {
  final sortedSessions = sessions.toList(growable: false)
    ..sort(compareDiscoveredSessionsByRecency);
  return sortedSessions.take(limit).toList(growable: false);
}

/// Scopes discovered sessions to the active working directory on a per-tool
/// basis, preserving a tool's unscoped results when it lacks matching cwd
/// metadata instead of dropping that provider entirely.
@visibleForTesting
List<ToolSessionInfo> scopeDiscoveredSessionsToWorkingDirectory(
  Iterable<ToolSessionInfo> sessions,
  String workingDirectory, {
  Iterable<String> relatedWorkingDirectories = const <String>[],
}) {
  final sessionsByTool = <String, List<ToolSessionInfo>>{};
  for (final session in sessions) {
    sessionsByTool
        .putIfAbsent(session.toolName, () => <ToolSessionInfo>[])
        .add(session);
  }

  final scopedSessions = <ToolSessionInfo>[];
  for (final toolSessions in sessionsByTool.values) {
    final matchingSessions = toolSessions
        .where(
          (session) => discoveredSessionMatchesScope(
            session,
            workingDirectory,
            relatedWorkingDirectories: relatedWorkingDirectories,
          ),
        )
        .toList(growable: false);
    if (matchingSessions.isNotEmpty) {
      scopedSessions.addAll(matchingSessions);
      continue;
    }

    final sessionsWithoutWorkingDirectory = toolSessions
        .where(
          (session) =>
              session.workingDirectory == null ||
              session.workingDirectory!.isEmpty,
        )
        .toList(growable: false);
    scopedSessions.addAll(sessionsWithoutWorkingDirectory);
  }

  scopedSessions.sort(compareDiscoveredSessionsByRecency);
  return scopedSessions;
}

/// Discovers recent AI coding tool sessions on remote hosts by scanning
/// known session storage locations.
///
/// Each tool stores session history differently. This service encapsulates
/// the per-tool discovery logic and presents a unified list of
/// [ToolSessionInfo] entries.
class AgentSessionDiscoveryService {
  /// Creates a new [AgentSessionDiscoveryService].
  ///
  /// [execOutputTimeout] is how long a command's output may stall before the
  /// read ends with what arrived.
  AgentSessionDiscoveryService({
    DateTime Function()? now,
    TerminalConnectionBackendService? terminalBackendService,
    @visibleForTesting Duration execOutputTimeout = _defaultExecOutputTimeout,
  }) : _now = now ?? DateTime.now,
       _terminalBackendService = terminalBackendService,
       _execOutputTimeout = execOutputTimeout;

  final DateTime Function() _now;
  final Duration _execOutputTimeout;
  final TerminalConnectionBackendService? _terminalBackendService;
  final Map<_AgentSessionDiscoveryKey, _CachedDiscoveryResult> _discoveryCache =
      <_AgentSessionDiscoveryKey, _CachedDiscoveryResult>{};
  final Map<_AgentSessionDiscoveryKey, Stream<DiscoveredSessionsResult>>
  _inFlightDiscoveries =
      <_AgentSessionDiscoveryKey, Stream<DiscoveredSessionsResult>>{};
  final Map<_AgentSessionDiscoveryKey, DiscoveredSessionsResult>
  _inFlightDiscoverySnapshots =
      <_AgentSessionDiscoveryKey, DiscoveredSessionsResult>{};
  final Map<_AgentSessionDiscoveryScopeKey, _CachedRelatedWorkingDirectories>
  _relatedWorkingDirectoriesCache =
      <_AgentSessionDiscoveryScopeKey, _CachedRelatedWorkingDirectories>{};
  final Map<_AgentSessionDiscoveryScopeKey, Future<List<String>>>
  _inFlightRelatedWorkingDirectories =
      <_AgentSessionDiscoveryScopeKey, Future<List<String>>>{};

  /// Login environment prefixes by remote identity (no working directory).
  /// An entry that is not `captured` records a failed capture and holds the
  /// profile-sourcing prefix.
  final Map<
    _AgentSessionDiscoveryScopeKey,
    ({String prefix, bool captured, DateTime capturedAt})
  >
  _profileEnvironmentCache = {};
  final Map<_AgentSessionDiscoveryScopeKey, Future<String>>
  _inFlightProfileEnvironments = {};

  /// What discovery read from a Claude or Codex transcript, by remote
  /// identity and path, valid while the transcript keeps its mtime and size.
  /// A reopened picker and "load more" then read only what changed.
  final Map<
    (_AgentSessionDiscoveryScopeKey, String),
    ({DateTime modifiedAt, int size, Object? metadata})
  >
  _transcriptMetadataCache = {};

  late final List<_AgentSessionDiscoveryAdapter> _adapters =
      _createAgentSessionDiscoveryAdapters();
  late final Map<AgentLaunchTool, _AgentSessionDiscoveryAdapter>
  _adapterByTool =
      Map<AgentLaunchTool, _AgentSessionDiscoveryAdapter>.unmodifiable({
        for (final adapter in _adapters) adapter.tool: adapter,
      });

  /// Canonical tools with registered recent-session discovery adapters.
  @visibleForTesting
  List<AgentLaunchTool> get registeredAdapterTools =>
      _adapters.map((adapter) => adapter.tool).toList(growable: false);

  /// Invalidates cached and in-flight discovery state for [session].
  ///
  /// The next picker load starts fresh without reconnecting the SSH session.
  void invalidateSession(SshSession session) {
    bool matches(_AgentSessionDiscoveryScopeKey key) =>
        key.hostId == session.hostId &&
        key.hostname == session.config.hostname &&
        key.port == session.config.port &&
        key.username == session.config.username;

    _discoveryCache.removeWhere((key, _) => matches(key.scopeKey));
    _inFlightDiscoveries.removeWhere((key, _) => matches(key.scopeKey));
    _inFlightDiscoverySnapshots.removeWhere((key, _) => matches(key.scopeKey));
    _relatedWorkingDirectoriesCache.removeWhere((key, _) => matches(key));
    _inFlightRelatedWorkingDirectories.removeWhere((key, _) => matches(key));
    _profileEnvironmentCache.removeWhere((key, _) => matches(key));
    _inFlightProfileEnvironments.removeWhere((key, _) => matches(key));
    _transcriptMetadataCache.removeWhere((key, _) => matches(key.$1));
    for (final adapter in _adapters) {
      adapter.invalidateSession(matches);
    }
  }

  /// Warms the discovery cache for the given scope without changing UI state.
  ///
  /// This is useful for preloading likely session views ahead of user
  /// interaction so later visible loads can return from cache or join the
  /// in-flight discovery work.
  Future<void> prefetchSessions(
    SshSession session, {
    String? workingDirectory,
    int maxPerTool = 12,
    String? toolName,
  }) async {
    try {
      await discoverSessionsStream(
        session,
        workingDirectory: workingDirectory,
        maxPerTool: maxPerTool,
        toolName: toolName,
      ).drain<void>();
    } on Object catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'agent_session_discovery_service',
          context: ErrorDescription('while prefetching recent AI sessions'),
        ),
      );
    }
  }

  /// Discovers recent sessions and emits incremental updates as each tool
  /// finishes loading.
  ///
  /// This lets the UI render providers as they complete instead of waiting for
  /// the slowest tool before showing anything. Repeated loads for the same
  /// connection and scope reuse a short-lived cached result, while concurrent
  /// loads share the same in-flight discovery work.
  ///
  /// When [tools] is provided and [toolName] is `null`, only registered
  /// discovery adapters in [tools] are probed.
  Stream<DiscoveredSessionsResult> discoverSessionsStream(
    SshSession session, {
    String? workingDirectory,
    int maxPerTool = 12,
    String? toolName,
    Iterable<AgentLaunchTool>? tools,
  }) async* {
    _pruneExpiredCacheEntries();
    final normalizedTools = _normalizeRequestedTools(tools, toolName: toolName);
    if (normalizedTools != null && normalizedTools.isEmpty) {
      yield DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]);
      return;
    }
    final toolsKey = normalizedTools?.map((tool) => tool.name).join(',');
    final key = _AgentSessionDiscoveryKey.fromSession(
      session,
      workingDirectory: workingDirectory,
      maxPerTool: maxPerTool,
      toolName: toolName,
      toolsKey: toolsKey,
    );

    final freshCachedResult = _lookupCachedDiscoveryResult(key);
    if (freshCachedResult != null) {
      yield freshCachedResult;
      return;
    }

    // One list to show while the discovery runs: the newest this scope has,
    // which after "load more" is the shorter list of the same scope.
    final inFlightStream = _inFlightDiscoveries[key];
    final shown =
        (inFlightStream == null ? null : _inFlightDiscoverySnapshots[key]) ??
        _lookupScopedCachedDiscoveryResult(key.scopeKey) ??
        (inFlightStream == null
            ? _lookupScopedInFlightDiscoverySnapshot(key.scopeKey)
            : null) ??
        _lookupCachedDiscoveryResult(key, allowStale: true) ??
        _lookupScopedCachedDiscoveryResult(key.scopeKey, allowStale: true);
    if (shown != null) yield shown;

    yield* inFlightStream ??
        _startSharedDiscovery(
          key,
          session,
          workingDirectory: workingDirectory,
          maxPerTool: maxPerTool,
          toolName: toolName,
          tools: normalizedTools,
        );
  }

  List<AgentLaunchTool>? _normalizeRequestedTools(
    Iterable<AgentLaunchTool>? tools, {
    required String? toolName,
  }) {
    if (toolName != null || tools == null) return null;
    final requested = tools.toSet();
    final filtered = <AgentLaunchTool>[
      for (final adapter in _adapters)
        if (requested.contains(adapter.tool)) adapter.tool,
    ];
    if (filtered.length == _adapters.length) {
      return null;
    }
    return filtered;
  }

  Stream<DiscoveredSessionsResult> _startSharedDiscovery(
    _AgentSessionDiscoveryKey key,
    SshSession session, {
    required String? workingDirectory,
    required int maxPerTool,
    required String? toolName,
    List<AgentLaunchTool>? tools,
  }) {
    final controller = StreamController<DiscoveredSessionsResult>.broadcast();
    final stream = controller.stream;
    _inFlightDiscoveries[key] = stream;

    unawaited(() async {
      try {
        final resolvedWorkingDirectory =
            await _resolveRemoteHomeWorkingDirectory(session, workingDirectory);
        final relatedWorkingDirectories =
            await _resolveRelatedWorkingDirectoriesCached(
              session,
              resolvedWorkingDirectory,
            );
        final discoveries = _startToolDiscoveries(
          session,
          workingDirectory: resolvedWorkingDirectory,
          relatedWorkingDirectories: relatedWorkingDirectories,
          maxPerTool: maxPerTool,
          toolName: toolName,
          tools: tools,
          previewOnly: toolName == null,
        );
        final pendingResults = <int, Future<_IndexedToolDiscoveryResult>>{
          for (var index = 0; index < discoveries.length; index++)
            index: discoveries[index].then(
              (result) => _IndexedToolDiscoveryResult(index, result),
            ),
        };
        final completedResults = List<_ToolDiscoveryResult?>.filled(
          discoveries.length,
          null,
        );
        DiscoveredSessionsResult? previewSnapshot;

        while (pendingResults.isNotEmpty) {
          final completed = await Future.any(pendingResults.values);
          pendingResults.remove(completed.index)?.ignore();
          completedResults[completed.index] = completed.result;
          if (completed.result.enrichment case final enrichment?) {
            pendingResults[completed.index] = enrichment.then(
              (result) => _IndexedToolDiscoveryResult(completed.index, result),
            );
            // Publish the rows already known; the enriched ones replace them.
            // A row listed before keeps the label it had, so a reopened
            // picker does not swap a title for a prompt and back.
            if (toolName != null) {
              final partial = _keepingKnownSummaries(
                _buildDiscoveredSessionsResult(
                  completedResults.whereType<_ToolDiscoveryResult>(),
                  workingDirectory: resolvedWorkingDirectory,
                  relatedWorkingDirectories: relatedWorkingDirectories,
                  maxPerTool: maxPerTool,
                ),
                _lookupCachedDiscoveryResult(key, allowStale: true) ??
                    _lookupScopedCachedDiscoveryResult(
                      key.scopeKey,
                      allowStale: true,
                    ),
              );
              if (identical(_inFlightDiscoveries[key], stream)) {
                _inFlightDiscoverySnapshots[key] = partial;
              }
              controller.add(partial);
              continue;
            }
          }
          if (toolName == null) {
            final previewResult = _buildToolDiscoveryPreviewResult(
              completed.result,
              workingDirectory: resolvedWorkingDirectory,
              relatedWorkingDirectories: relatedWorkingDirectories,
            );
            previewSnapshot = _mergeDiscoveryPreviewSnapshot(
              previewSnapshot,
              previewResult,
            );
            if (identical(_inFlightDiscoveries[key], stream)) {
              _inFlightDiscoverySnapshots[key] = previewSnapshot;
            }
            controller.add(previewResult);
            await Future<void>.delayed(Duration.zero);
          }
        }

        final latestResult = _buildDiscoveredSessionsResult(
          completedResults.whereType<_ToolDiscoveryResult>(),
          workingDirectory: resolvedWorkingDirectory,
          relatedWorkingDirectories: relatedWorkingDirectories,
          maxPerTool: maxPerTool,
        );
        // Invalidated work may finish for its original listeners, but must not
        // restore a stale snapshot or overwrite a replacement discovery's one.
        if (identical(_inFlightDiscoveries[key], stream)) {
          _inFlightDiscoverySnapshots[key] = latestResult;
        }
        controller.add(latestResult);

        if (identical(_inFlightDiscoveries[key], stream)) {
          _discoveryCache[key] = _CachedDiscoveryResult(
            result: latestResult,
            cachedAt: _now(),
          );
        }
      } on Object catch (error, stackTrace) {
        controller.addError(error, stackTrace);
      } finally {
        if (identical(_inFlightDiscoveries[key], stream)) {
          _inFlightDiscoveries.remove(key);
          _inFlightDiscoverySnapshots.remove(key);
        }
        await controller.close();
      }
    }());

    return stream;
  }

  /// [partial] with the summaries [previous] had for the same sessions.
  DiscoveredSessionsResult _keepingKnownSummaries(
    DiscoveredSessionsResult partial,
    DiscoveredSessionsResult? previous,
  ) {
    if (previous == null || previous.sessions.isEmpty) return partial;
    final known = <(String, String), String>{
      for (final session in previous.sessions)
        (session.toolName, session.sessionId): ?session.summary,
    };
    return DiscoveredSessionsResult(
      sessions: [
        for (final session in partial.sessions)
          if (known[(session.toolName, session.sessionId)] case final summary?
              when summary != session.summary)
            ToolSessionInfo(
              toolName: session.toolName,
              sessionId: session.sessionId,
              workingDirectory: session.workingDirectory,
              originWorkingDirectory: session.originWorkingDirectory,
              lastActive: session.lastActive,
              summary: summary,
              additionalDirectories: session.additionalDirectories,
            )
          else
            session,
      ],
      failedTools: partial.failedTools,
      attemptedTools: partial.attemptedTools,
      incompleteTools: partial.incompleteTools,
    );
  }

  DiscoveredSessionsResult? _lookupCachedDiscoveryResult(
    _AgentSessionDiscoveryKey key, {
    bool allowStale = false,
  }) {
    final cached = _discoveryCache[key];
    if (cached == null) return null;
    final age = _now().difference(cached.cachedAt);
    if (age < _sessionDiscoveryCacheFreshTtl) {
      return cached.result;
    }
    if (allowStale && age < _sessionDiscoveryCacheRetentionTtl) {
      return cached.result;
    }
    return null;
  }

  DiscoveredSessionsResult? _lookupScopedCachedDiscoveryResult(
    _AgentSessionDiscoveryScopeKey scopeKey, {
    bool allowStale = false,
  }) {
    final now = _now();
    _AgentSessionDiscoveryKey? bestKey;
    _CachedDiscoveryResult? bestResult;
    for (final entry in _discoveryCache.entries) {
      if (entry.key.scopeKey != scopeKey) continue;
      final age = now.difference(entry.value.cachedAt);
      if (age >= _sessionDiscoveryCacheFreshTtl &&
          (!allowStale || age >= _sessionDiscoveryCacheRetentionTtl)) {
        continue;
      }
      if (bestKey == null ||
          entry.key.maxPerTool > bestKey.maxPerTool ||
          (entry.key.maxPerTool == bestKey.maxPerTool &&
              entry.value.cachedAt.isAfter(bestResult!.cachedAt))) {
        bestKey = entry.key;
        bestResult = entry.value;
      }
    }
    return bestResult?.result;
  }

  DiscoveredSessionsResult? _lookupScopedInFlightDiscoverySnapshot(
    _AgentSessionDiscoveryScopeKey scopeKey,
  ) {
    _AgentSessionDiscoveryKey? bestKey;
    DiscoveredSessionsResult? bestSnapshot;
    for (final entry in _inFlightDiscoverySnapshots.entries) {
      if (entry.key.scopeKey != scopeKey) continue;
      if (bestKey == null || entry.key.maxPerTool > bestKey.maxPerTool) {
        bestKey = entry.key;
        bestSnapshot = entry.value;
      }
    }
    return bestSnapshot;
  }

  void _pruneExpiredCacheEntries() {
    final now = _now();
    _discoveryCache.removeWhere(
      (_, entry) =>
          now.difference(entry.cachedAt) >= _sessionDiscoveryCacheRetentionTtl,
    );
    _relatedWorkingDirectoriesCache.removeWhere(
      (_, entry) =>
          now.difference(entry.cachedAt) >= _relatedWorkingDirectoriesCacheTtl,
    );
  }

  List<Future<_ToolDiscoveryResult>> _startToolDiscoveries(
    SshSession session, {
    required String? workingDirectory,
    required List<String> relatedWorkingDirectories,
    required int maxPerTool,
    required String? toolName,
    required bool previewOnly,
    List<AgentLaunchTool>? tools,
  }) {
    final selectedTools = toolName != null
        ? <AgentLaunchTool?>[_agentLaunchToolForSessionToolName(toolName)]
        : tools ??
              <AgentLaunchTool?>[for (final adapter in _adapters) adapter.tool];
    final request = _AgentSessionDiscoveryRequest(
      workingDirectory: workingDirectory,
      relatedWorkingDirectories: relatedWorkingDirectories,
      max: previewOnly ? 1 : maxPerTool,
      previewOnly: toolName == null && previewOnly,
      allowAcpDiscovery: toolName != null,
    );
    final channel = _controlChannelCommandBackend(session) == null
        ? AgentListCommandChannel(session, answerTimeout: _execOutputTimeout)
        : null;
    return [
      for (final tool in selectedTools)
        if (_adapterByTool[tool] case final adapter?)
          _reportingToolDiscovery(
            () => adapter.discover(this, session, request),
            channel,
          )
        else
          // A provider this service never probes still counts as attempted.
          Future.value(_ToolDiscoveryResult.empty(toolName!)),
    ];
  }

  /// Runs one tool's [discovery] so its commands can report a stalled read
  /// (see [_ToolDiscoveryRun]), which the handlers do not thread through.
  Future<_ToolDiscoveryResult> _reportingToolDiscovery(
    Future<_ToolDiscoveryResult> Function() discovery,
    AgentListCommandChannel? channel,
  ) {
    final run = _ToolDiscoveryRun(channel);
    return runZoned(
      () => discovery().then((result) => result.reportedBy(run)),
      zoneValues: {_toolDiscoveryRunZoneKey: run},
    );
  }

  DiscoveredSessionsResult _buildToolDiscoveryPreviewResult(
    _ToolDiscoveryResult result, {
    required String? workingDirectory,
    required List<String> relatedWorkingDirectories,
  }) {
    final previewSession = _firstToolDiscoveryPreviewSession(
      result.sessions,
      workingDirectory: workingDirectory,
      relatedWorkingDirectories: relatedWorkingDirectories,
    );
    return DiscoveredSessionsResult(
      sessions: previewSession == null
          ? const <ToolSessionInfo>[]
          : <ToolSessionInfo>[previewSession],
      failedTools:
          shouldSurfaceDiscoveryFailure(
            hadError: result.hadError || result.outputTimedOut,
            loadedSessionCount: result.sessions.length,
          )
          ? <String>[result.toolName]
          : const <String>[],
      attemptedTools: <String>[result.toolName],
      incompleteTools: result.outputTimedOut && result.sessions.isNotEmpty
          ? <String>[result.toolName]
          : const <String>[],
    );
  }

  ToolSessionInfo? _firstToolDiscoveryPreviewSession(
    Iterable<ToolSessionInfo> sessions, {
    required String? workingDirectory,
    required List<String> relatedWorkingDirectories,
  }) {
    ToolSessionInfo? unscopedFallback;
    for (final info in sessions) {
      final normalized = normalizeDiscoveredSessionInfo(
        info,
        activeWorkingDirectory: workingDirectory,
      );
      if (normalized == null) continue;

      if (workingDirectory == null || workingDirectory.isEmpty) {
        return normalized;
      }
      if (discoveredSessionMatchesScope(
        normalized,
        workingDirectory,
        relatedWorkingDirectories: relatedWorkingDirectories,
      )) {
        return normalized;
      }
      if (unscopedFallback == null &&
          (normalized.workingDirectory == null ||
              normalized.workingDirectory!.isEmpty)) {
        unscopedFallback = normalized;
      }
    }
    return unscopedFallback;
  }

  DiscoveredSessionsResult _mergeDiscoveryPreviewSnapshot(
    DiscoveredSessionsResult? current,
    DiscoveredSessionsResult next,
  ) {
    if (current == null) return next;
    final sessionsByTool = <String, ToolSessionInfo>{
      for (final session in current.sessions) session.toolName: session,
    };
    for (final session in next.sessions) {
      sessionsByTool.putIfAbsent(session.toolName, () => session);
    }
    return DiscoveredSessionsResult(
      sessions: sessionsByTool.values,
      failedTools: <String>{...current.failedTools, ...next.failedTools},
      attemptedTools: <String>{
        ...current.attemptedTools,
        ...next.attemptedTools,
      },
      incompleteTools: <String>{
        ...current.incompleteTools,
        ...next.incompleteTools,
      },
    );
  }

  DiscoveredSessionsResult _buildDiscoveredSessionsResult(
    Iterable<_ToolDiscoveryResult> results, {
    required String? workingDirectory,
    required List<String> relatedWorkingDirectories,
    required int maxPerTool,
  }) {
    final all = results
        .expand((result) => result.sessions)
        .map(
          (info) => normalizeDiscoveredSessionInfo(
            info,
            activeWorkingDirectory: workingDirectory,
          ),
        )
        .whereType<ToolSessionInfo>()
        .toList(growable: false);
    // A stalled listing that produced nothing is a failure, not an empty
    // history; one that produced rows keeps them and says more may exist.
    final failedTools = results
        .where(
          (result) => shouldSurfaceDiscoveryFailure(
            hadError: result.hadError || result.outputTimedOut,
            loadedSessionCount: result.sessions.length,
          ),
        )
        .map((result) => result.toolName);
    final attemptedTools = results.map((result) => result.toolName);
    final incompleteTools = results
        .where((result) => result.outputTimedOut && result.sessions.isNotEmpty)
        .map((result) => result.toolName)
        .toList(growable: false);

    if (workingDirectory != null && workingDirectory.isNotEmpty) {
      return DiscoveredSessionsResult(
        sessions: _limitDiscoveredSessionsPerTool(
          scopeDiscoveredSessionsToWorkingDirectory(
            all,
            workingDirectory,
            relatedWorkingDirectories: relatedWorkingDirectories,
          ),
          maxPerTool,
        ),
        failedTools: failedTools,
        attemptedTools: attemptedTools,
        incompleteTools: incompleteTools,
      );
    }

    return DiscoveredSessionsResult(
      sessions: _limitDiscoveredSessionsPerTool(all, maxPerTool),
      failedTools: failedTools,
      attemptedTools: attemptedTools,
      incompleteTools: incompleteTools,
    );
  }

  /// Builds the shell command to resume a specific session.
  ///
  /// If the session has a POSIX [ToolSessionInfo.workingDirectory], the command
  /// `cd`s there first so the CLI finds its project context. Windows working
  /// directories are omitted from the command — `cd '<path>' && <resume>` fails
  /// on cmd.exe (single quotes are literal) and PowerShell 5.1 (no `&&`) — and
  /// are instead applied via the new window's working directory, which every
  /// caller passes separately.
  String buildResumeCommand(
    ToolSessionInfo info, {
    bool startInYoloMode = false,
    String? launchProfile,
    bool windows = false,
    String? executable,
  }) {
    final tool = info.tool ?? _agentLaunchToolForSessionToolName(info.toolName);
    final resume = tool == null
        ? info.toolName.toLowerCase()
        : buildAgentResumeCommand(
            tool,
            info.sessionId,
            startInYoloMode: startInYoloMode,
            launchProfile: launchProfile,
            windows: windows,
            executable: executable,
          );

    final dir = info.workingDirectory;
    if (!windows &&
        dir != null &&
        dir.isNotEmpty &&
        !_looksLikeWindowsPath(dir)) {
      return 'cd ${shellEscapePosix(dir)} && $resume';
    }
    return resume;
  }

  /// Runs [query] scoped to the active directories and, when that yields
  /// nothing, unscoped, so a preset pointed at an unused directory still
  /// surfaces recent work instead of an empty picker.
  static Future<String> _queryScopedThenUnscoped(
    Future<String> Function({required bool scoped}) query, {
    required bool hasScope,
  }) async {
    final scoped = await query(scoped: true);
    if (scoped.trim().isNotEmpty || !hasScope) return scoped;
    return query(scoped: false);
  }

  List<ToolSessionInfo> _normalizeAndLimitSessions(
    Iterable<ToolSessionInfo> sessions,
    String? activeWorkingDirectory,
    int max,
  ) => sortAndLimitDiscoveredSessions(
    sessions
        .map(
          (info) => normalizeDiscoveredSessionInfo(
            info,
            activeWorkingDirectory: activeWorkingDirectory,
          ),
        )
        .whereType<ToolSessionInfo>(),
    max,
  );

  /// Scopes [sessions] to [workingDirectory] and [relatedWorkingDirectories],
  /// matching both recorded and origin working directories.
  @visibleForTesting
  List<ToolSessionInfo> scopeDiscoveredSessions(
    List<ToolSessionInfo> sessions, {
    required String? workingDirectory,
    required int max,
    List<String> relatedWorkingDirectories = const <String>[],
    bool normalize = true,
  }) => _scopeSessions(
    sessions,
    workingDirectory,
    relatedWorkingDirectories,
    max,
    normalize: normalize,
  );

  List<ToolSessionInfo> _scopeSessions(
    List<ToolSessionInfo> sessions,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool normalize = true,
  }) {
    final candidates = normalize
        ? sessions
              .map(
                (info) => normalizeDiscoveredSessionInfo(
                  info,
                  activeWorkingDirectory: workingDirectory,
                ),
              )
              .whereType<ToolSessionInfo>()
              .toList(growable: false)
        : sessions;
    final scoped = workingDirectory != null && workingDirectory.isNotEmpty
        ? candidates
              .where(
                (info) => discoveredSessionMatchesScope(
                  info,
                  workingDirectory,
                  relatedWorkingDirectories: relatedWorkingDirectories,
                ),
              )
              .toList(growable: false)
        : candidates;
    return sortAndLimitDiscoveredSessions(
      scoped.isNotEmpty ? scoped : candidates,
      max,
    );
  }

  // ── Helpers ────────────────────────────────────────────────────────────

  /// Runs a POSIX discovery [command] and returns its stdout.
  ///
  /// With [sourceProfile], the command sees the login environment: a CLI on
  /// the user's `PATH`, or a variable that moves an agent's store. The
  /// profile is sourced once per remote and its result reused (see
  /// [_profileEnvironmentPrefix]). Without it, the command gets only the
  /// stock tool directories, which is all a read of a fixed path under
  /// `$HOME` needs.
  Future<String> _exec(
    SshSession session,
    String command, {
    bool sourceProfile = true,
  }) async {
    final prefix = sourceProfile
        ? await _profileEnvironmentPrefix(session)
        : remoteFastPathPrefix;
    final run = Zone.current[_toolDiscoveryRunZoneKey] as _ToolDiscoveryRun?;
    final channel = run?.channel;
    // Only the login shell itself can source its profile.
    if (channel != null && prefix != remoteProfileSourcingPrefix) {
      final answer = await channel.run(_markCommandDone('$prefix$command'));
      if (answer != null) {
        if (_execDoneMarkerLinePattern.hasMatch(answer.output)) {
          return _stripDoneMarker(answer.output);
        }
        if (answer.timedOut) {
          run?.outputTimedOut = true;
          return answer.output;
        }
        // Cut short, for example by a full disk.
        channel.refuse();
      }
    }
    final result = await _execPrefixed(session, '$prefix$command');
    if (result.timedOut) {
      // The rows parsed from a cut listing are real, but more may exist.
      run?.outputTimedOut = true;
    }
    return result.output;
  }

  /// Runs [command] as given, through the control channel when the backend
  /// has one.
  Future<({String output, bool timedOut})> _execPrefixed(
    SshSession session,
    String command,
  ) async {
    final controlChannelBackend = _controlChannelCommandBackend(session);
    if (controlChannelBackend != null) {
      // A control command that runs out of time throws instead.
      final result = await controlChannelBackend.runClientCommand(
        _markCommandDone(command),
        priority: SshExecPriority.low,
      );
      return (output: _stripDoneMarker(result.output), timedOut: false);
    }
    return session.runQueuedExec(() async {
      final execSession = await openSshExec(
        session.execute(_markCommandDone(command)),
        _execOutputTimeout,
      );
      var finished = false;
      try {
        execSession.stderr.drain<void>().ignore();
        var timedOut = false;
        final output = await _readStdoutUntilDoneMarker(
          execSession,
          onTimeout: () => timedOut = true,
        );
        finished = !timedOut;
        return (output: output, timedOut: timedOut);
      } finally {
        if (finished) {
          execSession.close();
        } else {
          unawaited(
            closeAbandonedSshExec(execSession, grace: Duration.zero).then<void>(
              (_) {},
              onError: (Object _, StackTrace _) {
                try {
                  execSession.close();
                } on Object {
                  // Best-effort teardown on synthetic mocks or closed peers.
                }
              },
            ),
          );
        }
      }
    }, priority: SshExecPriority.low);
  }

  /// The prefix that gives a POSIX command the login environment.
  ///
  /// Sourcing the profile costs seconds on a host with a heavy shell setup,
  /// and a discovery runs many commands. The first one that needs the profile
  /// sources it once and records the variables discovery reads
  /// ([_profileEnvironmentVariables]); later commands export those instead.
  /// A capture is reused for [_profileEnvironmentMaxAge] and refreshed in the
  /// background after [_profileEnvironmentRefreshAfter]. When the capture
  /// fails, commands source the profile themselves, as they did before.
  Future<String> _profileEnvironmentPrefix(SshSession session) async {
    if (session.remoteIsWindows) return remoteProfileSourcingPrefix;
    final key = _AgentSessionDiscoveryScopeKey.fromSession(
      session,
      workingDirectory: null,
    );
    final cached = _profileEnvironmentCache[key];
    if (cached != null) {
      final age = _now().difference(cached.capturedAt);
      if (age <
          (cached.captured
              ? _profileEnvironmentMaxAge
              : _profileEnvironmentRetryAfter)) {
        if (cached.captured && age >= _profileEnvironmentRefreshAfter) {
          unawaited(_captureProfileEnvironment(session, key));
        }
        return cached.prefix;
      }
    }
    return _captureProfileEnvironment(session, key);
  }

  Future<String> _captureProfileEnvironment(
    SshSession session,
    _AgentSessionDiscoveryScopeKey key,
  ) {
    final inFlight = _inFlightProfileEnvironments[key];
    if (inFlight != null) return inFlight;

    late final Future<String> future;
    future =
        () async {
          String? prefix;
          try {
            final result = await _execPrefixed(
              session,
              '$remoteProfileSourcingPrefix$_profileEnvironmentCaptureCommand',
            );
            prefix = parseProfileEnvironmentCapture(result.output);
          } on Object {
            // Commands source the profile themselves until the next attempt.
          }
          if (identical(_inFlightProfileEnvironments[key], future)) {
            // A failed refresh keeps the environment already captured, and
            // waits a full refresh interval before the next attempt.
            final previous = _profileEnvironmentCache[key];
            final kept = prefix == null && (previous?.captured ?? false);
            _profileEnvironmentCache[key] = (
              prefix: kept
                  ? previous!.prefix
                  : prefix ?? remoteProfileSourcingPrefix,
              captured: kept || prefix != null,
              capturedAt: _now(),
            );
          }
          return prefix ??
              _profileEnvironmentCache[key]?.prefix ??
              remoteProfileSourcingPrefix;
        }().whenComplete(() {
          if (identical(_inFlightProfileEnvironments[key], future)) {
            _inFlightProfileEnvironments.remove(key);
          }
        });
    _inFlightProfileEnvironments[key] = future;
    return future;
  }

  /// Runs a PowerShell [script] on a Windows remote and returns its stdout.
  ///
  /// Windows shells cannot evaluate the POSIX command layer, so Windows-specific
  /// discovery builds a PowerShell script (see [windows_remote_powershell]) that
  /// emits the same output format the POSIX parsers expect. The script is wrapped
  /// in a single `powershell` invocation, compressed when long, which is valid whether
  /// it runs through a plain SSH exec channel or the MonkeyMux control channel.
  /// No POSIX profile prefix or done marker is added: the plain-exec reader
  /// returns on stream EOF and the control channel returns on process exit.
  ///
  /// A script that [startsProgram] never shares a PowerShell with others,
  /// because the program would read the scripts meant for that PowerShell.
  Future<String> _execWindowsPowerShell(
    SshSession session,
    String script, {
    bool startsProgram = false,
  }) async {
    final run = Zone.current[_toolDiscoveryRunZoneKey] as _ToolDiscoveryRun?;
    final answer = startsProgram ? null : await run?.channel?.run(script);
    if (answer != null) {
      if (answer.timedOut) run?.outputTimedOut = true;
      return answer.output;
    }
    final command = buildCompactWindowsPowerShellCommand(script);
    final controlChannelBackend = _controlChannelCommandBackend(session);
    if (controlChannelBackend != null) {
      return controlChannelBackend
          .runClientCommand(command, priority: SshExecPriority.low)
          .then((result) => result.output);
    }
    return session.runQueuedExec(() async {
      final execSession = await openSshExec(
        session.execute(command),
        _execOutputTimeout,
      );
      var finished = false;
      try {
        execSession.stderr.drain<void>().ignore();
        final output = await _readStdoutUntilDoneMarker(
          execSession,
          onTimeout: () => run?.outputTimedOut = true,
        );
        finished = !(run?.outputTimedOut ?? false);
        return output;
      } finally {
        if (finished) {
          execSession.close();
        } else {
          unawaited(
            closeAbandonedSshExec(execSession, grace: Duration.zero).then<void>(
              (_) {},
              onError: (Object _, StackTrace _) {
                try {
                  execSession.close();
                } on Object {
                  // Best-effort teardown on synthetic mocks or closed peers.
                }
              },
            ),
          );
        }
      }
    }, priority: SshExecPriority.low);
  }

  TerminalConnectionBackend? _controlChannelCommandBackend(SshSession session) {
    final terminalBackendService = _terminalBackendService;
    if (terminalBackendService == null) return null;
    final backend = terminalBackendService.resolve(session);
    return backend.capabilities.clientCommandsUseControlChannel
        ? backend
        : null;
  }

  static String _markCommandDone(String command) =>
      '{ $command; __flutty_agent_discovery_exec_status__=\$?; '
      'printf ${shellEscapePosix('\n$_execDoneMarker:%s\n')} '
      r'"$__flutty_agent_discovery_exec_status__"; }';

  static String _stripDoneMarker(String output) {
    final markerMatch = _execDoneMarkerLinePattern
        .allMatches(output)
        .lastOrNull;
    return markerMatch == null
        ? output
        : output.substring(0, markerMatch.start);
  }

  /// Reads stdout up to the done marker. Output that stalls for
  /// [_execOutputTimeout] ends the read with what arrived, after [onTimeout].
  Future<String> _readStdoutUntilDoneMarker(
    SSHSession execSession, {
    void Function()? onTimeout,
  }) async => (await readCommandOutputUntilMarker(
    execSession.stdout
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .timeout(_execOutputTimeout)
        .transform(
          StreamTransformer<String, String>.fromHandlers(
            handleError: (error, stackTrace, sink) {
              if (error is TimeoutException) onTimeout?.call();
              sink.addError(error, stackTrace);
            },
          ),
        ),
    _execDoneMarker,
    allowPartialOnTimeout: true,
  )).output;

  List<String?> _acpSessionListWorkingDirectories(
    String? workingDirectory,
    Iterable<String> relatedWorkingDirectories,
  ) {
    final directories = <String>{};
    for (final candidate in <String?>[
      workingDirectory,
      ...relatedWorkingDirectories,
    ]) {
      final trimmed = _trimWorkingDirectory(candidate);
      if (trimmed == null) continue;
      directories
        ..add(trimmed)
        ..add(normalizeWorkingDirectoryForComparison(trimmed));
    }
    return directories.isEmpty
        ? const <String?>[null]
        : directories.toList(growable: false);
  }

  /// Builds the POSIX command used to spawn [tool]'s ACP server for session
  /// listing, probing candidate executables when needed.
  @visibleForTesting
  String buildAcpSessionListCommand(
    AgentLaunchTool tool,
    String? workingDirectory, {
    bool changeToWorkingDirectory = false,
  }) {
    final provider = acpBuiltinProviders.firstWhere(
      (candidate) => candidate.tool == tool,
    );
    final command = provider.launchCommand;
    final args = command.arguments
        .map(
          (arg) => _safeShellTokenPattern.hasMatch(arg)
              ? arg
              : shellEscapePosix(arg),
        )
        .join(' ');
    final cdPrefix =
        !changeToWorkingDirectory ||
            workingDirectory == null ||
            workingDirectory.isEmpty
        ? ''
        : 'cd ${shellEscapePosix(workingDirectory)} && ';
    final candidates = provider.executableProbe.candidateExecutableNames;
    final needsProbe =
        candidates.length > 1 ||
        (candidates.isNotEmpty && candidates.first != command.executable);
    if (!needsProbe) {
      final base = args.isEmpty
          ? command.executable
          : '${command.executable} $args';
      return '$cdPrefix$base';
    }
    final sanitizedName = tool.commandName.replaceAll(
      RegExp('[^A-Za-z0-9_]'),
      '_',
    );
    final variableName = '__fl_$sanitizedName';
    final resolution =
        '$variableName=${command.executable}; for __fl_candidate in '
        '${candidates.join(' ')}; do '
        r'if command -v "$__fl_candidate" >/dev/null 2>&1; then '
        '$variableName="\$__fl_candidate"; break; fi; done;';
    final suffix = args.isEmpty ? '' : ' $args';
    return '$resolution $cdPrefix"\$$variableName"$suffix';
  }

  Future<_AcpSessionListResult?> _discoverAcpSessions(
    SshSession session, {
    required AgentLaunchTool tool,
    required String toolName,
    required String? workingDirectory,
    required List<String> relatedWorkingDirectories,
    required int max,
    bool changeToWorkingDirectory = false,
  }) async {
    if (session.remoteIsWindows) {
      // ACP discovery spawns the provider CLI and speaks a stdio JSON-RPC
      // protocol through a POSIX profile-sourcing wrapper, which does not work
      // on Windows shells. File-based discovery covers these providers instead.
      return null;
    }
    if (_controlChannelCommandBackend(session) != null) {
      return null;
    }
    final scopedWorkingDirectories = _acpSessionListWorkingDirectories(
      workingDirectory,
      relatedWorkingDirectories,
    );
    try {
      return await _listAcpSessions(
        session,
        tool: tool,
        toolName: toolName,
        workingDirectory: workingDirectory,
        listWorkingDirectories: scopedWorkingDirectories,
        max: max,
        changeToWorkingDirectory: changeToWorkingDirectory,
      );
    } on Object {
      return null;
    }
  }

  Future<_AcpSessionListResult?> _listAcpSessions(
    SshSession session, {
    required AgentLaunchTool tool,
    required String toolName,
    required String? workingDirectory,
    required List<String?> listWorkingDirectories,
    required int max,
    bool changeToWorkingDirectory = false,
  }) => session.runQueuedExec(() async {
    final execSession = await openSshExec(
      session.execute(
        '$remoteProfileSourcingPrefix${buildAcpSessionListCommand(tool, workingDirectory, changeToWorkingDirectory: changeToWorkingDirectory)}',
      ),
      _acpResponseTimeout,
    );
    var nextRequestId = 0;
    final outcome = await listRemoteAcpSessionsOverExec(
      execSession,
      timeout: _acpResponseTimeout,
      max: max,
      workingDirectories: listWorkingDirectories,
      continueOnListError: true,
      destroyAbandonedExec: true,
      requestIdFactory: () => nextRequestId++,
    );
    if (!outcome.supported) {
      return null;
    }

    final sessions = [
      for (final sessionInfo in outcome.sessions)
        ToolSessionInfo(
          toolName: toolName,
          sessionId: sessionInfo.sessionId,
          workingDirectory: sessionInfo.cwd.isEmpty ? null : sessionInfo.cwd,
          lastActive: _parseDateTimeValue(sessionInfo.updatedAt),
          summary: sessionInfo.title,
          additionalDirectories: sessionInfo.additionalDirectories,
        ),
    ];
    return _AcpSessionListResult(
      sessions: sortAndLimitDiscoveredSessions(sessions, max),
      hadError: outcome.hadError,
    );
  }, priority: SshExecPriority.low);

  /// Reads bounded file contents in batches: the first [maxBytes] bytes, the
  /// first [maxLines] lines, or the whole file, plus the last [tailLines]
  /// lines in the same round trip when requested. Line reads keep only
  /// complete records within a byte ceiling.
  ///
  /// On a POSIX remote, one command returns at most
  /// [_posixSnapshotBatchMaxBytes] of content, so the files are split across
  /// as many concurrent commands as that takes. Each line-limited segment
  /// stops at [segmentMaxBytes]. Three options keep a transcript's bulk on
  /// the remote and the work there small:
  ///
  /// * [scanBytes] looks only at the first and last N bytes of each file, so
  ///   a record of megabytes costs nothing. The line the window splits
  ///   arrives cut.
  /// * [lineFilter] keeps only the lines that contain one of these strings,
  ///   plus the file's first line, where formats put their header.
  /// * [maxLineBytes] cuts longer lines.
  ///
  /// A parser of cut lines must accept a cut record (see
  /// [decodeTruncatedJsonObject]).
  ///
  /// A Windows remote filters too, but searches the larger window of
  /// [snapshotSegmentMaxBytes] and cuts long strings inside a record instead
  /// of the record (see [windowsFileSnapshotScript]).
  Future<Map<String, _RemoteFileSnapshot>> _readRemoteFileSnapshots(
    SshSession session,
    Iterable<String> paths, {
    int? maxLines,
    int? maxBytes,
    int? tailLines,
    int? scanBytes,
    List<String> lineFilter = const <String>[],
    List<({List<String> require, List<String> exclude})> lineCompoundFilters =
        const <({List<String> require, List<String> exclude})>[],
    int? maxLineBytes,
    bool stripInlineDataFields = false,
    int segmentMaxBytes = _posixSnapshotSegmentMaxBytes,
  }) async {
    final uniquePaths = paths
        .where((path) => path.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (uniquePaths.isEmpty) {
      return const <String, _RemoteFileSnapshot>{};
    }
    final snapshots = <String, _RemoteFileSnapshot>{};
    assert(
      tailLines == null || (maxLines != null && maxBytes == null),
      'A tail read pairs with a head line read',
    );
    final lineRead = maxBytes == null && maxLines != null;
    assert(
      lineRead ||
          (lineFilter.isEmpty &&
              lineCompoundFilters.isEmpty &&
              maxLineBytes == null &&
              !stripInlineDataFields &&
              scanBytes == null),
      'Only line reads window, filter or cut lines',
    );
    if (session.remoteIsWindows) {
      final filtersLines =
          lineFilter.isNotEmpty || lineCompoundFilters.isNotEmpty;
      String script(List<String> batchPaths) => windowsFileSnapshotScript(
        batchPaths,
        maxLines: maxLines,
        maxBytes: maxBytes,
        tailLines: tailLines,
        lineFilter: lineFilter,
        lineCompoundFilters: lineCompoundFilters,
        maxStringBytes: maxLineBytes ?? _transcriptSnapshotMaxLineBytes,
      );
      final batches = await Future.wait([
        for (final batchPaths in windowsSnapshotPathBatches(
          uniquePaths,
          script,
          // Whole lines at both ends can fill a file's share of the batch, so
          // these reads stay few enough to have the full share.
          maxFiles: tailLines != null && !filtersLines
              ? _snapshotBatchMaxBytes ~/ _snapshotFileMaxBytes
              : _remoteFileSnapshotBatchSize,
        ))
          _execWindowsPowerShell(session, script(batchPaths)).then(
            (output) => _parseRemoteFileSnapshotOutput(
              output,
              // A filtered read sends complete records only.
              lineRead && !filtersLines
                  ? snapshotSegmentMaxBytes(
                      batchPaths.length,
                      withTail: tailLines != null,
                    )
                  : null,
              // A byte limit can fall inside a multi-byte character.
              allowMalformed: maxBytes != null || filtersLines,
            ),
          ),
      ]);
      batches.forEach(snapshots.addAll);
      return snapshots;
    }

    // A byte read fetches a metadata document that is mostly far below its
    // cap, so a batch is sized for half-full files; all of them at the cap
    // still stay under 2 MB.
    final perFileBytes = lineRead
        ? segmentMaxBytes * (tailLines == null ? 1 : 2)
        : maxBytes == null
        ? _posixSnapshotWholeFileMaxBytes
        : maxBytes ~/ 2;
    final batchSize = posixSnapshotBatches(
      uniquePaths.length,
      perFileBytes: perFileBytes,
    ).batchSize;
    final batches = await Future.wait([
      for (var start = 0; start < uniquePaths.length; start += batchSize)
        _exec(
          session,
          posixFileSnapshotCommand(
            uniquePaths.skip(start).take(batchSize).toList(growable: false),
            maxLines: maxLines,
            maxBytes: maxBytes,
            tailLines: tailLines,
            scanBytes: scanBytes,
            lineFilter: lineFilter,
            lineCompoundFilters: lineCompoundFilters,
            maxLineBytes: maxLineBytes,
            stripInlineDataFields: stripInlineDataFields,
            segmentMaxBytes: segmentMaxBytes,
          ),
          sourceProfile: false,
        ).then(
          (output) => _parseRemoteFileSnapshotOutput(
            output,
            lineRead ? segmentMaxBytes : null,
            // A byte limit can fall inside a multi-byte character.
            allowMalformed:
                maxBytes != null || maxLineBytes != null || scanBytes != null,
          ),
        ),
    ]);
    batches.forEach(snapshots.addAll);
    return snapshots;
  }

  /// The metadata cached for [file], when the file is unchanged since.
  ({T metadata})? _cachedTranscriptMetadata<T>(
    _AgentSessionDiscoveryScopeKey identity,
    _ListedFile file,
  ) {
    final cached = _transcriptMetadataCache[(identity, file.path)];
    if (cached == null ||
        cached.modifiedAt != file.modifiedAt ||
        cached.size != file.size) {
      return null;
    }
    final metadata = cached.metadata;
    return metadata is T ? (metadata: metadata) : null;
  }

  /// Remembers [metadata] for [file]. A listing without the file's mtime and
  /// size cannot tell a later change, so nothing is kept.
  void _cacheTranscriptMetadata(
    _AgentSessionDiscoveryScopeKey identity,
    _ListedFile file,
    Object? metadata,
  ) {
    final (:modifiedAt, :size, :path) = file;
    if (modifiedAt == null || size == null) return;
    _transcriptMetadataCache.remove((identity, path));
    if (_transcriptMetadataCache.length >= _transcriptMetadataCacheMaxEntries) {
      _transcriptMetadataCache.remove(_transcriptMetadataCache.keys.first);
    }
    _transcriptMetadataCache[(identity, path)] = (
      modifiedAt: modifiedAt,
      size: size,
      metadata: metadata,
    );
  }

  /// Expands shell-home shorthand before exact session-store lookup.
  ///
  /// Agent stores such as Pi encode the absolute cwd in their directory name.
  /// Quoting a host preset like `~/Code/project` for a remote command preserves
  /// the tilde literally, producing a bucket that can never exist. Resolve only
  /// the current user's `~` form through the remote environment; all other
  /// paths remain untouched.
  Future<String?> _resolveRemoteHomeWorkingDirectory(
    SshSession session,
    String? workingDirectory,
  ) async {
    final trimmed = _trimWorkingDirectory(workingDirectory);
    if (trimmed == null || session.remoteIsWindows) return trimmed;
    if (trimmed != '~' && !trimmed.startsWith('~/')) return trimmed;

    const marker = '__monkeyssh_agent_discovery_home__:';
    try {
      final output = await _exec(
        session,
        r'''[ -n "${HOME:-}" ] && printf '__monkeyssh_agent_discovery_home__:%s\n' "$HOME"''',
        sourceProfile: false,
      );
      final home = const LineSplitter()
          .convert(output)
          .where((line) => line.startsWith(marker))
          .map((line) => line.substring(marker.length).trim())
          .where((line) => line.isNotEmpty)
          .firstOrNull;
      if (home == null) return trimmed;
      return trimmed == '~' ? home : '$home/${trimmed.substring(2)}';
    } on Object {
      return trimmed;
    }
  }

  Future<List<String>> _resolveRelatedWorkingDirectoriesCached(
    SshSession session,
    String? workingDirectory,
  ) {
    final key = _AgentSessionDiscoveryScopeKey.fromSession(
      session,
      workingDirectory: workingDirectory,
    );
    if (key.workingDirectory == null) {
      return Future<List<String>>.value(const <String>[]);
    }

    _pruneExpiredCacheEntries();
    final cached = _relatedWorkingDirectoriesCache[key];
    if (cached != null) {
      return Future<List<String>>.value(cached.directories);
    }

    final inFlight = _inFlightRelatedWorkingDirectories[key];
    if (inFlight != null) {
      return inFlight;
    }

    late final Future<List<String>> future;
    future = _resolveRelatedWorkingDirectories(session, key.workingDirectory)
        .then((directories) {
          if (identical(_inFlightRelatedWorkingDirectories[key], future)) {
            _relatedWorkingDirectoriesCache[key] =
                _CachedRelatedWorkingDirectories(
                  directories: directories,
                  cachedAt: _now(),
                );
          }
          return directories;
        })
        .whenComplete(() {
          if (identical(_inFlightRelatedWorkingDirectories[key], future)) {
            _inFlightRelatedWorkingDirectories.remove(key);
          }
        });
    _inFlightRelatedWorkingDirectories[key] = future;
    return future;
  }

  Future<List<String>> _resolveRelatedWorkingDirectories(
    SshSession session,
    String? workingDirectory,
  ) async {
    final trimmedWorkingDirectory = _trimWorkingDirectory(workingDirectory);
    if (trimmedWorkingDirectory == null) return const <String>[];

    if (session.remoteIsWindows) {
      // The related-directory probe uses a POSIX `git ... worktree list`
      // pipeline that Windows shells cannot run. Use the pure-Dart heuristic
      // expansion instead of firing a failing exec on every discovery.
      return buildRelatedWorkingDirectories(trimmedWorkingDirectory);
    }

    try {
      final gitOutput = await _exec(
        session,
        r'ROOT=$(git -C '
        '${shellEscapePosix(trimmedWorkingDirectory)}'
        ' rev-parse --show-toplevel 2>/dev/null) && '
        r'[ -n "$ROOT" ] && printf "root=%s\n" "$ROOT" && '
        'git -C '
        '${shellEscapePosix(trimmedWorkingDirectory)}'
        ' worktree list --porcelain 2>/dev/null',
        // Git sits in a stock tool directory; the login environment, which
        // is slow to source, would only delay every tool behind this probe.
        sourceProfile: false,
      );
      if (gitOutput.trim().isEmpty) {
        return buildRelatedWorkingDirectories(trimmedWorkingDirectory);
      }

      String? gitRoot;
      final worktreeLines = StringBuffer();
      for (final line in const LineSplitter().convert(gitOutput)) {
        if (gitRoot == null && line.startsWith('root=')) {
          gitRoot = _trimWorkingDirectory(line.substring('root='.length));
          continue;
        }
        worktreeLines.writeln(line);
      }

      return buildRelatedWorkingDirectories(
        trimmedWorkingDirectory,
        gitRoot: gitRoot,
        gitWorktreeRoots: parseGitWorktreeRoots(worktreeLines.toString()),
      );
    } on Object {
      return buildRelatedWorkingDirectories(trimmedWorkingDirectory);
    }
  }

  List<ToolSessionInfo> _limitDiscoveredSessionsPerTool(
    List<ToolSessionInfo> sessions,
    int maxPerTool,
  ) {
    final groupedSessions = <String, List<ToolSessionInfo>>{};
    for (final session in sessions) {
      groupedSessions
          .putIfAbsent(session.toolName, () => <ToolSessionInfo>[])
          .add(session);
    }

    final limited = <ToolSessionInfo>[];
    for (final toolSessions in groupedSessions.values) {
      toolSessions.sort(compareDiscoveredSessionsByRecency);
      limited.addAll(toolSessions.take(maxPerTool));
    }
    limited.sort(compareDiscoveredSessionsByRecency);
    return limited;
  }

  static String? _firstNonEmpty(Iterable<String?> values) {
    for (final value in values) {
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }

  static bool _matchesWorkingDirectory(
    String expectedDirectory,
    String? sessionDirectory,
  ) {
    if (sessionDirectory == null || sessionDirectory.isEmpty) return false;
    return sessionDirectory == expectedDirectory ||
        _pathLastSegment(sessionDirectory) ==
            _pathLastSegment(expectedDirectory);
  }
}

final _safeShellTokenPattern = RegExp(r'^[A-Za-z0-9_./:-]+$');

@immutable
class _AgentSessionDiscoveryKey {
  const _AgentSessionDiscoveryKey({
    required this.scopeKey,
    required this.maxPerTool,
  });

  factory _AgentSessionDiscoveryKey.fromSession(
    SshSession session, {
    required String? workingDirectory,
    required int maxPerTool,
    String? toolName,
    String? toolsKey,
  }) => _AgentSessionDiscoveryKey(
    scopeKey: _AgentSessionDiscoveryScopeKey.fromSession(
      session,
      workingDirectory: workingDirectory,
      toolName: toolName,
      toolsKey: toolsKey,
    ),
    maxPerTool: maxPerTool,
  );

  final _AgentSessionDiscoveryScopeKey scopeKey;
  final int maxPerTool;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _AgentSessionDiscoveryKey &&
          scopeKey == other.scopeKey &&
          maxPerTool == other.maxPerTool;

  @override
  int get hashCode => Object.hash(scopeKey, maxPerTool);
}

@immutable
class _AgentSessionDiscoveryScopeKey {
  const _AgentSessionDiscoveryScopeKey({
    required this.hostId,
    required this.hostname,
    required this.port,
    required this.username,
    required this.workingDirectory,
    required this.toolName,
    this.toolsKey,
  });

  factory _AgentSessionDiscoveryScopeKey.fromSession(
    SshSession session, {
    required String? workingDirectory,
    String? toolName,
    String? toolsKey,
  }) => _AgentSessionDiscoveryScopeKey(
    hostId: session.hostId,
    hostname: session.config.hostname,
    port: session.config.port,
    username: session.config.username,
    workingDirectory: _trimWorkingDirectory(workingDirectory),
    toolName: toolName,
    toolsKey: toolsKey,
  );

  final int hostId;
  final String hostname;
  final int port;
  final String username;
  final String? workingDirectory;
  final String? toolName;
  final String? toolsKey;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _AgentSessionDiscoveryScopeKey &&
          hostId == other.hostId &&
          hostname == other.hostname &&
          port == other.port &&
          username == other.username &&
          workingDirectory == other.workingDirectory &&
          toolName == other.toolName &&
          toolsKey == other.toolsKey;

  @override
  int get hashCode => Object.hash(
    hostId,
    hostname,
    port,
    username,
    workingDirectory,
    toolName,
    toolsKey,
  );
}

class _CachedDiscoveryResult {
  const _CachedDiscoveryResult({required this.result, required this.cachedAt});

  final DiscoveredSessionsResult result;
  final DateTime cachedAt;
}

class _CachedRelatedWorkingDirectories {
  const _CachedRelatedWorkingDirectories({
    required this.directories,
    required this.cachedAt,
  });

  final List<String> directories;
  final DateTime cachedAt;
}

class _ToolDiscoveryResult {
  _ToolDiscoveryResult.success(
    AgentLaunchTool tool,
    this.sessions, {
    this.hadError = false,
    this.enrichment,
  }) : toolName = tool.discoveredSessionToolName!,
       outputTimedOut = false;

  _ToolDiscoveryResult.failure(AgentLaunchTool tool)
    : toolName = tool.discoveredSessionToolName!,
      sessions = const <ToolSessionInfo>[],
      hadError = true,
      outputTimedOut = false,
      enrichment = null;

  const _ToolDiscoveryResult.empty(this.toolName)
    : sessions = const <ToolSessionInfo>[],
      hadError = false,
      outputTimedOut = false,
      enrichment = null;

  const _ToolDiscoveryResult._({
    required this.toolName,
    required this.sessions,
    required this.hadError,
    required this.outputTimedOut,
    required this.enrichment,
  });

  final String toolName;
  final List<ToolSessionInfo> sessions;
  final bool hadError;

  /// Whether a command behind these rows stalled and was read only in part,
  /// so sessions may be missing.
  final bool outputTimedOut;

  /// A more complete result whose rows replace these once it settles.
  final Future<_ToolDiscoveryResult>? enrichment;

  /// These rows as reported by [run], along with every enrichment of them.
  _ToolDiscoveryResult reportedBy(_ToolDiscoveryRun run) =>
      _ToolDiscoveryResult._(
        toolName: toolName,
        sessions: sessions,
        hadError: hadError,
        outputTimedOut: outputTimedOut || run.outputTimedOut,
        enrichment: enrichment?.then((result) => result.reportedBy(run)),
      );
}

class _IndexedToolDiscoveryResult {
  const _IndexedToolDiscoveryResult(this.index, this.result);

  final int index;
  final _ToolDiscoveryResult result;
}

class _AcpSessionListResult {
  const _AcpSessionListResult({required this.sessions, required this.hadError});

  final List<ToolSessionInfo> sessions;
  final bool hadError;
}

class _RemoteFileSnapshot {
  const _RemoteFileSnapshot({required this.content, this.tailContent});

  final String content;

  /// The last `tailLines` lines when the reader asked for them.
  final String? tailContent;
}

/// Parses snapshot output; [lineCeiling] is the byte ceiling a line-limited
/// read stopped at, if any.
Future<Map<String, _RemoteFileSnapshot>> _parseRemoteFileSnapshotOutput(
  String output,
  int? lineCeiling, {
  bool allowMalformed = false,
}) {
  final input = (output, lineCeiling, allowMalformed);
  if (output.length < 8192) {
    return Future<Map<String, _RemoteFileSnapshot>>.value(
      _parseRemoteFileSnapshotOutputSync(input),
    );
  }
  return compute(_parseRemoteFileSnapshotOutputSync, input);
}

/// Drops the JSONL record a byte ceiling cut: the trailing fragment of a head
/// read, or the leading fragment of a tail read.
Uint8List _completeRecords(Uint8List bytes, int? ceiling, {bool tail = false}) {
  if (ceiling == null || bytes.length < ceiling) return bytes;
  if (!tail) {
    return Uint8List.sublistView(bytes, 0, bytes.lastIndexOf(0x0a) + 1);
  }
  final firstNewline = bytes.indexOf(0x0a);
  return Uint8List.sublistView(
    bytes,
    firstNewline < 0 ? bytes.length : firstNewline + 1,
  );
}

Map<String, _RemoteFileSnapshot> _parseRemoteFileSnapshotOutputSync(
  (String, int?, bool) input,
) {
  final (output, ceiling, allowMalformed) = input;
  final snapshots = <String, _RemoteFileSnapshot>{};
  for (final line in output.split('\n')) {
    if (line.trim().isEmpty) continue;
    final parts = line.split('\x1f');
    if (parts.length < 2) continue;

    final path = parts[0].trim();
    if (path.isEmpty) continue;

    try {
      snapshots[path] = _RemoteFileSnapshot(
        content: utf8.decode(
          _completeRecords(base64Decode(parts[1].trim()), ceiling),
          allowMalformed: allowMalformed,
        ),
        tailContent: parts.length < 3
            ? null
            : utf8.decode(
                _completeRecords(
                  base64Decode(parts[2].trim()),
                  ceiling,
                  tail: true,
                ),
                allowMalformed: allowMalformed,
              ),
      );
    } on FormatException {
      continue;
    }
  }
  return snapshots;
}

String _fileNameWithoutExtension(String path) {
  final fileName = path
      .split(RegExp(r'[/\\]'))
      .where((segment) => segment.isNotEmpty)
      .lastOrNull;
  if (fileName == null || fileName.isEmpty) return '';
  final dotIndex = fileName.lastIndexOf('.');
  return dotIndex <= 0 ? fileName : fileName.substring(0, dotIndex);
}

// ── Windows PowerShell discovery command builders ──────────────────────────
// Windows remotes run cmd.exe/PowerShell, which cannot evaluate the POSIX
// find/tail/stat command layer. These builders emit PowerShell scripts (run via
// `powershell -EncodedCommand`; see windows_remote_powershell.dart) that produce
// the exact output formats the existing POSIX parsers expect: newest-first
// forward-slash paths, and `path\x1f mtime \x1f base64` snapshot lines. Most
// provider state lives below `%USERPROFILE%`, while app-data based tools may use
// `%LOCALAPPDATA%` or `%APPDATA%`; the list helpers support all three roots.

String _windowsPowerShellArrayLiteral(Iterable<String> values) =>
    values.map(powerShellSingleQuote).join(',');

String _windowsEnvironmentVariableArrayLiteral(Iterable<String> names) {
  final references = <String>[];
  for (final name in names) {
    final normalized = name.trim().toUpperCase();
    if (!RegExp(r'^[A-Z_][A-Z0-9_]*$').hasMatch(normalized)) {
      throw ArgumentError.value(name, 'names', 'Invalid environment variable');
    }
    references.add('\$env:$normalized');
  }
  return references.join(',');
}

/// Builds a PowerShell boolean expression that is true when `$__flN` (a file
/// leaf name) matches any of [globs] via `-like`. Used instead of
/// `Get-ChildItem -Include`, which is silently ignored with `-LiteralPath` on
/// Windows PowerShell 5.1 and would return every file.
String _windowsNameLikeCondition(List<String> globs) => globs
    .map(
      (glob) =>
          r'($__flN -like '
          '${powerShellSingleQuote(glob)})',
    )
    .join(' -or ');

const _posixFileTimestampsScript =
    'if stat -c %Y / >/dev/null 2>&1; then '
    "stat -c '%Y\t%n' \"\$@\"; "
    "else stat -f '%m\t%N' \"\$@\"; fi";
const _posixFileTimestampsAndSizesScript =
    'if stat -c %Y / >/dev/null 2>&1; then '
    "stat -c '%Y\t%s\t%n' \"\$@\"; "
    "else stat -f '%m\t%z\t%N' \"\$@\"; fi";

String _newestFilePathsCommand(String timestampsCommand, int limit) =>
    '$timestampsCommand | LC_ALL=C sort -t "\t" -k1,1nr | head -n $limit';

/// Globally sorts timestamp/path records from every batch of [findCommand].
///
/// Emits `<epoch seconds>\t<path>` lines, newest first, so readers can use
/// the mtime the listing already computed instead of running `stat` again.
/// [withSize] adds a `<bytes>\t` field after the mtime.
@visibleForTesting
String posixListNewestFilesCommand(
  String findCommand,
  int limit, {
  bool withSize = false,
}) => _newestFilePathsCommand(
  '{ $findCommand -exec sh -c ${shellEscapePosix(withSize ? _posixFileTimestampsAndSizesScript : _posixFileTimestampsScript)} '
  'sh {} + 2>/dev/null || true; }',
  limit,
);

/// Builds a PowerShell script listing files under [relativeRoot] below one or
/// more Windows user roots that match any of [includeGlobs], newest first,
/// limited to [limit].
///
/// Emits one `<epoch seconds>\t[<bytes>\t]<forward-slash path>` line per file,
/// mirroring [posixListNewestFilesCommand]. The size is read from the file
/// itself, because Windows brings a directory's copy up to date only when the
/// writer closes the file, and left out when it is 0, as it is for a symbolic
/// link whose target may change. When
/// [pathLikeFilters] is non-empty only files whose forward-slash path matches at
/// least one `-like` pattern are emitted (mirroring `find ... -path <pattern>`).
/// [pathRegexFilter] optionally restricts full paths before sorting and limiting.
/// [maxDepth] bounds traversal itself, excluding deeper worker/artifact trees.
/// [additionalRelativeRoots] and [rootEnvironmentVariables] let callers include
/// `%LOCALAPPDATA%` / `%APPDATA%` layouts without duplicating script builders.
/// When [overrideRootEnvironmentVariable] is non-empty on the remote, its
/// [overrideRelativeRoot] replaces all fallback roots instead of supplementing
/// them. This mirrors `${VAR:-fallback}` semantics on POSIX.
@visibleForTesting
String windowsListNewestFilesScript({
  required String relativeRoot,
  required List<String> includeGlobs,
  required int limit,
  List<String> additionalRelativeRoots = const <String>[],
  List<String> pathLikeFilters = const <String>[],
  String? pathRegexFilter,
  int? maxDepth,
  List<String> rootEnvironmentVariables =
      _windowsUserProfileRootEnvironmentVariables,
  String? overrideRootEnvironmentVariable,
  String? overrideRelativeRoot,
}) {
  if ((overrideRootEnvironmentVariable == null) !=
      (overrideRelativeRoot == null)) {
    throw ArgumentError(
      'overrideRootEnvironmentVariable and overrideRelativeRoot must be set together',
    );
  }
  final relativeRootsLiteral = _windowsPowerShellArrayLiteral([
    relativeRoot,
    ...additionalRelativeRoots,
  ]);
  final rootEnvironmentVariablesLiteral =
      _windowsEnvironmentVariableArrayLiteral(rootEnvironmentVariables);
  final body = StringBuffer()
    ..write('\$__flRelRoots=@($relativeRootsLiteral);')
    ..write('\$__flRootBases=@($rootEnvironmentVariablesLiteral);');
  if (overrideRootEnvironmentVariable != null) {
    final overrideRootLiteral = _windowsEnvironmentVariableArrayLiteral([
      overrideRootEnvironmentVariable,
    ]);
    body
      ..write('\$__flOverrideBase=$overrideRootLiteral;')
      ..write(r'if(![string]::IsNullOrWhiteSpace([string]$__flOverrideBase)){')
      ..write(
        '\$__flRelRoots=@(${powerShellSingleQuote(overrideRelativeRoot!)});',
      )
      ..write(r'$__flRootBases=@(([string]$__flOverrideBase).Trim())}');
  }
  body
    ..write(r'$__flRoots=@();')
    ..write(r'foreach($__flBase in $__flRootBases){')
    ..write(r'if([string]::IsNullOrWhiteSpace([string]$__flBase)){continue}')
    ..write(r'foreach($__flRelRoot in $__flRelRoots){')
    ..write(r'$__flRoots+=(Join-Path $__flBase $__flRelRoot)}}')
    ..write(r'$__flItems=@();foreach($__flRoot in $__flRoots){')
    ..write(
      r'$__flItems+=@(Get-ChildItem -LiteralPath $__flRoot -Recurse -File ',
    )
    ..write(maxDepth == null ? '' : '-Depth $maxDepth ')
    ..write(
      r'2>$null|Where-Object {$__flN=$_.Name;$__flFn=($_.FullName -replace ',
    )
    ..write(r"'\\','/');(")
    ..write(_windowsNameLikeCondition(includeGlobs));
  if (pathLikeFilters.isNotEmpty) {
    body
      ..write(' -and (')
      ..write(
        pathLikeFilters
            .map(
              (f) =>
                  r'($__flFn -like '
                  '${powerShellSingleQuote(f)})',
            )
            .join(' -or '),
      )
      ..write(')');
  }
  if (pathRegexFilter != null) {
    body.write(
      ' -and (\$__flFn -match ${powerShellSingleQuote(pathRegexFilter)})',
    );
  }
  body
    ..write(')})};')
    ..write(r'$__flItems=@($__flItems|Sort-Object LastWriteTimeUtc -Descending')
    ..write('|Select-Object -First ')
    ..write('$limit')
    ..write(');')
    ..write(r'$__flSeen=@{};')
    ..write(r'$__flEpoch=New-Object DateTime(1970,1,1,0,0,0,')
    ..write('([DateTimeKind]::Utc));')
    ..write(r'foreach($__flF in $__flItems){')
    ..write(r"$__flPath=($__flF.FullName -replace '\\','/');")
    ..write(r'if($__flSeen.ContainsKey($__flPath)){continue}')
    ..write(r'$__flSeen[$__flPath]=$true;')
    ..write(r'[void]$__flOut.Append([string][int64](')
    ..write(r'($__flF.LastWriteTimeUtc-$__flEpoch).TotalSeconds));')
    ..write(r'[void]$__flOut.Append([char]9);')
    ..write(r'$__flF.Refresh();if($__flF.Length -gt 0){')
    ..write(r'[void]$__flOut.Append($__flF.Length).Append([char]9)};')
    ..write(r'[void]$__flOut.Append($__flPath);')
    ..write(r'[void]$__flOut.Append([char]10)}');
  return powerShellUtf8OutputScript(body.toString());
}

/// Builds a PowerShell script that emits the last [lines] lines of
/// `%USERPROFILE%\<relativePath>`, mirroring `tail -n <lines> <file>`.
///
/// When [overrideRootEnvironmentVariable] is non-empty on the remote, its
/// [overrideRelativePath] replaces `%USERPROFILE%\<relativePath>`, mirroring
/// `${VAR:-fallback}` semantics on POSIX.
@visibleForTesting
String windowsTailFileScript({
  required String relativePath,
  required int lines,
  String? overrideRootEnvironmentVariable,
  String? overrideRelativePath,
}) {
  if ((overrideRootEnvironmentVariable == null) !=
      (overrideRelativePath == null)) {
    throw ArgumentError(
      'overrideRootEnvironmentVariable and overrideRelativePath must be set together',
    );
  }
  final body = StringBuffer()
    ..write(r'$__flPath=Join-Path $env:USERPROFILE ')
    ..write(powerShellSingleQuote(relativePath))
    ..write(';');
  if (overrideRootEnvironmentVariable != null) {
    final overrideRootLiteral = _windowsEnvironmentVariableArrayLiteral([
      overrideRootEnvironmentVariable,
    ]);
    body
      ..write('\$__flOverrideBase=$overrideRootLiteral;')
      ..write(r'if(![string]::IsNullOrWhiteSpace([string]$__flOverrideBase)){')
      ..write(r'$__flPath=Join-Path ([string]$__flOverrideBase).Trim() ')
      ..write(powerShellSingleQuote(overrideRelativePath!))
      ..write('}');
  }
  body
    ..write(r'if(Test-Path -LiteralPath $__flPath -PathType Leaf){')
    ..write(r'$__flLines=@(Get-Content -LiteralPath $__flPath -Tail ')
    ..write('$lines')
    ..write(r' -Encoding UTF8 2>$null);')
    ..write(r'foreach($__flL in $__flLines){[void]$__flOut.Append($__flL);')
    ..write(r'[void]$__flOut.Append([char]10)}}');
  return powerShellUtf8OutputScript(body.toString());
}

/// Builds the POSIX command that emits `path\x1f base64[\x1f base64]`
/// snapshot lines for [paths], as [_parseRemoteFileSnapshotOutputSync] reads
/// them.
///
/// [maxBytes] reads the first N bytes; a null [maxLines] and [maxBytes] reads
/// the whole file up to [_posixSnapshotWholeFileMaxBytes]; otherwise the
/// first [maxLines] lines are read, with the last [tailLines] lines as a
/// second field. A line read looks only at the first and last [scanBytes] of
/// the file when given, keeps the lines that contain one of [lineFilter]
/// (and the first line it reads from the start of the file), cuts each to
/// [maxLineBytes], and stops at [segmentMaxBytes].
@visibleForTesting
String posixFileSnapshotCommand(
  List<String> paths, {
  int? maxLines,
  int? maxBytes,
  int? tailLines,
  int? scanBytes,
  List<String> lineFilter = const <String>[],
  List<({List<String> require, List<String> exclude})> lineCompoundFilters =
      const <({List<String> require, List<String> exclude})>[],
  int? maxLineBytes,
  bool stripInlineDataFields = false,
  int segmentMaxBytes = _posixSnapshotSegmentMaxBytes,
}) {
  const encode = r' | $BASE64_BIN | $TR_BIN -d "\n"; ';
  const source = r'"$path" 2>/dev/null';
  final hasLineFilter = lineFilter.isNotEmpty || lineCompoundFilters.isNotEmpty;
  final selectsLines = hasLineFilter || maxLineBytes != null;

  String awkIndex(String text) =>
      'index(\$0,"${text.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}")';

  // One awk pass keeps the wanted lines and cuts them. It works on bytes: a
  // transcript is not always valid in the locale. [lineLimit] stops the pass
  // itself; [keepFirstLine] keeps a file's header whatever it holds.
  String select({int? lineLimit, bool keepFirstLine = false}) {
    final matches = <String>[
      if (keepFirstLine) 'NR==1',
      for (final text in lineFilter) awkIndex(text),
      for (final compound in lineCompoundFilters)
        if (compound.require.isNotEmpty || compound.exclude.isNotEmpty)
          '(${[for (final text in compound.require) awkIndex(text), for (final text in compound.exclude) '!${awkIndex(text)}'].join('&&')})',
    ].join('||');
    // Strip large inline base64 `"data":"..."` attachment payloads before
    // cutting to [maxLineBytes], so a `[image, text]` user record keeps the
    // trailing text block without transferring megabytes of image data.
    final stripData = stripInlineDataFields && maxLineBytes != null
        ? 'if(length(\$0)>$maxLineBytes)'
              r'gsub(/"data":[[:space:]]*"[^"]*"/,"\"data\":\"\"");'
        : '';
    final program =
        '${lineLimit == null ? '' : 'NR>$lineLimit{exit}'}'
        '${hasLineFilter ? matches : ''}'
        '{${stripData}print ${maxLineBytes == null ? r'$0' : 'substr(\$0,1,$maxLineBytes)'}}';
    return '${r'LC_ALL=C $AWK_BIN '}${shellEscapePosix(program)}';
  }

  final command = StringBuffer()
    ..write(r'SEP=$(printf "\037"); ')
    ..write(r'HEAD_BIN=/usr/bin/head; [ -x "$HEAD_BIN" ] || HEAD_BIN=head; ')
    ..write(
      r'BASE64_BIN=/usr/bin/base64; [ -x "$BASE64_BIN" ] || BASE64_BIN=base64; ',
    )
    ..write(r'TR_BIN=/usr/bin/tr; [ -x "$TR_BIN" ] || TR_BIN=tr; ')
    ..write(r'CAT_BIN=/bin/cat; [ -x "$CAT_BIN" ] || CAT_BIN=cat; ')
    ..write(r'TAIL_BIN=/usr/bin/tail; [ -x "$TAIL_BIN" ] || TAIL_BIN=tail; ');
  if (selectsLines) {
    command.write(r'AWK_BIN=/usr/bin/awk; [ -x "$AWK_BIN" ] || AWK_BIN=awk; ');
  }
  command
    ..write('for path in ')
    ..write(paths.map(shellEscapePosix).join(' '))
    ..write(r'; do [ -f "$path" ] || continue; ')
    ..write(r'printf "%s%s" "$path" "$SEP"; ');

  if (maxBytes != null) {
    command
      ..write(r'$HEAD_BIN -c ')
      ..write('$maxBytes $source$encode');
  } else if (maxLines == null) {
    command
      ..write(r'$CAT_BIN ')
      ..write(source)
      ..write(r' | $HEAD_BIN -c ')
      ..write('$_posixSnapshotWholeFileMaxBytes$encode');
  } else {
    // `head -n` and the awk pass quit at the last line instead of scanning
    // to EOF.
    final window = scanBytes == null
        ? null
        : '${r'$HEAD_BIN -c '}$scanBytes $source';
    if (selectsLines) {
      final pass = select(lineLimit: maxLines, keepFirstLine: true);
      command.write(window == null ? '$pass $source' : '$window | $pass');
    } else {
      command
        ..write(window == null ? '' : '$window | ')
        ..write(r'$HEAD_BIN -n ')
        ..write(window == null ? '$maxLines $source' : '$maxLines');
    }
    command
      ..write(r' | $HEAD_BIN -c ')
      ..write('$segmentMaxBytes$encode');
  }
  if (tailLines != null) {
    command
      ..write(r'printf "%s" "$SEP"; ')
      ..write(
        scanBytes == null
            ? '${r'$TAIL_BIN -n '}$tailLines $source'
            : '${r'$TAIL_BIN -c '}$scanBytes $source'
                  '${r' | $TAIL_BIN -n '}$tailLines',
      )
      ..write(selectsLines ? ' | ${select()}' : '')
      ..write(r' | $TAIL_BIN -c ')
      ..write('$segmentMaxBytes$encode');
  }

  command.write(r'printf "\n"; done');
  return command.toString();
}

/// Splits [paths] into snapshot batches of at most [maxFiles] whose [script]
/// stays within [windowsCommandMaxLength] once wrapped by
/// [buildCompactWindowsPowerShellCommand]. Each batch is measured as built, and
/// a path too long to share a batch gets one of its own.
@visibleForTesting
List<List<String>> windowsSnapshotPathBatches(
  List<String> paths,
  String Function(List<String> batch) script, {
  int maxFiles = _remoteFileSnapshotBatchSize,
}) {
  final batches = <List<String>>[];
  var start = 0;
  while (start < paths.length) {
    var end = math.min(start + maxFiles, paths.length);
    // Compressed, a full batch nearly always fits at the first try.
    while (end - start > 1 &&
        buildCompactWindowsPowerShellCommand(script(paths.sublist(start, end)))
                .length >
            windowsCommandMaxLength) {
      end = start + (end - start) * 3 ~/ 4;
    }
    batches.add(paths.sublist(start, end));
    start = end;
  }
  return batches;
}

/// Builds a PowerShell script that emits `path\x1f base64[\x1f base64]`
/// snapshot lines for [paths], matching [_parseRemoteFileSnapshotOutputSync].
///
/// The content selection mirrors the POSIX reader: [maxBytes] reads the first N
/// bytes, a null [maxLines]/[maxBytes] reads the whole file, otherwise the first
/// [maxLines] lines are read; [tailLines] appends the last N lines as a second
/// field. Line reads stop at [snapshotSegmentMaxBytes]. Paths are echoed
/// verbatim so they match the map keys the callers pass in.
///
/// With a [lineFilter] or [lineCompoundFilters], a line read searches the same
/// lines a whole-line read of one file sends, and sends those that match, the
/// file's first line, and the first with each of
/// [_transcriptFirstRecordMarkers]. A string value longer than
/// [maxStringBytes] is cut inside its quotes, so that a record with a pasted
/// log or an image stays complete and gives the same title.
@visibleForTesting
String windowsFileSnapshotScript(
  List<String> paths, {
  int? maxLines,
  int? maxBytes,
  int? tailLines,
  List<String> lineFilter = const <String>[],
  List<({List<String> require, List<String> exclude})> lineCompoundFilters =
      const <({List<String> require, List<String> exclude})>[],
  int maxStringBytes = _transcriptSnapshotMaxLineBytes,
}) {
  if (lineFilter.isNotEmpty || lineCompoundFilters.isNotEmpty) {
    return _windowsFilteredSnapshotScript(
      paths,
      maxLines: maxLines!,
      tailLines: tailLines,
      lineFilter: lineFilter,
      lineCompoundFilters: lineCompoundFilters,
      maxStringBytes: maxStringBytes,
    );
  }
  final ceiling = snapshotSegmentMaxBytes(
    paths.length,
    withTail: tailLines != null,
  );
  final pathsLiteral = paths.map(powerShellSingleQuote).join(',');
  final body = StringBuffer()
    ..write(r'$SEP=[char]0x1f;')
    ..write('\$__flPaths=@($pathsLiteral);')
    ..write(r'foreach($p in $__flPaths){try{')
    ..write(r'if(-not (Test-Path -LiteralPath $p -PathType Leaf)){continue}');
  if (maxBytes != null) {
    body
      ..write(_windowsOpenSnapshotFile)
      ..write('\$buf=New-Object byte[] $maxBytes;')
      ..write(r'$read=$fs.Read($buf,0,$buf.Length);$fs.Dispose();')
      ..write(r'if($read -lt 0){$read=0};')
      ..write(r'$__flB64=[Convert]::ToBase64String($buf,0,$read);');
  } else if (maxLines == null) {
    body
      ..write(r'$bytes=[System.IO.File]::ReadAllBytes($p);')
      ..write(r'$__flB64=[Convert]::ToBase64String($bytes);');
  } else {
    // The first [maxLines] lines within the ceiling, read as raw bytes.
    body
      ..write(r'$fs=[System.IO.File]::OpenRead($p);')
      ..write('\$buf=New-Object byte[] $ceiling;')
      ..write(r'$read=$fs.Read($buf,0,$buf.Length);$fs.Dispose();')
      ..write(r'if($read -lt 0){$read=0};$end=0;$n=0;')
      ..write('while(\$n -lt $maxLines -and \$end -lt \$read){')
      ..write(r'$i=[Array]::IndexOf($buf,[byte]10,$end,$read-$end);')
      ..write(r'if($i -lt 0){$end=$read;break};$end=$i+1;$n++};')
      ..write(r'$__flB64=[Convert]::ToBase64String($buf,0,$end);');
  }
  body
    ..write(r'[void]$__flOut.Append($p);[void]$__flOut.Append($SEP);')
    ..write(r'[void]$__flOut.Append($__flB64);');
  if (tailLines != null) {
    // The last [tailLines] lines within the ceiling, read from the end.
    body
      ..write(r'$fs=[System.IO.File]::OpenRead($p);')
      ..write('\$take=[int][Math]::Min(\$fs.Length,$ceiling);')
      ..write(r'[void]$fs.Seek(-$take,[System.IO.SeekOrigin]::End);')
      ..write(r'$buf=New-Object byte[] $take;')
      ..write(r'$read=$fs.Read($buf,0,$take);$fs.Dispose();')
      ..write(r'if($read -lt 0){$read=0};$start=0;$n=0;$pos=$read-1;')
      ..write(r'if($pos -ge 0 -and $buf[$pos] -eq 10){$pos--};')
      ..write(r'while($pos -ge 0){')
      ..write(r'$i=[Array]::LastIndexOf($buf,[byte]10,$pos,$pos+1);')
      ..write(
        'if(\$i -lt 0){break};\$n++;if(\$n -ge $tailLines){\$start=\$i+1;break};',
      )
      ..write(r'$pos=$i-1};')
      ..write(r'[void]$__flOut.Append($SEP);')
      ..write(r'[void]$__flOut.Append([Convert]::ToBase64String(')
      ..write(r'$buf,$start,$read-$start));');
  }
  body
    ..write(_windowsSendSnapshotRecord)
    ..write('}catch{}}');
  return powerShellUtf8OutputScript(body.toString());
}

/// Opens `$p` as `$fs`, also while an agent holds the file open to append to
/// it, which `OpenRead` refuses.
const _windowsOpenSnapshotFile =
    r"$fs=[System.IO.File]::Open($p,'Open','Read','ReadWrite,Delete');";

/// Ends a file's record and sends it, so that a batch on a slow disk is not
/// taken for a command whose output stalled.
const _windowsSendSnapshotRecord =
    r'[void]$__flOut.Append([char]10);'
    '$powerShellUtf8OutputEpilogue'
    r'[void]$__flOut.Clear()';

/// The filtered line read of [windowsFileSnapshotScript].
///
/// It works on bytes, one character each in Latin-1, so what it sends is what
/// the file holds.
String _windowsFilteredSnapshotScript(
  List<String> paths, {
  required int maxLines,
  required int? tailLines,
  required List<String> lineFilter,
  required List<({List<String> require, List<String> exclude})>
  lineCompoundFilters,
  required int maxStringBytes,
}) {
  final window = snapshotSegmentMaxBytes(1, withTail: tailLines != null);
  String contains(String text) =>
      '\$l.Contains(${powerShellSingleQuote(text)})';
  final matches = [
    ...lineFilter.map(contains),
    for (final compound in lineCompoundFilters)
      '(${[for (final text in compound.require) contains(text), for (final text in compound.exclude) '!${contains(text)}'].join(' -and ')})',
  ].join(' -or ');
  final body = StringBuffer()
    ..write(r'$SEP=[char]0x1f;$__flSent=0;')
    ..write(r'$__flLatin=[Text.Encoding]::GetEncoding(28591);')
    // Any string value: what to keep of it, up to the end of a character, also
    // of one written as two `\u` escapes, then the rest and its closing quote.
    // It matches every string, short ones and one that a half-written line
    // leaves open too, so that no search starts inside a string: one per
    // escaped quote would take minutes for a long one.
    ..write(r'''$__flString=[regex]'"((?>(?:[^"\\]|\\u.{4}|\\.){0,''')
    ..write('$maxStringBytes')
    ..write(r'''}[\x80-\xBF]*(?:\\u[dD][c-fC-F]..)?))''')
    ..write(r'''(?>(?:[^"\\]+|\\.)*)\\?("|$)';''')
    ..write('foreach(\$p in @(${_windowsPowerShellArrayLiteral(paths)})){')
    ..write(r'$fs=$null;try{')
    ..write(r'if(-not (Test-Path -LiteralPath $p -PathType Leaf)){continue};')
    ..write(_windowsOpenSnapshotFile)
    ..write(r'$__flLine=$p;$__flFirst=[Collections.ArrayList]@(')
    ..write(_windowsPowerShellArrayLiteral(_transcriptFirstRecordMarkers))
    ..write(');')
    ..write(
      'foreach(\$tail in ${tailLines == null ? r'@($false)' : r'@($false,$true)'}){',
    )
    ..write('\$take=[int][Math]::Min(\$fs.Length,$window);')
    ..write(r'if($tail){[void]$fs.Seek(-$take,[IO.SeekOrigin]::End)};')
    ..write(r'$buf=New-Object byte[] $take;$read=$fs.Read($buf,0,$take);')
    ..write(r'$ls=$__flLatin.GetString($buf,0,$read).Split([char]10);')
    // Lines $i up to $end, without a record that the window's edge splits.
    ..write(r'$i=0;$end=$ls.Length;if($ls[$end-1].Length -eq 0){$end--};')
    ..write(
      'if(\$tail){if(\$end -gt ${tailLines ?? 0}){\$i=\$end-${tailLines ?? 0}}',
    )
    ..write('elseif(\$read -ge $window){\$i=1}}')
    ..write('elseif(\$end -gt $maxLines){\$end=$maxLines}')
    ..write('elseif(\$read -ge $window -and \$end -eq \$ls.Length){\$end--};')
    ..write('\$max=if(\$__flSent -lt $_windowsFilteredBatchBytes){$window}')
    ..write('else{$_posixSnapshotSegmentMaxBytes};')
    ..write(r'$size=0;$kept=New-Object Collections.Generic.List[string];')
    ..write(r'for(;$i -lt $end;$i++){$l=$ls[$i];')
    ..write('\$keep=(!\$tail -and \$i -eq 0) -or $matches;')
    ..write(r'for($n=$__flFirst.Count-1;$n -ge 0;$n--){')
    ..write(r'if($l.Contains($__flFirst[$n])){')
    ..write(r'$__flFirst.RemoveAt($n);$keep=$true}};')
    ..write(r'if(!$keep){continue};')
    ..write('if(\$l.Length -gt $maxStringBytes)')
    ..write(r'''{$l=$__flString.Replace($l,'"$1$2')};''')
    ..write(r'if(!$tail -and $size+$l.Length -ge $max){break};')
    ..write(r'$kept.Add($l);$size+=$l.Length+1};')
    // The records at the very end carry the current title.
    ..write(r'while($size -gt $max){$size-=$kept[0].Length+1;')
    ..write(r'$kept.RemoveAt(0)};$__flSent+=$size;$kept.Add("");')
    ..write(r'$__flLine+=$SEP+[Convert]::ToBase64String($__flLatin.GetBytes(')
    ..write(r'[string]::Join([string][char]10,$kept.ToArray())))};')
    ..write(r'[void]$__flOut.Append($__flLine);')
    ..write(_windowsSendSnapshotRecord)
    ..write(r'}catch{}finally{if($fs){$fs.Dispose()}}};');
  return powerShellUtf8OutputScript(body.toString());
}

/// The latest time [DateTime] can hold, in epoch milliseconds.
const _maxEpochMillis = 8640000000000000;

DateTime _dateTimeFromEpochValue(int epoch) =>
    DateTime.fromMillisecondsSinceEpoch(
      epoch > 9999999999 ? epoch : epoch * 1000,
    );

Map<String, dynamic>? _tryDecodeJsonObject(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
  } on FormatException {
    return null;
  }
  return null;
}

String _buildSqlWorkingDirectoryPrefixPredicate(
  String directory, {
  required String columnName,
}) {
  final quotedDirectory = _sqliteQuote(directory);
  final quotedDirectoryPrefix = _sqliteQuote(
    _workingDirectoryPrefix(directory),
  );
  return '($columnName = $quotedDirectory OR '
      'substr($columnName, 1, length($quotedDirectoryPrefix)) = '
      '$quotedDirectoryPrefix)';
}

String _sqliteQuote(String value) => "'${value.replaceAll("'", "''")}'";

Map<String, dynamic>? _readMapField(Map<String, dynamic>? map, String key) {
  final value = map?[key];
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return value.map(
      (innerKey, innerValue) => MapEntry('$innerKey', innerValue),
    );
  }
  return null;
}

List<dynamic>? _readListField(Map<String, dynamic>? map, String key) {
  final value = map?[key];
  return value is List ? value : null;
}

String? _readStringField(Map<String, dynamic>? map, String key) =>
    _stringValue(map?[key]);

String? _stringValue(Object? value) => value is String ? value : null;

/// Converts a `file:` [uri] to a filesystem path without letting the local
/// platform rewrite separators for remote hosts.
///
/// Remote session `folderUri`s are usually POSIX (`file:///Users/...`), so the
/// default `Uri.toFilePath()` is wrong on a Windows client because it would
/// flip the separators to backslashes. Drive-letter URIs (`file:///C:/...`) are
/// treated as Windows paths; everything else is treated as POSIX. Delegating to
/// `Uri.toFilePath(windows:)` keeps the percent-decoding behavior these paths
/// previously relied on (e.g. `%20` -> space). Authority-bearing URIs throw and
/// are handled by the callers.
String _uriToFilePath(Uri uri) {
  final path = uri.path;
  final hasDriveLetter =
      path.length >= 3 &&
      path[0] == '/' &&
      path[2] == ':' &&
      _isAsciiLetter(path.codeUnitAt(1));
  return uri.toFilePath(windows: hasDriveLetter);
}

/// Whether [codeUnit] is an ASCII letter (`A`-`Z` or `a`-`z`).
bool _isAsciiLetter(int codeUnit) =>
    (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
    (codeUnit >= 0x61 && codeUnit <= 0x7A);

DateTime? _parseDateTimeValue(Object? value) {
  if (value is String) return DateTime.tryParse(value);
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
  return null;
}

/// Provides the singleton [AgentSessionDiscoveryService].
final agentSessionDiscoveryServiceProvider =
    Provider<AgentSessionDiscoveryService>(
      (ref) => AgentSessionDiscoveryService(
        terminalBackendService: ref.watch(
          terminalConnectionBackendServiceProvider,
        ),
      ),
    );
