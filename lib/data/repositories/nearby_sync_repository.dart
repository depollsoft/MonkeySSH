import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../domain/models/auto_connect_command.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/initial_sync.dart';
import '../../domain/models/port_forward_type.dart';
import '../../domain/services/key_service.dart';
import '../../domain/services/nearby_pro.dart';
import '../../domain/services/serial_task_queue.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/sync_snapshot.dart';
import '../database/database.dart';
import '../security/secret_encryption_service.dart';
import 'host_repository.dart';
import 'key_repository.dart';
import 'snippet_repository.dart';

typedef _Row = Map<String, dynamic>;

/// Device-local grants that [NearbySyncRepository._save] consults, read once
/// per sync. Only a save changes them inside the transaction, and it records
/// here what it changed.
class _LocalGrants {
  _LocalGrants({
    required this.presets,
    required this.forwarding,
    required this.requiresConfirmation,
    required this.autoStart,
  });

  /// Agent launch presets by host id.
  final Map<String, dynamic> presets;

  /// Agent forwarding policies by host id.
  final Map<String, dynamic> forwarding;

  /// Whether each saved host's startup command still needs a review.
  final Map<int, bool> requiresConfirmation;

  /// Whether each saved forwarding rule starts by itself.
  final Map<int, bool> autoStart;

  /// Snippets whose command changed, so hosts that run them need a review.
  final changedSnippets = <int>{};

  /// Hosts whose route changed, which turned auto-start off on their rules.
  final reroutedHosts = <int>{};
}

typedef _Joining = ({
  String code,
  List<SyncLibrary> members,
  NearbyProSources? sources,
  ({InitialSyncPreview preview, InitialSyncMode mode})? choice,
});

// A preview exits the transaction by rollback. Even local read-time upgrades
// (such as legacy snippet escaping) must not persist on cancellation.
class _PreviewReady implements Exception {
  const _PreviewReady(this.preview);
  final InitialSyncPreview preview;
}

// Explicitly list portable columns. Future fields, usage, device preferences,
// approvals and host key trust cannot start travelling by accident.
enum _Kind {
  group(['name', 'color', 'icon', 'sortOrder'], {'parentId': 'group'}),
  key([
    'name',
    'keyType',
    'publicKey',
    'privateKey',
    'passphrase',
    'fingerprint',
  ], {}),
  folder(['name', 'sortOrder'], {'parentId': 'folder'}),
  snippet(
    ['name', 'command', 'description', 'sortOrder'],
    {'folderId': 'folder'},
  ),
  host(
    [
      'label',
      'hostname',
      'port',
      'username',
      'password',
      'isFavorite',
      'color',
      'notes',
      'tags',
      'terminalThemeLightId',
      'terminalThemeDarkId',
      'terminalFontFamily',
      'autoConnectCommand',
      'tmuxSessionName',
      'tmuxWorkingDirectory',
      'projectDirectories',
      'remoteMuxBackend',
      'sortOrder',
    ],
    {
      'keyId': 'key',
      'groupId': 'group',
      'jumpHostId': 'host',
      'autoConnectSnippetId': 'snippet',
    },
  ),
  forward(
    [
      'name',
      'forwardType',
      'localHost',
      'localPort',
      'remoteHost',
      'remotePort',
    ],
    {'hostId': 'host'},
  );

  const _Kind(this.columns, this.refs);
  final List<String> columns;
  final Map<String, String> refs;

  static _Kind of(String id) {
    final parts = id.split(':');
    if (parts.length != 2 || parts.last.isEmpty) {
      throw const FormatException('Invalid identifier');
    }
    return values.firstWhere(
      (kind) => kind.name == parts.first,
      orElse: () => throw const SyncSchemaMismatch(),
    );
  }
}

const _equal = DeepCollectionEquality();
const _endpoint = ['hostname', 'port', 'username', 'jumpHostId'];
const _tunnel = [
  'hostId',
  'forwardType',
  'localHost',
  'localPort',
  'remoteHost',
  'remotePort',
];

// A route changes if any hop changes, including a hop several levels up
// from a host whose own columns are identical on both devices.
Set<String> _changedRoutes(
  SyncLibrary local,
  SyncLibrary merged,
  Iterable<String> repaired,
) {
  final children = <String, List<String>>{};
  final affected = repaired.toSet();
  for (final entry in merged.entries) {
    if (_Kind.of(entry.key) != _Kind.host) continue;
    final next = entry.value.value;
    final old = local[entry.key]?.value;
    if (next?['jumpHostId'] case final String parent) {
      (children[parent] ??= []).add(entry.key);
    }
    if (old != null &&
        (next == null || _endpoint.any((key) => old[key] != next[key]))) {
      affected.add(entry.key);
    }
  }
  final pending = affected.toList();
  while (pending.isNotEmpty) {
    for (final child in children[pending.removeLast()] ?? const <String>[]) {
      if (affected.add(child)) pending.add(child);
    }
  }
  return affected;
}

/// Maps portable identities to this installation's SQLite IDs. Field digests
/// and versions are retained under the device database key.
class NearbySyncRepository {
  /// Creates the sync projection over the existing local repositories.
  NearbySyncRepository(
    this.db,
    this.hosts,
    this.keys,
    this.secrets, {
    this.onHostsChanged,
    this.onStopForward,
    this.isRouteInUse,
  });

  /// Reconfigure live forwarding after, and only after, a host commit.
  final Future<void> Function(Set<int> removed)? onHostsChanged;

  /// Stops the previous runtime route after its replacement or deletion commits.
  final Future<void> Function(PortForward old, {required bool deleted})?
  onStopForward;

  /// Active sessions keep their original route until disconnected.
  final bool Function(int hostId)? isRouteInUse;

  /// Database owning the transaction.
  final AppDatabase db;

  /// Handles password encryption.
  final HostRepository hosts;

  /// Handles private key encryption.
  final KeyRepository keys;

  /// Device-local secret storage.
  final SecretEncryptionService secrets;

  /// Table changes which could change the portable library.
  Stream<void> get changes => db.tableUpdates(
    TableUpdateQuery.onAllTables([
      db.hosts,
      db.groups,
      db.sshKeys,
      db.snippetFolders,
      db.snippets,
      db.portForwards,
    ]),
  );

  /// Also observes a full migration replacing this installation's settings.
  Stream<String?> get enrollment =>
      SettingsService(db).watchString(SettingKeys.nearbySyncKey);

