import '../models/acp_session_keys.dart';
import '../models/remote_multiplexer.dart';
import '../models/tmux_state.dart';
import 'diagnostics_log_service.dart';
import 'push/push_event.dart';
import 'ssh_service.dart';

/// Finds the open connection whose MonkeyMux workspace owns a native window.
/// Prefers the connection already showing the chat when several share a
/// workspace, but verifies window membership before trusting saved focus.
Future<int?> resolveAcpNotificationConnection({
  required AcpSessionKey target,
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
}) => _resolveNativeAcpConnection(
  hostId: target.hostId,
  matchesFocus: (session) => session.activeNativeAcpSessionKey == target,
  matchesWindow: (window) =>
      window.nativeAcpBridgeId == target.bridgeId &&
      window.nativeAcpProviderId == target.providerId,
  sessions: sessions,
  listWindows: listWindows,
);

/// Finds the open connection whose MonkeyMux workspace owns [bridgeId] on
/// [hostId], preferring one already showing that bridge (and [acpSessionRef]
/// when provided).
Future<int?> resolveAcpBridgeConnection({
  required int hostId,
  required String bridgeId,
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
  String? acpSessionRef,
}) => _resolveNativeAcpConnection(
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
      window.nativeAcpBridgeId == bridgeId && window.isNativeAcp,
  sessions: sessions,
  listWindows: listWindows,
);

Future<int?> _resolveNativeAcpConnection({
  required int hostId,
  required bool Function(SshSession) matchesFocus,
  required bool Function(TmuxWindow) matchesWindow,
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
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
  // Start every lookup before awaiting results so stale connections share one
  // watchdog interval. Consume in preference order, regardless of finish order.
  final lookups = candidates.map((session) async {
    final workspace = session.remoteMuxSessionName;
    if (session.remoteMuxBackend != RemoteMuxBackend.monkeyMux ||
        workspace == null ||
        workspace.isEmpty) {
      return null;
    }
    try {
      final windows = await listWindows(session, workspace);
      if (windows.any(matchesWindow)) {
        return session.connectionId;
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
  for (final lookup in lookups) {
    final connectionId = await lookup;
    if (connectionId != null) return connectionId;
  }
  for (final session in candidates) {
    if (matchesFocus(session)) {
      return session.connectionId;
    }
  }
  return null;
}
