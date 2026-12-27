import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography/cryptography.dart';

import '../models/host_project.dart';

/// Each installation has one writer ID. Each snapshot includes explicit deletion
/// markers. Wall clocks never participate in ordering changes.
typedef SyncLibrary = Map<String, SyncRecord>;

/// Per-installation counters for a single record or field.
typedef SyncVersion = Map<String, int>;

/// Portable record fields keyed by column name.
typedef SyncFields = Map<String, dynamic>;

bool _covers(SyncVersion a, SyncVersion b) =>
    b.entries.every((entry) => (a[entry.key] ?? 0) >= entry.value);

SyncVersion _join(Iterable<SyncVersion> versions) {
  final result = <String, int>{};
  for (final version in versions) {
    for (final entry in version.entries) {
      if ((result[entry.key] ?? 0) < entry.value) {
        result[entry.key] = entry.value;
      }
    }
  }
  return result;
}

// Never splice a password onto a different destination, a passphrase onto
// different key material, or a cached command onto another snippet. All other
// columns (including the label, notes and favorite flag) merge separately.
String _unit(String kind, String column) => switch ((kind, column)) {
  (
    'host',
    'hostname' || 'port' || 'username' || 'jumpHostId' || 'password' || 'keyId',
  ) =>
    'connection',
  (
    'host',
    'autoConnectCommand' ||
        'autoConnectSnippetId' ||
        'tmuxSessionName' ||
        'tmuxWorkingDirectory' ||
        'projectDirectories' ||
        'remoteMuxBackend',
  ) =>
    'startup',
  (
    'key',
    'keyType' || 'publicKey' || 'privateKey' || 'passphrase' || 'fingerprint',
  ) =>
    'identity',
  (
    'forward',
    'forwardType' ||
        'hostId' ||
        'remoteHost' ||
        'remotePort' ||
        'localHost' ||
        'localPort',
  ) =>
    'route',
  _ => column,
};

Map<String, SyncFields> _parts(String id, SyncFields row) {
  final kind = id.split(':').first;
  final parts = <String, SyncFields>{};
  for (final entry in row.entries) {
    (parts[_unit(kind, entry.key)] ??= {})[entry.key] = entry.value;
  }
  return parts;
}

String _digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

/// An absent project list hashes exactly like the previous sync schema.
/// Upgrading alone must not count as a startup edit on every paired device.
String syncRowHash(SyncFields row) => _digest(
  row.containsKey('projectDirectories') && row['projectDirectories'] == null
      ? (Map<String, dynamic>.of(row)..remove('projectDirectories'))
      : row,
);

/// Fingerprints for detecting local edits without persisting a second copy
/// of passwords or private keys. Stored inside encrypted device metadata.
Map<String, String> syncFieldHashes(String id, SyncFields row) =>
    _parts(id, row).map((key, fields) => MapEntry(key, syncRowHash(fields)));

/// A portable record. The whole-record version orders deletions against
/// edits. Each independently editable field also retains its own history.
class SyncRecord {
  /// Creates a value with its causal history.
  const SyncRecord(this.version, this.value, {this.fields = const {}});

  /// Parses a record from authenticated storage.
  factory SyncRecord.fromJson(Map<String, dynamic> json) {
    final version = Map<String, int>.from(json['version'] as Map);
    if (version.isEmpty ||
        version.values.any((counter) => counter < 1) ||
        !json.containsKey('value')) {
      throw const FormatException('Invalid record version');
    }
    return SyncRecord(
      version,
      json['value'] as SyncFields?,
      fields: _readFields(json['fields'], version),
    );
  }

