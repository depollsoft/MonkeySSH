part of '../agent_session_discovery_service.dart';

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
        toolName: AgentLaunchTool.museCode.label,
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

/// Session discovery adapter for Muse Code (`~/.local/share/muse`).
final class _MuseSessionDiscoveryAdapter extends _AgentSessionDiscoveryAdapter {
  @override
  AgentLaunchTool get tool => AgentLaunchTool.museCode;

  @override
  List<String> get requiredLoginEnvVars => const <String>['XDG_DATA_HOME'];

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverMuseSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  // Muse owns the index. Read it without creating or modifying the database.
  Future<_ToolDiscoveryResult> _discoverMuseSessions(
    AgentSessionDiscoveryService service,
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
      Future<String> query({required bool scoped}) => service._exec(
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
              await AgentSessionDiscoveryService._queryScopedThenUnscoped(
                query,
                hasScope: scope != null,
              ),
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
            ? await service._execWindowsPowerShell(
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
            : await service._exec(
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
        final snapshots = await service._readRemoteFileSnapshots(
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
              toolName: AgentLaunchTool.museCode.label,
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
        service._scopeSessions(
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
}
