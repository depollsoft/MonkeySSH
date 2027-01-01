import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/host_agent_features.dart';
import '../../domain/models/host_notifications.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/port_proxy_name.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/settings_service.dart';
import '../database/database.dart';
import '../security/secret_encryption_service.dart';
import 'plaintext_cache.dart';

/// Repository for managing host entities.
class HostRepository {
  /// Creates a new [HostRepository].
  HostRepository(
    this._db,
    this._secretEncryptionService, {
    DiagnosticsLogService? diagnosticsLog,
  }) : _diagnosticsLog = diagnosticsLog ?? DiagnosticsLogService.instance;

  final AppDatabase _db;
  final SecretEncryptionService _secretEncryptionService;
  final DiagnosticsLogService _diagnosticsLog;
  late final _decryptCache = PlaintextCache(_secretEncryptionService);

  final _undecryptablePasswordHostIds = <int>{};

  /// Clears cached decrypted secret plaintexts.
  void clearDecryptionCache() {
    _decryptCache.clear();
  }

  /// Whether the saved password needs to be re-entered after a failed read.
  bool hasUnreadablePassword(int hostId) =>
      _undecryptablePasswordHostIds.contains(hostId);

  /// Number of cached decrypted secret plaintexts.
  @visibleForTesting
  int get debugDecryptionCacheSize => _decryptCache.length;

  /// Get all hosts.
  Future<List<Host>> getAll() => _orderedHostsQuery().get().then(_decryptHosts);

  /// Watch all hosts.
  Stream<List<Host>> watchAll() =>
      _orderedHostsQuery().watch().asyncMap(_decryptHosts);

  /// Watches all hosts with passwords cleared, without decrypting secrets.
  Stream<List<Host>> watchHostMetadata() => _orderedHostsQuery().watch().map(
    (hosts) => [
      for (final host in hosts)
        if (host.password == null)
          host
        else
          host.copyWith(password: const Value(null)),
    ],
  );

  /// Fires whenever the hosts table changes without reading or decrypting secrets.
  Stream<void> watchHostChanges() => (_db.selectOnly(
    _db.hosts,
  )..addColumns([_db.hosts.id])).watch().map((_) {});

  /// The hosts to connect to when the app opens, in display order. Other
  /// hosts' passwords are not decrypted.
  Future<List<Host>> getConnectOnLaunchHosts() =>
      (_orderedHostsQuery()..where((host) => host.connectOnLaunch)).get().then(
        _decryptHosts,
      );

  /// Returns all saved host IDs without reading or decrypting secrets.
  Future<List<int>> getHostIds() async {
    final rows =
        await (_db.selectOnly(_db.hosts)
              ..addColumns([_db.hosts.id])
              ..orderBy([
                OrderingTerm.asc(_db.hosts.sortOrder),
                OrderingTerm.asc(_db.hosts.id),
              ]))
            .get();
    return [for (final row in rows) row.read(_db.hosts.id)!];
  }

  /// Returns saved host labels keyed by host ID without decrypting secrets.
  Future<Map<int, String>> getHostLabels() async {
    final rows = await (_db.selectOnly(
      _db.hosts,
    )..addColumns([_db.hosts.id, _db.hosts.label])).get();
    return {
      for (final row in rows)
        row.read(_db.hosts.id)!: row.read(_db.hosts.label)!,
    };
  }

  /// Returns each host's mux session name and notification preferences without
  /// reading or decrypting secrets.
  Future<Map<int, ({String? sessionName, HostNotificationPrefs prefs})>>
  getHostNotificationSettings() async {
    final rows =
        await (_db.selectOnly(_db.hosts)..addColumns([
              _db.hosts.id,
              _db.hosts.tmuxSessionName,
              _db.hosts.notifyAgentAttention,
              _db.hosts.notifyAgentFinished,
              _db.hosts.notifyWindowAlerts,
              _db.hosts.notifyShellNotifications,
              _db.hosts.pushWhenClosed,
              _db.hosts.notificationsMutedUntilMs,
            ]))
            .get();
    return {
      for (final row in rows)
        row.read(_db.hosts.id)!: (
          sessionName: switch (row.read(_db.hosts.tmuxSessionName)?.trim()) {
            final String name when name.isNotEmpty => name,
            _ => null,
          },
          prefs: _notificationPrefsFromRow(row),
        ),
    };
  }

