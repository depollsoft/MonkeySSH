import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/key_repository.dart';
import '../../data/repositories/nearby_sync_repository.dart';
import '../../data/security/secret_encryption_service.dart';
import '../models/initial_sync.dart';
import '../models/monetization.dart';
import 'auth_service.dart';
import 'monetization_service.dart';
import 'nearby_group.dart';
import 'nearby_network.dart';
import 'port_forward_runtime_service.dart';
import 'settings_service.dart';
import 'ssh_service.dart';
import 'sync_snapshot.dart';
import 'user_engagement.dart';

/// Platforms with local network discovery and a pairing flow.
bool get supportsNearbySync =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.macOS);

/// Creates one disposable transport per unlocked foreground session.
typedef NearbyNetworkFactory = NearbyNetwork Function({
  required NearbyGroup group,
  required Future<SyncLibrary> Function() snapshot,
  required Future<void> Function(SyncLibrary) accept,
  required void Function() onReceipt,
  required void Function(Object) onError,
});

/// Keeps the link across launches, but opens sockets only in the foreground
/// while the user has access to the unlocked library.
class NearbySyncController extends ChangeNotifier {
  /// Creates a controller for a device library.
  NearbySyncController(
    this._repository, {
    NearbyNetworkFactory networkFactory = NearbyNetwork.new,
  }) : _networkFactory = networkFactory {
    _enrollments = _repository.enrollment.distinct().listen((value) {
      _stop();
      _enrollment = value;
      lastReceipt = null;
      unawaited(_start());
      notifyListeners();
    }, onError: _error);
  }

  final NearbySyncRepository _repository;
  final NearbyNetworkFactory _networkFactory;
  late final StreamSubscription<String?> _enrollments;
  StreamSubscription<void>? _changes;
  NearbyNetwork? _network;
  NearbyNetwork? _reader;
  String? _enrollment;
  Timer? _debounce;
  EngagementTimer? _retry;
  bool _allowed = false;
  Future<void>? _starting;
  bool _disposed = false;

  /// QR material is available only while unlocked and in the foreground.
  bool get canPair => _allowed && !_disposed;

  /// A biometric sheet can finish just before the platform resumes us.
  /// Never start network activity or reveal a code until both gates reopen.
  Future<bool> waitForPairing() async {
    if (canPair) return true;
    if (_disposed) return false;
    final ready = Completer<void>();
    void changed() {
      if (canPair && !ready.isCompleted) ready.complete();
    }

    addListener(changed);
    try {
      await ready.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      return canPair;
    } finally {
      removeListener(changed);
    }
  }

  int _generation = 0;
  final _decisions = <String, String>{};

  /// Whether this installation belongs to a nearby group.
  bool get enabled => _enrollment != null;

  /// Last authenticated receipt during this run.
  DateTime? lastReceipt;

  /// Current user-visible problem, with no exception or network data.
  String? problem;

  /// Concurrent edits waiting for a choice.
  SyncConflict? conflict;

  /// Whether an explicit check is still running.
  bool checking = false;

  /// Reconciles lifecycle, app lock and entitlement changes.
  void setAllowed({required bool allowed, bool transient = false}) {
    if (allowed == _allowed) {
      if (!allowed &&
          !transient &&
          (conflict != null || _decisions.isNotEmpty)) {
        _stop();
        notifyListeners();
      }
      return;
    }
    _allowed = allowed;
    if (allowed) {
      unawaited(_start());
    } else {
      _stop(transient: transient);
    }
    notifyListeners();
  }

  /// Request a read-only comparison after trust and local authentication.
  Future<InitialSyncPreview> previewJoin(
    String code, {
    required bool Function() current,
  }) => _withMembers(
    code,
    current,
    (members, active) =>
        _repository.previewJoin(code: code, members: members, active: active),
  );

  /// Re-read the group and commit only the reviewed combination.
  Future<void> join(
    String code,
    InitialSyncPreview preview,
    InitialSyncMode mode, {
    required bool Function() current,
  }) => _withMembers(
    code,
    current,
    (members, active) => _repository.join(
      code: code,
      members: members,
      active: active,
      preview: preview,
      mode: mode,
    ),
  );

  /// Close any temporary browse when the preview is dismissed.
  void cancelPreview() {
    _reader?.close();
    _reader = null;
  }

  Future<T> _withMembers<T>(
    String code,
    bool Function() current,
    Future<T> Function(List<SyncLibrary>, bool Function()) apply,
  ) async {
    if (!canPair || enabled || !current() || _reader != null) {
      throw StateError('Pairing unavailable');
    }
    final generation = _generation;
    final replies = InitialSyncReplies();
    Object? failure;
    final reader = _networkFactory(
      group: NearbyGroup.preview(code),
      snapshot: () async => const {},
      accept: (library) async {
        if (failure != null) return;
        try {
          replies.add(library);
        } on PreviewSizeExceeded catch (error) {
          failure = error;
        }
      },
      onReceipt: () {},
      onError: (error) => failure ??= error,
    );
    _reader = reader;
    bool active() =>
        canPair &&
        !enabled &&
        generation == _generation &&
        identical(_reader, reader) &&
        current();
    try {
      await reader.start().timeout(const Duration(seconds: 10));
      if (!active()) throw StateError('Pairing interrupted');
      // Retire slow and stale advertisements at the sampling deadline.
      // Fully acknowledged replies are still usable after the sockets close.
      await reader.sync().timeout(
        const Duration(seconds: 30),
        onTimeout: reader.close,
      );
      if (!active()) throw StateError('Pairing interrupted');
      if (failure case final Exception problem) throw problem;
      if (failure != null) throw StateError('Preview failed');
      if (replies.members.isEmpty) throw const NoSyncMember();
      return await apply(replies.members, active);
    } finally {
      if (identical(_reader, reader)) cancelPreview();
    }
  }

