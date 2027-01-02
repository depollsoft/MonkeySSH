import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart' show RenderSliverMainAxisGroup;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/app_metadata.dart';
import '../../app/notification_navigation.dart';
import '../../app/store_capture.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/key_repository.dart';
import '../../data/repositories/snippet_repository.dart';
import '../../domain/commands/duplicate_host_command.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/agent_catalog.dart';
import '../../domain/models/connection_attention.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/snippet_key_tokens.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_composer_draft_store.dart';
import '../../domain/services/acp_inline_transcript_store.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_session_discovery_service.dart';
import '../../domain/services/app_review_demo_service.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/desktop_update_service.dart';
import '../../domain/services/hidden_agent_tools.dart';
import '../../domain/services/home_screen_shortcut_service.dart';
import '../../domain/services/host_cli_launch_preferences_service.dart';
import '../../domain/services/local_notification_service.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/mux_session_end_holds.dart';
import '../../domain/services/remote_multiplexer_service.dart';
import '../../domain/services/secure_transfer_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/socks_browser_store_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/telemetry_service.dart';
import '../../domain/services/terminal_theme_service.dart';
import '../../domain/services/tmux_service.dart';
import '../../domain/services/transfer_intent_service.dart';
import '../models/acp_resumable_sessions.dart';
import '../models/project_groups.dart';
import '../providers/connection_actions.dart';
import '../providers/connection_attention_provider.dart';
import '../providers/continue_session.dart';
import '../providers/entity_list_providers.dart';
import '../providers/host_row_providers.dart';
import '../view_models/mux_badge_controller.dart';
import '../widgets/acp_session_presentation.dart'
    show acpSessionsInWorkspace, acpWindowFolderLabels;
import '../widgets/agent_tool_icon.dart';
import '../widgets/agent_worktree_removal.dart';
import '../widgets/ai_session_picker.dart';
import '../widgets/attention_presentation.dart';
import '../widgets/brand_empty_state.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/brand_list_skeleton.dart';
import '../widgets/connection_agent_onboarding.dart';
import '../widgets/connection_attempt_dialog.dart';
import '../widgets/connection_preview_snippet.dart';
import '../widgets/connection_status_dot.dart';
import '../widgets/connection_viewer.dart';
import '../widgets/connection_window_status.dart';
import '../widgets/connections_waiting_section.dart';
import '../widgets/continue_session_tile.dart';
import '../widgets/delete_confirmation_dialog.dart';
import '../widgets/display_fold.dart';
import '../widgets/file_picker_helpers.dart';
import '../widgets/host_projects.dart';
import '../widgets/host_setup_checklist.dart';
import '../widgets/key_details_sheet.dart';
import '../widgets/keyboard_list_navigation.dart';
import '../widgets/library_panel.dart';
import '../widgets/linked_artifacts_sheet.dart';
import '../widgets/mono_header_title.dart';
import '../widgets/mux_inbox.dart';
import '../widgets/mux_window_layout_controls.dart';
import '../widgets/mux_window_status_badge.dart' show statusPillIconSize;
import '../widgets/panel_header.dart';
import '../widgets/premium_access.dart';
import '../widgets/reorder_helpers.dart';
import '../widgets/snippet_folder_dialog.dart';
import '../widgets/system_vertical_bar.dart';
import '../widgets/tmux_window_navigator.dart'
    show
        MuxWindowRow,
        MuxWindowPresentation,
        confirmMuxWindowClose,
        isMuxWindowSelectedHere,
        showMuxSessionPicker;
import '../widgets/tmux_window_policy.dart'
    show
        WindowListLabels,
        liveMonkeyMuxResumableAgentTools,
        mergeLiveMonkeyMuxAgentSessions,
        resolveResumableInstalledAgentTools;
import '../widgets/window_title_viewer.dart';
import 'snippet_edit_screen.dart';
import 'transfer_screen.dart';

part 'home/home_projects_view.dart';

const _connectionTileHorizontalPadding = 16.0;
const _connectionTileMinLeadingWidth = 24.0;
const _connectionTileHorizontalTitleGap = 12.0;
// The guide joining previews and windows runs under the link icon.
const _connectionSpine =
    _connectionTileHorizontalPadding + _connectionTileMinLeadingWidth / 2;

/// Top-level sections available on the home screen.
enum HomeScreenTab {
  /// Saved host definitions.
  hosts,

  /// Active SSH connections.
  connections,

  /// SSH key management.
  keys,

  /// Snippet management.
  snippets,
}

/// The main home screen - Termius-style sidebar layout.
class HomeScreen extends ConsumerStatefulWidget {
  /// Creates a new [HomeScreen].
  const HomeScreen({
    super.key,
    this.initialTab = HomeScreenTab.hosts,
    this.navigationId,
    this.waitingNavigation,
  });

  /// The tab selected when the home screen route is opened.
  final HomeScreenTab initialTab;

  /// Identifies the navigation that opened the route. A new value selects
  /// [initialTab] again, while other rebuilds keep the user's tab.
  final String? navigationId;

