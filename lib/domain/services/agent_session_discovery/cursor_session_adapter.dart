part of '../agent_session_discovery_service.dart';

/// Names Cursor Agent shows for a chat it has not titled yet. Only Cursor
/// treats them as untitled: it alone has a fallback label for such a chat.
const _cursorPlaceholderTitles = <String>{'new agent', 'new chat'};

/// The most Cursor prompt labels kept between discoveries.
const _cursorPromptLabelCacheMaxEntries = 512;

/// How long a Cursor chat without a prompt label waits before a picker load
/// reads its prompt history again. The read may have been cut short, and
/// Cursor records a prompt whose send failed without rewriting meta.json.
const _cursorPromptLabelMissTtl = Duration(minutes: 2);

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

/// Session discovery adapter for Cursor Agent (`~/.cursor/chats`).
final class _CursorSessionDiscoveryAdapter
    extends _AgentSessionDiscoveryAdapter {
  /// Cursor first-prompt labels by remote identity and meta.json path, valid
  /// while meta.json keeps its mtime. A null label records a chat without one
  /// for [_cursorPromptLabelMissTtl].
  final Map<
    (_AgentSessionDiscoveryScopeKey, String),
    ({DateTime modifiedAt, String? label, DateTime cachedAt})
  >
  _promptLabelCache = {};

  @override
  AgentLaunchTool get tool => AgentLaunchTool.cursorAgent;

  @override
  void invalidateSession(
    bool Function(_AgentSessionDiscoveryScopeKey scopeKey) matchesScope,
  ) {
    _promptLabelCache.removeWhere((key, _) => matchesScope(key.$1));
  }

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverCursorSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  Future<_ToolDiscoveryResult> _discoverCursorSessions(
    AgentSessionDiscoveryService service,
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
          ? await service._execWindowsPowerShell(
              session,
              windowsListNewestFilesScript(
                relativeRoot: '.cursor/chats',
                includeGlobs: const ['meta.json'],
                limit: scanLimit,
              ),
            )
          : await service._exec(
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
      final metaSnapshots = await service._readRemoteFileSnapshots(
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
            toolName: AgentLaunchTool.cursorAgent.label,
            sessionId: chatId,
            workingDirectory: sessionWorkingDirectory,
            lastActive: lastActive ?? file.modifiedAt,
            summary:
                title ?? 'Cursor session ${_truncateSessionIdValue(chatId)}',
          ),
        );
      }

      final scoped = service._scopeSessions(
        sessions,
        workingDirectory,
        relatedWorkingDirectories,
        max,
      );
      // Untitled chats the picker will show are named after their first
      // prompt. Preview rows show no names, so a preview skips the read.
      final labels = previewOnly
          ? const <String, String>{}
          : await _readCursorPromptLabels(service, session, [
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
    AgentSessionDiscoveryService service,
    SshSession session,
    List<({_ListedFile metaFile, ToolSessionInfo info})> chats,
  ) async {
    final identity = _AgentSessionDiscoveryScopeKey.fromSession(
      session,
      workingDirectory: null,
    );
    final now = service._now();
    final labels = <String, String>{};
    final misses = <({_ListedFile metaFile, ToolSessionInfo info})>[];
    for (final chat in chats) {
      final file = chat.metaFile;
      final cached = _promptLabelCache[(identity, file.path)];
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
      snapshots = await service._readRemoteFileSnapshots(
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
      if (_promptLabelCache.length >= _cursorPromptLabelCacheMaxEntries) {
        _promptLabelCache.remove(_promptLabelCache.keys.first);
      }
      _promptLabelCache[(identity, file.path)] = (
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
}
