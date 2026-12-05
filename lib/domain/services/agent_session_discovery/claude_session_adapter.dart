part of '../agent_session_discovery_service.dart';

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
  '"aiTitle"',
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

/// A Claude session as its history index lists it.
typedef _ClaudeHistoryRow = ({
  String sessionId,
  String? workingDirectory,
  DateTime? lastActive,
  String? summary,
});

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
  String? aiTitle,
  String? lastPrompt,
  String? userSummary,
  String? workingDirectory,
  bool isSidechain,
  bool parsedAny,
})
parseClaudeSessionMetadata(String raw) {
  String? customTitle;
  String? agentName;
  String? aiTitle;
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
    aiTitle = _readStringField(decoded, 'aiTitle') ?? aiTitle;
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
    aiTitle: aiTitle,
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

String? _extractClaudeUserSummary(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (trimmed.startsWith('/') || trimmed.startsWith('<')) return null;
  return _summarizeSessionText(trimmed);
}

/// Session discovery adapter for Claude Code (`~/.claude`).
final class _ClaudeSessionDiscoveryAdapter
    extends _AgentSessionDiscoveryAdapter {
  @override
  AgentLaunchTool get tool => AgentLaunchTool.claudeCode;

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverClaudeSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  Future<_ToolDiscoveryResult> _discoverClaudeSessions(
    AgentSessionDiscoveryService service,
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
          ? await service._execWindowsPowerShell(
              session,
              windowsTailFileScript(
                relativePath: '.claude/history.jsonl',
                lines: tailCount,
              ),
            )
          : await service._exec(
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
              toolName: AgentLaunchTool.claudeCode.label,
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
              toolName: AgentLaunchTool.claudeCode.label,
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
            ? service._scopeSessions(
                combined,
                workingDirectory,
                relatedWorkingDirectories,
                max,
              )
            : service._scopeSessions(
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
          service,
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
              service,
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
    AgentSessionDiscoveryService service,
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
        _findClaudeSessionFiles(service, session, sessionIds),
        if (projectScanLimit > 0)
          _listRecentClaudeProjectFiles(
            service,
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
        final cached = service
            ._cachedTranscriptMetadata<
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
      final snapshots = await service._readRemoteFileSnapshots(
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
        final title = AgentSessionDiscoveryService._firstNonEmpty([
          metadata.customTitle,
          metadata.agentName,
          metadata.aiTitle,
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
          service._cacheTranscriptMetadata(identity, file, (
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

  /// Locates `projects/<encoded-cwd>/<sessionId>.jsonl` transcripts. The depth
  /// bound skips the much larger `<sessionId>/subagents/` and tool-result
  /// trees underneath them.
  Future<Map<String, _ListedFile>> _findClaudeSessionFiles(
    AgentSessionDiscoveryService service,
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
        ? await service._execWindowsPowerShell(
            session,
            windowsListNewestFilesScript(
              relativeRoot: '.claude/projects',
              includeGlobs: names,
              maxDepth: 1,
              limit: names.length,
            ),
          )
        : await service._exec(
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
    AgentSessionDiscoveryService service,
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
        return service._execWindowsPowerShell(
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
      return service._exec(
        session,
        posixListNewestFilesCommand(findCommand, scanLimit, withSize: true),
        sourceProfile: false,
      );
    }

    final output = await AgentSessionDiscoveryService._queryScopedThenUnscoped(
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
}
