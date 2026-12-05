part of '../agent_session_discovery_service.dart';

const _antigravitySummariesOkMarker = '__flutty_antigravity_summaries_ok__';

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
        toolName: AgentLaunchTool.antigravity.label,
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

/// Session discovery adapter for Antigravity CLI (`~/.antigravity`,
/// `~/.gemini/antigravity-cli`).
final class _AntigravitySessionDiscoveryAdapter
    extends _AgentSessionDiscoveryAdapter {
  static const _firstPromptCacheLimit = 256;

  final Map<(_AgentSessionDiscoveryScopeKey, String), String>
  _firstPromptCache = {};

  @override
  AgentLaunchTool get tool => AgentLaunchTool.antigravity;

  @override
  void invalidateSession(
    bool Function(_AgentSessionDiscoveryScopeKey scopeKey) matchesScope,
  ) {
    _firstPromptCache.removeWhere((key, _) => matchesScope(key.$1));
  }

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverAntigravitySessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  Future<_ToolDiscoveryResult> _discoverAntigravitySessions(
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
      final sessions = <ToolSessionInfo>[];
      final seenSessionIds = <String>{};
      var hadError = false;

      final jsonPathOutput = session.remoteIsWindows
          ? await service._execWindowsPowerShell(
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
          : await service._exec(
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
      final jsonSnapshots = await service._readRemoteFileSnapshots(
        session,
        jsonFiles.map((file) => file.path),
        maxBytes: _sessionJsonMetadataMaxBytes,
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
              toolName: AgentLaunchTool.antigravity.label,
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
            service,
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
            ? await service._execWindowsPowerShell(
                session,
                windowsListNewestFilesScript(
                  relativeRoot: '.gemini/antigravity-cli',
                  includeGlobs: const ['*.db', '*.pb'],
                  limit: scanLimit,
                  pathLikeFilters: const ['*/conversations/*', '*/implicit/*'],
                ),
              )
            : await service._exec(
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
              ? await service._execWindowsPowerShell(
                  session,
                  windowsTailFileScript(
                    relativePath: '.gemini/antigravity-cli/history.jsonl',
                    lines: scanLimit * 5,
                  ),
                )
              : await service._exec(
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
          final annotationSnapshots = await service._readRemoteFileSnapshots(
            session,
            annotationPaths,
            maxLines: 20,
          );
          final annotationTitlesById = <String, String>{};
          final promptCacheScope = _AgentSessionDiscoveryScopeKey.fromSession(
            session,
            workingDirectory: null,
            toolName: AgentLaunchTool.antigravity.label,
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
                _firstPromptCache[(promptCacheScope, sessionId)];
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
                ? await service._execWindowsPowerShell(
                    session,
                    firstPromptsCommand,
                  )
                : await service._exec(session, firstPromptsCommand);
            final firstPromptsById = _parseAntigravityHistoryJsonl(
              firstPromptOutput,
            );
            for (final entry in firstPromptsById.entries) {
              final title = entry.value.summary;
              if (title == null) continue;
              firstPromptTitlesById[entry.key] = title;
              if (_firstPromptCache.length >= _firstPromptCacheLimit) {
                _firstPromptCache.remove(_firstPromptCache.keys.first);
              }
              _firstPromptCache[(promptCacheScope, entry.key)] = title;
            }
          }

          for (final file in conversationFiles) {
            final sessionId = _fileNameWithoutExtension(file.path);
            if (sessionId.isEmpty || !seenSessionIds.add(sessionId)) continue;
            final history = historyById[sessionId];
            sessions.add(
              ToolSessionInfo(
                toolName: AgentLaunchTool.antigravity.label,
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
        service._scopeSessions(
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
    AgentSessionDiscoveryService service,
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

    return service._exec(
      session,
      r'__fl_agy_db="$HOME/.gemini/antigravity-cli/conversation_summaries.db"; '
      r'if [ -f "$__fl_agy_db" ]; then SEP=$(printf "\037"); '
      r'sqlite3 -readonly -separator "$SEP" "$__fl_agy_db" '
      '${shellEscapePosix(sql.toString())} 2>/dev/null && '
      "printf '$_antigravitySummariesOkMarker\\n'; fi",
      sourceProfile: false,
    );
  }
}
