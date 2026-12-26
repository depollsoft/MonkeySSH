import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/services.dart';

import 'nearby_group.dart';
import 'nearby_pro.dart';
import 'sync_snapshot.dart';

/// The listener and DNS-SD registration need a fresh LAN address.
class NearbyAddressChanged implements Exception {
  /// Requests a fresh foreground session.
  const NearbyAddressChanged();
}

/// One foreground session. Advertises only a random authenticated instance
/// name and an ephemeral TCP port. The OS may also publish its mDNS host name.
class NearbyNetwork {
  /// Opens the network for one enrollment.
  NearbyNetwork({
    required this.group,
    required this.snapshot,
    required this.accept,
    required this.onReceipt,
    required this.onError,
    BonsoirDiscovery? discovery,
    BonsoirBroadcast Function(BonsoirService)? broadcast,
    Future<InternetAddress> Function()? address,
    Future<Socket> Function(InternetAddress, int)? connect,
  }) : _discovery =
           discovery ?? BonsoirDiscovery(type: _type, printLogs: false),
       _broadcastFactory =
           broadcast ??
           ((service) => BonsoirBroadcast(service: service, printLogs: false)),
       _address = address ?? _lanAddress,
       _connectSocket =
           connect ??
           ((address, port) => Socket.connect(
             address,
             port,
             timeout: const Duration(seconds: 4),
           ));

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
  final _outbound = <String, Future<void>>{};
  final _pending = <String>{};
  final _resolving = <String>{};
  void Function()? _previewChanged;
  final _sockets = <Socket>{};
  final BonsoirDiscovery _discovery;
  final BonsoirBroadcast Function(BonsoirService) _broadcastFactory;
  final Future<InternetAddress> Function() _address;
  final Future<Socket> Function(InternetAddress, int) _connectSocket;
  final _working = <String, String>{};
  int _incoming = 0;
  bool _opening = false;

  /// Match both classic and predictable Linux Ethernet and WLAN names.
  /// The sysfs device link excludes container bridges and virtual peers.
  static bool linuxLanInterface(String name, {required bool hasDevice}) =>
      hasDevice &&
      RegExp(r'^(?:eth[0-9]+|(?:en|wl)[a-zA-Z0-9_.-]+)$').hasMatch(name);

  static Future<InternetAddress> _lanAddress() async {
    // Mobile devices can expose private cellular addresses too. Never
    // listen on all interfaces or fall back to cellular when Wi-Fi is off.
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    final windowsLan = Platform.isWindows
        ? await const MethodChannel('xyz.depollsoft.monkeyssh/nearby')
                  .invokeListMethod<int>('lanInterfaces') ??
              const <int>[]
        : null;
    for (final interface in interfaces) {
      final name = interface.name;
      final lan = Platform.isLinux
          ? linuxLanInterface(
              name,
              hasDevice: Directory('/sys/class/net/$name/device').existsSync(),
            )
          : windowsLan?.contains(interface.index) ??
                RegExp(r'^(en|eth|wlan|ap|bridge)[0-9]+$').hasMatch(name);
      if (!lan) continue;
      for (final address in interface.addresses) {
        if (_private(address)) return address;
      }
    }
    throw const SocketException('Local network unavailable');
  }

  BonsoirBroadcast? _broadcast;
  ServerSocket? _listener;
  StreamSubscription<BonsoirDiscoveryEvent>? _events;
  StreamSubscription<BonsoirBroadcastEvent>? _broadcastEvents;
  bool _closed = false;

  /// Starts listening before announcing the port.
  Future<void> start() async {
    if (_closed) return;
    _opening = true;
    try {
      await _open();
    } finally {
      _opening = false;
      if (_closed) _stopDiscovery();
    }
  }

  Future<void> _open() async {
    final address = await _address();
    if (_closed) return;
    if (!group.previewOnly) {
      await _listen(address);
      if (_closed) return;
    }
    await _discovery.initialize();
    if (_closed) return;
    _events = _discovery.eventStream!.listen(_handle, onError: onError);
    await _discovery.start();
  }

