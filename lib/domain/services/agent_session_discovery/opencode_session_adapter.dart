part of '../agent_session_discovery_service.dart';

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

/// Session discovery adapter for OpenCode (`~/.local/share/opencode`).
final class _OpenCodeSessionDiscoveryAdapter
    extends _AgentSessionDiscoveryAdapter {
  @override
  AgentLaunchTool get tool => AgentLaunchTool.openCode;

  @override
  List<String> get requiredLoginEnvVars => const <String>[
    'XDG_DATA_HOME',
    'XDG_CONFIG_HOME',
    'XDG_STATE_HOME',
    'XDG_CACHE_HOME',
    'OPENCODE_DB',
  ];

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverOpenCodeSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
    useAcp: request.allowAcpDiscovery,
  );

  Future<_ToolDiscoveryResult> _discoverOpenCodeSessions(
    AgentSessionDiscoveryService service,
    SshSession session,
    String? workingDirectory,
    List<String> relatedWorkingDirectories,
    int max, {
    bool useAcp = true,
    bool previewOnly = false,
  }) async {
    if (session.remoteIsWindows) {
      return _discoverWindowsOpenCodeSessions(
        service,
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
        final acpSessions = await service._discoverAcpSessions(
          session,
          tool: tool,
          toolName: tool.label,
          changeToWorkingDirectory: true,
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
      final dbOutput =
          await AgentSessionDiscoveryService._queryScopedThenUnscoped(
            ({required scoped}) => _queryOpenCodeDb(
              service,
              session,
              scanLimit,
              scopedDirectories: scoped ? relatedWorkingDirectories : const [],
            ),
            hasScope: relatedWorkingDirectories.isNotEmpty,
          );
      if (dbOutput.trim().isNotEmpty) {
        return _ToolDiscoveryResult.success(
          AgentLaunchTool.openCode,
          service._normalizeAndLimitSessions(
            parseSeparatedSessionRows(
              dbOutput,
              toolName: AgentLaunchTool.openCode.label,
            ),
            workingDirectory,
            max,
          ),
        );
      }

      // The CLI is a fallback when SQLite is unavailable on the remote host.
      final cliOutput = await service._exec(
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
            service._scopeSessions(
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
    AgentSessionDiscoveryService service,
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

      final cliOutput = await service._execWindowsPowerShell(
        session,
        windowsOpenCodeSessionListScript(
          scanLimit,
          workingDirectory: workingDirectory,
        ),
        startsProgram: true,
      );
      if (_isOpenCodeSessionJson(cliOutput)) {
        try {
          final sessions = _parseOpenCodeCliJson(cliOutput);
          return _ToolDiscoveryResult.success(
            AgentLaunchTool.openCode,
            service._scopeSessions(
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

      final storagePathOutput = await service._execWindowsPowerShell(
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
      final snapshots = await service._readRemoteFileSnapshots(
        session,
        storageFiles.map((file) => file.path),
        maxBytes: _sessionJsonMetadataMaxBytes,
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
              toolName: AgentLaunchTool.openCode.label,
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
        service._scopeSessions(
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
            toolName: AgentLaunchTool.openCode.label,
            sessionId: id,
            workingDirectory: directory,
            lastActive: lastActive,
            summary: title.isNotEmpty ? title : null,
          );
        })
        .toList();
  }

  Future<String> _queryOpenCodeDb(
    AgentSessionDiscoveryService service,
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
    return service._exec(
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
}