  /// Reads a single host's notification preferences without decrypting secrets,
  /// or `null` when no saved host has [hostId].
  Future<HostNotificationPrefs?> getNotificationPrefs(int hostId) async {
    final row = await _notificationPrefsQuery(hostId).getSingleOrNull();
    return row == null ? null : _notificationPrefsFromRow(row);
  }

  /// Watches a single host's notification preferences without decrypting
  /// secrets. Emits default preferences when [hostId] does not exist.
  Stream<HostNotificationPrefs> watchNotificationPrefs(int hostId) =>
      _notificationPrefsQuery(hostId)
          .watchSingleOrNull()
          .map(
            (row) => row == null
                ? const HostNotificationPrefs()
                : _notificationPrefsFromRow(row),
          )
          .distinct();

  /// Apply the user's choice to the latest row. A preset sets all four kinds
  /// together, while a single switch or mute retains any intervening edits.
  Future<bool> updateAlertPreferences(int hostId, HostAlertEdit edit) =>
      _db.transaction(() async {
        final previous = await getNotificationPrefs(hostId);
        if (previous == null) return false;
        final next = edit(previous);
        if (next == previous) return true;
        return updateFields(
          hostId,
          HostsCompanion(
            notifyAgentAttention: Value(next.agentAttention),
            notifyAgentFinished: Value(next.agentFinished),
            notifyWindowAlerts: Value(next.windowAlerts),
            notifyShellNotifications: Value(next.shellNotifications),
            notificationsMutedUntilMs: Value(next.mutedUntilMs),
          ),
        );
      });

  /// Reads a single host's agent feature flags without decrypting secrets, or
  /// `null` when no saved host has [hostId].
  Future<HostAgentFeatures?> getAgentFeatures(int hostId) async {
    final row = await _agentFeaturesQuery(hostId).getSingleOrNull();
    return row == null ? null : _agentFeaturesFromRow(row);
  }

  /// Watches a single host's agent feature flags without decrypting secrets.
  /// Emits default (disabled) flags when [hostId] does not exist.
  Stream<HostAgentFeatures> watchAgentFeatures(int hostId) =>
      _agentFeaturesQuery(hostId)
          .watchSingleOrNull()
          .map(
            (row) => row == null
                ? const HostAgentFeatures()
                : _agentFeaturesFromRow(row),
          )
          .distinct();

  /// Reads all hosts' agent feature flags keyed by host ID without decrypting
  /// secrets.
  Future<Map<int, HostAgentFeatures>> getAllAgentFeatures() async {
    final rows = await _allAgentFeaturesQuery().get();
    return {
      for (final row in rows)
        row.read(_db.hosts.id)!: _agentFeaturesFromRow(row),
    };
  }

  /// Watches all hosts' agent feature flags keyed by host ID without
  /// decrypting secrets.
  Stream<Map<int, HostAgentFeatures>> watchAllAgentFeatures() =>
      _allAgentFeaturesQuery()
          .watch()
          .map(
            (rows) => {
              for (final row in rows)
                row.read(_db.hosts.id)!: _agentFeaturesFromRow(row),
            },
          )
          .distinct(mapEquals);

  /// Get a host by ID.
  Future<Host?> getById(int id) async {
    final host = await (_db.select(
      _db.hosts,
    )..where((h) => h.id.equals(id))).getSingleOrNull();
    if (host == null) {
      return null;
    }
    return _decryptHost(host);
  }

  /// Watch a single host by ID.
  Stream<Host?> watchById(int id) =>
      (_db.select(
        _db.hosts,
      )..where((h) => h.id.equals(id))).watchSingleOrNull().asyncMap(
        (host) => host == null ? Future.value() : _decryptHost(host),
      );

