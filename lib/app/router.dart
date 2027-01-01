import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../domain/models/acp_session_keys.dart';
import '../domain/models/monetization.dart';
import '../domain/models/monkeymux_acp_bridge.dart';
import '../domain/models/port_forward_type.dart';
import '../domain/services/auth_service.dart';
import '../domain/services/local_notification_service.dart';
import '../domain/services/port_forward_browser_service.dart';
import '../domain/services/push/push_event.dart';
import '../domain/services/telemetry_service.dart';
import '../presentation/models/acp_request_focus.dart';
import '../presentation/providers/continue_session.dart';
import '../presentation/screens/app_review_demo_screen.dart';
import '../presentation/screens/auth_setup_screen.dart';
import '../presentation/screens/home_screen.dart';
import '../presentation/screens/host_edit_screen.dart';
import '../presentation/screens/hosts_screen.dart';
import '../presentation/screens/key_add_screen.dart';
import '../presentation/screens/keys_screen.dart';
import '../presentation/screens/lock_screen.dart';
import '../presentation/screens/port_forward_browser_screen.dart';
import '../presentation/screens/port_forward_edit_screen.dart';
import '../presentation/screens/port_forwards_screen.dart';
import '../presentation/screens/settings_screen.dart';
import '../presentation/screens/sftp_screen.dart';
import '../presentation/screens/snippet_edit_screen.dart';
import '../presentation/screens/snippets_screen.dart';
import '../presentation/screens/ssh_config_import_screen.dart';
import '../presentation/screens/terminal_screen.dart';
import '../presentation/screens/upgrade_screen.dart';
import '../presentation/widgets/brand_error_state.dart';
import '../presentation/widgets/system_vertical_bar.dart';
import 'app_link_handler.dart';
import 'keyboard_dismiss_route_observer.dart';
import 'notification_navigation.dart';
import 'routes.dart';
import 'telemetry_route_observer.dart';

/// In-process navigation marker. Shared content never enters the location.
const incomingShareLaunch = 'incomingShareLaunch';

/// The opaque initial handoff. The plain marker is the user's separate
/// Open Terminal action, which suppresses automation but needs no draft.
String? incomingShareId(Object? extra) => switch (extra) {
  {incomingShareLaunch: final String id} => id,
  _ => null,
};

/// Root navigator key used for global modal prompts.
final appNavigatorKey = GlobalKey<NavigatorState>(debugLabel: 'appNavigator');

