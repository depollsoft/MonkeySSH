import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_session_discovery_service.dart';

/// Whether an agent with [capabilities] can load one of its stored sessions
/// into a running chat.
bool acpAgentResumesStoredSessions(AcpAgentCapabilities capabilities) =>
    capabilities.loadSession || capabilities.session.resume;

/// Selects the best live ACP session on [hostId] for [providerId] to back the
/// richer session picker (`session/list`, archive controls, `session/status`).
///
/// Prefers [preferredKey] when live and ready for writes, then other ready
/// writable sessions on the same host/provider, richer session capabilities,
/// matching [workingDirectory], and most recent activity.
AcpSessionState? findLiveAcpSessionForProvider(
  AcpSessionManagerState state, {
  required int hostId,
  required String providerId,
  AcpSessionKey? preferredKey,
  String? workingDirectory,
}) {
  final normalizedCwd = workingDirectory?.trim();
  AcpSessionState? best;
  for (final candidate in state.sessions) {
    if (!candidate.isLive ||
        candidate.key.hostId != hostId ||
        candidate.key.providerId != providerId) {
      continue;
    }
    if (best == null ||
        _compareLiveAcpSessionCandidates(
              candidate,
              best,
              preferredKey: preferredKey,
              workingDirectory: normalizedCwd,
            ) >
            0) {
      best = candidate;
    }
  }
  return best;
}

int _compareLiveAcpSessionCandidates(
  AcpSessionState a,
  AcpSessionState b, {
  required AcpSessionKey? preferredKey,
  required String? workingDirectory,
}) {
  int boolRank(bool value) => value ? 1 : 0;
  int capabilityRank(AcpSessionState session) {
    final caps = session.capabilities.session;
    return (caps.list ? 4 : 0) + (caps.archive ? 2 : 0) + (caps.status ? 1 : 0);
  }

  final aReady = a.status == AcpConnectionStatus.ready;
  final bReady = b.status == AcpConnectionStatus.ready;
  final aWritable = a.remoteWriter == null;
  final bWritable = b.remoteWriter == null;
  final aPreferred = preferredKey != null && a.key == preferredKey;
  final bPreferred = preferredKey != null && b.key == preferredKey;

  var diff =
      boolRank(aPreferred && aReady && aWritable) -
      boolRank(bPreferred && bReady && bWritable);
  if (diff != 0) return diff;

  diff = boolRank(aReady && aWritable) - boolRank(bReady && bWritable);
  if (diff != 0) return diff;

  diff = boolRank(aReady) - boolRank(bReady);
  if (diff != 0) return diff;

  diff = capabilityRank(a) - capabilityRank(b);
  if (diff != 0) return diff;

  diff = boolRank(aPreferred) - boolRank(bPreferred);
  if (diff != 0) return diff;

  if (workingDirectory != null && workingDirectory.isNotEmpty) {
    final aMatchesCwd = a.cwd.trim() == workingDirectory;
    final bMatchesCwd = b.cwd.trim() == workingDirectory;
    diff = boolRank(aMatchesCwd) - boolRank(bMatchesCwd);
    if (diff != 0) return diff;
  }

  return a.lastActivityAt.compareTo(b.lastActivityAt);
}

/// Resolved data loaders and ACP actions for the recent-session picker sheet.
///
/// Shared by native chat `/resume`, the MonkeyMux bar and navigator recent
/// sessions, and the home screen preview so every entry point uses the same
/// ACP listing, archive controls, and live open-session status indicators
/// whenever a live ACP bridge for the provider is available on the host.
final class AcpResumableSessionPickerConfig {
  /// Creates a resolved picker configuration.
  const AcpResumableSessionPickerConfig({
    required this.acpSession,
    required this.supportsArchive,
    required this.querySessionStatus,
    required this.loadSessions,
    required this.loadSessionsWithArchiveFilter,
    required this.onArchiveSession,
    required this.onUnarchiveSession,
  });