  /// Resolves this host's collision-free custom or generated proxy name.
  Future<String> resolveProxyName({
    required int hostId,
    required String label,
    String? customName,
  }) async {
    final rows =
        await (_db.selectOnly(_db.hosts)..addColumns([
              _db.hosts.id,
              _db.hosts.label,
              _db.hosts.portProxyName,
            ]))
            .get();
    final normalizedCustomName = normalizeOptionalStoredPortProxyName(
      customName,
    );
    if (normalizedCustomName != null &&
        isReservedSavedForwardProxyName(normalizedCustomName)) {
      throw PortProxyNameConflictException(normalizedCustomName);
    }
    final customNamesById = <int, String>{};
    final hosts = [
      for (final row in rows)
        (
          id: row.read(_db.hosts.id)!,
          label: row.read(_db.hosts.id) == hostId
              ? label
              : row.read(_db.hosts.label) ?? '',
        ),
    ];
    if (!hosts.any((host) => host.id == hostId)) {
      hosts.add((id: hostId, label: label));
    }
    for (final row in rows) {
      final id = row.read(_db.hosts.id)!;
      final name = normalizeOptionalStoredPortProxyName(
        id == hostId ? customName : row.read(_db.hosts.portProxyName),
      );
      if (name != null) {
        customNamesById[id] = name;
      }
    }
    if (normalizedCustomName != null) {
      customNamesById[hostId] = normalizedCustomName;
      if (customNamesById.entries.any(
        (entry) => entry.key != hostId && entry.value == normalizedCustomName,
      )) {
        throw PortProxyNameConflictException(normalizedCustomName);
      }
    }

    final generatedHosts = hosts
        .where((host) => !customNamesById.containsKey(host.id))
        .toList(growable: false);
    final existingGeneratedNames = resolveGeneratedPortProxyNames(
      generatedHosts,
      reservedNames: normalizedCustomName == null
          ? customNamesById.values
          : customNamesById.entries
                .where((entry) => entry.key != hostId)
                .map((entry) => entry.value),
    );
    if (normalizedCustomName != null) {
      if (existingGeneratedNames.values.contains(normalizedCustomName)) {
        throw PortProxyNameConflictException(normalizedCustomName);
      }
      return normalizedCustomName;
    }
    return existingGeneratedNames[hostId] ?? generatedPortProxySlug(label);
  }

  /// Insert a new host.
  Future<int> insert(HostsCompanion host) async {
    if (host.portProxyName.present && host.portProxyName.value != null) {
      await validateProxyName(
        hostId: -1,
        label: host.label.value,
        customName: host.portProxyName.value,
      );
    }
    final encryptedHost = await _encryptHostCompanion(
      host.copyWith(
        sortOrder: host.sortOrder.present
            ? host.sortOrder
            : Value(await _nextSortOrder()),
      ),
    );
    return _db.into(_db.hosts).insert(encryptedHost);
  }

  /// Validates a custom proxy name against every saved alias.
  Future<void> validateProxyName({
    required int hostId,
    required String label,
    String? customName,
  }) async {
    if (normalizeOptionalStoredPortProxyName(customName) == null) {
      return;
    }
    await resolveProxyName(
      hostId: hostId,
      label: label,
      customName: customName,
    );
  }

  /// Reorders all hosts to match [orderedIds].
  Future<void> reorderByIds(List<int> orderedIds) async {
    if (orderedIds.isEmpty) {
      return;
    }

    await _db.transaction(() async {
      for (var index = 0; index < orderedIds.length; index += 1) {
        await (_db.update(_db.hosts)
              ..where((h) => h.id.equals(orderedIds[index])))
            .write(HostsCompanion(sortOrder: Value(index)));
      }
    });
  }

