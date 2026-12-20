import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../services/sync_snapshot.dart';

/// What to keep when an installation joins an existing group.
enum InitialSyncMode {
  /// Combine exact matches and keep all other items.
  merge,

  /// Replace the reviewed group records with this device's records.
  thisDevice,

  /// Replace only this device's synced library.
  group,
}

// Discovery order, SQL row order and map order are not edits.
List<int> _canonicalBytes(List<Object> values) {
  Object? canonical(Object? value) => switch (value) {
    SyncRecord record => canonical(record.toJson()),
    Map<String, dynamic> map => SplayTreeMap<String, dynamic>.from(
      map.map((key, item) => MapEntry(key, canonical(item))),
    ),
    List<Object?> list => list.map(canonical).toList(),
    _ => value,
  };
  return utf8.encode(jsonEncode(canonical(values)));
}

/// Collects acknowledged replies for one comparison. Count every member
/// but retain an identical record (including its version history) only once.
class InitialSyncReplies {
  // A full snapshot and another full revision can coexist during sampling.
  int _remaining = 2 * SyncCipher.maxBytes;
  final _seen = <Digest>{};

  /// One entry per responding device, with redundant copies removed.
  final members = <SyncLibrary>[];

  /// Limit the aggregate before retaining decoded maps for another peer.
  void add(SyncLibrary reply) {
    final unique = <String, SyncRecord>{};
    for (final entry in reply.entries) {
      final bytes = _canonicalBytes([entry.key, entry.value]);
      if (!_seen.add(sha256.convert(bytes))) continue;
      _remaining -= bytes.length;
      if (_remaining < 0) throw const PreviewSizeExceeded();
      unique[entry.key] = entry.value;
    }
    members.add(unique);
  }
}

/// The distinct versions received during a preview exceed the memory budget.
class PreviewSizeExceeded implements Exception {
  /// The group needs to converge or reduce its size before joining.
  const PreviewSizeExceeded();
}

/// Counts and a fingerprint of the data reviewed before enrollment.
/// No credentials, host names, commands or record values are retained here.
class InitialSyncPreview {
  /// Builds a preview from validated snapshots and the current local rows.
  InitialSyncPreview.compare({
    required String code,
    required Map<String, SyncFields> rows,
    required SyncLibrary local,
    required SyncLibrary group,
    required this.respondingDevices,
  }) : _revision = sha256
           .convert(_canonicalBytes([code, rows, group]))
           .toString(),
       counts = List.unmodifiable([
         for (final kind in [
           'host',
           'key',
           'snippet',
           'forward',
           'group',
           'folder',
         ])
           (
             kind: kind,
             local: _count(local, kind),
             group: _count(group, kind),
             common: local.keys
                 .where(
                   (id) => id.startsWith('$kind:') && group[id]?.value != null,
                 )
                 .length,
           ),
       ]);

  static int _count(SyncLibrary library, String kind) => library.entries
      .where(
        (entry) => entry.key.startsWith('$kind:') && entry.value.value != null,
      )
      .length;

  final String _revision;

  /// Number of group members that contributed authenticated snapshots.
  final int respondingDevices;

  /// The number of records of each kind and exact matches between sides.
  final List<({String kind, int local, int group, int common})> counts;

  /// Count of records that would be sent from this device by a merge.
  int get localOnly => counts.fold(0, (n, row) => n + row.local - row.common);

  /// Count of records that would be added to this device by a merge.
  int get groupOnly => counts.fold(0, (n, row) => n + row.group - row.common);

  /// Number of identical records that would be kept once.
  int get common => counts.fold(0, (n, row) => n + row.common);

  /// Binds the decision to both libraries and the group the user reviewed.
  bool matches(InitialSyncPreview other) =>
      respondingDevices == other.respondingDevices &&
      _revision == other._revision;
}

/// Duplicate records prevent a safe, bounded match of linked items.
class AmbiguousSyncMatches implements Exception {
  /// Asks the user to distinguish identical linked records.
  const AmbiguousSyncMatches();
}

/// The reviewed data changed before the user committed a choice.
class InitialSyncChanged implements Exception {
  /// Creates a stale preview error.
  const InitialSyncChanged();
}

/// A member acknowledged the request but cannot read its library.
class MemberLibraryUnavailable implements Exception {
  /// Check for a repair prompt on the existing member.
  const MemberLibraryUnavailable();
}

/// No authenticated member supplied a snapshot. Never interpret this as empty.
class NoSyncMember implements Exception {
  /// Creates a missing-member error.
  const NoSyncMember();
}
