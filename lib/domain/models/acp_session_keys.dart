import 'dart:convert';

import 'package:flutter/foundation.dart';

/// Stable identity of a persistent remote MonkeyMux ACP bridge on one host.
///
/// A bridge is uniquely identified by the host it runs on plus the opaque
/// bridge UUID allocated by the remote helper.
@immutable
final class AcpBridgeKey {
  /// Creates a bridge key.
  const AcpBridgeKey({required this.hostId, required this.bridgeId});

  /// Saved host running the bridge.
  final int hostId;

  /// Opaque remote bridge identifier.
  final String bridgeId;

  /// Canonical string form.
  String get value => jsonEncode(<Object?>['bridge', hostId, bridgeId]);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpBridgeKey &&
          hostId == other.hostId &&
          bridgeId == other.bridgeId;

  @override
  int get hashCode => Object.hash(hostId, bridgeId);

  @override
  String toString() => 'AcpBridgeKey(host: $hostId)';
}

/// Stable composite identity of one live ACP session.
///
/// The key is a deterministic, injective function of the host, provider,
/// bridge, and remote ACP session identifier. Its [value] is the canonical
/// string used by the concurrency policy, recent-session persistence, and
/// diagnostics. It never contains transcript content.
@immutable
final class AcpSessionKey {
  const AcpSessionKey._(
    this.hostId,
    this.providerId,
    this.bridgeId,
    this.acpSessionId,
  );

  /// Creates a session key.
  factory AcpSessionKey.of({
    required int hostId,
    required String providerId,
    required String bridgeId,
    required String acpSessionId,
  }) => AcpSessionKey._(hostId, providerId, bridgeId, acpSessionId);

  /// Saved host running the provider.
  final int hostId;

  /// Provider definition backing the session.
  final String providerId;

  /// Opaque remote bridge identifier hosting the provider process.
  final String bridgeId;

  /// Remote ACP session identifier.
  final String acpSessionId;

  /// Bridge key convenience accessor.
  AcpBridgeKey get bridge => AcpBridgeKey(hostId: hostId, bridgeId: bridgeId);

  /// Canonical, content-free string form.
  ///
  /// Built with a JSON array so the four components can never collide even
  /// when an identifier happens to contain a separator character.
  String get value =>
      jsonEncode(<Object?>[hostId, providerId, bridgeId, acpSessionId]);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionKey &&
          hostId == other.hostId &&
          providerId == other.providerId &&
          bridgeId == other.bridgeId &&
          acpSessionId == other.acpSessionId;

  @override
  int get hashCode => Object.hash(hostId, providerId, bridgeId, acpSessionId);

  @override
  String toString() => 'AcpSessionKey(host: $hostId, provider: $providerId)';
}