  /// Duplicate an existing host and its port forwards.
  Future<int> duplicate(Host host) => _db.transaction(() async {
    final duplicateHostId = await insert(
      host
          .toCompanion(false)
          .copyWith(
            id: const Value.absent(),
            label: Value('${host.label} (copy)'),
            createdAt: const Value.absent(),
            updatedAt: const Value.absent(),
            lastConnectedAt: const Value(null),
            notificationsMutedUntilMs: const Value(null),
            portProxyName: const Value(null),
            sortOrder: const Value.absent(),
          ),
    );

    final portForwards = await (_db.select(
      _db.portForwards,
    )..where((portForward) => portForward.hostId.equals(host.id))).get();

    for (final portForward in portForwards) {
      await _db
          .into(_db.portForwards)
          .insert(
            portForward
                .toCompanion(false)
                .copyWith(
                  id: const Value.absent(),
                  hostId: Value(duplicateHostId),
                  createdAt: const Value.absent(),
                ),
          );
    }

    return duplicateHostId;
  });

  /// Update an existing host.
  Future<bool> update(Host host) async {
    final generation = _decryptCache.generation;
    final previousStoredPassword = await _storedPasswordForHost(host.id);
    final preservesUnreadablePassword =
        _undecryptablePasswordHostIds.contains(host.id) &&
        (host.password == null || host.password!.isEmpty) &&
        previousStoredPassword != null;
    final encryptedPassword = preservesUnreadablePassword
        ? previousStoredPassword
        : await _secretEncryptionService.encryptNullable(host.password);
    final updated = await _db
        .update(_db.hosts)
        .replace(host.copyWith(password: Value(encryptedPassword)));
    if (updated && !preservesUnreadablePassword) {
      _undecryptablePasswordHostIds.remove(host.id);
      _decryptCache
        ..remove(previousStoredPassword)
        ..remember(encryptedPassword, host.password, generation, isWrite: true);
    }
    return updated;
  }

  /// Delete a host.
  Future<int> delete(int id) async {
    final host = await (_db.select(
      _db.hosts,
    )..where((h) => h.id.equals(id))).getSingleOrNull();
    if (host == null) {
      return 0;
    }
    final previousStoredPassword = host.password;
    final deleted = await _db.transaction(() async {
      await (_db.delete(
        _db.portForwards,
      )..where((portForward) => portForward.hostId.equals(id))).go();
      // Device-local chat and window data for this host goes with it.
      for (final prefix in [
        ...SettingKeys.acpComposerDraftHostPrefixes(id),
        '${SettingKeys.acpInlineTranscriptPrefix}[$id,',
        '${SettingKeys.acpWorkspaceInstructionsPrefix}[$id,',
        '${SettingKeys.acpModelProvidersPrefix}[$id,',
        '${SettingKeys.lastViewedWindowPrefix}[$id,',
      ]) {
        await (_db.delete(
          _db.settings,
        )..where((setting) => settingKeyStartsWith(setting.key, prefix))).go();
      }
      final savedAgentConfig =
          await (_db.select(_db.settings)
                ..where((s) => s.key.equals(SettingKeys.acpAgentConfig)))
              .getSingleOrNull();
      if (savedAgentConfig != null) {
        try {
          final decoded = jsonDecode(savedAgentConfig.value);
          if (decoded is Map<String, dynamic> &&
              decoded.remove(id.toString()) != null) {
            if (decoded.isEmpty) {
              await (_db.delete(
                _db.settings,
              )..where((s) => s.key.equals(SettingKeys.acpAgentConfig))).go();
            } else {
              await _db
                  .into(_db.settings)
                  .insertOnConflictUpdate(
                    SettingsCompanion.insert(
                      key: SettingKeys.acpAgentConfig,
                      value: jsonEncode(decoded),
                    ),
                  );
            }
          }
        } on FormatException {
          // Leave corrupted JSON untouched.
        }
      }
      return (_db.delete(_db.hosts)..where((h) => h.id.equals(id))).go();
    });
    if (deleted > 0) {
      _decryptCache.remove(previousStoredPassword);
      _undecryptablePasswordHostIds.remove(id);
    }
    return deleted;
  }