  /// Optional one-time action when a Live Activity opens Connections.
  final WaitingNavigation? waitingNavigation;

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen>
    with WidgetsBindingObserver {
  late int _selectedIndex;
  bool _isOpeningTerminalRoute = false;
  final _waitingSection = GlobalKey<ConnectionsWaitingSectionState>();

  // Keep the list stable across Home rebuilds, including the book layout.
  late final _connections = KeyboardListNavigation(
    autofocus: true,
    child: _ConnectionsPanel(waitingKey: _waitingSection),
  );

  void _selectInitialTab() {
    _selectedIndex = widget.initialTab.index;
    final waiting = widget.waitingNavigation;
    if (waiting == null) return;
    final id = widget.navigationId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.navigationId == id) {
        _waitingSection.currentState?.reveal(
          openSingle: waiting == WaitingNavigation.openSingle,
        );
      }
    });
  }

  /// Switches to the Connections tab so the user lands there when
  /// returning from the terminal.
  void switchToConnectionsTab() {
    if (_selectedIndex != 1) setState(() => _selectedIndex = 1);
  }

  /// Shows where an opened connection lives once the terminal closes. The
  /// project view already lists it, so it stays put.
  void showOpenedConnection() {
    if (_selectedIndex == 0 && ref.read(_projectViewProvider).shown) return;
    switchToConnectionsTab();
  }

  /// Switches back to the Hosts tab.
  void switchToHostsTab() {
    if (_selectedIndex != 0) setState(() => _selectedIndex = 0);
  }

  Future<void> _openTerminalRoute(
    String route, {
    ContinueTarget? resume,
  }) async {
    if (_isOpeningTerminalRoute) {
      return;
    }
    final router = GoRouter.maybeOf(context);
    if (router == null) {
      return;
    }
    _isOpeningTerminalRoute = true;
    // Release the double-tap guard once the terminal route has been pushed and
    // can capture input, rather than when `router.push` resolves. That future
    // only completes when the route is popped, and is orphaned entirely if the
    // route is instead removed via `go(...)` (for example navigating home from
    // SFTP). Tying the guard to it would leave it stuck `true`, permanently
    // blocking every future terminal open even though connections still open.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _releaseTerminalRouteGuard(),
    );
    try {
      await router.push(route, extra: resume);
    } finally {
      // Belt-and-suspenders: also release here, before the theme clear (which
      // can throw if the provider is gone) so a throw can never strand the guard.
      _releaseTerminalRouteGuard();
      if (mounted) {
        ref.read(terminalAppThemeOverrideProvider.notifier).clear();
      }
    }
  }

  // Nothing in build reads this flag, so no rebuild is needed to clear it.
  void _releaseTerminalRouteGuard() => _isOpeningTerminalRoute = false;

  DesktopUpdateService? _updates;

  void _notifyDesktopUpdate() {
    final updates = _updates;
    if (!mounted ||
        updates == null ||
        ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    if (updates.status != DesktopUpdateStatus.debian &&
        updates.status != DesktopUpdateStatus.windows &&
        updates.status != DesktopUpdateStatus.macos &&
        updates.status != DesktopUpdateStatus.updated) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(updates.message),
        action: updates.status == DesktopUpdateStatus.debian
            ? SnackBarAction(label: 'Install', onPressed: updates.installDebian)
            : null,
      ),
    );
  }

  StreamSubscription<String>? _incomingTransferSubscription;
  final Queue<String> _incomingTransferQueue = Queue<String>();
  String? _activeIncomingTransferPayload;
  bool _isHandlingIncomingTransfer = false;
  StreamSubscription<int>? _homeScreenShortcutSubscription;
  final Queue<int> _pendingHomeScreenShortcutHostIds = Queue<int>();
  int? _activeHomeScreenShortcutHostId;
  bool _isHandlingHomeScreenShortcut = false;

  // Breakpoint for switching between mobile and desktop layout
  static const double _mobileBreakpoint = 600;

  // Keeps the snippets panel, and the folder it shows, when folding or
  // turning the device moves it into another layout.
  final _snippetsPanelKey = GlobalKey<_SnippetsPanelState>();

  // Home's tabs, by _selectedIndex.
  static const _homeTabs = <_HomeTab>[
    _HomeTab(Icons.dns_outlined, Icons.dns_rounded, 'Hosts'),
    _HomeTab(Icons.link_outlined, Icons.link, 'Connections'),
    _HomeTab(Icons.key_outlined, Icons.key_rounded, 'Keys'),
    _HomeTab(Icons.code_outlined, Icons.code_rounded, 'Snippets'),
  ];

  @override
  void initState() {
    super.initState();
    _selectInitialTab();
    WidgetsBinding.instance.addObserver(this);
    if (supportsDesktopUpdates) {
      final updates = ref.read(desktopUpdateServiceProvider);
      _updates = updates;
      updates.addListener(_notifyDesktopUpdate);
    }
    final transferIntentService = ref.read(transferIntentServiceProvider);
    _incomingTransferSubscription = transferIntentService.incomingPayloads
        .listen((payload) {
          if (payload.isNotEmpty && mounted) {
            _enqueueIncomingTransferPayload(payload);
          }
        });
    _homeScreenShortcutSubscription = ref
        .read(homeScreenShortcutServiceProvider)
        .hostLaunches
        .listen((hostId) {
          if (mounted) {
            _enqueueHomeScreenShortcutHostLaunch(hostId);
          }
        });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_checkIncomingTransferPayload());
      }
    });
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab ||
        widget.navigationId != null &&
            oldWidget.navigationId != widget.navigationId) {
      _selectInitialTab();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _updates?.removeListener(_notifyDesktopUpdate);
    unawaited(_incomingTransferSubscription?.cancel());
    unawaited(_homeScreenShortcutSubscription?.cancel());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkIncomingTransferPayload());
      // Best effort: a failed check keeps the cached entitlement.
      unawaited(
        ref
            .read(monetizationServiceProvider)
            .refreshStoreEntitlement()
            .catchError((Object _) {}),
      );
    }
  }

  Future<void> _checkIncomingTransferPayload() async {
    final payload = await ref
        .read(transferIntentServiceProvider)
        .consumeIncomingTransferPayload();
    if (!mounted || payload == null || payload.isEmpty) {
      return;
    }
    _enqueueIncomingTransferPayload(payload);
  }

  void _enqueueIncomingTransferPayload(String encodedPayload) {
    final normalizedPayload = encodedPayload.trim();
    if (normalizedPayload.isEmpty ||
        normalizedPayload == _activeIncomingTransferPayload ||
        _incomingTransferQueue.contains(normalizedPayload)) {
      return;
    }
    _incomingTransferQueue.add(normalizedPayload);
    unawaited(_processIncomingTransferQueue());
  }

  Future<void> _processIncomingTransferQueue() async {
    if (_isHandlingIncomingTransfer) {
      return;
    }
    while (mounted && _incomingTransferQueue.isNotEmpty) {
      _isHandlingIncomingTransfer = true;
      final encodedPayload = _incomingTransferQueue.removeFirst();
      _activeIncomingTransferPayload = encodedPayload;
      try {
        await _handleIncomingTransferPayload(encodedPayload);
      } finally {
        _activeIncomingTransferPayload = null;
        _isHandlingIncomingTransfer = false;
      }
    }
  }

  Future<void> _handleIncomingTransferPayload(String encodedPayload) async {
    try {
      final hasAccess = await requireMonetizationFeatureAccess(
        context: context,
        ref: ref,
        feature: MonetizationFeature.encryptedTransfers,
        blockedAction: 'Open incoming encrypted transfer',
        blockedOutcome:
            'Unlock Pro to decrypt this transfer and import its hosts or keys.',
      );
      if (!hasAccess || !mounted) {
        return;
      }
      final transferPassphrase = await showTransferPassphraseDialog(
        context: context,
        title: 'Incoming transfer passphrase',
      );
      if (!mounted || transferPassphrase == null) {
        return;
      }

      final transferService = ref.read(secureTransferServiceProvider);
      final payload = await transferService.decryptPayload(
        encodedPayload: encodedPayload,
        transferPassphrase: transferPassphrase,
      );

      switch (payload.type) {
        case TransferPayloadType.host:
          if (!mounted) {
            return;
          }
          final confirmed = await showTransferPayloadImportConfirmationDialog(
            context: context,
            payload: payload,
          );
          if (!mounted || !confirmed) {
            return;
          }
          final host = await transferService.importHostPayload(payload);
          ref.invalidate(allHostsProvider);
          if (!mounted) {
            return;
          }
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Imported host: ${host.label}')),
          );
          break;
        case TransferPayloadType.key:
          if (!mounted) {
            return;
          }
          final confirmed = await showTransferPayloadImportConfirmationDialog(
            context: context,
            payload: payload,
          );
          if (!mounted || !confirmed) {
            return;
          }
          final key = await transferService.importKeyPayload(payload);
          ref.invalidate(allKeysProvider);
          if (!mounted) {
            return;
          }
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('Imported key: ${key.name}')));
          break;
        case TransferPayloadType.fullMigration:
          final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
          final preview = transferService.previewMigrationPayload(payload);
          if (!mounted) {
            return;
          }
          final mode = await showMigrationImportModeDialog(
            context: context,
            preview: preview,
            title: 'Incoming migration package',
            message: 'Choose how to apply the incoming data.',
          );
          if (mode == null || !mounted) {
            return;
          }
          await transferService.importFullMigrationPayload(
            payload: payload,
            mode: mode,
          );
          if (mode == MigrationImportMode.replace) {
            await sessionsNotifier.disconnectAll();
          }
          invalidateSyncedDataProviders(ref.invalidate);
          if (!mounted) {
            return;
          }
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Imported full migration package')),
          );
          break;
      }
    } on FormatException catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Import failed: ${error.message}')),
      );
    } on Exception {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Import failed. Check the file and try again.'),
        ),
      );
    }
  }

  void _enqueueHomeScreenShortcutHostLaunch(int hostId) {
    if (hostId <= 0 ||
        hostId == _activeHomeScreenShortcutHostId ||
        _pendingHomeScreenShortcutHostIds.contains(hostId)) {
      return;
    }
    _pendingHomeScreenShortcutHostIds.add(hostId);
    unawaited(_processHomeScreenShortcutQueue());
  }

  Future<void> _processHomeScreenShortcutQueue() async {
    if (_isHandlingHomeScreenShortcut) {
      return;
    }

    while (mounted && _pendingHomeScreenShortcutHostIds.isNotEmpty) {
      _isHandlingHomeScreenShortcut = true;
      final hostId = _pendingHomeScreenShortcutHostIds.removeFirst();
      _activeHomeScreenShortcutHostId = hostId;
      try {
        await _openHomeScreenShortcutHost(hostId);
      } finally {
        _activeHomeScreenShortcutHostId = null;
        _isHandlingHomeScreenShortcut = false;
      }
    }
  }

  Future<void> _openHomeScreenShortcutHost(int hostId) async {
    final host = await ref.read(hostRepositoryProvider).getById(hostId);
    if (!mounted) {
      return;
    }

    if (host == null) {
      await ref
          .read(homeScreenShortcutPreferencesServiceProvider)
          .setHostPinned(hostId, pinned: false);
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'That home screen host shortcut is no longer available',
          ),
        ),
      );
      return;
    }

    switchToConnectionsTab();
    unawaited(_openTerminalRoute('/terminal/${host.id}'));
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<Map<int, SshConnectionState>>(activeSessionsProvider, (
      previous,
      next,
    ) {
      final hadConnections = previous?.isNotEmpty ?? false;
      if (!hadConnections || next.isNotEmpty || _selectedIndex != 1) {
        return;
      }

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _selectedIndex != 1) {
          return;
        }
        switchToHostsTab();
      });
    });

    final size = MediaQuery.sizeOf(context);
    final displayFeatures = MediaQuery.displayFeaturesOf(context);
    final foldMediaQuery = MediaQueryData(
      size: size,
      displayFeatures: displayFeatures,
    );
    final verticalBar = SystemVerticalBarScope.maybeOf(context);
    if (verticalBar != null) {
      final layout = _buildVerticalBarLayout(
        verticalBar,
        _resolveSpreadFold(foldMediaQuery),
        foldMediaQuery,
      );
      if (layout != null) return layout;
    }
    final fold = resolveDisplayFold(foldMediaQuery);
    if (fold != null && fold.isVertical) {
      return _buildBookLayout(fold);
    }
    // Beside a vertical bar too short for the tabs, they run across the
    // bottom instead.
    final isWide = verticalBar == null && size.width >= _mobileBreakpoint;

    return isWide ? _buildDesktopLayout() : _buildMobileLayout();
  }

  /// The tabs a layout lists, as indexes into [_homeTabs], and which of them
  /// is selected.
  ///
  /// With connections on a page of their own, the tabs skip that one while
  /// the selection keeps its place for when the page goes away.
  ({List<int> indexes, int selected}) _visibleTabs({
    required bool showsConnectionsTab,
  }) {
    final indexes = showsConnectionsTab ? const [0, 1, 2, 3] : const [0, 2, 3];
    return (
      indexes: indexes,
      selected: max(0, indexes.indexOf(_selectedIndex)),
    );
  }

  /// Home on a display with a vertical bar, such as iPhone Duo's, in every
  /// pose.
  ///
  /// As in native apps, Settings and the tab bar stand in the vertical bar
  /// beside the status cluster, and the lists get the whole height; the panel
  /// headers name the tab. The selected panel's add action is a key just
  /// above the tabs, in reach of the thumb, in place of its header button.
  /// Across a [fold], held like a book or open flat, the selected panel takes
  /// the left page and live connections the right one, so the tabs skip
  /// Connections. Each page is about the size of the outer display.
  ///
  /// Null when the bar is too short for even the tabs without labels; home
  /// then lays out as it does without a vertical bar, with the tabs across
  /// the bottom.
  Widget? _buildVerticalBarLayout(
    SystemVerticalBar bar,
    DisplayFold? fold,
    MediaQueryData foldMediaQuery,
  ) {
    final (:indexes, :selected) = _visibleTabs(
      showsConnectionsTab: fold == null,
    );
    final panelIndex = indexes[selected];
    // A tab bar stays put under the keyboard, as on any iPhone.
    final column = resolveVerticalBarColumn(
      bar,
      foldMediaQuery,
      avoidsKeyboard: false,
    );
    // A short bar, as beside a Live Activity in landscape, gives way in
    // order so the tabs stay reachable: the add key first, whose button
    // returns to the panel header, then the tab labels, then Settings. None
    // of it depends on the tab, so switching to Connections, which has no
    // add action, leaves the rest of the rail where it was.
    final compactTabsExtent = VerticalBarTabs.extentFor(
      indexes.length,
      showsLabels: false,
    );
    if (compactTabsExtent > column.height) return null;
    final room = column.height - verticalBarItemExtent - verticalBarItemGap;
    final showsAddKey =
        VerticalBarTabs.extentFor(indexes.length) +
            verticalBarItemExtent +
            verticalBarItemGap <=
        room;
    final showsLabels = VerticalBarTabs.extentFor(indexes.length) <= room;
    final showsSettings = compactTabsExtent <= room;
    final addAction = showsAddKey ? _addAction(panelIndex) : null;
    // Without a tab bar across the bottom, the lists end above the home
    // indicator themselves.
    final content = SafeArea(
      child: _buildContent(
        index: panelIndex,
        showsAddButtons: !showsAddKey,
        showsQueue: fold == null,
      ),
    );
    return Scaffold(
      resizeToAvoidBottomInset: false,
      body: VerticalBarRailPortal(
        rail: (context) => VerticalBarRail(
          bar: bar,
          avoidsKeyboard: false,
          leading: [if (showsSettings) _buildSettingsButton()],
          trailing: [
            if (addAction != null) _buildAddKey(context, addAction),
            VerticalBarTabs(
              tabs: [
                for (final index in indexes)
                  VerticalBarTab(
                    icon: _homeTabs[index].icon,
                    selectedIcon: _homeTabs[index].selectedIcon,
                    label: _homeTabs[index].label,
                  ),
              ],
              selectedIndex: selected,
              showsLabels: showsLabels,
              onSelected: (tab) =>
                  setState(() => _selectedIndex = indexes[tab]),
            ),
          ],
        ),
        child: fold == null
            ? content
            : DisplayFoldSpread(
                fold: fold,
                leading: content,
                trailing: _buildConnectionsPage(),
              ),
      ),
    );
  }

  /// Splits home across a fold held like a book on a display without a
  /// vertical bar: the phone layout on the left page and live connections on
  /// the right page.
  Widget _buildBookLayout(DisplayFold fold) => ColoredBox(
    color: Theme.of(context).colorScheme.surface,
    child: DisplayFoldSpread(
      fold: fold,
      leading: _buildMobileLayout(
        showsConnectionsTab: false,
        showsSettings: false,
      ),
      // A bar matching the other page's keeps both panel headers on one
      // line, with Settings at the top right of the spread as on the phone.
      trailing: _buildConnectionsPage(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          actions: [_buildSettingsButton()],
        ),
      ),
    ),
  );

  /// Live connections on a fold's right page, set off from the left page by
  /// a hairline.
  Widget _buildConnectionsPage({AppBar? appBar}) => DecoratedBox(
    decoration: BoxDecoration(
      border: Border(
        left: BorderSide(
          color: Theme.of(context).colorScheme.outline.withAlpha(60),
        ),
      ),
    ),
    child: appBar == null
        ? SafeArea(child: _connections)
        : Scaffold(
            resizeToAvoidBottomInset: false,
            appBar: appBar,
            body: SafeArea(top: false, child: _connections),
          ),
  );

  Widget _buildSettingsButton() => IconButton(
    icon: const Icon(Icons.settings_outlined),
    tooltip: 'Settings',
    onPressed: () => context.push('/settings'),
  );

  /// The add action of the panel at [index] in [_homeTabs], which the
  /// vertical bar holds as a key in place of the panel header's button.
  /// Connections has none.
  _AddAction? _addAction(int index) => switch (index) {
    0 => (tooltip: 'Add host', onPressed: () => _addHost(context)),
    2 => (tooltip: 'Add key', onPressed: () => _addKey(context)),
    3 => (
      tooltip: 'Add snippet',
      onPressed: () => _snippetsPanelKey.currentState?._addSnippet(),
    ),
    _ => null,
  };

  /// The key for [action], filled in the accent like the header button it
  /// replaces: it is the screen's one primary action.
  Widget _buildAddKey(BuildContext context, _AddAction action) {
    final colorScheme = Theme.of(context).colorScheme;
    return IconButton(
      icon: const Icon(Icons.add),
      tooltip: action.tooltip,
      onPressed: action.onPressed,
      style: IconButton.styleFrom(
        backgroundColor: colorScheme.primary,
        foregroundColor: colorScheme.onPrimary,
        shape: const CircleBorder(),
      ),
    );
  }

  /// The phone layout, with an app bar across the top and a tab bar across
  /// the bottom.
  Widget _buildMobileLayout({
    bool showsConnectionsTab = true,
    bool showsSettings = true,
  }) {
    final (:indexes, :selected) = _visibleTabs(
      showsConnectionsTab: showsConnectionsTab,
    );
    return Scaffold(
      // This shell has no text input. Ignore stale IME insets left behind by
      // input-heavy routes.
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        titleSpacing: 18,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.asset(
                'assets/icons/monkeyssh_icon.png',
                width: 25,
                height: 25,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                ref.watch(appDisplayNameProvider),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.displayMono(
                  fontSize: 17,
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
            ),
          ],
        ),
        actions: [if (showsSettings) _buildSettingsButton()],
      ),
      // Rows clear a side inset, such as iPhone Duo's status bar strip when
      // an app opts out of the vertical bar; the app bar and tab bar already
      // pad themselves.
      body: SafeArea(
        top: false,
        bottom: false,
        child: _buildContent(
          index: indexes[selected],
          showsQueue: showsConnectionsTab,
        ),
      ),
      bottomNavigationBar: NavigationBar(
        // Keep destinations clear of edge-to-edge system navigation while an
        // IME inset temporarily reduces MediaQuery.padding.
        maintainBottomViewPadding: true,
        selectedIndex: selected,
        onDestinationSelected: (tab) =>
            setState(() => _selectedIndex = indexes[tab]),
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        height: 65,
        destinations: [for (final index in indexes) _mobileDestination(index)],
      ),
    );
  }

  Widget _mobileDestination(int index) {
    final label = _homeTabs[index].label;
    final destination = DefaultTextStyle.merge(
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      child: NavigationDestination(
        icon: _destinationIcon(index, selected: false),
        selectedIcon: _destinationIcon(index, selected: true),
        label: label,
      ),
    );
    // At large text sizes the last letter of Connections can wrap below
    // the fixed bar. Scale the label up only as far as its own tab permits.
    final style = NavigationBarTheme.of(context).labelTextStyle
        ?.resolve(const {WidgetState.selected});
    final size = style?.fontSize;
    if (size == null || MediaQuery.textScalerOf(context).scale(size) <= size) {
      return destination;
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(
            text: label,
            style: DefaultTextStyle.of(context).style.merge(style),
          ),
          textDirection: Directionality.of(context),
          maxLines: 1,
        )..layout();
        final width = painter.width.ceilToDouble();
        painter.dispose();
        return MediaQuery.withClampedTextScaling(
          maxScaleFactor: max(1, constraints.maxWidth / width),
          child: destination,
        );
      },
    );
  }

  Widget _destinationIcon(int index, {required bool selected}) {
    final icon = Icon(
      selected ? _homeTabs[index].selectedIcon : _homeTabs[index].icon,
    );
    if (index != HomeScreenTab.connections.index) return icon;
    return _WaitingBadge(child: icon);
  }

  Widget _buildDesktopLayout() {
    final appName = ref.watch(appDisplayNameProvider);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      body: Row(
        children: [
          // Sidebar navigation
          Container(
            width: 230,
            decoration: BoxDecoration(
              color: colorScheme.surface,
              border: Border(
                right: BorderSide(color: colorScheme.outline.withAlpha(60)),
              ),
            ),
            // The right inset belongs to the window edge beyond the content,
            // not to this column; applying it here squeezes the sidebar.
            child: SafeArea(
              right: false,
              child: LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Column(
                          children: [
                            // App header
                            Padding(
                              padding: const EdgeInsets.fromLTRB(
                                16,
                                20,
                                16,
                                12,
                              ),
                              child: Row(
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: Image.asset(
                                      'assets/icons/monkeyssh_icon.png',
                                      width: 32,
                                      height: 32,
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Flexible(
                                    child: MonoHeaderTitle(
                                      appName,
                                      fontSize: 16,
                                    ),
                                  ),
                                ],
                              ),
                            ),

                            Divider(
                              height: 1,
                              indent: 16,
                              endIndent: 16,
                              color: colorScheme.outline.withAlpha(40),
                            ),
                            const SizedBox(height: 12),

                            for (final (index, tab) in _homeTabs.indexed)
                              _NavItem(
                                icon: _destinationIcon(
                                  index,
                                  selected: _selectedIndex == index,
                                ),
                                label: tab.label,
                                selected: _selectedIndex == index,
                                onTap: () =>
                                    setState(() => _selectedIndex = index),
                              ),
                          ],
                        ),
                        Column(
                          children: [
                            Divider(
                              height: 1,
                              indent: 16,
                              endIndent: 16,
                              color: colorScheme.outline.withAlpha(40),
                            ),
                            const SizedBox(height: 8),

                            // Settings at bottom
                            _NavItem(
                              icon: const Icon(Icons.settings_outlined),
                              label: 'Settings',
                              selected: false,
                              onTap: () => context.push('/settings'),
                            ),
                            const SizedBox(height: 16),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Main content. The sidebar owns the left inset; the right one can
          // hold the status bar and camera, as on an open iPhone Duo.
          Expanded(
            child: SafeArea(
              left: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: _buildContent(),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// The panel at [index] in [_homeTabs], or the selected one. Without
  /// [showsAddButtons], its header leaves out the add button, whose action
  /// the vertical bar holds.
  Widget _buildContent({
    int? index,
    bool showsAddButtons = true,
    bool showsQueue = true,
  }) => Column(
    children: [
      const _TelemetryOptInPromptCard(),
      Expanded(
        child: switch (index ?? _selectedIndex) {
          0 => HostsPanel(
            showsAddButton: showsAddButtons,
            onShowConnections: showsQueue ? switchToConnectionsTab : null,
          ),
          // Arrows, Return and Esc drive the list from a hardware keyboard.
          1 => _connections,
          2 => _KeysPanel(showsAddButton: showsAddButtons),
          3 => SnippetsPanel(
            key: _snippetsPanelKey,
            showsAddButton: showsAddButtons,
          ),
          _ => HostsPanel(showsAddButton: showsAddButtons),
        },
      ),
    ],
  );
}

/// A panel's add action: what it is called and what it does.
typedef _AddAction = ({String tooltip, VoidCallback onPressed});

void _addHost(BuildContext context) => context.push('/hosts/add');

void _addKey(BuildContext context) => context.push('/keys/add');

/// The fold home's vertical bar layout splits into two pages at: a vertical
/// one, half open like a book or open flat.
///
/// [resolveDisplayFold] takes a flat fold for a crease in one screen, but
/// the open inner display is two outer displays wide, so home keeps the
/// spread rather than stretching one list across it.
DisplayFold? _resolveSpreadFold(MediaQueryData mediaQuery) {
  final fold = resolveDisplayFold(
    mediaQuery.copyWith(
      displayFeatures: [
        for (final feature in mediaQuery.displayFeatures)
          if (feature.type == DisplayFeatureType.fold)
            DisplayFeature(
              bounds: feature.bounds,
              type: feature.type,
              state: DisplayFeatureState.postureHalfOpened,
            )
          else
            feature,
      ],
    ),
  );
  return fold != null && fold.isVertical ? fold : null;
}

void _openTerminalRoute(
  BuildContext context,
  String route, {
  ContinueTarget? resume,
}) {
  final homeState = context.findAncestorStateOfType<_HomeScreenState>();
  if (homeState != null) {
    unawaited(homeState._openTerminalRoute(route, resume: resume));
    return;
  }
  final router = GoRouter.maybeOf(context);
  if (router != null) {
    unawaited(router.push(route, extra: resume));
  }
}

/// Subscribe only while visible, just like the queue. Both destinations use
/// the same auto-disposed snapshot, including while the list is scrolled.
class _WaitingBadge extends ConsumerWidget {
  const _WaitingBadge({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!attentionSurfaceVisible(context) ||
        !ref.watch(
          activeSessionsProvider.select((states) => states.isNotEmpty),
        )) {
      return child;
    }
    final count = ref.watch(
      waitingOnYouProvider.select((value) => value.items.length),
    );
    if (count == 0) return child;
    final scheme = Theme.of(context).colorScheme;
    return Badge.count(
      count: count,
      backgroundColor: scheme.error,
      textColor: scheme.onError,
      child: child,
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Widget icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Semantics(
      selected: selected,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: Material(
          color: selected ? colorScheme.primaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(8),
            child: Container(
              constraints: const BoxConstraints(minHeight: 48),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  IconTheme(
                    data: IconThemeData(
                      size: 21,
                      color: selected
                          ? colorScheme.onPrimaryContainer
                          : colorScheme.onSurfaceVariant,
                    ),
                    child: icon,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: selected
                            ? colorScheme.onPrimaryContainer
                            : colorScheme.onSurfaceVariant,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TelemetryOptInPromptCard extends ConsumerWidget {
  const _TelemetryOptInPromptCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final telemetryService = ref.watch(telemetryServiceProvider);
    if (!telemetryService.isAvailable) {
      return const SizedBox.shrink();
    }

    final promptState = ref.watch(telemetryOptInPromptNotifierProvider);
    if (promptState.isResolved) {
      return const SizedBox.shrink();
    }

    final hosts = ref.watch(allHostsProvider).asData?.value ?? const <Host>[];
    final hasSuccessfulConnection = hosts.any(
      (host) => host.lastConnectedAt != null,
    );
    final trigger = hasSuccessfulConnection
        ? 'successful_connection'
        : 'launches';
    final isEligible =
        hasSuccessfulConnection ||
        promptState.appLaunchCount >=
            TelemetryOptInPromptNotifier.minimumLaunchCountForPrompt;
    if (!isEligible) {
      return const SizedBox.shrink();
    }
    if (promptState.choice == TelemetryOptInPromptChoice.notShown) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) {
          return;
        }
        ref
            .read(telemetryOptInPromptNotifierProvider.notifier)
            .markShown(trigger: trigger);
      });
    }

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Material(
        color: colorScheme.primaryContainer.withAlpha(130),
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 12, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.insights_outlined,
                    color: colorScheme.onPrimaryContainer,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Help improve MonkeySSH',
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: colorScheme.onPrimaryContainer,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Share anonymous feature usage and crash reports so we can understand what works, what breaks, and where to improve the app.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onPrimaryContainer,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Never includes hostnames, usernames, commands, terminal output, file paths, clipboard contents, or credentials.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onPrimaryContainer.withAlpha(
                              210,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => unawaited(
                      ref
                          .read(telemetryOptInPromptNotifierProvider.notifier)
                          .dismiss(trigger: trigger),
                    ),
                    child: const Text('Not now'),
                  ),
                  FilledButton(
                    onPressed: () => unawaited(
                      ref
                          .read(telemetryOptInPromptNotifierProvider.notifier)
                          .accept(trigger: trigger),
                    ),
                    child: const Text('Share analytics'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Whether the Hosts tab offers its project view, and whether it is shown.
final _projectViewProvider = Provider.autoDispose<({bool offered, bool shown})>(
  (ref) {
    final chosen = ref.watch(homeGroupsByProjectNotifierProvider);
    final hosts = ref.watch(allHostsProvider).asData?.value;
    // Choosing the view took a project, so trust that until the hosts load.
    final offered =
        hosts?.any((host) => host.additionalProjects.isNotEmpty) ?? chosen;
    return (offered: offered, shown: offered && chosen);
  },
);

/// Panel for displaying and managing hosts inline.
class HostsPanel extends ConsumerWidget {
  /// Creates a [HostsPanel].
  const HostsPanel({
    super.key,
    this.showsAddButton = true,
    this.onShowConnections,
  });

  /// On a book fold the full queue is already visible on the opposite page.
  final VoidCallback? onShowConnections;

  /// Whether the header shows the Add Host button. Home leaves it out while
  /// the vertical bar holds the action.
  final bool showsAddButton;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hostsAsync = ref.watch(allHostsProvider);
    final empty = hostsAsync.asData?.value.isEmpty ?? false;
    final bar = SystemVerticalBarScope.maybeOf(context);
    final (:offered, shown: byProject) = ref.watch(_projectViewProvider);
    return LibraryPanel(
      title: byProject ? 'projects' : 'hosts',
      views: !offered
          ? null
          : (
              names: const ['hosts', 'projects'],
              selected: byProject ? 1 : 0,
              onSelected: (index) => unawaited(
                ref
                    .read(homeGroupsByProjectNotifierProvider.notifier)
                    .setEnabled(enabled: index == 1),
              ),
            ),
      count: hostsAsync.asData?.value.length ?? 0,
      // Projects are sorted by name.
      canArrange: !byProject,
      viewAction: byProject ? const MuxInboxButton() : null,
      add: showsAddButton && (!empty || bar != null)
          ? (icon: Icons.add, label: 'Add Host', run: () => _addHost(context))
          : null,
      secondary: empty
          ? null
          : (
              icon: Icons.upload_file_outlined,
              label: 'Import ssh_config',
              run: () => context.push('/hosts/import-ssh-config'),
            ),
      builder: (query, arranging) => hostsAsync.when(
        loading: () => const BrandListSkeleton(),
        error: (_, _) => BrandErrorState(
          title: 'couldn’t load hosts',
          message: 'Your saved hosts didn’t load.',
          onRetry: () => ref.invalidate(allHostsProvider),
        ),
        data: (hosts) {
          if (byProject) {
            return _RestsWhileCovered(
              child: _ProjectsView(
                hosts: hosts,
                query: query,
                header: _buildListHeader(context),
              ),
            );
          }
          if (hosts.isEmpty) return _buildEmptyState(context);
          final visible = query.isEmpty
              ? hosts
              : hosts
                    .where(
                      (host) =>
                          hostMatchesQuery(host, query) ||
                          host.projects.any(
                            (project) =>
                                project.name.toLowerCase().contains(query) ||
                                project.directory.toLowerCase().contains(query),
                          ),
                    )
                    .toList(growable: false);
          if (visible.isEmpty) return const LibraryNoResults('hosts');
          return _buildHostsList(
            ref,
            hosts,
            visible,
            arranging,
            query.isNotEmpty,
          );
        },
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) => _buildCenteredHostsState(
    child: BrandEmptyState(
      title: 'no hosts yet',
      message: 'Nothing to connect to — let’s fix that.',
      primaryLabel: 'Add Host',
      onPrimary: () => context.push('/hosts/add'),
      secondaryActions: [
        BrandEmptyAction(
          icon: Icons.upload_file_outlined,
          label: 'Import ssh_config',
          onTap: () => context.push('/hosts/import-ssh-config'),
        ),
        BrandEmptyAction(
          icon: Icons.content_paste_go_outlined,
          label: 'Paste SSH URL',
          onTap: () => unawaited(_openPastedSshUrl(context)),
        ),
      ],
    ),
  );

  Future<void> _openPastedSshUrl(BuildContext context) async {
    final clipboard = await Clipboard.getData(Clipboard.kTextPlain);
    final sshUrl = clipboard?.text?.trim();
    if (sshUrl == null || sshUrl.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Copy an ssh:// URL first.')),
        );
      }
      return;
    }
    final uri = Uri.tryParse(sshUrl);
    if (uri == null || uri.scheme != 'ssh' || uri.host.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Clipboard does not contain an ssh:// URL.'),
          ),
        );
      }
      return;
    }
    if (context.mounted) {
      unawaited(
        context.push('/hosts/add?sshUrl=${Uri.encodeQueryComponent(sshUrl)}'),
      );
    }
  }

  Widget _buildCenteredHostsState({required Widget child}) => CustomScrollView(
    slivers: [
      SliverFillRemaining(
        hasScrollBody: false,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: child,
          ),
        ),
      ),
    ],
  );

  /// What needs the user, and the way back to where they were.
  Widget _buildListHeader(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (onShowConnections != null)
        ConnectionsWaitingSection(onShowAll: onShowConnections),
      ContinueSessionTile(
        onChoose: onShowConnections,
        onOpen: (target) => _openTerminalRoute(
          context,
          '/terminal/${target.hostId}?continue=1',
          resume: target,
        ),
      ),
    ],
  );

  Widget _buildHostsList(
    WidgetRef ref,
    List<Host> hosts,
    List<Host> visible,
    bool arranging,
    bool filtering,
  ) => ReorderableListView.builder(
    // Keeps its place when home changes layout or tab and builds it anew.
    key: PageStorageKey(filtering ? 'filtered-hosts' : 'home-hosts'),
    header: arranging || filtering ? null : _buildListHeader(ref.context),
    padding: const EdgeInsets.symmetric(vertical: 4),
    buildDefaultDragHandles: false,
    itemCount: visible.length,
    onReorderItem: (oldIndex, newIndex) => unawaited(
      _reorderHosts(
        ref: ref,
        hosts: hosts,
        visible: visible,
        oldIndex: oldIndex,
        newIndex: newIndex,
      ),
    ),
    itemBuilder: (context, index) {
      final host = visible[index];
      return _HostRow(
        key: ValueKey('home-host-${host.id}'),
        host: host,
        reorderHandle: arranging ? ReorderGrip(index: index) : null,
      );
    },
  );

  Future<void> _reorderHosts({
    required WidgetRef ref,
    required List<Host> hosts,
    required List<Host> visible,
    required int oldIndex,
    required int newIndex,
  }) async {
    final reorderedIds = reorderVisibleIdsInFullOrder(
      allIds: hosts.map((host) => host.id).toList(growable: false),
      visibleIds: visible.map((host) => host.id).toList(growable: false),
      oldIndex: oldIndex,
      newIndex: newIndex,
    );
    await ref.read(hostRepositoryProvider).reorderByIds(reorderedIds);
  }
}

enum _HostContextAction {
  connect,
  newConnection,
  toggleHomeScreen,
  disconnect,
  edit,
  setupChecklist,
  duplicate,
  export,
  delete,
}

Future<void> _disconnectHostConnections(
  WidgetRef ref,
  int hostId,
  Iterable<int> connectionIds,
) async {
  // Read providers up front. Closing a project can remove the group widget.
  final sessions = ref.read(activeSessionsProvider.notifier);
  final tmux = ref.read(tmuxServiceProvider);
  final monkeyMux = ref.read(monkeyMuxServiceProvider);
  sessions.dismissLostConnectionsOfHost(hostId);
  for (final id in connectionIds.toList(growable: false)) {
    await disconnectAndClearMuxCaches(
      id,
      sessions: sessions,
      tmuxService: tmux,
      monkeyMuxService: monkeyMux,
    );
  }
}

/// Opens a row's context menu anchored at the centre of [context]'s render box.
Future<void> _showContextMenuAtCenter(
  BuildContext context,
  Future<void> Function(Offset globalPosition) showMenu,
) async {
  final renderBox = context.findRenderObject() as RenderBox?;
  if (renderBox == null) {
    return;
  }
  await showMenu(renderBox.localToGlobal(renderBox.size.center(Offset.zero)));
}

/// Shared Pro-gated, auth-gated, passphrase-protected export flow used by the
/// host and key rows; only the copy and payload builder differ.
Future<void> _exportEncryptedFile(
  BuildContext context,
  WidgetRef ref, {
  required String blockedAction,
  required String blockedOutcome,
  required bool requiresAuthorization,
  required String authorizationReason,
  required String authorizationRequiredMessage,
  required String passphraseTitle,
  required String defaultFileName,
  required String errorContext,
  required Future<String> Function(
    SecureTransferService service,
    String transferPassphrase,
  )
  buildPayload,
}) async {
  final hasAccess = await requireMonetizationFeatureAccess(
    context: context,
    ref: ref,
    feature: MonetizationFeature.encryptedTransfers,
    blockedAction: blockedAction,
    blockedOutcome: blockedOutcome,
  );
  if (!hasAccess || !context.mounted) {
    return;
  }
  if (requiresAuthorization) {
    final isAuthorized = await authorizeSensitiveTransferExport(
      context: context,
      authService: ref.read(authServiceProvider),
      readAuthState: () => ref.read(authStateProvider),
      reason: authorizationReason,
    );
    if (!context.mounted) {
      return;
    }
    if (!isAuthorized) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(authorizationRequiredMessage)));
      return;
    }
  }

  final transferPassphrase = await showTransferPassphraseDialog(
    context: context,
    title: passphraseTitle,
  );
  if (!context.mounted || transferPassphrase == null) {
    return;
  }

  try {
    final payload = await buildPayload(
      ref.read(secureTransferServiceProvider),
      transferPassphrase,
    );
    if (!context.mounted) {
      return;
    }
    await saveTransferPayloadToFile(
      context: context,
      payload: payload,
      defaultFileName: sanitizeTransferFileBaseName(defaultFileName),
      sharePositionOrigin: shareOriginFromContext(context),
    );
  } on FormatException catch (error) {
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(error.message)));
  } on Exception catch (error) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        library: 'home',
        context: ErrorDescription(errorContext),
      ),
    );
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Export failed. Try again.')));
  }
}

