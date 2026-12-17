import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography/cryptography.dart';

/// Each installation has one writer ID. Each snapshot includes explicit deletion
/// markers. Wall clocks never participate in ordering changes.
typedef SyncLibrary = Map<String, SyncRecord>;

/// A portable record with a counter for each writer whose changes it includes.
class SyncRecord {
  /// Creates a value with its causal history.
  const SyncRecord(this.version, this.value);

  /// Parses a record from authenticated storage.
  factory SyncRecord.fromJson(Map<String, dynamic> json) {
    final version = Map<String, int>.from(json['version'] as Map);
    if (version.isEmpty ||
        version.values.any((counter) => counter < 1) ||
        !json.containsKey('value')) {
      throw const FormatException('Invalid record version');
    }
    return SyncRecord(version, json['value'] as Map<String, dynamic>?);
  }

  /// Per-writer counters.
  final Map<String, int> version;

  /// Portable fields with stable IDs. Null denotes a deletion.
  final Map<String, dynamic>? value;

  /// Serializes for encrypted storage.
  Map<String, dynamic> toJson() => {'version': version, 'value': value};

  /// Whether this record includes every edit in [other].
  bool covers(SyncRecord other) => other.version.entries.every(
    (entry) => (version[entry.key] ?? 0) >= entry.value,
  );
}

/// A user decision is needed for concurrent edits to one record.
class SyncConflict implements Exception {
  /// Creates a conflict with choices keyed by the exact versions reviewed.
  const SyncConflict(this.id, this.choices, {this.explanation});

  /// Describes the conflict without revealing secrets.
  final String? explanation;

  /// Stable record identifier.
  final String id;

  /// Display labels. Never send these to diagnostics.
  final Map<String, String> choices;
}

/// Merge all copies at once. A third device may already have reconciled two
/// concurrent edits, so discard superseded versions before asking the user.
SyncLibrary mergeSyncLibraries(
  List<SyncLibrary> copies, {
  required String writer,
  required int counter,
  required Map<String, String> decisions,
}) {
  const equal = DeepCollectionEquality();
  final merged = <String, SyncRecord>{};
  for (final id in copies.expand((copy) => copy.keys).toSet()) {
    final records = [for (final copy in copies) ?copy[id]];
    final latest = records
        .where(
          (record) => !records.any(
            (other) => other.covers(record) && !record.covers(other),
          ),
        )
        .toList();
    final version = <String, int>{};
    for (final record in latest) {
      for (final entry in record.version.entries) {
        if ((version[entry.key] ?? 0) < entry.value) {
          version[entry.key] = entry.value;
        }
      }
    }
    var selected = latest.first;
    if (latest.any((record) => !equal.equals(record.value, selected.value))) {
      // Bind the decision to all candidates, so a new edit arriving while
      // the prompt is open cannot be silently discarded.
      final choices = <String, String>{};
      final digest = sha256.convert(utf8.encode(jsonEncode(latest)));
      SyncRecord? choice;
      for (final (index, record) in latest.indexed) {
        final token = '$digest-$index';
        final origin = identical(record, copies.first[id])
            ? 'This device'
            : 'Paired device';
        final row = record.value;
        final label = row == null ? 'Deleted' : row['label'] ?? row['name'];
        choices[token] = '$origin · $label';
        if (decisions[id] == token) choice = record;
      }
      if (choice == null) {
        final fields = latest
            .expand((record) => record.value?.keys ?? const <String>[])
            .toSet();
        final differing = fields
            .where(
              (field) => latest.any(
                (record) => record.value?[field] != selected.value?[field],
              ),
            )
            .map(
              (field) => field.replaceAllMapped(
                RegExp('[A-Z]'),
                (m) => ' ${m[0]!.toLowerCase()}',
              ),
            );
        throw SyncConflict(
          id,
          choices,
          explanation: latest.any((r) => r.value == null)
              ? 'One device deleted this item while another edited it.'
              : 'These fields differ on your devices — ${differing.join(', ')}.',
        );
      }
      selected = choice;
      version[writer] = counter;
    }
    merged[id] = SyncRecord(version, selected.value);
  }
  return merged;
}

/// AES-GCM framing for a single authenticated device exchange.
class SyncCipher {
  /// Creates a cipher for one ephemeral session.
  SyncCipher(this._key);

  final SecretKey _key;
  final _algorithm = AesGcm.with256bits();

  /// Maximum length accepted by both readers and writers.
  static const maxBytes = 5 * 1024 * 1024;

  /// Encrypts a complete revision with a fresh nonce.
  Future<Uint8List> seal(String name, SyncLibrary records) async {
    final box = await _algorithm.encrypt(
      utf8.encode(jsonEncode(records)),
      secretKey: _key,
      aad: utf8.encode(name),
    );
    final bytes = box.concatenation();
    if (bytes.length > maxBytes) {
      throw const FormatException('Backup too large');
    }
    return bytes;
  }

  /// Authenticates the direction and step before returning any data.
  Future<SyncLibrary> open(String name, Uint8List bytes) async {
    if (bytes.length < 28 || bytes.length > maxBytes) {
      throw const FormatException('Invalid backup size');
    }
    final clear = await _algorithm.decrypt(
      SecretBox.fromConcatenation(bytes, nonceLength: 12, macLength: 16),
      secretKey: _key,
      aad: utf8.encode(name),
    );
    return decodeLibrary(
      jsonDecode(utf8.decode(clear)) as Map<String, dynamic>,
    );
  }

  /// Reads the authenticated records from a peer.
  static SyncLibrary decodeLibrary(Map<String, dynamic> records) => records.map(
    (id, record) =>
        MapEntry(id, SyncRecord.fromJson(record as Map<String, dynamic>)),
  );
}