  /// Applies a partial column update to a single host.
  ///
  /// Unlike [update], this never rewrites columns the caller did not set, so a
  /// stale in-memory [Host] snapshot cannot clobber fields changed elsewhere.
  /// The `password` column is always left untouched here; use [update] for
  /// credential changes so the secret is encrypted and cached correctly.
  Future<bool> updateFields(int id, HostsCompanion changes) async {
    final updatedRows =
        await (_db.update(_db.hosts)..where((h) => h.id.equals(id))).write(
          changes.copyWith(
            id: const Value.absent(),
            password: const Value.absent(),
          ),
        );
    return updatedRows > 0;
  }

  /// Switch only the login that was verified. Resolve the jump chain in
  /// the same transaction, then compare the target in the write itself.
  /// [matchesSession] must only consult local state, never contact the server.
  Future<bool> switchVerifiedLoginKey(
    Host verified,
    SshKey key, {
    required Future<bool> Function() matchesSession,
    required bool removePassword,
  }) => _db.transaction(() async {
    if (!await matchesSession()) return false;
    // Sync can change just the private key or passphrase. Check the
    // persisted credentials in this transaction before retiring the old key.
    final savedKey = await (_db.select(
      _db.sshKeys,
    )..where((k) => k.id.equals(key.id))).getSingleOrNull();
    if (savedKey == null ||
        savedKey.publicKey != key.publicKey ||
        key.privateKey.isEmpty) {
      return false;
    }
    // The password prompt follows the initial switch. Never remove a
    // different password or switch back to a key changed in the meantime.
    final storedPassword = removePassword
        ? await _storedPasswordForHost(verified.id)
        : null;
    try {
      if (removePassword &&
          (verified.password == null ||
              await _secretEncryptionService.decryptNullable(storedPassword) !=
                  verified.password)) {
        return false;
      }
      if (await _secretEncryptionService.decryptNullable(savedKey.privateKey) !=
              key.privateKey ||
          await _secretEncryptionService.decryptNullable(savedKey.passphrase) !=
              key.passphrase) {
        return false;
      }
    } on FormatException {
      return false;
    }
    final updated =
        await (_db.update(_db.hosts)..where(
              (h) =>
                  h.id.equals(verified.id) &
                  h.createdAt.equals(verified.createdAt) &
                  h.hostname.equals(verified.hostname) &
                  h.port.equals(verified.port) &
                  h.username.equals(verified.username) &
                  h.jumpHostId.equalsNullable(verified.jumpHostId) &
                  h.requirePostQuantum.equals(verified.requirePostQuantum) &
                  h.keyId.equalsNullable(
                    removePassword ? key.id : verified.keyId,
                  ),
            ))
            .write(
              HostsCompanion(
                keyId: Value(key.id),
                password: removePassword
                    ? const Value(null)
                    : const Value.absent(),
                updatedAt: Value(DateTime.now()),
              ),
            );
    if (updated == 1 && removePassword) {
      _undecryptablePasswordHostIds.remove(verified.id);
      _decryptCache.remove(storedPassword);
    }
    return updated == 1;
  });

  /// Change just the project list on the latest row. A host edit or sync may
  /// have arrived while the folder or terminal theme picker was open.
  Future<bool> _editProjects(
    Host original,
    HostProjectSettings? Function(Host, HostProjectSettings) edit,
  ) => _db.transaction(() async {
    final host = await (_db.select(
      _db.hosts,
    )..where((h) => h.id.equals(original.id))).getSingleOrNull();
    if (host == null ||
        !host.supportsProjects ||
        host.createdAt != original.createdAt ||
        host.hostname != original.hostname ||
        host.port != original.port ||
        host.username != original.username ||
        host.jumpHostId != original.jumpHostId ||
        host.keyId != original.keyId ||
        host.projectBackend != original.projectBackend ||
        host.tmuxSessionName != original.tmuxSessionName) {
      return false;
    }
    final updated = edit(
      host,
      decodeHostProjectSettings(host.projectDirectories),
    );
    if (updated == null) return false;
    return updateFields(
      host.id,
      HostsCompanion(
        projectDirectories: Value(
          encodeHostProjects(updated.entries, primary: updated.primary),
        ),
        updatedAt: Value(DateTime.now()),
      ),
    );
  });

