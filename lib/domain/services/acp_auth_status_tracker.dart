import 'dart:async';

import '../models/acp_protocol.dart';
import '../models/monkeymux_acp_bridge.dart';
import 'acp_client.dart';
import 'acp_json_rpc_connection.dart';
import 'diagnostics_log_service.dart';

/// How long one `auth/status` query may take. The Claude adapter answers the
/// first one only after its CLI probe finishes, which it bounds at 5 seconds.
const acpAuthStatusTimeout = Duration(seconds: 10);

/// How long an explicit auth-status refresh waits for a follow-up
/// `auth/status_update` push when `auth/status` immediately returns an
/// unchanged unauthenticated/unknown snapshot (for example, `claude-agent-acp`
/// answers from cache while starting an async CLI probe bounded at 5 seconds).
const acpAuthStatusRefreshWait = Duration(seconds: 5);

/// Follows one ACP connection's sign-in state (unstable `auth/status`).
///
/// Sign-in state belongs to the connection, so every session sharing a
/// bridge attachment reads the same tracker. It listens for
/// `auth/status_update` from the moment it is created, because an agent may
/// push its first snapshot as soon as `initialize` returns. [refresh] sends
/// `auth/status` only when the agent advertises `auth.status`.
///
/// Snapshots carry account names and email addresses for display. Never log
/// them or send them to telemetry.
final class AcpAuthStatusTracker {
  /// Starts following [client]. [transportStates] lets the tracker query
  /// again after the transport recovers, since snapshots pushed while it was
  /// down arrive as replay, which the client drops.
  AcpAuthStatusTracker(
    this._client, {
    Stream<MonkeyMuxAcpTransportState>? transportStates,
    DiagnosticsLogger? diagnostics,
    Duration timeout = acpAuthStatusTimeout,
  }) : _diagnostics = diagnostics ?? DiagnosticsLogService.instance,
       _timeout = timeout {
    _updates = _client.authStatusUpdates.listen(_onUpdate);
    _transport = transportStates?.listen(_onTransportState);
  }

  final AcpClient _client;
  final DiagnosticsLogger _diagnostics;
  final Duration _timeout;
  final _changes = StreamController<AcpAuthStatus>.broadcast(sync: true);
  final _pendingWaiters = <Completer<void>>[];
  late final StreamSubscription<AcpAuthStatus> _updates;
  StreamSubscription<MonkeyMuxAcpTransportState>? _transport;
  AcpAuthStatus? _current;
  var _updateCount = 0;
  var _querySequence = 0;
  var _appliedQuery = 0;
  var _lastPublicationWasPush = false;
  var _lastPublicationQuerySequence = 0;
  var _recovering = false;
  var _closed = false;

  /// The latest snapshot, or `null` before the agent reported one.
  AcpAuthStatus? get current => _current;

  /// Monotonic count of `auth/status` queries started by this tracker.
  int get querySequence => _querySequence;

  /// Monotonic count of pushed `auth/status_update` notifications applied by
  /// this tracker.
  int get updateCount => _updateCount;

  /// Whether the most recently published snapshot arrived via a pushed
  /// `auth/status_update` notification rather than an `auth/status` reply.
  bool get lastPublicationWasPush => _lastPublicationWasPush;

  /// The [querySequence] of the query that published the latest snapshot
  /// (or the current sequence at the time a push arrived).
  int get lastPublicationQuerySequence => _lastPublicationQuerySequence;

  /// Every new snapshot, from a query or a pushed update.
  Stream<AcpAuthStatus> get changes => _changes.stream;

  /// Whether the agent advertised `auth.status` on this connection.
  bool get supported =>
      _client.initialization?.agentCapabilities.auth.status ?? false;

