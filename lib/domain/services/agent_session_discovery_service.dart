import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/agent_launch_preset.dart';
import '../models/tmux_state.dart';
import 'acp_ssh_exec_transport.dart';
import 'command_output_marker_reader.dart';
import 'diagnostics_log_service.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'terminal_connection_backend_service.dart';
import 'windows_remote_powershell.dart';

const _genericSessionSummaries = <String>{
  'untitled',
  'unnamed',
  'untitled session',
  'new session',
  'empty session',
  'session',
};

/// Names Cursor Agent shows for a chat it has not titled yet. Only Cursor
/// treats them as untitled: it alone has a fallback label for such a chat.
const _cursorPlaceholderTitles = <String>{'new agent', 'new chat'};

/// The most Cursor prompt labels kept between discoveries.
const _cursorPromptLabelCacheMaxEntries = 512;

/// How long a Cursor chat without a prompt label waits before a picker load
/// reads its prompt history again. The read may have been cut short, and
/// Cursor records a prompt whose send failed without rewriting meta.json.
const _cursorPromptLabelMissTtl = Duration(minutes: 2);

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

const _grokSessionMetadataMaxBytes = 64 * 1024;
const _piLabelCacheMaxEntries = 512;

/// The most transcript metadata records kept between discoveries.
const _transcriptMetadataCacheMaxEntries = 1024;
const _openCodeStorageSessionMetadataMaxBytes = 64 * 1024;
const _piSessionLabelExtractorScript = r'''
const fs = require("fs");
const readline = require("readline");

function normalizedText(value) {
  return typeof value === "string"
    ? value.replace(/\s+/g, " ").trim()
    : "";
}

function messageText(message) {
  if (!message || message.role !== "user") return "";
  if (typeof message.content === "string") {
    return normalizedText(message.content);
  }
  if (!Array.isArray(message.content)) return "";
  return normalizedText(
    message.content
      .filter((part) => part && part.type === "text")
      .map((part) => typeof part.text === "string" ? part.text : "")
      .join(" "),
  );
}

async function emitLabel(path) {
  let firstUserMessage = "";
  let sessionName;
  try {
    // Bounded work per transcript: a name or prompt past this stays unread
    // and the row keeps its fallback label.
    const lines = readline.createInterface({
      input: fs.createReadStream(path, { encoding: "utf8", end: 262143 }),
      crlfDelay: Infinity,
    });
    for await (const line of lines) {
      let entry;
      try {
        entry = JSON.parse(line);
      } catch (_) {
        continue;
      }
      if (entry && entry.type === "session_info") {
        sessionName = normalizedText(entry.name);
      } else if (
        !firstUserMessage &&
        entry &&
        entry.type === "message"
      ) {
        firstUserMessage = messageText(entry.message);
      }
    }
    const label = normalizedText(sessionName) || firstUserMessage;
    if (!label) return;
    const boundedLabel = label.slice(0, 512);
    process.stdout.write(
      path + "\x1f" + Buffer.from(boundedLabel).toString("base64") + "\n",
    );
  } catch (_) {
    // One unreadable session must not hide metadata from the others.
  }
}

(async () => {
  for (const path of process.argv.slice(2)) {
    await emitLabel(path);
  }
})();
''';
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

/// The variables discovery commands read from the login environment: `PATH`
/// for the tools and agent CLIs they start (`sqlite3`, `node`, `opencode`),
/// the store locations they expand themselves, and the XDG base directories
/// those CLIs resolve their own stores from. Nothing else is read from the
/// remote environment, so no credential kept there reaches the app.
const _profileEnvironmentVariables = <String>[
  'PATH',
  'XDG_DATA_HOME',
  'XDG_CONFIG_HOME',
  'XDG_STATE_HOME',
  'XDG_CACHE_HOME',
  'OPENCODE_DB',
  'HERMES_HOME',
  'GROK_HOME',
];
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

/// How much of a Claude transcript's start and end is searched for title
/// records. Claude appends a session's titles again at the end as it grows,
/// so that its own picker finds them in the same window.
const _claudeTranscriptSnapshotLines = 120;
const _claudeTranscriptScanBytes = 64 * 1024;

/// The text that marks a Claude transcript record carrying a title: a
/// rename, an agent name, the last prompt, or a typed user message.
const _claudeTranscriptTitleMarkers = <String>[
  '"customTitle"',
  '"agentName"',
  '"lastPrompt"',
  '"role":"user","content":"',
];

/// Compound filter for SDK/ACP Claude user records whose `content` is a list
/// containing a `text` block at any position (including after an `image` or
/// `document` block), while still excluding `tool_result` records.
const _claudeTranscriptListUserFilters =
    <({List<String> require, List<String> exclude})>[
      (
        require: ['"role":"user","content":[', '"type":"text"'],
        exclude: ['"type":"tool_result"'],
      ),
    ];

const _antigravitySummariesOkMarker = '__flutty_antigravity_summaries_ok__';

/// Where a transcript record is cut on the remote. The fields discovery
/// reads sit at the start of a record; the rest is a prompt or tool payload
/// of which a label needs only the opening.
const _transcriptSnapshotMaxLineBytes = 2048;

/// The text that marks a Codex rollout record discovery reads besides the
/// session header: a turn's context, which repeats the working directory,
/// and a prompt in either of the forms Codex has logged.
const _codexRolloutMetadataMarkers = <String>[
  '"type":"turn_context"',
  '"role":"user"',
  '"type":"user_message"',
];

/// What [parseCodexRolloutMetadata] reads from a rollout head.
typedef _CodexRolloutMetadata = ({
  String? sessionId,
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  bool isSubagent,
  bool parsedAny,
});

/// What discovery knows of a rollout, and whether its prompts were searched
/// or only its header read.
typedef _CodexRolloutRead = ({_CodexRolloutMetadata metadata, bool searched});

/// How much of a rollout's start holds the ids of its session header.
const _codexRolloutHeaderBytes = 4096;

/// How much of a rollout's start is searched for the first prompt. It
/// follows the header, the tool list and the instructions Codex injects,
/// which already come to some 200 KB and grow with the tools configured.
const _codexRolloutSearchLines = 80;
const _codexRolloutSearchBytes = 1024 * 1024;

/// A Claude session as its history index lists it.
typedef _ClaudeHistoryRow = ({
  String sessionId,
  String? workingDirectory,
  DateTime? lastActive,
  String? summary,
});

/// Zone key of the [_ToolDiscoveryRun] a tool's discovery commands report to.
final Object _toolDiscoveryRunZoneKey = Object();

/// What one tool's discovery commands observed beyond their output.
class _ToolDiscoveryRun {
  /// Whether a command's output stalled and was read only in part.
  bool outputTimedOut = false;
}

const _acpResponseTimeout = Duration(seconds: 2);
const _defaultExecOutputTimeout = Duration(seconds: 10);
const _execDoneMarker = '__flutty_agent_discovery_exec_done__';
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

bool _isLikelyToolStateWorkingDirectory(String directory) =>
    directory == '/tmp' ||
    directory.endsWith('/.copilot') ||
    directory.contains('/.copilot/') ||
    directory.endsWith('/.claude') ||
    directory.contains('/.claude/') ||
    directory.endsWith('/.codex') ||
    directory.contains('/.codex/') ||
    directory.endsWith('/.gemini') ||
    directory.contains('/.gemini/') ||
    directory.endsWith('/.local/share/opencode') ||
    directory.contains('/.local/share/opencode/') ||
    directory.endsWith('/.antigravity') ||
    directory.contains('/.antigravity/') ||
    directory.endsWith('/.antigravitycli') ||
    directory.contains('/.antigravitycli/') ||
    directory.endsWith('/.agy') ||
    directory.contains('/.agy/') ||
    directory.endsWith('/.agycli') ||
    directory.contains('/.agycli/') ||
    directory.startsWith('/tmp/') ||
    directory.startsWith('/private/tmp/') ||
    directory.startsWith('/var/folders/');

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

/// Chooses the best tmux AI-session scope, preferring the live terminal cwd and
/// using tmux metadata only as a last resort when no live cwd is available.
String? resolveTmuxAiSessionScopeWorkingDirectory({
  String? liveTerminalWorkingDirectory,
  String? tmuxWorkingDirectory,
  Uri? sessionWorkingDirectory,
}) {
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

/// Parses Copilot CLI workspace metadata from `workspace.yaml`.
({String? summary, String? workingDirectory, DateTime? updatedAt})
parseCopilotWorkspaceYamlMetadata(String raw) {
  final lines = const LineSplitter().convert(raw);
  String? summary;
  String? workingDirectory;
  DateTime? updatedAt;
  String? name;
  String? repository;
  String? branch;

  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];

    if (workingDirectory == null) {
      final cwdMatch = RegExp(r'^cwd:\s*(.+)\s*$').firstMatch(line);
      if (cwdMatch != null) {
        workingDirectory = cwdMatch.group(1)!.trim();
      }
    }

    if (updatedAt == null) {
      final updatedAtMatch = RegExp(r'^updated_at:\s*(.+)\s*$')
          .firstMatch(line);
      if (updatedAtMatch != null) {
        updatedAt = DateTime.tryParse(updatedAtMatch.group(1)!.trim());
      }
    }

    if (name == null) {
      final nameMatch = RegExp(r'^name:\s*(.+)\s*$').firstMatch(line);
      if (nameMatch != null) {
        name = nameMatch.group(1)!.trim();
      }
    }

    if (repository == null) {
      final repositoryMatch = RegExp(r'^repository:\s*(.+)\s*$')
          .firstMatch(line);
      if (repositoryMatch != null) {
        repository = repositoryMatch.group(1)!.trim();
      }
    }

    if (branch == null) {
      final branchMatch = RegExp(r'^branch:\s*(.+)\s*$').firstMatch(line);
      if (branchMatch != null) {
        branch = branchMatch.group(1)!.trim();
      }
    }

    if (summary != null) continue;
    final summaryMatch = RegExp(r'^summary:\s*(.*)$').firstMatch(line);
    if (summaryMatch == null) continue;

    final inlineValue = summaryMatch.group(1)!.trimRight();
    if (inlineValue.isEmpty) continue;
    if (inlineValue == '|' ||
        inlineValue == '|-' ||
        inlineValue == '>' ||
        inlineValue == '>-') {
      final blockLines = <String>[];
      while (index + 1 < lines.length) {
        final nextLine = lines[index + 1];
        if (!nextLine.startsWith('  ')) break;
        index += 1;
        blockLines.add(nextLine.substring(2));
      }
      final blockValue = blockLines.join('\n').trim();
      if (blockValue.isNotEmpty) {
        summary = _summarizeSessionText(blockValue);
      }
      continue;
    }

    final normalizedInlineValue = inlineValue.trim();
    if (normalizedInlineValue.isNotEmpty) {
      summary = _summarizeSessionText(normalizedInlineValue);
    }
  }

  if (summary == null) {
    final nameSummary = name?.trim();
    final repositorySummary = repository?.trim();
    final branchSummary = branch?.trim();
    if (nameSummary != null && nameSummary.isNotEmpty) {
      summary = _summarizeSessionText(nameSummary);
    } else if (repositorySummary != null &&
        repositorySummary.isNotEmpty &&
        branchSummary != null &&
        branchSummary.isNotEmpty) {
      summary = _summarizeSessionText('$repositorySummary ($branchSummary)');
    } else if (repositorySummary != null && repositorySummary.isNotEmpty) {
      summary = _summarizeSessionText(repositorySummary);
    } else if (branchSummary != null && branchSummary.isNotEmpty) {
      summary = _summarizeSessionText(branchSummary);
    }
  }

  return (
    summary: summary,
    workingDirectory: workingDirectory,
    updatedAt: updatedAt,
  );
}

/// Parses Codex rollout metadata from the head of a rollout JSONL file.
@visibleForTesting
({
  String? sessionId,
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  bool isSubagent,
  bool parsedAny,
})
parseCodexRolloutMetadata(String raw) {
  String? sessionId;
  String? summary;
  String? workingDirectory;
  DateTime? updatedAt;
  var isSubagent = false;
  var parsedAny = false;

  for (final line in const LineSplitter().convert(raw)) {
    // A record the snapshot read cut short still names its leading fields.
    final decoded =
        _tryDecodeJsonObject(line) ?? decodeTruncatedJsonObject(line);
    if (decoded == null) continue;
    parsedAny = true;

    final payload = _readMapField(decoded, 'payload');
    sessionId ??=
        _readStringField(payload, 'id') ?? _readStringField(decoded, 'id');
    workingDirectory ??=
        _readStringField(payload, 'cwd') ?? _readStringField(decoded, 'cwd');
    updatedAt ??= _parseDateTimeValue(decoded['timestamp']);

    if (!isSubagent && _isCodexSubagentPayload(payload)) {
      isSubagent = true;
    }

    if (summary != null) continue;
    final prompt = _codexRolloutPrompt(decoded, payload);
    if (prompt != null) summary = _summarizeSessionText(prompt);
  }

  return (
    sessionId: sessionId,
    summary: summary,
    workingDirectory: workingDirectory,
    updatedAt: updatedAt,
    isSubagent: isSubagent,
    parsedAny: parsedAny,
  );
}

bool _isCodexSubagentPayload(Map<String, dynamic>? payload) {
  if (payload == null) return false;
  final parentThreadId = _readStringField(payload, 'parent_thread_id')?.trim();
  if (parentThreadId != null && parentThreadId.isNotEmpty) return true;
  final source = payload['source'];
  if (source is Map && source.containsKey('subagent')) return true;
  if (source is String && source.trimLeft().startsWith('subagent')) {
    return true;
  }
  return false;
}

/// Returns the prompt a Codex rollout record carries, if any.
///
/// Codex before 0.160 logged prompts as `user_message` events. Later versions
/// log only user messages, where AGENTS.md, environment, and skill context
/// precede the prompt.
String? _codexRolloutPrompt(
  Map<String, dynamic> record,
  Map<String, dynamic>? payload,
) {
  final recordType = _readStringField(record, 'type');
  final payloadType = _readStringField(payload, 'type');
  if (recordType == 'event_msg' && payloadType == 'user_message') {
    final message = _readStringField(payload, 'message')?.trim();
    return message == null || message.isEmpty ? null : message;
  }
  if (recordType != 'response_item' ||
      payloadType != 'message' ||
      _readStringField(payload, 'role') != 'user') {
    return null;
  }
  final content = payload?['content'];
  if (content is! List) return null;
  for (final part in content) {
    if (part is! Map || part['type'] != 'input_text') continue;
    final text = part['text'];
    if (text is! String) continue;
    final prompt = text.trim();
    if (prompt.isEmpty ||
        _codexInjectedContextPrefixes.any(prompt.startsWith)) {
      continue;
    }
    return prompt;
  }
  return null;
}

/// Openings of the user-role text Codex adds itself: instructions,
/// environment, plugins, skills, review results, and the wrappers around an
/// attached image. A prompt that merely starts with markup is still the
/// user's.
const _codexInjectedContextPrefixes = [
  '# AGENTS.md instructions',
  '<environment_context>',
  '<user_instructions>',
  '<recommended_plugins>',
  '<skill>',
  '<user_action>',
  '<user_shell_command>',
  '<turn_aborted>',
  '<subagent_notification>',
  '<image ',
  '<image>',
  '</image>',
];

/// Encodes a working directory the way Claude Code names the directory under
/// `~/.claude/projects/` that stores transcripts for that directory.
@visibleForTesting
String? claudeEncodedProjectDirectoryName(String? workingDirectory) {
  final trimmed = _trimWorkingDirectory(workingDirectory);
  if (trimmed == null) return null;
  final withoutTrailingSeparator = trimmed.length > 1
      ? trimmed.replaceFirst(RegExp(r'[/\\]+$'), '')
      : trimmed;
  if (withoutTrailingSeparator.isEmpty) return null;
  return withoutTrailingSeparator.replaceAll(RegExp('[^A-Za-z0-9-]'), '-');
}

/// Parses Claude session metadata from a saved JSONL transcript.
@visibleForTesting
({
  String? customTitle,
  String? agentName,
  String? lastPrompt,
  String? userSummary,
  String? workingDirectory,
  bool isSidechain,
  bool parsedAny,
})
parseClaudeSessionMetadata(String raw) {
  String? customTitle;
  String? agentName;
  String? lastPrompt;
  String? userSummary;
  String? workingDirectory;
  var isSidechain = false;
  var parsedAny = false;

  for (final line in const LineSplitter().convert(raw)) {
    var decoded = _tryDecodeJsonObject(line);
    // A record the snapshot read cut short still names its leading fields.
    final cut = decoded == null;
    decoded ??= decodeTruncatedJsonObject(line);
    if (decoded == null) continue;
    parsedAny = true;

    customTitle = _readStringField(decoded, 'customTitle') ?? customTitle;
    agentName = _readStringField(decoded, 'agentName') ?? agentName;
    lastPrompt = _readStringField(decoded, 'lastPrompt') ?? lastPrompt;
    workingDirectory ??= _readStringField(decoded, 'cwd');
    if (decoded['isSidechain'] == true) isSidechain = true;

    // `isMeta` can follow the message, so a cut record may be one of
    // Claude's own injected messages.
    if (userSummary != null ||
        cut ||
        _readStringField(decoded, 'type') != 'user' ||
        decoded['isMeta'] == true) {
      continue;
    }

    final message = _readMapField(decoded, 'message');
    userSummary = _extractClaudeUserSummary(
      _readClaudeMessageText(message?['content']),
    );
  }

  return (
    customTitle: customTitle,
    agentName: agentName,
    lastPrompt: lastPrompt,
    userSummary: userSummary,
    workingDirectory: workingDirectory,
    isSidechain: isSidechain,
    parsedAny: parsedAny,
  );
}