/// Watches [provider] while its enclosing route is current.
///
/// The terminal route is non-opaque so predictive back can reveal Home, which
/// otherwise keeps Home's preview rows subscribed and repainting on every live
/// terminal update. While covered, this widget retains the last snapshot
/// without watching [provider], then re-subscribes immediately when Home
/// becomes current again.
class _RouteVisibleValue<T> extends ConsumerStatefulWidget {
  const _RouteVisibleValue({required this.provider, required this.builder});

  final ProviderListenable<T> provider;
  final Widget Function(BuildContext context, WidgetRef ref, T value) builder;

  @override
  ConsumerState<_RouteVisibleValue<T>> createState() =>
      _RouteVisibleValueState<T>();
}

class _RouteVisibleValueState<T> extends ConsumerState<_RouteVisibleValue<T>> {
  ProviderListenable<T>? _cachedProvider;
  T? _cachedValue;
  bool _hasCachedValue = false;

  @override
  Widget build(BuildContext context) {
    final isVisible = ModalRoute.isCurrentOf(context) ?? true;
    final T value;
    if (isVisible) {
      value = ref.watch(widget.provider);
      _cachedProvider = widget.provider;
      _cachedValue = value;
      _hasCachedValue = true;
    } else if (_hasCachedValue && _cachedProvider == widget.provider) {
      value = _cachedValue as T;
    } else {
      value = ref.read(widget.provider);
      _cachedProvider = widget.provider;
      _cachedValue = value;
      _hasCachedValue = true;
    }
    return TickerMode(
      enabled: isVisible,
      child: widget.builder(context, ref, value),
    );
  }
}

/// Stops animations in [child] while another page covers this one: the
/// terminal's route stays see-through for predictive back, so Home keeps
/// running under it. They go on under a dialog or menu, and as soon as a
/// back gesture reveals them.
class _RestsWhileCovered extends StatelessWidget {
  const _RestsWhileCovered({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cover = ModalRoute.of(context)?.secondaryAnimation;
    if (cover == null) return child;
    return AnimatedBuilder(
      animation: cover,
      builder: (_, child) =>
          TickerMode(enabled: !cover.isCompleted, child: child!),
      child: child,
    );
  }
}

/// Hides [child] and stops its animations, such as a loading spinner, which
/// would otherwise draw frames that nobody sees.
class _Folded extends StatelessWidget {
  const _Folded({required this.folded, required this.child});

  final bool folded;
  final Widget child;

  @override
  Widget build(BuildContext context) => Offstage(
    offstage: folded,
    child: TickerMode(enabled: !folded, child: child),
  );
}

/// Keep the port with the hostname and read the endpoint as a single value.
class _HomeEndpoint extends StatelessWidget {
  const _HomeEndpoint({
    required this.user,
    required this.address,
    this.compact = false,
  });

  final String user;
  final String address;
  final bool compact;

  @override
  Widget build(BuildContext context) => Semantics(
    label: '$user@$address',
    excludeSemantics: true,
    child: DefaultTextStyle(
      style: FluttyTheme.monoStyle.copyWith(
        fontSize: compact ? 12 : 13,
        height: 1.35,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
      maxLines: compact ? 1 : null,
      overflow: compact ? TextOverflow.ellipsis : TextOverflow.clip,
      child: Wrap(
        textDirection: TextDirection.ltr,
        children: [Text('$user@'), Text(address)],
      ),
    ),
  );
}

class _HostRow extends ConsumerWidget {
  const _HostRow({
    required this.host,
    required this.reorderHandle,
    this.showProjects = true,
    super.key,
  });

  final bool showProjects;

  final Host host;
  final Widget? reorderHandle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    // The host opens its primary mux workspace. Plain SSH has only
    // explicitly saved folders, including the first one.
    final projectRows = host.additionalProjects;

    // Single per-host watch, paused while another route covers Home.
    return _RouteVisibleValue<HostRowData>(
      provider: hostRowDataProvider((
        hostId: host.id,
        lightThemeId: host.terminalThemeLightId,
        darkThemeId: host.terminalThemeDarkId,
        isDark: isDark,
      )),
      builder: (context, ref, rowData) => ConnectionPreviewViewer(
        connectionIds: rowData.connectionIds,
        visible: reorderHandle == null && projectRows.isEmpty,
        child: _buildRow(context, ref, theme, rowData, projectRows),
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    WidgetRef ref,
    ThemeData theme,
    HostRowData rowData,
    Iterable<HostProject> projects,
  ) {
    final colorScheme = theme.colorScheme;
    final isConnected = rowData.isConnected;
    final isConnectionStarting = rowData.isConnectionStarting;
    final connectionAttemptMessage = rowData.connectionAttemptMessage;
    final connectionCount = rowData.connectionCount;
    final isPinnedToHomeScreen = rowData.isPinnedToHomeScreen;
    final previewEntries = rowData.previewEntries;
    final endpoint = displayHostEndpoint(
      username: host.username,
      hostname: host.hostname,
      port: host.port,
    );
    final status = showProjects && projects.isNotEmpty && reorderHandle == null
        ? _HostProjects.watchStatus(
            ref,
            backend: host.projectBackend,
            projects: projects,
            connectionIds: rowData.connectionIds,
          )
        : null;
    final resumePrimary =
        status?.open.containsKey(host.tmuxSessionName?.trim()) ?? false;
    void openHostConnection() => unawaited(_openHostConnection(context, ref));

    return _HomeListRow(
      onTap: reorderHandle == null ? openHostConnection : null,
      onLongPress: () => unawaited(
        _showContextMenuAtCenter(
          context,
          (position) => _showContextMenu(context, ref, position),
        ),
      ),
      // Wait for the gesture winner so a project can claim its own menu.
      onSecondaryTapUp: (details) =>
          unawaited(_showContextMenu(context, ref, details.globalPosition)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ConnectionStatusDot(
                isConnected: isConnected,
                isConnecting: isConnectionStarting,
                size: 10,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            host.label,
                            overflow: TextOverflow.ellipsis,
                            style: FluttyTheme.itemTitle(theme, fontSize: 15),
                          ),
                        ),
                        if (host.isFavorite) ...[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.star_rounded,
                            semanticLabel: 'Favorite',
                            size: 16,
                            color: colorScheme.onTertiaryContainer,
                          ),
                        ],
                        if (isPinnedToHomeScreen) ...[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.home_rounded,
                            semanticLabel: 'Pinned to home screen',
                            size: 16,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ],
                        if (connectionCount > 0 && projects.isEmpty) ...[
                          const SizedBox(width: 8),
                          Semantics(
                            label: connectionCount == 1
                                ? '1 connection'
                                : '$connectionCount connections',
                            excludeSemantics: true,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: colorScheme.primaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                child: Text(
                                  '$connectionCount',
                                  style: FluttyTheme.displayMono(
                                    fontSize: 12,
                                    color: colorScheme.onPrimaryContainer,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    _HomeEndpoint(
                      user: endpoint.username,
                      address: '${endpoint.hostname}:${endpoint.port}',
                    ),
                    if (connectionAttemptMessage != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        connectionAttemptMessage,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onPrimaryContainer,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (resumePrimary) ...[
                const SizedBox(width: 8),
                Text(
                  'Resume',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colorScheme.onPrimaryContainer,
                  ),
                ),
              ],
              if (reorderHandle case final grip?)
                grip
              else
                Builder(
                  builder: (buttonContext) => _SmallIconButton(
                    icon: Icons.more_horiz,
                    tooltip: 'Host actions',
                    onTap: () => unawaited(
                      _showContextMenuAtCenter(
                        buttonContext,
                        (position) => _showContextMenu(context, ref, position),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          if (status != null)
            _HostProjects(
              host: host,
              projects: projects,
              open: status.open,
              count: status.count,
            )
          else if (projects.isEmpty &&
              previewEntries.any((entry) => entry.hasPreview) &&
              reorderHandle == null) ...[
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 24, end: 8),
              child: ConnectionPreviewStack(
                entries: previewEntries,
                compact: MediaQuery.sizeOf(context).height < 700,
                onTap: openHostConnection,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _openHostConnection(BuildContext context, WidgetRef ref) async {
    if (host.projects case [final primary, ...]) {
      _openProject(context, host.id, primary.name);
      return;
    }
    final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
    final connectionIds = sessionsNotifier.getConnectionsForHost(host.id);

    if (connectionIds.isEmpty) {
      await _openNewConnection(context, ref);
      return;
    }

    if (connectionIds.length == 1) {
      if (context.mounted) {
        context
            .findAncestorStateOfType<_HomeScreenState>()
            ?.showOpenedConnection();
        _openTerminalRoute(
          context,
          '/terminal/${host.id}?connectionId=${connectionIds.first}',
        );
      }
      return;
    }

    // The sheet can rebuild after this host row has been removed, so each tile
    // uses its own ConsumerWidget ref instead of capturing the row's ref.
    final selection = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: connectionIds.length + 2,
          itemBuilder: (context, index) {
            if (index == 0) {
              return ListTile(
                title: Text(host.label),
                subtitle: Text('${connectionIds.length} active connections'),
              );
            }
            if (index == connectionIds.length + 1) {
              return ListTile(
                leading: const Icon(Icons.add),
                title: const Text('New connection'),
                onTap: () => Navigator.pop(context, 'new'),
              );
            }
            final connectionId = connectionIds[connectionIds.length - index];
            return _ConnectionChooserTile(
              connectionId: connectionId,
              host: host,
              onTap: () => Navigator.pop(context, 'connection:$connectionId'),
            );
          },
        ),
      ),
    );

    if (!context.mounted || selection == null) {
      return;
    }

    if (selection == 'new') {
      await _openNewConnection(context, ref);
      return;
    }

    final selectedId = int.tryParse(selection.replaceFirst('connection:', ''));
    if (selectedId != null) {
      context
          .findAncestorStateOfType<_HomeScreenState>()
          ?.showOpenedConnection();
      _openTerminalRoute(
        context,
        '/terminal/${host.id}?connectionId=$selectedId',
      );
    }
  }

  Future<void> _openNewConnection(BuildContext context, WidgetRef ref) async {
    final result = await connectToHostWithProgressDialog(context, ref, host);

    if (!context.mounted) {
      return;
    }

    if (!result.success || result.connectionId == null) {
      return;
    }

    if (context.mounted) {
      context
          .findAncestorStateOfType<_HomeScreenState>()
          ?.showOpenedConnection();
      _openTerminalRoute(
        context,
        '/terminal/${host.id}?connectionId=${result.connectionId}',
      );
    }
  }

  Future<void> _showContextMenu(
    BuildContext context,
    WidgetRef ref,
    Offset globalPosition,
  ) async {
    final colorScheme = Theme.of(context).colorScheme;
    final pinnedHomeScreenShortcutHostIds = ref.read(
      pinnedHomeScreenShortcutHostIdsProvider,
    );
    final isPinnedToHomeScreen =
        supportsHomeScreenShortcutActions &&
        (pinnedHomeScreenShortcutHostIds.asData?.value.contains(host.id) ??
            false);
    final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
    final connectionIds = sessionsNotifier.getConnectionsForHost(host.id);
    final disconnectLabel = connectionIds.length > 1
        ? 'Disconnect all'
        : 'Disconnect';

    final overlay = Overlay.maybeOf(context);
    final overlayBox = overlay?.context.findRenderObject() as RenderBox?;
    if (overlayBox == null) {
      return;
    }
    // A mux host's primary project lives on this row. Keep its own
    // disconnect available beside the host-wide action for pooled logins.
    final primary = host.projectBackend == null
        ? null
        : host.projects.firstOrNull?.name;
    final matches = <SshSession>[
      if (primary != null && connectionIds.length > 1)
        for (final id in connectionIds)
          if (sessionsNotifier.getSession(id) case final session?)
            if (_HostProjects._workspace(
                  session,
                  sessionsNotifier.getActiveConnection(id),
                  host.projectBackend,
                ) ==
                primary)
              session,
    ];
    final selection = await showMenu<Object>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 0, 0),
        Offset.zero & overlayBox.size,
      ),
      items: [
        const PopupMenuItem<_HostContextAction>(
          value: _HostContextAction.connect,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.link),
            title: Text('Connect'),
          ),
        ),
        const PopupMenuItem<_HostContextAction>(
          value: _HostContextAction.newConnection,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.add),
            title: Text('New connection'),
          ),
        ),
        for (final session in matches)
          PopupMenuItem<SshSession>(
            value: session,
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.link_off_rounded),
              title: Text(
                matches.length == 1
                    ? 'Disconnect “$primary”'
                    : 'Disconnect #${session.connectionId} · $primary',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        if (connectionIds.isNotEmpty)
          PopupMenuItem<_HostContextAction>(
            value: _HostContextAction.disconnect,
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.link_off_rounded),
              title: Text(disconnectLabel),
            ),
          ),
        if (supportsHomeScreenShortcutActions)
          PopupMenuItem<_HostContextAction>(
            value: _HostContextAction.toggleHomeScreen,
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                isPinnedToHomeScreen ? Icons.home_rounded : Icons.home_outlined,
              ),
              title: Text(
                isPinnedToHomeScreen
                    ? 'Remove from Home Screen'
                    : 'Add to Home Screen',
              ),
            ),
          ),
        const PopupMenuDivider(),
        const PopupMenuItem<_HostContextAction>(
          value: _HostContextAction.edit,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.edit_outlined),
            title: Text('Edit'),
          ),
        ),
        if (!isAppReviewDemoHost(host))
          const PopupMenuItem<_HostContextAction>(
            value: _HostContextAction.setupChecklist,
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.checklist_rounded),
              title: Text('Setup Checklist'),
            ),
          ),
        const PopupMenuItem<_HostContextAction>(
          value: _HostContextAction.duplicate,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.copy),
            title: Text('Duplicate'),
          ),
        ),
        PopupMenuItem<_HostContextAction>(
          value: _HostContextAction.export,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(useShareSheet ? Icons.share : Icons.save_alt),
            title: Text(
              useShareSheet
                  ? 'Share Encrypted (Pro)'
                  : 'Export Encrypted File (Pro)',
            ),
          ),
        ),
        PopupMenuItem<_HostContextAction>(
          value: _HostContextAction.delete,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.delete_outline, color: colorScheme.error),
            title: Text('Delete', style: TextStyle(color: colorScheme.error)),
          ),
        ),
      ],
    );

    if (!context.mounted || selection == null) {
      return;
    }

    if (selection is SshSession && primary != null) {
      await _HostProjects._disconnect(ref, host, primary, selection);
      return;
    }
    switch (selection) {
      case _HostContextAction.connect:
        await _openHostConnection(context, ref);
        return;
      case _HostContextAction.newConnection:
        await _openNewConnection(context, ref);
        return;
      case _HostContextAction.toggleHomeScreen:
        await _toggleHomeScreenShortcut(
          context,
          ref,
          isPinnedToHomeScreen: isPinnedToHomeScreen,
        );
        return;
      case _HostContextAction.disconnect:
        await _disconnectHostConnections(ref, host.id, connectionIds);
        return;
      case _HostContextAction.edit:
        unawaited(context.push('/hosts/edit/${host.id}'));
        return;
      case _HostContextAction.setupChecklist:
        await showHostSetupChecklistSheet(context, host.id);
        return;
      case _HostContextAction.duplicate:
        await _duplicateHost(context, ref);
        return;
      case _HostContextAction.export:
        await _exportHostFile(context, ref);
        return;
      case _HostContextAction.delete:
        await _confirmDelete(context, ref);
        return;
    }
  }

  Future<void> _toggleHomeScreenShortcut(
    BuildContext context,
    WidgetRef ref, {
    required bool isPinnedToHomeScreen,
  }) async {
    await ref
        .read(homeScreenShortcutPreferencesServiceProvider)
        .setHostPinned(host.id, pinned: !isPinnedToHomeScreen);
    if (!context.mounted) {
      return;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          isPinnedToHomeScreen
              ? 'Removed from home screen shortcuts'
              : 'Added to home screen shortcuts',
        ),
      ),
    );
  }

  Future<void> _exportHostFile(BuildContext context, WidgetRef ref) =>
      _exportEncryptedFile(
        context,
        ref,
        blockedAction: 'Export encrypted host file',
        blockedOutcome:
            'Unlock Pro to share this host securely with another device.',
        requiresAuthorization:
            (host.password?.isNotEmpty ?? false) || host.keyId != null,
        authorizationReason: 'Authenticate to export host credentials',
        authorizationRequiredMessage: 'Authentication required for host export',
        passphraseTitle: 'Host transfer passphrase',
        defaultFileName:
            'host-${host.label.toLowerCase().replaceAll(' ', '-')}',
        errorContext: 'while exporting host data',
        buildPayload: (service, transferPassphrase) =>
            service.createHostPayload(
              host: host,
              transferPassphrase: transferPassphrase,
              includeReferencedKey: host.keyId != null,
            ),
      );

  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDeleteConfirmationDialog(
      context,
      title: 'Delete Host',
      message: 'Delete "${host.label}"? This removes the saved host.',
    );

    if (confirmed && context.mounted) {
      final deletedCount = await ref
          .read(hostRepositoryProvider)
          .delete(host.id);
      if (deletedCount > 0) {
        unawaited(ref.read(acpComposerDraftStoreProvider).forgetHost(host.id));
        unawaited(
          ref.read(acpInlineTranscriptStoreProvider).forgetHost(host.id),
        );
        unawaited(ref.read(acpSessionManagerProvider).forgetHost(host.id));
        unawaited(
          ref.read(socksBrowserStoreServiceProvider).forgetHost(host.id),
        );
        await ref
            .read(homeScreenShortcutPreferencesServiceProvider)
            .setHostPinned(host.id, pinned: false);
      }
    }
  }

  Future<void> _duplicateHost(BuildContext context, WidgetRef ref) async {
    await ref.read(duplicateHostCommandProvider).execute(host);
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Host duplicated')));
    }
  }
}

