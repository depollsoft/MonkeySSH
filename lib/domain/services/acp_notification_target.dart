import 'package:flutter/foundation.dart';

import '../models/acp_session_keys.dart';
import '../models/remote_multiplexer.dart';
import '../models/tmux_state.dart';
import 'diagnostics_log_service.dart';
import 'push/push_event.dart';
import 'ssh_service.dart';

/// Resolved live MonkeyMux connection and optional workspace window owning a
/// native ACP target.
@immutable
final class ResolvedAcpNotificationTarget {
  /// Creates a resolved native ACP navigation target.
  const ResolvedAcpNotificationTarget({
    required this.connectionId,
    this.tmuxSessionName,
    this.tmuxWindowIndex,
    this.tmuxWindowId,
  });

  /// Live SSH connection ID whose MonkeyMux workspace hosts the target.
  final int connectionId;

  /// MonkeyMux workspace session name, when known.
  final String? tmuxSessionName;

  /// Matching MonkeyMux window index, when verified from window listing.
  final int? tmuxWindowIndex;

  /// Matching MonkeyMux window ID, when verified from window listing.
  final String? tmuxWindowId;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResolvedAcpNotificationTarget &&
          connectionId == other.connectionId &&
          tmuxSessionName == other.tmuxSessionName &&
          tmuxWindowIndex == other.tmuxWindowIndex &&
          tmuxWindowId == other.tmuxWindowId;

  @override
  int get hashCode =>
      Object.hash(connectionId, tmuxSessionName, tmuxWindowIndex, tmuxWindowId);
}

/// Finds the open connection and MonkeyMux window owning a native ACP target.
/// Prefers the connection already showing the chat when several share a
/// workspace, but verifies window membership before trusting saved focus.
///
/// [includeRestoredProjects] also checks projects that have an SSH login but
/// no shell yet. The caller must route with the returned workspace name so
/// the first shell attaches to that project.
Future<ResolvedAcpNotificationTarget?> resolveAcpNotificationTarget({
  required AcpSessionKey target,
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
  bool includeRestoredProjects = false,
}) => _resolveNativeAcpTarget(
  hostId: target.hostId,
  includeRestoredProjects: includeRestoredProjects,
  matchesFocus: (session) => session.activeNativeAcpSessionKey == target,
  matchesWindow: (window) =>
      window.hasNativeAcpBridge(target.bridgeId) &&
      window.nativeAcpProviderId == target.providerId,
  sessions: sessions,
  listWindows: listWindows,
);

/// Finds the open connection whose MonkeyMux workspace owns a native window.
/// Prefers the connection already showing the chat when several share a
/// workspace, but verifies window membership before trusting saved focus.
Future<int?> resolveAcpNotificationConnection({
  required AcpSessionKey target,
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
}) async => (await resolveAcpNotificationTarget(
  target: target,
  sessions: sessions,
  listWindows: listWindows,
))?.connectionId;

/// Finds the open connection whose MonkeyMux workspace owns [bridgeId] on
/// [hostId], preferring one already showing that bridge (and [acpSessionRef]
/// when provided).
Future<int?> resolveAcpBridgeConnection({
  required int hostId,
  required String bridgeId,
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
  String? acpSessionRef,
}) async => (await _resolveNativeAcpTarget(
  hostId: hostId,
  matchesFocus: (session) {
    final active = session.activeNativeAcpSessionKey;
    if (active == null ||
        active.hostId != hostId ||
        active.bridgeId != bridgeId) {
      return false;
    }
    if (acpSessionRef == null) return true;
    return pushNativeChat(active.bridgeId, active.acpSessionId)?.sessionRef ==
        acpSessionRef;
  },
  matchesWindow: (window) =>
      (window.nativeAcpBridgeId == bridgeId && window.isNativeAcp) ||
      window.nativeAcpPreviousBridgeIds.contains(bridgeId),
  sessions: sessions,
  listWindows: listWindows,
))?.connectionId;

Future<ResolvedAcpNotificationTarget?> _resolveNativeAcpTarget({
  required int hostId,
  required bool Function(SshSession) matchesFocus,
  required bool Function(TmuxWindow) matchesWindow,
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
  bool includeRestoredProjects = false,
}) async {
  final candidates =
      sessions
          .where((session) => session.hostId == hostId && !session.isClosing)
          .toList()
        ..sort((a, b) {
          final aFocused = matchesFocus(a);
          final bFocused = matchesFocus(b);
          if (aFocused == bFocused) return 0;
          return aFocused ? -1 : 1;
        });
  String? workspaceFor(SshSession session) {
    if (session.remoteMuxBackend == RemoteMuxBackend.monkeyMux) {
      return session.remoteMuxSessionName;
    }
    if (includeRestoredProjects &&
        session.remoteMuxBackend == null &&
        session.projectBackend == RemoteMuxBackend.monkeyMux &&
        session.isUnopenedRestore) {
      return session.project?.name;
    }
    return null;
  }

  // Start every lookup before awaiting results so stale connections share one
  // watchdog interval. Consume in preference order, regardless of finish order.
  final lookups = candidates.map((session) async {
    final workspace = workspaceFor(session);
    if (workspace == null || workspace.isEmpty) return null;
    try {
      final windows = await listWindows(session, workspace);
      for (final window in windows) {
        if (matchesWindow(window)) {
          return ResolvedAcpNotificationTarget(
            connectionId: session.connectionId,
            tmuxSessionName: workspace,
            tmuxWindowIndex: window.index,
            tmuxWindowId: window.id,
          );
        }
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'acp.notification',
        'window_lookup_failed',
        fields: {
          'connectionId': session.connectionId,
          'errorType': error.runtimeType,
        },
      );
    }
    return null;
  }).toList();
  for (final (index, lookup) in lookups.indexed) {
    final resolved = await lookup;
    if (resolved == null) continue;
    // This connection could have switched workspaces while we waited for
    // a more preferred lookup to finish.
    final session = candidates[index];
    if (!session.isClosing &&
        workspaceFor(session) == resolved.tmuxSessionName) {
      return resolved;
    }
  }
  for (final session in candidates) {
    if (!session.isClosing && matchesFocus(session)) {
      final workspace = workspaceFor(session);
      return ResolvedAcpNotificationTarget(
        connectionId: session.connectionId,
        tmuxSessionName: workspace != null && workspace.isNotEmpty
            ? workspace
            : null,
      );
    }
  }
  return null;
}
