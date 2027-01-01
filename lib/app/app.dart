import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../data/database/database.dart';
import '../data/repositories/host_repository.dart';
import '../domain/models/terminal_theme.dart';
import '../domain/models/terminal_themes.dart';
import '../domain/services/acp_composer_draft_store.dart';
import '../domain/services/acp_handoff_agent_discovery.dart';
import '../domain/services/acp_handoff_service.dart';
import '../domain/services/acp_lifecycle_service.dart';
import '../domain/services/app_privacy_cover_service.dart';
import '../domain/services/auth_service.dart';
import '../domain/services/background_ssh_service.dart';
import '../domain/services/desktop_update_service.dart';
import '../domain/services/home_screen_shortcut_service.dart';
import '../domain/services/host_agent_features_service.dart';
import '../domain/services/local_notification_service.dart';
import '../domain/services/monetization_service.dart';
import '../domain/services/nearby_sync_controller.dart';
import '../domain/services/settings_service.dart';
import '../domain/services/ssh_service.dart';
import '../domain/services/telemetry_service.dart';
import '../domain/services/terminal_theme_service.dart';
import '../presentation/providers/connection_attention_provider.dart';
import '../presentation/shortcuts/app_shortcut_scope.dart';
import '../presentation/widgets/display_fold.dart';
import '../presentation/widgets/system_bottom_inset.dart';
import 'app_link_navigation.dart';
import 'app_metadata.dart';
import 'auth_lifecycle_controller.dart';
import 'incoming_share_bridge.dart';
import 'notification_navigation.dart';
import 'open_hosts_restore_controller.dart';
import 'push_notification_bridge.dart';
import 'router.dart';
import 'swipe_snack_bar_messenger.dart';
import 'theme.dart';

/// The root widget of the Flutty application.
class FluttyApp extends ConsumerWidget {
  /// Creates a new [FluttyApp].
  const FluttyApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    final themeMode = ref.watch(themeModeNotifierProvider);
    final terminalThemesApplyToApp = ref.watch(
      terminalThemesApplyToAppNotifierProvider,
    );
    late final ThemeData lightTheme;
    late final ThemeData darkTheme;

    if (terminalThemesApplyToApp) {
      final terminalThemeSettings = ref.watch(terminalThemeSettingsProvider);
      final terminalAppThemeOverride = ref.watch(
        terminalAppThemeOverrideProvider,
      );
      final terminalThemes =
          ref.watch(allTerminalThemesProvider).asData?.value ??
          TerminalThemes.all;
      lightTheme = buildTerminalAppTheme(
        brightness: Brightness.light,
        terminalThemeSettings: terminalThemeSettings,
        terminalThemes: terminalThemes,
        terminalAppThemeOverride: terminalAppThemeOverride,
      );
      darkTheme = buildTerminalAppTheme(
        brightness: Brightness.dark,
        terminalThemeSettings: terminalThemeSettings,
        terminalThemes: terminalThemes,
        terminalAppThemeOverride: terminalAppThemeOverride,
      );
    } else {
      lightTheme = FluttyTheme.light;
      darkTheme = FluttyTheme.dark;
    }
    final appName = ref.watch(appDisplayNameProvider);