  /// Compares the latest row with local metadata. A legacy baseline with
  /// only a row hash has no evidence about which fields changed, so its
  /// first unsynced edit conservatively advances the entire row.
  factory SyncRecord.capture({
    required String id,
    required SyncFields value,
    required SyncFields? baseline,
    required String writer,
    required int counter,
  }) {
    final prior = (baseline?['v'] as Map?)?.cast<String, int>() ?? {};
    final clocks = _readFields(baseline?['fields'], prior);
    if (baseline?['hash'] == syncRowHash(value)) {
      return SyncRecord(prior, value, fields: clocks);
    }
    final version = {...prior, writer: counter};
    final stored = baseline?['hashes'] as Map?;
    if (stored == null) return SyncRecord(version, value);
    final fields = <String, SyncVersion>{};
    for (final entry in syncFieldHashes(id, value).entries) {
      final clock = clocks[entry.key] ?? prior;
      final current = stored[entry.key] == entry.value
          ? clock
          : {...clock, writer: counter};
      if (!_covers(current, version)) fields[entry.key] = current;
    }
    return SyncRecord(version, value, fields: fields);
  }

  static Map<String, SyncVersion> _readFields(
    Object? raw,
    SyncVersion version,
  ) {
    if (raw == null) return const {};
    return (raw as SyncFields).map((key, v) {
      final clock = Map<String, int>.from(v as Map);
      if (clock.isEmpty ||
          clock.values.any((n) => n < 1) ||
          !_covers(version, clock)) {
        throw const FormatException('Invalid field version');
      }
      return MapEntry(key, clock);
    });
  }

  /// Per-writer counters across the whole record.
  final SyncVersion version;

  /// Histories different from the whole-record version. Older snapshots
  /// omit these, so their fields inherit the whole-record version.
  final Map<String, SyncVersion> fields;

  /// Portable fields with stable IDs. Null denotes a deletion.
  final SyncFields? value;

  /// Serializes for encrypted storage.
  Map<String, dynamic> toJson() => {
    'version': version,
    'value': value,
    if (fields.isNotEmpty) 'fields': fields,
  };

  /// A dependency repair can change a single reference and its related
  /// fields. Preserve edits to everything else, including their clocks.
  SyncRecord repair(
    String id,
    String column,
    SyncFields? fallback,
    String writer,
    int counter,
  ) {
    final next = {...version, writer: counter};
    if (fallback == null) return SyncRecord(next, null);
    final unit = _unit(id.split(':').first, column);
    return SyncRecord(
      next,
      {...value!, ..._parts(id, fallback)[unit]!},
      fields: {
        for (final key in _parts(id, value!).keys)
          if (key != unit) key: fields[key] ?? version,
      },
    );
  }
}

/// A user decision is needed for concurrent edits to one record.
class SyncConflict implements Exception {
  /// Creates a conflict with choices keyed by the exact versions reviewed.
  const SyncConflict(
    this.id,
    this.choices, {
    this.explanation,
    this.localOnly = false,
    this.requiredVersions = const {},
  });

  /// Whether this conflict is resolved by re-reading the local library alone.
  final bool localOnly;

  /// Versions involved in this particular dispute. Seeing the same record
  /// on a stale third device cannot prove the disputed edits were combined.
  final Map<String, SyncVersion> requiredVersions;

  /// Whether a successful exchange has incorporated every disputed edit.
  bool resolvedBy(SyncLibrary library) =>
      requiredVersions.isNotEmpty &&
      requiredVersions.entries.every(
        (e) => _covers(library[e.key]?.version ?? const {}, e.value),
      );

  /// Describes the conflict without revealing secrets.
  final String? explanation;

  /// Identifies one decision, including its field or dependency edge.
  final String id;

  /// The library record that the decision concerns.
  String get recordId => id.split('/').first;

  /// Display labels. Never send these to diagnostics.
  final Map<String, String> choices;
}

typedef _Candidate = ({SyncRecord record, SyncVersion clock, SyncFields? data});

List<_Candidate> _latest(List<_Candidate> copies) => copies
    .where(
      (item) => !copies.any(
        (other) =>
            _covers(other.clock, item.clock) &&
            !_covers(item.clock, other.clock),
      ),
    )
    .toList();

