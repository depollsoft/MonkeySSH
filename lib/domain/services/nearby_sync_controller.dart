import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/key_repository.dart';
import '../../data/repositories/nearby_sync_repository.dart';
import '../../data/security/secret_encryption_service.dart';
import '../models/monetization.dart';
import 'auth_service.dart';
import 'monetization_service.dart';
import 'nearby_group.dart';
import 'nearby_network.dart';
import 'settings_service.dart';
import 'sync_snapshot.dart';

/// Release platforms with the local network permissions and QR scanner.
bool get supportsNearbySync =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android);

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
  String? _enrollment;
  Timer? _debounce;
  Timer? _retry;
  bool _allowed = false;
  bool _starting = false;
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
  void setAllowed({required bool allowed}) {
    if (allowed == _allowed) return;
    _allowed = allowed;
    if (allowed) {
      unawaited(_start());
    } else {
      _stop();
    }
    notifyListeners();
  }

  /// Links this installation after explicit local approval.
  Future<void> enroll(String code) async {
    if (!_allowed) throw StateError('Sync unavailable');
    NearbyGroup(code);
    await _repository.enroll(code);
    if (!_allowed) throw StateError('Sync paused');
  }

  /// Only call after authenticating the user to reveal the QR.
  Future<String> pairingCode() async {
    final value = _enrollment;
    if (!_allowed || value == null) throw StateError('Unavailable');
    final code = await _repository.secrets.decryptNullable(value);
    if (!_allowed || value != _enrollment || code == null) {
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
    if (issue == null || !issue.choices.containsKey(token)) return;
    _decisions[issue.id] = token;
    conflict = null;
    // The peer will see our choice on the following exchange, even when
    // choosing the local value didn't cause a database table notification.
    final generation = _generation;
    await syncNow();
    if (_generation == generation &&
        conflict == null &&
        _decisions.isNotEmpty) {
      await syncNow();
    }
  }

  void _stop() {
    _generation++;
    _network?.close();
    _network = null;
    _changes?.cancel().ignore();
    _changes = null;
    _retry?.cancel();
    _debounce?.cancel();
    _decisions.clear();
    conflict = null;
    checking = false;
    _starting = false;
    problem = null;
  }

  Future<void> _start() async {
    final value = _enrollment;
    if (!_allowed || value == null || _starting || _network != null) return;
    _starting = true;
    final generation = _generation;
    bool active() => generation == _generation;
    try {
      final code = await pairingCode();
      if (!active()) return;
      final network = _network = _networkFactory(
        group: NearbyGroup(code),
        snapshot: () => _repository.reconcile(
          enrollment: value,
          active: active,
          decisions: _decisions,
        ),
        accept: (remote) async {
          await _repository.reconcile(
            enrollment: value,
            active: active,
            remote: remote,
            decisions: _decisions,
          );
          if (!active()) return;
          if (conflict case final issue?
              when remote.containsKey(issue.recordId)) {
            conflict = null;
          }
        },
        onReceipt: () {
          if (!active()) return;
          lastReceipt = DateTime.now();
          problem = null;
          notifyListeners();
        },
        onError: (error) {
          if (active()) _error(error);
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
      _retry = Timer.periodic(
        const Duration(minutes: 1),
        (_) => unawaited(network.sync()),
      );
    } on Object catch (error) {
      if (active()) {
        _network?.close();
        _network = null;
        _error(error);
      }
    } finally {
      if (active()) _starting = false;
    }
  }

  void _error(Object error) {
    if (error is SyncConflict) {
      conflict = error;
    } else {
      problem = switch (error) {
        UnreadableSyncSecrets() =>
          'Check saved passwords and keys. A secret could not be read.',
        SyncForwardingEnabled() => 'Turn off SSH agent forwarding before syncing a changed host address.',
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
      await _start();
      if (generation != _generation) return;
      await _network?.sync();
      if (lastReceipt == before && problem == null) {
        await Future<void>.delayed(const Duration(seconds: 3));
      }
      if (generation == _generation && lastReceipt == before) {
        problem ??= 'No reply yet. Open MonkeySSH on another paired device on the same Wi-Fi.';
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
    ),
  );
  void update() {
    final auth = ref.read(authStateProvider);
    final paid = ref.read(monetizationStateProvider).asData?.value;
    controller.setAllowed(
      allowed:
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
          (auth == AuthState.unlocked || auth == AuthState.notConfigured) &&
          paid?.allowsFeature(MonetizationFeature.migrationImportExport) ==
              true,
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
