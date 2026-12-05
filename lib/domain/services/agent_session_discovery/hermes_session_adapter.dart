part of '../agent_session_discovery_service.dart';

/// Session discovery adapter for Hermes (`~/.hermes/state.db`).
final class _HermesSessionDiscoveryAdapter
    extends _AgentSessionDiscoveryAdapter {
  @override
  AgentLaunchTool get tool => AgentLaunchTool.hermes;

  @override
  List<String> get requiredLoginEnvVars => const <String>['HERMES_HOME'];

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverHermesSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  Future<_ToolDiscoveryResult> _discoverHermesSessions(
    AgentSessionDiscoveryService service,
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
      final output =
          await AgentSessionDiscoveryService._queryScopedThenUnscoped(
            ({required scoped}) => _queryHermesDb(
              service,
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
        service._normalizeAndLimitSessions(
          parseSeparatedSessionRows(
            output,
            toolName: AgentLaunchTool.hermes.label,
          ),
          workingDirectory,
          max,
        ),
      );
    } on Object {
      return _ToolDiscoveryResult.failure(AgentLaunchTool.hermes);
    }
  }

  Future<String> _queryHermesDb(
    AgentSessionDiscoveryService service,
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
    return service._exec(
      session,
      r'__fl_hermes_db="${HERMES_HOME:-$HOME/.hermes}/state.db"; '
      r'if [ -f "$__fl_hermes_db" ]; then SEP=$(printf "\037"); '
      r'sqlite3 -separator "$SEP" "$__fl_hermes_db" '
      '${shellEscapePosix(sql.toString())} 2>/dev/null; fi',
    );
  }
}
