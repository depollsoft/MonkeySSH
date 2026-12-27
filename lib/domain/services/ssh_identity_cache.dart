import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'auth_service.dart';
import 'openssh_key_generator.dart';

/// Short-lived connection identities for an authenticated foreground app.
///
/// Clearing removes the cache's references, including its key text and
/// passphrase. Live connections own their signing keys separately.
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

  /// Upper bound on one foreground cache lifetime. Hits never extend it.
  static const lifetime = Duration(minutes: 5);

  bool _locked = false;
  final _age = Stopwatch();
  Timer? _expiry;

  /// Follows the app lock. Locking forgets every key, and connections
  /// that start or continue while the app is locked parse without keeping.
  void setLocked({required bool locked}) {
    _locked = locked;
    if (locked) clear();
  }

  /// Number of keys kept.
  @visibleForTesting
  int get debugLength => _entries.length;

  /// Forgets every key. A parse that is still running completes for the
  /// connection that asked for it and is not kept.
  void clear() {
    _entries.clear();
    _expiry?.cancel();
    _expiry = null;
    _age
      ..stop()
      ..reset();
  }

  /// Parses [keys], given as private key and passphrase, in order.
  ///
  /// A key that is malformed, or whose passphrase is missing or wrong, yields
  /// an empty list at its position.
  Future<List<List<SSHKeyPair>>> load(List<(String, String?)> keys) {
    if (_age.elapsed >= lifetime) clear();
    final loaded = <(String, String?), Future<List<SSHKeyPair>>>{};
    final uncached = <(String, String?)>[];
    for (final key in keys.toSet()) {
      final cached = _entries.remove(key);
      if (cached != null) {
        loaded[key] = _entries[key] = cached;
      } else {
        uncached.add(key);
      }
    }

    if (uncached.isNotEmpty) {
      final parsed = _parse(uncached);
      for (final (index, key) in uncached.indexed) {
        final identities = parsed.then((results) => results[index]);
        loaded[key] = identities;
        if (_locked || (key.$2?.isEmpty ?? true)) continue;
        _entries[key] = identities;
        void discard() {
          if (!identical(_entries[key], identities)) return;
          _entries.remove(key);
          if (_entries.isEmpty) clear();
        }

        // Never retain an invalid passphrase, or evict a newer parse
        // because an earlier one completed after clear().
        unawaited(
          identities.then<void>((result) {
            if (result.isEmpty) discard();
          }, onError: (Object _, StackTrace _) => discard()),
        );
      }
    }
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    if (_entries.isNotEmpty && _expiry == null) {
      _age.start();
      _expiry = Timer(lifetime, clear);
    }
    return Future.wait([for (final key in keys) loaded[key]!]);
  }
}

class _CacheLifecycle with WidgetsBindingObserver {
  _CacheLifecycle(this.cache, this.lifecycle);

  final SshIdentityCache cache;
  AppLifecycleState? lifecycle;
  AuthState auth = AuthState.unknown;

  void sync() {
    cache.setLocked(
      locked:
          auth != AuthState.unlocked || lifecycle != AppLifecycleState.resumed,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    lifecycle = state;
    sync();
  }

  @override
  void didHaveMemoryPressure() => cache.clear();
}

/// Retain signing identities only after authentication and only while active.
final sshIdentityCacheProvider = Provider<SshIdentityCache>((ref) {
  final cache = SshIdentityCache();
  final binding = WidgetsBinding.instance;
  final observer = _CacheLifecycle(cache, binding.lifecycleState);
  binding.addObserver(observer);
  ref
    ..onDispose(() {
      binding.removeObserver(observer);
      cache.setLocked(locked: true);
    })
    ..listen<AuthState>(authStateProvider, (_, next) {
      observer
        ..auth = next
        ..sync();
    }, fireImmediately: true);
  return cache;
});
