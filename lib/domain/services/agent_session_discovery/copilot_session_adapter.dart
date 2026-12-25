part of '../agent_session_discovery_service.dart';

/// Parses Copilot CLI workspace metadata from `workspace.yaml`.
({String? summary, String? workingDirectory, DateTime? updatedAt})
parseCopilotWorkspaceYamlMetadata(String raw) {
  final lines = const LineSplitter().convert(raw);
  // The first non-empty value of each top-level key.
  final values = <String, String>{};
  for (var index = 0; index < lines.length; index++) {
    final match = RegExp(r'^(\w+):\s*(.*)$').firstMatch(lines[index]);
    if (match == null) continue;
    final key = match.group(1)!;
    var value = match.group(2)!.trim();
    if (key == 'summary' && const {'|', '|-', '>', '>-'}.contains(value)) {
      final blockLines = <String>[];
      while (index + 1 < lines.length && lines[index + 1].startsWith('  ')) {
        index += 1;
        blockLines.add(lines[index].substring(2));
      }
      value = blockLines.join('\n').trim();
    }
    if (value.isNotEmpty) values.putIfAbsent(key, () => value);
  }

  final repository = values['repository'];
  final branch = values['branch'];
  final summary =
      values['summary'] ??
      values['name'] ??
      (repository != null && branch != null
          ? '$repository ($branch)'
          : repository ?? branch);
  return (
    summary: summary == null ? null : _summarizeSessionText(summary),
    workingDirectory: values['cwd'],
    updatedAt: DateTime.tryParse(values['updated_at'] ?? ''),
  );
}

/// Session discovery adapter for GitHub Copilot CLI (`~/.copilot`).
final class _CopilotSessionDiscoveryAdapter
    extends _AgentSessionDiscoveryAdapter {
  @override
  AgentLaunchTool get tool => AgentLaunchTool.copilotCli;

  @override
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  ) async {
    final _AgentSessionDiscoveryRequest(
      :workingDirectory,
      :relatedWorkingDirectories,
      :max,
      :previewOnly,
      allowAcpDiscovery: useAcp,
    ) = request;
    try {
      final scanLimit = _sessionScanLimit(
        max,
        previewOnly: previewOnly,
        multiplier: 20,
        minimum: 120,
        maximum: 240,
      );
      if (useAcp) {
        final acpSessions = await service._discoverAcpSessions(
          session,
          tool: tool,
          toolName: tool.label,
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
        service,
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

      final workspaceSnapshots = await service._readRemoteFileSnapshots(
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
        if (snapshot == null) hadError = true;
        final metadata = parseCopilotWorkspaceYamlMetadata(
          snapshot?.content ?? '',
        );
        metadataByWorkspacePath[workspacePath] = metadata;
        if (metadata.summary?.isEmpty ?? true) {
          planPathsNeedingFallback.add('${dirPath}plan.md');
        }
      }

      final planSnapshots = await service._readRemoteFileSnapshots(
        session,
        planPathsNeedingFallback,
        maxLines: 3,
      );
      final sessions = <ToolSessionInfo>[];

      for (final file in recentWorkspaceFiles) {
        final workspacePath = file.path;
        final metadata = metadataByWorkspacePath[workspacePath]!;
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
            toolName: AgentLaunchTool.copilotCli.label,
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

  Future<List<_ListedFile>> _listCopilotWorkspaceFiles(
    AgentSessionDiscoveryService service,
    SshSession session,
    int scanLimit,
    Iterable<String> relatedWorkingDirectories,
  ) async {
    if (session.remoteIsWindows) {
      // Windows shells can't run the POSIX find/grep scoping; fall back to the
      // newest workspace.yaml files across all session-state dirs. The
      // working-directory scoping is only a narrowing optimization, so this
      // still surfaces recent Copilot sessions correctly.
      final output = await service._execWindowsPowerShell(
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
        await service._exec(session, globalCommand, sourceProfile: false),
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

    final scopedOutput = await service._exec(
      session,
      _newestFilePathsCommand('{ $scopedCommand; }', scanLimit),
      sourceProfile: false,
    );
    return _parseListedFiles(
      scopedOutput.trim().isNotEmpty
          ? scopedOutput
          : await service._exec(session, globalCommand, sourceProfile: false),
    );
  }
}
