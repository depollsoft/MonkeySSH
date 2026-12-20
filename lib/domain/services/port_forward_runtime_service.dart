import 'dart:async';

import '../../data/database/database.dart';
import 'serial_task_queue.dart';
import 'ssh_service.dart';

final _portForwardRuntimeOperations = KeyedTaskGate<int>();
final _deletedPortForwardCreatedAt = <int, DateTime>{};
// Route changes and deletes can overlap for the same ID and creation time.
// Only the last pending edit can release its own temporary activation block.
final _changingRoutes = <(int, DateTime), Object>{};

/// Outcome of applying a saved port forward to a connected SSH session.
enum PortForwardActivationStatus {
  /// The forward started, or restarted with updated runtime settings.
  started,

  /// The forward was already active on a connected session.
  alreadyActive,

  /// No connected session was available for the forward's host.
  noConnectedSession,

  /// A connected session was available, but the forward could not start.
  failed,

  /// The saved rule was deleted before this queued activation could run.
  superseded,
}

/// Result of applying a saved port forward to a connected SSH session.
class PortForwardActivationResult {
  /// Creates an activation result.
  const PortForwardActivationResult({
    required this.status,
    this.connectionId,
    this.affectedConnectionCount = 0,
  });

  /// Activation outcome.
  final PortForwardActivationStatus status;

  /// Preferred or affected connection, when one was available.
  final int? connectionId;

  /// Number of connected sessions started or restarted.
  final int affectedConnectionCount;
}

/// Whether editing [previous] into [current] changes the live tunnel.
bool portForwardRuntimeConfigurationChanged(
  PortForward previous,
  PortForward current,
) =>
    previous.hostId != current.hostId ||
    previous.forwardType != current.forwardType ||
    previous.localHost != current.localHost ||
    previous.localPort != current.localPort ||
    previous.remoteHost != current.remoteHost ||
    previous.remotePort != current.remotePort;

/// Whether [portForward] is active on any connected session for its host.
bool isPortForwardActiveOnConnectedSession({
  required ActiveSessionsNotifier sessions,
  required PortForward portForward,
}) => _connectedSessionsForHost(sessions, portForward.hostId).any(
  (session) =>
      session.isPortForwardActive(portForward.id) ||
      session.isPortForwardStarting(portForward.id),
);

/// Whether saving [portForward] should update a connected session immediately.
///
/// Auto-start rules always apply live when a connection is available. A
/// manually started rule also applies live so edited endpoints cannot diverge
/// from the running tunnel.
bool shouldApplyPortForwardLive({
  required ActiveSessionsNotifier sessions,
  required PortForward portForward,
  PortForward? previous,
}) =>
    portForward.autoStart ||
    (previous != null &&
        isPortForwardActiveOnConnectedSession(
          sessions: sessions,
          portForward: previous,
        ));

/// Applies [portForward] to an existing connection without reconnecting.
///
/// An already-active rule is reused. If an edit changed its runtime
/// configuration, every connected session currently owning the rule is
/// restarted with the saved configuration. Otherwise the preferred connected
/// session for the host is used. A confirmation bound to [requiredSession]
/// cannot fall back to a sibling if that connection closes while queued.
Future<PortForwardActivationResult> activatePortForwardOnConnectedSession({
  required ActiveSessionsNotifier sessions,
  required PortForward portForward,
  PortForward? previous,
  int? preferredConnectionId,
  SshSession? requiredSession,
  PortForwardLookup? readCurrent,
}) => _runSavedActivation(
  portForward,
  readCurrent,
  const PortForwardActivationResult(
    status: PortForwardActivationStatus.superseded,
  ),
  () => _activatePortForwardOnConnectedSession(
    sessions: sessions,
    portForward: portForward,
    previous: previous,
    preferredConnectionId: preferredConnectionId,
    requiredSession: requiredSession,
  ),
);

/// Reads the current saved rule inside the activation gate.
typedef PortForwardLookup = Future<PortForward?> Function(int id);

/// Start a saved rule on exactly the session selected by the user. Browser
/// and terminal actions share the same gate as automatic activation, edits
/// and sync cleanup. They must not fall back to a sibling terminal.
Future<bool> startSavedPortForward({
  required SshSession session,
  required PortForward portForward,
  required PortForwardLookup readCurrent,
  bool restart = false,
}) => _runSavedActivation(portForward, readCurrent, false, () async {
  if (session.isClosing || session.hostId != portForward.hostId) return false;
  return restart
      ? session.replacePortForward(portForward)
      : session.startPortForward(portForward);
});

Future<T> _runSavedActivation<T>(
  PortForward rule,
  PortForwardLookup? readCurrent,
  T superseded,
  Future<T> Function() activate,
) {
  final key = (rule.id, rule.createdAt);
  bool blocked() =>
      _changingRoutes.containsKey(key) ||
      _deletedPortForwardCreatedAt[rule.id] == rule.createdAt;
  if (blocked()) return Future.value(superseded);
  return _portForwardRuntimeOperations.run(rule.id, () async {
    if (blocked()) return superseded;
    if (readCurrent != null) {
      final current = await readCurrent(rule.id);
      if (blocked() ||
          current == null ||
          current.id != rule.id ||
          portForwardRuntimeConfigurationChanged(rule, current) ||
          (rule.autoStart && !current.autoStart)) {
        return superseded;
      }
    }
    return activate();
  });
}

