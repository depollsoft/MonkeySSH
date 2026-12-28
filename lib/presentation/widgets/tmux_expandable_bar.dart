part of '../screens/terminal_screen.dart';

/// Server-forwarded background notification chosen for display.
typedef MuxForwardedShow = ({
  TmuxWindow window,
  MuxWindowNotification notification,
});

/// Returns background server-forwarded notifications newer than the last
/// one recorded per window in [lastSeenByWindowKey], oldest first.
///
/// Active windows are skipped (their content is visible), but their
/// sequences still advance [lastSeenByWindowKey] so each server sequence is
/// considered once. First sight of a pending notification reports it, like
/// bell alerts: a pending entry means its window has not been viewed since
/// the escape arrived. Callers prune keys for closed windows separately.
@visibleForTesting
List<MuxForwardedShow> collectUnseenMuxForwardedNotifications(
  List<TmuxWindow> windows,
  Map<String, MuxWindowNotification> lastSeenByWindowKey, {
  required String Function(TmuxWindow window) windowKeyFor,
}) {
  final shows = <MuxForwardedShow>[];
  for (final window in windows) {
    final key = windowKeyFor(window);
    final seen = lastSeenByWindowKey[key]?.seq ?? 0;
    final fresh =
        window.pendingNotifications.where((n) => n.seq > seen).toList()
          ..sort((a, b) => a.seq.compareTo(b.seq));
    if (fresh.isEmpty) continue;
    lastSeenByWindowKey[key] = fresh.last;
    if (window.isActive) continue;
    for (final notification in fresh) {
      shows.add((window: window, notification: notification));
    }
  }
  return shows;
}

/// Builds the compact native-agent identity used by collapsed mux handles.
///
/// The provider mark identifies the agent and the chat badge distinguishes a
/// native ACP pane from a terminal window running the same tool. Window numbers
/// remain in the expanded window list, matching terminal-bar behavior.
@visibleForTesting
Widget buildNativeAcpHandleIcon({
  required ThemeData theme,
  required AgentLaunchTool? tool,
}) {
  final scheme = theme.colorScheme;
  final color = legibleColor(
    scheme.primary,
    background: scheme.surfaceContainerHighest,
  );
  return SizedBox.square(
    dimension: AcpCardMetrics.leadingExtent,
    child: Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.center,
      children: [
        AgentToolIcon(
          key: const ValueKey('native-acp-handle-icon'),
          tool: tool,
          size: AcpCardMetrics.leadingExtent,
          color: color,
        ),
        Positioned(
          right: -3,
          bottom: -2,
          child: AcpNativeBadge(
            key: const ValueKey('native-acp-handle-indicator'),
            color: legibleColor(color, background: scheme.surfaceContainerHigh),
            size: 10,
          ),
        ),
      ],
    ),
  );
}

/// Resolves how much space the collapsed MonkeyMux handle bar grants to an
/// active ongoing-activity chip and a linked-artifact pill without starving
/// the window title or clipping PR references.
@visibleForTesting
({
  bool showActivity,
  double activityMaxWidth,
  bool showArtifact,
  bool compactArtifact,
})
resolveTmuxHandleTrailingLayout({
  required double rowWidth,
  required double leadingWidth,
  required double leadingGap,
  required double chevronExtent,
  required bool hasActivity,
  required bool activityNeedsInput,
  required bool hasArtifact,
  required double fullArtifactWidth,
  required double compactArtifactWidth,
  double gap = FluttyTheme.spacingSm,
}) {
  final defaultActivityMax = (rowWidth * 0.48).clamp(88.0, 190.0);
  if (!hasArtifact) {
    return (
      showActivity: hasActivity,
      activityMaxWidth: defaultActivityMax,
      showArtifact: false,
      compactArtifact: false,
    );
  }
  final minTitleWidth = hasActivity ? 60.0 : 88.0;
  final trailingBudget = max<double>(
    0,
    rowWidth - leadingWidth - leadingGap - chevronExtent - minTitleWidth,
  );
  if (!hasActivity) {
    if (fullArtifactWidth + gap <= trailingBudget) {
      return (
        showActivity: false,
        activityMaxWidth: 0,
        showArtifact: true,
        compactArtifact: false,
      );
    }
    if (compactArtifactWidth + gap <= trailingBudget) {
      return (
        showActivity: false,
        activityMaxWidth: 0,
        showArtifact: true,
        compactArtifact: true,
      );
    }
    return (
      showActivity: false,
      activityMaxWidth: 0,
      showArtifact: false,
      compactArtifact: false,
    );
  }
  const interChipGap = 4.0;
  final activityMin = activityNeedsInput ? 114.0 : 96.0;
  if (fullArtifactWidth + interChipGap + activityMin + gap <= trailingBudget) {
    final activityMax =
        (trailingBudget - fullArtifactWidth - interChipGap - gap).clamp(
          activityMin,
          190.0,
        );
    return (
      showActivity: true,
      activityMaxWidth: activityMax,
      showArtifact: true,
      compactArtifact: false,
    );
  }
  if (compactArtifactWidth + interChipGap + activityMin + gap <=
      trailingBudget) {
    final activityMax =
        (trailingBudget - compactArtifactWidth - interChipGap - gap).clamp(
          activityMin,
          190.0,
        );
    return (
      showActivity: true,
      activityMaxWidth: activityMax,
      showArtifact: true,
      compactArtifact: true,
    );
  }
  return (
    showActivity: true,
    activityMaxWidth: defaultActivityMax,
    showArtifact: false,
    compactArtifact: false,
  );
}

/// Builds the persistent bar in isolation for widget tests.
@visibleForTesting
Widget buildTmuxExpandableBarTestHost({
  required WidgetRef ref,
  required SshSession session,
  required RemoteMultiplexerService remoteMultiplexerService,
  Key? barKey,
  String tmuxSessionName = 'main',
  double availableHeight = 400,
  TmuxBarPlacement placement = TmuxBarPlacement.bottomOverlay,
  bool pinnedOpen = false,
  AcpSessionKey? activeNativeAcpSessionKey,
  OpeningNativeChat? openingNativeChat,
  AcpChatActionsController? nativeChatActions,
  RemoteMuxBackend activeMuxBackend = RemoteMuxBackend.tmux,
  bool initiallyExpanded = true,
  Future<void> Function(TmuxNavigatorAction)? onAction,
  ValueChanged<bool>? onExpandedChanged,
  ValueChanged<bool>? onArrangingChanged,
  ValueChanged<double>? onSidebarDragOffsetChanged,
  void Function(
    SshSession session,
    String sessionName, {
    required bool activeWindowChanged,
  })?
  onWindowStateChanged,
}) => _TmuxExpandableBar(
  key: barKey,
  session: session,
  tmuxSessionName: tmuxSessionName,
  availableHeight: availableHeight,
  placement: placement,
  pinnedOpen: pinnedOpen,
  recoveryGeneration: 0,
  isProUser: false,
  startClisInYoloMode: false,
  initiallyExpanded: initiallyExpanded,
  ref: ref,
  remoteMultiplexerService: remoteMultiplexerService,
  activeMuxBackend: activeMuxBackend,
  activeNativeAcpSessionKey: activeNativeAcpSessionKey,
  openingNativeChat: openingNativeChat,
  nativeChatActions: nativeChatActions,
  onAction: onAction ?? (_) async {},
  onExpandedChanged: (expanded, {required userInitiated}) {
    onExpandedChanged?.call(expanded);
  },
  onArrangingChanged: onArrangingChanged,
  onSidebarDragOffsetChanged: onSidebarDragOffsetChanged ?? (_) {},
  onWindowStateChanged: onWindowStateChanged,
);

/// Invokes [closeActiveWindowFromKeyboard] on a bar built with
/// [buildTmuxExpandableBarTestHost].
@visibleForTesting
Future<void> closeTmuxExpandableBarActiveWindowForTesting(GlobalKey barKey) =>
    (barKey.currentState! as _TmuxExpandableBarState)
        .closeActiveWindowFromKeyboard();

/// Invokes [exitArrangeIfArranging] on a bar built with
/// [buildTmuxExpandableBarTestHost].
@visibleForTesting
bool exitTmuxExpandableBarArrangeForTesting(GlobalKey barKey) =>
    (barKey.currentState! as _TmuxExpandableBarState).exitArrangeIfArranging();

/// Expandable tmux bar shown as a bottom overlay or a wide-layout side rail.
///
/// Bottom overlay collapsed: a slim handle bar sitting over bottom padding in
/// the terminal. Bottom overlay expanded: slides up over the terminal content.
/// Sidebar collapsed: a vertical window switcher rail. Sidebar expanded: a
/// master/detail panel docked beside the terminal.
class _TmuxExpandableBar extends StatefulWidget {
  const _TmuxExpandableBar({
    required this.session,
    required this.tmuxSessionName,
    required this.availableHeight,
    required this.placement,
    required this.recoveryGeneration,
    required this.isProUser,
    required this.startClisInYoloMode,
    required this.initiallyExpanded,
    required this.ref,
    required this.remoteMultiplexerService,
    required this.activeMuxBackend,
    required this.onAction,
    required this.onExpandedChanged,
    required this.onSidebarDragOffsetChanged,
    this.onOverlayOpening,
    this.onArrangingChanged,
    this.pinnedOpen = false,
    this.pinnedHeader,
    this.onPinnedEscape,
    this.onSidebarSelectionComplete,
    this.tmuxExtraFlags,
    this.hostLabel,
    this.scopeWorkingDirectory,
    this.activeNativeAcpSessionKey,
    this.openingNativeChat,
    this.nativeChatActions,
    this.onWindowsChanged,
    this.onWindowStateChanged,
    this.onActiveWindowTerminalModeChanged,
    this.onWindowLoadStalled,
    this.onSessionEnded,
    super.key,
  });

  /// The active SSH session.
  final SshSession session;

  /// The tmux session name.
  final String tmuxSessionName;

  /// User-facing label of the host, shown in notification subtitles so the
  /// user can tell which host a tap opens.
  final String? hostLabel;

  /// Optional extra flags for tmux commands (e.g. custom socket path).
  final String? tmuxExtraFlags;

  /// The available terminal height the bar can expand into.
  final double availableHeight;

  /// Where the bar is rendered in the terminal layout.
  final TmuxBarPlacement placement;

  /// Forces state recovery when tmux window loading stalls.
  final int recoveryGeneration;

  /// Whether the user has Pro access.
  final bool isProUser;

  /// Whether supported coding CLIs should launch in YOLO mode for this host.
  final bool startClisInYoloMode;

  /// Whether the tmux window list should start expanded.
  final bool initiallyExpanded;

  /// Keeps the sidebar window list open on a page of its own, as when a fold
  /// splits the screen. The handle and drags no longer collapse it.
  ///
  /// The expanded state underneath is preserved across selections, so the bar
  /// returns to it once the page goes away.
  final bool pinnedOpen;

  /// Shown above the handle of a navigator that is [pinnedOpen], such as the
  /// connection's identity when the screen has no title bar.
  final Widget? pinnedHeader;

  /// Called when Esc leaves the window list of a navigator that is
  /// [pinnedOpen] and so cannot collapse; the screen takes keyboard focus
  /// back for its input.
  final VoidCallback? onPinnedEscape;

  /// Called after an already-active window is re-selected in sidebar mode so
  /// keyboard focus inside the sidebar can return to the terminal or chat.
  final VoidCallback? onSidebarSelectionComplete;

  /// Riverpod ref.
  final WidgetRef ref;

  /// Backend used to load and watch remote windows.
  final RemoteMultiplexerService remoteMultiplexerService;

  /// Active multiplexer backend for backend-specific lifecycle behavior.
  final RemoteMuxBackend activeMuxBackend;

  /// Callback for navigator actions.
  final Future<void> Function(TmuxNavigatorAction) onAction;

  /// Called as the bottom panel starts covering the terminal, including
  /// during a drag before [onExpandedChanged] fires.
  final VoidCallback? onOverlayOpening;

  /// Called when the expanded/collapsed state changes.
  ///
  /// [userInitiated] is true only for direct user expand/collapse gestures or
  /// keyboard toggles, not automatic layout transitions, session resets, or
  /// error recovery.
  final void Function(bool expanded, {required bool userInitiated})
  onExpandedChanged;

  /// Called when inline Arrange mode enters or exits.
  final ValueChanged<bool>? onArrangingChanged;

  /// Called as the sidebar is dragged horizontally so the parent can resize.
  final ValueChanged<double> onSidebarDragOffsetChanged;

  /// Called whenever the full remote window snapshot changes.
  final ValueChanged<List<TmuxWindow>>? onWindowsChanged;

  final void Function(
    SshSession session,
    String sessionName, {
    required bool activeWindowChanged,
  })?
  onWindowStateChanged;

  /// Called when the active window's terminal-mode metadata changes without the
  /// active window itself changing — for example when the foreground app enters
  /// or leaves mouse or bracketed-paste mode. Lets the parent inherit the active
  /// mux window's local terminal modes without waiting for a window switch.
  final VoidCallback? onActiveWindowTerminalModeChanged;

  final Future<void> Function(SshSession session, String sessionName)?
  onWindowLoadStalled;

  final Future<void> Function(SshSession session, String sessionName)?
  onSessionEnded;

  /// Best-known project working directory for AI session scoping.
  final String? scopeWorkingDirectory;

  /// Native ACP session currently replacing the terminal viewport.
  final AcpSessionKey? activeNativeAcpSessionKey;

  /// Native chat still opening, whose starting view covers the viewport.
  final OpeningNativeChat? openingNativeChat;

  /// Controller carrying the active native chat's ongoing-activity chip.
  final AcpChatActionsController? nativeChatActions;

  /// Height of the collapsed handle bar. The terminal adds this as
  /// bottom padding so the handle sits over empty space.
  static const handleHeight = tmuxHandleMinTouchExtent;

  @override
  State<_TmuxExpandableBar> createState() => _TmuxExpandableBarState();
}