  Future<String?> _read(String key) async => (await (db.select(
    db.settings,
  )..where((s) => s.key.equals(key))).getSingleOrNull())?.value;

  Future<void> _write(String key, String value) => db
      .into(db.settings)
      .insertOnConflictUpdate(SettingsCompanion.insert(key: key, value: value));

  /// Decrypt device-only state separately from peer data. Local keychain
  /// failures should never be reported as bad references in the peer library.
  Future<String> readPairingCode(String value) async {
    try {
      final code = await secrets.decryptNullable(value);
      if (code == null || code.isEmpty) throw const SyncStorageFailure();
      return code;
    } on Exception {
      throw const SyncStorageFailure();
    }
  }

  Future<_Row> _state() async {
    final saved = await _read(SettingKeys.nearbySyncState);
    if (saved == null) throw const SyncStorageFailure();
    try {
      final value = jsonDecode(await readPairingCode(saved));
      if (value is! _Row ||
          value['writer'] is! String ||
          value['counter'] is! int ||
          value['rows'] is! _Row) {
        throw const SyncStorageFailure();
      }
      return value;
    } on FormatException {
      throw const SyncStorageFailure();
    }
  }

  _Row _freshState() => {
    'writer': const Uuid().v4(),
    'counter': 0,
    'rows': <String, dynamic>{},
  };

  /// Starts a new group. Existing group joins use [join] instead.
  Future<void> enroll(String key) => db.transaction(() async {
    if (await _read(SettingKeys.nearbySyncKey) != null) {
      throw StateError('Already enrolled');
    }
    await _write(SettingKeys.nearbySyncKey, await secrets.encryptRequired(key));
    await _write(
      SettingKeys.nearbySyncState,
      await secrets.encryptRequired(jsonEncode(_freshState())),
    );
  });

  /// Computes exact counts without enrolling or modifying the database.
  Future<InitialSyncPreview> previewJoin({
    required String code,
    required List<SyncLibrary> members,
    required bool Function() active,
  }) async {
    try {
      await _reconcile(
        active: active,
        joining: (code: code, members: members, choice: null, sources: null),
      );
    } on _PreviewReady catch (ready) {
      return ready.preview;
    }
    throw StateError('Missing sync preview');
  }

  /// Rechecks both sides and enrolls atomically with the selected library.
  Future<void> join({
    required String code,
    required List<SyncLibrary> members,
    required InitialSyncPreview preview,
    required InitialSyncMode mode,
    required bool Function() active,
    NearbyProSources? sources,
  }) async {
    await _reconcile(
      active: active,
      joining: (
        code: code,
        members: members,
        sources: sources,
        choice: (preview: preview, mode: mode),
      ),
    );
  }

  Future<void> _saveSources(
    String key,
    String writer,
    NearbyProSources sources,
  ) async => _write(
    SettingKeys.nearbyProSources,
    await secrets.encryptRequired(
      jsonEncode({'writer': writer, ...sources.save(key)}),
    ),
  );

  /// Merge source updates atomically with respect to other sockets and
  /// enrollment changes. Only the first read needs the full library metadata.
  Future<({NearbyProSources sources, String writer})> updateSources(
    String enrollment, {
    required bool Function() active,
    required void Function(NearbyProSources, String) update,
  }) => _exchanges.run(
    () => db.transaction(() async {
      if (!active() || await _read(SettingKeys.nearbySyncKey) != enrollment) {
        throw StateError('Sync stopped');
      }
      final saved = await _read(SettingKeys.nearbyProSources);
      final String writer;
      final NearbyProSources sources;
      if (saved == null) {
        writer = (await _state())['writer'] as String;
        sources = NearbyProSources();
      } else {
        final record = jsonDecode(await readPairingCode(saved)) as _Row;
        writer = record['writer'] as String;
        sources = NearbyProSources.restore(record, enrollment);
      }
      sources.observe(DateTime.now());
      update(sources, writer);
      if (saved == null || sources.needsSave) {
        await _saveSources(enrollment, writer, sources);
      }
      if (!active()) throw StateError('Sync stopped');
      return (sources: sources, writer: writer);
    }),
  );

  /// Stops sharing without deleting the user's records.
  Future<void> forget() async {
    await (db.delete(db.settings)..where(
          (s) => s.key.isIn([
            SettingKeys.nearbySyncKey,
            SettingKeys.nearbySyncState,
            SettingKeys.nearbyProSources,
          ]),
        ))
        .go();
  }

  Future<Map<String, _Row>> _rows() async {
    await escapeLegacySnippetKeyTokensIn(db);
    final savedHosts = await hosts.getAll();
    final savedKeys = await keys.getAll();
    if (savedHosts.any((host) => hosts.hasUnreadablePassword(host.id)) ||
        savedKeys.any(
          (key) =>
              keys.hasUnreadablePassphrase(key.id) ||
              keys.hasUnreadablePrivateKey(key.id),
        )) {
      throw const UnreadableSyncSecrets();
    }
    return {
      for (final row in await db.select(db.groups).get())
        'group:${row.id}': row.toJson(),
      for (final row in savedKeys)
        'key:${row.id}': {
          ...row.toJson(),
          'fingerprint': computeOpenSshPublicKeyFingerprint(row.publicKey),
        },
      for (final row in await db.select(db.snippetFolders).get())
        'folder:${row.id}': row.toJson(),
      for (final row in await db.select(db.snippets).get())
        'snippet:${row.id}': row.toJson(),
      for (final row in savedHosts)
        'host:${row.id}': {
          ...row.toJson(),
          'projectDirectories': canonicalHostProjects(row.projectDirectories),
        },
      for (final row in await db.select(db.portForwards).get())
        'forward:${row.id}': row.toJson(),
    };
  }

  // Live tunnels only exist for the life of this process. Keep failed
  // cleanup here independently of the committed row history. Serialize
  // exchanges through cleanup so another peer cannot acknowledge early.
  final _exchanges = SerialTaskQueue();
  final _pending = <Future<void> Function()>[];

  /// Whether the committed library still needs a runtime change.
  bool get hasPendingCleanup => _pending.isNotEmpty;

  /// Allows Sync now to retry a failed stop even when the peer is offline.
  Future<void> retryCleanup() => _exchanges.run(_flushCleanup);