/// Provider for the app router.
final routerProvider = Provider<GoRouter>((ref) {
  // Keep this watch: rebuilding the router on auth transitions intentionally
  // clears protected navigation history when the app locks.
  // TODO(router): only switch to a persistent GoRouter/refreshListenable after
  // tests prove locked routes cannot be revealed via back navigation and
  // notification deep-link navigation remains compatible.
  final authState = ref.watch(authStateProvider);
  final telemetryService = ref.watch(telemetryServiceProvider);

  return GoRouter(
    navigatorKey: appNavigatorKey,
    initialLocation: '/',
    observers: [
      TelemetryRouteObserver(telemetryService: telemetryService),
      KeyboardDismissRouteObserver(),
    ],
    // No onEnter guard: any onEnter makes every navigation finish
    // asynchronously, so `go(home)` followed by `push(terminal)` stacks the
    // terminal on the old routes instead of above Connections. Platform deep
    // links never reach the router; AppLinkNavigationBridge takes them first.
    redirect: (context, state) => redirectForAuthState(
      authState: authState,
      matchedLocation: state.matchedLocation,
    ),
    routes: [
      GoRoute(
        path: '/',
        name: Routes.home,
        builder: (context, state) => HomeScreen(
          initialTab: _homeScreenTabFromRoute(state.uri.queryParameters['tab']),
          navigationId: state.uri.queryParameters[homeNavigationQueryKey],
          waitingNavigation: switch (state.extra) {
            final WaitingNavigation waiting => waiting,
            _ => null,
          },
        ),
      ),
      GoRoute(
        path: '/lock',
        name: Routes.lock,
        builder: (context, state) => const LockScreen(),
      ),
      GoRoute(
        path: '/auth-setup',
        name: Routes.authSetup,
        builder: (context, state) => const AuthSetupScreen(),
      ),
      GoRoute(
        path: '/terminal/:hostId',
        name: Routes.terminal,
        pageBuilder: (context, state) => _buildTerminalRoutePage(
          state: state,
          hostId: int.tryParse(state.pathParameters['hostId'] ?? ''),
        ),
      ),
      GoRoute(
        path: '/hosts',
        name: Routes.hosts,
        builder: (context, state) => const HostsScreen(),
      ),
      GoRoute(
        path: '/hosts/add',
        name: Routes.hostAdd,
        builder: (context, state) =>
            HostEditScreen(initialSshUrl: state.uri.queryParameters['sshUrl']),
      ),
      GoRoute(
        path: '/hosts/import-ssh-config',
        name: Routes.hostImportSshConfig,
        builder: (context, state) => const SshConfigImportScreen(),
      ),
      GoRoute(
        path: '/hosts/edit/:hostId',
        name: Routes.hostEdit,
        builder: (context, state) {
          final hostId = int.tryParse(state.pathParameters['hostId'] ?? '');
          if (hostId == null) {
            return const _RouteFallbackScreen(
              title: 'Invalid Host',
              message: 'Choose a saved host on Home to edit it.',
            );
          }
          return HostEditScreen(hostId: hostId);
        },
      ),
      GoRoute(
        path: '/keys',
        name: Routes.keys,
        builder: (context, state) => const KeysScreen(),
      ),
      GoRoute(
        path: '/keys/add',
        name: Routes.keyAdd,
        builder: (context, state) => KeyAddScreen(
          initialTabIndex: state.uri.queryParameters['tab'] == 'import' ? 1 : 0,
        ),
      ),
      GoRoute(
        path: '/sftp/:hostId',
        name: Routes.sftp,
        pageBuilder: (context, state) {
          final hostId = int.tryParse(state.pathParameters['hostId'] ?? '');
          final connectionId = int.tryParse(
            state.uri.queryParameters['connectionId'] ?? '',
          );
          final initialPath = state.uri.queryParameters['path'];
          final initialWorkingDirectory = state.uri.queryParameters['cwd'];
          final connectionStartDirectory =
              state.uri.queryParameters['connectionCwd'];
          final tmuxPaneDirectory = state.uri.queryParameters['tmuxCwd'];
          final openInEditor = state.uri.queryParameters['edit'] == '1';
          final createIfMissing = state.uri.queryParameters['create'] == '1';
          final preservePosixBackslashes =
              state.uri.queryParameters['literal'] == '1';
          if (hostId == null) {
            return _buildSlideUpPage<String>(
              state: state,
              child: const _RouteFallbackScreen(
                title: 'Invalid Host',
                message: 'Choose a saved host on Home to browse files.',
              ),
            );
          }
          return _buildSlideUpPage<String>(
            state: state,
            child: SftpScreen(
              hostId: hostId,
              connectionId: connectionId,
              initialPath: initialPath,
              initialWorkingDirectory: initialWorkingDirectory,
              connectionStartDirectory: connectionStartDirectory,
              tmuxPaneDirectory: tmuxPaneDirectory,
              openInEditor: openInEditor,
              createIfMissing: createIfMissing,
              preservePosixBackslashes: preservePosixBackslashes,
              showCloseButton: true,
              shareId: incomingShareId(state.extra),
            ),
          );
        },
      ),
      GoRoute(
        path: '/snippets',
        name: Routes.snippets,
        builder: (context, state) => const SnippetsScreen(),
      ),
      GoRoute(
        path: acpAgentChatRoutePath,
        name: Routes.agentChat,
        pageBuilder: (context, state) {
          final hostId = int.tryParse(
            state.uri.queryParameters[acpAgentChatHostQueryKey] ?? '',
          );
          final providerId =
              state.uri.queryParameters[acpAgentChatProviderQueryKey];
          final bridgeId =
              state.uri.queryParameters[acpAgentChatBridgeQueryKey];
          final acpSessionId =
              state.uri.queryParameters[acpAgentChatSessionQueryKey];
          if (hostId == null ||
              providerId == null ||
              providerId.isEmpty ||
              bridgeId == null ||
              bridgeId.isEmpty ||
              // Empty while a new session is still being set up.
              acpSessionId == null) {
            return _buildSlideUpPage<void>(
              state: state,
              child: const _RouteFallbackScreen(
                title: 'Invalid Agent Session',
                message: 'Choose an agent session on Home to open it.',
              ),
            );
          }
          // Native chats always open embedded inside their owning terminal so
          // the MonkeyMux bar and connection controls are never lost.
          return _buildTerminalRoutePage(state: state, hostId: hostId);
        },
      ),
      GoRoute(
        path: '/snippets/add',
        name: Routes.snippetAdd,
        builder: (context, state) {
          final extra = state.extra;
          final prefill = extra is SnippetEditPrefill
              ? extra
              : const SnippetEditPrefill();
          return SnippetEditScreen(prefill: prefill);
        },
      ),
      GoRoute(
        path: '/snippets/edit/:snippetId',
        name: Routes.snippetEdit,
        builder: (context, state) {
          final snippetId = int.tryParse(
            state.pathParameters['snippetId'] ?? '',
          );
          return SnippetEditScreen(snippetId: snippetId);
        },
      ),
      GoRoute(
        path: '/port-forwards',
        name: Routes.portForwards,
        builder: (context, state) => const PortForwardsScreen(),
      ),
      GoRoute(
        path: '/port-forwards/add',
        name: Routes.portForwardAdd,
        builder: (context, state) => const PortForwardEditScreen(),
      ),
      GoRoute(
        path: '/port-forwards/edit/:id',
        name: Routes.portForwardEdit,
        builder: (context, state) {
          final portForwardId = int.tryParse(state.pathParameters['id'] ?? '');
          return PortForwardEditScreen(portForwardId: portForwardId);
        },
      ),
      GoRoute(
        path: '/port-forwards/browser',
        name: Routes.portForwardBrowser,
        pageBuilder: (context, state) {
          if (!isPortForwardBrowserSupported()) {
            return _buildSlideUpPage<String>(
              state: state,
              child: const _RouteFallbackScreen(
                title: 'Browser Unavailable',
                message: 'In-app browser is not supported here.',
              ),
            );
          }
          final extra = state.extra;
          if (extra is PortForwardBrowserSocksLaunch &&
              isDynamicPortForwardType(extra.portForward.forwardType)) {
            return _buildSlideUpPage<String>(
              state: state,
              child: PortForwardBrowserScreen.socks(
                socksForward: extra.portForward,
                socksHostLabel: extra.hostLabel,
              ),
            );
          }
          final launch = _portForwardBrowserLaunchFromRouteState(state);
          if (launch == null) {
            return _buildSlideUpPage<String>(
              state: state,
              child: const _RouteFallbackScreen(
                title: 'Invalid Browser URL',
                message: 'Open a valid port-forward URL to browse it.',
              ),
            );
          }
          return _buildSlideUpPage<String>(
            state: state,
            child: PortForwardBrowserScreen(
              initialTabs: launch.tabs,
              initialTabIndex: launch.selectedIndex,
            ),
          );
        },
      ),
      GoRoute(
        path: '/settings',
        name: Routes.settings,
        builder: (context, state) => const SettingsScreen(),
      ),
      GoRoute(
        path: '/settings/app-review-demo',
        name: Routes.appReviewDemo,
        builder: (context, state) => const AppReviewDemoScreen(),
      ),
      GoRoute(
        path: '/upgrade',
        name: Routes.upgrade,
        builder: (context, state) {
          final featureName = state.uri.queryParameters['feature'];
          final feature = MonetizationFeature.values.firstWhereOrNull(
            (value) => value.name == featureName,
          );
          return UpgradeScreen(
            feature: feature,
            blockedAction: state.uri.queryParameters['action'],
            blockedOutcome: state.uri.queryParameters['outcome'],
          );
        },
      ),
    ],
  );
});