// Pass only the saved name. The terminal resolves its directory from the host.
void _openProject(BuildContext context, int hostId, String name) {
  context.findAncestorStateOfType<_HomeScreenState>()?.showOpenedConnection();
  _openTerminalRoute(
    context,
    Uri(
      path: '/terminal/$hostId',
      queryParameters: {'project': name},
    ).toString(),
  );
}

class _HostProjects extends ConsumerWidget {
  const _HostProjects({
    required this.host,
    required this.projects,
    required this.open,
    required this.count,
  });

  final Host host;
  final Iterable<HostProject> projects;
  final Map<String, List<SshSession>> open;
  final int count;

  static String? _workspace(
    SshSession session,
    ActiveConnection? connection,
    RemoteMuxBackend? backend,
  ) {
    if (session.isClosing ||
        connection?.state != SshConnectionState.connected) {
      return null;
    }
    return session.project?.resumeName(
      hostBackend: backend,
      projectBackend: session.projectBackend,
      attachedBackend: connection?.remoteMuxBackend,
      workspace: connection?.remoteMuxSessionName,
    );
  }

  Future<void> _showProjectMenu(
    BuildContext context,
    WidgetRef ref,
    Offset position,
    HostProject project,
    List<SshSession> matches,
  ) async {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final selected = await showMenu<SshSession>(
      context: context,
      semanticLabel: project.name,
      position: RelativeRect.fromSize(
        overlay.globalToLocal(position) & Size.zero,
        overlay.size,
      ),
      items: [
        PopupMenuItem(
          enabled: false,
          height: 32,
          child: Text(
            project.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const PopupMenuDivider(height: 8),
        PopupMenuItem(
          onTap: () {
            if (context.mounted) _openProject(context, host.id, project.name);
          },
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.link),
            title: Text(matches.isEmpty ? 'Connect' : 'Resume'),
          ),
        ),
        for (final session in matches)
          PopupMenuItem(
            value: session,
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.link_off_rounded),
              title: Text(
                matches.length == 1
                    ? 'Disconnect project'
                    : 'Disconnect #${session.connectionId}',
              ),
            ),
          ),
      ],
    );
    if (!context.mounted || selected == null) return;
    await _disconnect(ref, host, project.name, selected);
  }

  static Future<void> _disconnect(
    WidgetRef ref,
    Host host,
    String workspace,
    SshSession selected,
  ) async {
    // A switch or reconnect can finish in the menu or during cache cleanup.
    final sessions = ref.read(activeSessionsProvider.notifier);
    final id = selected.connectionId;
    await disconnectConnectionAndClearMuxCaches(
      ref,
      id,
      stillOwnsConnection: () =>
          identical(sessions.getSession(id), selected) &&
          _workspace(
                selected,
                sessions.getActiveConnection(id),
                host.projectBackend,
              ) ==
              workspace,
    );
  }

  static ({Map<String, List<SshSession>> open, int count}) watchStatus(
    WidgetRef ref, {
    required RemoteMuxBackend? backend,
    required Iterable<HostProject> projects,
    required List<int> connectionIds,
  }) {
    final sessions = ref.read(activeSessionsProvider.notifier);
    final clients = Set<Object>.identity();
    final open = <String, List<SshSession>>{};
    for (final id in connectionIds) {
      final assignment = ref.watch(connectionProjectProvider(id));
      final session = sessions.getSession(id);
      if (session == null || session.isClosing) continue;
      clients.add(session.client);
      if (assignment == null) continue;
      final workspace = ref.watch(
        activeConnectionProvider(id)
            .select((c) => _workspace(session, c, backend)),
      );
      if (workspace != null &&
          (backend != null ||
              projects.any(
                (entry) =>
                    entry.name == workspace &&
                    entry.directory == assignment.project.directory,
              ))) {
        (open[workspace] ??= []).add(session);
      }
    }
    return (open: open, count: clients.length);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    Widget tile(HostProject project) {
      final matches = open[project.name] ?? const <SshSession>[];
      return HostProjectTile(
        project: project,
        active: matches.isNotEmpty,
        onTap: () => _openProject(context, host.id, project.name),
        onShowMenu: (position) => unawaited(
          _showProjectMenu(context, ref, position, project, matches),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(24, 14, 12, 0),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Projects', style: theme.textTheme.labelLarge),
              ),
              if (count > 0) ...[
                Icon(
                  Icons.link_rounded,
                  size: 16,
                  color: theme.colorScheme.onPrimaryContainer,
                ),
                const SizedBox(width: 4),
                Text(
                  count == 1 ? '1 SSH connection' : '$count SSH connections',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onPrimaryContainer,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          for (final project in projects) tile(project),
        ],
      ),
    );
  }
}

class _ConnectionsPanel extends ConsumerWidget {
  const _ConnectionsPanel({required this.waitingKey});

  final GlobalKey<ConnectionsWaitingSectionState> waitingKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final connectionIds = ref.watch(connectionIdsProvider);
    final hosts = ref.watch(allHostsProvider).asData?.value ?? <Host>[];
    final hostLookup = {for (final host in hosts) host.id: host};
    final secondary = ref.watch(secondaryMuxAttachmentsProvider);
    final sessionsNotifier = ref.read(activeSessionsProvider.notifier);

    // One saved host may also have independent logins. Keep the original
    // connection order and group sessions sharing the very same SSH client.
    final assignments =
        <
          int,
          ({
            int hostId,
            Object client,
            HostProject project,
            RemoteMuxBackend? backend,
          })?
        >{};
    final projectClients = Set<Object>.identity();
    for (final id in connectionIds) {
      final assignment = ref.watch(connectionProjectProvider(id));
      assignments[id] = assignment;
      if (assignment != null) projectClients.add(assignment.client);
    }
    final groups = Map<Object, List<int>>.identity();
    final counts = <(int, String), int>{};
    final projects = <int, (int, String)>{};
    final groupedIds = <int>{};
    final groupedClients = <int, Object>{};
    final unprojectedGroupCounts = Map<Object, int>.identity();
    for (final id in connectionIds) {
      final assignment = assignments[id];
      if (assignment == null) {
        final client = sessionsNotifier.getSession(id)?.client;
        if (client != null && projectClients.contains(client)) {
          groupedIds.add(id);
          groupedClients[id] = client;
          unprojectedGroupCounts[client] =
              (unprojectedGroupCounts[client] ?? 0) + 1;
          (groups[client] ??= []).add(id);
        } else {
          groups[id] = [id];
        }
        continue;
      }
      // A terminal can switch between saved workspaces. Keep its header,
      // duplicate numbers and close action aligned with the windows below.
      final workspace = assignment.backend == null
          ? null
          : ref.watch(
              activeConnectionProvider(id).select(
                (c) => c?.remoteMuxBackend == assignment.backend
                    ? c?.remoteMuxSessionName
                    : null,
              ),
            );
      final name = workspace ?? assignment.project.name;
      final key = (assignment.hostId, name);
      projects[id] = key;
      counts[key] = (counts[key] ?? 0) + 1;
      groupedIds.add(id);
      (groups[assignment.client] ??= []).add(id);
    }
    final primaryCount = connectionIds.length - secondary.length;
    final showWindows =
        primaryCount == 1 ||
        (primaryCount == 2 && MediaQuery.sizeOf(context).width >= 900);
    Widget row(int id) {
      final project = projects[id];
      final grouped = groupedIds.contains(id);
      final hostId = sessionsNotifier.getActiveConnection(id)?.hostId;
      return _ConnectionRow(
        key: ValueKey(id),
        connectionId: id,
        showNumber: project != null
            ? counts[project]! > 1
            : grouped
            ? unprojectedGroupCounts[groupedClients[id]!]! > 1
            : connectionIds.length > 1,
        grouped: grouped,
        groupedProject: project?.$2,
        secondaryAttachments: secondary,
        showWindows: showWindows,
        host: hostLookup[hostId],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const PanelHeader(title: 'connections'),
        Expanded(
          child: connectionIds.isEmpty
              ? Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ConnectionsWaitingSection(key: waitingKey),
                        const BrandEmptyState(
                          title: 'no active sessions',
                          message:
                              'Open a host and your live terminals show up '
                              'here.',
                        ),
                      ],
                    ),
                  ),
                )
              : CustomScrollView(
                  key: const PageStorageKey('home-connections'),
                  slivers: [
                    SliverToBoxAdapter(
                      child: ConnectionsWaitingSection(key: waitingKey),
                    ),
                    for (final group in groups.entries)
                      if (group.key is int)
                        row(group.value.single)
                      else
                        SliverMainAxisGroup(
                          key: ObjectKey(group.key),
                          slivers: [
                            PinnedHeaderSliver(
                              child: _ProjectConnectionHeader(
                                ids: group.value,
                                allProjects: group.value.every(
                                  projects.containsKey,
                                ),
                                host:
                                    hostLookup[sessionsNotifier
                                        .getActiveConnection(group.value.first)
                                        ?.hostId],
                              ),
                            ),
                            for (final id in group.value) row(id),
                          ],
                        ),
                  ],
                ),
        ),
      ],
    );
  }
}

class _ProjectConnectionHeader extends ConsumerWidget {
  const _ProjectConnectionHeader({
    required this.ids,
    required this.allProjects,
    required this.host,
  });

  final List<int> ids;
  final bool allProjects;
  final Host? host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final connection = ref
        .read(activeSessionsProvider.notifier)
        .getActiveConnection(ids.first);
    if (connection == null) return const SizedBox.shrink();
    final endpoint = displayHostEndpoint(
      username: connection.config.username,
      hostname: connection.config.hostname,
      port: connection.config.port,
    );
    final name =
        host?.label ??
        connection.config.hostLabel ??
        'Host ${connection.hostId}';
    return Material(
      color: theme.colorScheme.surfaceContainer,
      child: ListTile(
        contentPadding: const EdgeInsetsDirectional.only(
          start: _connectionTileHorizontalPadding,
          end: 8,
        ),
        horizontalTitleGap: _connectionTileHorizontalTitleGap,
        minLeadingWidth: _connectionTileMinLeadingWidth,
        leading: Icon(
          Icons.link_rounded,
          color: theme.colorScheme.onPrimaryContainer,
          semanticLabel: '1 SSH connection',
        ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.itemTitle(
                  theme,
                  fontSize: 16,
                  selected: true,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              allProjects
                  ? (ids.length == 1 ? '1 project' : '${ids.length} projects')
                  : '${ids.length} sessions',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onPrimaryContainer,
              ),
            ),
          ],
        ),
        subtitle: _HomeEndpoint(
          user: endpoint.username,
          address: '${endpoint.hostname}:${endpoint.port}',
          compact: true,
        ),
        trailing: PopupMenuButton<String>(
          tooltip: 'Connection actions',
          icon: const Icon(Icons.more_horiz),
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'disconnect',
              child: Text(
                ids.length == 1
                    ? 'Disconnect'
                    : allProjects
                    ? 'Disconnect all projects'
                    : 'Disconnect all',
              ),
            ),
          ],
          onSelected: (_) => unawaited(
            _disconnectHostConnections(ref, connection.hostId, ids),
          ),
        ),
      ),
    );
  }
}

class _ConnectionRow extends ConsumerWidget {
  const _ConnectionRow({
    required this.connectionId,
    required this.showWindows,
    required this.secondaryAttachments,
    required this.showNumber,
    required this.grouped,
    required this.groupedProject,
    this.host,
    super.key,
  });
  final bool showWindows;
  final Set<int> secondaryAttachments;
  final bool showNumber;
  final bool grouped;
  final String? groupedProject;

  final int connectionId;
  final Host? host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final previewProvider = connectionPreviewProvider((
      connectionId: connectionId,
      lightThemeId: host?.terminalThemeLightId,
      darkThemeId: host?.terminalThemeDarkId,
      isDark: theme.brightness == Brightness.dark,
    ));
    ref.watch(
      activeConnectionProvider(connectionId).select(
        (connection) => (
          connection?.state,
          connection?.remoteMuxSessionName,
          connection?.remoteMuxBackend,
        ),
      ),
    );
    final connection = ref
        .read(activeSessionsProvider.notifier)
        .getActiveConnection(connectionId);
    if (connection == null) return const SliverToBoxAdapter();
    final state = connection.state;
    final endpoint = displayHostEndpoint(
      username: connection.config.username,
      hostname: connection.config.hostname,
      port: connection.config.port,
    );
    final user = endpoint.username;
    final address = '${endpoint.hostname}:${endpoint.port}';
    void openConnection() => _openTerminalRoute(
      context,
      '/terminal/${connection.hostId}?connectionId=$connectionId',
    );
    final preferredTmuxSessionName = resolvePreferredTmuxSessionName(
      structuredSessionName: host?.tmuxSessionName,
      autoConnectCommand: host?.autoConnectCommand,
    );

