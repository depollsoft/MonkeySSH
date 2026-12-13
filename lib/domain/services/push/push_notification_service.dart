import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/database/database.dart' show HostsCompanion;
import '../../../data/repositories/host_repository.dart';
import '../../models/acp_session_state.dart';
import '../../models/host_notifications.dart';
import '../../models/remote_multiplexer.dart';
import '../acp_session_manager.dart';
import '../diagnostics_log_service.dart';
import '../monkeymux_service.dart';
import '../serial_task_queue.dart';
import '../settings_service.dart';
import '../ssh_exec_queue.dart';
import '../ssh_service.dart';
import '../telemetry_service.dart';
import 'push_crypto.dart';
import 'push_device_store.dart';
import 'push_event.dart';
import 'push_local_alerts.dart';
import 'push_messaging_gateway.dart';
import 'push_notification_context.dart';
import 'push_registration_outcome.dart';

/// Android channel for closed-app events that wait on the user (approvals,
/// questions). The Firebase Function names the same id.
const pushAgentAttentionChannelId = 'agent-attention';

/// Android channel for routine closed-app events (finished turns, window
/// alerts), at the default importance: they sound and show in the status bar
/// but do not pop up. The Firebase Function names the same id.
const pushAgentUpdatesChannelId = 'agent-updates-v2';

/// The first routine channel, created at low importance, which put finished
/// turns in the collapsed Silent section next to the SSH connection
/// notification. Android never lets an app raise an existing channel's
/// importance, so it is replaced and deleted.
const _legacyPushAgentUpdatesChannelId = 'agent-updates';

/// How often the app refreshes its presence with hosts. MonkeyMux treats a
/// report older than 45 seconds as stale.
const pushPresenceHeartbeatInterval = Duration(seconds: 20);

/// Tickets older than this are renewed. The Firebase Function refuses
/// tickets older than 90 days.
const pushTicketRefreshAge = Duration(days: 7);

/// First retry delay for a failed ticket renewal or FCM unregistration; it
/// doubles on each failure up to [pushRegistrationRetryMax].
const pushRegistrationRetryInterval = Duration(minutes: 1);

/// Longest delay between retries of a failed ticket renewal. Each renewal
/// spends an App Check attestation, so a long outage must not burn quota.
const pushRegistrationRetryMax = Duration(hours: 1);

/// How long before a host that lacked push support is asked again, in case
/// its MonkeyMux was updated on the same connection.
const pushUnsupportedRetryInterval = Duration(minutes: 10);

const _enabledSettingKey = 'push_notifications_enabled';
const _registeredHostsSettingKey = 'push_notifications_registered_hosts';
const _pendingUnregisterSettingKey = 'push_notifications_pending_unregister';
// Named for the FCM token deletion it replaced, so a pending one carries over.
const _unregisterPendingKey = 'push_notifications_token_delete_pending';
const _optOutPendingKey = 'push_notifications_opt_out_pending';
const _autoInitDisablePendingKey =
    'push_notifications_auto_init_disable_pending';
const _diagnosticsCategory = 'push';

/// Whether this run can offer push notifications: a Firebase build on iOS or
/// Android whose Firebase app initialized.
final pushNotificationsAvailableProvider = Provider<bool>(
  (ref) =>
      ref.watch(telemetryServiceProvider).status ==
      TelemetryServiceStatus.ready,
);

/// Firebase Messaging, App Check and the registration callable.
final pushMessagingGatewayProvider = Provider<PushMessagingGateway>(
  (ref) => FirebasePushMessagingGateway(),
);

/// Secure storage for the device key and registration.
final pushDeviceStoreProvider = Provider<PushDeviceStore>(
  (ref) => PushDeviceStore(),
);

/// Creates the Android notification channels pushes are shown on.
final pushNotificationChannelInstallerProvider =
    Provider<Future<void> Function()>((ref) => installPushNotificationChannels);

/// The clock push bookkeeping uses; replaced in tests.
final pushClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Whether a backgrounded app can keep raising its own notifications. Only
/// Android's background service keeps the app running; iOS suspends it.
final pushLocalPresenceSupportedProvider = Provider<bool>(
  (ref) => defaultTargetPlatform == TargetPlatform.android,
);

/// Whether a window bar, which raises local window alerts, is mounted for a
/// connection.
final pushLocalAlertListenerProvider = Provider<bool Function(int)>(
  (ref) => pushLocalAlertListeners.contains,
);

/// The native agent bridges on a host whose events the app is receiving, and
/// so raises local notifications for while backgrounded.
final pushLocalBridgesProvider = Provider<List<String> Function(int)>((ref) {
  final manager = ref.watch(acpSessionManagerProvider);
  return (hostId) => [
    for (final session in manager.state.sessions)
      if (session.key.hostId == hostId &&
          session.status == AcpConnectionStatus.ready)
        session.key.bridgeId,
  ];
});

/// Lists the saved host ids, used to resolve host references.
final pushHostIdsProvider = Provider<Future<List<int>> Function()>((ref) {
  final repository = ref.watch(hostRepositoryProvider);
  return repository.getHostIds;
});

/// A saved host's configured MonkeyMux session (null when it has none) and
/// its notification preferences.
typedef PushHostSettings = ({String? sessionName, HostNotificationPrefs prefs});

/// Every saved host's [PushHostSettings].
final pushHostSettingsProvider =
    Provider<Future<Map<int, PushHostSettings>> Function()>((ref) {
      final repository = ref.watch(hostRepositoryProvider);
      return repository.getHostNotificationSettings;
    });

/// Saves whether a host may push while MonkeySSH is closed.
final pushHostPushWriterProvider =
    Provider<Future<void> Function(int hostId, {required bool enabled})>((ref) {
      final repository = ref.watch(hostRepositoryProvider);
      return (hostId, {required enabled}) async {
        await repository.updateFields(
          hostId,
          HostsCompanion(pushWhenClosed: Value(enabled)),
        );
      };
    });

/// Fires whenever saved hosts change, including their notification
/// preferences.
final pushHostChangesProvider = Provider<Stream<void> Function()>((ref) {
  final repository = ref.watch(hostRepositoryProvider);
  return repository.watchHostChanges;
});

/// Whether the app shows notifications that remote programs post, the
/// app-wide switch in Settings.
final pushTerminalNotificationsEnabledProvider = Provider<bool Function()>(
  (ref) =>
      () => ref.read(terminalNotificationsNotifierProvider),
);

/// Picks the connection that registers each saved host with its machine.
///
/// The machine keeps one registration per saved host and moves it to the
/// session that registered last, so two live connections of one saved host
/// on different sessions would take it from each other in turn, and the one
/// that lost would stay silent. The connection on the saved host's configured
/// session registers; when none is on it (or nothing is configured), the
/// most recently opened connection does.
Set<int> pushRegistrantConnections(
  Iterable<PushHostLink> links,
  Map<int, String?> configuredSessions,
) {
  final best = <int, PushHostLink>{};
  bool onConfigured(PushHostLink link) =>
      link.sessionName == configuredSessions[link.hostId];
  for (final link in links) {
    final current = best[link.hostId];
    if (current == null ||
        (onConfigured(link) && !onConfigured(current)) ||
        (onConfigured(link) == onConfigured(current) &&
            link.connectionId > current.connectionId)) {
      best[link.hostId] = link;
    }
  }
  return {for (final link in best.values) link.connectionId};
}

/// Lists the live MonkeyMux attachments push can reach right now.
final pushHostLinksProvider = Provider<List<PushHostLink> Function()>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final monkeyMux = ref.watch(monkeyMuxServiceProvider);
  return () => [
    for (final session in sshService.allSessions)
      if (session.remoteMuxBackend == RemoteMuxBackend.monkeyMux &&
          (session.remoteMuxSessionName?.trim().isNotEmpty ?? false) &&
          !isAppReviewDemoSession(session))
        _SshPushHostLink(session, monkeyMux),
  ];
});

/// Creates the Android channels pushes are shown on. Safe to call again; it
/// also runs in the background isolate before a push is posted.
Future<void> installPushNotificationChannels() async {
  if (defaultTargetPlatform != TargetPlatform.android) return;
  try {
    final android = FlutterLocalNotificationsPlugin()
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    await android?.createNotificationChannel(
      const AndroidNotificationChannel(
        pushAgentAttentionChannelId,
        'Agent attention',
        description:
            'Agents waiting for you while MonkeySSH is closed: approvals and '
            'questions.',
        importance: Importance.high,
      ),
    );
    // Channels decide sound and heads-up display on Android 8 and later.
    await android?.createNotificationChannel(
      const AndroidNotificationChannel(
        pushAgentUpdatesChannelId,
        'Agent updates',
        description:
            'Finished agent turns and terminal alerts while MonkeySSH is '
            'closed.',
      ),
    );
    await android?.deleteNotificationChannel(
      channelId: _legacyPushAgentUpdatesChannelId,
    );
  } on MissingPluginException {
    // Tests run without platform plugins.
  }
}

