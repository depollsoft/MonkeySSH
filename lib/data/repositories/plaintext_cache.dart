import '../security/secret_encryption_service.dart';

/// Bounded ciphertext-keyed LRU cache, invalidated across asynchronous work.
class PlaintextCache {
  /// Creates an independent cache for a repository.
  PlaintextCache(this._encryption);

  final SecretEncryptionService _encryption;
  final _entries = <String, String>{};
  final _inFlight = <String, Future<String?>>{};

  /// Changes whenever plaintext is cleared.
  int get generation => _generation;
  int _generation = 0;

  /// Number of retained plaintexts.
  int get length => _entries.length;

  /// Clears plaintext and rejects insertions from earlier operations.
  void clear() {
    _generation++;
    _entries.clear();
    _inFlight.clear();
  }

  /// Removes a stored ciphertext, if present.
  void remove(String? ciphertext) {
    _entries.remove(ciphertext);
    _inFlight.remove(ciphertext);
  }

  /// Looks up plaintext and marks a cache hit as most recently used.
  String? lookup(String ciphertext) {
    final hit = _entries.remove(ciphertext);
    if (hit != null) {
      _entries[ciphertext] = hit;
    }
    return hit;
  }

  /// Decrypts a value, retaining it only while the operation is still current.
  ///
  /// Concurrent reads of the same ciphertext in the current generation share a
  /// single in-flight decryption.
  Future<String?> decrypt(String ciphertext, int generation) {
    final hit = lookup(ciphertext);
    if (hit != null) return Future<String?>.value(hit);
    if (generation != _generation) {
      return _encryption.decryptNullable(ciphertext);
    }
    final existing = _inFlight[ciphertext];
    if (existing != null) {
      return existing;
    }
    late final Future<String?> future;
    future = _decryptAndRemember(ciphertext, generation).whenComplete(() {
      if (identical(_inFlight[ciphertext], future)) {
        _inFlight.remove(ciphertext);
      }
    });
    _inFlight[ciphertext] = future;
    return future;
  }

  Future<String?> _decryptAndRemember(String ciphertext, int generation) async {
    final plaintext = await _encryption.decryptNullable(ciphertext);
    remember(ciphertext, plaintext, generation);
    return plaintext;
  }

  /// Admits nonempty plaintext from a current decrypt, migration, or write.
  void remember(
    String? ciphertext,
    String? plaintext,
    int generation, {
    bool isWrite = false,
  }) {
    if (generation != _generation ||
        ciphertext == null ||
        ciphertext.isEmpty ||
        plaintext == null ||
        plaintext.isEmpty ||
        (isWrite && _encryption.isEncryptedValue(plaintext))) {
      return;
    }
    _entries.remove(ciphertext);
    _entries[ciphertext] = plaintext;
    while (_entries.length > 512) {
      _entries.remove(_entries.keys.first);
    }
  }
}