Iterable<String> _projectPreview(String data) sync* {
  String describe(ProjectThemes themes) => [
    if (themes.light case final id?) 'Light · $id',
    if (themes.dark case final id?) 'Dark · $id',
  ].join(' · ');
  final settings = decodeHostProjectSettings(data);
  if (settings.primary != inheritHostThemes) {
    yield 'Default project · ${describe(settings.primary)}';
  }
  for (final project in settings.entries) {
    yield [
      project.name,
      project.directory,
      if (project.themes != inheritHostThemes) describe(project.themes),
    ].join(' · ');
  }
}

_Candidate _choose(
  String id,
  List<_Candidate> candidates,
  SyncRecord? local,
  String? decision,
) {
  // Bind the choice to the exact values and versions in dispute. Unrelated
  // edits don't invalidate it, but a new edit to this field always does.
  final digest = _digest([
    id,
    for (final c in candidates) [c.clock, c.data],
  ]);
  final differences = candidates
      .expand((c) => c.data?.keys ?? const <String>[])
      .toSet()
      .where(
        (field) => candidates.any(
          (c) => c.data?[field] != candidates.first.data?[field],
        ),
      )
      .toList();
  String fieldName(String field) =>
      field.replaceAllMapped(RegExp('[A-Z]'), (m) => ' ${m[0]!.toLowerCase()}');
  // Keep credentials, private key data and opaque references out of UI
  // strings. New columns have to opt in before they can be previewed.
  const preview = {
    'notes',
    'description',
    'command',
    'autoConnectCommand',
    'hostname',
    'username',
    'port',
    'tags',
    'isFavorite',
    'color',
    'sortOrder',
    'icon',
    'tmuxSessionName',
    'tmuxWorkingDirectory',
    'projectDirectories',
    'remoteMuxBackend',
    'forwardType',
    'localHost',
    'localPort',
    'remoteHost',
    'remotePort',
    'terminalFontFamily',
    'terminalThemeLightId',
    'terminalThemeDarkId',
  };
  final choices = <String, String>{};
  for (final (index, candidate) in candidates.indexed) {
    final token = '$digest-$index';
    if (decision == token) return candidate;
    final origin = identical(candidate.record, local)
        ? 'This device'
        : 'Paired device';
    final row = candidate.record.value;
    final label = row == null ? 'Deleted' : row['label'] ?? row['name'];
    choices[token] = [
      '$origin · $label',
      if (row != null)
        for (final field in differences.where(preview.contains))
          if (field == 'projectDirectories' && row[field] != null)
            ..._projectPreview(row[field] as String)
          else
            '${fieldName(field)} — ${row[field] == null ? 'Cleared' : jsonEncode(row[field])}',
    ].join('\n');
  }
  final differing = differences.map(fieldName);
  throw SyncConflict(
    id,
    choices,
    requiredVersions: {
      id.split('/').first: _join(candidates.map((c) => c.record.version)),
    },
    explanation: candidates.any((c) => c.data == null)
        ? 'One device deleted this item while another edited it.'
        : 'Choose which version to use for ${differing.join(', ')}. Other independent edits will be kept.',
  );
}