/// One live MonkeyMux attachment the app can send push operations to.
abstract interface class PushHostLink {
  /// The SSH connection.
  int get connectionId;

  /// The saved host.
  int get hostId;

  /// The attached MonkeyMux session.
  String get sessionName;

  /// The attach client id MonkeyMux knows this connection by.
  String get clientId;

  /// The window the terminal UI last published as active.
  String? get activeWindowId;

  /// Sends a push control operation.
  Future<MonkeyMuxPushControlResult> send(
    Map<String, Object?> command, {
    bool lowPriority = false,
  });
}

class _SshPushHostLink implements PushHostLink {
  _SshPushHostLink(this._session, this._monkeyMux);

  final SshSession _session;
  final MonkeyMuxService _monkeyMux;

  @override
  int get connectionId => _session.connectionId;

  @override
  int get hostId => _session.hostId;

  @override
  String get sessionName => _session.remoteMuxSessionName!.trim();

  @override
  String get clientId => _session.monkeyMuxClientId;

  @override
  String? get activeWindowId => _session.activeMuxWindowId;

  @override
  Future<MonkeyMuxPushControlResult> send(
    Map<String, Object?> command, {
    bool lowPriority = false,
  }) => _monkeyMux.runPushControl(
    _session,
    sessionName,
    command,
    priority: lowPriority ? SshExecPriority.low : SshExecPriority.normal,
  );
}

/// Outcome of "Send test notification".
enum PushTestOutcome {
  /// The relay accepted the submission. Receipt is unconfirmed.
  sent,

  /// No host is connected through MonkeyMux.
  noConnectedHost,

  /// Hosts are connected, but push is off for each of them.
  noEnabledHost,

  /// This MonkeyMux cannot test the selected registration.
  hostNeedsUpdate,

  /// The helper did not confirm the selector used for this attempt.
  targetUnverified,

  /// The device is rate limited or over its hourly cap.
  rateLimited,

  /// Registration recovery was requested. The test itself is never replayed.
  registrationRejected,

  /// The tested registration or destination is no longer current.
  registrationChanged,

  /// The selected link could not register this device.
  registrationUnavailable,

  /// Anything else.
  failed,
}

/// The result of one test. Only the unlocked UI resolves the saved label.
@immutable
class PushTestResult {
  /// Creates a result without retaining any registration credentials.
  const PushTestResult(this.outcome, {this.hostId});

  /// The relay response or the reason no submission could be made.
  final PushTestOutcome outcome;

  /// The saved host confirmed by the helper for this test, when available.
  final int? hostId;
}

/// Push notification settings and status.
@immutable
class PushNotificationState {
  /// Creates the state.
  const PushNotificationState({
    this.available = false,
    this.loaded = false,
    this.enabled = false,
    this.busy = false,
    this.disabledHostIds = const <int>{},
    this.registeredHostIds = const <int>{},
    this.failure,
  });

  /// Whether this build and platform support the feature.
  final bool available;

  /// Whether persisted settings have been read.
  final bool loaded;

  /// Whether the user opted in and the device is registered.
  final bool enabled;

  /// Whether an opt-in, opt-out or host change is running.
  final bool busy;

  /// Hosts the user turned push off for.
  final Set<int> disabledHostIds;

  /// Hosts that have accepted this device's registration.
  final Set<int> registeredHostIds;

  /// Why the last opt-in failed, if it did.
  final PushSetupFailure? failure;

  /// Returns a copy with the given fields replaced.
  PushNotificationState copyWith({
    bool? loaded,
    bool? enabled,
    bool? busy,
    Set<int>? disabledHostIds,
    Set<int>? registeredHostIds,
    PushSetupFailure? failure,
    bool clearFailure = false,
  }) => PushNotificationState(
    available: available,
    loaded: loaded ?? this.loaded,
    enabled: enabled ?? this.enabled,
    busy: busy ?? this.busy,
    disabledHostIds: disabledHostIds ?? this.disabledHostIds,
    registeredHostIds: registeredHostIds ?? this.registeredHostIds,
    failure: clearFailure ? null : (failure ?? this.failure),
  );
}

typedef _LinkKey = ({int connectionId, int hostId, String sessionName});

/// The registration acknowledged by this link, independent of later renewals.
typedef _LinkRegistration = ({
  String deviceId,
  String ticket,
  String hostRef,
  String events,
  String? testTarget,
});

/// What a link last told its host about this device.
enum _Presence { idle, viewing, local }

/// FCM repair for the current ticket. Further refusals of that ticket must
/// not unregister the same installation again while issuance is pending.
enum _FcmRepair { none, needed, unregistered }

/// Owns opt-in, registration with hosts, presence and message decoding.
class PushNotificationController extends Notifier<PushNotificationState> {
  late SettingsService _settings;
  late PushDeviceStore _store;
  late PushMessagingGateway _gateway;
  late DiagnosticsLogger _log;
  late TelemetryService _telemetry;
  late List<PushHostLink> Function() _links;
  late Future<List<int>> Function() _hostIds;
  late Future<Map<int, PushHostSettings>> Function() _hostSettings;
  late Future<void> Function(int hostId, {required bool enabled})
  _writeHostPush;
  late bool Function() _terminalNotificationsEnabled;
  StreamSubscription<void>? _hostChanges;
  Map<int, PushHostSettings>? _lastHostSettings;
  late Future<void> Function() _installChannel;
  late PushNotificationContextStore _contextStore;
  late Future<Map<int, String>> Function() _hostLabels;

  /// Whether the stored notification context may be out of date: after a
  /// load, an opt-in, or a change to the saved hosts.
  bool _contextDirty = true;
  String? _lastContext;
  late DateTime Function() _now;
  late bool _localPresenceSupported;
  late bool Function(int) _hasAlertListener;
  late List<String> Function(int) _localBridges;

  PushDeviceSecrets? _secrets;
  final _registered = <_LinkKey, _LinkRegistration>{};
  final _lastPresence = <_LinkKey, _Presence>{};
  final _unsupported = <_LinkKey, DateTime>{};
  Set<int> _registeredHostIds = <int>{};
  Map<int, Set<String>> _pendingUnregister = <int, Set<String>>{};
  final _operations = SerialTaskQueue();
  Future<Map<int, PushHostSettings>?>? _syncFuture;
  bool _syncQueued = false;
  bool _optingOut = false;
  bool _foreground = true;
  int? _viewedHostId;
  int? _viewedConnectionId;
  PushNativeChat? _viewedChat;
  Timer? _heartbeat;
  StreamSubscription<String>? _registrations;
  bool _disposed = false;
  bool _refreshNeeded = false;
  // A ticket a host reported as refused; it is not offered again.
  String? _refusedTicket;
  _FcmRepair _repair = _FcmRepair.none;
  bool _refreshRunning = false;
  bool _resumedDuringRefresh = false;
  // Two distinct callbacks suffice to prove at least one differs from
  // the saved ticket, regardless of how many duplicate echoes arrive.
  final _reportedDuringRefresh = <String>{};
  bool _failedBeforeTicket = false;
  DateTime? _lastRefreshFailure;
  int _refreshFailures = 0;
  bool _unregisterPending = false;
  bool _autoInitDisablePending = false;
  DateTime? _lastUnregisterAttempt;
  // Whether FCM registered this app instance this run or a previous one; an
  // unregistration only makes sense then (iOS cannot unregister before its
  // first check-in).
  bool _fcmRegistered = false;

