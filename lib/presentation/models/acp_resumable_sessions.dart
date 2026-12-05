import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_session_discovery_service.dart';

/// Whether an agent with [capabilities] can load one of its stored sessions
/// into a running chat.
bool acpAgentResumesStoredSessions(AcpAgentCapabilities capabilities) =>
    capabilities.loadSession || capabilities.session.resume;

/// Loads the stored sessions a native chat can resume in place.
///
/// The running agent is asked first (`session/list`): it answers over the
/// connection that is already open, and every id it returns is one it can
/// load. When it does not list sessions, fails, or knows none, [fallback]
/// reads the agent's session files on the host instead. Without a [fallback]
/// the agent's own failure is reported.
Stream<DiscoveredSessionsResult> loadResumableAcpSessions({
  required AcpSessionManager manager,
  required AcpSessionKey key,
  required String toolName,
  required int max,
  String? cwd,
  AcpSessionArchiveFilter? archived,
  Stream<DiscoveredSessionsResult> Function()? fallback,
}) async* {
  // Filesystem discovery knows nothing about ACP archive state, so allow it
  // only for non-archived listings (`null` or `exclude`), never `include`/`only`.
  final allowFallback =
      fallback != null &&
      (archived == null || archived == AcpSessionArchiveFilter.exclude);
  List<AcpSessionInfo>? listed;
  try {
    listed = await manager.listStoredSessions(
      key,
      max: max,
      cwd: cwd,
      archived: archived,
    );
  } on Object {
    if (!allowFallback) rethrow;
  }
  if (listed != null && (listed.isNotEmpty || !allowFallback)) {
    yield DiscoveredSessionsResult(
      sessions: resumableSessionsFromAcp(listed, toolName: toolName),
      attemptedTools: [toolName],
    );
    return;
  }
  yield* fallback!();
}

/// Converts an agent's session list into picker rows, newest first.
///
/// Sessions without a parseable update time keep the agent's order after the
/// dated ones.
List<ToolSessionInfo> resumableSessionsFromAcp(
  List<AcpSessionInfo> sessions, {
  required String toolName,
}) {
  final rows =
      [
        for (final (index, session) in sessions.indexed)
          (
            index: index,
            info: ToolSessionInfo(
              toolName: toolName,
              sessionId: session.sessionId,
              workingDirectory: session.cwd.isEmpty ? null : session.cwd,
              lastActive: _parseUpdatedAt(session.updatedAt),
              summary: switch (session.title?.trim()) {
                final title? when title.isNotEmpty => title,
                _ => null,
              },
              additionalDirectories: session.additionalDirectories,
              archived: session.archived ?? false,
            ),
          ),
      ]..sort((a, b) {
        final aTime = a.info.lastActive;
        final bTime = b.info.lastActive;
        if (aTime != null && bTime != null) {
          final byTime = bTime.compareTo(aTime);
          if (byTime != 0) return byTime;
        } else if (aTime != null) {
          return -1;
        } else if (bTime != null) {
          return 1;
        }
        return a.index.compareTo(b.index);
      });
  return [for (final row in rows) row.info];
}

DateTime? _parseUpdatedAt(Object? value) => switch (value) {
  final String text => DateTime.tryParse(text)?.toLocal(),
  // Seconds or milliseconds since the epoch.
  final num number when number > 0 => DateTime.fromMillisecondsSinceEpoch(
    (number < 100000000000 ? number * 1000 : number).round(),
  ),
  _ => null,
};