  /// Starts a new group after explicit local approval.
  Future<void> enroll(String code) async {
    if (!_allowed) throw StateError('Sync unavailable');
    NearbyGroup(code);
    await _repository.enroll(code);
  }

  /// Only call after authenticating the user to reveal the QR.
  Future<String> pairingCode() async {
    final value = _enrollment;
    if (!_allowed || value == null) throw StateError('Unavailable');
    final code = await _repository.readPairingCode(value);
    if (!_allowed || value != _enrollment) {
      throw StateError('Unavailable');
    }
    return code;
  }

  /// Leaves this group without erasing the library.
  Future<void> forget() async {
    _stop();
    await _repository.forget();
  }

  /// Resolves only the versions shown, then asks the peer again.
  Future<void> choose(String token) async {
    final issue = conflict;
    final enrollment = _enrollment;
    if (!canPair ||
        enrollment == null ||
        issue == null ||
        !issue.choices.containsKey(token)) {
      return;
    }
    _decisions[issue.id] = token;
    // The peer will see our choice on the following exchange, even when
    // choosing the local value didn't cause a database table notification.
    final generation = _generation;
    if (issue.localOnly) {
      try {
        await _repository.reconcile(
          enrollment: enrollment,
          active: () => generation == _generation,
          decisions: _decisions,
        );
        if (generation != _generation) return;
        _decisions.remove(issue.id);
        conflict = null;
        problem = null;
        notifyListeners();
      } on Object catch (error) {
        if (generation == _generation) _error(error);
      }
      return;
    }
    await syncNow();
    if (_generation == generation && conflict == null) {
      _decisions.remove(issue.id);
      await syncNow();
    }
  }

  void _stop({bool transient = false}) {
    _generation++;
    cancelPreview();
    _network?.close();
    _network = null;
    _changes?.cancel().ignore();
    _changes = null;
    _retry?.cancel();
    _retry = null;
    _debounce?.cancel();
    if (!transient) {
      _decisions.clear();
      conflict = null;
      problem = null;
    }
    checking = false;
    _starting = null;
  }

  Future<void> _start() {
    final value = _enrollment;
    if (!_allowed || value == null) return Future.value();
    final starting = _starting;
    if (starting != null) return starting;
    if (_network != null) return Future.value();
    _retry ??= EngagementTimer(
      interacting: const Duration(minutes: 1),
      watching: const Duration(minutes: 2),
      idle: const Duration(minutes: 5),
      onTick: () {
        final network = _network;
        if (network == null) {
          unawaited(_start());
        } else if (_starting == null) {
          unawaited(network.sync());
        }
      },
    );
    return _starting = _open(value, _generation);
  }

  Future<void> _open(String value, int generation) async {
    bool active() => generation == _generation;
    try {
      final code = await pairingCode();
      if (!active()) return;
      final network = _network = _networkFactory(
        group: NearbyGroup(code),
        snapshot: () async {
          final library = await _repository.reconcile(
            enrollment: value,
            active: active,
            decisions: _decisions,
          );
          if (active() && conflict?.localOnly == true) {
            _decisions.remove(conflict!.id);
            conflict = null;
            notifyListeners();
          }
          return library;
        },
        accept: (remote) async {
          final merged = await _repository.reconcile(
            enrollment: value,
            active: active,
            remote: remote,
            decisions: _decisions,
          );
          if (!active()) return;
          if (conflict case final issue? when issue.resolvedBy(merged)) {
            conflict = null;
            _decisions.clear();
            notifyListeners();
          }
        },
        onReceipt: () {
          if (!active()) return;
          if (_repository.hasPendingCleanup) {
            _error(const SyncCleanupPending());
            return;
          }
          lastReceipt = DateTime.now();
          problem = null;
          notifyListeners();
        },
        onError: (error) {
          if (!active()) return;
          if (error is NearbyAddressChanged) {
            _stop(transient: true);
            // The new browse starts an exchange for every paired service it
            // finds. Keep unresolved decisions across the network change.
            lastReceipt = null;
            problem = null;
            notifyListeners();
            unawaited(_start());
            return;
          }
          _error(error);
        },
      );
      await network.start();
      if (!active()) return;
      _changes = _repository.changes.listen((_) {
        _debounce?.cancel();
        _debounce = Timer(
          const Duration(seconds: 1),
          () => unawaited(network.sync()),
        );
      }, onError: _error);
    } on Object catch (error) {
      if (active()) {
        _network?.close();
        _network = null;
        _error(error);
      }
    } finally {
      if (active()) _starting = null;
    }
  }

