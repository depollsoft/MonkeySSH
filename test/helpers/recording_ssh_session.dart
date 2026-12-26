import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/port_forward_browser_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import 'test_fixtures.dart';

/// Records the port forwards it is asked to start and stop, and lists the
/// started ones as active tunnels without opening a socket.
class RecordingSshSession extends SshSession {
  /// Creates a session whose [changes] close after the test.
  RecordingSshSession({
    super.connectionId = 7,
    super.hostId = 10,
    this.startSucceeds = true,
    this.replaceGate,
  }) : super(
         client: ClosableMockSshClient(),
         config: const SshConnectionConfig(
           hostname: 'example.com',
           port: 22,
           username: 'user',
         ),
       ) {
    addTearDown(changes.close);
  }

  /// Whether local and remote starts succeed.
  final bool startSucceeds;

  /// Holds a replacement until it completes.
  final Completer<void>? replaceGate;

  /// Makes stops fail and leave the tunnel up.
  bool failStop = false;

  /// The running tunnels by port forward ID.
  final tunnels = <int, ActiveTunnelInfo>{};

  /// Sends the [portForwardChanges] events.
  final changes = StreamController<void>.broadcast();

  /// IDs of all forwards in the order they were started.
  final starts = <int>[];

  /// IDs of the started local forwards.
  final localStarts = <int>[];

  /// IDs of the started remote forwards.
  final remoteStarts = <int>[];

  /// IDs of the stopped forwards.
  final stops = <int>[];

  @override
  List<ActiveTunnelInfo> get activeTunnels => tunnels.values.toList();

  @override
  Stream<void> get portForwardChanges => changes.stream;

  bool _start(ActiveTunnelInfo tunnel) {
    starts.add(tunnel.portForwardId);
    if (!startSucceeds) return false;
    tunnels[tunnel.portForwardId] = tunnel;
    changes.add(null);
    return true;
  }

  @override
  Future<bool> startLocalForward({
    required int portForwardId,
    required String localHost,
    required int localPort,
    required String remoteHost,
    required int remotePort,
  }) async {
    localStarts.add(portForwardId);
    return _start(
      ActiveTunnelInfo(
        portForwardId: portForwardId,
        localHost: localHost,
        localPort: localPort,
        browserHost: portForwardBrowserHostForPortForwardId(portForwardId),
        browserPort: localPort,
        remoteHost: remoteHost,
        remotePort: remotePort,
        isLocal: true,
      ),
    );
  }

  @override
  Future<bool> startRemoteForward({
    required int portForwardId,
    required String remoteHost,
    required int remotePort,
    required String localHost,
    required int localPort,
  }) async {
    remoteStarts.add(portForwardId);
    return _start(
      ActiveTunnelInfo(
        portForwardId: portForwardId,
        localHost: localHost,
        localPort: localPort,
        remoteHost: remoteHost,
        remotePort: remotePort,
        isLocal: false,
      ),
    );
  }

  @override
  Future<bool> startDynamicForward({
    required int portForwardId,
    required int localPort,
  }) async => _start(
    ActiveTunnelInfo(
      portForwardId: portForwardId,
      localHost: '127.0.0.1',
      localPort: localPort == 0 ? 41080 : localPort,
      remoteHost: '',
      remotePort: 0,
      isLocal: true,
      isDynamic: true,
    ),
  );

  @override
  Future<void> stopForward(int portForwardId) async {
    stops.add(portForwardId);
    if (failStop) throw StateError('close failed');
    if (tunnels.remove(portForwardId) != null) changes.add(null);
  }

  @override
  Future<bool> replacePortForward(PortForward portForward) async {
    await replaceGate?.future;
    await stopForward(portForward.id);
    return startPortForward(portForward);
  }
}