Future<PortForwardActivationResult> _activatePortForwardOnConnectedSession({
  required ActiveSessionsNotifier sessions,
  required PortForward portForward,
  PortForward? previous,
  int? preferredConnectionId,
  SshSession? requiredSession,
}) async {
  if (previous != null && previous.hostId != portForward.hostId) {
    await _stopPortForwardOnConnectedSessions(
      sessions: sessions,
      portForward: previous,
    );
  }

  final connectedSessions = _connectedSessionsForHost(
    sessions,
    portForward.hostId,
  );
  final activeOwners = connectedSessions
      .where(
        (session) =>
            session.isPortForwardActive(portForward.id) ||
            session.isPortForwardStarting(portForward.id),
      )
      .toList(growable: false);
  final requiresRestart =
      previous != null &&
      portForwardRuntimeConfigurationChanged(previous, portForward);

  if (activeOwners.isNotEmpty) {
    if (!requiresRestart) {
      return PortForwardActivationResult(
        status: PortForwardActivationStatus.alreadyActive,
        connectionId: activeOwners.first.connectionId,
      );
    }

    var restartedCount = 0;
    for (final session in activeOwners) {
      if (await session.replacePortForward(portForward)) {
        restartedCount++;
      }
    }
    return PortForwardActivationResult(
      status: restartedCount == activeOwners.length
          ? PortForwardActivationStatus.started
          : PortForwardActivationStatus.failed,
      connectionId: activeOwners.first.connectionId,
      affectedConnectionCount: restartedCount,
    );
  }

  SshSession? targetSession;
  if (requiredSession != null) {
    if (!connectedSessions.any(
      (session) => identical(session, requiredSession),
    )) {
      return const PortForwardActivationResult(
        status: PortForwardActivationStatus.noConnectedSession,
      );
    }
    targetSession = requiredSession;
  } else if (preferredConnectionId != null) {
    targetSession = connectedSessions
        .where((session) => session.connectionId == preferredConnectionId)
        .firstOrNull;
  }
  targetSession ??= connectedSessions.firstOrNull;
  if (targetSession == null) {
    return const PortForwardActivationResult(
      status: PortForwardActivationStatus.noConnectedSession,
    );
  }

  final started = await targetSession.startPortForward(portForward);
  return PortForwardActivationResult(
    status: started
        ? PortForwardActivationStatus.started
        : PortForwardActivationStatus.failed,
    connectionId: targetSession.connectionId,
    affectedConnectionCount: started ? 1 : 0,
  );
}

/// Stops [portForward] on every connected session that currently owns it.
/// For a route change, [deleted] is false so the replacement can be started
/// explicitly with the same saved ID after cleanup.
Future<int> stopPortForwardOnConnectedSessions({
  required ActiveSessionsNotifier sessions,
  required PortForward portForward,
  bool deleted = true,
  bool committed = false,
}) async {
  final key = (portForward.id, portForward.createdAt);
  final token = Object();
  if (deleted) {
    _deletedPortForwardCreatedAt[portForward.id] = portForward.createdAt;
  } else {
    _changingRoutes[key] = token;
  }
  var completed = false;
  try {
    final stoppedCount = await _portForwardRuntimeOperations.run(
      portForward.id,
      () => _stopPortForwardOnConnectedSessions(
        sessions: sessions,
        portForward: portForward,
      ),
    );
    completed = true;
    return stoppedCount;
  } finally {
    // A committed change must keep blocking stale starts through retries.
    if (!deleted &&
        (completed || !committed) &&
        identical(_changingRoutes[key], token)) {
      _changingRoutes.remove(key);
    }
    if (deleted && !completed && !committed) {
      restorePortForwardAfterFailedDeletion(portForward);
    }
  }
}

/// Clears a deletion tombstone when the database deletion did not complete.
void restorePortForwardAfterFailedDeletion(PortForward portForward) {
  if (_deletedPortForwardCreatedAt[portForward.id] == portForward.createdAt) {
    _deletedPortForwardCreatedAt.remove(portForward.id);
  }
}

Future<int> _stopPortForwardOnConnectedSessions({
  required ActiveSessionsNotifier sessions,
  required PortForward portForward,
}) async {
  final owners = _connectedSessionsForHost(sessions, portForward.hostId);
  final stoppedCount = owners
      .where(
        (session) =>
            session.isPortForwardActive(portForward.id) ||
            session.isPortForwardStarting(portForward.id),
      )
      .length;
  // An error on one owner must not prevent cleanup on the others.
  await Future.wait(
    owners.map((session) async => session.stopForward(portForward.id)),
  );
  return stoppedCount;
}

List<SshSession> _connectedSessionsForHost(
  ActiveSessionsNotifier sessions,
  int hostId,
) {
  final connectedSessions = <SshSession>[];
  for (final connectionId in sessions.getConnectionsForHost(hostId).reversed) {
    if (sessions.getState(connectionId) != SshConnectionState.connected) {
      continue;
    }
    final session = sessions.getSession(connectionId);
    if (session != null && session.hostId == hostId) {
      connectedSessions.add(session);
    }
  }
  return connectedSessions;
}