  /// Resolves picker callbacks using [acpSession] when available, or
  /// [discoverFallback] otherwise.
  ///
  /// When [enrichResult] is provided, it runs on every emission so callers can
  /// fold live MonkeyMux window identities into non-archived listings.
  factory AcpResumableSessionPickerConfig.resolve({
    required String toolName,
    Stream<DiscoveredSessionsResult> Function(int maxSessions)?
    discoverFallback,
    AcpSessionManager? manager,
    AcpSessionState? acpSession,
    String? workingDirectory,
    DiscoveredSessionsResult Function(
      DiscoveredSessionsResult result, {
      required bool archivedOnly,
    })?
    enrichResult,
  }) {
    Stream<DiscoveredSessionsResult> applyEnrichment(
      Stream<DiscoveredSessionsResult> stream, {
      required bool archivedOnly,
    }) => enrichResult == null
        ? stream
        : stream.map(
            (result) => enrichResult(result, archivedOnly: archivedOnly),
          );

    if (manager == null || acpSession == null) {
      return AcpResumableSessionPickerConfig(
        acpSession: null,
        supportsArchive: false,
        querySessionStatus: null,
        loadSessions: (maxSessions) => applyEnrichment(
          discoverFallback == null
              ? Stream<DiscoveredSessionsResult>.value(
                  DiscoveredSessionsResult(
                    sessions: const <ToolSessionInfo>[],
                    attemptedTools: <String>[toolName],
                  ),
                )
              : discoverFallback(maxSessions),
          archivedOnly: false,
        ),
        loadSessionsWithArchiveFilter: null,
        onArchiveSession: null,
        onUnarchiveSession: null,
      );
    }

    final key = acpSession.key;
    final supportsArchive = acpSession.capabilities.session.archive;
    final trimmedScope = workingDirectory?.trim();
    final effectiveCwd = (trimmedScope != null && trimmedScope.isNotEmpty)
        ? trimmedScope
        : acpSession.cwd;

    return AcpResumableSessionPickerConfig(
      acpSession: acpSession,
      supportsArchive: supportsArchive,
      querySessionStatus: acpSession.capabilities.session.status
          ? (id) => manager.sessionStatus(
              hostId: key.hostId,
              bridgeId: key.bridgeId,
              acpSessionId: id,
            )
          : null,
      loadSessions: (maxSessions) => applyEnrichment(
        loadResumableAcpSessions(
          manager: manager,
          key: key,
          toolName: toolName,
          max: maxSessions,
          cwd: effectiveCwd,
          archived: supportsArchive ? AcpSessionArchiveFilter.exclude : null,
          fallback: discoverFallback == null
              ? null
              : () => discoverFallback(maxSessions),
        ),
        archivedOnly: false,
      ),
      loadSessionsWithArchiveFilter: supportsArchive
          ? (maxSessions, archiveFilter) => applyEnrichment(
              loadResumableAcpSessions(
                manager: manager,
                key: key,
                toolName: toolName,
                max: maxSessions,
                cwd: effectiveCwd,
                archived: archiveFilter,
              ),
              archivedOnly: archiveFilter == AcpSessionArchiveFilter.only,
            )
          : null,
      onArchiveSession: supportsArchive
          ? (target) => manager.archiveRemoteSession(key, target.sessionId)
          : null,
      onUnarchiveSession: supportsArchive
          ? (target) => manager.unarchiveRemoteSession(key, target.sessionId)
          : null,
    );
  }

  /// Backing live ACP session, when one is attached on this host.
  final AcpSessionState? acpSession;

  /// Whether the backing ACP agent supports session archiving and filtering.
  final bool supportsArchive;

  /// Queries whether the agent holds a listed session open in memory.
  final Future<AcpSessionStatus?> Function(String sessionId)?
  querySessionStatus;

  /// Default session loader used when archive filtering is unavailable.
  final Stream<DiscoveredSessionsResult> Function(int maxSessions) loadSessions;

  /// Archive-aware session loader used when [supportsArchive] is true.
  final Stream<DiscoveredSessionsResult> Function(
    int maxSessions,
    AcpSessionArchiveFilter archiveFilter,
  )?
  loadSessionsWithArchiveFilter;

  /// Archives a session through the backing ACP agent.
  final Future<AcpSessionError?> Function(ToolSessionInfo session)?
  onArchiveSession;

  /// Unarchives a session through the backing ACP agent.
  final Future<AcpSessionError?> Function(ToolSessionInfo session)?
  onUnarchiveSession;
}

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