  Future<void> _flushCleanup() async {
    if (_pending.isEmpty) return;
    Future<void> attempt(Future<void> Function() action) async {
      await action();
      _pending.remove(action);
    }

    try {
      await Future.wait(_pending.toList().map(attempt));
    } on Object {
      throw const SyncCleanupPending();
    }
  }

  /// Captures edits, including deletions, and applies peer changes atomically.
  /// No network I/O or decision dialog runs while the transaction is open.
  Future<SyncLibrary> reconcile({
    required String enrollment,
    required bool Function() active,
    SyncLibrary remote = const {},
    Map<String, String> decisions = const {},
  }) => _reconcile(
    enrollment: enrollment,
    active: active,
    remote: remote,
    decisions: decisions,
  );

  Future<SyncLibrary> _reconcile({
    required bool Function() active,
    String? enrollment,
    SyncLibrary remote = const {},
    Map<String, String> decisions = const {},
    _Joining? joining,
  }) => _exchanges.run(() async {
    await _flushCleanup();
    final removed = <int>{};
    final stops = <PortForward, bool>{};
    var changed = false;
    final result = await db.transaction(() async {
      if (!active() || await _read(SettingKeys.nearbySyncKey) != enrollment) {
        throw StateError('Sync stopped');
      }
      final previous = joining == null ? await _state() : _freshState();
      final peer = joining == null
          ? _validatePeer(remote)
          : _groupLibrary(joining.members);
      final writer = previous['writer'] as String;
      final counter = (previous['counter'] as int) + 1;
      final baseline = (previous['rows'] as Map).cast<String, _Row>();
      final rows = await _rows();
      final repairedJumps = <String>{};
      await _checkLocalLinks(rows, decisions, repairedJumps);
      if (repairedJumps.isNotEmpty) changed = true;
      final ids = <String, int>{
        for (final entry in baseline.entries)
          if (entry.value['id'] case final int id) entry.key: id,
      };
      final known = {
        for (final entry in ids.entries)
          '${_Kind.of(entry.key).name}:${entry.value}': entry.key,
      };
      final matches = joining == null
          ? const <String, String>{}
          : _matchExisting(rows, peer);
      final local = <String, SyncRecord>{};
      final mapping = <String, String>{};
      final visiting = <String>{};
      Map<String, int> version(String id) =>
          (baseline[id]?['v'] as Map?)?.cast<String, int>() ?? {};
      String identify(String ref) {
        final resolved = mapping[ref];
        if (resolved != null) return resolved;
        final row = rows[ref];
        if (row == null || !visiting.add(ref)) {
          throw const FormatException('Missing or circular reference');
        }
        final kind = _Kind.of(ref);
        final value = <String, dynamic>{
          for (final column in kind.columns) column: row[column],
          for (final field in kind.refs.entries)
            field.key: row[field.key] == null
                ? null
                : identify('${field.value}:${row[field.key]}'),
          'createdAt': row['createdAt'],
        };
        // Two devices seeded by the same migration can recognize identical
        // originals. Subsequent edits keep the assigned identity, and duplicate
        // rows or re-creations never reuse a deleted identity.
        final hash = syncRowHash(value);
        final matched = matches[ref];
        var id = known[ref] ?? matched ?? '${kind.name}:$hash';
        if (known[ref] == null &&
            matched == null &&
            (baseline.containsKey(id) ||
                local.containsKey(id) ||
                (joining != null && peer.containsKey(id)))) {
          id = '${kind.name}:${const Uuid().v4()}';
        }
        mapping[ref] = id;
        ids[id] = row['id'] as int;
        local[id] = matched == null
            ? SyncRecord.capture(
                id: id,
                value: value,
                baseline: baseline[id],
                writer: writer,
                counter: counter,
              )
            : peer[id]!;
        visiting.remove(ref);
        return id;
      }

      for (final ref in rows.keys) {
        identify(ref);
      }
      for (final id in baseline.keys.where((id) => !local.containsKey(id))) {
        local[id] = SyncRecord({
          ...version(id),
          if (ids.remove(id) != null) writer: counter,
        }, null);
      }
      final SyncLibrary merged;
      if (joining != null) {
        final current = InitialSyncPreview.compare(
          code: joining.code,
          rows: rows.map((ref, row) {
            final kind = _Kind.of(ref);
            return MapEntry(ref, {
              for (final column in kind.columns) column: row[column],
              for (final column in kind.refs.keys) column: row[column],
              'createdAt': row['createdAt'],
            });
          }),
          local: local,
          group: peer,
          respondingDevices: joining.members.length,
        );
        final choice = joining.choice;
        if (!active()) throw StateError('Sync stopped');
        if (choice == null) throw _PreviewReady(current);
        if (!choice.preview.matches(current)) throw const InitialSyncChanged();
        merged = _firstLibrary(local, peer, choice.mode, writer, counter);
        final outgoing = <String, SyncRecord>{
          for (final entry in merged.entries)
            if (choice.mode != InitialSyncMode.group ||
                peer.containsKey(entry.key))
              entry.key: entry.value,
        };
        SyncCipher.checkSize(outgoing);
      } else {
        merged = mergeSyncLibraries(
          [local, peer],
          writer: writer,
          counter: counter,
          decisions: decisions,
        );
      }
      _resolveDependencies(merged, local, peer, writer, counter, decisions);
      _resolveCycles(merged, writer, counter, decisions);
      for (final record in merged.values) {
        final snippet = record.value?['autoConnectSnippetId'];
        if (snippet is String) {
          final command = merged[snippet]?.value?['command'];
          if (command is! String) {
            throw const FormatException('Missing startup snippet');
          }
          validateImportedAutoConnectCommandText(command);
        }
      }
      for (final entry in merged.entries) {
        if (_Kind.of(entry.key) != _Kind.host ||
            _equal.equals(local[entry.key]?.value, entry.value.value)) {
          continue;
        }
        changed = true;
        if (entry.value.value == null && ids[entry.key] != null) {
          removed.add(ids[entry.key]!);
        }
      }
      // Missing-link repairs run before capture. Include those original
      // edges when guarding active routes and resetting dependent grants.
      final affected = _changedRoutes(
        local,
        merged,
        repairedJumps.map((key) => mapping[key]!),
      );
      // A terminal may still own a socket to the old endpoint. Defer the
      // entire transaction instead of silently disconnecting it or letting
      // the forwarding UI start new rules over that socket.
      final routes = affected.map((key) => ids[key]).whereType<int>().toSet();
      _guardRoutes(routes);
      // Capture ownership before _apply removes IDs or cascades a host delete.
      for (final entry in local.entries) {
        final before = entry.value.value;
        if (before == null || _Kind.of(entry.key) != _Kind.forward) continue;
        final after = merged[entry.key]?.value;
        if (after == null ||
            affected.contains(before['hostId']) ||
            _tunnel.any((key) => before[key] != after[key])) {
          stops[PortForward.fromJson(rows['forward:${ids[entry.key]}']!)] =
              after == null;
        }
      }
      await _apply(merged, local, rows, ids, affected);
      if (joining != null) {
        // Local-only removals are implementation details, never group
        // tombstones. Their IDs and contents must not travel.
        if (joining.choice!.mode == InitialSyncMode.group) {
          merged.removeWhere((id, _) => !peer.containsKey(id));
        }
        final key = await secrets.encryptRequired(joining.code);
        await _write(SettingKeys.nearbySyncKey, key);
        if (joining.sources case final sources?) {
          await _saveSources(key, writer, sources);
        }
      }
      final next = {
        for (final entry in merged.entries)
          entry.key: {
            'id': ids[entry.key],
            'v': entry.value.version,
            if (entry.value.fields.isNotEmpty) 'fields': entry.value.fields,
            if (entry.value.value case final row?)
              'hashes': syncFieldHashes(entry.key, row),
            'hash': entry.value.value == null
                ? null
                : syncRowHash(entry.value.value!),
          },
      };
      if (joining != null || !_equal.equals(next, baseline)) {
        await _write(
          SettingKeys.nearbySyncState,
          await secrets.encryptRequired(
            jsonEncode({'writer': writer, 'counter': counter, 'rows': next}),
          ),
        );
      }
      if (!active()) throw StateError('Sync stopped');
      // Include attempts registered while this transaction was applying
      // changes. Later connection attempts read the committed rows.
      _guardRoutes(routes);
      return merged;
    });
    if (onStopForward case final stop?) {
      for (final entry in stops.entries) {
        _pending.add(() => stop(entry.key, deleted: entry.value));
      }
    }
    if (changed && onHostsChanged != null) {
      _pending.add(() => onHostsChanged!(removed));
    }
    await _flushCleanup();
    return result;
  });

