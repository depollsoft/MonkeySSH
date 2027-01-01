/// Full-screen ACP agent chat.
///
/// A single conversation surface on mobile (with an app-bar session switcher)
/// and a persistent session rail plus conversation pane on wide layouts. It
/// watches the multi-host [AcpSessionManager], reconnects recent/detached
/// sessions on open, renders the live/replay timeline with auto-scroll that
/// respects the user's scroll position, and hosts the composer, permission
/// surface, and configuration controls.
///
/// The screen is a pure function of its opaque route identifiers; it never
/// persists or logs transcript content.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_active_model.dart';
import '../../domain/models/acp_agent_config_preferences.dart';
import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_authentication.dart';
import '../../domain/models/acp_background_work.dart'
    show AcpBackgroundWatchKind;
import '../../domain/models/acp_composer_draft.dart';
import '../../domain/models/acp_content.dart'
    show AcpContentBlock, AcpTextContent;
import '../../domain/models/acp_handoff.dart';
import '../../domain/models/acp_native_preview.dart';
import '../../domain/models/acp_permission_policy.dart';
import '../../domain/models/acp_protocol.dart'
    show AcpAuthState, AcpSteeringOutcome;
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_activity.dart';
import '../../domain/models/acp_session_cursors.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_terminal_display.dart';
import '../../domain/models/acp_timeline.dart' as domain;
import '../../domain/models/acp_updates.dart';
import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/agent_outdated_restart.dart';
import '../../domain/models/mcp_ui.dart' show McpUiResourcePayload;
import '../../domain/models/terminal_theme.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/models/window_linked_artifact.dart';
import '../../domain/services/acp_attachment_service.dart';
import '../../domain/services/acp_composer_draft_store.dart';
import '../../domain/services/acp_handoff_service.dart';
import '../../domain/services/acp_pending_draft_service.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/agent_session_discovery_service.dart';
import '../../domain/services/git_working_tree_service.dart';
import '../../domain/services/hidden_agent_tools.dart';
import '../../domain/services/host_cli_launch_preferences_service.dart';
import '../../domain/services/local_notification_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/user_engagement.dart';
import '../controllers/acp_chat_actions_controller.dart';
import '../controllers/acp_chat_history.dart';
import '../controllers/acp_composer_controller.dart';
import '../controllers/acp_composer_draft_persistence.dart';
import '../controllers/acp_inline_terminal_controller.dart';
import '../controllers/acp_open_chats.dart';
import '../controllers/acp_remote_image_cache.dart';
import '../controllers/acp_sftp_client_cache.dart';
import '../controllers/acp_transcript_search_controller.dart';
import '../controllers/acp_unread_tracker.dart';
import '../controllers/system_keyboard_visibility_controller.dart';
import '../models/acp_attachment_picker_adapters.dart';
import '../models/acp_fork_points.dart';
import '../models/acp_ongoing_activity.dart';
import '../models/acp_provider_chat_adapter.dart';
import '../models/acp_request_focus.dart';
import '../models/acp_resumable_sessions.dart';
import '../models/acp_select_choice_groups.dart';
import '../models/acp_subagent_presentation.dart';
import '../models/acp_task_board.dart';
import '../models/acp_timeline.dart' as ui;
import '../models/acp_timeline_mapper.dart';
import '../models/acp_transcript_markdown.dart';
import '../models/acp_unread.dart';
import '../providers/entity_list_providers.dart';
import '../providers/push_page_focus.dart';
import '../shortcuts/app_shortcut_scope.dart';
import '../shortcuts/app_shortcuts.dart';
import '../widgets/acp_agent_work_sheet.dart';
import '../widgets/acp_auth_accounts.dart';
import '../widgets/acp_auth_method_sheet.dart';
import '../widgets/acp_chat_typography.dart';
import '../widgets/acp_composer.dart';
import '../widgets/acp_concurrency_choice.dart';
import '../widgets/acp_config_option_controls.dart';
import '../widgets/acp_connection_support.dart';
import '../widgets/acp_elicitation_surface.dart';
import '../widgets/acp_entry_actions.dart';
import '../widgets/acp_floating_surface.dart';
import '../widgets/acp_inline_image.dart';
import '../widgets/acp_inline_terminal.dart';
import '../widgets/acp_launch_routes.dart';
import '../widgets/acp_markdown_paths.dart';
import '../widgets/acp_mcp_app_actions.dart';
import '../widgets/acp_mcp_app_card.dart';
import '../widgets/acp_message_thread.dart';
import '../widgets/acp_model_providers_sheet.dart';
import '../widgets/acp_native_starting_view.dart';
import '../widgets/acp_new_session_sheet.dart';
import '../widgets/acp_ongoing_activity_bar.dart';
import '../widgets/acp_permission_surface.dart';
import '../widgets/acp_prompt_suggestions_bar.dart';
import '../widgets/acp_quota_sheet.dart';
import '../widgets/acp_rename_session_dialog.dart';
import '../widgets/acp_resource_text_sheet.dart';
import '../widgets/acp_session_presentation.dart';
import '../widgets/acp_session_switcher.dart';
import '../widgets/acp_side_chat_sheet.dart';
import '../widgets/acp_status_entry.dart';
import '../widgets/acp_subagent_controls.dart';
import '../widgets/acp_subagent_window.dart';
import '../widgets/acp_terminal_output.dart';
import '../widgets/acp_tool_chrome.dart'
    show AcpCardLeading, AcpCardMetrics, AcpToolExpandTransition;
import '../widgets/acp_transcript_export_sheet.dart';
import '../widgets/acp_transcript_search_bar.dart';
import '../widgets/acp_unread_digest_bar.dart';
import '../widgets/acp_usage_reset_banner.dart';
import '../widgets/acp_writer_lease_banner.dart';
import '../widgets/agent_outdated_restart_banner.dart';
import '../widgets/ai_session_picker.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/cursor_block.dart';
import '../widgets/delete_confirmation_dialog.dart';
import '../widgets/display_fold.dart';
import '../widgets/image_viewer_screen.dart';
import '../widgets/incoming_share.dart';
import '../widgets/keyboard_toolbar.dart';
import '../widgets/linked_artifact_floating_bar.dart';
import '../widgets/linked_artifact_icon.dart';
import '../widgets/linked_artifacts_sheet.dart';
import '../widgets/scroll_edge_fade.dart';
import '../widgets/system_vertical_bar.dart';
import '../widgets/terminal_menu_style.dart';
import '../widgets/terminal_overlay_focus.dart';
import '../widgets/terminal_pinch_zoom_gesture_handler.dart';
import '../widgets/terminal_text_style.dart';
import '../widgets/tmux_window_navigator.dart'
    show builtinNativeAcpProvidersByTool;
import '../widgets/widget_memo.dart';
import '../widgets/working_tree_changes_sheet.dart';
import 'acp_quick_selectors.dart';
import 'sftp_screen.dart';

/// Builds the attachment picker actions for a chat session. Overridable in
/// tests so the composer can be exercised without platform pickers.
typedef AcpChatAttachmentActionsBuilder = AcpComposerAttachmentActions Function(
  int hostId,
  int? connectionId,
);

/// Receives a connection-card preview together with its originating session.
typedef AcpChatPreviewChanged = void Function(
  AcpSessionKey sessionKey,
  String? preview,
);

/// Receives a role-aware native preview together with its originating session.
typedef AcpChatNativePreviewChanged = void Function(
  AcpSessionKey sessionKey,
  AcpNativePreviewSnapshot? preview,
);

/// Session-owned conversation scroll state retained across embedded remounts.
@immutable
class AcpChatScrollState {
  /// Creates a retained transcript position.
  const AcpChatScrollState({
    required this.offset,
    required this.autoScroll,
    this.targetAtTop = false,
    this.anchor,
    this.expandedActivities = const <String>{},
  });

  /// Scroll offset in a transcript that starts at [anchor]: how much of that
  /// row is above the viewport.
  final double offset;

  /// Whether new output should continue following the bottom.
  final bool autoScroll;

  /// Whether the transcript had placed a target (a search match, a prompt,
  /// the unread divider, the first message) at its top, so a resize keeps
  /// the top rather than the newest lines.
  final bool targetAtTop;

  /// The topmost row on screen.
  final AcpThreadScrollAnchor? anchor;

  /// Activity and large-prompt disclosure keys expanded when this state was
  /// recorded, so restoring [offset] lays out the same rows.
  final Set<String> expandedActivities;
}

/// Receives retained scroll state together with its originating session.
typedef AcpChatScrollChanged = void Function(
  AcpSessionKey sessionKey,
  AcpChatScrollState state,
);

/// Wide-layout breakpoint for the session rail.
const double kAgentChatWideBreakpoint = 840;

/// Height of the chat below which the composer folds away while the search
/// field has focus: a phone with its keyboard up, where both would leave the
/// transcript a sliver.
const double kAgentChatSearchFoldsComposerBelow = 520;

/// Height of the chat below which the search bar folds away while the
/// composer has focus: a phone in landscape with its keyboard up, where the
/// two do not fit together.
const double kAgentChatComposerFoldsSearchBelow = 300;

/// Target clearance from the bottom screen edge to the floating bottom card
/// surface on home-indicator and gesture-bar displays.
///
/// Clears the iOS home indicator (8–13 px from the bottom edge) and Android's
/// gesture pill (~10 dp from the bottom) with comfortable breathing room while
/// pulling the floating dock close to the bottom of the display.
const double _kFloatingGestureBarBottomClearance = FluttyTheme.spacingMd;

/// Upper bound of standard home-indicator / gesture-bar safe-area insets
/// (Face ID iPhone / iPhone Duo = 34 px, landscape iPhone = 21 px, iPad =
/// 20 px, Android gesture navigation = 16–24 dp).
const double _kFloatingGestureBarMaxInset = 36;

/// Resolves the bottom [SafeArea] inset reserved beneath the floating chat dock
/// when the dock itself already adds [dockBottomPadding] below its bottom card.
///
/// On iOS home-indicator screens and Android gesture-navigation screens, adding
/// the full system bottom safe area on top of the composer's margin leaves a
/// wide empty gap (42 px on Face ID iPhones). Trimming the excess air pulls the
/// floating controls near the bottom edge (16 px total clearance) while
/// staying clear of the home/gesture bar, riding smoothly with the keyboard
/// during reveal/dismissal, and keeping full clearance above Android's opaque
/// 3-button navigation bar.
@visibleForTesting
double resolveFloatingChatBottomSafeInset(
  MediaQueryData mediaQuery, {
  required TargetPlatform platform,
  double dockBottomPadding = FluttyTheme.spacingSm,
}) {
  final safeBottom = mediaQuery.padding.bottom;
  if (safeBottom <= 0) return 0;
  final fullBottom = math.max(mediaQuery.viewPadding.bottom, safeBottom);

  final isIosHomeIndicator = platform == TargetPlatform.iOS;
  // Gesture navigation reserves back-swipe zones down both sides and a
  // button bar reserves none. Without them a short bottom inset may be a
  // compact button bar, which the dock has to stay clear of.
  final gestureInsets = mediaQuery.systemGestureInsets;
  final isAndroidGestureBar =
      platform == TargetPlatform.android &&
      (gestureInsets.left > 0 || gestureInsets.right > 0) &&
      fullBottom <= _kFloatingGestureBarMaxInset;
  // Android tablets can put the gesture pill above the phone's 16 dp
  // clearance. Respect the reported inset there, including during IME motion.
  if (!isIosHomeIndicator &&
      (!isAndroidGestureBar || mediaQuery.size.shortestSide >= 600)) {
    return safeBottom;
  }

  const maxTrim = 34 - _kFloatingGestureBarBottomClearance;
  final baseTarget = fullBottom <= _kFloatingGestureBarMaxInset
      ? math.min(fullBottom, _kFloatingGestureBarBottomClearance)
      : fullBottom - maxTrim;
  final trim = math.max(0, fullBottom - baseTarget);
  final remaining = math.max(0, safeBottom - trim);
  return math.max(0, remaining - dockBottomPadding);
}

/// Clamps native agent text to the same supported range as terminal text.
double clampAgentChatFontSize(num size) => clampFontSize(size);

/// Full-screen agent chat for one ACP session.
class AgentChatScreen extends ConsumerStatefulWidget {
  /// Creates an agent chat screen from its opaque session identifiers.
  const AgentChatScreen({
    required this.hostId,
    required this.providerId,
    required this.bridgeId,
    required this.acpSessionId,
    this.workingTreeDirectory,
    this.workingTreeDirectories = const <String>[],
    this.attachmentActionsBuilder,
    this.composerFocusController,
    this.embedded = false,
    this.connectionId,
    this.connectOnMount = true,
    this.initialShare,
    this.preferredFontSize,
    this.preferredFontFamily,
    this.preferredTerminalTheme,
    this.inlineTerminalStarter,
    this.onFontSizeCommitted,
    this.onExitEmbedded,
    this.onEmbeddedSetupRemoved,
    this.onSessionChanged,
    this.onSessionRekeyed,
    this.onPreviewChanged,
    this.onNativePreviewChanged,
    this.deferPreview,
    this.initialScrollState,
    this.initialRequest,
    this.onScrollChanged,
    this.chatActions,
    this.hostsActivityInBottomBar = false,
    this.suppressStatusBanner = false,
    this.reattaching = false,
    this.linkedArtifacts,
    this.onOpenLinkedArtifacts,
    this.onOpenLinkedArtifactFile,
    super.key,
  });

  /// Saved host identifier.
  final int hostId;

  /// ACP provider identifier.
  final String providerId;

  /// Opaque remote bridge identifier.
  final String bridgeId;

  /// Remote ACP session identifier.
  final String acpSessionId;

  /// Primary active git worktree directory reported for this window, if any.
  final String? workingTreeDirectory;

  /// All active git worktree directories reported for this window, most recent
  /// first.
  final List<String> workingTreeDirectories;

  /// Pending card selected in Connections, if it still exists.
  final AcpRequestFocus? initialRequest;

  /// Optional attachment picker override for tests.
  final AcpChatAttachmentActionsBuilder? attachmentActionsBuilder;

  /// Lets the containing terminal shell control the native composer keyboard.
  final AcpComposerFocusController? composerFocusController;

  /// Originating SSH connection for an embedded chat.
  final int? connectionId;

  /// Whether the conversation replaces a terminal viewport inside its shell.
  final bool embedded;

  /// Whether this view owns reconnecting a session absent from manager state.
  ///
  /// The terminal shell disables this while it already owns the same reconnect
  /// future, avoiding a duplicate attempt during an immediate native handoff.
  final bool connectOnMount;

  /// Owns only the automatic reconnect on first opening this share target.
  final ShareReconnect? initialShare;

  /// Terminal/session font size used by the embedded conversation.
  final double? preferredFontSize;

  /// Terminal/host font family used by the embedded conversation.
  final String? preferredFontFamily;

  /// Active terminal color palette used by inline miniature terminals.
  final TerminalThemeData? preferredTerminalTheme;

  /// Optional inline `!` terminal process starter override for tests.
  final AcpInlineTerminalProcessStarter? inlineTerminalStarter;

  /// Persists a font size committed by a completed pinch gesture.
  final ValueChanged<double>? onFontSizeCommitted;

  /// Returns an embedded conversation to the terminal viewport.
  final VoidCallback? onExitEmbedded;

  /// Reports that an embedded session was removed while its setup was active.
  final VoidCallback? onEmbeddedSetupRemoved;

  /// Replaces the active embedded conversation after a fork.
  final ValueChanged<AcpSessionKey>? onSessionChanged;

  /// Reports that this view now shows its session under another key: the
  /// one a new session's setup gave it, or a fresh start after its setup
  /// failed. The view stays the same, with its draft and keyboard.
  final void Function(AcpSessionKey from, AcpSessionKey to)? onSessionRekeyed;

  /// Publishes a bounded conversation preview for connection cards.
  final AcpChatPreviewChanged? onPreviewChanged;

  /// Publishes a bounded role-aware preview for connection cards.
  final AcpChatNativePreviewChanged? onNativePreviewChanged;

  /// Takes previews to build only when somebody looks. Returns false when a
  /// card shows them now, so [onPreviewChanged] and [onNativePreviewChanged]
  /// must be called.
  final bool Function(AcpSessionKey sessionKey, AcpPreviewBuilder preview)?
  deferPreview;

  /// Retained transcript position for an embedded session remount.
  final AcpChatScrollState? initialScrollState;

  /// Persists transcript position for the containing terminal session.
  final AcpChatScrollChanged? onScrollChanged;

  /// Lets an embedding shell open transcript search and export, which this
  /// view otherwise offers from its own app bar.
  final AcpChatActionsController? chatActions;

  /// Whether the containing bottom mux handle bar renders the compact
  /// ongoing-activity chip so this view omits its stacked activity card.
  final bool hostsActivityInBottomBar;

  /// Whether the enclosing terminal shell is already showing a connection
  /// issue overlay and this chat should hide its own duplicate status banner.
  final bool suppressStatusBanner;

  /// Whether the enclosing terminal shell is about to reattach this chat, so
  /// a detached one has nothing to ask of the user.
  final bool reattaching;

  /// Linked artifacts provided by an embedding shell (e.g. [TerminalScreen]).
  /// When null on a standalone chat, artifacts are synced directly from
  /// [MonkeyMuxService].
  final List<WindowLinkedArtifact>? linkedArtifacts;

  /// Opens the linked-artifacts sheet for an embedded chat.
  final VoidCallback? onOpenLinkedArtifacts;

  /// Opens a remote-host `file` artifact in the SFTP viewer for an embedded
  /// chat. When null, falls back to [_openRemotePath].
  final LinkedArtifactFileOpener? onOpenLinkedArtifactFile;

  @override
  ConsumerState<AgentChatScreen> createState() => _AgentChatScreenState();
}

