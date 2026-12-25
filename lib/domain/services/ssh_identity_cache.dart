import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'openssh_key_generator.dart';

/// Parses SSH keys for connections and keeps the ones that have a passphrase.
///
/// Deriving the encryption key from a passphrase is slow by design, so
/// repeating it would delay every connection, reconnection and jump host. A
/// parsed key gives no more access than what `KeyRepository` already keeps in
/// memory, which is the encrypted key together with its passphrase, and it is
/// forgotten at the same moments: when the app locks and when a saved key
/// changes or is deleted. Keys without a passphrase parse quickly and are not
/// kept.
class SshIdentityCache {
  /// Creates an empty [SshIdentityCache].
  ///
  /// [parse] reads a batch of keys away from the UI isolate and returns an
  /// empty list for a key that cannot be used.
  SshIdentityCache({
    Future<List<List<SSHKeyPair>>> Function(List<(String, String?)> keys)?
    parse,
  }) : _parse = parse ?? parseOpenSshPrivateKeys;

  /// Most keys kept; the least recently used one is dropped first.
  static const maxEntries = 16;

  final Future<List<List<SSHKeyPair>>> Function(List<(String, String?)> keys)
  _parse;

  // Holds the futures, so connections that start together share one parse.
  final _entries = <(String, String?), Future<List<SSHKeyPair>>>{};

  /// Number of keys kept.
  @visibleForTesting
  int get debugLength => _entries.length;

  /// Forgets every key. A parse that is still running completes for the
  /// connection that asked for it and is not kept.
  void clear() => _entries.clear();

  /// Parses [keys], given as private key and passphrase, in order.
  ///
  /// A key that is malformed, or whose passphrase is missing or wrong, yields
  /// an empty list at its position.
  Future<List<List<SSHKeyPair>>> load(List<(String, String?)> keys) {
    final loaded = <(String, String?), Future<List<SSHKeyPair>>>{};
    final slow = <(String, String?)>[];
    final fast = <(String, String?)>[];
    for (final key in keys.toSet()) {
      final cached = _entries.remove(key);
      if (cached != null) {
        loaded[key] = _entries[key] = cached;
      } else {
        ((key.$2?.isEmpty ?? true) ? fast : slow).add(key);
      }
    }

    void parse(List<(String, String?)> batch, {required bool keep}) {
      final parsed = _parse(batch);
      for (final (index, key) in batch.indexed) {
        final identities = parsed.then((results) => results[index]);
        loaded[key] = identities;
        if (!keep) continue;
        _entries[key] = identities;
        identities.then<void>(
          (_) {},
          onError: (Object _, StackTrace _) {
            if (identical(_entries[key], identities)) _entries.remove(key);
          },
        );
      }
    }

    if (fast.isNotEmpty) parse(fast, keep: false);
    // Each derivation keeps one core busy, so spread them over half the cores
    // and leave the rest to the interface.
    final workers = min(slow.length, max(1, Platform.numberOfProcessors ~/ 2));
    for (var worker = 0; worker < workers; worker++) {
      parse([
        for (var i = worker; i < slow.length; i += workers) slow[i],
      ], keep: true);
    }
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    return Future.wait([for (final key in keys) loaded[key]!]);
  }
}

/// Provider for the app's [SshIdentityCache].
final sshIdentityCacheProvider = Provider<SshIdentityCache>(
  (ref) => SshIdentityCache(),
);