class _TmuxExpandableBarState extends State<_TmuxExpandableBar>
    with SingleTickerProviderStateMixin {
  static const _monkeyMuxHandleIconAsset =
      'assets/icons/monkeyssh_icon_monochrome.png';
  static const _denseTileVisualDensity = VisualDensity(vertical: -2);
  static const _denseTilePadding = EdgeInsets.symmetric(horizontal: 12);
  static const _pendingSelectionTimeout = Duration(seconds: 2);
  static const _sidebarDragStartThreshold = 8.0;

  List<TmuxWindow>? _windows;
  AgentLaunchTool? _preferredLaunchTool;
  final _alertTracker = TmuxAlertTracker();
  HostNotificationPrefs _hostPrefs = const HostNotificationPrefs();
  ProviderSubscription<AsyncValue<HostNotificationPrefs>>?
  _hostPrefsSubscription;
  // Kitty identifiers are chosen by each program, so multipart assembly is
  // kept per window.
  final _forwardedNotificationParsersByWindowKey =
      <String, TerminalNotificationParser>{};
  final _lastSeenForwardedNotificationsByWindowKey =
      <String, MuxWindowNotification>{};

  /// Native notification shown per window and the Kitty identifier it shows.
  final _forwardedNotificationsByWindowKey =
      <String, ({int id, String? identifier, bool request})>{};
  final Set<String> _closingWindowKeys = <String>{};
  late bool _expanded;
  bool _isLoading = true;
  double _dragOffset = 0;
  int? _sidebarDragPointer;
  Offset? _sidebarDragStartGlobalPosition;
  Offset? _sidebarDragLastGlobalPosition;
  bool _isSidebarDragActive = false;
  StreamSubscription<TmuxWindowChangeEvent>? _windowChangeSubscription;
  StreamSubscription<AcpSessionManagerState>? _acpSessionSubscription;
  List<AcpSessionState> _nativeAcpSessions = const <AcpSessionState>[];
  Map<(String, String), String> _recentNativeWindowTitles =
      const <(String, String), String>{};
  late AnimationController _bounceController;
  late Animation<double> _bounceAnimation;
  int _windowEventGeneration = 0;
  String? _pendingSelectedWindowKey;
  Timer? _pendingSelectionTimer;
  bool _windowReloadRecoveryRequested = false;
  bool _sessionEndedNotified = false;
  late LocalNotificationService _localNotifications;

  final _keyboardListKey = GlobalKey<KeyboardListNavigationState>();
  final _reorderCoordinator = MuxPartitionReorderCoordinator();
  ValueListenable<bool>? _layoutSupportListenable;
  bool _supportsWindowLayout = false;
  bool _arranging = false;
  String? _layoutError;
  Timer? _layoutErrorTimer;
  double _lastBottomOverlayMaxContentHeight = 0;
  bool _showingNewWindowPicker = false;

  /// Whether a keyboard window switch is on its way to the server, and the
  /// newest server window the keyboard asked for since. Held next or
  /// previous window repeats then send only the window they end on.
  bool _keyboardSwitchInFlight = false;
  TmuxWindow? _queuedKeyboardWindow;

  /// Whether the list being refetched was asked for without a known change, so
  /// the terminal hears of one only if the list shows it.
  bool _routineCheckPending = false;

  late final _windowLoader = TmuxWindowLoader(
    fetch: () => _mux.listWindows(
      widget.session,
      widget.tmuxSessionName,
      extraFlags: widget.tmuxExtraFlags,
    ),
    currentWindows: () => _windows,
    connectionId: () => widget.session.connectionId,
    acceptEmpty: () => _emptyWindowListEndsSession,
    onChanged: _applyWindowReload,
  );

  RemoteMultiplexerService get _mux => widget.remoteMultiplexerService;

  RemoteMultiplexerWindowLayoutService? get _layoutService =>
      widget.activeMuxBackend == RemoteMuxBackend.monkeyMux
      ? resolveMuxWindowLayoutService(_mux)
      : null;

  bool get _canEditLayout => _supportsWindowLayout && _layoutService != null;

  bool get _isSidebar => widget.placement == TmuxBarPlacement.sidebar;

  /// Whether this bar is currently rendered as a docked sidebar rather than a
  /// bottom overlay.
  bool get isSidebar => _isSidebar;

  List<TmuxWindow>? get currentWindowsSnapshot => _windows;

  bool get hasPendingWindowSelection => _pendingSelectedWindowKey != null;

  bool get _emptyWindowListEndsSession =>
      widget.activeMuxBackend == RemoteMuxBackend.monkeyMux;

  bool get _showsExpandedSidebarContent =>
      widget.pinnedOpen || _expanded || _dragOffset > 0;

  List<TmuxWindow>? get _displayedWindows {
    final visibleWindows = _windows
        ?.where((window) => !_closingWindowKeys.contains(window.stableKey))
        .toList(growable: false);
    return resolveTmuxBarDisplayedWindows(
      visibleWindows,
      pendingSelectedWindowKey: _pendingSelectedWindowKey,
    );
  }

  @override
  void initState() {
    super.initState();
    _localNotifications = widget.ref.read(localNotificationServiceProvider);
    _expanded = widget.initiallyExpanded;
    _bindLayoutSupportListenable();
    _bounceController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );
    // A single subtle attention nudge (ease-out up, ease-in settle) — not a
    // springy bounce, per the design system's "no bounce/elastic" rule.
    _bounceAnimation = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(
          begin: 0,
          end: -6,
        ).chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 1,
      ),
      TweenSequenceItem(
        tween: Tween<double>(
          begin: -6,
          end: 0,
        ).chain(CurveTween(curve: Curves.easeInCubic)),
        weight: 1.4,
      ),
    ]).animate(_bounceController);
    unawaited(_loadPreferredLaunchTool());
    unawaited(
      widget.ref
          .read(tmuxServiceProvider)
          .prefetchInstalledAgentTools(widget.session),
    );
    _windowLoader.load();
    _subscribeToWindowChanges();
    _subscribeToNativeAcpSessions();
    _watchHostNotificationPrefs();
    pushLocalAlertListeners.add(widget.session.connectionId);
  }

  /// Keeps [_hostPrefs] current so an alert is decided synchronously, in
  /// order with the close requests that may follow it in the same snapshot.
  void _watchHostNotificationPrefs() {
    _hostPrefsSubscription?.close();
    // The app keeps the hosts list loaded, which settles the preferences
    // before the first window snapshot can arrive over SSH. Otherwise the
    // stream below delivers them within milliseconds of opening, still long
    // before a snapshot; until then everything is allowed, as before
    // per-host preferences existed.
    _hostPrefs = const HostNotificationPrefs();
    if (widget.ref.read(allHostsProvider.exists)) {
      final hostId = widget.session.hostId;
      for (final host
          in widget.ref.read(allHostsProvider).value ?? const <Host>[]) {
        if (host.id == hostId) {
          _hostPrefs = HostNotificationPrefs.fromHost(host);
        }
      }
    }
    _hostPrefsSubscription = widget.ref.listenManual(
      hostNotificationPrefsProvider(widget.session.hostId),
      (_, next) {
        if (next.value case final prefs?) _hostPrefs = prefs;
      },
      fireImmediately: true,
    );
  }

  @override
  void didUpdateWidget(covariant _TmuxExpandableBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.placement != widget.placement) {
      // A horizontal drag distance must not become a bottom panel height,
      // or vice versa.
      _resetSidebarPointerDrag();
      _dragOffset = 0;
      if (_isSidebar) {
        final targetExpanded = widget.initiallyExpanded;
        if (_expanded != targetExpanded) {
          final wasArranging = _arranging;
          if (!targetExpanded) {
            _arranging = false;
            _reorderCoordinator.reset();
          }
          _expanded = targetExpanded;
          if (targetExpanded) {
            _windowLoader.load();
          }
          if (!targetExpanded && wasArranging) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              widget.onArrangingChanged?.call(false);
            });
          }
        }
      } else {
        // Keep the settled expansion state when narrowing an open sidebar so
        // the bottom overlay still covers and hides composer selection chrome.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _isSidebar) return;
          widget.onSidebarDragOffsetChanged(0);
          if (_expanded) {
            widget.onOverlayOpening?.call();
          }
          widget.onExpandedChanged(_expanded, userInitiated: false);
        });
      }
    }
    if (oldWidget.session.connectionId != widget.session.connectionId) {
      pushLocalAlertListeners
        ..remove(oldWidget.session.connectionId)
        ..add(widget.session.connectionId);
    }
    if (oldWidget.session.hostId != widget.session.hostId) {
      _watchHostNotificationPrefs();
      unawaited(_loadRecentNativeWindowTitles());
    }
    final opening = widget.openingNativeChat;
    if (oldWidget.activeNativeAcpSessionKey !=
            widget.activeNativeAcpSessionKey ||
        (opening != null && opening != oldWidget.openingNativeChat)) {
      _dropPendingSelectionReplacedByNativeSession();
    }
    final sessionChanged =
        oldWidget.session.connectionId != widget.session.connectionId ||
        oldWidget.tmuxSessionName != widget.tmuxSessionName ||
        oldWidget.tmuxExtraFlags != widget.tmuxExtraFlags;
    final backendChanged =
        oldWidget.activeMuxBackend != widget.activeMuxBackend ||
        oldWidget.remoteMultiplexerService != widget.remoteMultiplexerService;
    final recoveryChanged =
        oldWidget.recoveryGeneration != widget.recoveryGeneration;
    if (!sessionChanged && !backendChanged && !recoveryChanged) {
      return;
    }
    final wasExpanded = _expanded;
    _clearPendingSelectedWindow(notify: false);
    _closingWindowKeys.clear();
    _resetWindowReloadRecovery();
    if (sessionChanged || backendChanged) {
      _bindLayoutSupportListenable();
    }
    if (!shouldPreserveTmuxBarSnapshotOnUpdate(
      sessionChanged: sessionChanged,
      backendChanged: backendChanged,
      recoveryChanged: recoveryChanged,
    )) {
      _clearSeenAlertNotifications();
      _reorderCoordinator.reset();
      final wasArranging = _arranging;
      final nextExpanded = _isSidebar && widget.initiallyExpanded;
      setState(() {
        _windows = null;
        _isLoading = true;
        _expanded = nextExpanded;
        _arranging = false;
        _dragOffset = 0;
      });
      if (wasExpanded != nextExpanded || wasArranging) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (wasExpanded != nextExpanded) {
            widget.onExpandedChanged(nextExpanded, userInitiated: false);
          }
          if (wasArranging) {
            widget.onArrangingChanged?.call(false);
          }
        });
      }
      unawaited(
        widget.ref
            .read(tmuxServiceProvider)
            .prefetchInstalledAgentTools(widget.session),
      );
    } else if (!(_windows?.isNotEmpty ?? false)) {
      setState(() => _isLoading = true);
    }
    if (sessionChanged || backendChanged) {
      _sessionEndedNotified = false;
      unawaited(_windowChangeSubscription?.cancel());
      _subscribeToWindowChanges();
      _subscribeToNativeAcpSessions();
    }
    unawaited(_loadPreferredLaunchTool());
    _windowLoader.load();
  }

  bool get _canArrangeWindows =>
      _canEditLayout && (_displayedWindows?.length ?? 0) >= 2;

  /// Whether the bar is currently in inline Arrange mode.
  bool get isArranging => _arranging;

  void _bindLayoutSupportListenable() {
    _layoutSupportListenable?.removeListener(_handleLayoutSupportChanged);
    final next = _layoutService?.windowLayoutSupportListenable(
      widget.session,
      widget.tmuxSessionName,
    );
    _layoutSupportListenable = next;
    _supportsWindowLayout = next?.value ?? false;
    next?.addListener(_handleLayoutSupportChanged);
    if (!_supportsWindowLayout && _arranging) {
      _arranging = false;
      _reorderCoordinator.reset();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.onArrangingChanged?.call(false);
        }
      });
    }
  }

  void _handleLayoutSupportChanged() {
    if (!mounted) return;
    final nextSupported = _layoutSupportListenable?.value ?? false;
    if (nextSupported == _supportsWindowLayout) return;
    final exitingArrange = !nextSupported && _arranging;
    setState(() {
      _supportsWindowLayout = nextSupported;
      if (!nextSupported) {
        _arranging = false;
        _reorderCoordinator.reset();
      }
    });
    if (exitingArrange) {
      widget.onArrangingChanged?.call(false);
    }
  }

  void _exitArrangeMode() {
    if (!_arranging) return;
    setState(() {
      _arranging = false;
      _reorderCoordinator.reset();
    });
    widget.onArrangingChanged?.call(false);
  }

  /// Exits inline Arrange mode while keeping the bar expanded, returning
  /// whether Arrange mode was active.
  bool exitArrangeIfArranging() {
    if (!_arranging) return false;
    _exitArrangeMode();
    return true;
  }

  void _toggleArrangeMode() {
    final entering = !_arranging;
    if (entering && !_canArrangeWindows) return;
    if (entering && _isSidebar) {
      _resetSidebarPointerDrag();
      if (_dragOffset != 0) {
        widget.onSidebarDragOffsetChanged(0);
      }
    }
    setState(() {
      _arranging = entering;
      if (entering && _isSidebar) {
        _dragOffset = 0;
      }
      if (!entering) {
        _reorderCoordinator.reset();
      }
    });
    widget.onArrangingChanged?.call(entering);
  }

  Future<void> _handleBottomBarArrangeTap() async {
    if (_arranging) {
      _exitArrangeMode();
      return;
    }
    if (!_canArrangeWindows) return;
    // When the bottom overlay has too little height to drag comfortably (for
    // example on a short landscape phone with the keyboard visible), open the
    // dedicated navigator sheet directly in Arrange mode.
    if (!_isSidebar &&
        _lastBottomOverlayMaxContentHeight > 0 &&
        _lastBottomOverlayMaxContentHeight < 180) {
      collapseIfExpanded();
      final pref = await _loadAgentWindowModePreference();
      if (!mounted) return;
      final action = await showTmuxNavigator(
        context: context,
        session: widget.session,
        tmuxSessionName: widget.tmuxSessionName,
        remoteMuxBackend: widget.activeMuxBackend,
        remoteMultiplexerService: widget.remoteMultiplexerService,
        tmuxExtraFlags: widget.tmuxExtraFlags,
        isProUser: widget.isProUser,
        startClisInYoloMode: widget.startClisInYoloMode,
        agentWindowModePreference: pref,
        scopeWorkingDirectory: _resolveRecentSessionScopeWorkingDirectory(),
        activeNativeAcpSessionKey: widget.activeNativeAcpSessionKey,
        openingNativeChat: widget.openingNativeChat,
        initialWindows: _windows?.toList(growable: false),
        initialArranging: true,
      );
      if (!mounted || action == null) return;
      await widget.onAction(action);
      return;
    }
    _toggleArrangeMode();
  }

  void _showLayoutError(String message) {
    _layoutErrorTimer?.cancel();
    if (!mounted) return;
    setState(() => _layoutError = message);
    _layoutErrorTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      setState(() => _layoutError = null);
    });
  }

  void _restoreRowFocusAfterLayout(String stableKey) {
    if (!(_keyboardListKey.currentState?.hasFocusedRow ?? false)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _keyboardListKey.currentState?.focusRowWhere(
        (node) => isMuxWindowRowFocusNode(node, stableKey),
      );
    });
  }

  Future<void> _togglePinWindow(TmuxWindow window) async {
    final layoutService = _layoutService;
    final windowId = window.id?.trim();
    if (layoutService == null ||
        !_supportsWindowLayout ||
        windowId == null ||
        windowId.isEmpty) {
      return;
    }
    unawaited(HapticFeedback.selectionClick());
    _restoreRowFocusAfterLayout(window.stableKey);
    try {
      await layoutService.pinWindow(
        widget.session,
        widget.tmuxSessionName,
        windowId: windowId,
        pinned: !window.isPinned,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      _showLayoutError(error.message);
    } on Object {
      _showLayoutError('Could not update window order.');
    }
  }

  Future<void> _moveWindowAdjacent(
    TmuxWindow window, {
    required int delta,
  }) async {
    final layoutService = _layoutService;
    final windows = _displayedWindows;
    final windowId = window.id?.trim();
    if (layoutService == null ||
        !_supportsWindowLayout ||
        windows == null ||
        windowId == null ||
        windowId.isEmpty) {
      return;
    }
    final target = resolveAdjacentMoveTarget(windows, windowId, delta: delta);
    if (target == null) return;
    unawaited(HapticFeedback.selectionClick());
    _restoreRowFocusAfterLayout(window.stableKey);
    try {
      await layoutService.moveWindow(
        widget.session,
        widget.tmuxSessionName,
        windowId: windowId,
        expectedPinned: target.expectedPinned,
        beforeWindowId: target.beforeWindowId,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      _showLayoutError(error.message);
    } on Object {
      _showLayoutError('Could not update window order.');
    }
  }

  Future<void> _handlePartitionReorder(
    List<TmuxWindow> partition, {
    required bool isPinned,
    required int oldIndex,
    required int newIndex,
  }) async {
    final layoutService = _layoutService;
    if (layoutService == null || !_supportsWindowLayout) {
      _reorderCoordinator.reset();
      return;
    }
    final drop = _reorderCoordinator.resolveDrop(
      partition,
      isPinned: isPinned,
      oldIndex: oldIndex,
      newIndex: newIndex,
    );
    if (drop.anchorVanished) {
      _showLayoutError('Destination window closed.');
      return;
    }
    if (drop.partitionChanged) {
      _showLayoutError('Window order changed on another device.');
      return;
    }
    if (!drop.shouldApply || drop.windowId == null) return;
    try {
      await layoutService.moveWindow(
        widget.session,
        widget.tmuxSessionName,
        windowId: drop.windowId!,
        expectedPinned: isPinned,
        beforeWindowId: drop.beforeWindowId,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      _showLayoutError(error.message);
    } on Object {
      _showLayoutError('Could not update window order.');
    }
  }

  @override
  void dispose() {
    _layoutSupportListenable?.removeListener(_handleLayoutSupportChanged);
    _layoutErrorTimer?.cancel();
    pushLocalAlertListeners.remove(widget.session.connectionId);
    _hostPrefsSubscription?.close();
    _clearPendingSelectedWindow(notify: false);
    _windowLoader.dispose();
    unawaited(_windowChangeSubscription?.cancel());
    unawaited(_acpSessionSubscription?.cancel());
    _clearSeenAlertNotifications();
    _bounceController.dispose();
    super.dispose();
  }

  late MuxWindowProjection _projection;

  /// The window list kept, unseen, while the bar is collapsed. Reusing the
  /// same widget skips rebuilding and laying out every row each time the bar
  /// rebuilds, as it does whenever a native session changes state.
  Widget? _hiddenWindowList;

  AcpSessionState? get _activeNativeAcpEntry => _nativeAcpSessions
      .where((session) => session.key == widget.activeNativeAcpSessionKey)
      .firstOrNull;

  List<AcpSessionState> get _nativeAcpEntries => _projection.orphanSessions;

  AcpSessionState? _sessionForNativeWindow(TmuxWindow window) =>
      _projection.sessionForWindow(window);

  TmuxOpenAcpWindowAction _openNativeWindowAction(TmuxWindow window) =>
      TmuxOpenAcpWindowAction(
        windowIndex: window.index,
        windowId: window.id,
        bridgeId: window.nativeAcpBridgeId!,
        providerId: window.nativeAcpProviderId!,
        workingDirectory: window.currentPath,
        requestedSessionId: _projection.liveSessionIdForWindow(window),
      );

  int _nativeAcpWindowIndex(AcpSessionState session) =>
      _projection.nativeIndices[session.key] ?? 0;

  bool _sameNativeWindowPresentation(
    List<AcpSessionState> previous,
    List<AcpSessionState> next,
  ) {
    if (identical(previous, next)) {
      return true;
    }
    if (previous.length != next.length) {
      return false;
    }
    for (var index = 0; index < previous.length; index++) {
      final before = previous[index];
      final after = next[index];
      if (before.key != after.key ||
          before.title != after.title ||
          before.providerLabel != after.providerLabel ||
          before.cwd != after.cwd ||
          before.isLive != after.isLive ||
          usageModelProviderForSession(before) !=
              usageModelProviderForSession(after) ||
          AcpActivitySnapshot.fromSession(before) !=
              AcpActivitySnapshot.fromSession(after)) {
        return false;
      }
    }
    return true;
  }

  void _subscribeToNativeAcpSessions() {
    unawaited(_acpSessionSubscription?.cancel());
    _acpSessionSubscription = null;
    if (widget.activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      if (mounted) {
        setState(() {
          _nativeAcpSessions = const <AcpSessionState>[];
          _recentNativeWindowTitles = const <(String, String), String>{};
          _hiddenWindowList = null;
        });
      }
      return;
    }
    final manager = widget.ref.read(acpSessionManagerProvider);
    final hostId = widget.session.hostId;
    _nativeAcpSessions = manager.state.sessions
        .where(
          (session) => session.key.hostId == hostId && session.isOpenMuxWindow,
        )
        .toList(growable: false);
    _acpSessionSubscription = manager.states.listen((state) {
      if (!mounted || widget.session.hostId != hostId) {
        return;
      }
      final nextSessions = state.sessions
          .where(
            (session) =>
                session.key.hostId == hostId && session.isOpenMuxWindow,
          )
          .toList(growable: false);
      if (_sameNativeWindowPresentation(_nativeAcpSessions, nextSessions)) {
        return;
      }
      setState(() {
        _nativeAcpSessions = nextSessions;
        _hiddenWindowList = null;
      });
    });
    unawaited(_loadRecentNativeWindowTitles());
  }

  Future<void> _loadRecentNativeWindowTitles() async {
    if (widget.activeMuxBackend != RemoteMuxBackend.monkeyMux) {
      if (mounted && _recentNativeWindowTitles.isNotEmpty) {
        setState(() {
          _recentNativeWindowTitles = const <(String, String), String>{};
          _hiddenWindowList = null;
        });
      }
      return;
    }
    final hostId = widget.session.hostId;
    final titles = await loadRecentNativeWindowTitles(
      widget.ref.read(acpSessionManagerProvider),
      hostId,
    );
    if (!mounted || widget.session.hostId != hostId) return;
    if (mapEquals(_recentNativeWindowTitles, titles)) return;
    setState(() {
      _recentNativeWindowTitles = titles;
      _hiddenWindowList = null;
    });
  }

  String? _recentNativeWindowTitle(TmuxWindow window) => window.isNativeAcp
      ? _recentNativeWindowTitles[(
          window.nativeAcpBridgeId!,
          window.nativeAcpProviderId!,
        )]
      : null;

  Future<void> _loadPreferredLaunchTool() async {
    final hostId = widget.session.hostId;
    final preferredLaunchTool = await loadPreferredAgentLaunchTool(
      widget.ref,
      hostId,
    );
    if (!mounted || widget.session.hostId != hostId) return;
    if (_preferredLaunchTool == preferredLaunchTool) return;
    setState(() => _preferredLaunchTool = preferredLaunchTool);
  }

  void _subscribeToWindowChanges() {
    final generation = ++_windowEventGeneration;
    DiagnosticsLogService.instance.info(
      'tmux.ui',
      'bar_subscribe',
      fields: {
        'connectionId': widget.session.connectionId,
        'generation': generation,
      },
    );
    _windowChangeSubscription = _mux
        .watchWindowChanges(
          widget.session,
          widget.tmuxSessionName,
          extraFlags: widget.tmuxExtraFlags,
        )
        .listen((event) => _handleWindowChangeEvent(event, generation));
  }

  void _handleWindowChangeEvent(TmuxWindowChangeEvent event, int generation) {
    if (!mounted) return;
    if (generation != _windowEventGeneration) return;
    if (event is TmuxWindowReloadEvent) {
      DiagnosticsLogService.instance.debug(
        'tmux.ui',
        'bar_reload_event',
        fields: {
          'connectionId': widget.session.connectionId,
          'generation': generation,
        },
      );
      _windowLoader.load();
      if (event.isRoutineCheck) {
        _routineCheckPending = true;
      } else {
        _notifyWindowStateChanged(activeWindowChanged: false);
      }
      return;
    }
    if (event is TmuxWindowListEvent) {
      _resetWindowReloadRecovery();
      if (event.windows.isEmpty && _emptyWindowListEndsSession) {
        _applyWindows(const <TmuxWindow>[]);
        _notifySessionEnded();
        return;
      }
      final currentWindows = _windows;
      final windows = currentWindows == null
          ? event.windows
          : applyTmuxWindowChangeEvent(currentWindows, event);
      final shouldNotifyWindowStateChanged =
          currentWindows == null ||
          shouldRefreshTmuxThemeAfterWindowChange(currentWindows, windows);
      final activeWindowChanged =
          currentWindows != null &&
          didDisplayedMuxWindowChange(
            currentWindows,
            windows,
            backend: widget.activeMuxBackend,
          );
      _applyWindows(windows);
      if (shouldNotifyWindowStateChanged) {
        _notifyWindowStateChanged(activeWindowChanged: activeWindowChanged);
      }
      return;
    }
    final currentWindows = _windows;
    if (currentWindows == null) {
      DiagnosticsLogService.instance.debug(
        'tmux.ui',
        'bar_snapshot_without_state',
        fields: {'connectionId': widget.session.connectionId},
      );
      _windowLoader.load();
      return;
    }
    _windowLoader.recordSnapshot(event as TmuxWindowSnapshotEvent);
    _windowReloadRecoveryRequested = false;
    final windows = applyTmuxWindowChangeEvent(currentWindows, event);
    final shouldNotifyWindowStateChanged =
        shouldRefreshTmuxThemeAfterWindowChange(currentWindows, windows);
    final activeWindowChanged = didDisplayedMuxWindowChange(
      currentWindows,
      windows,
      backend: widget.activeMuxBackend,
    );
    DiagnosticsLogService.instance.debug(
      'tmux.ui',
      'bar_snapshot_applied',
      fields: {
        'connectionId': widget.session.connectionId,
        'windowCount': windows.length,
        'themeRefreshNeeded': shouldNotifyWindowStateChanged,
      },
    );
    _applyWindows(windows);
    if (shouldNotifyWindowStateChanged) {
      _notifyWindowStateChanged(activeWindowChanged: activeWindowChanged);
    }
  }

  void _notifyWindowStateChanged({required bool activeWindowChanged}) {
    widget.onWindowStateChanged?.call(
      widget.session,
      widget.tmuxSessionName,
      activeWindowChanged: activeWindowChanged,
    );
  }

  /// Whether [windows] differ from [_windows] in anything the bar shows.
  /// Collapsed, it shows only the title of the active window or native chat.
  /// The other programs' titles may change many times a second.
  bool _showsChange(List<TmuxWindow> windows) {
    final shown = _windows;
    if (_isSidebar || _showsExpandedSidebarContent) return true;
    if (shown == null || shown.length != windows.length) return true;
    for (final (index, window) in windows.indexed) {
      final before = shown[index];
      if (window != before &&
          (window.isActive ||
              window.isNativeAcp ||
              before.copyWith(
                    paneTitle: window.paneTitle,
                    lastActivityEpochSeconds: window.lastActivityEpochSeconds,
                  ) !=
                  window)) {
        return true;
      }
    }
    return false;
  }

  void _applyWindows(List<TmuxWindow> windows) {
    if (identical(windows, _windows)) {
      // Unchanged reload (same list instance): nothing to track or redraw.
      if (_isLoading) setState(() => _isLoading = false);
      return;
    }
    final previousTerminalModeSignature = activeTmuxWindowTerminalModeSignature(
      _windows,
    );
    // The shared active terminal may be hidden behind this device's chat.
    // Only project local focus for notifications. Keep the server snapshot
    // intact for terminal input, replay and its window-change events.
    final chat = widget.activeNativeAcpSessionKey;
    final notificationWindows =
        widget.activeMuxBackend != RemoteMuxBackend.monkeyMux
        ? windows
        : [
            for (final window in windows)
              if (window.isActive != isMuxWindowSelectedHere(window, chat))
                window.copyWith(isActive: !window.isActive)
              else
                window,
          ];
    // A request slot a closed bar left showing goes once its window's program
    // no longer waits on the request, or once the window is viewed.
    for (final window in notificationWindows) {
      if (!window.isActive &&
          window.programStatus?.state == TerminalProgramState.blocked) {
        continue;
      }
      final id = buildWindowNotificationId(
        widget.session.hostId,
        widget.tmuxSessionName,
        _tmuxAlertWindowKey(window),
        request: true,
      );
      if (windowNotificationSlots.takeKept(id)) {
        unawaited(_localNotifications.clearWindowNotification(id));
      }
    }
    // New bells wait until this snapshot's forwarded notifications are
    // posted: a window that also has one shows that, since it says more, and
    // gets one notification, not two.
    final newAlerts =
        <({TmuxWindow window, int notificationId, String? windowId})>[];
    final hasNewAlert = _alertTracker.applyWindows(
      notificationWindows,
      muted: _hostPrefs.isMuted(),
      hostId: widget.session.hostId,
      tmuxSessionName: widget.tmuxSessionName,
      onAlert: (window, _, notificationId, windowId) => newAlerts.add((
        window: window,
        notificationId: notificationId,
        windowId: windowId,
      )),
      onClear: _clearBellNotification,
    );
    if (hasNewAlert &&
        mounted &&
        !(MediaQuery.maybeDisableAnimationsOf(context) ?? false)) {
      unawaited(_bounceController.forward(from: 0));
    }
    final notifiedWindowKeys = _syncForwardedNotifications(notificationWindows);
    for (final alert in newAlerts) {
      final key = _tmuxAlertWindowKey(alert.window);
      if (notifiedWindowKeys.contains(key)) continue;
      _sendAlertNotification(
        alert.window,
        windows,
        alert.notificationId,
        alert.windowId,
      );
    }

    final nextPendingSelectedWindowKey = resolveTmuxBarPendingSelectedWindowKey(
      windows,
      pendingSelectedWindowKey: _pendingSelectedWindowKey,
    );
    if (_pendingSelectedWindowKey != null &&
        nextPendingSelectedWindowKey == null) {
      _pendingSelectionTimer?.cancel();
      _pendingSelectionTimer = null;
    }

    final exitingArrange = _arranging && windows.length < 2;
    if (exitingArrange) {
      _reorderCoordinator.reset();
    }

    if (_showsChange(windows) ||
        _isLoading ||
        _pendingSelectedWindowKey != null) {
      setState(() {
        _windows = windows;
        _isLoading = false;
        _pendingSelectedWindowKey = nextPendingSelectedWindowKey;
        if (exitingArrange) {
          _arranging = false;
        }
      });
    } else {
      _windows = windows;
    }
    if (exitingArrange) {
      widget.onArrangingChanged?.call(false);
    }
    widget.onWindowsChanged?.call(windows);

    // Terminal-mode toggles arrive as `window_updated` events that don't change
    // the active window or its theme identity, so they wouldn't otherwise
    // notify the parent. Surface them explicitly so local mode state stays in
    // sync and touch-scroll routing doesn't get stuck until the next switch.
    if (activeTmuxWindowTerminalModeSignature(windows) !=
        previousTerminalModeSignature) {
      widget.onActiveWindowTerminalModeChanged?.call();
    }
  }

  void _startPendingSelectionTimer(String windowKey) {
    _pendingSelectionTimer?.cancel();
    _pendingSelectionTimer = Timer(_pendingSelectionTimeout, () {
      _pendingSelectionTimer = null;
      if (!mounted || _pendingSelectedWindowKey != windowKey) {
        return;
      }
      setState(() => _pendingSelectedWindowKey = null);
    });
  }

  void _clearPendingSelectedWindow({required bool notify}) {
    _pendingSelectionTimer?.cancel();
    _pendingSelectionTimer = null;
    if (_pendingSelectedWindowKey == null) {
      return;
    }
    if (!notify || !mounted) {
      _pendingSelectedWindowKey = null;
      return;
    }
    setState(() => _pendingSelectedWindowKey = null);
  }

  void _resetWindowReloadRecovery() {
    _windowLoader.invalidate();
    _windowReloadRecoveryRequested = false;
  }

  void _requestWindowReloadRecovery() {
    if (_windowReloadRecoveryRequested) {
      return;
    }
    _windowReloadRecoveryRequested = true;
    DiagnosticsLogService.instance.warning(
      'tmux.ui',
      'bar_recovery_requested',
      fields: {'connectionId': widget.session.connectionId},
    );
    final onWindowLoadStalled = widget.onWindowLoadStalled;
    if (onWindowLoadStalled != null) {
      unawaited(onWindowLoadStalled(widget.session, widget.tmuxSessionName));
    }
  }

  void _notifySessionEnded() {
    if (_sessionEndedNotified) {
      return;
    }
    _sessionEndedNotified = true;
    DiagnosticsLogService.instance.info(
      'tmux.ui',
      'mux_session_ended',
      fields: {
        'connectionId': widget.session.connectionId,
        'backend': widget.activeMuxBackend.storageValue,
      },
    );
    final onSessionEnded = widget.onSessionEnded;
    if (onSessionEnded != null) {
      unawaited(onSessionEnded(widget.session, widget.tmuxSessionName));
    }
  }

  /// Collapses the bar when it overlays the viewport on a narrow layout.
  /// Docked sidebars stay open across window picks so the navigator and
  /// terminal or native chat work side by side.
  void _collapseOverlayAfterSelection() {
    if (_isSidebar || !_expanded) {
      return;
    }
    setState(() => _expanded = false);
    widget.onExpandedChanged(false, userInitiated: false);
  }

  /// Syncs the sidebar's expanded state with the persisted large-screen
  /// preference (for example when async settings load completes after mount).
  void setExpandedForSidebarSync(bool expanded) {
    if (!_isSidebar || _expanded == expanded) {
      return;
    }
    final wasArranging = _arranging;
    _resetSidebarPointerDrag();
    if (!expanded) {
      _reorderCoordinator.reset();
    }
    setState(() {
      _expanded = expanded;
      if (!expanded) {
        _arranging = false;
      }
      _dragOffset = 0;
    });
    widget.onSidebarDragOffsetChanged(0);
    if (!expanded && wasArranging) {
      widget.onArrangingChanged?.call(false);
    }
    if (expanded) {
      _windowLoader.load();
    }
  }

  bool collapseIfExpanded({bool userInitiated = false}) {
    if (!_expanded || widget.pinnedOpen) {
      return false;
    }
    final wasArranging = _arranging;
    _reorderCoordinator.reset();
    setState(() {
      _expanded = false;
      _arranging = false;
      _dragOffset = 0;
    });
    widget.onExpandedChanged(false, userInitiated: userInitiated);
    if (wasArranging) {
      widget.onArrangingChanged?.call(false);
    }
    return true;
  }

  String? _resolveRecentSessionScopeWorkingDirectory([
    List<TmuxWindow>? windows,
  ]) {
    if (widget.scopeWorkingDirectory != null) {
      return widget.scopeWorkingDirectory;
    }
    final activeNativeCwd = _activeNativeAcpEntry?.cwd;
    final activeWindow = activeTmuxWindow(windows ?? _windows ?? const []);
    return resolveTmuxAiSessionScopeWorkingDirectory(
      activeNativeWorkingDirectory: activeNativeCwd,
      liveTerminalWorkingDirectory: activeWindow?.currentPath,
      sessionWorkingDirectory: widget.session.workingDirectory,
    );
  }

  void _applyWindowReload(
    List<TmuxWindow>? windows,
    AsyncError? error, {
    required bool shouldRecover,
  }) {
    if (windows != null) {
      if (windows.isNotEmpty) {
        _windowReloadRecoveryRequested = false;
      }
      final currentWindows = _windows;
      final activeWindowChanged =
          currentWindows != null &&
          didDisplayedMuxWindowChange(
            currentWindows,
            windows,
            backend: widget.activeMuxBackend,
          );
      final missedChange =
          _routineCheckPending &&
          currentWindows != null &&
          shouldRefreshTmuxThemeAfterWindowChange(currentWindows, windows);
      _routineCheckPending = false;
      _applyWindows(windows);
      if (activeWindowChanged || missedChange) {
        _notifyWindowStateChanged(activeWindowChanged: activeWindowChanged);
      }
      if (windows.isEmpty && _emptyWindowListEndsSession) {
        _notifySessionEnded();
      }
    } else if (error != null && (_windows?.isNotEmpty ?? false)) {
      if (_isLoading) setState(() => _isLoading = false);
    } else if (shouldRecover) {
      final wasExpanded = _expanded;
      setState(() {
        _expanded = false;
        _isLoading = false;
      });
      if (wasExpanded) widget.onExpandedChanged(false, userInitiated: false);
      _requestWindowReloadRecovery();
    } else {
      setState(() {
        if (error == null) _windows = null;
        _isLoading = true;
      });
    }
  }

  Future<AgentWindowModePreference> _loadAgentWindowModePreference() => widget
      .ref
      .read(agentWindowModePreferenceNotifierProvider.notifier)
      .initializedValue();

  Future<void> _showNewWindowPicker({BuildContext? anchorContext}) async {
    if (_showingNewWindowPicker) {
      return;
    }
    _showingNewWindowPicker = true;
    final TmuxNavigatorAction? action;
    try {
      action = await _pickNewWindowAction(anchorContext);
    } finally {
      _showingNewWindowPicker = false;
    }
    if (!mounted || action == null) {
      return;
    }
    // Only picking is guarded: a new chat can take a while to start, and the
    // user can create another window meanwhile.
    await widget.onAction(action);
  }

  Future<TmuxNavigatorAction?> _pickNewWindowAction(
    BuildContext? anchorContext,
  ) async {
    final agentWindowModePreference = await _loadAgentWindowModePreference();
    if (!mounted || (anchorContext != null && !anchorContext.mounted)) {
      return null;
    }
    return pickTmuxNewWindowAction(
      context: context,
      ref: widget.ref,
      session: widget.session,
      remoteMuxBackend: widget.activeMuxBackend,
      isProUser: widget.isProUser,
      startClisInYoloMode: widget.startClisInYoloMode,
      agentWindowModePreference: agentWindowModePreference,
      preferredTool: _preferredLaunchTool,
      anchorContext: anchorContext,
      useTerminalOnlyContextMenu:
          _isSidebar && widget.activeMuxBackend != RemoteMuxBackend.monkeyMux,
    );
  }

  void _sendAlertNotification(
    TmuxWindow window,
    List<TmuxWindow> windows,
    int notificationId,
    String? stableWindowId,
  ) {
    final content = resolveTmuxAlertNotificationContent(
      tmuxSessionName: widget.tmuxSessionName,
      window: window,
      hostLabel: widget.hostLabel,
    );
    final session = widget.session;
    final tmuxSessionName = widget.tmuxSessionName;
    final windowIndex = window.index;
    final payload = TmuxAlertNotificationPayload(
      hostId: session.hostId,
      connectionId: session.connectionId,
      tmuxSessionName: tmuxSessionName,
      windowIndex: windowIndex,
      windowId: stableWindowId,
    );
    if (_showIfHostAllows(
      HostNotificationKind.windowAlerts,
      () => _localNotifications.showTmuxAlert(
        notificationId: notificationId,
        title: content.title,
        subtitle: content.subtitle,
        body: content.body,
        payload: payload,
      ),
    )) {
      windowNotificationSlots.claim(notificationId, _alertTracker);
    }
  }

  /// Buzzes and runs [show] only when this host's notification preferences
  /// allow [kind], and returns whether it did. It decides synchronously, so a
  /// show stays ahead of a close for the same notification. Callers record
  /// the alert as seen either way, so turning the kind back on does not
  /// replay it.
  bool _showIfHostAllows(
    HostNotificationKind kind,
    Future<void> Function() show,
  ) {
    if (!_hostPrefs.allows(kind)) return false;
    unawaited(HapticFeedback.mediumImpact());
    unawaited(show());
    return true;
  }

  /// Forgets this session's notifications as the bar closes or changes
  /// session, clearing what it showed. One in a window's request slot stays
  /// (only released): unless the window was viewed, it may be standing in for
  /// the pending request's push it replaced there.
  void _clearSeenAlertNotifications() {
    _alertTracker.clear(
      _clearBellNotification,
      onKeep: (id) => windowNotificationSlots.keep(id, _alertTracker),
    );
    _lastSeenForwardedNotificationsByWindowKey.clear();
    _forwardedNotificationParsersByWindowKey.clear();
    for (final key in _forwardedNotificationsByWindowKey.keys.toList()) {
      _clearForwardedNotification(key, keepRequest: true);
    }
  }

  String _tmuxAlertIndexWindowKey(int windowIndex) => 'index:$windowIndex';

  String _tmuxAlertWindowKey(TmuxWindow window) =>
      window.id != null && isValidTmuxWindowId(window.id!)
      ? window.id!
      : _tmuxAlertIndexWindowKey(window.index);

  /// Shows server-forwarded background notifications unseen since the last
  /// window list, and cancels shown ones whose window went active, closed,
  /// or dropped its pending entries (viewed on the server). Returns the keys
  /// of the windows it posted a notification for.
  Set<String> _syncForwardedNotifications(List<TmuxWindow> windows) {
    final keys = <String>{
      for (final window in windows) _tmuxAlertWindowKey(window),
    };
    _lastSeenForwardedNotificationsByWindowKey.removeWhere(
      (key, _) => !keys.contains(key),
    );
    _forwardedNotificationParsersByWindowKey.removeWhere(
      (key, _) => !keys.contains(key),
    );
    for (final window in windows) {
      // One server only appends to a window's sequence and never rewrites an
      // entry, so pending entries all below the last seen one, or a
      // different entry at its sequence, mean this key now names a window on
      // a replacement server whose counter restarted.
      final key = _tmuxAlertWindowKey(window);
      final seen = _lastSeenForwardedNotificationsByWindowKey[key];
      final pending = window.pendingNotifications;
      if (seen != null &&
          pending.isNotEmpty &&
          (pending.every((n) => n.seq < seen.seq) ||
              pending.any((n) => n.seq == seen.seq && n != seen))) {
        _lastSeenForwardedNotificationsByWindowKey.remove(key);
        _forwardedNotificationParsersByWindowKey.remove(key);
      }
    }
    for (final key in _forwardedNotificationsByWindowKey.keys.toList()) {
      final window = windows
          .where((w) => _tmuxAlertWindowKey(w) == key)
          .firstOrNull;
      if (window == null ||
          window.isActive ||
          window.pendingNotifications.isEmpty) {
        _clearForwardedNotification(key);
      }
    }
    final shows = collectUnseenMuxForwardedNotifications(
      windows,
      _lastSeenForwardedNotificationsByWindowKey,
      windowKeyFor: _tmuxAlertWindowKey,
    );
    // Recorded above even when notifications are disabled so enabling them
    // later does not replay history.
    if (!widget.ref.read(terminalNotificationsNotifierProvider)) {
      return const <String>{};
    }
    final notified = <String>{};
    for (final show in shows) {
      if (_showForwardedNotification(show.window, windows, show.notification)) {
        notified.add(_tmuxAlertWindowKey(show.window));
      }
    }
    return notified;
  }

  /// Shows one server-forwarded background notification with its own text,
  /// in the window's notification slot, and returns whether it posted one.
  ///
  /// The raw OSC payload feeds the shared Kitty parser so multipart,
  /// base64, timeout, and close semantics match live foreground
  /// notifications. Taps reuse tmux-alert routing to focus the window;
  /// Kitty activation reporting is not echoed, matching bell alerts.
  bool _showForwardedNotification(
    TmuxWindow window,
    List<TmuxWindow> windows,
    MuxWindowNotification notification,
  ) {
    final separator = notification.payload.indexOf(';');
    if (separator <= 0) return false;
    final windowKey = _tmuxAlertWindowKey(window);
    final notice = _forwardedNotificationParsersByWindowKey
        .putIfAbsent(windowKey, TerminalNotificationParser.new)
        .handleOsc(
          notification.payload.substring(0, separator),
          separator + 1 >= notification.payload.length
              ? const <String>[]
              : notification.payload.substring(separator + 1).split(';'),
        );
    if (notice == null) return false;
    if (notice.action == TerminalNotificationAction.close) {
      // The window shows only its latest notification; closing an older
      // identifier must leave a newer one in place.
      if (_forwardedNotificationsByWindowKey[windowKey]?.identifier ==
          notice.identifier) {
        _clearForwardedNotification(windowKey);
      }
      return false;
    }
    final session = widget.session;
    final tmuxSessionName = widget.tmuxSessionName;
    if (windowNotificationSlots.mutedNotice(
      session.hostId,
      tmuxSessionName,
      windowKey,
      notification,
    )) {
      return false;
    }
    final windowId = window.id;
    final stableWindowId = windowId != null && isValidTmuxWindowId(windowId)
        ? windowId
        : null;
    final request = window.programStatus?.state == TerminalProgramState.blocked;
    final notificationId = buildWindowNotificationId(
      session.hostId,
      tmuxSessionName,
      windowKey,
      request: request,
    );
    final content = resolveTmuxAlertNotificationContent(
      tmuxSessionName: tmuxSessionName,
      window: window,
      hostLabel: widget.hostLabel,
      title: notice.title,
      body: notice.body,
    );
    final shown = _showIfHostAllows(
      HostNotificationKind.shellNotifications,
      () => _localNotifications.showTmuxAlert(
        notificationId: notificationId,
        title: content.title,
        subtitle: content.subtitle,
        body: content.body,
        payload: TmuxAlertNotificationPayload(
          hostId: session.hostId,
          connectionId: session.connectionId,
          tmuxSessionName: tmuxSessionName,
          windowIndex: window.index,
          windowId: stableWindowId,
        ),
        urgency: notice.urgency,
        sound: notice.sound,
        timeout: notice.timeout,
      ),
    );
    // Only a notification that showed owns the slot; closing one that never
    // showed must not clear what does.
    if (shown) {
      // One from before the program blocked (or after) is in the window's
      // other slot; this newer one replaces it.
      if (_forwardedNotificationsByWindowKey[windowKey]?.id != notificationId) {
        _clearForwardedNotification(windowKey);
      }
      _forwardedNotificationsByWindowKey[windowKey] = (
        id: notificationId,
        identifier: notice.identifier,
        request: request,
      );
      windowNotificationSlots.claim(notificationId, this);
    }
    return shown;
  }

  void _clearForwardedNotification(
    String windowKey, {
    bool keepRequest = false,
  }) {
    final shown = _forwardedNotificationsByWindowKey.remove(windowKey);
    if (shown == null) return;
    if (keepRequest && shown.request) {
      windowNotificationSlots.keep(shown.id, this);
    } else if (windowNotificationSlots.release(shown.id, this)) {
      // Only while it is still the one in the window's slot.
      unawaited(_localNotifications.clearWindowNotification(shown.id));
    }
  }

  /// Clears a bell this bar posted, while it is still the one in the window's
  /// slot.
  void _clearBellNotification(int notificationId) {
    if (windowNotificationSlots.release(notificationId, _alertTracker)) {
      unawaited(_localNotifications.clearWindowNotification(notificationId));
    }
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    if (_isSidebar) {
      return;
    }
    if (!_expanded && _dragOffset == 0 && details.delta.dy < 0) {
      widget.onOverlayOpening?.call();
    }
    setState(() {
      _dragOffset += _expanded ? details.delta.dy : -details.delta.dy;
      _dragOffset = _dragOffset.clamp(0.0, 300.0);
    });
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    if (_isSidebar) {
      return;
    }
    final velocity = details.primaryVelocity ?? 0;
    final shouldExpand = !_expanded && (velocity < -200 || _dragOffset > 60);
    final shouldCollapse = _expanded && (velocity > 200 || _dragOffset > 60);
    // A quick fling can open the panel without a drag update.
    if (shouldExpand && _dragOffset == 0) {
      widget.onOverlayOpening?.call();
    }
    final wasArranging = _arranging;
    if (shouldCollapse) {
      _reorderCoordinator.reset();
    }
    setState(() {
      if (shouldExpand) {
        _expanded = true;
      } else if (shouldCollapse) {
        _expanded = false;
        _arranging = false;
      }
      _dragOffset = 0;
    });
    if (shouldExpand) {
      widget.onExpandedChanged(true, userInitiated: true);
    } else if (shouldCollapse) {
      widget.onExpandedChanged(false, userInitiated: true);
      if (wasArranging) {
        widget.onArrangingChanged?.call(false);
      }
    }
    if (shouldExpand) _windowLoader.load();
  }

  void _applySidebarDragDelta(double deltaX) {
    const maxDrag = tmuxSidebarExpandedWidth - tmuxSidebarCollapsedWidth;
    final nextDragOffset = (_dragOffset + deltaX).clamp(
      _expanded ? -maxDrag : 0.0,
      _expanded ? 0.0 : maxDrag,
    );
    if (nextDragOffset == _dragOffset) {
      return;
    }
    setState(() => _dragOffset = nextDragOffset);
    widget.onSidebarDragOffsetChanged(nextDragOffset);
  }

  void _finishSidebarDrag(double velocity) {
    final shouldExpand =
        !_expanded &&
        (velocity > 200 || _dragOffset > tmuxSidebarDragThreshold);
    final shouldCollapse =
        _expanded &&
        (velocity < -200 || _dragOffset < -tmuxSidebarDragThreshold);
    final wasArranging = _arranging;
    if (shouldCollapse) {
      _reorderCoordinator.reset();
    }
    setState(() {
      if (shouldExpand) {
        _expanded = true;
      } else if (shouldCollapse) {
        _expanded = false;
        _arranging = false;
      }
      _dragOffset = 0;
    });
    widget.onSidebarDragOffsetChanged(0);
    if (shouldExpand) {
      widget.onExpandedChanged(true, userInitiated: true);
      _windowLoader.load();
    } else if (shouldCollapse) {
      widget.onExpandedChanged(false, userInitiated: true);
      if (wasArranging) {
        widget.onArrangingChanged?.call(false);
      }
    }
  }

  void _onHorizontalDragCancel() {
    if (!_isSidebar || _dragOffset == 0) {
      return;
    }
    setState(() => _dragOffset = 0);
    widget.onSidebarDragOffsetChanged(0);
  }

  void _onSidebarPointerDown(PointerDownEvent event) {
    if (!_isSidebar ||
        widget.pinnedOpen ||
        _arranging ||
        _sidebarDragPointer != null) {
      return;
    }
    _sidebarDragPointer = event.pointer;
    _sidebarDragStartGlobalPosition = event.position;
    _sidebarDragLastGlobalPosition = event.position;
    _isSidebarDragActive = false;
  }

  void _onSidebarPointerMove(PointerMoveEvent event) {
    final start = _sidebarDragStartGlobalPosition;
    final last = _sidebarDragLastGlobalPosition;
    if (!_isSidebar ||
        _sidebarDragPointer != event.pointer ||
        start == null ||
        last == null) {
      return;
    }
    final totalDelta = event.position - start;
    if (!_isSidebarDragActive) {
      if (totalDelta.dx.abs() < _sidebarDragStartThreshold &&
          totalDelta.dy.abs() < _sidebarDragStartThreshold) {
        _sidebarDragLastGlobalPosition = event.position;
        return;
      }
      if (totalDelta.dx.abs() <= totalDelta.dy.abs()) {
        _sidebarDragLastGlobalPosition = event.position;
        return;
      }
      _isSidebarDragActive = true;
    }

    final deltaX = event.position.dx - last.dx;
    _sidebarDragLastGlobalPosition = event.position;
    if (deltaX == 0) {
      return;
    }
    _applySidebarDragDelta(deltaX);
  }

  void _onSidebarPointerUp(PointerUpEvent event) {
    if (!_isSidebar || _sidebarDragPointer != event.pointer) {
      return;
    }
    final shouldFinishDrag = _isSidebarDragActive || _dragOffset != 0;
    _resetSidebarPointerDrag();
    if (shouldFinishDrag) {
      _finishSidebarDrag(0);
    }
  }

  void _onSidebarPointerCancel(PointerCancelEvent event) {
    if (_sidebarDragPointer != event.pointer) {
      return;
    }
    final shouldCancelDrag = _isSidebarDragActive || _dragOffset != 0;
    _resetSidebarPointerDrag();
    if (shouldCancelDrag) {
      _onHorizontalDragCancel();
    }
  }

  void _resetSidebarPointerDrag() {
    _sidebarDragPointer = null;
    _sidebarDragStartGlobalPosition = null;
    _sidebarDragLastGlobalPosition = null;
    _isSidebarDragActive = false;
  }

  // -- Hardware keyboard shortcuts (#931) --

  /// Switcher rows in display order: server windows, then native sessions
  /// that have no server window.
  List<({TmuxWindow? window, AcpSessionState? session})> get _keyboardTargets =>
      [
        for (final window in _displayedWindows ?? const <TmuxWindow>[])
          (window: window, session: null),
        for (final session in _nativeAcpEntries)
          (window: null, session: session),
      ];

  /// Whether [window] is what this device shows.
  bool _isWindowShown(TmuxWindow window) => isMuxWindowSelectedHere(
    window,
    widget.activeNativeAcpSessionKey,
    opening: widget.openingNativeChat,
  );

  /// Whether the chat [key], which has no server window, is on screen.
  bool _isSessionShown(AcpSessionKey? key) =>
      widget.openingNativeChat == null &&
      key == widget.activeNativeAcpSessionKey;

  bool _isKeyboardTargetActive(
    ({TmuxWindow? window, AcpSessionState? session}) target,
  ) {
    final window = target.window;
    if (window == null) {
      return _isSessionShown(target.session?.key);
    }
    final pending = _pendingSelectedWindowKey;
    if (pending != null) {
      return window.stableKey == pending;
    }
    return _isWindowShown(window);
  }

  ({TmuxWindow? window, AcpSessionState? session})? get _activeKeyboardTarget =>
      _keyboardTargets.where(_isKeyboardTargetActive).firstOrNull;

  /// A native session that now fills the viewport, or is opening over it,
  /// chosen anywhere (a row, the navigator, a notification), replaces a
  /// pending switch to a server window other than its own. The pending window
  /// would otherwise still count as active, and ⌘W would close it instead of
  /// the chat on screen.
  void _dropPendingSelectionReplacedByNativeSession() {
    final chat = widget.activeNativeAcpSessionKey;
    final opening = widget.openingNativeChat;
    final pending = _pendingSelectedWindowKey;
    if ((chat == null && opening == null) || pending == null) {
      return;
    }
    final bridgeId = opening == null ? chat?.bridgeId : opening.bridgeId;
    final window = _windows
        ?.where((candidate) => candidate.stableKey == pending)
        .firstOrNull;
    if (window != null &&
        window.isNativeAcp &&
        window.nativeAcpBridgeId == bridgeId) {
      // The local viewport confirms a native choice. No active-window
      // broadcast will follow it.
      _clearPendingSelectedWindow(notify: false);
      return;
    }
    _queuedKeyboardWindow = null;
    _clearPendingSelectedWindow(notify: false);
  }

  Future<void> _activateKeyboardTarget(
    ({TmuxWindow? window, AcpSessionState? session}) target,
  ) async {
    if (_isKeyboardTargetActive(target)) {
      return;
    }
    final window = target.window;
    if (window == null) {
      // A pending server selection would otherwise still count as active,
      // and ⌘W would close that window instead of the session shown now.
      _queuedKeyboardWindow = null;
      _clearPendingSelectedWindow(notify: true);
      await widget.onAction(TmuxOpenAcpSessionAction(target.session!.key));
      return;
    }
    final targetKey = window.stableKey;
    setState(() => _pendingSelectedWindowKey = targetKey);
    _startPendingSelectionTimer(targetKey);
    if (_keyboardSwitchInFlight) {
      // The badge already moved; the server only needs the last window.
      _queuedKeyboardWindow = window;
      return;
    }
    _keyboardSwitchInFlight = true;
    Future<void>? opening;
    try {
      TmuxWindow? next = window;
      while (next != null) {
        _queuedKeyboardWindow = null;
        if (next.isNativeAcp) {
          // This lasts as long as the chat takes to load, and choosing
          // another window replaces it, so no switch waits for it.
          opening = widget.onAction(_openNativeWindowAction(next));
        } else {
          opening = null;
          await widget.onAction(
            TmuxSwitchWindowAction(next.index, windowId: next.id),
          );
        }
        if (!mounted) {
          return;
        }
        next = _queuedKeyboardWindow;
        // A touch on another row since then wins.
        final pending = _pendingSelectedWindowKey;
        if (next != null && pending != null && pending != next.stableKey) {
          next = null;
        }
      }
    } finally {
      _keyboardSwitchInFlight = false;
      _queuedKeyboardWindow = null;
    }
    // The caller gives the chat the focus once it is there to take it.
    await opening;
  }

  /// Switches [delta] rows from the active window, wrapping at the ends.
  /// Returns null when there is no window to switch to.
  Future<void>? selectAdjacentWindowFromKeyboard(int delta) {
    final targets = _keyboardTargets;
    final active = targets.indexWhere(_isKeyboardTargetActive);
    final index = resolveAppShortcutAdjacentWindow(
      activeIndex: active < 0 ? null : active,
      delta: delta,
      count: targets.length,
    );
    if (index == null) {
      return null;
    }
    return _activateKeyboardTarget(targets[index]);
  }

  /// Switches to the window whose badge shows [number]: its tmux or
  /// MonkeyMux index, or a native session's synthetic number. Returns null
  /// when no row has that number.
  Future<void>? selectWindowNumberFromKeyboard(int number) {
    final targets = _keyboardTargets;
    final index = resolveAppShortcutWindowNumber(number, [
      for (final target in targets)
        target.window?.index ?? _nativeAcpWindowIndex(target.session!),
    ]);
    if (index == null) {
      return null;
    }
    return _activateKeyboardTarget(targets[index]);
  }

  /// Opens the new-window picker, as the list's "New window" row does.
  Future<void> showNewWindowPickerFromKeyboard() {
    if (!_isSidebar) {
      collapseIfExpanded();
    }
    return _showNewWindowPicker();
  }

  /// Closes the active window after the confirm-before-close prompt, when
  /// that setting is on.
  Future<void> closeActiveWindowFromKeyboard() async {
    final target = _activeKeyboardTarget;
    if (target == null) {
      return;
    }
    final window = target.window;
    if (window != null) {
      await _confirmCloseWindow(window);
      return;
    }
    final session = target.session!;
    await _confirmCloseNativeAcpSession(
      session.key,
      _projection.sessionTitle(session),
    );
  }

  /// Opens the switcher with keyboard focus on the active row, or closes it.
  void toggleFromKeyboard() {
    // A navigator pinned open on its own page cannot hide, so the shortcut
    // moves focus into its list, which is already built.
    if (widget.pinnedOpen) {
      _focusActiveRow();
      return;
    }
    if (collapseIfExpanded(userInitiated: true)) {
      return;
    }
    _toggleExpanded();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _expanded) {
        _focusActiveRow();
      }
    });
  }

  void _focusActiveRow() {
    final list = _keyboardListKey.currentState;
    if (list != null && !list.focusRowWhere(_isActiveRowNode)) {
      list.focusFirstRow();
    }
  }

  static bool _isActiveRowNode(FocusNode node) =>
      node.context
          ?.findAncestorWidgetOfExactType<MuxWindowRow>()
          ?.presentation
          .isActive ??
      false;

  Widget _withKeyboardNavigation(Widget list) => KeyboardListNavigation(
    key: _keyboardListKey,
    onEscape: _handleListEscape,
    child: list,
  );

  void _handleListEscape() {
    if (_arranging) {
      _exitArrangeMode();
      return;
    }
    if (widget.pinnedOpen) {
      widget.onPinnedEscape?.call();
    } else {
      collapseIfExpanded(userInitiated: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    _projection = MuxWindowProjection(
      // Closing windows still own their native sessions until remote close
      // succeeds. Filtering them here would create spurious orphan rows.
      _windows ?? const [],
      widget.activeMuxBackend == RemoteMuxBackend.monkeyMux
          ? _nativeAcpSessions
          : const [],
      selectedChat: widget.activeNativeAcpSessionKey,
    );
    if (_isSidebar) {
      return WindowTitleViewer(
        connectionId: widget.session.connectionId,
        child: _buildSidebar(context),
      );
    }

    final theme = Theme.of(context);
    final availableHeight = widget.availableHeight.isFinite
        ? widget.availableHeight
        : MediaQuery.sizeOf(context).height * 0.5;
    final mediaQuery = MediaQuery.of(context);
    final visibleViewportHeight = max(
      0,
      mediaQuery.size.height -
          mediaQuery.viewPadding.vertical -
          mediaQuery.viewInsets.bottom,
    );
    final maxContentHeight = resolveTmuxBarMaxContentHeight(
      availableHeight,
      fallbackAvailableHeight: visibleViewportHeight * 0.5,
    );
    _lastBottomOverlayMaxContentHeight = maxContentHeight;
    final dragDistance = _dragOffset.clamp(0.0, maxContentHeight);
    final contentHeight = _expanded
        ? (maxContentHeight - dragDistance).clamp(0.0, maxContentHeight)
        : dragDistance;

    // While arranging, keep vertical drag collapse on the handle header only
    // so the list area never fights reorder grips or vertical scrolling.
    final handleBar = _arranging
        ? GestureDetector(
            onVerticalDragUpdate: _onVerticalDragUpdate,
            onVerticalDragEnd: _onVerticalDragEnd,
            child: _buildHandleBar(theme),
          )
        : _buildHandleBar(theme);

    return AnimatedBuilder(
      animation: _bounceAnimation,
      builder: (context, child) => Transform.translate(
        offset: Offset(0, _bounceAnimation.value),
        child: child,
      ),
      child: GestureDetector(
        onVerticalDragUpdate: _arranging ? null : _onVerticalDragUpdate,
        onVerticalDragEnd: _arranging ? null : _onVerticalDragEnd,
        child: Material(
          color: theme.colorScheme.surfaceContainerHighest,
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(
                  color: theme.colorScheme.outlineVariant,
                  width: 0.5,
                ),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                handleBar,
                AnimatedContainer(
                  duration: _dragOffset > 0
                      ? Duration.zero
                      : const Duration(milliseconds: 300),
                  curve: Curves.easeOutCubic,
                  height: contentHeight,
                  // ListTile paints its selection on the nearest Material.
                  // Keep that ink inside the animated list bounds.
                  child: Material(
                    type: MaterialType.transparency,
                    clipBehavior: Clip.hardEdge,
                    child: Offstage(
                      offstage: contentHeight <= 0,
                      // Nothing animates unseen, such as a loading spinner
                      // in a list kept from before the windows arrived.
                      child: TickerMode(
                        enabled: contentHeight > 0,
                        child: WindowTitleViewer(
                          connectionId: widget.session.connectionId,
                          child: _windowListFor(
                            theme,
                            hidden: contentHeight <= 0,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _windowListFor(ThemeData theme, {required bool hidden}) {
    final list = hidden && _hiddenWindowList != null
        ? _hiddenWindowList!
        : _withKeyboardNavigation(_buildWindowList(theme));
    _hiddenWindowList = hidden ? list : null;
    return list;
  }

  Widget _buildSidebar(BuildContext context) {
    final theme = Theme.of(context);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onSidebarPointerDown,
      onPointerMove: _onSidebarPointerMove,
      onPointerUp: _onSidebarPointerUp,
      onPointerCancel: _onSidebarPointerCancel,
      child: Material(
        color: theme.colorScheme.surfaceContainerHighest,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(
              right: BorderSide(
                color: theme.colorScheme.outlineVariant,
                width: 0.5,
              ),
            ),
          ),
          child: Column(
            children: [
              if (widget.pinnedOpen && widget.pinnedHeader != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                  child: widget.pinnedHeader,
                ),
              _buildSidebarHandle(theme),
              Expanded(
                // An IndexedStack also lays out hidden rows at the rail's
                // collapsed width, which is too narrow for expanded ListTiles.
                child: Material(
                  type: MaterialType.transparency,
                  clipBehavior: Clip.hardEdge,
                  child: _showsExpandedSidebarContent
                      ? _withKeyboardNavigation(_buildWindowList(theme))
                      : _buildCollapsedSidebarWindowRail(theme),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _toggleExpanded() {
    if (widget.pinnedOpen) return;
    final wasExpanded = _expanded;
    if (!wasExpanded && !_isSidebar) {
      widget.onOverlayOpening?.call();
    }
    final wasArranging = _arranging;
    if (wasExpanded) {
      _reorderCoordinator.reset();
    }
    setState(() {
      _expanded = !wasExpanded;
      if (wasExpanded) {
        _arranging = false;
      }
    });
    widget.onExpandedChanged(!wasExpanded, userInitiated: true);
    if (wasExpanded && wasArranging) {
      widget.onArrangingChanged?.call(false);
    }
    // Refresh window list when expanding to get current active state.
    if (!wasExpanded) {
      _windowLoader.load();
    }
  }

  TmuxWindow? _activeArtifactWindow() {
    final windows = _displayedWindows;
    if (windows == null || windows.isEmpty) return null;
    for (final window in windows) {
      if (_isWindowShown(window)) return window;
    }
    return activeTmuxWindow(windows);
  }

  void _openLinkedArtifactsForWindow(TmuxWindow window) {
    if (window.linkedArtifacts.isEmpty) return;
    final muxService = widget.remoteMultiplexerService is MonkeyMuxService
        ? widget.remoteMultiplexerService as MonkeyMuxService
        : null;
    final windowId = window.id?.trim();
    final canMutate =
        widget.activeMuxBackend == RemoteMuxBackend.monkeyMux &&
        muxService != null &&
        windowId != null &&
        windowId.isNotEmpty;
    unawaited(
      showLinkedArtifactsSheet(
        context: context,
        artifacts: window.linkedArtifacts,
        onRemove: canMutate
            ? (artifact) => muxService.removeWindowArtifact(
                widget.session,
                widget.tmuxSessionName,
                windowId: windowId,
                url: artifact.url,
              )
            : null,
        onRestore: canMutate
            ? (artifact) => muxService.reportWindowArtifact(
                widget.session,
                widget.tmuxSessionName,
                windowId: windowId,
                artifact: artifact,
              )
            : null,
      ),
    );
  }

  ({
    String label,
    String title,
    String titleWithoutStatus,
    String tooltip,
    Widget icon,
  })
  _resolveHandlePresentation(ThemeData theme) {
    final displayedWindows = _displayedWindows;
    final activeNative = _activeNativeAcpEntry;
    final String label;
    final String titleWithoutStatus;
    if (activeNative == null) {
      label = resolveTmuxBarHandleLabel(
        widget.tmuxSessionName,
        activeWindowTitle: resolveTmuxBarActiveWindowTitle(displayedWindows),
      );
      titleWithoutStatus = label;
    } else {
      // The expanded list already shows each window's state beside its title.
      final title = _projection.sessionTitle(activeNative);
      titleWithoutStatus = title;
      label = _expanded
          ? title
          : '$title · ${acpSessionActivityDisplay(activeNative).label}';
    }
    final activeWindowTool = activeNative == null
        ? resolveTmuxBarActiveWindowTool(displayedWindows)
        : null;
    final activeNativeTool = activeNative == null
        ? null
        : agentToolForBuiltinAcpProviderId(activeNative.key.providerId);
    final tooltip = _expanded
        ? 'Collapse tmux windows'
        : 'Show tmux windows: $label';
    final icon = _buildHandleIcon(
      theme,
      activeWindowTool,
      nativeWindowIndex: activeNative == null
          ? null
          : _nativeAcpWindowIndex(activeNative),
      nativeWindowTool: activeNativeTool,
    );
    // Expanded rows already show activity. Keep the full accessible name
    // stable as the handle toggles, and show just the workspace above them.
    final title = _expanded || widget.pinnedOpen
        ? widget.tmuxSessionName
        : label;
    final compactTitle = _expanded || widget.pinnedOpen
        ? widget.tmuxSessionName
        : titleWithoutStatus;
    return (
      label: label,
      title: title,
      titleWithoutStatus: compactTitle,
      tooltip: tooltip,
      icon: icon,
    );
  }

  TextStyle? _handleTitleStyle(ThemeData theme) =>
      _expanded || widget.pinnedOpen
      ? FluttyTheme.displayMono(
          fontSize: 14,
          color: theme.colorScheme.onSurface,
        )
      : theme.textTheme.labelMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
          fontWeight: FontWeight.w600,
        );

  Widget _buildHandleBar(ThemeData theme) {
    final presentation = _resolveHandlePresentation(theme);
    final nativeChat = widget.activeNativeAcpSessionKey != null;
    final activityListenable = nativeChat
        ? widget.nativeChatActions?.activityChip
        : null;
    // Match the composer above a native handle. Reserve the whole add-button
    // slot even before the usage ring arrives so the title never shifts.
    final leadingWidth = nativeChat
        ? AcpComposer.actionSize
        : AcpCardMetrics.leadingExtent;
    final leadingGap = nativeChat
        ? AcpComposer.fieldGap
        : AcpCardMetrics.leadingGap;
    final padding = nativeChat
        ? EdgeInsetsDirectional.only(
            start: kAcpMessageThreadPadding.left + AcpComposer.actionInset,
            end:
                kAcpMessageThreadPadding.right +
                AcpComposer.actionInset +
                (AcpComposer.actionSize - AcpCardMetrics.disclosureSize) / 2,
          )
        : EdgeInsets.symmetric(
            horizontal: kAcpMessageThreadPadding.left + AcpCardMetrics.inset,
          );
    final showArrangeAction = _expanded && (_arranging || _canArrangeWindows);
    final activeArtifactWindow = !_expanded && !_arranging
        ? _activeArtifactWindow()
        : null;
    final linkedArtifacts =
        activeArtifactWindow?.linkedArtifacts ?? const <WindowLinkedArtifact>[];
    final artifactSummary = LinkedArtifactsSummary.from(linkedArtifacts);

    Widget buildRow(AcpChatActivityChip? activityChip) => GestureDetector(
      key: const ValueKey('tmux-handle-bar'),
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: _toggleExpanded,
      child: SizedBox(
        height: _TmuxExpandableBar.handleHeight,
        child: Padding(
          padding: padding,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final hasActivity = activityChip != null && !_arranging;
              final fullArtifactWidth = artifactSummary == null
                  ? 0.0
                  : LinkedArtifactPill.measureWidth(
                      context,
                      artifactSummary,
                      compact: false,
                    );
              final compactArtifactWidth = artifactSummary == null
                  ? 0.0
                  : LinkedArtifactPill.measureWidth(
                      context,
                      artifactSummary,
                      compact: true,
                    );
              final trailingLayout = resolveTmuxHandleTrailingLayout(
                rowWidth: constraints.maxWidth,
                leadingWidth: leadingWidth,
                leadingGap: leadingGap,
                chevronExtent:
                    AcpCardMetrics.disclosureSize + FluttyTheme.spacingSm,
                hasActivity: hasActivity,
                activityNeedsInput: activityChip?.needsInput ?? false,
                hasArtifact: artifactSummary != null && !showArrangeAction,
                fullArtifactWidth: fullArtifactWidth,
                compactArtifactWidth: compactArtifactWidth,
              );
              final visibleTitle = trailingLayout.showActivity
                  ? presentation.titleWithoutStatus
                  : presentation.title;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Semantics(
                      container: true,
                      button: true,
                      toggled: _expanded,
                      onTap: _toggleExpanded,
                      label: 'tmux windows: ${presentation.label}',
                      hint: _expanded
                          ? 'Double tap to collapse the tmux window list'
                          : 'Double tap to show tmux windows',
                      child: Tooltip(
                        message: presentation.tooltip,
                        child: Row(
                          children: [
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                minWidth: leadingWidth,
                                minHeight: AcpCardMetrics.leadingExtent,
                              ),
                              child: Center(
                                widthFactor: 1,
                                heightFactor: 1,
                                child: presentation.icon,
                              ),
                            ),
                            SizedBox(width: leadingGap),
                            Expanded(
                              child: ExcludeSemantics(
                                child: Text(
                                  visibleTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: _handleTitleStyle(theme),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (trailingLayout.showActivity && activityChip != null) ...[
                    const SizedBox(width: FluttyTheme.spacingSm),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: trailingLayout.activityMaxWidth,
                      ),
                      child: _TmuxHandleActivityChip(
                        chip: activityChip,
                        onTap: () {
                          collapseIfExpanded();
                          activityChip.onTap();
                        },
                      ),
                    ),
                  ],
                  if (trailingLayout.showArtifact &&
                      activeArtifactWindow != null) ...[
                    SizedBox(
                      width: trailingLayout.showActivity
                          ? 4
                          : FluttyTheme.spacingSm,
                    ),
                    LinkedArtifactPill(
                      pillKey: const ValueKey('tmux-handle-artifact-pill'),
                      artifacts: linkedArtifacts,
                      compact: trailingLayout.compactArtifact,
                      surfaceColor: theme.colorScheme.surfaceContainerLow,
                      onOpenSheet: () =>
                          _openLinkedArtifactsForWindow(activeArtifactWindow),
                    ),
                  ],
                  if (showArrangeAction) ...[
                    const SizedBox(width: 4),
                    Center(
                      widthFactor: 1,
                      child: buildMuxArrangeHeaderButton(
                        theme,
                        arranging: _arranging,
                        onPressed: () =>
                            unawaited(_handleBottomBarArrangeTap()),
                        buttonKey: const ValueKey('mux-bar-arrange-button'),
                        compact: true,
                      ),
                    ),
                  ],
                  const SizedBox(width: FluttyTheme.spacingSm),
                  ExcludeSemantics(
                    child: Center(
                      widthFactor: 1,
                      child: AnimatedRotation(
                        duration: const Duration(milliseconds: 300),
                        turns: _expanded ? 0.5 : 0,
                        child: Icon(
                          Icons.expand_less,
                          size: AcpCardMetrics.disclosureSize,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );

    if (activityListenable == null) return buildRow(null);
    return ValueListenableBuilder<AcpChatActivityChip?>(
      valueListenable: activityListenable,
      builder: (_, chip, _) => buildRow(chip),
    );
  }

  Widget _buildSidebarHandle(ThemeData theme) {
    final presentation = _resolveHandlePresentation(theme);
    final showArrangeAction =
        _showsExpandedSidebarContent && (_arranging || _canArrangeWindows);
    final arrangeButton = showArrangeAction
        ? buildMuxArrangeHeaderButton(
            theme,
            arranging: _arranging,
            onPressed: _toggleArrangeMode,
            buttonKey: const ValueKey('mux-bar-arrange-button'),
            compact: true,
          )
        : null;

    if (widget.pinnedOpen) {
      return SizedBox(
        key: const ValueKey('tmux-handle-bar'),
        height: 56,
        width: double.infinity,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  label: 'tmux windows: ${presentation.label}',
                  child: ExcludeSemantics(
                    child: Row(
                      children: [
                        presentation.icon,
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            presentation.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _handleTitleStyle(theme),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (arrangeButton != null) ...[
                const SizedBox(width: 4),
                arrangeButton,
              ],
            ],
          ),
        ),
      );
    }

    if (!_showsExpandedSidebarContent) {
      return Semantics(
        button: true,
        toggled: _expanded,
        label: 'tmux windows: ${presentation.label}',
        hint: 'Double tap or drag right to show tmux windows',
        child: Tooltip(
          message: presentation.tooltip,
          child: GestureDetector(
            key: const ValueKey('tmux-handle-bar'),
            behavior: HitTestBehavior.opaque,
            onTap: _toggleExpanded,
            child: SizedBox(
              height: 56,
              width: double.infinity,
              child: Center(child: presentation.icon),
            ),
          ),
        ),
      );
    }

    return GestureDetector(
      key: const ValueKey('tmux-handle-bar'),
      behavior: HitTestBehavior.opaque,
      onTap: _toggleExpanded,
      child: SizedBox(
        height: 56,
        width: double.infinity,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  container: true,
                  button: true,
                  toggled: _expanded,
                  label: 'tmux windows: ${presentation.label}',
                  hint: 'Double tap or drag left to collapse the tmux window sidebar',
                  child: Tooltip(
                    message: presentation.tooltip,
                    child: SizedBox(
                      height: 56,
                      child: Row(
                        children: [
                          presentation.icon,
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              presentation.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _handleTitleStyle(theme),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (arrangeButton != null) ...[
                const SizedBox(width: 4),
                arrangeButton,
              ],
              const SizedBox(width: 8),
              ExcludeSemantics(
                child: Icon(
                  Icons.chevron_left,
                  size: 20,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHandleIcon(
    ThemeData theme,
    AgentLaunchTool? activeWindowTool, {
    required int? nativeWindowIndex,
    required AgentLaunchTool? nativeWindowTool,
  }) {
    final color = legibleColor(
      theme.colorScheme.primary,
      background: theme.colorScheme.surfaceContainerHighest,
    );
    Widget withUsage(
      Widget icon,
      AgentLaunchTool? tool, {
      double diameter = 28,
    }) {
      if (tool == null ||
          widget.activeMuxBackend != RemoteMuxBackend.monkeyMux) {
        return icon;
      }
      return AgentUsageRingIcon(
        key: ValueKey((widget.session, tool)),
        session: widget.session,
        tool: tool,
        modelProvider: nativeWindowIndex != null
            ? usageModelProviderForSession(_activeNativeAcpEntry)
            : activeTmuxWindow(_displayedWindows ?? const [])
                  ?.agentModelProvider,
        diameter: diameter,
        child: icon,
      );
    }

    if (nativeWindowIndex != null) {
      return withUsage(
        buildNativeAcpHandleIcon(theme: theme, tool: nativeWindowTool),
        nativeWindowTool,
        diameter: 32,
      );
    }
    if (activeWindowTool != null) {
      return withUsage(
        AgentToolIcon(tool: activeWindowTool, size: 16, color: color),
        activeWindowTool,
      );
    }
    if (widget.activeMuxBackend == RemoteMuxBackend.monkeyMux) {
      return ImageIcon(
        const AssetImage(_monkeyMuxHandleIconAsset),
        key: const ValueKey('monkeymux-handle-icon'),
        size: 16,
        color: color,
      );
    }
    return Icon(Icons.window_outlined, size: 16, color: color);
  }

  Widget _buildCollapsedSidebarWindowRail(ThemeData theme) {
    final displayedWindows = _displayedWindows;
    if (_isLoading) {
      return const Center(
        child: RepaintBoundary(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator.adaptive(strokeWidth: 2),
          ),
        ),
      );
    }

    final nativeEntries = _nativeAcpEntries;
    if ((displayedWindows == null || displayedWindows.isEmpty) &&
        nativeEntries.isEmpty) {
      return const SizedBox.shrink();
    }

    final partitions = partitionMuxWindows(
      displayedWindows ?? const <TmuxWindow>[],
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        children: [
          for (final window in partitions.pinned)
            _buildCollapsedSidebarWindowButton(theme, window),
          if (partitions.pinned.isNotEmpty && partitions.unpinned.isNotEmpty)
            const Padding(
              key: ValueKey('mux-sidebar-rail-pinned-divider'),
              padding: EdgeInsets.symmetric(horizontal: 14, vertical: 4),
              child: Divider(height: 1),
            ),
          for (final window in partitions.unpinned)
            _buildCollapsedSidebarWindowButton(theme, window),
          for (final entry in nativeEntries)
            _buildCollapsedNativeAcpButton(theme, entry),
          const SizedBox(height: 4),
          _buildCollapsedSidebarNewWindowButton(theme),
        ],
      ),
    );
  }

  Color _railTileFill(ColorScheme scheme, bool selected) => Color.alphaBlend(
    selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
    scheme.surfaceContainerHighest,
  );

  Widget _buildCollapsedSidebarTile(
    ThemeData theme, {
    required Key itemKey,
    required Key tapKey,
    required Key tileKey,
    required String tooltip,
    required bool isActive,
    required Color fill,
    required Widget Function(Color) centerIcon,
    required Widget indexBadge,
    required VoidCallback? onTap,
    required String semanticsLabel,
    BoxBorder? border,
    Widget? topLeftBadge,
    Widget? topRightBadge,
    TerminalProgress? progress,
    Key? progressKey,
    String? progressSemanticsLabel,
  }) {
    final target = muxNavigatorMinTouchTarget(theme.platform);
    final foreground = legibleColor(
      isActive
          ? theme.colorScheme.onPrimaryContainer
          : theme.colorScheme.onSurfaceVariant,
      background: fill,
    );
    final tile = InkWell(
      key: tapKey,
      customBorder: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
      ),
      onTap: onTap,
      child: KeyedSubtree(
        key: tileKey,
        child: Ink(
          width: target,
          height: target,
          decoration: BoxDecoration(
            color: fill,
            border: border,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Stack(
            clipBehavior: Clip.none,
            fit: StackFit.expand,
            alignment: Alignment.center,
            children: [
              Center(child: centerIcon(foreground)),
              if (topLeftBadge != null)
                Positioned(left: 2, top: 2, child: topLeftBadge),
              Positioned(right: 3, bottom: 3, child: indexBadge),
              ?topRightBadge,
              if (isActive)
                Positioned(
                  left: 1,
                  bottom: 4,
                  child: Icon(
                    Icons.check_rounded,
                    key: const ValueKey('mux-rail-selected'),
                    size: 12,
                    color: foreground,
                  ),
                ),
              if (progress != null)
                Positioned(
                  left: 5,
                  right: 19,
                  bottom: 1,
                  child: MuxWindowProgressIndicator(
                    key: progressKey,
                    progress: progress,
                    background: fill,
                    semanticsWindowLabel: progressSemanticsLabel,
                    compact: true,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    return Padding(
      key: itemKey,
      padding: const EdgeInsets.all(FluttyTheme.spacingXs),
      child: Tooltip(
        message: tooltip,
        excludeFromSemantics: true,
        child: Semantics(
          button: true,
          selected: isActive,
          label: semanticsLabel,
          child: tile,
        ),
      ),
    );
  }

  Widget _buildCollapsedSidebarWindowButton(
    ThemeData theme,
    TmuxWindow window,
  ) {
    final isActive = _isWindowShown(window);
    final windowTool = window.displayAgentTool;
    final presentation = _windowPresentation(window);
    final progress = presentation.progress;
    final title = presentation.actionTitle;
    final scheme = theme.colorScheme;
    final fill = _railTileFill(scheme, isActive);
    final identityColor = legibleColor(
      agentWindowIdentityColor(scheme, isActive: isActive),
      background: scheme.surfaceContainerHigh,
    );

    return _buildCollapsedSidebarTile(
      theme,
      itemKey: ValueKey('tmux-sidebar-window-item-${window.stableKey}'),
      tapKey: ValueKey('tmux-sidebar-window-tap-${window.stableKey}'),
      tileKey: ValueKey('tmux-sidebar-window-${window.index}'),
      tooltip: window.isPinned
          ? 'Switch to $title (pinned)'
          : 'Switch to $title',
      semanticsLabel: window.isPinned
          ? 'tmux window ${window.index}: $title, pinned'
          : 'tmux window ${window.index}: $title',
      isActive: isActive,
      border: window.hasAlert
          ? Border.all(color: theme.colorScheme.error, width: 2)
          : null,
      onTap: isActive
          ? null
          : () {
              unawaited(HapticFeedback.selectionClick());
              final targetKey = window.stableKey;
              setState(() {
                _pendingSelectedWindowKey = targetKey;
              });
              _startPendingSelectionTimer(targetKey);
              unawaited(
                widget.onAction(
                  window.isNativeAcp
                      ? _openNativeWindowAction(window)
                      : TmuxSwitchWindowAction(
                          window.index,
                          windowId: window.id,
                        ),
                ),
              );
            },
      fill: fill,
      centerIcon: (color) => AgentToolIcon(
        tool: windowTool,
        color: color,
        fallbackIcon: window.isNativeAcp
            ? Icons.smart_toy_outlined
            : Icons.terminal,
      ),
      topLeftBadge: window.isNativeAcp
          ? AcpNativeBadge(
              key: ValueKey('monkeymux-sidebar-native-${window.index}'),
              color: identityColor,
            )
          : null,
      indexBadge: _buildCollapsedSidebarWindowIndex(
        theme,
        window,
        isActive: isActive,
      ),
      topRightBadge: window.hasAlert
          ? Positioned(
              right: 2,
              top: 2,
              child: Icon(
                Icons.notifications_active,
                size: 14,
                color: legibleColor(scheme.error, background: fill),
              ),
            )
          : window.isPinned
          ? Positioned(
              right: 3,
              top: 3,
              child: Icon(
                Icons.push_pin,
                key: ValueKey('monkeymux-sidebar-pinned-${window.stableKey}'),
                size: 10,
                color: legibleColor(scheme.onSurfaceVariant, background: fill),
              ),
            )
          : null,
      progress: progress,
      progressKey: ValueKey('monkeymux-sidebar-progress-${window.index}'),
      progressSemanticsLabel: isActive
          ? null
          : 'MonkeyMux window ${window.index}: $title',
    );
  }

  Widget _buildCollapsedSidebarWindowIndex(
    ThemeData theme,
    TmuxWindow window, {
    required bool isActive,
  }) {
    final colorScheme = theme.colorScheme;
    return DecoratedBox(
      key: ValueKey('tmux-sidebar-window-index-${window.index}'),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        border: Border.all(
          color: theme.colorScheme.surfaceContainerHighest,
          width: 1.5,
        ),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: Text(
          '${window.index}',
          style: theme.textTheme.labelSmall?.copyWith(
            color: legibleColor(
              isActive ? colorScheme.onSurface : colorScheme.onSurfaceVariant,
              background: colorScheme.surfaceContainerHigh,
            ),
            fontSize: 10,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedSidebarNewWindowButton(ThemeData theme) => Builder(
    builder: (buttonContext) => Padding(
      padding: const EdgeInsets.all(FluttyTheme.spacingXs),
      child: Tooltip(
        message: 'New tmux window',
        child: InkWell(
          key: const ValueKey('tmux-sidebar-new-window'),
          customBorder: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          onTap: () =>
              unawaited(_showNewWindowPicker(anchorContext: buttonContext)),
          child: SizedBox(
            width: muxNavigatorMinTouchTarget(theme.platform),
            height: muxNavigatorMinTouchTarget(theme.platform),
            child: Icon(
              Icons.add_circle_outline,
              size: 22,
              color: legibleColor(
                theme.colorScheme.primary,
                background: theme.colorScheme.surfaceContainerHighest,
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _buildWindowList(ThemeData theme) {
    final displayedWindows = _displayedWindows;
    if (_isLoading) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(
          child: RepaintBoundary(
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator.adaptive(strokeWidth: 2),
            ),
          ),
        ),
      );
    }

    final nativeEntries = _nativeAcpEntries;
    final windows = displayedWindows ?? const <TmuxWindow>[];
    if (windows.isEmpty && nativeEntries.isEmpty) {
      return const SizedBox.shrink();
    }

    final bottomPadding = _isSidebar
        ? MediaQuery.paddingOf(context).bottom
        : 0.0;

    // Keep the same scroll position when the pin and drag controls appear.
    // At rest, eagerly mount the rows so keyboard navigation still reaches
    // any window in a short viewport.
    return CustomScrollView(
      key: const ValueKey('tmux-window-list'),
      slivers: [
        const SliverToBoxAdapter(child: Divider(height: 1)),
        if (_layoutError != null)
          SliverToBoxAdapter(
            child: buildMuxLayoutErrorBanner(
              theme,
              _layoutError!,
              horizontalPadding: 12,
            ),
          ),
        if (!_arranging)
          SliverToBoxAdapter(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ...buildMuxServerWindowColumnChildren(
                  theme: theme,
                  windows: windows,
                  rowBuilder:
                      (
                        window, {
                        required partitionPosition,
                        required partitionLength,
                        required canMoveEarlier,
                        required canMoveLater,
                      }) => _buildWindowTile(
                        theme,
                        window,
                        partitionPosition: partitionPosition,
                        partitionLength: partitionLength,
                        canMoveEarlier: canMoveEarlier,
                        canMoveLater: canMoveLater,
                      ),
                ),
              ],
            ),
          )
        else
          ...buildMuxServerWindowSlivers(
            theme: theme,
            windows: windows,
            arranging: true,
            rowBuilder:
                (
                  window, {
                  required reorderIndex,
                  required partitionPosition,
                  required partitionLength,
                  required canMoveEarlier,
                  required canMoveLater,
                }) => _buildWindowTile(
                  theme,
                  window,
                  reorderIndex: reorderIndex,
                  partitionPosition: partitionPosition,
                  partitionLength: partitionLength,
                  canMoveEarlier: canMoveEarlier,
                  canMoveLater: canMoveLater,
                ),
            onReorderStart: _reorderCoordinator.onReorderStart,
            onReorder:
                (
                  partition, {
                  required isPinned,
                  required oldIndex,
                  required newIndex,
                }) => unawaited(
                  _handlePartitionReorder(
                    partition,
                    isPinned: isPinned,
                    oldIndex: oldIndex,
                    newIndex: newIndex,
                  ),
                ),
          ),

        if (nativeEntries.isNotEmpty)
          SliverToBoxAdapter(
            key: const ValueKey('mux-bar-native-rows'),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final entry in nativeEntries)
                  _buildNativeAcpTile(theme, entry),
              ],
            ),
          ),
        SliverToBoxAdapter(
          key: const ValueKey('mux-bar-footer'),
          child: buildMuxWindowFooter(
            theme: theme,
            windows: windows,
            arranging: _arranging,
            horizontalPadding: 12,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Divider(height: 1),
                ListTile(
                  dense: true,
                  visualDensity: _denseTileVisualDensity,
                  minTileHeight: _actionTileHeight(theme),
                  contentPadding: _denseTilePadding,
                  horizontalTitleGap: 12,
                  minLeadingWidth: 20,
                  leading: Icon(
                    Icons.add_circle_outline,
                    color: theme.colorScheme.primary,
                    size: 18,
                  ),
                  title: const Text('New window'),
                  onTap: () {
                    _collapseOverlayAfterSelection();
                    unawaited(_showNewWindowPicker());
                  },
                ),
                if (widget.isProUser) ...[
                  const Divider(height: 1),
                  _buildSessionsSection(theme),
                ],
              ],
            ),
          ),
        ),
        if (bottomPadding > 0)
          SliverToBoxAdapter(
            child: SizedBox(
              key: const ValueKey('tmux-window-bottom-inset'),
              height: bottomPadding,
            ),
          ),
      ],
    );
  }

  double _actionTileHeight(ThemeData theme) =>
      muxNavigatorMinTouchTarget(theme.platform);

  Widget _buildSessionsSection(ThemeData theme) => MuxRecentSessionsSection(
    session: widget.session,
    tmuxSessionName: widget.tmuxSessionName,
    remoteMuxBackend: widget.activeMuxBackend,
    scopeWorkingDirectory: _resolveRecentSessionScopeWorkingDirectory(),
    liveWindows: _windows ?? const [],
    isProUser: widget.isProUser,
    startClisInYoloMode: widget.startClisInYoloMode,
    preferredTool: _preferredLaunchTool,
    activeNativeAcpSessionKey: widget.activeNativeAcpSessionKey,
    acpSessionManager: widget.activeMuxBackend == RemoteMuxBackend.monkeyMux
        ? widget.ref.read(acpSessionManagerProvider)
        : null,
    loadModePreference: _loadAgentWindowModePreference,
    inBar: true,
    onAction: (action) {
      _collapseOverlayAfterSelection();
      unawaited(widget.onAction(action));
    },
    headerBuilder: (context, toggle, {required expanded}) => ListTile(
      dense: true,
      visualDensity: _denseTileVisualDensity,
      minTileHeight: _actionTileHeight(theme),
      contentPadding: _denseTilePadding,
      horizontalTitleGap: 12,
      minLeadingWidth: 18,
      leading: Icon(
        Icons.smart_toy_outlined,
        size: 16,
        color: theme.colorScheme.onSurfaceVariant,
      ),
      title: const Text('AI Sessions'),
      trailing: Icon(
        expanded ? Icons.expand_less : Icons.expand_more,
        size: 16,
        color: theme.colorScheme.onSurfaceVariant,
      ),
      onTap: toggle,
    ),
  );

  Widget _buildCollapsedNativeAcpButton(
    ThemeData theme,
    AcpSessionState entry,
  ) {
    final key = entry.key;
    final windowIndex = _nativeAcpWindowIndex(entry);
    final agentTool = agentToolForBuiltinAcpProviderId(key.providerId);
    final isActive = _isSessionShown(key);
    final activity = acpSessionActivityDisplay(entry);
    final scheme = theme.colorScheme;
    final fill = _railTileFill(scheme, isActive);
    final identityColor = legibleColor(
      agentWindowIdentityColor(scheme, isActive: isActive),
      background: scheme.surfaceContainerHigh,
    );
    final activityColor = acpStatusColor(
      scheme,
      activity.tone,
      background: fill,
    );
    final progress = acpActivityTerminalProgress(activity);
    final displayTitle = _projection.sessionTitle(entry);
    return _buildCollapsedSidebarTile(
      theme,
      itemKey: ValueKey('monkeymux-sidebar-acp-item-${key.value}'),
      tapKey: ValueKey('monkeymux-sidebar-acp-tap-${key.value}'),
      tileKey: ValueKey('monkeymux-sidebar-acp-${key.value}'),
      tooltip: 'Open $displayTitle',
      semanticsLabel: 'Native chat $windowIndex: $displayTitle',
      isActive: isActive,
      onTap: () {
        unawaited(HapticFeedback.selectionClick());
        unawaited(widget.onAction(TmuxOpenAcpSessionAction(key)));
      },
      fill: fill,
      centerIcon: (color) =>
          AgentToolIcon(tool: agentTool, size: 22, color: color),
      topLeftBadge: AcpNativeBadge(
        key: ValueKey('monkeymux-sidebar-acp-native-${key.value}'),
        color: identityColor,
      ),
      indexBadge: DecoratedBox(
        key: ValueKey('monkeymux-sidebar-acp-index-${key.value}'),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHigh,
          border: Border.all(
            color: theme.colorScheme.surfaceContainerHighest,
            width: 1.5,
          ),
          borderRadius: BorderRadius.circular(999),
        ),
        child: SizedBox(
          width: 18,
          height: 15,
          child: Center(
            child: Text(
              '$windowIndex',
              style: theme.textTheme.labelSmall?.copyWith(
                color: identityColor,
                fontSize: 9,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      ),
      topRightBadge: activity.isReady
          ? null
          : Positioned(
              right: 3,
              top: 3,
              child: Icon(activity.icon, size: 11, color: activityColor),
            ),
      progress: progress,
      progressKey: ValueKey('monkeymux-sidebar-acp-progress-${key.value}'),
      progressSemanticsLabel: 'Native agent window: $displayTitle',
    );
  }

  Widget _buildNativeAcpTile(ThemeData theme, AcpSessionState session) =>
      MuxWindowRow(
        key: ValueKey(('native-session', session.key)),
        inBar: true,
        comfortable: widget.pinnedOpen,
        arranging: _arranging,
        presentation: MuxWindowPresentation.session(
          session,
          index: _nativeAcpWindowIndex(session),
          folder: _projection.folderLabels[session.key],
          isActive: _isSessionShown(session.key),
        ),
        onClose: () => unawaited(
          _confirmCloseNativeAcpSession(
            session.key,
            _projection.sessionTitle(session),
          ),
        ),
        onTap: () {
          unawaited(HapticFeedback.selectionClick());
          unawaited(widget.onAction(TmuxOpenAcpSessionAction(session.key)));
        },
      );

  Future<void> _confirmCloseNativeAcpSession(
    AcpSessionKey key,
    String title,
  ) async {
    final confirmed = await confirmMuxWindowClose(
      context: context,
      ref: widget.ref,
      title: title,
    );
    if (!mounted || !confirmed) {
      return;
    }
    await widget.onAction(TmuxCloseAcpSessionAction(key));
  }

  MuxWindowPresentation _windowPresentation(TmuxWindow window) {
    final session = _sessionForNativeWindow(window);
    return MuxWindowPresentation.window(
      window,
      session: session,
      folder: _projection.folderLabels[session?.key],
      isActive: _isWindowShown(window),
      showProgress: widget.activeMuxBackend == RemoteMuxBackend.monkeyMux,
      fallbackTitle: _recentNativeWindowTitle(window),
    );
  }

  Future<void> _confirmCloseWindow(TmuxWindow window) async {
    final title = _windowPresentation(window).actionTitle;
    final confirmed = await confirmMuxWindowClose(
      context: context,
      ref: widget.ref,
      title: title,
      isPinned: window.isPinned,
    );
    if (!mounted || !confirmed) {
      return;
    }
    final closeKey = window.stableKey;
    setState(() {
      _closingWindowKeys.add(closeKey);
      if (_pendingSelectedWindowKey == closeKey) {
        _pendingSelectedWindowKey = null;
        _pendingSelectionTimer?.cancel();
        _pendingSelectionTimer = null;
      }
    });
    try {
      await widget.onAction(
        TmuxCloseWindowAction(window.index, windowId: window.id),
      );
    } on Object {
      if (mounted) {
        setState(() => _closingWindowKeys.remove(closeKey));
      }
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _closingWindowKeys.remove(closeKey);
      _windows = _windows
          ?.where((candidate) => candidate.stableKey != closeKey)
          .toList();
    });
  }

  Widget _buildWindowTile(
    ThemeData theme,
    TmuxWindow window, {
    int? reorderIndex,
    int? partitionPosition,
    int? partitionLength,
    bool canMoveEarlier = false,
    bool canMoveLater = false,
  }) {
    final isActive = _isWindowShown(window);
    final hasWindowId = window.id != null && window.id!.trim().isNotEmpty;
    final canEdit = _canEditLayout && hasWindowId;
    final nativeSession = _sessionForNativeWindow(window);
    final isMonkeyMux = widget.activeMuxBackend == RemoteMuxBackend.monkeyMux;
    final muxService = widget.remoteMultiplexerService is MonkeyMuxService
        ? widget.remoteMultiplexerService as MonkeyMuxService
        : null;
    final serverSupportsPromoteDemote =
        isMonkeyMux &&
        muxService != null &&
        muxService.supportsWindowPromoteDemote(
          widget.session,
          widget.tmuxSessionName,
        );
    final promoteEligibility = evaluateTerminalPromoteEligibility(
      window: window,
      isMonkeyMux: isMonkeyMux,
      serverSupportsPromoteDemote: serverSupportsPromoteDemote,
    );
    final demoteEligibility = evaluateTerminalDemoteEligibility(
      window: window,
      session: nativeSession,
      isMonkeyMux: isMonkeyMux,
      serverSupportsPromoteDemote: serverSupportsPromoteDemote,
    );
    return MuxWindowRow(
      key: muxWindowRowKey(window),
      inBar: true,
      comfortable: widget.pinnedOpen,
      arranging: _arranging,
      canEditLayout: canEdit,
      reorderIndex: reorderIndex,
      partitionPosition: partitionPosition,
      partitionLength: partitionLength,
      canMoveEarlier: canEdit && canMoveEarlier,
      canMoveLater: canEdit && canMoveLater,
      onTogglePin: canEdit ? () => unawaited(_togglePinWindow(window)) : null,
      onMoveEarlier: canEdit && canMoveEarlier
          ? () => unawaited(_moveWindowAdjacent(window, delta: -1))
          : null,
      onMoveLater: canEdit && canMoveLater
          ? () => unawaited(_moveWindowAdjacent(window, delta: 1))
          : null,
      onEnterArrange: _canArrangeWindows
          ? () => unawaited(
              _isSidebar
                  ? Future<void>.sync(_toggleArrangeMode)
                  : _handleBottomBarArrangeTap(),
            )
          : null,
      promoteEligibility: promoteEligibility,
      onPromoteToNativeChat: promoteEligibility.canPromote
          ? () {
              _collapseOverlayAfterSelection();
              unawaited(widget.onAction(TmuxPromoteWindowToAcpAction(window)));
            }
          : null,
      demoteEligibility: demoteEligibility,
      onDropToTerminal: demoteEligibility.canDemote
          ? () {
              _collapseOverlayAfterSelection();
              unawaited(
                widget.onAction(
                  TmuxDemoteAcpWindowToTerminalAction(
                    window,
                    session: nativeSession,
                  ),
                ),
              );
            }
          : null,
      onOpenLinkedArtifacts: window.linkedArtifacts.isNotEmpty
          ? () => _openLinkedArtifactsForWindow(window)
          : null,
      presentation: _windowPresentation(window),
      onClose: () => unawaited(_confirmCloseWindow(window)),
      onTap: isActive
          ? () {
              if (_isSidebar) {
                widget.onSidebarSelectionComplete?.call();
              } else {
                _collapseOverlayAfterSelection();
              }
            }
          : () {
              unawaited(HapticFeedback.selectionClick());
              final targetKey = window.stableKey;
              final shouldCollapse = !_isSidebar && _expanded;
              setState(() {
                _pendingSelectedWindowKey = targetKey;
                if (shouldCollapse) {
                  _expanded = false;
                }
              });
              if (shouldCollapse) {
                widget.onExpandedChanged(false, userInitiated: false);
              }
              _startPendingSelectionTimer(targetKey);
              unawaited(
                widget.onAction(
                  window.isNativeAcp
                      ? _openNativeWindowAction(window)
                      : TmuxSwitchWindowAction(
                          window.index,
                          windowId: window.id,
                        ),
                ),
              );
            },
    );
  }
}

/// Compact ongoing-activity pill tucked inside the collapsed MonkeyMux bottom
/// handle bar so live work stays one tap away without stacking a separate bar
/// above the chat composer.
class _TmuxHandleActivityChip extends StatelessWidget {
  const _TmuxHandleActivityChip({required this.chip, required this.onTap});

  final AcpChatActivityChip chip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final fill = chip.needsInput
        ? scheme.errorContainer
        : chip.muted
        ? scheme.surfaceContainerLow
        : Color.alphaBlend(
            scheme.primary.withValues(alpha: isDark ? 0.14 : 0.09),
            scheme.surfaceContainerLow,
          );
    final borderColor = chip.needsInput
        ? scheme.error.withValues(alpha: 0.45)
        : chip.muted
        ? scheme.outlineVariant
        : Color.alphaBlend(
            scheme.primary.withValues(alpha: isDark ? 0.30 : 0.24),
            scheme.outlineVariant,
          );
    final iconColor = chip.needsInput
        ? scheme.onErrorContainer
        : chip.muted
        ? legibleColor(scheme.onSurfaceVariant, background: fill)
        : legibleColor(scheme.primary, background: fill);
    final textColor = chip.needsInput
        ? scheme.onErrorContainer
        : chip.muted
        ? legibleColor(scheme.onSurfaceVariant, background: fill)
        : scheme.onSurface;
    final summaryText = chip.plainText;
    final labelStyle = (theme.textTheme.labelMedium ?? const TextStyle())
        .copyWith(fontSize: 12, fontWeight: FontWeight.w600, color: textColor);
    final monoStyle = FluttyTheme.monoStyle.copyWith(
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
      color: textColor,
    );

    return Semantics(
      container: true,
      button: true,
      onTap: onTap,
      label: 'Ongoing activity: $summaryText',
      hint: 'Show active tasks and subagents',
      child: ExcludeSemantics(
        child: Tooltip(
          message: 'Show ongoing activity: $summaryText',
          child: GestureDetector(
            key: const ValueKey('tmux-handle-activity-chip'),
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: SizedBox(
              height: _TmuxExpandableBar.handleHeight,
              child: Center(
                widthFactor: 1,
                child: Material(
                  color: fill,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                    side: BorderSide(color: borderColor),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onTap,
                    borderRadius: BorderRadius.circular(999),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(chip.icon, size: 14, color: iconColor),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text.rich(
                              buildAcpActivitySummarySpan(
                                label: chip.label,
                                counter: chip.counter,
                                counterLeads: chip.counterLeads,
                                labelStyle: labelStyle,
                                monoStyle: monoStyle,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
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
