import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'diagnostics_log_service.dart';
import 'user_engagement.dart';

/// The pauses before new attempts to bring back a host that cannot be reached.
/// A phone often needs a moment to join a network again.
const lostConnectionRetryDelays = [
  Duration(seconds: 3),
  Duration(seconds: 10),
  Duration(seconds: 30),
  Duration(minutes: 1),
];

/// Lists the network interfaces of this device, without link-local addresses.
/// Loopback is always there, so an empty list means that they cannot be read.
final networkInterfacesProvider =
    Provider<Future<List<NetworkInterface>> Function()>(
      (_) =>
          () => NetworkInterface.list(includeLoopback: true),
    );

/// Times the attempts to bring back one host that cannot be reached.
///
/// The pauses are [lostConnectionRetryDelays]. When this device joins a
/// network, the pause ends at once and the next ones start over, as failures
/// from before say nothing about the host. While the device has no network,
/// the attempts go on, but rarely.
class LostConnectionRetry {
  /// Creates the pauses for one host, with [networkInterfacesProvider]'s value.
  LostConnectionRetry(this._listInterfaces);

  final Future<List<NetworkInterface>> Function() _listInterfaces;

  /// How often the addresses are read during a pause. Reading them sends
  /// nothing, so it does not wake the radio.
  static const _interval = Duration(seconds: 2);

  /// The pause without a network after the last of the usual ones.
  static const _offlinePause = Duration(minutes: 5);

  /// Interfaces of VPNs. They keep their addresses without a network below.
  static final _vpn = RegExp(
    '^(utun|ipsec|tun|wg|tailscale)',
    caseSensitive: false,
  );

  int _pauses = 0;
  Timer? _pause;
  EngagementTimer? _watch;

  /// The networks when the addresses were last read.
  Set<String>? _networks;
  bool _isOffline = false;

  /// Whether a pause runs.
  bool get isWaiting => _pause != null;

  /// Calls [onRetry] when it is time for the next attempt. Returns false when
  /// there have been enough.
  bool schedule(VoidCallback onRetry) {
    cancel();
    final hasMore = _pauses < lostConnectionRetryDelays.length;
    if (!hasMore && !_isOffline) return false;
    void retry() {
      cancel();
      onRetry();
    }

    _pause = Timer(
      hasMore ? lostConnectionRetryDelays[_pauses++] : _offlinePause,
      retry,
    );
    _watch = EngagementTimer(
      interval: _interval,
      onTick: () => unawaited(_readAddresses(retry)),
    );
    // Otherwise the first read of this pause also notices a network that came
    // back during the attempt.
    if (_networks == null) unawaited(_readAddresses(retry));
    return true;
  }

  /// Ends the pause without an attempt.
  void cancel() {
    _pause?.cancel();
    _pause = null;
    _watch?.cancel();
    _watch = null;
  }

  /// Ends the pause without an attempt and begins a new round.
  void reset() {
    cancel();
    _pauses = 0;
    _networks = null;
    _isOffline = false;
  }

  Future<void> _readAddresses(VoidCallback retry) async {
    final watch = _watch;
    var interfaces = const <NetworkInterface>[];
    try {
      interfaces = await _listInterfaces();
    } on Object {
      // The same as an empty list: nothing is known.
    }
    if (watch == null || !identical(watch, _watch)) return;
    if (interfaces.isEmpty) {
      _isOffline = false;
      return;
    }
    final before = _networks;
    final now = _networks = {
      for (final interface in interfaces)
        for (final address in interface.addresses)
          if (!address.isLoopback) _networkOf(address),
    };
    _isOffline = interfaces.every(
      (interface) =>
          _vpn.hasMatch(interface.name) ||
          interface.addresses.every((address) => address.isLoopback),
    );
    if (before == null || _isOffline || setEquals(before, now)) return;
    DiagnosticsLogService.instance.info('ssh.connect', 'network_changed');
    _pauses = 0;
    retry();
  }

  /// Phones regularly change the second half of their IPv6 addresses, so only
  /// the first half says which network it is.
  static String _networkOf(InternetAddress address) =>
      address.type == InternetAddressType.IPv6
      ? address.rawAddress.take(8).join('.')
      : address.address;
}
