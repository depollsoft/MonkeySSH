import 'dart:async';

import 'package:collection/collection.dart';

import '../models/acp_quota.dart';
import '../models/monkeymux_acp_bridge.dart';
import 'acp_client.dart';
import 'acp_json_rpc_connection.dart';
import 'diagnostics_log_service.dart';

/// How long one `quota/status` query may take. An agent may ask its provider
/// before it answers.
const acpQuotaStatusTimeout = Duration(seconds: 15);

/// Follows the account limits one ACP connection reports (unstable
/// `quota/status`).
///
/// Quota belongs to the connection, so every session sharing a bridge
/// attachment reads the same tracker. The agent sends `quota/status_update`
/// when the figures change; [refresh] only asks when it advertises `quota`.
///
/// Snapshots are account data. Never log them or send them to telemetry.
final class AcpQuotaTracker {
  /// Starts following [client]. [transportStates] lets the tracker ask again
  /// after the transport recovers, since the client drops what was sent while
  /// it was down.
  AcpQuotaTracker(
    this._client, {
    Stream<MonkeyMuxAcpTransportState>? transportStates,
    DiagnosticsLogger? diagnostics,
    DateTime Function() clock = DateTime.now,
  }) : _diagnostics = diagnostics ?? DiagnosticsLogService.instance,
       _clock = clock {
    _updates = _client.quotaStatusUpdates.listen(_onUpdate);
    _transport = transportStates?.listen(_onTransportState);
  }

  final AcpClient _client;
  final DiagnosticsLogger _diagnostics;
  final DateTime Function() _clock;
  final _changes = StreamController<AcpQuotaSnapshot?>.broadcast(sync: true);
  late final StreamSubscription<Map<String, Object?>> _updates;
  StreamSubscription<MonkeyMuxAcpTransportState>? _transport;
  Future<void>? _refresh;
  // Counts updates, so that a failed query can tell whether one came since.
  var _updateCount = 0;
  AcpQuotaSnapshot? _current;
  var _recovering = false;
  var _closed = false;

  /// The latest snapshot, or null while the quota is unknown.
  AcpQuotaSnapshot? get current => _current;

  /// Every new value of [current].
  Stream<AcpQuotaSnapshot?> get changes => _changes.stream;

  /// Whether the agent advertised `quota` on this connection.
  bool get supported =>
      _client.initialization?.agentCapabilities.quota ?? false;

  /// Asks for the current snapshot when [supported]. Never throws. Calls made
  /// while one is in flight share its answer.
  Future<void> refresh() {
    if (_closed || !supported) return Future.value();
    return _refresh ??= _query().whenComplete(() => _refresh = null);
  }

  Future<void> _query() async {
    final updatesBefore = _updateCount;
    try {
      // The agent answers with nothing older than its last update, so the
      // answer replaces one that came in the meantime.
      _publish(await _client.quotaStatus(timeout: acpQuotaStatusTimeout));
    } on Object catch (error) {
      _diagnostics.debug(
        'acp.quota',
        'status_query_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
      // An agent that cannot tell answers with an error, for example once
      // its account signed out. What it reported since stands.
      if (error is AcpRemoteException &&
          !_closed &&
          _current != null &&
          _updateCount == updatesBefore) {
        _current = null;
        _changes.add(null);
      }
    }
  }

  /// Stops following the connection.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _updates.cancel();
    await _transport?.cancel();
    await _changes.close();
  }

  void _onUpdate(Map<String, Object?> json) {
    // Only an agent that advertised it may send this.
    if (supported && _publish(json)) _updateCount++;
  }

  /// Takes a snapshot, and returns whether [json] was one.
  bool _publish(Map<String, Object?> json) {
    if (_closed) return false;
    final next = AcpQuotaSnapshot.tryFromJson(json, receivedAt: _clock());
    if (next == null) return false;
    final previous = _current;
    // An agent may repeat itself after each turn. Rings only care for the age
    // of a snapshot by the minute, so do not rebuild anything sooner.
    if (previous != null &&
        const DeepCollectionEquality().equals(previous.pools, next.pools) &&
        next.receivedAt.difference(previous.receivedAt).abs() <
            const Duration(minutes: 1)) {
      return true;
    }
    _current = next;
    _diagnostics.debug(
      'acp.quota',
      'status_changed',
      fields: {'poolCount': next.pools.length},
    );
    _changes.add(next);
    return true;
  }

  /// Asks again once the transport is back. A query sent before it went down
  /// may still be answered, but updates sent after that answer were dropped.
  Future<void> _refreshAfterRecovery() async {
    await _refresh;
    if (!_recovering) await refresh();
  }

  void _onTransportState(MonkeyMuxAcpTransportState state) {
    switch (state.status) {
      case MonkeyMuxAcpTransportStatus.reconnecting:
        _recovering = true;
      case MonkeyMuxAcpTransportStatus.connected:
        if (!_recovering) return;
        _recovering = false;
        unawaited(_refreshAfterRecovery());
      case MonkeyMuxAcpTransportStatus.connecting:
      case MonkeyMuxAcpTransportStatus.providerExited:
      case MonkeyMuxAcpTransportStatus.failed:
      case MonkeyMuxAcpTransportStatus.closed:
      case MonkeyMuxAcpTransportStatus.heldElsewhere:
        break;
    }
  }
}