  // Match records together with all their dependencies. In particular, if
  // two folders are identical, a host pointing at one of them tells us which
  // folder to reuse. Binding the folders first could discard that host's
  // local identity, chat history and drafts during a group import.
  Map<String, String> _matchExisting(Map<String, _Row> rows, SyncLibrary peer) {
    // Index by content all the way down the reference graph. Local SQL
    // IDs and remote stable IDs differ even for identical dependencies.
    final levels = <String, int>{};
    final links = <String, Map<String, String>>{};
    Map<String, String> index(
      Map<String, _Row> records, {
      required bool local,
    }) {
      final keys = <String, String>{};
      final visiting = <String>{};
      String signature(String id) {
        if (keys[id] case final saved?) return saved;
        final row = records[id];
        if (row == null || !visiting.add(id)) {
          throw const FormatException('Missing or circular reference');
        }
        final kind = _Kind.of(id);
        final refs = <String, String>{};
        final value = <String, dynamic>{
          'kind': kind.name,
          for (final column in kind.columns) column: row[column],
          'createdAt': row['createdAt'],
        };
        var level = 0;
        for (final field in kind.refs.entries) {
          final link = row[field.key];
          if (link == null) continue;
          final target = local ? '${field.value}:$link' : link as String;
          refs[field.key] = target;
          value[field.key] = signature(target);
          if (local && levels[target]! >= level) level = levels[target]! + 1;
        }
        if (local) {
          levels[id] = level;
          links[id] = refs;
        }
        visiting.remove(id);
        return keys[id] = _digest(value);
      }

      for (final id in records.keys) {
        signature(id);
      }
      return keys;
    }

    final keys = index(rows, local: true);
    final remote = index({
      for (final entry in peer.entries) entry.key: ?entry.value.value,
    }, local: false);
    final candidates = <String, Set<String>>{};
    for (final id in remote.keys.toList()..sort()) {
      (candidates[remote[id]!] ??= {}).add(id);
    }
    // Only records sharing a candidate or a dependency can constrain each
    // other. Solve these components separately to avoid multiplying choices
    // across unrelated folders. A missing candidate cannot constrain a link.
    final byKey = <String, List<String>>{};
    final neighbors = <String, Set<String>>{};
    for (final entry in keys.entries) {
      final key = entry.value;
      if (!candidates.containsKey(key)) continue;
      (byKey[key] ??= []).add(entry.key);
    }

    // index() inserts dependencies before their referrers. Commit unique
    // pairs as soon as all their own links are fixed. A common SSH key or
    // jump host then cannot couple otherwise independent searches.
    final result = <String, String>{};
    for (final entry in keys.entries) {
      final key = entry.value;
      final local = byKey[key];
      if (local == null) continue;
      final unresolved = links[entry.key]!
        ..removeWhere((_, target) => result.containsKey(target));
      if (unresolved.isEmpty &&
          local.length == 1 &&
          candidates[key]!.length == 1) {
        result[entry.key] = candidates[key]!.single;
        byKey.remove(key);
        continue;
      }
      for (final target in unresolved.values) {
        final other = keys[target]!;
        (neighbors[key] ??= {}).add(other);
        (neighbors[other] ??= {}).add(key);
      }
    }

    final visited = <String>{};
    for (final start in byKey.keys) {
      if (!visited.add(start)) continue;
      final queue = [start];
      for (var i = 0; i < queue.length; i++) {
        for (final next in neighbors[queue[i]] ?? const <String>{}) {
          if (visited.add(next)) queue.add(next);
        }
      }
      final refs = [for (final key in queue) ...byKey[key]!]
        ..sort((a, b) {
          final byDepth = levels[b]!.compareTo(levels[a]!);
          return byDepth == 0 ? a.compareTo(b) : byDepth;
        });
      result.addAll(
        _matchComponent(
          refs,
          {for (final key in queue) key: candidates[key]!},
          keys,
          links,
          peer,
        ),
      );
    }
    return result;
  }

