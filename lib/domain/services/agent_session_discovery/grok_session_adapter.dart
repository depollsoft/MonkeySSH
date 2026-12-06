part of '../agent_session_discovery_service.dart';

const _grokSessionMetadataMaxBytes = 64 * 1024;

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

/// Session discovery adapter for Grok Build (`~/.grok/sessions`).
final class _GrokSessionDiscoveryAdapter extends _AgentSessionDiscoveryAdapter {
  @override
  AgentLaunchTool get tool => AgentLaunchTool.grokBuild;

  @override
  List<String> get requiredLoginEnvVars => const <String>['GROK_HOME'];

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) => _discoverGrokSessions(
    service,
    session,
    request.workingDirectory,
    request.relatedWorkingDirectories,
    request.max,
    previewOnly: request.previewOnly,
  );

  Future<_ToolDiscoveryResult> _discoverGrokSessions(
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

      final scopedDirectoryNames = <String>{
        if (workingDirectory != null && workingDirectory.isNotEmpty)
          Uri.encodeComponent(workingDirectory),
        for (final directory in relatedWorkingDirectories)
          Uri.encodeComponent(directory),
      }.toList(growable: false);
      Future<String> list({required bool scoped}) {
        final names = scoped ? scopedDirectoryNames : const <String>[];
        if (session.remoteIsWindows) {
          return service._execWindowsPowerShell(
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
        return service._exec(
          session,
          r'GROK_SESSIONS_ROOT="${GROK_HOME:-$HOME/.grok}/sessions"; '
          '${posixListNewestFilesCommand('${roots.isEmpty ? r'find "$GROK_SESSIONS_ROOT"' : 'find $roots -maxdepth 2'} '
          '-name summary.json -type f', scanLimit)}',
        );
      }

      final output =
          await AgentSessionDiscoveryService._queryScopedThenUnscoped(
            list,
            hasScope: scopedDirectoryNames.isNotEmpty,
          );
      if (output.trim().isEmpty) {
        return _ToolDiscoveryResult.success(AgentLaunchTool.grokBuild, []);
      }

      final summaryFiles = _parseListedFiles(output)
          .take(metadataReadLimit)
          .toList(growable: false);
      final snapshots = await service._readRemoteFileSnapshots(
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
            toolName: AgentLaunchTool.grokBuild.label,
            sessionId: sessionId,
            workingDirectory: metadata.workingDirectory,
            lastActive: metadata.updatedAt ?? file.modifiedAt,
            summary: metadata.summary,
          ),
        );
      }

      return _ToolDiscoveryResult.success(
        AgentLaunchTool.grokBuild,
        service._scopeSessions(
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
}
