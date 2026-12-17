import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';

import 'nearby_group.dart';
import 'sync_snapshot.dart';

/// One foreground session. Advertises only a random authenticated instance
/// name and an ephemeral TCP port, never a stable device or group identifier.
class NearbyNetwork {
  /// Opens the network for one enrollment.
  NearbyNetwork({
    required this.group,
    required this.snapshot,
    required this.accept,
    required this.onReceipt,
    required this.onError,
  });

  /// Shared secret used for service filtering and peer authentication.
  final NearbyGroup group;

  /// Reads a consistent local snapshot after authentication.
  final Future<SyncLibrary> Function() snapshot;

  /// Merges a received library.
  final Future<void> Function(SyncLibrary) accept;

  /// Reports an authenticated peer receipt.
  final void Function() onReceipt;

  /// Reports errors for presentation only.
  final void Function(Object) onError;

  static const _type = '_monkeyssh._tcp';
  late final _name = group.advertise();
  final _peers = <String, BonsoirService>{};
  final _outbound = <String>{};
  final _sockets = <Socket>{};
  final _discovery = BonsoirDiscovery(type: _type, printLogs: false);
  BonsoirBroadcast? _broadcast;
  ServerSocket? _listener;
  StreamSubscription<BonsoirDiscoveryEvent>? _events;
  StreamSubscription<BonsoirBroadcastEvent>? _broadcastEvents;
  bool _closed = false;

  /// Starts listening before announcing the port.
  Future<void> start() async {
    final listener = _listener = await ServerSocket.bind(
      InternetAddress.anyIPv4,
      0,
    );
    if (_closed) {
      await listener.close();
      return;
    }
    listener.listen((socket) {
      if (_closed || _sockets.length >= 8 || !_private(socket.remoteAddress)) {
        socket.destroy();
        return;
      }
      unawaited(_exchange(socket, _name, initiator: false));
    }, onError: onError);
    final broadcast = _broadcast = BonsoirBroadcast(
      service: BonsoirService(name: _name, type: _type, port: listener.port),
      printLogs: false,
    );
    await broadcast.initialize();
    if (_closed) return broadcast.stop();
    _broadcastEvents = broadcast.eventStream!.listen((_) {}, onError: onError);
    await broadcast.start();
    if (_closed) return;
    await _discovery.initialize();
    if (_closed) return _discovery.stop();
    _events = _discovery.eventStream!.listen(_handle, onError: onError);
    await _discovery.start();
  }

  // Ignore external destinations, even if advertised by a local participant.
  static bool _private(InternetAddress address) {
    if (address.type != InternetAddressType.IPv4) return false;
    final bytes = address.rawAddress;
    return bytes[0] == 10 ||
        (bytes[0] == 192 && bytes[1] == 168) ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        address.isLinkLocal;
  }

  void _handle(BonsoirDiscoveryEvent event) {
    final service = event.service;
    if (_closed ||
        service == null ||
        service.name == _name ||
        !group.matches(service.name)) {
      return;
    }
    if (event is BonsoirDiscoveryServiceLostEvent) {
      _peers.remove(service.name);
    } else if (event is BonsoirDiscoveryServiceFoundEvent &&
        service.hostAddresses.isEmpty) {
      unawaited(
        service.resolve(_discovery.serviceResolver).catchError(onError),
      );
    } else if (service.hostAddresses.isNotEmpty &&
        service.port > 0 &&
        service.port <= 65535) {
      if (_peers.length >= 32 && !_peers.containsKey(service.name)) return;
      _peers[service.name] = service;
      unawaited(_connect(service));
    }
  }

  /// Immediately contacts discovered members. Discovery stays active for
  /// members that appear later.
  Future<void> sync() async {
    await Future.wait(_peers.values.toList().map(_connect));
  }

  Future<void> _connect(BonsoirService service) async {
    if (_closed || !_outbound.add(service.name)) return;
    try {
      for (final raw in service.hostAddresses) {
        final address = InternetAddress.tryParse(raw);
        if (address == null || !_private(address)) continue;
        try {
          final socket = await Socket.connect(
            address,
            service.port,
            timeout: const Duration(seconds: 4),
          );
          if (_closed) {
            socket.destroy();
            return;
          }
          await _exchange(socket, service.name, initiator: true);
          return;
        } on SocketException {
          continue;
        }
      }
      if (!_closed) onError(const SocketException('Peer unreachable'));
    } finally {
      _outbound.remove(service.name);
    }
  }

  Future<void> _exchange(
    Socket socket,
    String name, {
    required bool initiator,
  }) async {
    socket.done.ignore();
    _sockets.add(socket);
    try {
      await group.exchange(
        socket,
        initiator: initiator,
        advertisement: name,
        snapshot: snapshot,
        accept: accept,
        active: () => !_closed,
      );
      if (!_closed) onReceipt();
    } on Object catch (error) {
      // Ignore unsolicited traffic, including peers without the group key.
      if (!_closed && (initiator || error is SyncConflict)) onError(error);
    } finally {
      _sockets.remove(socket);
    }
  }

  /// Disconnect synchronously on lock or backgrounding, then release DNS-SD.
  void close() {
    if (_closed) return;
    _closed = true;
    for (final socket in _sockets) {
      socket.destroy();
    }
    _listener?.close().ignore();
    _events?.cancel().ignore();
    _broadcastEvents?.cancel().ignore();
    if (_discovery.isReady) _discovery.stop().ignore();
    final broadcast = _broadcast;
    if (broadcast != null && broadcast.isReady) broadcast.stop().ignore();
  }
}
