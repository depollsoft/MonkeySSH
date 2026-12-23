import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/snippet_key_tokens.dart';
import '../database/database.dart';

/// Setting that records that snippets saved before key tokens existed were
/// escaped, so [SnippetRepository.escapeLegacyKeyTokens] runs only once.
const snippetKeyTokensEscapedSetting = 'snippet_key_tokens_escaped';

/// Repository for managing snippets.
class SnippetRepository {
  /// Creates a new [SnippetRepository].
  SnippetRepository(this._db);

  final AppDatabase _db;

  /// Get all snippets.
  Future<List<Snippet>> getAll() => _orderedSnippetsQuery().get();

  /// Watch all snippets.
  Stream<List<Snippet>> watchAll() => _orderedSnippetsQuery().watch();

  /// Get a snippet by ID.
  Future<Snippet?> getById(int id) => (_db.select(
    _db.snippets,
  )..where((s) => s.id.equals(id))).getSingleOrNull();

  /// Insert a new snippet.
  Future<int> insert(SnippetsCompanion snippet) async {
    final sortOrder = snippet.sortOrder.present
        ? snippet.sortOrder
        : Value(await _nextSnippetSortOrder());
    return _db
        .into(_db.snippets)
        .insert(snippet.copyWith(sortOrder: sortOrder));
  }

  /// Reorders all snippets to match [orderedIds].
  Future<void> reorderByIds(List<int> orderedIds) async {
    if (orderedIds.isEmpty) {
      return;
    }

    await _db.transaction(() async {
      for (var index = 0; index < orderedIds.length; index += 1) {
        await (_db.update(_db.snippets)
              ..where((s) => s.id.equals(orderedIds[index])))
            .write(SnippetsCompanion(sortOrder: Value(index)));
      }
    });
  }

  /// Update an existing snippet.
  Future<bool> update(Snippet snippet) =>
      _db.update(_db.snippets).replace(snippet);

  /// Delete a snippet, detaching it from every host that ran it on connect.
  ///
  /// Those hosts keep their cached `autoConnectCommand`.
  Future<int> delete(int id) => _db.transaction(() async {
    await (_db.update(_db.hosts)
          ..where((h) => h.autoConnectSnippetId.equals(id)))
        .write(const HostsCompanion(autoConnectSnippetId: Value<int?>(null)));
    return (_db.delete(_db.snippets)..where((s) => s.id.equals(id))).go();
  });

  /// Escapes `{key:...}` and `{delay:...}` in snippets saved before those
  /// became key tokens, once per database, so a snippet such as
  /// `db.c.createIndex({key:1})` keeps sending exactly what it did.
  ///
  /// Returns how many snippets changed. Later runs do nothing, so snippets
  /// written with tokens after the upgrade are never touched.
  Future<int> escapeLegacyKeyTokens() async {
    if (await keyTokensReady()) {
      return 0;
    }
    return _db.transaction(() => escapeLegacySnippetKeyTokensIn(_db));
  }

  /// Whether stored snippets are safe to read with key tokens: the upgrade
  /// in [escapeLegacyKeyTokens] has run. Startup runs it. If it failed there,
  /// this stays false and callers treat every snippet as plain text, so an
  /// old `{key:esc}` is never pressed. The snippet editor retries the upgrade
  /// before it reads or saves a snippet, and refuses to save while it fails,
  /// so no snippet is written for key tokens before the upgrade has run.
  Future<bool> keyTokensReady() async {
    try {
      final done =
          await (_db.select(_db.settings)
                ..where((s) => s.key.equals(snippetKeyTokensEscapedSetting)))
              .getSingleOrNull();
      return done != null;
    } on Object {
      return false;
    }
  }

  /// Increment usage count.
  Future<bool> incrementUsage(int id) async {
    final updated =
        await (_db.update(_db.snippets)..where((s) => s.id.equals(id))).write(
          SnippetsCompanion.custom(
            usageCount: _db.snippets.usageCount + const Constant(1),
            lastUsedAt: Variable(DateTime.now()),
          ),
        );
    return updated > 0;
  }