  /// Adds a folder unless its name or directory was taken in the meantime.
  Future<bool> addProject(Host original, HostProject project) =>
      _editProjects(original, (host, settings) {
        final entries = settings.entries;
        final taken = [
          if (host.tmuxSessionName != null) host.tmuxSessionName!.trim(),
          for (final entry in entries) entry.name,
        ];
        if (validateProjectName(
                  project.name,
                  taken,
                  backend: host.projectBackend,
                ) !=
                null ||
            validateProjectDirectory(project.directory) != null ||
            host.tmuxWorkingDirectory?.trim() == project.directory ||
            entries.any((entry) => entry.directory == project.directory)) {
          return null;
        }
        return (entries: [...entries, project], primary: settings.primary);
      });

  /// Changes one appearance of an existing project without touching siblings.
  Future<bool> saveProjectTheme(
    Host original,
    HostProject project,
    String themeId, {
    required bool isDark,
  }) => _editProjects(original, (host, settings) {
    ProjectThemes update(ProjectThemes current) => isDark
        ? (light: current.light, dark: themeId)
        : (light: themeId, dark: current.dark);
    if (host.tmuxSessionName?.trim() == project.name) {
      if ((host.tmuxWorkingDirectory?.trim() ?? '') != project.directory) {
        return null;
      }
      return (entries: settings.entries, primary: update(settings.primary));
    }
    final entries = settings.entries;
    final index = entries.indexWhere(
      (entry) =>
          entry.name == project.name && entry.directory == project.directory,
    );
    if (index < 0) return null;
    entries[index] = HostProject(
      name: project.name,
      directory: project.directory,
      themes: update(entries[index].themes),
    );
    return settings;
  });

  /// Enable or disable automatic forwarding of newly opened remote ports.
  Future<bool> setAutoForwardPorts(int id, {required bool enabled}) =>
      updateFields(id, HostsCompanion(autoForwardPorts: Value(enabled)));

  /// Update last connected timestamp.
  Future<bool> updateLastConnected(int id) =>
      updateFields(id, HostsCompanion(lastConnectedAt: Value(DateTime.now())));

  Future<List<Host>> _decryptHosts(List<Host> hosts) =>
      Future.wait(hosts.map(_decryptHost));

  Future<Host> _decryptHost(Host host) async {
    final storedPassword = host.password;
    if (storedPassword == null || storedPassword.isEmpty) {
      _undecryptablePasswordHostIds.remove(host.id);
      return host;
    }

    final decryptedPassword = await _cachedDecryptOrMigratePassword(
      host.id,
      storedPassword,
    );
    return host.copyWith(password: Value(decryptedPassword));
  }

  Future<String?> _cachedDecryptOrMigratePassword(
    int hostId,
    String storedPassword,
  ) async {
    final generation = _decryptCache.generation;
    final cached = _decryptCache.lookup(storedPassword);
    if (cached != null) {
      _undecryptablePasswordHostIds.remove(hostId);
      return cached;
    }
    // A damaged encrypted envelope is not a legacy plaintext password.
    if (_secretEncryptionService.isEncryptedValue(storedPassword)) {
      try {
        final decryptedPassword = await _decryptCache.decrypt(
          storedPassword,
          generation,
        );
        _undecryptablePasswordHostIds.remove(hostId);
        return decryptedPassword;
      } on FormatException catch (error) {
        // Keep the host usable without allowing metadata writes to erase the
        // ciphertext if secure storage loses its encryption key.
        if (_undecryptablePasswordHostIds.add(hostId)) {
          _diagnosticsLog.warning(
            'host.secrets',
            'password_decryption_failed',
            fields: {
              'hostId': hostId,
              'errorType': error.runtimeType.toString(),
            },
          );
        }
        return null;
      }
    }

    _undecryptablePasswordHostIds.remove(hostId);
    final encryptedPassword = await _secretEncryptionService.encryptNullable(
      storedPassword,
    );
    if (encryptedPassword != null && encryptedPassword != storedPassword) {
      await (_db.update(_db.hosts)..where(
            (h) => h.id.equals(hostId) & h.password.equals(storedPassword),
          ))
          .write(HostsCompanion(password: Value(encryptedPassword)));
      _decryptCache.remember(encryptedPassword, storedPassword, generation);
    }
    return storedPassword;
  }