/// Extracts text from a Claude user message `content` field, which is a plain
/// string in CLI transcripts and a list of content blocks in SDK/ACP ones.
String? _readClaudeMessageText(Object? content) {
  if (content is String) return content;
  if (content is! List) return null;
  final parts = <String>[];
  for (final part in content) {
    if (part is! Map || part['type'] != 'text') continue;
    final text = part['text'];
    if (text is String && text.trim().isNotEmpty) parts.add(text);
  }
  return parts.isEmpty ? null : parts.join('\n');
}

/// Parses Grok Build session metadata from a saved `summary.json`.
///
/// Grok groups sessions by URL-encoded cwd and stores the authoritative id and
/// cwd again under `info`. Generated/manual titles take precedence over the
/// legacy session summary, matching Grok's own resume picker.
@visibleForTesting
({
  String? sessionId,
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  bool isHidden,
  bool parsedAny,
})
parseGrokSessionMetadata(String raw) {
  final decoded = _tryDecodeJsonObject(raw.trim());
  if (decoded == null) {
    return (
      sessionId: null,
      summary: null,
      workingDirectory: null,
      updatedAt: null,
      isHidden: false,
      parsedAny: false,
    );
  }

  final info = _readMapField(decoded, 'info');
  final generatedTitle = _readStringField(decoded, 'generated_title')?.trim();
  final sessionSummary = _readStringField(decoded, 'session_summary')?.trim();
  final sessionKind = _readStringField(decoded, 'session_kind');
  final hidden = decoded['hidden'];
  final summary = generatedTitle != null && generatedTitle.isNotEmpty
      ? generatedTitle
      : sessionSummary != null && sessionSummary.isNotEmpty
      ? sessionSummary
      : null;

  return (
    sessionId: _readStringField(info, 'id'),
    summary: summary,
    workingDirectory: _readStringField(info, 'cwd'),
    updatedAt:
        _parseDateTimeValue(decoded['last_active_at']) ??
        _parseDateTimeValue(decoded['updated_at']),
    isHidden: hidden is bool
        ? hidden
        : (sessionKind?.startsWith('subagent') ?? false),
    parsedAny: true,
  );
}

/// Parses the authoritative first record from a Pi session.
///
/// A valid Pi session file starts with a `type=session` JSON object containing
/// its id, cwd, and creation timestamp. Identifiable labels are extracted by a
/// separate bounded remote pass that never transfers full transcripts.
@visibleForTesting
({String? sessionId, String? workingDirectory, DateTime? createdAt, bool valid})
parsePiSessionHeader(String raw) {
  final firstLine = const LineSplitter().convert(raw.trimLeft()).firstOrNull;
  final decoded = firstLine == null ? null : _tryDecodeJsonObject(firstLine);
  if (decoded == null || _readStringField(decoded, 'type') != 'session') {
    return (
      sessionId: null,
      workingDirectory: null,
      createdAt: null,
      valid: false,
    );
  }
  final sessionId = _readStringField(decoded, 'id')?.trim();
  final workingDirectory = _readStringField(decoded, 'cwd')?.trim();
  return (
    sessionId: sessionId,
    workingDirectory: workingDirectory,
    createdAt: _parseDateTimeValue(decoded['timestamp']),
    valid:
        sessionId != null &&
        sessionId.isNotEmpty &&
        workingDirectory != null &&
        workingDirectory.isNotEmpty,
  );
}

/// Parses compact Pi label records emitted by the remote metadata extractor.
///
/// Each line is `<session-path><US><base64-label>`. Only an explicit Pi
/// `session_info` name or the first user text message is ever emitted; images,
/// tool results, assistant messages, and full transcripts stay remote.
@visibleForTesting
Map<String, String> parsePiSessionLabelOutput(String output) {
  final labels = <String, String>{};
  for (final line in const LineSplitter().convert(output)) {
    final separator = line.indexOf('\x1f');
    if (separator <= 0 || separator == line.length - 1) continue;
    final path = line.substring(0, separator).trim();
    if (path.isEmpty) continue;
    try {
      final label = utf8
          .decode(base64Decode(line.substring(separator + 1).trim()))
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (label.isNotEmpty) labels[path] = _summarizeSessionText(label);
    } on Object {
      // Ignore one malformed record without hiding labels from other sessions.
    }
  }
  return labels;
}

/// Encodes a working directory the way Pi names the bucket it stores that
/// directory's sessions in: the path without its leading separator, with every
/// separator and drive colon replaced by `-`, wrapped in `--`.
@visibleForTesting
String? piEncodedSessionDirectoryName(String? workingDirectory) {
  final trimmed = _trimWorkingDirectory(workingDirectory);
  if (trimmed == null) return null;
  // Pi encodes its resolved cwd, which never carries a trailing separator, so
  // a scope directory that does must shed it or it gains a stray `-`.
  final withoutTrailingSeparator = trimmed.replaceFirst(RegExp(r'[/\\]+$'), '');
  final withoutLeadingSeparator = withoutTrailingSeparator.replaceFirst(
    RegExp(r'^[/\\]'),
    '',
  );
  if (withoutLeadingSeparator.isEmpty) return null;
  final encoded = withoutLeadingSeparator.replaceAll(RegExp(r'[/\\:]'), '-');
  return '--$encoded--';
}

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

/// Reads only Muse's session metadata and first user intent from a bounded head.
@visibleForTesting
ToolSessionInfo? parseMuseSessionMetadata(String raw, {DateTime? modifiedAt}) {
  String? id;
  String? cwd;
  String? summary;
  for (final line in raw.split('\n')) {
    final row = _tryDecodeJsonObject(line);
    if (row == null) continue;
    final payload = row['payload'];
    if (payload is! Map) continue;
    if (row['payload_type'] == 'runtime.session.metadata') {
      final stream = row['stream'];
      final record = payload['record'];
      if (stream is Map &&
          stream['id'] is String &&
          record is Map &&
          record['workspace_root'] is String) {
        id = stream['id'] as String;
        cwd = record['workspace_root'] as String;
      }
    } else if (summary == null &&
        row['payload_type'] == 'runtime.user_intent.accepted') {
      final blocks = payload['refill_blocks'];
      if (blocks is List) {
        summary = blocks
            .whereType<Map>()
            .map((b) => b['text'])
            .whereType<String>()
            .join(' ')
            .trim();
      }
    }
  }
  if (id == null || cwd == null) return null;
  final sessions = parseMuseSessionIndex(
    jsonEncode([
      {
        'session_id': id,
        'workspace_root': cwd,
        'title': summary?.substring(
          0,
          summary.length > 200 ? 200 : summary.length,
        ),
        'updated_at_us': modifiedAt?.microsecondsSinceEpoch,
      },
    ]),
  );
  return sessions.firstOrNull;
}

/// Parses Muse's JSON index rows without treating titles as delimiters.
@visibleForTesting
List<ToolSessionInfo> parseMuseSessionIndex(String output) {
  if (output.trim().isEmpty) return const [];
  final decoded = jsonDecode(output);
  if (decoded is! List) return const [];
  final sessions = <ToolSessionInfo>[];
  for (final row in decoded) {
    if (row is! Map) continue;
    final id = row['session_id'];
    final cwd = row['workspace_root'];
    if (id is! String ||
        !RegExp(r'^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$')
            .hasMatch(id) ||
        cwd is! String ||
        cwd.trim().isEmpty) {
      continue;
    }
    final title = row['title'];
    final micros = row['updated_at_us'];
    DateTime? updated;
    if (micros is num && micros > 0 && micros <= 8640000000000000000) {
      updated = DateTime.fromMicrosecondsSinceEpoch(
        micros.toInt(),
        isUtc: true,
      );
    }
    sessions.add(
      ToolSessionInfo(
        toolName: 'Muse Code',
        sessionId: id,
        workingDirectory: cwd,
        summary: title is String && title.trim().isNotEmpty
            ? title.trim()
            : null,
        lastActive: updated,
      ),
    );
  }
  return sessions;
}

/// Parses Cursor Agent session metadata from a chat `meta.json` file.
@visibleForTesting
({
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  bool hasConversation,
  bool isSubagent,
  bool parsedAny,
})
parseCursorSessionMetadata(String raw) {
  final decoded = _tryDecodeJsonObject(raw.trim());
  if (decoded == null) {
    return (
      summary: null,
      workingDirectory: null,
      updatedAt: null,
      hasConversation: true,
      isSubagent: false,
      parsedAny: false,
    );
  }

  final summary = _readStringField(decoded, 'title');
  final workingDirectory = _readStringField(decoded, 'cwd');
  final updatedAt =
      _parseDateTimeValue(decoded['updatedAtMs']) ??
      _parseDateTimeValue(decoded['createdAtMs']);
  final hasConversationValue = decoded['hasConversation'];
  final hasConversation = hasConversationValue is! bool || hasConversationValue;
  final parsedAny =
      summary != null || workingDirectory != null || updatedAt != null;

  return (
    summary: summary,
    workingDirectory: workingDirectory,
    updatedAt: updatedAt,
    hasConversation: hasConversation,
    isSubagent: decoded['isSubagent'] == true,
    parsedAny: parsedAny,
  );
}

/// Reads the oldest prompt from the end of a Cursor Agent chat's
/// `prompt_history.json`.
///
/// Cursor keeps that file as a JSON array of the chat's prompts, newest first
/// and one per line, so its last lines hold the oldest ones. A prompt sent
/// again moves to the front, so the oldest listed prompt is the oldest one
/// never repeated. Slash commands, and summaries [isUsable] rejects, are
/// skipped in favor of the next prompt. A tail that does not end the array
/// was cut short and yields nothing.
@visibleForTesting
String? parseCursorPromptHistoryTail(
  String raw, {
  bool Function(String summary)? isUsable,
}) {
  final trimmed = raw.trim();
  if (!trimmed.endsWith(']')) return null;
  // A short or single-line file arrives whole; a longer one is cut mid-array
  // and read line by line.
  Object? whole;
  try {
    whole = jsonDecode(trimmed);
  } on FormatException {
    whole = null;
  }
  final oldestFirst = whole is List
      ? whole.reversed
      : trimmed.split('\n').reversed.map((line) {
          final entry = line.trim();
          if (!entry.startsWith('"')) return null;
          try {
            return jsonDecode(
              entry.endsWith(',')
                  ? entry.substring(0, entry.length - 1)
                  : entry,
            );
          } on FormatException {
            return null;
          }
        });
  for (final prompt in oldestFirst.whereType<String>()) {
    final trimmedPrompt = prompt.trim();
    // `/model gpt-5` is a command; `/Users/me/app.ts fails` is a request.
    if (trimmedPrompt.isEmpty ||
        RegExp(r'^/[A-Za-z][\w:-]*(\s|$)').hasMatch(trimmedPrompt)) {
      continue;
    }
    final summary = _summarizeSessionText(trimmedPrompt);
    if (isUsable == null || isUsable(summary)) return summary;
  }
  return null;
}

/// Parses Antigravity session metadata from a saved session JSON file.
@visibleForTesting
({
  String? sessionId,
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  bool parsedAny,
})
parseAntigravitySessionMetadata(String raw) {
  final decoded = _tryDecodeJsonObject(raw);
  final field = _jsonFieldReader(decoded, raw);
  String? text(String key) => _stringValue(field(key));

  final sessionId = text('id') ?? text('sessionId');
  final summary = text('display') ?? text('summary') ?? text('name');
  var workingDirectory =
      text('workingDirectory') ??
      text('cwd') ??
      _antigravityGitFolderDirectory(decoded, raw);
  if (workingDirectory == null && summary != null && summary.startsWith('/')) {
    workingDirectory = summary;
  }
  final updatedAt =
      _parseDateTimeValue(field('updatedAt')) ??
      _parseDateTimeValue(field('lastActive'));

  return (
    sessionId: sessionId,
    summary: summary,
    workingDirectory: workingDirectory,
    updatedAt: updatedAt,
    parsedAny:
        sessionId != null ||
        summary != null ||
        workingDirectory != null ||
        updatedAt != null,
  );
}

/// The first `file:` git folder of an Antigravity session as a path: the
/// `projectResources.resources[].gitFolder.folderUri` walk for decoded JSON,
/// or a flat `folderUri` lookup when [raw] is a truncated prefix.
String? _antigravityGitFolderDirectory(
  Map<String, dynamic>? decoded,
  String raw,
) {
  final folderUris = decoded == null
      ? [?_readJsonStringFromRaw(raw, 'folderUri')]
      : (_readListField(
                  _readMapField(decoded, 'projectResources'),
                  'resources',
                ) ??
                const [])
            .whereType<Map>()
            .map(
              (resource) => _readStringField(
                _readMapField(
                  resource.map((k, v) => MapEntry('$k', v)),
                  'gitFolder',
                ),
                'folderUri',
              ),
            )
            .whereType<String>();
  for (final folderUri in folderUris) {
    try {
      final uri = Uri.tryParse(folderUri);
      if (uri != null && uri.isScheme('file')) return _uriToFilePath(uri);
    } on Object {
      // Ignore uri parsing errors
    }
  }
  return null;
}

/// Parses `sqlite3`-separated rows from Antigravity's
/// `conversation_summaries.db` into session metadata.
///
/// Columns are `conversation_id`, `title`, `preview`, `workspace_uris` (a JSON
/// array of `file://` URIs), and `last_modified_time` (ISO/UTC datetime),
/// delimited by ASCII Unit Separator.
@visibleForTesting
List<ToolSessionInfo> parseAntigravitySummaryRows(
  String output, {
  String? activeWorkingDirectory,
  Iterable<String> relatedWorkingDirectories = const <String>[],
}) {
  final sessions = <ToolSessionInfo>[];
  for (final line in output.trim().split('\n')) {
    if (line.trim().isEmpty) continue;
    final parts = line.split('\x1f');
    if (parts.length != 5) continue;

    final id = parts[0].trim();
    if (id.isEmpty || id.contains(RegExp(r'\s'))) continue;

    final rawTitle = parts[1].trim();
    final rawPreview = parts[2].trim();
    final workingDirectory = _resolveAntigravityWorkspaceUris(
      parts[3].trim(),
      activeWorkingDirectory: activeWorkingDirectory,
      relatedWorkingDirectories: relatedWorkingDirectories,
    );
    final lastActive = _parseDateTimeValue(parts[4].trim());

    final usablePreview =
        rawPreview.isEmpty ||
            rawPreview.startsWith('/') ||
            rawPreview == '<USER_REQUEST>'
        ? null
        : rawPreview;
    final summaryText = rawTitle.isNotEmpty ? rawTitle : usablePreview;

    sessions.add(
      ToolSessionInfo(
        toolName: 'Antigravity',
        sessionId: id,
        workingDirectory: workingDirectory,
        lastActive: lastActive,
        summary: summaryText == null
            ? null
            : _summarizeSessionText(summaryText),
      ),
    );
  }
  return sessions;
}

String? _resolveAntigravityWorkspaceUris(
  String rawWorkspaceUris, {
  String? activeWorkingDirectory,
  Iterable<String> relatedWorkingDirectories = const <String>[],
}) {
  if (rawWorkspaceUris.isEmpty) return null;
  final candidates = <String>[];
  void addUriOrPath(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return;
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.isScheme('file')) {
      try {
        final path = _uriToFilePath(uri).trim();
        if (path.isNotEmpty) candidates.add(path);
      } on Object {
        // Ignore malformed file URIs.
      }
      return;
    }
    if (trimmed.startsWith('/') || _looksLikeWindowsPath(trimmed)) {
      candidates.add(trimmed);
    }
  }

  if (rawWorkspaceUris.startsWith('[')) {
    try {
      final decoded = jsonDecode(rawWorkspaceUris);
      if (decoded is List) {
        for (final entry in decoded.whereType<String>()) {
          addUriOrPath(entry);
        }
      }
    } on FormatException {
      // Fall through.
    }
  } else {
    addUriOrPath(rawWorkspaceUris);
  }

  if (candidates.isEmpty) return null;
  if (activeWorkingDirectory != null && activeWorkingDirectory.isNotEmpty) {
    for (final candidate in candidates) {
      if (matchesDiscoveredSessionWorkingDirectory(
        activeWorkingDirectory,
        candidate,
        relatedWorkingDirectories: relatedWorkingDirectories,
      )) {
        return candidate;
      }
    }
  }
  return candidates.first;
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