    final name =
        host?.label ??
        connection.config.hostLabel ??
        'Host ${connection.hostId}';
    final assignment = ref.watch(connectionProjectProvider(connectionId));
    final groupedShell = grouped && groupedProject == null;
    final workspace = groupedProject ?? connection.remoteMuxSessionName;
    final project = assignment != null && assignment.project.name == workspace
        ? assignment.project
        : host?.projects.where((p) => p.name == workspace).firstOrNull;
    final directory = project == null || project.directory.isEmpty
        ? '~'
        : project.directory;
    final header = Material(
      key: ValueKey('connection-header-$connectionId'),
      color: theme.scaffoldBackgroundColor,
      shape: grouped
          ? null
          : Border(bottom: BorderSide(color: colorScheme.outline)),
      child: ListTile(
        minTileHeight: grouped ? 58 : 68,
        minVerticalPadding: grouped ? 6 : 10,
        contentPadding: const EdgeInsetsDirectional.only(
          start: _connectionTileHorizontalPadding,
          end: 8,
        ),
        horizontalTitleGap: _connectionTileHorizontalTitleGap,
        minLeadingWidth: _connectionTileMinLeadingWidth,
        leading: Tooltip(
          message: state.name,
          child: Icon(
            state == SshConnectionState.connected
                ? grouped
                      ? groupedShell
                            ? Icons.terminal_rounded
                            : Icons.folder_outlined
                      : Icons.link_rounded
                : Icons.link_off_rounded,
            color: state == SshConnectionState.connected
                ? colorScheme.onPrimaryContainer
                : colorScheme.onSurfaceVariant,
          ),
        ),
        title: Row(
          children: [
            Flexible(
              child: Semantics(
                header: true,
                child: Text(
                  groupedShell
                      ? 'Shell'
                      : groupedProject ?? project?.name ?? name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FluttyTheme.itemTitle(
                    theme,
                    fontSize: 15,
                    selected: true,
                  ),
                ),
              ),
            ),
            if (showNumber) ...[
              const SizedBox(width: 8),
              Text(
                '#$connectionId',
                semanticsLabel: 'Connection $connectionId',
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 12,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
        subtitle: groupedShell
            ? _RouteVisibleValue<int>(
                provider: connectionPreviewRevisionForProvider(connectionId),
                builder: (context, ref, _) {
                  final live = ref
                      .read(activeSessionsProvider.notifier)
                      .getActiveConnection(connectionId);
                  return Text(
                    formatTerminalWorkingDirectoryLabel(
                          live?.workingDirectory,
                        ) ??
                        '~',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  );
                },
              )
            : project == null
            ? grouped
                  ? null
                  : _HomeEndpoint(user: user, address: address, compact: true)
            : Text(
                grouped ? directory : '$name · $directory',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
        trailing: IconButton(
          key: ValueKey('connection-disconnect-$connectionId'),
          tooltip: grouped
              ? (groupedShell ? 'Close shell' : 'Close project')
              : 'Disconnect',
          visualDensity: VisualDensity.standard,
          constraints: const BoxConstraints.tightFor(width: 48, height: 48),
          color: colorScheme.onSurfaceVariant,
          // Distinguish the connection action from the smaller, plain
          // close buttons for individual windows in the same column.
          iconSize: 30,
          icon: grouped
              ? Icon(
                  Icons.close,
                  size: 22,
                  semanticLabel: groupedShell
                      ? 'Close shell, connection $connectionId'
                      : 'Close $groupedProject',
                )
              : DecoratedBox(
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest,
                    shape: BoxShape.circle,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(5),
                    child: Icon(
                      Icons.close,
                      size: 20,
                      semanticLabel:
                          'Disconnect $name, connection $connectionId',
                    ),
                  ),
                ),
          onPressed: () => unawaited(
            disconnectConnectionAndClearMuxCaches(ref, connectionId),
          ),
        ),
        onTap: openConnection,
      ),
    );
    // Constrain the sticky identity to its own section. The preview leaves
    // with the list, and the next connection pushes this header out of view.
    return SliverMainAxisGroup(
      slivers: [
        PinnedHeaderSliver(child: header),
        SliverPadding(
          padding: const EdgeInsetsDirectional.only(
            start: _connectionSpine,
            bottom: 12,
          ),
          sliver: DecoratedSliver(
            decoration: BoxDecoration(
              border: BorderDirectional(
                start: BorderSide(color: colorScheme.outline),
              ),
            ),
            sliver: SliverList.list(
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: openConnection,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      16,
                      4,
                      _connectionTileHorizontalPadding,
                      8,
                    ),
                    child: _RouteVisibleValue<ConnectionPreviewStackEntry>(
                      provider: previewProvider,
                      builder: (context, _, previewEntry) =>
                          ConnectionPreviewViewer(
                            connectionIds: [connectionId],
                            // The header already identifies the connection.
                            child: previewEntry.hasPreview
                                ? ConnectionPreviewStack(
                                    entries: [previewEntry],
                                    showTitle:
                                        !grouped ||
                                        previewEntry.title !=
                                            'Connection #$connectionId',
                                    onTap: openConnection,
                                  )
                                : previewEntry.title ==
                                      'Connection #$connectionId'
                                ? const SizedBox.shrink()
                                : Align(
                                    alignment: AlignmentDirectional.centerStart,
                                    child: Text(
                                      previewEntry.title,
                                      style: FluttyTheme.monoStyle.copyWith(
                                        fontSize: 12,
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                          ),
                    ),
                  ),
                ),
                if ((!grouped ||
                        connection.remoteMuxBackend != null ||
                        assignment?.backend != null) &&
                    !secondaryAttachments.contains(connectionId) &&
                    state == SshConnectionState.connected)
                  _RestsWhileCovered(
                    key: ValueKey('tmux-badge-$connectionId'),
                    child: _TmuxConnectionBadge(
                      initiallyExpanded: showWindows,
                      secondaryAttachments: secondaryAttachments,
                      connectionId: connectionId,
                      preferredSessionName:
                          connection.remoteMuxSessionName ??
                          assignment?.project.name ??
                          preferredTmuxSessionName,
                      configuredMuxBackend:
                          connection.remoteMuxBackend ??
                          assignment?.backend ??
                          RemoteMuxBackendPresentation.fromStorageValue(
                            host?.remoteMuxBackend,
                          ) ??
                          RemoteMuxBackend.tmux,
                      tmuxExtraFlags: host?.tmuxExtraFlags,
                      onTap: openConnection,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ConnectionChooserTile extends ConsumerWidget {
  const _ConnectionChooserTile({
    required this.connectionId,
    required this.host,
    required this.onTap,
  });

  final int connectionId;
  final Host host;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final connection = ref.watch(activeConnectionProvider(connectionId));
    final previewEntry = ref.watch(
      connectionPreviewProvider((
        connectionId: connectionId,
        lightThemeId: host.terminalThemeLightId,
        darkThemeId: host.terminalThemeDarkId,
        isDark: theme.brightness == Brightness.dark,
      )),
    );
    final liveConnection =
        ref
            .read(activeSessionsProvider.notifier)
            .getActiveConnection(connectionId) ??
        connection;
    final livePreview = previewEntry.isStatus ? null : previewEntry.body;
    final createdAt = ref
        .read(activeSessionsProvider.notifier)
        .getSession(connectionId)
        ?.createdAt;
    final (:username, :hostname, :port) = displayHostEndpoint(
      username: host.username,
      hostname: host.hostname,
      port: host.port,
    );
    final endpoint = '$username@$hostname:$port';
    final subtitle = createdAt == null
        ? endpoint
        : '$endpoint\nOpened ${createdAt.hour.toString().padLeft(2, '0')}:${createdAt.minute.toString().padLeft(2, '0')}';

    final tile = ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      minTileHeight: 64,
      minVerticalPadding: 10,
      leading: const Icon(Icons.terminal),
      title: Text(
        'Connection #$connectionId',
        style: FluttyTheme.itemTitle(theme, fontSize: 15),
      ),
      subtitle: ConnectionPreviewSnippet(
        endpoint: subtitle,
        endpointStyle: FluttyTheme.monoStyle.copyWith(
          fontSize: 12,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        preview: livePreview,
        previewSnapshot: previewEntry.previewSnapshot,
        nativeAcpPreviewSnapshot: previewEntry.nativeAcpPreviewSnapshot,
        sessionTitle: liveConnection?.sessionTitle,
        windowTitle: liveConnection?.windowTitle,
        iconName: liveConnection?.iconName,
        workingDirectory: liveConnection?.workingDirectory,
        shellStatus: liveConnection?.shellStatus,
        lastExitCode: liveConnection?.lastExitCode,
        terminalTheme: previewEntry.terminalTheme,
      ),
      isThreeLine: livePreview != null,
      trailing: Text(
        switch (liveConnection?.state ?? SshConnectionState.disconnected) {
          SshConnectionState.connected => 'Connected',
          SshConnectionState.connecting => 'Connecting',
          SshConnectionState.authenticating => 'Auth',
          SshConnectionState.reconnecting => 'Reconnecting',
          SshConnectionState.error => 'Error',
          SshConnectionState.disconnected => 'Disconnected',
        },
        style: FluttyTheme.monoStyle.copyWith(
          fontSize: 12,
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      onTap: onTap,
    );
    return ConnectionPreviewViewer(connectionIds: [connectionId], child: tile);
  }
}

class _SmallIconButton extends StatelessWidget {
  const _SmallIconButton({
    required this.icon,
    required this.onTap,
    required this.tooltip,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String tooltip;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: tooltip,
    onTap: onTap,
    excludeSemantics: true,
    child: IconButton(
      onPressed: onTap,
      tooltip: tooltip,
      icon: Icon(icon, size: 21),
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );
}

class _KeysPanel extends ConsumerWidget {
  const _KeysPanel({this.showsAddButton = true});

  /// Whether the header shows the Add Key button.
  final bool showsAddButton;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keysAsync = ref.watch(allKeysProvider);
    return LibraryPanel(
      title: 'keys',
      count: keysAsync.asData?.value.length ?? 0,
      add: showsAddButton
          ? (icon: Icons.add, label: 'Add Key', run: () => _addKey(context))
          : null,
      builder: (query, _) => keysAsync.when(
        loading: () => const BrandListSkeleton(),
        error: (_, _) => BrandErrorState(
          title: 'couldn’t load keys',
          message: 'Your SSH keys didn’t load.',
          onRetry: () => ref.invalidate(allKeysProvider),
        ),
        data: (keys) {
          if (keys.isEmpty) return _buildEmptyState(context);
          final filtered = query.isEmpty
              ? keys
              : keys
                    .where(
                      (key) =>
                          key.name.toLowerCase().contains(query) ||
                          key.keyType.toLowerCase().contains(query),
                    )
                    .toList(growable: false);
          return filtered.isEmpty
              ? const LibraryNoResults('keys')
              : _buildKeysList(context, ref, filtered);
        },
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) => buildKeysEmptyState(context);

  Widget _buildKeysList(
    BuildContext context,
    WidgetRef ref,
    List<SshKey> keys,
  ) => ListView.builder(
    key: const PageStorageKey('home-keys'),
    padding: const EdgeInsets.symmetric(vertical: 4),
    itemCount: keys.length,
    itemBuilder: (context, index) {
      final key = keys[index];
      return SavedKeyRow(sshKey: key);
    },
  );
}

enum _KeyAction { export, delete }

/// Key details and authorized transfer actions shared with the Keys route.
class SavedKeyRow extends ConsumerWidget {
  /// Creates the row for a saved SSH key.
  const SavedKeyRow({required this.sshKey, super.key});

  /// The saved key. Only the public key can be copied directly from the row.
  final SshKey sshKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return _HomeListRow(
      onTap: () => showSshKeyDetailsSheet(context, sshKey),
      child: Row(
        children: [
          Icon(
            sshKeyIcon(sshKey.keyType),
            size: 21,
            color: colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 12),

          // Key info
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  sshKey.name,
                  style: FluttyTheme.itemTitle(theme, fontSize: 15),
                ),
                const SizedBox(height: 2),
                Text(
                  sshKeyTypeLabel(sshKey),
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),

          _SmallIconButton(
            icon: Icons.copy_rounded,
            tooltip: 'Copy public key',
            onTap: () => _copyPublicKey(context),
          ),
          PopupMenuButton<_KeyAction>(
            tooltip: 'Key actions',
            icon: const Icon(Icons.more_horiz),
            onSelected: (action) => switch (action) {
              _KeyAction.export => unawaited(_exportKeyFile(context, ref)),
              _KeyAction.delete => unawaited(_confirmDelete(context, ref)),
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: _KeyAction.export,
                child: Text(
                  useShareSheet ? 'Share encrypted' : 'Export encrypted',
                ),
              ),
              const PopupMenuDivider(),
              PopupMenuItem(
                value: _KeyAction.delete,
                child: Text(
                  'Delete',
                  style: TextStyle(color: colorScheme.error),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _copyPublicKey(BuildContext context) {
    unawaited(Clipboard.setData(ClipboardData(text: sshKey.publicKey)));
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Public key copied')));
  }

  Future<void> _exportKeyFile(BuildContext context, WidgetRef ref) =>
      _exportEncryptedFile(
        context,
        ref,
        blockedAction: 'Export encrypted key file',
        blockedOutcome:
            'Unlock Pro to move this SSH key securely to another device.',
        requiresAuthorization: true,
        authorizationReason: 'Authenticate to export private key',
        authorizationRequiredMessage: 'Authentication required for key export',
        passphraseTitle: 'Key transfer passphrase',
        defaultFileName:
            'key-${sshKey.name.toLowerCase().replaceAll(' ', '-')}',
        errorContext: 'while exporting key data',
        buildPayload: (service, transferPassphrase) => service.createKeyPayload(
          key: sshKey,
          transferPassphrase: transferPassphrase,
        ),
      );

  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDeleteConfirmationDialog(
      context,
      title: 'Delete Key',
      message:
          'Delete "${sshKey.name}"? You’ll need the private key to reconnect.',
    );

    if (confirmed && context.mounted) {
      final messenger = ScaffoldMessenger.of(context);
      await ref.read(keyRepositoryProvider).delete(sshKey.id);
      if (messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text('Deleted "${sshKey.name}"')),
        );
      }
    }
  }
}

/// Panel for displaying and managing snippets inline.
class SnippetsPanel extends ConsumerStatefulWidget {
  /// Creates a [SnippetsPanel].
  const SnippetsPanel({super.key, this.showsAddButton = true});

  /// Whether the header shows the Add Snippet button. Home leaves it out
  /// while the vertical bar holds the action.
  final bool showsAddButton;

  @override
  ConsumerState<SnippetsPanel> createState() => _SnippetsPanelState();
}

class _SnippetsPanelState extends ConsumerState<SnippetsPanel> {
  int? _selectedFolderId;
  bool _showsUnfiledSnippets = false;

  bool get _showsAllSnippets =>
      !_showsUnfiledSnippets && _selectedFolderId == null;

  @override
  Widget build(BuildContext context) {
    final snippetsAsync = ref.watch(allSnippetsProvider);
    final foldersAsync = ref.watch(allSnippetFoldersProvider);
    return LibraryPanel(
      title: 'snippets',
      count: snippetsAsync.asData?.value.length ?? 0,
      canArrange: true,
      secondary: (
        icon: Icons.create_new_folder_outlined,
        label: 'New Folder',
        run: () => unawaited(_createFolder(context)),
      ),
      add: widget.showsAddButton
          ? (icon: Icons.add, label: 'Add Snippet', run: _addSnippet)
          : null,
      builder: (query, arranging) => snippetsAsync.when(
        loading: () => const BrandListSkeleton(),
        error: (_, _) => BrandErrorState(
          title: 'couldn’t load snippets',
          message: 'Your snippets didn’t load.',
          onRetry: () => ref.invalidate(allSnippetsProvider),
        ),
        data: (snippets) => foldersAsync.when(
          loading: () => const BrandListSkeleton(),
          error: (_, _) => BrandErrorState(
            title: 'couldn’t load folders',
            message: 'Your snippet folders didn’t load.',
            onRetry: () => ref.invalidate(allSnippetFoldersProvider),
          ),
          data: (folders) =>
              _buildSnippetsBody(context, snippets, folders, query, arranging),
        ),
      ),
    );
  }

  void _addSnippet() {
    context.push(
      '/snippets/add',
      extra: SnippetEditPrefill(folderId: _selectedFolderId),
    );
  }

  Future<void> _createFolder(BuildContext context) async {
    final name = await showCreateSnippetFolderDialog(context);
    if (name == null || !context.mounted) {
      return;
    }

    try {
      final folderId = await ref
          .read(snippetRepositoryProvider)
          .insertFolder(SnippetFoldersCompanion.insert(name: name));
      if (!context.mounted) {
        return;
      }
      setState(() {
        _selectedFolderId = folderId;
        _showsUnfiledSnippets = false;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Created folder "$name"')));
    } on Exception catch (e) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: e,
          library: 'snippets',
          context: ErrorDescription('while creating a snippet folder'),
        ),
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not create folder. Try again.')),
        );
      }
    }
  }

  Future<void> _showFolderContextMenu(
    BuildContext context,
    LongPressStartDetails details,
    SnippetFolder folder,
    int snippetCount,
  ) async {
    final overlay = Overlay.of(context).context.findRenderObject();
    if (overlay is! RenderBox) {
      return;
    }

    final menuPosition = overlay.globalToLocal(details.globalPosition);
    final action = await showMenu<_SnippetFolderAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(menuPosition.dx, menuPosition.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: [
        const PopupMenuItem<_SnippetFolderAction>(
          value: _SnippetFolderAction.delete,
          child: Row(
            children: [
              Icon(Icons.delete_outline),
              SizedBox(width: 12),
              Text('Delete folder'),
            ],
          ),
        ),
      ],
    );

    if (action == _SnippetFolderAction.delete && context.mounted) {
      await _deleteFolder(context, folder, snippetCount);
    }
  }

  Future<void> _deleteFolder(
    BuildContext context,
    SnippetFolder folder,
    int snippetCount,
  ) async {
    final snippetLabel = snippetCount == 1
        ? '1 snippet'
        : '$snippetCount snippets';
    final confirmed = await showDeleteConfirmationDialog(
      context,
      title: 'Delete "${folder.name}"?',
      message: snippetCount == 0
          ? 'This folder will be removed.'
          : '$snippetLabel will move to No folder.',
    );
    if (!confirmed || !context.mounted) {
      return;
    }

    try {
      final deleted = await ref
          .read(snippetRepositoryProvider)
          .deleteFolder(folder.id);
      if (!context.mounted) {
        return;
      }
      setState(() {
        if (_selectedFolderId == folder.id) {
          _selectedFolderId = null;
          _showsUnfiledSnippets = snippetCount > 0;
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            deleted == 0
                ? 'Folder "${folder.name}" was already deleted.'
                : 'Deleted folder "${folder.name}"',
          ),
        ),
      );
    } on Exception catch (e, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: e,
          stack: stackTrace,
          library: 'snippets',
          context: ErrorDescription('while deleting a snippet folder'),
        ),
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not delete folder. Try again.')),
        );
      }
    }
  }

  Widget _buildSnippetsBody(
    BuildContext context,
    List<Snippet> snippets,
    List<SnippetFolder> folders,
    String query,
    bool arranging,
  ) {
    final folderIds = folders.map((folder) => folder.id).toSet();
    final selectedFolderId = folderIds.contains(_selectedFolderId)
        ? _selectedFolderId
        : null;
    SnippetFolder? selectedFolder;
    for (final folder in folders) {
      if (folder.id == selectedFolderId) {
        selectedFolder = folder;
        break;
      }
    }
    final inFolder = _visibleSnippets(
      snippets,
      selectedFolderId: selectedFolderId,
    );
    final folderNames = {for (final folder in folders) folder.id: folder.name};
    final visibleSnippets = query.isEmpty
        ? inFolder
        : inFolder
              .where(
                (snippet) => [
                  snippet.name,
                  snippetLiteralText(snippet.command),
                  ?snippet.description,
                  ?folderNames[snippet.folderId],
                ].any((s) => s.toLowerCase().contains(query)),
              )
              .toList(growable: false);
    final showsFolderFilters = folders.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showsFolderFilters)
          _buildFolderFilters(
            snippets: snippets,
            folders: folders,
            selectedFolderId: selectedFolderId,
          ),
        Expanded(
          child: visibleSnippets.isEmpty && query.isNotEmpty
              ? const LibraryNoResults('snippets')
              : visibleSnippets.isEmpty
              ? _buildEmptyState(context, selectedFolder?.name)
              : _buildSnippetsList(
                  context,
                  snippets,
                  visibleSnippets,
                  folderNames,
                  arranging,
                ),
        ),
      ],
    );
  }

  List<Snippet> _visibleSnippets(
    List<Snippet> snippets, {
    required int? selectedFolderId,
  }) {
    if (_showsUnfiledSnippets) {
      return snippets
          .where((snippet) => snippet.folderId == null)
          .toList(growable: false);
    }
    if (selectedFolderId == null) {
      return snippets;
    }
    return snippets
        .where((snippet) => snippet.folderId == selectedFolderId)
        .toList(growable: false);
  }

  Widget _buildFolderFilters({
    required List<Snippet> snippets,
    required List<SnippetFolder> folders,
    required int? selectedFolderId,
  }) {
    final unfiledCount = snippets
        .where((snippet) => snippet.folderId == null)
        .length;
    final folderCounts = <int, int>{};
    for (final snippet in snippets) {
      final folderId = snippet.folderId;
      if (folderId != null) {
        folderCounts[folderId] = (folderCounts[folderId] ?? 0) + 1;
      }
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(
        children: [
          FilterChip(
            label: Text('All (${snippets.length})'),
            selected: _showsAllSnippets,
            onSelected: (_) => setState(() {
              _selectedFolderId = null;
              _showsUnfiledSnippets = false;
            }),
          ),
          if (unfiledCount > 0 || _showsUnfiledSnippets) ...[
            const SizedBox(width: 8),
            FilterChip(
              label: Text('No folder ($unfiledCount)'),
              selected: _showsUnfiledSnippets,
              onSelected: (_) => setState(() {
                _selectedFolderId = null;
                _showsUnfiledSnippets = true;
              }),
            ),
          ],
          for (final folder in folders) ...[
            const SizedBox(width: 8),
            Tooltip(
              message: 'Long press for folder actions',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onLongPressStart: (details) => unawaited(
                  _showFolderContextMenu(
                    context,
                    details,
                    folder,
                    folderCounts[folder.id] ?? 0,
                  ),
                ),
                child: FilterChip(
                  label: Text(
                    '${folder.name} (${folderCounts[folder.id] ?? 0})',
                  ),
                  selected:
                      !_showsUnfiledSnippets && selectedFolderId == folder.id,
                  onSelected: (_) => setState(() {
                    _selectedFolderId = folder.id;
                    _showsUnfiledSnippets = false;
                  }),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context, String? selectedFolderName) =>
      Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: BrandEmptyState(
            title: selectedFolderName == null
                ? 'no snippets yet'
                : 'empty folder',
            message: selectedFolderName == null
                ? 'Save commands you keep retyping — {{variables}} and all.'
                : 'Nothing in this folder yet — add one or pick another above.',
            primaryLabel: 'Add Snippet',
            onPrimary: _addSnippet,
          ),
        ),
      );

  Widget _buildSnippetsList(
    BuildContext context,
    List<Snippet> allSnippets,
    List<Snippet> visibleSnippets,
    Map<int, String> folderNames,
    bool arranging,
  ) => ReorderableListView.builder(
    key: const PageStorageKey('home-snippets'),
    padding: const EdgeInsets.symmetric(vertical: 4),
    buildDefaultDragHandles: false,
    itemCount: visibleSnippets.length,
    onReorderItem: (oldIndex, newIndex) => unawaited(
      _reorderSnippets(
        allSnippets: allSnippets,
        visibleSnippets: visibleSnippets,
        oldIndex: oldIndex,
        newIndex: newIndex,
      ),
    ),
    itemBuilder: (context, index) {
      final snippet = visibleSnippets[index];
      return _SnippetRow(
        key: ValueKey('home-snippet-${snippet.id}'),
        snippet: snippet,
        folderName: _showsAllSnippets && snippet.folderId != null
            ? folderNames[snippet.folderId]
            : null,
        reorderHandle: arranging ? ReorderGrip(index: index) : null,
      );
    },
  );

  Future<void> _reorderSnippets({
    required List<Snippet> allSnippets,
    required List<Snippet> visibleSnippets,
    required int oldIndex,
    required int newIndex,
  }) async {
    final reorderedIds = reorderVisibleIdsInFullOrder(
      allIds: allSnippets.map((snippet) => snippet.id).toList(growable: false),
      visibleIds: visibleSnippets
          .map((snippet) => snippet.id)
          .toList(growable: false),
      oldIndex: oldIndex,
      newIndex: newIndex,
    );
    await ref.read(snippetRepositoryProvider).reorderByIds(reorderedIds);
  }
}

enum _SnippetFolderAction { delete }

enum _SnippetContextAction { copy, edit, delete }

class _SnippetRow extends ConsumerWidget {
  const _SnippetRow({
    required this.snippet,
    required this.reorderHandle,
    this.folderName,
    super.key,
  });

  final Snippet snippet;
  final String? folderName;
  final Widget? reorderHandle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return _HomeListRow(
      onTap: reorderHandle == null ? () => _copySnippet(context, ref) : null,
      onLongPress: () => unawaited(
        _showContextMenuAtCenter(
          context,
          (position) => _showContextMenu(context, ref, position),
        ),
      ),
      onSecondaryTapDown: (details) =>
          unawaited(_showContextMenu(context, ref, details.globalPosition)),
      child: Row(
        children: [
          // Snippet info
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  snippet.name,
                  style: FluttyTheme.itemTitle(theme, fontSize: 15),
                ),
                const SizedBox(height: 2),
                Text(
                  // What the snippet types: an escaped `\{key:1}` from
                  // the key-token upgrade shows as the text it sends.
                  snippetLiteralText(snippet.command).replaceAll('\n', ' '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 13,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                if (folderName case final folderName?) ...[
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Icon(
                        Icons.folder_outlined,
                        size: 12,
                        color: colorScheme.onSurface.withAlpha(140),
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          folderName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),

          if (reorderHandle case final grip?)
            grip
          else ...[
            _SmallIconButton(
              icon: Icons.copy_rounded,
              tooltip: 'Copy snippet',
              onTap: () => _copySnippet(context, ref),
            ),
            Builder(
              builder: (buttonContext) => _SmallIconButton(
                icon: Icons.more_horiz,
                tooltip: 'Snippet actions',
                onTap: () => unawaited(
                  _showContextMenuAtCenter(
                    buttonContext,
                    (position) => _showContextMenu(context, ref, position),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _showContextMenu(
    BuildContext context,
    WidgetRef ref,
    Offset globalPosition,
  ) async {
    final colorScheme = Theme.of(context).colorScheme;
    final overlay = Overlay.maybeOf(context);
    final overlayBox = overlay?.context.findRenderObject() as RenderBox?;
    if (overlayBox == null) {
      return;
    }

    final selection = await showMenu<_SnippetContextAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 0, 0),
        Offset.zero & overlayBox.size,
      ),
      items: [
        const PopupMenuItem<_SnippetContextAction>(
          value: _SnippetContextAction.copy,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.copy),
            title: Text('Copy command'),
          ),
        ),
        const PopupMenuItem<_SnippetContextAction>(
          value: _SnippetContextAction.edit,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.edit_outlined),
            title: Text('Edit'),
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem<_SnippetContextAction>(
          value: _SnippetContextAction.delete,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.delete_outline, color: colorScheme.error),
            title: Text('Delete', style: TextStyle(color: colorScheme.error)),
          ),
        ),
      ],
    );

    if (!context.mounted || selection == null) {
      return;
    }

    switch (selection) {
      case _SnippetContextAction.copy:
        _copySnippet(context, ref);
        return;
      case _SnippetContextAction.edit:
        unawaited(context.push('/snippets/edit/${snippet.id}'));
        return;
      case _SnippetContextAction.delete:
        await _confirmDelete(context, ref);
        return;
    }
  }

  void _copySnippet(BuildContext context, WidgetRef ref) {
    Clipboard.setData(ClipboardData(text: snippetLiteralText(snippet.command)));
    unawaited(ref.read(snippetRepositoryProvider).incrementUsage(snippet.id));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied "${snippet.name}" to clipboard')),
    );
  }

  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDeleteConfirmationDialog(
      context,
      title: 'Delete Snippet',
      message: 'Delete "${snippet.name}"? This can’t be undone.',
    );

    if (confirmed && context.mounted) {
      await ref.read(snippetRepositoryProvider).delete(snippet.id);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Deleted "${snippet.name}"')));
      }
    }
  }
}

// Closures for the connection tile follow its current attachment. A project
// shares one controller between its list and the search for that workspace.
MuxBadgeController _createHomeBadge({
  required ActiveSessionsNotifier sessions,
  required TmuxService tmux,
  required MonkeyMuxService monkeyMux,
  required MuxSessionEndHolds holds,
  required int Function() connectionId,
  required RemoteMuxBackend Function(SshSession) resolveBackend,
  required Future<String?> Function(SshSession, RemoteMuxBackend)
  resolveSessionName,
  required String? Function() extraFlags,
  bool searchable = false,
}) => MuxBadgeController(
  searchable: searchable,
  getSession: () => sessions.getSession(connectionId()),
  resolveBackend: resolveBackend,
  resolveSessionName: resolveSessionName,
  serviceForBackend: (backend) =>
      backend == RemoteMuxBackend.monkeyMux ? monkeyMux : tmux,
  extraFlags: extraFlags,
  onWindowsChanged: (windows) => sessions.updateConnectionSessionTitle(
    connectionId(),
    windows
        ?.where((window) => window.isActive)
        .firstOrNull
        ?.agentSessionDisplayTitle,
  ),
  // A close can finish, and disconnect, after its list is gone.
  disconnect: (session, stillEnded) => disconnectAndClearMuxCaches(
    session.connectionId,
    tmuxService: tmux,
    monkeyMuxService: monkeyMux,
    sessions: sessions,
    stillOwnsConnection: () =>
        stillEnded() &&
        identical(sessions.getSession(session.connectionId), session),
  ),
  sessionEndHolds: holds,
);

// Keep timeline chunks out of both the home badges and project search.
final _hostMuxChats = Provider.autoDispose.family<List<AcpSessionState>, int?>((
  ref,
  hostId,
) {
  final manager = ref.watch(acpSessionManagerProvider);
  ref.watch(
    acpSessionManagerStateProvider.select(
      (value) => AcpSessionsDigest.forHostMuxWindows(
        (value.asData?.value ?? manager.state).sessions,
        hostId: hostId,
      ),
    ),
  );
  final state =
      ref.read(acpSessionManagerStateProvider).asData?.value ?? manager.state;
  return [
    for (final session in state.sessions)
      if (session.key.hostId == hostId && session.isMuxWindowCandidate) session,
  ];
});

/// Lists the windows of the active tmux session or MonkeyMux workspace.
class _TmuxConnectionBadge extends ConsumerStatefulWidget {
  const _TmuxConnectionBadge({
    required this.secondaryAttachments,
    required this.initiallyExpanded,
    required this.connectionId,
    required this.configuredMuxBackend,
    required this.onTap,
    this.preferredSessionName,
    this.tmuxExtraFlags,
    this.projectWindows,
    this.windowQuery,
    super.key,
  });

  /// The project's list already has a heading and a controller.
  final MuxBadgeController? projectWindows;
  bool get windowsOnly => projectWindows != null;
  // Null while browsing, empty when the whole project or host matches.
  final String? windowQuery;

  final Set<int> secondaryAttachments;
  final bool initiallyExpanded;
  final int connectionId;
  final RemoteMuxBackend configuredMuxBackend;
  final String? preferredSessionName;
  final String? tmuxExtraFlags;

  /// Called when the user taps a window chip — opens the terminal.
  final VoidCallback onTap;

  @override
  ConsumerState<_TmuxConnectionBadge> createState() =>
      _TmuxConnectionBadgeState();
}

/// The workspace a window was listed in, and whether only from memory.
typedef _WindowOwner = ({
  SshSession session,
  RemoteMuxBackend backend,
  String sessionName,
  String? serverId,
  String? extraFlags,
  bool isRemembered,
});

class _TmuxConnectionBadgeState extends ConsumerState<_TmuxConnectionBadge> {
  static const _monkeyMuxSummaryIconAsset =
      'assets/icons/monkeyssh_icon_monochrome.png';
  static const _initialSessionFetchLimit = 24;
  static const _foldedWindowCount = 5;
  static const _prefetchSessionFetchLimit = 6;

  String? _preferredSessionToolName;
  late bool _expanded = widget.initiallyExpanded;
  bool _showSessions = false;
  bool _hasInitializedSessionProviders = false;
  bool _restoredUiState = false;
  Set<AgentLaunchTool>? _installedTools;
  bool _detectingInstalledTools = false;
  bool _installedToolsFailed = false;
  int _installedToolsGeneration = 0;
  ValueListenable<Set<AgentLaunchTool>?>? _installedToolsListenable;
  RemoteMuxBackend? _preferredAgentMuxBackend;
  String? _preferredAgentSessionName;
  bool _tmuxQueryScheduled = false;
  bool _needsTmuxQuery = true;

  @override
  void initState() {
    super.initState();
    if (widget.windowsOnly) {
      _badge.addListener(_badgeChanged);
      return;
    }
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    if (session == null) return;
    final workspace = knownMuxWorkspace(session);
    if (workspace != null) _badge.restore(session, workspace);
  }

  @override
  void didUpdateWidget(covariant _TmuxConnectionBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.projectWindows case final controller?) {
      if (!identical(_badge, controller)) {
        _badge.removeListener(_badgeChanged);
        _badge = controller..addListener(_badgeChanged);
      }
      return;
    }
    final connectionChanged = oldWidget.connectionId != widget.connectionId;
    final preferredSessionChanged =
        oldWidget.preferredSessionName != widget.preferredSessionName;
    final muxBackendChanged =
        oldWidget.configuredMuxBackend != widget.configuredMuxBackend;
    final tmuxExtraFlagsChanged =
        oldWidget.tmuxExtraFlags != widget.tmuxExtraFlags;
    if (connectionChanged ||
        preferredSessionChanged ||
        muxBackendChanged ||
        tmuxExtraFlagsChanged) {
      _badge.invalidateQuery();
      setState(() {
        if (connectionChanged || tmuxExtraFlagsChanged) {
          _installedToolsListenable?.removeListener(
            _handleInstalledToolsUpdated,
          );
          _installedToolsListenable = null;
          _installedTools = null;
          _detectingInstalledTools = false;
          _installedToolsFailed = false;
          _installedToolsGeneration++;
        }
        if (tmuxExtraFlagsChanged) {
          _showSessions = false;
          _hasInitializedSessionProviders = false;
        }
      });
      if (connectionChanged && _showSessions) {
        _loadInstalledTools();
      }
      _badge.onWindowsChanged(null);
      _needsTmuxQuery = true;
    }
  }

  late MuxBadgeController _badge =
      widget.projectWindows ??
      (_createHomeBadge(
        sessions: ref.read(activeSessionsProvider.notifier),
        tmux: ref.read(tmuxServiceProvider),
        monkeyMux: ref.read(monkeyMuxServiceProvider),
        holds: ref.read(muxSessionEndHoldsProvider),
        connectionId: () => widget.connectionId,
        resolveBackend: _resolveMuxBackend,
        resolveSessionName: _resolveMuxSessionName,
        extraFlags: () => widget.tmuxExtraFlags,
      )..addListener(_badgeChanged));

  // While another screen covers Home, a busy workspace changes the badge every
  // few seconds. The badge is built again when it shows again.
  void _badgeChanged() {
    if (!mounted || !_onstage) {
      return;
    }
    setState(() {});
  }

  bool _onstage = true;

  late final _attention = ConnectionAttentionInputs(onResort: _badgeChanged);

  @override
  void dispose() {
    _installedToolsListenable?.removeListener(_handleInstalledToolsUpdated);
    _installedToolsListenable = null;
    _installedToolsGeneration++;
    _badge.removeListener(_badgeChanged);
    if (!widget.windowsOnly) _badge.dispose();
    _attention.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _onstage = TickerMode.valuesOf(context).enabled;
    if (_restoredUiState) return;
    _restoredUiState = true;

    final storedState = PageStorage.maybeOf(context)
        ?.readState(context, identifier: _pageStorageIdentifier);
    if (storedState is! Map<Object?, Object?>) return;

    _expanded = storedState['expanded'] as bool? ?? _expanded;
    _showSessions = storedState['showSessions'] as bool? ?? _showSessions;

    if (!_hasAgentSessionAccess) {
      _showSessions = false;
    }
    if (_showSessions) {
      _hasInitializedSessionProviders = true;
      _loadInstalledTools(notify: false);
    }
  }

  void _bindInstalledToolsListenable() {
    final next = ref
        .read(tmuxServiceProvider)
        .installedAgentToolsListenable(widget.connectionId);
    if (identical(_installedToolsListenable, next)) return;
    _installedToolsListenable?.removeListener(_handleInstalledToolsUpdated);
    _installedToolsListenable = next;
    next?.addListener(_handleInstalledToolsUpdated);
  }

  void _handleInstalledToolsUpdated() {
    if (!mounted || !_hasInitializedSessionProviders) return;
    final updated = _installedToolsListenable?.value;
    if (updated == null) return;
    _applyDetectedInstalledTools(updated);
  }

  void _applyDetectedInstalledTools(Set<AgentLaunchTool> detected) {
    final next = Set<AgentLaunchTool>.unmodifiable(detected);
    final changed =
        _installedTools == null ||
        _installedTools!.length != next.length ||
        !_installedTools!.containsAll(next);
    if (changed || _detectingInstalledTools || _installedToolsFailed) {
      setState(() {
        _installedTools = next;
        _detectingInstalledTools = false;
        _installedToolsFailed = false;
      });
    }
    if (_showSessions) {
      unawaited(_prefetchPreferredSessionProvider());
    }
  }

  void _loadInstalledTools({bool notify = true, bool forceRefresh = false}) {
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    if (session == null) return;

    _bindInstalledToolsListenable();
    final generation = ++_installedToolsGeneration;
    final shouldShowLoading = _installedTools == null;
    if (shouldShowLoading != _detectingInstalledTools ||
        _installedToolsFailed) {
      if (notify) {
        setState(() {
          _detectingInstalledTools = shouldShowLoading;
          _installedToolsFailed = false;
        });
      } else {
        _detectingInstalledTools = shouldShowLoading;
        _installedToolsFailed = false;
      }
    }
    final tmuxService = ref.read(tmuxServiceProvider);
    unawaited(() async {
      try {
        final detected = forceRefresh
            ? await tmuxService.refreshInstalledAgentTools(session)
            : await tmuxService.detectInstalledAgentTools(session);
        if (!mounted || generation != _installedToolsGeneration) return;
        _applyDetectedInstalledTools(detected);
      } on Object {
        if (!mounted || generation != _installedToolsGeneration) return;
        final shouldSurfaceFailure =
            _installedTools == null || _resolvedSessionTools().isEmpty;
        if (!_detectingInstalledTools &&
            (!shouldSurfaceFailure || _installedToolsFailed)) {
          return;
        }
        setState(() {
          _detectingInstalledTools = false;
          if (shouldSurfaceFailure) {
            _installedToolsFailed = true;
          }
        });
      }
    }());
  }

  List<AgentLaunchTool> _resolvedSessionTools() {
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    final liveTools = <AgentLaunchTool>[
      ...liveMonkeyMuxResumableAgentTools(
        _badge.muxBackend,
        _badge.windows ?? const <TmuxWindow>[],
      ),
      if (_badge.muxBackend == RemoteMuxBackend.monkeyMux && session != null)
        for (final acpSession in liveAcpToolSessionsForHost(
          ref.read(acpSessionManagerProvider).state,
          hostId: session.hostId,
        ))
          ?acpSession.tool,
    ];
    return resolveResumableInstalledAgentTools(
      _installedTools ?? const <AgentLaunchTool>{},
      liveTools: liveTools,
      preferredTool: agentDescriptorForLabel(_preferredSessionToolName)?.tool,
    );
  }

  String get _pageStorageIdentifier =>
      'tmux-badge-state-${widget.connectionId}-${widget.configuredMuxBackend.storageValue}'
      '${widget.windowsOnly ? '-windows' : ''}';

  void _persistUiState() {
    PageStorage.maybeOf(context)?.writeState(context, <String, Object>{
      'expanded': _expanded,
      'showSessions': _showSessions,
    }, identifier: _pageStorageIdentifier);
  }

  /// Pro gate for the AI Sessions row. [build] passes a watched value so a
  /// purchase that completes while the badge is on screen unlocks it at once.
  bool _allowsAgentSessions(AsyncValue<MonetizationState> monetization) =>
      (monetization.asData?.value ??
              ref.read(monetizationServiceProvider).currentState)
          .allowsFeature(MonetizationFeature.agentLaunchPresets);

  bool get _hasAgentSessionAccess =>
      _allowsAgentSessions(ref.read(monetizationStateProvider));

  RemoteMuxBackend _resolveMuxBackend(SshSession session) {
    final activeBackend = session.remoteMuxBackend ?? session.projectBackend;
    if (activeBackend != null) {
      return activeBackend;
    }
    final preferredAgentBackend = _preferredAgentMuxBackend;
    if (preferredAgentBackend != null) {
      return preferredAgentBackend;
    }
    return widget.configuredMuxBackend == RemoteMuxBackend.auto
        ? RemoteMuxBackend.tmux
        : widget.configuredMuxBackend;
  }

  RemoteMultiplexerService _serviceForBackend(RemoteMuxBackend backend) =>
      backend == RemoteMuxBackend.monkeyMux
      ? ref.read(monkeyMuxServiceProvider)
      : ref.read(tmuxServiceProvider);

  Future<String?> _resolveMuxSessionName(
    SshSession session,
    RemoteMuxBackend backend,
  ) async {
    final activeSessionName = session.remoteMuxSessionName?.trim();
    if (activeSessionName != null &&
        activeSessionName.isNotEmpty &&
        session.remoteMuxBackend == backend) {
      return activeSessionName;
    }
    // A restored project already owns a workspace before its shell attaches.
    final project = session.project;
    if (project != null && session.projectBackend == backend) {
      return project.name;
    }
    final preferredAgentSessionName = _preferredAgentSessionName;
    if (preferredAgentSessionName != null &&
        _preferredAgentMuxBackend == backend) {
      return preferredAgentSessionName;
    }
    final preferredSessionName = widget.preferredSessionName?.trim();
    if (preferredSessionName != null && preferredSessionName.isNotEmpty) {
      return preferredSessionName;
    }
    if (backend == RemoteMuxBackend.monkeyMux) {
      return null;
    }
    return ref
        .read(tmuxServiceProvider)
        .currentSessionName(session, extraFlags: widget.tmuxExtraFlags);
  }

  Future<void> _handleLockedAiSessionsTap() => requireMonetizationFeatureAccess(
    context: context,
    ref: ref,
    feature: MonetizationFeature.agentLaunchPresets,
    blockedAction: 'Open coding-agent sessions from tmux',
    blockedOutcome:
        'Unlock Pro to discover and jump back into Codex, Claude Code, '
        'Copilot CLI, or OpenCode sessions.',
  );

  String? _resolveRecentSessionScopeWorkingDirectory(SshSession session) {
    final activeWindow = _badge.windows?.where((w) => w.isActive).firstOrNull;
    final activeNativeKey = _badge.muxBackend == RemoteMuxBackend.monkeyMux
        ? session.activeNativeAcpSessionKey
        : null;
    final activeNativeCwd = activeNativeKey == null
        ? null
        : ref
              .read(acpSessionManagerProvider)
              .state
              .byKeyValue(activeNativeKey.value)
              ?.cwd;
    return resolveTmuxAiSessionScopeWorkingDirectory(
      activeNativeWorkingDirectory: activeNativeCwd,
      liveTerminalWorkingDirectory: activeWindow?.currentPath,
      sessionWorkingDirectory: session.workingDirectory,
    );
  }

  Future<void> _prefetchPreferredSessionProvider() async {
    if (!_hasAgentSessionAccess) return;
    final toolName = _preferredSessionToolName;
    if (toolName == null || toolName.isEmpty) return;
    if (_installedTools == null) return;
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    if (session == null) return;
    final hiddenTools = ref
        .read(hiddenAgentToolsProvider(session.hostId))
        .asData
        ?.value;
    if (hiddenTools == null) return;
    final eligibleNames = {
      for (final tool in _resolvedSessionTools())
        if (!hiddenTools.contains(tool)) ?tool.discoveredSessionToolName,
    };
    if (!eligibleNames.contains(toolName)) return;

    await ref
        .read(agentSessionDiscoveryServiceProvider)
        .prefetchSessions(
          session,
          workingDirectory: _resolveRecentSessionScopeWorkingDirectory(session),
          maxPerTool: _prefetchSessionFetchLimit,
          toolName: toolName,
        );
  }

  @override
  Widget build(BuildContext context) {
    final connectionState = ref.watch(
      activeSessionsProvider.select((state) => state[widget.connectionId]),
    );
    final hostId = ref.watch(
      activeConnectionProvider(widget.connectionId)
          .select((connection) => connection?.hostId),
    );
    // A project's own workspace wins over the host's agent preset, which can
    // name another one.
    final preferences = hostId == null || widget.windowsOnly
        ? null
        : ref.watch(hostAgentBadgePreferencesProvider(hostId));
    final preferred = preferences?.asData?.value;
    final preferredToolChanged =
        _preferredSessionToolName != preferred?.toolName;
    final preferencesChanged =
        preferredToolChanged ||
        _preferredAgentMuxBackend != preferred?.muxBackend ||
        _preferredAgentSessionName != preferred?.sessionName;
    _preferredSessionToolName = preferred?.toolName;
    _preferredAgentMuxBackend = preferred?.muxBackend;
    _preferredAgentSessionName = preferred?.sessionName;
    if (_showSessions && preferredToolChanged) {
      unawaited(_prefetchPreferredSessionProvider());
    }
    _needsTmuxQuery |= preferencesChanged;
    if (!widget.windowsOnly &&
        preferences?.isLoading != true &&
        !_tmuxQueryScheduled &&
        (_needsTmuxQuery ||
            (connectionState == SshConnectionState.connected &&
                !_badge.loadingWindows &&
                !_badge.queried))) {
      _tmuxQueryScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _tmuxQueryScheduled = false;
        _needsTmuxQuery = false;
        if (mounted) {
          unawaited(_badge.queryTmux());
        }
      });
    }

    if (widget.windowQuery != null && _badge.windowLookupFailed) {
      return _WindowSearchRetry(onRetry: () => unawaited(_badge.queryTmux()));
    }
    if (!_badge.queried ||
        _badge.windows == null ||
        widget.windowQuery != null && _badge.isRestored) {
      return const SizedBox.shrink();
    }

    final windows = _badge.windows!;
    final connections = ref.read(activeSessionsProvider.notifier);
    final activeSession = connections.getSession(widget.connectionId);
    final selectedChat = _badge.muxBackend == RemoteMuxBackend.monkeyMux
        ? ref.watch(
            activeSessionsProvider.select(
              (_) => connections
                  .getSession(widget.connectionId)
                  ?.activeNativeAcpSessionKey,
            ),
          )
        : null;
    final nativeAcpSessions = _badge.muxBackend == RemoteMuxBackend.monkeyMux
        ? ref.watch(_hostMuxChats(activeSession?.hostId))
        : const <AcpSessionState>[];
    final allEntries = _attention.entries(
      context,
      ref,
      windows: windows,
      // A project never lists the chats of sibling workspaces.
      sessions: activeSession?.project == null && !widget.windowsOnly
          ? nativeAcpSessions
          : acpSessionsInWorkspace(nativeAcpSessions, windows),
      hostId: hostId,
      usesMonkeyMux: _badge.muxBackend == RemoteMuxBackend.monkeyMux,
      session: activeSession,
    );
    // Bind chats and preserve the real window numbers before filtering.
    final query = widget.windowQuery;
    final searching = query != null;
    final entries = query != null && query.isNotEmpty
        ? _matchingWindows(allEntries, query).toList()
        : allEntries;
    if (entries.isEmpty) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final hasAgentSessionAccess = _allowsAgentSessions(
      ref.watch(monetizationStateProvider),
    );
    final totalWindowCount = entries.length;
    final monkeyMux = _badge.muxBackend == RemoteMuxBackend.monkeyMux;
    final inboxView =
        !searching &&
        monkeyMux &&
        (widget.windowsOnly || _expanded) &&
        ref.watch(muxInboxViewProvider);
    final folders = acpWindowFolderLabels([
      if (_expanded || widget.windowsOnly)
        for (final entry in entries)
          if (entry.session case final session?)
            (session, entry.window?.agentSessionDisplayTitle),
    ]);
    // Blocked agents and program-reported alerts; warnings stay in the rows.
    List<AttentionReason> alertsIn(Iterable<ConnectionWindowEntry> entries) => [
      for (final entry in entries)
        if (entry.reason case final reason? when reason.tier <= 1) reason,
    ];
    if (widget.windowsOnly) {
      // Inbox partitions the whole workspace. A request beyond the normal
      // preview limit must stay visible even while both groups are folded.
      final folds =
          !searching && !inboxView && totalWindowCount > _foldedWindowCount + 1;
      final shown = folds && !_expanded
          ? entries.take(_foldedWindowCount).toList(growable: false)
          : entries;
      final hidden = totalWindowCount - shown.length;
      return Padding(
        padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildWindowList(
              theme,
              shown,
              folders,
              selectedChat,
              inboxView: inboxView,
            ),
            if (folds)
              _buildFoldToggle(
                theme,
                hidden == 0
                    ? 'Show fewer windows'
                    : '$hidden more ${hidden == 1 ? 'window' : 'windows'}',
                alertsIn(entries.skip(shown.length)),
              ),
          ],
        ),
      );
    }
    final alerts = alertsIn(entries);

    return Padding(
      // The bar's 12 dp leading inset plus this 4 dp gutter lines the
      // window numbers up with the preview inside the connection spine.
      padding: const EdgeInsetsDirectional.fromSTEB(4, 0, 4, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The whole summary can be expanded with touch or a keyboard.
          Semantics(
            expanded: _expanded,
            button: true,
            child: InkWell(
              onTap: () {
                setState(() => _expanded = !_expanded);
                _persistUiState();
              },
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(9, 0, 8, 0),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Row(
                    children: [
                      _buildMuxSummaryIcon(theme),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          '${_badge.sessionName ?? _badge.muxBackend.label} · '
                          '$totalWindowCount ${totalWindowCount == 1 ? 'window' : 'windows'}',
                          style: FluttyTheme.monoStyle.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (_expanded && monkeyMux) const MuxInboxButton(),
                      if (alerts.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        _AttentionCount(alerts),
                      ],
                      const SizedBox(width: 12),
                      Icon(
                        _expanded ? Icons.expand_less : Icons.expand_more,
                        size: 22,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),

          // Expanded window list.
          if (_expanded) ...[
            const SizedBox(height: 4),
            _buildWindowList(
              theme,
              entries,
              folders,
              selectedChat,
              inboxView: inboxView,
            ),

            const SizedBox(height: 4),
            if (hasAgentSessionAccess) ...[
              // Recent AI Sessions subsection.
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  final showSessions = !_showSessions;
                  final shouldForceRefresh =
                      _installedTools != null || _installedToolsFailed;
                  setState(() {
                    _showSessions = showSessions;
                    if (showSessions) {
                      _hasInitializedSessionProviders = true;
                    }
                  });
                  _persistUiState();
                  if (showSessions) {
                    _loadInstalledTools(forceRefresh: shouldForceRefresh);
                  }
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 6,
                    horizontal: 2,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.smart_toy_outlined,
                        size: 12,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'AI Sessions',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const Spacer(),
                      Icon(
                        _showSessions ? Icons.expand_less : Icons.expand_more,
                        size: 14,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
              if (_hasInitializedSessionProviders)
                _Folded(
                  folded: !_showSessions,
                  child: Consumer(
                    builder: (context, ref, _) {
                      final session = ref
                          .read(activeSessionsProvider.notifier)
                          .getSession(widget.connectionId);
                      if (session == null) {
                        return const SizedBox.shrink();
                      }

                      if (_installedTools == null &&
                          !_detectingInstalledTools &&
                          !_installedToolsFailed) {
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted &&
                              _showSessions &&
                              _installedTools == null &&
                              !_detectingInstalledTools &&
                              !_installedToolsFailed) {
                            _loadInstalledTools();
                          }
                        });
                      }
                      final hiddenTools = ref
                          .watch(hiddenAgentToolsProvider(session.hostId))
                          .asData
                          ?.value;
                      if (hiddenTools == null ||
                          (_detectingInstalledTools &&
                              _installedTools == null)) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: 6,
                            horizontal: 6,
                          ),
                          child: Row(
                            children: [
                              const RepaintBoundary(
                                child: SizedBox(
                                  width: 12,
                                  height: 12,
                                  child: CircularProgressIndicator.adaptive(
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Detecting installed CLIs…',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        );
                      }

                      final available = _resolvedSessionTools();
                      final orderedTools = available
                          .where((tool) => !hiddenTools.contains(tool))
                          .toList();
                      if (available.isNotEmpty && orderedTools.isEmpty) {
                        return Text(
                          'All resumable agents are hidden. Unhide them in Agent Management.',
                          style: theme.textTheme.labelSmall,
                        );
                      }
                      if (orderedTools.isEmpty) {
                        if (_installedToolsFailed) {
                          return _buildSessionActionNotice(
                            theme,
                            message: 'Could not detect installed CLIs. Tap to retry.',
                            isError: true,
                          );
                        }
                        return _buildSessionActionNotice(
                          theme,
                          message: 'No installed agents with resumable sessions. Tap to refresh.',
                          isError: false,
                        );
                      }

                      final scopeWorkingDirectory =
                          _resolveRecentSessionScopeWorkingDirectory(session);
                      final allowedToolNames = <String>{
                        for (final tool in orderedTools)
                          ?tool.discoveredSessionToolName,
                      };
                      final providerList = AiSessionProviderList(
                        key: ValueKey<Object>(
                          Object.hashAll(<Object?>[
                            widget.connectionId,
                            _badge.sessionName,
                            scopeWorkingDirectory,
                          ]),
                        ),
                        tools: orderedTools,
                        includeAllAgents: true,
                        loadSessions: (maxSessions) => ref
                            .read(agentSessionDiscoveryServiceProvider)
                            .discoverSessionsStream(
                              session,
                              workingDirectory: scopeWorkingDirectory,
                              maxPerTool: maxSessions,
                              tools: orderedTools,
                            )
                            .map(
                              (result) => mergeLiveMonkeyMuxAgentSessions(
                                result,
                                backend: _badge.muxBackend,
                                windows: _badge.windows ?? const <TmuxWindow>[],
                                allowedToolNames: allowedToolNames,
                                workingDirectory: scopeWorkingDirectory,
                                extraLiveSessions:
                                    _badge.muxBackend ==
                                        RemoteMuxBackend.monkeyMux
                                    ? liveAcpToolSessionsForHost(
                                        ref
                                            .read(acpSessionManagerProvider)
                                            .state,
                                        hostId: session.hostId,
                                      )
                                    : const <ToolSessionInfo>[],
                              ),
                            ),
                        itemBuilder: (context, provider) =>
                            _buildSessionProviderRow(
                              theme,
                              provider,
                              orderedTools,
                            ),
                      );
                      if (_installedToolsFailed) {
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            providerList,
                            _buildSessionActionNotice(
                              theme,
                              message: 'Could not detect other installed CLIs. Tap to retry.',
                              isError: true,
                            ),
                          ],
                        );
                      }
                      return providerList;
                    },
                  ),
                ),
            ] else
              InkWell(
                onTap: () => unawaited(_handleLockedAiSessionsTap()),
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 6,
                    horizontal: 2,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.smart_toy_outlined,
                        size: 12,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'AI Sessions',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(
                        Icons.workspace_premium,
                        size: 12,
                        color: theme.colorScheme.onPrimaryContainer,
                      ),
                      const Spacer(),
                      Text(
                        'Pro',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onPrimaryContainer,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
          // Changing agent activity must not move the window tap targets.
          if (_badge.muxBackend == RemoteMuxBackend.monkeyMux &&
              activeSession != null &&
              _badge.sessionName != null)
            ConnectionAgentOnboarding(
              secondaryAttachments: widget.secondaryAttachments,
              session: activeSession,
              workspace: _badge.sessionName!,
              entries: entries,
            ),
        ],
      ),
    );
  }

  Widget _buildWindowList(
    ThemeData theme,
    List<ConnectionWindowEntry> entries,
    Map<AcpSessionKey, String> folders,
    AcpSessionKey? selectedChat, {
    required bool inboxView,
  }) {
    final inbox = MuxInbox<ConnectionWindowEntry>(enabled: inboxView);
    bool isSelected(ConnectionWindowEntry entry) => entry.session != null
        ? entry.session!.key == selectedChat
        : isMuxWindowSelectedHere(entry.window!, selectedChat);
    Widget row(ConnectionWindowEntry entry) => _buildWindowRow(
      entry,
      folders[entry.session?.key],
      selected: isSelected(entry),
    );
    final visible = [
      for (final entry in entries)
        if (inbox.keep(
          entry,
          window: entry.window,
          session: entry.session,
          bridge: entry.bridge,
          reason: entry.reason,
          selected: isSelected(entry),
        ))
          entry,
    ];
    return WindowTitleViewer(
      connectionId: widget.connectionId,
      child: _attention.holdOrderWhileTouched(
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            children: [
              for (final (i, entry) in visible.indexed) ...[
                if (i > 0 &&
                    visible[i - 1].window?.isPinned == true &&
                    entry.window != null &&
                    !entry.window!.isPinned)
                  buildMuxPartitionDivider(theme),
                row(entry),
              ],
              ...inbox.sections(row),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFoldToggle(
    ThemeData theme,
    String label,
    List<AttentionReason> hiddenAlerts,
  ) => Semantics(
    expanded: _expanded,
    button: true,
    child: InkWell(
      onTap: () {
        setState(() => _expanded = !_expanded);
        _persistUiState();
      },
      borderRadius: BorderRadius.circular(8),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 12, end: 12),
          child: Row(
            children: [
              SizedBox(
                width: 22,
                child: Icon(
                  _expanded ? Icons.expand_less : Icons.expand_more,
                  size: 20,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (hiddenAlerts.isNotEmpty) _AttentionCount(hiddenAlerts),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _buildMuxSummaryIcon(ThemeData theme) {
    final color = theme.colorScheme.onSurfaceVariant;
    if (_badge.muxBackend == RemoteMuxBackend.monkeyMux) {
      return ImageIcon(
        const AssetImage(_monkeyMuxSummaryIconAsset),
        key: const ValueKey('monkeymux-connection-summary-icon'),
        size: 14,
        color: color,
      );
    }
    return Icon(Icons.window_outlined, size: 14, color: color);
  }

  /// Where the listed windows live, or null while that is unknown.
  _WindowOwner? get _windowOwner {
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    final sessionName = _badge.sessionName;
    if (session == null || sessionName == null) return null;
    final backend = _badge.muxBackend;
    return (
      session: session,
      backend: backend,
      sessionName: sessionName,
      serverId: _badge.serverId,
      extraFlags: backend == RemoteMuxBackend.tmux
          ? widget.tmuxExtraFlags
          : null,
      isRemembered: _badge.isRestored,
    );
  }

  /// Whether the list still shows the workspace that [owner] names, or did
  /// when it went away.
  bool _shows(_WindowOwner owner) =>
      (!mounted || widget.connectionId == owner.session.connectionId) &&
      _badge.muxBackend == owner.backend &&
      _badge.sessionName == owner.sessionName;

  /// Whether the server that listed [owner]'s windows still runs their
  /// workspace.
  bool _isSameServer(_WindowOwner owner) {
    if (!mounted) return false;
    final (
      :session,
      :backend,
      :sessionName,
      :serverId,
      extraFlags: _,
      isRemembered: _,
    ) = owner;
    if (serverId == _badge.currentServerId(session, backend, sessionName)) {
      return true;
    }
    // A new server can list the same windows, which is not announced.
    if (!_badge.loadingWindows) unawaited(_badge.queryTmux());
    return false;
  }

  /// Refuses to change a window of [owner] that the host has yet to list
  /// again, or whose workspace was left or recreated. Its ID can mean another
  /// window by now. A row's menu and dialogs can stay open until then.
  bool _rejectsChange(_WindowOwner owner) {
    if (!owner.isRemembered && owner == _windowOwner && _isSameServer(owner)) {
      return false;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          owner.isRemembered
              ? 'These windows are still loading. Try again in a moment.'
              : 'This window list has changed. Try again.',
        ),
      ),
    );
    return true;
  }

  Future<void> _closeWindow(
    TmuxWindow window,
    String title,
    _WindowOwner? owner,
  ) async {
    if (owner == null || _rejectsChange(owner)) return;
    final confirmed = await confirmMuxWindowClose(
      context: context,
      ref: ref,
      title: title,
      isPinned: window.isPinned,
    );
    if (!confirmed || !mounted || _rejectsChange(owner)) return;

    final session = owner.session;
    final mux = _serviceForBackend(owner.backend);
    final closesLastMonkeyMuxWindow =
        owner.backend == RemoteMuxBackend.monkeyMux &&
        (_badge.windows?.length ?? 0) <= 1;
    // A close event can remove the last search hit before the reply.
    final cleanupOwner =
        context.findAncestorStateOfType<_ProjectsViewState>()?.ref ?? ref;
    final releaseSessionEnd = _badge.holdSessionEnd(session.connectionId);
    // Ending the workspace can detach the terminal too, so look before that.
    if (closesLastMonkeyMuxWindow) _badge.keepsPlainShell = session.hasLeftMux;
    final closing = () async {
      if (window.isNativeAcp) {
        await ref
            .read(acpSessionManagerProvider)
            .releaseSessionsForClosingMuxWindow(
              hostId: session.hostId,
              bridgeId: window.nativeAcpBridgeId!,
            );
      }
      try {
        await mux.killWindow(
          session,
          owner.sessionName,
          window.index,
          windowId: window.id,
          extraFlags: owner.extraFlags,
        );
      } on Object catch (error) {
        // The session ended with its last window and closed the control
        // channel before answering: the close worked.
        if (!closesLastMonkeyMuxWindow ||
            !isExpectedMonkeyMuxFinalCloseError(error)) {
          rethrow;
        }
      }
      // What follows reads the list, which can show another workspace by now.
      if (cleanupOwner.context.mounted && _shows(owner)) {
        await offerAgentWorktreeRemoval(
          context: cleanupOwner.context,
          ref: cleanupOwner,
          session: session,
          closedWindowDirectory: window.currentPath,
          remainingWindowDirectories: [
            for (final other in _badge.windows ?? const <TmuxWindow>[])
              if (window.id != null
                  ? other.id != window.id
                  : other.index != window.index) ...[
                other.currentPath,
                ...other.effectiveWorktreePaths,
              ],
          ],
          liveWindowDirectories: closesLastMonkeyMuxWindow
              ? null
              : () async => [
                  for (final other in await mux.listWindows(
                    session,
                    owner.sessionName,
                    extraFlags: owner.extraFlags,
                  )) ...[other.currentPath, ...other.effectiveWorktreePaths],
                ],
        );
      }
      releaseSessionEnd();
      if (closesLastMonkeyMuxWindow && _shows(owner)) {
        await _badge.disconnectEndedMonkeyMuxSession(session);
      }
    }();
    _runTmuxPreviewAction(closing.whenComplete(releaseSessionEnd));

    // A project's shared list waits for the server update, which notifies
    // both the rows and the search that decided whether to show the project.
    if (widget.windowsOnly) return;
    setState(() {
      _badge.windows = _badge.windows
          ?.where(
            (w) =>
                window.id != null ? w.id != window.id : w.index != window.index,
          )
          .toList();
    });
  }

  void _prepareSessionForTerminalOpen(SshSession session) {
    session
      ..hasExplicitTerminalSelection = true
      // The shared terminal replays during selectWindow/createWindow, before
      // its route can finish opening. Start accepting that frame now.
      ..setTerminalParsingPaused(paused: false);
    if (session.activeNativeAcpSessionKey != null) {
      ref
          .read(activeSessionsProvider.notifier)
          .updateSessionNativeAcpFocus(session.connectionId, key: null);
    }
  }

  void _switchAndOpenWindow(TmuxWindow window) {
    // Switch tmux to the target window before opening the terminal.
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    if (session != null) {
      if (window.isNativeAcp) {
        // The window can be listed before this device has attached its chat.
        _openTerminalRoute(
          context,
          buildAgentChatLocation(
            hostId: session.hostId,
            connectionId: session.connectionId,
            tmuxSessionName: _badge.sessionName,
            tmuxWindowIndex: window.index,
            tmuxWindowId: window.id,
            providerId: window.nativeAcpProviderId!,
            bridgeId: window.nativeAcpBridgeId!,
            acpSessionId: window.nativeAcpSessionId ?? '',
          ),
        );
        return;
      }
      _prepareSessionForTerminalOpen(session);
      if (_badge.sessionName != null) {
        final mux = _serviceForBackend(_badge.muxBackend);
        _runTmuxPreviewAction(
          mux.selectWindow(
            session,
            _badge.sessionName!,
            window.index,
            windowId: window.id,
            extraFlags: _badge.muxBackend == RemoteMuxBackend.tmux
                ? widget.tmuxExtraFlags
                : null,
          ),
        );
      }
    }
    widget.onTap();
  }

  void _runTmuxPreviewAction(Future<void> action) {
    unawaited(
      action.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Terminal window action failed. Check the session and try again.',
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _resumeSession(
    ToolSessionInfo info, {
    String? launchProfile,
    Future<AcpSessionError?> Function(ToolSessionInfo session)?
    unarchiveSession,
  }) async {
    if (!_hasAgentSessionAccess) {
      await _handleLockedAiSessionsTap();
      return;
    }
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    if (session == null || _badge.sessionName == null) return;

    if (info.archived && unarchiveSession != null) {
      final error = await unarchiveSession(info);
      if (!mounted) return;
      if (error != null) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(error.message)));
        return;
      }
    }

    final cliLaunchPreferences = await ref
        .read(hostCliLaunchPreferencesServiceProvider)
        .getPreferencesForHost(session.hostId);
    if (!mounted) return;

    final tool = info.tool ?? agentDescriptorForLabel(info.toolName)?.tool;
    String? executable;
    if (tool != null && tool.needsExecutableProbe) {
      try {
        final resolved = await ref
            .read(tmuxServiceProvider)
            .resolveAgentToolExecutable(session, tool);
        if (resolved != tool.commandName) {
          executable = resolved;
        }
      } on Object {
        // Fall back to the canonical command name if resolution fails.
      }
      if (!mounted) return;
    }
    final discovery = ref.read(agentSessionDiscoveryServiceProvider);
    final command = discovery.buildResumeCommand(
      info,
      startInYoloMode: cliLaunchPreferences.startInYoloMode,
      launchProfile: launchProfile,
      windows: session.remoteIsWindows,
      executable: executable,
    );
    final wasParsingPaused = session.terminalParsingPaused;
    if (wasParsingPaused) {
      session.setTerminalParsingPaused(paused: false);
    }
    var handedOffToTerminal = false;
    try {
      await _serviceForBackend(_badge.muxBackend).createWindow(
        session,
        _badge.sessionName!,
        command: command,
        name: info.toolName,
        workingDirectory: info.workingDirectory,
        extraFlags: _badge.muxBackend == RemoteMuxBackend.tmux
            ? widget.tmuxExtraFlags
            : null,
      );
      if (!mounted) return;
      handedOffToTerminal = true;
      _prepareSessionForTerminalOpen(session);
      widget.onTap();
    } finally {
      if (!handedOffToTerminal &&
          wasParsingPaused &&
          session.activeNativeAcpSessionKey != null) {
        session.setTerminalParsingPaused(paused: true);
      }
    }
  }

  Future<void> _showSessionPicker(
    AiSessionProviderEntry provider,
    List<AgentLaunchTool> tools,
  ) async {
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    if (session == null) return;

    final monkeyMux = _badge.muxBackend == RemoteMuxBackend.monkeyMux;
    final scope = _resolveRecentSessionScopeWorkingDirectory(session);
    final picked = await showMuxSessionPicker(
      context: context,
      entry: provider,
      tools: tools,
      session: session,
      discovery: ref.read(agentSessionDiscoveryServiceProvider),
      backend: _badge.muxBackend,
      windows: () => _badge.windows ?? const <TmuxWindow>[],
      workingDirectory: scope,
      liveWorkingDirectory: scope,
      manager: monkeyMux ? ref.read(acpSessionManagerProvider) : null,
      activeKey: monkeyMux ? session.activeNativeAcpSessionKey : null,
      initialMaxSessions: _initialSessionFetchLimit,
    );
    if (!mounted || picked == null) return;
    _runTmuxPreviewAction(
      _resumeSession(
        picked.session,
        launchProfile: picked.config.launchProfileForSession?.call(
          picked.session,
        ),
        unarchiveSession: picked.config.onUnarchiveSession,
      ),
    );
  }

  Widget _buildSessionActionNotice(
    ThemeData theme, {
    required String message,
    required bool isError,
  }) => InkWell(
    onTap: () => _loadInstalledTools(forceRefresh: true),
    borderRadius: BorderRadius.circular(6),
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
          child: Text(
            message,
            style: theme.textTheme.labelSmall?.copyWith(
              color: isError
                  ? theme.colorScheme.error
                  : theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    ),
  );

  Widget _buildSessionProviderRow(
    ThemeData theme,
    AiSessionProviderEntry provider,
    List<AgentLaunchTool> tools,
  ) => InkWell(
    onTap: () => unawaited(_showSessionPicker(provider, tools)),
    borderRadius: BorderRadius.circular(6),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
      child: Row(
        children: [
          AgentToolIcon(
            fallbackIcon: Icons.history,
            tool: provider.resolvedTool,
            toolName: provider.toolName,
            size: 14,
            color: provider.hasFailure
                ? theme.colorScheme.error
                : theme.colorScheme.primary,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              provider.toolName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: provider.hasFailure
                    ? theme.colorScheme.error
                    : theme.colorScheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (provider.isLoading && !provider.hasSessions)
            const RepaintBoundary(
              child: SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator.adaptive(strokeWidth: 2),
              ),
            )
          else ...[
            if (provider.isLoading) ...[
              const RepaintBoundary(
                child: SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                ),
              ),
              const SizedBox(width: 4),
            ],
            Text(
              provider.compactStatusLabel,
              style: theme.textTheme.labelSmall?.copyWith(
                color: provider.hasFailure
                    ? theme.colorScheme.error
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
            ...[
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right,
                size: 14,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ],
        ],
      ),
    ),
  );

  bool _canEditWindowLayout(TmuxWindow window) {
    if (_badge.muxBackend != RemoteMuxBackend.monkeyMux) return false;
    final windowId = window.id?.trim();
    final sessionName = _badge.sessionName;
    if (windowId == null || windowId.isEmpty || sessionName == null) {
      return false;
    }
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    if (session == null) return false;
    final layoutService = resolveMuxWindowLayoutService(
      _serviceForBackend(_badge.muxBackend),
    );
    return layoutService
            ?.windowLayoutSupportListenable(session, sessionName)
            ?.value ??
        false;
  }

  Future<void> _togglePin(TmuxWindow window, _WindowOwner? owner) async {
    if (owner == null || _rejectsChange(owner)) return;
    final windowId = window.id?.trim();
    final layoutService = resolveMuxWindowLayoutService(
      _serviceForBackend(owner.backend),
    );
    if (windowId == null || windowId.isEmpty || layoutService == null) return;
    try {
      await layoutService.pinWindow(
        owner.session,
        owner.sessionName,
        windowId: windowId,
        pinned: !window.isPinned,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not update window order.')),
      );
    }
  }

  Widget _buildWindowRow(
    ConnectionWindowEntry entry,
    String? folder, {
    required bool selected,
  }) {
    final window = entry.window;
    final session = entry.session;
    final key = session?.key;
    final canEdit = window != null && _canEditWindowLayout(window);
    final presentation = window == null
        ? MuxWindowPresentation.session(
            session!,
            index: entry.index,
            isActive: selected,
            folder: folder,
          )
        : MuxWindowPresentation.window(
            window,
            session: session,
            folder: folder,
            isActive: selected,
            fallbackTitle: entry.bridge?.sessionTitle,
            showProgress: _badge.muxBackend == RemoteMuxBackend.monkeyMux,
          );

    final activeSession = ref
        .read(activeSessionsProvider.notifier)
        .getSession(widget.connectionId);
    final muxSessionName = _badge.sessionName;
    final windowId = window?.id?.trim();
    final owner = _windowOwner;
    // The sheet can outlast remembered windows, so it opens without changes.
    final muxService =
        _badge.muxBackend == RemoteMuxBackend.monkeyMux &&
            !_badge.isRestored &&
            activeSession != null &&
            muxSessionName != null &&
            windowId != null &&
            windowId.isNotEmpty
        ? ref.read(monkeyMuxServiceProvider)
        : null;

    return MuxWindowRow(
      key: ValueKey(entry.identity),
      inBar: true,
      presentation: presentation,
      connectionStatus:
          muxTaskBadge(
            context,
            window,
            session,
            reason: entry.reason,
            bridge: entry.bridge,
          ) ??
          ConnectionWindowStatusChip(entry: entry),
      canEditLayout: canEdit,
      onTogglePin: canEdit ? () => unawaited(_togglePin(window, owner)) : null,
      onOpenLinkedArtifacts: presentation.linkedArtifacts.isNotEmpty
          ? () => unawaited(
              showLinkedArtifactsSheet(
                context: context,
                artifacts: presentation.linkedArtifacts,
                onOpenFile: (activeSession?.hostId ?? key?.hostId) == null
                    ? null
                    : (artifact) async {
                        final path = artifact.path?.trim();
                        final targetHostId =
                            activeSession?.hostId ?? key?.hostId;
                        if (path == null ||
                            path.isEmpty ||
                            targetHostId == null ||
                            !context.mounted) {
                          return;
                        }
                        final cwd = window?.currentPath ?? session?.cwd;
                        final router = GoRouter.of(context);
                        final messenger = ScaffoldMessenger.of(context);
                        final location = Uri(
                          path: '/sftp/$targetHostId',
                          queryParameters: {
                            'path': path,
                            'cwd': ?cwd,
                            if (activeSession != null)
                              'connectionId': '${activeSession.connectionId}',
                            'literal': '1',
                          },
                        ).toString();
                        final error = await router.push<String>(location);
                        if (error != null && mounted) {
                          messenger.showSnackBar(
                            SnackBar(content: Text(error)),
                          );
                        }
                      },
                onRemove:
                    muxService != null &&
                        owner != null &&
                        activeSession != null &&
                        muxSessionName != null &&
                        windowId != null
                    ? (artifact) async =>
                          _isSameServer(owner) &&
                          await muxService.removeWindowArtifact(
                            activeSession,
                            muxSessionName,
                            windowId: windowId,
                            artifact: artifact,
                            agentSessionId:
                                artifact.sessionId ??
                                window?.nativeAcpSessionId?.trim(),
                          )
                    : null,
                onRestore:
                    muxService != null &&
                        owner != null &&
                        activeSession != null &&
                        muxSessionName != null &&
                        windowId != null
                    ? (artifact) async =>
                          _isSameServer(owner) &&
                          await muxService.reportWindowArtifact(
                            activeSession,
                            muxSessionName,
                            windowId: windowId,
                            artifact: artifact,
                            agentSessionId:
                                artifact.sessionId ??
                                window?.nativeAcpSessionId?.trim(),
                          )
                    : null,
              ),
            )
          : null,
      onTap: key == null
          ? () => _switchAndOpenWindow(window!)
          : () => _openTerminalRoute(
              context,
              buildAgentChatLocation(
                hostId: key.hostId,
                providerId: key.providerId,
                bridgeId: key.bridgeId,
                acpSessionId: key.acpSessionId,
                connectionId: window != null ? widget.connectionId : null,
                tmuxSessionName: window != null ? _badge.sessionName : null,
                tmuxWindowIndex: window?.index,
                tmuxWindowId: window?.id,
              ),
            ),
      // Closing a bound session goes through the remote window's normal
      // confirmation and cleanup. Only an unbound session stops directly.
      onClose: window != null
          ? () =>
                unawaited(_closeWindow(window, presentation.actionTitle, owner))
          : () => unawaited(
              _closeUnboundSession(session!, presentation.actionTitle),
            ),
    );
  }

  Future<void> _closeUnboundSession(
    AcpSessionState session,
    String title,
  ) async {
    final confirmed = await confirmMuxWindowClose(
      context: context,
      ref: ref,
      title: title,
    );
    if (!confirmed || !mounted) return;
    try {
      await ref.read(acpSessionManagerProvider).stopSession(session.key);
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not stop the native session. Try again.'),
        ),
      );
    }
  }
}

/// How many windows of a collapsed list need the user, in the pill style and
/// with the icon of the most urgent of them.
class _AttentionCount extends StatelessWidget {
  const _AttentionCount(this.alerts);

  final List<AttentionReason> alerts;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final urgent = alerts.reduce((a, b) => a.index <= b.index ? a : b);
    final (foreground, background) = attentionToneColors(
      theme.colorScheme,
      urgent.tone,
    );
    final count = alerts.length;
    return Semantics(
      label: count == 1
          ? '1 window needs attention'
          : '$count windows need attention',
      excludeSemantics: true,
      child: DecoratedBox(
        key: const ValueKey('connection-attention-count'),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                urgent.icon,
                size: statusPillIconSize(context),
                color: foreground,
              ),
              const SizedBox(width: 2),
              Text(
                '$count',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: foreground,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HomeTab {
  const _HomeTab(this.icon, this.selectedIcon, this.label);

  final IconData icon;
  final IconData selectedIcon;
  final String label;
}

class _HomeListRow extends StatelessWidget {
  const _HomeListRow({
    required this.onTap,
    required this.child,
    this.onLongPress,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
  });

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final GestureTapDownCallback? onSecondaryTapDown;
  final GestureTapUpCallback? onSecondaryTapUp;
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.transparent,
    child: InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      onSecondaryTapDown: onSecondaryTapDown,
      onSecondaryTapUp: onSecondaryTapUp,
      child: Container(
        padding: const EdgeInsetsDirectional.fromSTEB(18, 10, 8, 10),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
        ),
        child: child,
      ),
    ),
  );
}