  Map<String, String> _matchComponent(
    List<String> refs,
    Map<String, Set<String>> candidates,
    Map<String, String> keys,
    Map<String, Map<String, String>> links,
    SyncLibrary peer,
  ) {
    // Upper bound before considering shared links. Most libraries reach
    // it on the first pass. Only branch when a record has interchangeable
    // candidates and its choice would also bind a dependency.
    final capacity = candidates.map((key, ids) => MapEntry(key, ids.length));
    final localCounts = <String, int>{};
    var possible = 0;
    for (final ref in refs) {
      final key = keys[ref]!;
      localCounts[key] = (localCounts[key] ?? 0) + 1;
      if ((capacity[key] ?? 0) > 0) {
        possible++;
        capacity[key] = capacity[key]! - 1;
      }
    }
    var best = <String, String>{};
    final offsets = <int, int>{};
    // Duplicate graphs can have factorially many arrangements. Bound the
    // search and decline ambiguous replacements rather than guess.
    var remaining = 100000;
    while (true) {
      final available = candidates.map((key, ids) => MapEntry(key, {...ids}));
      final matches = <String, String>{};
      int? retry;
      for (final (index, ref) in refs.indexed) {
        if (matches.containsKey(ref)) continue;
        final options = available[keys[ref]];
        if (options == null || options.isEmpty) continue;
        var skip = offsets[index] ?? 0;
        for (final id in options) {
          // A failed candidate must release all its tentative assignments.
          final proposed = <String, String>{};
          final claimed = <String>{};
          bool bind(String local, String remote) {
            final bound = matches[local] ?? proposed[local];
            if (bound != null) return bound == remote;
            if (available[keys[local]]?.contains(remote) != true ||
                !claimed.add(remote)) {
              return false;
            }
            proposed[local] = remote;
            final target = peer[remote]!.value!;
            for (final link in links[local]!.entries) {
              if (!bind(link.value, target[link.key] as String)) return false;
            }
            return true;
          }

          if (--remaining < 0) throw const AmbiguousSyncMatches();
          if (!bind(ref, id)) continue;
          if (skip-- > 0) continue;
          // Even a single candidate can force a shared folder to the
          // wrong copy. Try skipping this referrer as well as trying each
          // alternative, but only if a dependency is actually ambiguous.
          if (proposed.keys.skip(1).any((target) {
            final key = keys[target]!;
            return candidates[key]!.length > 1 || localCounts[key]! > 1;
          })) {
            retry = index;
          }
          matches.addAll(proposed);
          for (final entry in proposed.entries) {
            available[keys[entry.key]]!.remove(entry.value);
          }
          break;
        }
      }
      // Preserve host identity first because a replacement also removes
      // the associated local chat and drafts.
      int hostCount(Map<String, String> plan) =>
          plan.keys.where((ref) => ref.startsWith('host:')).length;
      final hostsKept = hostCount(matches).compareTo(hostCount(best));
      if (hostsKept > 0 || (hostsKept == 0 && matches.length > best.length)) {
        best = matches;
      }
      if (best.length == possible || retry == null) return best;
      // Rewind the most recent decision with another possible assignment.
      // Rebuild the suffix so no binding from the previous branch survives.
      remaining -= refs.length + candidates.length;
      final branch = retry;
      offsets.removeWhere((index, _) => index > branch);
      offsets[branch] = (offsets[branch] ?? 0) + 1;
    }
  }

  SyncLibrary _groupLibrary(List<SyncLibrary> members) {
    if (members.isEmpty) throw const NoSyncMember();
    // No decisions are implicit between existing members. If their edits
    // conflict, let them finish resolving the conflict before onboarding.
    final group = mergeSyncLibraries(
      members.map(_validatePeer).toList(),
      writer: '',
      counter: 0,
      decisions: const {},
    );
    for (final entry in group.entries) {
      for (final column in _Kind.of(entry.key).refs.keys) {
        final id = entry.value.value?[column];
        if (id != null && group[id]?.value == null) {
          throw const FormatException('Incomplete group library');
        }
      }
    }
    _resolveCycles(group, '', 0, const {});
    return group;
  }

  SyncLibrary _firstLibrary(
    SyncLibrary local,
    SyncLibrary peer,
    InitialSyncMode mode,
    String writer,
    int counter,
  ) {
    final result = <String, SyncRecord>{...peer, ...local};
    if (mode == InitialSyncMode.merge) return result;
    final keep = mode == InitialSyncMode.group ? peer : local;
    // Only supersede versions seen in the confirmed preview. A later edit
    // on an offline device remains concurrent and uses normal resolution.
    for (final entry in result.entries.toList()) {
      if (entry.value.value != null && !keep.containsKey(entry.key)) {
        result[entry.key] = SyncRecord({
          ...entry.value.version,
          writer: counter,
        }, null);
      }
    }
    return result;
  }

  void _guardRoutes(Iterable<int> ids) {
    final inUse = isRouteInUse;
    if (inUse != null && ids.any(inUse)) throw const SyncRouteInUse();
  }