  Future<void> _listen(InternetAddress address) async {
    final listener = _listener = await ServerSocket.bind(address, 0);
    if (_closed) {
      await listener.close();
      return;
    }
    listener.listen((socket) {
      if (_closed || _incoming >= 8 || !_private(socket.remoteAddress)) {
        socket.destroy();
        return;
      }
      unawaited(_exchange(socket, _name, initiator: false));
    }, onError: onError);
    final broadcast = _broadcast = _broadcastFactory(
      BonsoirService(name: _name, type: _type, port: listener.port),
    );
    await broadcast.initialize();
    if (_closed) return;
    _broadcastEvents = broadcast.eventStream!.listen((_) {}, onError: onError);
    await broadcast.start();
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
      _working.remove(service.name);
      _resolving.remove(service.name);
      _previewChanged?.call();
    } else if (event is BonsoirDiscoveryServiceFoundEvent &&
        service.hostAddresses.isEmpty) {
      if (group.previewOnly) {
        if (_resolving.length >= 32 || !_resolving.add(service.name)) return;
        _previewChanged?.call();
      }
      unawaited(
        service.resolve(_discovery.serviceResolver).catchError((Object error) {
          if (_closed) return;
          _resolving.remove(service.name);
          onError(error);
          _previewChanged?.call();
        }),
      );
    } else if (service.hostAddresses.isNotEmpty &&
        service.port > 0 &&
        service.port <= 65535) {
      _resolving.remove(service.name);
      if (_peers.length >= 32 && !_peers.containsKey(service.name)) return;
      _peers[service.name] = service;
      if (group.previewOnly) {
        _previewChanged?.call();
      } else {
        unawaited(_connect(service));
      }
    }
  }

  /// Immediately contacts discovered members. Discovery stays active for
  /// members that appear later.
  Future<void> sync() async {
    if (_closed) return;
    if (group.previewOnly) return _sample();
    // A Wi-Fi handoff or DHCP renewal can happen without a lifecycle
    // transition. Never reuse the old network's peer addresses after it.
    InternetAddress? address;
    try {
      address = await _address();
    } on Exception {
      // Losing the interface also invalidates the current registration.
    }
    if (_closed) return;
    if (address == null || _listener?.address.address != address.address) {
      close();
      onError(const NearbyAddressChanged());
      return;
    }
    await Future.wait(_peers.values.toList().map(_connect));
  }

  // Keep discovery open through a quiet interval and all in-flight
  // connections. The controller closes this session at the overall deadline.
  Future<void> _sample() async {
    final done = Completer<void>();
    final sampled = <String>{};
    var running = 0;
    Timer? quiet;
    void pump() {
      if (done.isCompleted) return;
      if (_closed) {
        done.complete();
        return;
      }
      for (final peer in _peers.values.toList()) {
        if (running >= 4 || sampled.length >= 32) break;
        if (!sampled.add(peer.name)) continue;
        running++;
        unawaited(
          _connect(peer).whenComplete(() {
            running--;
            pump();
          }),
        );
      }
      if (running == 0 &&
          quiet == null &&
          (_resolving.isEmpty || sampled.length == 32)) {
        done.complete();
      }
    }

    void changed() {
      quiet?.cancel();
      quiet = Timer(const Duration(seconds: 2), () {
        quiet = null;
        pump();
      });
      pump();
    }

    _previewChanged = changed;
    try {
      changed();
      await done.future;
    } finally {
      _previewChanged = null;
      quiet?.cancel();
    }
  }

  Future<void> _connect(BonsoirService service) {
    if (_closed) return Future.value();
    final name = service.name;
    final current = _outbound[name];
    if (current != null) {
      _pending.add(name);
      return current;
    }
    return _outbound[name] = _drain(name);
  }

  Future<void> _drain(String name) async {
    try {
      do {
        final service = _peers[name];
        if (service == null || _closed) return;
        await _contact(service);
      } while (_pending.remove(name));
    } finally {
      unawaited(_outbound.remove(name));
      _pending.remove(name);
    }
  }

  Future<void> _contact(BonsoirService service) async {
    try {
      final candidates = <String>{
        ?_working[service.name],
        ...service.hostAddresses
            .where((raw) {
              final address = InternetAddress.tryParse(raw);
              return address != null && _private(address);
            })
            .take(4),
      };
      for (final raw in candidates.take(4)) {
        if (_closed) return;
        final address = InternetAddress.tryParse(raw);
        if (address == null || !_private(address)) continue;
        try {
          final socket = await _connectSocket(address, service.port);
          if (_closed) {
            socket.destroy();
            return;
          }
          final verified = await _exchange(
            socket,
            service.name,
            initiator: true,
          );
          if (verified && !_closed) _working[service.name] = raw;
          return;
        } on SocketException {
          continue;
        } on TimeoutException {
          if (!group.previewOnly) rethrow;
          continue;
        }
      }
      // TCP can fail while the service remains advertised. Bonjour need
      // not emit another found event. Only a lost event retires a peer.
      _working.remove(service.name);
    } on Exception catch (error) {
      if (!_closed) onError(error);
    }
  }

  Future<bool> _exchange(
    Socket socket,
    String name, {
    required bool initiator,
  }) async {
    socket.done.ignore();
    _sockets.add(socket);
    if (!initiator) _incoming++;
    var authenticated = false;
    var preview = false;
    var paused = false;
    try {
      await group.exchange(
        socket,
        initiator: initiator,
        advertisement: name,
        snapshot: snapshot,
        accept: accept,
        active: () => !_closed,
        onAuthenticated: () => authenticated = true,
        onPreview: () => preview = true,
        onPaused: () => paused = true,
        onPreviewFailure: (error) {
          if (!_closed) onError(error);
        },
      );
      if (!_closed && !preview && !paused) onReceipt();
      if (!_closed && paused && group.previewOnly) onError(const NoNearbyPro());
    } on Object catch (error) {
      // Previewing or cancelling a join must not change a member's status.
      // A lost connection only means that member didn't finish replying.
      // Authenticated schema/data errors still invalidate the whole preview.
      final interrupted = error is SocketException || error is TimeoutException;
      final report = group.previewOnly
          ? authenticated && !interrupted
          : !preview && (initiator || authenticated);
      if (!_closed && report) onError(error);
    } finally {
      _sockets.remove(socket);
      if (!initiator) _incoming--;
    }
    return authenticated;
  }

  /// Disconnect synchronously on lock or backgrounding, then release DNS-SD.
  void close() {
    if (_closed) return;
    _closed = true;
    _previewChanged?.call();
    for (final socket in _sockets) {
      socket.destroy();
    }
    _listener?.close().ignore();
    // Do not race a plugin's still pending start() with stop(). Its
    // completion path tears it down once registration has settled.
    if (!_opening) _stopDiscovery();
  }

  void _stopDiscovery() {
    _events?.cancel().ignore();
    _broadcastEvents?.cancel().ignore();
    if (_discovery.isReady) _discovery.stop().ignore();
    final broadcast = _broadcast;
    if (broadcast != null && broadcast.isReady) broadcast.stop().ignore();
  }
}