PortForwardBrowserLaunch? _portForwardBrowserLaunchFromRouteState(
  GoRouterState state,
) {
  final extra = state.extra;
  if (extra is PortForwardBrowserLaunch &&
      _portForwardBrowserLaunchIsValid(extra)) {
    return extra;
  }

  final uri = Uri.tryParse(state.uri.queryParameters['url'] ?? '');
  if (uri == null || !isPortForwardBrowserEntryUri(uri)) {
    return null;
  }

  return PortForwardBrowserLaunch(
    tabs: [
      PortForwardBrowserInitialTab(
        uri: normalizePortForwardBrowserUri(uri),
        title: state.uri.queryParameters['title'],
      ),
    ],
  );
}

bool _portForwardBrowserLaunchIsValid(PortForwardBrowserLaunch launch) =>
    launch.tabs.isNotEmpty &&
    launch.selectedIndex >= 0 &&
    launch.selectedIndex < launch.tabs.length &&
    launch.tabs.every(
      (tab) =>
          isPortForwardBrowserEntryUri(tab.uri) &&
          (tab.sourceUri == null ||
              isPortForwardBrowserEntryUri(tab.sourceUri!)) &&
          (tab.fallbackUri == null ||
              isPortForwardBrowserEntryUri(tab.fallbackUri!)),
    );

HomeScreenTab _homeScreenTabFromRoute(String? tab) => switch (tab) {
  'connections' => HomeScreenTab.connections,
  'keys' => HomeScreenTab.keys,
  'snippets' => HomeScreenTab.snippets,
  _ => HomeScreenTab.hosts,
};