  String _digest(_Row value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  // Fail closed on incompatible columns rather than applying a partial row
  // and sending the missing fields back to the newer device as deletions.
  SyncLibrary _validatePeer(SyncLibrary library) {
    final canonical = <String, SyncRecord>{};
    for (final entry in library.entries) {
      final kind = _Kind.of(entry.key);
      final row = entry.value.value;
      if (row == null) {
        canonical[entry.key] = entry.value;
        continue;
      }
      final expected = {...kind.columns, ...kind.refs.keys, 'createdAt'};
      if (!const SetEquality<String>().equals(expected, row.keys.toSet())) {
        throw const SyncSchemaMismatch();
      }
      for (final field in kind.refs.entries) {
        final value = row[field.key];
        if (value != null &&
            (value is! String || !value.startsWith('${field.value}:'))) {
          throw const FormatException('Invalid reference');
        }
      }
      for (final key in ['password', 'privateKey', 'passphrase']) {
        final value = row[key];
        if (value != null &&
            (value is! String || secrets.isValidEncryptedEnvelope(value))) {
          throw const FormatException('Invalid credential');
        }
      }
      bool port(String key, {bool zero = false}) => switch (row[key]) {
        final int n => n >= (zero ? 0 : 1) && n <= 65535,
        _ => false,
      };
      void requiredText(String key) {
        final value = row[key];
        if (value is! String || value.trim().isEmpty) {
          throw const FormatException('Missing required text');
        }
      }

      requiredText(kind == _Kind.host ? 'label' : 'name');
      if (kind == _Kind.host) {
        requiredText('hostname');
        requiredText('username');
        if (!port('port')) throw const FormatException('Invalid port');
        // Import can recover partial data. A peer must send a complete list:
        // silently dropping invalid entries would propagate their deletion.
        final projects = row['projectDirectories'];
        if (projects != null &&
            (projects is! String ||
                projects != canonicalHostProjects(projects))) {
          throw const FormatException('Invalid host projects');
        }
      } else if (kind == _Kind.forward) {
        final type = row['forwardType'];
        requiredText('hostId');
        requiredText('localHost');
        if (!const {
              localPortForwardType,
              remotePortForwardType,
              dynamicPortForwardType,
            }.contains(type) ||
            !port('localPort', zero: true)) {
          throw const FormatException('Invalid forwarding rule');
        }
        if (type == dynamicPortForwardType) {
          if (row['localHost'] != dynamicPortForwardBindHost ||
              row['remotePort'] != 0 ||
              row['remoteHost'] != '') {
            throw const FormatException('Invalid SOCKS rule');
          }
        } else {
          requiredText('remoteHost');
          if (!port('remotePort', zero: type == remotePortForwardType)) {
            throw const FormatException('Invalid destination port');
          }
        }
      } else if (kind == _Kind.key) {
        requiredText('publicKey');
        requiredText('keyType');
        if (row['fingerprint'] !=
            computeOpenSshPublicKeyFingerprint(row['publicKey'] as String)) {
          throw const FormatException('Invalid key fingerprint');
        }
      }
      // Validate primitive column types with Drift before performing any write.
      final data = <String, dynamic>{
        ...row,
        'id': 0,
        for (final ref in kind.refs.keys) ref: 0,
        'updatedAt': row['createdAt'],
        'usageCount': 0,
        for (final flag in [
          'autoStart',
          'autoExecute',
          'agentHandoff',
          'agentOrchestrator',
          'autoForwardPorts',
          'connectOnLaunch',
          'requirePostQuantum',
          'autoConnectRequiresConfirmation',
          'notifyAgentAttention',
          'notifyAgentFinished',
          'notifyWindowAlerts',
          'notifyShellNotifications',
          'pushWhenClosed',
        ])
          flag: false,
      };
      try {
        switch (kind) {
          case _Kind.host:
            Host.fromJson(data);
          case _Kind.key:
            SshKey.fromJson(data);
          case _Kind.group:
            Group.fromJson(data);
          case _Kind.folder:
            SnippetFolder.fromJson(data);
          case _Kind.snippet:
            Snippet.fromJson(data);
          case _Kind.forward:
            PortForward.fromJson(data);
        }
      } on Object catch (error) {
        if (error is! TypeError && error is! ArgumentError) rethrow;
        throw const FormatException('Invalid sync fields');
      }
      // Use the same order as identify(), even for reordered peer JSON.
      canonical[entry.key] = SyncRecord(entry.value.version, {
        for (final field in expected) field: row[field],
      }, fields: entry.value.fields);
    }
    return canonical;
  }

  // Deleting a target in the app can leave SQLite IDs on a host. Detaching
  // a key or jump host changes authentication or routing. Require a local
  // decision before capturing that change, even on the first exchange.
  Future<void> _checkLocalLinks(
    Map<String, _Row> rows,
    Map<String, String> decisions,
    Set<String> repairedJumps,
  ) async {
    for (final entry in rows.entries.toList()) {
      final kind = _Kind.of(entry.key);
      final row = entry.value;
      for (final ref in kind.refs.entries) {
        final target = row[ref.key];
        if (target == null || rows.containsKey('${ref.value}:$target')) {
          continue;
        }
        final issue = '${entry.key}/missing/${ref.key}';
        final token = _digest({'issue': issue, 'host': row});
        if (decisions[issue] != token) {
          final what = switch (ref.key) {
            'hostId' => 'host',
            'parentId' || 'folderId' => 'folder',
            'jumpHostId' => 'jump host',
            'keyId' => 'SSH key',
            'autoConnectSnippetId' => 'auto-connect snippet',
            _ => 'group',
          };
          throw SyncConflict(
            issue,
            {
              token: kind == _Kind.forward
                  ? 'Delete orphaned forwarding rule'
                  : 'Remove missing $what',
            },
            localOnly: true,
            explanation:
                '${row['label'] ?? row['name']} still uses a deleted $what. Review the change before continuing.',
          );
        }
        final id = row['id'] as int;
        if (ref.key == 'jumpHostId') repairedJumps.add(entry.key);
        row[ref.key] = null;
        switch (kind) {
          case _Kind.forward:
            await _delete(kind, id);
            rows.remove(entry.key);
            continue;
          case _Kind.folder:
            await (db.update(db.snippetFolders)..where((r) => r.id.equals(id)))
                .write(const SnippetFoldersCompanion(parentId: Value(null)));
            continue;
          case _Kind.group:
            await (db.update(db.groups)..where((r) => r.id.equals(id))).write(
              const GroupsCompanion(parentId: Value(null)),
            );
            continue;
          case _Kind.snippet:
            await (db.update(db.snippets)..where((r) => r.id.equals(id))).write(
              const SnippetsCompanion(folderId: Value(null)),
            );
            continue;
          case _Kind.key:
            throw const FormatException('Unsupported reference');
          case _Kind.host:
            break;
        }
        final changes = switch (ref.key) {
          'jumpHostId' => const HostsCompanion(
            jumpHostId: Value(null),
            skipJumpHostOnSsids: Value(null),
          ),
          'keyId' => const HostsCompanion(keyId: Value(null)),
          'autoConnectSnippetId' => const HostsCompanion(
            autoConnectSnippetId: Value(null),
            autoConnectCommand: Value(null),
          ),
          'groupId' => const HostsCompanion(groupId: Value(null)),
          _ => throw const FormatException('Unsupported reference'),
        };
        if (ref.key == 'autoConnectSnippetId') row['autoConnectCommand'] = null;
        await hosts.updateFields(row['id'] as int, changes);
      }
    }
  }

  // A concurrent new reference can outlive its target, e.g. a new host
  // points at a key another device deleted. Never silently resurrect that key
  // or detach it (which would change which credentials the host uses).
  void _resolveDependencies(
    SyncLibrary merged,
    SyncLibrary local,
    SyncLibrary remote,
    String writer,
    int counter,
    Map<String, String> decisions,
  ) {
    final pending = merged.keys.toList();
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      final record = merged[id]!;
      for (final field in _Kind.of(id).refs.keys) {
        final target = record.value?[field] as String?;
        if (target == null || merged[target]?.value != null) continue;
        final deleted = merged[target];
        final source = local[target]?.value != null ? local : remote;
        final live = source[target]?.value;
        if (deleted == null || live == null) {
          throw const FormatException('Missing dependency');
        }
        final other = identical(source, local) ? remote : local;
        final fallback = other[id]?.value;
        if (fallback?[field] == target) {
          throw const FormatException('Broken dependency');
        }
        final digest = _digest({
          'id': id,
          'record': record,
          'target': target,
          'deleted': deleted,
          'live': live,
          'fallback': fallback,
        });
        final label = live['label'] ?? live['name'];
        final owner = record.value?['label'] ?? record.value?['name'];
        final issue = '$target/$id/$field';
        switch (decisions[issue]) {
          case final decision when decision == '$digest-restore':
            merged[target] = SyncRecord({
              ...deleted.version,
              writer: counter,
            }, live);
          case final decision when decision == '$digest-remove':
            merged[id] = record.repair(id, field, fallback, writer, counter);
          default:
            throw SyncConflict(
              issue,
              {
                '$digest-restore': 'Restore $label',
                '$digest-remove': fallback == null
                    ? 'Delete $owner'
                    : 'Restore previous ${switch (field) {
                        'keyId' || 'jumpHostId' => 'connection settings',
                        'autoConnectSnippetId' => 'startup settings',
                        'hostId' => 'forwarding rule',
                        _ => 'folder link',
                      }} on $owner',
              },
              requiredVersions: {id: record.version, target: deleted.version},
              explanation:
                  '$owner still needs $label, which was deleted on another device.',
            );
        }
        // A repair may remove a host needed by an already-checked forward.
        pending
          ..clear()
          ..addAll(merged.keys);
        break;
      }
    }
  }

  // Each hierarchy has one outgoing edge per row. Two valid trees can
  // combine into a cycle. Only remove a link after an explicit choice.
  void _resolveCycles(
    SyncLibrary merged,
    String writer,
    int counter,
    Map<String, String> decisions,
  ) {
    final done = <String>{};
    for (final start in merged.keys) {
      final kind = _Kind.of(start);
      final field = switch (kind) {
        _Kind.host => 'jumpHostId',
        _Kind.group || _Kind.folder => 'parentId',
        _ => null,
      };
      if (field == null || done.contains(start)) continue;
      final path = <String>{};
      String? current = start;
      while (current != null && !done.contains(current)) {
        final id = current;
        if (!path.add(id)) {
          final cycle = path.skipWhile((key) => key != id).toList()..sort();
          final issue = '${cycle.first}/cycle';
          final digest = _digest({for (final key in cycle) key: merged[key]});
          final choices = <String, String>{};
          String? remove;
          for (final (index, key) in cycle.indexed) {
            final row = merged[key]!.value!;
            final parent = merged[row[field]]!.value!;
            final token = '$digest-$index';
            choices[token] = kind == _Kind.host
                ? 'Connect to ${row['label']} without jumping through ${parent['label']}'
                : 'Move ${row['name']} to the top level';
            if (decisions[issue] == token) remove = key;
          }
          if (remove == null) {
            throw SyncConflict(
              issue,
              choices,
              requiredVersions: {
                for (final key in cycle) key: merged[key]!.version,
              },
              explanation: 'These links form a loop. Choose a link to remove before syncing.',
            );
          }
          final record = merged[remove]!;
          merged[remove] = record.repair(
            remove,
            field,
            {...record.value!, field: null},
            writer,
            counter,
          );
          break;
        }
        current = merged[id]?.value?[field] as String?;
      }
      done.addAll(path);
    }
  }

  Future<void> _apply(
    SyncLibrary merged,
    SyncLibrary local,
    Map<String, _Row> rows,
    Map<String, int> ids,
    Set<String> affected,
  ) async {
    final settings = SettingsService(db);
    final grants = _LocalGrants(
      presets: await settings.getJson(SettingKeys.agentLaunchPresets) ?? {},
      forwarding: await settings.getJson(SettingKeys.hostAgentForwarding) ?? {},
      // [rows] was read in this transaction, before anything was saved.
      requiresConfirmation: {
        for (final entry in rows.entries)
          if (_Kind.of(entry.key) == _Kind.host)
            entry.value['id'] as int:
                entry.value['autoConnectRequiresConfirmation'] as bool,
      },
      autoStart: {
        for (final entry in rows.entries)
          if (_Kind.of(entry.key) == _Kind.forward)
            entry.value['id'] as int: entry.value['autoStart'] as bool,
      },
    );
    final visiting = <String>{};
    final done = <String>{};
    Future<int> apply(String id) async {
      if (done.contains(id)) return ids[id]!;
      final kind = _Kind.of(id);
      final value = merged[id]?.value;
      if (value == null || !visiting.add(id)) {
        throw const FormatException('Broken reference');
      }
      final resolved = <String, dynamic>{};
      for (final field in kind.refs.entries) {
        final ref = value[field.key] as String?;
        if (ref != null && !ref.startsWith('${field.value}:')) {
          throw const FormatException('Wrong reference type');
        }
        resolved[field.key] = ref == null ? null : await apply(ref);
      }
      final oldId = ids[id];
      final old = rows['${kind.name}:$oldId'];
      if (affected.contains(id) || !_equal.equals(value, local[id]?.value)) {
        final row = <String, dynamic>{
          ...?old,
          'id': oldId ?? 0,
          'createdAt': value['createdAt'],
          for (final field in kind.columns) field: value[field],
          ...resolved,
        };
        ids[id] = await _save(
          kind,
          row,
          old,
          grants,
          routeChanged: affected.contains(id),
        );
      }
      visiting.remove(id);
      done.add(id);
      return ids[id]!;
    }

    for (final entry in merged.entries) {
      if (entry.value.value != null) await apply(entry.key);
    }
    for (final kind in _Kind.values.reversed) {
      for (final entry in merged.entries) {
        if (entry.value.value != null || _Kind.of(entry.key) != kind) continue;
        final id = ids.remove(entry.key);
        if (id != null) await _delete(kind, id);
      }
    }
  }

  Future<int> _save(
    _Kind kind,
    _Row row,
    _Row? old,
    _LocalGrants grants, {
    required bool routeChanged,
  }) async {
    final id = row['id'] as int;
    switch (kind) {
      case _Kind.key:
        final key = SshKey.fromJson(row);
        if (old == null) {
          return keys.insert(
            key.toCompanion(false).copyWith(id: const Value.absent()),
          );
        }
        await keys.update(key);
      case _Kind.host:
        final command = row['autoConnectCommand'] as String?;
        if (command != null) validateImportedAutoConnectCommandText(command);
        final endpointChanged = old == null || routeChanged;
        final commandChanged =
            endpointChanged ||
            old['tmuxSessionName'] != row['tmuxSessionName'] ||
            old['remoteMuxBackend'] != row['remoteMuxBackend'] ||
            old['autoConnectCommand'] != command ||
            old['autoConnectSnippetId'] != row['autoConnectSnippetId'];
        // A referenced snippet can have changed earlier in this same
        // transaction. A label edit must not undo its fresh review flag.
        // A local launch preset can still execute even when the peer
        // clears its cached command. Never transfer a prior endpoint grant.
        final hasLocalPreset =
            old != null &&
            commandChanged &&
            grants.presets.containsKey(id.toString());
        final requiresReview = commandChanged
            ? hasLocalPreset ||
                  importedAutoConnectRequiresReview(
                    command: command,
                    snippetId: row['autoConnectSnippetId'] as int?,
                  )
            : grants.requiresConfirmation[id]! ||
                  grants.changedSnippets.contains(row['autoConnectSnippetId']);
        final host = Host.fromJson({
          // A peer cannot weaken this device’s SSH policy.
          'requirePostQuantum': false,
          'notifyAgentAttention': true,
          'notifyAgentFinished': true,
          'notifyWindowAlerts': true,
          'notifyShellNotifications': true,
          'pushWhenClosed': true,
          ...row,
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
          'autoConnectRequiresConfirmation': requiresReview,
          if (endpointChanged) ...{
            'agentHandoff': false,
            'agentOrchestrator': false,
            'autoForwardPorts': false,
            'connectOnLaunch': false,
            'skipJumpHostOnSsids': null,
            'tmuxExtraFlags': null,
          },
        });
        if (old == null) {
          return hosts.insert(
            host.toCompanion(false).copyWith(id: const Value.absent()),
          );
        }
        if (endpointChanged) {
          final policy = grants.forwarding['$id'];
          if (policy is Map && policy['enabled'] == true) {
            throw const SyncForwardingEnabled();
          }
          await (db.update(db.portForwards)..where((p) => p.hostId.equals(id)))
              .write(const PortForwardsCompanion(autoStart: Value(false)));
          grants.reroutedHosts.add(id);
        }
        await hosts.update(host);
      case _Kind.group:
        final group = Group.fromJson(row);
        if (old == null) {
          return db
              .into(db.groups)
              .insert(
                group.toCompanion(false).copyWith(id: const Value.absent()),
              );
        }
        await db.update(db.groups).replace(group);
      case _Kind.folder:
        final folder = SnippetFolder.fromJson(row);
        if (old == null) {
          return db
              .into(db.snippetFolders)
              .insert(
                folder.toCompanion(false).copyWith(id: const Value.absent()),
              );
        }
        await db.update(db.snippetFolders).replace(folder);
      case _Kind.snippet:
        final snippet = Snippet.fromJson({
          'usageCount': 0,
          ...row,
          'autoExecute':
              old != null &&
              row['command'] == old['command'] &&
              old['autoExecute'] == true,
        });
        if (old == null) {
          return db
              .into(db.snippets)
              .insert(
                snippet.toCompanion(false).copyWith(id: const Value.absent()),
              );
        }
        await db.update(db.snippets).replace(snippet);
        if (old['command'] != snippet.command) {
          await (db.update(
            db.hosts,
          )..where((h) => h.autoConnectSnippetId.equals(id))).write(
            const HostsCompanion(autoConnectRequiresConfirmation: Value(true)),
          );
          grants.changedSnippets.add(id);
        }
      case _Kind.forward:
        final sameRoute =
            old != null &&
            _tunnel.every((column) => row[column] == old[column]);
        // An endpoint change can also disable auto-start before this save.
        final keepAutoStart =
            sameRoute &&
            grants.autoStart[id]! &&
            !grants.reroutedHosts.contains(row['hostId']);
        final forward = PortForward.fromJson({
          ...row,
          'autoStart': keepAutoStart,
        });
        if (old == null) {
          return db
              .into(db.portForwards)
              .insert(
                forward.toCompanion(false).copyWith(id: const Value.absent()),
              );
        }
        await db.update(db.portForwards).replace(forward);
    }
    return id;
  }

  Future<int> _delete(_Kind kind, int id) => switch (kind) {
    _Kind.host => hosts.delete(id),
    _Kind.key => keys.delete(id),
    _Kind.forward => (db.delete(
      db.portForwards,
    )..where((r) => r.id.equals(id))).go(),
    _Kind.group => (db.delete(db.groups)..where((r) => r.id.equals(id))).go(),
    _Kind.folder => (db.delete(
      db.snippetFolders,
    )..where((r) => r.id.equals(id))).go(),
    _Kind.snippet => (db.delete(
      db.snippets,
    )..where((r) => r.id.equals(id))).go(),
  };
}

/// Pairing credentials or metadata can no longer be read on this device.
class SyncStorageFailure implements Exception {
  /// Creates a local storage failure.
  const SyncStorageFailure();
}

/// Sync pauses instead of sharing placeholders for unreadable credentials.
class UnreadableSyncSecrets implements Exception {
  /// Creates the error.
  const UnreadableSyncSecrets();
}

/// Committed configuration is waiting for live tunnel cleanup.
class SyncCleanupPending implements Exception {
  /// Creates the retryable error.
  const SyncCleanupPending();
}

/// An active terminal or connection attempt still uses the saved route.
class SyncRouteInUse implements Exception {
  /// Creates the error.
  const SyncRouteInUse();
}

/// A changed address must not inherit a local agent-forwarding grant.
class SyncForwardingEnabled implements Exception {
  /// Creates the error.
  const SyncForwardingEnabled();
}