/// Discard superseded records before considering concurrent edits. A third
/// device may already have reconciled two older copies.
SyncLibrary mergeSyncLibraries(
  List<SyncLibrary> copies, {
  required String writer,
  required int counter,
  required Map<String, String> decisions,
}) {
  const equal = DeepCollectionEquality();
  final merged = <String, SyncRecord>{};
  for (final id in copies.expand((copy) => copy.keys).toSet()) {
    final latest = _latest([
      for (final copy in copies)
        if (copy[id] case final record?)
          (record: record, clock: record.version, data: record.value),
    ]);
    if (latest.length == 1) {
      merged[id] = latest.single.record;
      continue;
    }
    final version = _join(latest.map((c) => c.clock));
    if (latest.any((c) => c.data == null)) {
      if (latest.every((c) => c.data == null)) {
        merged[id] = SyncRecord(version, null);
      } else {
        final winner = _choose(id, latest, copies.first[id], decisions[id]);
        merged[id] = SyncRecord({...version, writer: counter}, winner.data);
      }
      continue;
    }

    final row = {...latest.first.data!};
    final parts = [for (final c in latest) _parts(id, c.data!)];
    if (latest.any(
      (candidate) => !const SetEquality<String>().equals(
        candidate.data!.keys.toSet(),
        row.keys.toSet(),
      ),
    )) {
      throw const SyncSchemaMismatch();
    }
    final clocks = <String, SyncVersion>{};
    for (final unit in parts.first.keys) {
      final candidates = _latest([
        for (final (index, c) in latest.indexed)
          (
            record: c.record,
            clock: c.record.fields[unit] ?? c.clock,
            data: parts[index][unit]!,
          ),
      ]);
      final clock = _join(candidates.map((c) => c.clock));
      var chosen = candidates.first;
      if (candidates.any((c) => !equal.equals(chosen.data, c.data))) {
        final issue = '$id/$unit';
        chosen = _choose(issue, candidates, copies.first[id], decisions[issue]);
        clock[writer] = counter;
        version[writer] = counter;
      }
      row.addAll(chosen.data!);
      clocks[unit] = clock;
    }
    clocks.removeWhere((_, clock) => _covers(clock, version));
    merged[id] = SyncRecord(version, row, fields: clocks);
  }
  return merged;
}

/// The peer uses a different set of portable fields or record types.
class SyncSchemaMismatch implements Exception {
  /// Creates the error.
  const SyncSchemaMismatch();
}

/// A whole-library frame would exceed the protocol limit.
class SyncSizeLimitExceeded implements Exception {
  /// Creates the error.
  const SyncSizeLimitExceeded();
}

/// AES-GCM framing for a single authenticated device exchange.
class SyncCipher {
  /// Creates a cipher for one ephemeral session.
  SyncCipher(this._key);

  final SecretKey _key;
  final _algorithm = AesGcm.with256bits();

  /// Maximum length accepted by both readers and writers.
  static const maxBytes = 5 * 1024 * 1024;

  /// Refuse to join with a library that cannot fit in the next exchange.
  static void checkSize(SyncLibrary library) {
    _encode(library);
  }

  static Uint8List _encode(SyncFields message) {
    final clear = utf8.encode(jsonEncode(message));
    if (clear.length + 28 > maxBytes) throw const SyncSizeLimitExceeded();
    return clear;
  }

  /// Encrypts a complete revision with a fresh nonce.
  Future<Uint8List> seal(String name, SyncLibrary records) =>
      sealMessage(name, records);

  /// Seals a protocol message, including the authenticated schema negotiation.
  Future<Uint8List> sealMessage(
    String name,
    Map<String, dynamic> message,
  ) async {
    final clear = _encode(message);
    final box = await _algorithm.encrypt(
      clear,
      secretKey: _key,
      aad: utf8.encode(name),
    );
    return box.concatenation();
  }

  /// Authenticates the direction and step before returning any data.
  Future<SyncLibrary> open(String name, Uint8List bytes) async =>
      decodeLibrary(await openMessage(name, bytes));

  /// Opens one frame. Schema information is trusted only after authentication.
  Future<SyncFields> openMessage(String name, Uint8List bytes) async {
    if (bytes.length > maxBytes) throw const SyncSizeLimitExceeded();
    if (bytes.length < 28) {
      throw const FormatException('Invalid backup size');
    }
    final clear = await _algorithm.decrypt(
      SecretBox.fromConcatenation(bytes, nonceLength: 12, macLength: 16),
      secretKey: _key,
      aad: utf8.encode(name),
    );
    final payload = jsonDecode(utf8.decode(clear));
    if (payload is! SyncFields) {
      throw const FormatException('Invalid sync message');
    }
    return payload;
  }

  /// Reads the authenticated records from a peer.
  static SyncLibrary decodeLibrary(SyncFields records) {
    try {
      return records.map(
        (id, record) => MapEntry(id, SyncRecord.fromJson(record as SyncFields)),
      );
    } on Object catch (error) {
      if (error is! TypeError) rethrow;
      throw const FormatException('Malformed library records');
    }
  }
}