  // Snippet folders

  /// Get all folders.
  Future<List<SnippetFolder>> getAllFolders() => _orderedFoldersQuery().get();

  /// Watch all folders.
  Stream<List<SnippetFolder>> watchAllFolders() =>
      _orderedFoldersQuery().watch();

  /// Insert a folder.
  Future<int> insertFolder(SnippetFoldersCompanion folder) async {
    final sortOrder = folder.sortOrder.present
        ? folder.sortOrder
        : Value(await _nextFolderSortOrder());
    return _db
        .into(_db.snippetFolders)
        .insert(folder.copyWith(sortOrder: sortOrder));
  }

  /// Delete a folder, moving its snippets back to No folder.
  Future<int> deleteFolder(int id) => _db.transaction(() async {
    await (_db.update(_db.snippets)..where((s) => s.folderId.equals(id))).write(
      const SnippetsCompanion(folderId: Value<int?>(null)),
    );
    await (_db.update(_db.snippetFolders)..where((f) => f.parentId.equals(id)))
        .write(const SnippetFoldersCompanion(parentId: Value<int?>(null)));
    return (_db.delete(_db.snippetFolders)..where((f) => f.id.equals(id))).go();
  });

  SimpleSelectStatement<$SnippetsTable, Snippet> _orderedSnippetsQuery() =>
      _db.select(_db.snippets)..orderBy([
        (s) => OrderingTerm.asc(s.sortOrder),
        (s) => OrderingTerm.asc(s.id),
      ]);

  SimpleSelectStatement<$SnippetFoldersTable, SnippetFolder>
  _orderedFoldersQuery() => _db.select(_db.snippetFolders)
    ..orderBy([
      (f) => OrderingTerm.asc(f.sortOrder),
      (f) => OrderingTerm.asc(f.id),
    ]);

  Future<int> _nextSnippetSortOrder() async {
    final expression = _db.snippets.sortOrder.max();
    final row = await (_db.selectOnly(
      _db.snippets,
    )..addColumns([expression])).getSingleOrNull();
    return (row?.read(expression) ?? -1) + 1;
  }

  Future<int> _nextFolderSortOrder() async {
    final expression = _db.snippetFolders.sortOrder.max();
    final row = await (_db.selectOnly(
      _db.snippetFolders,
    )..addColumns([expression])).getSingleOrNull();
    return (row?.read(expression) ?? -1) + 1;
  }
}

/// Provider for [SnippetRepository].
final snippetRepositoryProvider = Provider<SnippetRepository>(
  (ref) => SnippetRepository(ref.watch(databaseProvider)),
);

/// The body of [SnippetRepository.escapeLegacyKeyTokens], for callers that
/// already run inside a transaction on [db], such as a data import. Does
/// nothing once the setting [snippetKeyTokensEscapedSetting] exists, and
/// writes it when done.
Future<int> escapeLegacySnippetKeyTokensIn(AppDatabase db) async {
  final done =
      await (db.select(db.settings)
            ..where((s) => s.key.equals(snippetKeyTokensEscapedSetting)))
          .getSingleOrNull();
  if (done != null) {
    return 0;
  }
  var changed = 0;
  for (final snippet in await db.select(db.snippets).get()) {
    final escaped = escapeSnippetKeyTokens(snippet.command);
    if (escaped == snippet.command) {
      continue;
    }
    await (db.update(db.snippets)..where((s) => s.id.equals(snippet.id))).write(
      SnippetsCompanion(command: Value(escaped)),
    );
    changed++;
  }
  await markSnippetKeyTokensEscaped(db);
  return changed;
}

/// Records that every stored snippet is already written for key tokens.
Future<void> markSnippetKeyTokensEscaped(AppDatabase db) => db
    .into(db.settings)
    .insertOnConflictUpdate(
      SettingsCompanion.insert(
        key: snippetKeyTokensEscapedSetting,
        value: 'true',
      ),
    );