class _AgentChatScreenState extends ConsumerState<AgentChatScreen>
    with WidgetsBindingObserver {
  late AcpSessionKey _key;
  late final AcpOpenChats _openChats;
  late final AcpInlineTerminalRegistry _inlineTerminals;
  late final ValueListenable<int> _returnedPrompts;
  var _retryingSetup = false;
  var _refreshingAuth = false;
  late final AcpComposerController _composer;
  late final AcpComposerDraftPersistence _draftPersistence;
  late final ScrollController _scroll;

  late bool _autoScroll;
  late bool _awayFromLatest;
  late AcpChatScrollState? _retainedScroll = widget.initialScrollState;
  late bool _targetAtTop = _retainedScroll?.targetAtTop ?? false;
  late AcpThreadScrollAnchor? _scrollAnchor = _retainedScroll?.anchor;
  late double _scrollOffset = _retainedScroll?.offset ?? 0;
  late Set<String> _expandedActivities = Set<String>.unmodifiable(
    widget.initialScrollState?.expandedActivities ?? const <String>{},
  );
  var _initialScrollSettled = false;
  var _initialScrollScheduled = false;
  Timer? _initialScrollSettleTimer;
  final _subagentRoutes = <MaterialPageRoute<void>>[];
  final _transcriptScroll = AcpTranscriptScrollTracker();
  var _connecting = true;
  var _takingOver = false;

  /// Title of the stored session being loaded into this chat, if any.
  String? _resumingSessionTitle;

  /// Id of that session, to tell its approvals from this chat's own.
  String? _resumingSessionId;

  /// The agent this chat is being handed to, while its new native chat opens.
  String? _handingOffTo;

  /// The other agents this chat can switch to from the model picker.
  List<AcpHandoffAgent> _switchAgents = const <AcpHandoffAgent>[];
  Object? _loadingSwitchAgents;
  var _watchHiddenSwitchAgents = false;
  StreamSubscription<int?>? _handoffChangesSub;
  AcpHandoffService? _subscribedHandoffService;
  var _takeOverFailed = false;
  AcpSessionError? _connectError;
  var _providerSignInRequested = false;
  final AcpTimelineMapperCache _timelineMapperCache = AcpTimelineMapperCache();
  final AcpSftpClientCache _sftpCache = AcpSftpClientCache();
  final AcpRemoteImageCache _remoteImages = AcpRemoteImageCache();
  // Standalone chats own a focus controller for the focus-composer shortcut.
  final _ownComposerFocusController = AcpComposerFocusController();
  final _inlineTerminalToolbar = KeyboardToolbarController();
  AcpInlineTerminalSession? _focusedInlineTerminal;
  List<ui.AcpTimelineEntry>? _lastBaseEntries;
  final _liveWithTerminals = _EntriesWithTerminals();
  final _historyWithTerminals = _EntriesWithTerminals();
  final _requestAnchor = GlobalKey();
  String? _selectedRequest;
  late AcpRequestFocus? _initialRequest = widget.initialRequest;
  AcpThreadSearchFocus? _activityFocus;
  AcpSessionKey? _activitySession;
  int _activitySerial = 0;

  Key? _activityRequestKey(String id) =>
      id == _selectedRequest ? _requestAnchor : null;

  final AcpTranscriptSearchController _search = AcpTranscriptSearchController();
  MenuController? _permissionMenu;
  var _composerFocused = false;
  final _standaloneLinkedArtifactsNotifier =
      ValueNotifier<List<WindowLinkedArtifact>>(const <WindowLinkedArtifact>[]);
  List<WindowLinkedArtifact> _standaloneLinkedArtifacts =
      const <WindowLinkedArtifact>[];
  ({
    int connectionId,
    String sessionName,
    String windowId,
    String? acpSessionId,
  })?
  _standaloneArtifactsWindow;
  Timer? _previewPublishTimer;
  (int?, AcpSessionKey)? _previewTarget;
  AcpSessionState? _pendingPreviewSession;
  List<ui.AcpTimelineEntry>? _pendingPreviewEntries;
  AcpStatusDisplay? _pendingPreviewActivity;
  String? _lastPublishedPreview;
  AcpNativePreviewSnapshot? _lastPublishedNativePreview;
  String? _providerChatAdapterProviderId;
  AcpProviderChatState? _providerChatState;
  late final AcpUnreadVisit _unread;
  AcpSessionState? _lastSession;
  ({
    AcpSessionError error,
    SshSession connection,
    DateTime at,
    Object revision,
    String? model,
  })?
  _usageFailure;
  Object? _reviewingUsage;
  bool _usageTickerEnabled = true;

  /// The rows of the thread, and those of the live timeline. They differ
  /// while the thread shows earlier history.
  List<ui.AcpTimelineEntry>? _lastEntries;
  List<ui.AcpTimelineEntry>? _lastLiveEntries;
  late final AcpChatHistories _histories;
  late AcpChatHistory _history;

  /// The [AcpChatHistory.lostPlaces] of [_history] that this view knows of.
  late int _lostPlaces;
  domain.AcpTimeline? _forkPointsTimeline;
  Map<String, List<AcpForkPoint>> _forkPoints = const {};
  domain.AcpTimeline? _rewindCursorsTimeline;
  Map<String, String> _rewindCursors = const {};
  var _rewinding = false;
  int? _lastVisibleEntryIndex;
  String? _lastVisibleRowId;
  bool _stickyPromptVisible = false;
  AcpUnreadDividerPosition? _unreadDividerPosition;
  AcpChatActivityChip? _pendingHostedActivityChip;
  bool _hostedActivityChipSyncScheduled = false;
  ModalBottomSheetRoute<void>? _ongoingActivitySheetRoute;
  bool _restartingSession = false;

  /// Whether this chat is being replaced, restarted or taken back. Each holds
  /// the composer's sending until it is done, so only one may run at a time.
  bool get _sessionChanging =>
      _handingOffTo != null ||
      _resumingSessionTitle != null ||
      _restartingSession ||
      _rewinding;
  String? _installedAgentVersion;
  String? _dismissedOutdatedOfferKey;
  StreamSubscription<({int connectionId, Map<String, String?> versions})>?
  _installedVersionsSub;
  EngagementTimer? _outdatedVersionRefreshTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(SystemKeyboardVisibilityController.instance.initialize());
    _key = AcpSessionKey.of(
      hostId: widget.hostId,
      providerId: widget.providerId,
      bridgeId: widget.bridgeId,
      acpSessionId: widget.acpSessionId,
    );
    _syncProviderChatAdapter();
    _openChats = ref.read(acpOpenChatsProvider)..add(_key, _isOnScreen);
    _inlineTerminals = ref.read(acpInlineTerminalsProvider)
      ..addListener(_onInlineTerminalsChanged);
    unawaited(_inlineTerminals.restore(_key));
    _returnedPrompts =
        ref.read(acpSessionManagerProvider).returnedPromptsRevision
          ..addListener(_takeReturnedPromptsLater);
    _autoScroll = _retainedScroll?.autoScroll ?? true;
    _histories = ref.read(acpChatHistoriesProvider);
    _attachHistory();
    if (!widget.embedded) {
      MonkeyMuxService.windowArtifactsRevision.addListener(
        _syncStandaloneLinkedArtifacts,
      );
      _syncStandaloneLinkedArtifacts();
    }
    if (!_hasRetainedPlace()) {
      _retainedScroll = null;
      _scrollAnchor = null;
      _scrollOffset = 0;
      _targetAtTop = false;
      _autoScroll = true;
      _history.showLatest();
    }
    _awayFromLatest = !_autoScroll;
    _scroll = ScrollController(initialScrollOffset: _scrollOffset);
    final manager = ref.read(acpSessionManagerProvider)
      ..markSessionViewed(_key);
    _composer = AcpComposerController(
      manager: manager,
      sessionKey: _key,
      uploaderBuilder: _buildUploader,
      initialSession: manager.state.byKeyValue(_key.value),
      onShellCommand: _runInlineTerminalCommand,
      onSideChat: _openSideChat,
    );
    _syncClientCommands();
    _syncSwitchAgents(manager.state.byKeyValue(_key.value));
    _syncInstalledAgentVersion(
      manager.state.byKeyValue(_key.value),
      notify: false,
    );
    _draftPersistence = AcpComposerDraftPersistence(
      controller: _composer,
      store: ref.read(acpComposerDraftStoreProvider),
    )..start();
    // A draft typed during setup reaches the named session even if this chat
    // closes first.
    ref.read(acpSetupDraftFollowerProvider);
    // Messages handed back by a failed setup go into the composer as soon
    // as it can take them: now, after a send it is preparing, or later.
    _composer.addListener(_takeReturnedPrompts);
    _composer.addListener(_consumePendingComposerContext);
    WidgetsBinding.instance.addPostFrameCallback((_) => _takeReturnedPrompts());
    if (_key.acpSessionId.isEmpty) {
      final named = _sessionIn(manager.state);
      if (named == null) {
        // Its setup ended without a session; there is nothing to wait for.
        _connecting = false;
      } else if (_isSetupSuccessor(named.key)) {
        // Reopened under a new session's setup key after setup named it.
        final setupKey = _key;
        _moveTo(named.key, named);
        _rememberSetupSelection(named.key);
        if (widget.embedded) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onSessionRekeyed?.call(setupKey, _key);
          });
        }
      }
    }
    _scroll.addListener(_onScroll);
    _search.addListener(_onSearchChanged);
    _attachChatActions(widget.chatActions);
    _unread = AcpUnreadVisit(ref.read(acpLastSeenRegistryProvider))
      ..begin(_key);
    if (widget.connectOnMount) {
      final share = widget.initialShare;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_ensureConnected(share: share));
      });
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _consumePendingComposerContext(),
    );
  }

  VoidCallback? _leaveSharedChat;

  Widget _sharedDraft(BuildContext context, double gutter) {
    final share = IncomingShareScope.maybeOf(context);
    if (share == null || share.destination?.matches(_key) != true) {
      return const SizedBox.shrink();
    }
    final item = share.item!;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        gutter + kAcpMessageThreadPadding.left,
        6,
        gutter + kAcpMessageThreadPadding.right,
        0,
      ),
      child: ListenableBuilder(
        listenable: _composer,
        builder: (context, _) {
          final problem = _composer.sharedDraftProblem(
            item.attachment,
            text: item.text,
          );
          return IncomingShareBar(
            share: share,
            inDock: true,
            label: 'Add to draft',
            message: problem,
            onPressed: problem == null
                ? () {
                    if (!_draftPersistence.isReady) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Wait for the draft to load.'),
                        ),
                      );
                      return;
                    }
                    if (share.destination?.matches(_composer.sessionKey) !=
                            true ||
                        _composer.sharedDraftProblem(
                              item.attachment,
                              text: item.text,
                            ) !=
                            null ||
                        !share.finish()) {
                      return;
                    }
                    if (_composer.appendShare(item.text, item.attachment)) {
                      (widget.composerFocusController ??
                              _ownComposerFocusController)
                          .requestFocus();
                    }
                  }
                : null,
          );
        },
      ),
    );
  }

  bool _consumingPendingComposerContext = false;

  void _consumePendingComposerContext() {
    if (!mounted || _consumingPendingComposerContext || !_composer.isEditable) {
      return;
    }
    final notifier = ref.read(acpPendingComposerContextProvider.notifier);
    final pending = notifier.peek(_key);
    if (pending == null || pending.isEmpty) return;
    _consumingPendingComposerContext = true;
    try {
      final limits = _composer.limits;
      if (_composer.attachments.length + pending.attachments.length >
          limits.maxCount) {
        return;
      }
      for (final attachment in pending.attachments) {
        final size = attachment.sizeBytes;
        if (size != null && size > limits.maxFileBytes) {
          return;
        }
      }
      var appliedAny = false;
      for (final attachment in pending.attachments) {
        if (!_composer.addAttachment(attachment)) {
          return;
        }
        appliedAny = true;
      }
      final prompt = pending.promptText.trim();
      if (prompt.isNotEmpty) {
        final existing = _composer.text.trim();
        final merged = existing.isEmpty ? prompt : '$existing\n\n$prompt';
        _composer.setText(merged);
        if (_composer.text.trim().isNotEmpty) {
          appliedAny = true;
        }
      }
      if (!appliedAny) return;
      notifier.consume(_key);
      (widget.composerFocusController ?? _ownComposerFocusController)
          .requestFocus();
    } finally {
      _consumingPendingComposerContext = false;
    }
  }

  /// What the user has seen: everything when following the newest output,
  /// otherwise up to the last entry on screen.
  AcpSeenSnapshot? _seenSnapshot() => acpSeenSnapshot(
    _lastSession,
    _lastEntries,
    followingTail: _autoScroll,
    lastVisibleEntryIndex: _lastVisibleEntryIndex,
    lastVisibleRowId: _lastVisibleRowId,
  );

  /// What the user has seen counts as seen; the next visit compares with it.
  void _markChatSeen() => _unread.end(_key, _seenSnapshot());

  /// Keeps the composer as it is while a reply streams in.
  final _composerMemo = WidgetMemo();

  /// The session as the composer last showed it. One that has only a newer
  /// transcript doesn't replace it.
  AcpSessionState? _composerSession;

  /// Counts what may change the composer other than [_composerSession].
  int _composerRevision = 0;

  @override
  void setState(VoidCallback fn) {
    _composerRevision++;
    super.setState(fn);
  }

  @override
  void didUpdateWidget(covariant AgentChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _composerRevision++;
    if (!identical(oldWidget.chatActions, widget.chatActions)) {
      oldWidget.chatActions?.detach(this);
      _attachChatActions(widget.chatActions);
    }
    // The shell moved this view to the key a new session's setup gave it.
    final widgetKey = AcpSessionKey.of(
      hostId: widget.hostId,
      providerId: widget.providerId,
      bridgeId: widget.bridgeId,
      acpSessionId: widget.acpSessionId,
    );
    if (widgetKey != _key && _isSetupSuccessor(widgetKey)) {
      final manager = ref.read(acpSessionManagerProvider)
        ..markSessionViewed(widgetKey);
      _moveTo(widgetKey, manager.state.byKeyValue(widgetKey.value));
    }
    if (!widget.embedded &&
        (oldWidget.hostId != widget.hostId ||
            oldWidget.bridgeId != widget.bridgeId ||
            oldWidget.acpSessionId != widget.acpSessionId)) {
      _syncStandaloneLinkedArtifacts();
    }
  }

  /// Whether [key] names the session this view was opened for while that
  /// new session was still being set up without an id. Its bridge was
  /// started for it alone.
  bool _isSetupSuccessor(AcpSessionKey key) =>
      _key.acpSessionId.isEmpty &&
      key.acpSessionId.isNotEmpty &&
      key.hostId == _key.hostId &&
      key.providerId == _key.providerId &&
      key.bridgeId == _key.bridgeId;

  /// The session this view shows, found under the key its setup gave it
  /// once a new session is named.
  AcpSessionState? _sessionIn(AcpSessionManagerState state) =>
      state.byKeyValue(_key.value) ??
      (_key.acpSessionId.isEmpty
          ? state.sessions.where((s) => _isSetupSuccessor(s.key)).firstOrNull
          : null);

  /// Moves this view, its draft and queued prompts to the key setup gave
  /// [session], keeping the composer mounted so typing carries on.
  void _followSetupKey(AcpSessionState session) {
    if (!_isSetupSuccessor(session.key)) return;
    final setupKey = _key;
    setState(() => _moveTo(session.key, session));
    unawaited(_ensureSftpClient());
    _rememberSetupSelection(session.key);
    if (widget.embedded) widget.onSessionRekeyed?.call(setupKey, session.key);
  }

  // The route this chat is in; a route pushed over it hides it.
  ModalRoute<Object?>? _route;

  bool _isOnScreen() => mounted && (_route?.isCurrent ?? true);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _composerRevision++;
    _route = ModalRoute.of(context);
    _usageTickerEnabled = TickerMode.valuesOf(context).enabled;
    // A covered chat must forget the failed turn. Its own confirmation is
    // the one overlay that needs to retain the exact offer being reviewed.
    if ((!_isOnScreen() || !_usageTickerEnabled) &&
        !identical(_usageFailure?.revision, _reviewingUsage)) {
      _usageFailure = null;
    }
  }

  /// Lets the composers that sent the returned prompts claim them first,
  /// with their attachments; this chat takes the rest.
  void _takeReturnedPromptsLater() =>
      unawaited(Future<void>(_takeReturnedPrompts));

  /// Puts prompts the session could not run back in the composer, as text,
  /// so nothing typed is lost.
  void _takeReturnedPrompts() {
    if (!mounted || !_composer.isEditable) return;
    final manager = ref.read(acpSessionManagerProvider);
    final key = _key;
    final returned = manager.takeReturnedPrompts(key);
    if (returned.isEmpty) return;
    final text = [
      for (final content in returned)
        content.whereType<AcpTextContent>().map((block) => block.text).join(),
    ].where((prompt) => prompt.trim().isNotEmpty).join('\n\n');
    if (text.isEmpty) return;
    final restored = _composer.restoreDraft(
      AcpComposerDraftSnapshot(text: text, caret: text.length),
      notice: const AcpRestoredDraftNotice(fromEarlierRun: false),
    );
    // A send being prepared locks the draft; try again once it is done.
    if (!restored) manager.restoreReturnedPrompts(key, returned);
  }

  /// Whether the row at which the chat was left is loaded. Of a chat that was
  /// left long ago only the newest messages are.
  bool _hasRetainedPlace() {
    final place = _retainedScroll;
    final anchor = place?.anchor;
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    if (place == null || place.autoScroll) return true;
    if (anchor == null || session == null) return true;
    final rows = _historyWithTerminals.of(
      _history.view(session).entries,
      _inlineTerminals.sessionsFor(_key),
    );
    return rows.isEmpty || rows.any((row) => row.id == anchor.entryId);
  }

  /// Shows the whole conversation of [_key], where the chat was left before.
  void _attachHistory() {
    _history = _histories.of(_key);
    if (_autoScroll) _history.showLatest();
    _lostPlaces = _history.lostPlaces;
    _history.addListener(_onHistoryChanged);
  }

  void _onHistoryChanged() {
    if (mounted) setState(() {});
  }

  /// Lets go of the history. Its place is kept if the reader is not at the
  /// newest messages.
  void _detachHistory() {
    _history.removeListener(_onHistoryChanged);
    if (_autoScroll) {
      _histories.release(_key);
    } else {
      _histories.leave(_key, anchorRow: _scrollAnchor?.entryId);
    }
  }

  /// Shows [next] in this view from now on, carrying the draft over.
  void _moveTo(AcpSessionKey next, AcpSessionState? session) {
    final previous = _key;
    // Messages handed back under the old key, and not yet in the composer,
    // come along.
    ref.read(acpSessionManagerProvider).moveReturnedPrompts(previous, next);
    ref.read(acpPendingComposerContextProvider.notifier).rekey(previous, next);
    _inlineTerminals.rekey(previous, next);
    unawaited(_inlineTerminals.restore(next));
    _openChats
      ..remove(previous, _isOnScreen)
      ..add(next, _isOnScreen);
    if (next.hostId != previous.hostId ||
        next.providerId != previous.providerId) {
      _installedAgentVersion = null;
      _loadingSwitchAgents = null;
      _switchAgents = const [];
      _lastSession = session;
      _autoScroll = true;
      _awayFromLatest = false;
    }
    _detachHistory();
    _key = next;
    _attachHistory();
    if (!widget.embedded) {
      _syncStandaloneLinkedArtifacts();
    }
    _syncProviderChatAdapter();
    _stickyPromptVisible = false;
    _unreadDividerPosition = null;
    _composer.rebindSession(next, session: session);
    _syncInstalledAgentVersion(session, notify: false);
  }

  /// Starts the session whose setup failed again, and follows it to the
  /// key its fresh start gets.
  Future<void> _retrySetup() async {
    if (_retryingSetup) return;
    final manager = ref.read(acpSessionManagerProvider);
    // Captured now: the new start may fail after the user left this chat.
    final router = GoRouter.maybeOf(context);
    final openEmbedded = widget.embedded ? widget.onSessionChanged : null;
    final failedKey = _key;
    AcpSessionKey? restarted;
    setState(() {
      _retryingSetup = true;
      _connectError = null;
    });
    void follow(AcpSessionKey next) {
      restarted = next;
      if (!mounted || _key != failedKey) return;
      setState(() => _moveTo(next, manager.state.byKeyValue(next.value)));
      if (widget.embedded) widget.onSessionRekeyed?.call(failedKey, next);
    }

    var providerCommandRequested = false;
    AcpTerminalAuthLaunch? terminalSignIn;
    AcpSessionErrorKind? providerAuthErrorKind;
    try {
      final result = await runAcpLaunchWithConcurrencyResolution(
        context,
        ref,
        launch: (replace) {
          providerCommandRequested = false;
          return manager.retrySetup(
            failedKey,
            replace: replace,
            chooseAuthentication: acpAuthenticationChooser(
              context,
              offerProviderCommand: _hasProviderSignInCommand,
              onProviderCommand: () => providerCommandRequested = true,
            ),
            onSessionPublished: follow,
          );
        },
      );
      if (mounted && result is AcpSessionLaunchFailed) {
        if (result.terminalAuthentication case final signIn?) {
          terminalSignIn = signIn;
        } else if (providerCommandRequested) {
          providerAuthErrorKind = result.error.kind;
        }
      }
      if (terminalSignIn == null && providerAuthErrorKind == null) {
        // A new start that fails after its chat opened is shown by that chat;
        // when it is not on screen, a notice says so, as for any launch.
        if ((result, restarted) case (
          AcpSessionLaunchFailed(),
          final AcpSessionKey key,
        )) {
          notifyNativeAcpSetupFailed(
            openChats: _openChats,
            manager: manager,
            key: key,
            show: () {
              if (openEmbedded != null && mounted) {
                openEmbedded(key);
                return;
              }
              unawaited(
                router?.push<void>(
                  buildAgentChatLocation(
                    hostId: key.hostId,
                    providerId: key.providerId,
                    bridgeId: key.bridgeId,
                    acpSessionId: key.acpSessionId,
                  ),
                ),
              );
            },
          );
        }
        if (mounted) {
          // A failure before the new session existed leaves this view on the
          // old failure; say what stopped the new start.
          if (result case AcpSessionLaunchFailed(:final error)
              when _key == failedKey) {
            _showSnack(error.message);
          }
        }
      }
    } on Object catch (error) {
      if (error is! Exception) rethrow;
      if (mounted) _showSnack('Could not start the agent. Try again.');
    } finally {
      if (mounted) setState(() => _retryingSetup = false);
    }
    if (!mounted) return;
    if (terminalSignIn != null) {
      await _signInAndRetry(terminalSignIn);
    } else if (providerAuthErrorKind != null) {
      await _openTerminalForAuth(
        errorKind: providerAuthErrorKind,
        retrySetup: true,
      );
    }
  }

  /// Runs the sign-in the failed setup asked for, then starts it again.
  Future<void> _signInAndRetry(AcpTerminalAuthLaunch launch) async {
    final signedIn = await runAcpTerminalSignIn(
      context,
      ref,
      launch,
      terminalTheme: widget.preferredTerminalTheme,
      fontFamily: widget.preferredFontFamily,
      fontSize: widget.preferredFontSize,
    );
    if (!signedIn || !mounted) return;
    // The login ran outside the agent connection, and an agent left running
    // by a failed reopen may keep its old credentials: stop its bridge, if
    // no other session uses it, so the retry starts a fresh one.
    await ref.read(acpSessionManagerProvider).stopUnusedBridge(_key);
    if (mounted) await _retrySetup();
  }

  /// Stops any stale bridge left by a failed auth setup, then starts again.
  Future<void> _refreshAndRetrySetup() async {
    if (_retryingSetup) return;
    await ref.read(acpSessionManagerProvider).stopUnusedBridge(_key);
    if (mounted) await _retrySetup();
  }

  Widget _buildSetupFailure(AcpSetupFailure failure) {
    final signIn = failure.terminalAuthentication;
    final requiresAuth = failure.error.kind.requiresAuthentication;
    final canOpenTerminal = signIn == null && requiresAuth;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(FluttyTheme.spacingLg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BrandErrorState(
              title: 'couldn’t start ${failure.providerLabel}',
              message: switch (failure.returnedPromptCount) {
                0 => failure.error.message,
                // This view has no composer; starting again shows them in
                // it.
                1 =>
                  '${failure.error.message} Your message wasn’t sent. It '
                      'will be in the composer when you start again.',
                _ =>
                  '${failure.error.message} Your messages weren’t sent. '
                      'They will be in the composer when you start again.',
              },
              onRetry: _retryingSetup || signIn != null ? null : _retrySetup,
            ),
            if (_retryingSetup) ...[
              const SizedBox(height: FluttyTheme.spacingLg),
              const CircularProgressIndicator(),
            ],
            if (signIn != null) ...[
              const SizedBox(height: FluttyTheme.spacingLg),
              FilledButton.icon(
                onPressed: _retryingSetup
                    ? null
                    : () => unawaited(_signInAndRetry(signIn)),
                icon: const Icon(Icons.login),
                label: const Text('Sign in and start again'),
              ),
              const SizedBox(height: FluttyTheme.spacingSm),
              OutlinedButton.icon(
                onPressed: _retryingSetup
                    ? null
                    : () => unawaited(_refreshAndRetrySetup()),
                icon: const Icon(Icons.refresh),
                label: const Text('Refresh & try again'),
              ),
            ],
            if (canOpenTerminal) ...[
              const SizedBox(height: FluttyTheme.spacingLg),
              OutlinedButton.icon(
                onPressed: () => unawaited(
                  _openTerminalForAuth(
                    errorKind: failure.error.kind,
                    retrySetup: true,
                  ),
                ),
                icon: const Icon(Icons.terminal),
                label: Text(_terminalAuthButtonLabel(failure.error.kind)),
              ),
            ],
            const SizedBox(height: FluttyTheme.spacingSm),
            TextButton.icon(
              onPressed: _leaveChat,
              icon: const Icon(Icons.window_outlined),
              label: const Text('Back to windows'),
            ),
          ],
        ),
      ),
    );
  }

  /// Records [key] as the chat to come back to, as a reconnect does, when
  /// the manager kept the selection on it: a session selected elsewhere
  /// while this one was set up stays selected.
  void _rememberSetupSelection(AcpSessionKey key) {
    final manager = ref.read(acpSessionManagerProvider);
    if (manager.state.selectedKey != key.value) return;
    unawaited(manager.selectSession(key));
  }

  void _attachChatActions(AcpChatActionsController? actions) => actions?.attach(
    this,
    openSearch: _openSearch,
    dismissOverlay: _dismissChatOverlay,
    openTasks: _openTasks,
    exportTranscript: () => unawaited(_exportTranscript()),
    resumeSession: () => unawaited(_resumeStoredSession()),
    restartSession: () => unawaited(_restartSession()),
    openSettings: () => unawaited(_openConfig()),
    openModelProviders: () {
      final session = _lastSession;
      if (session != null) {
        unawaited(
          showAcpModelProvidersSheet(
            context,
            sessionKey: _key,
            providerLabel: session.providerLabel,
            onStartNewChat: () => unawaited(_startNewChatLikeThis(session)),
          ),
        );
      }
    },
    reconnect: () => unawaited(_ensureConnected(forceReconnect: true)),
    renameSession: () {
      final session = _lastSession;
      if (session != null) {
        unawaited(_renameSession(session));
      }
    },
    forkSession: () => unawaited(_fork()),
    refreshAuth: () {
      final session = _lastSession;
      if (session != null) {
        unawaited(_refreshAuth(session));
      }
    },
    signOut: () {
      final session = _lastSession;
      if (session != null) {
        unawaited(_signOut(session));
      }
    },
  );

  void _onInlineTerminalsChanged() {
    if (!mounted) return;
    setState(() {
      _liveWithTerminals.clear();
      _historyWithTerminals.clear();
    });
  }

  void _onSearchChanged() {
    if (mounted) setState(() {});
  }

  /// Opens the find bar. Until the session has loaded there is nothing to
  /// search, and a bar opened now would only appear, and take the keyboard,
  /// once it connects.
  void _openSearch() {
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    if (session == null) {
      _showSnack('Nothing to search yet.');
      return;
    }
    _activityFocus = null;
    _search.open();
  }

  /// Opens the Markdown export preview for the loaded transcript.
  Future<void> _exportTranscript() async {
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    if (session == null) {
      _showSnack('Nothing to export yet.');
      return;
    }
    final shown = _history.view(session);
    await showAcpTranscriptExportSheet(
      context,
      source: AcpTranscriptExportSource(
        title: acpSessionDisplayTitle(session),
        agentLabel: session.providerLabel,
        entries: shown.entries,
        historyGaps: acpTranscriptHistoryGaps(
          shown.session,
          hasEarlier:
              shown.hasEarlier ||
              (shown.needsAgent &&
                  session.earlierMessages != AcpEarlierMessages.none),
          hasLater: shown.hasLater,
        ),
      ),
    );
  }

  @override
  void dispose() {
    if (_imageViewers == 0) _remoteImages.dispose();
    _leaveSharedChat?.call();
    _detachHistory();
    _openChats.remove(_key, _isOnScreen);
    _inlineTerminals.removeListener(_onInlineTerminalsChanged);
    _returnedPrompts.removeListener(_takeReturnedPromptsLater);
    if (!widget.embedded) {
      MonkeyMuxService.windowArtifactsRevision.removeListener(
        _syncStandaloneLinkedArtifacts,
      );
    }
    _standaloneLinkedArtifactsNotifier.dispose();
    _composer.removeListener(_takeReturnedPrompts);
    _composer.removeListener(_consumePendingComposerContext);
    final activitySheetRoute = _ongoingActivitySheetRoute;
    _ongoingActivitySheetRoute = null;
    // A server-driven window switch can remove this chat underneath its routes.
    // The navigator can be torn down in the same frame.
    if (_subagentRoutes.isNotEmpty || activitySheetRoute != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (activitySheetRoute != null && activitySheetRoute.isActive) {
          activitySheetRoute.navigator?.removeRoute(activitySheetRoute);
        }
        for (final route in _subagentRoutes.reversed) {
          if (route.isActive) route.navigator?.removeRoute(route);
        }
      });
    }
    _markChatSeen();
    widget.chatActions?.detach(this);
    _search
      ..removeListener(_onSearchChanged)
      ..dispose();
    _previewPublishTimer?.cancel();
    _initialScrollSettleTimer?.cancel();
    _outdatedVersionRefreshTimer?.cancel();
    unawaited(_installedVersionsSub?.cancel());
    unawaited(_handoffChangesSub?.cancel());
    _subscribedHandoffService = null;
    _publishScrollState();
    _scroll
      ..removeListener(_onScroll)
      ..dispose();
    _draftPersistence.dispose();
    _inlineTerminalToolbar.dispose();
    _providerChatState?.dispose();
    _composer.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _inlineTerminals.checkpoint();
      if (_usageFailure != null) setState(() => _usageFailure = null);
    }
    if (state != AppLifecycleState.resumed || !_isOnScreen()) return;
    final session = _lastSession;
    if (session == null ||
        !session.isLive ||
        !session.capabilities.auth.status ||
        !_sessionNeedsSignIn(session)) {
      return;
    }
    unawaited(_refreshAuth(session, quiet: true));
  }

  bool get _canInsertShellCommand {
    // Ownership can change while the replacement dialog is open.
    final session = _sessionIn(ref.read(acpSessionManagerProvider).state);
    return session != null &&
        session.remoteWriter == null &&
        session.editingQueuedMessageId == null &&
        !_sessionChanging &&
        _composer.isEditable &&
        !_composer.isEditingQueuedPrompt;
  }

  Future<void> _insertShellCommand(String code) async {
    if (!_canInsertShellCommand || code.trim().isEmpty) return;
    // A leading Bash negation must not turn the single bang into !!.
    final command = code.startsWith('!') ? '! $code' : '!$code';
    final draft = _composer.text;
    if (draft.trim().isNotEmpty && draft != command) {
      final key = _key;
      final replace = await showDeleteConfirmationDialog(
        context,
        title: 'Replace draft text?',
        message:
            'Your current text will be lost. You can review the command '
            'before running it.',
        confirmLabel: 'Replace text',
        requestFocus: terminalOverlayRouteRequestFocus(context),
      );
      if (!replace ||
          !mounted ||
          _key != key ||
          !_canInsertShellCommand ||
          _composer.text != draft) {
        return;
      }
    }
    _composer.setText(command);
    (widget.composerFocusController ?? _ownComposerFocusController)
        .showComposerKeyboard();
  }

  bool _runInlineTerminalCommand(
    String command, {
    required bool sendToAgent,
    String? cwd,
  }) {
    if (command.trim().isEmpty) return false;
    final session =
        _sessionIn(ref.read(acpSessionManagerProvider).state) ?? _lastSession;
    if (session?.remoteWriter != null) return false;
    final starter = _buildInlineTerminalStarter(
      sshService: ref.read(sshServiceProvider),
      hostId: widget.hostId,
      override: widget.inlineTerminalStarter,
    );
    _inlineTerminals.launch(
      sessionKey: _key,
      command: command,
      cwd: cwd ?? session?.cwd,
      sendToAgent: sendToAgent,
      entries: _lastBaseEntries ?? const [],
      start: starter,
    );
    if (mounted) {
      _handleJumpToLatest();
      _scheduleAutoScroll();
    }
    return true;
  }

  /// Builds a starter independent of widget [State] / `ref`, so a retained
  /// terminal can still be restarted after window switches dispose this screen.
  static AcpInlineTerminalProcessStarter _buildInlineTerminalStarter({
    required SshService sshService,
    required int hostId,
    AcpInlineTerminalProcessStarter? override,
  }) => ({required command, required columns, required rows, cwd}) async {
    if (override != null) {
      return override(command: command, cwd: cwd, columns: columns, rows: rows);
    }
    final sshSession = sshService.getSessionsForHost(hostId).firstOrNull;
    if (sshSession == null) {
      throw StateError('No active SSH session');
    }
    return startAcpInlineTerminalOverSsh(
      sshSession,
      command: command,
      cwd: cwd,
      columns: columns,
      rows: rows,
    );
  };

  void _handleFocusedInlineTerminalChanged(
    AcpInlineTerminalSession session, {
    required bool focused,
  }) {
    final next = focused
        ? session
        : (identical(_focusedInlineTerminal, session)
              ? null
              : _focusedInlineTerminal);
    if (identical(next, _focusedInlineTerminal) || !mounted) return;
    setState(() => _focusedInlineTerminal = next);
  }

  Future<void> _pasteClipboardIntoFocusedInlineTerminal() async {
    final focusController =
        widget.composerFocusController ?? _ownComposerFocusController;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty || !mounted) return;
    if (focusController.hasInlineTerminalFocus) {
      focusController.pasteText(text);
    } else {
      _focusedInlineTerminal?.terminal.paste(text);
    }
  }

  void _queuePreviewPublish(
    AcpSessionState session,
    List<ui.AcpTimelineEntry> entries,
    AcpStatusDisplay activity,
  ) {
    if (widget.onPreviewChanged == null &&
        widget.onNativePreviewChanged == null) {
      return;
    }
    final deferPreview = widget.deferPreview;
    if (deferPreview != null &&
        deferPreview(
          _key,
          () => (
            text: _timelineMapperCache.preview(session),
            snapshot: _buildNativePreview(entries, activity),
          ),
        )) {
      _previewPublishTimer?.cancel();
      _previewPublishTimer = null;
      _previewTarget = null;
      return;
    }
    // Keep only immutable references during high-frequency tool streaming.
    // Building both previews walks the transcript, so do that work once at the
    // throttle boundary rather than synchronously for every incoming chunk.
    _pendingPreviewSession = session;
    _pendingPreviewEntries = entries;
    _pendingPreviewActivity = activity;
    // Focus changes clear the connection's copy. Republish even when the
    // provisional chat and its named successor have identical content.
    final target = (widget.connectionId, _key);
    if (_previewTarget != target) {
      _previewTarget = target;
      _lastPublishedPreview = null;
      _lastPublishedNativePreview = null;
      _previewPublishTimer?.cancel();
      _previewPublishTimer = null;
      // A quick Back can dispose the chat before a 250 ms timer fires.
      // Publish the first frame outside build, then throttle streaming.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _previewTarget == target) _publishPendingPreview();
      });
      return;
    }
    _previewPublishTimer ??= Timer(
      const Duration(milliseconds: 250),
      _publishPendingPreview,
    );
  }

  void _publishPendingPreview() {
    _previewPublishTimer?.cancel();
    _previewPublishTimer = null;
    final nextSession = _pendingPreviewSession;
    final nextEntries = _pendingPreviewEntries;
    final nextActivity = _pendingPreviewActivity;
    _pendingPreviewSession = null;
    _pendingPreviewEntries = null;
    _pendingPreviewActivity = null;
    if (!mounted ||
        nextSession == null ||
        nextSession.key != _key ||
        nextEntries == null ||
        nextActivity == null) {
      return;
    }
    if (widget.onPreviewChanged != null) {
      final nextText = _timelineMapperCache.preview(nextSession);
      if (nextText != _lastPublishedPreview) {
        _lastPublishedPreview = nextText;
        widget.onPreviewChanged?.call(_key, nextText);
      }
    }
    if (widget.onNativePreviewChanged != null) {
      final nextNative = _buildNativePreview(nextEntries, nextActivity);
      if (nextNative != _lastPublishedNativePreview) {
        _lastPublishedNativePreview = nextNative;
        widget.onNativePreviewChanged?.call(_key, nextNative);
      }
    }
  }

  AcpAttachmentUploader? _buildUploader() {
    final session = ref
        .read(sshServiceProvider)
        .getSessionsForHost(widget.hostId)
        .firstOrNull;
    if (session == null) {
      _sftpCache.invalidateIfStale(null);
      return null;
    }
    final connectionId = session.connectionId;
    final target = _key;
    final opening = _sftpCache.ensure(
      connectionId: connectionId,
      open: session.sftp,
    );
    return _OpeningSftpUploader(opening, (ready) {
      if (!mounted || _key != target || _composer.sessionKey != target) {
        return null;
      }
      final current = ref
          .read(sshServiceProvider)
          .getSessionsForHost(widget.hostId)
          .firstOrNull;
      if (!identical(current, session) ||
          current?.connectionId != connectionId ||
          !identical(ready, _sftpCache.clientForConnection(connectionId))) {
        return null;
      }
      return SftpAcpAttachmentUploader(
        sftp: ready,
        remoteIsWindows: session.remoteIsWindows,
      );
    });
  }

  int? _currentConnectionId() => ref
      .read(sshServiceProvider)
      .getSessionsForHost(widget.hostId)
      .firstOrNull
      ?.connectionId;

  Future<void> _ensureConnected({
    bool takeOver = false,
    bool forceReconnect = false,
    ShareReconnect? share,
  }) async {
    bool current() => mounted && (share?.isCurrent() ?? true);
    if (share?.isCurrent() == false) {
      setState(() => _connecting = false);
      return;
    }
    final manager = ref.read(acpSessionManagerProvider);
    final existing = manager.state.byKeyValue(_key.value);
    if (existing != null && existing.isLive) {
      if (existing.status == AcpConnectionStatus.reconnecting) {
        final nudged = manager.retryReconnect(
          _key,
          resetAttempts: forceReconnect,
        );
        if (nudged || !forceReconnect || _key.acpSessionId.isEmpty) {
          unawaited(manager.selectSession(_key));
          unawaited(_ensureSftpClient());
          return;
        }
        await manager.detachSession(_key);
        if (!mounted) return;
      } else {
        unawaited(manager.selectSession(_key));
        unawaited(_ensureSftpClient());
        return;
      }
    }
    // A new session still being set up belongs to its launch, and has no
    // id to reconnect to.
    if (_key.acpSessionId.isEmpty) {
      setState(() => _connecting = false);
      return;
    }
    setState(() {
      _connecting = true;
      _connectError = null;
    });
    try {
      final recents = await manager.loadRecentSessions();
      if (!current()) return;
      final match = recents.where((r) => r.key.value == _key.value).firstOrNull;
      // A chat first opened read-only from a native window is tracked but
      // not recorded as recent; its tracked directory is the session's own.
      final result = await _reconnect(
        cwd: existing?.cwd ?? match?.cwd ?? '~',
        takeOver: takeOver,
        share: share,
      );
      if (!mounted || share?.isCurrent() == false) return;
      switch (result) {
        case AcpSessionLaunchStarted(:final key):
          final keyChanged = key != _key;
          if (keyChanged) {
            IncomingShareScope.maybeOf(context)?.onReconnect?.call(_key, key);
          }
          setState(() {
            if (keyChanged) _moveTo(key, manager.state.byKeyValue(key.value));
            _connecting = false;
          });
          if (keyChanged && widget.embedded) {
            widget.onSessionChanged?.call(key);
          }
          unawaited(manager.selectSession(key));
          unawaited(_ensureSftpClient());
        case AcpSessionLaunchFailed(
          :final error,
          terminalAuthentication: final terminalSignIn?,
        ):
          setState(() {
            _connecting = false;
            _connectError = error;
          });
          final signedIn = await runAcpTerminalSignIn(
            context,
            ref,
            terminalSignIn,
            registerShareRoute: share?.register,
            terminalTheme: widget.preferredTerminalTheme,
            fontFamily: widget.preferredFontFamily,
            fontSize: widget.preferredFontSize,
          );
          // The login ran outside the agent connection, and the agent that
          // refused the session may keep its old credentials: stop its
          // bridge so the reconnect starts and initializes a fresh one.
          if (signedIn && current()) {
            await manager.stopUnusedBridge(_key, stillWanted: share?.isCurrent);
            if (current()) await _ensureConnected(share: share);
          }
        case AcpSessionLaunchFailed(:final error):
          setState(() {
            _connecting = false;
            _connectError = error;
          });
          if (_providerSignInRequested) {
            await _openTerminalForAuth(
              errorKind: error.kind,
              reconnect: true,
              share: share,
            );
          }
        case AcpSessionLaunchBlocked() || null:
          setState(() => _connecting = false);
      }
    } on Object {
      if (current()) {
        setState(() {
          _connecting = false;
          _connectError = const AcpSessionError(
            kind: AcpSessionErrorKind.unknown,
            message: 'Could not reconnect to this session.',
          );
        });
      }
    } finally {
      if (mounted && _connecting && !current()) {
        setState(() => _connecting = false);
      }
    }
  }

  Future<void> _takeOver() async {
    if (_takingOver) return;
    setState(() {
      _takingOver = true;
      _takeOverFailed = false;
    });
    try {
      await _ensureConnected(takeOver: true);
    } finally {
      if (mounted) {
        setState(() {
          _takingOver = false;
          // The read-only view is kept on failure, so the banner reports it
          // and offers to try again.
          _takeOverFailed = _connectError != null;
        });
      }
    }
  }

  Future<AcpSessionLaunchResult?> _reconnect({
    required String cwd,
    bool takeOver = false,
    ShareReconnect? share,
  }) async {
    final manager = ref.read(acpSessionManagerProvider);
    final connection = await ensureAcpHostConnection(
      context,
      ref,
      _key.hostId,
      registerShareRoute: share?.register,
    );
    if (!mounted || share?.isCurrent() == false) return null;
    if (!connection.success) {
      return AcpSessionLaunchFailed(
        _key,
        AcpSessionError(
          kind: AcpSessionErrorKind.transport,
          message:
              connection.error ?? 'Could not establish the SSH connection.',
        ),
      );
    }
    final launchPreferences = await ref
        .read(hostCliLaunchPreferencesServiceProvider)
        .getPreferencesForHost(_key.hostId);
    if (!mounted || share?.isCurrent() == false) return null;
    final existingPolicy = manager.state
        .byKeyValue(_key.value)
        ?.permissionPolicy;
    return runAcpLaunchWithConcurrencyResolution(
      context,
      ref,
      isCurrent: share?.isCurrent,
      registerShareRoute: share?.register,
      launch: (replace) {
        _providerSignInRequested = false;
        return manager.reconnectSession(
          hostId: _key.hostId,
          connectionId: widget.connectionId,
          providerId: _key.providerId,
          bridgeId: _key.bridgeId,
          acpSessionId: _key.acpSessionId,
          cwd: cwd,
          stillWanted: share?.isCurrent,
          confirmInstall: (request) => confirmAcpMonkeyMuxInstall(
            context,
            request,
            stillWanted: share?.isCurrent,
            registerShareRoute: share?.register,
          ),
          chooseAuthentication: acpAuthenticationChooser(
            context,
            share: share,
            offerProviderCommand: _hasProviderSignInCommand,
            onProviderCommand: () => _providerSignInRequested = true,
          ),
          autoApprovePermissions: launchPreferences.startInYoloMode,
          permissionPolicy: existingPolicy,
          replace: replace,
          takeOver: takeOver,
        );
      },
    );
  }

  /// Returns a live SFTP client owned by the host's current SSH connection,
  /// reopening it when the cached client belongs to a stale connectionId (for
  /// example after a host reconnect) or has not been opened yet.
  Future<SftpClient?> _ensureSftpClient() async {
    final session = ref
        .read(sshServiceProvider)
        .getSessionsForHost(widget.hostId)
        .firstOrNull;
    if (session == null) {
      return _sftpCache.ensure(connectionId: null, open: _throwNoSession);
    }
    return _sftpCache.ensure(
      connectionId: session.connectionId,
      open: session.sftp,
    );
  }

  static Future<SftpClient> _throwNoSession() =>
      throw StateError('No SSH session');

  void _syncProviderChatAdapter() {
    if (_providerChatAdapterProviderId == _key.providerId) return;
    _providerChatState?.dispose();
    _providerChatAdapterProviderId = _key.providerId;
    _providerChatState = acpProviderChatAdapterFor(_key.providerId)
        ?.createState(
          onChanged: () {
            if (mounted) setState(() {});
          },
        );
  }

  void _publishScrollState() {
    if (!_scroll.hasClients) return;
    widget.onScrollChanged?.call(
      _key,
      AcpChatScrollState(
        offset: _scrollOffset,
        autoScroll: _autoScroll,
        targetAtTop: _targetAtTop,
        anchor: _scrollAnchor,
        expandedActivities: _expandedActivities,
      ),
    );
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    // Programmatic jumps while a lazy Markdown list is still discovering its
    // extent are not evidence that the user left the tail. Only explicit user
    // scroll notifications in [_handleTranscriptScroll] may disable follow.
    _publishScrollState();
  }

  bool _handleTranscriptScroll(ScrollNotification notification) {
    var followTail = _transcriptScroll.followTailAfter(notification);
    if (followTail != null) {
      // The end of a part of the conversation is not its newest message.
      if (_history.isDetached) followTail = false;
      setState(() {
        _autoScroll = followTail!;
        _awayFromLatest = !followTail;
      });
      if (!_transcriptScroll.isUserScrolling) _publishScrollState();
    }
    return false;
  }

  void _scheduleInitialScrollRestore() {
    if (_initialScrollSettled || _initialScrollScheduled) return;
    _initialScrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initialScrollScheduled = false;
      if (!mounted || _initialScrollSettled || !_scroll.hasClients) return;
      final retained = _retainedScroll;
      if (!_autoScroll ||
          _transcriptScroll.isUserScrolling ||
          (retained != null && !retained.autoScroll)) {
        _initialScrollSettled = true;
        _publishScrollState();
        return;
      }
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
      _initialScrollSettleTimer ??= Timer(const Duration(milliseconds: 60), () {
        _initialScrollSettleTimer = null;
        if (!mounted || !_scroll.hasClients) return;
        if (!_autoScroll || _transcriptScroll.isUserScrolling) {
          _initialScrollSettled = true;
          _publishScrollState();
          return;
        }
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
        _initialScrollSettled = true;
        _publishScrollState();
      });
    });
  }

  void _handleStickyPromptTap() {
    if (_autoScroll || !_awayFromLatest) {
      setState(() {
        _autoScroll = false;
        _awayFromLatest = true;
      });
    }
    _publishScrollState();
  }

  void _scheduleAutoScroll() {
    if (!_autoScroll) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_autoScroll) {
        return;
      }
      final position = _scroll.position;
      // The transcript may be sliding there, and stays at the end after that.
      if (position.isScrollingNotifier.value) return;
      if ((position.pixels - position.maxScrollExtent).abs() > 0.5) {
        _scroll.jumpTo(position.maxScrollExtent);
      }
    });
  }

  void _handleJumpToLatest() {
    _history.showLatest();
    setState(() {
      _autoScroll = true;
      _awayFromLatest = false;
    });
  }

  AcpComposerAttachmentActions _attachmentActions(AcpSessionState session) {
    final connectionId = _currentConnectionId();
    final builder = widget.attachmentActionsBuilder;
    if (builder != null) {
      return builder(widget.hostId, connectionId);
    }
    return AcpComposerAttachmentActions(
      pickPhotos: _pickPhotos,
      pickFiles: _pickFiles,
      pickAudio: _pickAudio,
      pickRemoteFiles: (context) =>
          _pickRemoteFiles(context, connectionId, session.cwd),
    );
  }

  Future<List<AcpAttachmentCandidate>> _pickPhotos(BuildContext context) async {
    // Pick images and videos together, preserving the existing XFile adapter
    // and the composer's size/count limits.
    final files = await ImagePicker().pickMultipleMedia();
    return [
      for (final file in files) await acpAttachmentCandidateFromXFile(file),
    ];
  }

  Future<List<AcpAttachmentCandidate>> _pickFiles(BuildContext context) async {
    // pickFiles selects multiple files by default in the current file_picker
    // (the explicit allowMultiple flag is deprecated); adapters/limits are
    // preserved by the shared PlatformFile adapter below.
    final files = await FilePicker.pickFiles();
    return [
      for (final file in files)
        await acpAttachmentCandidateFromPlatformFile(file),
    ];
  }

  Future<List<AcpAttachmentCandidate>> _pickAudio(BuildContext context) async {
    // The audio filter uses each platform's document picker (UIDocumentPicker
    // on iOS, ACTION_GET_CONTENT on Android), so no media-library permission
    // is needed.
    final files = await FilePicker.pickFiles(type: FileType.audio);
    return [
      for (final file in files)
        await acpAttachmentCandidateFromPlatformFile(file),
    ];
  }

  Future<List<AcpAttachmentCandidate>> _pickRemoteFiles(
    BuildContext context,
    int? connectionId,
    String startDirectory,
  ) async {
    final selection = await showRemoteFilePicker(
      context: context,
      hostId: widget.hostId,
      connectionId: connectionId,
      startDirectory: startDirectory,
      constraints: const RemoteFilePickerConstraints(allowMultiple: true),
    );
    if (selection == null) {
      return const [];
    }
    return [
      for (final file in selection)
        acpAttachmentCandidateFromRemoteFileSelection(file),
    ];
  }

  Widget? _buildQuickConfigControls(AcpSessionState session) {
    final manager = ref.read(acpSessionManagerProvider);
    final selectors = buildAcpQuickSelectors(
      session,
      providerId: _key.providerId,
      providerChatState: _providerChatState,
      setConfigOption: (configId, value) =>
          manager.setConfigOption(_key, configId: configId, value: value),
      setModel: (value) => manager.setModel(_key, value),
      setMode: (value) => manager.setMode(_key, value),
      setPermissionPolicy: (policy) =>
          manager.setPermissionPolicy(_key, policy),
      switchAgents: _sessionChanging
          ? const <AcpHandoffAgent>[]
          : _switchAgents,
      switchAgent: _handOffTo,
      sendPrompt: (text) async {
        final result = await manager.prompt(_key, [AcpTextContent(text)]);
        return result.stopReason;
      },
    );
    if (selectors.isEmpty) {
      return null;
    }
    final media = MediaQuery.of(context);
    final clampedScaler = media.textScaler.clamp(
      minScaleFactor: 1,
      maxScaleFactor: 1.3,
    );
    final rowHeight = (44 * clampedScaler.scale(1)).clamp(44.0, 58.0);
    return MediaQuery(
      data: media.copyWith(textScaler: clampedScaler),
      child: SizedBox(
        key: const ValueKey('acp-composer-controls'),
        height: rowHeight,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final labelMaxWidth = _AcpQuickSelector.labelMaxWidthFor(
              context,
              selectors,
              rowWidth: constraints.maxWidth,
            );
            return ScrollEdgeFade(
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: selectors.length,
                separatorBuilder: (_, _) =>
                    const SizedBox(width: _AcpQuickSelector.gap),
                itemBuilder: (context, index) {
                  final selector = selectors[index];
                  return _AcpQuickSelector(
                    key: selector.label == 'Permission'
                        ? const ValueKey('permission-mode-pill')
                        : ValueKey(selector.label),
                    selector: selector,
                    labelMaxWidth: labelMaxWidth,
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _openConfig() => showAcpConfigOptions(context, sessionKey: _key);

  /// Tool-call titles by id, used to label permission and elicitation
  /// prompts; empty when nothing is pending so the timeline is not walked.
  Map<String, String> _toolTitles(AcpSessionState session) {
    if (session.pendingPermissions.isEmpty &&
        session.pendingElicitations.isEmpty &&
        session.awaitingElicitations.isEmpty) {
      return const <String, String>{};
    }
    return <String, String>{
      for (final entry
          in session.timeline.entries.whereType<domain.AcpToolCallEntry>())
        if (entry.title?.trim().isNotEmpty ?? false)
          entry.toolCallId: entry.title!.trim(),
    };
  }

  String? _childLabel(AcpSessionState session, String id) {
    if (id == session.key.acpSessionId) return null;
    final child = session.timeline.entries
        .whereType<domain.AcpActivityRecord>()
        .where((record) => record.kind == 'child' && record.id == id)
        .firstOrNull;
    final live = session.childStates[id];
    final remembered = session.timeline.childLabels[id];
    final label = acpSubagentLabel(
      live?.title ?? child?.fields['title'] ?? remembered?.title,
      live?.description ??
          child?.fields['description'] ??
          remembered?.description,
    );
    return acpPermissionTitleText(label.name) ?? 'Subagent';
  }

  List<AcpPermissionPrompt> _prompts(
    AcpSessionState session,
    Map<String, String> toolTitles,
    List<ui.AcpTimelineEntry> entries,
  ) {
    if (session.pendingPermissions.isEmpty && session.pendingWrites.isEmpty) {
      return const <AcpPermissionPrompt>[];
    }
    final manager = ref.read(acpSessionManagerProvider);
    final toolCalls = session.pendingPermissions.isEmpty
        ? const <String, ui.AcpToolCall>{}
        : ui.acpToolCallsById(entries);
    String? hostLabel;
    if (ref.read(allHostsProvider.exists)) {
      hostLabel = ref
          .read(allHostsProvider)
          .asData
          ?.value
          .where((host) => host.id == session.key.hostId)
          .firstOrNull
          ?.label;
    }
    hostLabel ??= ref
        .read(sshServiceProvider)
        .getSessionsForHost(session.key.hostId)
        .firstOrNull
        ?.config
        .hostname;
    final trimmedHost = hostLabel?.trim();
    final hasHost = trimmedHost != null && trimmedHost.isNotEmpty;
    final parentLocationLine = [
      if (hasHost) trimmedHost,
      acpCwdSummary(session.cwd),
    ].join(' · ');
    final foreignLocationLine = hasHost ? trimmedHost : null;
    return [
      for (final pending in session.pendingPermissions)
        acpToolPromptFromSession(
          pending,
          onSelect: (optionId) =>
              manager.respondToPermission(_key, pending.requestKey, optionId),
          onCancel: () => manager.cancelPermission(_key, pending.requestKey),
          // A request borrowed from the session being loaded names a tool
          // call in that session: it is neither a subagent's nor one in this
          // transcript, even when the ids match.
          owner: pending.sessionId == _resumingSessionId
              ? _resumingSessionTitle
              : _childLabel(session, pending.sessionId),
          toolTitle: pending.sessionId == _resumingSessionId
              ? null
              : toolTitles[pending.toolCallId],
          reason: pending.sessionId == _resumingSessionId
              ? null
              : toolCalls[pending.toolCallId]?.reason,
          // Only attach this session's cwd when the request actually belongs
          // to this session; subagents and loading replacements may execute
          // in a different directory.
          locationLine: pending.sessionId == session.key.acpSessionId
              ? parentLocationLine
              : foreignLocationLine,
        ),
      for (final write in session.pendingWrites)
        AcpWritePermissionPrompt(
          stableKey: 'write:${write.sessionId}:${write.requestKey}',
          owner: _childLabel(session, write.sessionId),
          fileName: _basename(write.path),
          contentBytes: write.contentByteLength,
          onApprove: () => manager.approveWrite(_key, write.requestKey),
          onReject: () => manager.rejectWrite(_key, write.requestKey),
          revealContent: () =>
              manager.pendingWriteContent(_key, write.requestKey) ?? '',
        ),
    ];
  }

  Widget _elicitationSurface(
    AcpSessionState session,
    Map<String, String> toolTitles,
  ) {
    final manager = ref.read(acpSessionManagerProvider);
    return AcpElicitationSurface(
      agentLabel: session.providerLabel,
      anchorKey: _activityRequestKey,
      labelForSession: (id) => _childLabel(session, id),
      titleForScopedTool: (id, tool) =>
          toolTitles[domain.acpScopedToolId(
            id == _key.acpSessionId ? null : id,
            tool,
          )],
      elicitations: session.pendingElicitations,
      awaiting: session.awaitingElicitations,
      toolTitles: toolTitles,
      onAccept: (requestKey, content) =>
          manager.acceptElicitation(_key, requestKey, content: content),
      onDecline: (requestKey) => manager.declineElicitation(_key, requestKey),
      onCancel: (requestKey) => manager.cancelElicitation(_key, requestKey),
      onOpenUrl: (url) => launchUrl(url, mode: LaunchMode.externalApplication),
      onDismissAwaiting: (elicitationId) =>
          manager.dismissAwaitingElicitation(_key, elicitationId),
    );
  }

  /// Resolves a chat image to bounded bytes without ever implicitly fetching
  /// over the network.
  ///
  /// In-memory and `data:` images are handled by [AcpInlineImage] itself and
  /// never reach here. Same-host `file:` (or absolute-path) URIs are read via
  /// SFTP up to the shared inline image byte cap; `http(s)`/unknown URIs are
  /// never fetched and resolve to `null`.
  Future<Uint8List?> _resolveChatImage(ui.AcpImageContent image) async {
    final inline = image.bytes;
    if (inline != null) {
      return inline;
    }
    final uri = image.uri;
    if (uri == null || uri.isEmpty || uri.startsWith('data:')) {
      return null;
    }
    if (uri.startsWith('file:')) {
      final parsed = Uri.tryParse(uri);
      if (parsed == null) return null;
      if (parsed.host.isNotEmpty && parsed.host.toLowerCase() != 'localhost') {
        return null;
      }
      final String path;
      try {
        path = Uri.decodeComponent(parsed.path);
      } on FormatException {
        return null;
      }
      return path.startsWith('/') && !path.startsWith('//') && path != '/'
          ? _readRemoteImageBytes(path)
          : null;
    }
    if (uri.startsWith('/') && !uri.startsWith('//')) {
      return _readRemoteImageBytes(uri);
    }
    if (RegExp('^[A-Za-z]:/').hasMatch(uri)) {
      return _readRemoteImageBytes(uri);
    }
    // http(s) and unknown schemes are never fetched implicitly.
    return null;
  }

  /// Reads a same-host remote file over SFTP, bounded to the shared inline
  /// image byte cap. Oversized files (declared or streamed) resolve to `null`
  /// so a hostile path can never force an unbounded read into memory.
  Future<Uint8List?> _readRemoteImageBytes(String path) async {
    if (!mounted) return null;
    final sftp = await _ensureSftpClient();
    if (sftp == null) return null;
    return _remoteImages.read(sftp, path, maxBytes: kAcpMaxInlineImageBytes);
  }

  // A server-driven window switch can remove this chat under the viewer.
  int _imageViewers = 0;

  void _openImageViewer(ui.AcpImageContent image) {
    _imageViewers++;
    unawaited(
      ImageViewerScreen.open(
        context,
        title: acpImageViewerTitle(image),
        child: LayoutBuilder(
          builder: (context, constraints) => AcpInlineImage(
            image: image,
            resolver: _resolveChatImage,
            maxWidth: constraints.maxWidth,
            maxHeight: constraints.maxHeight,
            defaultDecodeDimension: kAcpMaxImageDecodeDimension,
            showFrame: false,
          ),
        ),
      ).whenComplete(() {
        _imageViewers--;
        if (!mounted && _imageViewers == 0) _remoteImages.dispose();
      }),
    );
  }

  void _openMarkdownLink(String text, String? href, String title) =>
      _openLink(href);

  /// Opens remote paths and `file:` URIs in SFTP, and web or mail links
  /// externally. Other schemes, such as local attachments, are ignored.
  void _openLink(String? href, {String? cwd}) {
    final target = href?.trim();
    if (target == null || target.isEmpty) return;
    final path = resolveAcpMarkdownPath(target);
    if (path != null) {
      unawaited(_openRemotePath(path, cwd: cwd));
      return;
    }
    final uri = Uri.tryParse(target);
    if (uri == null) return;
    switch (uri.scheme.toLowerCase()) {
      case 'http' || 'https' || 'mailto':
        unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
      default:
        return;
    }
  }

  ValueListenable<AcpTerminalDisplay?> _terminalDisplay(String terminalId) =>
      ref.read(acpSessionManagerProvider).terminalDisplay(_key, terminalId);

  ValueListenable<AcpTerminalDisplay?> Function(String)
  _terminalDisplayForSession(String child) =>
      (id) => ref
          .read(acpSessionManagerProvider)
          .terminalDisplay(_key, id, childSessionId: child);

  /// Shows embedded text in a viewer and opens linked resources like links.
  void _openResource(ui.AcpResourceRef resource, {String? cwd}) {
    final text = resource.text;
    if (text != null) {
      unawaited(_showResourceText(resource, text, cwd: cwd));
      return;
    }
    _openLink(resource.uri, cwd: cwd);
  }

  Future<McpUiResourcePayload> _readMcpUiResource({
    required String serverId,
    required String uri,
  }) => ref
      .read(acpSessionManagerProvider)
      .readMcpUiResource(_key, serverId: serverId, uri: uri);

  Future<Map<String, Object?>> _readMcpUiResourceRaw({
    required String serverId,
    required String uri,
  }) => ref
      .read(acpSessionManagerProvider)
      .readMcpUiResourceRaw(_key, serverId: serverId, uri: uri);

  Future<Map<String, Object?>> _callMcpUiTool({
    required String serverId,
    required String name,
    Map<String, Object?>? arguments,
  }) => ref
      .read(acpSessionManagerProvider)
      .callMcpUiTool(
        _key,
        serverId: serverId,
        name: name,
        arguments: arguments,
      );

  Future<void> _sendMcpUiMessage(List<AcpContentBlock> content) async {
    await ref
        .read(acpSessionManagerProvider)
        .promptWithMcpUiModelContext(_key, content);
  }

  void _updateMcpUiModelContext(
    String appId,
    List<AcpContentBlock> content, {
    String? title,
  }) => ref
      .read(acpSessionManagerProvider)
      .updateMcpUiModelContext(_key, appId, content, title: title);

  static Future<bool> _defaultOpenMcpLink(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  void _inspectMcpResourceText(ui.AcpResourceRef resource, String text) =>
      unawaited(_showResourceText(resource, text));

  AcpMcpAppActionsData? _cachedMcpAppActions;
  AcpMcpAppActionsData? _cachedInheritedMcpAppActions;

  AcpMcpAppActionsData _mcpAppActions(BuildContext context) {
    final inherited = AcpMcpAppActions.maybeOf(context);
    final cached = _cachedMcpAppActions;
    if (cached != null && _cachedInheritedMcpAppActions == inherited) {
      return cached;
    }
    final next = AcpMcpAppActionsData(
      readResource: _readMcpUiResource,
      readResourceRaw: _readMcpUiResourceRaw,
      callTool: _callMcpUiTool,
      sendMessage: _sendMcpUiMessage,
      updateModelContext: _updateMcpUiModelContext,
      openLink: inherited?.openLink ?? _defaultOpenMcpLink,
      inspectResourceText:
          inherited?.inspectResourceText ?? _inspectMcpResourceText,
      isWebViewSupported: inherited?.isWebViewSupported,
      webViewBuilder: inherited?.webViewBuilder,
    );
    _cachedInheritedMcpAppActions = inherited;
    _cachedMcpAppActions = next;
    return next;
  }

  /// Shows a resource whose contents the agent embedded, which may have no
  /// path this client can open.
  Future<void> _showResourceText(
    ui.AcpResourceRef resource,
    String text, {
    String? cwd,
  }) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheetContext) => AcpResourceTextSheet(
      resource: resource,
      text: text,
      onCopy: () => _copyToClipboard(text, 'Contents'),
      onOpenPath: (path) {
        Navigator.of(sheetContext).pop();
        unawaited(_openRemotePath(path, cwd: cwd));
      },
    ),
  );

  Future<void> _openRemotePath(
    String path, {
    String? cwd,
    bool literal = false,
  }) async {
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    final connectionId = _currentConnectionId();
    final location = Uri(
      path: '/sftp/${widget.hostId}',
      queryParameters: {
        'path': path,
        'cwd': ?(cwd ?? session?.cwd),
        if (connectionId != null) 'connectionId': '$connectionId',
        if (literal) 'literal': '1',
      },
    ).toString();
    // The browser closes with a message when the path cannot be opened.
    final error = await context.push<String>(location);
    if (error != null) _showSnack(error);
  }

  void _copyToClipboard(String value, String label) {
    unawaited(Clipboard.setData(ClipboardData(text: value)));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('$label copied')));
  }

  void _copyResource(ui.AcpResourceRef resource) =>
      _copyToClipboard(resource.uri, 'Resource');

  void _copyCode(String code) => _copyToClipboard(code, 'Code');

  void _openLocation(ui.AcpToolLocation location) =>
      unawaited(_openRemotePath(location.path));

  void _openSubagentFromThread(ui.AcpSubagentTranscriptEntry agent) =>
      _openSubagent(agent, focus: _search.focus);

  /// Opens the other end of a message between sessions, at that message.
  void _openLinkedMessage(ui.AcpLinkedMessage link) {
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    if (session == null) return;
    final shown = _history.view(session);
    final agent = acpSessionSubagents(
      shown.session,
      shown.entries,
    ).where((agent) => agent.launchToolCallId == link.groupId).firstOrNull;
    if (agent == null) return;
    _openSubagent(
      agent,
      focus: AcpThreadSearchFocus(
        entryIndex: 0,
        childKey: link.entryId,
        entryId: link.entryId,
        serial: 0,
      ),
    );
  }

  void _handleTargetAtTopChanged(bool value) {
    _targetAtTop = value;
    _publishScrollState();
  }

  void _handleReaderMoved(AcpThreadScrollAnchor row, double offset) {
    _scrollAnchor = row;
    _scrollOffset = offset;
    _publishScrollState();
  }

  void _handleExpandedActivitiesChanged(Set<String> expanded) {
    _expandedActivities = expanded;
    _publishScrollState();
  }

  void _handleLastVisibleEntryChanged(int index, String rowId) {
    _lastVisibleEntryIndex = index;
    _lastVisibleRowId = rowId;
  }

  void _handleForkAtPoint(AcpForkPoint point) => unawaited(_forkAt(point));

  /// Whether a plain hardware Enter sends the draft. The setting is read only
  /// where it is offered, so a phone never loads it.
  bool get _enterSends =>
      supportsChatEnterSends(defaultTargetPlatform) &&
      ref.watch(chatEnterSendsNotifierProvider);

  @override
  Widget build(BuildContext context) {
    ref.listen<Map<AcpSessionKey, AcpPendingComposerContext>>(
      acpPendingComposerContextProvider,
      (_, next) {
        if (next.containsKey(_key) ||
            (_key.bridgeId.isNotEmpty &&
                next.keys.any(
                  (k) =>
                      k.hostId == _key.hostId &&
                      k.providerId == _key.providerId &&
                      k.bridgeId == _key.bridgeId &&
                      (k.acpSessionId.isEmpty || _key.acpSessionId.isEmpty),
                ))) {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _consumePendingComposerContext(),
          );
        }
      },
    );
    final screen = _buildScreen(context);
    // Embedded chats use the terminal screen's shortcuts.
    if (widget.embedded) {
      return screen;
    }
    return AppShortcutScope(
      handlers: {
        AppShortcutAction.focusComposer: (_) =>
            _ownComposerFocusController.requestFocus(),
        // The content's own Cmd/Ctrl+F binding answers first while focus is
        // inside the chat; this covers Ctrl+Shift+F on Android and a chord
        // pressed with nothing focused.
        AppShortcutAction.find: (_) => _openSearch(),
        AppShortcutAction.openChanges: (_) {
          final session = ref
              .read(acpSessionManagerProvider)
              .state
              .byKeyValue(_key.value);
          if (session != null) {
            unawaited(_handleAction(_ChatAction.workingTreeChanges, session));
          }
        },
      },
      child: screen,
    );
  }

  Widget _buildScreen(BuildContext context) {
    final page = widget.embedded ? null : ModalRoute.settingsOf(context);
    if (page case Page(key: final LocalKey pageKey)) {
      ref.watch(pushPageFocusProvider(pageKey).notifier).report((
        hostId: _key.hostId,
        connectionId: null,
        sessionName: null,
        windowId: null,
        bridgeId: _key.bridgeId,
        acpSessionId: _key.acpSessionId,
      ));
    }

    final sessionProvider = acpSessionManagerStateProvider.select(
      (state) => switch (state.asData?.value) {
        final state? => _sessionIn(state),
        null => null,
      },
    );
    if (_watchHiddenSwitchAgents) {
      ref.listen(hiddenAgentToolsProvider(_key.hostId), (previous, next) {
        if (previous?.hasValue != true) return;
        // Discard both the menu and any lookup started with the old visibility.
        setState(() {
          _loadingSwitchAgents = null;
          _switchAgents = const [];
        });
        _syncSwitchAgents(ref.read(sessionProvider));
      });
    }
    ref.listen<AcpSessionState?>(sessionProvider, (previousSession, session) {
      if (session != null && session.key != _key) {
        _followSetupKey(session);
      }
      if (session == null && previousSession != null) {
        final failed =
            ref.read(acpSessionManagerProvider).setupFailure(_key) != null;
        if (failed) {
          // Its setup failed: this view says why and can start it again,
          // keeping what was typed.
          setState(() => _connecting = false);
        } else if (_key.acpSessionId.isEmpty) {
          // Closed while it was being set up: nothing is left to show.
          setState(() => _connecting = false);
          if (widget.embedded) widget.onEmbeddedSetupRemoved?.call();
        }
      }
      // Only a newly failed turn in this visible chat can prompt. Reopening
      // history, model changes and fresh ring snapshots must not re-offer it.
      final selectionChanged =
          (_usageFailure != null || session?.error?.resetTarget != null) &&
          _selectedUsageModel(previousSession) != _selectedUsageModel(session);
      if (selectionChanged ||
          previousSession?.key != session?.key ||
          previousSession?.activeModel != session?.activeModel ||
          !identical(_usageFailure?.error, session?.error)) {
        _usageFailure = null;
      }
      if (session != null &&
          previousSession?.key == session.key &&
          // The rejected turn may roll activeModel back in this very
          // update. The actual selection must still match the failed turn.
          session.error?.resetTarget != null &&
          !selectionChanged &&
          _usageTickerEnabled &&
          session.promptStatus == AcpPromptStatus.idle &&
          (!identical(previousSession?.error, session.error) ||
              previousSession?.promptStatus != AcpPromptStatus.idle) &&
          _isOnScreen() &&
          (WidgetsBinding.instance.lifecycleState == null ||
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.resumed)) {
        final origin = _usageConnection();
        if (origin != null && origin.hostId == session.key.hostId) {
          _usageFailure = (
            error: session.error!,
            connection: origin,
            at: DateTime.now(),
            revision: Object(),
            model: _selectedUsageModel(session),
          );
        }
      }
      _composer.updateSession(session);
      _syncClientCommands();
      _syncSwitchAgents(session);
      _syncInstalledAgentVersion(session);
      if (!identical(previousSession?.timeline, session?.timeline)) {
        _scheduleAutoScroll();
      }
      // A new session being set up takes attachments once the agent says
      // what it accepts, so open SFTP for their uploads already.
      if (session != null &&
          (session.status == AcpConnectionStatus.ready ||
              session.queuesPromptsDuringSetup)) {
        unawaited(_ensureSftpClient());
      }
    });

    // Keep the outer screen chrome (PopScope, AcpSessionRail, fold layout,
    // IncomingShareScope) scoped to session presence so streaming content
    // chunks only rebuild the conversation body inside Consumer below.
    ref.watch(sessionProvider.select((session) => session != null));
    _scheduleInitialScrollRestore();
    Widget wrapContent(Widget child) => _withChatZoom(
      CallbackShortcuts(
        // Cmd+F on Apple platforms, where Ctrl+F moves the text cursor.
        bindings: <ShortcutActivator, VoidCallback>{
          switch (defaultTargetPlatform) {
            TargetPlatform.iOS || TargetPlatform.macOS => const SingleActivator(
              LogicalKeyboardKey.keyF,
              meta: true,
            ),
            _ => const SingleActivator(LogicalKeyboardKey.keyF, control: true),
          }: _openSearch,
        },
        child: AcpChatPresence(
          onAway: () => _unread.depart(_seenSnapshot()),
          // No frames run while the app is hidden, so read the live session
          // rather than the last one built.
          onBack: ({required left, required hidden}) => setState(
            () => _unread.arrive(
              _key,
              left: left,
              hidden: hidden,
              current: acpSeenSnapshot(
                ref
                    .read(acpSessionManagerProvider)
                    .state
                    .byKeyValue(_key.value),
                null,
                followingTail: true,
              ),
            ),
          ),
          child: AcpTerminalOutputScope(
            resolver: _terminalDisplay,
            forSession: _terminalDisplayForSession,
            child: AcpSubagentActions(
              onStop: _stopSubagent,
              onOpen: _openLinkedSession,
              child: child,
            ),
          ),
        ),
      ),
    );

    final screenSize = MediaQuery.sizeOf(context);
    final fold = resolveDisplayFold(
      MediaQueryData(
        size: screenSize,
        displayFeatures: MediaQuery.displayFeaturesOf(context),
      ),
    );
    final hasVerticalFold = fold != null && fold.isVertical;
    final isWide =
        hasVerticalFold || screenSize.width >= kAgentChatWideBreakpoint;
    Widget buildScopedConversation({
      required bool showBack,
      required bool isWide,
    }) => Consumer(
      builder: (context, ref, _) {
        final session = ref.watch(sessionProvider);
        return _buildConversation(
          session,
          showBack: showBack,
          isWide: isWide,
          contentWrapper: wrapContent,
        );
      },
    );
    final conversation = isWide && !widget.embedded
        ? Scaffold(
            body: Row(
              children: [
                AcpSessionRail(
                  currentKey: _key,
                  width: hasVerticalFold ? fold.leadingPageExtent : null,
                ),
                if (hasVerticalFold) SizedBox(width: fold.thickness),
                Expanded(
                  child: buildScopedConversation(showBack: true, isWide: true),
                ),
              ],
            ),
          )
        : buildScopedConversation(showBack: !widget.embedded, isWide: false);
    // An already visible chat receives the share without pushing a route,
    // so the bridge has no navigation future to discard it on Back.
    final share = IncomingShareScope.maybeOf(context);
    final previousExit = _leaveSharedChat;
    _leaveSharedChat = share?.destination?.matches(_key) == true
        ? share?.onAgentExit
        : null;
    if (_leaveSharedChat == null) previousExit?.call();
    // All scopes receive a vetoed Back. Let the terminal dispatch it once
    // when it owns the route, so it cannot also collapse the window picker.
    return PopScope(
      canPop:
          !(_search.isOpen && defaultTargetPlatform == TargetPlatform.android),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          if (share != null && share.destination?.matches(_key) == true) {
            share.finish();
          }
        } else if (widget.chatActions?.parentHandlesBack != true) {
          _dismissChatOverlay();
        }
      },
      child: conversation,
    );
  }

  bool _dismissChatOverlay() {
    final menu = _permissionMenu;
    if (menu != null && menu.isOpen) {
      menu.close();
      return true;
    }
    if (_search.isOpen && defaultTargetPlatform == TargetPlatform.android) {
      _search.close();
      return true;
    }
    return false;
  }

  AcpNativePreviewSnapshot _buildNativePreview(
    List<ui.AcpTimelineEntry> entries,
    AcpStatusDisplay activity,
  ) {
    final lines = <AcpNativePreviewLine>[];
    void add(AcpNativePreviewLine line) {
      if (line.text.isEmpty) return;
      lines.insert(0, line);
      if (lines.length > 6) lines.removeLast();
    }

    for (final item in entries.reversed) {
      final entry = item is ui.AcpSubagentTranscriptEntry ? item.owner : item;
      if (entry == null) continue;
      switch (entry) {
        case ui.AcpUserPromptEntry(:final parts):
          final content = parts
              .map(
                (part) => switch (part) {
                  ui.AcpTextPart(:final text) => text,
                  ui.AcpImagePart() => '[image]',
                  ui.AcpAudioPart() => '[audio]',
                  ui.AcpResourcePart(:final resource) =>
                    '[${resource.displayName}]',
                },
              )
              .join(' ');
          add(
            AcpNativePreviewLine(
              kind: AcpNativePreviewKind.user,
              text: _boundedNativePreviewText(content),
            ),
          );
        case ui.AcpAssistantMessageEntry(:final markdown, :final status):
          add(
            AcpNativePreviewLine(
              kind: AcpNativePreviewKind.agent,
              text: _boundedNativePreviewText(markdown),
              active: status == ui.AcpStreamStatus.streaming,
            ),
          );
        case ui.AcpToolCallEntry(:final toolCall):
          add(
            AcpNativePreviewLine(
              kind: AcpNativePreviewKind.tool,
              text: _boundedNativePreviewText(toolCall.title),
              active:
                  toolCall.status == ui.AcpToolStatus.pending ||
                  toolCall.status == ui.AcpToolStatus.running,
            ),
          );
        case ui.AcpStatusEntry(:final message):
          add(
            AcpNativePreviewLine(
              kind: AcpNativePreviewKind.status,
              text: _boundedNativePreviewText(message),
            ),
          );
        case ui.AcpThoughtEntry(:final status):
          if (status == ui.AcpStreamStatus.streaming) {
            add(
              const AcpNativePreviewLine(
                kind: AcpNativePreviewKind.status,
                text: 'Thinking',
                active: true,
              ),
            );
          }
        case ui.AcpSubagentTranscriptEntry() ||
            ui.AcpPlanEntry() ||
            ui.AcpUsageEntry() ||
            ui.AcpQuestionResponseEntry() ||
            ui.AcpModelChangeEntry() ||
            ui.AcpInlineTerminalEntry():
          break;
      }
      if (lines.length >= 6) break;
    }
    // An empty chat is still the selected window. Never substitute another
    // conversation's output or the terminal that is paused underneath.
    if (lines.isEmpty) {
      add(
        AcpNativePreviewLine(
          kind: AcpNativePreviewKind.status,
          text:
              activity.label == 'ready' &&
                  entries.every((entry) => entry is ui.AcpUsageEntry)
              ? 'No messages yet'
              : activity.label,
        ),
      );
    }
    return AcpNativePreviewSnapshot(
      lines: lines,
      progressFraction: activity.progressFraction,
      indeterminate: activity.indeterminate,
    );
  }

  static final _nativePreviewMarkdownPunctuationPattern = RegExp('[`*_>#]');
  static final _nativePreviewWhitespacePattern = RegExp(r'\s+');

  String _boundedNativePreviewText(String value) {
    final normalized = value
        .replaceAll(_nativePreviewMarkdownPunctuationPattern, '')
        .replaceAll(_nativePreviewWhitespacePattern, ' ')
        .trim();
    if (normalized.length <= 180) return normalized;
    return '${normalized.substring(0, 179)}…';
  }

  Widget _buildConversation(
    AcpSessionState? session, {
    required bool showBack,
    required bool isWide,
    required Widget Function(Widget child) contentWrapper,
  }) {
    if (session == null) {
      if (widget.chatActions != null) {
        _scheduleHostedActivityChipSync(null);
      }
      // A find bar left open when the session went away would reappear, and
      // take the keyboard, when it comes back.
      if (_search.isOpen) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _search.close();
        });
      }
      final setupFailure = ref
          .read(acpSessionManagerProvider)
          .setupFailure(_key);
      final restartProviderLabel =
          _lastSession?.providerLabel ??
          acpBuiltinProviderForId(_key.providerId)?.label ??
          'agent';
      final content = _restartingSession
          ? AcpNativeStartingView(
              providerLabel: restartProviderLabel,
              resuming: true,
              detail: 'Restarting $restartProviderLabel…',
            )
          : _handingOffTo != null
          ? AcpNativeStartingView(
              providerLabel: _handingOffTo!,
              resuming: false,
              detail: 'Handing off to $_handingOffTo…',
            )
          : setupFailure != null
          ? _buildSetupFailure(setupFailure)
          : _connectError != null
          ? _buildConnectError(_connectError!)
          : _connecting
          ? const Center(child: CircularProgressIndicator())
          : Center(
              child: TextButton.icon(
                onPressed: _ensureConnected,
                icon: const Icon(Icons.refresh),
                label: const Text('Reconnect'),
              ),
            );
      return Scaffold(
        resizeToAvoidBottomInset: !widget.embedded,
        appBar: widget.embedded
            ? null
            : VerticalBarAppBar(
                AppBar(
                  automaticallyImplyLeading: showBack,
                  title: Text('Agent', style: FluttyTheme.displayMono()),
                ),
              ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: contentWrapper(content),
        ),
      );
    }

    _providerChatState?.syncSession(
      session,
      connectionId: _currentConnectionId(),
      ensureSftpClient: _ensureSftpClient,
    );
    // Wait for both the route and its panel. A dialog or preloaded view
    // can cover the first frame of a chat that already has session data.
    final request = _initialRequest;
    if (request != null) {
      if (session.key != _key ||
          !AcpRequestFocus.pending(session).contains(request)) {
        _initialRequest = null;
      } else if (_isOnScreen() && TickerMode.valuesOf(context).enabled) {
        _revealRequest(request.anchor);
      }
    }
    _lastSession = session;
    final baseEntries = _lastBaseEntries = _timelineMapperCache.map(session);
    final composerSession = _composerSession = switch (_composerSession) {
      final previous?
          when previous.copyWith(
                timeline: session.timeline,
                lastActivityAt: session.lastActivityAt,
              ) ==
              session =>
        previous,
      _ => session,
    };
    final inlineTerminals = _inlineTerminals.sessionsFor(_key);
    final liveEntries = _lastLiveEntries = _liveWithTerminals.of(
      baseEntries,
      inlineTerminals,
    );
    final history = _history.view(session);
    if (_lostPlaces != _history.lostPlaces) {
      _lostPlaces = _history.lostPlaces;
      _autoScroll = true;
      _awayFromLatest = false;
    }
    final entries = _lastEntries = identical(history.entries, baseEntries)
        ? liveEntries
        : history.hasLater
        ? history.entries
        : _historyWithTerminals.of(history.entries, inlineTerminals);
    _search.updateEntries(entries);
    final unread = _unread.evaluate(session, liveEntries);
    final activity = acpSessionActivityDisplay(session);
    _queuePreviewPublish(session, liveEntries, activity);
    final toolTitles = _toolTitles(session);
    final prompts = _prompts(session, toolTitles, liveEntries);
    final isMobile =
        Theme.of(context).platform == TargetPlatform.iOS ||
        Theme.of(context).platform == TargetPlatform.android;
    final focusedInlineTerminal = _focusedInlineTerminal;
    final showStandaloneInlineToolbar =
        !widget.embedded &&
        isMobile &&
        focusedInlineTerminal != null &&
        focusedInlineTerminal.isInteractive;

    final standaloneAppBar = widget.embedded
        ? null
        : _buildAppBar(session, activity, showBack: showBack, isWide: isWide);
    final verticalBarFreeBand = widget.embedded
        ? VerticalBarRailSpaceScope.maybeOf(context)
        : VerticalBarAppBar.resolveFreeBand(context, standaloneAppBar!);

    return Scaffold(
      resizeToAvoidBottomInset: !widget.embedded,
      appBar: standaloneAppBar == null
          ? null
          : VerticalBarAppBar(standaloneAppBar),
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            Expanded(
              child: contentWrapper(
                LayoutBuilder(
                  builder: (context, constraints) {
                    // A wide chat reads in a centred column about 100
                    // characters wide. The composer and banner text line up
                    // with it, leaving the gutter for the prompt rail.
                    final measure = acpReadingMeasure(context);
                    final gutter = acpColumnGutter(
                      constraints.maxWidth,
                      maxContentWidth: measure,
                    );
                    final hasVisiblePendingCard =
                        prompts.isNotEmpty ||
                        session.pendingElicitations.isNotEmpty;
                    final hasTerminalDisconnect =
                        session.status == AcpConnectionStatus.failed ||
                        session.status == AcpConnectionStatus.bridgeExpired ||
                        session.status == AcpConnectionStatus.providerExited;
                    final isStartingStatus =
                        session.status == AcpConnectionStatus.connecting ||
                        session.status == AcpConnectionStatus.initializing ||
                        session.status == AcpConnectionStatus.idle ||
                        session.status == AcpConnectionStatus.reconnecting;
                    // Providers such as Antigravity emit an initial
                    // usage_update before any turn begins, and `reconnecting`
                    // adds a synthetic `status-connection` entry; neither is
                    // conversation history. Keep the starting view steady
                    // instead of flickering to the top banner and an empty
                    // thread while reattaching.
                    final showsStartingEmptyView =
                        isStartingStatus &&
                        session.remoteWriter == null &&
                        entries.every(
                          (entry) =>
                              entry is ui.AcpUsageEntry ||
                              (entry is ui.AcpStatusEntry &&
                                  entry.id == 'status-connection'),
                        );
                    final composerVisible =
                        !(_search.isOpen &&
                            (_search.fieldFocused ||
                                _search.fieldFocusPending) &&
                            constraints.maxHeight <
                                kAgentChatSearchFoldsComposerBelow);
                    final applyBottomSafeArea =
                        !widget.embedded && !showStandaloneInlineToolbar;
                    final mediaQuery = MediaQuery.of(context);
                    final floatingSafeBottom = applyBottomSafeArea
                        ? resolveFloatingChatBottomSafeInset(
                            mediaQuery,
                            platform: Theme.of(context).platform,
                          )
                        : 0.0;
                    final floatingBottomControls = MediaQuery(
                      data: applyBottomSafeArea
                          ? mediaQuery.copyWith(
                              padding: mediaQuery.padding.copyWith(
                                bottom: floatingSafeBottom,
                              ),
                            )
                          : mediaQuery,
                      child: SafeArea(
                        top: false,
                        bottom: applyBottomSafeArea,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // Mounted even when empty (it then has no
                            // height): the elicitation surface must outlive its
                            // last request to report how that request ended.
                            _buildPendingPanel(
                              session,
                              prompts,
                              toolTitles,
                              gutter: gutter,
                            ),
                            // Search sits just above the composer, in thumb reach.
                            // In a short chat (a phone with its keyboard up) the
                            // composer folds away while the search field has
                            // focus, to leave the transcript room. In a very short
                            // one (a phone in landscape) the bar folds too while
                            // the composer has focus, since both would not fit.
                            // Both stay mounted and focusable: the terminal
                            // shell's keyboard, extra keys and paste still reach
                            // the composer, opening search again reaches the
                            // field, and focusing either brings it back. A tall
                            // chat keeps both, so the layout holds still as focus
                            // moves between them. Keyed, so the bar appearing
                            // above the composer never takes over the composer's
                            // element and remounts it.
                            if (_search.isOpen)
                              Visibility(
                                key: const ValueKey('acp-chat-search-slot'),
                                visible:
                                    !(_composerFocused &&
                                        !_search.fieldFocusPending &&
                                        constraints.maxHeight <
                                            kAgentChatComposerFoldsSearchBelow),
                                maintainState: true,
                                maintainFocusability: true,
                                child: AcpTranscriptSearchBar(
                                  controller: _search,
                                  gutter: gutter,
                                  bottomPadding: composerVisible
                                      ? 0
                                      : FluttyTheme.spacingSm,
                                ),
                              ),
                            // The take-over sits on the composer it unlocks, in
                            // thumb reach, and folds away with it.
                            if (_restartingSession)
                              _ResumeProgressBar(
                                key: const ValueKey(
                                  'acp-chat-restart-progress',
                                ),
                                text: 'restarting ${session.providerLabel}',
                                gutter: gutter,
                              )
                            else if (_resumingSessionTitle case final title?)
                              _ResumeProgressBar(
                                key: const ValueKey('acp-chat-resume-progress'),
                                text: 'loading $title',
                                gutter: gutter,
                              )
                            else if (_handingOffTo case final agent?)
                              _ResumeProgressBar(
                                key: const ValueKey(
                                  'acp-chat-handoff-progress',
                                ),
                                text: 'handing off to $agent',
                                gutter: gutter,
                              )
                            else if (session.pendingHandoffContext
                                case final handoff?
                                when composerVisible &&
                                    !_search.isOpen &&
                                    !hasVisiblePendingCard &&
                                    !hasTerminalDisconnect &&
                                    session.remoteWriter == null)
                              _PendingHandoffBar(
                                key: const ValueKey(
                                  'acp-chat-handoff-context-banner',
                                ),
                                handoff: handoff,
                                gutter: gutter,
                                onDismiss: () => ref
                                    .read(acpSessionManagerProvider)
                                    .clearPendingHandoffContext(_key),
                              ),
                            // Search can temporarily cover the offer. Keep its
                            // single recheck and expiry tied to the failed turn.
                            if (_usageFailure case final failure?)
                              Offstage(
                                key: ObjectKey(failure.revision),
                                offstage:
                                    !composerVisible ||
                                    _search.isOpen ||
                                    hasVisiblePendingCard ||
                                    hasTerminalDisconnect ||
                                    session.remoteWriter != null ||
                                    !session.attached ||
                                    session.status !=
                                        AcpConnectionStatus.ready ||
                                    session.promptStatus !=
                                        AcpPromptStatus.idle,
                                child: _buildUsageReset(session, gutter),
                              ),
                            if (_outdatedRestartOffer(session) case final offer?
                                when composerVisible &&
                                    !_search.isOpen &&
                                    !hasVisiblePendingCard &&
                                    !hasTerminalDisconnect &&
                                    session.remoteWriter == null &&
                                    !_sessionChanging)
                              Padding(
                                padding: EdgeInsets.fromLTRB(
                                  gutter + FluttyTheme.spacingSm,
                                  0,
                                  gutter + FluttyTheme.spacingSm,
                                  FluttyTheme.spacingXs,
                                ),
                                child: AgentOutdatedRestartBanner(
                                  offer: offer,
                                  onRestart: () => unawaited(_restartSession()),
                                  onDismiss: () => setState(
                                    () => _dismissedOutdatedOfferKey =
                                        offer.dismissalKey,
                                  ),
                                ),
                              ),
                            if (session.remoteWriter case final writer?
                                when composerVisible)
                              AcpWriterLeaseBanner(
                                key: const ValueKey(
                                  'acp-chat-writer-lease-banner',
                                ),
                                writer: writer,
                                gutter: gutter,
                                busy: _takingOver,
                                failed: _takeOverFailed,
                                onTakeOver: () => unawaited(_takeOver()),
                                onRefresh: () => ref
                                    .read(acpSessionManagerProvider)
                                    .refreshHeldSession(_key),
                              ),
                            AnimatedSize(
                              duration:
                                  MediaQuery.maybeDisableAnimationsOf(
                                        context,
                                      ) ??
                                      false
                                  ? Duration.zero
                                  : const Duration(milliseconds: 160),
                              curve: Curves.easeOutCubic,
                              alignment: Alignment.bottomCenter,
                              child:
                                  session.mcpUiModelContexts.isNotEmpty &&
                                      composerVisible
                                  ? Padding(
                                      padding: EdgeInsets.symmetric(
                                        horizontal: gutter,
                                      ),
                                      child: AcpMcpUiModelContextBar(
                                        contexts: session.mcpUiModelContexts,
                                        onClear: () => ref
                                            .read(acpSessionManagerProvider)
                                            .clearMcpUiModelContext(_key),
                                      ),
                                    )
                                  : const SizedBox.shrink(),
                            ),
                            // Above the running box, so the box stays on the
                            // composer whether or not prompts are offered.
                            if (composerVisible && session.remoteWriter == null)
                              AcpPromptSuggestionsBar(
                                key: const ValueKey(
                                  'acp-chat-suggestions-slot',
                                ),
                                suggestions: session.promptSuggestions,
                                composer: _composer,
                                gutter: gutter + kAcpMessageThreadPadding.left,
                                onSelected: (_) =>
                                    (widget.composerFocusController ??
                                            _ownComposerFocusController)
                                        .requestFocus(),
                              ),
                            if (!_search.isOpen &&
                                composerVisible &&
                                !hasVisiblePendingCard &&
                                (widget.hostsActivityInBottomBar ||
                                    constraints.maxHeight >= 220))
                              _buildOngoingActivity(
                                session,
                                liveEntries,
                                constraints.maxHeight * .24,
                                gutter: gutter,
                              )
                            else if (widget.chatActions != null)
                              _clearHostedActivityChip(),
                            if (!widget.suppressStatusBanner &&
                                hasTerminalDisconnect &&
                                composerVisible &&
                                constraints.maxHeight >= 260)
                              Padding(
                                padding: EdgeInsets.fromLTRB(
                                  gutter + kAcpMessageThreadPadding.left,
                                  6,
                                  gutter + kAcpMessageThreadPadding.right,
                                  0,
                                ),
                                child: _DisconnectRecoveryCard(
                                  message: _disconnectRecoveryMessage(
                                    session,
                                    entries,
                                  ),
                                  onReconnect: _ensureConnected,
                                ),
                              ),
                            if (composerVisible) _sharedDraft(context, gutter),
                            Flexible(
                              child: _composerMemo(
                                (
                                  _composerRevision,
                                  composerSession,
                                  _currentConnectionId(),
                                  _enterSends,
                                  composerVisible,
                                  gutter,
                                ),
                                () => Visibility(
                                  key: const ValueKey('acp-chat-composer-slot'),
                                  visible: composerVisible,
                                  maintainState: true,
                                  maintainFocusability: true,
                                  child: Focus(
                                    canRequestFocus: false,
                                    skipTraversal: true,
                                    onFocusChange: (focused) {
                                      if (focused != _composerFocused) {
                                        setState(
                                          () => _composerFocused = focused,
                                        );
                                      }
                                    },
                                    child: Padding(
                                      padding: EdgeInsets.symmetric(
                                        horizontal: gutter,
                                      ),
                                      child: AcpComposer(
                                        controller: _composer,
                                        attachmentActions: _attachmentActions(
                                          composerSession,
                                        ),
                                        focusController:
                                            widget.composerFocusController ??
                                            _ownComposerFocusController,
                                        controls: _buildQuickConfigControls(
                                          composerSession,
                                        ),
                                        enterSends: _enterSends,
                                        onSteerQueuedPrompt:
                                            (key, id, {expectedTurnToken}) =>
                                                unawaited(
                                                  _steerQueuedPrompt(
                                                    key,
                                                    id,
                                                    expectedTurnToken:
                                                        expectedTurnToken,
                                                  ),
                                                ),
                                        onSteerFallbackToQueue:
                                            _notifySteerFallbackIfQueued,
                                        useBottomSafeArea: false,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                    return Column(
                      children: [
                        if (!showsStartingEmptyView)
                          ?_buildBanner(
                            session,
                            activity,
                            gutter: gutter,
                            hasVisiblePendingCard: hasVisiblePendingCard,
                          ),
                        if (session.notices case [
                          final notice,
                          ...final remainingNotices,
                        ])
                          Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: gutter + FluttyTheme.spacingMd,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxHeight: constraints.maxHeight * 0.22,
                                    ),
                                    child: SingleChildScrollView(
                                      child: Semantics(
                                        liveRegion: true,
                                        child: AcpStatusEntryView(
                                          entry: ui.AcpStatusEntry(
                                            id: 'live-notice',
                                            message: notice.title,
                                            detail: notice.description,
                                            severity: switch (notice.severity) {
                                              'error' =>
                                                ui.AcpStatusSeverity.error,
                                              'warning' =>
                                                ui.AcpStatusSeverity.warning,
                                              _ => ui.AcpStatusSeverity.info,
                                            },
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (remainingNotices.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      left: FluttyTheme.spacingXs,
                                    ),
                                    child: _NoticeQueueBadge(
                                      remainingCount: remainingNotices.length,
                                    ),
                                  ),
                                IconButton(
                                  tooltip: 'Dismiss notice',
                                  icon: const Icon(Icons.close),
                                  onPressed: () => ref
                                      .read(acpSessionManagerProvider)
                                      .dismissNotice(_key, notice),
                                ),
                              ],
                            ),
                          ),
                        Expanded(
                          child: _FloatingBottomOverlayHost(
                            overlay: floatingBottomControls,
                            contentBuilder: (context, bottomInset) =>
                                AcpInlineTerminalScope(
                                  resolve: (id) =>
                                      _inlineTerminals.byId(_key, id),
                                  onRunAgain: (run) =>
                                      _runInlineTerminalCommand(
                                        run.command,
                                        sendToAgent: run.sendToAgent,
                                        cwd: run.cwd,
                                      ),
                                  focusController:
                                      widget.composerFocusController ??
                                      _ownComposerFocusController,
                                  keyboardToolbarController:
                                      widget
                                          .composerFocusController
                                          ?.keyboardToolbarController ??
                                      _inlineTerminalToolbar,
                                  terminalTheme: widget.preferredTerminalTheme,
                                  onFocusedTerminalChanged:
                                      _handleFocusedInlineTerminalChanged,
                                  child: _buildTranscript(
                                    session,
                                    entries,
                                    unread,
                                    history: history,
                                    showsStartingEmptyView:
                                        showsStartingEmptyView,
                                    measure: measure,
                                    gutter: gutter,
                                    bottomInset: bottomInset,
                                    verticalBarFreeBand: verticalBarFreeBand,
                                    showTopFloatingArtifacts:
                                        constraints.maxHeight >= 220,
                                  ),
                                ),
                          ),
                        ),
                        if (showStandaloneInlineToolbar)
                          KeyboardToolbar(
                            controller: _inlineTerminalToolbar,
                            terminal: focusedInlineTerminal.terminal,
                            onKeyPressed: _ownComposerFocusController
                                .notifyInlineTerminalKeyPressed,
                            onPasteRequested: () => unawaited(
                              _pasteClipboardIntoFocusedInlineTerminal(),
                            ),
                            terminalFocusNode: _ownComposerFocusController
                                .activeInlineTerminalFocusNode,
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  AppBar _buildAppBar(
    AcpSessionState session,
    AcpStatusDisplay activity, {
    required bool showBack,
    required bool isWide,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final canTapTitle = !widget.embedded && !isWide;
    final scaler = MediaQuery.textScalerOf(context);
    final titleHeight = scaler.scale(15) * 1.3;
    final subtitleHeight = scaler.scale(12) * 1.3;
    final statusColor = acpStatusColor(
      colorScheme,
      activity.isReady && !activity.needsInput
          ? AcpStatusTone.neutral
          : activity.tone,
      background: theme.scaffoldBackgroundColor,
    );
    return AppBar(
      automaticallyImplyLeading: showBack,
      toolbarHeight: math.max(
        kToolbarHeight,
        titleHeight + subtitleHeight + 14,
      ),
      leadingWidth: showBack ? 48 : null,
      titleSpacing: 0,
      title: Tooltip(
        message: canTapTitle ? 'Switch agent session' : '',
        child: InkWell(
          onTap: canTapTitle
              ? () => showAcpSessionSwitcher(context, currentKey: _key)
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 4,
              vertical: FluttyTheme.spacingXs,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        acpSessionDisplayTitle(session),
                        style: FluttyTheme.displayMono(
                          fontSize: 15,
                          color: colorScheme.onSurface,
                        ).copyWith(height: 1.3),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      LayoutBuilder(
                        builder: (context, subtitleConstraints) {
                          final style = FluttyTheme.monoStyle.copyWith(
                            height: 1.3,
                            fontSize: 12,
                            color: colorScheme.onSurfaceVariant,
                          );
                          final status = style.copyWith(
                            color: statusColor,
                            fontWeight: activity.isReady
                                ? FontWeight.w400
                                : FontWeight.w600,
                          );
                          // Drop whole context segments before shortening the
                          // activity. Never put an ellipsis against the status.
                          final prefix = '${session.providerLabel} · ';
                          final full =
                              '$prefix${acpCwdSummary(session.cwd)} · ';
                          bool fits(String text) {
                            final painter = TextPainter(
                              text: TextSpan(
                                style: style,
                                children: [
                                  TextSpan(text: text),
                                  TextSpan(text: activity.label, style: status),
                                ],
                              ),
                              textScaler: scaler,
                              textDirection: Directionality.of(context),
                              maxLines: 1,
                            )..layout();
                            final fits =
                                painter.width <= subtitleConstraints.maxWidth;
                            painter.dispose();
                            return fits;
                          }

                          final contextLabel = fits(full)
                              ? full
                              : fits(prefix)
                              ? prefix
                              : null;
                          return Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (contextLabel != null)
                                Text(contextLabel, style: style, maxLines: 1),
                              Flexible(
                                child: Text(
                                  activity.label,
                                  style: status,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                  ),
                ),
                if (canTapTitle) const Icon(Icons.expand_more, size: 20),
              ],
            ),
          ),
        ),
      ),
      actions: [
        IconButton(
          tooltip: 'Search chat',
          icon: const Icon(Icons.search),
          onPressed: _openSearch,
        ),
        if (!widget.embedded)
          IconButton(
            tooltip: 'MonkeyMux windows',
            icon: const Icon(Icons.window_outlined),
            onPressed: _openMonkeyMuxWindows,
          ),
        _buildOverflowMenu(session),
      ],
    );
  }

  // activeModel describes the last turn. The picker can already point at
  // another model even while that turn's error is still in session state.
  String? _selectedUsageModel(AcpSessionState? session) => session == null
      ? null
      : resolveAcpSessionModel(
          providerId: session.key.providerId,
          configOptions: session.configOptions,
          modelState: session.modelState,
        )?.id;

  SshSession? _usageConnection() {
    final ssh = ref.read(sshServiceProvider);
    return widget.connectionId == null
        ? ssh.getSessionsForHost(_key.hostId).singleOrNull
        : ssh.getSession(widget.connectionId!);
  }

  Widget? _buildUsageReset(AcpSessionState session, double gutter) {
    final failure = _usageFailure;
    final target = failure?.error.resetTarget;
    if (failure == null ||
        target == null ||
        !identical(failure.error, session.error) ||
        !identical(failure.connection, _usageConnection())) {
      return null;
    }
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: gutter + FluttyTheme.spacingSm),
      child: AcpUsageResetBanner(
        key: ObjectKey(failure.revision),
        onReviewing: (reviewing) {
          if (reviewing) {
            _reviewingUsage = failure.revision;
          } else if (identical(_reviewingUsage, failure.revision)) {
            _reviewingUsage = null;
          }
        },
        failedAt: failure.at,
        session: failure.connection,
        target: target,
        isCurrent: () =>
            _isOnScreen() &&
            _usageTickerEnabled &&
            session.key == _key &&
            identical(_usageFailure?.revision, failure.revision) &&
            _selectedUsageModel(_lastSession) == failure.model &&
            identical(_usageConnection(), failure.connection),
        onDismiss: () {
          if (mounted && identical(_usageFailure?.revision, failure.revision)) {
            setState(() => _usageFailure = null);
          }
        },
      ),
    );
  }

  Widget? _buildBanner(
    AcpSessionState session,
    AcpStatusDisplay activity, {
    required double gutter,
    required bool hasVisiblePendingCard,
  }) {
    if (widget.suppressStatusBanner) return null;
    // A read-only chat explains itself beside the composer instead.
    if (session.remoteWriter != null) return null;
    if (session.status != AcpConnectionStatus.ready) {
      return _buildSessionStatusBanner(session, gutter: gutter);
    }
    // The agent reports it is signed out: offer sign-in before a prompt
    // fails on it, along with a quick refresh for out-of-band auth.
    if (session.authStatus?.state == AcpAuthState.unauthenticated &&
        session.promptStatus == AcpPromptStatus.idle) {
      return _SessionStatusBanner(
        gutter: gutter,
        message: _refreshingAuth
            ? 'checking sign-in'
            : 'agent sign-in required',
        icon: Icons.lock_outline,
        tone: AcpStatusTone.warning,
        transitioning: _refreshingAuth,
        secondaryActionIcon: Icons.refresh,
        secondaryActionTooltip: 'Refresh sign-in status',
        secondaryActionBusy: _refreshingAuth,
        onSecondaryAction: _refreshingAuth
            ? null
            : () => unawaited(_refreshAuth(session)),
        actionLabel: 'Sign in',
        onAction: _refreshingAuth ? null : () => unawaited(_signIn(session)),
      );
    }
    // In standalone chat, the AppBar already shows `waiting for input` in
    // Alert Red; skip the duplicate top banner when the decision card itself
    // is visible right above the composer.
    if (!widget.embedded && activity.needsInput && hasVisiblePendingCard) {
      return null;
    }
    if (!activity.isReady && activity.label != 'working') {
      return _SessionStatusBanner(
        gutter: gutter,
        message: switch (activity.label) {
          'sending' => 'sending prompt',
          'cancelling' => 'cancelling current turn',
          _ => activity.label,
        },
        icon: activity.icon,
        tone: activity.tone,
        transitioning:
            session.promptStatus != AcpPromptStatus.idle &&
            !activity.needsInput,
        progressFraction: widget.embedded ? null : activity.progressFraction,
        indeterminateProgress: !widget.embedded && activity.indeterminate,
      );
    }
    return null;
  }

  Widget _buildStartingView(AcpSessionState session) {
    final resumingExistingSession =
        session.status == AcpConnectionStatus.reconnecting ||
        session.key.acpSessionId.isNotEmpty;
    return AcpNativeStartingView(
      providerLabel: session.providerLabel,
      resuming: resumingExistingSession,
      detail: session.queuesPromptsDuringSetup
          ? 'Connecting. Your first message will queue.'
          : resumingExistingSession
          ? 'Reattaching to remote session…'
          : switch (session.status) {
              AcpConnectionStatus.initializing =>
                'Starting ${session.providerLabel}…',
              _ => 'Connecting to ${session.providerLabel}…',
            },
    );
  }

  List<WindowLinkedArtifact> get _effectiveLinkedArtifacts =>
      widget.linkedArtifacts ??
      (widget.embedded
          ? const <WindowLinkedArtifact>[]
          : _standaloneLinkedArtifacts);

  void _openEffectiveLinkedArtifactsSheet() {
    if (widget.onOpenLinkedArtifacts case final open?) {
      open();
      return;
    }
    unawaited(_openStandaloneLinkedArtifactsSheet());
  }

  Future<void> _openEffectiveLinkedArtifactFile(
    WindowLinkedArtifact artifact,
  ) async {
    if (widget.onOpenLinkedArtifactFile case final openFile?) {
      await openFile(artifact);
      return;
    }
    final path = artifact.path?.trim();
    if (path == null || path.isEmpty) return;
    await _openRemotePath(path, literal: true);
  }

  Widget _buildTranscript(
    AcpSessionState session,
    List<ui.AcpTimelineEntry> entries,
    AcpUnreadState? unread, {
    required AcpChatHistoryView history,
    required bool showsStartingEmptyView,
    required double measure,
    required double gutter,
    required double bottomInset,
    required Rect? verticalBarFreeBand,
    bool showTopFloatingArtifacts = true,
  }) {
    final linkedArtifacts = _effectiveLinkedArtifacts;
    final showArtifactPills = ref.watch(
      showLinkedArtifactPillsNotifierProvider,
    );
    final showsFloatingArtifacts =
        showArtifactPills &&
        showTopFloatingArtifacts &&
        linkedArtifacts.isNotEmpty &&
        !_search.isOpen;
    final floatingBarHeight = linkedArtifactFloatingBarHeightOf(context);
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final floatingBarTop = _stickyPromptVisible
        ? kAcpThreadStickyPromptHeight + 4
        : 4.0;
    return Stack(
      children: [
        if (showsStartingEmptyView)
          Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: _buildStartingView(session),
          )
        // Providers such as Antigravity emit an initial usage_update before any
        // turn begins; usage alone is not conversation history.
        else if (entries.every((entry) => entry is ui.AcpUsageEntry))
          Padding(
            padding: EdgeInsets.only(
              top: showsFloatingArtifacts ? floatingBarHeight : 0,
              bottom: bottomInset,
            ),
            child: _AcpEmptyConversation(
              providerLabel: session.providerLabel,
              cwd: acpCwdSummary(session.cwd),
              embedded: widget.embedded,
              enterSends: _enterSends,
            ),
          )
        else
          NotificationListener<ScrollMetricsNotification>(
            onNotification: (notification) {
              _scheduleAutoScroll();
              // A resize moves the offset by correcting it, which notifies no
              // scroll listener.
              if (notification.depth == 0) _publishScrollState();
              return false;
            },
            child: NotificationListener<ScrollNotification>(
              onNotification: _handleTranscriptScroll,
              child: VerticalBarRailSpaceScope(
                freeBand: verticalBarFreeBand,
                child: AcpMessageThread(
                  entries: entries,
                  padding: showsFloatingArtifacts
                      ? kAcpMessageThreadPadding.copyWith(
                          top: kAcpMessageThreadPadding.top + floatingBarHeight,
                        )
                      : kAcpMessageThreadPadding,
                  // Kept while a steer is in flight, so queued headers keep their
                  // layout; Steer is disabled instead.
                  onSteerQueuedPrompt: session.initialization != null
                      ? (id) => unawaited(_steerQueuedPrompt(session.key, id))
                      : null,
                  canSteerQueuedPrompt: session.canSteerQueuedPrompt,
                  steeringMessageId: session.steeringMessageId,
                  editingQueuedMessageId: session.editingQueuedMessageId,
                  onEditQueuedPrompt: (id) {
                    if (_composer.beginEditingQueuedPrompt(id)) {
                      widget.composerFocusController?.showKeyboard();
                    }
                  },
                  onCancelQueuedPrompt: _composer.cancelQueuedPrompt,
                  controller: _scroll,
                  maxContentWidth: measure,
                  bottomOverlayInset: bottomInset,
                  earlierMessages: history.needsAgent
                      ? _earlierMessages(session)
                      : null,
                  history: _threadHistory(session, history),
                  followTail: _autoScroll,
                  // Search steers the scroll position while it is open.
                  showsPromptRail: !_search.isOpen,
                  awayFromLatest: _awayFromLatest,
                  onJumpToLatest: _handleJumpToLatest,
                  searchFocus: _summaryFocus(
                    entries,
                    _search.isOpen
                        ? _search.focus
                        : (_activitySession == _key ? _activityFocus : null),
                  ),
                  onStickyPromptTap: _handleStickyPromptTap,
                  footer:
                      session.promptStatus == AcpPromptStatus.idle &&
                          !session.backgroundWork.agentTurn
                      ? null
                      : IgnorePointer(
                          key: const ValueKey('acp-running-cursor'),
                          child: CursorBlock(
                            color: Theme.of(context).colorScheme.primary,
                            size: 12,
                          ),
                        ),
                  imageResolver: _resolveChatImage,
                  onTapImage: _openImageViewer,
                  onOpenResource: _openResource,
                  onCopyResource: _copyResource,
                  mcpAppActions: _mcpAppActions(context),
                  onTapLink: _openMarkdownLink,
                  onCopyCode: _copyCode,
                  onInsertCommand:
                      _sessionChanging ||
                          session.remoteWriter != null ||
                          session.editingQueuedMessageId != null
                      ? null
                      : _insertShellCommand,
                  onOpenLocation: _openLocation,
                  onOpenSubagent: _openSubagentFromThread,
                  onOpenLinkedMessage: _openLinkedMessage,
                  initialTargetAtTop: _targetAtTop,
                  onTargetAtTopChanged: _handleTargetAtTopChanged,
                  initialScrollAnchor: _scrollAnchor,
                  onReaderMoved: _handleReaderMoved,
                  initialExpandedActivities: _expandedActivities,
                  onExpandedActivitiesChanged: _handleExpandedActivitiesChanged,
                  onLastVisibleEntryChanged: _handleLastVisibleEntryChanged,
                  unreadDivider: _unreadDivider(unread, entries),
                  unreadJumpSerial: _unread.jumpSerial,
                  onUnreadDividerPositionChanged:
                      _handleUnreadDividerPositionChanged,
                  onStickyPromptVisibilityChanged:
                      _handleStickyPromptVisibilityChanged,
                  entryActions: AcpEntryActions(
                    forkPoints: _forkPointsOf(session, history),
                    onCopy: _copyToClipboard,
                    onFork: _handleForkAtPoint,
                    rewindCursors: _rewindCursorsOf(session, history),
                    onEdit: (edit) => unawaited(_editSentMessage(edit)),
                  ),
                ),
              ),
            ),
          ),
        // Floating linked-artifact pills at the top of the transcript (below
        // the sticky prompt when shown). Keeps titles untouched everywhere.
        if (showsFloatingArtifacts)
          AnimatedPositioned(
            duration: disableAnimations
                ? Duration.zero
                : const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            top: floatingBarTop,
            left: 0,
            right: 0,
            child: LinkedArtifactFloatingBar(
              barKey: const ValueKey('agent-chat-floating-artifacts'),
              artifacts: linkedArtifacts,
              horizontalPadding: gutter + kAcpMessageThreadPadding.left,
              onOpenSheet: _openEffectiveLinkedArtifactsSheet,
              onOpenFile: _openEffectiveLinkedArtifactFile,
            ),
          ),
        // Floating unread pill at the top of the transcript (below the sticky
        // prompt and linked-artifact pills when shown). Automatically hidden
        // while the unread divider is already visible on screen or scrolled
        // below the viewport.
        if (unread != null &&
            !_unread.digestDismissed &&
            !_search.isOpen &&
            (unread.dividerEntryIndex == null ||
                _unreadDividerPosition ==
                    AcpUnreadDividerPosition.aboveViewport))
          AnimatedPositioned(
            duration: disableAnimations
                ? Duration.zero
                : const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            top:
                floatingBarTop +
                (showsFloatingArtifacts ? floatingBarHeight : 0),
            // The transcript runs on behind the floating dock; the pill's room
            // ends at the dock's top.
            bottom: bottomInset + 4,
            left: gutter + kAcpMessageThreadPadding.left,
            right: gutter + kAcpMessageThreadPadding.right,
            child: Align(
              alignment: Alignment.topCenter,
              child: AcpUnreadDigestBar(
                state: unread,
                onJump: () => setState(_unread.jumpToDivider),
                onDismiss: () => setState(_unread.dismissDigest),
              ),
            ),
          ),
      ],
    );
  }

  Widget _withChatZoom(Widget child) {
    final size = widget.preferredFontSize;
    final family = widget.preferredFontFamily;
    final commit = widget.onFontSizeCommitted;
    return Consumer(
      builder: (context, ref, _) => _AgentChatZoomSurface(
        fontSize: clampAgentChatFontSize(
          size ?? ref.watch(fontSizeNotifierProvider),
        ),
        fontFamily:
            family ?? ref.watch(fontFamilyNotifierProvider) ?? 'monospace',
        onFontSizeCommitted:
            commit ??
            (size) => unawaited(
              ref.read(fontSizeNotifierProvider.notifier).setFontSize(size),
            ),
        child: child,
      ),
    );
  }

  // Search still indexes the whole conversation. In the parent, highlight the
  // doorway. Opening it takes the reader directly to the matching child row.
  AcpThreadSearchFocus? _summaryFocus(
    List<ui.AcpTimelineEntry> entries,
    AcpThreadSearchFocus? focus,
  ) {
    if (focus == null) return null;
    final entry = entries.elementAtOrNull(focus.entryIndex);
    if (entry is! ui.AcpSubagentTranscriptEntry) return focus;
    return AcpThreadSearchFocus(
      entryIndex: focus.entryIndex,
      childKey: entry.id,
      entryId: entry.id,
      serial: focus.serial,
    );
  }

  void _openSubagent(
    ui.AcpSubagentTranscriptEntry agent, {
    AcpThreadSearchFocus? focus,
  }) {
    if (!mounted) return;
    final key = _key;
    final manager = ref.read(acpSessionManagerProvider);
    var selected = agent;
    AcpThreadSearchFocus? windowFocus;
    if (focus != null) {
      for (final candidate in [agent, ...ui.acpSubagents(agent.entries)]) {
        final index = candidate.windowEntries.indexWhere(
          (entry) => entry.id == focus.entryId,
        );
        if (index < 0) continue;
        selected = candidate;
        windowFocus = AcpThreadSearchFocus(
          entryIndex: index,
          childKey: focus.childKey,
          entryId: focus.entryId,
          serial: focus.serial,
        );
        break;
      }
    }
    final selectedId = selected.launchToolCallId;
    final ownerScope = selected.sessionId;
    String? directory() => ownerScope == null
        ? null
        : manager.childWorkingDirectory(key, ownerScope);
    final mcpActions = _mcpAppActions(context).readOnly;
    ValueListenable<AcpTerminalDisplay?> subagentResolver(String id) =>
        manager.terminalDisplay(key, id, childSessionId: ownerScope);
    ValueListenable<AcpTerminalDisplay?> Function(String) subagentForSession(
      String scope,
    ) =>
        (id) => manager.terminalDisplay(key, id, childSessionId: scope);
    void subagentTapLink(String _, String? href, String? _) =>
        _openLink(href, cwd: directory());
    void subagentOpenResource(ui.AcpResourceRef resource) =>
        _openResource(resource, cwd: directory());
    void subagentOpenLocation(ui.AcpToolLocation location) =>
        unawaited(_openRemotePath(location.path, cwd: directory()));
    final route = MaterialPageRoute<void>(
      builder: (context) => AcpSubagentWindow(
        sessionKey: key,
        launchId: selectedId,
        title: selected.title,
        fallbackAgentLabel: selected.agentLabel,
        fallbackAgentProviderId: selected.agentProviderId,
        fallbackModelLabel: selected.modelLabel,
        withHistory: _history.subagent(selectedId),
        initiallyFollowTail: windowFocus == null,
        buildThread: (conversation, followTail, setFollowing) => _withChatZoom(
          AcpTerminalOutputScope(
            resolver: subagentResolver,
            forSession: subagentForSession,
            child: Builder(
              builder: (context) => AcpMessageThread(
                entries: conversation,
                maxContentWidth: acpReadingMeasure(context),
                followTail: followTail,
                awayFromLatest: !followTail,
                onJumpToLatest: () => setFollowing(true),
                onStickyPromptTap: () => setFollowing(false),
                searchFocus: windowFocus,
                onOpenSubagent: _openSubagent,
                onOpenLinkedMessage: _openLinkedMessage,
                imageResolver: _resolveChatImage,
                onTapImage: _openImageViewer,
                onTapLink: subagentTapLink,
                onOpenResource: subagentOpenResource,
                onOpenLocation: subagentOpenLocation,
                onCopyCode: _copyCode,
                onCopyResource: _copyResource,
                mcpAppActions: mcpActions,
              ),
            ),
          ),
        ),
      ),
    );
    _subagentRoutes.add(route);
    unawaited(
      Navigator.of(context)
          .push(route)
          .whenComplete(() => _subagentRoutes.remove(route)),
    );
  }

  /// The divider above the first of the shown [entries] that is unread. It
  /// was found among the live ones.
  AcpThreadUnreadDivider? _unreadDivider(
    AcpUnreadState? unread,
    List<ui.AcpTimelineEntry> entries,
  ) {
    final index = unread?.dividerIndexIn(_lastLiveEntries, entries);
    if (unread == null || index == null) return null;
    return AcpThreadUnreadDivider(
      entryIndex: index,
      earlierHistoryUnavailable: unread.earlierHistoryUnavailable,
    );
  }

  /// The conversation around the rows of the thread, if the host can send it.
  AcpThreadHistory? _threadHistory(
    AcpSessionState session,
    AcpChatHistoryView view,
  ) => !view.canLoad && !view.hasEarlier && !view.hasLater
      ? null
      : AcpThreadHistory(
          earlierPrompts: view.earlierPrompts,
          laterPrompts: view.laterPrompts,
          hasEarlier: view.hasEarlier,
          hasLater: view.hasLater,
          waitsForConnection:
              !session.attached || session.status != AcpConnectionStatus.ready,
          onAskAgain: view.stopped ? _history.askAgain : null,
          opened: view.opened,
          onOpenPrompt: _history.open,
          onCancelOpen: _history.cancelOpen,
          onVisibleRows: _history.show,
        );

  AcpThreadEarlierMessages? _earlierMessages(AcpSessionState session) =>
      session.earlierMessages == AcpEarlierMessages.none
      ? null
      : AcpThreadEarlierMessages(
          loading: session.earlierMessages == AcpEarlierMessages.loading,
          waitsForAgent:
              session.promptStatus != AcpPromptStatus.idle ||
              session.backgroundWork.agentTurn,
          onLoad:
              session.attached && session.status == AcpConnectionStatus.ready
              ? () => ref
                    .read(acpSessionManagerProvider)
                    .loadEarlierMessages(session.key)
              : null,
        );

  void _handleStickyPromptVisibilityChanged(bool visible) {
    if (_stickyPromptVisible == visible || !mounted) return;
    setState(() => _stickyPromptVisible = visible);
  }

  void _handleUnreadDividerPositionChanged(AcpUnreadDividerPosition? position) {
    if (_unreadDividerPosition == position || !mounted) return;
    setState(() => _unreadDividerPosition = position);
  }

  Widget _clearHostedActivityChip() {
    _scheduleHostedActivityChipSync(null);
    return const SizedBox.shrink();
  }

  void _scheduleHostedActivityChipSync(AcpChatActivityChip? chip) {
    _pendingHostedActivityChip = chip;
    if (_hostedActivityChipSyncScheduled) return;
    _hostedActivityChipSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _hostedActivityChipSyncScheduled = false;
      if (!mounted) return;
      widget.chatActions?.updateActivityChip(this, _pendingHostedActivityChip);
    });
  }

  void _handleHostedActivityChipTap() => unawaited(_openOngoingActivitySheet());

  void _openTasks() => unawaited(
    _openOngoingActivitySheet(initialSection: AcpAgentWorkSection.tasks),
  );

  Future<void> _openOngoingActivitySheet({
    AcpAgentWorkSection initialSection = AcpAgentWorkSection.activity,
  }) async {
    if (!mounted || _ongoingActivitySheetRoute != null) return;
    final navigator = Navigator.of(context);
    final localizations = MaterialLocalizations.of(context);
    final route = ModalBottomSheetRoute<void>(
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      barrierLabel: localizations.scrimLabel,
      barrierOnTapHint: localizations.scrimOnTapHint(
        localizations.bottomSheetLabel,
      ),
      modalBarrierColor: Theme.of(context).bottomSheetTheme.modalBarrierColor,
      builder: (sheetContext) => SafeArea(
        top: false,
        bottom: false,
        child: Consumer(
          builder: (context, ref, _) {
            if (!mounted) return const SizedBox.shrink();
            final manager = ref.read(acpSessionManagerProvider);
            final session = ref.watch(
              acpSessionManagerStateProvider.select(
                (state) => switch (state.asData?.value) {
                  final value? => _sessionIn(value),
                  null => _sessionIn(manager.state),
                },
              ),
            );
            if (session == null) return const SizedBox.shrink();
            Widget buildContent() {
              if (!mounted) return const SizedBox.shrink();
              final entries =
                  identical(session, _lastSession) && _lastLiveEntries != null
                  ? _lastLiveEntries!
                  : _liveWithTerminals.of(
                      _timelineMapperCache.map(session),
                      _inlineTerminals.sessionsFor(_key),
                    );
              final items = acpOngoingActivity(
                session,
                entries,
                manager.runningTerminals(session.key),
              );
              final agents = acpOngoingSubagents(
                session,
                entries,
                items: items,
              );
              final board = acpTaskBoard(session, entries);
              final turnActive =
                  session.promptStatus != AcpPromptStatus.idle ||
                  session.hasActiveWork;
              final isLive =
                  session.attached &&
                  session.status == AcpConnectionStatus.ready;
              return AcpAgentWorkSheet(
                items: items,
                agents: agents,
                board: board,
                turnActive: turnActive,
                isLive: isLive,
                initialSection: initialSection,
                onStop: _stopSubagent,
                onOpenLinkedSession: (child) {
                  Navigator.of(sheetContext).pop();
                  if (!mounted) return;
                  _openLinkedSession(child);
                },
                onOpenAgent: (agent) {
                  Navigator.of(sheetContext).pop();
                  if (!mounted) return;
                  _openSubagent(agent);
                },
                onSelect: (target) {
                  Navigator.of(sheetContext).pop();
                  if (!mounted) return;
                  _selectActivity(target);
                },
                onOpenLocation: (location) {
                  Navigator.of(sheetContext).pop();
                  if (!mounted) return;
                  _openLocation(location);
                },
                onTapLink: (text, href, title) {
                  Navigator.of(sheetContext).pop();
                  if (!mounted) return;
                  _openMarkdownLink(text, href, title);
                },
              );
            }

            final changes = manager.terminalActivity(session.key);
            return changes == null
                ? buildContent()
                : ListenableBuilder(
                    listenable: changes,
                    builder: (_, _) => buildContent(),
                  );
          },
        ),
      ),
    );
    _ongoingActivitySheetRoute = route;
    try {
      await navigator.push(route);
    } finally {
      if (identical(_ongoingActivitySheetRoute, route)) {
        _ongoingActivitySheetRoute = null;
      }
    }
  }

  Widget _buildOngoingActivity(
    AcpSessionState session,
    List<ui.AcpTimelineEntry> entries,
    double height, {
    required double gutter,
  }) {
    final manager = ref.read(acpSessionManagerProvider);
    final hostedInBottomBar =
        widget.hostsActivityInBottomBar && widget.chatActions != null;
    Widget buildBar() {
      final items = acpOngoingActivity(
        session,
        entries,
        manager.runningTerminals(session.key),
      );
      final agents = acpOngoingSubagents(session, entries, items: items);
      final board = acpTaskBoard(session, entries);
      final turnActive =
          session.promptStatus != AcpPromptStatus.idle || session.hasActiveWork;
      final isLive =
          session.attached && session.status == AcpConnectionStatus.ready;
      DateTime? earliestToolStartedAt;
      for (final tool in session.liveTools.values) {
        final startedAt = tool.startedAt;
        if (startedAt != null &&
            (earliestToolStartedAt == null ||
                startedAt.isBefore(earliestToolStartedAt))) {
          earliestToolStartedAt = startedAt;
        }
      }
      return AcpDebouncedOngoingActivity(
        key: ValueKey(('acp-ongoing-activity', session.key)),
        items: items,
        agents: agents,
        board: board,
        turnActive: turnActive,
        earliestToolStartedAt: earliestToolStartedAt,
        builder: (context, visibleItems, visibleAgents, visible) {
          final summary = visible
              ? resolveAcpOngoingActivitySummary(
                  items: visibleItems,
                  agents: visibleAgents,
                  board: board,
                  turnActive: turnActive,
                )
              : null;
          if (hostedInBottomBar) {
            _scheduleHostedActivityChipSync(
              summary == null
                  ? null
                  : AcpChatActivityChip(
                      label: summary.label,
                      counter: summary.counter,
                      counterLeads: summary.counterLeads,
                      icon: summary.icon,
                      needsInput: summary.needsInput,
                      muted: summary.muted,
                      onTap: _handleHostedActivityChipTap,
                    ),
            );
            return const SizedBox.shrink();
          }
          if (widget.chatActions != null) {
            _scheduleHostedActivityChipSync(null);
          }
          final expanded = visible && summary != null;
          return AcpToolExpandTransition.builder(
            expanded: expanded,
            alignment: Alignment.bottomCenter,
            childBuilder: (context) => Padding(
              // The transcript cards' edges, which the composer below shares,
              // plus the dock's vertical gap so it never sits flush on a
              // banner above.
              padding: EdgeInsets.fromLTRB(
                gutter + kAcpMessageThreadPadding.left,
                6,
                gutter + kAcpMessageThreadPadding.right,
                0,
              ),
              child: AcpOngoingActivityBar(
                key: ValueKey(session.key),
                agents: visibleAgents,
                board: board,
                turnActive: turnActive,
                isLive: isLive,
                onOpenAgent: _openSubagent,
                items: visibleItems,
                maxDetailHeight: height,
                onSelect: _selectActivity,
                onStop: _stopSubagent,
                onExpandAllTasks: _openTasks,
                onOpenLocation: _openLocation,
                onTapLink: _openMarkdownLink,
                onOpenChildSession: _openLinkedSession,
              ),
            ),
          );
        },
      );
    }

    final changes = manager.terminalActivity(session.key);
    return changes == null
        ? buildBar()
        : ListenableBuilder(listenable: changes, builder: (_, _) => buildBar());
  }

  void _stopSubagent(String child) {
    if (!mounted) return;
    final key = _key;
    unawaited(() async {
      try {
        await ref.read(acpSessionManagerProvider).cancelSubagent(key, child);
      } on Object {
        if (mounted && _key == key) _showSnack('Couldn’t stop the subagent.');
      }
    }());
  }

  /// Opens a linked subagent (its window when its entry is loaded), or
  /// describes it when its entry is no longer loaded.
  void _openLinkedSession(String child) {
    if (!mounted) return;
    final target = acpSubagentEntryTarget(_lastLiveEntries ?? const [], child);
    if (target != null) return _selectActivity(target);
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    final live = session?.childStates[child];
    final remembered = session?.timeline.childLabels[child];
    final label = acpSubagentLabel(
      live?.title ?? remembered?.title,
      live?.description ?? remembered?.description,
    );
    _selectActivity(
      AcpActivityDetailsTarget(
        label.name,
        acpSubagentDetail(label, acpSubagentStateLabel(live?.status)),
      ),
    );
  }

  int _resolveActivityEntryIndex(int fallbackIndex, String id) {
    final entries = _lastEntries;
    if (entries == null) return fallbackIndex;
    bool matchesEntry(ui.AcpTimelineEntry entry) {
      if (entry.id == id) return true;
      if (entry is ui.AcpSubagentTranscriptEntry) {
        if (entry.owner case final owner? when matchesEntry(owner)) {
          return true;
        }
        for (final nested in entry.entries) {
          if (matchesEntry(nested)) return true;
        }
      }
      return false;
    }

    final atFallback = entries.elementAtOrNull(fallbackIndex);
    if (atFallback != null && matchesEntry(atFallback)) return fallbackIndex;
    for (var i = 0; i < entries.length; i++) {
      if (matchesEntry(entries[i])) return i;
    }
    return fallbackIndex;
  }

  void _revealRequest(String key) {
    _selectedRequest = key;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final anchor = _requestAnchor.currentContext;
      if (_isOnScreen() && anchor != null && _selectedRequest == key) {
        _initialRequest = null;
        unawaited(Scrollable.ensureVisible(anchor));
      }
    });
  }

  void _selectActivity(AcpActivityTarget target) {
    if (!mounted) return;
    switch (target) {
      case AcpActivityEntryTarget(:final index, :final id):
        if (_history.isDetached) {
          // What the agent does now is among the newest messages.
          _history.showLatest();
          _lastEntries = _lastLiveEntries;
        }
        final resolvedIndex = _resolveActivityEntryIndex(index, id);
        final entry = _lastEntries?.elementAtOrNull(resolvedIndex);
        if (entry is ui.AcpSubagentTranscriptEntry) {
          _openSubagent(
            entry,
            focus: AcpThreadSearchFocus(
              entryIndex: resolvedIndex,
              childKey: id,
              entryId: id,
              serial: --_activitySerial,
            ),
          );
          return;
        }
        setState(() {
          _activitySession = _key;
          _activityFocus = AcpThreadSearchFocus(
            serial: --_activitySerial,
            entryId: id,
            childKey: id,
            entryIndex: resolvedIndex,
          );
        });
      case AcpActivityDetailsTarget(:final title, :final detail):
        unawaited(
          showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(title),
              content: Text(
                '$detail\n\nThe earlier transcript for this activity has been trimmed.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Close'),
                ),
              ],
            ),
          ),
        );
      case AcpActivityRequestTarget(:final key):
        setState(() => _revealRequest(key));
      case AcpActivityTerminalTarget(:final terminal):
        final display = ref
            .read(acpSessionManagerProvider)
            .terminalDisplay(
              _key,
              terminal.terminalId,
              childSessionId: terminal.sessionId == _key.acpSessionId
                  ? null
                  : terminal.sessionId,
            );
        unawaited(
          showModalBottomSheet<void>(
            context: context,
            useSafeArea: true,
            showDragHandle: true,
            builder: (_) => SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(FluttyTheme.spacingMd),
                child: AcpTerminalOutputView(display: display),
              ),
            ),
          ),
        );
    }
  }

  Widget _buildPendingPanel(
    AcpSessionState session,
    List<AcpPermissionPrompt> prompts,
    Map<String, String> toolTitles, {
    required double gutter,
  }) => Padding(
    padding: EdgeInsets.symmetric(
      horizontal: gutter + kAcpMessageThreadPadding.left,
    ),
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.34,
      ),
      child: SingleChildScrollView(
        // The gaps between and under the cards stay open to the transcript
        // behind them. Each card takes the hits inside it.
        hitTestBehavior: HitTestBehavior.deferToChild,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _elicitationSurface(session, toolTitles),
            AcpPermissionSurface(
              prompts: prompts,
              onMenuOpened: (menu) => _permissionMenu = menu,
              anchorKey: _activityRequestKey,
            ),
          ],
        ),
      ),
    ),
  );

  Widget _buildSessionStatusBanner(
    AcpSessionState session, {
    required double gutter,
  }) {
    final status =
        widget.reattaching && session.status == AcpConnectionStatus.detached
        ? AcpConnectionStatus.reconnecting
        : session.status;
    final transitioning =
        status == AcpConnectionStatus.idle ||
        status == AcpConnectionStatus.connecting ||
        status == AcpConnectionStatus.initializing ||
        status == AcpConnectionStatus.reconnecting;
    // A reconnect that failed on sign-in, or a prompt the agent rejected
    // after logout, routes to the same sign-in action as the live state.
    final needsSignIn =
        status == AcpConnectionStatus.authenticationRequired ||
        (!transitioning &&
            (session.error?.kind.requiresAuthentication ?? false));
    final (message, icon, tone) = switch (status) {
      _ when session.restoringSession => (
        '${acpResumingDisplay.label} ${session.providerLabel}',
        acpResumingDisplay.icon,
        acpResumingDisplay.tone,
      ),
      AcpConnectionStatus.idle => (
        'agent is getting ready',
        Icons.schedule,
        AcpStatusTone.neutral,
      ),
      AcpConnectionStatus.connecting => (
        'connecting to agent',
        Icons.link,
        AcpStatusTone.warning,
      ),
      AcpConnectionStatus.initializing => (
        'starting ${session.providerLabel}',
        Icons.settings_outlined,
        AcpStatusTone.warning,
      ),
      AcpConnectionStatus.reconnecting => (
        'reattaching session',
        Icons.sync,
        AcpStatusTone.warning,
      ),
      AcpConnectionStatus.authenticationRequired => (
        'agent sign-in required',
        Icons.lock_outline,
        AcpStatusTone.warning,
      ),
      AcpConnectionStatus.detached => (
        'session is detached',
        Icons.pause_circle_outline,
        AcpStatusTone.neutral,
      ),
      AcpConnectionStatus.bridgeExpired => (
        'remote session expired',
        Icons.history_toggle_off,
        AcpStatusTone.error,
      ),
      AcpConnectionStatus.providerExited => (
        'agent process exited',
        Icons.exit_to_app,
        AcpStatusTone.error,
      ),
      AcpConnectionStatus.failed => (
        'agent connection failed',
        Icons.error_outline,
        AcpStatusTone.error,
      ),
      AcpConnectionStatus.closed => (
        'session is closed',
        Icons.link_off,
        AcpStatusTone.neutral,
      ),
      AcpConnectionStatus.ready => (
        'ready',
        Icons.check_circle_outline,
        AcpStatusTone.active,
      ),
    };
    return _SessionStatusBanner(
      gutter: gutter,
      message: needsSignIn
          ? (_refreshingAuth ? 'checking sign-in' : 'agent sign-in required')
          : message,
      icon: needsSignIn ? Icons.lock_outline : icon,
      tone: needsSignIn ? AcpStatusTone.warning : tone,
      transitioning: transitioning || (needsSignIn && _refreshingAuth),
      secondaryActionIcon: needsSignIn ? Icons.refresh : null,
      secondaryActionTooltip: needsSignIn ? 'Refresh sign-in status' : null,
      secondaryActionBusy: needsSignIn && _refreshingAuth,
      onSecondaryAction: needsSignIn && !_refreshingAuth
          ? () => unawaited(_refreshAuth(session))
          : null,
      actionLabel: needsSignIn
          ? 'Sign in'
          : (transitioning ? null : 'Reconnect'),
      onAction: needsSignIn
          ? (_refreshingAuth ? null : () => unawaited(_signIn(session)))
          : (transitioning ? null : _ensureConnected),
    );
  }

  Future<void> _refreshAndReconnect() async {
    await ref.read(acpSessionManagerProvider).stopUnusedBridge(_key);
    if (mounted) await _ensureConnected(forceReconnect: true);
  }

  Widget _buildConnectError(AcpSessionError error) {
    final canOpenTerminal = error.kind.requiresAuthentication;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(FluttyTheme.spacingLg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BrandErrorState(
              title: 'couldn’t open this session',
              message: error.message,
              onRetry: canOpenTerminal
                  ? () => unawaited(_refreshAndReconnect())
                  : _ensureConnected,
            ),
            const SizedBox(height: FluttyTheme.spacingLg),
            if (canOpenTerminal)
              OutlinedButton.icon(
                onPressed: () => unawaited(
                  _openTerminalForAuth(errorKind: error.kind, reconnect: true),
                ),
                icon: const Icon(Icons.terminal),
                label: Text(_terminalAuthButtonLabel(error.kind)),
              ),
            const SizedBox(height: FluttyTheme.spacingSm),
            TextButton.icon(
              onPressed: _leaveChat,
              icon: const Icon(Icons.window_outlined),
              label: const Text('Back to windows'),
            ),
          ],
        ),
      ),
    );
  }

  void _openMonkeyMuxWindows() {
    if (widget.embedded) {
      widget.onExitEmbedded?.call();
      return;
    }
    if (context.canPop()) {
      context.pop();
      return;
    }
    unawaited(context.push<void>('/terminal/${widget.hostId}'));
  }

  void _leaveChat() {
    if (widget.embedded) {
      widget.onExitEmbedded?.call();
      return;
    }
    if (context.canPop()) {
      context.pop();
      return;
    }
    context.go(buildAcpSessionFallbackLocation());
  }

  bool get _hasProviderSignInCommand =>
      acpTerminalAuthCommandFor(_key.providerId) != null;

  String _terminalAuthButtonLabel(AcpSessionErrorKind? errorKind) {
    final hasCommand =
        acpTerminalAuthCommandFor(_key.providerId, errorKind: errorKind) !=
        null;
    if (!hasCommand) return 'Open Terminal';
    return errorKind == AcpSessionErrorKind.keychainLocked
        ? 'Unlock keychain'
        : 'Sign in in terminal';
  }

  bool _sessionNeedsSignIn(AcpSessionState session) {
    final transitioning =
        session.status == AcpConnectionStatus.idle ||
        session.status == AcpConnectionStatus.connecting ||
        session.status == AcpConnectionStatus.initializing ||
        session.status == AcpConnectionStatus.reconnecting;
    return session.status == AcpConnectionStatus.authenticationRequired ||
        (!transitioning &&
            (session.error?.kind.requiresAuthentication ?? false)) ||
        (session.status == AcpConnectionStatus.ready &&
            session.authStatus?.state == AcpAuthState.unauthenticated);
  }

  Future<void> _refreshAuth(
    AcpSessionState session, {
    bool quiet = false,
  }) async {
    if (_refreshingAuth) return;
    final manager = ref.read(acpSessionManagerProvider);
    final wasNeedingSignIn = _sessionNeedsSignIn(session);
    if (!session.isLive) {
      await manager.stopUnusedBridge(_key);
      if (mounted) await _ensureConnected(forceReconnect: true);
      return;
    }
    if (!session.capabilities.auth.status) {
      if (wasNeedingSignIn) {
        setState(() => _refreshingAuth = true);
        try {
          await _restartLiveSessionAfterSignIn(
            session.providerLabel,
            requireRestart: true,
            successMessage: 'Refreshed ${session.providerLabel} sign-in.',
            blockedMessage:
                'Could not refresh sign-in while another session is active.',
          );
        } finally {
          if (mounted) setState(() => _refreshingAuth = false);
        }
      }
      return;
    }
    setState(() => _refreshingAuth = true);
    try {
      final status = await manager.refreshAuthStatus(_key);
      if (!mounted || quiet) return;
      final updated = manager.state.byKeyValue(_key.value);
      final stillNeedsSignIn = updated != null && _sessionNeedsSignIn(updated);
      switch (status?.state) {
        case AcpAuthState.authenticated || AcpAuthState.notRequired
            when !stillNeedsSignIn:
          _showSnack(
            wasNeedingSignIn
                ? 'Signed in to ${session.providerLabel}.'
                : 'Refreshed ${session.providerLabel} sign-in status.',
          );
        case AcpAuthState.unauthenticated:
          _showSnack('${session.providerLabel} still requires sign-in.');
        case AcpAuthState.authenticated ||
            AcpAuthState.notRequired ||
            AcpAuthState.unknown ||
            null:
          _showSnack(
            'Could not confirm ${session.providerLabel} sign-in status.',
          );
      }
    } finally {
      if (mounted) setState(() => _refreshingAuth = false);
    }
  }

  Future<AcpSessionError?> _refreshAuthenticationInSheet(
    AcpSessionState session,
  ) async {
    final manager = ref.read(acpSessionManagerProvider);
    final key = _key;
    final status = await manager.refreshAuthStatus(key);
    final updated = manager.state.byKeyValue(key.value);
    final stillNeedsSignIn = updated != null && _sessionNeedsSignIn(updated);
    if ((status?.state == AcpAuthState.authenticated ||
            status?.state == AcpAuthState.notRequired) &&
        !stillNeedsSignIn) {
      return null;
    }
    return AcpSessionError(
      kind: AcpSessionErrorKind.authenticationRequired,
      message:
          '${session.providerLabel} still requires sign-in. Complete '
          'sign-in and try again.',
    );
  }

  /// Offers the agent's advertised sign-in methods for this session.
  ///
  /// A live connection authenticates in place; a session that is no longer
  /// attached reconnects, which asks with the same chooser.
  Future<void> _signIn(AcpSessionState session) async {
    if (!session.isLive) {
      await _ensureConnected();
      return;
    }
    final methods = displayableAcpAuthMethods(session.authMethods);
    if (methods.isEmpty) {
      await _openTerminalForAuth(
        errorKind: session.error?.kind,
        restartLiveSession: true,
      );
      return;
    }
    final manager = ref.read(acpSessionManagerProvider);
    final key = _key;
    final supportsAuthStatus = session.capabilities.auth.status;
    var providerCommand = false;
    var refreshByRestart = false;
    final choice =
        await acpAuthenticationChooser(
          context,
          offerProviderCommand: _hasProviderSignInCommand,
          onProviderCommand: () => providerCommand = true,
          onRefreshRequested: supportsAuthStatus
              ? null
              : () => refreshByRestart = true,
        )(
          AcpAuthenticationRequest(
            hostId: key.hostId,
            providerId: key.providerId,
            providerLabel: session.providerLabel,
            methods: methods,
            authenticate: (method, {cancellation, onBrowserLaunch}) =>
                manager.authenticateSession(
                  key,
                  method,
                  cancellation: cancellation,
                  onBrowserLaunch: onBrowserLaunch,
                ),
            refreshAuthentication: supportsAuthStatus
                ? () => _refreshAuthenticationInSheet(session)
                : null,
          ),
        );
    if (!mounted) return;
    if (providerCommand) {
      await _openTerminalForAuth(
        errorKind: AcpSessionErrorKind.authenticationRequired,
        restartLiveSession: true,
      );
      return;
    }
    if (refreshByRestart) {
      await _restartLiveSessionAfterSignIn(
        session.providerLabel,
        requireRestart: true,
        successMessage: 'Refreshed ${session.providerLabel} sign-in.',
        blockedMessage:
            'Could not refresh sign-in while another session is active.',
      );
      return;
    }
    switch (choice) {
      case AcpAuthenticationCompleted():
        _showSnack('Signed in to ${session.providerLabel}.');
      case AcpAuthenticationInTerminal(:final method):
        final launch = manager.terminalAuthenticationLaunch(key, method);
        if (launch == null) {
          _showSnack('This sign-in method can’t run on this host.');
          return;
        }
        final signedIn = await runAcpTerminalSignIn(
          context,
          ref,
          launch,
          terminalTheme: widget.preferredTerminalTheme,
          fontFamily: widget.preferredFontFamily,
          fontSize: widget.preferredFontSize,
        );
        if (!mounted) return;
        if (!signedIn) {
          if (supportsAuthStatus) {
            final status = await manager.refreshAuthStatus(_key);
            if (!mounted) return;
            final updated = manager.state.byKeyValue(_key.value);
            final stillNeedsSignIn =
                updated != null && _sessionNeedsSignIn(updated);
            if ((status?.state == AcpAuthState.authenticated ||
                    status?.state == AcpAuthState.notRequired) &&
                !stillNeedsSignIn) {
              _showSnack('Signed in to ${session.providerLabel}.');
              return;
            }
          }
          _showSnack('Sign-in didn’t finish.');
          return;
        }
        await _restartLiveSessionAfterSignIn(session.providerLabel);
      case null:
        break;
    }
  }

  Future<void> _restartLiveSessionAfterSignIn(
    String providerLabel, {
    bool requireRestart = false,
    String? successMessage,
    String? blockedMessage,
  }) async {
    final manager = ref.read(acpSessionManagerProvider);
    final key = _key;
    // The running agent may still hold its old credentials: restart it on a
    // fresh bridge and resume this conversation there.
    setState(() => _connecting = true);
    final restarted = await manager.restartAfterSignIn(
      key,
      requireRestart: requireRestart,
    );
    if (!mounted) return;
    setState(() => _connecting = false);
    switch (restarted) {
      case AcpSessionLaunchStarted(key: final next):
        if (next != _key) {
          setState(() {
            _connectError = null;
            _moveTo(next, manager.state.byKeyValue(next.value));
          });
          if (widget.embedded) widget.onSessionChanged?.call(next);
        }
        _showSnack(successMessage ?? 'Signed in to $providerLabel.');
      case AcpSessionLaunchFailed(key: final next, :final error):
        if (next != null && next != _key) {
          setState(() {
            _connectError = null;
            _moveTo(next, manager.state.byKeyValue(next.value));
          });
          if (widget.embedded) {
            if (widget.onSessionRekeyed case final onRekeyed?) {
              onRekeyed(key, next);
            } else {
              widget.onSessionChanged?.call(next);
            }
          }
        } else if (manager.state.byKeyValue(_key.value) == null &&
            manager.setupFailure(_key) == null) {
          setState(() => _connectError = error);
        }
        if (next == null || manager.setupFailure(next) == null) {
          _showSnack(error.message);
        }
      case AcpSessionLaunchBlocked():
        _showSnack(
          blockedMessage ?? 'Signed in. Reopen this chat to continue.',
        );
    }
  }

  Future<void> _signOut(AcpSessionState session) async {
    final label = session.providerLabel;
    final confirmed = await showDialog<bool>(
      context: context,
      requestFocus: terminalOverlayRouteRequestFocus(context),
      builder: (dialogContext) => AlertDialog(
        title: Text('Sign out of $label?'),
        content: Text(
          '$label signs out on this host. New sessions will ask you to sign '
          'in again, and this chat may need you to sign in before it '
          'continues.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (!(confirmed ?? false) || !mounted) return;
    final error = await ref.read(acpSessionManagerProvider).logout(_key);
    if (!mounted) return;
    _showSnack(
      error == null
          ? 'Signed out of $label. New sessions will ask you to sign in.'
          : error.message,
    );
  }

  Future<void> _openTerminalForAuth({
    AcpSessionErrorKind? errorKind,
    bool restartLiveSession = false,
    bool retrySetup = false,
    bool reconnect = false,
    ShareReconnect? share,
  }) async {
    final providerLabel =
        _lastSession?.providerLabel ??
        acpBuiltinProviderForId(_key.providerId)?.label ??
        'this agent';
    final signedIn = await runAcpProviderTerminalSignIn(
      context,
      ref,
      hostId: widget.hostId,
      providerId: _key.providerId,
      providerLabel: providerLabel,
      registerShareRoute: share?.register,
      workingDirectory: _lastSession?.cwd ?? '~',
      errorKind: errorKind,
      terminalTheme: widget.preferredTerminalTheme,
      fontFamily: widget.preferredFontFamily,
      fontSize: widget.preferredFontSize,
    );
    if (!mounted || share?.isCurrent() == false) return;
    if (signedIn == null) {
      if (widget.embedded) {
        widget.onExitEmbedded?.call();
      } else {
        unawaited(context.push<void>('/terminal/${widget.hostId}'));
      }
      return;
    }
    if (!signedIn) {
      final session = _lastSession;
      if (restartLiveSession &&
          session != null &&
          session.isLive &&
          session.capabilities.auth.status) {
        final manager = ref.read(acpSessionManagerProvider);
        final status = await manager.refreshAuthStatus(_key);
        if (!mounted) return;
        final updated = manager.state.byKeyValue(_key.value);
        final stillNeedsSignIn =
            updated != null && _sessionNeedsSignIn(updated);
        if ((status?.state == AcpAuthState.authenticated ||
                status?.state == AcpAuthState.notRequired) &&
            !stillNeedsSignIn) {
          _showSnack('Signed in to $providerLabel.');
          return;
        }
      }
      _showSnack(
        errorKind == AcpSessionErrorKind.keychainLocked
            ? 'Keychain unlock didn’t finish.'
            : 'Sign-in didn’t finish.',
      );
      return;
    }
    if (restartLiveSession) {
      await _restartLiveSessionAfterSignIn(providerLabel);
      return;
    }
    await ref
        .read(acpSessionManagerProvider)
        .stopUnusedBridge(_key, stillWanted: share?.isCurrent);
    if (!mounted) return;
    if (retrySetup) {
      await _retrySetup();
    } else if (reconnect) {
      await _ensureConnected(share: share);
    }
  }

  Widget _buildOverflowMenu(AcpSessionState session) {
    final sessionCaps = session.capabilities.session;
    final account = acpSignedInSummary(session.authStatus);
    // An agent that knows no limits for this account reports no pools.
    final quota = (session.quota?.pools.isNotEmpty ?? false)
        ? session.quota
        : null;
    final canRefreshAuth =
        session.isLive &&
        (session.capabilities.auth.status || _sessionNeedsSignIn(session));
    final canSignOut = session.isLive && session.capabilities.auth.logout;
    return PopupMenuButton<_ChatAction>(
      icon: const Icon(Icons.more_vert),
      // Names it apart from the menu key the vertical bar folds actions into.
      tooltip: 'Chat actions',
      onSelected: (action) => _handleAction(action, session),
      itemBuilder: (context) {
        final errorColor = Theme.of(context).colorScheme.error;
        return [
          if (session.status == AcpConnectionStatus.ready)
            const PopupMenuItem(
              value: _ChatAction.settings,
              child: ListTile(
                leading: Icon(Icons.tune),
                title: Text('Session settings'),
              ),
            ),
          if (session.status == AcpConnectionStatus.ready &&
              session.capabilities.providers)
            const PopupMenuItem(
              value: _ChatAction.modelProviders,
              child: ListTile(
                leading: Icon(Icons.hub_outlined),
                title: Text('Model providers'),
              ),
            ),
          const PopupMenuItem(
            value: _ChatAction.tasks,
            child: ListTile(
              leading: Icon(Icons.checklist_rounded),
              title: Text('Tasks'),
            ),
          ),
          if (!widget.embedded && _standaloneLinkedArtifacts.isNotEmpty)
            PopupMenuItem(
              value: _ChatAction.linkedArtifacts,
              child: ListTile(
                leading: LinkedArtifactIcon(
                  artifact: LinkedArtifactsSummary.from(
                    _standaloneLinkedArtifacts,
                  )?.primary,
                  genericLink:
                      LinkedArtifactsSummary.from(_standaloneLinkedArtifacts)
                          ?.isGenericCountOnly ??
                      true,
                  size: 20,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                title: Text(
                  'Linked artifacts (${_standaloneLinkedArtifacts.length})',
                ),
              ),
            ),
          const PopupMenuItem(
            value: _ChatAction.workingTreeChanges,
            child: ListTile(
              leading: Icon(Icons.difference_outlined),
              title: Text('Working tree changes'),
            ),
          ),
          if (session.isLive && sessionCaps.title)
            const PopupMenuItem(
              value: _ChatAction.rename,
              child: ListTile(
                leading: Icon(Icons.drive_file_rename_outline),
                title: Text('Rename session'),
              ),
            ),
          if (sessionCaps.fork)
            const PopupMenuItem(
              value: _ChatAction.fork,
              child: ListTile(
                leading: Icon(Icons.call_split),
                title: Text('Fork session'),
              ),
            ),
          PopupMenuItem(
            value: _ChatAction.export,
            child: ListTile(
              leading: Icon(Icons.adaptive.share),
              title: const Text('Export chat'),
            ),
          ),
          const PopupMenuDivider(),
          if (!session.isLive ||
              session.status == AcpConnectionStatus.reconnecting)
            const PopupMenuItem(
              value: _ChatAction.reconnect,
              child: ListTile(
                leading: Icon(Icons.refresh),
                title: Text('Reconnect'),
              ),
            ),
          if (acpAgentResumesStoredSessions(session.capabilities))
            const PopupMenuItem(
              value: _ChatAction.resume,
              child: ListTile(
                leading: Icon(Icons.history),
                title: Text('Resume another session'),
              ),
            ),
          if (_canRestartSession(session))
            const PopupMenuItem(
              value: _ChatAction.restart,
              child: ListTile(
                leading: Icon(Icons.restart_alt_rounded),
                title: Text('Restart session'),
              ),
            ),
          const PopupMenuItem(
            value: _ChatAction.detach,
            child: ListTile(
              leading: Icon(Icons.pause_circle_outline),
              title: Text('Detach'),
              subtitle: Text('Leave running on host'),
            ),
          ),
          const PopupMenuItem(
            value: _ChatAction.stop,
            child: ListTile(
              leading: Icon(Icons.stop_circle_outlined),
              title: Text('Stop session'),
              subtitle: Text('End remote agent process'),
            ),
          ),
          if (session.isLive &&
              session.key.acpSessionId.isNotEmpty &&
              sessionCaps.archive)
            const PopupMenuItem(
              value: _ChatAction.archive,
              child: ListTile(
                leading: Icon(Icons.archive_outlined),
                title: Text('Archive session'),
              ),
            ),
          if (sessionCaps.delete) ...[
            const PopupMenuDivider(),
            PopupMenuItem(
              value: _ChatAction.delete,
              child: ListTile(
                leading: Icon(Icons.delete_outline, color: errorColor),
                title: Text(
                  'Delete session',
                  style: TextStyle(color: errorColor),
                ),
              ),
            ),
          ],
          if (account != null || quota != null || canRefreshAuth || canSignOut)
            const PopupMenuDivider(),
          if (account != null)
            PopupMenuItem(
              value: _ChatAction.account,
              child: ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(
                  account.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: account.detail == null
                    ? null
                    : Text(
                        account.detail!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            ),
          if (quota != null)
            const PopupMenuItem(
              value: _ChatAction.usageLimits,
              child: ListTile(
                leading: Icon(Icons.data_usage_rounded),
                title: Text('Usage limits'),
              ),
            ),
          if (canRefreshAuth)
            const PopupMenuItem(
              value: _ChatAction.refreshAuth,
              child: ListTile(
                leading: Icon(Icons.refresh),
                title: Text('Refresh sign-in status'),
              ),
            ),
          if (canSignOut)
            PopupMenuItem(
              value: _ChatAction.signOut,
              child: ListTile(
                leading: const Icon(Icons.logout),
                title: Text(
                  'Sign out of ${session.providerLabel}',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
        ];
      },
    );
  }

  /// Opens the read-only git changes sheet for the session's directory and
  /// appends an "Ask agent" prompt to the draft.
  Future<void> _openWorkingTreeChanges(AcpSessionState session) async {
    final sshSession = ref
        .read(sshServiceProvider)
        .getSessionsForHost(widget.hostId)
        .firstOrNull;
    final directories = resolveWorkingTreeChangesDirectories(
      paneContext: null,
      cachedWorktreePaths: widget.workingTreeDirectories,
      cachedWorktreePath: widget.workingTreeDirectory,
      nativeSessionCwd: session.cwd,
    );
    final prompt = await showWorkingTreeChangesSheet(
      context: context,
      service: sshSession == null
          ? null
          : ref.read(gitWorkingTreeServiceFactoryProvider)(sshSession),
      directory: directories.firstOrNull,
      directories: directories,
      unavailableMessage: workingTreeChangesUnavailableReason(sshSession),
      canAskAgent: true,
    );
    if (!mounted || prompt == null) return;
    final draft = _composer.text;
    final separator = draft.isEmpty || draft.endsWith('\n') ? '' : '\n\n';
    _composer.setText('$draft$separator$prompt');
    (widget.composerFocusController ?? _ownComposerFocusController)
        .requestFocus();
  }

  Future<bool> _confirmArchiveSession() async {
    final confirmed = await showDialog<bool>(
      context: context,
      requestFocus: terminalOverlayRouteRequestFocus(context),
      builder: (dialogContext) => AlertDialog(
        title: const Text('Archive session?'),
        content: const Text(
          'This ends the active session and moves it to archived sessions. '
          'You can unarchive or resume it later.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Archive session'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  Future<bool> _confirmDeleteSession() => showDeleteConfirmationDialog(
    context,
    title: 'Delete session?',
    message:
        'This permanently removes the session from the agent. This action '
        'cannot be undone.',
    confirmLabel: 'Delete session',
    requestFocus: terminalOverlayRouteRequestFocus(context),
  );

  Future<bool> _confirmStopSession(AcpSessionState session) async {
    final title = acpSessionDisplayTitle(session);
    final activeForeground =
        session.hasActiveWork || session.promptStatus != AcpPromptStatus.idle;
    final hasSwarm = session.backgroundWork.watches.values.any(
      (watch) => watch.kind == AcpBackgroundWatchKind.swarm,
    );
    final hasOtherWatches = session.backgroundWork.watches.values.any(
      (watch) => watch.kind != AcpBackgroundWatchKind.swarm,
    );
    final message = activeForeground
        ? '${session.providerLabel} is still working on the remote host. '
              'Stopping ends the active turn and shuts down the remote session.'
        : hasSwarm && hasOtherWatches
        ? '${session.providerLabel} still has active swarm workers, monitors, '
              'or scheduled tasks on the remote host. Stopping ends them and '
              'shuts down the remote session.'
        : hasSwarm
        ? '${session.providerLabel} still has active swarm workers on the '
              'remote host. Stopping ends them and shuts down the remote '
              'session.'
        : '${session.providerLabel} still has active monitors or scheduled '
              'tasks on the remote host. Stopping ends them and shuts down the '
              'remote session.';
    final confirmed = await showDialog<bool>(
      context: context,
      requestFocus: terminalOverlayRouteRequestFocus(context),
      builder: (dialogContext) => AlertDialog(
        title: Text('Stop $title?'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Keep running'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Stop session'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  void _syncStandaloneLinkedArtifacts() {
    if (widget.embedded || !mounted) return;
    final ssh = ref.read(sshServiceProvider);
    final connectionIds = ssh
        .getSessionsForHost(_key.hostId)
        .map((session) => session.connectionId);
    final cached = MonkeyMuxService.cachedArtifactsForAcpBridge(
      connectionIds,
      _key.bridgeId,
      acpSessionId: _key.acpSessionId,
      includePrevious: true,
    );
    final nextArtifacts = cached?.artifacts ?? const <WindowLinkedArtifact>[];
    final nextWindow = cached == null
        ? null
        : (
            connectionId: cached.connectionId,
            sessionName: cached.sessionName,
            windowId: cached.windowId,
            acpSessionId: cached.acpSessionId,
          );
    if (listEquals(_standaloneLinkedArtifacts, nextArtifacts) &&
        _standaloneArtifactsWindow == nextWindow) {
      return;
    }
    _standaloneArtifactsWindow = nextWindow;
    _standaloneLinkedArtifacts = nextArtifacts;
    _standaloneLinkedArtifactsNotifier.value = nextArtifacts;
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _openStandaloneLinkedArtifactsSheet() async {
    if (_standaloneLinkedArtifacts.isEmpty || !mounted) return;
    final initialOwner = _standaloneArtifactsWindow;
    final initialSession = initialOwner == null
        ? null
        : ref.read(sshServiceProvider).getSession(initialOwner.connectionId);
    final muxService = initialOwner != null && initialSession != null
        ? ref.read(monkeyMuxServiceProvider)
        : null;
    Future<bool> mutateLiveOwner(
      Future<bool> Function(
        SshSession sshSession,
        String sessionName,
        String windowId,
        String? agentSessionId,
      )
      action,
      WindowLinkedArtifact artifact,
    ) async {
      if (muxService == null || !mounted) return false;
      final liveOwner = _standaloneArtifactsWindow;
      if (liveOwner == null) return false;
      final liveSession = ref
          .read(sshServiceProvider)
          .getSession(liveOwner.connectionId);
      if (liveSession == null) return false;
      final expectedSessionId = _key.acpSessionId.trim();
      final agentSessionId =
          artifact.sessionId ??
          liveOwner.acpSessionId ??
          (expectedSessionId.isEmpty ? null : expectedSessionId);
      return action(
        liveSession,
        liveOwner.sessionName,
        liveOwner.windowId,
        agentSessionId,
      );
    }

    await showLinkedArtifactsSheet(
      context: context,
      artifacts: _standaloneLinkedArtifacts,
      artifactsListenable: _standaloneLinkedArtifactsNotifier,
      onOpenFile: _openEffectiveLinkedArtifactFile,
      onRemove: muxService != null
          ? (artifact) => mutateLiveOwner(
              (sshSession, sessionName, windowId, agentSessionId) =>
                  muxService.removeWindowArtifact(
                    sshSession,
                    sessionName,
                    windowId: windowId,
                    artifact: artifact,
                    agentSessionId: agentSessionId,
                  ),
              artifact,
            )
          : null,
      onRestore: muxService != null
          ? (artifact) => mutateLiveOwner(
              (sshSession, sessionName, windowId, agentSessionId) =>
                  muxService.reportWindowArtifact(
                    sshSession,
                    sessionName,
                    windowId: windowId,
                    artifact: artifact,
                    agentSessionId: agentSessionId,
                  ),
              artifact,
            )
          : null,
    );
  }

  Future<void> _handleAction(
    _ChatAction action,
    AcpSessionState session,
  ) async {
    final manager = ref.read(acpSessionManagerProvider);
    try {
      switch (action) {
        case _ChatAction.settings:
          await _openConfig();
        case _ChatAction.reconnect:
          await _ensureConnected(forceReconnect: true);
        case _ChatAction.detach:
          await manager.detachSession(_key);
          if (mounted) _leaveChat();
        case _ChatAction.stop:
          if ((session.hasActiveWork ||
                  session.promptStatus != AcpPromptStatus.idle ||
                  session.backgroundWork.watches.isNotEmpty) &&
              (!await _confirmStopSession(session) || !mounted)) {
            return;
          }
          await manager.stopSession(_key);
          if (mounted) _leaveChat();
        case _ChatAction.fork:
          await _fork();
        case _ChatAction.rename:
          await _renameSession(session);
        case _ChatAction.resume:
          await _resumeStoredSession();
        case _ChatAction.restart:
          await _restartSession();
        case _ChatAction.export:
          await _exportTranscript();
        case _ChatAction.archive:
          if (!await _confirmArchiveSession() || !mounted) return;
          await manager.archiveSession(_key);
          _draftPersistence.discard();
          if (mounted) _leaveChat();
        case _ChatAction.delete:
          if (!await _confirmDeleteSession() || !mounted) return;
          final deleted = _key;
          await manager.deleteSession(deleted);
          await _inlineTerminals.forgetSession(deleted);
          _draftPersistence.discard();
          if (mounted) _leaveChat();
        case _ChatAction.refreshAuth:
          await _refreshAuth(session);
        case _ChatAction.signOut:
          await _signOut(session);
        case _ChatAction.account:
          await showAcpAuthAccountsSheet(
            context,
            sessionKey: _key,
            providerLabel: session.providerLabel,
            onRefresh: session.isLive && session.capabilities.auth.status
                ? () => _refreshAuth(session, quiet: true)
                : null,
            onSignOut: session.isLive && session.capabilities.auth.logout
                ? () => unawaited(_signOut(session))
                : null,
          );
        case _ChatAction.usageLimits:
          await showAcpQuotaSheet(
            context,
            sessionKey: _key,
            providerLabel: session.providerLabel,
          );
        case _ChatAction.modelProviders:
          await showAcpModelProvidersSheet(
            context,
            sessionKey: _key,
            providerLabel: session.providerLabel,
            onStartNewChat: () => unawaited(_startNewChatLikeThis(session)),
          );
        case _ChatAction.tasks:
          await _openOngoingActivitySheet(
            initialSection: AcpAgentWorkSection.tasks,
          );
        case _ChatAction.linkedArtifacts:
          await _openStandaloneLinkedArtifactsSheet();
        case _ChatAction.workingTreeChanges:
          await _openWorkingTreeChanges(session);
      }
    } on Object {
      if (!mounted) return;
      final actionLabel = switch (action) {
        _ChatAction.archive => 'archive',
        _ChatAction.delete => 'delete',
        _ChatAction.stop => 'stop',
        _ => 'update',
      };
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Couldn’t $actionLabel this session. It is still available to retry.',
          ),
        ),
      );
    }
  }

  /// Asks for a new name and stores it with the agent, which may tidy it.
  Future<void> _renameSession(AcpSessionState session) async {
    final name = await showAcpRenameSessionDialog(
      context,
      currentTitle: session.title,
    );
    if (name == null || !mounted) return;
    final error = await ref
        .read(acpSessionManagerProvider)
        .renameSession(_key, name);
    if (error != null) _showSnack(error.message);
  }

  /// Opens the new-chat sheet for this host, agent, and folder, then opens
  /// the chat it starts, the way a fork does.
  Future<void> _startNewChatLikeThis(AcpSessionState session) async {
    final router = GoRouter.of(context);
    final launch = await showAcpNewSessionSheet(
      context,
      initialHostId: _key.hostId,
      connectionId: widget.connectionId,
      initialProviderId: _key.providerId,
      initialWorkingDirectory: session.cwd,
      lockHost: true,
      lockProvider: true,
    );
    if (!mounted || launch == null) return;
    // The new chat opens as soon as its session is tracked, as from
    // anywhere else, and replaces this one; capture what the outcome needs
    // first.
    final key = launch.key;
    final location = buildAgentChatLocation(
      hostId: key.hostId,
      providerId: key.providerId,
      bridgeId: key.bridgeId,
      acpSessionId: key.acpSessionId,
    );
    final openChats = ref.read(acpOpenChatsProvider);
    final manager = ref.read(acpSessionManagerProvider);
    final openEmbedded = widget.embedded ? widget.onSessionChanged : null;
    unawaited(
      launch.outcome.then((result) {
        if (result is! AcpSessionLaunchFailed) return;
        // Its chat says why; one no longer on screen gets a notice.
        notifyNativeAcpSetupFailed(
          openChats: openChats,
          manager: manager,
          key: key,
          show: () => openEmbedded != null && mounted
              ? openEmbedded(key)
              : unawaited(router.push<void>(location)),
        );
      }),
    );
    if (widget.embedded) {
      openEmbedded?.call(key);
    } else {
      context.replace(location);
    }
  }

  /// Where the transcript, which shows [history], offers to fork: cursors that
  /// grant `fork`, while the agent can fork and the session is ready.
  Map<String, List<AcpForkPoint>> _forkPointsOf(
    AcpSessionState session,
    AcpChatHistoryView history,
  ) {
    if (!session.capabilities.session.fork ||
        session.status != AcpConnectionStatus.ready) {
      return const {};
    }
    final timeline = history.session.timeline;
    if (!identical(_forkPointsTimeline, timeline)) {
      _forkPointsTimeline = timeline;
      _forkPoints = acpForkPoints(timeline);
    }
    return _forkPoints;
  }

  /// Which sent messages of [history] can be edited: those with a cursor before
  /// them that grants `rewind`, while this device can send and nothing is
  /// running or waiting.
  Map<String, String> _rewindCursorsOf(
    AcpSessionState session,
    AcpChatHistoryView history,
  ) {
    if (_sessionChanging ||
        !session.attached ||
        session.status != AcpConnectionStatus.ready ||
        session.promptStatus != AcpPromptStatus.idle ||
        session.backgroundWork.agentTurn ||
        session.timeline.queuedPrompts.isNotEmpty) {
      return const {};
    }
    final timeline = history.session.timeline;
    if (!identical(_rewindCursorsTimeline, timeline)) {
      _rewindCursorsTimeline = timeline;
      _rewindCursors = acpRewindCursors(timeline, goesOn: history.hasLater);
    }
    return _rewindCursors;
  }

  /// The cursor [id] as the transcript has it, which can show an earlier part
  /// of the conversation than the session holds.
  AcpSessionCursor? _shownCursor(String id) {
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    return session == null
        ? null
        : _history.view(session).session.timeline.cursors[id];
  }

  /// Takes the chat back to before a sent message and puts its text in the
  /// composer, once the user agrees to lose what came after it.
  Future<void> _editSentMessage(AcpEditAction edit) async {
    if (_sessionChanging ||
        !_composer.isEditable ||
        _composer.sendingPaused ||
        _composer.isEditingQueuedPrompt) {
      return;
    }
    final key = _key;
    final composer = _composer;
    final manager = ref.read(acpSessionManagerProvider);
    final cursor = _shownCursor(edit.cursorId);
    final confirmed = await showDialog<bool>(
      context: context,
      requestFocus: terminalOverlayRouteRequestFocus(context),
      builder: (dialogContext) => AlertDialog(
        title: const Text('Edit this message?'),
        content: Text(
          'This removes the message and everything after it from the chat, '
          'and stops background work. Files the agent changed stay changed.'
          '${edit.attachments > 0 ? '\n\nOnly the text comes back. Add the '
                    'attachments again if you still need them.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Edit message'),
          ),
        ],
      ),
    );
    if (!(confirmed ?? false) ||
        !mounted ||
        _key != key ||
        _sessionChanging ||
        composer.sendingPaused) {
      return;
    }
    setState(() => _rewinding = true);
    composer.sendingPaused = true;
    final AcpRewindResult result;
    try {
      result = await manager.rewindSession(key, edit.cursorId, paged: cursor);
    } finally {
      composer.sendingPaused = false;
      if (mounted) setState(() => _rewinding = false);
    }
    if (result.error case final error? when mounted) _showSnack(error.message);
    // The conversation ends where the message was.
    if (result.error == null && mounted && _key == key) _handleJumpToLatest();
    if (!result.mayHaveRemoved || edit.text.isEmpty) return;
    final restored =
        mounted &&
        _key == key &&
        composer.restoreDraft(
          AcpComposerDraftSnapshot(text: edit.text, caret: edit.text.length),
        );
    if (restored) {
      widget.composerFocusController?.showKeyboard();
    } else {
      // The message is gone from the chat. Whichever chat shows this session
      // next puts its text in the composer.
      manager.restoreReturnedPrompts(key, [
        [AcpTextContent(edit.text)],
      ]);
    }
  }

  Future<void> _forkAt(AcpForkPoint point) async {
    try {
      await _fork(cursorId: point.cursorId);
    } on Object {
      if (mounted) _showSnack('Couldn’t fork this session. Try again.');
    }
  }

  /// Forks the current session, resolving a free-tier concurrency block with
  /// the same stop-and-continue vs. Pro-upgrade choice used elsewhere, then
  /// opening the new session or surfacing a safe error. With [cursorId] the
  /// fork keeps only the history before that session cursor.
  Future<void> _fork({String? cursorId}) async {
    final manager = ref.read(acpSessionManagerProvider);
    final cursor = cursorId == null ? null : _shownCursor(cursorId);
    final result = await runAcpLaunchWithConcurrencyResolution(
      context,
      ref,
      launch: (replace) => manager.forkSession(
        _key,
        replace: replace,
        cursorId: cursorId,
        paged: cursor,
      ),
      allowStopAndContinue: (decision) =>
          !decision.blockingSessionKeys.contains(_key.value),
    );

    if (!mounted || result == null) {
      return;
    }
    switch (result) {
      case AcpSessionLaunchStarted(:final key):
        if (widget.embedded) {
          widget.onSessionChanged?.call(key);
        } else {
          context.replace(
            buildAgentChatLocation(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
            ),
          );
        }
      case AcpSessionLaunchFailed(:final error):
        _showSnack(error.message);
      case AcpSessionLaunchBlocked():
        // Still blocked after the resolution attempt: leave the session as-is.
        break;
    }
  }

  AcpHandoffService? _handoffServiceIfAvailable() =>
      switch (ref.read(acpSessionManagerProvider).handoffHost) {
        final AcpHandoffService service => service,
        _ => null,
      };

  void _ensureHandoffChangesSubscription(AcpHandoffService service) {
    if (identical(_subscribedHandoffService, service)) return;
    unawaited(_handoffChangesSub?.cancel());
    _subscribedHandoffService = service;
    _handoffChangesSub = service.changes.listen((hostId) {
      if (!mounted) return;
      if (hostId != null && hostId != _key.hostId) return;
      setState(() {
        _loadingSwitchAgents = null;
        _switchAgents = const [];
      });
      _syncSwitchAgents(
        ref.read(acpSessionManagerProvider).state.byKeyValue(_key.value),
      );
    });
  }

  /// Finds out which other agents on this host this chat can switch to from
  /// the model picker.
  void _syncSwitchAgents(AcpSessionState? session) {
    final offered =
        session != null &&
        _key.acpSessionId.isNotEmpty &&
        !session.queuesPromptsDuringSetup;
    if (!offered) {
      if (_switchAgents.isNotEmpty) {
        setState(() => _switchAgents = const <AcpHandoffAgent>[]);
      }
      return;
    }
    if (_switchAgents.isNotEmpty || _loadingSwitchAgents != null) return;
    final service = _handoffServiceIfAvailable();
    if (service == null) return;
    _ensureHandoffChangesSubscription(service);
    final hostId = _key.hostId;
    final providerId = _key.providerId;
    final request = _loadingSwitchAgents = Object();
    unawaited(() async {
      try {
        final effectivePolicy = effectiveAcpPermissionPolicy(
          providerId: session.key.providerId,
          localPolicy: session.permissionPolicy,
          configOptions: session.configOptions,
          modeState: session.modeState,
        );
        final config = await service.configFor(
          hostId,
          autoApprove: effectivePolicy == AcpPermissionPolicy.yolo,
          permissionPolicy: effectivePolicy,
        );
        if (!mounted ||
            _loadingSwitchAgents != request ||
            _key.hostId != hostId ||
            _key.providerId != providerId) {
          return;
        }
        final candidates = [
          for (final agent in config.agents)
            if (agent.providerId != providerId && agent.command != null) agent,
        ];
        final shouldWatchHidden =
            _watchHiddenSwitchAgents || config.agents.isNotEmpty;
        if (candidates.isNotEmpty ||
            shouldWatchHidden != _watchHiddenSwitchAgents) {
          setState(() {
            _watchHiddenSwitchAgents = shouldWatchHidden;
            _switchAgents = candidates;
          });
        }
      } finally {
        if (_loadingSwitchAgents == request) _loadingSwitchAgents = null;
      }
    }());
  }

  /// Re-resolves the launch command for [agent] using the chat's current
  /// [autoApprovePermissions] policy so a permission toggle after initial
  /// switch-agent discovery never launches the target with stale YOLO flags.
  Future<AcpLaunchCommand?> _resolveSwitchLaunchCommand({
    required int hostId,
    required AcpHandoffAgent agent,
    required bool autoApprovePermissions,
  }) async {
    var resolved = agent.launchCommand;
    try {
      final service = _handoffServiceIfAvailable();
      if (service != null) {
        final config = await service.configFor(
          hostId,
          autoApprove: autoApprovePermissions,
        );
        final fresh = config.agents
            .where((candidate) => candidate.providerId == agent.providerId)
            .firstOrNull;
        if (fresh != null) {
          resolved = fresh.launchCommand;
        }
      }
    } on Object {
      // Fall back to normalizing any cached launch command below.
    }
    final builtin = acpBuiltinProviderForId(agent.providerId);
    if (builtin != null && resolved != null) {
      return applyAcpAgentLaunchSettings(
        provider: builtin,
        command: AcpLaunchCommand(
          executable: resolved.executable,
          arguments: builtin.launchCommand.arguments,
        ),
        startInYoloMode: autoApprovePermissions,
      );
    }
    return resolved;
  }

  /// Switches this conversation directly to a native chat with [agent],
  /// keeping the same window and composer draft while carrying the
  /// conversation context so [agent] receives it with the user's next prompt.
  Future<void> _handOffTo(AcpHandoffAgent agent) async {
    final manager = ref.read(acpSessionManagerProvider);
    final session = manager.state.byKeyValue(_key.value);
    if (!_switchAgents.contains(agent) || session == null || _sessionChanging) {
      return;
    }
    if (session.promptStatus != AcpPromptStatus.idle ||
        session.timeline.queuedPrompts.isNotEmpty) {
      _showSnack('Stop the current turn before handing off.');
      return;
    }
    final router = GoRouter.maybeOf(context);
    final openEmbedded = widget.embedded ? widget.onSessionChanged : null;
    final previous = _key;
    final pendingHandoff = buildAcpHandoffContext(
      timeline: session.timeline,
      sourceAgentLabel: session.providerLabel,
      sourceModelLabel:
          session.activeModel?.routedModel?.label ?? session.activeModel?.label,
      plan: session.plan,
      previousHandoff: session.pendingHandoffContext,
      resetAfterOrder: session.handoffContextResetAfterOrder,
    );
    AcpSessionKey? publishedKey;
    var providerCommandRequested = false;
    AcpTerminalAuthLaunch? terminalSignIn;
    AcpSessionErrorKind? providerAuthErrorKind;

    void notifyEmbedded(AcpSessionKey from, AcpSessionKey to) {
      if (!widget.embedded) return;
      if (widget.onSessionRekeyed case final onRekeyed?) {
        onRekeyed(from, to);
      } else {
        widget.onSessionChanged?.call(to);
      }
    }

    void follow(AcpSessionKey next) {
      publishedKey = next;
      if (!mounted || _key != previous) return;
      final nextSession = manager.state.byKeyValue(next.value);
      setState(() {
        _dismissedOutdatedOfferKey = null;
        _connectError = null;
        _moveTo(next, nextSession);
      });
      notifyEmbedded(previous, next);
    }

    setState(() => _handingOffTo = agent.label);
    // A prompt sent now would go to the chat being replaced.
    _composer.sendingPaused = true;
    AcpSessionLaunchResult result;
    try {
      final effectivePolicy = effectiveAcpPermissionPolicy(
        providerId: session.key.providerId,
        localPolicy: session.permissionPolicy,
        configOptions: session.configOptions,
        modeState: session.modeState,
      );
      final effectiveYolo = effectivePolicy == AcpPermissionPolicy.yolo;
      final launchCommandOverride = await _resolveSwitchLaunchCommand(
        hostId: previous.hostId,
        agent: agent,
        autoApprovePermissions: effectiveYolo,
      );
      if (!mounted) return;
      result = await manager.handOffSession(
        previous,
        providerId: agent.providerId,
        cwd: session.cwd,
        launchCommandOverride: launchCommandOverride,
        autoApprovePermissions: effectiveYolo,
        permissionPolicy: effectivePolicy,
        pendingHandoffContext: pendingHandoff,
        chooseAuthentication: acpAuthenticationChooser(
          context,
          offerProviderCommand:
              acpTerminalAuthCommandFor(agent.providerId) != null,
          onProviderCommand: () => providerCommandRequested = true,
        ),
        onSessionPublished: follow,
      );
    } on Object {
      result = AcpSessionLaunchFailed(
        previous,
        AcpSessionError(
          kind: AcpSessionErrorKind.unknown,
          message: 'Couldn’t hand off to ${agent.label}. Try again.',
        ),
      );
    } finally {
      _composer.sendingPaused = false;
      if (mounted) {
        setState(() => _handingOffTo = null);
      }
    }

    if (mounted && result is AcpSessionLaunchFailed) {
      if (result.terminalAuthentication case final signIn?) {
        terminalSignIn = signIn;
      } else if (providerCommandRequested) {
        providerAuthErrorKind = result.error.kind;
      }
    }

    if (terminalSignIn == null && providerAuthErrorKind == null) {
      if ((result, publishedKey) case (
        AcpSessionLaunchFailed(),
        final AcpSessionKey nextKey,
      )) {
        notifyNativeAcpSetupFailed(
          openChats: _openChats,
          manager: manager,
          key: nextKey,
          show: () {
            if (openEmbedded != null && mounted) {
              openEmbedded(nextKey);
              return;
            }
            unawaited(
              router?.push<void>(
                buildAgentChatLocation(
                  hostId: nextKey.hostId,
                  providerId: nextKey.providerId,
                  bridgeId: nextKey.bridgeId,
                  acpSessionId: nextKey.acpSessionId,
                ),
              ),
            );
          },
        );
      }
    }

    if (!mounted) return;
    if (terminalSignIn != null) {
      if (_key != previous) {
        await _signInAndRetry(terminalSignIn);
      } else {
        final signedIn = await runAcpTerminalSignIn(
          context,
          ref,
          terminalSignIn,
          terminalTheme: widget.preferredTerminalTheme,
          fontFamily: widget.preferredFontFamily,
          fontSize: widget.preferredFontSize,
        );
        if (signedIn && mounted && _key == previous) {
          await _handOffTo(agent);
        }
      }
      return;
    }
    if (providerAuthErrorKind != null) {
      if (_key != previous) {
        await _openTerminalForAuth(
          errorKind: providerAuthErrorKind,
          retrySetup: true,
        );
      } else {
        final signedIn = await runAcpProviderTerminalSignIn(
          context,
          ref,
          hostId: widget.hostId,
          providerId: agent.providerId,
          providerLabel: agent.label,
          workingDirectory: session.cwd,
          errorKind: providerAuthErrorKind,
          terminalTheme: widget.preferredTerminalTheme,
          fontFamily: widget.preferredFontFamily,
          fontSize: widget.preferredFontSize,
        );
        if (signedIn == true && mounted && _key == previous) {
          await _handOffTo(agent);
        }
      }
      return;
    }
    switch (result) {
      case AcpSessionLaunchStarted(key: final next):
        final nextSession = manager.state.byKeyValue(next.value);
        if (next != _key) {
          final previousKey = _key;
          setState(() {
            _dismissedOutdatedOfferKey = null;
            _connectError = null;
            _moveTo(next, nextSession);
          });
          notifyEmbedded(previousKey, next);
        } else {
          _syncInstalledAgentVersion(nextSession);
        }
      case AcpSessionLaunchFailed(:final error):
        // A failure after follow() already moved this view to the new key,
        // where the setup-failure state with Retry is shown.
        if (_key == previous) {
          if (manager.state.byKeyValue(_key.value) == null &&
              manager.setupFailure(_key) == null) {
            setState(() => _connectError = error);
          }
          _showSnack(error.message);
        }
      case AcpSessionLaunchBlocked():
        break;
    }
  }

  Future<bool> _openSideChat(String question) async {
    final manager = ref.read(acpSessionManagerProvider);
    final key = _key;
    final lease = manager.liveSessionLease(key);
    if (_sessionChanging || lease == null) {
      _showSnack('Connect to this agent first.');
      return false;
    }
    try {
      if (manager.sideChatBlock case final block?) {
        final unlocked = await resolveAcpConcurrencyBlock<bool>(
          context,
          ref,
          block,
          allowStopAndContinue: false,
          relaunch: (_) async => manager.sideChatBlock == null,
        );
        if (unlocked != true) return false;
      }
      if (!mounted ||
          _key != key ||
          _sessionChanging ||
          !identical(manager.liveSessionLease(key), lease)) {
        return false;
      }
      return await showAcpSideChatSheet(
        context,
        agent: manager.state.byKeyValue(key.value)!.providerLabel,
        chat: manager.createSideChat(key),
        question: question,
      );
    } on Object {
      _showSnack('Couldn’t open a side chat. Try again.');
      return false;
    }
  }

  static const _resumeCommand = AcpAvailableCommand(
    name: 'resume',
    description: 'Switch this chat to an earlier session',
    input: AcpCommandInput(hint: '[session ID or name]'),
  );

  static const _restartCommand = AcpAvailableCommand(
    name: 'restart',
    description: 'Restart this agent and resume the session',
  );

  bool _canRestartSession(AcpSessionState? session) =>
      session != null &&
      session.isLive &&
      session.status == AcpConnectionStatus.ready &&
      session.remoteWriter == null &&
      !session.queuesPromptsDuringSetup &&
      isNativeAcpSessionResumableForRestart(session);

  AgentOutdatedRestartOffer? _outdatedRestartOffer(AcpSessionState session) {
    final manager = ref.read(acpSessionManagerProvider);
    final offer = evaluateNativeAcpOutdatedRestart(
      session: session,
      installedVersion: _installedAgentVersion,
      hasQueuedPrompts: session.timeline.queuedPrompts.isNotEmpty,
      bridgeShared: manager.isBridgeShared(_key),
    );
    if (offer == null || offer.dismissalKey == _dismissedOutdatedOfferKey) {
      return null;
    }
    return offer;
  }

  void _onInstalledVersionsEvent(
    ({int connectionId, Map<String, String?> versions}) event,
  ) {
    if (!mounted) return;
    final connectionId = _currentConnectionId();
    if (connectionId == null || event.connectionId != connectionId) return;
    final definition = agentAcpRuntimeDefinitionForProviderId(_key.providerId);
    if (definition == null || !event.versions.containsKey(definition.id)) {
      return;
    }
    final nextVersion = event.versions[definition.id];
    if (nextVersion != _installedAgentVersion) {
      setState(() => _installedAgentVersion = nextVersion);
    }
  }

  void _syncInstalledAgentVersion(
    AcpSessionState? session, {
    bool forceProbe = false,
    bool notify = true,
  }) {
    final definition = agentAcpRuntimeDefinitionForProviderId(_key.providerId);
    if (definition == null ||
        session == null ||
        !isNativeAcpSessionResumableForRestart(session) ||
        parseAgentVersion(session.initialization?.agentInfo?.version ?? '') ==
            null) {
      _outdatedVersionRefreshTimer?.cancel();
      _outdatedVersionRefreshTimer = null;
      return;
    }
    final sshSession = ref
        .read(sshServiceProvider)
        .getSessionsForHost(widget.hostId)
        .firstOrNull;
    if (sshSession == null) {
      _outdatedVersionRefreshTimer?.cancel();
      _outdatedVersionRefreshTimer = null;
      return;
    }
    final service = ref.read(agentManagementServiceProvider);
    _installedVersionsSub ??= service.installedVersionsStream.listen(
      _onInstalledVersionsEvent,
    );
    final cached = service.cachedInstalledVersion(sshSession, definition);
    if (cached != null && cached != _installedAgentVersion) {
      if (notify && mounted) {
        setState(() => _installedAgentVersion = cached);
      } else {
        _installedAgentVersion = cached;
      }
    }
    final isIdle = isNativeAcpSessionIdleForRestart(
      session,
      hasQueuedPrompts: session.timeline.queuedPrompts.isNotEmpty,
    );
    if (!isIdle) {
      _outdatedVersionRefreshTimer?.cancel();
      _outdatedVersionRefreshTimer = null;
      return;
    }
    final keySnapshot = _key;
    unawaited(
      service
          .probeInstalledVersion(
            sshSession,
            definition,
            forceRefresh: forceProbe,
          )
          .then((probed) {
            if (!mounted ||
                _key != keySnapshot ||
                probed == _installedAgentVersion) {
              return;
            }
            setState(() => _installedAgentVersion = probed);
          }),
    );
    _scheduleOutdatedVersionRefresh();
  }

  void _scheduleOutdatedVersionRefresh() {
    _outdatedVersionRefreshTimer ??= EngagementTimer(
      interval: const Duration(minutes: 3),
      onTick: () {
        if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
        final session = ref
            .read(acpSessionManagerProvider)
            .state
            .byKeyValue(_key.value);
        _syncInstalledAgentVersion(session, forceProbe: true);
      },
    );
  }

  /// Offers `/resume` and `/restart` once the agent supports loading stored
  /// sessions.
  void _syncClientCommands() {
    final session = ref
        .read(acpSessionManagerProvider)
        .state
        .byKeyValue(_key.value);
    // Loading a stored session needs this one set up first.
    final canResume =
        session != null &&
        !session.queuesPromptsDuringSetup &&
        acpAgentResumesStoredSessions(session.capabilities);
    final canRestart = _canRestartSession(session);
    final commands = <AcpAvailableCommand>[
      if (canResume) _resumeCommand,
      if (canRestart) _restartCommand,
    ];
    _composer.setClientCommands(commands, (command, arguments) {
      if (command.name == _resumeCommand.name) {
        unawaited(_resumeStoredSession(target: arguments));
      } else if (command.name == _restartCommand.name) {
        unawaited(_restartSession());
      }
    });
  }

  /// Restarts the live agent process and resumes the current ACP session so it
  /// picks up the currently installed version on the host.
  Future<void> _restartSession() async {
    if (_sessionChanging) return;
    final manager = ref.read(acpSessionManagerProvider);
    final session = manager.state.byKeyValue(_key.value);
    if (session == null) return;
    if (!isNativeAcpSessionIdleForRestart(
      session,
      hasQueuedPrompts: session.timeline.queuedPrompts.isNotEmpty,
    )) {
      _showSnack('Wait for the current turn to finish before restarting.');
      return;
    }
    final router = GoRouter.maybeOf(context);
    final openEmbedded = widget.embedded ? widget.onSessionChanged : null;
    final providerLabel = session.providerLabel;
    final oldKey = _key;
    AcpSessionKey? publishedKey;
    var providerCommandRequested = false;
    AcpTerminalAuthLaunch? terminalSignIn;
    AcpSessionErrorKind? providerAuthErrorKind;

    void follow(AcpSessionKey next) {
      publishedKey = next;
      if (!mounted || _key != oldKey) return;
      final nextSession = manager.state.byKeyValue(next.value);
      setState(() {
        _dismissedOutdatedOfferKey = null;
        _moveTo(next, nextSession);
      });
      if (widget.embedded) widget.onSessionRekeyed?.call(oldKey, next);
    }

    setState(() => _restartingSession = true);
    _composer.sendingPaused = true;
    final AcpSessionLaunchResult restarted;
    try {
      restarted = await manager.restartSession(
        oldKey,
        chooseAuthentication: acpAuthenticationChooser(
          context,
          offerProviderCommand: _hasProviderSignInCommand,
          onProviderCommand: () => providerCommandRequested = true,
        ),
        onSessionPublished: follow,
      );
    } finally {
      if (mounted) {
        setState(() => _restartingSession = false);
      }
      _composer.sendingPaused = false;
    }

    if (mounted && restarted is AcpSessionLaunchFailed) {
      if (restarted.terminalAuthentication case final signIn?) {
        terminalSignIn = signIn;
      } else if (providerCommandRequested) {
        providerAuthErrorKind = restarted.error.kind;
      }
    }

    if (terminalSignIn == null && providerAuthErrorKind == null) {
      if ((restarted, publishedKey) case (
        AcpSessionLaunchFailed(),
        final AcpSessionKey nextKey,
      )) {
        notifyNativeAcpSetupFailed(
          openChats: _openChats,
          manager: manager,
          key: nextKey,
          show: () {
            if (openEmbedded != null && mounted) {
              openEmbedded(nextKey);
              return;
            }
            unawaited(
              router?.push<void>(
                buildAgentChatLocation(
                  hostId: nextKey.hostId,
                  providerId: nextKey.providerId,
                  bridgeId: nextKey.bridgeId,
                  acpSessionId: nextKey.acpSessionId,
                ),
              ),
            );
          },
        );
      }
    }

    if (!mounted) return;
    if (terminalSignIn != null) {
      await _signInAndRetry(terminalSignIn);
      return;
    }
    if (providerAuthErrorKind != null) {
      await _openTerminalForAuth(
        errorKind: providerAuthErrorKind,
        retrySetup: true,
      );
      return;
    }
    switch (restarted) {
      case AcpSessionLaunchStarted(key: final next):
        final nextSession = manager.state.byKeyValue(next.value);
        final nextVersion = parseAgentVersion(
          nextSession?.initialization?.agentInfo?.version ?? '',
        );
        if (next != _key) {
          final previousKey = _key;
          setState(() {
            _dismissedOutdatedOfferKey = null;
            _moveTo(next, nextSession);
          });
          if (widget.embedded) {
            widget.onSessionRekeyed?.call(previousKey, next);
          }
        } else {
          if (_dismissedOutdatedOfferKey != null) {
            setState(() => _dismissedOutdatedOfferKey = null);
          }
          _syncInstalledAgentVersion(nextSession);
        }
        _showSnack(
          nextVersion != null
              ? 'Restarted $providerLabel ($nextVersion).'
              : 'Restarted $providerLabel.',
        );
      case AcpSessionLaunchFailed(:final error):
        // A failure after follow() already moved this view to the new key,
        // where the setup-failure state with Retry is shown.
        if (_key == oldKey) {
          if (manager.state.byKeyValue(_key.value) == null &&
              manager.setupFailure(_key) == null) {
            setState(() => _connectError = error);
          }
          _showSnack(error.message);
        }
      case AcpSessionLaunchBlocked():
        _showSnack('Restart cancelled. Reopen this chat to continue.');
    }
  }

  /// Loads a stored session in this window, asking the user to choose if
  /// they didn't give an ID or name, or if several names match.
  Future<void> _resumeStoredSession({String target = ''}) async {
    if (_sessionChanging) return;
    final manager = ref.read(acpSessionManagerProvider);
    final original = _key;
    final session = manager.state.byKeyValue(original.value);
    if (session == null) return;
    if (target.isNotEmpty && target == original.acpSessionId) {
      _showSnack('This session is already open.');
      return;
    }
    final tool = builtinNativeAcpProvidersByTool().entries
        .where((entry) => entry.value == _key.providerId)
        .map((entry) => entry.key)
        .firstOrNull;
    final toolName = tool?.label ?? session.providerLabel;
    final sshSession = tool == null
        ? null
        : ref
              .read(sshServiceProvider)
              .getSessionsForHost(widget.hostId)
              .firstOrNull;
    final pickerConfig = AcpResumableSessionPickerConfig.resolve(
      toolName: toolName,
      manager: manager,
      acpSession: session,
      workingDirectory: session.cwd,
      discoverFallback: sshSession == null
          ? null
          : (maxSessions) => ref
                .read(agentSessionDiscoveryServiceProvider)
                .discoverSessionsStream(
                  sshSession,
                  workingDirectory: session.cwd,
                  maxPerTool: maxSessions,
                  toolName: toolName,
                ),
    );
    ToolSessionInfo? picked;
    if (target.isEmpty) {
      picked = await showAiSessionPickerDialog(
        context: context,
        toolName: toolName,
        tool: tool,
        title: 'Resume $toolName session',
        currentSessionId: original.acpSessionId,
        supportsArchive: pickerConfig.supportsArchive,
        querySessionStatus: pickerConfig.querySessionStatus,
        loadSessions: pickerConfig.loadSessions,
        loadSessionsWithArchiveFilter:
            pickerConfig.loadSessionsWithArchiveFilter,
        onArchiveSession: pickerConfig.onArchiveSession,
        onUnarchiveSession: pickerConfig.onUnarchiveSession,
        canArchiveSession: pickerConfig.canArchiveSession,
      );
      if (!mounted || _key != original || picked == null || _sessionChanging) {
        return;
      }
    }

    // A prompt sent during lookup or loading would go to the old session.
    _composer.sendingPaused = true;
    AcpSessionLaunchResult result;
    try {
      if (picked == null) {
        setState(() => _resumingSessionTitle = 'session');
      }
      final selected =
          picked ?? await _resolveResumeTarget(pickerConfig, toolName, target);
      if (!mounted || _key != original || selected == null) return;
      if (selected.sessionId == original.acpSessionId) {
        _showSnack('This session is already open.');
        return;
      }
      final title = selected.summary?.trim();
      setState(() {
        _resumingSessionId = selected.sessionId;
        _resumingSessionTitle = title == null || title.isEmpty
            ? 'session'
            : title;
      });
      result = await manager.resumeSessionInPlace(
        original,
        acpSessionId: selected.sessionId,
        cwd: selected.workingDirectory,
        // The picked session's own directories, even when it has none: it
        // must not inherit the folders shared with the chat it replaces.
        additionalDirectories: selected.additionalDirectories,
        title: title,
        unarchiveFirst: selected.archived,
      );
    } finally {
      if (mounted) {
        _composer.sendingPaused = false;
        setState(() {
          _resumingSessionId = null;
          _resumingSessionTitle = null;
        });
      }
    }
    if (!mounted) return;
    switch (result) {
      case AcpSessionLaunchStarted(:final key) when key == _key:
        break;
      case AcpSessionLaunchStarted(:final key):
        if (widget.embedded) {
          widget.onSessionChanged?.call(key);
        } else {
          context.replace(
            buildAgentChatLocation(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
            ),
          );
        }
      case AcpSessionLaunchFailed(:final error):
        _showSnack(error.message);
      case AcpSessionLaunchBlocked():
        break;
    }
  }

  Future<ToolSessionInfo?> _resolveResumeTarget(
    AcpResumableSessionPickerConfig picker,
    String toolName,
    String target,
  ) async {
    final original = _key;
    List<ToolSessionInfo>? matches;
    try {
      matches = await picker.findResumeTargets(target);
    } on Object {
      matches = null;
    }
    if (!mounted || _key != original) return null;
    if (matches == null || matches.isEmpty) {
      // An agent may load an opaque ID even if discovery failed or the
      // session falls outside its recent list.
      if (!target.contains(RegExp(r'\s'))) {
        return ToolSessionInfo(toolName: toolName, sessionId: target);
      }
      _showSnack(
        matches == null
            ? 'Couldn’t load sessions. Try a session ID or browse with /resume.'
            : 'No matching session found. Use /resume to browse.',
      );
      return null;
    }
    if (matches.length == 1) return matches.single;
    final result = DiscoveredSessionsResult(sessions: matches);
    return showAiSessionPickerDialog(
      context: context,
      toolName: toolName,
      title: 'Choose a matching session',
      currentSessionId: original.acpSessionId,
      querySessionStatus: picker.querySessionStatus,
      // The entire result is here. Don't offer to fetch another page.
      initialMaxSessions: matches.length + 1,
      loadSessions: (_) => Stream.value(result),
    );
  }

  Future<void> _steerQueuedPrompt(
    AcpSessionKey key,
    String localMessageId, {
    int? expectedTurnToken,
  }) async {
    final manager = ref.read(acpSessionManagerProvider);
    final outcome = await manager.steerQueuedPrompt(
      key,
      localMessageId,
      expectedTurnToken: expectedTurnToken,
    );
    if (outcome == AcpSteeringOutcome.declined || outcome == null) {
      _notifySteerFallbackIfQueued(key, localMessageId);
    }
  }

  void _notifySteerFallbackIfQueued(AcpSessionKey key, String localMessageId) {
    if (!mounted || _key != key) return;
    final manager = ref.read(acpSessionManagerProvider);
    final stillQueued =
        manager.state
            .byKeyValue(key.value)
            ?.timeline
            .queuedPrompts
            .any((prompt) => prompt.messageId == localMessageId) ??
        false;
    if (stillQueued) {
      _showSnack(
        'This turn couldn’t take the message. It will send in queue order.',
      );
    }
  }

  void _showSnack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  String _basename(String path) {
    final trimmed = path.endsWith('/')
        ? path.substring(0, path.length - 1)
        : path;
    final separator = trimmed.lastIndexOf(RegExp(r'[/\\]'));
    final segment = separator >= 0 ? trimmed.substring(separator + 1) : trimmed;
    return segment.isEmpty ? path : segment;
  }
}

class _AcpQuickSelector extends StatefulWidget {
  const _AcpQuickSelector({
    required this.selector,
    required this.labelMaxWidth,
    super.key,
  });

  final AcpQuickSelectorData selector;

  /// Widest the label is set before it ends in an ellipsis.
  final double labelMaxWidth;

  /// Space between two pills in the composer's row.
  static const double gap = FluttyTheme.spacingXs;

  /// Widest a label is set while the row is full.
  static const double _labelBaseMaxWidth = 110;

  static const EdgeInsets _padding = EdgeInsets.only(left: 10, right: 4);
  static const double _chevronGap = 2;
  static const double _chevronSize = 16;

  /// The pill's edge. The light theme's raised layer is as white as the
  /// composer, so there the pill takes its edge from a hairline.
  static Border? _borderOf(ThemeData theme) =>
      theme.brightness == Brightness.light
      ? Border.all(color: theme.colorScheme.outlineVariant)
      : null;

  /// The pill's border, padding and chevron beside its label.
  static double _chromeWidth(ThemeData theme) =>
      (_borderOf(theme)?.dimensions.horizontal ?? 0) +
      _padding.horizontal +
      _chevronGap +
      _chevronSize;

  static String _labelOf(AcpQuickSelectorData selector) =>
      [...selector.choices, ...selector.hiddenChoices]
          .where((choice) => choice.value == selector.currentValue)
          .firstOrNull
          ?.label ??
      (selector.currentValue.isEmpty ? 'Choose' : selector.currentValue);

  /// What the pill selects, set small above its value: `model`, `effort`.
  static String _captionOf(AcpQuickSelectorData selector) =>
      selector.appliesNextTurn
      ? '${selector.label.toLowerCase()} · next turn'
      : selector.label.toLowerCase();

  // Keeps the theme's line height: an ellipsized label clips to its line box,
  // and one shorter than the font cuts off descenders.
  static TextStyle? _labelStyle(ThemeData theme) =>
      theme.textTheme.labelMedium?.copyWith(
        color: theme.colorScheme.onSurface,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      );

  // The app's section voice, lowercase mono, so the caption reads as a
  // field name rather than a second value while staying WCAG AA (4.5:1).
  static TextStyle _captionStyle(ThemeData theme) =>
      FluttyTheme.monoStyle.copyWith(
        color: legibleColor(
          theme.colorScheme.onSurfaceVariant,
          background: theme.colorScheme.surfaceContainerHighest,
        ),
        fontSize: 10,
        fontWeight: FontWeight.w400,
        height: 1.15,
      );

  /// How wide the labels of [selectors] may grow in a row [rowWidth] wide.
  /// Labels stop at [_labelBaseMaxWidth] while the pills fill the row; room
  /// the row has left goes to the labels that are cut short, those that need
  /// least first, so a long model name shows in full when there is space for
  /// it.
  static double labelMaxWidthFor(
    BuildContext context,
    List<AcpQuickSelectorData> selectors, {
    required double rowWidth,
  }) {
    final theme = Theme.of(context);
    final style = _labelStyle(theme);
    final captionStyle = _captionStyle(theme);
    final textScaler = MediaQuery.textScalerOf(context);
    // A Text merges its style into the inherited one, so measure the same way.
    final inherited = DefaultTextStyle.of(context).style;
    double widthOf(String text, TextStyle? style) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: inherited.merge(style)),
        textDirection: Directionality.of(context),
        textScaler: textScaler,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    var used = gap * (selectors.length - 1);
    // How much wider than the base each cut label is.
    final overflows = <double>[];
    for (final selector in selectors) {
      // The pill is as wide as the wider of its caption and its value.
      final width = math.max(
        widthOf(_labelOf(selector), style),
        widthOf(_captionOf(selector), captionStyle),
      );
      used += _chromeWidth(theme) + math.min(width, _labelBaseMaxWidth);
      if (width > _labelBaseMaxWidth) {
        overflows.add(width - _labelBaseMaxWidth);
      }
    }
    var room = rowWidth - used;
    if (overflows.isEmpty || !room.isFinite || room <= 0) {
      return _labelBaseMaxWidth;
    }
    // One cap serves every label, so a label shorter than it keeps only
    // what it needs and leaves the rest to the longer ones.
    overflows.sort();
    for (final (index, overflow) in overflows.indexed) {
      final share = room / (overflows.length - index);
      if (overflow > share) return _labelBaseMaxWidth + share;
      room -= overflow;
    }
    return _labelBaseMaxWidth + overflows.last;
  }

  @override
  State<_AcpQuickSelector> createState() => _AcpQuickSelectorState();
}

class _AcpQuickSelectorState extends State<_AcpQuickSelector> {
  final _menuController = MenuController();
  var _showAll = false;
  var _menuOpen = false;

  /// The group the user opened in a sectioned menu, `''` once they closed
  /// every group, or `null` to show the current value's group.
  String? _openGroup;
  AcpComposerSelectorScope? _selectorScope;

  AcpQuickSelectorData get selector => widget.selector;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _selectorScope = AcpComposerSelectorScope.maybeOf(context);
  }

  @override
  void didUpdateWidget(covariant _AcpQuickSelector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (selector.hiddenChoices.isEmpty ||
        selector.label != oldWidget.selector.label) {
      _showAll = false;
    }
    if (!selector.enabled && _menuController.isOpen) {
      _menuController.close();
    }
  }

  @override
  void dispose() {
    if (_menuOpen) {
      _menuOpen = false;
      _selectorScope?.onSelectorClosed();
    }
    super.dispose();
  }

  void _handleMenuOpen() {
    if (_menuOpen) return;
    _menuOpen = true;
    _selectorScope?.onSelectorOpened();
  }

  void _handleMenuClose() {
    if (!_menuOpen) return;
    _menuOpen = false;
    _openGroup = null;
    _selectorScope?.onSelectorClosed();
  }

  Future<void> _selectValue(String value) async {
    try {
      await selector.onSelected(value);
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not change ${selector.label.toLowerCase()}.'),
          ),
        );
      }
    }
  }

  Widget _groupHeader(
    String group,
    ThemeData theme, {
    required bool firstSection,
  }) => TextFieldTapRegion(
    child: Semantics(
      header: true,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          TerminalMenuStyles.itemHorizontalPadding,
          firstSection ? 2 : 10,
          TerminalMenuStyles.itemHorizontalPadding,
          4,
        ),
        child: Text(
          group,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    ),
  );

  Widget _groupItem(
    String group,
    int count,
    ThemeData theme,
    ButtonStyle itemStyle, {
    required bool open,
  }) => TextFieldTapRegion(
    child: MenuItemButton(
      key: ValueKey<String>('acp-quick-selector-group-$group'),
      closeOnActivate: false,
      requestFocusOnHover: false,
      style: itemStyle.copyWith(
        padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
          EdgeInsets.symmetric(
            horizontal: TerminalMenuStyles.itemHorizontalPadding,
            vertical: 8,
          ),
        ),
      ),
      leadingIcon: SizedBox(
        width: 24,
        child: Icon(open ? Icons.expand_more : Icons.chevron_right, size: 18),
      ),
      trailingIcon: Text(
        '$count',
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      onPressed: () => setState(() => _openGroup = open ? '' : group),
      child: Semantics(
        expanded: open,
        child: Text(
          group,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    ),
  );

  Widget _choiceItem(
    AcpQuickChoice choice,
    ThemeData theme,
    ButtonStyle itemStyle, {
    bool inGroup = false,
  }) {
    final scheme = theme.colorScheme;
    final hasDescription = (choice.description ?? '').trim().isNotEmpty;
    return TextFieldTapRegion(
      child: MenuItemButton(
        requestFocusOnHover: false,
        style: itemStyle.copyWith(
          padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
            EdgeInsets.symmetric(
              horizontal: TerminalMenuStyles.itemHorizontalPadding,
              vertical: 8,
            ),
          ),
        ),
        leadingIcon: SizedBox(
          width: 24,
          child: choice.value == selector.currentValue
              ? const Icon(Icons.check, size: 18)
              : null,
        ),
        onPressed: () => unawaited(_selectValue(choice.value)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              inGroup ? choice.name ?? choice.label : choice.label,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurface,
              ),
            ),
            if (hasDescription)
              Text(
                choice.description!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final itemStyle = TerminalMenuStyles.itemButtonStyle(context);
    final allChoices = <AcpQuickChoice>[
      ...selector.choices,
      ...selector.hiddenChoices,
    ];
    final hasScope = selector.hiddenChoices.isNotEmpty;
    final visibleChoices = _showAll ? allChoices : selector.choices;
    final sections = groupAcpChoices(visibleChoices);
    final openGroup =
        _openGroup ??
        visibleChoices
            .where((choice) => choice.value == selector.currentValue)
            .firstOrNull
            ?.group
            ?.trim();
    final overlayContext = Overlay.maybeOf(context)?.context;
    final mediaQuery =
        (overlayContext != null ? MediaQuery.maybeOf(overlayContext) : null) ??
        MediaQuery.of(context);
    final availableWidth =
        mediaQuery.size.width -
        mediaQuery.padding.horizontal -
        TerminalMenuStyles.screenMargin * 2;
    final maxMenuWidth = math.max<double>(
      0,
      math.min<double>(360, availableWidth),
    );
    final minMenuWidth = math.min<double>(210, maxMenuWidth);
    final reservedPadding = EdgeInsets.fromLTRB(
      TerminalMenuStyles.screenMargin + mediaQuery.padding.left,
      TerminalMenuStyles.screenMargin + mediaQuery.padding.top,
      TerminalMenuStyles.screenMargin + mediaQuery.padding.right,
      TerminalMenuStyles.screenMargin +
          math.max(mediaQuery.padding.bottom, mediaQuery.viewInsets.bottom),
    );
    // Ink paints on its nearest Material, clipped only to that Material. A
    // Material of the pill's own keeps the background and splash inside the
    // selector row's viewport; with the screen's, a pill scrolled out of view
    // left its background painted beside the composer.
    return Material(
      type: MaterialType.transparency,
      child: MenuAnchor(
        controller: _menuController,
        childFocusNode: TerminalMenuStyles.anchorFocusNode,
        crossAxisUnconstrained: false,
        animated: true,
        onOpen: _handleMenuOpen,
        onClose: _handleMenuClose,
        alignmentOffset: const Offset(0, TerminalMenuStyles.cascadeGap),
        reservedPadding: reservedPadding,
        style: TerminalMenuStyles.menuStyle(
          context,
          minimumSize: Size(minMenuWidth, 0),
          maximumSize: Size(maxMenuWidth, double.infinity),
        ).copyWith(alignment: AlignmentDirectional.bottomStart),
        menuChildren: <Widget>[
          TextFieldTapRegion(
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                TerminalMenuStyles.itemHorizontalPadding,
                10,
                TerminalMenuStyles.itemHorizontalPadding,
                hasScope ? 2 : 6,
              ),
              child: Text(
                selector.label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
          if (hasScope)
            TextFieldTapRegion(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  TerminalMenuStyles.itemHorizontalPadding,
                  0,
                  TerminalMenuStyles.itemHorizontalPadding,
                  6,
                ),
                child: Text(
                  _showAll ? 'All models' : 'Scoped models',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          for (final choice in sections.ungrouped)
            _choiceItem(choice, theme, itemStyle),
          if (sections.groups.isNotEmpty) ...[
            if (sections.ungrouped.isNotEmpty)
              Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
            if (sections.collapsible)
              for (final group in sections.groups) ...[
                _groupItem(
                  group.name,
                  group.choices.length,
                  theme,
                  itemStyle,
                  open: group.name == openGroup,
                ),
                if (group.name == openGroup)
                  for (final choice in group.choices)
                    _choiceItem(choice, theme, itemStyle, inGroup: true),
              ]
            else
              for (final (index, group) in sections.groups.indexed) ...[
                if (index > 0)
                  Divider(
                    height: 1,
                    thickness: 1,
                    color: scheme.outlineVariant,
                  ),
                _groupHeader(
                  group.name,
                  theme,
                  firstSection: index == 0 && sections.ungrouped.isEmpty,
                ),
                for (final choice in group.choices)
                  _choiceItem(choice, theme, itemStyle, inGroup: true),
              ],
          ],
          if (hasScope) ...[
            Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
            TextFieldTapRegion(
              child: MenuItemButton(
                closeOnActivate: false,
                requestFocusOnHover: false,
                style: itemStyle,
                leadingIcon: Icon(
                  _showAll ? Icons.unfold_less : Icons.unfold_more,
                  size: 18,
                ),
                onPressed: () => setState(() => _showAll = !_showAll),
                child: Text(
                  _showAll ? 'Show scoped models' : 'Show all models',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
          if (selector.actions.isNotEmpty) ...[
            Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
            if (selector.actionsLabel case final label?)
              TextFieldTapRegion(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    TerminalMenuStyles.itemHorizontalPadding,
                    10,
                    TerminalMenuStyles.itemHorizontalPadding,
                    4,
                  ),
                  child: Text(
                    label,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            for (final action in selector.actions)
              TextFieldTapRegion(
                child: MenuItemButton(
                  key: ValueKey<String>(
                    'acp-quick-selector-action-${action.value}',
                  ),
                  requestFocusOnHover: false,
                  style: itemStyle,
                  leadingIcon: const SizedBox(
                    width: 24,
                    child: Icon(Icons.arrow_forward, size: 18),
                  ),
                  onPressed: () =>
                      unawaited(selector.onAction?.call(action.value)),
                  child: Text(
                    action.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
          ],
        ],
        builder: (context, menuController, _) => _buildPill(
          context,
          theme,
          onTap: selector.enabled
              ? () => menuController.isOpen
                    ? menuController.close()
                    : menuController.open()
              : null,
        ),
      ),
    );
  }

  Widget _buildPill(
    BuildContext context,
    ThemeData theme, {
    required VoidCallback? onTap,
  }) {
    final scheme = theme.colorScheme;
    final value = _AcpQuickSelector._labelOf(selector);
    final disabledColor = scheme.onSurface.withValues(alpha: 0.38);
    return Semantics(
      button: true,
      enabled: selector.enabled,
      label: '${selector.label}: $value',
      // The caption and value are read as one label, so the tap that the
      // excluded InkWell would report is given here.
      onTap: onTap,
      excludeSemantics: true,
      child: Tooltip(
        message: 'Change ${selector.label.toLowerCase()}',
        child: InkWell(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 40),
                child: Ink(
                  key: ValueKey('acp-quick-selector-pill-${selector.label}'),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    border: _AcpQuickSelector._borderOf(theme),
                    borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
                  ),
                  padding: _AcpQuickSelector._padding,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: widget.labelMaxWidth,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _AcpQuickSelector._captionOf(selector),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _AcpQuickSelector._captionStyle(theme)
                                  .copyWith(
                                    color: selector.enabled
                                        ? null
                                        : disabledColor,
                                  ),
                            ),
                            Text(
                              value,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _AcpQuickSelector._labelStyle(theme)
                                  ?.copyWith(
                                    color: selector.enabled
                                        ? null
                                        : disabledColor,
                                  ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: _AcpQuickSelector._chevronGap),
                      Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: _AcpQuickSelector._chevronSize,
                        color: selector.enabled
                            ? scheme.onSurfaceVariant
                            : disabledColor,
                      ),
                    ],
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

/// A status strip across the top of the chat. The strip spans the chat;
/// [gutter] lines its content up with the reading column.
class _SessionStatusBanner extends StatelessWidget {
  const _SessionStatusBanner({
    required this.gutter,
    required this.message,
    required this.icon,
    required this.transitioning,
    this.tone = AcpStatusTone.neutral,
    this.progressFraction,
    this.indeterminateProgress = false,
    this.secondaryActionIcon,
    this.secondaryActionTooltip,
    this.secondaryActionBusy = false,
    this.onSecondaryAction,
    this.actionLabel,
    this.onAction,
  });

  final double gutter;
  final String message;
  final IconData icon;
  final bool transitioning;
  final AcpStatusTone tone;
  final double? progressFraction;
  final bool indeterminateProgress;
  final IconData? secondaryActionIcon;
  final String? secondaryActionTooltip;
  final bool secondaryActionBusy;
  final VoidCallback? onSecondaryAction;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final statusColor = acpStatusColor(
      scheme,
      tone,
      background: scheme.surfaceContainerHigh,
    );
    return Semantics(
      container: true,
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingMd + gutter,
            vertical: FluttyTheme.spacingSm,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(icon, size: 18, color: statusColor),
                  const SizedBox(width: FluttyTheme.spacingSm),
                  Expanded(
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            message,
                            style: AcpChatTypography.monoStyleOf(context)
                                .copyWith(
                                  color: scheme.onSurface,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                        if (transitioning) ...[
                          const SizedBox(width: FluttyTheme.spacingSm),
                          CursorBlock(color: statusColor, size: 10),
                        ],
                      ],
                    ),
                  ),
                  if (secondaryActionIcon != null)
                    IconButton(
                      tooltip: secondaryActionTooltip,
                      visualDensity: VisualDensity.compact,
                      onPressed: secondaryActionBusy ? null : onSecondaryAction,
                      icon: secondaryActionBusy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(secondaryActionIcon, size: 18),
                    ),
                  if (actionLabel != null)
                    TextButton(onPressed: onAction, child: Text(actionLabel!)),
                ],
              ),
              if (progressFraction != null || indeterminateProgress) ...[
                const SizedBox(height: FluttyTheme.spacingXs),
                // Moving, it repaints itself alone.
                RepaintBoundary(
                  child: LinearProgressIndicator(
                    value: indeterminateProgress ? null : progressFraction,
                    minHeight: 2,
                    color: statusColor,
                    backgroundColor: scheme.outlineVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Places the terminals run in a chat among its entries, and keeps the result
/// while neither changes.
class _EntriesWithTerminals {
  List<ui.AcpTimelineEntry>? _entries;
  List<AcpInlineTerminalSession>? _terminals;
  List<ui.AcpTimelineEntry>? _merged;

  List<ui.AcpTimelineEntry> of(
    List<ui.AcpTimelineEntry> entries,
    List<AcpInlineTerminalSession> terminals,
  ) {
    if (_merged case final merged?
        when identical(entries, _entries) &&
            listEquals(terminals, _terminals)) {
      return merged;
    }
    _entries = entries;
    _terminals = terminals;
    return _merged = mergeAcpInlineTerminals(entries, terminals);
  }

  void clear() => _merged = null;
}

String _disconnectRecoveryMessage(
  AcpSessionState session,
  List<ui.AcpTimelineEntry> entries,
) {
  final errorMessage = session.error?.message.trim();
  if (errorMessage != null && errorMessage.isNotEmpty) {
    final alreadyShown = entries.any(
      (entry) =>
          entry is ui.AcpStatusEntry && entry.message.trim() == errorMessage,
    );
    if (!alreadyShown) {
      return errorMessage;
    }
    return 'Session disconnected. Reconnect to resume and check remote work.';
  }
  return 'Connection lost. Reconnect to resume and check remote work.';
}

class _DisconnectRecoveryCard extends StatelessWidget {
  const _DisconnectRecoveryCard({
    required this.message,
    required this.onReconnect,
  });

  final String message;
  final VoidCallback onReconnect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final errorInk = legibleColor(
      scheme.error,
      background: resolveAcpFloatingSurfaceColor(scheme),
    );
    return Semantics(
      container: true,
      liveRegion: true,
      child: AcpFloatingSurface(
        borderColor: errorInk.withValues(alpha: 0.55),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AcpCardMetrics.inset,
            12,
            AcpCardMetrics.inset,
            12,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AcpCardLeading(
                    child: Icon(
                      Icons.error_outline,
                      size: AcpCardMetrics.leadingExtent,
                      color: errorInk,
                    ),
                  ),
                  const SizedBox(width: AcpCardMetrics.leadingGap),
                  Expanded(
                    child: Text(
                      message,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: FluttyTheme.spacingSm),
              FilledButton.icon(
                onPressed: onReconnect,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Reconnect session'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AcpEmptyConversation extends StatelessWidget {
  const _AcpEmptyConversation({
    required this.providerLabel,
    required this.cwd,
    required this.embedded,
    required this.enterSends,
  });

  final String providerLabel;
  final String cwd;
  final bool embedded;
  final bool enterSends;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isMobile =
        theme.platform == TargetPlatform.iOS ||
        theme.platform == TargetPlatform.android;
    final primaryHint = isMobile
        ? 'Type / for commands · pinch to resize.'
        : enterSends
        ? 'Type / for commands · Enter to send · Shift + Enter for a new line '
              '· pinch to resize.'
        : 'Type / for commands · Ctrl/⌘ + Enter to send · pinch to resize.';
    final navHint = embedded
        ? 'Switch windows or agents from the bottom bar.'
        : 'Tap the title to switch sessions.';
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(FluttyTheme.spacingLg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CursorBlock(
              color: legibleColor(
                scheme.primary,
                background: theme.scaffoldBackgroundColor,
                minimumContrast: 3,
              ),
              size: 18,
            ),
            const SizedBox(height: FluttyTheme.spacingMd),
            Text(
              'ready when you are',
              style: FluttyTheme.displayMono(
                fontSize: 17,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: FluttyTheme.spacingXs),
            Text(
              '$providerLabel · $cwd',
              style: FluttyTheme.monoStyle.copyWith(
                color: scheme.onSurfaceVariant,
                fontSize: 12,
              ),
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            Text(
              '$primaryHint\n! runs a command and sends the output to the agent. '
              '!! keeps it in this chat only.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: FluttyTheme.spacingXs),
            Text(
              navHint,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AgentChatZoomSurface extends StatefulWidget {
  const _AgentChatZoomSurface({
    required this.fontSize,
    required this.fontFamily,
    required this.onFontSizeCommitted,
    required this.child,
  });

  final double fontSize;
  final String fontFamily;
  final ValueChanged<double> onFontSizeCommitted;
  final Widget child;

  @override
  State<_AgentChatZoomSurface> createState() => _AgentChatZoomSurfaceState();
}

class _AgentChatZoomSurfaceState extends State<_AgentChatZoomSurface> {
  double? _gestureBaseFontSize;
  double? _localFontSize;
  bool _isPinching = false;
  bool _pinchChangedFontSize = false;

  @override
  void didUpdateWidget(_AgentChatZoomSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_isPinching && oldWidget.fontSize != widget.fontSize) {
      _localFontSize = null;
    }
  }

  void _handlePinchStart() {
    final current = _localFontSize ?? widget.fontSize;
    _gestureBaseFontSize = current;
    _pinchChangedFontSize = false;
    setState(() => _isPinching = true);
  }

  void _handlePinchUpdate(double scale) {
    final base = _gestureBaseFontSize;
    if (base == null || !scale.isFinite || scale <= 0) {
      return;
    }
    final next = clampAgentChatFontSize(base * scale);
    if (_localFontSize == next) {
      return;
    }
    setState(() {
      _localFontSize = next;
      _pinchChangedFontSize = next != base;
    });
  }

  void _handlePinchEnd() {
    final committed = _localFontSize ?? widget.fontSize;
    final shouldCommit = _pinchChangedFontSize;
    _gestureBaseFontSize = null;
    _pinchChangedFontSize = false;
    setState(() => _isPinching = false);
    if (shouldCommit) {
      widget.onFontSizeCommitted(committed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fontSize = clampAgentChatFontSize(_localFontSize ?? widget.fontSize);
    final mediaQuery = MediaQuery.of(context);
    final inheritedScale = mediaQuery.textScaler.scale(14) / 14;
    final textScaler = TextScaler.linear(inheritedScale * fontSize / 14);
    final theme = Theme.of(context);
    final configuredMono = resolveMonospaceTextStyle(
      widget.fontFamily,
      platform: theme.platform,
    );
    final monoStyle = FluttyTheme.monoStyle.merge(configuredMono);
    Widget child = MediaQuery(
      data: mediaQuery.copyWith(textScaler: textScaler),
      child: AcpChatTypography(monoStyle: monoStyle, child: widget.child),
    );
    if (_isPinching) {
      child = Stack(
        fit: StackFit.expand,
        children: [
          child,
          Positioned(
            top: 12,
            right: 12,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.inverseSurface,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: FluttyTheme.spacingSm,
                    vertical: FluttyTheme.spacingXs,
                  ),
                  child: Text(
                    '${fontSize.toStringAsFixed(0)} pt',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.onInverseSurface,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    return TerminalPinchZoomGestureHandler(
      onPinchStart: _handlePinchStart,
      onPinchUpdate: _handlePinchUpdate,
      onPinchEnd: _handlePinchEnd,
      child: child,
    );
  }
}

/// Says which stored session is loading while the current one stays on
/// screen. Sits on the composer, where the user just asked for it.
class _ResumeProgressBar extends StatelessWidget {
  const _ResumeProgressBar({
    required this.text,
    required this.gutter,
    super.key,
  });

  /// What is going on, in the bar's lowercase voice: `loading <title>`.
  final String text;
  final double gutter;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    return Semantics(
      container: true,
      liveRegion: true,
      label: '${text[0].toUpperCase()}${text.substring(1)}',
      excludeSemantics: true,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          gutter + kAcpMessageThreadPadding.left,
          6,
          gutter + kAcpMessageThreadPadding.right,
          0,
        ),
        child: AcpFloatingSurface(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingMd,
              vertical: FluttyTheme.spacingSm,
            ),
            child: Row(
              children: [
                // The brand's loading mark; it holds still under reduced motion.
                const CursorBlock(size: 12),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mono.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontSize: 12,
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
}

/// Compact banner shown above the composer when this chat was handed off from
/// another agent and its carried conversation context will accompany the next
/// prompt.
class _PendingHandoffBar extends StatelessWidget {
  const _PendingHandoffBar({
    required this.handoff,
    required this.gutter,
    required this.onDismiss,
    super.key,
  });

  final AcpPendingHandoffContext handoff;
  final double gutter;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final title = 'Handed off from ${handoff.sourceDisplayLabel}';
    return Semantics(
      container: true,
      label: '$title. Context will be sent with your next message.',
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          gutter + kAcpMessageThreadPadding.left,
          6,
          gutter + kAcpMessageThreadPadding.right,
          0,
        ),
        child: AcpFloatingSurface(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingMd,
              FluttyTheme.spacingXs,
              FluttyTheme.spacingXs,
              FluttyTheme.spacingXs,
            ),
            child: Row(
              children: [
                Icon(
                  Icons.swap_horiz,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mono.copyWith(
                          color: scheme.onSurface,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        'Context will be sent with your next message',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('acp-chat-handoff-context-dismiss'),
                  icon: Icon(
                    Icons.close,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                  tooltip: 'Clear handoff context',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  onPressed: onDismiss,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

enum _FloatingBottomOverlaySlot { content, overlay }

/// Lays out [overlay] anchored to the bottom over [contentBuilder] and passes
/// the measured overlay height into [contentBuilder] during the same layout
/// pass so transcript clearance and end-anchored scrolling stay in lockstep.
class _FloatingBottomOverlayHost
    extends
        SlottedMultiChildRenderObjectWidget<
          _FloatingBottomOverlaySlot,
          RenderBox
        > {
  const _FloatingBottomOverlayHost({
    required this.overlay,
    required this.contentBuilder,
  });

  final Widget overlay;
  final Widget Function(BuildContext context, double bottomInset)
  contentBuilder;

  @override
  Iterable<_FloatingBottomOverlaySlot> get slots =>
      _FloatingBottomOverlaySlot.values;

  @override
  Widget? childForSlot(_FloatingBottomOverlaySlot slot) => switch (slot) {
    _FloatingBottomOverlaySlot.content => _OverlayInsetBuilder(
      builder: contentBuilder,
    ),
    _FloatingBottomOverlaySlot.overlay => overlay,
  };

  @override
  SlottedContainerRenderObjectMixin<_FloatingBottomOverlaySlot, RenderBox>
  createRenderObject(BuildContext context) =>
      _RenderFloatingBottomOverlayHost();
}

class _RenderFloatingBottomOverlayHost extends RenderBox
    with
        SlottedContainerRenderObjectMixin<
          _FloatingBottomOverlaySlot,
          RenderBox
        > {
  double _overlayHeight = 0;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! BoxParentData) {
      child.parentData = BoxParentData();
    }
  }

  // The content paints behind the overlay, but a screen reader should not
  // land there. Reporting the uncovered area as the content's clip trims a
  // partly covered row's semantics to what shows, and marks a wholly covered
  // one hidden, like a row past the viewport's end.
  @override
  Rect? describeApproximatePaintClip(RenderObject child) =>
      identical(child, childForSlot(_FloatingBottomOverlaySlot.content))
      ? Rect.fromLTRB(0, 0, size.width, size.height - _overlayHeight)
      : null;

  @override
  void performLayout() {
    final width = constraints.maxWidth;
    final height = constraints.maxHeight;
    size = Size(width, height);

    var overlayHeight = 0.0;
    final overlayChild = childForSlot(_FloatingBottomOverlaySlot.overlay);
    if (overlayChild != null) {
      overlayChild.layout(
        BoxConstraints(
          minWidth: width,
          maxWidth: width,
          minHeight: 0,
          maxHeight: height,
        ),
        parentUsesSize: true,
      );
      overlayHeight = overlayChild.size.height;
      (overlayChild.parentData! as BoxParentData).offset = Offset(
        0,
        height - overlayHeight,
      );
    }
    _overlayHeight = overlayHeight;

    final contentChild = childForSlot(_FloatingBottomOverlaySlot.content);
    if (contentChild != null) {
      contentChild.layout(
        _BottomOverlayInsetConstraints(
          width: width,
          height: height,
          bottomInset: overlayHeight,
        ),
      );
      (contentChild.parentData! as BoxParentData).offset = Offset.zero;
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final contentChild = childForSlot(_FloatingBottomOverlaySlot.content);
    if (contentChild != null) {
      context.paintChild(
        contentChild,
        offset + (contentChild.parentData! as BoxParentData).offset,
      );
    }
    final overlayChild = childForSlot(_FloatingBottomOverlaySlot.overlay);
    if (overlayChild != null) {
      context.paintChild(
        overlayChild,
        offset + (overlayChild.parentData! as BoxParentData).offset,
      );
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final overlayChild = childForSlot(_FloatingBottomOverlaySlot.overlay);
    if (overlayChild != null) {
      final overlayOffset = (overlayChild.parentData! as BoxParentData).offset;
      final hit = result.addWithPaintOffset(
        offset: overlayOffset,
        position: position,
        hitTest: (result, transformed) =>
            overlayChild.hitTest(result, position: transformed),
      );
      if (hit) return true;
    }
    final contentChild = childForSlot(_FloatingBottomOverlaySlot.content);
    if (contentChild != null) {
      final contentOffset = (contentChild.parentData! as BoxParentData).offset;
      return result.addWithPaintOffset(
        offset: contentOffset,
        position: position,
        hitTest: (result, transformed) =>
            contentChild.hitTest(result, position: transformed),
      );
    }
    return false;
  }
}

class _BottomOverlayInsetConstraints extends BoxConstraints {
  const _BottomOverlayInsetConstraints({
    required double width,
    required double height,
    required this.bottomInset,
  }) : super.tightFor(width: width, height: height);

  final double bottomInset;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _BottomOverlayInsetConstraints &&
          super == other &&
          other.bottomInset == bottomInset;

  @override
  int get hashCode => Object.hash(super.hashCode, bottomInset);
}

class _OverlayInsetBuilder extends AbstractLayoutBuilder<double> {
  const _OverlayInsetBuilder({required this.builder});

  @override
  final Widget Function(BuildContext context, double bottomInset) builder;

  @override
  RenderAbstractLayoutBuilderMixin<double, RenderBox> createRenderObject(
    BuildContext context,
  ) => _RenderOverlayInsetBuilder();
}

class _RenderOverlayInsetBuilder extends RenderBox
    with
        RenderObjectWithChildMixin<RenderBox>,
        RenderObjectWithLayoutCallbackMixin,
        RenderAbstractLayoutBuilderMixin<double, RenderBox> {
  @override
  double get layoutInfo =>
      (constraints as _BottomOverlayInsetConstraints).bottomInset;

  @override
  void performLayout() {
    final tight = BoxConstraints.tightFor(
      width: constraints.maxWidth,
      height: constraints.maxHeight,
    );
    runLayoutCallback();
    if (child != null) {
      child!.layout(tight);
    }
    size = tight.biggest;
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      child?.hitTest(result, position: position) ?? false;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child != null) {
      context.paintChild(child!, offset);
    }
  }
}

/// Subtle count pill shown beside the active live notice when additional
/// notices are queued behind it.
class _NoticeQueueBadge extends StatelessWidget {
  const _NoticeQueueBadge({required this.remainingCount});

  final int remainingCount;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = scheme.surfaceContainerHighest;
    return Semantics(
      label: remainingCount == 1
          ? '1 more notice queued'
          : '$remainingCount more notices queued',
      excludeSemantics: true,
      child: DecoratedBox(
        key: const ValueKey<String>('acp-notice-queue-count'),
        decoration: BoxDecoration(
          color: fill,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          child: Text(
            '+$remainingCount more',
            style: FluttyTheme.monoStyle.copyWith(
              fontSize: 11,
              color: legibleColor(scheme.onSurfaceVariant, background: fill),
            ),
          ),
        ),
      ),
    );
  }
}

enum _ChatAction {
  settings,
  reconnect,
  detach,
  stop,
  archive,
  fork,
  rename,
  resume,
  restart,
  export,
  delete,
  refreshAuth,
  signOut,
  workingTreeChanges,
  tasks,
  linkedArtifacts,
  account,
  usageLimits,
  modelProviders,
}

/// Waits for SFTP only when attachment preparation calls for an upload.
/// Even a cached client may still be waiting for the server's version.
class _OpeningSftpUploader implements AcpAttachmentUploader {
  _OpeningSftpUploader(this.opening, this.forClient);

  final Future<SftpClient?> opening;
  final AcpAttachmentUploader? Function(SftpClient) forClient;

  Future<SftpClient?> _ready() async {
    try {
      final client = await opening;
      if (client != null) await client.handshake;
      return client;
    } on Object {
      return null;
    }
  }

  @override
  Future<AcpUploadedAttachment> upload({
    required String originalName,
    required String mimeType,
    required Stream<List<int>> stream,
    required int? totalBytes,
    required int maxBytes,
    required int attachmentIndex,
    required int attachmentCount,
    required AcpAttachmentCancellationToken cancellationToken,
    void Function(AcpAttachmentUploadProgress progress)? onProgress,
  }) async {
    final client = await Future.any<SftpClient?>([
      _ready(),
      cancellationToken.whenCancelled.then((_) => null),
    ]).timeout(const Duration(seconds: 10), onTimeout: () => null);
    if (cancellationToken.isCancelled) {
      throw const AcpAttachmentException(
        AcpAttachmentFailure.cancelled,
        'Attachment preparation was cancelled.',
      );
    }
    final uploader = client == null ? null : forClient(client);
    if (uploader == null) {
      throw const AcpAttachmentException(
        AcpAttachmentFailure.uploadUnavailable,
        'Remote upload is unavailable.',
      );
    }
    return uploader.upload(
      originalName: originalName,
      mimeType: mimeType,
      stream: stream,
      totalBytes: totalBytes,
      maxBytes: maxBytes,
      attachmentIndex: attachmentIndex,
      attachmentCount: attachmentCount,
      cancellationToken: cancellationToken,
      onProgress: onProgress,
    );
  }
}