  Future<String?> _storedPasswordForHost(int id) async {
    final row = await (_db.select(
      _db.hosts,
    )..where((h) => h.id.equals(id))).getSingleOrNull();
    return row?.password;
  }

  Future<HostsCompanion> _encryptHostCompanion(HostsCompanion host) async {
    if (!host.password.present || host.password.value == null) {
      return host;
    }
    final encryptedPassword = await _secretEncryptionService.encryptNullable(
      host.password.value,
    );
    return host.copyWith(password: Value(encryptedPassword));
  }

  SimpleSelectStatement<$HostsTable, Host> _orderedHostsQuery() =>
      _db.select(_db.hosts)..orderBy([
        (h) => OrderingTerm.asc(h.sortOrder),
        (h) => OrderingTerm.asc(h.id),
      ]);

  JoinedSelectStatement<$HostsTable, Host> _notificationPrefsQuery(
    int hostId,
  ) => _db.selectOnly(_db.hosts)
    ..addColumns([
      _db.hosts.notifyAgentAttention,
      _db.hosts.notifyAgentFinished,
      _db.hosts.notifyWindowAlerts,
      _db.hosts.notifyShellNotifications,
      _db.hosts.pushWhenClosed,
      _db.hosts.notificationsMutedUntilMs,
    ])
    ..where(_db.hosts.id.equals(hostId));

  HostNotificationPrefs _notificationPrefsFromRow(TypedResult row) =>
      HostNotificationPrefs(
        agentAttention: row.read(_db.hosts.notifyAgentAttention) ?? true,
        agentFinished: row.read(_db.hosts.notifyAgentFinished) ?? true,
        windowAlerts: row.read(_db.hosts.notifyWindowAlerts) ?? true,
        shellNotifications:
            row.read(_db.hosts.notifyShellNotifications) ?? true,
        pushWhenClosed: row.read(_db.hosts.pushWhenClosed) ?? true,
        mutedUntilMs: row.read(_db.hosts.notificationsMutedUntilMs),
      );

  JoinedSelectStatement<$HostsTable, Host> _agentFeaturesQuery(int hostId) =>
      _db.selectOnly(_db.hosts)
        ..addColumns([_db.hosts.agentHandoff, _db.hosts.agentOrchestrator])
        ..where(_db.hosts.id.equals(hostId));

  JoinedSelectStatement<$HostsTable, Host> _allAgentFeaturesQuery() =>
      _db.selectOnly(_db.hosts)..addColumns([
        _db.hosts.id,
        _db.hosts.agentHandoff,
        _db.hosts.agentOrchestrator,
      ]);

  HostAgentFeatures _agentFeaturesFromRow(TypedResult row) => HostAgentFeatures(
    agentHandoff: row.read(_db.hosts.agentHandoff) ?? false,
    agentOrchestrator: row.read(_db.hosts.agentOrchestrator) ?? false,
  );

  Future<int> _nextSortOrder() async {
    final expression = _db.hosts.sortOrder.max();
    final row = await (_db.selectOnly(
      _db.hosts,
    )..addColumns([expression])).getSingleOrNull();
    return (row?.read(expression) ?? -1) + 1;
  }
}

/// Provider for [HostRepository].
final hostRepositoryProvider = Provider<HostRepository>((ref) {
  final repository = HostRepository(
    ref.watch(databaseProvider),
    ref.watch(secretEncryptionServiceProvider),
  );
  ref.listen<AuthState>(authStateProvider, (_, next) {
    if (next == AuthState.locked) {
      repository.clearDecryptionCache();
    }
  });
  return repository;
});