/// Parses OpenCode's JSON storage session metadata from
/// `storage/session/<project>/<session>.json`.
@visibleForTesting
({
  String? sessionId,
  String? summary,
  String? workingDirectory,
  DateTime? updatedAt,
  String? parentId,
  bool isArchived,
  bool parsedAny,
})
parseOpenCodeStorageSessionMetadata(String raw) {
  final decoded = _tryDecodeJsonObject(raw);
  final field = _jsonFieldReader(decoded, raw);
  String? text(String key) => _stringValue(field(key));
  // `time.updated` / `time.archived` nest under `time`; the raw lookup for a
  // truncated prefix finds the key wherever it sits.
  final time = _readMapField(decoded, 'time');
  final timeField = decoded == null ? field : (String key) => time?[key];

  final sessionId = text('id') ?? text('sessionId') ?? text('sessionID');
  final summary = text('title') ?? text('summary') ?? text('name');
  final workingDirectory = text('directory') ?? text('cwd');
  final parentId = text('parentID') ?? text('parent_id');
  final updatedAt =
      _parseDateTimeValue(timeField('updated')) ??
      _parseDateTimeValue(field('updatedAt')) ??
      _parseDateTimeValue(field('updated')) ??
      _parseDateTimeValue(field('time_updated'));
  final isArchived =
      timeField('archived') != null || field('time_archived') != null;

  return (
    sessionId: sessionId,
    summary: summary,
    workingDirectory: workingDirectory,
    updatedAt: updatedAt,
    parentId: parentId,
    isArchived: isArchived,
    parsedAny:
        sessionId != null ||
        summary != null ||
        workingDirectory != null ||
        parentId != null ||
        updatedAt != null ||
        isArchived,
  );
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
@visibleForTesting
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
@visibleForTesting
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

  static const _antigravityFirstPromptCacheLimit = 256;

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

  /// Pi labels by remote identity and path, valid while the transcript keeps
  /// its mtime and size. A null label records a bounded miss.
  final Map<
    (_AgentSessionDiscoveryScopeKey, String),
    ({DateTime modifiedAt, int size, String? label})
  >
  _piLabelCache = {};

  /// Cursor first-prompt labels by remote identity and meta.json path, valid
  /// while meta.json keeps its mtime. A null label records a chat without one
  /// for [_cursorPromptLabelMissTtl].
  final Map<
    (_AgentSessionDiscoveryScopeKey, String),
    ({DateTime modifiedAt, String? label, DateTime cachedAt})
  >
  _cursorPromptLabelCache = {};
  final Map<(_AgentSessionDiscoveryScopeKey, String), String>
  _antigravityFirstPromptCache = {};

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
    _piLabelCache.removeWhere((key, _) => matches(key.$1));
    _transcriptMetadataCache.removeWhere((key, _) => matches(key.$1));
    _cursorPromptLabelCache.removeWhere((key, _) => matches(key.$1));
    _antigravityFirstPromptCache.removeWhere((key, _) => matches(key.$1));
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
  Stream<DiscoveredSessionsResult> discoverSessionsStream(
    SshSession session, {
    String? workingDirectory,
    int maxPerTool = 12,
    String? toolName,
  }) async* {
    _pruneExpiredCacheEntries();
    final key = _AgentSessionDiscoveryKey.fromSession(
      session,
      workingDirectory: workingDirectory,
      maxPerTool: maxPerTool,
      toolName: toolName,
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
        );
  }

  Stream<DiscoveredSessionsResult> _startSharedDiscovery(
    _AgentSessionDiscoveryKey key,
    SshSession session, {
    required String? workingDirectory,
    required int maxPerTool,
    required String? toolName,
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
  }) {
    final handlers =
        <
          AgentLaunchTool,
          Future<_ToolDiscoveryResult> Function(
            SshSession,
            String?,
            List<String>,
            int, {
            bool previewOnly,
          })
        >{
          AgentLaunchTool.openCode:
              (session, cwd, related, max, {bool previewOnly = false}) =>
                  _discoverOpenCodeSessions(
                    session,
                    cwd,
                    related,
                    max,
                    previewOnly: previewOnly,
                    useAcp: toolName != null,
                  ),
          AgentLaunchTool.codex: _discoverCodexSessions,
          AgentLaunchTool.copilotCli:
              (session, cwd, related, max, {bool previewOnly = false}) =>
                  _discoverCopilotSessions(
                    session,
                    cwd,
                    related,
                    max,
                    previewOnly: previewOnly,
                    useAcp: toolName != null,
                  ),
          AgentLaunchTool.claudeCode: _discoverClaudeSessions,
          AgentLaunchTool.antigravity: _discoverAntigravitySessions,
          AgentLaunchTool.cursorAgent: _discoverCursorSessions,
          AgentLaunchTool.pi: _discoverPiSessions,
          AgentLaunchTool.hermes: _discoverHermesSessions,
          AgentLaunchTool.grokBuild: _discoverGrokSessions,
          AgentLaunchTool.museCode: _discoverMuseSessions,
        };
    final tools = toolName == null
        ? handlers.keys.toList()
        : [_agentLaunchToolForSessionToolName(toolName)];
    return [
      for (final tool in tools)
        if (handlers[tool] case final handler?)
          _reportingToolDiscovery(
            () => handler(
              session,
              workingDirectory,
              relatedWorkingDirectories,
              previewOnly ? 1 : maxPerTool,
              previewOnly: toolName == null && previewOnly,
            ),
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
  ) {
    final run = _ToolDiscoveryRun();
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
  }) {
    final tool = _agentLaunchToolForSessionToolName(info.toolName);
    final resume = tool == null
        ? info.toolName.toLowerCase()
        : buildAgentResumeCommand(
            tool,
            info.sessionId,
            startInYoloMode: startInYoloMode,
          );

    final dir = info.workingDirectory;
    if (dir != null && dir.isNotEmpty && !_looksLikeWindowsPath(dir)) {
      return 'cd ${shellEscapePosix(dir)} && $resume';
    }
    return resume;
  }

  // ── Claude Code ────────────────────────────────────────────────────────
  // Sessions: ~/.claude/projects/<path-hash>/*.jsonl
  // Index:    ~/.claude/history.jsonl

  Future<_ToolDiscoveryResult> _discoverClaudeSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      // Read more lines than needed to account for duplicate sessionIds
      // (e.g. multiple history entries for the same active session).
      final tailCount = previewOnly
          ? _calculateDiscoveryScanLimit(
              max,
              multiplier: 10,
              minimum: 24,
              maximum: 80,
            )
          : _calculateDiscoveryScanLimit(
              max,
              multiplier: 20,
              minimum: 120,
              maximum: 400,
            );
      final output = session.remoteIsWindows
          ? await _execWindowsPowerShell(
              session,
              windowsTailFileScript(
                relativePath: '.claude/history.jsonl',
                lines: tailCount,
              ),
            )
          : await _exec(
              session,
              'tail -n $tailCount ~/.claude/history.jsonl 2>/dev/null',
              sourceProfile: false,
            );

      final historyEntries = <Map<String, dynamic>>[];
      final seenIds = <String>{};
      if (output.trim().isNotEmpty) {
        for (final line in output.trim().split('\n').reversed) {
          if (line.trim().isEmpty) continue;
          try {
            final decoded = jsonDecode(line);
            if (decoded is! Map<String, dynamic>) continue;
            final sessionId = decoded['sessionId'] as String? ?? '';
            if (sessionId.isEmpty || seenIds.contains(sessionId)) continue;
            seenIds.add(sessionId);
            historyEntries.add(decoded);
          } on Object {
            // Ignore malformed lines.
          }
        }
      }

      final scopedHistoryEntries =
          workingDirectory != null && workingDirectory.isNotEmpty
          ? historyEntries
                .where(
                  (entry) => matchesDiscoveredSessionWorkingDirectory(
                    workingDirectory,
                    readClaudeHistoryWorkingDirectory(entry),
                    relatedWorkingDirectories: relatedWorkingDirectories,
                  ),
                )
                .toList(growable: false)
          : historyEntries;
      final relevantHistoryEntries = scopedHistoryEntries.isNotEmpty
          ? scopedHistoryEntries
          : historyEntries;

      // The history index names every CLI session, with its latest prompt as a
      // label. Those rows are published first; transcript enrichment then loads
      // Claude's displayed titles and merges recent project transcripts (such
      // as SDK/ACP sessions) that are not written to history.jsonl.
      var hadError = false;
      final rows = <_ClaudeHistoryRow>[];
      for (final decoded in relevantHistoryEntries) {
        try {
          final sessionId = _readStringField(decoded, 'sessionId') ?? '';
          if (sessionId.isEmpty) continue;

          // timestamp may be int (epoch ms) or String (ISO 8601).
          DateTime? lastActive;
          final rawTs = decoded['timestamp'];
          if (rawTs is int) {
            lastActive = DateTime.fromMillisecondsSinceEpoch(rawTs);
          } else if (rawTs is String) {
            lastActive = DateTime.tryParse(rawTs);
          }

          final display = _readStringField(decoded, 'display');
          rows.add((
            sessionId: sessionId,
            workingDirectory: readClaudeHistoryWorkingDirectory(decoded),
            lastActive: lastActive,
            summary:
                _readStringField(decoded, 'title') ??
                _readStringField(decoded, 'query') ??
                (display != null && !display.startsWith('/') ? display : null),
          ));
        } on Object {
          hadError = true;
          continue;
        }
      }

      final rowById = <String, _ClaudeHistoryRow>{
        for (final row in rows) row.sessionId: row,
      };
      final scopedDirectories = <String>[
        if (workingDirectory != null && workingDirectory.isNotEmpty)
          workingDirectory,
        ...relatedWorkingDirectories,
      ];
      final bucketToDirectory = <String, String>{
        for (final dir in scopedDirectories)
          ?claudeEncodedProjectDirectoryName(dir): dir,
      };
      String? fallbackDirectoryForPath(String path) {
        final segments = path.replaceAll(r'\', '/').split('/');
        if (segments.length < 2) return null;
        return bucketToDirectory[segments[segments.length - 2]];
      }

      DateTime? newerTimestamp(DateTime? a, DateTime? b) {
        if (a == null) return b;
        if (b == null) return a;
        return b.isAfter(a) ? b : a;
      }

      _ToolDiscoveryResult listed(
        Map<
          String,
          ({
            String? title,
            String? workingDirectory,
            DateTime? modifiedAt,
            bool isSidechain,
            String path,
          })
        >
        transcripts, {
        required bool hadError,
        Future<_ToolDiscoveryResult>? enrichment,
      }) {
        final combined = <ToolSessionInfo>[];
        final emitted = <String>{};
        for (final row in rows) {
          final transcript = transcripts[row.sessionId];
          if (transcript?.isSidechain ?? false) continue;
          emitted.add(row.sessionId);
          combined.add(
            ToolSessionInfo(
              toolName: 'Claude Code',
              sessionId: row.sessionId,
              workingDirectory:
                  row.workingDirectory ??
                  transcript?.workingDirectory ??
                  (transcript == null
                      ? null
                      : fallbackDirectoryForPath(transcript.path)),
              lastActive: newerTimestamp(
                row.lastActive,
                transcript?.modifiedAt,
              ),
              summary: transcript?.title ?? row.summary,
            ),
          );
        }
        for (final MapEntry(key: sessionId, value: transcript)
            in transcripts.entries) {
          if (transcript.isSidechain || !emitted.add(sessionId)) continue;
          combined.add(
            ToolSessionInfo(
              toolName: 'Claude Code',
              sessionId: sessionId,
              workingDirectory:
                  transcript.workingDirectory ??
                  fallbackDirectoryForPath(transcript.path),
              lastActive: transcript.modifiedAt,
              summary: transcript.title,
            ),
          );
        }
        final ordered = enrichment == null
            ? _scopeSessions(
                combined,
                workingDirectory,
                relatedWorkingDirectories,
                max,
              )
            : _scopeSessions(
                combined,
                workingDirectory,
                relatedWorkingDirectories,
                max,
                normalize: false,
              );
        return _ToolDiscoveryResult.success(
          AgentLaunchTool.claudeCode,
          ordered,
          hadError: hadError,
          enrichment: enrichment,
        );
      }

      final indexHadError = hadError;
      if (rows.isEmpty) {
        final transcripts = await _readClaudeTranscriptTitles(
          session,
          const <String>[],
          workingDirectory: workingDirectory,
          relatedWorkingDirectories: relatedWorkingDirectories,
          projectScanLimit: _sessionMetadataReadLimit(
            max,
            previewOnly: previewOnly,
          ),
        );
        return listed(
          transcripts.titles,
          hadError: indexHadError || transcripts.hadError,
        );
      }

      final indexed = listed(const {}, hadError: indexHadError);
      // Include enough history rows to fill [max] usable sessions even when
      // leading history rows are slash commands without a summary, plus rows
      // without a timestamp whose transcript mtime may rank them higher.
      final sortedRows = [...rows]
        ..sort((a, b) {
          final aTime = a.lastActive;
          final bTime = b.lastActive;
          if (aTime != null && bTime != null) return bTime.compareTo(aTime);
          if (aTime != null) return -1;
          if (bTime != null) return 1;
          return 0;
        });
      final titledSessionIds = <String>{};
      var usableCount = 0;
      for (final row in sortedRows) {
        titledSessionIds.add(row.sessionId);
        if (row.summary != null && row.summary!.trim().isNotEmpty) {
          usableCount++;
          if (usableCount >= max) break;
        }
        if (titledSessionIds.length >= max + 6) break;
      }
      titledSessionIds.addAll(
        rows
            .where((row) => row.lastActive == null)
            .take(max)
            .map((row) => row.sessionId),
      );
      if (titledSessionIds.isEmpty) {
        titledSessionIds.addAll(indexed.sessions.map((info) => info.sessionId));
      }
      final projectScanLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      return listed(
        const {},
        hadError: indexHadError,
        enrichment:
            _readClaudeTranscriptTitles(
              session,
              titledSessionIds,
              workingDirectory: workingDirectory,
              relatedWorkingDirectories: relatedWorkingDirectories,
              projectScanLimit: projectScanLimit,
              knownHistoryIds: rowById.keys.toSet(),
            ).then(
              (transcripts) => listed(
                transcripts.titles,
                hadError: indexHadError || transcripts.hadError,
              ),
            ),
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.claudeCode);
    }
  }

  /// Reads the title, cwd, sidechain flag, and mtime of each listed Claude
  /// transcript, and merges recent project transcripts missing from
  /// `history.jsonl` (such as native ACP / SDK sessions).
  ///
  /// Only the records that carry a title leave the remote: the renames and
  /// the last prompt Claude appends at the end, and the typed prompts at the
  /// start. Tool output and attachments stay behind, and a long prompt is cut.
  Future<
    ({
      Map<
        String,
        ({
          String? title,
          String? workingDirectory,
          DateTime? modifiedAt,
          bool isSidechain,
          String path,
        })
      >
      titles,
      bool hadError,
    })
  >
  _readClaudeTranscriptTitles(
    SshSession session,
    Iterable<String> sessionIds, {
    String? workingDirectory,
    List<String> relatedWorkingDirectories = const <String>[],
    int projectScanLimit = 0,
    Set<String> knownHistoryIds = const <String>{},
  }) async {
    final titles =
        <
          String,
          ({
            String? title,
            String? workingDirectory,
            DateTime? modifiedAt,
            bool isSidechain,
            String path,
          })
        >{};
    var hadError = false;
    try {
      final results = await Future.wait<Map<String, _ListedFile>>([
        _findClaudeSessionFiles(session, sessionIds),
        if (projectScanLimit > 0)
          _listRecentClaudeProjectFiles(
            session,
            workingDirectory,
            relatedWorkingDirectories,
            scanLimit: projectScanLimit,
          ),
      ]);
      final sessionFilesById = <String, _ListedFile>{...results.first};
      if (results.length > 1) {
        var addedExtra = 0;
        for (final MapEntry(key: sessionId, value: file)
            in results[1].entries) {
          if (sessionFilesById.containsKey(sessionId)) continue;
          if (knownHistoryIds.contains(sessionId)) {
            sessionFilesById[sessionId] = file;
            continue;
          }
          if (addedExtra >= projectScanLimit) continue;
          sessionFilesById[sessionId] = file;
          addedExtra++;
        }
      }
      final identity = _AgentSessionDiscoveryScopeKey.fromSession(
        session,
        workingDirectory: null,
      );
      final unread = <String, _ListedFile>{};
      for (final MapEntry(key: sessionId, value: file)
          in sessionFilesById.entries) {
        final cached =
            _cachedTranscriptMetadata<
              ({String? title, String? workingDirectory, bool isSidechain})
            >(identity, file);
        if (cached == null) {
          unread[sessionId] = file;
        } else {
          titles[sessionId] = (
            title: cached.metadata.title,
            workingDirectory: cached.metadata.workingDirectory,
            modifiedAt: file.modifiedAt,
            isSidechain: cached.metadata.isSidechain,
            path: file.path,
          );
        }
      }
      final snapshots = await _readRemoteFileSnapshots(
        session,
        unread.values.map((file) => file.path),
        maxLines: _claudeTranscriptSnapshotLines,
        tailLines: _claudeTranscriptSnapshotLines,
        scanBytes: _claudeTranscriptScanBytes,
        lineFilter: _claudeTranscriptTitleMarkers,
        lineCompoundFilters: _claudeTranscriptListUserFilters,
        maxLineBytes: _transcriptSnapshotMaxLineBytes,
        stripInlineDataFields: true,
      );
      for (final MapEntry(key: sessionId, value: file) in unread.entries) {
        final snapshot = snapshots[file.path];
        final head = snapshot?.content ?? '';
        final tail = snapshot?.tailContent;
        final combinedContent = tail == null || tail == head
            ? head
            : '$head\n$tail';
        final metadata = parseClaudeSessionMetadata(combinedContent);
        if (combinedContent.trim().isNotEmpty && !metadata.parsedAny) {
          hadError = true;
        }
        final title = _firstNonEmpty([
          metadata.customTitle,
          metadata.agentName,
          metadata.lastPrompt,
          metadata.userSummary,
        ]);
        titles[sessionId] = (
          title: title,
          workingDirectory: metadata.workingDirectory,
          modifiedAt: file.modifiedAt,
          isSidechain: metadata.isSidechain,
          path: file.path,
        );
        // A transcript that could not be read is read again next time.
        if (snapshot != null) {
          _cacheTranscriptMetadata(identity, file, (
            title: title,
            workingDirectory: metadata.workingDirectory,
            isSidechain: metadata.isSidechain,
          ));
        }
      }
    } on Object {
      // The rows keep the labels from the history index.
      hadError = true;
    }
    return (titles: titles, hadError: hadError);
  }

  // ── Codex CLI ──────────────────────────────────────────────────────────
  // Sessions: ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl

  Future<_ToolDiscoveryResult> _discoverCodexSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(max, previewOnly: previewOnly);
      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      final output = session.remoteIsWindows
          ? await _execWindowsPowerShell(
              session,
              windowsListNewestFilesScript(
                relativeRoot: '.codex/sessions',
                includeGlobs: const ['rollout-*.jsonl'],
                limit: scanLimit,
              ),
            )
          : await _exec(
              session,
              posixListNewestFilesCommand(
                'find ~/.codex/sessions -name "rollout-*.jsonl" -type f',
                scanLimit,
                withSize: true,
              ),
              sourceProfile: false,
            );
      if (output.trim().isEmpty) {
        return _ToolDiscoveryResult.success(AgentLaunchTool.codex, []);
      }

      final rollouts = _parseListedFiles(output)
          .take(metadataReadLimit)
          .toList(growable: false);
      // The thread names and the rollout headers are independent reads.
      final sessionIndexRead = _readCodexSessionIndex(
        session,
        metadataReadLimit,
      );
      final identity = _AgentSessionDiscoveryScopeKey.fromSession(
        session,
        workingDirectory: null,
      );
      final rolloutMetadata = <String, _CodexRolloutRead>{
        for (final file in rollouts)
          if (_cachedTranscriptMetadata<_CodexRolloutRead>(identity, file)
              case (:final metadata)?)
            file.path: metadata,
      };
      var hadError = false;

      // Parses what a read returned for [files] and remembers it. [searched]
      // says the read covered the prompts, not only the header.
      void record(
        Iterable<_ListedFile> files,
        Map<String, _RemoteFileSnapshot> snapshots, {
        required bool searched,
      }) {
        for (final file in files) {
          final snapshot = snapshots[file.path];
          if (snapshot == null) {
            hadError = true;
            continue;
          }
          try {
            final read = parseCodexRolloutMetadata(snapshot.content);
            if (snapshot.content.trim().isNotEmpty && !read.parsedAny) {
              hadError = true;
              continue;
            }
            final header = rolloutMetadata[file.path]?.metadata;
            final metadata = (
              sessionId: header?.sessionId ?? read.sessionId,
              summary: header?.summary ?? read.summary,
              workingDirectory:
                  header?.workingDirectory ?? read.workingDirectory,
              updatedAt: header?.updatedAt ?? read.updatedAt,
              isSubagent: (header?.isSubagent ?? false) || read.isSubagent,
              parsedAny: true,
            );
            final value = (
              metadata: metadata,
              searched:
                  searched || metadata.summary != null || metadata.isSubagent,
            );
            rolloutMetadata[file.path] = value;
            _cacheTranscriptMetadata(identity, file, value);
          } on Object {
            hadError = true;
          }
        }
      }

      // A rollout opens with its session header, whose ids come before the
      // base prompt it also carries, so the first few KB identify a session.
      final unread = rollouts
          .where((file) => !rolloutMetadata.containsKey(file.path))
          .toList(growable: false);
      record(
        unread,
        await _readRemoteFileSnapshots(
          session,
          unread.map((file) => file.path),
          maxBytes: _codexRolloutHeaderBytes,
        ),
        searched: false,
      );
      final sessionIndex = await sessionIndexRead;
      hadError = hadError || sessionIndex.hadError;

      // The prompts, and the working directory each turn repeats, lie past
      // the header among instructions, tool output and reasoning that stay
      // on the remote.
      Future<void> search(Iterable<_ListedFile> files) async {
        final unsearched = files
            .where((file) => !(rolloutMetadata[file.path]?.searched ?? false))
            .toList(growable: false);
        if (unsearched.isEmpty) return;
        record(
          unsearched,
          await _readRemoteFileSnapshots(
            session,
            unsearched.map((file) => file.path),
            maxLines: _codexRolloutSearchLines,
            scanBytes: _codexRolloutSearchBytes,
            lineFilter: _codexRolloutMetadataMarkers,
            maxLineBytes: _transcriptSnapshotMaxLineBytes,
          ),
          searched: true,
        );
      }

      // A header without a working directory cannot be scoped, so those
      // rollouts are searched before anything is listed.
      await search(
        rollouts.where((file) {
          final read = rolloutMetadata[file.path];
          return read != null &&
              !read.metadata.isSubagent &&
              read.metadata.workingDirectory == null;
        }),
      );

      final filesBySessionId = <String, _ListedFile>{};
      final unnamed = <String>{};
      _ToolDiscoveryResult listed({
        required bool normalize,
        Future<_ToolDiscoveryResult>? enrichment,
        int? limit,
      }) {
        final sessions = <ToolSessionInfo>[];
        filesBySessionId.clear();
        unnamed.clear();
        for (final file in rollouts) {
          final metadata = rolloutMetadata[file.path]?.metadata;
          // Internal subagent rollouts (Guardian review, code review, spawned
          // worker threads) belong to their parent session.
          if (metadata?.isSubagent ?? false) continue;
          final fileName = file.path.split('/').last.replaceAll('.jsonl', '');
          final threadId = _extractCodexThreadId(fileName);
          final threadInfo = threadId != null
              ? sessionIndex.entries[threadId]
              : null;
          final sessionId = threadId ?? metadata?.sessionId ?? fileName;
          final summary = threadInfo?.threadName ?? metadata?.summary;
          filesBySessionId[sessionId] = file;
          if (summary == null) unnamed.add(sessionId);
          sessions.add(
            ToolSessionInfo(
              toolName: 'Codex',
              sessionId: sessionId,
              workingDirectory: metadata?.workingDirectory,
              // The rollout head records creation, so a resumed session's
              // mtime is the better recency signal when the index has no
              // update time.
              lastActive:
                  threadInfo?.updatedAt ??
                  file.modifiedAt ??
                  metadata?.updatedAt,
              summary: summary,
            ),
          );
        }
        return _ToolDiscoveryResult.success(
          AgentLaunchTool.codex,
          _scopeSessions(
            sessions,
            workingDirectory,
            relatedWorkingDirectories,
            limit ?? max,
            normalize: normalize,
          ),
          hadError: hadError,
          enrichment: enrichment,
        );
      }

      // The rows are complete once each has a name. Search unnamed candidates
      // from the full bounded rollout set until [max] usable named rows are
      // already guaranteed, so an empty newest rollout never prevents the next
      // rollout's prompt from being read before the display cap is applied.
      final allCandidates = listed(normalize: false, limit: rollouts.length);
      final unnamedToSearch = <_ListedFile>[];
      var usableNamedCount = 0;
      for (final info in allCandidates.sessions) {
        final isUnnamed = unnamed.contains(info.sessionId);
        if (isUnnamed) {
          final file = filesBySessionId[info.sessionId];
          if (file != null && !(rolloutMetadata[file.path]?.searched ?? true)) {
            unnamedToSearch.add(file);
          }
          continue;
        }
        if (normalizeDiscoveredSessionInfo(
              info,
              activeWorkingDirectory: workingDirectory,
            ) !=
            null) {
          usableNamedCount++;
          if (usableNamedCount >= max) break;
        }
      }
      if (unnamedToSearch.isEmpty) return listed(normalize: true);
      return listed(
        normalize: false,
        enrichment: search(unnamedToSearch).then(
          (_) => listed(normalize: true),
          // The rows keep the names they have.
          onError: (Object _) {
            hadError = true;
            return listed(normalize: true);
          },
        ),
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.codex);
    }
  }

  Future<_CodexSessionIndexResult> _readCodexSessionIndex(
    SshSession session,
    int scanLimit,
  ) async {
    try {
      final output = session.remoteIsWindows
          ? await _execWindowsPowerShell(
              session,
              windowsTailFileScript(
                relativePath: '.codex/session_index.jsonl',
                lines: scanLimit * 5,
              ),
            )
          : await _exec(
              session,
              'tail -n ${scanLimit * 5} ~/.codex/session_index.jsonl '
              '2>/dev/null',
              sourceProfile: false,
            );
      if (output.trim().isEmpty) {
        return const _CodexSessionIndexResult(entries: {});
      }

      final entries = <String, _CodexSessionIndexEntry>{};
      var hadError = false;
      for (final line in output.trim().split('\n').reversed) {
        if (line.trim().isEmpty) continue;
        final decoded = _tryDecodeJsonObject(line);
        if (decoded == null) {
          hadError = true;
          continue;
        }
        final id = _readStringField(decoded, 'id');
        if (id == null || id.isEmpty || entries.containsKey(id)) continue;
        entries[id] = _CodexSessionIndexEntry(
          threadName: _readStringField(decoded, 'thread_name'),
          updatedAt: _parseDateTimeValue(decoded['updated_at']),
        );
      }
      return _CodexSessionIndexResult(entries: entries, hadError: hadError);
    } on Object {
      return const _CodexSessionIndexResult(entries: {}, hadError: true);
    }
  }

  // ── Copilot CLI ────────────────────────────────────────────────────────
  // Sessions: ~/.copilot/session-state/<session-id>/

  Future<_ToolDiscoveryResult> _discoverCopilotSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool useAcp = true,
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(
        max,
        previewOnly: previewOnly,
        multiplier: 20,
        minimum: 120,
        maximum: 240,
      );
      if (useAcp) {
        final acpSessions = await _discoverAcpSessions(
          session,
          provider: _AcpSessionProvider.copilot,
          toolName: 'Copilot CLI',
          workingDirectory: workingDirectory,
          relatedWorkingDirectories: relatedWorkingDirectories,
          max: max,
        );
        if (acpSessions != null && acpSessions.sessions.isNotEmpty) {
          return _ToolDiscoveryResult.success(
            AgentLaunchTool.copilotCli,
            sortAndLimitDiscoveredSessions(acpSessions.sessions, max),
            hadError: acpSessions.hadError,
          );
        }
      }

      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      final workspaceFiles = await _listCopilotWorkspaceFiles(
        session,
        scanLimit,
        relatedWorkingDirectories,
      );
      if (workspaceFiles.isEmpty) {
        return _ToolDiscoveryResult.success(AgentLaunchTool.copilotCli, []);
      }
      final recentWorkspaceFiles = workspaceFiles
          .take(metadataReadLimit)
          .toList(growable: false);

      final workspaceSnapshots = await _readRemoteFileSnapshots(
        session,
        recentWorkspaceFiles.map((file) => file.path),
      );
      final planPathsNeedingFallback = <String>[];
      final metadataByWorkspacePath =
          <
            String,
            ({String? summary, String? workingDirectory, DateTime? updatedAt})
          >{};
      var hadError = false;

      for (final file in recentWorkspaceFiles) {
        final workspacePath = file.path;
        final dirPath = workspacePath.replaceFirst(
          RegExp(r'/workspace\.yaml$'),
          '/',
        );
        final snapshot = workspaceSnapshots[workspacePath];
        if (snapshot == null) {
          hadError = true;
          metadataByWorkspacePath[workspacePath] = (
            summary: null,
            workingDirectory: null,
            updatedAt: null,
          );
          planPathsNeedingFallback.add('${dirPath}plan.md');
          continue;
        }

        try {
          final metadata = parseCopilotWorkspaceYamlMetadata(snapshot.content);
          metadataByWorkspacePath[workspacePath] = metadata;
          if (metadata.summary?.isEmpty ?? true) {
            planPathsNeedingFallback.add('${dirPath}plan.md');
          }
        } on Object {
          hadError = true;
          metadataByWorkspacePath[workspacePath] = (
            summary: null,
            workingDirectory: null,
            updatedAt: null,
          );
          planPathsNeedingFallback.add('${dirPath}plan.md');
        }
      }

      final planSnapshots = await _readRemoteFileSnapshots(
        session,
        planPathsNeedingFallback,
        maxLines: 3,
      );
      final sessions = <ToolSessionInfo>[];

      for (final file in recentWorkspaceFiles) {
        final workspacePath = file.path;
        final metadata = metadataByWorkspacePath[workspacePath];
        if (metadata == null) {
          hadError = true;
          continue;
        }

        final dirPath = workspacePath.replaceFirst(
          RegExp(r'/workspace\.yaml$'),
          '/',
        );
        final dirName = dirPath.split('/').where((s) => s.isNotEmpty).last;
        final planSnapshot = planSnapshots['${dirPath}plan.md'];
        final fallbackSummary = planSnapshot == null
            ? null
            : _extractPlanSummary(planSnapshot.content);

        sessions.add(
          ToolSessionInfo(
            toolName: 'Copilot CLI',
            sessionId: dirName,
            workingDirectory: metadata.workingDirectory,
            lastActive: metadata.updatedAt ?? file.modifiedAt,
            summary: metadata.summary ?? fallbackSummary,
          ),
        );
      }

      return _ToolDiscoveryResult.success(
        AgentLaunchTool.copilotCli,
        sessions..sort(compareDiscoveredSessionsByRecency),
        hadError: hadError,
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.copilotCli);
    }
  }

  // ── Antigravity CLI ────────────────────────────────────────────────────
  // Sessions: ~/.antigravity/sessions/*.json

  Future<_ToolDiscoveryResult> _discoverAntigravitySessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(max, previewOnly: previewOnly);
      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      final sessions = <ToolSessionInfo>[];
      final seenSessionIds = <String>{};
      var hadError = false;

      final jsonPathOutput = session.remoteIsWindows
          ? await _execWindowsPowerShell(
              session,
              windowsListNewestFilesScript(
                relativeRoot: '.antigravity/sessions',
                additionalRelativeRoots: const [
                  '.agy/sessions',
                  '.antigravitycli',
                  '.agycli',
                ],
                includeGlobs: const ['*.json'],
                limit: scanLimit,
                rootEnvironmentVariables:
                    _windowsUserDataRootEnvironmentVariables,
              ),
            )
          : await _exec(
              session,
              posixListNewestFilesCommand(
                'find ~/.antigravity/sessions ~/.agy/sessions '
                "~/.antigravitycli ~/.agycli -maxdepth 1 -name '*.json' -type f",
                scanLimit,
              ),
              sourceProfile: false,
            );
      final jsonFiles = _parseListedFiles(jsonPathOutput)
          .take(metadataReadLimit)
          .toList(growable: false);
      final jsonSnapshots = await _readRemoteFileSnapshots(
        session,
        jsonFiles.map((file) => file.path),
        maxBytes: _openCodeStorageSessionMetadataMaxBytes,
      );

      for (final file in jsonFiles) {
        final snapshot = jsonSnapshots[file.path];
        if (snapshot == null) {
          hadError = true;
          continue;
        }
        try {
          final metadata = parseAntigravitySessionMetadata(snapshot.content);
          if (snapshot.content.trim().isNotEmpty && !metadata.parsedAny) {
            hadError = true;
            continue;
          }
          final sessionId =
              metadata.sessionId ?? _fileNameWithoutExtension(file.path);
          if (sessionId.isEmpty || !seenSessionIds.add(sessionId)) continue;
          sessions.add(
            ToolSessionInfo(
              toolName: 'Antigravity',
              sessionId: sessionId,
              workingDirectory: metadata.workingDirectory,
              lastActive: metadata.updatedAt ?? file.modifiedAt,
              summary: metadata.summary,
            ),
          );
        } on Object {
          hadError = true;
        }
      }

      final scopedDirectories = <String>[
        if (workingDirectory != null && workingDirectory.isNotEmpty)
          workingDirectory,
        ...relatedWorkingDirectories,
      ];
      var queriedSummariesDb = false;
      if (!session.remoteIsWindows) {
        Future<({bool queried, List<ToolSessionInfo> sessions})> querySummaries(
          Iterable<String> directories,
        ) async {
          final output = await _queryAntigravitySummariesDb(
            session,
            scanLimit,
            scopedDirectories: directories,
          );
          final parsed = parseAntigravitySummaryRows(
            output,
            activeWorkingDirectory: workingDirectory,
            relatedWorkingDirectories: relatedWorkingDirectories,
          );
          final hasOkMarker = const LineSplitter()
              .convert(output)
              .any((line) => line.trim() == _antigravitySummariesOkMarker);
          return (queried: hasOkMarker || parsed.isNotEmpty, sessions: parsed);
        }

        var summaryResult = scopedDirectories.isEmpty
            ? await querySummaries(const [])
            : await querySummaries(scopedDirectories);
        if (scopedDirectories.isNotEmpty && summaryResult.sessions.isEmpty) {
          final unscoped = await querySummaries(const []);
          summaryResult = (
            queried: summaryResult.queried || unscoped.queried,
            sessions: unscoped.sessions,
          );
        }
        queriedSummariesDb = summaryResult.queried;
        for (final info in summaryResult.sessions) {
          if (!seenSessionIds.add(info.sessionId)) continue;
          sessions.add(info);
        }
      }

      if (!queriedSummariesDb) {
        final conversationPathOutput = session.remoteIsWindows
            ? await _execWindowsPowerShell(
                session,
                windowsListNewestFilesScript(
                  relativeRoot: '.gemini/antigravity-cli',
                  includeGlobs: const ['*.db', '*.pb'],
                  limit: scanLimit,
                  pathLikeFilters: const ['*/conversations/*', '*/implicit/*'],
                ),
              )
            : await _exec(
                session,
                posixListNewestFilesCommand(
                  'find ~/.gemini/antigravity-cli/conversations '
                  '~/.gemini/antigravity-cli/implicit -maxdepth 1 '
                  r"\( -name '*.db' -o -name '*.pb' \) -type f",
                  scanLimit,
                ),
                sourceProfile: false,
              );
        final conversationFiles = _parseListedFiles(conversationPathOutput)
            .take(metadataReadLimit)
            .toList(growable: false);
        if (conversationFiles.isNotEmpty) {
          final historyOutput = session.remoteIsWindows
              ? await _execWindowsPowerShell(
                  session,
                  windowsTailFileScript(
                    relativePath: '.gemini/antigravity-cli/history.jsonl',
                    lines: scanLimit * 5,
                  ),
                )
              : await _exec(
                  session,
                  'tail -n ${scanLimit * 5} '
                  '~/.gemini/antigravity-cli/history.jsonl 2>/dev/null',
                  sourceProfile: false,
                );
          final historyById = _parseAntigravityHistoryJsonl(historyOutput);
          final annotationPaths = conversationFiles
              .map(
                (file) =>
                    _antigravityAnnotationPathForConversationFile(file.path),
              )
              .whereType<String>()
              .toList(growable: false);
          final annotationSnapshots = await _readRemoteFileSnapshots(
            session,
            annotationPaths,
            maxLines: 20,
          );
          final annotationTitlesById = <String, String>{};
          final promptCacheScope = _AgentSessionDiscoveryScopeKey.fromSession(
            session,
            workingDirectory: null,
            toolName: 'Antigravity',
          );
          final firstPromptTitlesById = <String, String>{};
          final missingPromptIds = <String>[];
          for (final file in conversationFiles) {
            final sessionId = _fileNameWithoutExtension(file.path);
            if (sessionId.isEmpty) continue;
            final annotationPath =
                _antigravityAnnotationPathForConversationFile(file.path);
            final annotationTitle = annotationPath == null
                ? null
                : _extractAntigravityAnnotationTitle(
                    annotationSnapshots[annotationPath]?.content ?? '',
                  );
            if (annotationTitle != null) {
              annotationTitlesById[sessionId] = annotationTitle;
              continue;
            }
            final cachedTitle =
                _antigravityFirstPromptCache[(promptCacheScope, sessionId)];
            if (cachedTitle != null) {
              firstPromptTitlesById[sessionId] = cachedTitle;
            } else {
              missingPromptIds.add(sessionId);
            }
          }
          if (missingPromptIds.isNotEmpty) {
            final firstPromptsCommand = _antigravityFirstPromptsCommand(
              missingPromptIds,
              windows: session.remoteIsWindows,
            );
            final firstPromptOutput = session.remoteIsWindows
                ? await _execWindowsPowerShell(session, firstPromptsCommand)
                : await _exec(session, firstPromptsCommand);
            final firstPromptsById = _parseAntigravityHistoryJsonl(
              firstPromptOutput,
            );
            for (final entry in firstPromptsById.entries) {
              final title = entry.value.summary;
              if (title == null) continue;
              firstPromptTitlesById[entry.key] = title;
              if (_antigravityFirstPromptCache.length >=
                  _antigravityFirstPromptCacheLimit) {
                _antigravityFirstPromptCache.remove(
                  _antigravityFirstPromptCache.keys.first,
                );
              }
              _antigravityFirstPromptCache[(promptCacheScope, entry.key)] =
                  title;
            }
          }

          for (final file in conversationFiles) {
            final sessionId = _fileNameWithoutExtension(file.path);
            if (sessionId.isEmpty || !seenSessionIds.add(sessionId)) continue;
            final history = historyById[sessionId];
            sessions.add(
              ToolSessionInfo(
                toolName: 'Antigravity',
                sessionId: sessionId,
                workingDirectory: history?.workingDirectory,
                lastActive: history?.updatedAt ?? file.modifiedAt,
                summary:
                    annotationTitlesById[sessionId] ??
                    firstPromptTitlesById[sessionId] ??
                    history?.summary,
              ),
            );
          }
        }
      }

      return _ToolDiscoveryResult.success(
        AgentLaunchTool.antigravity,
        _scopeSessions(
          sessions,
          workingDirectory,
          relatedWorkingDirectories,
          max,
        ),
        hadError: hadError,
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.antigravity);
    }
  }

  Future<String> _queryAntigravitySummariesDb(
    SshSession session,
    int scanLimit, {
    Iterable<String> scopedDirectories = const <String>[],
  }) {
    final uriPatterns = <String>{};
    for (final directory in scopedDirectories) {
      final trimmed = _trimWorkingDirectory(directory);
      if (trimmed == null) continue;
      final normalized = trimmed.length > 1
          ? trimmed.replaceFirst(RegExp(r'[/\\]+$'), '')
          : trimmed;
      if (normalized.isEmpty) continue;
      try {
        final fileUri = Uri.file(
          normalized,
          windows: _looksLikeWindowsPath(normalized),
        ).toString();
        final trimmedUri = fileUri.endsWith('/')
            ? fileUri.substring(0, fileUri.length - 1)
            : fileUri;
        if (trimmedUri.isNotEmpty) uriPatterns.add(trimmedUri);
      } on Object {
        // Ignore non-URI directory strings.
      }
      if (normalized.startsWith('/')) {
        uriPatterns.add('file://$normalized');
      }
    }
    final scopeClause = uriPatterns.isEmpty
        ? null
        : uriPatterns
              .map(
                (uri) =>
                    '(instr(workspace_uris, ${_sqliteQuote('"$uri"')}) > 0 OR '
                    'instr(workspace_uris, ${_sqliteQuote('"$uri/')}) > 0)',
              )
              .join(' OR ');
    final sql = StringBuffer()
      ..write(
        'SELECT conversation_id, '
        "${_sqlSingleLineText("COALESCE(title, '')")}, "
        "${_sqlSingleLineText("COALESCE(preview, '')")}, "
        "${_sqlSingleLineText("COALESCE(workspace_uris, '')")}, "
        "${_sqlSingleLineText("COALESCE(NULLIF(last_modified_time, ''), last_user_input_time, '')")} ",
      )
      ..write('FROM conversation_summaries ')
      ..write('WHERE nesting_depth = 0 ')
      ..write(
        "AND (parent_conversation_id IS NULL OR parent_conversation_id = '') ",
      );
    if (scopeClause != null) {
      sql.write('AND ($scopeClause) ');
    }
    sql
      ..write(
        "ORDER BY COALESCE(NULLIF(last_modified_time, ''), last_user_input_time, '') DESC ",
      )
      ..write('LIMIT $scanLimit;');

    return _exec(
      session,
      r'__fl_agy_db="$HOME/.gemini/antigravity-cli/conversation_summaries.db"; '
      r'if [ -f "$__fl_agy_db" ]; then SEP=$(printf "\037"); '
      r'sqlite3 -readonly -separator "$SEP" "$__fl_agy_db" '
      '${shellEscapePosix(sql.toString())} 2>/dev/null && '
      "printf '$_antigravitySummariesOkMarker\\n'; fi",
      sourceProfile: false,
    );
  }

  // ── Cursor Agent ─────────────────────────────────────────────────────────
  // Sessions: ~/.cursor/chats/<workspaceHash>/<chatId>/meta.json
  // meta.json: {title, createdAtMs, updatedAtMs, cwd, hasConversation,
  // isSubagent}. The title mirrors the chat's name, which stays unset or
  // "New Agent" until Cursor titles the chat; prompt_history.json beside it
  // then supplies the first prompt instead.
  // The chat id (used with `cursor-agent --resume <id>`) is the directory name
  // that contains meta.json.

  Future<_ToolDiscoveryResult> _discoverCursorSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(max, previewOnly: previewOnly);
      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      final output = session.remoteIsWindows
          ? await _execWindowsPowerShell(
              session,
              windowsListNewestFilesScript(
                relativeRoot: '.cursor/chats',
                includeGlobs: const ['meta.json'],
                limit: scanLimit,
              ),
            )
          : await _exec(
              session,
              posixListNewestFilesCommand(
                'find ~/.cursor/chats -name meta.json -type f',
                scanLimit,
              ),
              sourceProfile: false,
            );
      if (output.trim().isEmpty) {
        return _ToolDiscoveryResult.success(AgentLaunchTool.cursorAgent, []);
      }

      final metaFiles = _parseListedFiles(output)
          .take(metadataReadLimit)
          .toList(growable: false);
      final metaSnapshots = await _readRemoteFileSnapshots(
        session,
        metaFiles.map((file) => file.path),
        maxLines: 20,
      );
      final sessions = <ToolSessionInfo>[];
      // Meta files of chats without a usable title, by chat id.
      final untitledMetaFiles = <String, _ListedFile>{};
      var hadError = false;

      for (final file in metaFiles) {
        final chatId = _cursorChatIdFromMetaPath(file.path);
        if (chatId == null) continue;

        String? title;
        String? sessionWorkingDirectory;
        DateTime? lastActive;

        final snapshot = metaSnapshots[file.path];
        if (snapshot == null) {
          hadError = true;
        } else {
          try {
            final metadata = parseCursorSessionMetadata(snapshot.content);
            if (snapshot.content.trim().isNotEmpty && !metadata.parsedAny) {
              hadError = true;
            }
            // A subagent's chat belongs to its parent; Cursor's own session
            // list leaves it out too.
            if (metadata.isSubagent) continue;
            // Current Cursor Agent persists the active resumable chat id with
            // hasConversation=false, including after the TUI has created its
            // workspace chat. The parent directory remains the authoritative
            // --resume id, so keep metadata-only records instead of returning
            // an empty picker.
            // A title the picker would drop leaves the chat untitled.
            title = _sanitizeSessionSummary(
              metadata.summary,
              sessionId: chatId,
              workingDirectory: metadata.workingDirectory,
            );
            if (_cursorPlaceholderTitles.contains(title?.toLowerCase())) {
              title = null;
            }
            sessionWorkingDirectory = metadata.workingDirectory;
            lastActive = metadata.updatedAt;
          } on Object {
            hadError = true;
          }
        }
        if (title == null) untitledMetaFiles[chatId] = file;
        sessions.add(
          ToolSessionInfo(
            toolName: 'Cursor Agent',
            sessionId: chatId,
            workingDirectory: sessionWorkingDirectory,
            lastActive: lastActive ?? file.modifiedAt,
            summary:
                title ?? 'Cursor session ${_truncateSessionIdValue(chatId)}',
          ),
        );
      }

      final scoped = _scopeSessions(
        sessions,
        workingDirectory,
        relatedWorkingDirectories,
        max,
      );
      // Untitled chats the picker will show are named after their first
      // prompt. Preview rows show no names, so a preview skips the read.
      final labels = previewOnly
          ? const <String, String>{}
          : await _readCursorPromptLabels(session, [
              for (final info in scoped)
                if (untitledMetaFiles[info.sessionId] case final metaFile?)
                  (metaFile: metaFile, info: info),
            ]);
      return _ToolDiscoveryResult.success(AgentLaunchTool.cursorAgent, [
        for (final info in scoped)
          switch (labels[untitledMetaFiles[info.sessionId]?.path]) {
            final label? => ToolSessionInfo(
              toolName: info.toolName,
              sessionId: info.sessionId,
              workingDirectory: info.workingDirectory,
              lastActive: info.lastActive,
              summary: label,
            ),
            null => info,
          },
      ], hadError: hadError);
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.cursorAgent);
    }
  }

  /// Reads the first-prompt labels of untitled Cursor [chats] from the
  /// `prompt_history.json` beside each chat's meta.json, keyed by meta path.
  ///
  /// Labels are cached while a chat's meta.json keeps its mtime: Cursor
  /// rewrites that file whenever the chat gains a message. A chat without a
  /// label is read again after [_cursorPromptLabelMissTtl].
  Future<Map<String, String>> _readCursorPromptLabels(
    SshSession session,
    List<({_ListedFile metaFile, ToolSessionInfo info})> chats,
  ) async {
    final identity = _AgentSessionDiscoveryScopeKey.fromSession(
      session,
      workingDirectory: null,
    );
    final now = _now();
    final labels = <String, String>{};
    final misses = <({_ListedFile metaFile, ToolSessionInfo info})>[];
    for (final chat in chats) {
      final file = chat.metaFile;
      final cached = _cursorPromptLabelCache[(identity, file.path)];
      if (cached != null &&
          cached.modifiedAt == file.modifiedAt &&
          (cached.label != null ||
              now.difference(cached.cachedAt) < _cursorPromptLabelMissTtl)) {
        if (cached.label case final label?) labels[file.path] = label;
      } else {
        misses.add(chat);
      }
    }
    if (misses.isEmpty) return labels;

    String promptHistoryPath(String metaPath) =>
        metaPath.replaceFirst(RegExp(r'meta\.json$'), 'prompt_history.json');
    final Map<String, _RemoteFileSnapshot> snapshots;
    try {
      snapshots = await _readRemoteFileSnapshots(
        session,
        misses.map((chat) => promptHistoryPath(chat.metaFile.path)),
        maxLines: 1,
        tailLines: 8,
        // A prompt can be long, and the label is the last usable one.
        segmentMaxBytes: 2 * _posixSnapshotSegmentMaxBytes,
      );
    } on Object {
      // The chats keep their fallback names until a later load.
      return labels;
    }
    for (final (metaFile: file, :info) in misses) {
      final snapshot = snapshots[promptHistoryPath(file.path)];
      // A label the picker would drop as generic is no label.
      final label = snapshot == null
          ? null
          : parseCursorPromptHistoryTail(
              snapshot.tailContent ?? snapshot.content,
              isUsable: (summary) =>
                  _sanitizeSessionSummary(
                    summary,
                    sessionId: info.sessionId,
                    workingDirectory: info.workingDirectory,
                  ) !=
                  null,
            );
      if (label != null) labels[file.path] = label;
      final modifiedAt = file.modifiedAt;
      if (modifiedAt == null) continue;
      if (_cursorPromptLabelCache.length >= _cursorPromptLabelCacheMaxEntries) {
        _cursorPromptLabelCache.remove(_cursorPromptLabelCache.keys.first);
      }
      _cursorPromptLabelCache[(identity, file.path)] = (
        modifiedAt: modifiedAt,
        label: label,
        cachedAt: now,
      );
    }
    return labels;
  }

  /// Extracts the Cursor chat id (the resume identifier) from the path of a
  /// chat `meta.json` file, i.e. the name of the directory that contains it.
  String? _cursorChatIdFromMetaPath(String path) {
    final segments = path
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    if (segments.length < 2) return null;
    return segments[segments.length - 2];
  }

  // ── Grok Build ─────────────────────────────────────────────────────────
  // Sessions: ${GROK_HOME:-$HOME/.grok}/sessions/<encoded-cwd>/<id>/summary.json
  // summary.json contains the authoritative id, cwd, display title, and
  // activity timestamps used by `grok --resume <id>`.

  Future<_ToolDiscoveryResult> _discoverGrokSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(max, previewOnly: previewOnly);
      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );

      final scopedDirectoryNames = <String>{
        if (workingDirectory != null && workingDirectory.isNotEmpty)
          Uri.encodeComponent(workingDirectory),
        for (final directory in relatedWorkingDirectories)
          Uri.encodeComponent(directory),
      }.toList(growable: false);
      Future<String> list({required bool scoped}) {
        final names = scoped ? scopedDirectoryNames : const <String>[];
        if (session.remoteIsWindows) {
          return _execWindowsPowerShell(
            session,
            windowsListNewestFilesScript(
              relativeRoot: '.grok/sessions',
              includeGlobs: const ['summary.json'],
              limit: scanLimit,
              pathLikeFilters: names
                  .map((name) => '*/$name/*')
                  .toList(growable: false),
              overrideRootEnvironmentVariable: 'GROK_HOME',
              overrideRelativeRoot: 'sessions',
            ),
          );
        }
        final roots = names
            .map((name) => r'"$GROK_SESSIONS_ROOT"/' + shellEscapePosix(name))
            .join(' ');
        return _exec(
          session,
          r'GROK_SESSIONS_ROOT="${GROK_HOME:-$HOME/.grok}/sessions"; '
          '${posixListNewestFilesCommand('${roots.isEmpty ? r'find "$GROK_SESSIONS_ROOT"' : 'find $roots -maxdepth 2'} '
          '-name summary.json -type f', scanLimit)}',
        );
      }

      final output = await _queryScopedThenUnscoped(
        list,
        hasScope: scopedDirectoryNames.isNotEmpty,
      );
      if (output.trim().isEmpty) {
        return _ToolDiscoveryResult.success(AgentLaunchTool.grokBuild, []);
      }

      final summaryFiles = _parseListedFiles(output)
          .take(metadataReadLimit)
          .toList(growable: false);
      final snapshots = await _readRemoteFileSnapshots(
        session,
        summaryFiles.map((file) => file.path),
        maxBytes: _grokSessionMetadataMaxBytes,
      );
      final sessions = <ToolSessionInfo>[];
      var hadError = false;

      for (final file in summaryFiles) {
        final snapshot = snapshots[file.path];
        if (snapshot == null) {
          hadError = true;
          continue;
        }
        final metadata = parseGrokSessionMetadata(snapshot.content);
        if (!metadata.parsedAny) {
          if (snapshot.content.trim().isNotEmpty) hadError = true;
          continue;
        }
        if (metadata.isHidden) continue;

        final segments = file.path
            .split('/')
            .where((segment) => segment.isNotEmpty)
            .toList(growable: false);
        final fallbackSessionId = segments.length < 2
            ? null
            : segments[segments.length - 2];
        final sessionId = metadata.sessionId?.trim().isNotEmpty ?? false
            ? metadata.sessionId!.trim()
            : fallbackSessionId;
        if (sessionId == null || sessionId.isEmpty) {
          hadError = true;
          continue;
        }

        sessions.add(
          ToolSessionInfo(
            toolName: 'Grok Build',
            sessionId: sessionId,
            workingDirectory: metadata.workingDirectory,
            lastActive: metadata.updatedAt ?? file.modifiedAt,
            summary: metadata.summary,
          ),
        );
      }

      return _ToolDiscoveryResult.success(
        AgentLaunchTool.grokBuild,
        _scopeSessions(
          sessions,
          workingDirectory,
          relatedWorkingDirectories,
          max,
        ),
        hadError: hadError,
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.grokBuild);
    }
  }

  // ── Pi ─────────────────────────────────────────────────────────────────
  // Sessions: ~/.pi/agent/sessions/--<encoded-cwd>--/<timestamp>_<id>.jsonl
  // The first record is a `{"type":"session"}` header with id, timestamp and
  // cwd, so the head of each file is enough to build a picker row.

  Future<_ToolDiscoveryResult> _discoverPiSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(max, previewOnly: previewOnly);
      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      final sessionFiles = await _listPiSessionFiles(
        session,
        workingDirectory,
        relatedWorkingDirectories,
        scanLimit: scanLimit,
      );
      if (sessionFiles.isEmpty) {
        DiagnosticsLogService.instance.debug(
          'agent.discovery',
          'pi_complete',
          fields: {
            'connectionId': session.connectionId,
            'candidateCount': 0,
            'snapshotCount': 0,
            'returnedCount': 0,
            'previewOnly': previewOnly,
            'hadError': false,
          },
        );
        return _ToolDiscoveryResult.success(AgentLaunchTool.pi, []);
      }
      final recentSessionFiles = sessionFiles
          .take(metadataReadLimit)
          .toList(growable: false);
      final recentSessionPaths = recentSessionFiles
          .map((file) => file.path)
          .toList(growable: false);
      // Pi's first JSONL record is the complete session header. Reading exactly
      // that line avoids every image, tool result, and transcript-size concern.
      final snapshots = await _readRemoteFileSnapshots(
        session,
        recentSessionPaths,
        maxLines: 1,
      );
      final rows =
          <({_ListedFile file, String id, String cwd, DateTime? at})>[];
      var hadError = false;

      for (final file in recentSessionFiles) {
        final snapshot = snapshots[file.path];
        if (snapshot == null) {
          hadError = true;
          continue;
        }
        try {
          final header = parsePiSessionHeader(snapshot.content);
          final sessionId = header.sessionId?.trim();
          final sessionWorkingDirectory = header.workingDirectory?.trim();
          if (sessionId == null ||
              sessionId.isEmpty ||
              sessionWorkingDirectory == null ||
              sessionWorkingDirectory.isEmpty) {
            hadError = true;
            continue;
          }
          rows.add((
            file: file,
            id: sessionId,
            cwd: sessionWorkingDirectory,
            // The header timestamp is creation time. File mtime tracks the
            // latest turn and is therefore the picker ordering authority.
            at: file.modifiedAt ?? header.createdAt,
          ));
        } on Object {
          hadError = true;
        }
      }
      _ToolDiscoveryResult labelled(
        Map<String, String> labels, {
        Future<_ToolDiscoveryResult>? enrichment,
      }) => _ToolDiscoveryResult.success(
        AgentLaunchTool.pi,
        sortAndLimitDiscoveredSessions([
          for (final row in rows)
            ToolSessionInfo(
              toolName: 'Pi',
              sessionId: row.id,
              workingDirectory: row.cwd,
              lastActive: row.at,
              summary:
                  labels[row.file.path] ??
                  'Pi session ${_truncateSessionIdValue(row.id)}',
            ),
        ], max),
        hadError: hadError,
        enrichment: enrichment,
      );
      final identity = _AgentSessionDiscoveryScopeKey.fromSession(
        session,
        workingDirectory: null,
      );
      final cachedLabels = <String, String>{};
      final misses = <_ListedFile>[];
      for (final row in rows) {
        final file = row.file;
        final cached = _piLabelCache[(identity, file.path)];
        if (cached != null &&
            cached.modifiedAt == file.modifiedAt &&
            cached.size == file.size) {
          if (cached.label case final label?) cachedLabels[file.path] = label;
        } else {
          misses.add(file);
        }
      }
      DiagnosticsLogService.instance.debug(
        'agent.discovery',
        'pi_complete',
        fields: {
          'connectionId': session.connectionId,
          'candidateCount': sessionFiles.length,
          'snapshotCount': snapshots.length,
          'parsedCount': rows.length,
          'cachedLabelCount': cachedLabels.length,
          'labelMissCount': misses.length,
          'previewOnly': previewOnly,
          'hadError': hadError,
        },
      );
      // Header rows are already resumable; a preview never waits for labels.
      if (previewOnly || misses.isEmpty || session.remoteIsWindows) {
        return labelled(cachedLabels);
      }
      return labelled(
        cachedLabels,
        enrichment:
            _readPiSessionLabels(
              session,
              misses.map((file) => file.path).toList(growable: false),
            ).then((extracted) {
              final labels = extracted ?? const <String, String>{};
              for (final file in misses) {
                final (:modifiedAt, :size, path: _) = file;
                // Retry a failed extraction; cache a completed one, misses too.
                if (extracted == null || modifiedAt == null || size == null) {
                  continue;
                }
                if (_piLabelCache.length >= _piLabelCacheMaxEntries) {
                  _piLabelCache.remove(_piLabelCache.keys.first);
                }
                _piLabelCache[(identity, file.path)] = (
                  modifiedAt: modifiedAt,
                  size: size,
                  label: labels[file.path],
                );
              }
              return labelled({...cachedLabels, ...labels});
            }),
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'agent.discovery',
        'tool_failed',
        fields: {
          'connectionId': session.connectionId,
          'tool': 'pi',
          'errorType': error.runtimeType,
        },
      );
      return _ToolDiscoveryResult.failure(AgentLaunchTool.pi);
    }
  }

  /// Extracts Pi labels for [sessionPaths], or null when extraction failed.
  Future<Map<String, String>?> _readPiSessionLabels(
    SshSession session,
    List<String> sessionPaths,
  ) async {
    try {
      final encodedScript = base64Encode(
        utf8.encode(_piSessionLabelExtractorScript),
      );
      final output = await _exec(
        session,
        r'NODE_BIN=$(command -v node 2>/dev/null); '
        r'[ -n "$NODE_BIN" ] || exit 0; '
        r'"$NODE_BIN" -e '
        '${shellEscapePosix('eval(Buffer.from(process.argv[1], "base64").toString("utf8"))')} '
        '${shellEscapePosix(encodedScript)} '
        '${sessionPaths.map(shellEscapePosix).join(' ')}',
      );
      return parsePiSessionLabelOutput(output);
    } on Object {
      // Session rows remain resumable with their id when label extraction is
      // unavailable, so metadata polish never breaks discovery itself.
      return null;
    }
  }

  /// Lists Pi sessions from buckets for the pane cwd and its Git worktrees.
  ///
  /// Every bucket comes from an explicit directory returned by the repository's
  /// `git worktree list`; there is no global session-store scan.
  Future<List<_ListedFile>> _listPiSessionFiles(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories, {
    required int scanLimit,
  }) async {
    final buckets = <String>{
      ?piEncodedSessionDirectoryName(workingDirectory),
      ...relatedWorkingDirectories
          .map(piEncodedSessionDirectoryName)
          .whereType<String>(),
    }.toList(growable: false);
    if (buckets.isEmpty) return const <_ListedFile>[];
    final output = session.remoteIsWindows
        ? await _execWindowsPowerShell(
            session,
            windowsListNewestFilesScript(
              relativeRoot: '.pi/agent/sessions/${buckets.first}',
              additionalRelativeRoots: buckets
                  .skip(1)
                  .map((bucket) => '.pi/agent/sessions/$bucket')
                  .toList(growable: false),
              includeGlobs: const ['*.jsonl'],
              limit: scanLimit,
            ),
          )
        : await _exec(
            session,
            posixListNewestFilesCommand(
              'find ${buckets.map((bucket) => '"\$HOME"/.pi/agent/sessions/${shellEscapePosix(bucket)}').join(' ')} '
              '-maxdepth 1 -name "*.jsonl" -type f',
              scanLimit,
              withSize: true,
            ),
            sourceProfile: false,
          );
    return _parseListedFiles(output).take(scanLimit).toList(growable: false);
  }

  // Muse owns the index. Read it without creating or modifying the database.
  Future<_ToolDiscoveryResult> _discoverMuseSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final limit = _sessionScanLimit(max, previewOnly: previewOnly);
      final scope = buildSqlWorkingDirectoryScopeClause([
        ?workingDirectory,
        ...relatedWorkingDirectories,
      ], columnName: 'workspace_root');
      Future<String> query({required bool scoped}) => _exec(
        session,
        r'sqlite3 -readonly -json "${XDG_DATA_HOME:-$HOME/.local/share}/muse/session-index.db" '
        '${shellEscapePosix("SELECT session_id, workspace_root, title, updated_at_us FROM sessions "
        "WHERE workspace_root IS NOT NULL "
        "AND session_log_path NOT LIKE '%/subagent/%' "
        "${scoped && scope != null ? 'AND ($scope) ' : ''}"
        "ORDER BY updated_at_us DESC LIMIT $limit;")} 2>/dev/null',
      );
      var sessions = <ToolSessionInfo>[];
      if (!session.remoteIsWindows) {
        try {
          sessions = [
            ...parseMuseSessionIndex(
              await _queryScopedThenUnscoped(query, hasScope: scope != null),
            ),
          ];
        } on Object {
          /* Fall back to durable logs. */
        }
      }
      // The index is created lazily by Muse's picker. Fresh headless sessions
      // can have durable logs before any index exists or before it refreshes.
      try {
        final output = session.remoteIsWindows
            ? await _execWindowsPowerShell(
                session,
                windowsListNewestFilesScript(
                  relativeRoot: '.local/share/muse/sessions',
                  maxDepth: 4,
                  includeGlobs: const ['session.jsonl'],
                  limit: limit,
                  overrideRootEnvironmentVariable: 'XDG_DATA_HOME',
                  overrideRelativeRoot: 'muse/sessions',
                  pathRegexFilter: r'/muse/sessions/[0-9]{4}/[0-9]{2}/[0-9]{2}/[0-9a-fA-F-]{36}/session\.jsonl$',
                ),
              )
            : await _exec(
                session,
                posixListNewestFilesCommand(
                  r'find "${XDG_DATA_HOME:-$HOME/.local/share}/muse/sessions" '
                  '-mindepth 5 -maxdepth 5 -name session.jsonl -type f',
                  limit,
                ),
              );
        final files = _parseListedFiles(output)
            .take(_sessionMetadataReadLimit(max, previewOnly: previewOnly))
            .toList();
        final snapshots = await _readRemoteFileSnapshots(
          session,
          files.map((file) => file.path),
          maxBytes: 64 * 1024,
        );
        for (final file in files) {
          final snapshot = snapshots[file.path];
          if (snapshot == null) continue;
          final metadata = parseMuseSessionMetadata(
            snapshot.content,
            modifiedAt: file.modifiedAt,
          );
          final pathParts = file.path.replaceAll(r'\', '/').split('/');
          final directoryId = pathParts.length >= 2
              ? pathParts[pathParts.length - 2]
              : null;
          // A copied log must not add or overwrite the identity of its source.
          if (metadata == null || metadata.sessionId != directoryId) continue;
          final existing = sessions.indexWhere(
            (s) => s.sessionId == metadata.sessionId,
          );
          if (existing < 0) {
            sessions.add(metadata);
          } else {
            final indexed = sessions[existing];
            sessions[existing] = ToolSessionInfo(
              toolName: 'Muse Code',
              sessionId: indexed.sessionId,
              workingDirectory: metadata.workingDirectory,
              summary: indexed.summary ?? metadata.summary,
              lastActive:
                  metadata.lastActive != null &&
                      (indexed.lastActive == null ||
                          metadata.lastActive!.isAfter(indexed.lastActive!))
                  ? metadata.lastActive
                  : indexed.lastActive,
            );
          }
        }
      } on Object {
        if (sessions.isEmpty) rethrow;
      }
      return _ToolDiscoveryResult.success(
        AgentLaunchTool.museCode,
        _scopeSessions(
          sessions,
          workingDirectory,
          relatedWorkingDirectories,
          max,
        ),
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.museCode);
    }
  }

  // ── Hermes ─────────────────────────────────────────────────────────────
  // Sessions: SQLite at ~/.hermes/state.db (HERMES_HOME overrides the root).
  // Only `cli`/`tui` sourced roots are listed so gateway chats from Telegram,
  // Discord and friends never appear in a terminal picker.

  Future<_ToolDiscoveryResult> _discoverHermesSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    if (session.remoteIsWindows) {
      return _ToolDiscoveryResult.success(AgentLaunchTool.hermes, []);
    }
    try {
      final scanLimit = _sessionScanLimit(
        max,
        previewOnly: previewOnly,
        previewMultiplier: 4,
        previewMinimum: 6,
        previewMaximum: 24,
      );
      final scopedDirectories = <String>[
        if (workingDirectory != null && workingDirectory.isNotEmpty)
          workingDirectory,
        ...relatedWorkingDirectories,
      ];
      final output = await _queryScopedThenUnscoped(
        ({required scoped}) => _queryHermesDb(
          session,
          scanLimit,
          scopedDirectories: scoped ? scopedDirectories : const [],
        ),
        hasScope: scopedDirectories.isNotEmpty,
      );
      if (output.trim().isEmpty) {
        return _ToolDiscoveryResult.success(AgentLaunchTool.hermes, []);
      }

      return _ToolDiscoveryResult.success(
        AgentLaunchTool.hermes,
        _normalizeAndLimitSessions(
          parseSeparatedSessionRows(output, toolName: 'Hermes'),
          workingDirectory,
          max,
        ),
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.hermes);
    }
  }

  Future<String> _queryHermesDb(
    SshSession session,
    int scanLimit, {
    Iterable<String> scopedDirectories = const <String>[],
  }) {
    final directoryScopeClause = buildSqlWorkingDirectoryScopeClause(
      scopedDirectories,
      columnName: 'cwd',
    );
    final sql = StringBuffer()
      ..write(
        'SELECT id, '
        "${_sqlSingleLineText("COALESCE(NULLIF(title, ''), display_name, '')")}, "
        "${_sqlSingleLineText("COALESCE(cwd, '')")}, "
        'CAST(COALESCE(ended_at, started_at) AS INTEGER) ',
      )
      ..write('FROM sessions ')
      ..write("WHERE source IN ('cli', 'tui') ")
      ..write('AND parent_session_id IS NULL ')
      ..write('AND COALESCE(archived, 0) = 0 ');
    if (directoryScopeClause != null) {
      sql.write('AND ($directoryScopeClause) ');
    }
    sql
      ..write('ORDER BY COALESCE(ended_at, started_at) DESC ')
      ..write('LIMIT $scanLimit;');

    // sqlite3 creates a missing database file when its directory exists, so
    // a host without Hermes history must not reach it.
    return _exec(
      session,
      r'__fl_hermes_db="${HERMES_HOME:-$HOME/.hermes}/state.db"; '
      r'if [ -f "$__fl_hermes_db" ]; then SEP=$(printf "\037"); '
      r'sqlite3 -separator "$SEP" "$__fl_hermes_db" '
      '${shellEscapePosix(sql.toString())} 2>/dev/null; fi',
    );
  }

  // ── OpenCode ───────────────────────────────────────────────────────────
  // SQLite and V2's global API cover sessions outside the current project.
  // Legacy installations also expose JSON through the session-list CLI.

  Future<_ToolDiscoveryResult> _discoverOpenCodeSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool useAcp = true,
    bool previewOnly = false,
  }) async {
    if (session.remoteIsWindows) {
      return _discoverWindowsOpenCodeSessions(
        session,
        workingDirectory,
        relatedWorkingDirectories,
        max,
        previewOnly: previewOnly,
      );
    }
    try {
      final scanLimit = _sessionScanLimit(
        max,
        previewOnly: previewOnly,
        previewMinimum: 12,
        previewMaximum: 24,
      );
      var hadError = false;
      if (useAcp) {
        final acpSessions = await _discoverAcpSessions(
          session,
          provider: _AcpSessionProvider.openCode,
          toolName: 'OpenCode',
          workingDirectory: workingDirectory,
          relatedWorkingDirectories: relatedWorkingDirectories,
          max: max,
        );
        if (acpSessions != null && acpSessions.sessions.isNotEmpty) {
          return _ToolDiscoveryResult.success(
            AgentLaunchTool.openCode,
            sortAndLimitDiscoveredSessions(acpSessions.sessions, max),
            hadError: acpSessions.hadError,
          );
        }
      }

      // V2's CLI list is project-scoped. The database also covers the global
      // recent-session picker when there is no selected working directory.
      final dbOutput = await _queryScopedThenUnscoped(
        ({required scoped}) => _queryOpenCodeDb(
          session,
          scanLimit,
          scopedDirectories: scoped ? relatedWorkingDirectories : const [],
        ),
        hasScope: relatedWorkingDirectories.isNotEmpty,
      );
      if (dbOutput.trim().isNotEmpty) {
        return _ToolDiscoveryResult.success(
          AgentLaunchTool.openCode,
          _normalizeAndLimitSessions(
            parseSeparatedSessionRows(dbOutput, toolName: 'OpenCode'),
            workingDirectory,
            max,
          ),
        );
      }

      // The CLI is a fallback when SQLite is unavailable on the remote host.
      final cliOutput = await _exec(
        session,
        buildOpenCodeSessionListCommand(
          scanLimit,
          workingDirectory: workingDirectory,
        ),
      );
      if (_isOpenCodeSessionJson(cliOutput)) {
        try {
          final sessions = _parseOpenCodeCliJson(cliOutput);
          return _ToolDiscoveryResult.success(
            AgentLaunchTool.openCode,
            _scopeSessions(
              sessions,
              workingDirectory,
              relatedWorkingDirectories,
              max,
            ),
          );
        } on Object {
          hadError = true;
          // Fall through to the SQLite fallback.
        }
      }

      return _ToolDiscoveryResult.success(
        AgentLaunchTool.openCode,
        [],
        hadError: hadError,
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.openCode);
    }
  }

  Future<_ToolDiscoveryResult> _discoverWindowsOpenCodeSessions(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool previewOnly = false,
  }) async {
    try {
      final scanLimit = _sessionScanLimit(
        max,
        previewOnly: previewOnly,
        previewMinimum: 12,
        previewMaximum: 24,
      );
      final metadataReadLimit = _sessionMetadataReadLimit(
        max,
        previewOnly: previewOnly,
      );
      var hadError = false;

      final cliOutput = await _execWindowsPowerShell(
        session,
        windowsOpenCodeSessionListScript(
          scanLimit,
          workingDirectory: workingDirectory,
        ),
      );
      if (_isOpenCodeSessionJson(cliOutput)) {
        try {
          final sessions = _parseOpenCodeCliJson(cliOutput);
          return _ToolDiscoveryResult.success(
            AgentLaunchTool.openCode,
            _scopeSessions(
              sessions,
              workingDirectory,
              relatedWorkingDirectories,
              max,
            ),
          );
        } on Object {
          hadError = true;
        }
      }

      final storagePathOutput = await _execWindowsPowerShell(
        session,
        windowsListNewestFilesScript(
          relativeRoot: '.local/share/opencode/storage/session',
          additionalRelativeRoots: const ['opencode/storage/session'],
          includeGlobs: const ['*.json'],
          limit: scanLimit,
          rootEnvironmentVariables: _windowsUserDataRootEnvironmentVariables,
        ),
      );
      if (storagePathOutput.trim().isEmpty) {
        return _ToolDiscoveryResult.success(
          AgentLaunchTool.openCode,
          const <ToolSessionInfo>[],
          hadError: hadError,
        );
      }

      final storageFiles = _parseListedFiles(storagePathOutput)
          .take(metadataReadLimit)
          .toList(growable: false);
      final snapshots = await _readRemoteFileSnapshots(
        session,
        storageFiles.map((file) => file.path),
        maxBytes: _openCodeStorageSessionMetadataMaxBytes,
      );
      final sessions = <ToolSessionInfo>[];
      for (final file in storageFiles) {
        final snapshot = snapshots[file.path];
        if (snapshot == null) {
          hadError = true;
          continue;
        }
        try {
          final metadata = parseOpenCodeStorageSessionMetadata(
            snapshot.content,
          );
          if (snapshot.content.trim().isNotEmpty && !metadata.parsedAny) {
            hadError = true;
            continue;
          }
          if (metadata.isArchived ||
              (metadata.parentId != null && metadata.parentId!.isNotEmpty)) {
            continue;
          }
          final sessionId = metadata.sessionId;
          if (sessionId == null || sessionId.isEmpty) continue;
          sessions.add(
            ToolSessionInfo(
              toolName: 'OpenCode',
              sessionId: sessionId,
              workingDirectory: metadata.workingDirectory,
              lastActive: metadata.updatedAt ?? file.modifiedAt,
              summary: metadata.summary,
            ),
          );
        } on Object {
          hadError = true;
        }
      }

      return _ToolDiscoveryResult.success(
        AgentLaunchTool.openCode,
        _scopeSessions(
          sessions,
          workingDirectory,
          relatedWorkingDirectories,
          max,
        ),
        hadError: hadError,
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.openCode);
    }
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
                (info) => matchesDiscoveredSessionWorkingDirectory(
                  workingDirectory,
                  info.workingDirectory,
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

  bool _isOpenCodeSessionJson(String raw) =>
      raw.trimLeft().startsWith('[') || raw.trimLeft().startsWith('{');

  List<ToolSessionInfo> _parseOpenCodeCliJson(String raw) {
    final decoded = jsonDecode(raw.trim());
    final entries = decoded is Map<String, dynamic> ? decoded['data'] : decoded;
    if (entries is! List) return const [];

    return entries
        .whereType<Map<String, dynamic>>()
        .where((entry) {
          final time = entry['time'];
          return entry['parentID'] == null &&
              (time is! Map || time['archived'] == null);
        })
        .map((entry) {
          final id = entry['id'] as String? ?? '';
          final title = entry['title'] as String? ?? '';
          final location = entry['location'];
          final directory =
              entry['directory'] as String? ??
              (location is Map ? location['directory'] as String? : null);

          DateTime? lastActive;
          final time = entry['time'];
          final updated =
              entry['updated'] ?? (time is Map ? time['updated'] : null);
          if (updated is int) {
            lastActive = _dateTimeFromEpochValue(updated);
          } else if (updated is String) {
            lastActive = DateTime.tryParse(updated);
          }

          return ToolSessionInfo(
            toolName: 'OpenCode',
            sessionId: id,
            workingDirectory: directory,
            lastActive: lastActive,
            summary: title.isNotEmpty ? title : null,
          );
        })
        .toList();
  }

  Future<String> _queryOpenCodeDb(
    SshSession session,
    int scanLimit, {
    Iterable<String> scopedDirectories = const <String>[],
  }) {
    final directoryScopeClause = buildSqlWorkingDirectoryScopeClause(
      scopedDirectories,
      columnName: 'directory',
    );
    final sql = StringBuffer()
      ..write(
        'SELECT id, ${_sqlSingleLineText('title')}, '
        '${_sqlSingleLineText('directory')}, time_updated ',
      )
      ..write('FROM __OPENCODE_SESSION_TABLE__ ')
      ..write('WHERE parent_id IS NULL ')
      ..write('AND time_archived IS NULL ');
    if (directoryScopeClause != null) {
      sql.write('AND ($directoryScopeClause) ');
    }
    sql
      ..write('ORDER BY time_updated DESC ')
      ..write('LIMIT $scanLimit;');

    final v2Sql = sql.toString().replaceFirst(
      '__OPENCODE_SESSION_TABLE__',
      'session_v2',
    );
    final v1Sql = sql.toString().replaceFirst(
      '__OPENCODE_SESSION_TABLE__',
      'session',
    );
    // V2 keeps the V1 session table in the same database. Prefer V2 even
    // when it is empty so stale V1 rows do not reappear after migration.
    return _exec(
      session,
      r'SEP=$(printf "\037"); '
      r'__fl_opencode_db="${OPENCODE_DB:-opencode.db}"; '
      r'case "$__fl_opencode_db" in /*) ;; *) '
      r'__fl_opencode_db="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/$__fl_opencode_db";; esac; '
      r'[ -f "$__fl_opencode_db" ] && { sqlite3 -readonly -separator "$SEP" "$__fl_opencode_db" '
      '${shellEscapePosix(v2Sql)} 2>/dev/null || '
      r'sqlite3 -readonly -separator "$SEP" "$__fl_opencode_db" '
      '${shellEscapePosix(v1Sql)} 2>/dev/null; }',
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
    final result = await _execPrefixed(session, '$prefix$command');
    if (result.timedOut) {
      // The rows parsed from a cut listing are real, but more may exist.
      (Zone.current[_toolDiscoveryRunZoneKey] as _ToolDiscoveryRun?)
              ?.outputTimedOut =
          true;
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
  /// in a single `powershell -EncodedCommand` invocation, which is valid whether
  /// it runs through a plain SSH exec channel or the MonkeyMux control channel.
  /// No POSIX profile prefix or done marker is added: the plain-exec reader
  /// returns on stream EOF and the control channel returns on process exit.
  Future<String> _execWindowsPowerShell(SshSession session, String script) {
    final command = buildWindowsPowerShellCommand(script);
    final controlChannelBackend = _controlChannelCommandBackend(session);
    if (controlChannelBackend != null) {
      return controlChannelBackend
          .runClientCommand(command, priority: SshExecPriority.low)
          .then((result) => result.output);
    }
    final run = Zone.current[_toolDiscoveryRunZoneKey] as _ToolDiscoveryRun?;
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

  String _buildAcpSessionListCommand(
    _AcpSessionProvider provider,
    String? workingDirectory,
  ) => switch (provider) {
    _AcpSessionProvider.copilot =>
      'copilot --acp --no-color --no-auto-update --log-level error',
    _AcpSessionProvider.openCode =>
      '$_openCodeExecutableResolutionCommand '
          '${workingDirectory == null || workingDirectory.isEmpty ? '' : 'cd ${shellEscapePosix(workingDirectory)} && '}'
          r'"$__fl_opencode" acp',
  };

  Future<_AcpSessionListResult?> _discoverAcpSessions(
    SshSession session, {
    required _AcpSessionProvider provider,
    required String toolName,
    required String? workingDirectory,
    required List<String> relatedWorkingDirectories,
    required int max,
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
        provider: provider,
        toolName: toolName,
        workingDirectory: workingDirectory,
        listWorkingDirectories: scopedWorkingDirectories,
        max: max,
      );
    } on Object {
      return null;
    }
  }

  Future<_AcpSessionListResult?> _listAcpSessions(
    SshSession session, {
    required _AcpSessionProvider provider,
    required String toolName,
    required String? workingDirectory,
    required List<String?> listWorkingDirectories,
    required int max,
  }) => session.runQueuedExec(() async {
    final execSession = await openSshExec(
      session.execute(
        '$remoteProfileSourcingPrefix${_buildAcpSessionListCommand(provider, workingDirectory)}',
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

  Future<List<_ListedFile>> _listCopilotWorkspaceFiles(
    SshSession session,
    int scanLimit,
    Iterable<String> relatedWorkingDirectories,
  ) async {
    if (session.remoteIsWindows) {
      // Windows shells can't run the POSIX find/grep scoping; fall back to the
      // newest workspace.yaml files across all session-state dirs. The
      // working-directory scoping is only a narrowing optimization, so this
      // still surfaces recent Copilot sessions correctly.
      final output = await _execWindowsPowerShell(
        session,
        windowsListNewestFilesScript(
          relativeRoot: '.copilot/session-state',
          includeGlobs: const ['workspace.yaml'],
          limit: scanLimit,
        ),
      );
      return _parseListedFiles(output);
    }

    final scopedDirectories = relatedWorkingDirectories
        .map(_trimWorkingDirectory)
        .whereType<String>()
        .toSet()
        .toList(growable: false);

    final globalCommand = posixListNewestFilesCommand(
      'find ~/.copilot/session-state -mindepth 2 -maxdepth 2 '
      '-name workspace.yaml -type f',
      scanLimit,
    );
    if (scopedDirectories.isEmpty) {
      return _parseListedFiles(
        await _exec(session, globalCommand, sourceProfile: false),
      );
    }

    final scopedCommand = StringBuffer()
      ..write(r'pattern_file=$(mktemp); ')
      ..writeAll(
        scopedDirectories.map(
          (directory) =>
              'printf "%s\\n" ${shellEscapePosix('cwd: $directory')} '
              r'>> "$pattern_file"; ',
        ),
      )
      ..write(
        r'matching_paths=$(grep -l -x -F -f "$pattern_file" '
        '~/.copilot/session-state/*/workspace.yaml 2>/dev/null); '
        r'rm -f "$pattern_file"; '
        r'if [ -n "$matching_paths" ]; then '
        r'printf "%s\n" "$matching_paths" '
        '| while IFS= read -r path; do '
        r'[ -n "$path" ] && printf "%s\0" "$path"; '
        'done | xargs -0 sh -c ${shellEscapePosix(_posixFileTimestampsScript)} '
        'sh 2>/dev/null; fi',
      );

    final scopedOutput = await _exec(
      session,
      _newestFilePathsCommand('{ $scopedCommand; }', scanLimit),
      sourceProfile: false,
    );
    return _parseListedFiles(
      scopedOutput.trim().isNotEmpty
          ? scopedOutput
          : await _exec(session, globalCommand, sourceProfile: false),
    );
  }

  /// Reads bounded file contents in batches: the first [maxBytes] bytes, the
  /// first [maxLines] lines, or the whole file, plus the last [tailLines]
  /// lines in the same round trip when requested. Line reads keep only
  /// complete records within a byte ceiling.
  ///
  /// On a POSIX remote, one command returns at most
  /// [_posixSnapshotBatchMaxBytes] of content, so the files are split across
  /// as many concurrent commands as that takes. Each line-limited segment
  /// stops at [segmentMaxBytes]. Three options keep a transcript's bulk on
  /// the remote and the work there small; a Windows remote ignores them and
  /// reads whole lines within [snapshotSegmentMaxBytes]:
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
      int? lineCeiling(int fileCount) => lineRead
          ? snapshotSegmentMaxBytes(fileCount, withTail: tailLines != null)
          : null;
      for (final batchPaths in windowsSnapshotPathBatches(
        uniquePaths,
        maxLines: maxLines,
        maxBytes: maxBytes,
        tailLines: tailLines,
      )) {
        final ceiling = lineCeiling(batchPaths.length);
        final output = await _execWindowsPowerShell(
          session,
          windowsFileSnapshotScript(
            batchPaths,
            maxLines: maxLines,
            maxBytes: maxBytes,
            tailLines: tailLines,
          ),
        );
        snapshots.addAll(
          await _parseRemoteFileSnapshotOutput(
            output,
            ceiling,
            // A byte limit can fall inside a multi-byte character.
            allowMalformed: maxBytes != null,
          ),
        );
      }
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
  /// size (a Windows remote) cannot tell a later change, so nothing is kept.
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

  /// Locates `projects/<encoded-cwd>/<sessionId>.jsonl` transcripts. The depth
  /// bound skips the much larger `<sessionId>/subagents/` and tool-result
  /// trees underneath them.
  Future<Map<String, _ListedFile>> _findClaudeSessionFiles(
    SshSession session,
    Iterable<String> sessionIds,
  ) async {
    final uniqueSessionIds = sessionIds
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (uniqueSessionIds.isEmpty) {
      return const <String, _ListedFile>{};
    }

    final names = uniqueSessionIds
        .map((id) => '$id.jsonl')
        .toList(growable: false);
    final output = session.remoteIsWindows
        ? await _execWindowsPowerShell(
            session,
            windowsListNewestFilesScript(
              relativeRoot: '.claude/projects',
              includeGlobs: names,
              maxDepth: 1,
              limit: names.length,
            ),
          )
        : await _exec(
            session,
            posixListNewestFilesCommand(
              r'find ~/.claude/projects -maxdepth 2 -type f \( '
              '${names.map((name) => '-name ${shellEscapePosix(name)}').join(' -o ')}'
              r' \)',
              names.length,
              withSize: true,
            ),
            sourceProfile: false,
          );

    return _parseClaudeSessionFilesOutput(output);
  }

  /// Lists the newest `projects/<encoded-cwd>/<sessionId>.jsonl` transcripts,
  /// scoping to the encoded directories for [workingDirectory] and its
  /// [relatedWorkingDirectories] before falling back to all projects.
  ///
  /// Sessions created through Claude's SDK / ACP adapters write full
  /// transcripts here without appending to `~/.claude/history.jsonl`.
  Future<Map<String, _ListedFile>> _listRecentClaudeProjectFiles(
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories, {
    required int scanLimit,
  }) async {
    final buckets = <String>{
      ?claudeEncodedProjectDirectoryName(workingDirectory),
      ...relatedWorkingDirectories
          .map(claudeEncodedProjectDirectoryName)
          .whereType<String>(),
    }.toList(growable: false);

    Future<String> list({required bool scoped}) {
      final targetBuckets = scoped ? buckets : const <String>[];
      if (session.remoteIsWindows) {
        final pathLikeFilters = [
          for (final bucket in targetBuckets) ...[
            '*/$bucket/*.jsonl',
            '*/$bucket-*/*.jsonl',
          ],
        ];
        return _execWindowsPowerShell(
          session,
          windowsListNewestFilesScript(
            relativeRoot: '.claude/projects',
            includeGlobs: const ['*.jsonl'],
            pathLikeFilters: pathLikeFilters,
            maxDepth: 1,
            limit: scanLimit,
          ),
        );
      }
      final String findCommand;
      if (targetBuckets.isEmpty) {
        findCommand = r'''find "$HOME"/.claude/projects -mindepth 2 -maxdepth 2 -name '*.jsonl' -type f''';
      } else {
        final pathClauses = [
          for (final bucket in targetBuckets) ...[
            '-path ${shellEscapePosix('*/$bucket/*.jsonl')}',
            '-path ${shellEscapePosix('*/$bucket-*/*.jsonl')}',
          ],
        ].join(' -o ');
        findCommand =
            r'''find "$HOME"/.claude/projects -mindepth 2 -maxdepth 2 -type f \( '''
            '$pathClauses'
            r' \)';
      }
      return _exec(
        session,
        posixListNewestFilesCommand(findCommand, scanLimit, withSize: true),
        sourceProfile: false,
      );
    }

    final output = await _queryScopedThenUnscoped(
      list,
      hasScope: buckets.isNotEmpty,
    );
    return _parseClaudeSessionFilesOutput(output);
  }

  Map<String, _ListedFile> _parseClaudeSessionFilesOutput(String output) {
    final filesById = <String, _ListedFile>{};
    for (final file in _parseListedFiles(output)) {
      final fileName = file.path.split('/').last;
      if (!fileName.endsWith('.jsonl')) continue;
      final sessionId = fileName.substring(
        0,
        fileName.length - '.jsonl'.length,
      );
      filesById.putIfAbsent(sessionId, () => file);
    }
    return filesById;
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
  }) => _AgentSessionDiscoveryKey(
    scopeKey: _AgentSessionDiscoveryScopeKey.fromSession(
      session,
      workingDirectory: workingDirectory,
      toolName: toolName,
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
  });

  factory _AgentSessionDiscoveryScopeKey.fromSession(
    SshSession session, {
    required String? workingDirectory,
    String? toolName,
  }) => _AgentSessionDiscoveryScopeKey(
    hostId: session.hostId,
    hostname: session.config.hostname,
    port: session.config.port,
    username: session.config.username,
    workingDirectory: _trimWorkingDirectory(workingDirectory),
    toolName: toolName,
  );

  final int hostId;
  final String hostname;
  final int port;
  final String username;
  final String? workingDirectory;
  final String? toolName;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _AgentSessionDiscoveryScopeKey &&
          hostId == other.hostId &&
          hostname == other.hostname &&
          port == other.port &&
          username == other.username &&
          workingDirectory == other.workingDirectory &&
          toolName == other.toolName;

  @override
  int get hashCode =>
      Object.hash(hostId, hostname, port, username, workingDirectory, toolName);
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

enum _AcpSessionProvider { copilot, openCode }

class _AcpSessionListResult {
  const _AcpSessionListResult({required this.sessions, required this.hadError});

  final List<ToolSessionInfo> sessions;
  final bool hadError;
}

class _CodexSessionIndexResult {
  const _CodexSessionIndexResult({
    required this.entries,
    this.hadError = false,
  });

  final Map<String, _CodexSessionIndexEntry> entries;
  final bool hadError;
}

class _CodexSessionIndexEntry {
  const _CodexSessionIndexEntry({this.threadName, this.updatedAt});

  final String? threadName;
  final DateTime? updatedAt;
}

class _AntigravityHistoryEntry {
  const _AntigravityHistoryEntry({
    this.summary,
    this.workingDirectory,
    this.updatedAt,
  });

  final String? summary;
  final String? workingDirectory;
  final DateTime? updatedAt;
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

Map<String, _AntigravityHistoryEntry> _parseAntigravityHistoryJsonl(
  String output,
) {
  final entries = <String, _AntigravityHistoryEntry>{};
  for (final line in const LineSplitter().convert(output)) {
    if (line.trim().isEmpty) continue;
    final decoded = _tryDecodeJsonObject(line);
    if (decoded == null) continue;
    final conversationId = _readStringField(decoded, 'conversationId');
    if (conversationId == null || conversationId.isEmpty) continue;
    final display = _readStringField(decoded, 'display')?.trim();
    // Until Antigravity titles a conversation, its first prompt names it;
    // later prompts such as "Continue" and slash commands do not.
    final prompt = display == null || display.isEmpty || display.startsWith('/')
        ? null
        : display;
    entries[conversationId] = _AntigravityHistoryEntry(
      summary: entries[conversationId]?.summary ?? prompt,
      workingDirectory: _readStringField(decoded, 'workspace'),
      updatedAt: _parseDateTimeValue(decoded['timestamp']),
    );
  }
  return entries;
}

String _antigravityFirstPromptsCommand(
  Iterable<String> sessionIds, {
  required bool windows,
}) {
  final ids = sessionIds
      .where((id) => RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(id))
      .toSet()
      .toList(growable: false);
  if (ids.isEmpty) return ':';

  if (windows) {
    final body = StringBuffer()
      ..write(r'$__flPath=Join-Path $env:USERPROFILE ')
      ..write(powerShellSingleQuote('.gemini/antigravity-cli/history.jsonl'))
      ..write(r';$__flIds=@(')
      ..write(ids.map(powerShellSingleQuote).join(','))
      ..write(r');$__flSeen=@{};$__flRemaining=$__flIds.Count;')
      ..write(r'if(Test-Path -LiteralPath $__flPath -PathType Leaf){')
      ..write(r'foreach($__flLine in [System.IO.File]::ReadLines($__flPath)){')
      ..write(
        r'try{$__flEntry=ConvertFrom-Json -InputObject $__flLine -ErrorAction Stop;',
      )
      ..write(r'$__flId=[string]$__flEntry.conversationId;')
      ..write(r'$__flDisplay=([string]$__flEntry.display).Trim();')
      ..write(
        r'if($__flIds -contains $__flId -and !$__flSeen.ContainsKey($__flId) -and ',
      )
      ..write(r'$__flDisplay -and !$__flDisplay.StartsWith(')
      ..write("'/')){")
      ..write(r'$__flSeen[$__flId]=$true;')
      ..write(r'[void]$__flOut.Append($__flLine);')
      ..write(r'[void]$__flOut.Append([char]10);')
      ..write(r'$__flRemaining--;if($__flRemaining -eq 0){break}}}catch{}}}');
    return powerShellUtf8OutputScript(body.toString());
  }

  const awk = r'''
function json_string(line, key,    marker, pos, rest, value, escaped, i, ch) {
  marker = "\"" key "\""
  pos = index(line, marker)
  if (!pos) return ""
  rest = substr(line, pos + length(marker))
  sub(/^[[:space:]]*:[[:space:]]*"/, "", rest)
  value = ""
  escaped = 0
  for (i = 1; i <= length(rest); i++) {
    ch = substr(rest, i, 1)
    if (escaped) {
      if (ch == "t" || ch == "n" || ch == "r" || ch == "b" || ch == "f") {
        value = value " "
      } else if (ch == "u" && i + 4 <= length(rest)) {
        unicode = tolower(substr(rest, i + 1, 4))
        if (unicode == "002f") {
          value = value "/"
        } else if (unicode == "0009" || unicode == "000a" ||
                   unicode == "000b" || unicode == "000c" ||
                   unicode == "000d" || unicode == "0020" ||
                   unicode == "0085" || unicode == "00a0" ||
                   unicode == "1680" || unicode == "2000" ||
                   unicode == "2001" || unicode == "2002" ||
                   unicode == "2003" || unicode == "2004" ||
                   unicode == "2005" || unicode == "2006" ||
                   unicode == "2007" || unicode == "2008" ||
                   unicode == "2009" || unicode == "200a" ||
                   unicode == "2028" || unicode == "2029" ||
                   unicode == "202f" || unicode == "205f" ||
                   unicode == "3000") {
          value = value " "
        } else {
          value = value "u" unicode
        }
        i += 4
      } else {
        value = value ch
      }
      escaped = 0
    } else if (ch == "\\") {
      escaped = 1
    } else if (ch == "\"") {
      return value
    } else {
      value = value ch
    }
  }
  return ""
}
BEGIN {
  count = split(ids, id, ",")
  for (i = 1; i <= count; i++) {
    if (!wanted[id[i]]) remaining++
    wanted[id[i]] = 1
  }
}
{
  session_id = json_string($0, "conversationId")
  if (!wanted[session_id] || seen[session_id]) next
  display = json_string($0, "display")
  sub(/^[[:space:]]+/, "", display)
  sub(/[[:space:]]+$/, "", display)
  if (display == "" || substr(display, 1, 1) == "/") next
  print $0
  seen[session_id] = 1
  if (--remaining == 0) exit
}
''';
  return 'awk -v ids=${shellEscapePosix(ids.join(','))} '
      '${shellEscapePosix(awk)} '
      '~/.gemini/antigravity-cli/history.jsonl 2>/dev/null';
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

String? _antigravityAnnotationPathForConversationFile(String path) {
  final normalizedPath = path.replaceAll(_backslashPattern, '/');
  final match = RegExp(r'^(.*)/(?:conversations|implicit)/([^/]+)\.(?:pb|db)$')
      .firstMatch(normalizedPath);
  if (match == null) return null;
  return '${match.group(1)!}/annotations/${match.group(2)!}.pbtxt';
}

String? _extractAntigravityAnnotationTitle(String raw) {
  final match = RegExp(r'title\s*:\s*"((?:\\.|[^"\\])*)"').firstMatch(raw);
  final decoded = _decodeJsonStringCapture(match?.group(1));
  if (decoded != null && decoded.trim().isNotEmpty) {
    return _summarizeSessionText(decoded);
  }
  return null;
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
/// Emits one `<epoch seconds>\t<forward-slash path>` line per file, mirroring
/// [posixListNewestFilesCommand]. When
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
      ..write(r'$__flRootBases=@($__flOverrideBase)}');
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
    ..write(r'[void]$__flOut.Append($__flPath);')
    ..write(r'[void]$__flOut.Append([char]10)}');
  return powerShellUtf8OutputScript(body.toString());
}

/// Builds a PowerShell script that emits the last [lines] lines of
/// `%USERPROFILE%\<relativePath>`, mirroring `tail -n <lines> <file>`.
@visibleForTesting
String windowsTailFileScript({
  required String relativePath,
  required int lines,
}) {
  final body = StringBuffer()
    ..write(r'$__flPath=Join-Path $env:USERPROFILE ')
    ..write(powerShellSingleQuote(relativePath))
    ..write(';')
    ..write(r'if(Test-Path -LiteralPath $__flPath -PathType Leaf){')
    ..write(r'$__flLines=@(Get-Content -LiteralPath $__flPath -Tail ')
    ..write('$lines')
    ..write(r' -Encoding UTF8 2>$null);')
    ..write(r'foreach($__flL in $__flLines){[void]$__flOut.Append($__flL);')
    ..write(r'[void]$__flOut.Append([char]10)}}');
  return powerShellUtf8OutputScript(body.toString());
}

/// Builds a PowerShell script that invokes OpenCode's native session-list
/// command when the CLI is available on a Windows remote.
@visibleForTesting
String windowsOpenCodeSessionListScript(int limit, {String? workingDirectory}) {
  final body = StringBuffer()
    ..write(powerShellProfilePathPreamble)
    ..write(r'$__fl_opencode=$null;foreach($__flCandidate in @(')
    ..write(
      AgentLaunchTool.openCode.candidateCommandNames
          .map(powerShellSingleQuote)
          .join(','),
    )
    ..write(
      r')){$__fl_opencode=Get-Command -Name $__flCandidate -CommandType Application,ExternalScript -ErrorAction SilentlyContinue|Select-Object -First 1;if($__fl_opencode){break}}',
    )
    ..write(r'if($__fl_opencode){$__fl_opencode=$__fl_opencode.Path;')
    ..write(r'$__flLines=@(& $__fl_opencode api v2.session.list ')
    ..write('--param parentID=null --param order=desc --param limit=$limit')
    ..write(r' 2>$null);if($LASTEXITCODE -ne 0){')
    ..write(r'$__flLines=@(& $__fl_opencode api session.list ')
    ..write('--param parentID=null --param order=desc --param limit=$limit')
    ..write(r' 2>$null);}if($LASTEXITCODE -ne 0){');
  if (workingDirectory != null && workingDirectory.isNotEmpty) {
    body.write(
      'Set-Location -LiteralPath ${powerShellSingleQuote(workingDirectory)} -ErrorAction Stop;',
    );
  }
  body
    ..write(r'$__flLines=@(& $__fl_opencode session list --format json -n ')
    ..write('$limit')
    ..write(r' 2>$null);}')
    ..write(r'if($LASTEXITCODE -eq 0 -or $__flLines.Count -gt 0){')
    ..write(r'foreach($__flL in $__flLines){')
    ..write(r'[void]$__flOut.Append([string]$__flL);')
    ..write(r'[void]$__flOut.Append([char]10)}}}');
  return powerShellUtf8OutputScript(body.toString());
}

final _openCodeExecutableResolutionCommand =
    '__fl_opencode=; for __fl_candidate in '
    '${AgentLaunchTool.openCode.candidateCommandNames.join(' ')}; do '
    r'__fl_opencode=$(command -v "$__fl_candidate" 2>/dev/null) && break; done;';

/// Lists global sessions with the API operation available in that CLI release.
@visibleForTesting
String buildOpenCodeSessionListCommand(int limit, {String? workingDirectory}) =>
    '$_openCodeExecutableResolutionCommand '
    r'__fl_opencode_sessions=$("$__fl_opencode" api v2.session.list '
    '--param parentID=null --param order=desc --param limit=$limit 2>/dev/null) || '
    r'__fl_opencode_sessions=$("$__fl_opencode" api session.list '
    '--param parentID=null --param order=desc --param limit=$limit 2>/dev/null); '
    r'if [ $? -eq 0 ]; then printf "%s\n" "$__fl_opencode_sessions"; else '
    '${workingDirectory == null || workingDirectory.isEmpty ? '' : 'cd ${shellEscapePosix(workingDirectory)} && '}'
    r'"$__fl_opencode" session list --format json -n '
    '$limit 2>/dev/null; fi';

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

/// Splits [paths] into snapshot batches whose [windowsFileSnapshotScript],
/// with the same options, stays within [windowsCommandMaxLength] once wrapped
/// as `powershell -EncodedCommand`. Base64 of the UTF-16LE script is about
/// 8/3 of its length, and a tail read roughly doubles the per-file script, so
/// each batch is measured as built. Each batch also respects
/// [_remoteFileSnapshotBatchSize], and a path too long to share a batch gets
/// one of its own.
@visibleForTesting
List<List<String>> windowsSnapshotPathBatches(
  List<String> paths, {
  int? maxLines,
  int? maxBytes,
  int? tailLines,
}) {
  bool fits(List<String> batch) =>
      windowsPowerShellCommandLength(
        windowsFileSnapshotScript(
          batch,
          maxLines: maxLines,
          maxBytes: maxBytes,
          tailLines: tailLines,
        ),
      ) <=
      windowsCommandMaxLength;
  final batches = <List<String>>[];
  var current = <String>[];
  for (final path in paths) {
    final candidate = [...current, path];
    if (current.isNotEmpty &&
        (current.length >= _remoteFileSnapshotBatchSize || !fits(candidate))) {
      batches.add(current);
      current = [path];
    } else {
      current = candidate;
    }
  }
  if (current.isNotEmpty) {
    batches.add(current);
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
@visibleForTesting
String windowsFileSnapshotScript(
  List<String> paths, {
  int? maxLines,
  int? maxBytes,
  int? tailLines,
}) {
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
      ..write(r'$fs=[System.IO.File]::OpenRead($p);')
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
    ..write(r'[void]$__flOut.Append([char]10);')
    ..write('}catch{}}');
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

String? _extractCodexThreadId(String fileName) {
  final match = RegExp(
    r'([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$',
  ).firstMatch(fileName);
  return match?.group(1);
}

String? _extractClaudeUserSummary(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (trimmed.startsWith('/') || trimmed.startsWith('<')) return null;
  return _summarizeSessionText(trimmed);
}

/// Provider for [AgentSessionDiscoveryService].
final agentSessionDiscoveryServiceProvider =
    Provider<AgentSessionDiscoveryService>(
      (ref) => AgentSessionDiscoveryService(
        terminalBackendService: ref.watch(
          terminalConnectionBackendServiceProvider,
        ),
      ),
    );