    return _BackgroundLifecycleBridge(
      child: PushNotificationBridge(
        child: AppLinkNavigationBridge(
          child: MaterialApp.router(
            title: appName,
            debugShowCheckedModeBanner: false,
            theme: lightTheme,
            darkTheme: darkTheme,
            themeMode: themeMode,
            routerConfig: router,
            // Above the navigator, so every route, sheet, and dialog ignores a
            // keyboard inset the platform left behind after the IME closed,
            // sees a fold the platform reports outside the engine (iPhone
            // Duo), and hardware keyboard shortcuts reach every route.
            builder: (context, child) => PlatformDisplayFeaturesMediaQuery(
              child: PlatformKeyboardInsetMediaQuery(
                child: SwipeSnackBarMessenger(
                  child: AppShortcutsHost(
                    child: IncomingShareBridge(
                      child: child ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Builds an app [ThemeData] from global settings plus active terminal overrides.
@visibleForTesting
ThemeData buildTerminalAppTheme({
  required Brightness brightness,
  required TerminalThemeSettings terminalThemeSettings,
  required List<TerminalThemeData> terminalThemes,
  TerminalAppThemeOverride? terminalAppThemeOverride,
}) {
  final overrideThemeId = switch (brightness) {
    Brightness.light => terminalAppThemeOverride?.lightThemeId,
    Brightness.dark => terminalAppThemeOverride?.darkThemeId,
  };
  final globalThemeId = switch (brightness) {
    Brightness.light => terminalThemeSettings.lightThemeId,
    Brightness.dark => terminalThemeSettings.darkThemeId,
  };
  final terminalTheme =
      terminalAppThemeOverride?.previewTheme ??
      (overrideThemeId == null
          ? null
          : TerminalThemes.getById(
              overrideThemeId,
              additionalThemes: terminalThemes,
            )) ??
      TerminalThemes.resolveById(
        brightness: brightness,
        themeId: globalThemeId,
        additionalThemes: terminalThemes,
      );
  return FluttyTheme.fromTerminalTheme(terminalTheme, brightness: brightness);
}

class _BackgroundLifecycleBridge extends ConsumerStatefulWidget {
  const _BackgroundLifecycleBridge({required this.child});

  final Widget child;

  @override
  ConsumerState<_BackgroundLifecycleBridge> createState() =>
      _BackgroundLifecycleBridgeState();
}

class _BackgroundLifecycleBridgeState
    extends ConsumerState<_BackgroundLifecycleBridge>
    with WidgetsBindingObserver {
  StreamSubscription<List<Host>>? _homeScreenShortcutHostsSubscription;
  StreamSubscription<Set<int>>? _pinnedHomeScreenShortcutHostsSubscription;
  StreamSubscription<TmuxAlertNotificationPayload>? _tmuxAlertTapSubscription;
  StreamSubscription<TerminalNotificationPayload>?
  _terminalNotificationTapSubscription;
  StreamSubscription<AcpNotificationPayload>? _acpNotificationTapSubscription;
  ProviderSubscription<AuthState>? _authStateSubscription;
  ProviderSubscription<bool>? _appPrivacyCoverSubscription;
  ProviderSubscription<void>? _hostOrchestratorSyncSubscription;
  ProviderSubscription<void>? _nearbySyncSubscription;
  ProviderSubscription<AcpHandoffService>? _acpHandoffServiceSubscription;
  ProviderSubscription<OpenHostsRestoreController>?
  _openHostsRestoreSubscription;
  VoidCallback? _removeExplicitAppCloseListener;
  List<Host> _latestHomeScreenShortcutHosts = const <Host>[];
  Set<int> _latestPinnedHomeScreenShortcutHostIds = const <int>{};
  bool _hasLoadedHomeScreenShortcutHosts = false;
  bool _hasLoadedPinnedHomeScreenShortcutHostIds = false;
  AppLifecycleState? _lastLifecycleState;
  int _lifecycleGeneration = 0;
  late final _tmuxAlertNavigation =
      NotificationNavigationScheduler<TmuxAlertNotificationPayload>(
        canNavigate: () =>
            mounted &&
            _canOpenTmuxAlertNotification(ref.read(authStateProvider)),
        open: (payload) => openTmuxAlertNotificationStack(
          router: ref.read(routerProvider),
          payload: payload,
          notificationTapId: '${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
  late final _terminalNavigation =
      NotificationNavigationScheduler<TerminalNotificationPayload>(
        canNavigate: () =>
            mounted &&
            _canOpenTmuxAlertNotification(ref.read(authStateProvider)),
        open: (payload) => openTerminalNotificationStack(
          router: ref.read(routerProvider),
          payload: payload,
          notificationTapId: '${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
  late final _acpNavigation =
      NotificationNavigationScheduler<AcpNotificationPayload>(
        canNavigate: () =>
            mounted &&
            _canOpenTmuxAlertNotification(ref.read(authStateProvider)),
        open: (payload) => openAcpNotificationStack(
          router: ref.read(routerProvider),
          payload: payload,
          notificationTapId: '${DateTime.now().microsecondsSinceEpoch}',
        ),
      );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (supportsDesktopUpdates) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.read(desktopUpdateServiceProvider);
      });
    }
    if (supportsNearbySync) {
      _nearbySyncSubscription = ref.listenManual(
        nearbySyncStartupProvider,
        (_, _) {},
      );
    }
    _startTmuxAlertNotificationRouting();
    _runLifecycleSync(
      _initializeTmuxAlertNotificationRouting,
      errorContext: 'while initializing tmux alert notification routing during app startup',
      defer: true,
    );
    if (supportsHomeScreenShortcutActions) {
      _listenForHomeScreenShortcutChanges();
      _runLifecycleSync(
        () => ref.read(homeScreenShortcutServiceProvider).initialize(),
        errorContext:
            'while initializing home-screen shortcuts during app startup',
        defer: true,
      );
    }
    _runLifecycleSync(
      _refreshMonetizationOnStartup,
      errorContext: 'while refreshing subscription state during app startup',
      defer: true,
    );
    _runLifecycleSync(
      _syncForegroundBackgroundStatus,
      errorContext: 'while syncing background SSH status during app startup',
      defer: true,
    );
    _runLifecycleSync(
      _recordTelemetryPromptAppLaunch,
      errorContext: 'while recording telemetry prompt launch state',
      defer: true,
    );
    _runLifecycleSync(
      _recordAppStartedTelemetry,
      errorContext: 'while recording app startup telemetry',
      defer: true,
    );
    _runLifecycleSync(
      () => ref.read(acpComposerDraftStoreProvider).pruneExpired(),
      errorContext: 'while pruning old native chat drafts during app startup',
      defer: true,
    );
    // Activates the ACP auth-lock and SSH-disconnect cleanup listeners; both
    // are no-ops until an ACP session actually exists.
    ref
      ..read(acpAuthLockWatcherProvider)
      ..read(acpSshConnectivityWatcherProvider);
    // Keeps connected MonkeyMux workspaces synced when a host's orchestrator
    // setting changes. Using listenManual prevents Riverpod 3 from pausing
    // the provider while no widget watches it.
    _hostOrchestratorSyncSubscription = ref.listenManual<void>(
      hostOrchestratorSyncProvider,
      (_, _) {},
    );
    // Registers the host handoff service with the session manager so direct
    // agent switching and MCP task delegation work even when a native chat
    // opens before TerminalScreen mounts.
    _acpHandoffServiceSubscription = ref.listenManual<AcpHandoffService>(
      acpHandoffServiceProvider,
      (_, _) {},
    );
    // Tracks connected hosts and reconnects them when the app comes back, on
    // launch or from the background (skipping explicit disconnects and exits).
    _openHostsRestoreSubscription = ref
        .listenManual<OpenHostsRestoreController>(
          openHostsRestoreControllerProvider,
          (_, _) {},
        );
    _appPrivacyCoverSubscription = ref.listenManual<bool>(
      effectiveAppSwitcherPrivacyCoverProvider,
      (_, enabled) {
        unawaited(
          ref.read(appPrivacyCoverServiceProvider).setEnabled(enabled: enabled),
        );
      },
      fireImmediately: true,
    );
    if (BackgroundSshService.isSupported) {
      ref.listenManual(backgroundWorkCountsProvider, (_, counts) {
        unawaited(
          ref
              .read(activeSessionsProvider.notifier)
              .updateBackgroundWork(counts),
        );
      }, fireImmediately: true);
    }
    _removeExplicitAppCloseListener =
        BackgroundSshService.addExplicitAppCloseListener(() {
          if (!mounted) return;
          _runLifecycleSync(
            () => ref
                .read(openHostsRestoreControllerProvider)
                .handleExplicitAppExit(),
            errorContext:
                'while clearing open-hosts restore state on explicit app close',
          );
        });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_homeScreenShortcutHostsSubscription?.cancel());
    unawaited(_pinnedHomeScreenShortcutHostsSubscription?.cancel());
    unawaited(_tmuxAlertTapSubscription?.cancel());
    unawaited(_terminalNotificationTapSubscription?.cancel());
    unawaited(_acpNotificationTapSubscription?.cancel());
    _removeExplicitAppCloseListener?.call();
    _authStateSubscription?.close();
    _appPrivacyCoverSubscription?.close();
    _hostOrchestratorSyncSubscription?.close();
    _nearbySyncSubscription?.close();
    _acpHandoffServiceSubscription?.close();
    _openHostsRestoreSubscription?.close();
    super.dispose();
  }

  void _startTmuxAlertNotificationRouting() {
    final notificationService = ref.read(localNotificationServiceProvider);
    _tmuxAlertTapSubscription = notificationService.tmuxAlertTaps.listen(
      _handleTmuxAlertNotification,
    );
    _terminalNotificationTapSubscription = notificationService
        .terminalNotificationTaps
        .listen(_handleTerminalNotification);
    _acpNotificationTapSubscription = notificationService.acpNotificationTaps
        .listen(_handleAcpNotification);
    _authStateSubscription = ref.listenManual<AuthState>(authStateProvider, (
      previous,
      next,
    ) {
      if (_canOpenTmuxAlertNotification(next)) {
        _tmuxAlertNavigation.flush();
        _terminalNavigation.flush();
        _acpNavigation.flush();
      }
    });
  }

  Future<void> _initializeTmuxAlertNotificationRouting() async {
    final notificationService = ref.read(localNotificationServiceProvider);
    await notificationService.initialize();
    final launchAlert = await notificationService.consumeLaunchTmuxAlert();
    if (launchAlert != null) {
      _handleTmuxAlertNotification(launchAlert);
    }
    final launchTerminalNotification = await notificationService
        .consumeLaunchTerminalNotification();
    if (launchTerminalNotification != null) {
      _handleTerminalNotification(launchTerminalNotification);
    }
    final launchAcpNotification = await notificationService
        .consumeLaunchAcpNotification();
    if (launchAcpNotification != null) {
      _handleAcpNotification(launchAcpNotification);
    }
  }

  bool _canOpenTmuxAlertNotification(AuthState authState) =>
      authState != AuthState.unknown && authState != AuthState.locked;

  void _handleTmuxAlertNotification(TmuxAlertNotificationPayload payload) {
    _tmuxAlertNavigation.add(payload);
  }

  void _handleTerminalNotification(TerminalNotificationPayload payload) {
    try {
      ref
          .read(activeSessionsProvider.notifier)
          .handleTerminalNotificationTap(payload);
    } on Object {
      // The notification can outlive its SSH channel; navigation still
      // succeeds even when best-effort protocol reports cannot be sent.
    }
    if (payload.focusOnActivation) {
      _terminalNavigation.add(payload);
    }
  }

  void _handleAcpNotification(AcpNotificationPayload payload) {
    _acpNavigation.add(payload);
  }

  void _listenForHomeScreenShortcutChanges() {
    final hostRepository = ref.read(hostRepositoryProvider);
    _homeScreenShortcutHostsSubscription =
        hostRepository.watchHostMetadata().listen((hosts) {
          _latestHomeScreenShortcutHosts = hosts;
          _hasLoadedHomeScreenShortcutHosts = true;
          _runLifecycleSync(
            _syncHomeScreenShortcuts,
            errorContext: 'while syncing home-screen shortcuts after the host list changed',
          );
        });

    final preferencesService = ref.read(
      homeScreenShortcutPreferencesServiceProvider,
    );
    _pinnedHomeScreenShortcutHostsSubscription =
        preferencesService.watchPinnedHostIds().listen((hostIds) {
          _latestPinnedHomeScreenShortcutHostIds = hostIds;
          _hasLoadedPinnedHomeScreenShortcutHostIds = true;
          _runLifecycleSync(
            _syncHomeScreenShortcuts,
            errorContext: 'while syncing home-screen shortcuts after pinned hosts changed',
          );
        });
  }

  Future<void> _syncForegroundBackgroundStatus() async {
    await BackgroundSshService.setForegroundState(isForeground: true);
    await ref.read(activeSessionsProvider.notifier).syncBackgroundStatus();
    await ref.read(acpLifecycleServiceProvider).handleForeground();
  }

  Future<void> _syncBackgroundState() async {
    await BackgroundSshService.setForegroundState(isForeground: false);
    await ref.read(acpLifecycleServiceProvider).handleBackground();
  }

  Future<void> _refreshMonetizationOnStartup() async {
    await ref.read(monetizationServiceProvider).initialize();
  }

  Future<void> _recordTelemetryPromptAppLaunch() async {
    await ref
        .read(telemetryOptInPromptNotifierProvider.notifier)
        .recordAppLaunch();
  }

  Future<void> _recordAppStartedTelemetry() async {
    final appMetadata = await ref.read(appMetadataProvider.future);
    await ref
        .read(telemetryServiceProvider)
        .logAppStarted(appMetadata: appMetadata);
  }

  Future<void> _syncHomeScreenShortcuts() async {
    if (!_hasLoadedHomeScreenShortcutHosts ||
        !_hasLoadedPinnedHomeScreenShortcutHostIds) {
      return;
    }

    await ref
        .read(homeScreenShortcutServiceProvider)
        .updateShortcuts(
          hosts: _latestHomeScreenShortcutHosts,
          pinnedHostIds: _latestPinnedHomeScreenShortcutHostIds,
        );
  }

  Future<void> _syncAuthLifecycle(AppLifecycleState state) => ref
      .read(authLifecycleControllerProvider)
      .handleLifecycleStateChanged(state);

  void _runLifecycleSync(
    Future<void> Function() operation, {
    required String errorContext,
    bool defer = false,
  }) {
    final future = defer ? Future<void>.microtask(operation) : operation();
    unawaited(
      future.catchError((Object error, StackTrace stackTrace) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stackTrace,
            library: 'app',
            context: ErrorDescription(errorContext),
          ),
        );
      }),
    );
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    try {
      await ref
          .read(openHostsRestoreControllerProvider)
          .handleExplicitAppExit()
          .timeout(const Duration(seconds: 2));
    } on Object {
      // Never block or throw while the user is closing the app.
    }
    return AppExitResponse.exit;
  }

  /// Finds the connections that died while the app was away, then reconnects
  /// what is missing. Leaving the app again ends the pass.
  Future<void> _settleAfterReturn(int generation, {required bool probe}) async {
    if (!mounted) return;
    if (probe) {
      try {
        await ref
            .read(openHostsRestoreControllerProvider)
            .probeOnReturn(() => mounted && generation == _lifecycleGeneration);
      } on Object {
        // Best effort: what is known to be lost still reconnects.
      }
    }
    if (!mounted || generation != _lifecycleGeneration) return;
    ref.read(openHostsRestoreControllerProvider).settleAfterReturn();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final previousState = _lastLifecycleState;
    _lastLifecycleState = state;
    final generation = ++_lifecycleGeneration;
    ref
        .read(openHostsRestoreControllerProvider)
        .handleLifecycleStateChanged(state);
    final returningToForeground =
        state == AppLifecycleState.resumed &&
        (previousState == AppLifecycleState.inactive ||
            previousState == AppLifecycleState.hidden ||
            previousState == AppLifecycleState.paused);
    final isForeground = switch (state) {
      AppLifecycleState.resumed || AppLifecycleState.inactive => true,
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
    };
    _runLifecycleSync(
      () async {
        try {
          await _syncAuthLifecycle(state);
          if (isForeground) {
            await _syncForegroundBackgroundStatus();
          } else {
            await _syncBackgroundState();
          }
        } finally {
          if (state == AppLifecycleState.resumed) {
            unawaited(
              _settleAfterReturn(generation, probe: returningToForeground),
            );
          }
        }
      },
      errorContext: isForeground
          ? 'while syncing background SSH status and auth lock state after returning to the foreground'
          : 'while syncing background SSH status and auth lock state after moving to the background',
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