  void _error(Object error) {
    if (error is SyncConflict) {
      problem = null;
      conflict = error;
    } else {
      problem = switch (error) {
        SyncCleanupPending() => 'A tunnel could not be stopped. Tap Sync now to retry, or disconnect the affected session.',
        SyncSchemaMismatch() =>
          'Update MonkeySSH on both devices to use the same sync format.',
        SyncStorageFailure() => 'Couldn’t read local pairing data. Unlock this device or leave and rejoin the group.',
        SyncSizeLimitExceeded() => 'The library exceeds the 5 MiB sync limit. Save an encrypted backup, then reduce the library size.',
        UnreadableSyncSecrets() =>
          'Check saved passwords and keys. A secret could not be read.',
        SyncRouteInUse() => 'Disconnect sessions using the changed host or jump host, then tap Sync now.',
        SyncForwardingEnabled() => 'Turn off SSH agent forwarding on hosts that use the changed route, including hosts that connect through a jump host.',
        FormatException() => 'Couldn’t merge this library. Check host and folder references and update both apps.',
        _ => 'Sync interrupted. Check local network access and try again.',
      };
    }
    notifyListeners();
  }

  /// Requests an exchange now and distinguishes discovery from receipt.
  Future<void> syncNow() async {
    if (!_allowed || !enabled || checking) return;
    final generation = _generation;
    final before = lastReceipt;
    checking = true;
    problem = null;
    notifyListeners();
    try {
      if (_repository.hasPendingCleanup) {
        try {
          await _repository.retryCleanup();
        } on SyncCleanupPending catch (error) {
          if (generation == _generation) _error(error);
          return;
        }
        if (generation != _generation) return;
      }
      await _start();
      if (generation != _generation) return;
      await _network?.sync();
      if (generation != _generation) return;
      if (lastReceipt == before && problem == null && conflict == null) {
        await Future<void>.delayed(const Duration(seconds: 3));
      }
      if (generation == _generation &&
          lastReceipt == before &&
          conflict == null) {
        problem ??= 'No reply yet. Open MonkeySSH on another paired device on the same local network.';
      }
    } finally {
      if (generation == _generation) {
        checking = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _stop();
    _enrollments.cancel().ignore();
    super.dispose();
  }
}

final _pairedProvider = StreamProvider<bool>(
  (ref) => ref
      .watch(settingsServiceProvider)
      .watchString(SettingKeys.nearbySyncKey)
      .map((value) => value != null)
      .distinct(),
);

/// Keep discovery, billing and credential dependencies lazy when sync is off.
final nearbySyncStartupProvider = Provider<void>((ref) {
  if (ref.watch(_pairedProvider).asData?.value == true) {
    ref.watch(nearbySyncProvider);
  }
});

/// App-scoped owner. Discovery is off until enrollment and stops on lock.
final nearbySyncProvider = Provider<NearbySyncController>((ref) {
  final controller = NearbySyncController(
    NearbySyncRepository(
      ref.watch(databaseProvider),
      ref.watch(hostRepositoryProvider),
      ref.watch(keyRepositoryProvider),
      ref.watch(secretEncryptionServiceProvider),
      isRouteInUse: (id) =>
          ref.read(activeSessionsProvider.notifier).isHostRouteInUse(id),
      onStopForward: (old, {required deleted}) async {
        if (!ref.mounted) return;
        await stopPortForwardOnConnectedSessions(
          sessions: ref.read(activeSessionsProvider.notifier),
          portForward: old,
          deleted: deleted,
          committed: true,
        );
      },
      onHostsChanged: (removed) async {
        if (!ref.mounted) return;
        final sessions = ref.read(activeSessionsProvider.notifier);
        for (final id in removed) {
          for (final connection in sessions.getConnectionsForHost(id)) {
            await sessions
                .getSession(connection)
                ?.configureAutomaticPortForwarding(enabled: false);
          }
        }
        if (ref.mounted) {
          await sessions.reconfigureAutomaticPortForwardingForConnectedHosts();
        }
      },
    ),
  );
  void update() {
    final auth = ref.read(authStateProvider);
    final paid = ref.read(monetizationStateProvider).asData?.value;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final authorized =
        (auth == AuthState.unlocked || auth == AuthState.notConfigured) &&
        paid?.allowsFeature(MonetizationFeature.migrationImportExport) == true;
    controller.setAllowed(
      allowed: authorized && lifecycle == AppLifecycleState.resumed,
      transient: authorized && lifecycle == AppLifecycleState.inactive,
    );
  }

  final lifecycle = AppLifecycleListener(onStateChange: (_) => update());
  ref
    ..listen(authStateProvider, (_, _) => update())
    ..listen(monetizationStateProvider, (_, _) => update())
    ..onDispose(lifecycle.dispose)
    ..onDispose(controller.dispose);
  update();
  return controller;
});