  /// Queries `auth/status` when [supported] and returns the latest snapshot.
  ///
  /// When [waitForChange] is provided and the immediate answer leaves the
  /// snapshot in an unauthenticated or unknown state without a live update
  /// having arrived (or in an unchanged signed-in state when
  /// [waitWhenUnchangedSignedIn] is true), waits up to [waitForChange] for a
  /// follow-up `auth/status_update` push, returning early as soon as one
  /// arrives.
  ///
  /// Never throws. A failed query keeps the last snapshot. An answer is
  /// dropped when an update arrived after the query was sent, or when a
  /// later query already answered: both are newer.
  Future<AcpAuthStatus?> refresh({
    Duration? waitForChange,
    bool waitWhenUnchangedSignedIn = false,
  }) async {
    if (_closed || !supported) return _current;
    final query = ++_querySequence;
    final updatesBefore = _updateCount;
    final stateBefore = _current?.state;
    try {
      final status = await _client.authStatus(timeout: _timeout);
      if (!_closed && _updateCount == updatesBefore && query > _appliedQuery) {
        _appliedQuery = query;
        _publish(status, fromPush: false, querySequence: query);
      }
    } on Object catch (error) {
      _diagnostics.debug(
        'acp.auth',
        'status_query_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
      return _current;
    }
    final unchangedSignedIn =
        waitWhenUnchangedSignedIn &&
        _isSignedIn(stateBefore) &&
        _isSignedIn(_current?.state);
    if (waitForChange != null &&
        waitForChange > Duration.zero &&
        !_closed &&
        _updateCount == updatesBefore &&
        (_current?.state == AcpAuthState.unauthenticated ||
            _current?.state == AcpAuthState.unknown ||
            unchangedSignedIn)) {
      await _waitForUpdate(waitForChange);
    }
    return _current;
  }

  Future<void> _waitForUpdate(Duration timeout) async {
    if (_closed) return;
    final waiter = Completer<void>();
    _pendingWaiters.add(waiter);
    final timer = Timer(timeout, () {
      if (!waiter.isCompleted) waiter.complete();
    });
    try {
      await waiter.future;
    } finally {
      timer.cancel();
      _pendingWaiters.remove(waiter);
    }
  }

  void _completeWaiters() {
    if (_pendingWaiters.isEmpty) return;
    final waiters = List<Completer<void>>.of(_pendingWaiters);
    _pendingWaiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  /// Stops following the connection.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _completeWaiters();
    await _updates.cancel();
    await _transport?.cancel();
    await _changes.close();
  }

  void _onUpdate(AcpAuthStatus status) {
    if (_closed) return;
    _updateCount++;
    _publish(status, fromPush: true, querySequence: _querySequence);
    _completeWaiters();
  }

  void _onTransportState(MonkeyMuxAcpTransportState state) {
    switch (state.status) {
      case MonkeyMuxAcpTransportStatus.reconnecting:
        _recovering = true;
      case MonkeyMuxAcpTransportStatus.connected:
        if (!_recovering) return;
        _recovering = false;
        unawaited(refresh());
      case MonkeyMuxAcpTransportStatus.connecting:
      case MonkeyMuxAcpTransportStatus.providerExited:
      case MonkeyMuxAcpTransportStatus.failed:
      case MonkeyMuxAcpTransportStatus.closed:
      case MonkeyMuxAcpTransportStatus.heldElsewhere:
        break;
    }
  }

  void _publish(
    AcpAuthStatus status, {
    required bool fromPush,
    required int querySequence,
  }) {
    _current = status;
    _lastPublicationWasPush = fromPush;
    _lastPublicationQuerySequence = querySequence;
    _diagnostics.debug(
      'acp.auth',
      'status_changed',
      fields: {
        'state': _stateCategory(status.state),
        'accountCount': status.accounts.length,
      },
    );
    _changes.add(status);
  }

  static bool _isSignedIn(AcpAuthState? state) =>
      state == AcpAuthState.authenticated || state == AcpAuthState.notRequired;

  static String _stateCategory(AcpAuthState state) => switch (state) {
    AcpAuthState.authenticated => 'authenticated',
    AcpAuthState.unauthenticated => 'unauthenticated',
    AcpAuthState.notRequired => 'not_required',
    _ => 'unknown',
  };
}