  @override
  PushNotificationState build() {
    final available = ref.watch(pushNotificationsAvailableProvider);
    _settings = ref.watch(settingsServiceProvider);
    _store = ref.watch(pushDeviceStoreProvider);
    _gateway = ref.watch(pushMessagingGatewayProvider);
    _log = ref.watch(diagnosticsLoggerProvider);
    _telemetry = ref.watch(telemetryServiceProvider);
    _links = ref.watch(pushHostLinksProvider);
    _hostIds = ref.watch(pushHostIdsProvider);
    _hostSettings = ref.watch(pushHostSettingsProvider);
    _writeHostPush = ref.watch(pushHostPushWriterProvider);
    _terminalNotificationsEnabled = ref.watch(
      pushTerminalNotificationsEnabledProvider,
    );
    _installChannel = ref.watch(pushNotificationChannelInstallerProvider);
    _contextStore = ref.watch(pushNotificationContextStoreProvider);
    _hostLabels = ref.watch(pushHostLabelsProvider);
    _now = ref.watch(pushClockProvider);
    _localPresenceSupported = ref.watch(pushLocalPresenceSupportedProvider);
    _hasAlertListener = ref.watch(pushLocalAlertListenerProvider);
    _localBridges = ref.watch(pushLocalBridgesProvider);
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _heartbeat?.cancel();
      unawaited(_registrations?.cancel());
      unawaited(_hostChanges?.cancel());
    });
    if (available) {
      Future.microtask(_load);
      // A host's settings change in its edit screen as well as here.
      _hostChanges = ref.watch(pushHostChangesProvider)().listen((_) {
        // A renamed or deleted host changes what its notifications say.
        _contextDirty = true;
        if (state.loaded) unawaited(_reconcileHostPush());
      });
      // The app-wide switch for program notifications changes what every
      // registration asks for.
      ref.listen(terminalNotificationsNotifierProvider, (_, _) {
        _contextDirty = true;
        if (state.loaded) scheduleSync();
      });
    }
    return PushNotificationState(available: available);
  }

  Future<PushDeviceSecrets?> _loadSecrets() async {
    try {
      return await _store.load();
    } on Object catch (error) {
      // A keychain or keystore failure reads as "not registered" rather than
      // leaving settings stuck loading.
      _log.warning(
        _diagnosticsCategory,
        'secrets_unreadable',
        fields: {'errorType': error.runtimeType},
      );
      return null;
    }
  }

  Future<void> _load() async {
    if (_disposed) return;
    final enabled = await _settings.getBool(_enabledSettingKey);
    final disabledHosts = await _readDisabledHosts() ?? const <int>{};
    _registeredHostIds = _decodeIds(
      await _settings.getString(_registeredHostsSettingKey),
    );
    _pendingUnregister = _decodePending(
      await _settings.getString(_pendingUnregisterSettingKey),
    );
    _unregisterPending = await _settings.getBool(_unregisterPendingKey);
    _autoInitDisablePending = await _settings.getBool(
      _autoInitDisablePendingKey,
    );
    final prunedHosts = await _pruneDeletedHosts(disabledHosts);
    if (!enabled && await _settings.getBool(_optOutPendingKey)) {
      await _finishInterruptedOptOut();
    }
    var registered = false;
    if (enabled) {
      _secrets = await _loadSecrets();
      registered = _secrets?.isRegistered ?? false;
      if (registered) {
        _fcmRegistered = true;
        _listenForRegistrations();
        // Recreates the channel if the user cleared it in system settings.
        unawaited(_installChannel());
      }
    }
    if (!registered) {
      // The notification context holds the device key. An opt-out the app
      // was killed in, or a delete that failed, can leave it behind, so a
      // device without a registration removes it at every start.
      await _clearNotificationContext();
    }
    if (_disposed) return;
    // A host turned off whose registration is still on the books was turned
    // off by a run that ended before it could unregister. It stays off, and
    // its unregister is queued like any other that could not be sent.
    final unfinished = prunedHosts.intersection(_registeredHostIds);
    final deviceId = _secrets?.deviceId;
    final hostRefKey = _secrets?.hostRefKey;
    if (unfinished.isNotEmpty && deviceId != null && hostRefKey != null) {
      for (final hostId in unfinished) {
        final hostRef = await derivePushHostRef(
          hostRefKey: hostRefKey,
          hostId: hostId,
        );
        _pendingUnregister
            .putIfAbsent(hostId, () => <String>{})
            .add(_pendingEntry(deviceId, hostRef));
      }
      _registeredHostIds.removeAll(unfinished);
      await _persistHostBookkeeping();
    }
    if (_disposed) return;
    state = state.copyWith(
      loaded: true,
      enabled: registered,
      disabledHostIds: prunedHosts,
      registeredHostIds: Set.unmodifiable(_registeredHostIds),
    );
    if (registered) {
      // An FID that rotated while the app was not running never reaches
      // onRegistered, so compare the current one at every start. This is also
      // how a ticket sealing an FCM token from an older build moves to the FID.
      unawaited(_reconcileRegistration());
    }
    _restartHeartbeat();
    scheduleSync();
  }

  /// Completes an opt-out the app was killed in the middle of: every host
  /// that held the registration is unregistered on its next attach, the
  /// FCM registration is retired and the device key deleted.
  Future<void> _finishInterruptedOptOut() async {
    final deviceId = (await _loadSecrets())?.deviceId;
    if (deviceId != null) {
      for (final hostId in _registeredHostIds) {
        _pendingUnregister.putIfAbsent(hostId, () => <String>{}).add(deviceId);
      }
    }
    _registeredHostIds = <int>{};
    await _persistHostBookkeeping();
    // The interrupted opt-out had an FCM registration.
    _fcmRegistered = true;
    await _retireRegistration();
    try {
      await _store.clear();
    } on Object catch (error) {
      _log.warning(
        _diagnosticsCategory,
        'secrets_clear_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
    await _settings.setBool(_optOutPendingKey, value: false);
    _log.info(
      _diagnosticsCategory,
      'opt_out_resumed',
      fields: {'pendingHosts': _pendingUnregister.length},
    );
  }

  /// Turns closed-app notifications on: permission, FCM registration, device
  /// key, registration with the function, then registration with live hosts.
  Future<PushSetupFailure?> enable() => _operations.run(() async {
    if (!state.available || state.enabled) return null;
    state = state.copyWith(busy: true, clearFailure: true);
    // This opt-in turns auto-init back on anyway.
    if (_autoInitDisablePending) {
      _autoInitDisablePending = false;
      await _settings.setBool(_autoInitDisablePendingKey, value: false);
    }
    // An opt-out finished at start; nothing left to resume.
    await _settings.setBool(_optOutPendingKey, value: false);
    try {
      // Push is still on from an earlier run whose keys this run could not
      // read (a keychain error at start, say), so hosts may hold tickets for
      // its FID. Retire it like an opt-out that could not finish.
      if (await _settings.getBool(_enabledSettingKey)) {
        _unregisterPending = true;
        await _settings.setBool(_unregisterPendingKey, value: true);
        await _settings.setBool(_enabledSettingKey, value: false);
      }
      // An opt-out that could not delete the Firebase installation left its
      // FID behind. Registering that FID again with a new device key would let
      // hosts that missed the unregister deliver, through their old tickets,
      // pushes this device can no longer open. Delete it first, or fail.
      if (_unregisterPending) {
        await _retireRegistration();
        if (_unregisterPending) {
          throw const PushSetupException(
            PushSetupFailure.tokenUnavailable,
            outcome: PushRegistrationOutcome.cleanupPending,
          );
        }
      }
      if (!await _gateway.requestPermission()) {
        throw const PushSetupException(PushSetupFailure.permissionDenied);
      }
      await _gateway.setAutoInitEnabled(enabled: true);
      await _registerFid(await _currentFid());
      await _installChannel();
      await _settings.setBool(_enabledSettingKey, value: true);
      _listenForRegistrations();
      state = state.copyWith(enabled: true, busy: false);
      _recordAndroidRegistration(PushRegistrationPhase.optIn);
      _log.info(_diagnosticsCategory, 'opt_in');
      unawaited(_telemetry.logPushNotificationsToggled(enabled: true));
      _restartHeartbeat();
      scheduleSync();
      return null;
    } on PushSetupException catch (error) {
      _recordAndroidRegistration(PushRegistrationPhase.optIn, error);
      await _discardLocalRegistration();
      _log.warning(
        _diagnosticsCategory,
        'opt_in_failed',
        fields: {'failure': error.failure.name},
      );
      state = state.copyWith(busy: false, failure: error.failure);
      return error.failure;
    } on Object catch (error) {
      _recordAndroidRegistration(PushRegistrationPhase.optIn, error);
      await _discardLocalRegistration();
      _log.warning(
        _diagnosticsCategory,
        'opt_in_failed',
        fields: {'errorType': error.runtimeType},
      );
      state = state.copyWith(
        busy: false,
        failure: PushSetupFailure.registrationFailed,
      );
      return PushSetupFailure.registrationFailed;
    }
  });

  void _recordAndroidRegistration(
    PushRegistrationPhase phase, [
    Object? error,
  ]) {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final outcome = switch (error) {
      null => PushRegistrationOutcome.success,
      PushSetupException(failure: PushSetupFailure.permissionDenied) => null,
      PushSetupException(outcome: final outcome?) => outcome,
      PushSetupException(failure: PushSetupFailure.tokenUnavailable) =>
        PushRegistrationOutcome.fcmUnavailable,
      PushSetupException(failure: PushSetupFailure.appCheckFailed) =>
        PushRegistrationOutcome.appCheckFailed,
      _ => PushRegistrationOutcome.other,
    };
    if (outcome == null) return;
    _log.info(
      _diagnosticsCategory,
      'android_registration',
      fields: {'phase': phase.name, 'outcome': outcome.name},
    );
    unawaited(
      _telemetry.logAndroidPushRegistration(phase: phase, outcome: outcome),
    );
  }

  Future<String> _currentFid() async {
    final String? fid;
    try {
      fid = await _gateway.registerInstallation();
    } on PushSetupException {
      rethrow;
    } on TimeoutException {
      // On Android register() can succeed without a timely onRegistered
      // callback. Undo that registration when rolling back an opt-in.
      if (defaultTargetPlatform == TargetPlatform.android) {
        _fcmRegistered = true;
      }
      throw const PushSetupException(
        PushSetupFailure.tokenUnavailable,
        outcome: PushRegistrationOutcome.fcmTimeout,
      );
    } on Object {
      // APNs registration failures surface here on iOS.
      throw const PushSetupException(PushSetupFailure.tokenUnavailable);
    }
    if (fid == null || fid.isEmpty) {
      throw const PushSetupException(PushSetupFailure.tokenUnavailable);
    }
    _fcmRegistered = true;
    return fid;
  }

  /// Whether this app posts push notifications itself from data-only
  /// messages (Android, see push_background_message.dart).
  bool get _postsOwnNotifications =>
      defaultTargetPlatform == TargetPlatform.android;

  Future<void> _registerFid(String fid) async {
    // A renewal keeps the keys hosts' tickets are sealed to, even if the store
    // lost them meanwhile. Only an opt-in creates keys, after retiring any FID
    // hosts may hold.
    final secrets = _secrets ?? await _store.loadOrCreate();
    final appNotifications = _postsOwnNotifications;
    final registration = await _gateway.register(
      fid: fid,
      platform: defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android',
      deviceId: secrets.deviceId,
      appNotifications: appNotifications,
    );
    final next = secrets.withRegistration(
      deviceId: registration.deviceId,
      ticket: registration.ticket,
      tokenFingerprint: _fingerprint(fid),
      ticketIssuedAt: _now(),
      appNotifications: appNotifications,
    );
    await _store.save(next);
    _secrets = next;
  }

  /// Turns FCM auto-init off and deletes the Firebase installation, so a later
  /// opt-in registers a new FID and hosts that missed the unregister get 410
  /// for the old one. Each step that fails (offline, say) is persisted and
  /// retried on its own, because auto-init left on would register again.
  ///
  /// With [deleteInstallation] false it only unregisters from FCM, unless a
  /// deletion is already pending.
  Future<void> _retireRegistration({bool deleteInstallation = true}) async {
    _lastUnregisterAttempt = _now();
    var autoInitOff = true;
    try {
      await _gateway.setAutoInitEnabled(enabled: false);
    } on Object catch (error) {
      autoInitOff = false;
      _log.warning(
        _diagnosticsCategory,
        'auto_init_disable_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
    // Without a registration there is nothing to undo, and on iOS the call
    // fails until FCM has checked in, so it would be retried forever. A
    // pending unregistration means one existed when it was scheduled.
    var unregistered = true;
    if (_fcmRegistered || _unregisterPending) {
      try {
        if (deleteInstallation || _unregisterPending) {
          await _gateway.deleteInstallation();
        } else {
          await _gateway.unregisterInstallation();
        }
        _fcmRegistered = false;
      } on Object catch (error) {
        unregistered = false;
        _log.warning(
          _diagnosticsCategory,
          'fcm_unregister_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
    }
    if (_autoInitDisablePending == autoInitOff) {
      _autoInitDisablePending = !autoInitOff;
      await _settings.setBool(
        _autoInitDisablePendingKey,
        value: _autoInitDisablePending,
      );
    }
    if (_unregisterPending == unregistered) {
      _unregisterPending = !unregistered;
      await _settings.setBool(_unregisterPendingKey, value: _unregisterPending);
    }
  }

  /// Undoes a failed opt-in. Its ticket never left this device and the
  /// function keeps no state, so no host can send to the FID and unregistering
  /// is enough. Deleting the installation would also reset the ID that the
  /// other Firebase SDKs share.
  Future<void> _discardLocalRegistration() async {
    await _retireRegistration(deleteInstallation: false);
    await _clearNotificationContext();
    try {
      await _store.clear();
    } on Object catch (error) {
      _log.warning(
        _diagnosticsCategory,
        'secrets_clear_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
    _secrets = null;
    // An initial opt-in has no heartbeat yet. Retry any pending cleanup
    // even if the user stays on the settings screen.
    _restartHeartbeat();
  }

  /// Waits for a sync in progress, so nothing it was about to send to a host
  /// can arrive after an unregister.
  Future<void> _quiesceSync() async {
    for (var running = _syncFuture; running != null; running = _syncFuture) {
      await running;
    }
  }

  /// Turns closed-app notifications off: unregisters from reachable hosts,
  /// unregisters from FCM and deletes the device key.
  Future<void> disable() => _operations.run(() async {
    if (!state.enabled) return;
    state = state.copyWith(busy: true);
    _optingOut = true;
    // Saved before any remote work, so an app killed mid-way finishes the
    // opt-out at its next start instead of resuming push.
    await _settings.setBool(_optOutPendingKey, value: true);
    await _settings.setBool(_enabledSettingKey, value: false);
    try {
      await _quiesceSync();
      await _pruneDeletedHosts(state.disabledHostIds);
      final deviceId = _secrets?.deviceId;
      _heartbeat?.cancel();
      _heartbeat = null;
      await _registrations?.cancel();
      _registrations = null;
      if (deviceId != null) {
        // Every saved host's registration for this device goes.
        final reached = await _unregisterFromLiveHosts(
          hostIds: null,
          entryFor: (_) => deviceId,
        );
        for (final hostId in _registeredHostIds.difference(reached)) {
          _pendingUnregister
              .putIfAbsent(hostId, () => <String>{})
              .add(deviceId);
        }
      }
      _registeredHostIds = <int>{};
      _registered.clear();
      _lastPresence.clear();
      await _persistHostBookkeeping();
      await _retireRegistration();
      await _clearNotificationContext();
      try {
        await _store.clear();
      } on Object catch (error) {
        _log.warning(
          _diagnosticsCategory,
          'secrets_clear_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
      _secrets = null;
      _refreshNeeded = false;
      _repair = _FcmRepair.none;
      _lastRefreshFailure = null;
      _refreshFailures = 0;
      _refusedTicket = null;
      await _settings.setBool(_optOutPendingKey, value: false);
      _log.info(
        _diagnosticsCategory,
        'opt_out',
        fields: {
          'pendingHosts': _pendingUnregister.length,
          'unregisterPending': _unregisterPending,
        },
      );
      unawaited(_telemetry.logPushNotificationsToggled(enabled: false));
      state = state.copyWith(enabled: false, busy: false, clearFailure: true);
    } finally {
      _optingOut = false;
      _restartHeartbeat();
    }
  });

  /// Turns push on or off for one saved host, saving it on the host.
  Future<void> setHostEnabled(int hostId, {required bool enabled}) async {
    await _writeHostPush(hostId, enabled: enabled);
    await _applyHostEnabled(hostId, enabled: enabled);
  }

  /// The saved hosts that may not push while MonkeySSH is closed, or null
  /// when the hosts cannot be read.
  Future<Set<int>?> _readDisabledHosts() async {
    try {
      return {
        for (final MapEntry(:key, :value) in (await _hostSettings()).entries)
          if (!value.prefs.pushWhenClosed) key,
      };
    } on Object catch (error) {
      _log.debug(
        _diagnosticsCategory,
        'hosts_unreadable',
        fields: {'errorType': error.runtimeType},
      );
      return null;
    }
  }

  /// Applies host changes made elsewhere, such as the host edit screen:
  /// push turned off or on, and notification kinds, which a registration
  /// carries (the next sync registers again when they change).
  Future<void> _reconcileHostPush() async {
    final disabled = await _readDisabledHosts();
    if (disabled == null || _disposed) return;
    final current = state.disabledHostIds;
    for (final hostId in disabled.difference(current)) {
      await _applyHostEnabled(hostId, enabled: false);
    }
    for (final hostId in current.difference(disabled)) {
      await _applyHostEnabled(hostId, enabled: true);
    }
    scheduleSync();
  }

  Future<void> _applyHostEnabled(
    int hostId, {
    required bool enabled,
  }) => _operations.run(() async {
    final disabled = {...state.disabledHostIds};
    if (enabled == !disabled.contains(hostId)) {
      if (enabled) scheduleSync();
      return;
    }
    if (enabled) {
      disabled.remove(hostId);
      state = state.copyWith(disabledHostIds: disabled);
    } else {
      disabled.add(hostId);
      // Visible to a running sync before it reaches this host's links.
      state = state.copyWith(disabledHostIds: disabled);
      await _quiesceSync();
      final secrets = _secrets;
      final deviceId = secrets?.deviceId;
      if (secrets != null && deviceId != null) {
        final entry = _pendingEntry(
          deviceId,
          await derivePushHostRef(
            hostRefKey: secrets.hostRefKey,
            hostId: hostId,
          ),
        );
        final reached = await _unregisterFromLiveHosts(
          hostIds: {hostId},
          entryFor: (_) => entry,
        );
        if (!reached.contains(hostId) && _registeredHostIds.contains(hostId)) {
          _pendingUnregister.putIfAbsent(hostId, () => <String>{}).add(entry);
        }
      }
      _registeredHostIds.remove(hostId);
      final hostConnections = {
        for (final link in _links())
          if (link.hostId == hostId) link.connectionId,
      };
      _registered.removeWhere(
        (key, _) => hostConnections.contains(key.connectionId),
      );
      _lastPresence.removeWhere(
        (key, _) => hostConnections.contains(key.connectionId),
      );
      await _persistHostBookkeeping();
    }
    _restartHeartbeat();
    if (enabled) scheduleSync();
  });

  /// A pending unregister entry: a device id, optionally with the host
  /// reference of the one saved host to remove.
  static String _pendingEntry(String deviceId, String? hostRef) =>
      hostRef == null ? deviceId : '$deviceId:$hostRef';

  static Map<String, Object?> _unregisterCommand(String entry) {
    final (deviceId, hostRef) = switch (entry.split(':')) {
      [final id, final ref] => (id, ref),
      _ => (entry, null),
    };
    return <String, Object?>{
      'type': 'push_unregister',
      'push': {'deviceId': deviceId, 'hostRef': ?hostRef},
    };
  }

  Future<Set<int>> _unregisterFromLiveHosts({
    required Set<int>? hostIds,
    required String Function(PushHostLink link) entryFor,
  }) async {
    final reached = <int>{};
    for (final link in _links()) {
      if (hostIds != null && !hostIds.contains(link.hostId)) continue;
      try {
        final result = await link
            .send(_unregisterCommand(entryFor(link)))
            .timeout(const Duration(seconds: 8));
        // A helper that refused it may share the machine with a newer one
        // that holds the registration, so only a removal counts.
        if (result.ok) reached.add(link.hostId);
      } on Object catch (error) {
        _log.debug(
          _diagnosticsCategory,
          'unregister_failed',
          fields: {
            'connectionId': link.connectionId,
            'errorType': error.runtimeType,
          },
        );
      }
    }
    return reached;
  }

  /// Sends a test and reports only its outcome.
  Future<PushTestOutcome> sendTest() async =>
      (await sendTestWithResult()).outcome;

  /// Selects the actual registration after sync, including after a single
  /// not_registered retry. Never move a retry to a different saved host.
  Future<PushTestResult> sendTestWithResult() async {
    final optIn = _secrets?.keyPair;
    if (_disposed || !state.enabled || optIn == null) {
      return const PushTestResult(PushTestOutcome.failed);
    }
    int? hostId;
    for (var attempt = 0; attempt < 2; attempt++) {
      final settings = await _syncWithSettings();
      final current = _secrets;
      if (_disposed ||
          _optingOut ||
          !state.enabled ||
          state.failure == PushSetupFailure.permissionDenied ||
          current == null ||
          !current.isRegistered ||
          !identical(optIn, current.keyPair)) {
        return const PushTestResult(PushTestOutcome.registrationChanged);
      }
      final candidates = _links()
          .where((link) => hostId == null || hostId == link.hostId)
          .toList();
      if (candidates.isEmpty) {
        return PushTestResult(
          hostId == null
              ? PushTestOutcome.noConnectedHost
              : PushTestOutcome.registrationChanged,
        );
      }
      // Treat unknown, enabled and explicitly disabled as distinct states
      // on the initial send and on a not_registered retry.
      bool? enabled(PushHostLink link) {
        final choice = settings?[link.hostId]?.prefs.pushWhenClosed;
        // A pending opt-out blocks sending, but only a fresh off row can
        // justify telling the user that the switch is off.
        if (choice == true && state.disabledHostIds.contains(link.hostId)) {
          return null;
        }
        return choice;
      }

      final links = candidates.where((link) => enabled(link) == true).toList();
      if (links.isEmpty) {
        if (candidates.any((link) => enabled(link) == null)) {
          return const PushTestResult(PushTestOutcome.registrationUnavailable);
        }
        return PushTestResult(
          hostId == null
              ? PushTestOutcome.noEnabledHost
              : PushTestOutcome.registrationChanged,
        );
      }
      if (current.ticket == _refusedTicket && _refreshNeeded) {
        return const PushTestResult(PushTestOutcome.registrationRejected);
      }
      // A legacy link can still receive normal pushes. Tests need the
      // selector acknowledgment from this registration on this link.
      final registered = links.where((candidate) {
        final key = _keyOf(candidate);
        final registration = _registered[key];
        return !_unsupported.containsKey(key) &&
            registration != null &&
            registration.ticket == current.ticket &&
            registration.deviceId == current.deviceId;
      });
      final link = registered
          .where(
            (candidate) => _registered[_keyOf(candidate)]?.testTarget != null,
          )
          .firstOrNull;
      if (link == null) {
        final outdated =
            registered.isNotEmpty ||
            links.every(
              (candidate) => _unsupported.containsKey(_keyOf(candidate)),
            );
        return PushTestResult(
          outdated
              ? PushTestOutcome.hostNeedsUpdate
              : PushTestOutcome.registrationUnavailable,
        );
      }
      hostId = link.hostId;
      final key = _keyOf(link);
      final registration = _registered[key]!;
      final MonkeyMuxPushControlResult result;
      try {
        result = await link.send({
          'type': 'push_test_targeted',
          'push': {
            'deviceId': registration.deviceId,
            'hostRef': registration.hostRef,
            // Matches MonkeyMux pushTicketHash. Never send the ticket again.
            'ticketHash': _fingerprint(registration.ticket).substring(0, 32),
          },
        });
      } on Object catch (error) {
        _log.warning(
          _diagnosticsCategory,
          'test_failed',
          fields: {'errorType': error.runtimeType},
        );
        return const PushTestResult(PushTestOutcome.failed);
      }
      if (result.unsupported) {
        return const PushTestResult(PushTestOutcome.hostNeedsUpdate);
      }
      if (!result.ok ||
          result.testTarget == null ||
          result.testTarget != registration.testTarget) {
        // A downgrade or ambiguous reply cannot authorize even a resync.
        return const PushTestResult(PushTestOutcome.targetUnverified);
      }
      if (_disposed ||
          _optingOut ||
          !state.enabled ||
          !identical(optIn, _secrets?.keyPair)) {
        return const PushTestResult(PushTestOutcome.registrationChanged);
      }
      // A missing registration is specific to a link. By contrast the
      // relay rejects a ticket for the device, even if a link disconnected
      // or re-registered with different event filters during the test.
      final sameTicket =
          _secrets?.deviceId == registration.deviceId &&
          _secrets?.ticket == registration.ticket;
      if (result.result == 'not_registered') {
        final sameLink =
            sameTicket &&
            _registered[key] == registration &&
            !state.disabledHostIds.contains(hostId);
        if (sameLink) _registered.remove(key);
        if (attempt == 0) continue;
        return PushTestResult(
          sameLink
              ? PushTestOutcome.registrationUnavailable
              : PushTestOutcome.registrationChanged,
        );
      }
      final outcome = switch (result.result) {
        'sent' => PushTestOutcome.sent,
        'rate_limited' || 'capped' => PushTestOutcome.rateLimited,
        'bad_ticket' || 'unregistered' =>
          sameTicket
              ? PushTestOutcome.registrationRejected
              : PushTestOutcome.registrationChanged,
        _ => PushTestOutcome.failed,
      };
      if (outcome == PushTestOutcome.registrationRejected) {
        _refusedTicket = registration.ticket;
        _registered.removeWhere(
          (_, value) => value.ticket == registration.ticket,
        );
        _requestRefresh(reregister: result.result == 'unregistered');
      }
      _log.info(
        _diagnosticsCategory,
        'test_result',
        fields: {'connectionId': key.connectionId, 'outcome': outcome.name},
      );
      return PushTestResult(
        outcome,
        hostId: sameTicket && !state.disabledHostIds.contains(hostId)
            ? hostId
            : null,
      );
    }
    return const PushTestResult(PushTestOutcome.failed);
  }

  /// Records app lifecycle and which terminal is on screen. The route names
  /// the connection when it can; otherwise a host with a single MonkeyMux
  /// connection is unambiguous.
  void reportVisibility({
    required bool foreground,
    int? viewedHostId,
    int? viewedConnectionId,
    PushNativeChat? viewedChat,
  }) {
    final resumed = foreground && !_foreground;
    final changed =
        foreground != _foreground ||
        viewedHostId != _viewedHostId ||
        viewedConnectionId != _viewedConnectionId ||
        viewedChat != _viewedChat;
    _foreground = foreground;
    _viewedHostId = viewedHostId;
    _viewedConnectionId = viewedConnectionId;
    _viewedChat = viewedChat;
    if (resumed && state.enabled) {
      unawaited(_reconcileRegistration());
    }
    if (changed) {
      _restartHeartbeat();
      scheduleSync();
    }
  }

  bool _isViewed(PushHostLink link, List<PushHostLink> links) {
    if (!_foreground) return false;
    final connectionId = _viewedConnectionId;
    // A route's connection id goes stale when the terminal reconnects; then
    // the host rule below applies.
    if (connectionId != null &&
        links.any((other) => other.connectionId == connectionId)) {
      return link.connectionId == connectionId;
    }
    if (_viewedHostId != link.hostId) return false;
    return links.where((other) => other.hostId == link.hostId).length == 1;
  }

  void _restartHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = null;
    if (_disposed) return;
    final needed =
        state.enabled ||
        _pendingUnregister.isNotEmpty ||
        _unregisterPending ||
        _autoInitDisablePending;
    if (!needed) return;
    // Runs in the background too: a backgrounded app that keeps its
    // connection (Android's background service) tells hosts it raises its own
    // notifications, and stops doing so the moment it is suspended or killed.
    _heartbeat = Timer.periodic(
      pushPresenceHeartbeatInterval,
      (_) => scheduleSync(),
    );
  }

  void _listenForRegistrations() {
    unawaited(_registrations?.cancel());
    _registrations = _gateway.onRegistered.listen((fid) {
      final fingerprint = _fingerprint(fid);
      if (_refreshRunning) {
        // register() itself emits a callback, but the FID may rotate again
        // while the limited-use token or the new ticket is in flight.
        if (_reportedDuringRefresh.length < 2) {
          _reportedDuringRefresh.add(fingerprint);
        }
        return;
      }
      if (_secrets?.tokenFingerprint != fingerprint) _requestRefresh();
    });
  }

  /// Registers with FCM and re-registers with the function when the FID
  /// changed or the ticket is due for renewal.
  Future<void> _reconcileRegistration() async {
    final secrets = _secrets;
    if (!state.enabled || secrets == null || !secrets.isRegistered) return;
    if (_refreshRunning) {
      // A rotation while suspended may have no callback. Recheck after
      // success instead of racing a second registration against this one.
      _resumedDuringRefresh = true;
      return;
    }
    if (_refreshNeeded) return _maybeRefresh(resumed: true);
    final issuedAt = secrets.ticketIssuedAt;
    // A ticket from a build that could not show data-only messages keeps
    // Android on the generic alert until it is renewed, so renew it now.
    if (issuedAt == null ||
        _now().difference(issuedAt) >= pushTicketRefreshAge ||
        secrets.appNotifications != _postsOwnNotifications) {
      _requestRefresh();
      return;
    }
    try {
      // Serialized with disable(), so a resume can never register with FCM
      // again after an opt-out has deleted the installation.
      await _operations.run(() async {
        if (!state.enabled || _optingOut) return;
        final fid = await _gateway.registerInstallation();
        if (fid != null &&
            fid.isNotEmpty &&
            _fingerprint(fid) != _secrets?.tokenFingerprint) {
          _requestRefresh();
        }
      });
    } on Object catch (error) {
      _log.debug(
        _diagnosticsCategory,
        'fcm_check_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// Requests renewal subject to the same backoff for host refusals,
  /// notification tests and automatic FCM callbacks.
  void _requestRefresh({bool reregister = false}) {
    _refreshNeeded = true;
    if (reregister && _repair == _FcmRepair.none) _repair = _FcmRepair.needed;
    unawaited(_maybeRefresh());
  }

  Future<void> _maybeRefresh({bool resumed = false}) async {
    if (!_refreshNeeded || _refreshRunning || _disposed) return;
    // FCM can report the same changed FID on every register() until a
    // ticket succeeds. Measure the retry delay from the failure.
    final last = _lastRefreshFailure;
    final now = _now();
    // A resume can recover sooner from an offline FCM check that never
    // reached App Check. A clock correction must not extend either delay.
    final delay = resumed && _failedBeforeTicket
        ? pushRegistrationRetryInterval
        : _refreshDelay();
    if (last != null && !now.isBefore(last) && now.difference(last) < delay) {
      return;
    }
    _refreshRunning = true;
    _reportedDuringRefresh.clear();
    _resumedDuringRefresh = false;
    var requestingTicket = false;
    final phase = _refreshFailures == 0
        ? PushRegistrationPhase.renewal
        : PushRegistrationPhase.retry;
    try {
      await _operations.run(() async {
        if (!state.enabled || _optingOut) return;
        final reregister = _repair == _FcmRepair.needed;
        if (reregister) {
          // FCM says the FID is not registered. Unregister first so register()
          // contacts FCM instead of reporting the cached registration; if that
          // fails, retry later rather than seal the dead FID again.
          await _gateway.unregisterInstallation();
          // A subsequent App Check failure must not tear down the repaired
          // FCM registration again on every ticket retry.
          _repair = _FcmRepair.unregistered;
        }
        final fid = await _currentFid();
        requestingTicket = true;
        await _registerFid(fid);
        // A new refusal during a normal renewal can still require repair.
        _refreshNeeded = _repair == _FcmRepair.needed;
        if (!_refreshNeeded) _repair = _FcmRepair.none;
        _lastRefreshFailure = null;
        _refreshFailures = 0;
        _recordAndroidRegistration(phase);
        _log.info(
          _diagnosticsCategory,
          'ticket_refreshed',
          fields: {'reregistered': reregister},
        );
      });
    } on Object catch (error) {
      _failedBeforeTicket = !requestingTicket;
      _lastRefreshFailure = _now();
      _refreshFailures++;
      _recordAndroidRegistration(phase, error);
      _log.warning(
        _diagnosticsCategory,
        'ticket_refresh_failed',
        fields: {'errorType': error.runtimeType, 'failures': _refreshFailures},
      );
    } finally {
      _refreshRunning = false;
    }
    final registrationChanged = _reportedDuringRefresh.any(
      (fingerprint) => fingerprint != _secrets?.tokenFingerprint,
    );
    _reportedDuringRefresh.clear();
    if (_disposed || !state.enabled) return;
    if (_refreshNeeded) {
      // A refusal that first arrived mid-renewal still needs FCM repair.
      if (_lastRefreshFailure == null) unawaited(_maybeRefresh());
      return;
    }
    if (_resumedDuringRefresh || registrationChanged) {
      unawaited(_reconcileRegistration());
    }
    scheduleSync();
  }

  /// Delay before the next renewal attempt: doubles per failure, capped.
  Duration _refreshDelay() {
    if (_refreshFailures <= 1) return pushRegistrationRetryInterval;
    final doubled =
        pushRegistrationRetryInterval *
        (1 << (_refreshFailures - 1).clamp(0, 10));
    return doubled > pushRegistrationRetryMax
        ? pushRegistrationRetryMax
        : doubled;
  }

  /// Registers with new attachments and reports presence, soon.
  void scheduleSync() {
    if (_disposed || !state.loaded) return;
    unawaited(syncNow());
  }

  /// Registers with new attachments and reports presence now.
  ///
  /// A call while a sync runs queues one more pass and completes with it.
  @visibleForTesting
  Future<void> syncNow() => _syncWithSettings();

  // Only a fresh read from the final sync pass can authorize a test.
  // Background presence and notification context may use cached settings.
  Future<Map<int, PushHostSettings>?> _syncWithSettings() {
    if (_disposed) return Future.value();
    final running = _syncFuture;
    if (running != null) {
      _syncQueued = true;
      return running;
    }
    return _syncFuture = _runSyncs();
  }

  Future<Map<int, PushHostSettings>?> _runSyncs() async {
    Map<int, PushHostSettings>? fresh;
    try {
      do {
        _syncQueued = false;
        try {
          fresh = await _sync();
        } on Object catch (error) {
          fresh = null;
          _log.warning(
            _diagnosticsCategory,
            'sync_failed',
            fields: {'errorType': error.runtimeType},
          );
        }
      } while (_syncQueued && !_disposed);
      return fresh;
    } finally {
      _syncFuture = null;
    }
  }

  Future<Map<int, PushHostSettings>?> _sync() async {
    final links = _links();
    final liveKeys = {for (final link in links) _keyOf(link)};
    _registered.removeWhere((key, _) => !liveKeys.contains(key));
    _lastPresence.removeWhere((key, _) => !liveKeys.contains(key));
    final now = _now();
    _unsupported.removeWhere(
      (key, at) =>
          !liveKeys.contains(key) ||
          now.difference(at) >= pushUnsupportedRetryInterval,
    );
    var bookkeepingChanged = false;

    if ((_unregisterPending || _autoInitDisablePending) &&
        !state.enabled &&
        !state.busy) {
      final last = _lastUnregisterAttempt;
      if (last == null ||
          now.isBefore(last) ||
          now.difference(last) >= pushRegistrationRetryInterval) {
        // Serialized with enable(), so it can never undo the registration an
        // opt-in in progress is making.
        unawaited(
          _operations.run(() async {
            if ((_unregisterPending || _autoInitDisablePending) &&
                !state.enabled) {
              await _retireRegistration();
            }
          }),
        );
      }
    }
    if (_refreshNeeded) unawaited(_maybeRefresh());

    for (final link in links) {
      final pending = _pendingUnregister[link.hostId];
      if (pending == null) continue;
      for (final entry in pending.toList()) {
        try {
          final result = await link.send(_unregisterCommand(entry));
          if (result.ok) {
            pending.remove(entry);
            bookkeepingChanged = true;
            // The host no longer holds any registration this app sent for
            // the saved host, perhaps including one made after the
            // unregister was queued. Registering again below restores it
            // while the host is on.
            final hostConnections = {
              for (final other in links)
                if (other.hostId == link.hostId) other.connectionId,
            };
            _registered.removeWhere(
              (key, _) => hostConnections.contains(key.connectionId),
            );
          }
        } on Object {
          // Retried on the next sync.
        }
      }
      if (pending.isEmpty) _pendingUnregister.remove(link.hostId);
    }

    Map<int, PushHostSettings>? fresh;
    try {
      fresh = await _hostSettings();
      _lastHostSettings = fresh;
    } on Object {
      // A cached opt-in cannot authorize a new registration or a test.
    }
    final hostSettings =
        fresh ?? _lastHostSettings ?? const <int, PushHostSettings>{};
    final configuredSessions = {
      for (final MapEntry(:key, :value) in hostSettings.entries)
        key: value.sessionName,
    };
    // A helper too old for push cannot hold the registration, so another
    // connection of its saved host registers instead.
    final registrants = pushRegistrantConnections(
      links.where((link) => !_unsupported.containsKey(_keyOf(link))),
      configuredSessions,
    );
    // A connection that is no longer its saved host's registrant may have
    // lost the registration to the one that is, so it registers again if it
    // becomes the registrant later. Send test only picks registrants.
    _registered.removeWhere(
      (key, _) => !registrants.contains(key.connectionId),
    );
    // A MonkeyMux server keeps one presence record per device. When two
    // connections attach to it, the viewing report must follow any idle one.
    final viewed = links.where((link) => _isViewed(link, links)).firstOrNull;
    for (final link in [
      ...links.where((link) => !identical(link, viewed)),
      ?viewed,
    ]) {
      final secrets = _secrets;
      if (!state.enabled ||
          _optingOut ||
          secrets == null ||
          !secrets.isRegistered) {
        break;
      }
      // Re-read per link: a host turned off mid-sync is skipped from here on.
      if (state.disabledHostIds.contains(link.hostId)) continue;
      final key = _keyOf(link);
      if (_unsupported.containsKey(key)) continue;
      final prefs = hostSettings[link.hostId]?.prefs;
      if (prefs == null || !prefs.pushWhenClosed) {
        // A live connection can outlast its saved host.
        _registered.remove(key);
        continue;
      }
      final events = _pushEventsFor(prefs);
      // The registration carries the host's notification kinds, so a change
      // to them registers again.
      final previous = _registered[key];
      final eventList = events.join(',');
      if (fresh != null &&
          (previous?.ticket != secrets.ticket ||
              previous?.events != eventList) &&
          registrants.contains(link.connectionId)) {
        if (secrets.ticket == _refusedTicket) continue;
        final accepted = await _registerLink(link, secrets, events);
        if (accepted == null ||
            _optingOut ||
            state.disabledHostIds.contains(link.hostId)) {
          continue;
        }
        _registered[key] = (
          ticket: secrets.ticket!,
          deviceId: secrets.deviceId!,
          hostRef: accepted.hostRef,
          events: eventList,
          testTarget: accepted.testTarget,
        );
        if (_registeredHostIds.add(link.hostId)) bookkeepingChanged = true;
      }
      await _sendPresence(link, links, secrets, prefs);
    }
    if (bookkeepingChanged) await _persistHostBookkeeping();
    if (state.enabled && !_optingOut) await _refreshNotificationContext();
    if (_pendingUnregister.isEmpty &&
        !state.enabled &&
        !_unregisterPending &&
        !_autoInitDisablePending) {
      _heartbeat?.cancel();
      _heartbeat = null;
    }
    return fresh;
  }

  /// Stores what the phone needs to show a push while the app is not running
  /// (see [PushNotificationContext]) when the saved hosts or the device key
  /// changed since it was last stored.
  Future<void> _refreshNotificationContext() async {
    final secrets = _secrets;
    if (!_contextDirty || secrets == null) return;
    // Cleared before reading, so a host change that lands while this runs
    // marks the context again instead of being lost.
    _contextDirty = false;
    try {
      final labels = await _hostLabels();
      Map<int, PushHostSettings>? settings;
      try {
        settings = await _hostSettings();
        _lastHostSettings = settings;
      } on Object {
        // The last good read can predate a change; a later sync writes the
        // context again from a fresh one.
        settings = _lastHostSettings;
        _contextDirty = true;
      }
      final hosts = <String, String>{};
      final hostIds = <String, int>{};
      final allowed = <String, Set<String>>{};
      for (final MapEntry(key: hostId, value: label) in labels.entries) {
        final hostRef = await derivePushHostRef(
          hostRefKey: secrets.hostRefKey,
          hostId: hostId,
        );
        hosts[hostRef] = label;
        hostIds[hostRef] = hostId;
        // What the host's registration would ask for now; without a good
        // read of the settings the host is not filtered.
        if (settings?[hostId] case (:final prefs, sessionName: _)) {
          allowed[hostRef] =
              prefs.pushWhenClosed && !state.disabledHostIds.contains(hostId)
              ? {..._pushEventsFor(prefs)}
              : const <String>{};
        }
      }
      final encoded = PushNotificationContext(
        seed: secrets.keyPair.seed,
        hosts: hosts,
        hostIds: hostIds,
        allowed: allowed,
      ).encode();
      if (encoded != _lastContext) {
        await _contextStore.write(encoded);
        _lastContext = encoded;
      }
    } on PlatformException catch (error) {
      if (error.code == 'unavailable') {
        // An unsigned or simulator iOS build has no keychain group to share
        // with the extension; pushes keep their generic text there.
        _log.info(_diagnosticsCategory, 'context_unavailable');
      } else {
        _contextDirty = true;
        _log.warning(
          _diagnosticsCategory,
          'context_write_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
    } on Object catch (error) {
      _contextDirty = true;
      _log.warning(
        _diagnosticsCategory,
        'context_write_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// Removes the stored notification context, whose key no longer opens
  /// anything.
  Future<void> _clearNotificationContext() async {
    _lastContext = null;
    _contextDirty = true;
    try {
      await _contextStore.delete();
    } on PlatformException catch (error) {
      // An unsigned or simulator iOS build has no shared keychain group, so
      // there is nothing to delete.
      if (error.code == 'unavailable') return;
      _log.warning(
        _diagnosticsCategory,
        'context_clear_failed',
        fields: {'errorType': error.runtimeType},
      );
    } on Object catch (error) {
      _log.warning(
        _diagnosticsCategory,
        'context_clear_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// The event categories a host's registration asks for. Shell
  /// notifications also need the app-wide switch in Settings, which turns
  /// them off for every host.
  List<String> _pushEventsFor(HostNotificationPrefs prefs) => [
    for (final event in prefs.pushEvents)
      if (event != 'notice' || _terminalNotificationsEnabled()) event,
  ];

  Future<({String hostRef, String? testTarget})?> _registerLink(
    PushHostLink link,
    PushDeviceSecrets secrets,
    List<String> events,
  ) async {
    try {
      final hostRef = await derivePushHostRef(
        hostRefKey: secrets.hostRefKey,
        hostId: link.hostId,
      );
      final result = await link.send(<String, Object?>{
        'type': 'push_register',
        'push': {
          'deviceId': secrets.deviceId,
          'ticket': secrets.ticket,
          'publicKey': secrets.keyPair.encodedPublicKey,
          'hostRef': hostRef,
          'events': events,
        },
      });
      if (result.unsupported) {
        _unsupported[_keyOf(link)] = _now();
      }
      final stale = switch (result.result) {
        'stale_ticket' => true,
        'token_unregistered' => true,
        _ => false,
      };
      _log.info(
        _diagnosticsCategory,
        'host_register',
        fields: {
          'connectionId': link.connectionId,
          'ok': result.ok && !stale,
          'unsupported': result.unsupported,
          'stale': stale,
        },
      );
      if (stale) {
        if (secrets.ticket != _secrets?.ticket || _optingOut) return null;
        // The host remembers that the function refused this ticket.
        _refusedTicket = secrets.ticket;
        _requestRefresh(reregister: result.result == 'token_unregistered');
        return null;
      }
      final deviceId = secrets.deviceId;
      if (result.ok &&
          result.events == null &&
          events.length < pushEventCategoryCount &&
          deviceId != null) {
        // A helper before 0.1.233 ignores the kinds this host turned off
        // and would push them anyway. Take the registration back and treat
        // the helper as needing an update rather than send what the user
        // turned off.
        _unsupported[_keyOf(link)] = _now();
        _log.info(
          _diagnosticsCategory,
          'host_register_unfiltered',
          fields: {'connectionId': link.connectionId},
        );
        final entry = _pendingEntry(deviceId, hostRef);
        var removed = false;
        try {
          removed = (await link.send(_unregisterCommand(entry))).ok;
        } on Object {
          // Queued below.
        }
        if (!removed) {
          // Retried from later syncs and attaches, like any opt-out.
          _pendingUnregister
              .putIfAbsent(link.hostId, () => <String>{})
              .add(entry);
          await _persistHostBookkeeping();
        }
        return null;
      }
      if (!result.ok) return null;
      final ticketHash = _fingerprint(secrets.ticket!).substring(0, 32);
      // Match pushTestTarget on the server. Never log this digest.
      final expected = _fingerprint(
        'push-test-v1\n${link.sessionName}\n$deviceId\n$hostRef\n$ticketHash',
      ).substring(0, 32);
      return (
        hostRef: hostRef,
        testTarget:
            result.result == 'registered' && result.testTarget == expected
            ? expected
            : null,
      );
    } on Object catch (error) {
      _log.debug(
        _diagnosticsCategory,
        'host_register_failed',
        fields: {
          'connectionId': link.connectionId,
          'errorType': error.runtimeType,
        },
      );
      return null;
    }
  }

  /// Tells the host whether this device is watching its terminal, alive in
  /// the background with this attach (and so raising its own
  /// notifications), or neither. Watching and background states repeat as a
  /// heartbeat; idle is said once.
  Future<void> _sendPresence(
    PushHostLink link,
    List<PushHostLink> links,
    PushDeviceSecrets secrets,
    HostNotificationPrefs prefs,
  ) async {
    final key = _keyOf(link);
    final localBridges = !_foreground && _localPresenceSupported
        ? _localBridges(link.hostId)
        : const <String>[];
    final windowBar =
        !_foreground &&
        _localPresenceSupported &&
        _hasAlertListener(link.connectionId);
    // Claim only what the window bar will really raise: a bell when the
    // host's window alerts are on, a program's notification when both its
    // shell notifications and the app-wide switch are on. The host pushes
    // whatever is not claimed.
    final localAlerts = windowBar && prefs.windowAlerts;
    final localNotices =
        windowBar &&
        prefs.shellNotifications &&
        _terminalNotificationsEnabled();
    final presence = _foreground
        ? (_isViewed(link, links) ? _Presence.viewing : _Presence.idle)
        : (localAlerts || localNotices || localBridges.isNotEmpty)
        ? _Presence.local
        : _Presence.idle;
    if (presence == _Presence.idle && _lastPresence[key] == _Presence.idle) {
      return;
    }
    try {
      final result = await link.send(<String, Object?>{
        'type': 'push_presence',
        'clientId': link.clientId,
        'push': {
          'deviceId': secrets.deviceId,
          'foreground': presence == _Presence.viewing,
          if (presence == _Presence.viewing && _viewedChat != null) ...{
            'bridgeId': _viewedChat!.bridgeId,
            'acpSessionRef': _viewedChat!.sessionRef,
          },
          'local': presence == _Presence.local,
          if (presence == _Presence.local) 'alerts': localAlerts,
          if (presence == _Presence.local) 'notices': localNotices,
          if (presence == _Presence.local) 'bridges': localBridges,
        },
      }, lowPriority: true);
      if (result.ok) _lastPresence[key] = presence;
    } on Object {
      // Presence is advisory; the next heartbeat retries.
    }
  }

  /// Drops bookkeeping for saved hosts that were deleted: a deleted host can
  /// never be attached again, so its pending unregister would never flush.
  /// Returns [disabledHosts] without deleted hosts.
  Future<Set<int>> _pruneDeletedHosts(Set<int> disabledHosts) async {
    final Set<int> saved;
    try {
      saved = (await _hostIds()).toSet();
    } on Object catch (error) {
      _log.debug(
        _diagnosticsCategory,
        'hosts_unreadable',
        fields: {'errorType': error.runtimeType},
      );
      return disabledHosts;
    }
    final registeredBefore = _registeredHostIds.length;
    final pendingBefore = _pendingUnregister.length;
    _registeredHostIds = _registeredHostIds.intersection(saved);
    _pendingUnregister.removeWhere((hostId, _) => !saved.contains(hostId));
    final pruned = disabledHosts.intersection(saved);
    if (_registeredHostIds.length != registeredBefore ||
        _pendingUnregister.length != pendingBefore) {
      await _persistHostBookkeeping();
    }
    return pruned;
  }

  Future<void> _persistHostBookkeeping() async {
    if (!_disposed) {
      state = state.copyWith(
        registeredHostIds: Set.unmodifiable(_registeredHostIds),
      );
    }
    await _settings.setString(
      _registeredHostsSettingKey,
      jsonEncode(_registeredHostIds.toList()..sort()),
    );
    await _settings.setString(
      _pendingUnregisterSettingKey,
      jsonEncode({
        for (final entry in _pendingUnregister.entries)
          '${entry.key}': entry.value.toList()..sort(),
      }),
    );
  }

  /// Decrypts a message and works out where its tap should go. Returns null
  /// when the message is not ours, cannot be decrypted, or names no saved
  /// host.
  Future<PushNavigationTarget?> resolve(PushRemoteMessage message) async {
    final payload = message.encryptedPayload;
    if (payload == null) return null;
    final secrets = _secrets ?? await _loadSecrets();
    if (secrets == null) return null;
    final plaintext = await openPushPayload(
      device: secrets.keyPair,
      payload: payload,
    );
    final event = plaintext == null ? null : PushEvent.tryParse(plaintext);
    if (event == null) {
      _log.info(_diagnosticsCategory, 'message_unreadable');
      return null;
    }
    int? hostId;
    final List<int> hostIds;
    try {
      hostIds = await _hostIds();
    } on Object catch (error) {
      _log.warning(
        _diagnosticsCategory,
        'hosts_unreadable',
        fields: {'errorType': error.runtimeType},
      );
      return null;
    }
    for (final candidate in hostIds) {
      final hostRef = await derivePushHostRef(
        hostRefKey: secrets.hostRefKey,
        hostId: candidate,
      );
      if (hostRef == event.hostRef) {
        hostId = candidate;
        break;
      }
    }
    if (hostId == null) {
      _log.info(_diagnosticsCategory, 'message_host_unknown');
      return null;
    }
    int? connectionId;
    for (final link in _links()) {
      if (link.hostId == hostId && link.sessionName == event.sessionName) {
        connectionId = link.connectionId;
        break;
      }
    }
    return PushNavigationTarget(
      hostId: hostId,
      kind: event.kind,
      sessionName: event.sessionName,
      windowId: event.windowId,
      bridgeId: event.bridgeId,
      acpSessionRef: event.acpSessionRef,
      connectionId: connectionId,
      alertCategories: event.alertCategories,
      timestamp: event.timestamp,
    );
  }

  /// Whether a message that arrived in the foreground adds nothing to the
  /// terminal on screen: the event's window is the one showing, or it is a
  /// window alert from the session on screen, whose window bar already
  /// raised it.
  bool shouldSuppressInForeground(PushNavigationTarget target) {
    if (target.kind == PushEventKind.test ||
        target.kind == PushEventKind.clear) {
      return false;
    }
    final links = _links();
    for (final link in links) {
      if (link.hostId != target.hostId || !_isViewed(link, links)) continue;
      if (!target.hasWindow) return true;
      if (link.sessionName != target.sessionName) continue;
      if (link.activeWindowId == target.windowId ||
          target.kind == PushEventKind.alert) {
        return true;
      }
    }
    return false;
  }

  _LinkKey _keyOf(PushHostLink link) => (
    connectionId: link.connectionId,
    hostId: link.hostId,
    sessionName: link.sessionName,
  );

  static String _fingerprint(String fid) =>
      crypto.sha256.convert(utf8.encode(fid)).toString();

  static Set<int> _decodeIds(String? raw) {
    if (raw == null || raw.isEmpty) return <int>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded.whereType<int>().toSet();
    } on FormatException {
      // Treated as empty.
    }
    return <int>{};
  }

  static Map<int, Set<String>> _decodePending(String? raw) {
    if (raw == null || raw.isEmpty) return <int, Set<String>>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) {
        return {
          for (final entry in decoded.entries)
            if (int.tryParse(entry.key) case final int hostId)
              if (entry.value case final List<Object?> ids)
                hostId: ids.whereType<String>().toSet(),
        };
      }
    } on FormatException {
      // Treated as empty.
    }
    return <int, Set<String>>{};
  }
}

/// Push notification settings, registration and message decoding.
final pushNotificationControllerProvider =
    NotifierProvider<PushNotificationController, PushNotificationState>(
      PushNotificationController.new,
    );