class _RouteFallbackScreen extends StatelessWidget {
  const _RouteFallbackScreen({required this.title, required this.message});

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: VerticalBarAppBar(AppBar()),
    body: SafeArea(
      top: false,
      bottom: false,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              BrandErrorState(title: title, message: message),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => context.go('/'),
                child: const Text('Return to Home'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _UnavailableContinuation extends StatelessWidget {
  const _UnavailableContinuation();

  @override
  Widget build(BuildContext context) => const _RouteFallbackScreen(
    title: 'Session Unavailable',
    message: 'Choose a session on Home to reconnect.',
  );
}

_LiveMaterialPage<void> _buildTerminalRoutePage({
  required GoRouterState state,
  required int? hostId,
}) {
  // Continue is a local action. A URL alone (including after a route
  // restoration) must never degrade into a normal auto-connect.
  if (state.uri.queryParameters.containsKey('continue')) {
    final target = state.extra;
    return _buildTerminalPage(
      state: state,
      child: target is ContinueTarget && target.hostId == hostId
          ? TerminalScreen(
              hostId: target.hostId,
              continueTarget: target,
              connectionId: target.connection?.id,
              initialNativeAcpSessionKey: target.chat,
              initialTmuxSessionName: target.window?.workspace,
            )
          : const _UnavailableContinuation(),
    );
  }
  final connectionProcessGeneration =
      state.uri.queryParameters[notificationProcessGenerationQueryKey];
  final rawConnectionId = int.tryParse(
    state.uri.queryParameters['connectionId'] ?? '',
  );
  final connectionId =
      isCurrentNotificationProcessGeneration(connectionProcessGeneration)
      ? rawConnectionId
      : null;
  final initialProjectName = state.uri.queryParameters['project'];
  final initialTmuxSessionName = state.uri.queryParameters['tmuxSession'];
  final initialTmuxWindowIndex = int.tryParse(
    state.uri.queryParameters['tmuxWindow'] ?? '',
  );
  final initialTmuxWindowId = state.uri.queryParameters['tmuxWindowId'];
  final initiallyExpandTmuxWindows =
      state.uri.queryParameters['expandTmux'] == '1';
  final initiallyShowKeyboard =
      state.uri.queryParameters['showKeyboard'] == '1';
  final linkTap = state.uri.queryParameters[appLinkTapQueryKey];
  final shareId = incomingShareId(state.extra);
  final startPresetAgent =
      state.uri.queryParameters[appLinkPresetRunQueryKey] == '1';
  if (hostId == null) {
    return _buildTerminalPage(
      state: state,
      child: const _RouteFallbackScreen(
        title: 'Invalid Host',
        message: 'Choose a saved host on Home to connect.',
      ),
    );
  }
  final providerId = state.uri.queryParameters[acpAgentChatProviderQueryKey];
  final bridgeId = state.uri.queryParameters[acpAgentChatBridgeQueryKey];
  final sessionId = state.uri.queryParameters[acpAgentChatSessionQueryKey];
  final rawSessionRef =
      state.uri.queryParameters[acpAgentChatSessionRefQueryKey];
  final initialNativeAcpSessionKey =
      providerId != null &&
          providerId.isNotEmpty &&
          bridgeId != null &&
          bridgeId.isNotEmpty &&
          sessionId != null
      ? AcpSessionKey.of(
          hostId: hostId,
          providerId: providerId,
          bridgeId: bridgeId,
          acpSessionId: sessionId,
        )
      : null;
  final initialNativeAcpBridgeId =
      initialNativeAcpSessionKey == null &&
          bridgeId != null &&
          isValidMonkeyMuxAcpBridgeId(bridgeId)
      ? bridgeId
      : null;
  final initialNativeAcpSessionRef =
      initialNativeAcpBridgeId != null &&
          rawSessionRef != null &&
          isValidPushSessionRef(rawSessionRef)
      ? rawSessionRef
      : null;
  final extra = state.extra;
  final initiallyShowShell =
      extra is TerminalNotificationPayload &&
      extra.hostId == hostId &&
      isCurrentNotificationProcessGeneration(extra.processGeneration) &&
      connectionId != null &&
      extra.connectionId == connectionId &&
      extra.tmuxWindowIndex == null;
  final initialRequest = extra is AcpRequestFocus ? extra : null;
  return _buildTerminalPage(
    state: state,
    child: TerminalScreen(
      key: ValueKey<Object>(
        Object.hash(
          hostId,
          connectionId,
          connectionProcessGeneration,
          initialProjectName,
          initialTmuxSessionName,
          initialTmuxWindowIndex,
          initialTmuxWindowId,
          initialNativeAcpSessionKey,
          initialNativeAcpBridgeId,
          initialNativeAcpSessionRef,
          initiallyShowShell,
          initialRequest,
          state.uri.queryParameters['notificationTap'],
          linkTap,
          state.extra == incomingShareLaunch,
          shareId,
          startPresetAgent,
          initiallyExpandTmuxWindows,
          initiallyShowKeyboard,
        ),
      ),
      hostId: hostId,
      connectionId: connectionId,
      connectionProcessGeneration: connectionProcessGeneration,
      initialNativeAcpSessionKey: initialNativeAcpSessionKey,
      initiallyShowShell: initiallyShowShell,
      initialRequest: initialRequest,
      initialNativeAcpBridgeId: initialNativeAcpBridgeId,
      initialNativeAcpSessionRef: initialNativeAcpSessionRef,
      initialProjectName: initialProjectName,
      initialTmuxSessionName: initialTmuxSessionName,
      initialTmuxWindowIndex: initialTmuxWindowIndex,
      initialTmuxWindowId: initialTmuxWindowId,
      initialTmuxWindowRequiresVisibleSession:
          state.uri.queryParameters['notificationTap'] != null ||
          linkTap != null,
      openedFromNotification:
          state.uri.queryParameters['notificationTap'] != null,
      openedFromLink: linkTap != null,
      openedFromShare: state.extra == incomingShareLaunch || shareId != null,
      shareId: shareId,
      startPresetAgent: startPresetAgent,
      initiallyExpandTmuxWindows: initiallyExpandTmuxWindows,
      initiallyShowKeyboard: initiallyShowKeyboard,
    ),
  );
}

_LiveMaterialPage<void> _buildTerminalPage({
  required GoRouterState state,
  required Widget child,
}) => _LiveMaterialPage<void>(
  key: state.pageKey,
  name: state.name ?? state.path,
  arguments: <String, String>{
    ...state.pathParameters,
    ...state.uri.queryParameters,
  },
  restorationId: state.pageKey.value,
  child: child,
);

class _LiveMaterialPage<T> extends Page<T> {
  const _LiveMaterialPage({
    required this.child,
    super.key,
    super.name,
    super.arguments,
    super.restorationId,
  });

  final Widget child;

  @override
  Route<T> createRoute(BuildContext context) =>
      _LiveMaterialPageRoute<T>(page: this);
}

class _LiveMaterialPageRoute<T> extends PageRoute<T>
    with MaterialRouteTransitionMixin<T> {
  _LiveMaterialPageRoute({required _LiveMaterialPage<T> page})
    : super(settings: page, allowSnapshotting: false);

  _LiveMaterialPage<T> get _page => settings as _LiveMaterialPage<T>;

  @override
  bool get opaque => false;

  @override
  bool get maintainState => true;

  @override
  Widget buildContent(BuildContext context) => _page.child;

  @override
  String get debugLabel => '${super.debugLabel}(${settings.name})';
}

CustomTransitionPage<T> _buildSlideUpPage<T>({
  required GoRouterState state,
  required Widget child,
}) => CustomTransitionPage<T>(
  key: state.pageKey,
  // go_router only names builder-based pages; the route observer needs this.
  name: state.name ?? state.path,
  arguments: <String, String>{
    ...state.pathParameters,
    ...state.uri.queryParameters,
  },
  fullscreenDialog: true,
  transitionDuration: const Duration(milliseconds: 280),
  reverseTransitionDuration: const Duration(milliseconds: 220),
  transitionsBuilder: (context, animation, secondaryAnimation, child) =>
      SlideTransition(
        position: animation.drive(
          Tween<Offset>(
            begin: const Offset(0, 1),
            end: Offset.zero,
          ).chain(CurveTween(curve: Curves.easeOutCubic)),
        ),
        child: child,
      ),
  child: child,
);

/// Computes the route redirect for the given authentication state.
String? redirectForAuthState({
  required AuthState authState,
  required String matchedLocation,
}) {
  final isBlocked =
      authState == AuthState.unknown || authState == AuthState.locked;
  final isNotConfigured = authState == AuthState.notConfigured;
  final isOnLockScreen = matchedLocation == '/lock';
  final isOnSetupScreen = matchedLocation == '/auth-setup';

  if (isBlocked) {
    return isOnLockScreen ? null : '/lock';
  }

  if (isNotConfigured && isOnLockScreen) {
    return '/';
  }

  if (!isNotConfigured && (isOnLockScreen || isOnSetupScreen)) {
    return '/';
  }

  return null;
}
